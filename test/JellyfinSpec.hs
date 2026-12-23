-- | No live server: fixtures follow the OpenAPI schemas, and local stubs play
-- the server.
module JellyfinSpec (spec) where

import Codec.Picture (PixelRGB8 (..), encodePng, generateImage)
import Control.Concurrent (forkIO, killThread, threadDelay)
import Control.Concurrent.Chan
import Control.Concurrent.MVar
import Control.Exception (bracket, finally)
import Control.Monad (forever)
import Core.Types
import Data.Aeson (Value (..), eitherDecodeFileStrict, eitherDecodeStrict)
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KM
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.ByteString.Lazy qualified as BL
import Data.Foldable (toList)
import Data.IORef
import Data.List (isInfixOf, nub)
import Data.Maybe (fromMaybe, isJust)
import Data.Text qualified as T
import Jellyfin.Client
import Jellyfin.Http
import Jellyfin.Mock
import Jellyfin.Negotiate
import Jellyfin.Remote
import Jellyfin.Wire
import Network.Socket
import Network.Socket.ByteString (recv, sendAll)
import Network.WebSockets qualified as WS
import Playback.Mpv
import System.Directory
import System.FilePath ((</>))
import System.Posix.Files (fileMode, getFileStatus, intersectFileModes)
import System.Posix.Temp (mkdtemp)
import System.Timeout (timeout)
import Test.Hspec

-- | The demo backend, writing its media somewhere that is thrown away.
withDemo :: (Backend -> IO a) -> IO a
withDemo k =
  bracket (getTemporaryDirectory >>= \t -> mkdtemp (t </> "lazyfin-demo-")) removeDirectoryRecursive $ \dir ->
    mockBackendIn dir >>= k

fixture :: FilePath -> IO BL.ByteString
fixture name = BL.readFile ("fixtures" </> name)

load :: FilePath -> IO Info
load name = eitherDecodeFileStrict ("fixtures" </> name) >>= either fail pure

status :: Double -> [Track] -> PlayerStatus
status position tracks = PlayerStatus position Nothing False tracks 1 80 Nothing

track :: TrackKind -> Int -> Track
track kind i = Track i kind "" True Nothing

field :: T.Text -> Value -> Maybe Value
field name (Object o) = KM.lookup (Key.fromText name) o
field _ _ = Nothing

