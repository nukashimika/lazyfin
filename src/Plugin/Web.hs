{- | Web requests made on a plugin's behalf; see docs/PLUGINS.md.

The plugin names its sites in its file, and every request and redirect
is held to that list. Nothing is added to a request but
what the plugin gave: no token, no cookies, no proxy.
-}
module Plugin.Web
  ( Site (..)
  , declaredSites
  , siteName
  , Reach (..)
  , reach
  , Call (..)
  , redirect
  , checkUrl
  , Limits (..)
  , limits
  , Net (..)
  , newNet
  , fetch
  , webQuestion
  , webPrelude
  ) where

import Control.Applicative ((<|>))
import Control.Concurrent (forkIO, newEmptyMVar, putMVar, takeMVar, threadDelay)
import Control.Exception
import Data.Aeson
import qualified Data.Aeson.Key as Key
import Data.Bits (shiftR, (.&.))
import qualified Data.ByteString as B
import qualified Data.ByteString.Char8 as B8
import qualified Data.ByteString.Lazy as BL
import qualified Data.CaseInsensitive as CI
import Data.Char (isAsciiLower, isDigit)
import Data.Default (def)
import Data.List (find)
import qualified Data.Map.Strict as Map
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import qualified Data.Text as T
import Data.Text.Encoding (decodeUtf8Lenient, encodeUtf8)
import Data.Word (Word16, Word8)
import qualified Network.Connection as NC
import Network.HTTP.Client
import Network.HTTP.Client.Internal (Connection)
import Network.HTTP.Types (statusCode)
import Network.Socket
import Network.URI (parseURIReference, relativeTo, uriFragment, uriToString)
import System.Timeout (timeout)
import Text.Read (readMaybe)

-- * Sites

-- | A host a plugin may talk to, and whether it may be on the home network.
data Site = Site {siteHost :: Text, sitePort :: Int, siteHome :: Bool}
  deriving stock (Eq, Show)

{- | The sites named in the comments at the top of a plugin file:

> -- site: api.example.com
> -- home site: nas.local:8443

Exact names only; the port is 443 unless given.
-}
declaredSites :: B.ByteString -> Either Text [Site]
declaredSites = fmap concat . mapM declared . takeWhile heading . map (T.strip . decodeUtf8Lenient) . B8.lines
  where
    heading l = T.null l || "--" `T.isPrefixOf` l
    declared l = case T.words (T.drop 2 l) of
      ["site:", name] -> (: []) <$> site False name
      ["home", "site:", name] -> (: []) <$> site True name
      w | take 1 w == ["site:"] || take 2 w == ["home", "site:"] -> Left ("unreadable site line: " <> T.take 80 l)
      _ -> Right []
    site home raw = maybe (Left ("not a site: " <> T.take 80 raw)) Right $ do
      let name = T.toLower raw
          (host, rest)
            | "[" `T.isPrefixOf` name = let (a, b) = T.breakOn "]" (T.drop 1 name) in (a, T.drop 1 b)
            | otherwise = T.breakOn ":" name
          hostChar c = isAsciiLower c || isDigit c || c `elem` (".-" :: String) || ("[" `T.isPrefixOf` name && c == ':')
      if T.null host || not (T.all hostChar host) then Nothing else Just ()
      port <- case T.stripPrefix ":" rest of
        Nothing | T.null rest -> Just 443
        Just digits | T.all isDigit digits, Just n <- readMaybe (T.unpack digits), n > 0, n < (65536 :: Integer) -> Just (fromInteger n)
        _ -> Nothing
      pure (Site host port home)

-- | As shown to the user.
siteName :: Site -> Text
siteName (Site host port home) =
  (if T.any (== ':') host then "[" <> host <> "]" else host)
    <> (if port == 443 then "" else ":" <> T.pack (show port))
    <> (if home then " (home network)" else "")

-- * Addresses

data Reach = Internet | Home | Never
  deriving stock (Eq, Show)

