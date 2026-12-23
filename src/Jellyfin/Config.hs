-- | State in @$XDG_CONFIG_HOME/lazyfin@: @session.json@ (the access token,
-- never the password; mode 0600), @device-id@ and @prefs.json@.
module Jellyfin.Config
  ( Session (..)
  , defaultConfigDir
  , loadSession
  , saveSession
  , clearSession
  , deviceId
  , loadPreferences
  , savePreferences
  , writePrivate
  ) where

import Control.Applicative ((<|>))
import Control.Exception (IOException, bracketOnError, try)
import Control.Monad (when)
import Core.Types (Prefs (..), Secret (..), defaultPrefs)
import Data.Aeson
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as BL
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding (decodeUtf8Lenient, encodeUtf8)
import Numeric (showHex)
import System.Directory
import System.FilePath ((</>))
import System.IO

data Session = Session
  { sessionServer :: Text
    -- ^ Normalised base URL, no trailing slash.
  , sessionUserName :: Text
  , sessionToken :: Secret
  }
  deriving stock (Eq, Show)

instance ToJSON Session where
  toJSON (Session server name (Secret token)) =
    object ["server" .= server, "userName" .= name, "token" .= token]

instance FromJSON Session where
  parseJSON = withObject "session" $ \o ->
    Session <$> o .: "server" <*> o .: "userName" <*> (Secret <$> o .: "token")

defaultConfigDir :: IO FilePath
defaultConfigDir = getXdgDirectory XdgConfig "lazyfin"

-- | 'Nothing' when there is no usable saved session: log in again.
loadSession :: FilePath -> IO (Maybe Session)
loadSession dir =
  either (\(_ :: IOException) -> Nothing) decodeStrict
    <$> try (BS.readFile (dir </> "session.json"))

saveSession :: FilePath -> Session -> IO ()
saveSession dir = writePrivate dir "session.json" . BL.toStrict . encode

clearSession :: FilePath -> IO ()
clearSession dir = do
  let path = dir </> "session.json"
  exists <- doesFileExist path
  when exists (removeFile path)

-- | Missing or unreadable preferences are the defaults.
loadPreferences :: FilePath -> IO Prefs
loadPreferences dir = do
  saved <- try (BS.readFile (dir </> "prefs.json"))
  pure $ case saved of
    Left (_ :: IOException) -> defaultPrefs
    Right bytes -> maybe defaultPrefs unStored (decodeStrict bytes)

-- | Best effort: an unwritable config only loses the change.
savePreferences :: FilePath -> Prefs -> IO ()
savePreferences dir prefs = do
  _ <- try @IOException (writePrivate dir "prefs.json" (BL.toStrict (encode (Stored prefs))))
  pure ()

newtype Stored = Stored {unStored :: Prefs}

instance ToJSON Stored where
  toJSON (Stored (Prefs audio subtitle subtitles bitrate speed autoplay theme ascii delay plugin)) =
    object
      [ "audioLanguage" .= audio
      , "subtitleLanguage" .= subtitle
      , "subtitles" .= subtitles
      , "maxBitrate" .= bitrate
      , "speed" .= speed
      , "autoplayNext" .= autoplay
      , "theme" .= theme
      , "asciiOnly" .= ascii
      , "audioDelay" .= delay
      , "pluginTheme" .= plugin
      ]

instance FromJSON Stored where
  parseJSON = withObject "prefs" $ \o -> do
    let Prefs audio subtitle subtitles bitrate speed autoplay theme ascii delay plugin = defaultPrefs
    fmap Stored $
      Prefs
        <$> o .:? "audioLanguage" .!= audio
        <*> o .:? "subtitleLanguage" .!= subtitle
        <*> o .:? "subtitles" .!= subtitles
        <*> ((<|> bitrate) <$> o .:? "maxBitrate")
        <*> o .:? "speed" .!= speed
        <*> o .:? "autoplayNext" .!= autoplay
        <*> o .:? "theme" .!= theme
        <*> o .:? "asciiOnly" .!= ascii
        <*> o .:? "audioDelay" .!= delay
        <*> ((<|> plugin) <$> o .:? "pluginTheme")

-- | Random identifier the server uses to tell installations apart.
deviceId :: FilePath -> IO Text
deviceId dir = do
  saved <- try (BS.readFile (dir </> "device-id"))
  case saved of
    Right bytes | not (BS.null bytes) -> pure (decodeUtf8Lenient bytes)
    (_ :: Either IOException BS.ByteString) -> do
      fresh <- withBinaryFile "/dev/urandom" ReadMode $ \h ->
        T.pack . concatMap byte . BS.unpack <$> BS.hGet h 16
      -- An unwritable config only means a new identifier next time.
      _ <- try @IOException (writePrivate dir "device-id" (encodeUtf8 fresh))
      pure fresh
  where
    byte b = (if b < 16 then ('0' :) else id) (showHex b "")

-- | Atomic; the file is created 0600 ('openBinaryTempFile' does that).
writePrivate :: FilePath -> FilePath -> BS.ByteString -> IO ()
writePrivate dir name bytes = do
  createDirectoryIfMissing True dir
  bracketOnError
    (openBinaryTempFile dir (name <> ".tmp"))
    (\(tmp, h) -> hClose h >> removeFile tmp)
    (\(tmp, h) -> BS.hPut h bytes >> hClose h >> renameFile tmp (dir </> name))
