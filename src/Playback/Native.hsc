{- | Plays through the native engine (cbits/lazyfin_engine.h).

One control thread owns the engine: it serves commands, polls the status and
delivers every event. One picture thread pulls frames and 'runAudio' pulls
sound. 'playerCommand' only queues, so nothing here can block the UI.
-}
module Playback.Native
  ( NativeConfig (..),
    prepareGpu,
    Sink (..),
    defaultNativeConfig,
    startNative,
    startNativeWith,
    -- * The engine as the control threads see it, for tests
    Engine (..),
    Snapshot (..),
    Phase (..),
    Picture (..),
    startEngine,
    -- * Subtitle markup, for tests
    plainLine,
    assLine,
  )
where

import Control.Concurrent
import Control.Concurrent.Async (async, cancel, waitCatch)
import Control.Exception
import Control.Monad
import Core.Types
import Data.ByteString qualified as BS
import Data.IORef
import Data.Maybe (fromMaybe, isJust, isNothing)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding (decodeUtf8Lenient, encodeUtf8)
import Foreign hiding (void)
import Foreign.C.String (CString)
import Foreign.C.Types
import Jellyfin.Http (stripApiKey)
import Playback.Audio
import Playback.Protocol (chapterAt, chapterTarget)
import SDL3.Hints (sdlResetHint, sdlSetHint)
import System.Timeout (timeout)

#include "lazyfin_engine.h"

data NativeConfig = NativeConfig
  { -- | Where pictures go; Nothing: there is nowhere to draw them.
    sink :: Maybe Sink,
    hardwareDecode :: Bool,
    -- | Tests: no sound server.
    nullAudio :: Bool,
    -- | 'runAudio'; tests watch what it is given.
    runSound :: AudioOutput -> Double -> PcmSource -> IO (),
    lineFilter :: LineFilter
  }

data Sink = Sink
  { sinkSize :: IO (Int, Int), -- ^ pixels to fit pictures into, now
    sinkShow :: Poster -> IO (), -- ^ one picture
    sinkEnd :: IO ()
  }

defaultNativeConfig :: NativeConfig
defaultNativeConfig = NativeConfig Nothing True False runAudio (pure Nothing)

data Phase = Opening | Playing | Over EndReason
  deriving stock (Eq, Show)

data Snapshot = Snapshot
  { snapPhase :: Phase,
    snapPosition :: Double,
    snapDuration :: Maybe Double,
    snapPaused :: Bool,
    snapSpeed :: Double,
    snapVolume :: Int, -- ^ kept while muted
    snapMuted :: Bool,
    snapTracksRevision :: Word,
    snapNoDevice :: Bool -- ^ the sound output failed
  }
  deriving stock (Eq, Show)

data Picture = Picture Poster | NoPicture | NoMore

-- | One opened playback. 'engineClose' is the last call.
data Engine = Engine
  { engineStatus :: IO Snapshot,
    engineTracks :: IO [Track],
    engineChapters :: IO [Double],
    engineSeek :: Double -> Bool -> IO (), -- ^ True: relative
    enginePause :: Bool -> IO (),
    engineSpeed :: Double -> IO (),
    engineVolume :: Int -> IO (),
    engineMute :: Bool -> IO (),
    engineSelect :: TrackKind -> Int -> IO (), -- ^ 0: none
    engineAddSubtitle :: Text -> Text -> Text -> IO (), -- ^ file contents, title, language
    engineResize :: Int -> Int -> IO (),
    engineNext :: IO Picture, -- ^ waits briefly
    engineSound :: IO (), -- ^ plays the sound; returns when playback is over
    engineFilter :: IO (), -- ^ rewrites subtitle lines until cancelled
    engineLine :: IO (Maybe SubtitleLine), -- ^ the subtitle text on screen
    engineStop :: IO (),
    engineClose :: IO ()
  }

startNative :: StartPlayer
startNative = startNativeWith defaultNativeConfig

startNativeWith :: NativeConfig -> StartPlayer
startNativeWith cfg req = startEngine (sink cfg) (openEngine cfg req) req

