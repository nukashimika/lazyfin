{- | Local (Unix) sockets for plugins; see docs/PLUGINS.md.

The plugin names its sockets in its file, as with web sites. Bytes cross the line protocol as base64.
-}
module Plugin.Socket (declaredSockets, Sockets, newSockets, socketQuestion, closeSockets) where

import Control.Applicative ((<|>))
import Control.Exception
import Control.Monad (unless)
import Data.Aeson
import qualified Data.ByteString as B
import qualified Data.ByteString.Base64 as Base64
import qualified Data.ByteString.Char8 as B8
import Data.IORef
import qualified Data.Map.Strict as Map
import Data.Text (Text)
import qualified Data.Text as T
import Data.Text.Encoding (decodeUtf8Lenient, encodeUtf8)
import Network.Socket
import Network.Socket.ByteString (recv, sendAll)
import System.Environment (lookupEnv)
import System.FilePath (isAbsolute, splitDirectories, (</>))
import System.Timeout (timeout)

-- | The sockets named by @-- socket:@ lines in the comments at the top of a file.
declaredSockets :: B.ByteString -> [Text]
declaredSockets file =
  [ path
  | line <- takeWhile heading (map (T.strip . decodeUtf8Lenient) (B8.lines file))
  , Just rest <- [T.stripPrefix "socket:" (T.strip (T.drop 2 line))]
  , let path = T.strip rest
  , not (T.null path)
  , ".." `notElem` splitDirectories (T.unpack path) -- a name says where it leads
  ]
  where
    heading l = T.null l || "--" `T.isPrefixOf` l

-- | Open connections, by plugin and socket name.
type Sockets = IORef (Map.Map (Text, Text) Socket)

newSockets :: IO Sockets
newSockets = newIORef Map.empty

closeSockets :: Sockets -> (Text -> Bool) -> IO ()
closeSockets open plugin = closeWhere open (plugin . fst)

closeWhere :: Sockets -> ((Text, Text) -> Bool) -> IO ()
closeWhere open gone = atomicModifyIORef' open (\m -> (Map.filterWithKey (\k _ -> not (gone k)) m, Map.filterWithKey (\k _ -> gone k) m)) >>= mapM_ close

data Request = Request Text Text Text Int

instance FromJSON Request where
  parseJSON = withObject "socket" $ \o ->
    Request <$> o .: "op" <*> o .: "name" <*> o .:? "data" .!= "" <*> o .:? "count" .!= 0

{- | One of @open@, @send@, @receive@ and @close@. The answer is base64: what
was received, else empty. A connection that fails is closed.
-}
socketQuestion :: Sockets -> Text -> [Text] -> Text -> IO (Either Text Text)
socketQuestion open plugin allowed question =
  case decodeStrict (encodeUtf8 question) of
    Nothing -> pure (Left "not a socket request")
    Just (Request op name payload count)
      | name `notElem` allowed -> pure (Left "this socket is not named by the plugin")
      | otherwise -> do
          let key = (plugin, name)
              drop_ = closeWhere open (== key)
              using act =
                Map.lookup key <$> readIORef open >>= \case
                  Nothing -> pure (Left "not connected")
                  Just s ->
                    try (timeout 2000000 (act s)) >>= \case
                      Right (Just got) -> pure (Right got)
                      Right Nothing -> Left "timed out" <$ drop_
                      Left (_ :: IOException) -> Left "the connection closed" <$ drop_
          case op of
            "open" -> do
              drop_
              -- macOS has no XDG_RUNTIME_DIR; its TMPDIR is the per-user equivalent.
              runtime <- (<|>) <$> lookupEnv "XDG_RUNTIME_DIR" <*> lookupEnv "TMPDIR"
              let file = T.unpack name
              case if isAbsolute file then Just file else (</> file) <$> runtime of
                Nothing -> pure (Left "neither XDG_RUNTIME_DIR nor TMPDIR is set")
                Just path ->
                  try (bracketOnError (socket AF_UNIX Stream defaultProtocol) close (\s -> s <$ connect s (SockAddrUnix path))) >>= \case
                    Left (_ :: IOException) -> pure (Left "could not connect")
                    Right s -> Right "" <$ atomicModifyIORef' open ((,()) . Map.insert key s)
            "send" -> either (pure . Left . T.pack) (\bytes -> using (\s -> "" <$ sendAll s bytes)) (Base64.decode (encodeUtf8 payload))
            "receive"
              | count < 1 || count > 1024 * 1024 -> pure (Left "receive takes 1 byte to 1 MiB")
              | otherwise -> using (\s -> decodeUtf8Lenient . Base64.encode <$> exactly s count)
            "close" -> Right "" <$ drop_
            _ -> pure (Left "unknown socket request")
  where
    exactly s n = go n []
      where
        go 0 got = pure (B.concat (reverse got))
        go left got = do
          chunk <- recv s left
          unless (not (B.null chunk)) $ ioError (userError "end of stream")
          go (left - B.length chunk) (chunk : got)
