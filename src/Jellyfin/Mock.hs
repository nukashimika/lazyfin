-- | In-memory 'Backend' for working without a server. Any password except
-- @wrong@ logs in; playback is a generated test clip; favourites, watched state,
-- progress, playlists, timers and preferences are remembered until exit.
-- Artwork is generated, and calls take a moment so loading states show.
module Jellyfin.Mock
  ( mockBackend
  , mockBackendIn
  ) where

import Control.Concurrent (MVar, newEmptyMVar, takeMVar, threadDelay, tryPutMVar)
import Control.Exception (IOException, onException, try)
import Control.Monad (forever, unless, void)
import Core.Types
import Data.Bits (xor)
import Data.ByteString qualified as BS
import Data.ByteString.Builder
import Data.Char (ord)
import Data.IORef
import Data.List (find, nub, nubBy, sortOn)
import Data.Maybe (fromMaybe, isJust)
import Data.Semigroup (stimes)
import Data.Ord (Down (..))
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (UTCTime (..), addUTCTime, getCurrentTime)
import Data.Word (Word32)
import Jellyfin.Client (displayTitle)
import System.Directory
import System.FilePath ((</>))
import System.IO (hClose, openBinaryTempFile)

-- | An item and the containers it is listed under.
type Entry = ([ItemId], Item)

mockBackend :: IO Backend
mockBackend = getXdgDirectory XdgCache "lazyfin" >>= mockBackendIn

