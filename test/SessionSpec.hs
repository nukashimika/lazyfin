{-# OPTIONS_GHC -Wno-missing-fields #-} -- the stub Backend fills only what is used
module SessionSpec (spec) where

import Control.Concurrent (threadDelay)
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
  it "only releases the session when playback never started" $
    run [] `shouldReturn` [(ReportFailed, 0)]
  where
    at position paused = PlayerStatus position Nothing paused [] 1 100 Nothing

    run = runFor 0

    -- | @silence@: microseconds the player stays quiet before ending.
    runFor = runNotify (\_ _ -> pure ())

    runNotify onEvent silence statuses = do
      reports <- newIORef []
      let reporter state status = modifyIORef reports (++ [(state, statusPosition status)])
          request = PlayRequest "url" (Secret "h") 0 "t" [] DirectPlay [] Nothing Nothing 1 False 0
          backend = stub{preparePlayback = \_ _ -> pure (Right (request, reporter))}
          start _ emit = do
            mapM_ (emit . Status) statuses
            threadDelay silence
            _ <- emit (Ended Stopped)
            pure (Player (\_ -> pure ()) (pure ()))
      Right player <- playItemEvery 20_000 backend start (error "unused item") defaultOptions (onEvent reports)
      playerWait player
      readIORef reports

    -- only preparePlayback is used
    stub = Backend{}