spec :: Spec
spec = describe "Jellyfin" $ do
  it "decodes items, converting ticks and tolerating missing fields" $ do
    Right (WPage p) <- eitherDecodeFileStrict "fixtures/items.json"
    pageTotal p `shouldBe` 57
    (episode, box) <- case pageItems p of
      [a, b] -> pure (a, b)
      other -> fail ("unexpected items: " <> show other)
    (itemKind episode, itemSeason episode, itemEpisode episode) `shouldBe` (Episode, Just 1, Just 2)
    (itemRuntime episode, itemPosition episode) `shouldBe` (Just 2700, 600)
    (itemImdb episode, itemTmdb episode, itemImdb box) `shouldBe` (Just "tt0000001", Just "42", Nothing)
    (itemName box, itemKind box, itemPosition box) `shouldBe` ("", BoxSet, 0)

  it "keeps the libraries with playable things" $ do
    Right (WLibraries ls) <- eitherDecodeFileStrict "fixtures/userviews.json"
    map libraryKind ls `shouldBe` [MovieLibrary, ShowLibrary, MusicLibrary, OtherLibrary, LiveTvLibrary]

  it "normalises server addresses" $ do
    normalizeServer " media.example.com/jellyfin/ " `shouldBe` Right "https://media.example.com/jellyfin"
    normalizeServer "nas:8096" `shouldBe` Right "http://nas:8096"
    normalizeServer "192.168.1.5:8096/jf" `shouldBe` Right "http://192.168.1.5:8096/jf"
    normalizeServer "media.example.com:8096" `shouldBe` Right "https://media.example.com:8096"
    normalizeServer "" `shouldBe` Left BadServerUrl

  it "turns sort, filters and genre into query parameters" $ do
    let (path, params) =
          sourceRequest (Just MovieLibrary) (Children (ItemId "l")) (Query SortRating True [OnlyUnplayed, OnlyFavorites] (Just "Drama"))
    path `shouldBe` "/Items"
    params `shouldContain` [("filters", "IsUnplayed,IsFavorite"), ("genres", "Drama"), ("sortBy", "CommunityRating"), ("sortOrder", "Descending")]
    snd (sourceRequest Nothing History defaultQuery)
      `shouldContain` [("filters", "IsPlayed"), ("sortBy", "DatePlayed"), ("sortOrder", "Descending")]

  it "chooses streams from options, then preferences" $ do
    Right (WDetails _ _ streams) <- eitherDecodeFileStrict "fixtures/item.json"
    chooseStreams defaultPrefs defaultOptions streams `shouldBe` (Nothing, Just (-1))
    chooseStreams defaultPrefs{prefAudioLanguage = Just "fre", prefSubtitles = True, prefSubtitleLanguage = Just "ger"} defaultOptions streams
      `shouldBe` (Just 2, Just 4)
    chooseStreams defaultPrefs (PlayOptions (Just 1) (Just 3) False Nothing) streams `shouldBe` (Just 1, Just 3)

  it "maps stream indexes to mpv track ids on direct play, and back" $ do
    Right p <- plan (Just 2, Just 4) <$> load "playbackinfo.json"
    (planMethod p, planPath p) `shouldBe` (DirectPlay, Nothing)
    -- Second audio stream; the external subtitle follows the embedded one.
    (planAudioTrack p, planSubtitleTrack p) `shouldBe` (Just 2, Just 2)
    length (planSubtitles p) `shouldBe` 1
    planStreams p [track AudioTrack 2, track SubtitleTrack 1] `shouldBe` (Just 2, Just 3)
    planStreams p [track AudioTrack 1] `shouldBe` (Just 1, Just (-1))

  it "starts direct play on the server's audio default when nothing is chosen here" $ do
    info <- load "playbackinfo.json"
    let french = info{infoSources = [m{sourceDefaultAudio = Just 2} | m <- infoSources info]}
    fmap planAudioTrack (plan (Nothing, Nothing) french) `shouldBe` Right (Just 2)
    fmap planAudioTrack (plan (Just 1, Nothing) french) `shouldBe` Right (Just 1)

  it "names the server's audio default as the default in details" $ do
    let item =
          "{\"MediaSources\":[{\"DefaultAudioStreamIndex\":2}],\"MediaStreams\":[{\
          \\"Type\":\"Audio\",\"Index\":1,\"IsDefault\":true},{\
          \\"Type\":\"Audio\",\"Index\":2},{\
          \\"Type\":\"Subtitle\",\"Index\":3,\"IsDefault\":true}]}"
    Right (WDetails _ _ streams) <- pure (eitherDecodeStrict item)
    [(streamIndex m, streamDefault m) | m <- streams] `shouldBe` [(1, False), (2, True), (3, True)]

  it "maps tracks on a transcode, where only served subtitles exist" $ do
    Right p <- plan (Nothing, Just 3) <$> load "transcodeinfo.json"
    (planMethod p, planAudioTrack p, planSubtitleTrack p) `shouldBe` (Transcode, Nothing, Just 1)
    planStreams p [track AudioTrack 1, track SubtitleTrack 1] `shouldBe` (Just 1, Just 3)

  it "names remuxing DirectStream and refusals NotAllowed" $ do
    info <- load "transcodeinfo.json"
    let remuxed = info{infoSources = [s{sourceTranscodingUrl = Just "/v?TranscodeReasons=ContainerNotSupported"} | s <- infoSources info]}
    fmap planMethod (plan (Nothing, Nothing) remuxed) `shouldBe` Right DirectStream
    fmap planMethod (plan (Nothing, Nothing) info{infoError = Just "NotAllowed"})
      `shouldBe` Left (NotAllowed "playback is not allowed for this account")

  it "sends a capped, forced profile when asked" $ do
    let body = playbackBody (Just 4_000_000) defaultOptions{optForceTranscode = True} (Nothing, Just (-1)) False
    field "EnableDirectPlay" body `shouldBe` Just (Bool False)
    field "AllowVideoStreamCopy" body `shouldBe` Just (Bool False)
    field "MaxStreamingBitrate" body `shouldBe` Just (Number 4000000)

  -- The server burns in or converts whatever is not listed here.
  it "claims only the subtitles the player draws, so the server handles the rest" $ do
    let listed = case field "SubtitleProfiles" (deviceProfile Nothing) of
          Just (Array profiles) -> [(f, m) | p <- toList profiles, Just (String f) <- [field "Format" p], Just (String m) <- [field "Method" p]]
          _ -> []
        claimed method = [f | (f, m) <- listed, m == method]
    claimed "Embed" `shouldMatchList` ["srt", "subrip", "ass", "ssa", "vtt", "mov_text", "pgssub", "pgs", "dvdsub", "vobsub", "dvbsub"]
    claimed "External" `shouldMatchList` ["srt", "subrip", "ass", "ssa", "vtt"]
    map snd listed `shouldSatisfy` all (`elem` ["Embed", "External"])

  it "parses discovery replies and remote-control messages" $ do
    discoveryReply "{\"Address\":\"http://10.0.0.2:8096\",\"Id\":\"i\",\"Name\":\"Den\",\"EndpointAddress\":null}"
      `shouldBe` Just (FoundServer "Den" "http://10.0.0.2:8096")
    let incoming raw = case parseMessage raw of
          Do i -> Just i
          _ -> Nothing
    incoming "{\"MessageType\":\"Playstate\",\"Data\":{\"Command\":\"Seek\",\"SeekPositionTicks\":50000000}}"
      `shouldBe` Just (IncomingCommand (SeekTo 5))
    incoming "{\"MessageType\":\"GeneralCommand\",\"Data\":{\"Name\":\"SetVolume\",\"Arguments\":{\"Volume\":\"40\"}}}"
      `shouldBe` Just (IncomingCommand (SetVolume 40))
    incoming "{\"MessageType\":\"GeneralCommand\",\"Data\":{\"Name\":\"DisplayMessage\",\"Arguments\":{\"Header\":\"Hi\",\"Text\":\"there\"}}}"
      `shouldBe` Just (IncomingMessage "Hi: there")
    case parseMessage "{\"MessageType\":\"Play\",\"Data\":{\"ItemIds\":[\"a\"],\"StartPositionTicks\":10000000,\"PlayCommand\":\"PlayNow\"}}" of
      PlayItems ids start -> (ids, start) `shouldBe` ([ItemId "a"], 1)
      _ -> expectationFailure "not a play order"

  it "opens the socket with a header, not a token URL, and answers keep-alives" $ do
    seen <- newEmptyMVar
    pinged <- newEmptyMVar
    got <- newEmptyMVar
    listener <- loopback
    port <- socketPort listener
    server <- forkIO $ do
      (conn, _) <- accept listener
      waiting <- WS.makePendingConnection conn WS.defaultConnectionOptions
      putMVar seen (WS.pendingRequest waiting)
      ws <- WS.acceptRequest waiting
      WS.sendTextData ws ("{\"MessageType\":\"ForceKeepAlive\",\"Data\":60}" :: T.Text)
      WS.receiveData ws >>= putMVar pinged
      WS.sendTextData ws ("{\"MessageType\":\"Playstate\",\"Data\":{\"Command\":\"Stop\"}}" :: T.Text)
      threadDelay 2_000_000
    client <- forkIO $ connectSocket (T.pack ("http://127.0.0.1:" <> show port)) "MediaBrowser Token=\"tk\"" (pure ()) (putMVar got)
    request <- takeMVar seen
    WS.requestPath request `shouldBe` "/socket"
    lookup "Authorization" (WS.requestHeaders request) `shouldBe` Just "MediaBrowser Token=\"tk\""
    timeout 2_000_000 (takeMVar pinged) `shouldReturn` Just ("{\"MessageType\":\"KeepAlive\"}" :: T.Text)
    timeout 2_000_000 (takeMVar got) >>= (`shouldSatisfy` maybe False (const True))
    killThread client
    killThread server
    close listener

  it "logs in, browses, plays, reports, controls and logs out" $ withStub $ \server seen dir -> do
    backend <- jellyfinBackend dir
    savedAccount backend `shouldReturn` Nothing
    libraries backend `shouldReturn` Left Unauthorized
    login backend server "demo" (Secret "nope-secret") `shouldReturn` Right (Account server "demo")

    mode <- fileMode <$> getFileStatus (dir </> "session.json")
    intersectFileModes mode 0o777 `shouldBe` 0o600
    saved <- readFile (dir </> "session.json")
    saved `shouldNotContain` "nope-secret"
    reopened <- jellyfinBackend dir
    savedAccount reopened `shouldReturn` Just (Account server "demo")

    Right (movies : _) <- libraries reopened
    Right page <- browse reopened (Children (libraryId movies)) defaultQuery 100
    pageTotal page `shouldBe` 57
    browse reopened (Children (ItemId "missing")) defaultQuery 0 `shouldReturn` Left NotFound
    episode <- case pageItems page of
      it' : _ -> pure it'
      [] -> fail "empty page"

    Right d <- details reopened (itemId episode)
    detailPeople d `shouldBe` [Person "A Director" "Director"]
    map chapterStart (detailChapters d) `shouldBe` [0, 300]

    savePrefs reopened defaultPrefs{prefAudioLanguage = Just "fre", prefAudioDelay = 0.25}
    fmap prefAudioLanguage (loadPrefs reopened) `shouldReturn` Just "fre"
    fmap prefAudioDelay (loadPrefs reopened) `shouldReturn` 0.25

    Right (request, report) <- preparePlayback reopened episode defaultOptions
    playAudioDelay request `shouldBe` 0.25
    (playStart request, playMethod request, playAudioTrack request, playSubtitleTrack request)
      `shouldBe` (600, DirectPlay, Just 2, Just 0)
    playTitle request `shouldBe` "Example Show S01E02 - Pilot"
    playUrl request `shouldSatisfy` T.isInfixOf "/stream?static=true&mediaSourceId=src1&playSessionId=ps1"
    map (T.takeWhileEnd (/= '/') . subtitleUrl) (playSubtitles request) `shouldBe` ["Stream.srt"]
    reveal (playAuthHeader request) `shouldBe` "Authorization: MediaBrowser Token=\"fixture-token\""
    show request `shouldNotContain` "fixture-token"
    report ReportStarted (status 600 [track AudioTrack 2])
    report ReportProgress (status 700 [track AudioTrack 2]){statusPaused = True}
    report ReportStopped (status 800 [])
    -- A chapter or a remote command names the position; the saved one is 600.
    Right (asked, _) <- preparePlayback reopened episode defaultOptions{optStart = Just 50}
    playStart asked `shouldBe` 50
    Right (restart, failing) <- preparePlayback reopened episode{itemPosition = 0} defaultOptions
    playStart restart `shouldBe` 0
    failing ReportFailed (status 0 [])
    -- A channel restarted for another track joins the broadcast again: it has no position to return to.
    Right (channel, _) <- preparePlayback reopened episode{itemKind = Channel} defaultOptions{optStart = Just 30}
    playStart channel `shouldBe` 0

    capabilities reopened `shouldReturn` Right (Capabilities True True False True "10.11.0")
    setFavorite reopened (ItemId "f") True `shouldReturn` Right ()
    setPlayed reopened (ItemId "f") False `shouldReturn` Right ()
    addToPlaylist reopened (ItemId "pl") [ItemId "a", ItemId "b"] `shouldReturn` Right ()
    setRecording reopened episode{itemTimerId = Just "t9"} False `shouldReturn` Right ()
    Right [tv] <- remoteSessions reopened
    (remoteId tv, remotePosition tv, remotePaused tv) `shouldBe` ("s1", 60, True)
    sendRemote reopened "s1" (RemoteSeek 2) `shouldReturn` Right ()

    logout reopened
    doesFileExist (dir </> "session.json") `shouldReturn` False

    requests <- reverse <$> readIORef seen
    let first_ = map (takeWhile (/= '\r')) requests
        sent what = first_ `shouldSatisfy` any (what `isInfixOf`)
    sent "parentId=a1&recursive=true&includeItemTypes=Movie"
    sent "startIndex=100"
    sent "POST /Items/0a1b2c3d4e5f60718293a4b5c6d7e8f9/PlaybackInfo"
    sent "POST /Sessions/Playing HTTP"
    sent "POST /Sessions/Playing/Stopped HTTP"
    sent "POST /UserFavoriteItems/f"
    sent "DELETE /UserPlayedItems/f"
    sent "POST /Playlists/pl/Items?ids=a%2Cb"
    sent "DELETE /LiveTv/Timers/t9"
    sent "POST /Sessions/s1/Playing/Seek?seekPositionTicks=20000000"
    sent "POST /Sessions/Logout"
    first_ `shouldSatisfy` all (not . ("/LiveStreams/Close" `isInfixOf`))
    let bodyOf path = [eitherDecodeStrict (BC.pack (afterHeaders r)) :: Either String Value | r <- requests, path `isInfixOf` r]
        afterHeaders r = case BC.breakSubstring "\r\n\r\n" (BC.pack r) of (_, b) -> BC.unpack (BC.drop 4 b)
    [field "AudioStreamIndex" b | Right b <- bodyOf "POST /Sessions/Playing HTTP"] `shouldBe` [Just (Number 2)]
    let progress name = [field name b | Right b <- bodyOf "POST /Sessions/Playing/Progress HTTP"]
    map progress ["PositionTicks", "IsPaused", "AudioStreamIndex"]
      `shouldBe` [[Just (Number 7000000000)], [Just (Bool True)], [Just (Number 2)]]
    let stopped name = [field name b | Right b <- bodyOf "/Sessions/Playing/Stopped"]
    stopped "Failed" `shouldBe` [Just (Bool False), Just (Bool True)]
    stopped "PositionTicks" `shouldBe` [Just (Number 8000000000), Just (Number 0)]

  it "signs in with Quick Connect" $ withStub $ \server seen dir -> do
    backend <- jellyfinBackend dir
    Right pairing <- quickConnect backend server
    quickCode pairing `shouldBe` "482913"
    quickWait pairing `shouldReturn` Right (Account server "demo")
    requests <- readIORef seen
    requests `shouldSatisfy` any ("GET /QuickConnect/Connect?secret=qc-secret" `isInfixOf`)

  it "reports an unreachable server" $ withDir $ \dir -> do
    backend <- jellyfinBackend dir
    result <- login backend "http://127.0.0.1:1" "u" (Secret "p")
    result `shouldSatisfy` \case
      Left (Unreachable _) -> True
      _ -> False

  it "mock: browses every source and remembers changes" $ withDemo $ \backend -> do
    Right ls <- libraries backend
    map libraryKind ls `shouldBe` [MovieLibrary, ShowLibrary, MusicLibrary, CollectionLibrary, PlaylistLibrary, LiveTvLibrary]
    let count source = either (const 0) pageTotal <$> browse backend source defaultQuery 0
        music = ItemId "music"
    mapM count [Artists music, Albums music, Songs music, ArtistAlbums (ItemId "artist-ferry"), PlaylistEntries (ItemId "playlist-night"), Channels, Guide (ItemId "ch-news"), Recordings, Children (ItemId "boxset-coast")]
      `shouldReturn` [2, 3, 10, 2, 1, 2, 3, 1, 3]
    Right (Page (first_ : _) _ 3000) <- browse backend (Children (ItemId "movies")) defaultQuery 0
    Right (_, report) <- preparePlayback backend first_ defaultOptions
    report ReportStopped (status 42 [])
    Right resumable <- resumeItems backend
    [itemPosition i | i <- resumable, itemId i == itemId first_] `shouldBe` [42]
    setFavorite backend (itemId first_) True `shouldReturn` Right ()
    count Favorites >>= (`shouldSatisfy` (> 1))
    Right d <- details backend (itemId first_)
    let bonus = detailTrailers d <> detailExtras d
    length bonus `shouldBe` 3
    played <- mapM (\b -> either Just (const Nothing) <$> preparePlayback backend b defaultOptions) bonus
    played `shouldBe` [Nothing, Nothing, Nothing]
  it "shrinks artwork into the box without enlarging it" $ do
    let fitted w h = fmap (\p -> (posterWidth p, posterHeight p, BS.length (posterRgb p))) (decodePoster w h (png 40 60))
    fitted 20 20 `shouldBe` Just (13, 20, 780)
    fitted 100 100 `shouldBe` Just (40, 60, 7200)
    decodePoster 10 10 "not an image" `shouldBe` Nothing
    fmap (BS.take 3 . posterRgb) (decodePoster 4 4 (png 40 40)) `shouldBe` Just (BS.pack [10, 20, 30])

  it "fetches posters, borrows the series', and caches hits and misses" $ withStub $ \server seen dir -> do
    backend <- jellyfinBackend dir
    poster backend (ItemId "movie") 20 30 `shouldReturn` Nothing -- not signed in
    Right _ <- login backend server "demo" (Secret "p")
    Just p <- poster backend (ItemId "movie") 20 30
    (posterWidth p, posterHeight p) `shouldBe` (20, 30)
    poster backend (ItemId "movie") 20 30 `shouldReturn` Just p
    poster backend (ItemId "episode") 20 30 `shouldReturn` Just p
    poster backend (ItemId "bare") 20 30 `shouldReturn` Nothing
    poster backend (ItemId "bare") 20 30 `shouldReturn` Nothing
    poster backend (ItemId "broken") 20 30 `shouldReturn` Nothing
    requests <- readIORef seen
    let asked what = length (filter (what `isInfixOf`) requests)
    asked "GET /Items/movie/Images/Primary?maxWidth=20&maxHeight=30&format=Jpg&quality=90 " `shouldBe` 1
    asked "GET /Items/series/Images/Primary" `shouldBe` 1
    asked "GET /Items/bare/Images/Primary" `shouldBe` 1
    filter ("/Images/" `isInfixOf`) requests `shouldSatisfy` all (not . ("fixture-token" `isInfixOf`) . takeWhile (/= '\r'))

  -- Real mpv, no window: the demo must resume at once and seek like a real file.
  it "mock: a resumed film is running within two seconds, and seeks" $ withDemo $ \backend -> do
    Right resumable <- resumeItems backend
    film : _ <- pure [i | i <- resumable, itemName i == "Paper Lanterns"]
    Right (request, _) <- preparePlayback backend film defaultOptions
    seen <- newChan
    player <- startMpvWith defaultMpvConfig {extraArgs = ["--vo=null", "--ao=null"]} request $ \case
      Status s -> writeChan seen s
      _ -> pure ()
    let await ok = timeout 3000000 (let go = readChan seen >>= \s -> if ok s then pure s else go in go)
        between a b s = statusPosition s >= a && statusPosition s < b
    flip finally (playerCommand player Quit >> playerWait player) $ do
      -- A second past the start: the status at load already claims the start itself.
      running <- await (between 1261 1270)
      fmap statusDuration running `shouldBe` Just (Just 1800)
      playerCommand player (SeekBy (-600))
      back <- await (between 655 680)
      back `shouldSatisfy` isJust
      playerCommand player (SeekBy 300)
      forward <- await (between 955 990)
      forward `shouldSatisfy` isJust

  it "mock: a song has its length and seeks" $ withDemo $ \backend -> do
    Right (Page (song : _) _ _) <- browse backend (Songs (ItemId "music")) defaultQuery 0
    Right (request, _) <- preparePlayback backend song defaultOptions
    seen <- newChan
    player <- startMpvWith defaultMpvConfig {extraArgs = ["--ao=null"]} request $ \case
      Status s -> writeChan seen s
      _ -> pure ()
    let await ok = timeout 3000000 (let go = readChan seen >>= \s -> if ok s then pure s else go in go)
    flip finally (playerCommand player Quit >> playerWait player) $ do
      running <- await ((>= 1) . statusPosition)
      fmap statusDuration running `shouldBe` Just (Just 180)
      playerCommand player (SeekBy 120)
      forward <- await ((>= 121) . statusPosition)
      forward `shouldSatisfy` isJust

  it "mock: fills a dashboard and draws distinct artwork, sometimes none" $ withDemo $ \backend -> do
    Right resumable <- resumeItems backend
    Right next <- nextUp backend
    (length resumable >= 12, length next >= 12) `shouldBe` (True, True)
    Right (Page movies _ _) <- browse backend (Children (ItemId "movies")) defaultQuery 0
    art <- mapM (\m -> poster backend (itemId m) 20 30) (take 40 movies)
    let drawn = [posterRgb p | Just p <- art]
    length (nub drawn) `shouldBe` length drawn
    (length drawn > 20, length drawn < 40) `shouldBe` (True, True)
    [(posterWidth p, posterHeight p) | Just p <- art] `shouldSatisfy` all (== (20, 30))
    Right (Page episodes _ _) <- browse backend (Children (ItemId "season1")) defaultQuery 0
    covers <- mapM (\e -> poster backend (itemId e) 32 32) episodes
    covers `shouldSatisfy` all (maybe False (\p -> posterWidth p <= 32 && posterHeight p <= 32))

