{-# LANGUAGE DataKinds #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE TypeOperators #-}

import Types
import Apis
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
import Database.PostgreSQL.Simple
import GHC.Generics (Generic)
import Network.Wai.Handler.Warp (run)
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
import Network.Wai (Middleware,remoteHost ,pathInfo ,responseLBS ,requestHeaders )
import Network.HTTP.Types (status429)
import Control.Monad (when)
import System.IO (hFlush, stdout)
import Network.Wai (Middleware, remoteHost, pathInfo, responseLBS, requestHeaders, requestMethod, responseStatus)
import Network.HTTP.Types (status429, statusCode)



import Database.Redis qualified as R
import Distribution.Compat.Prelude (Double)

type FullAPI = API :<|> SwaggerSchemaUI "swagger-ui" "swagger.json" :<|> Raw

dokument :: Swagger
dokument = toSwagger (Proxy :: Proxy API)

type API =
  "zdrowie" :> Get '[JSON] String
    :<|> "login" :> ReqBody '[JSON] Poswiadczenia :> Post '[JSON] Odpowiedz
    :<|> "ja" :> Header "Authorization" String :> Get '[JSON] JaOdpowiedz
    :<|> "zamowienie" :> Header "Authorization" String :> ReqBody '[JSON] Zamowienie :> Post '[JSON] Kierowca
    :<|> "rejestracja" :> ReqBody '[JSON] Poswiadczenia :> Post '[JSON] Odpowiedz
    :<|> "wyloguj" :> Header "Authorization" String :> Post '[JSON] String
    :<|> "kierowcy" :> Get '[JSON] [Kierowca]
    :<|> "komentarze" :>  Header "Authorization" String :> ReqBody '[JSON] KomentarzReq :> Post '[JSON] [Komentarz]
    :<|> "wystawkomentarz" :> Header "Authorization"  String :> ReqBody '[JSON] Komentarz :> Post '[JSON] String
    :<|> "mojeprzejazdy" :> Header "Authorization" String :> Get '[JSON] [Przejazd]
serwer :: R.Connection -> MVar (M.Map String String) -> MVar (M.Map String Kierowca) ->  Pool Connection -> Server FullAPI
serwer rconn mvprzejazdy mvkierowcy pool = (zdrowie :<|> login rconn pool:<|> ja rconn mvprzejazdy mvkierowcy  :<|> zamowienie rconn mvprzejazdy mvkierowcy pool:<|> rejestracja rconn pool:<|> wyloguj rconn:<|> kierowcy mvkierowcy :<|> komentarzedlakierowcy rconn pool:<|> dodajKomentarz rconn pool:<|> mojeZamowienia rconn pool) :<|> swaggerSchemaUIServer dokument :<|> serveDirectoryFileServer "frontend/public"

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
  run 8080 (loggerMiddleware trustedProxy (limiterIP trustedProxy mvlimiter (serve (Proxy :: Proxy FullAPI) (serwer redisConn przejazdy mvkierowcy pool))))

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



sprawdzCooldown :: MVar (M.Map String (UTCTime,Int)) -> String -> Int -> NominalDiffTime -> IO Bool
sprawdzCooldown mv klucz prog czasokna = do
    teraz <- getCurrentTime 
    mapa <- readMVar mv
    case M.lookup klucz mapa of
        Nothing -> do
                  modifyMVar_ mv (\mapa -> pure (M.insert klucz (teraz ,1) mapa ))
                  return True
        (Just (czas,ilosc)) -> do 
                  if (diffUTCTime teraz czas) > czasokna
                    then do
                      modifyMVar_ mv (\mapa -> pure (M.insert klucz (teraz ,1) mapa ))
                      return True
                  else 
                    if ilosc >= prog
                      then return False
                    else do
                      modifyMVar_ mv (\mapa -> pure (M.insert klucz (teraz ,ilosc + 1) mapa ))
                      return True
                        

limiterIP :: Bool -> MVar (M.Map String (UTCTime,Int)) -> Middleware
limiterIP trustedProxy mv app req respond =
 if pathInfo req `elem` [["login"], ["rejestracja"], ["wystawkomentarz"], ["zamowienie"]]
  then do 
        let ip = case if trustedProxy then lookup "X-Forwarded-For" (requestHeaders req) else Nothing of
                   Just xff -> BS8.unpack (BS8.dropWhile isSpace (last (BS8.split ',' xff)))
                   Nothing  -> takeWhile (/= ':') (show (remoteHost req))
        dozwolone <- sprawdzCooldown mv ip 5 10
        if dozwolone
          then app req respond
          else respond (responseLBS status429 [] "Za duzo zapytan")
      else app req respond

loggerMiddleware :: Bool -> Middleware
loggerMiddleware trustedProxy app req respond = app req $ \res -> do
  let code = statusCode (responseStatus res)
      path = pathInfo req
      ip = case if trustedProxy then lookup "X-Forwarded-For" (requestHeaders req) else Nothing of
             Just xff -> BS8.unpack (BS8.dropWhile isSpace (last (BS8.split ',' xff)))
             Nothing  -> takeWhile (/= ':') (show (remoteHost req))
  when (code >= 400) $ do
    teraz <- getCurrentTime
    let tag
          | path == ["login"] && code `elem` [400, 401, 403] = "AUTH_FAILED"
          | code >= 500                                      = "APP_ERROR"
          | otherwise                                        = "HTTP_ERROR"
    putStrLn $ show teraz ++ " [" ++ tag ++ "] status=" ++ show code
      ++ " method=" ++ BS8.unpack (requestMethod req)
      ++ " path=/" ++ T.unpack (T.intercalate "/" path)
      ++ " ip=" ++ ip
    hFlush stdout
  respond res