-- | 'startNativeWith' over any engine.
startEngine :: Maybe Sink -> IO (Maybe Engine) -> StartPlayer
startEngine output open req emit = do
  queue <- newChan
  done <- newEmptyMVar
  let fail_ = emit . Ended . Failed
      run = do
        ended <- newIORef False
        let finish reason = writeIORef ended True >> emit (Ended reason)
        play finish `catch` \(e :: SomeException) -> do
          told <- readIORef ended
          unless told (fail_ (T.pack (displayException e)))
      play finish =
        bracket open (mapM_ engineClose) $ \case
          Nothing -> finish (Failed "Playback could not start")
          Just engine -> do
            reason <- withSound engine (withFilter engine (withPictures engine (control engine req emit queue)))
            -- Before closing, which may wait on the network.
            finish reason
      -- A sound server may hang for good, so the wait is bounded; the engine is
      -- inert to a thread left behind.
      withSound engine act =
        bracket
          (async (engineSound engine))
          (timeout 1000000 . waitCatch)
          (const act)
      -- A thread of its own: nothing that plays waits for a rewrite. It is gone
      -- before the engine is closed.
      withFilter engine act = bracket (async (engineFilter engine)) cancel (const act)
      -- The picture thread is gone before the engine is closed, and the picture
      -- with it, however playback ends.
      withPictures engine act = case output of
        Just s
          | not (playAudioOnly req) ->
              bracket
                (async (pictures engine s Nothing))
                (\thread -> (engineStop engine >> void (waitCatch thread)) `finally` sinkEnd s)
                (const act)
        _ -> act `finally` engineStop engine
  _ <- forkFinally run (\_ -> putMVar done ())
  pure Player {playerCommand = writeChan queue, playerWait = readMVar done}

pictures :: Engine -> Sink -> Maybe (Int, Int) -> IO ()
pictures engine sink applied = do
  box@(w, h) <- sinkSize sink
  unless (applied == Just box) (engineResize engine w h)
  engineNext engine >>= \case
    NoMore -> pure ()
    NoPicture -> pictures engine sink (Just box)
    Picture picture -> do
      -- A picture that cannot be shown is dropped; the video goes on.
      sinkShow sink picture `catch` \(_ :: IOException) -> pure ()
      pictures engine sink (Just box)