png :: Int -> Int -> BC.ByteString
png w h = BL.toStrict (encodePng (generateImage (\_ _ -> PixelRGB8 10 20 30) w h))

withDir :: (FilePath -> IO a) -> IO a
withDir = bracket (getTemporaryDirectory >>= mkdtemp . (</> "lazyfin-test-")) removeDirectoryRecursive

loopback :: IO Socket
loopback = do
  listener <- socket AF_INET Stream defaultProtocol
  bind listener (SockAddrInet 0 (tupleToHostAddress (127, 0, 0, 1)))
  listen listener 8
  pure listener

-- | One request per connection, answered from the fixtures.
withStub :: (T.Text -> IORef [String] -> FilePath -> IO ()) -> IO ()
withStub act = withDir $ \dir -> do
  seen <- newIORef []
  listener <- loopback
  port <- socketPort listener
  server <- forkIO . forever $ do
    (conn, _) <- accept listener
    request <- receive conn ""
    modifyIORef seen (BC.unpack request :)
    let path = BC.takeWhile (/= '?') (BC.words request !! 1)
        verb = BC.takeWhile (/= ' ') request
    (code, body) <- respond verb path (request `has` "parentId=missing")
    sendAll conn . BL.toStrict $
      "HTTP/1.1 " <> code <> "\r\nConnection: close\r\nContent-Length: " <> BL.fromStrict (BC.pack (show (BL.length body))) <> "\r\n\r\n" <> body
    close conn
  act (T.pack ("http://127.0.0.1:" <> show port)) seen dir
    `finally` (killThread server >> close listener)
  where
    has haystack needle = needle `BC.isInfixOf` haystack
    receive conn acc = do
      chunk <- recv conn 4096
      let got = acc <> chunk
          (headers, rest) = BC.breakSubstring "\r\n\r\n" got
          expected =
            fromMaybe 0 . fmap fst . BC.readInt . BC.drop 16 . snd $
              BC.breakSubstring "Content-Length: " headers
      if BC.null chunk || (not (BC.null rest) && BC.length rest - 4 >= expected)
        then pure got
        else receive conn got

