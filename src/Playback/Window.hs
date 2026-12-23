-- | Playback in Lazyfin's own window.
module Playback.Window (windowed) where

import Control.Concurrent
import Control.Exception (SomeException, bracket, catch, finally, onException)
import Control.Monad
import Core.Types
import Data.Bits ((.&.))
import Data.ByteString qualified as BS
import Data.ByteString.Unsafe (unsafeUseAsCString)
import Data.IORef
import Data.Maybe (isJust)
import Data.Text (Text)
import Data.Text qualified as T
import Foreign.Ptr (castPtr)
import Playback.Native (Sink (..))
import Playback.SDL (withSubSystem)
import SDL3
import System.IO.Unsafe (unsafePerformIO)

-- | What the sink and the window's thread share.
data Shared = Shared
  { picture :: IORef (Maybe Poster), -- ^ the newest one not yet uploaded
    outputSize :: IORef (Int, Int), -- ^ the window, in pixels
    volume :: IORef (Maybe Int), -- ^ percent; nothing before the first status
    player :: MVar Player, -- ^ full once playback has started
    over :: MVar () -- ^ full once playback has ended
  }

-- | There is one window: the next waits for the one before it to be gone.
windowLock :: MVar ()
windowLock = unsafePerformIO (newMVar ())
{-# NOINLINE windowLock #-}

{- | Open a window, play into it, and close it when playback is over. Its keys
and close button act on the player like the terminal's.
-}
windowed :: (Sink -> StartPlayer) -> StartPlayer
windowed start req emit = do
  shared <- Shared <$> newIORef Nothing <*> newIORef (1280, 720) <*> newIORef Nothing <*> newEmptyMVar <*> newEmptyMVar
  opened <- newEmptyMVar
  closed <- newEmptyMVar
  lost <- newIORef False
  let ended = void (tryPutMVar (over shared) ())
      report event = case event of
        -- The window goes as soon as playback has ended, not once the engine has closed.
        Ended reason -> do
          ended
          broken <- readIORef lost
          emit . Ended $
            if broken && reason == Stopped then Failed "The window closed unexpectedly" else reason
        Status status -> do
          atomicWriteIORef (volume shared) (Just (statusVolume status))
          emit event
        _ -> emit event
  -- SDL wants one OS thread for all of its video and event calls.
  _ <-
    forkOS $
      (withMVar windowLock (\_ -> own (playTitle req) shared opened) `catch` \(_ :: SomeException) -> pure ())
        `finally` (tryPutMVar opened False >> putMVar closed ())
  ok <- takeMVar opened `onException` ended
  if not ok
    then do
      done <- newEmptyMVar
      _ <- forkFinally (emit (Ended (Failed "Cannot open a window"))) (\_ -> putMVar done ())
      pure (Player (\_ -> pure ()) (readMVar done))
    else do
      running <- start (sink shared) req report `onException` ended
      putMVar (player shared) running
      -- A window that goes while playback is running takes playback with it.
      _ <- forkIO $ do
        readMVar closed
        playing <- isEmptyMVar (over shared)
        when playing $ do
          writeIORef lost True
          playerCommand running Quit
      pure running{playerWait = playerWait running >> readMVar closed}

sink :: Shared -> Sink
sink shared =
  Sink
    { sinkSize = readIORef (outputSize shared),
      sinkShow = atomicWriteIORef (picture shared) . Just,
      sinkEnd = pure ()
    }

-- | The window's whole life, on its one thread.
own :: Text -> Shared -> MVar Bool -> IO ()
own title shared opened =
  withSubSystem SDL_INIT_VIDEO $
    bracket (need =<< create) sdlDestroyWindow $ \window ->
      bracket (need =<< renderFor window) sdlDestroyRenderer $ \renderer -> do
        measure shared renderer
        present renderer Nothing
        putMVar opened True
        serve shared window renderer Nothing
  where
    create = sdlCreateWindow (T.unpack title) 1280 720 [SDL_WINDOW_RESIZABLE, SDL_WINDOW_HIGH_PIXEL_DENSITY]
    -- Without a GPU, draw in software.
    renderFor window =
      sdlCreateRenderer window Nothing
        >>= maybe (sdlCreateRenderer window (Just SDL_SOFTWARE_RENDERER)) (pure . Just)
    need = maybe (sdlGetError >>= ioError . userError) pure

type Shown = Maybe (SDLTexture, (Int, Int))

serve :: Shared -> SDLWindow -> SDLRenderer -> Shown -> IO ()
serve shared window renderer shown = do
  finished <- not <$> isEmptyMVar (over shared)
  if finished
    then mapM_ (sdlDestroyTexture . fst) shown
    else do
      -- ponytail: a new picture waits up to this long; a user event would wake
      -- us at once if frame timing ever shows it.
      first <- sdlWaitEventTimeout 5
      events <- maybe (pure []) (\event -> (event :) <$> pending) first
      redraw <- or <$> mapM (handle shared window) events
      when redraw (measure shared renderer)
      fresh <- atomicModifyIORef' (picture shared) (Nothing,)
      shown' <- maybe (pure shown) (upload renderer shown) fresh
      when (redraw || isJust fresh) (present renderer shown')
      serve shared window renderer shown'
  where
    pending = sdlPollEvent >>= maybe (pure []) (\event -> (event :) <$> pending)

-- | Act on one event; True if the window needs drawing again.
handle :: Shared -> SDLWindow -> SDLEvent -> IO Bool
handle shared window = \case
  -- Also what closing the only window sends.
  SDLEventQuit _ -> False <$ ask Quit
  SDLEventKeyboard key
    | sdlKeyboardDown key -> False <$ pressed (sdlKeyboardRepeat key) (sdlKeyboardKey key)
  SDLEventWindow event ->
    pure $
      sdlWindowType event
        `elem` [ SDL_EVENT_WINDOW_SHOWN,
                 SDL_EVENT_WINDOW_EXPOSED,
                 SDL_EVENT_WINDOW_RESIZED,
                 SDL_EVENT_WINDOW_PIXEL_SIZE_CHANGED
               ]
  _ -> pure False
  where
    ask command = tryReadMVar (player shared) >>= mapM_ (`playerCommand` command)
    -- The steps are the terminal's.
    pressed repeated = \case
      SDLKSpace | not repeated -> ask TogglePause
      SDLKLeft -> ask (SeekBy (-10))
      SDLKRight -> ask (SeekBy 30)
      SDLKDown -> turn (-5)
      SDLKUp -> turn 5
      SDLKQ -> ask Quit
      SDLKF | not repeated -> toggleFullscreen window
      _ -> pure ()
    -- Stepped here too, so that key repeats faster than the status add up.
    turn step =
      atomicModifyIORef' (volume shared) (\v -> let new = max 0 . min 100 . (+ step) <$> v in (new, new))
        >>= mapM_ (ask . SetVolume)

-- | SDL puts a maximized window back as it was.
toggleFullscreen :: SDLWindow -> IO ()
toggleFullscreen window = do
  entering <- (== 0) . (.&. SDL_WINDOW_FULLSCREEN) <$> sdlGetWindowFlagsEx window
  changed <- sdlSetWindowFullscreen window entering
  when changed . void $ if entering then sdlHideCursor else sdlShowCursor

-- | The whole drawable area, which on a HiDPI screen is larger than the window.
measure :: Shared -> SDLRenderer -> IO ()
measure shared renderer = sdlGetRenderOutputSize renderer >>= mapM_ (writeIORef (outputSize shared))

-- | A picture that cannot be uploaded costs that picture, not the playback.
upload :: SDLRenderer -> Shown -> Poster -> IO Shown
upload renderer shown (Poster w h rgb)
  | w <= 0 || h <= 0 || BS.length rgb < w * h * 3 = pure shown
  | otherwise = do
      texture <- case shown of
        Just (texture, old) | old == (w, h) -> pure (Just texture)
        _ -> do
          mapM_ (sdlDestroyTexture . fst) shown
          sdlCreateTexture renderer SDL_PIXELFORMAT_RGB24 SDL_TEXTUREACCESS_STREAMING w h
      case texture of
        Nothing -> pure Nothing
        Just t -> do
          updated <- unsafeUseAsCString rgb $ \pixels -> sdlUpdateTexture t Nothing (castPtr pixels) (w * 3)
          if updated
            then pure (Just (t, (w, h)))
            else Nothing <$ sdlDestroyTexture t

-- | Centred, as large as fits in its shape, black around it.
present :: SDLRenderer -> Shown -> IO ()
present renderer shown = do
  _ <- sdlSetRenderDrawColor renderer 0 0 0 255
  _ <- sdlRenderClear renderer
  area <- sdlGetRenderOutputSize renderer
  forM_ ((,) <$> shown <*> area) $ \((texture, (w, h)), (outW, outH)) -> do
    let (fitW, fitH)
          | outW * h <= outH * w = (outW, outW * h `div` w)
          | otherwise = (outH * w `div` h, outH)
        at = fromIntegral
        target = SDLFRect (at ((outW - fitW) `div` 2)) (at ((outH - fitH) `div` 2)) (at fitW) (at fitH)
    sdlRenderTexture renderer texture Nothing (Just target)
  void (sdlRenderPresent renderer)
