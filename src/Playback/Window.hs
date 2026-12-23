-- | Playback in Lazyfin's own window.
module Playback.Window (windowed) where

import Control.Concurrent
import Control.Exception (SomeException, catch, finally, onException)
import Control.Monad
import Core.Types
import Data.ByteString qualified as BS
import Data.IORef
import Data.Maybe (isJust)
import Data.Text (Text)
import Foreign.C.Types (CInt)
import Playback.Native (Sink (..))
import SDL (($=))
import SDL qualified
import System.Environment (setEnv)
import System.IO.Unsafe (unsafePerformIO)

-- | What the sink and the window's thread share.
data Shared = Shared
  { picture :: IORef (Maybe Poster), -- ^ the newest one not yet uploaded
    outputSize :: IORef (Int, Int), -- ^ the window, in pixels
    player :: MVar Player, -- ^ full once playback has started
    over :: MVar (), -- ^ full once playback has ended
    restored :: IORef SDL.WindowMode -- ^ what leaving fullscreen returns to
  }

-- | SDL is one per process, so a window waits for the one before it to be gone.
sdlLock :: MVar ()
sdlLock = unsafePerformIO (newMVar ())
{-# NOINLINE sdlLock #-}

{- | Open a window, play into it, and close it when playback is over. Its keys
and close button act on the player like the terminal's.
-}
windowed :: (Sink -> StartPlayer) -> StartPlayer
windowed start req emit = do
  -- The application handles its own signals. The library has no hint for this.
  setEnv "SDL_NO_SIGNAL_HANDLERS" "1"
  shared <-
    Shared
      <$> newIORef Nothing
      <*> newIORef (1280, 720)
      <*> newEmptyMVar
      <*> newEmptyMVar
      <*> newIORef SDL.Windowed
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
        _ -> emit event
  -- SDL wants one OS thread for all of its video and event calls.
  _ <-
    forkOS $
      (withMVar sdlLock (\_ -> own (playTitle req) shared opened) `catch` \(_ :: SomeException) -> pure ())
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
own title shared opened = ignoringSDL $ do
  SDL.initialize [SDL.InitVideo]
  flip finally SDL.quit $ do
    SDL.HintRenderScaleQuality $= SDL.ScaleLinear
    let config =
          SDL.defaultWindow
            { SDL.windowInitialSize = SDL.V2 1280 720,
              SDL.windowResizable = True,
              SDL.windowHighDPI = True
            }
    window <- SDL.createWindow title config
    flip finally (SDL.destroyWindow window) $ do
      let renderWith = SDL.createRenderer window (-1)
      renderer <-
        renderWith SDL.defaultRenderer `catch` \(_ :: SDL.SDLException) ->
          renderWith SDL.defaultRenderer{SDL.rendererType = SDL.SoftwareRenderer}
      flip finally (SDL.destroyRenderer renderer) $ do
        measure shared window renderer
        present renderer Nothing
        putMVar opened True
        serve shared window renderer Nothing

-- | A call that fails costs that picture or request, not the playback.
ignoringSDL :: IO () -> IO ()
ignoringSDL act = act `catch` \(_ :: SDL.SDLException) -> pure ()

type Shown = Maybe (SDL.Texture, SDL.V2 CInt)

serve :: Shared -> SDL.Window -> SDL.Renderer -> Shown -> IO ()
serve shared window renderer shown = do
  finished <- not <$> isEmptyMVar (over shared)
  if finished
    then mapM_ (SDL.destroyTexture . fst) shown
    else do
      -- ponytail: a new picture waits up to this long; a user event would wake
      -- us at once if frame timing ever shows it.
      first <- SDL.waitEventTimeout 5
      events <- maybe (pure []) (\event -> (event :) <$> SDL.pollEvents) first
      redraw <- or <$> mapM (handle shared window . SDL.eventPayload) events
      when redraw (measure shared window renderer)
      fresh <- atomicModifyIORef' (picture shared) (Nothing,)
      shown' <- case fresh of
        Nothing -> pure shown
        Just poster -> upload renderer shown poster `catch` \(_ :: SDL.SDLException) -> pure Nothing
      when (redraw || isJust fresh) (ignoringSDL (present renderer shown'))
      serve shared window renderer shown'

-- | Act on one event; True if the window needs drawing again.
handle :: Shared -> SDL.Window -> SDL.EventPayload -> IO Bool
handle shared window = \case
  SDL.QuitEvent -> False <$ ask Quit
  SDL.KeyboardEvent key
    | SDL.keyboardEventKeyMotion key == SDL.Pressed -> do
        ignoringSDL (pressed (SDL.keyboardEventRepeat key) (SDL.keysymKeycode (SDL.keyboardEventKeysym key)))
        pure False
  SDL.WindowShownEvent _ -> pure True
  SDL.WindowExposedEvent _ -> pure True
  SDL.WindowSizeChangedEvent _ -> pure True
  _ -> pure False
  where
    ask command = tryReadMVar (player shared) >>= mapM_ (`playerCommand` command)
    -- The seek steps are the terminal's.
    pressed repeated = \case
      SDL.KeycodeSpace | not repeated -> ask TogglePause
      SDL.KeycodeLeft -> ask (SeekBy (-10))
      SDL.KeycodeRight -> ask (SeekBy 30)
      SDL.KeycodeQ -> ask Quit
      SDL.KeycodeF | not repeated -> toggleFullscreen shared window
      _ -> pure ()

toggleFullscreen :: Shared -> SDL.Window -> IO ()
toggleFullscreen shared window = do
  mode <- SDL.windowMode <$> SDL.getWindowConfig window
  let entering = mode /= SDL.FullscreenDesktop
  when entering $
    writeIORef (restored shared) (if mode == SDL.Maximized then SDL.Maximized else SDL.Windowed)
  SDL.setWindowMode window =<< if entering then pure SDL.FullscreenDesktop else readIORef (restored shared)
  SDL.cursorVisible $= not entering

measure :: Shared -> SDL.Window -> SDL.Renderer -> IO ()
measure shared window renderer = ignoringSDL $ do
  SDL.V2 w h <- outputPixels window renderer
  writeIORef (outputSize shared) (fromIntegral w, fromIntegral h)

-- | The whole drawable area, which on a HiDPI screen is larger than the window.
outputPixels :: SDL.Window -> SDL.Renderer -> IO (SDL.V2 CInt)
outputPixels window renderer = do
  SDL.rendererViewport renderer $= Nothing
  SDL.get (SDL.rendererViewport renderer) >>= \case
    Just (SDL.Rectangle _ size) -> pure size
    Nothing -> SDL.get (SDL.windowSize window)

upload :: SDL.Renderer -> Shown -> Poster -> IO Shown
upload renderer shown (Poster w h rgb)
  | w <= 0 || h <= 0 || BS.length rgb < w * h * 3 = pure shown
  | otherwise = do
      let size = SDL.V2 (fromIntegral w) (fromIntegral h)
      texture <- case shown of
        Just (texture, old) | old == size -> pure texture
        _ -> do
          mapM_ (SDL.destroyTexture . fst) shown
          SDL.createTexture renderer SDL.RGB24 SDL.TextureAccessStreaming size
      -- A failed picture drops the texture with it, so none is left behind.
      _ <- SDL.updateTexture texture Nothing rgb (fromIntegral w * 3) `onException` SDL.destroyTexture texture
      pure (Just (texture, size))

-- | Centred, as large as fits in its shape, black around it.
present :: SDL.Renderer -> Shown -> IO ()
present renderer shown = do
  SDL.rendererDrawColor renderer $= SDL.V4 0 0 0 255
  SDL.clear renderer
  SDL.get (SDL.rendererViewport renderer) >>= \area ->
    forM_ ((,) <$> shown <*> area) $ \((texture, SDL.V2 w h), SDL.Rectangle _ (SDL.V2 outW outH)) -> do
      let fitted
            | outW * h <= outH * w = SDL.V2 outW (outW * h `div` w)
            | otherwise = SDL.V2 (outH * w `div` h) outH
          corner = (`div` 2) <$> (SDL.V2 outW outH - fitted)
      SDL.copy renderer texture Nothing (Just (SDL.Rectangle (SDL.P corner) fitted))
  SDL.present renderer
