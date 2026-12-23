{-# LANGUAGE MultiWayIf #-}

{- | Sound output: pulls PCM from the engine and feeds SDL3 (ARCHITECTURE.md,
"Sound output"). Nothing here writes to the terminal.
-}
module Playback.Audio
  ( AudioOutput (..),
    Pcm (..),
    PcmSource (..),
    runAudio,

    -- * The loop over any output (tests)
    Device (..),
    nullSink,
    runAudioWith,

    -- * Pure decisions
    clampChannels,
    latencyOf,
    uncounted,
    clockReport,
    streamGain,
    hung,
    nothingAudible,
  )
where

import Control.Concurrent
import Control.Exception
import Control.Monad
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.IORef
import Data.List (sort)
import Foreign.C.Types (CDouble (..))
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
    -- | No sound is possible until 'pcmFound'; reads discard.
    pcmLost :: IO (),
    pcmFound :: IO (),
    -- | Whether there is no audio device, for the warning. Says nothing to the engine.
    pcmMissing :: Bool -> IO ()
  }

data AudioOutput = SdlOutput | NullOutput

-- | One open output. 'sinkQueued' is in seconds; Nothing means it has failed.
data Device = Device
  { sinkChannels :: Int,
    -- | Seconds of the device's own buffer.
    sinkBuffer :: Double,
    sinkPut :: ByteString -> IO Bool,
    sinkQueued :: IO (Maybe Double),
    sinkClear :: IO (),
    sinkFlush :: IO (),
    sinkPause :: Bool -> IO (),
    sinkGain :: Float -> IO (),
    -- | Seconds the sound server says it adds. NaN: it cannot say.
    sinkServerDelay :: IO Double,
    -- | Nothing that can be heard is there, though the output may take data.
    sinkMissing :: IO Bool,
    -- | Devices have come or gone since it was opened, and some are there.
    sinkChanged :: IO Bool
  }

rate, chunkFrames :: Int
rate = 48000
chunkFrames = 4800

-- | Seconds kept queued; the longest the output may take no data, or the worker
-- may not come round.
target, stallLimit, retryAfter, checkEvery :: Double
target = 0.2
stallLimit = 5
retryAfter = 2
checkEvery = 0.2

clampChannels :: Int -> Int
clampChannels n
  | n < 1 = 2
  | otherwise = min 8 n

-- | Seconds from handing over a sample to hearing it.
latencyOf :: Double {- queued -} -> Double {- device buffer -} -> Double {- delay -} -> Double
latencyOf queued buffer delay = max 0 (queued + buffer + delay)

