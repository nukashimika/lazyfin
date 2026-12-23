-- | Runs one mpv process per playback, controlled over a private socket pair.
module Playback.Mpv
  ( MpvConfig (..),
    VideoOut (..),
    defaultMpvConfig,
    startMpv,
    startMpvWith,
  )
where

import Control.Concurrent
import Control.Concurrent.Async (withAsync)
import Control.Exception
import Control.Monad
import Core.Types
import Data.Aeson
import Data.ByteString.Char8 qualified as B
import Data.ByteString.Lazy.Char8 qualified as BL
import Data.Foldable (for_)
import Data.IORef
import Data.List (stripPrefix)
import Data.Maybe (fromMaybe, isNothing, mapMaybe)
import Data.Text qualified as T
import Data.Text.Encoding (decodeUtf8Lenient, encodeUtf8)
import Network.Socket
import Playback.Protocol
import Terminal.Graphics (Frame, parseFrames)
import System.Exit (ExitCode (..))
import System.IO
import System.Posix.IO (FdOption (CloseOnExec), setFdOption)
import System.Posix.Signals (sigKILL, signalProcess)
import System.Posix.Types (Fd (..))
import System.Process
import System.Timeout (timeout)

data MpvConfig = MpvConfig
  { mpvPath :: FilePath,
    extraArgs :: [String],
    -- | Draw video in our terminal; Nothing: mpv opens its own window.
    videoOut :: Maybe VideoOut
  }

-- | mpv writes Kitty graphics commands into a pipe; we take only the pixels.
data VideoOut = VideoOut
  { videoArgs :: IO [String],
    videoFrame :: Frame -> IO (),
    videoEnd :: IO ()
  }

defaultMpvConfig :: MpvConfig
defaultMpvConfig = MpvConfig "mpv" [] Nothing

startMpv :: StartPlayer
startMpv = startMpvWith defaultMpvConfig

startMpvWith :: MpvConfig -> StartPlayer
startMpvWith cfg req emit = do
  queue <- newChan
  done <- newEmptyMVar
  let run = do
        reason <-
          session cfg req emit queue
            `catch` \(e :: IOException) -> pure (Failed (T.pack (displayException e)))
        emit (Ended reason)
  _ <- forkFinally run (\_ -> putMVar done ())
  pure Player {playerCommand = writeChan queue, playerWait = readMVar done}

