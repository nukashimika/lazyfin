{- | Sound output: pulls PCM from the engine and feeds SDL3 (ARCHITECTURE.md,
"Sound output"). Nothing here writes to the terminal.
-}
module Playback.Audio
  ( AudioOutput (..),
    Pcm (..),
    PcmSource (..),
    runAudio,

    -- * Pure decisions
    clampChannels,
    latencyOf,
    clockReport,
    streamGain,
    hung,
  )
where

import Control.Concurrent
import Control.Exception
import Control.Monad
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.IORef
import GHC.Clock (getMonotonicTime)
import SDL3
import System.Timeout (timeout)

import Playback.SDL (withSubSystem)

-- | What @lf_pcm_read@ reports with each chunk.
data Pcm = Pcm
  { -- | A change means: drop everything queued.
    pcmSerial :: !Word,
    pcmPaused :: !Bool,
    -- | 0 .. 100
    pcmVolume :: !Int,
    pcmMuted :: !Bool,
    -- | Every sample of this serial has been handed out.
    pcmEof :: !Bool,
    -- | Tempo the samples were made at.
    pcmSpeed :: !Double,
    -- | Media time after the last sample handed out.
    pcmEnd :: !Double
  }

data PcmSource = PcmSource
  { -- | Channels and the most frames wanted (may be 0, to learn of a pause or
    -- seek while enough is queued). F32 samples. Nothing: playback is over.
    pcmRead :: Int -> Int -> IO (Maybe (Pcm, ByteString)),
    -- | Serial, position heard now, speed, seconds it may advance.
    pcmHeard :: Word -> Double -> Double -> Double -> IO (),
    pcmDrained :: Word -> IO (),
    pcmLost :: IO ()
  }

data AudioOutput = SdlOutput | NullOutput

-- | One open output. 'sinkQueued' is in seconds; Nothing means it has failed.
data Sink = Sink
  { sinkChannels :: Int,
    -- | Seconds of the device's own buffer.
    sinkBuffer :: Double,
    sinkPut :: ByteString -> IO Bool,
    sinkQueued :: IO (Maybe Double),
    sinkClear :: IO (),
    sinkFlush :: IO (),
    sinkPause :: Bool -> IO (),
    sinkGain :: Float -> IO ()
  }

rate, chunkFrames :: Int
rate = 48000
chunkFrames = 4800

-- | Seconds kept queued; the longest the output may take no data, or the worker
-- may not come round.
target, stallLimit :: Double
target = 0.2
stallLimit = 5

clampChannels :: Int -> Int
clampChannels n
  | n < 1 = 2
  | otherwise = min 8 n

-- | Seconds from handing over a sample to hearing it.
latencyOf :: Double {- queued -} -> Double {- device buffer -} -> Double {- delay -} -> Double
latencyOf queued buffer delay = max 0 (queued + buffer + delay)

-- | Position and horizon to report, if the device has taken data since the
-- queue was last seen holding @before@ seconds. An unchanged reading repeated
-- would hold the clock still.
clockReport :: Double {- before -} -> Double {- now -} -> Double {- latency -} -> Pcm -> Maybe (Double, Double)
clockReport before queued latency pcm
  | pcmPaused pcm || queued >= before = Nothing
  | otherwise = Just (pcmEnd pcm - latency * pcmSpeed pcm, latency + 0.1)

streamGain :: Int -> Bool -> Float
streamGain volume muted
  | muted = 0
  | otherwise = (fromIntegral (max 0 (min 100 volume)) / 100) ^ (3 :: Int)

hung :: Double {- now -} -> Double {- last sign of life -} -> Bool
hung now beat = now - beat > stallLimit