-- | 'mockBackend' keeping the media it plays in @dir@.
mockBackendIn :: FilePath -> IO Backend
mockBackendIn dir = do
  now <- getCurrentTime
  account <- newIORef (Just (Account "http://mock.invalid" "demo"))
  catalog <- newIORef (mockCatalog now)
  prefs <- newIORef defaultPrefs
  others <- newIORef mockSessions
  incoming <- newEmptyMVar :: IO (MVar Incoming)
  let items = map snd <$> readIORef catalog
      slowly ms act = threadDelay (ms * 1000) >> act
      matching p = slowly 120 (Right . filter p <$> items)
      lookupItem i = find ((== i) . itemId) <$> items
      update i f = atomicModifyIORef' catalog $ \c -> ([(ps, if itemId it == i then f it else it) | (ps, it) <- c], ())
      exists i f = lookupItem i >>= maybe (pure (Left NotFound)) (const (Right <$> f))
      signedIn server user = do
        let a = Account server user
        writeIORef account (Just a)
        pure (Right a)
  pure
    Backend
      { savedAccount = readIORef account
      , login = \server user (Secret password) ->
          if password == "wrong" then pure (Left Unauthorized) else signedIn server user
      , logout = writeIORef account Nothing
      , libraries = pure (Right mockLibraries)
      , browse = \source q start -> slowly 150 $ do
          found <- apply q . select source <$> readIORef catalog
          pure (Right (Page (take 100 (drop start found)) start (length found)))
      , genres = \library -> do
          c <- readIORef catalog
          pure (Right (unique [g | (ps, it) <- c, library `elem` ps, g <- itemGenres it]))
      , details = \i -> slowly 80 $ do
          c <- readIORef catalog
          pure $ case find ((== i) . itemId . snd) c of
            Nothing -> Left NotFound
            Just (_, it) -> Right (mockDetails it)
      , poster = \i w h -> slowly 40 $ do
          c <- readIORef catalog
          pure (mockPoster (map snd c) i w h)
      , setFavorite = \i on -> exists i (update i (\it -> it{itemFavorite = on}))
      , setPlayed = \i on -> exists i (update i (\it -> it{itemPlayed = on, itemPosition = 0}))
      , addToPlaylist = \playlist new ->
          exists playlist . atomicModifyIORef' catalog $ \c ->
            ([(if itemId it `elem` new then playlist : ps else ps, it) | (ps, it) <- c], ())
      , setRecording = \it on ->
          if itemKind it /= Program
            then pure (Left (NotAllowed "only programmes can be recorded"))
            else exists (itemId it) (update (itemId it) (\p -> p{itemTimerId = if on then Just "timer" else Nothing}))
      , discoverServers = do
          threadDelay 300_000
          pure [FoundServer "Living Room" "http://192.168.1.10:8096", FoundServer "Attic NAS" "http://nas.local:8096"]
      , quickConnect = \server ->
          pure . Right $ QuickConnect "482913" (threadDelay 4_000_000 >> signedIn server "demo")
      , capabilities = pure (Right (Capabilities True True True True "10.11.0"))
      , loadPrefs = readIORef prefs
      , savePrefs = writeIORef prefs
      , remoteSessions = Right <$> readIORef others
      , sendRemote = \target command -> do
          known <- any ((== target) . remoteId) <$> readIORef others
          if not known
            then pure (Left NotFound)
            else do
              names <- items
              let act s = case command of
                    RemotePlay (i : _) -> s{remoteNowPlaying = itemName <$> find ((== i) . itemId) names, remotePosition = 0, remotePaused = False}
                    RemoteTogglePause -> s{remotePaused = not (remotePaused s)}
                    RemoteStop -> s{remoteNowPlaying = Nothing, remotePosition = 0, remotePaused = False}
                    RemoteSeek t -> s{remotePosition = t}
                    _ -> s
              atomicModifyIORef' others $ \ss -> ([if remoteId s == target then act s else s | s <- ss], ())
              -- A message to the phone comes back, to show incoming control.
              case command of
                RemoteMessage m -> void (tryPutMVar incoming (IncomingMessage ("Phone: " <> m)))
                _ -> pure ()
              pure (Right ())
      , listenRemote = \emit -> forever (takeMVar incoming >>= emit)
      , resumeItems = matching (\i -> itemPosition i > 0)
      , nextUp = fmap (take 24 . firstOfSeries) <$> matching (\i -> itemKind i == Episode && not (itemPlayed i) && itemPosition i == 0)
      , latestItems = fmap (take 24 . reverse) <$> matching (\i -> itemKind i `elem` [Movie, Series, MusicAlbum])
      , searchItems = \term ->
          matching $ \i ->
            itemKind i `notElem` [Season, Channel, Program]
              && T.toCaseFold term `T.isInfixOf` T.toCaseFold (itemName i)
      , itemsById = \ids -> matching ((`elem` ids) . itemId)
      , preparePlayback = \wanted options -> do
          -- Trailers and extras exist only in their item's details, as on a server.
          hidden <- concatMap ((\d -> detailTrailers d <> detailExtras d) . mockDetails) <$> items
          found <- maybe (find ((== itemId wanted) . itemId) hidden) Just <$> lookupItem (itemId wanted)
          p <- readIORef prefs
          case found of
            Just it
              | playable it || itemKind it == Channel ->
                  try (demoMedia dir (itemKind it == Song)) >>= \case
                    Left (_ :: IOException) -> pure (Left (NotAllowed ("cannot write the demo video to " <> T.pack dir)))
                    Right media ->
                      pure . Right $
                        ( mockRequest media p options it (fromMaybe (if itemPosition wanted > 0 then itemPosition it else 0) (optStart options))
                        , \state status ->
                            if state == ReportFailed || itemKind it == Channel
                              then pure ()
                              else update (itemId it) (\i -> i{itemPosition = statusPosition status})
                        )
            Just _ -> pure (Left (NotAllowed "this cannot be played directly"))
            Nothing -> pure (Left NotFound)
      }

-- | What the demo plays: a ten second clip repeated to half an hour (three
-- minutes for a song), as an FFmpeg concat list, which both players can seek in.
demoMedia :: FilePath -> Bool -> IO Text
demoMedia dir song = do
  let clip = if song then "demo.wav" else "demo.y4m"
      list = dir </> if song then "demo-song.ffconcat" else "demo-film.ffconcat"
      -- Named relative to the list: FFmpeg refuses absolute paths in one.
      entry = "file " <> clip <> "\nduration 10\n"
  createDirectoryIfMissing True dir
  writeOnce (dir </> clip) (if song then tone else picture)
  writeOnce list (string7 (concat ("ffconcat version 1.0\n" : replicate (if song then 18 else 180) entry)))
  pure (T.pack list)
  where
    -- Renamed into place, so a half-written file is never played.
    writeOnce path contents = do
      there <- doesFileExist path
      unless there $ do
        (partial, h) <- openBinaryTempFile dir "demo.part"
        (hPutBuilder h contents >> hClose h >> renameFile partial path)
          `onException` (hClose h >> removeFile partial)