-- | Where an address leads.
reach :: SockAddr -> Reach
reach = \case
  SockAddrInet _ a -> let (b1, b2, b3, b4) = hostAddressToTuple a in four b1 b2 b3 b4
  SockAddrInet6 _ _ a _ -> six (hostAddress6ToTuple a)
  _ -> Never
  where
    four :: Word8 -> Word8 -> Word8 -> Word8 -> Reach
    four a b c _
      | a == 0 || a >= 224 = Never -- "this network", multicast, reserved, broadcast
      | a == 10 || a == 127 = Home
      | a == 100 && b >= 64 && b < 128 = Home -- carrier NAT, Tailscale
      | a == 169 && b == 254 = Home
      | a == 172 && b >= 16 && b < 32 = Home
      | a == 192 && b == 168 = Home
      | a == 192 && b == 0 && (c == 0 || c == 2) = Never
      | a == 192 && b == 88 && c == 99 = Never
      | a == 198 && (b == 18 || b == 19) = Never
      | a == 198 && b == 51 && c == 100 = Never
      | a == 203 && b == 0 && c == 113 = Never
      | otherwise = Internet
    six (0, 0, 0, 0, 0, 0, 0, 1) = Home
    six (0, 0, 0, 0, 0, 0xffff, x, y) = embedded x y -- IPv4-mapped
    six (0x64, 0xff9b, 0, 0, 0, 0, x, y) = embedded x y -- NAT64
    six (a, b, c, _, _, _, _, _)
      | a .&. 0xfe00 == 0xfc00 = Home -- unique local
      | a .&. 0xffc0 == 0xfe80 = Home -- link local
      | a .&. 0xe000 /= 0x2000 = Never -- all else outside global unicast
      | a == 0x2001 && b < 0x200 = Never -- protocol assignments, Teredo among them
      | a == 0x2001 && b == 0x0db8 = Never
      | a == 0x2002 = embedded b c -- 6to4
      | a == 0x3fff && b < 0x1000 = Never
      | otherwise = Internet
    embedded :: Word16 -> Word16 -> Reach
    embedded x y = four (hi x) (lo x) (hi y) (lo y)
    hi w = fromIntegral (w `shiftR` 8)
    lo = fromIntegral

-- | This machine itself.
loopback :: SockAddr -> Bool
loopback = \case
  SockAddrInet _ a -> let (b1, _, _, _) = hostAddressToTuple a in b1 == 127
  SockAddrInet6 _ _ a _ -> hostAddress6ToTuple a == (0, 0, 0, 0, 0, 0, 0, 1)
  _ -> False

-- * Requests

data Call = Call
  { callMethod :: Text
  , callUrl :: Text
  , callHeaders :: [(Text, Text)]
  , callBody :: Text
  , callRetry :: Bool -- ^ a read is tried again when the server says to wait
  }
  deriving stock (Eq, Show)

instance FromJSON Call where
  parseJSON = withObject "request" $ \o ->
    Call
      <$> (T.toUpper <$> o .:? "method" .!= "GET")
      <*> o .: "url"
      <*> (Map.toList <$> o .:? "headers" .!= mempty)
      <*> o .:? "body" .!= ""
      <*> o .:? "retry" .!= False

{- | The request and the site it goes to, or why it may not. Plain HTTP is
only for a home site that is named as this machine.
-}
checkUrl :: [Site] -> Text -> Either Text (Request, Site)
checkUrl sites url
  | T.any (\c -> c <= ' ' || c > '~' || c == '\\') url = Left "the address has characters that must be percent-encoded"
  | otherwise = case T.stripPrefix "https://" lower <|> T.stripPrefix "http://" lower of
      Nothing -> Left httpsOnly
      Just rest
        | T.any (== '@') (T.takeWhile (`notElem` ("/?#" :: String)) rest) -> Left "no user names in addresses"
        | Just request <- parseRequest (T.unpack url) ->
            let name = T.toLower (decodeUtf8Lenient (B8.pack (strippedHostName (B8.unpack (host request)))))
                found = find (\s -> siteHost s == name && sitePort s == port request) sites
                local = name `elem` ["127.0.0.1", "::1", "localhost"] && all siteHome found
             in if not (secure request || local)
                  then Left httpsOnly
                  else case found of
                    Just site -> Right (request, site)
                    Nothing -> Left (T.take 100 name <> ":" <> T.pack (show (port request)) <> " is not one of this plugin's sites")
        | otherwise -> Left "not an address"
  where
    lower = T.toLower url

httpsOnly :: Text
httpsOnly = "only https addresses are allowed"

