-- | Playback in Lazyfin's own window (cbits/window.h).
module Playback.Window (windowed) where

import Control.Concurrent
import Control.Exception (finally)
import Control.Monad
import Core.Types
import Data.ByteString qualified as BS
import Data.ByteString.Unsafe (unsafeUseAsCString)
import Data.Text qualified as T
import Data.Text.Encoding (encodeUtf8)
import Foreign hiding (void)
import Foreign.C
import Playback.Native (Sink (..))

data Window

foreign import ccall safe "lf_window_open" windowOpen :: CString -> IO (Ptr Window)
foreign import ccall safe "lf_window_close" windowClose :: Ptr Window -> IO ()
foreign import ccall unsafe "lf_window_size" windowSize :: Ptr Window -> Ptr CInt -> Ptr CInt -> IO ()
foreign import ccall safe "lf_window_show" windowShow :: Ptr Window -> Ptr Word8 -> CInt -> CInt -> IO ()
foreign import ccall safe "lf_window_key" windowKey :: Ptr Window -> CInt -> IO CInt

{- | Open a window, play into it, and close it when playback is over. Its keys
and close button act on the player like the terminal's.
-}
windowed :: (Sink -> StartPlayer) -> StartPlayer
windowed start req emit = do
  window <- BS.useAsCString (encodeUtf8 (playTitle req)) windowOpen
  closed <- newEmptyMVar
  if window == nullPtr
    then do
      void $ forkFinally (emit (Ended (Failed (T.pack "Cannot open a window")))) (\_ -> putMVar closed ())
      pure (Player (\_ -> pure ()) (readMVar closed))
    else do
      player <- start (sink window) req emit
      over <- newEmptyMVar
      _ <- forkFinally (playerWait player) (\_ -> putMVar over ())
      let serve = do
            finished <- tryReadMVar over
            when (null finished) $ do
              request <- windowKey window 50
              mapM_ (playerCommand player) (meaning request)
              serve
      _ <- forkFinally (serve `finally` windowClose window) (\_ -> putMVar closed ())
      pure player{playerWait = readMVar closed}

-- | The LF_WINDOW_* requests; the seek steps are the terminal's.
meaning :: CInt -> Maybe PlayerCommand
meaning = \case
  1 -> Just TogglePause
  2 -> Just (SeekBy (-10))
  3 -> Just (SeekBy 30)
  4 -> Just Quit
  _ -> Nothing

sink :: Ptr Window -> Sink
sink window =
  Sink
    { sinkSize = alloca $ \w -> alloca $ \h -> do
        windowSize window w h
        (,) . fromIntegral <$> peek w <*> (fromIntegral <$> peek h),
      sinkShow = \(Poster w h rgb) ->
        when (BS.length rgb >= w * h * 3) $ unsafeUseAsCString rgb $ \pixels ->
          windowShow window (castPtr pixels) (fromIntegral w) (fromIntegral h),
      sinkEnd = pure ()
    }