session :: MpvConfig -> PlayRequest -> (PlayerEvent -> IO ()) -> Chan PlayerCommand -> IO EndReason
session cfg req emit queue =
  bracket (socketPair AF_UNIX Stream defaultProtocol) closeBoth $ \(ours, theirs) -> do
    -- Only mpv's end may be inherited, or it would never see us disappear.
    withFdSocket ours $ \fd -> setFdOption (Fd fd) CloseOnExec True
    withFdSocket theirs $ \fd -> do
      setFdOption (Fd fd) CloseOnExec False
      withFile "/dev/null" ReadWriteMode $ \null_ -> do
        drawn <- traverse videoArgs video
        -- However playback ends, the picture must not stay behind.
        flip finally (mapM_ videoEnd video) . withCreateProcess (process (show fd) drawn null_) $ \_ out _ ph -> do
          close theirs
          h <- socketToHandle ours ReadWriteMode
          let frames = case (video, out) of
                (Just v, Just pipe) -> withAsync (pump v pipe "") . const
                _ -> id
          quitting <- newIORef False
          -- Ask, then insist: an mpv that stays would hold up whatever plays next.
          let stop = do
                terminateProcess ph
                threadDelay 2000000
                getPid ph >>= mapM_ (signalProcess sigKILL)
          (final, code) <- frames $ do
            final <- talk (maybe [] pixelSize drawn) (writeIORef quitting True) stop h `finally` hClose h
            code <- timeout 3000000 (waitForProcess ph)
            when (isNothing code) (stop >> void (waitForProcess ph))
            pure (final, code)
          asked <- readIORef quitting
          -- Having had to kill it after a quit is still a stop.
          pure (endReason (if asked then Just 0 else exitNumber <$> code) final)
  where
    video = if playAudioOnly req then Nothing else videoOut cfg
    -- Always drain the pipe: a slow terminal makes mpv drop frames, keeping audio in step.
    pump v pipe pending = do
      chunk <- B.hGetSome pipe 65536
      unless (B.null chunk) $ do
        let (frames, rest) = parseFrames (pending <> chunk)
        -- A frame that cannot be shown is dropped: a pump that stops would stall mpv.
        mapM_ (handle (\(_ :: IOException) -> pure ()) . videoFrame v) frames
        pump v pipe rest
    closeBoth (a, b) = close a >> close b
    process fd drawn null_ =
      (proc (mpvPath cfg) (args fd <> fromMaybe [] drawn))
        { std_in = UseHandle null_,
          std_out = maybe (UseHandle null_) (const CreatePipe) drawn,
          std_err = UseHandle null_
        }
    -- No secrets here: URL and token go over IPC.
    args fd =
      [ "--input-ipc-client=fd://" <> fd,
        "--idle=once",
        "--no-config", -- a socket, script or log named in mpv.conf would hand out the token
        "--input-ipc-server=",
        "--load-scripts=no",
        "--no-terminal",
        "--log-file=",
        "--ytdl=no", -- would hand the URL to yt-dlp's argv on failure
        "--tls-verify=yes", -- off by default in some builds; the token is in every request
        "--no-resume-playback", -- the server owns the resume position
        "--save-position-on-quit=no",
        "--audio-fallback-to-null=yes" -- no device: play on, and say so
      ]
        <> ["--audio-delay=" <> show (playAudioDelay req) | playAudioDelay req /= 0]
        -- Music: no window, not even for cover art.
        <> (if playAudioOnly req then ["--vid=no", "--audio-display=no", "--force-window=no"] else [])
        <> extraArgs cfg
    exitNumber = \case
      ExitSuccess -> 0
      ExitFailure n -> n

    talk drawnAt asked stop h = do
      -- Two threads send: each command must reach the handle in one write.
      let send v = B.hPutStr h (BL.toStrict (encode v) <> "\n") >> hFlush h
          -- A write after mpv has gone is not an error; the read loop notices.
          trySend v = send v `catch` \(_ :: IOException) -> pure ()
      mapM_ trySend (setupCommands req)
      latest <- newIORef (initialState req)
      -- A lone SetVolume would stay inaudible while muted.
      let perform c = do
            s <- readIORef latest
            for_ (encodeCommand s c) trySend
            case c of
              SetVolume _ -> trySend unmute
              -- Cancelled with us if mpv leaves as asked.
              Quit -> asked >> threadDelay 3000000 >> stop
              _ -> pure ()
      let resizing = maybe id (\v k -> withAsync (follow v trySend drawnAt drawnAt) (const k)) video
      withAsync (forever (readChan queue >>= perform)) $ \_ ->
        resizing $ readLoop h trySend latest (initialState req)
    unmute = object ["command" .= [String "set_property", String "mute", Bool False]]

    -- mpv reads its size only when the video output starts, so a new size restarts
    -- that: position and pause are untouched. A size must hold for one tick first,
    -- or dragging a window edge would restart it all the way.
    follow v send applied previous = do
      threadDelay 250000
      wanted <- pixelSize <$> videoArgs v
      if wanted /= applied && wanted == previous
        then do
          mapM_ (\(name, value) -> send (set ("options/" <> name) value)) wanted
          mapM_ (send . set "vo") ["null", "kitty"]
          follow v send wanted wanted
        else follow v send applied wanted
    set name value = object ["command" .= ["set_property", name, value :: String]]
    pixelSize argv =
      [ (name, value)
      | (name, '=' : value) <- map (break (== '=')) (mapMaybe (stripPrefix "--") argv),
        name `elem` ["vo-kitty-width", "vo-kitty-height"]
      ]

    readLoop h send latest s =
      try (B.hGetLine h) >>= \case
        Left (_ :: IOException) -> pure s
        Right line -> do
          let msg = decodeStrict (encodeUtf8 (decodeUtf8Lenient line))
              s' = maybe s (`step` s) msg
          when (loaded s' && not (loaded s)) $ mapM_ send (loadedCommands req)
          writeIORef latest s'
          -- A null output that was asked for is not a missing device.
          when (noDevice s' /= noDevice s && "--ao=null" `notElem` extraArgs cfg) $
            emit (AudioMissing (noDevice s'))
          for_ [status s' | loaded s', changed s s'] (emit . Status)
          readLoop h send latest s'

    -- time-pos fires every frame; pass it on once per second.
    changed a b = loaded a /= loaded b || coarse a /= coarse b
    coarse s = (status s) {statusPosition = fromIntegral (floor (statusPosition (status s)) :: Int)}