-- | The device buffer still to count: none once the server has said how late the
-- sound is, since its figure covers it (counted twice, the picture ran late by
-- more the larger the buffer).
uncounted :: Double {- the server's delay, 0: none -} -> Double {- device buffer -} -> Double
uncounted server buffer
  | server > 0 = 0
  | otherwise = buffer

-- | Position and horizon to report, if the device has taken data since the
-- queue was last seen holding @before@ seconds. An unchanged reading repeated
-- would hold the clock still.
clockReport :: Double {- before -} -> Double {- now -} -> Double {- latency -} -> Pcm -> Maybe (Double, Double)
clockReport before queued latency pcm
  | pcmPaused pcm || queued >= before = Nothing
  | otherwise = Just (pcmEnd pcm - latency * pcmSpeed pcm, latency + 0.1)

-- | The server's delay to go by: the new answer if it is one and can be true,
-- else the one before (0 until there is one, which is the estimate without it).
serverDelay :: Double {- before -} -> Double {- answer -} -> Double
serverDelay before answer
  | answer >= 0 && answer <= 3 = answer
  | otherwise = before

streamGain :: Int -> Bool -> Float
streamGain volume muted
  | muted = 0
  | otherwise = (fromIntegral (max 0 (min 100 volume)) / 100) ^ (3 :: Int)

-- | Of the playback devices' names. PipeWire stands in "Dummy Output" when there
-- is no hardware.
nothingAudible :: [Maybe String] -> Bool
nothingAudible = all (== Just "Dummy Output")

hung :: Double {- now -} -> Double {- last sign of life -} -> Bool
hung now beat = now - beat > stallLimit

{- | Play until 'pcmRead' gives Nothing. An output that fails is closed and tried
again. It runs on its own thread: a sound server may block any call for good,
and then the source is still read (so video plays on) while that thread is left
behind, to release what it holds if it ever returns.
-}
runAudio :: AudioOutput -> Double {- delay, s -} -> PcmSource -> IO ()
runAudio output = runAudioWith (withOutput output)

runAudioWith :: (forall a. (Device -> IO a) -> IO a) -> Double -> PcmSource -> IO ()
runAudioWith open delay source = do
  beat <- newIORef =<< getMonotonicTime
  abandoned <- newIORef False
  done <- newEmptyMVar
  missing <- newIORef False
  -- A stalled output is only believed again once it has taken data.
  proving <- newIORef False
  let alive = not <$> readIORef abandoned
      touch = getMonotonicTime >>= writeIORef beat
      -- The worker's view of the source: inert once it is abandoned, so a call
      -- that returns late cannot read, set the clock or end playback.
      ifOurs none act = alive >>= \ours -> if ours then act else pure none
      own =
        PcmSource
          { pcmRead = \channels wanted -> ifOurs Nothing (pcmRead source channels wanted),
            pcmHeard = \serial pts speed horizon -> ifOurs () (pcmHeard source serial pts speed horizon),
            pcmDrained = ifOurs () . pcmDrained source,
            pcmLost = ifOurs () (pcmLost source),
            pcmFound = ifOurs () (pcmFound source),
            pcmMissing = ifOurs () . pcmMissing source
          }
      report now = do
        before <- atomicModifyIORef' missing (now,)
        when (before /= now) $ pcmMissing own now
      -- No output: the engine discards at playback pace. False: playback is over.
      discard from keep enough = do
        more <- keep
        stop <- enough
        if not more || stop
          then pure more
          else
            pcmRead from 2 chunkFrames >>= \case
              Nothing -> pure False
              Just _ -> threadDelay 10000 >> discard from keep enough
      session broken = do
        end <- try @IOException $ open $ \sink -> do
          when broken $ pcmFound own
          feed sink delay own proving report (touch >> alive)
        -- The output is released by now.
        ours <- alive
        case end of
          Right Over -> pure ()
          _ | not ours -> pure ()
          -- SDL can lose a stream it moves between devices: open afresh.
          Right Moved -> session False
          _ -> do
            pcmLost own
            case end of
              Right Stalled -> writeIORef proving True
              _ -> pure ()
            report True
            again <- (+ retryAfter) <$> getMonotonicTime
            more <- discard own (touch >> alive) ((>= again) <$> getMonotonicTime)
            when more $ session True
      watch =
        timeout 200000 (readMVar done) >>= \case
          Just (Right ()) -> pure ()
          Just (Left (e :: SomeException)) -> throwIO e
          Nothing -> do
            stale <- hung <$> getMonotonicTime <*> readIORef beat
            if stale
              then do
                -- Not tried again: the thread left behind keeps its hold on SDL.
                writeIORef abandoned True
                pcmLost source
                pcmMissing source True
                void $ discard source (pure True) (pure False)
              else watch
  -- Never killed: that would wait for a call that may not return.
  _ <- forkIOWithUnmask $ \unmask -> try (unmask (session False)) >>= putMVar done
  watch `finally` writeIORef abandoned True

-- | PipeWire's figure for our stream (cbits/latency.c); NaN without one.
foreign import ccall safe "lf_server_delay" lf_server_delay :: CDouble -> IO CDouble

data End = Over | Failed | Stalled | Moved

-- | 'Over': playback is, or @keep@ said to leave. 'Moved': the devices changed.
feed :: Device -> Double -> PcmSource -> IORef Bool -> (Bool -> IO ()) -> IO Bool -> IO End
feed sink delay source proving report keep = do
  start <- getMonotonicTime
  server <- newIORef 0
  -- A thread of its own: an answer can take a whole graph cycle, longer than
  -- the queue may wait. Not waited for when killed.
  let ask = forever $ do
        answer <- sinkServerDelay sink
        atomicModifyIORef' server $ \before -> (serverDelay before answer, ())
        -- Soon again while there is none, as at the start.
        threadDelay (if isNaN answer then 200000 else 1000000)
  bracket (forkIO ask) (void . forkIO . killThread) $ \_ ->
    go server (Stream Nothing 0 True Nothing start NotDrained False start)
  where
    go server st = do
      more <- keep
      if not more
        then pure Over
        else
          sinkQueued sink >>= \case
            Nothing -> pure Failed
            Just queued -> do
              let room = max 0 (min chunkFrames (ceiling ((target - queued) * fromIntegral rate)))
              pcmRead source (sinkChannels sink) room >>= \case
                Nothing -> pure Over
                Just chunk -> step server st queued chunk

    step server st queued (pcm, samples) = do
      let fresh = stSerial st /= Just (pcmSerial pcm)
          paused = pcmPaused pcm
          gain = streamGain (pcmVolume pcm) (pcmMuted pcm)
      when fresh $ sinkClear sink
      when (stGain st /= Just gain) $ sinkGain sink gain
      when (paused /= stPaused st) $ sinkPause sink paused
      ok <- if BS.null samples then pure True else sinkPut sink samples
      after <- sinkQueued sink
      now <- getMonotonicTime
      answered <- readIORef server
      let extra = delay + answered
      case after of
        Just total | ok -> do
          -- What was there before the put, against what was there last time.
          let before = if fresh then 0 else stQueued st
              seen = if fresh then 0 else queued
              latency = latencyOf total (uncounted answered (sinkBuffer sink)) extra
              taken = seen < before
              waiting = not paused && total > 0 && not taken
          forM_ (clockReport before seen latency pcm) $ \(pts, horizon) ->
            pcmHeard source (pcmSerial pcm) pts (pcmSpeed pcm) horizon
          when taken $ writeIORef proving False
          (gone, moved, check) <-
            if now >= stCheck st
              then (,,now + checkEvery) <$> sinkMissing sink <*> sinkChanged sink
              else pure (stGone st, False, stCheck st)
          report . (gone ||) =<< readIORef proving
          drain <- draining now total (latencyOf 0 (sinkBuffer sink) extra) pcm (if fresh then NotDrained else stDrain st)
          let since = if waiting then stSince st else now
          if
            | moved -> pure Moved
            | now - since > stallLimit -> pure Stalled
            | otherwise -> do
                -- Filling up: go round again at once.
                when (BS.null samples || total >= target) $ threadDelay 10000
                go server (Stream (Just (pcmSerial pcm)) total paused (Just gain) since drain gone check)
        _ -> pure Failed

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
    stDrain :: Drain,
    -- | What 'sinkMissing' last said, and when to ask again.
    stGone :: Bool,
    stCheck :: Double
  }