-- | Until playback is over; returns why.
control :: Engine -> PlayRequest -> (PlayerEvent -> IO ()) -> Chan PlayerCommand -> IO EndReason
control engine req emit queue = newIORef Nothing >>= \shown -> loop shown False Nothing (Nothing, [])
  where
    loop shown noDevice sent cache = do
      command <- timeout 100000 (readChan queue)
      case command of
        Just Quit -> do
          engineStop engine
          engineStatus engine >>= final sent cache Stopped
        _ -> do
          forM_ command $ \c -> engineStatus engine >>= \s -> perform c s (snd cache)
          s <- engineStatus engine
          when (snapNoDevice s /= noDevice) $ emit (AudioMissing (snapNoDevice s))
          let continue = loop shown (snapNoDevice s)
          case snapPhase s of
            Opening -> continue sent cache
            Over reason -> final sent cache reason s
            Playing -> do
              cache' <- tracks cache s
              line <- engineLine engine
              before <- atomicModifyIORef' shown (line,)
              when (line /= before) $ emit (SubtitleShown line)
              let now = status s (snd cache')
              if fmap coarse sent == Just (coarse now)
                then continue sent cache'
                else emit (Status now) >> continue (Just now) cache'

    -- The exact last position, for the resume point. Nothing is said about media
    -- that never played, so a failed load cannot move it.
    final sent cache reason s = do
      cache' <- tracks cache s
      let now = status s (snd cache')
      when ((isJust sent || reason == Finished) && sent /= Just now) $ emit (Status now)
      pure reason

    tracks cache@(revision, _) s
      | revision == Just (snapTracksRevision s) = pure cache
      | otherwise = (Just (snapTracksRevision s),) <$> engineTracks engine

    status s ts =
      let position = max 0 (snapPosition s)
       in PlayerStatus
            position
            (snapDuration s)
            (snapPaused s)
            ts
            (snapSpeed s)
            (if snapMuted s then 0 else snapVolume s)
            (chapterAt (playChapters req) position)

    -- Once a second is enough for position.
    coarse s = s {statusPosition = fromIntegral (floor (statusPosition s) :: Int)}

    perform c s ts = case c of
      TogglePause -> enginePause engine (not (snapPaused s))
      SetPaused b -> enginePause engine b
      SeekBy n -> engineSeek engine n True
      SeekTo n -> engineSeek engine n False
      CycleAudio -> cycleKind AudioTrack ts
      CycleSubtitle -> cycleKind SubtitleTrack ts
      SelectTrack k i -> engineSelect engine k (fromMaybe 0 i)
      AddSubtitle text title language -> engineAddSubtitle engine text title language
      SetSpeed x -> engineSpeed engine (min 4 (max 0.25 x))
      -- A new volume would stay inaudible while muted.
      SetVolume v -> engineVolume engine (min 100 (max 0 v)) >> engineMute engine False
      ToggleMute -> engineMute engine (not (snapMuted s))
      ChapterStep n -> do
        chapters <-
          if null (playChapters req)
            then map (Chapter "") <$> engineChapters engine
            else pure (playChapters req)
        unless (null chapters) $
          forM_ (chapterTarget chapters (snapPosition s) n) $ \t -> engineSeek engine t False
      Quit -> pure ()

    -- Each track in turn, then none.
    cycleKind kind ts =
      let mine = [t | t <- ts, trackKind t == kind]
          after = case break trackSelected mine of
            (_, _ : rest) -> rest
            _ -> mine
       in unless (null mine) $ engineSelect engine kind (maybe 0 trackId (safeHead after))
    safeHead = foldr (const . Just) Nothing

-- * The C engine

data Handle

foreign import ccall safe "lf_gpu_prepare" prepareGpu :: IO ()
foreign import ccall safe "lf_open" lfOpen :: Ptr () -> Ptr CInt -> IO (Ptr Handle)
foreign import ccall safe "lf_close" lfClose :: Ptr Handle -> IO ()
foreign import ccall safe "lf_stop" lfStop :: Ptr Handle -> IO ()
foreign import ccall safe "lf_get_status" lfGetStatus :: Ptr Handle -> Ptr () -> IO ()
foreign import ccall safe "lf_tracks" lfTracks :: Ptr Handle -> Ptr () -> CInt -> IO CInt
foreign import ccall safe "lf_chapters" lfChapters :: Ptr Handle -> Ptr CDouble -> CInt -> IO CInt
foreign import ccall safe "lf_seek" lfSeek :: Ptr Handle -> CDouble -> CInt -> IO ()
foreign import ccall safe "lf_set_paused" lfSetPaused :: Ptr Handle -> CInt -> IO ()
foreign import ccall safe "lf_set_speed" lfSetSpeed :: Ptr Handle -> CDouble -> IO ()
foreign import ccall safe "lf_set_volume" lfSetVolume :: Ptr Handle -> CInt -> IO ()
foreign import ccall safe "lf_set_muted" lfSetMuted :: Ptr Handle -> CInt -> IO ()
foreign import ccall safe "lf_subtitle_next" lfSubtitleNext :: Ptr Handle -> CDouble -> Ptr () -> IO CInt
foreign import ccall safe "lf_subtitle_current" lfSubtitleCurrent :: Ptr Handle -> Ptr () -> IO CInt
foreign import ccall safe "lf_subtitle_replace" lfSubtitleReplace :: Ptr Handle -> CInt -> CInt -> CString -> IO ()
foreign import ccall safe "lf_add_subtitle"
  lfAddSubtitle :: Ptr Handle -> CString -> CSize -> CString -> CString -> IO CInt

foreign import ccall safe "lf_select_track" lfSelectTrack :: Ptr Handle -> CInt -> CInt -> IO ()
foreign import ccall safe "lf_set_video_size" lfSetVideoSize :: Ptr Handle -> CInt -> CInt -> IO ()
foreign import ccall safe "lf_pcm_read"
  lfPcmRead :: Ptr Handle -> Ptr CFloat -> CInt -> CInt -> Ptr () -> CInt -> IO CInt
foreign import ccall safe "lf_pcm_heard" lfPcmHeard :: Ptr Handle -> CUInt -> CDouble -> CDouble -> CDouble -> IO ()
foreign import ccall safe "lf_pcm_drained" lfPcmDrained :: Ptr Handle -> CUInt -> IO ()
foreign import ccall safe "lf_pcm_lost" lfPcmLost :: Ptr Handle -> IO ()
foreign import ccall safe "lf_pcm_found" lfPcmFound :: Ptr Handle -> IO ()
foreign import ccall safe "lf_video_next"
  lfVideoNext :: Ptr Handle -> Ptr Word8 -> CSize -> Ptr CInt -> Ptr CInt -> CInt -> IO CInt

openEngine :: NativeConfig -> PlayRequest -> IO (Maybe Engine)
openEngine cfg req = do
  -- With nowhere to draw, nothing would take pictures and playback would stall.
  let sound = playAudioOnly req || isNothing (sink cfg)
  box <- maybe (pure (0, 0)) sinkSize (if sound then Nothing else sink cfg)
  opened <- withPool $ \pool -> do
    let string t = castPtr <$> pooledNewArray0 pool 0 (BS.unpack (encodeUtf8 t)) :: IO (Ptr CChar)
        zeroed n = do
          p <- pooledMallocBytes pool n
          fillBytes p 0 n
          pure p
        subtitles = playSubtitles req
        sourceSize = #{size lf_subtitle_source}
    sources <- zeroed (sourceSize * length subtitles)
    forM_ (zip [0 ..] subtitles) $ \(i, ExternalSubtitle url title language) -> do
      let p = sources `plusPtr` (i * sourceSize) :: Ptr ()
      string (stripApiKey url) >>= #{poke lf_subtitle_source, url} p
      string title >>= #{poke lf_subtitle_source, title} p
      mapM_ (string >=> #{poke lf_subtitle_source, language} p) language
    config <- zeroed #{size lf_config} :: IO (Ptr ())
    let int = fromIntegral :: Int -> CInt
        flag = int . fromEnum
    string (stripApiKey (playUrl req)) >>= #{poke lf_config, url} config
    unless (T.null (reveal (playAuthHeader req))) $
      string (reveal (playAuthHeader req)) >>= #{poke lf_config, auth_header} config
    #{poke lf_config, start} config (realToFrac (playStart req) :: CDouble)
    #{poke lf_config, speed} config (realToFrac (playSpeed req) :: CDouble)
    #{poke lf_config, audio_only} config (flag sound)
    #{poke lf_config, volume} config (int 100)
    #{poke lf_config, video_width} config (int (fst box))
    #{poke lf_config, video_height} config (int (snd box))
    #{poke lf_config, hardware_decode} config (flag (hardwareDecode cfg))
    #{poke lf_config, audio_track} config (int (fromMaybe 0 (playAudioTrack req)))
    #{poke lf_config, subtitle_track} config (int (fromMaybe (-1) (playSubtitleTrack req)))
    #{poke lf_config, subtitles} config sources
    #{poke lf_config, subtitle_count} config (int (length subtitles))
    alloca $ \err -> lfOpen config err
  -- With small device buffers the picture ran 39 ms behind the sound; with this one it does not (N28).
  -- Why is not known. Music has no picture to match, so it keeps SDL's own size.
  -- SDL_AUDIO_DEVICE_SAMPLE_FRAMES in the environment still wins.
  _ <-
    if sound
      then sdlResetHint "SDL_AUDIO_DEVICE_SAMPLE_FRAMES"
      else sdlSetHint "SDL_AUDIO_DEVICE_SAMPLE_FRAMES" "4096"
  if opened == nullPtr then pure Nothing else Just <$> wrap (lineFilter cfg) (runSound cfg output (negate (playAudioDelay req))) opened
  where
    output = if nullAudio cfg then NullOutput else SdlOutput

wrap :: LineFilter -> (PcmSource -> IO ()) -> Ptr Handle -> IO Engine
wrap rewriting play h = do
  -- Held around every lf_pcm_* call, which also keeps them to one caller.
  open <- newMVar True
  noDevice <- newIORef False
  -- Only the picture thread touches this.
  buffer <- newIORef Nothing
  pure
    Engine
      { engineStatus = do
          s <- allocaBytes #{size lf_status} $ \p -> lfGetStatus h p >> peekStatus p
          lost <- readIORef noDevice
          pure s {snapNoDevice = lost},
        engineTracks = do
          -- Files can be added at any time, so ask how many there are first.
          room <- fromIntegral <$> lfTracks h nullPtr 0
          allocaBytes (room * #{size lf_track}) $ \p -> do
            n <- lfTracks h p (fromIntegral room)
            forM [0 .. min room (fromIntegral n) - 1] $ \i ->
              peekTrack (p `plusPtr` (i * #{size lf_track})),
        engineChapters = allocaArray maxChapters $ \p -> do
          n <- lfChapters h p (fromIntegral maxChapters)
          map realToFrac <$> peekArray (max 0 (min maxChapters (fromIntegral n))) p,
        engineSeek = \t relative -> lfSeek h (realToFrac t) (fromIntegral (fromEnum relative)),
        enginePause = lfSetPaused h . fromIntegral . fromEnum,
        engineSpeed = lfSetSpeed h . realToFrac,
        engineVolume = lfSetVolume h . fromIntegral,
        engineMute = lfSetMuted h . fromIntegral . fromEnum,
        engineAddSubtitle = \text title language ->
          BS.useAsCStringLen (encodeUtf8 text) $ \(bytes, size) ->
            BS.useAsCString (encodeUtf8 title) $ \t ->
              BS.useAsCString (encodeUtf8 language) $ \l ->
                void (lfAddSubtitle h bytes (fromIntegral size) t l),
        engineSelect = \kind i ->
          lfSelectTrack h (if kind == AudioTrack then #{const LF_AUDIO} else #{const LF_SUBTITLE}) (fromIntegral i),
        engineResize = \boxW boxH -> do
          -- Pictures are at least 2 px a side, however small the window.
          let w = max 2 boxW
              height = max 2 boxH
              size = w * height * 3
          memory <- mallocForeignPtrBytes size
          writeIORef buffer (Just (memory, size))
          lfSetVideoSize h (fromIntegral w) (fromIntegral height),
        engineNext =
          readIORef buffer >>= \case
            Nothing -> pure NoMore
            Just (memory, size) -> withForeignPtr memory $ \rgb -> alloca $ \pw -> alloca $ \ph -> do
              got <- lfVideoNext h rgb (fromIntegral size) pw ph 100
              if got > 0
                then do
                  w <- fromIntegral <$> peek pw
                  height <- fromIntegral <$> peek ph
                  -- Copied: the buffer is reused for the next picture.
                  Picture . Poster w height <$> BS.packCStringLen (castPtr rgb, w * height * 3)
                else pure (if got == 0 then NoPicture else NoMore),
        engineSound = do
          let source = pcmSource open h
          play source {pcmMissing = writeIORef noDevice},
        engineFilter = filterLines rewriting h,
        engineLine = shownLine h,
        engineStop = lfStop h,
        engineClose = modifyMVar_ open (\_ -> pure False) >> lfClose h
      }
  where
    maxChapters = 512

shownLine :: Ptr Handle -> IO (Maybe SubtitleLine)
shownLine h = allocaBytes #{size lf_line} $ \p -> do
  got <- lfSubtitleCurrent h p
  if got == 0
    then pure Nothing
    else do
      start <- #{peek lf_line, start} p :: IO CDouble
      end <- #{peek lf_line, end} p :: IO CDouble
      text <- cString (p `plusPtr` #{offset lf_line, text}) #{const LF_LINE_BYTES}
      pure $ case [plain | Just (_, plain) <- map plainLine (T.splitOn "\n" text)] of
        [] -> Nothing
        plain -> Just (SubtitleLine (realToFrac start) (realToFrac end) (T.intercalate "\n" plain))

{- | Hand the lines coming up to the filter, one at a time, and put back what it
says. A late answer finds its line on screen and is dropped by the engine.
-}
filterLines :: LineFilter -> Ptr Handle -> IO ()
filterLines rewriting h = allocaBytes #{size lf_line} $ \p ->
  forever $
    rewriting >>= \case
      Nothing -> threadDelay 500000
      Just rewrite -> do
        got <- lfSubtitleNext h 10 p
        if got == 0
          then threadDelay 200000
          else do
            track <- #{peek lf_line, track} p :: IO CInt
            index <- #{peek lf_line, index} p :: IO CInt
            start <- #{peek lf_line, start} p :: IO CDouble
            end <- #{peek lf_line, end} p :: IO CDouble
            text <- cString (p `plusPtr` #{offset lf_line, text}) #{const LF_LINE_BYTES}
            forM_ (plainLine text) $ \(lead, plain) -> do
              changed <- rewrite (SubtitleLine (realToFrac start) (realToFrac end) plain)
              unless (changed == plain) $
                BS.useAsCString (encodeUtf8 (lead <> assLine changed)) (lfSubtitleReplace h track index)

{- | An ASS event's text as the override blocks it starts with, which place and
style the whole line, and its plain words. 'Nothing' for a drawing, or no words.
-}
plainLine :: Text -> Maybe (Text, Text)
plainLine raw
  | any drawing (drop 1 (T.splitOn "\\p" raw)) || T.null (T.strip plain) = Nothing
  | otherwise = Just (lead, plain)
  where
    drawing after = maybe False (\(c, _) -> c >= '1' && c <= '9') (T.uncons after)
    (lead, rest) = leading raw
    leading t
      | "{" `T.isPrefixOf` t,
        (block, close) <- T.breakOn "}" t,
        not (T.null close) =
          let (more, left) = leading (T.drop 1 close) in (block <> "}" <> more, left)
      | otherwise = ("", t)
    plain = T.pack (words_ (T.unpack rest))
    words_ = \case
      '\\' : c : more
        | c `elem` ['{', '}'] -> c : words_ more
        | c `elem` ['N', 'n'] -> '\n' : words_ more
        | c == 'h' -> ' ' : words_ more
      '{' : more | (_, _ : after) <- break (== '}') more -> words_ after
      c : more -> c : words_ more
      [] -> []

-- | Plain words as ASS event text, with nothing in them read as markup.
assLine :: Text -> Text
assLine = T.concatMap one . T.take 2000
  where
    one = \case
      '\n' -> "\\N"
      '{' -> "\\{"
      '}' -> "\\}"
      -- A word joiner keeps libass from reading what follows as an escape.
      '\\' -> "\\\x2060"
      c
        | c < ' ' -> ""
        | otherwise -> T.singleton c

-- | The engine's sound, inert once it is closed.
pcmSource :: MVar Bool -> Ptr Handle -> PcmSource
pcmSource open h =
  PcmSource
    { pcmRead = \channels wanted -> whileOpen Nothing $
        allocaArray (max 1 (wanted * channels)) $ \samples -> allocaBytes #{size lf_pcm} $ \chunk -> do
          result <- lfPcmRead h samples (fromIntegral wanted) (fromIntegral channels) chunk 10
          if result /= #{const LF_OK}
            then pure Nothing
            else do
              pcm <- peekPcm chunk
              frames <- #{peek lf_pcm, frames} chunk :: IO CInt
              bytes <- BS.packCStringLen (castPtr samples, fromIntegral frames * channels * sizeOf (0 :: CFloat))
              pure (Just (pcm, bytes)),
      pcmHeard = \serial pts speed horizon ->
        whileOpen () $ lfPcmHeard h (fromIntegral serial) (realToFrac pts) (realToFrac speed) (realToFrac horizon),
      pcmDrained = whileOpen () . lfPcmDrained h . fromIntegral,
      pcmLost = whileOpen () (lfPcmLost h),
      pcmFound = whileOpen () (lfPcmFound h),
      -- The banner's, not the engine's: 'wrap' listens.
      pcmMissing = \_ -> pure ()
    }
  where
    whileOpen closed act = withMVar open $ \yes -> if yes then act else pure closed

peekPcm :: Ptr () -> IO Pcm
peekPcm p = do
  serial <- #{peek lf_pcm, serial} p :: IO CUInt
  paused <- #{peek lf_pcm, paused} p :: IO CInt
  volume <- #{peek lf_pcm, volume} p :: IO CInt
  muted <- #{peek lf_pcm, muted} p :: IO CInt
  eof <- #{peek lf_pcm, eof} p :: IO CInt
  speed <- #{peek lf_pcm, speed} p :: IO CDouble
  end <- #{peek lf_pcm, end} p :: IO CDouble
  pure (Pcm (fromIntegral serial) (paused /= 0) (fromIntegral volume) (muted /= 0) (eof /= 0) (realToFrac speed) (realToFrac end))

peekStatus :: Ptr () -> IO Snapshot
peekStatus p = do
  state <- #{peek lf_status, state} p :: IO CInt
  reason <- #{peek lf_status, end_reason} p :: IO CInt
  message <- cString (p `plusPtr` #{offset lf_status, error}) 160
  position <- #{peek lf_status, position} p :: IO CDouble
  duration <- #{peek lf_status, duration} p :: IO CDouble
  paused <- #{peek lf_status, paused} p :: IO CInt
  speed <- #{peek lf_status, speed} p :: IO CDouble
  volume <- #{peek lf_status, volume} p :: IO CInt
  muted <- #{peek lf_status, muted} p :: IO CInt
  revision <- #{peek lf_status, tracks_revision} p :: IO CUInt
  let phase = case state of
        #{const LF_OPENING} -> Opening
        #{const LF_PLAYING} -> Playing
        _ -> Over $ case reason of
          #{const LF_END_FINISHED} -> Finished
          #{const LF_END_STOPPED} -> Stopped
          _ -> Failed (if T.null message then "playback error" else message)
  pure
    Snapshot
      { snapPhase = phase,
        snapPosition = realToFrac position,
        snapDuration = if duration < 0 then Nothing else Just (realToFrac duration),
        snapPaused = paused /= 0,
        snapSpeed = realToFrac speed,
        snapVolume = fromIntegral volume,
        snapMuted = muted /= 0,
        snapTracksRevision = fromIntegral revision,
        snapNoDevice = False
      }

peekTrack :: Ptr () -> IO Track
peekTrack p = do
  i <- #{peek lf_track, id} p :: IO CInt
  kind <- #{peek lf_track, kind} p :: IO CInt
  selected <- #{peek lf_track, selected} p :: IO CInt
  title <- cString (p `plusPtr` #{offset lf_track, title}) 128
  language <- cString (p `plusPtr` #{offset lf_track, language}) 16
  codec <- cString (p `plusPtr` #{offset lf_track, codec}) 32
  let number = fromIntegral i :: Int
      parts = filter (not . T.null) [language, title]
      label
        | not (null parts) = T.intercalate " · " parts
        | not (T.null codec) = codec
        | otherwise = "Track " <> T.pack (show number)
  pure
    Track
      { trackId = number,
        trackKind = if kind == #{const LF_AUDIO} then AudioTrack else SubtitleTrack,
        trackLabel = label,
        trackSelected = selected /= 0,
        trackLanguage = if T.null language then Nothing else Just language
      }

-- | A fixed-size field, read no further than its end.
cString :: Ptr a -> Int -> IO Text
cString p size = decodeUtf8Lenient . BS.takeWhile (/= 0) <$> BS.packCStringLen (castPtr p, size)
