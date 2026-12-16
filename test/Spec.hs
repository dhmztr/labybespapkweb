{-# LANGUAGE OverloadedStrings #-}

-- | Testy jednostkowe: granice miasta + cała warstwa bezpieczeństwa
-- (nagłówki, CORS, maskowanie błędów, rate limiting, walidacja, sesja).
module Main where

import Apis (zweryfikujKomentarz, zweryfikujZamowienie)
import Cars (cityQuad, inPolygon, znajdzKierowce)
import Control.Concurrent.MVar (newMVar)
import Control.Monad (forM)
import Data.ByteString.Builder (toLazyByteString)
import Data.ByteString.Char8 qualified as BC8
import Data.ByteString.Lazy.Char8 qualified as BL8
import Data.IORef (modifyIORef', newIORef, readIORef, writeIORef)
import Data.List (isInfixOf)
import Data.Map qualified as M
import Data.Maybe (isJust, isNothing)
import Data.Text (Text)
import Network.HTTP.Types (HeaderName, methodOptions, status200, status400, status500, statusCode)
import Network.Wai
import Network.Wai.Internal (ResponseReceived (..))
import Security
import System.Exit (exitFailure, exitSuccess)
import Types (Komentarz (..), Kierowca (..))

main :: IO ()
main = do
    wIO <- testyIO
    let wyniki = testyCzyste ++ wIO
        bledy = [nazwa | (nazwa, False) <- wyniki]
    mapM_ (\(nazwa, ok) -> putStrLn ((if ok then "  ok    " else "  BLAD  ") ++ nazwa)) wyniki
    if null bledy
        then do
            putStrLn ("OK: " ++ show (length wyniki) ++ " testow zaliczonych.")
            exitSuccess
        else do
            putStrLn ("BLAD: " ++ show (length bledy) ++ " z " ++ show (length wyniki) ++ " testow nie przeszlo.")
            exitFailure

-- Pomocnicze ------------------------------------------------------------

-- | Middleware odpalone bez serwera: pod spodem aplikacja o znanej odpowiedzi,
-- a my oglądamy to, co middleware z niej zrobiło.
przepusc :: Middleware -> Request -> Response -> IO Response
przepusc mw req res = do
    ref <- newIORef res
    _ <- mw (\_ respond -> respond res) req (\r -> writeIORef ref r >> pure ResponseReceived)
    readIORef ref

cialo :: Response -> IO BL8.ByteString
cialo res = do
    let (_, _, withBody) = responseToStream res
    withBody $ \stream -> do
        ref <- newIORef mempty
        stream (\b -> modifyIORef' ref (<> b)) (pure ())
        toLazyByteString <$> readIORef ref

zawiera :: BC8.ByteString -> BL8.ByteString -> Bool
zawiera igla stog = BC8.isInfixOf igla (BL8.toStrict stog)

naglowek :: HeaderName -> Response -> Maybe BC8.ByteString
naglowek n res = lookup n (responseHeaders res)

zadanie :: [Text] -> Request
zadanie sciezka = defaultRequest {pathInfo = sciezka}

-- Testy czyste ----------------------------------------------------------

wroclawPoludnie, wroclawPolnoc, pozaMiastem :: (Double, Double)
wroclawPoludnie = (51.08, 17.03)
wroclawPolnoc = (51.15, 17.05)
pozaMiastem = (52.2297, 21.0122)

hex :: String
hex = replicate 64 '0'

testyCzyste :: [(String, Bool)]
testyCzyste =
    [ ("granice miasta: punkt poludniowy wewnatrz", inPolygon cityQuad wroclawPoludnie)
    , ("granice miasta: punkt polnocny wewnatrz", inPolygon cityQuad wroclawPolnoc)
    , ("granice miasta: Warszawa na zewnatrz", not (inPolygon cityQuad pozaMiastem))
    , -- 1a. walidacja zamowienia
      ("zamowienie: trasa w miescie przechodzi", ok (zamow wroclawPoludnie wroclawPolnoc 2))
    , ("zamowienie: start poza miastem odrzucony", zle (zamow pozaMiastem wroclawPolnoc 2))
    , ("zamowienie: cel poza miastem odrzucony", zle (zamow wroclawPoludnie pozaMiastem 2))
    , ("zamowienie: 0 pasazerow odrzucone", zle (zamow wroclawPoludnie wroclawPolnoc 0))
    , ("zamowienie: 5 pasazerow zgodne z flota", ok (zamow wroclawPoludnie wroclawPolnoc 5))
    , ("zamowienie: 6 pasazerow odrzucone", zle (zamow wroclawPoludnie wroclawPolnoc 6))
    , -- 1c. XSS
      ("komentarz: skrypt w tresci wyciety", skryptWyciety)
    , ("komentarz: ocena 0 odrzucona (CHECK w bazie wymaga >= 1)", zle (kom 0 "ok"))
    , ("komentarz: ocena 5 przyjeta", ok (kom 5 "ok"))
    , ("komentarz: sama spacja w tresci odrzucona", zle (kom 5 "   "))
    , -- dopasowanie kierowcy
      ("brak wolnego kierowcy daje Nothing, nie wyjatek", isNothing (znajdzKierowce (51.1, 17.0) 4 []))
    , ("kierowca bez miejsc nie jest dopasowywany", isNothing (znajdzKierowce (51.1, 17.0) 5 [wolnyNaDwa]))
    , ("wolny kierowca z miejscami jest dopasowywany", isJust (znajdzKierowce (51.1, 17.0) 2 [wolnyNaDwa]))
    , -- 1h. polityka hasel
      ("haslo: mocne przechodzi", politykaHasla "BezpieczneHaslo123!" == Right ())
    , ("haslo: 11 znakow odrzucone", zleH (politykaHasla "Krotkie12!a"))
    , ("haslo: bez wielkiej litery odrzucone", zleH (politykaHasla "bezpieczne123!"))
    , ("haslo: bez cyfry odrzucone", zleH (politykaHasla "BezpieczneHaslo!"))
    , ("haslo: bez znaku specjalnego odrzucone", zleH (politykaHasla "BezpieczneHaslo123"))
    , ("haslo: 200 znakow odrzucone (koszt argon2)", zleH (politykaHasla (replicate 200 'A' ++ "a1!")))
    , -- 1a/1e. token sesji
      ("token: 64 znaki hex akceptowane", poprawnyToken hex)
    , ("token: 63 znaki odrzucone", not (poprawnyToken (replicate 63 'a')))
    , ("token: znak spoza hex odrzucony", not (poprawnyToken (replicate 63 'a' ++ "z")))
    , ("token z naglowka Bearer", wyciagnijToken (Just ("Bearer " ++ hex)) Nothing == Just hex)
    , ("goly token bez Bearer odrzucony", wyciagnijToken (Just hex) Nothing == Nothing)
    , ("token z ciasteczka sesja", wyciagnijToken Nothing (Just ("sesja=" ++ hex)) == Just hex)
    , ("token z ciasteczka obok innych", wyciagnijToken Nothing (Just ("a=1; sesja=" ++ hex ++ "; b=2")) == Just hex)
    , ("smieci w ciasteczku odrzucone", wyciagnijToken Nothing (Just "sesja=abc") == Nothing)
    , ("brak obu zrodel = brak tokenu", wyciagnijToken Nothing Nothing == Nothing)
    , -- 1f. ciasteczko sesji
      ("ciasteczko ma HttpOnly", "HttpOnly" `isInfixOf` ciastko)
    , ("ciasteczko ma SameSite=Strict", "SameSite=Strict" `isInfixOf` ciastko)
    , ("ciasteczko ma Secure na produkcji", "Secure" `isInfixOf` ciastko)
    , ("ciasteczko ma Max-Age=3600 (tyle co TTL w Redisie)", "Max-Age=3600" `isInfixOf` ciastko)
    , ("COOKIE_SECURE=false zdejmuje Secure", not ("Secure" `isInfixOf` ciastkoSesji False hex))
    , ("wylogowanie kasuje ciasteczko", "Max-Age=0" `isInfixOf` ciastkoWygaszone True)
    , -- 2c. CORS
      ("CORS_ORIGINS parsowane po przecinku", parsujOrigins (Just "https://a.pl, https://b.pl") == ["https://a.pl", "https://b.pl"])
    , ("brak CORS_ORIGINS = pusta lista", parsujOrigins Nothing == [])
    ]
  where
    zamow (la, lo) (lb, lob) n = zweryfikujZamowienie la lo lb lob n
    kom o t = zweryfikujKomentarz "7" "2026-12-15" o "ja@przyklad.pl" t
    ok (Right _) = True
    ok (Left _) = False
    zle = not . ok
    zleH (Left _) = True
    zleH (Right ()) = False
    ciastko = ciastkoSesji True hex
    wolnyNaDwa = Kierowca "1" 51.1 17.0 Nothing Nothing 2
    skryptWyciety = case kom 5 "<script>alert(1)</script>ok" of
        Right k -> not ("<script" `isInfixOf` tresc k)
        Left _ -> False

-- Testy w IO ------------------------------------------------------------

testyIO :: IO [(String, Bool)]
testyIO = do
    a <- testNaglowkow
    b <- testCors
    c <- testMaskowania
    d <- testLimitera
    pure (a ++ b ++ c ++ d ++ testAdresu)

odpowiedz200 :: Response
odpowiedz200 = responseLBS status200 [("Server", "Warp/3.3.30"), ("Content-Type", "text/plain")] "ok"

-- 2a ---------------------------------------------------------------------

testNaglowkow :: IO [(String, Bool)]
testNaglowkow = do
    res <- przepusc naglowkiBezpieczenstwa (zadanie ["kierowcy"]) odpowiedz200
    sw <- przepusc naglowkiBezpieczenstwa (zadanie ["swagger-ui"]) odpowiedz200
    pure
        [ ("naglowek Content-Security-Policy obecny", naglowek "Content-Security-Policy" res == Just cspAplikacji)
        , ("naglowek X-Frame-Options: DENY", naglowek "X-Frame-Options" res == Just "DENY")
        , ("naglowek X-Content-Type-Options: nosniff", naglowek "X-Content-Type-Options" res == Just "nosniff")
        , ("naglowek Strict-Transport-Security obecny", fmap (BC8.isPrefixOf "max-age=") (naglowek "Strict-Transport-Security" res) == Just True)
        , ("naglowek Referrer-Policy: no-referrer", naglowek "Referrer-Policy" res == Just "no-referrer")
        , ("naglowek Server usuniety (wersja Warpa nie wycieka)", naglowek "Server" res == Nothing)
        , ("Content-Type aplikacji zachowany", naglowek "Content-Type" res == Just "text/plain")
        , ("CSP aplikacji zabrania osadzania w iframe", "frame-ancestors 'none'" `BC8.isInfixOf` cspAplikacji)
        , ("swagger-ui dostaje wlasna, luzniejsza CSP", naglowek "Content-Security-Policy" sw == Just cspSwagger)
        ]

-- 2c ---------------------------------------------------------------------

dozwoloneOrigins :: [BC8.ByteString]
dozwoloneOrigins = ["https://app.unter.dynv6.net"]

testCors :: IO [(String, Bool)]
testCors = do
    swoj <- przepusc (cors dozwoloneOrigins) (zOrigin "https://app.unter.dynv6.net" "GET") odpowiedz200
    obcy <- przepusc (cors dozwoloneOrigins) (zOrigin "https://zly.example" "GET") odpowiedz200
    brak <- przepusc (cors dozwoloneOrigins) (zadanie ["kierowcy"]) odpowiedz200
    preflight <- przepusc (cors dozwoloneOrigins) (zOrigin "https://app.unter.dynv6.net" methodOptions') odpowiedz200
    pusty <- przepusc (cors []) (zOrigin "https://app.unter.dynv6.net" "GET") odpowiedz200
    pure
        [ ("CORS: dozwolony origin odbity w Access-Control-Allow-Origin", naglowek "Access-Control-Allow-Origin" swoj == Just "https://app.unter.dynv6.net")
        , ("CORS: dozwolony origin dostaje Vary: Origin", naglowek "Vary" swoj == Just "Origin")
        , ("CORS: obcy origin bez naglowka (przegladarka zablokuje)", naglowek "Access-Control-Allow-Origin" obcy == Nothing)
        , ("CORS: brak Origin to zwykle zadanie", naglowek "Access-Control-Allow-Origin" brak == Nothing)
        , ("CORS: preflight OPTIONS konczy sie na 204", statusCode (responseStatus preflight) == 204)
        , ("CORS: pusta lista = zero naglowkow CORS", naglowek "Access-Control-Allow-Origin" pusty == Nothing)
        ]
  where
    methodOptions' = methodOptions
    zOrigin o m = (zadanie ["kierowcy"]) {requestHeaders = [("Origin", o)], requestMethod = m}

-- 2f ---------------------------------------------------------------------

testMaskowania :: IO [(String, Bool)]
testMaskowania = do
    let przeciek = responseLBS status500 [("Content-Type", "text/plain")] "SqlError: relation \"users\" does not exist"
        walidacja = responseLBS status400 [("Content-Type", "text/plain")] "Niepoprawny email"
    p <- przepusc maskujBledy (zadanie ["login"]) przeciek
    w <- przepusc maskujBledy (zadanie ["rejestracja"]) walidacja
    cialoP <- cialo p
    cialoW <- cialo w
    pure
        [ ("maskowanie: status 500 zachowany", statusCode (responseStatus p) == 500)
        , ("maskowanie: tresc wyjatku SQL nie wychodzi do klienta", not ("SqlError" `zawiera` cialoP))
        , ("maskowanie: nazwa tabeli nie wychodzi do klienta", not ("users" `zawiera` cialoP))
        , ("maskowanie: klient dostaje ogolny komunikat", "Blad serwera" `zawiera` cialoP)
        , ("maskowanie: komunikat walidacji 400 zachowany", "Niepoprawny email" `zawiera` cialoW)
        , ("maskowanie: blad 4xx owiniety w JSON {\"blad\":...}", "{\"blad\":\"Niepoprawny email\"}" `zawiera` cialoW)
        ]

-- 2e ---------------------------------------------------------------------

testLimitera :: IO [(String, Bool)]
testLimitera = do
    mv <- newMVar M.empty
    logowania <- forM [1 :: Int .. 6] $ \_ -> do
        res <- przepusc (limiterIP False mv) (zadanie ["login"]) odpowiedz200
        pure (statusCode (responseStatus res))
    mv2 <- newMVar M.empty
    listy <- forM [1 :: Int .. 20] $ \_ -> do
        res <- przepusc (limiterIP False mv2) (zadanie ["kierowcy"]) odpowiedz200
        pure (statusCode (responseStatus res))
    mv3 <- newMVar M.empty
    okno <- sprawdzLimit mv3 "k" 1 10
    oknoDrugie <- sprawdzLimit mv3 "k" 1 10
    pure
        [ ("limiter: 5 prob logowania przechodzi", take 5 logowania == replicate 5 200)
        , ("limiter: szosta proba logowania dostaje 429", drop 5 logowania == [429])
        , ("limiter: /kierowcy nie podlega ostremu limitowi", listy == replicate 20 200)
        , ("limiter: pierwsze zadanie w oknie przechodzi", okno)
        , ("limiter: drugie zadanie ponad prog blokowane", not oknoDrugie)
        ]

-- 1a / limiter: zaufanie do X-Forwarded-For -------------------------------

testAdresu :: [(String, Bool)]
testAdresu =
    [ ("adres klienta: XFF ignorowany bez zaufanego proxy", adresKlienta False zXff /= "1.2.3.4")
    , ("adres klienta: XFF uzywany za zaufanym proxy", adresKlienta True zXff == "1.2.3.4")
    , ("adres klienta: brany ostatni wpis XFF (ten dopisany przez ALB)", adresKlienta True zXffWiele == "9.9.9.9")
    ]
  where
    zXff = (zadanie ["login"]) {requestHeaders = [("X-Forwarded-For", "1.2.3.4")]}
    zXffWiele = (zadanie ["login"]) {requestHeaders = [("X-Forwarded-For", "1.2.3.4, 9.9.9.9")]}