{- | Play until 'pcmRead' gives Nothing. The output runs on its own thread: a
sound server may block any call for good, and then the source is still read (so
video plays on) while that thread is left behind, to release what it holds if it
ever returns.
-}
runAudio :: AudioOutput -> Double {- delay, s -} -> PcmSource -> IO ()
runAudio output delay source = do
  beat <- newIORef =<< getMonotonicTime
  abandoned <- newIORef False
  done <- newEmptyMVar
  let alive = not <$> readIORef abandoned
      touch = getMonotonicTime >>= writeIORef beat
      -- No output: the engine discards at playback pace.
      discard keep = do
        more <- keep
        when more $
          pcmRead source 2 chunkFrames >>= mapM_ (\_ -> threadDelay 10000 >> discard keep)
      lose keep = pcmLost source >> discard keep
      -- The worker's view of the source: inert once it is abandoned, so a call
      -- that returns late cannot read, set the clock or end playback.
      ifOurs none act = alive >>= \ours -> if ours then act else pure none
      own =
        PcmSource
          { pcmRead = \channels wanted -> ifOurs Nothing (pcmRead source channels wanted),
            pcmHeard = \serial pts speed horizon -> ifOurs () (pcmHeard source serial pts speed horizon),
            pcmDrained = ifOurs () . pcmDrained source,
            pcmLost = ifOurs () (pcmLost source)
          }
      worker = do
        lost <- try (withOutput output (\sink -> feed sink delay own (touch >> alive)))
        ours <- alive
        -- The output is released by now; a failure to open or use it ends here.
        when (ours && either (\(_ :: IOException) -> True) id lost) $
          lose (touch >> alive)
      watch =
        timeout 200000 (readMVar done) >>= \case
          Just (Right ()) -> pure ()
          Just (Left (e :: SomeException)) -> throwIO e
          Nothing -> do
            stale <- hung <$> getMonotonicTime <*> readIORef beat
            if stale
              then writeIORef abandoned True >> lose (pure True)
              else watch
  -- Never killed: that would wait for a call that may not return.
  _ <- forkIOWithUnmask $ \unmask -> try (unmask worker) >>= putMVar done
  watch `finally` writeIORef abandoned True

-- | True: the output failed. False: playback is over, or @keep@ said to leave.
feed :: Sink -> Double -> PcmSource -> IO Bool -> IO Bool
feed sink delay source keep = do
  start <- getMonotonicTime
  go (Stream Nothing 0 True Nothing start NotDrained)
  where
    go st = do
      more <- keep
      if not more
        then pure False
        else
          sinkQueued sink >>= \case
            Nothing -> pure True
            Just queued -> do
              let room = max 0 (min chunkFrames (ceiling ((target - queued) * fromIntegral rate)))
              pcmRead source (sinkChannels sink) room >>= \case
                Nothing -> pure False
                Just chunk -> step st queued chunk

    step st queued (pcm, samples) = do
      let fresh = stSerial st /= Just (pcmSerial pcm)
          paused = pcmPaused pcm
          gain = streamGain (pcmVolume pcm) (pcmMuted pcm)
      when fresh $ sinkClear sink
      when (stGain st /= Just gain) $ sinkGain sink gain
      when (paused /= stPaused st) $ sinkPause sink paused
      ok <- if BS.null samples then pure True else sinkPut sink samples
      after <- sinkQueued sink
      now <- getMonotonicTime
      case after of
        Just total | ok -> do
          -- What was there before the put, against what was there last time.
          let before = if fresh then 0 else stQueued st
              seen = if fresh then 0 else queued
              latency = latencyOf total (sinkBuffer sink) delay
              taken = seen < before
              waiting = not paused && total > 0 && not taken
          forM_ (clockReport before seen latency pcm) $ \(pts, horizon) ->
            pcmHeard source (pcmSerial pcm) pts (pcmSpeed pcm) horizon
          drain <- draining now total (latencyOf 0 (sinkBuffer sink) delay) pcm (if fresh then NotDrained else stDrain st)
          let since = if waiting then stSince st else now
          if now - since > stallLimit
            then pure True
            else do
              -- Filling up: go round again at once.
              when (BS.null samples || total >= target) $ threadDelay 10000
              go (Stream (Just (pcmSerial pcm)) total paused (Just gain) since drain)
        _ -> pure True

    -- At the end: flush, let the queue empty, then one latency, then say so.
    draining now total latency pcm drain
      | not (pcmEof pcm) = pure NotDrained
      | otherwise = case drain of
          NotDrained -> sinkFlush sink >> pure Flushed
          Flushed
            | not (pcmPaused pcm), total <= 0 -> pure (Emptied (now + latency))
          Emptied at
            | pcmPaused pcm -> pure Flushed
            | now >= at -> pcmDrained source (pcmSerial pcm) >> pure Drained
          unchanged -> pure unchanged

