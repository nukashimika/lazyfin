{- | A sound clip and a still picture cut from what is being played
(cbits/lf_clip.h). The media is opened a second time, so the player is not
touched; a converted stream is left alone and its original file read instead.
-}
module Playback.Clip (clipAudio, grabFrame) where

import Control.Applicative ((<|>))
import Control.Concurrent
import Control.Exception
import Core.Types
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Unsafe (unsafePackMallocCStringLen)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding (decodeUtf8Lenient, encodeUtf8)
import Foreign
import Foreign.C.String (CString)
import Foreign.C.Types
import Jellyfin.Http (stripApiKey)
import System.Timeout (timeout)

#include "lf_clip.h"

foreign import ccall safe "lf_clip_audio"
  lfClipAudio :: CString -> CString -> CInt -> CString -> CDouble -> CDouble -> Ptr CInt -> Ptr CSize -> CString -> IO (Ptr Word8)

foreign import ccall safe "lf_clip_frame"
  lfClipFrame :: CString -> CString -> CDouble -> Ptr CInt -> Ptr CSize -> CString -> IO (Ptr Word8)

-- | MP3 of the selected audio track (Nothing: the one playback started with)
-- from start to end, in seconds of the player's position; at most 60 s.
clipAudio :: PlayRequest -> Maybe Track -> Double -> Double -> IO (Either Text ByteString)
clipAudio req selected from end
  | not (finite from && finite end && end > start) = pure (Left "There is no time span to cut")
  | end - start > #{const LF_CLIP_MAX_SECONDS} = pure (Left "A clip is at most 60 seconds long")
  | otherwise = withSource req $ \url original -> do
      let audio = case selected of
            Just t | trackKind t == AudioTrack -> Just t
            _ -> Nothing
          -- A converted stream carries one audio track under numbers of its
          -- own: which one of the file's it is was settled when it was asked for.
          (track, language) = case original of
            Just o -> (originalAudio o, originalLanguage o <|> (audio >>= trackLanguage))
            Nothing -> (trackId <$> audio <|> playAudioTrack req, Nothing)
      cut req url $ \curl header stop size err ->
        maybeWith withText language $ \clanguage ->
          lfClipAudio curl header (maybe 0 fromIntegral track) clanguage (realToFrac start) (realToFrac end) stop size err
  where
    start = max 0 from

-- | JPEG of the picture at this position, without subtitles.
grabFrame :: PlayRequest -> Double -> IO (Either Text ByteString)
grabFrame req at
  | not (finite at) = pure (Left "There is no such time")
  | otherwise = withSource req $ \url _ ->
      cut req url $ \curl header -> lfClipFrame curl header (realToFrac (max 0 at))

finite :: Double -> Bool
finite x = not (isNaN x || isInfinite x)

withSource :: PlayRequest -> (Text -> Maybe Original -> IO (Either Text a)) -> IO (Either Text a)
withSource req act = case playOriginal req of
  Just o -> act (originalUrl o) (Just o)
  Nothing
    | playMethod req == DirectPlay -> act (playUrl req) Nothing
    | otherwise -> pure (Left "Nothing can be cut from a live stream")

{- | Run one call on a thread of its own. Giving up on it, by the time limit or
an exception, raises the stop flag; the call then ends and frees what it holds.
Nobody waits for that: a name lookup cannot be interrupted.
-}
cut ::
  PlayRequest ->
  Text ->
  (CString -> CString -> Ptr CInt -> Ptr CSize -> CString -> IO (Ptr Word8)) ->
  IO (Either Text ByteString)
cut req url call = do
  stop <- mallocForeignPtr
  withForeignPtr stop (`poke` 0)
  done <- newEmptyMVar
  let halt = withForeignPtr stop (`poke` 1)
      header = reveal (playAuthHeader req)
      run =
        withText (stripApiKey url) $ \curl ->
          maybeWith withText (if T.null header then Nothing else Just header) $ \cheader ->
            withForeignPtr stop $ \cstop -> alloca $ \size -> allocaBytes #{const LF_CLIP_ERROR} $ \err -> do
              bytes <- call curl cheader cstop size err
              if bytes == nullPtr
                then Left . decodeUtf8Lenient <$> BS.packCString err
                else do
                  n <- peek size
                  Right <$> unsafePackMallocCStringLen (castPtr bytes, fromIntegral n)
  mask $ \restore -> do
    _ <- forkIO (try run >>= putMVar done)
    got <- restore (timeout timeLimit (readMVar done)) `onException` halt
    case got of
      Nothing -> Left "It took too long" <$ halt
      Just (Left e) -> throwIO (e :: SomeException)
      Just (Right result) -> pure result
  where
    timeLimit = 60_000_000

withText :: Text -> (CString -> IO a) -> IO a
withText = BS.useAsCString . encodeUtf8
