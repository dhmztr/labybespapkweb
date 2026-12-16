{-# LANGUAGE OverloadedStrings #-}

-- | Warstwa bezpieczeństwa konfiguracji i wejścia: nagłówki HTTP, CORS,
-- polityka haseł, pieprz oraz maskowanie błędów serwera.
module Security where

import Control.Concurrent.MVar (MVar, modifyMVar)
import Control.Monad (when)
import Data.Aeson (encode, object, (.=))
import Data.ByteString.Builder (toLazyByteString)
import Data.ByteString.Lazy qualified as BL
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.Text.Encoding qualified as TE
import Data.Text.Encoding.Error (lenientDecode)
import Crypto.Hash (Digest, SHA256)
import Crypto.MAC.HMAC (hmac, hmacGetDigest)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC8
import Data.Char (isAlphaNum, isDigit, isHexDigit, isLower, isPunctuation, isSpace, isSymbol, isUpper)
import Data.List (isPrefixOf)
import Data.Map qualified as M
import Data.Text qualified as T
import Data.Time.Clock (NominalDiffTime, UTCTime, diffUTCTime, getCurrentTime)
import Network.HTTP.Types (Header, hContentLength, hContentType, methodOptions, status204, status429, statusCode)
import Network.Wai
import System.IO (hFlush, stdout)

-- ---------------------------------------------------------------------------
-- 2a. Nagłówki bezpieczeństwa
-- ---------------------------------------------------------------------------

-- | CSP aplikacji. Musi pozostać zgodna z `<meta http-equiv>` w
-- frontend/public/index.html — przeglądarka stosuje część wspólną obu polityk,
-- więc rozjazd zablokowałby legalne zasoby. Nagłówek dokłada `frame-ancestors`,
-- którego wariant w `<meta>` jest ignorowany.
cspAplikacji :: BS.ByteString
cspAplikacji =
  BS.intercalate
    "; "
    [ "default-src 'none'"
    , "script-src 'self' https://cdn.jsdelivr.net 'sha256-rKysTGrKwLhBzc5y1fzxZXLQRl2N7cxLoDOjp1dRmo8='"
    , "style-src 'self'"
    , "font-src 'self'"
    , "img-src 'self' data: blob: https://server.arcgisonline.com"
    , "connect-src 'self'"
    , "object-src 'none'"
    , "base-uri 'none'"
    , "form-action 'self'"
    , "frame-ancestors 'none'"
    , "upgrade-insecure-requests"
    ]

-- | Swagger UI bootstrapuje się skryptem i stylem inline, więc polityka
-- aplikacji by go zablokowała. Osobna, luźniejsza polityka tylko dla tej ścieżki.
cspSwagger :: BS.ByteString
cspSwagger =
  BS.intercalate
    "; "
    [ "default-src 'none'"
    , "script-src 'self' 'unsafe-inline'"
    , "style-src 'self' 'unsafe-inline'"
    , "img-src 'self' data:"
    , "font-src 'self' data:"
    , "connect-src 'self'"
    , "object-src 'none'"
    , "base-uri 'none'"
    , "form-action 'self'"
    , "frame-ancestors 'none'"
    ]

naglowkiBezpieczenstwa :: Middleware
naglowkiBezpieczenstwa app req respond = app req (respond . mapResponseHeaders dodaj)
  where
    swagger = case pathInfo req of
      ("swagger-ui" : _) -> True
      ("swagger.json" : _) -> True
      _ -> False
    csp = if swagger then cspSwagger else cspAplikacji
    nowe =
      [ ("Content-Security-Policy", csp)
      , ("X-Frame-Options", "DENY")
      , ("X-Content-Type-Options", "nosniff")
      , ("Strict-Transport-Security", "max-age=63072000; includeSubDomains")
      , ("Referrer-Policy", "no-referrer")
      ]
    -- Server: Warp/x.y.z zdradza wersję serwera, więc leci razem ze starymi
    -- kopiami nadpisywanych nagłówków.
    dodaj stare = nowe ++ filter (\(n, _) -> n `notElem` ("Server" : map fst nowe)) stare

-- ---------------------------------------------------------------------------
-- 2c. CORS
-- ---------------------------------------------------------------------------

-- | Lista dozwolonych originów z CORS_ORIGINS (po przecinku). Pusta lista
-- oznacza brak nagłówków CORS, czyli dostęp wyłącznie z tego samego originu —
-- frontend jest serwowany przez tę samą aplikację, więc to domyślny stan.
parsujOrigins :: Maybe String -> [BS.ByteString]
parsujOrigins Nothing = []
parsujOrigins (Just s) =
  filter (not . BS.null) (map (BC8.pack . przytnij) (rozdziel ',' s))
  where
    rozdziel c xs = case break (== c) xs of
      (a, []) -> [a]
      (a, _ : reszta) -> a : rozdziel c reszta
    przytnij = T.unpack . T.strip . T.pack

cors :: [BS.ByteString] -> Middleware
cors dozwolone app req respond =
  case lookup "Origin" (requestHeaders req) >>= dopasuj of
    Nothing -> app req respond
    Just origin
      | requestMethod req == methodOptions -> respond (responseLBS status204 (naglowki origin) "")
      | otherwise -> app req (respond . mapResponseHeaders (naglowki origin ++))
  where
    dopasuj o = if o `elem` dozwolone then Just o else Nothing
    naglowki origin =
      [ ("Access-Control-Allow-Origin", origin)
      , ("Access-Control-Allow-Credentials", "true")
      , ("Access-Control-Allow-Methods", "GET, POST, OPTIONS")
      , ("Access-Control-Allow-Headers", "Authorization, Content-Type")
      , ("Access-Control-Max-Age", "600")
      , ("Vary", "Origin")
      ]

-- ---------------------------------------------------------------------------
-- 2f. Maskowanie błędów serwera
-- ---------------------------------------------------------------------------

-- | Ciało odpowiedzi 5xx zastępowane stałym komunikatem, żeby komunikat
-- wyjątku (nazwa tabeli, stan SQL, ślad stosu) nie wyszedł do klienta.
-- Statusy 4xx przechodzą bez zmian — to komunikaty walidacji dla użytkownika.
maskujBledy :: Middleware
maskujBledy app req respond = app req $ \res ->
  if statusCode (responseStatus res) >= 500
    then
      respond
        ( responseLBS
            (responseStatus res)
            (("Content-Type", "application/json") : zachowane res)
            "{\"blad\":\"Blad serwera\"}"
        )
    else
      if statusCode (responseStatus res) >= 400
        then jsonujBlad res >>= respond
        else respond res
  where
    zachowane res = filter (\(n, _) -> n /= hContentType) (responseHeaders res)

-- | Błędy 4xx wychodzą z handlerów jako zwykły tekst; owijamy je w {"blad": "..."}, żeby
-- wszystkie błędy API (4xx, 5xx, 429) miały ten sam kształt. Odpowiedzi już w JSON-ie zostają bez zmian.
jsonujBlad :: Response -> IO Response
jsonujBlad res
  | jestJson = pure res
  | otherwise = do
      tresc <- zbierzCialo res
      let blad = TE.decodeUtf8With lenientDecode (BL.toStrict tresc)
          reszta = filter (\(n, _) -> n /= hContentType && n /= hContentLength) (responseHeaders res)
      pure (responseLBS (responseStatus res) (("Content-Type", "application/json") : reszta) (encode (object ["blad" .= blad])))
  where
    jestJson = maybe False (BS.isPrefixOf "application/json") (lookup hContentType (responseHeaders res))

zbierzCialo :: Response -> IO BL.ByteString
zbierzCialo res = do
  let (_, _, withBody) = responseToStream res
  withBody $ \strumien -> do
    ref <- newIORef mempty
    strumien (\b -> modifyIORef' ref (<> b)) (pure ())
    toLazyByteString <$> readIORef ref

-- ---------------------------------------------------------------------------
-- 1h. Polityka haseł i pieprz
-- ---------------------------------------------------------------------------

-- | Minimum 12 znaków i trzy klasy znaków. Górny limit chroni argon2id przed
-- żądaniem, które celowo każe liczyć hash z megabajta danych.
politykaHasla :: String -> Either String ()
politykaHasla h
  | length h < 12 = Left "Haslo musi miec co najmniej 12 znakow"
  | length h > 128 = Left "Haslo moze miec najwyzej 128 znakow"
  | not (any isLower h) = Left "Haslo musi zawierac mala litere"
  | not (any isUpper h) = Left "Haslo musi zawierac wielka litere"
  | not (any isDigit h) = Left "Haslo musi zawierac cyfre"
  | not (any znakSpecjalny h) = Left "Haslo musi zawierac znak specjalny"
  | otherwise = Right ()
  where
    znakSpecjalny c = not (isAlphaNum c) && (isPunctuation c || isSymbol c || c == ' ')

-- | Pieprz: sekret z PASSWORD_PEPPER, trzymany poza bazą, więc sam wyciek
-- tabeli users nie wystarcza do łamania haseł offline. Sól jest już w argon2id.
-- Pusty pieprz zwraca hasło bez zmian, żeby hashe sprzed wdrożenia dalej działały.
zprzypraw :: BS.ByteString -> String -> T.Text
zprzypraw pieprz haslo
  | BS.null pieprz = T.pack haslo
  | otherwise = T.pack (show (hmacGetDigest (hmac pieprz (BC8.pack haslo)) :: Digest SHA256))

-- ---------------------------------------------------------------------------
-- 1a/1e. Walidacja tokenu sesji
-- ---------------------------------------------------------------------------

-- | Token z generujToken to 32 losowe bajty w hexie. Cokolwiek innego nie ma
-- prawa trafić do Redisa jako klucz.
poprawnyToken :: String -> Bool
poprawnyToken t = length t == 64 && all isHexDigit t

-- | Token sesji z nagłówka Authorization: Bearer albo z ciasteczka HttpOnly.
wyciagnijToken :: Maybe String -> Maybe String -> Maybe String
wyciagnijToken naglowek ciastko =
  case (naglowek >>= zBearer) of
    Just t -> Just t
    Nothing -> ciastko >>= zCiastka
  where
    zBearer raw = sprawdz (drop (length ("Bearer " :: String)) raw) ("Bearer " `isPrefixOf` raw)
    zCiastka raw = case [v | (k, v) <- parsujCiastka raw, k == nazwaCiastka] of
      (v : _) -> sprawdz v True
      [] -> Nothing
    sprawdz t ok = if ok && poprawnyToken t then Just t else Nothing

nazwaCiastka :: String
nazwaCiastka = "sesja"

parsujCiastka :: String -> [(String, String)]
parsujCiastka = map para . rozdziel ';'
  where
    rozdziel c xs = case break (== c) xs of
      (a, []) -> [a]
      (a, _ : reszta) -> a : rozdziel c reszta
    para kv =
      let (k, v) = break (== '=') (T.unpack (T.strip (T.pack kv)))
       in (k, drop 1 v)

-- ---------------------------------------------------------------------------
-- 1f. Ciasteczko sesji
-- ---------------------------------------------------------------------------

-- | Secure wyłączane tylko lokalnie (COOKIE_SECURE=false), bo bez TLS
-- przeglądarka takiego ciasteczka w ogóle nie odeśle.
ciastkoSesji :: Bool -> String -> String
ciastkoSesji secure token =
  nazwaCiastka
    ++ "="
    ++ token
    ++ "; Path=/; HttpOnly; SameSite=Strict; Max-Age=3600"
    ++ (if secure then "; Secure" else "")

ciastkoWygaszone :: Bool -> String
ciastkoWygaszone secure =
  nazwaCiastka
    ++ "=; Path=/; HttpOnly; SameSite=Strict; Max-Age=0"
    ++ (if secure then "; Secure" else "")

-- ---------------------------------------------------------------------------
-- 2e. Rate limiting
-- ---------------------------------------------------------------------------

-- | Najwyżej tyle kluczy w mapie limitera. Bez tego każdy nowy adres IP
-- zostawał w pamięci na zawsze, co samo w sobie jest wektorem wyczerpania RAM.
maxKluczyLimitera :: Int
maxKluczyLimitera = 10000

-- | Okno stałe: licznik startuje przy pierwszym żądaniu i wygasa po
-- `czasokna` sekundach od tego momentu. Całość w jednym `modifyMVar`, więc
-- dwa równoległe żądania z tego samego IP nie nadpisują sobie licznika —
-- wcześniej odczyt i zapis były osobnymi operacjami i limit dało się ominąć.
sprawdzLimit :: MVar (M.Map String (UTCTime, Int)) -> String -> Int -> NominalDiffTime -> IO Bool
sprawdzLimit mv klucz prog czasokna = modifyMVar mv $ \mapa -> do
    teraz <- getCurrentTime
    let swieze =
          if M.size mapa > maxKluczyLimitera
            then M.filter (\(czas, _) -> diffUTCTime teraz czas <= czasokna) mapa
            else mapa
    case M.lookup klucz swieze of
        Just (czas, ilosc)
            | diffUTCTime teraz czas <= czasokna ->
                if ilosc >= prog
                    then pure (swieze, False)
                    else pure (M.insert klucz (czas, ilosc + 1) swieze, True)
        _ -> pure (M.insert klucz (teraz, 1) swieze, True)

-- | Adres klienta. X-Forwarded-For bierzemy pod uwagę wyłącznie za zaufanym
-- proxy (ALB), bo bezpośrednio z internetu klient może go sobie dopisać sam
-- i tym samym rozbroić limiter.
adresKlienta :: Bool -> Request -> String
adresKlienta trustedProxy req =
    case if trustedProxy then lookup "X-Forwarded-For" (requestHeaders req) else Nothing of
        Just xff -> BC8.unpack (BC8.dropWhile isSpace (last (BC8.split ',' xff)))
        Nothing -> takeWhile (/= ':') (show (remoteHost req))

-- | Ścieżki, na których kosztowna albo wrażliwa operacja uzasadnia ostry limit.
sciezkiWrazliwe :: [[T.Text]]
sciezkiWrazliwe = [["login"], ["rejestracja"], ["wystawkomentarz"], ["zamowienie"], ["admin", "uzytkownicy"]]

limiterIP :: Bool -> MVar (M.Map String (UTCTime, Int)) -> Middleware
limiterIP trustedProxy mv app req respond = do
    let ip = adresKlienta trustedProxy req
        wrazliwa = pathInfo req `elem` sciezkiWrazliwe
    -- Limit ogólny obowiązuje każdy endpoint; na wrażliwych dochodzi ostrzejszy.
    globalny <- sprawdzLimit mv ("g:" ++ ip) 100 10
    wrazliwy <- if wrazliwa && globalny then sprawdzLimit mv ("w:" ++ ip) 5 10 else pure True
    if globalny && wrazliwy
        then app req respond
        else
            respond
                ( responseLBS
                    status429
                    [("Content-Type", "application/json"), ("Retry-After", "10")]
                    "{\"blad\":\"Za duzo zapytan\"}"
                )

-- ---------------------------------------------------------------------------
-- 1g. Logowanie aktywności
-- ---------------------------------------------------------------------------

loggerMiddleware :: Bool -> Middleware
loggerMiddleware trustedProxy app req respond = app req $ \res -> do
    let code = statusCode (responseStatus res)
        path = pathInfo req
        ip = adresKlienta trustedProxy req
        proba = path `elem` [["login"], ["rejestracja"], ["wyloguj"]]
    -- Próby uwierzytelnienia logujemy zawsze (udane też), resztę od 400 w górę.
    when (code >= 400 || proba) $ do
        teraz <- getCurrentTime
        let tag
              | proba && code < 400 = "AUTH_OK"
              | path == ["login"] && code `elem` [400, 401, 403] = "AUTH_FAILED"
              | code == 429 = "RATE_LIMITED"
              | code >= 500 = "APP_ERROR"
              | otherwise = "HTTP_ERROR"
        putStrLn $
            show teraz
                ++ " ["
                ++ tag
                ++ "] status="
                ++ show code
                ++ " method="
                ++ BC8.unpack (requestMethod req)
                ++ " path=/"
                ++ T.unpack (T.intercalate "/" path)
                ++ " ip="
                ++ ip
        hFlush stdout
    respond res
