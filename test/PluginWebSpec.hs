module PluginWebSpec (spec) where

import Control.Concurrent (threadDelay)
import Data.Aeson (Value (..))
import qualified Data.Aeson.Key as Key
import qualified Data.Aeson.KeyMap as KeyMap
import qualified Data.ByteString as B
import qualified Data.ByteString.Char8 as B8
import Data.IORef
import Data.Text (Text)
import Network.HTTP.Client (makeConnection)
import Network.Socket
import Plugin.Web
import Test.Hspec

v4 :: (Int, Int, Int, Int) -> SockAddr
v4 (a, b, c, d) = SockAddrInet 443 (tupleToHostAddress (fromIntegral a, fromIntegral b, fromIntegral c, fromIntegral d))

v6 :: (Int, Int, Int, Int, Int, Int, Int, Int) -> SockAddr
v6 (a, b, c, d, e, f, g, h) = SockAddrInet6 443 0 (tupleToHostAddress6 (w a, w b, w c, w d, w e, w f, w g, w h)) 0
  where
    w = fromIntegral

api, other, nas :: Site
api = Site "api.example.com" 443 False
other = Site "files.example.com" 443 False
nas = Site "nas.local" 8443 True

get :: Text -> Call
get url = Call "GET" url [("Authorization", "Bearer s3cret"), ("Accept", "text/plain")] "" False