{- | What follows a response: 'Nothing' when it is the answer, else the next
request, or why it may not be made. Another origin gets none of the plugin's
headers but the harmless ones, so a key does not follow a redirect.
-}
redirect :: [Site] -> Call -> Int -> Maybe Text -> Either Text (Maybe Call)
redirect sites call status location
  | status `notElem` [301, 302, 303, 307, 308] = Right Nothing
  | Just to <- location = do
      url <- maybe (Left "redirected to something that is not an address") Right $ do
        from <- parseURIReference (T.unpack (callUrl call))
        given <- parseURIReference (T.unpack to)
        pure (T.pack (uriToString id (given `relativeTo` from){uriFragment = ""} ""))
      let refused = Left . ("redirect refused: " <>)
      (onward, next) <- either refused Right (checkUrl sites url)
      (here, now) <- checkUrl sites (callUrl call)
      -- A server reached over HTTPS cannot send the plugin to plain HTTP.
      if secure here && not (secure onward) then refused httpsOnly else Right ()
      let toGet = status == 303 && callMethod call /= "HEAD" || status `elem` [301, 302] && callMethod call == "POST"
          harmless (k, _) = T.toLower k `elem` ["accept", "accept-language", "content-type", "user-agent"]
          kept
            | (siteHost next, sitePort next) == (siteHost now, sitePort now) = callHeaders call
            | otherwise = filter harmless (callHeaders call)
      pure . Just $
        call
          { callUrl = url
          , callMethod = if toGet then "GET" else callMethod call
          , callBody = if toGet then "" else callBody call
          , callHeaders = if toGet then filter ((/= "content-type") . T.toLower . fst) kept else kept
          }
  | otherwise = Right Nothing

{- | The sizes only keep memory from being filled: no plugin's own request comes
near them. A body that large takes longer than a short time limit allows, so
what is short is how long the other end may say nothing.
-}
data Limits = Limits
  { timeLimit :: Int -- ^ microseconds to a response, and between parts of it
  , totalLimit :: Int -- ^ microseconds for one try, redirects included
  , responseLimit :: Int -- ^ bytes, after decompression
  , requestLimit :: Int -- ^ bytes of body
  , redirectLimit :: Int
  , waitLimit :: Int -- ^ the longest "Retry-After" obeyed, seconds
  }

limits :: Limits
limits = Limits 10000000 600000000 (256 * 1024 * 1024) (256 * 1024 * 1024) 5 30

-- | The two things that touch the network, apart so that tests can stand in.
data Net = Net
  { resolve :: String -> Int -> IO [SockAddr]
  , dial :: String -> SockAddr -> IO Connection -- ^ TLS to this address, certified for this name
  , dialPlain :: SockAddr -> IO Connection -- ^ no TLS: only ever given a loopback address
  }

newNet :: IO Net
newNet = do
  context <- NC.initConnectionContext
  let lookUp name p = do
        box <- newEmptyMVar
        -- getAddrInfo cannot be interrupted, so the time limit waits beside it.
        _ <- forkIO . (try @SomeException (getAddrInfo (Just defaultHints{addrSocketType = Stream}) (Just name) (Just (show p))) >>=) $ putMVar box
        takeMVar box >>= either throwIO (pure . map addrAddress)
      connected address use =
        bracketOnError (socket (family address) Stream defaultProtocol) close $ \s -> do
          connect s address
          use s
      connectTo name address =
        connected address $ \s -> do
          c <- NC.connectFromSocket context s (NC.ConnectionParams name 443 (Just def) Nothing)
          makeConnection
            (NC.connectionGetChunk c)
            (NC.connectionPut c)
            (NC.connectionClose c `catch` \(_ :: IOException) -> pure ())
      family = \case
        SockAddrInet6{} -> AF_INET6
        _ -> AF_INET
  pure (Net lookUp connectTo (\address -> connected address (`socketConnection` 8192)))

newtype Refused = Refused Text
  deriving stock (Show)

instance Exception Refused

{- | Connect to one of the site's addresses that it may use. The address that is
checked is the one connected to, so a second lookup cannot change the answer.

ponytail: addresses are tried one after another, not raced.
-}
reachSite :: Net -> Bool -> Site -> String -> Int -> IO Connection
reachSite net plain site name p = do
  found <- resolve net name p
  let permitted a
        | plain = loopback a
        | otherwise = case reach a of
            Internet -> True
            Home -> siteHome site
            Never -> False
      attempt [] = throwIO (Refused ("could not connect to " <> siteHost site))
      attempt (a : more) =
        try (if plain then dialPlain net a else dial net name a) >>= \case
          Right c -> pure c
          Left e
            | Just (_ :: SomeAsyncException) <- fromException e -> throwIO e
            | null more -> throwIO e
            | otherwise -> attempt more
  case filter permitted found of
    [] | not (null found) -> throwIO (Refused (siteHost site <> if plain then " does not lead to this machine" else " is at a local or reserved address"))
    usable -> attempt usable

