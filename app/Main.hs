module Main (main) where

import Control.Concurrent (forkFinally, forkIO, myThreadId, newEmptyMVar, putMVar, readMVar)
import Control.Exception (finally, throwTo)
import Control.Monad (forM_, unless, void, when)
import Data.IORef (atomicModifyIORef', newIORef)
import Data.Maybe (isJust, isNothing)
import System.Environment (getArgs, lookupEnv)
import System.Exit (ExitCode (ExitFailure), die)
import System.Posix.Signals (Handler (Catch), installHandler, sigHUP, sigTERM)

import Core.Types
import Jellyfin.Client (newBackend)
import Jellyfin.Mock (mockBackend)
import Playback.Mock (startMock)
import Playback.Mpv
import Playback.Native
import Playback.Window (windowed)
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
  -- The native engine is opt-in until it is accepted.
  native <- (== Just "native") <$> lookupEnv "LAZYFIN_ENGINE"
  hardware <- (/= Just "no") <$> lookupEnv "LAZYFIN_HWDEC"
  silent <- (== Just "null") <$> lookupEnv "LAZYFIN_AUDIO" -- tests: no sound server
  let inside = if window then Nothing else screen
      sink s = VideoOut (Graphics.videoArgs s) (Graphics.showFrame s) (Graphics.endVideo s)
      mpv = startMpvWith defaultMpvConfig{extraArgs = extra, videoOut = sink <$> inside}
      pictures s =
        Sink
          (Graphics.videoBox s)
          (\(Poster w h rgb) -> Graphics.showPixels s (w, h) rgb)
          (Graphics.endVideo s)
      own output = startNativeWith defaultNativeConfig{sink = output, hardwareDecode = hardware, nullAudio = silent}
      engine request
        | not native = mpv request
        -- Music needs no window, and has no picture anywhere else either.
        | window && not (playAudioOnly request) = windowed (own . Just) request
        | otherwise = own (pictures <$> inside) request
      -- Never open a window unasked: without graphics only sound plays.
      player request
        | window || playAudioOnly request || isJust inside = engine request
        | otherwise = refuse request
  -- While the menus are up, so the first film does not wait for the card.
  when (native && hardware && isJust inside) . void $ forkIO prepareGpu
  backend <- if demo then mockBackend else newBackend
  main' <- myThreadId
  -- A closing terminal can send both; only the first may interrupt, or cleanup would be cut short.
  leaving <- newIORef False
  let leave = do
        already <- atomicModifyIORef' leaving (True,)
        unless already (throwTo main' (ExitFailure 143))
  forM_ [sigTERM, sigHUP] $ \signal -> installHandler signal (Catch leave) Nothing
  runUI screen (isJust inside) backend (if demo && isNothing inside && not window then startMock else player)
    `finally` forM_ screen Graphics.release
  where
    refuse :: StartPlayer
    refuse _ emit = do
      done <- newEmptyMVar
      void $
        forkFinally
          (emit (Ended (Failed "No video here: use Ghostty, kitty or --window")))
          (\_ -> putMVar done ())
      pure (Player (\_ -> pure ()) (readMVar done))