data Drain = NotDrained | Flushed | Emptied Double | Drained

withOutput :: AudioOutput -> (Device -> IO a) -> IO a
withOutput NullOutput use = nullSink >>= use
withOutput SdlOutput use = withSubSystem SDL_INIT_AUDIO $ do
  channels <- maybe 2 (clampChannels . audioChannels . fst) <$> sdlGetAudioDeviceFormat SDL_AUDIO_DEVICE_DEFAULT_PLAYBACK
  let spec = SDLAudioSpec SDL_AUDIO_F32 channels rate
      open =
        sdlOpenAudioDeviceStream SDL_AUDIO_DEVICE_DEFAULT_PLAYBACK (Just spec) Nothing
          >>= maybe (ioError (userError "No sound output")) pure
  -- Listed first, so that a change during the open is seen.
  opened <- sort <$> sdlGetAudioPlaybackDevices
  bracket open sdlDestroyAudioStream $ \stream -> do
    device <- sdlGetAudioStreamDevice stream
    format <- maybe (pure Nothing) sdlGetAudioDeviceFormat device
    let buffer = case format of
          Just (actual, Just frames) | audioFreq actual > 0 -> fromIntegral frames / fromIntegral (audioFreq actual)
          _ -> 0
        bytesPerSecond = fromIntegral (rate * channels * 4)
    use
      Device
        { sinkChannels = channels,
          sinkBuffer = buffer,
          sinkPut = sdlPutAudioStreamData stream,
          sinkQueued = fmap ((/ bytesPerSecond) . fromIntegral) <$> sdlGetAudioStreamQueued stream,
          sinkClear = void (sdlClearAudioStream stream),
          sinkFlush = void (sdlFlushAudioStream stream),
          sinkPause = \p -> void ((if p then sdlPauseAudioStreamDevice else sdlResumeAudioStreamDevice) stream),
          sinkGain = void . sdlSetAudioStreamGain stream,
          sinkServerDelay = (\(CDouble s) -> s) <$> lf_server_delay 0.5,
          sinkMissing = nothingAudible <$> (mapM sdlGetAudioDeviceName =<< sdlGetAudioPlaybackDevices),
          sinkChanged = (\now -> not (null now) && sort now /= opened) <$> sdlGetAudioPlaybackDevices
        }

-- | No device: a queue that empties in real time. Starts paused, like SDL's.
nullSink :: IO Device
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
    Device
      { sinkChannels = 2,
        sinkBuffer = 0,
        sinkPut = \bytes -> True <$ settle (\(q, p) -> (q + seconds bytes, p)),
        sinkQueued = Just <$> settle id,
        sinkClear = void (settle (\(_, p) -> (0, p))),
        sinkFlush = pure (),
        sinkPause = \p -> void (settle (\(q, _) -> (q, p))),
        sinkGain = \_ -> pure (),
        sinkServerDelay = pure (0 / 0),
        sinkMissing = pure False,
        sinkChanged = pure False
      }
