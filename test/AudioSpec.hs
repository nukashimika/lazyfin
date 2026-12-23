module AudioSpec (spec) where

import Control.Concurrent
import Control.Monad
import Data.ByteString qualified as BS
import Data.IORef
import System.Timeout (timeout)
import Test.Hspec

import Playback.Audio

pcm :: Pcm
pcm = Pcm 1 False 100 False False 1.5 10

-- | Stereo source of @frames@ frames that records what it is told.
source :: Int -> IORef [String] -> IO PcmSource
source frames calls = do
  left <- newIORef frames
  finished <- newIORef False
  let note c = modifyIORef' calls (c :)
  pure
    PcmSource
      { pcmRead = \channels wanted -> do
          over <- readIORef finished
          if over
            then pure Nothing
            else do
              n <- atomicModifyIORef' left (\l -> let n = min l wanted in (l - n, n))
              rest <- readIORef left
              let end = fromIntegral (frames - rest) / 48000
              pure (Just (pcm {pcmEof = rest == 0, pcmSpeed = 1, pcmEnd = end}, BS.replicate (n * channels * 4) 0)),
        pcmHeard = \_ pts _ horizon -> note ("heard " <> show (pts >= -0.1 && horizon > 0)),
        pcmDrained = \_ -> note "drained" >> writeIORef finished True,
        pcmLost = note "lost"
      }

spec :: Spec
spec = describe "Playback.Audio" $ do
  it "clamps the device's channel count" $
    map clampChannels [0, 1, 6, 12] `shouldBe` [2, 1, 6, 8]

  it "adds queue, buffer and delay, never below zero" $ do
    latencyOf 0.2 0.02 0.1 `shouldBe` (0.2 + 0.02 + 0.1)
    latencyOf 0.1 0 (-0.5) `shouldBe` 0

  it "reports only what the device has moved on, and not while paused" $ do
    clockReport 0.2 0.18 0.2 pcm `shouldBe` Just (10 - 0.2 * 1.5, 0.2 + 0.1)
    clockReport 0.2 0.2 0.2 pcm `shouldBe` Nothing
    clockReport 0.2 0.18 0.2 pcm {pcmPaused = True} `shouldBe` Nothing

  it "uses a cubic volume, silent when muted" $
    map (uncurry streamGain) [(100, False), (50, False), (100, True)] `shouldBe` [1, 0.125, 0]

  it "gives up on five silent seconds" $ do
    hung 4.9 0 `shouldBe` False
    hung 5.1 0 `shouldBe` True

  it "plays everything, reports it and says when it has been heard" $ do
    calls <- newIORef []
    src <- source 24000 calls
    timeout 3000000 (runAudio NullOutput 0 src) `shouldReturn` Just ()
    seen <- reverse <$> readIORef calls
    seen `shouldContain` ["heard True"]
    seen `shouldNotContain` ["heard False"]
    seen `shouldNotContain` ["lost"]
    last seen `shouldBe` "drained"

  it "keeps reading when the output thread hangs" $ do
    calls <- newIORef []
    src <- source 24000 calls
    stuck <- newEmptyMVar :: IO (MVar ())
    first <- newIORef True
    reads' <- newIORef (0 :: Int)
    let hanging =
          src
            { pcmRead = \c n -> do
                isFirst <- atomicModifyIORef' first (False,)
                when isFirst $ takeMVar stuck
                count <- atomicModifyIORef' reads' (\k -> (k + 1, k))
                if count < 3 then pcmRead src c n else pure Nothing
            }
    timeout 8000000 (runAudio NullOutput 0 hanging) `shouldReturn` Just ()
    readIORef calls `shouldReturn` ["lost"]
    readIORef reads' `shouldReturn` 4
    putMVar stuck ()

  it "lets an abandoned thread touch nothing when its call returns" $ do
    calls <- newIORef []
    src <- source 480000 calls
    release <- newEmptyMVar :: IO (MVar ())
    reads' <- newIORef (0 :: Int)
    let late =
          src
            { pcmRead = \c n -> do
                count <- atomicModifyIORef' reads' (\k -> (k + 1, k))
                case compare count 2 of
                  LT -> pcmRead src c n
                  -- A chunk that would be reported, once the queue has moved.
                  EQ -> threadDelay 20000 >> readMVar release >> pcmRead src c n
                  GT -> pure Nothing
            }
    timeout 8000000 (runAudio NullOutput 0 late) `shouldReturn` Just ()
    told <- readIORef calls
    putMVar release ()
    threadDelay 200000
    readIORef calls `shouldReturn` told
    readIORef reads' `shouldReturn` 4
