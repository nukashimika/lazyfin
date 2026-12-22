module Main (main) where

import Control.Concurrent (forkFinally, myThreadId, newEmptyMVar, putMVar, readMVar)
import Control.Exception (finally, throwTo)
import Control.Monad (forM_, void)
import Data.Maybe (isJust, isNothing)
import System.Environment (getArgs, lookupEnv)
import System.Exit (ExitCode (ExitFailure), die)
import System.Posix.Signals (Handler (Catch), installHandler, sigHUP, sigTERM)

import Core.Types
import Jellyfin.Client (newBackend)
import Jellyfin.Mock (mockBackend)
import Playback.Mock (startMock)
import Playback.Mpv
import qualified Terminal.Graphics as Graphics
import UI.App (runUI)

main :: IO ()
main = do
  args <- getArgs
  let demo = "--demo" `elem` args
      window = "--window" `elem` args
  if all (`elem` ["--demo", "--window"]) args then pure () else die "usage: lazyfin [--demo] [--window]"
  screen <- Graphics.detect >>= traverse Graphics.newScreen
  extra <- maybe [] words <$> lookupEnv "LAZYFIN_MPV_ARGS"
  let inside = if window then Nothing else screen
      sink s = VideoOut (Graphics.videoArgs s) (Graphics.showFrame s) (Graphics.endVideo s)
      mpv = startMpvWith defaultMpvConfig{extraArgs = extra, videoOut = sink <$> inside}
      -- Never open a window unasked: without graphics only sound plays.
      player request
        | window || playAudioOnly request || isJust inside = mpv request
        | otherwise = refuse request
  backend <- if demo then mockBackend else newBackend
  main' <- myThreadId
  forM_ [sigTERM, sigHUP] $ \signal ->
    installHandler signal (Catch (throwTo main' (ExitFailure 143))) Nothing
  runUI screen (isJust inside) backend (if demo && isNothing inside && not window then startMock else player)
    `finally` forM_ screen Graphics.release
  where
    refuse :: StartPlayer
    refuse _ emit = do
      done <- newEmptyMVar
      void $
        forkFinally
          (emit (Ended (Failed "This terminal cannot show video. Use Ghostty or kitty, or run lazyfin --window")))
          (\_ -> putMVar done ())
      pure (Player (\_ -> pure ()) (readMVar done))
