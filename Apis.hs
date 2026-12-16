{-# LANGUAGE DataKinds #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE TypeOperators #-}
module Apis where
import Data.Int (Int64)
import Types
import Control.Concurrent (modifyMVar_)
import Control.Concurrent.MVar
import Control.Exception (try)
import Control.Monad.IO.Class (MonadIO (liftIO))
import Crypto.Random (MonadRandom (getRandomBytes))
import Data.Aeson
import Data.ByteString qualified as BS
import Data.ByteString.Lazy.Char8 qualified as BL8
import Data.Char (intToDigit, isDigit, toLower)
import Control.Monad (when)
import Data.Map qualified as M
import Data.Maybe (listToMaybe)
import Data.Password.Argon2
import Data.Swagger (Swagger, ToSchema)
import Data.Text qualified as T
import Database.PostgreSQL.Simple
import GHC.Generics (Generic)
import Network.Wai.Handler.Warp (run)
import Numeric (showIntAtBase)
import Servant
import Servant.Swagger (toSwagger)
import Servant.Swagger.UI (SwaggerSchemaUI, swaggerSchemaUIServer)
import Data.List (stripPrefix, minimumBy)
import GHC.Base (Float)
import Types (Kierowca (lat, lon))
import Data.Function (on)
import Cars (znajdzKierowce, inPolygon, cityQuad)
import Data.Time.Clock (getCurrentTime)
import Text.HTML.SanitizeXSS (sanitize)
import Data.Pool (Pool, withResource)
import Control.Monad.Error.Class (MonadError(throwError))
import Database.Redis qualified as R
import Data.ByteString.Char8 qualified as BC8
import Text.Regex.TDFA ((=~))
import Text.Read (readMaybe)
import System.IO (hFlush, stdout)
import Security

-- | Zależności handlerów w jednym miejscu: pula Postgresa, połączenie z
-- Redisem, pieprz do haseł i to, czy ciasteczko sesji ma mieć flagę Secure.
data Konfiguracja = Konfiguracja
    { kRedis :: R.Connection
    , kPool :: Pool Connection
    , kPieprz :: BS.ByteString
    , kCookieSecure :: Bool
    }

type OdpowiedzZCiastkiem = Headers '[Header "Set-Cookie" String] Odpowiedz

poprawnyEmail :: String -> Bool
poprawnyEmail email =
    length email <= 254 && email =~ ("^[^ ]+@[^ ]+\\.[^ ]+$" :: String)


passwordHash :: PasswordHash Argon2
passwordHash = PasswordHash "$argon2id$v=19$m=65536,t=2,p=1$PycdySns1NErahSML9ctNA$9HDgpC/b2j+us2dCmsrSnK4CRv3bHTYinpGDh10KM/0"

-- ---------------------------------------------------------------------------
-- 1d/1e. Uwierzytelnienie i autoryzacja
-- ---------------------------------------------------------------------------

-- | Jedna ścieżka uwierzytelnienia dla wszystkich chronionych endpointów:
-- token z nagłówka Bearer albo z ciasteczka HttpOnly, sprawdzony co do formatu,
-- a potem odpytany w Redisie. 401 bez wyjaśnienia, które z tych kroków padło.
uwierzytelnij :: Konfiguracja -> Maybe String -> Maybe String -> Handler String
uwierzytelnij kfg naglowek ciastko = do
    usermail <- uwierzytelnijBezOdswiezenia kfg naglowek ciastko
    case wyciagnijToken naglowek ciastko of
        Just token -> liftIO (odswiezToken (kRedis kfg) token)
        Nothing -> return ()
    return usermail

-- | To samo bez przedłużania sesji; dla /ja, które front odpytuje w tle co 2 s.
uwierzytelnijBezOdswiezenia :: Konfiguracja -> Maybe String -> Maybe String -> Handler String
uwierzytelnijBezOdswiezenia kfg naglowek ciastko =
    case wyciagnijToken naglowek ciastko of
        Nothing -> throwError err401 {errBody = BL8.pack "Brak autoryzacji"}
        Just token -> do
            wynik <- liftIO (pobierzEmail (kRedis kfg) token)
            case wynik of
                Nothing -> throwError err401 {errBody = BL8.pack "Brak autoryzacji"}
                Just usermail -> return usermail

-- | Id użytkownika z sesji. Konto skasowane w trakcie życia tokenu kończy się
-- na 403, a nie na wyjątku z head [].
idUzytkownika :: Konfiguracja -> String -> Handler Int
idUzytkownika kfg usermail = do
    wiersze <- liftIO (withResource (kPool kfg) $ \conn ->
        query conn "SELECT id FROM users WHERE email = ?" (Only usermail) :: IO [Only Int])
    case listToMaybe wiersze of
        Nothing -> throwError err403 {errBody = BL8.pack "Brak dostepu"}
        Just (Only i) -> return i

pobierzRole :: Konfiguracja -> String -> Handler String
pobierzRole kfg usermail = do
    wiersze <- liftIO (withResource (kPool kfg) $ \conn ->
        query conn "SELECT role FROM users WHERE email = ?" (Only usermail) :: IO [Only (Maybe String)])
    case listToMaybe wiersze of
        Nothing -> throwError err403 {errBody = BL8.pack "Brak dostepu"}
        Just (Only r) -> return (maybe "client" id r)

-- | Bramka RBAC: wymagana rola albo 403. Używana przez endpointy /admin/*.
wymagajRoli :: Konfiguracja -> String -> String -> Handler ()
wymagajRoli kfg wymagana usermail = do
    moja <- pobierzRole kfg usermail
    if moja == wymagana
        then return ()
        else do
            liftIO (zalogujZdarzenie "ACCESS_DENIED" ("email=" ++ usermail ++ " rola=" ++ moja ++ " wymagana=" ++ wymagana))
            throwError err403 {errBody = BL8.pack "Brak dostepu"}

-- ---------------------------------------------------------------------------
-- 1g. Monitorowanie aktywności
-- ---------------------------------------------------------------------------

zalogujZdarzenie :: String -> String -> IO ()
zalogujZdarzenie tag szczegoly = do
    teraz <- getCurrentTime
    putStrLn (show teraz ++ " [" ++ tag ++ "] " ++ szczegoly)
    hFlush stdout

-- ---------------------------------------------------------------------------
-- Handlery
-- ---------------------------------------------------------------------------

kierowcy :: MVar (M.Map String Kierowca) -> Handler ([Kierowca])
kierowcy mv = do
                inner <- liftIO (readMVar mv)

                return (M.elems inner)
zamowienie :: Konfiguracja -> MVar (M.Map String String) -> MVar (M.Map String Kierowca) -> Maybe String -> Maybe String -> Zamowienie -> (Handler Kierowca)
zamowienie kfg mvprzejazdy mvkierowcy naglowek ciastko zamowieniereq = do
    usermail <- uwierzytelnij kfg naglowek ciastko
    przejazdy <- liftIO (readMVar mvprzejazdy)
    dozwolone <- case M.lookup usermail przejazdy of
        Nothing -> return True
        Just idkier -> do
            mapaKierowcow <- liftIO (readMVar mvkierowcy)
            case M.lookup idkier mapaKierowcow of
                Just k -> return (cel k == Nothing)   -- skonczyl = wolno nowy
                Nothing -> return True
    if not dozwolone
        then throwError err409 {errBody = BL8.pack "Masz juz aktywny przejazd"}
        else case zweryfikujZamowienie (lat_startowy zamowieniereq) (lon_startowy zamowieniereq) (lat_koncowy zamowieniereq) (lon_koncowy zamowieniereq) (miejsca zamowieniereq) of
            Left powod -> throwError err400 {errBody = BL8.pack ("Nie mozna ukonczyc zamowienia: " ++ powod)}
            Right zamowienieOk -> do
                idusera <- idUzytkownika kfg usermail
                kierowcymap <- liftIO (readMVar mvkierowcy)
                case znajdzKierowce (lat_startowy zamowienieOk, lon_startowy zamowienieOk) (miejsca zamowienieOk) (M.elems kierowcymap) of
                    Nothing -> throwError err503 {errBody = BL8.pack "Brak wolnego kierowcy"}
                    Just kierowca -> case readMaybe (idKierowcy kierowca) :: Maybe Int of
                        Nothing -> throwError err500
                        Just idkierowcy -> do
                            let zmodyfikowany = Kierowca (idKierowcy kierowca) (lat kierowca) (lon kierowca)
                                    (Just (lat_startowy zamowienieOk, lon_startowy zamowienieOk))
                                    (Just (lat_koncowy zamowienieOk, lon_koncowy zamowienieOk)) (wolne_miejsca kierowca)
                            let insertquery = "INSERT INTO rides (client_id,vehicle_id,pickup_lat,pickup_lng,dropoff_lat,dropoff_lng) VALUES (?,?,?,?,?,?)"
                            zwroconazbazy <- liftIO (withResource (kPool kfg) $ \conn -> try (execute conn insertquery
                                    (idusera, idkierowcy, lat_startowy zamowienieOk, lon_startowy zamowienieOk,
                                     lat_koncowy zamowienieOk, lon_koncowy zamowienieOk)))
                            case zwroconazbazy of
                                Left (e :: SqlError) -> throwError err500
                                Right _ -> do
                                    liftIO (modifyMVar_ mvprzejazdy (\mapa -> pure (M.insert usermail (idKierowcy kierowca) mapa)))
                                    liftIO (modifyMVar_ mvkierowcy (\mapa -> pure (M.insert (idKierowcy kierowca) zmodyfikowany mapa)))
                                    return zmodyfikowany
rejestracja :: Konfiguracja -> Poswiadczenia -> (Handler OdpowiedzZCiastkiem)
rejestracja kfg user = do
    let zapytanie = "INSERT INTO users (email,password_hash,role) Values (?,?,'client')"
    if not (poprawnyEmail (email user))
        then throwError err400 {errBody = (BL8.pack ("Niepoprawny email"))}
    else
        return ()
    case politykaHasla (haslo user) of
        Left powod -> throwError err400 {errBody = BL8.pack powod}
        Right () -> return ()
    hash_haslo <- hashPassword (mkPassword (zprzypraw (kPieprz kfg) (haslo user)))
    operacja <- liftIO ( withResource  (kPool kfg) $ \conn -> try (execute conn zapytanie (email user, unPasswordHash (hash_haslo))))
    case operacja of
        Left (e :: SqlError)
            | sqlState e == "23505" -> do
                liftIO (zalogujZdarzenie "REGISTER_FAILED" ("email=" ++ email user ++ " powod=duplikat"))
                throwError err409{errBody = (BL8.pack ("Uzytkownik istnieje"))}
            | otherwise -> throwError err500
        (Right _) -> do
            tok <- liftIO (generujToken)
            wynik <- liftIO (zapiszToken (kRedis kfg) tok (email user))
            if wynik then do
                liftIO (zalogujZdarzenie "REGISTER_OK" ("email=" ++ email user))
                pure (addHeader (ciastkoSesji (kCookieSecure kfg) tok) (Odpowiedz tok))
            else
                throwError err500
login :: Konfiguracja -> Poswiadczenia -> (Handler OdpowiedzZCiastkiem)
login kfg user = do
    proby <- liftIO (liczbaProb (kRedis kfg) (email user))
    when (proby >= maxProbLogowania) $ do
        liftIO (zalogujZdarzenie "LOGIN_LOCKED" ("email=" ++ email user))
        throwError err429 {errBody = BL8.pack "Za duzo nieudanych prob logowania", errHeaders = [("Retry-After", "900")]}
    rows <- liftIO (withResource (kPool kfg) $ \conn -> do (query conn "SELECT password_hash FROM users WHERE email = ?" (Only (email user)) :: IO [Only T.Text]))
    let (hash, istnieje) = case rows of
            (Only h : _) -> ((PasswordHash h), True)
            [] -> (passwordHash, False)
    if ((checkPassword (mkPassword (zprzypraw (kPieprz kfg) (haslo user))) hash) == PasswordCheckSuccess) && istnieje
        then do
            token <- liftIO generujToken
            wynik <- liftIO (zapiszToken (kRedis kfg) token (email user))
            if wynik
                then do
                    liftIO (zerujProby (kRedis kfg) (email user))
                    liftIO (zalogujZdarzenie "LOGIN_OK" ("email=" ++ email user))
                    return (addHeader (ciastkoSesji (kCookieSecure kfg) token) (Odpowiedz token))
            else
                throwError err500
        else do
            liftIO (zapiszNieudanaProbe (kRedis kfg) (email user))
            liftIO (zalogujZdarzenie "LOGIN_FAILED" ("email=" ++ email user))
            throwError err401 {errBody = BL8.pack "Bledny email lub haslo"}

zdrowie :: (Handler String)
zdrowie = return "ok"
ja :: Konfiguracja -> MVar (M.Map String String) -> MVar (M.Map String Kierowca) -> Maybe String -> Maybe String -> Handler JaOdpowiedz
ja kfg mvprzejazdy mvkierowcy naglowek ciastko = do
    mail <- uwierzytelnijBezOdswiezenia kfg naglowek ciastko
    mojarola <- pobierzRole kfg mail
    mapaprzejazdy <- liftIO (readMVar mvprzejazdy)
    case M.lookup mail mapaprzejazdy of
        Nothing -> return (JaOdpowiedz mail Nothing mojarola)
        Just idK -> do
            mapakierowcow <- liftIO (readMVar mvkierowcy)
            let zapomnij = do
                    liftIO (modifyMVar_ mvprzejazdy (\mapa -> pure (M.delete mail mapa)))
                    return (JaOdpowiedz mail Nothing mojarola)
            case M.lookup idK mapakierowcow of
                Nothing -> zapomnij
                Just kier -> case cel kier of
                    Just (_, _) -> return (JaOdpowiedz mail (Just idK) mojarola)
                    Nothing -> zapomnij
wyloguj :: Konfiguracja -> Maybe String -> Maybe String -> (Handler (Headers '[Header "Set-Cookie" String] String))
wyloguj kfg naglowek ciastko =
    case wyciagnijToken naglowek ciastko of
        Nothing -> throwError err401 {errBody = BL8.pack "Brak autoryzacji"}
        Just token -> do
            liftIO (usunToken (kRedis kfg) token)
            pure (addHeader (ciastkoWygaszone (kCookieSecure kfg)) "OK")

komentarzedlakierowcy :: Konfiguracja -> Maybe String -> Maybe String -> KomentarzReq -> (Handler [Komentarz])
komentarzedlakierowcy kfg naglowek ciastko req = do
    _ <- uwierzytelnij kfg naglowek ciastko
    idk <- przyjmijIdKierowcy (reqidkier req)
    queryresp <- liftIO (withResource (kPool kfg) $ \conn ->
        query conn "SELECT idKier,data,ocena,wystawiajacy,tresc FROM komentarze WHERE idKier = ?" (Only idk)
            :: IO [(String, String, Double, String, String)])
    return (map zparsujkomentarze queryresp)

-- | Identyfikator kierowcy trafia potem do kolumny INT, więc musi być liczbą.
-- Wcześniej niecyfrowa wartość dochodziła do `read` i wywracała wątek handlera.
przyjmijIdKierowcy :: String -> Handler String
przyjmijIdKierowcy s
    | not (null s) && length s <= 30 && all isDigit s = return s
    | otherwise = throwError err400 {errBody = BL8.pack "Niepoprawny identyfikator kierowcy"}

dodajKomentarz :: Konfiguracja -> Maybe String -> Maybe String -> Komentarz -> (Handler String)
dodajKomentarz kfg naglowek ciastko kom = do
    usermail <- uwierzytelnij kfg naglowek ciastko
    idk <- przyjmijIdKierowcy (idKier kom)
    idkierowcy <- case readMaybe idk :: Maybe Int of
        Nothing -> throwError err400 {errBody = BL8.pack "Niepoprawny identyfikator kierowcy"}
        Just i -> return i
    aktualna_data <- liftIO getCurrentTime
    -- autor i data z serwera, nigdy z requestu
    case zweryfikujKomentarz idk (show aktualna_data) (ocena kom) usermail (tresc kom) of
        Left powod -> throwError err406 {errBody = BL8.pack powod}
        Right poprawnykom -> do
            idusera <- idUzytkownika kfg usermail
            let ridequery = "SELECT id from rides WHERE client_id = ? And vehicle_id = ?"
            wpisyraw <- liftIO (withResource (kPool kfg) $ \conn ->
                try (query conn ridequery (idusera, idkierowcy)) :: IO (Either SqlError [Only Int]))
            case wpisyraw of
                Left _ -> throwError err500
                Right wpisy
                    | null wpisy -> throwError err403 {errBody = BL8.pack "Brak przejazdu z tym kierowca"}
                    | otherwise -> do
                        let zapytanie = "INSERT INTO komentarze (idKier,data,ocena,wystawiajacy,tresc) Values (?,?,?,?,?)"
                        operacja <- liftIO (withResource (kPool kfg) $ \conn ->
                            try (execute conn zapytanie (idKier poprawnykom, czasotrzymania poprawnykom,
                                                         ocena poprawnykom, usermail, tresc poprawnykom)))
                        case operacja of
                            Left (e :: SqlError) -> throwError err500
                            Right _ -> return "OK"
mojeZamowienia:: Konfiguracja -> Maybe String -> Maybe String -> (Handler [Przejazd])
mojeZamowienia kfg naglowek ciastko = do
    usermail <- uwierzytelnij kfg naglowek ciastko
    idusera <- idUzytkownika kfg usermail
    let ridesquery = "SELECT vehicle_id,pickup_lat,pickup_lng,dropoff_lat,dropoff_lng,status,created_at::text FROM rides WHERE client_id = ?"
    przejazdyraw <- liftIO (withResource (kPool kfg) $ \conn ->
        query conn ridesquery (Only idusera) :: IO [(Int, Double, Double, Double, Double, String, String)])
    return (parseprzejazdy przejazdyraw)

-- | Podstrona administracyjna: wyłącznie dla roli 'admin'.
adminUzytkownicy :: Konfiguracja -> Maybe String -> Maybe String -> (Handler [Uzytkownik])
adminUzytkownicy kfg naglowek ciastko = do
    usermail <- uwierzytelnij kfg naglowek ciastko
    wymagajRoli kfg "admin" usermail
    wiersze <- liftIO (withResource (kPool kfg) $ \conn ->
        query_ conn "SELECT id,email,COALESCE(role,'client'),created_at::text FROM users ORDER BY id"
            :: IO [(Int, String, String, String)])
    return (map (\(i, e, r, c) -> Uzytkownik i e r c) wiersze)

generujToken :: IO String
generujToken = do
  bytesarr <- getRandomBytes 32 :: IO BS.ByteString
  let intarr = map fromIntegral (BS.unpack bytesarr)
  let hex = concatMap byteToHex intarr
  pure hex

byteToHex :: Int -> String
byteToHex number
  | length wynik == 1 = "0" ++ wynik
  | otherwise = wynik
 where
  wynik = showIntAtBase 16 intToDigit number ""


-- | Walidacja zamówienia. Punkty muszą leżeć w granicach miasta (ten sam
-- wielokąt, po którym poruszają się kierowcy) — sam test "> 0" przepuszczał
-- współrzędne z drugiej półkuli. Zakres miejsc zgodny z flotą (2..5 generowane).
zweryfikujZamowienie :: Double -> Double -> Double -> Double -> Int -> Either String Zamowienie
zweryfikujZamowienie las los lak lok z
  | not (inPolygon cityQuad (las, los)) = Left "Adres startowy poza obszarem miasta"
  | not (inPolygon cityQuad (lak, lok)) = Left "Adres docelowy poza obszarem miasta"
  | (z > 5) || (z < 1) = Left "Ilosc pasazerow poza zasiegiem"
  | otherwise = Right (Zamowienie las los lak lok z)
zparsujkomentarze:: (String,String,Double,String,String) -> Komentarz
zparsujkomentarze (a, b, c, d,e) = Komentarz {idKier = a,czasotrzymania=b,ocena=c,wystawiajacy=d,tresc=e}

-- | Zakres oceny 1..5 zgodny z CHECK na tabeli komentarze — wcześniej Haskell
-- przepuszczał 0, a baza je odrzucała, co kończyło się błędem 500.
zweryfikujKomentarz :: String -> String -> Double -> String -> String -> Either String Komentarz
zweryfikujKomentarz idk datakom ocenakier wystawiajacykom tresckom 
    | null idk || length idk > 30 = Left "Niepoprawny kierowca"
    | null datakom || length datakom > 50 = Left "Niepoprawna data"
    | ocenakier > 5 || ocenakier < 1 = Left "Niepoprawna ocena"
    | null wystawiajacykom || length wystawiajacykom > 100 = Left "Niepoprawny wystawiajacy"
    | null (trimmed tresckom) || length tresckom > 500 = Left "Niepoprawna tresc komentarza"
    | otherwise = Right (Komentarz {idKier = sanitizeString idk,czasotrzymania=datakom ,ocena = ocenakier ,wystawiajacy= sanitizeString (wystawiajacykom ),tresc = sanitizeString (tresckom)})
  where
    trimmed = T.unpack . T.strip . T.pack

                                    
    
                                
sanitizeString :: String -> String
sanitizeString wartosc = T.unpack (sanitize (T.pack wartosc ))

parseprzejazdy :: [(Int, Double, Double, Double, Double, String, String)] -> [Przejazd]
parseprzejazdy [] = []
parseprzejazdy ((a,b,c,d,e,f,g):reszta) = (Przejazd a b c d e f g  ):parseprzejazdy reszta


pobierzEmail :: R.Connection -> String -> IO (Maybe String)
pobierzEmail redisConn token = do
        wynik <- R.runRedis redisConn (R.get (BC8.pack token)) :: IO (Either R.Reply (Maybe BS.ByteString))
        case wynik of 
          Left _ -> return Nothing
          Right Nothing -> return Nothing
          Right (Just email) -> return (Just (BC8.unpack email))

-- | Bezczynność, po której sesja wygasa; każde uwierzytelnione żądanie (poza /ja,
-- które front odpytuje co 2 s) odnawia ten czas, więc aktywny użytkownik nie jest wylogowywany.
ttlSesji :: Integer
ttlSesji = 1800

odswiezToken :: R.Connection -> String -> IO ()
odswiezToken redisConn token = do
        _ <- (R.runRedis redisConn (R.expire (BC8.pack token) ttlSesji) :: IO (Either R.Reply Bool))
        pure ()

-- | Blokada konta: po tylu nieudanych logowaniach z rzędu na ten e-mail (z dowolnych IP)
-- /login zwraca 429 do wygaśnięcia licznika. Liczymy też nieistniejące konta, więc nie da się
-- po tym odróżnić, czy e-mail jest zarejestrowany.
maxProbLogowania :: Integer
maxProbLogowania = 10

oknoProbSekundy :: Integer
oknoProbSekundy = 900

kluczProb :: String -> BS.ByteString
kluczProb mail = BC8.pack ("proby:" ++ map toLower mail)

liczbaProb :: R.Connection -> String -> IO Integer
liczbaProb redisConn mail = do
        wynik <- R.runRedis redisConn (R.get (kluczProb mail)) :: IO (Either R.Reply (Maybe BS.ByteString))
        case wynik of
          Right (Just v) -> return (maybe 0 id (readMaybe (BC8.unpack v)))
          _ -> return 0

zapiszNieudanaProbe :: R.Connection -> String -> IO ()
zapiszNieudanaProbe redisConn mail = do
        _ <- (R.runRedis redisConn (do
                _ <- (R.incr (kluczProb mail) :: R.Redis (Either R.Reply Integer))
                (R.expire (kluczProb mail) oknoProbSekundy :: R.Redis (Either R.Reply Bool))) :: IO (Either R.Reply Bool))
        pure ()

zerujProby :: R.Connection -> String -> IO ()
zerujProby redisConn mail = do
        _ <- (R.runRedis redisConn (R.del [kluczProb mail]) :: IO (Either R.Reply Integer))
        pure ()

zapiszToken :: R.Connection -> String -> String -> IO Bool
zapiszToken redisConn token mail = do
        wynik <- R.runRedis redisConn (R.setex (BC8.pack token) ttlSesji (BC8.pack mail)) :: IO (Either R.Reply R.Status)
        case wynik of 
          Left _ -> return False 
          Right _ -> return True
usunToken :: R.Connection -> String -> IO Integer
usunToken redisConn token = do
                            wynik <- R.runRedis redisConn (R.del [(BC8.pack token)])
                            case wynik of
                                Left _ -> return 0
                                (Right i) -> return i