-- | Ten seconds of colour bars with a white band crossing them, as YUV4MPEG2.
picture :: Builder
picture = string7 "YUV4MPEG2 W320 H180 F10:1 Ip A1:1 C420jpeg\n" <> foldMap frame [0 .. 99]
  where
    bars = [(180, 128, 128), (162, 44, 142), (131, 156, 44), (112, 72, 58), (84, 184, 198), (65, 100, 212), (35, 212, 114)]
    bar x = bars !! (x * length bars `div` 320)
    frame n =
      let band x = x >= n * 16 `div` 5 && x < n * 16 `div` 5 + 12
          rows count line = stimes (count :: Int) (byteString (BS.pack line))
       in string7 "FRAME\n"
            <> rows 180 [if band x then 235 else let (y, _, _) = bar x in y | x <- [0 .. 319]]
            <> rows 90 [if band (2 * x) then 128 else let (_, u, _) = bar (2 * x) in u | x <- [0 .. 159]]
            <> rows 90 [if band (2 * x) then 128 else let (_, _, v) = bar (2 * x) in v | x <- [0 .. 159]]

-- | Ten seconds of 440 Hz as a mono WAV file; whole cycles, so it repeats cleanly.
tone :: Builder
tone =
  string7 "RIFF" <> word32LE (36 + 2 * samples) <> string7 "WAVEfmt " <> word32LE 16 <> word16LE 1 <> word16LE 1
    <> word32LE 8000 <> word32LE 16000 <> word16LE 2 <> word16LE 16 <> string7 "data" <> word32LE (2 * samples)
    <> foldMap (\i -> int16LE (round (6000 * sin (2 * pi * 440 * fromIntegral i / 8000 :: Double)))) [0 .. samples - 1]
  where
    samples = 80000 :: Word32

playable :: Item -> Bool
playable it = itemKind it `elem` [Movie, Episode, Video, Song, Trailer, Recording]

mockRequest :: Text -> Prefs -> PlayOptions -> Item -> Double -> PlayRequest
mockRequest media prefs options it start =
  PlayRequest
    { playUrl = media
    , playAuthHeader = Secret "Authorization: mock"
    , playStart = start
    , playTitle = displayTitle it
    , playSubtitles = []
    , playMethod = if optForceTranscode options || isJust (prefMaxBitrate prefs) then Transcode else DirectPlay
    , playChapters = if song then [] else mockChapters
    , playAudioTrack = Nothing
    , playSubtitleTrack = if optSubtitleStream options == Just (-1) then Just 0 else Nothing
    , playSpeed = prefSpeed prefs
    , playAudioOnly = song
    , playAudioDelay = prefAudioDelay prefs
    }
  where
    song = itemKind it == Song

mockChapters :: [Chapter]
mockChapters = [Chapter "Opening" 0, Chapter "The crossing" 120, Chapter "Harbour" 330, Chapter "Credits" 540]

mockDetails :: Item -> Details
mockDetails it
  | itemKind it `elem` [Movie, Episode] =
      Details
        [Person "Mara Voss" "Director", Person "Ilan Peretz" "Jonas", Person "Noor Haddad" "Edda"]
        mockChapters
        [ MediaStream 1 AudioTrack "English - AAC - Stereo" (Just "eng") True
        , MediaStream 2 AudioTrack "French - AC3 - 5.1" (Just "fre") False
        , MediaStream 3 SubtitleTrack "English - SUBRIP" (Just "eng") False
        , MediaStream 4 SubtitleTrack "German - SUBRIP - External" (Just "ger") False
        ]
        [extra "trailer" "Trailer" Trailer | itemKind it == Movie]
        [extra n name Video | itemKind it == Movie, (n, name) <- [("making", "Making of"), ("deleted", "Deleted scenes")]]
  | otherwise = Details [] [] [] [] []
  where
    extra suffix name kind =
      (blank (unId (itemId it) <> "-" <> suffix) name kind){itemRuntime = Just 150}
    unId (ItemId i) = i

select :: Source -> [Entry] -> [Item]
select source c = case source of
  Children p -> under p (const True)
  Artists l -> under l (is MusicArtist)
  Albums l -> under l (is MusicAlbum)
  Songs l -> under l (is Song)
  ArtistAlbums a -> under a (is MusicAlbum)
  PlaylistEntries p -> under p (const True)
  Favorites -> filter itemFavorite everything
  History -> filter itemPlayed everything
  Channels -> map onAir (filter (is Channel) everything)
  Guide ch -> under ch (is Program)
  Recordings -> filter (is Recording) everything
  where
    everything = map snd c
    under p f = [it | (ps, it) <- c, p `elem` ps, f it]
    is kind = (== kind) . itemKind
    onAir ch = ch{itemOverview = itemName <$> listToFirst (under (itemId ch) (is Program))}
    listToFirst = foldr (const . Just) Nothing