-- | A network that answers each connection with the next canned response.
fake :: [SockAddr] -> [B.ByteString] -> IO (Net, IORef [SockAddr], IORef B.ByteString)
fake addresses responses = do
  dialled <- newIORef []
  sent <- newIORef ""
  left <- newIORef responses
  let connection _ address = do
        modifyIORef dialled (++ [address])
        answer <- atomicModifyIORef' left (\case r : rs -> (rs, r); [] -> ([], ""))
        unread <- newIORef answer
        makeConnection (atomicModifyIORef' unread ("",)) (\bytes -> modifyIORef sent (<> bytes)) (pure ())
  pure (Net (\_ _ -> pure addresses) connection, dialled, sent)

reply :: B.ByteString -> [B.ByteString] -> B.ByteString -> B.ByteString
reply status headers body =
  B8.intercalate "\r\n" (("HTTP/1.1 " <> status) : ("Content-Length: " <> B8.pack (show (B.length body))) : headers ++ ["", body])

public :: [SockAddr]
public = [v4 (93, 184, 216, 34)]

field :: Text -> Either Text Value -> Maybe Value
field name = \case
  Right (Object o) -> KeyMap.lookup (Key.fromText name) o
  _ -> Nothing

spec :: Spec
spec = describe "plugin web requests" $ do
  describe "sites" $ do
    it "are read from the comments at the top of the file only" $
      declaredSites "-- subtitles\n-- site: API.example.com\n\n-- home site: nas.local:8443\n-- home site: [fd00::1]\nlocal x\n-- site: late.example.com\n"
        `shouldBe` Right [api, nas, Site "fd00::1" 443 True]
    it "are refused when unreadable" $
      mapM_
        (\line -> declaredSites line `shouldSatisfy` either (const True) (const False))
        ["-- site: *.example.com", "-- site: https://a.com", "-- site: a.com/x", "-- site: a.com:0", "-- site: a.com b.com", "-- site: u@a.com"]
    it "need approval again when the list grows or reaches home" $ do
      unapproved [siteName api] [api] `shouldBe` []
      unapproved [siteName api] [api, other] `shouldBe` [other]
      unapproved [siteName api] [api{siteHome = True}] `shouldBe` [api{siteHome = True}]

  describe "addresses" $ do
    it "knows the internet from the home network" $ do
      map (reach . v4) [(93, 184, 216, 34), (8, 8, 8, 8), (172, 32, 0, 1), (100, 128, 0, 1)] `shouldBe` replicate 4 Internet
      map (reach . v4) [(127, 0, 0, 1), (10, 1, 2, 3), (172, 16, 0, 1), (172, 31, 255, 255), (192, 168, 1, 1), (169, 254, 169, 254), (100, 64, 0, 1)]
        `shouldBe` replicate 7 Home
      map (reach . v4) [(0, 0, 0, 0), (224, 0, 0, 1), (255, 255, 255, 255), (198, 18, 0, 1), (192, 0, 2, 1)] `shouldBe` replicate 5 Never
    it "does the same for IPv6, addresses that wrap IPv4 included" $ do
      reach (v6 (0x2606, 0x4700, 0, 0, 0, 0, 0, 1)) `shouldBe` Internet
      map (reach . v6) [(0, 0, 0, 0, 0, 0, 0, 1), (0xfd00, 0, 0, 0, 0, 0, 0, 1), (0xfe80, 0, 0, 0, 0, 0, 0, 1)] `shouldBe` replicate 3 Home
      reach (v6 (0, 0, 0, 0, 0, 0xffff, 0x7f00, 1)) `shouldBe` Home
      reach (v6 (0x64, 0xff9b, 0, 0, 0, 0, 0xc0a8, 0x0101)) `shouldBe` Home
      reach (v6 (0x2002, 0x0a00, 1, 0, 0, 0, 0, 1)) `shouldBe` Home
      map (reach . v6) [(0, 0, 0, 0, 0, 0, 0, 0), (0xff02, 0, 0, 0, 0, 0, 0, 1), (0x2001, 0, 0, 0, 0, 0, 0, 1), (0x2001, 0xdb8, 0, 0, 0, 0, 0, 1)]
        `shouldBe` replicate 4 Never

  describe "addresses as written" $ do
    let allowed url = either (const False) (const True) (checkUrl [api, nas] url)
    it "takes https to a declared host and port" $
      do
      mapM_ ((`shouldBe` True) . allowed) ["https://api.example.com/a?b=1", "HTTPS://API.example.com:443", "https://nas.local:8443/"]
      either (const Nothing) (Just . snd) (checkUrl [Site "fd00::1" 443 True] "https://[FD00::1]/x") `shouldBe` Just (Site "fd00::1" 443 True)
    it "refuses everything else" $
      mapM_
        ((`shouldBe` False) . allowed)
        [ "http://api.example.com/"
        , "ftp://api.example.com/"
        , "https://example.com/"
        , "https://api.example.com.evil.test/"
        , "https://evilapi.example.com/"
        , "https://api.example.com:8443/"
        , "https://nas.local/"
        , "https://api.example.com@evil.test/"
        , "https://evil.test\\@api.example.com/"
        , "https://evil.test/#@api.example.com"
        , "GET https://api.example.com/"
        , "//api.example.com/"
        , "https://api.example.com/a b"
        ]

  describe "redirects" $ do
    let sites = [api, other]
        from = (get "https://api.example.com/v1/list"){callMethod = "POST", callBody = "x"}
        next status to = redirect sites from status (Just to)
    it "leaves other statuses alone" $ do
      next 200 "https://evil.test/" `shouldBe` Right Nothing
      redirect sites from 302 Nothing `shouldBe` Right Nothing
    it "resolves relative ones and keeps headers on the same site" $
      fmap (fmap (\c -> (callUrl c, callMethod c, callBody c, lookup "Authorization" (callHeaders c)))) (next 307 "../v2")
        `shouldBe` Right (Just ("https://api.example.com/v2", "POST", "x", Just "Bearer s3cret"))
    it "turns a redirected POST into a GET" $
      fmap (fmap (\c -> (callMethod c, callBody c))) (next 303 "/done") `shouldBe` Right (Just ("GET", ""))
    it "drops the key when it goes to another declared site" $
      fmap (fmap callHeaders) (next 302 "https://files.example.com/f") `shouldBe` Right (Just [("Accept", "text/plain")])
    it "refuses to leave the declared sites or https" $
      mapM_
        (\to -> next 302 to `shouldSatisfy` either (const True) (const False))
        ["https://evil.test/", "//evil.test/x", "http://api.example.com/", "https://u@api.example.com/", "file:///etc/passwd"]

  describe "a request" $ do
    let run net call = fetch net limits [api, other, nas] call
    it "returns any status with headers and body, and sends only what was given" $ do
      (net, dialled, sent) <- fake public [reply "404 Not Found" ["X-Thing: 1"] "gone"]
      got <- run net (get "https://api.example.com/x")
      field "status" got `shouldBe` Just (Number 404)
      field "body" got `shouldBe` Just (String "gone")
      readIORef dialled `shouldReturn` public
      wire <- readIORef sent
      map (B8.takeWhile (/= ':')) (drop 1 (takeWhile (/= "\r") (B8.lines wire)))
        `shouldMatchList` ["Host", "Accept-Encoding", "Authorization", "Accept", "User-Agent"]
    it "never connects to a local address, whatever the name" $
      mapM_
        (\address -> do
          (net, dialled, _) <- fake [address] []
          run net (get "https://api.example.com/") `shouldReturn` Left "api.example.com is at a local or reserved address"
          readIORef dialled `shouldReturn` [])
        [v4 (127, 0, 0, 1), v4 (192, 168, 0, 9), v6 (0, 0, 0, 0, 0, 0, 0, 1), v6 (0, 0, 0, 0, 0, 0xffff, 0x0a00, 1)]
    it "connects only to the public one of mixed addresses" $ do
      (net, dialled, _) <- fake (v4 (127, 0, 0, 1) : public) [reply "200 OK" [] ""]
      _ <- run net (get "https://api.example.com/")
      readIORef dialled `shouldReturn` public
    it "reaches home for a site that says so" $ do
      (net, dialled, _) <- fake [v4 (192, 168, 0, 9)] [reply "200 OK" [] ""]
      got <- run net (get "https://nas.local:8443/")
      field "status" got `shouldBe` Just (Number 200)
      length <$> readIORef dialled `shouldReturn` 1
    it "checks the address again after a redirect" $ do
      (net, dialled, _) <- fake public [reply "302 Found" ["Location: https://files.example.com/"] ""]
      let rebound = net{resolve = \name _ -> pure (if name == "files.example.com" then [v4 (10, 0, 0, 1)] else public)}
      run rebound (get "https://api.example.com/") `shouldReturn` Left "files.example.com is at a local or reserved address"
      readIORef dialled `shouldReturn` public
    it "does not follow a redirect off the list" $ do
      (net, dialled, _) <- fake public [reply "302 Found" ["Location: https://evil.test/?k=s3cret"] ""]
      run net (get "https://api.example.com/") `shouldReturn` Left "redirect refused: evil.test:443 is not one of this plugin's sites"
      length <$> readIORef dialled `shouldReturn` 1
    it "stops a redirect loop" $ do
      (net, dialled, _) <- fake public (replicate 9 (reply "302 Found" ["Location: /again"] ""))
      run net (get "https://api.example.com/") `shouldReturn` Left "too many redirects"
      length <$> readIORef dialled `shouldReturn` 6
    it "stops a response that is too large" $ do
      (net, _, _) <- fake public [reply "200 OK" [] (B.replicate 2000 65)]
      fetch net limits{responseLimit = 1000} [api] (get "https://api.example.com/") `shouldReturn` Left "the response is too large"
    it "stops one that takes too long" $ do
      (net, _, _) <- fake public []
      let slow = net{dial = \_ _ -> threadDelay 5000000 >> fail "unused"}
      fetch slow limits{timeLimit = 50000} [api] (get "https://api.example.com/") `shouldReturn` Left "the request took too long"
    it "waits as long as a response keeps coming" $ do
      let trickle pause = do
            (net, _, _) <- fake public []
            -- The headers at once, then the body a byte at a time.
            unread <- newIORef ("HTTP/1.1 200 OK\r\nContent-Length: 6\r\n\r\n" : ["a", "b", "c", "d", "e", "f"])
            let part = threadDelay pause >> atomicModifyIORef' unread (\case c : cs -> (cs, c); [] -> ([], ""))
            pure net{dial = \_ _ -> makeConnection part (\_ -> pure ()) (pure ())}
          quick = limits{timeLimit = 200000}
      steady <- trickle 60000 -- in all more than the limit
      got <- fetch steady quick [api] (get "https://api.example.com/")
      field "body" got `shouldBe` Just (String "abcdef")
      stalled <- trickle 400000
      fetch stalled quick [api] (get "https://api.example.com/") `shouldReturn` Left "the request took too long"
    it "says nothing of the request when it fails" $ do
      (net, _, _) <- fake public []
      let broken = net{dial = \_ _ -> fail "s3cret"}
      run broken (get "https://api.example.com/?key=s3cret") `shouldReturn` Left "the request failed"
      (net', _, _) <- fake public ["nonsense s3cret\r\n\r\n"]
      run net' (get "https://api.example.com/?key=s3cret") `shouldReturn` Left "the request failed"
    it "refuses headers that steer the connection" $
      mapM_
        (\header -> do
          (net, dialled, _) <- fake public []
          run net (get "https://api.example.com/"){callHeaders = [header]} `shouldReturn` Left "a header is not allowed"
          readIORef dialled `shouldReturn` [])
        [("Host", "evil.test"), ("X-A", "1\r\nHost: evil.test"), ("X B", "1"), ("Proxy-Authorization", "x"), ("Content-Length", "0")]
    it "waits when told to, for reads that ask for it" $ do
      (net, dialled, _) <- fake public [reply "429 Too Many Requests" ["Retry-After: 0"] "", reply "200 OK" [] "ok"]
      got <- run net (get "https://api.example.com/"){callRetry = True}
      field "body" got `shouldBe` Just (String "ok")
      length <$> readIORef dialled `shouldReturn` 2
    it "does not repeat a write" $ do
      (net, dialled, _) <- fake public [reply "429 Too Many Requests" ["Retry-After: 0"] ""]
      got <- run net (get "https://api.example.com/"){callRetry = True, callMethod = "POST"}
      field "status" got `shouldBe` Just (Number 429)
      length <$> readIORef dialled `shouldReturn` 1
    it "takes its questions as JSON" $ do
      (net, _, _) <- fake public [reply "200 OK" [] "hi"]
      got <- webQuestion net [api] "{\"url\":\"https://api.example.com/\",\"headers\":{}}"
      got `shouldSatisfy` (== Just (String "hi")) . field "body"
      webQuestion net [api] "{}" >>= (`shouldSatisfy` either (const True) (const False))
