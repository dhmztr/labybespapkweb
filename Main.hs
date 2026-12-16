{-# LANGUAGE DataKinds #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE TypeOperators #-}

import Types
import Apis
import Security
import Control.Concurrent (threadDelay,modifyMVar_,forkIO, modifyMVar )
import Control.Concurrent.MVar
import Control.Exception (try)
import Data.Pool (Pool, newPool, defaultPoolConfig,withResource )
import Control.Monad.IO.Class (MonadIO (liftIO))
import Crypto.Random (MonadRandom (getRandomBytes))
import Data.Aeson
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BS8
import Data.ByteString.Lazy.Char8 qualified as BL8
import Data.Char (intToDigit, isSpace)
import Data.Map qualified as M
import Data.Maybe (fromMaybe)
import Data.Password.Argon2
import Data.Swagger (Swagger, ToSchema)
import Data.Text qualified as T
import Database.PostgreSQL.Simple hiding ((:.))
import GHC.Generics (Generic)
import Network.Wai.Handler.Warp (defaultSettings, runSettings, setPort, setServerName)
import Numeric (showIntAtBase)
import Servant
import Servant.Swagger (toSwagger)
import Servant.Swagger.UI (SwaggerSchemaUI, swaggerSchemaUIServer)
import Types (WylogujReq)
import System.Environment (lookupEnv)
import System.Random (randomRIO)
import Text.Read (readMaybe)
import Cars (petlaKierowcy, inPolygon, cityQuad)
import Data.Time.Clock (NominalDiffTime, UTCTime, diffUTCTime)
import Data.Bool (Bool)
import Data.Time (getCurrentTime)
import Control.Monad (when)
import System.IO (hFlush, stdout)
import Network.Wai (Middleware, Request, remoteHost, pathInfo, responseLBS, requestHeaders, requestMethod, responseStatus)
import Network.HTTP.Types (status429, statusCode)



import Database.Redis qualified as R
import Distribution.Compat.Prelude (Double)

type FullAPI = API :<|> SwaggerSchemaUI "swagger-ui" "swagger.json" :<|> Raw

dokument :: Swagger
dokument = toSwagger (Proxy :: Proxy API)

type API =
  "zdrowie" :> Get '[JSON] String
    :<|> "login" :> ReqBody '[JSON] Poswiadczenia :> Post '[JSON] OdpowiedzZCiastkiem
    :<|> "ja" :> Header "Authorization" String :> Header "Cookie" String :> Get '[JSON] JaOdpowiedz
    :<|> "zamowienie" :> Header "Authorization" String :> Header "Cookie" String :> ReqBody '[JSON] Zamowienie :> Post '[JSON] Kierowca
    :<|> "rejestracja" :> ReqBody '[JSON] Poswiadczenia :> Post '[JSON] OdpowiedzZCiastkiem
    :<|> "wyloguj" :> Header "Authorization" String :> Header "Cookie" String :> Post '[JSON] (Headers '[Header "Set-Cookie" String] String)
    :<|> "kierowcy" :> Get '[JSON] [Kierowca]
    :<|> "komentarze" :>  Header "Authorization" String :> Header "Cookie" String :> ReqBody '[JSON] KomentarzReq :> Post '[JSON] [Komentarz]
    :<|> "wystawkomentarz" :> Header "Authorization"  String :> Header "Cookie" String :> ReqBody '[JSON] Komentarz :> Post '[JSON] String
    :<|> "mojeprzejazdy" :> Header "Authorization" String :> Header "Cookie" String :> Get '[JSON] [Przejazd]
    :<|> "admin" :> "uzytkownicy" :> Header "Authorization" String :> Header "Cookie" String :> Get '[JSON] [Uzytkownik]
serwer :: Konfiguracja -> MVar (M.Map String String) -> MVar (M.Map String Kierowca) -> Server FullAPI
serwer kfg mvprzejazdy mvkierowcy =
  ( zdrowie
      :<|> login kfg
      :<|> ja kfg mvprzejazdy mvkierowcy
      :<|> zamowienie kfg mvprzejazdy mvkierowcy
      :<|> rejestracja kfg
      :<|> wyloguj kfg
      :<|> kierowcy mvkierowcy
      :<|> komentarzedlakierowcy kfg
      :<|> dodajKomentarz kfg
      :<|> mojeZamowienia kfg
      :<|> adminUzytkownicy kfg
  )
    :<|> swaggerSchemaUIServer dokument
    :<|> serveDirectoryFileServer "frontend/public"

