{-# OPTIONS_GHC -Wno-missing-fields #-} -- the stub Backend fills only what is used
module SessionSpec (spec) where

import Control.Concurrent (threadDelay)
import Control.Monad (when)
import Data.IORef
import Test.Hspec

import Core.Session
import Core.Types

spec :: Spec
spec = describe "playItem" $ do
  it "reports start, pause, unpaused progress and the final position" $
    run (map (`at` False) [0, 1] ++ [at 2 True] ++ map (`at` False) [3, 5 .. 13])
      `shouldReturn` [(ReportStarted, 0), (ReportProgress, 2), (ReportProgress, 3), (ReportProgress, 13), (ReportStopped, 13)]
  it "reports a short seek at once" $
    run [at 0 False, at 1 False, at 6 False]
      `shouldReturn` [(ReportStarted, 0), (ReportProgress, 6), (ReportStopped, 6)]
  it "keeps reporting while the player is silent" $ do
    reports <- runFor 100_000 [at 0 True]
    length (filter ((== ReportProgress) . fst) reports) `shouldSatisfy` (>= 2)
  it "has sent the final report before the caller hears Ended" $ do
    seen <- newIORef []
    reports <- runNotify (\reports -> \case
      Ended _ -> readIORef reports >>= writeIORef seen
      _ -> pure ()) 0 [at 0 False]
    readIORef seen `shouldReturn` reports
  it "only releases the session when playback never started" $ do
    run [] `shouldReturn` [(ReportFailed, 0)]
    runEnding (Failed "no route") [] `shouldReturn` [(ReportFailed, 0)]
  it "keeps the place when playback fails part way" $
    runEnding (Failed "connection lost") [at 0 False, at 7 False]
      `shouldReturn` [(ReportStarted, 0), (ReportProgress, 7), (ReportStopped, 7)]
  it "drops progress still queued when playback ends, so the final report is not held up" $ do
    let slowStart state = when (state == ReportStarted) (threadDelay 1_100_000)
    runWith slowStart (\_ _ -> pure ()) Stopped 0 [at 0 False, at 1 True, at 2 False, at 3 True]
      `shouldReturn` [(ReportStarted, 0), (ReportStopped, 3)]
  where
    at position paused = PlayerStatus position Nothing paused [] 1 100 Nothing

    run = runFor 0

    runEnding reason = runWith (\_ -> pure ()) (\_ _ -> pure ()) reason 0

    -- | @silence@: microseconds the player stays quiet before ending.
    runFor = runNotify (\_ _ -> pure ())

    runNotify onEvent = runWith (\_ -> pure ()) onEvent Stopped

    -- | @slow@ runs before each report is recorded.
    runWith slow onEvent reason silence statuses = do
      reports <- newIORef []
      let reporter state status = slow state >> modifyIORef reports (++ [(state, statusPosition status)])
          request = PlayRequest "url" (Secret "h") 0 "t" [] DirectPlay [] Nothing Nothing 1 False 0
          backend = stub{preparePlayback = \_ _ -> pure (Right (request, reporter))}
          start _ emit = do
            mapM_ (emit . Status) statuses
            threadDelay silence
            _ <- emit (Ended reason)
            pure (Player (\_ -> pure ()) (pure ()))
      Right player <- playItemEvery 20_000 backend start (error "unused item") defaultOptions (onEvent reports)
      playerWait player
      readIORef reports

    -- only preparePlayback is used
    stub = Backend{}