apply :: Query -> [Item] -> [Item]
apply (Query sortBy descending filters genre) = direction . sorted . filter keep
  where
    keep it = all (passes it) filters && maybe True (`elem` itemGenres it) genre
    passes it = \case
      OnlyUnplayed -> not (itemPlayed it)
      OnlyPlayed -> itemPlayed it
      OnlyFavorites -> itemFavorite it
      OnlyResumable -> itemPosition it > 0
    sorted = case sortBy of
      SortDefault -> id
      SortName -> sortOn (T.toCaseFold . itemName)
      SortDateAdded -> reverse
      SortReleased -> sortOn itemYear
      SortRating -> sortOn (Down . itemRating)
      SortRuntime -> sortOn itemRuntime
      SortRandom -> sortOn (T.reverse . itemName)
    direction = if descending then reverse else id

unique :: [Text] -> [Text]
unique = foldr (\g gs -> g : filter (/= g) gs) [] . sortOn id

firstOfSeries :: [Item] -> [Item]
firstOfSeries = nubBy (\a b -> itemSeriesId a == itemSeriesId b)

-- | Two-tone artwork with a disc, coloured by the item's id. Some items have
-- none; episodes, seasons and songs may borrow from their parent.
mockPoster :: [Item] -> ItemId -> Int -> Int -> Maybe Poster
mockPoster items wanted boxW boxH
  | boxW <= 0 || boxH <= 0 = Nothing
  | otherwise = find ((== wanted) . itemId) items >>= art
  where
    art it
      | itemKind it `elem` [Folder, Channel, Program, Recording] = Nothing
      | itemKind it == Song = find (\a -> itemKind a == MusicAlbum && itemName a `elem` itemAlbum it) items >>= art
      | itemKind it == Season = parent it
      | hash (itemId it) `mod` 8 == 0 = parent it
      | otherwise = Just (paint (hash (itemId it)) (shape (itemKind it)))
    parent it = itemSeriesId it >>= \s -> find ((== s) . itemId) items >>= art
    shape = \case
      Episode -> (16, 9)
      MusicAlbum -> (1, 1)
      MusicArtist -> (1, 1)
      Playlist -> (1, 1)
      _ -> (2, 3)
    hash (ItemId i) = T.foldl' (\h ch -> (h `xor` ord ch) * 16777619 `mod` 4294967296) 2166136261 i
    paint seed (aw, ah) =
      let w = max 1 (min boxW (boxH * aw `div` ah))
          h = max 1 (min boxH (w * ah `div` aw))
          colour n = [40 + (seed `div` (n * k)) `mod` 180 | k <- [1, 223, 49729]]
          top = colour 1
          bottom = colour 7
          (cx, cy) = (w * (2 + seed `mod` 5) `div` 8, h * (2 + seed `div` 5 `mod` 4) `div` 8)
          radius = max 1 (min w h `div` 4)
          pixel x y
            | (x - cx) * (x - cx) + (y - cy) * (y - cy) <= radius * radius = colour 31
            | otherwise = zipWith (\a b -> a + (b - a) * y `div` h) top bottom
       in Poster w h (BS.pack [fromIntegral v | y <- [0 .. h - 1], x <- [0 .. w - 1], v <- pixel x y])

mockLibraries :: [Library]
mockLibraries =
  [ Library (ItemId i) name kind
  | (i, name, kind) <-
      [ ("movies", "Movies", MovieLibrary)
      , ("shows", "Shows", ShowLibrary)
      , ("music", "Music", MusicLibrary)
      , ("collections", "Collections", CollectionLibrary)
      , ("playlists", "Playlists", PlaylistLibrary)
      , ("livetv", "Live TV", LiveTvLibrary)
      ]
  ]

mockSessions :: [RemoteSession]
mockSessions =
  [ RemoteSession "tv" "Living Room TV" "Jellyfin Android TV" "demo" (Just "Low Tide") 1840 False True
  , RemoteSession "phone" "Phone" "Jellyfin Mobile" "demo" Nothing 0 False True
  ]

