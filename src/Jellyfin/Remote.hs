-- | LAN discovery and the server's WebSocket, through which other clients
-- control us.
module Jellyfin.Remote
  ( discover
  , discoveryReply
  , Order (..)
  , parseMessage
  , connectSocket
  ) where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (withAsync)
import Control.Exception (IOException, bracket, try)
import Control.Monad (forever)
import Core.Types
import Data.Aeson
import Data.Aeson.Types (Parser, parseMaybe)
import Data.ByteString (ByteString)
import Data.ByteString.Lazy qualified as BL
import Data.IORef
import Data.List (nubBy)
import Data.Text (Text)
import Data.Text qualified as T
import Jellyfin.Wire (ticksToSeconds)
import Network.HTTP.Client qualified as HTTP
import Network.Socket hiding (defaultPort)
import Network.Socket.ByteString (recv, sendTo)
import Network.WebSockets qualified as WS
import System.Timeout (timeout)
import Text.Read (readMaybe)
import Wuss (runSecureClientWith)

-- | Broadcast on UDP 7359 and collect answers for a second and a half.
discover :: IO [FoundServer]
discover = either (\(_ :: IOException) -> []) id <$> try search
  where
    search = bracket (socket AF_INET Datagram defaultProtocol) close $ \sock -> do
      setSocketOption sock Broadcast 1
      _ <- sendTo sock "who is JellyfinServer?" (SockAddrInet 7359 (tupleToHostAddress (255, 255, 255, 255)))
      found <- newIORef []
      _ <- timeout 1_500_000 . forever $ do
        reply <- recv sock 4096
        mapM_ (\s -> modifyIORef found (s :)) (discoveryReply reply)
      nubBy (\a b -> foundUrl a == foundUrl b) . reverse <$> readIORef found

discoveryReply :: ByteString -> Maybe FoundServer
discoveryReply bytes = decodeStrict bytes >>= parseMaybe server
  where
    server = withObject "ServerDiscoveryInfo" $ \o ->
      FoundServer <$> o .:? "Name" .!= "Jellyfin" <*> o .: "Address"

-- | A message from the server that asks us to do something.
data Order
  = PlayItems [ItemId] Double -- ^ start position of the first
  | Do Incoming
  | Ping
  | Ignore

parseMessage :: BL.ByteString -> Order
parseMessage = maybe Ignore id . (>>= parseMaybe message) . decode
  where
    message = withObject "message" $ \o ->
      (o .: "MessageType" :: Parser Text) >>= \case
        "ForceKeepAlive" -> pure Ping
        "Play" -> do
          d <- o .: "Data"
          ids <- d .: "ItemIds"
          start <- d .:? "StartPositionTicks"
          pure (PlayItems (map ItemId ids) (maybe 0 ticksToSeconds start))
        "Playstate" -> o .: "Data" >>= playstate
        "GeneralCommand" -> o .: "Data" >>= general
        _ -> pure Ignore
    playstate d =
      (d .: "Command" :: Parser Text) >>= \case
        "Stop" -> command Quit
        "Pause" -> command (SetPaused True)
        "Unpause" -> command (SetPaused False)
        "PlayPause" -> command TogglePause
        "Seek" -> d .: "SeekPositionTicks" >>= command . SeekTo . ticksToSeconds
        "Rewind" -> command (SeekBy (-10))
        "FastForward" -> command (SeekBy 30)
        "NextTrack" -> pure (Do IncomingNext)
        "PreviousTrack" -> pure (Do IncomingPrevious)
        _ -> pure Ignore
    general d = do
      name <- d .: "Name" :: Parser Text
      args <- d .:? "Arguments" .!= mempty
      case name of
        "SetVolume" -> args .: "Volume" >>= maybe (pure Ignore) (command . SetVolume) . readMaybe . T.unpack
        "ToggleMute" -> command ToggleMute
        "DisplayMessage" -> do
          header <- args .:? "Header" .!= ""
          text <- args .:? "Text" .!= ""
          pure (Do (IncomingMessage (if T.null header then text else header <> ": " <> text)))
        _ -> pure Ignore
    command = pure . Do . IncomingCommand

-- | One connection to @/socket@, authenticated by header so the token is not in
-- the URL. Calls @ready@ once connected; returns or throws when the line drops.
connectSocket :: Text -> ByteString -> IO () -> (BL.ByteString -> IO ()) -> IO ()
connectSocket base auth ready receive = do
  request <- HTTP.parseRequest (T.unpack base)
  let host = T.unpack (T.dropAround (`elem` ("[]" :: String)) (decodeHost (HTTP.host request)))
      prefix = T.unpack (T.dropWhileEnd (== '/') (decodeHost (HTTP.path request)))
      path = prefix <> "/socket"
      headers = [("Authorization", auth)]
      app conn = do
        ready
        let ping = WS.sendTextData conn ("{\"MessageType\":\"KeepAlive\"}" :: Text)
            hear =
              -- The server answers every ping; silence means a dead line.
              timeout 90_000_000 (WS.receiveData conn) >>= \case
                Nothing -> pure ()
                Just message -> do
                  case parseMessage message of
                    Ping -> ping
                    _ -> receive message
                  hear
        withAsync (forever (threadDelay 25_000_000 >> ping)) (const hear)
  if HTTP.secure request
    then runSecureClientWith host (fromIntegral (HTTP.port request)) path WS.defaultConnectionOptions headers app
    else WS.runClientWith host (HTTP.port request) path WS.defaultConnectionOptions headers app
  where
    decodeHost = T.pack . map (toEnum . fromEnum) . BL.unpack . BL.fromStrict