tooLong :: Text
tooLong = "the request took too long"

-- | One request, no redirects followed.
once_ :: Net -> Limits -> Request -> Site -> IO (Int, [(Text, Text)], B.ByteString)
once_ net bounds request site = do
  let to plain = pure $ \_ name p -> reachSite net plain site (strippedHostName name) p
  manager <-
    newManager . managerSetProxy noProxy $
      defaultManagerSettings
        { managerTlsConnection = to False
        , managerRawConnection = to True
        , managerIdleConnectionCount = 0
        }
  -- Sending is part of the wait for a response: allow for 1 MiB a second.
  let sending = case requestBody request of
        RequestBodyBS body -> B.length body
        _ -> 0
  bracket (inTime (timeLimit bounds + sending) (responseOpen request manager)) responseClose $ \response -> do
    let soFar size chunks = do
          chunk <- inTime (timeLimit bounds) (brRead (responseBody response))
          let size' = size + B.length chunk
          if B.null chunk
            then pure (B.concat (reverse chunks))
            else
              if size' > responseLimit bounds
                then throwIO (Refused "the response is too large")
                else soFar size' (chunk : chunks)
    body <- soFar 0 []
    let text = decodeUtf8Lenient
        headers = Map.fromListWith (flip (\a b -> a <> ", " <> b)) [(T.toLower (text (CI.original k)), text v) | (k, v) <- responseHeaders response]
    pure (statusCode (responseStatus response), Map.toList headers, body)
  where
    inTime microseconds act = timeout microseconds act >>= maybe (throwIO (Refused tooLong)) pure

prepare :: Limits -> [Site] -> Call -> Either Text (Request, Site)
prepare bounds sites call = do
  (request, site) <- checkUrl sites (callUrl call)
  let body = encodeUtf8 (callBody call)
      token c = c > ' ' && c <= '~' && c `notElem` ("()<>@,;:\\\"/[]?={}" :: String)
      bad (k, v) =
        T.null k
          || not (T.all token k)
          || T.any (\c -> c == '\r' || c == '\n' || c == '\0') v
          || T.toLower k `elem` ["host", "content-length", "transfer-encoding", "connection", "upgrade", "te", "trailer", "expect"]
          || "proxy-" `T.isPrefixOf` T.toLower k
  if callMethod call `notElem` ["GET", "HEAD", "POST", "PUT", "PATCH", "DELETE"] then Left "unknown method" else Right ()
  if any bad (callHeaders call) then Left "a header is not allowed" else Right ()
  if B.length body > requestLimit bounds then Left "the request is too large" else Right ()
  let given = [(CI.mk (encodeUtf8 k), encodeUtf8 v) | (k, v) <- callHeaders call]
  pure
    ( request
        { method = encodeUtf8 (callMethod call)
        , requestHeaders = given ++ [("User-Agent", "lazyfin") | "user-agent" `notElem` map fst given]
        , requestBody = RequestBodyBS body
        , redirectCount = 0
        , cookieJar = Nothing
        , proxy = Nothing
        , responseTimeout = responseTimeoutNone -- 'timeLimit' covers it
        }
    , site
    )

