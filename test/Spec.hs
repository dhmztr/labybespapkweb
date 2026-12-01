module Main where

import Cars (cityQuad, inPolygon)
import System.Exit (exitFailure, exitSuccess)

main :: IO ()
main = do
  let poludnieWroclaw = (51.08, 17.03)
  let polnocWroclaw = (51.15, 17.05)
  let pozaMiastem = (52.2297, 21.0122)
  if inPolygon cityQuad poludnieWroclaw
    && inPolygon cityQuad polnocWroclaw
    && not (inPolygon cityQuad pozaMiastem)
    then do
      putStrLn "OK: testy jednostkowe inPolygon (granice Wroclawia) zaliczone."
      exitSuccess
    else do
      putStrLn "BLAD: nieprawidlowa weryfikacja granic miasta!"
      exitFailure