-- | Komunikaty parserów (aeson, nagłówki, ścieżki) potrafią zacytować wnętrze
-- requestu i nazwy pól, więc klient dostaje jeden ogólny komunikat.
formateryBledow :: ErrorFormatters
formateryBledow =
  defaultErrorFormatters
    { bodyParserErrorFormatter = \_ _ _ -> ogolny err400 "Niepoprawny format zadania"
    , headerParseErrorFormatter = \_ _ _ -> ogolny err400 "Niepoprawny naglowek"
    , urlParseErrorFormatter = \_ _ _ -> ogolny err400 "Niepoprawne zadanie"
    , notFoundErrorFormatter = \_ -> ogolny err404 "Nie znaleziono"
    }
  where
    ogolny e tresc =
      e
        { errBody = BL8.pack ("{\"blad\":\"" ++ tresc ++ "\"}")
        , errHeaders = [("Content-Type", "application/json")]
        }

main :: IO ()
main = do
  pool <- newPool (defaultPoolConfig (liftIO (connectPostgreSQL "")) close 60 10)
  przejazdy <- newMVar M.empty
  kierowcy_wiersze <- liftIO ( withResource  pool $ \conn -> query_ conn "SELECT id FROM vehicles" :: IO [Only Int])
  kierowcy <- wygeneruj_kierowcow kierowcy_wiersze
  let map_kierowcow = M.fromList [(idKierowcy k,k) | k <- kierowcy ]
  mvkierowcy <- newMVar map_kierowcow
  mRedisHost <- lookupEnv "REDIS_HOST"
  mRedisPort <- lookupEnv "REDIS_PORT"
  let redisHost = fromMaybe "redis" mRedisHost
      redisPort = fromMaybe (6379 :: Int) (mRedisPort >>= readMaybe)
  redisConn <- R.connect  R.defaultConnectInfo {R.connectHost = redisHost, R.connectPort = R.PortNumber (fromIntegral redisPort)}
  mvlimiter <- newMVar M.empty
  mapM_ (\k -> forkIO (petlaKierowcy mvkierowcy (idKierowcy k))) map_kierowcow
  trustedProxy <- (== Just "true") <$> lookupEnv "TRUST_ALB_PROXY"
  -- Pieprz poza bazą; brak zmiennej = zachowanie zgodne z hashami sprzed wdrożenia.
  pieprz <- maybe BS.empty BS8.pack <$> lookupEnv "PASSWORD_PEPPER"
  cookieSecure <- (/= Just "false") <$> lookupEnv "COOKIE_SECURE"
  corsOrigins <- parsujOrigins <$> lookupEnv "CORS_ORIGINS"
  let kfg = Konfiguracja { kRedis = redisConn, kPool = pool, kPieprz = pieprz, kCookieSecure = cookieSecure }
      aplikacja =
        serveWithContext
          (Proxy :: Proxy FullAPI)
          (formateryBledow :. EmptyContext)
          (serwer kfg przejazdy mvkierowcy)
  -- setServerName "" — Warp dokleja `Server: Warp/x.y.z` przy serializacji
  -- odpowiedzi, czyli już po middleware; wyłączenie go musi iść przez ustawienia.
  runSettings (setPort 8080 (setServerName "" defaultSettings))
    ( naglowkiBezpieczenstwa
        ( cors corsOrigins
            ( loggerMiddleware trustedProxy
                ( limiterIP trustedProxy mvlimiter
                    (maskujBledy aplikacja)
                )
            )
        )
    )

wygeneruj_kierowcow :: [Only Int] -> IO [Kierowca]
wygeneruj_kierowcow [] = return []
wygeneruj_kierowcow (ident:reszta) = do
                        (lat_start,lon_start) <- punkt_w_miescie 51.05 51.15 16.90 17.10
                        miejsca <- randomRIO (2,5)
                        let kierowca = Kierowca {idKierowcy = show (fromOnly (ident)), lat = lat_start,lon = lon_start,cel = Nothing,celKoncowy=Nothing,wolne_miejsca = miejsca }
                        reszta_kierowcow <- liftIO( wygeneruj_kierowcow reszta )
                        return (kierowca:reszta_kierowcow )
punkt_w_miescie :: Double -> Double -> Double -> Double -> IO (Double,Double)
punkt_w_miescie lat1 lat2 lon1 lon2  = do
                      wygenerowany_lat <- randomRIO (lat1,lat2)
                      wygenerowany_lon <- randomRIO (lon1,lon2)

                      if inPolygon cityQuad (wygenerowany_lat ,wygenerowany_lon )
                        then return (wygenerowany_lat,wygenerowany_lon)
                        else do
                            punkt <- punkt_w_miescie lat1 lat2 lon1 lon2
                            return punkt
