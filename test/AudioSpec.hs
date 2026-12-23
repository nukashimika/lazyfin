module AudioSpec (spec) where

import Control.Concurrent
import Control.Monad
import Data.ByteString qualified as BS
import Data.IORef
import GHC.Clock (getMonotonicTime)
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
        pcmLost = note "lost",
        pcmFound = note "found",
        pcmMissing = note . ("missing " <>) . show
      }

spec :: Spec
spec = describe "Playback.Audio" $ do
  it "clamps the device's channel count" $
    map clampChannels [0, 1, 6, 12] `shouldBe` [2, 1, 6, 8]

  it "adds queue, buffer and delay, never below zero" $ do
    latencyOf 0.2 0.02 0.1 `shouldBe` (0.2 + 0.02 + 0.1)
    latencyOf 0.1 0 (-0.5) `shouldBe` 0
    -- The server's figure covers the device buffer.
    (uncounted 0 0.02, uncounted 0.05 0.02) `shouldBe` (0.02, 0)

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
    readIORef calls `shouldReturn` ["missing True", "lost"]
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

  it "takes an empty list or only the dummy output for no device" $ do
    nothingAudible [] `shouldBe` True
    nothingAudible [Just "Dummy Output"] `shouldBe` True
    nothingAudible [Just "Dummy Output", Just "Speakers"] `shouldBe` False

  it "tries a failed output again until it opens" $ do
    calls <- newIORef []
    src <- source 24000 calls
    tries <- newIORef (0 :: Int)
    let open :: (Device -> IO a) -> IO a
        open use = do
          n <- atomicModifyIORef' tries (\k -> (k + 1, k))
          when (n < 2) $ ioError (userError "No sound output")
          nullSink >>= use
    timeout 10000000 (runAudioWith open 0 src) `shouldReturn` Just ()
    seen <- filter ((/= "heard") . take 5) . reverse <$> readIORef calls
    seen `shouldBe` ["lost", "missing True", "lost", "found", "missing False", "drained"]

  it "warns while the device list is empty, and keeps playing into it" $ do
    calls <- newIORef []
    src <- source 144000 calls
    gone <- newIORef True
    _ <- forkIO $ threadDelay 500000 >> writeIORef gone False
    let open :: (Device -> IO a) -> IO a
        open use = nullSink >>= \sink -> use sink {sinkMissing = readIORef gone}
    timeout 10000000 (runAudioWith open 0 src) `shouldReturn` Just ()
    seen <- filter ((/= "heard") . take 5) . reverse <$> readIORef calls
    seen `shouldBe` ["missing True", "missing False", "drained"]

  it "keeps warning after a stall until the new output takes data" $ do
    calls <- newIORef []
    src <- source 4800000 calls
    since <- newIORef Nothing
    let stuck = do
          sink <- nullSink
          held <- newIORef 0
          pure
            sink
              { sinkPut = \bytes -> True <$ modifyIORef' held (+ fromIntegral (BS.length bytes) / (48000 * 8)),
                sinkQueued = Just <$> readIORef held
              }
        open :: (Device -> IO a) -> IO a
        open use = stuck >>= use
        ending =
          src
            { pcmFound = pcmFound src >> getMonotonicTime >>= writeIORef since . Just,
              pcmRead = \c n -> do
                now <- getMonotonicTime
                readIORef since >>= \case
                  Just at | now - at > 1.5 -> pure Nothing
                  _ -> pcmRead src c n
            }
    timeout 15000000 (runAudioWith open 0 ending) `shouldReturn` Just ()
    seen <- reverse <$> readIORef calls
    seen `shouldBe` ["lost", "missing True", "found"]

  it "reopens at once, losing nothing, when the devices change" $ do
    calls <- newIORef []
    src <- source 144000 calls
    opened <- newIORef (0 :: Int)
    changed <- newIORef False
    _ <- forkIO $ threadDelay 500000 >> writeIORef changed True
    let open :: (Device -> IO a) -> IO a
        open use = do
          modifyIORef' opened (+ 1)
          sink <- nullSink
          use sink {sinkChanged = atomicModifyIORef' changed (False,)}
    timeout 10000000 (runAudioWith open 0 src) `shouldReturn` Just ()
    readIORef opened `shouldReturn` 2
    seen <- filter ((/= "heard") . take 5) . reverse <$> readIORef calls
    seen `shouldBe` ["drained"]

  it "adds the delay the sound server reports, and only a plausible one" $ do
    let horizonOf answer = do
          horizons <- newIORef []
          src <- source 48000 =<< newIORef []
          let listening = src {pcmHeard = \_ _ _ horizon -> modifyIORef' horizons (horizon :)}
              open :: (Device -> IO a) -> IO a
              open use = nullSink >>= \sink -> use sink {sinkServerDelay = pure answer}
          timeout 5000000 (runAudioWith open 0 listening) `shouldReturn` Just ()
          maximum <$> readIORef horizons
    horizonOf 0.5 >>= (`shouldSatisfy` (> 0.55))
    forM_ [0 / 0, -0.5, 60] $ \answer ->
      horizonOf answer >>= (`shouldSatisfy` (\h -> h > 0 && h < 0.45))
