module Main where

import Cars (cityQuad, inPolygon)
import System.Exit (exitFailure, exitSuccess)

main :: IO ()
main = do
  let southWroclaw = (51.08, 17.03)
  let northWroclaw = (51.15, 17.05)
  let outsideCity = (52.2297, 21.0122)
  if inPolygon cityQuad southWroclaw
    && inPolygon cityQuad northWroclaw
    && not (inPolygon cityQuad outsideCity)
    then do
      putStrLn "OK: unit tests for inPolygon (Wroclaw city boundaries) passed."
      exitSuccess
    else do
      putStrLn "FAIL: invalid city boundary check!"
      exitFailure