respond :: BC.ByteString -> BC.ByteString -> Bool -> IO (BL.ByteString, BL.ByteString)
respond verb path missing
  | missing = pure ("404 Not Found", "")
  | path `elem` ["/Items/movie/Images/Primary", "/Items/series/Images/Primary"] =
      pure ("200 OK", BL.fromStrict (png 40 60))
  | path == "/Items/broken/Images/Primary" = pure ("200 OK", "junk")
  | "/Images/Primary" `BC.isSuffixOf` path = pure ("404 Not Found", "")
  | path == "/Items/episode" = pure ("200 OK", "{\"Id\":\"episode\",\"SeriesId\":\"series\"}")
  | path == "/Items/bare" = pure ("200 OK", "{\"Id\":\"bare\"}")
  | path `elem` ["/Users/AuthenticateByName", "/Users/AuthenticateWithQuickConnect"] = ok "authentication.json"
  | path == "/QuickConnect/Enabled" = pure ("200 OK", "true")
  | path `elem` ["/QuickConnect/Initiate", "/QuickConnect/Connect"] =
      pure ("200 OK", "{\"Secret\":\"qc-secret\",\"Code\":\"482913\",\"Authenticated\":true}")
  | "/PlaybackInfo" `BC.isSuffixOf` path = ok "playbackinfo.json"
  | verb /= "GET" = pure ("204 No Content", "")
  | path == "/UserViews" = ok "userviews.json"
  | path == "/Users/Me" = ok "user.json"
  | path == "/Sessions" = ok "sessions.json"
  | path == "/System/Info/Public" = pure ("200 OK", "{\"Version\":\"10.11.0\"}")
  | path == "/Items" = ok "items.json"
  | "/LocalTrailers" `BC.isSuffixOf` path || "/SpecialFeatures" `BC.isSuffixOf` path = pure ("200 OK", "[]")
  | otherwise = ok "item.json"
  where
    ok name = ("200 OK",) <$> fixture name