blank :: Text -> Text -> ItemKind -> Item
blank ident name kind =
  Item
    { itemId = ItemId ident
    , itemName = name
    , itemKind = kind
    , itemYear = Nothing
    , itemOverview = Nothing
    , itemRuntime = Nothing
    , itemPosition = 0
    , itemPlayed = False
    , itemUnplayed = Nothing
    , itemRating = Nothing
    , itemOfficialRating = Nothing
    , itemGenres = []
    , itemSeriesId = Nothing
    , itemSeriesName = Nothing
    , itemSeason = Nothing
    , itemEpisode = Nothing
    , itemFavorite = False
    , itemArtist = Nothing
    , itemAlbum = Nothing
    , itemChannelName = Nothing
    , itemStart = Nothing
    , itemEnd = Nothing
    , itemTimerId = Nothing
    , itemImdb = Nothing
    , itemTmdb = Nothing
    }

mockCatalog :: UTCTime -> [Entry]
mockCatalog now = sortOn (T.toCaseFold . itemName . snd) (movies <> reels) <> shows' <> moreShows <> music <> collections <> playlists <> liveTv
  where
    number :: Int -> Text
    number = T.pack . show
    in' ps it = (map ItemId ps, it)

    movie n name year genre rating =
      (blank ("movie" <> number n) name Movie)
        { itemYear = Just year
        , itemRuntime = Just (5400 + fromIntegral (n `mod` 7) * 600)
        , itemRating = Just rating
        , itemOfficialRating = Just "PG-13"
        , itemGenres = [genre]
        , itemOverview = Just "A quiet story told over one long summer."
        }
    movies =
      [ in' ["movies", "boxset-coast"] (movie 1 "Paper Lanterns" 2019 "Drama" 7.2){itemPosition = 1260}
      , in' ["movies", "boxset-coast"] (movie 2 "The Cartographer's Daughter" 2021 "Adventure" 8.1){itemPlayed = True, itemFavorite = True}
      , in' ["movies", "boxset-coast"] (movie 3 "Low Tide" 2023 "Thriller" 6.4)
      ]
    pick xs n = xs !! (n `mod` length xs)
    reels =
      [ in' ["movies"] $
          (movie n (reelTitle n) (1950 + n * 7 `mod` 76) (pick genreNames n) (fromIntegral (40 + n * 13 `mod` 55) / 10))
            { itemGenres = nub [pick genreNames n, pick genreNames (n `div` 3)]
            , itemPlayed = n `mod` 9 == 0
            , itemFavorite = n `mod` 211 == 0
            , itemPosition = if n `mod` 191 == 0 then 900 else 0
            }
      | n <- [4 .. 3000]
      ]
    genreNames = ["Drama", "Comedy", "Documentary", "Thriller", "Adventure", "Animation", "Mystery", "Romance", "Science Fiction", "Western"]
    openings = ["The Last", "A Quiet", "Beneath the", "Return to the", "Letters from the", "Winter", "The Glass", "Our", "No", "Seven Days of the"]
    subjects = ["Harbour", "Orchard", "Signal", "Lighthouse", "Meridian", "Ferry", "Archive", "Summer", "Frontier", "Kingdom", "Tide", "Station", "Garden"]
    -- Unique: the serial number goes on every repeat of a combination.
    reelTitle n
      | n `mod` 89 == 0 = "The Remarkably Long and Thoroughly Documented Account of the " <> pick subjects n <> " Keeper Who Refused to Leave the Northern Shore, Part " <> number (n `div` 89)
      | n `mod` 131 == 0 = "Am\233lie et le ph\227re \8212 \26481\20140\12398\38745\12363\12394\22812 " <> number n
      | n `mod` 97 == 0 = pick ["Ash", "Ember", "Vow", "Up"] n <> " " <> number n
      | otherwise = pick openings (n `div` 13) <> " " <> pick subjects n <> (if n < 134 then "" else " " <> number (n `div` 130 + 1))

    moreShows =
      concat
        [ in' ["shows"] (blank key name Series){itemYear = Just (2010 + k), itemUnplayed = Just 3, itemGenres = [pick genreNames k]}
            : in' [key] (blank (key <> "-s1") "Season 1" Season){itemSeriesId = Just (ItemId key), itemSeriesName = Just name}
            : [ in' [key <> "-s1"] (blank (key <> "-e" <> number e) (pick subjects (k + e)) Episode)
                  { itemSeriesId = Just (ItemId key)
                  , itemSeriesName = Just name
                  , itemSeason = Just 1
                  , itemEpisode = Just e
                  , itemRuntime = Just 2700
                  , itemPlayed = e == 1
                  , itemPosition = if e == 2 && even k then 700 else 0
                  }
              | e <- [1 .. 4]
              ]
        | (k, name) <- zip [1 ..] seriesNames
        , let key = "series" <> number k
        ]
    seriesNames =
      [ "Saltmarsh", "The Night Shift", "Cold Harbour", "Orbital", "Paper Trail", "The Allotment", "Deep Field", "Parish Notices"
      , "Switchback", "The Very Unofficial History of the Coastal Postal Service", "Lamplighters", "Quarry Road", "Half Light", "Ninth Floor", "Tidewater", "Municipal", "Foxglove", "The Relay", "Low Country", "Winter Quarters"
      , "Greenhouse", "Dead Reckoning", "Small Hours", "Causeway"
      ]

    shows' =
      in' ["shows"] (blank "show" "Northern Line" Series){itemYear = Just 2022, itemUnplayed = Just 5, itemGenres = ["Drama"]}
        : [ in' ["show"] (blank (season s) ("Season " <> number s) Season){itemSeriesId = Just (ItemId "show")}
          | s <- [1, 2]
          ]
          <> [ in' [season s] (blank (season s <> "-" <> number e) ("Stop " <> number e) Episode)
                { itemSeriesId = Just (ItemId "show")
                , itemSeriesName = Just "Northern Line"
                , itemSeason = Just s
                , itemEpisode = Just e
                , itemRuntime = Just 2700
                , itemPlayed = s == 1 && e == 1
                }
             | s <- [1, 2]
             , e <- [1, 2, 3]
             ]
    season s = "season" <> number s

    albums =
      [ ("harbour", "Harbour Lights", "artist-ferry", "The Ferrymen", 2018, "Folk", ["Departure", "Grey Water", "Lanterns", "Homeward"])
      , ("signal", "Signal Hill", "artist-ferry", "The Ferrymen", 2022, "Folk", ["First Light", "Semaphore", "Long Wire"])
      , ("static", "Static Bloom", "artist-vela", "Vela Ortiz", 2024, "Electronic", ["Ion", "Petal Noise", "Afterimage"])
      ]
    music =
      [ in' ["music"] (blank a name MusicArtist){itemGenres = [g]}
      | (a, name, g) <- [("artist-ferry", "The Ferrymen", "Folk"), ("artist-vela", "Vela Ortiz", "Electronic")]
      ]
        <> [ in' ["music", artist] (blank al name MusicAlbum){itemYear = Just year, itemArtist = Just by, itemGenres = [g]}
           | (al, name, artist, by, year, g, _) <- albums
           ]
        <> [ in' ["music", al] (blank (al <> number n) title Song)
              { itemArtist = Just by
              , itemAlbum = Just name
              , itemEpisode = Just n
              , itemRuntime = Just 180
              , itemGenres = [g]
              , itemFavorite = n == 1
              }
           | (al, name, _, by, _, g, titles) <- albums
           , (n, title) <- zip [1 ..] titles
           ]

    collections = [in' ["collections"] (blank "boxset-coast" "Coastline Collection" BoxSet)]

    playlists =
      [ in' ["playlists"] (blank "playlist-night" "Night Drive" Playlist)
      , in' ["playlist-night"] (blank "night1" "Semaphore (live)" Song){itemArtist = Just "The Ferrymen", itemRuntime = Just 200}
      ]

    hour = 3600
    channels = [("ch-news", "Harbour News", ["Morning Bulletin", "Shipping Forecast", "Evening Report"]), ("ch-film", "Film Nine", ["Matinee", "Feature: Low Tide", "Late Show"])]
    liveTv =
      [in' ["livetv"] (blank c name Channel){itemChannelName = Just name} | (c, name, _) <- channels]
        <> [ in' [c] (blank (c <> "-p" <> number n) title Program)
              { itemChannelName = Just name
              , itemStart = Just (addUTCTime (fromIntegral (n - 1) * hour) start)
              , itemEnd = Just (addUTCTime (fromIntegral n * hour) start)
              , itemRuntime = Just 3600
              }
           | (c, name, titles) <- channels
           , (n, title) <- zip [1 :: Int ..] titles
           ]
        <> [ in' ["recordings"] (blank "rec1" "Shipping Forecast" Recording)
              { itemChannelName = Just "Harbour News"
              , itemRuntime = Just 900
              , itemStart = Just (addUTCTime (-86400) start)
              }
           ]
    -- The current hour, so something is always on.
    start = now{utctDayTime = fromIntegral (floor (utctDayTime now / 3600) * 3600 :: Int)}
