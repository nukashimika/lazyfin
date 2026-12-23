{- | Drives the native engine and the real SDL3 output for device.py and
multichannel.py. Commands on stdin (pause, resume, seek N, quit), events on
stdout, one per line. Run only against their private sound server.
-}
module Main (main) where

import Control.Concurrent
import Control.Monad
import Data.String (fromString)
import Data.Time.Clock.POSIX (getPOSIXTime)
import System.Environment (getArgs)
import System.IO

import Core.Types
import Playback.Native

main :: IO ()
main = do
  [file] <- getArgs
  hSetBuffering stdout LineBuffering
  over <- newEmptyMVar
  let request = PlayRequest (fromString file) (Secret "") 0 "test" [] DirectPlay [] Nothing Nothing 1 True 0
      say line = do
        now <- getPOSIXTime
        putStrLn (show (realToFrac now :: Double) <> " " <> line)
  player <- startNativeWith defaultNativeConfig {nullAudio = False} request $ \case
    Status s -> say ("status " <> show (statusPosition s) <> " " <> show (statusPaused s))
    AudioMissing missing -> say ("missing " <> show missing)
    SubtitleShown _ -> pure ()
    Ended reason -> say ("ended " <> show reason) >> putMVar over ()
  -- Before anything sounds: the caller resumes once it has seen where the stream is.
  playerCommand player (SetPaused True)
  _ <- forkIO . forever $ do
    command <- words <$> getLine
    case command of
      ["pause"] -> playerCommand player (SetPaused True)
      ["resume"] -> playerCommand player (SetPaused False)
      ["seek", n] -> playerCommand player (SeekTo (read n))
      _ -> playerCommand player Quit
  takeMVar over
  playerWait player
