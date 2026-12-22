-- | Transport. Certificates are always verified and redirects are not followed,
-- so the token only goes where the user pointed.
module Jellyfin.Http
  ( send
  , authorization
  , tokenHeader
  , query
  , parse
  , normalizeServer
  , classify
  , statusError
  , stripApiKey
  ) where

import Control.Exception (Exception (..), try)
import Core.Types hiding (Query)
import Data.Aeson
import Data.Bifunctor (first)
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as BL
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding (decodeUtf8Lenient, encodeUtf8)
import Network.HTTP.Client
import Network.HTTP.Types (Query, renderQuery, statusCode, urlEncode)
import System.Timeout (timeout)

-- | Without a scheme, assume https, except for Jellyfin's plain-http port on a
-- local network. Cleartext to anywhere else has to be asked for.
normalizeServer :: Text -> Either ApiError Text
normalizeServer raw
  | T.null s = Left BadServerUrl
  | otherwise = case parseRequest (T.unpack url) of
      Just req | not (BS.null (host req)) && BS.null (queryString req) -> Right url
      _ -> Left BadServerUrl
  where
    s = T.dropWhileEnd (== '/') (T.strip raw)
    url
      | "://" `T.isInfixOf` s = s
      | ":8096" `T.isSuffixOf` authority && local authority = "http://" <> s
      | otherwise = "https://" <> s
    authority = T.toLower (T.takeWhile (/= '/') s)

-- | Loopback, private addresses and names that only resolve on a LAN.
local :: Text -> Bool
local authority
  | "[" `T.isPrefixOf` authority = any (`T.isPrefixOf` authority) ["[::1]", "[fc", "[fd", "[fe80:"]
  | T.all (`elem` ("0123456789." :: String)) name =
      any (`T.isPrefixOf` name) (["10.", "127.", "192.168."] <> ["172." <> T.pack (show n) <> "." | n <- [16 .. 31 :: Int]])
  | otherwise = not ("." `T.isInfixOf` name) || any (`T.isSuffixOf` name) [".local", ".lan", ".home.arpa"]
  where
    name = T.takeWhile (/= ':') authority

encoded :: Text -> Text
encoded = decodeUtf8Lenient . urlEncode True . encodeUtf8

-- | A rendered query string, with the leading @?@.
query :: [(Text, Text)] -> Text
query = decodeUtf8Lenient . renderQuery True . encodeQuery

-- | For the player. No commas: mpv splits its header list on them.
tokenHeader :: Secret -> Secret
tokenHeader (Secret token) = Secret ("Authorization: MediaBrowser Token=\"" <> encoded token <> "\"")

encodeQuery :: [(Text, Text)] -> Query
encodeQuery q = [(encodeUtf8 k, Just (encodeUtf8 v)) | (k, v) <- q]

authorization :: Text -> Maybe Secret -> BS.ByteString
authorization device token =
  encodeUtf8 . ("MediaBrowser " <>) . T.intercalate ", " $
    [k <> "=\"" <> encoded v <> "\"" | (k, v) <- fields]
  where
    fields =
      [("Client", "Lazyfin"), ("Device", "Terminal"), ("DeviceId", device), ("Version", "0.1.0")]
        <> [("Token", t) | Just (Secret t) <- [token]]

parse :: (FromJSON a) => BL.ByteString -> Either ApiError a
parse = first (BadResponse . T.pack) . eitherDecode

send :: Manager -> Text -> BS.ByteString -> BS.ByteString -> Text -> [(Text, Text)] -> Maybe Value -> IO (Either ApiError BL.ByteString)
send manager base auth verb path params body =
  case parseRequest (T.unpack (base <> path)) of
    Nothing -> pure (Left BadServerUrl)
    Just initial -> do
      let request =
            setQueryString
              (encodeQuery params)
              initial
                { method = verb
                , requestHeaders =
                    [("Authorization", auth), ("Accept", "application/json")]
                      <> [("Content-Type", "application/json") | Just _ <- [body]]
                , requestBody = maybe mempty (RequestBodyLBS . encode) body
                , redirectCount = 0
                , responseTimeout = responseTimeoutMicro 15_000_000
                }
      -- responseTimeout stops at the headers; this also bounds a stalled body.
      outcome <- timeout 30_000_000 (try (httpLbs request manager))
      pure $ case outcome of
        Nothing -> Left TimedOut
        Just (Left e) -> Left (classify e)
        Just (Right response) ->
          let code = statusCode (responseStatus response)
           in if code >= 200 && code < 300
                then Right (responseBody response)
                else Left (statusError code)

statusError :: Int -> ApiError
statusError = \case
  401 -> Unauthorized
  403 -> Forbidden
  404 -> NotFound
  code -> HttpStatus code

-- | Never carries the request, which holds the token and possibly the password.
classify :: HttpException -> ApiError
classify = \case
  InvalidUrlException _ _ -> BadServerUrl
  HttpExceptionRequest _ content -> case content of
    ResponseTimeout -> TimedOut
    ConnectionTimeout -> TimedOut
    ConnectionFailure e -> Unreachable (firstLine e)
    InternalException e
      | any (`T.isInfixOf` T.pack (displayException e)) ["Handshake", "Certificate", "TLS", "Tls"] -> TlsFailure
      | otherwise -> Unreachable (firstLine e)
    StatusCodeException response _ -> statusError (statusCode (responseStatus response))
    _ -> BadResponse "invalid HTTP exchange"
  where
    firstLine e = T.takeWhile (/= '\n') (T.pack (displayException e))

-- | Jellyfin puts @api_key@ into transcoding URLs. We authenticate by header,
-- so drop it: URLs are not treated as secrets.
stripApiKey :: Text -> Text
stripApiKey u = case T.breakOn "?" u of
  (_, "") -> u
  (base, params) ->
    let kept = filter (not . isKey) (T.splitOn "&" (T.drop 1 params))
     in if null kept then base else base <> "?" <> T.intercalate "&" kept
  where
    isKey p = T.toLower (T.takeWhile (/= '=') p) `elem` ["api_key", "apikey"]