{- | Make a request for a plugin with these declared sites. Any status is an
answer. A 'Left' names at most the host: never the path, query or headers.
-}
fetch :: Net -> Limits -> [Site] -> Call -> IO (Either Text Value)
fetch net bounds sites first = tries (2 :: Int)
  where
    tries left =
      attempt >>= \case
        Right (status, headers, _)
          | callRetry first
          , left > 0
          , callMethod first `elem` ["GET", "HEAD"]
          , status == 429 || status == 503
          , Just seconds <- lookup "retry-after" headers >>= readMaybe . T.unpack
          , seconds >= 0 && seconds <= waitLimit bounds ->
              threadDelay (seconds * 1000000) >> tries (left - 1)
        Right (status, headers, body) ->
          pure . Right $
            object
              [ "status" .= status
              , "headers" .= object [Key.fromText k .= v | (k, v) <- headers]
              , "body" .= decodeUtf8Lenient body
              ]
        Left why -> pure (Left why)

    attempt =
      try (timeout (totalLimit bounds) (follow (redirectLimit bounds) first)) >>= \case
        Right done -> pure (fromMaybe (Left tooLong) done)
        Left e
          | Just (_ :: SomeAsyncException) <- fromException e -> throwIO e
          | otherwise -> pure (Left (explain e))

    follow hops call = case prepare bounds sites call of
      Left why -> pure (Left why)
      Right (request, site) -> do
        got@(status, headers, _) <- once_ net bounds request site
        case redirect sites call status (lookup "location" headers) of
          Left why -> pure (Left why)
          Right Nothing -> pure (Right got)
          Right (Just next)
            | hops <= 0 -> pure (Left "too many redirects")
            | otherwise -> follow (hops - 1) next

    -- Exceptions carry the request, headers and all: none is ever shown.
    explain e
      | Just (Refused why) <- fromException e = why
      | Just (HttpExceptionRequest _ (InternalException inner)) <- fromException e = explain inner
      | Just (HttpExceptionRequest _ (ConnectionFailure inner)) <- fromException e = explain inner
      | otherwise = "the request failed"

-- | What a plugin's @web:@ question gets back.
webQuestion :: Net -> [Site] -> Text -> IO (Either Text Value)
webQuestion net sites question = case eitherDecode (BL.fromStrict (encodeUtf8 question)) of
  Left _ -> pure (Left "a request takes url, method, headers, body and retry; headers and body are text")
  Right call -> fetch net limits sites call

{- | @lazyfin.web@ and @lazyfin.rest@, to be appended to the prelude in
"Plugin", whose locals @ask@ and @moving@ it uses.
-}
webPrelude :: B.ByteString
webPrelude =
  B8.pack . unlines $
    [ "function lazyfin.web(request)"
    , "  if type(request) == 'table' and type(request.body) == 'string' then moving(#request.body) end"
    , "  local text, why = lazyfin.json.encode(request)"
    , "  if not text then return nil, why end"
    , "  return ask('web:' .. text)"
    , "end"
    , "local function escape(x)"
    , "  return (tostring(x):gsub('[^A-Za-z0-9%-%._~]', function(c) return string.format('%%%02X', c:byte()) end))"
    , "end"
    , "function lazyfin.rest(base, defaults)"
    , "  base = base:gsub('/+$', '')"
    , "  local function send(method, path, query, body)"
    , "    local url = base"
    , "    if path and path ~= '' then url = url .. '/' .. path:gsub('^/+', '') end"
    , "    local keys, pairs_ = {}, {}"
    , "    for k in next, query or {} do keys[#keys + 1] = k end"
    , "    table.sort(keys)"
    , "    for _, k in ipairs(keys) do pairs_[#pairs_ + 1] = escape(k) .. '=' .. escape(query[k]) end"
    , "    if #pairs_ > 0 then url = url .. (url:find('?', 1, true) and '&' or '?') .. table.concat(pairs_, '&') end"
    , "    local headers, typed = { Accept = 'application/json' }, false"
    , "    for k, v in next, defaults or {} do"
    , "      headers[k] = v"
    , "      if k:lower() == 'content-type' then typed = true end"
    , "    end"
    , "    if type(body) == 'table' then"
    , "      local text, why = lazyfin.json.encode(body)"
    , "      if not text then return nil, why end"
    , "      body = text"
    , "      if not typed then headers['Content-Type'] = 'application/json' end"
    , "    end"
    , "    local got, why = lazyfin.web({ method = method, url = url, headers = headers, body = body, retry = true })"
    , "    if not got then return nil, why end"
    , "    if got.status < 200 or got.status > 299 then return nil, 'HTTP ' .. got.status, got.status end"
    , "    if got.body == '' then return true end"
    , "    if not (got.headers['content-type'] or ''):lower():find('json', 1, true) then return got.body end"
    , "    local value, bad = lazyfin.json.decode(got.body)"
    , "    if bad then return nil, bad end"
    , "    if value == nil then return true end"
    , "    return value"
    , "  end"
    , "  return {"
    , "    get = function(path, query) return send('GET', path, query) end,"
    , "    post = function(path, body, query) return send('POST', path, query, body) end,"
    , "    put = function(path, body, query) return send('PUT', path, query, body) end,"
    , "    patch = function(path, body, query) return send('PATCH', path, query, body) end,"
    , "    delete = function(path, query) return send('DELETE', path, query) end,"
    , "  }"
    , "end"
    ]
