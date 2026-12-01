module Main where

import Cars (cityQuad, inPolygon)
import System.Exit (exitFailure, exitSuccess)

main :: IO ()
main = do
  let rynekWroclaw = (51.1099, 17.0326)
  let pozaMiastem = (52.2297, 21.0122)
  if inPolygon cityQuad rynekWroclaw && not (inPolygon cityQuad pozaMiastem)
    then do
      putStrLn "OK: testy jednostkowe inPolygon (granice Wroclawia) zaliczone."
      exitSuccess
    else do
      putStrLn "BLAD: nieprawidlowa weryfikacja granic miasta!"
      exitFailure