data Stream = Stream
  { stSerial :: Maybe Word,
    -- | Queued seconds after the last put.
    stQueued :: Double,
    stPaused :: Bool,
    stGain :: Maybe Float,
    -- | Since when data has been waiting and none taken.
    stSince :: Double,
    stDrain :: Drain
  }

data Drain = NotDrained | Flushed | Emptied Double | Drained

withOutput :: AudioOutput -> (Sink -> IO a) -> IO a
withOutput NullOutput use = nullSink >>= use
withOutput SdlOutput use = withSubSystem SDL_INIT_AUDIO $ do
  channels <- maybe 2 (clampChannels . audioChannels . fst) <$> sdlGetAudioDeviceFormat SDL_AUDIO_DEVICE_DEFAULT_PLAYBACK
  let spec = SDLAudioSpec SDL_AUDIO_F32 channels rate
      open =
        sdlOpenAudioDeviceStream SDL_AUDIO_DEVICE_DEFAULT_PLAYBACK (Just spec) Nothing
          >>= maybe (ioError (userError "No sound output")) pure
  bracket open sdlDestroyAudioStream $ \stream -> do
    device <- sdlGetAudioStreamDevice stream
    format <- maybe (pure Nothing) sdlGetAudioDeviceFormat device
    let buffer = case format of
          Just (actual, Just frames) | audioFreq actual > 0 -> fromIntegral frames / fromIntegral (audioFreq actual)
          _ -> 0
        bytesPerSecond = fromIntegral (rate * channels * 4)
    use
      Sink
        { sinkChannels = channels,
          sinkBuffer = buffer,
          sinkPut = sdlPutAudioStreamData stream,
          sinkQueued = fmap ((/ bytesPerSecond) . fromIntegral) <$> sdlGetAudioStreamQueued stream,
          sinkClear = void (sdlClearAudioStream stream),
          sinkFlush = void (sdlFlushAudioStream stream),
          sinkPause = \p -> void ((if p then sdlPauseAudioStreamDevice else sdlResumeAudioStreamDevice) stream),
          sinkGain = void . sdlSetAudioStreamGain stream
        }

-- | No device: a queue that empties in real time. Starts paused, like SDL's.
nullSink :: IO Sink
nullSink = do
  start <- getMonotonicTime
  state <- newIORef (0, start, True)
  let settle change = do
        now <- getMonotonicTime
        atomicModifyIORef' state $ \(queued, at, paused) ->
          let left = if paused then queued else max 0 (queued - (now - at))
              (queued', paused') = change (left, paused)
           in ((queued', now, paused'), queued')
      seconds bytes = fromIntegral (BS.length bytes) / fromIntegral (rate * 2 * 4)
  pure
    Sink
      { sinkChannels = 2,
        sinkBuffer = 0,
        sinkPut = \bytes -> True <$ settle (\(q, p) -> (q + seconds bytes, p)),
        sinkQueued = Just <$> settle id,
        sinkClear = void (settle (\(_, p) -> (0, p))),
        sinkFlush = pure (),
        sinkPause = \p -> void (settle (\(q, _) -> (q, p))),
        sinkGain = \_ -> pure ()
      }
