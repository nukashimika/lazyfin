-- | Places, rows and the pure transitions on them.
module UI.Model where

import Data.Char (isAscii, isControl)
import Data.Foldable (toList)
import Data.Maybe (fromMaybe, isJust, isNothing, listToMaybe)
import Data.Sequence (Seq)
import qualified Data.Sequence as Seq
import Data.Text (Text)
import qualified Data.Text as T
import Data.Time (TimeZone, defaultTimeLocale, formatTime, utcToLocalTime)

import Core.Types

-- | What a view shows.
data Place
  = PHome
  | PList Source
  | PSearch Text
  | PMusic ItemId -- ^ the ways into a music library
  | PLive
  | PDetails Item
  | PQueue
  | PDevices
  | PResume
  | PNextUp
  | PLatest
  | PSettings
  deriving stock (Eq, Show)

-- | A sidebar destination. Each keeps its own stack of views.
data Dest
  = DHome
  | DSearch
  | DLibrary Library
  | DLive
  | DFavorites
  | DHistory
  | DNow
  | DDevices
  | DSettings
  deriving stock (Eq, Show)

-- | The sidebar, in groups. Live TV stands alone only when no library carries it.
destinations :: Capabilities -> Bool -> [Library] -> [[Dest]]
destinations c active libs =
  [ [DHome, DSearch]
  , [DLibrary l | l <- libs, canLiveTv c || libraryKind l /= LiveTvLibrary]
      <> [DLive | canLiveTv c, LiveTvLibrary `notElem` map libraryKind libs]
  , [DFavorites, DHistory]
  , [DNow | active] <> [DDevices | canControlOthers c] <> [DSettings]
  ]

destName :: Dest -> Text
destName = \case
  DHome -> "Home"
  DSearch -> "Search"
  DLibrary l -> libraryName l
  DLive -> "Live TV"
  DFavorites -> "Favorites"
  DHistory -> "History"
  DNow -> "Now playing"
  DDevices -> "Devices"
  DSettings -> "Settings"

destPlace :: Dest -> Place
destPlace = \case
  DHome -> PHome
  DSearch -> PSearch ""
  DLibrary l -> libraryPlace l
  DLive -> PLive
  DFavorites -> PList Favorites
  DHistory -> PList History
  DNow -> PQueue
  DDevices -> PDevices
  DSettings -> PSettings

-- | Lines of the Now Playing controls.
data Control = CAudio | CSubtitles | CChapters
  deriving stock (Eq, Show, Enum, Bounded)

data Setting
  = SAutoplay | SSubtitles | SAudioLanguage | SSubtitleLanguage | SSpeed | SAudioDelay | SBitrate
  | STheme | SAscii | SReloadPlugins | SSignOut
  deriving stock (Eq, Show)

data Row
  = Gap
  | Heading Text
  | ItemRow Item
  | NavRow Text Place
  | PlayRow Double -- ^ start position
  | TranscodedRow -- ^ play, asking the server to transcode
  | ChoiceRow Control -- ^ audio, subtitles or chapters of the item on a details page
  | PersonRow Person
  | QueueRow Int Item Bool -- ^ index, current
  | DeviceRow RemoteSession
  | ControlRow Control
  | SettingRow Setting
  | PluginRow PluginInfo
  | ActionRow ItemAction
  | InfoRow Text Text -- ^ label and value; nothing to do with it
  deriving stock (Eq, Show)

selectable :: Row -> Bool
selectable = \case
  Gap -> False
  Heading _ -> False
  InfoRow _ _ -> False
  _ -> True

data Load = Loading | Ready | LoadFailed ApiError
  deriving stock (Eq, Show)

data View = View
  { vId :: Int -- ^ tags requests, so late replies for another view are dropped
  , vPlace :: Place
  , vTitle :: Text
  , vRows :: Seq Row
  , vCursor :: Int
  , vLoad :: Load
  , vTotal :: Int -- ^ rows the server holds; more than loaded means more pages
  , vFetching :: Bool
  , vStale :: Bool -- ^ watch state changed since loading
  , vQuery :: Query
  , vLibrary :: Maybe ItemId -- ^ the library being browsed, for genres
  , vDetails :: Maybe Details
  , vOptions :: PlayOptions
  , vOffset :: Int -- ^ first line shown (first row of tiles in a grid)
  }

newView :: Int -> Place -> Text -> Maybe ItemId -> View
newView i place title library =
  View i place title Seq.empty 0 Loading 0 True False defaultQuery library Nothing defaultOptions 0

selectedRow :: View -> Maybe Row
selectedRow v = case Seq.lookup (vCursor v) (vRows v) of
  Just r | selectable r -> Just r
  _ -> Nothing

selectedItem :: View -> Maybe Item
selectedItem v = case selectedRow v of
  Just (ItemRow i) -> Just i
  Just (QueueRow _ i _) -> Just i
  Just (PlayRow _) -> subject
  Just _ -> Nothing
  Nothing -> Nothing
  where
    subject = case vPlace v of
      PDetails i -> Just i
      _ -> Nothing

-- | Move by @n@ selectable rows, stopping at the ends.
move :: Int -> View -> View
move n v = v{vCursor = go (abs n) (vCursor v)}
  where
    go 0 i = i
    go k i = maybe i (go (k - 1)) (next i)
    next i = find' (if n > 0 then [i + 1 .. Seq.length (vRows v) - 1] else [i - 1, i - 2 .. 0])
    find' is = case [j | j <- is, selectable (Seq.index (vRows v) j)] of
      j : _ -> Just j
      [] -> Nothing

toTop, toBottom :: View -> View
toTop v = v{vCursor = fromMaybe 0 (Seq.findIndexL selectable (vRows v))}
toBottom v = v{vCursor = fromMaybe 0 (Seq.findIndexR selectable (vRows v))}

rowKey :: Row -> Maybe Text
rowKey = \case
  Gap -> Nothing
  Heading _ -> Nothing
  InfoRow _ _ -> Nothing
  ControlRow c -> Just ("control" <> tshow c)
  SettingRow c -> Just ("setting" <> tshow c)
  PluginRow p -> Just ("plugin" <> pluginName p)
  ActionRow a -> Just ("action" <> actionPlugin a <> " " <> actionLabel a)
  ItemRow i -> Just (ident (itemId i))
  NavRow t _ -> Just t
  PlayRow s -> Just ("play" <> tshow s)
  TranscodedRow -> Just "transcoded"
  ChoiceRow c -> Just ("choice" <> tshow c)
  PersonRow p -> Just (personName p <> personRole p)
  QueueRow n _ _ -> Just ("queue" <> tshow n)
  DeviceRow s -> Just (remoteId s)
  where
    ident (ItemId t) = t

-- | Replace the rows, keeping the cursor on the same thing when it still exists.
setRows :: [Row] -> Int -> View -> View
setRows rows total v =
  loaded{vCursor = fromMaybe fallback (same =<< selectedRow v)}
  where
    loaded = v{vRows = Seq.fromList rows, vLoad = Ready, vTotal = total, vFetching = False, vStale = False}
    same old = Seq.findIndexL ((== rowKey old) . rowKey) (vRows loaded)
    clamped = max 0 (min (vCursor v) (Seq.length (vRows loaded) - 1))
    fallback
      | maybe False selectable (Seq.lookup clamped (vRows loaded)) = clamped
      | otherwise = vCursor (toTop loaded)

appendRows :: [Row] -> Int -> View -> View
appendRows rows total v =
  v{vRows = vRows v <> Seq.fromList rows, vTotal = if null rows then Seq.length (vRows v) else total, vFetching = False}

wantsMore :: View -> Bool
wantsMore v =
  vLoad v == Ready
    && not (vFetching v)
    && Seq.length (vRows v) < vTotal v
    && vCursor v >= Seq.length (vRows v) - 20

mapItems :: (Item -> Item) -> View -> View
mapItems f v = v{vRows = fmap onRow (vRows v), vPlace = onPlace (vPlace v)}
  where
    onRow = \case
      ItemRow i -> ItemRow (f i)
      QueueRow n i c -> QueueRow n (f i) c
      r -> r
    onPlace = \case
      PDetails i -> PDetails (f i)
      p -> p

viewItems :: View -> [Item]
viewItems v = [i | ItemRow i <- toList (vRows v)]

-- * What rows lead to

playable :: ItemKind -> Bool
playable k = k `elem` [Movie, Episode, Video, Trailer, Song, Channel, Recording]

-- | Where opening an item leads, if it holds anything.
openPlace :: Item -> Maybe Place
openPlace i = case itemKind i of
  Series -> children
  Season -> children
  Folder -> children
  BoxSet -> children
  MusicAlbum -> children
  OtherKind -> children
  MusicArtist -> Just (PList (ArtistAlbums (itemId i)))
  Playlist -> Just (PList (PlaylistEntries (itemId i)))
  Channel -> Just (PList (Guide (itemId i)))
  _ -> Nothing
  where
    children = Just (PList (Children (itemId i)))

libraryPlace :: Library -> Place
libraryPlace l = case libraryKind l of
  MusicLibrary -> PMusic (libraryId l)
  LiveTvLibrary -> PLive
  _ -> PList (Children (libraryId l))

-- | Rows of a place that needs no request.
staticRows :: Place -> Maybe [Row]
staticRows = \case
  PMusic lib ->
    Just
      [ NavRow "Artists" (PList (Artists lib))
      , NavRow "Albums" (PList (Albums lib))
      , NavRow "Songs" (PList (Songs lib))
      ]
  _ -> Nothing

-- | A short selection of each list, with the way to the rest. Empty ones are omitted.
homeRows :: [Item] -> [Item] -> [Item] -> [Row]
homeRows resume upNext latest =
  drop 1 . concat $
    [ section "Continue watching" 4 PResume "All in progress" resume
    , section "Next up" 4 PNextUp "All next up" [i | i <- upNext, itemId i `notElem` map itemId resume]
    , section "Recently added" 8 PLatest "All recently added" latest
    ]
  where
    section _ _ _ _ [] = []
    section title n place allName items =
      Gap : Heading title : map ItemRow (take n items) <> [NavRow allName place | length items > n]

-- | Search results grouped by kind, in the order people look for them.
searchRows :: [Item] -> [Row]
searchRows found =
  drop 1 $
    concat
      [ Gap : Heading title : map ItemRow is
      | (title, kinds) <- groups
      , let is = [i | i <- found, itemKind i `elem` kinds]
      , not (null is)
      ]
  where
    groups =
      [ ("Movies", [Movie])
      , ("Shows", [Series])
      , ("Episodes", [Season, Episode])
      , ("Collections", [BoxSet, Folder, Playlist])
      , ("Artists", [MusicArtist])
      , ("Albums", [MusicAlbum])
      , ("Songs", [Song])
      , ("Other", [Video, Trailer, Channel, Program, Recording, OtherKind])
      ]

-- | The controls, when something is playing, above the queue.
nowRows :: Bool -> [Item] -> Int -> [Row]
nowRows active queued at =
  [ControlRow c | active, c <- [minBound .. maxBound]]
    <> ( if length queued < 2
          then []
          else
            [Gap | active]
              <> [Heading ("Queue " <> tshow (at + 1) <> "/" <> tshow (length queued))]
              <> [QueueRow n i (n == at) | (n, i) <- zip [0 ..] queued]
       )

settingRows :: Capabilities -> Maybe Account -> [PluginInfo] -> [Row]
settingRows c account plugins =
  concat
    [ [Heading "Playback", SettingRow SAutoplay, SettingRow SSpeed, SettingRow SAudioDelay]
    , [SettingRow SBitrate | canTranscode c]
    , [Gap, Heading "Language", SettingRow SAudioLanguage, SettingRow SSubtitles, SettingRow SSubtitleLanguage]
    , [Gap, Heading "Display", SettingRow STheme, SettingRow SAscii]
    , if null plugins then [] else [Gap, Heading "Plugins"] <> map PluginRow plugins <> [SettingRow SReloadPlugins]
    , [Gap, Heading "Account"]
    , concat [[InfoRow "User" (accountUser a), InfoRow "Server" (accountServer a)] | Just a <- [account]]
    , [InfoRow "Server version" (serverVersion c) | serverVersion c /= ""]
    , [SettingRow SSignOut]
    ]

-- | The first line to show so that line @at@ of @n@ stays visible with some context.
scrollFor :: Int -> Int -> Int -> Int -> Int
scrollFor height n at top = max 0 (min (n - height) (max lowest (min highest top)))
  where
    margin = if height > 6 then 2 else 0
    lowest = at - height + 1 + margin
    highest = at - margin

detailRows :: Capabilities -> [ItemAction] -> Item -> Details -> [Row]
detailRows caps actions item d =
  concat
    [ [PlayRow (itemPosition item) | playable (itemKind item), itemPosition item > 0]
    , [PlayRow 0 | playable (itemKind item)]
    , [TranscodedRow | playable (itemKind item), canTranscode caps]
    , if null choices then [] else Gap : map ChoiceRow choices
    , if null offered then [] else Gap : map ActionRow offered
    , section "Trailers" (map ItemRow (detailTrailers d))
    , section "Extras" (map ItemRow (detailExtras d))
    , section "Cast" (map PersonRow (detailPeople d))
    ]
  where
    section _ [] = []
    section title rows = Gap : Heading title : rows
    offered = [a | a <- actions, null (actionKinds a) || T.toLower (tshow (itemKind item)) `elem` actionKinds a]
    has k = any ((== k) . streamKind) (detailStreams d)
    choices = [CAudio | has AudioTrack] <> [CSubtitles | has SubtitleTrack] <> [CChapters | not (null (detailChapters d))]

-- | The audio stream that will play: chosen, else preferred language, else default.
chosenAudio :: Prefs -> Details -> PlayOptions -> Maybe MediaStream
chosenAudio p d opts = listToMaybe (picked <> filter streamDefault audio <> audio)
  where
    audio = [s | s <- detailStreams d, streamKind s == AudioTrack]
    picked = case optAudioStream opts of
      Just n -> [s | s <- audio, streamIndex s == n]
      Nothing -> [s | s <- audio, isJust (prefAudioLanguage p), streamLanguage s == prefAudioLanguage p]

-- | The subtitle stream that will play, if any; mirrors what playback asks the server for.
effectiveSubtitle :: Prefs -> Details -> PlayOptions -> Maybe MediaStream
effectiveSubtitle p d opts = case optSubtitleStream opts of
  Just n -> listToMaybe [s | s <- subs, streamIndex s == n]
  Nothing
    | not (prefSubtitles p) -> Nothing
    | otherwise ->
        listToMaybe $
          [s | s <- subs, isJust language, streamLanguage s == language]
            <> filter streamDefault subs
            <> [s | isNothing language, s <- subs]
  where
    language = prefSubtitleLanguage p
    subs = [s | s <- detailStreams d, streamKind s == SubtitleTrack]

-- | The subtitle key: off if one shows (Nothing), else the one last turned off,
-- else the preferred language, else the first.
subtitlePick :: Maybe Text -> Maybe Int -> [Track] -> Maybe Int
subtitlePick language lastUsed subs
  | any trackSelected subs = Nothing
  | otherwise =
      listToMaybe $
        [trackId t | t <- subs, Just (trackId t) == lastUsed]
          <> [trackId t | t <- subs, isJust language, trackLanguage t == language]
          <> map trackId subs

-- * Queries

sortName :: SortBy -> Text
sortName = \case
  SortDefault -> "Default"
  SortName -> "Name"
  SortDateAdded -> "Date added"
  SortReleased -> "Release date"
  SortRating -> "Rating"
  SortRuntime -> "Runtime"
  SortRandom -> "Random"

filterName :: ItemFilter -> Text
filterName = \case
  OnlyUnplayed -> "Unwatched"
  OnlyPlayed -> "Watched"
  OnlyFavorites -> "Favorites"
  OnlyResumable -> "In progress"

-- | Choosing the current order again reverses it.
chooseSort :: SortBy -> Query -> Query
chooseSort s q
  | s == querySort q = q{queryDescending = not (queryDescending q)}
  | otherwise = q{querySort = s, queryDescending = s `elem` [SortDateAdded, SortReleased, SortRating]}

-- | Watched and unwatched exclude each other.
toggleFilter :: ItemFilter -> Query -> Query
toggleFilter f q
  | f `elem` queryFilters q = q{queryFilters = filter (/= f) (queryFilters q)}
  | otherwise = q{queryFilters = filter (not . clashes) (queryFilters q) <> [f]}
  where
    clashes g = (f, g) `elem` [(OnlyPlayed, OnlyUnplayed), (OnlyUnplayed, OnlyPlayed)]

sortable :: Place -> Bool
sortable = \case
  PList s -> case s of
    Children _ -> True
    Artists _ -> True
    Albums _ -> True
    Songs _ -> True
    ArtistAlbums _ -> True
    Favorites -> True
    _ -> False
  _ -> False

-- * Formatting

-- | Server text is untrusted: control characters must not reach the terminal.
clean :: Text -> Text
clean = T.map (\c -> if isControl c then ' ' else c)

asciiOnly :: Text -> Text
asciiOnly = T.map plain
  where
    plain c
      | isAscii c = c
      | otherwise = fromMaybe '?' (lookup c [('›', '>'), ('‹', '<'), ('←', '<'), ('→', '>'), ('↑', '^'), ('↓', 'v'), ('·', '-'), ('—', '-'), ('–', '-'), ('’', '\''), ('“', '"'), ('”', '"'), ('…', '~')])

duration :: Double -> Text
duration secs
  | h > 0 = tshow h <> "h " <> tshow m <> "m"
  | otherwise = tshow (max 1 m) <> "m"
  where
    (h, m) = (round secs `div` 60 :: Int) `divMod` 60

clock :: Double -> Text
clock secs
  | h > 0 = tshow h <> ":" <> two m <> ":" <> two s
  | otherwise = tshow m <> ":" <> two s
  where
    (total, s) = (floor (max 0 secs) :: Int) `divMod` 60
    (h, m) = total `divMod` 60
    two = T.justifyRight 2 '0' . tshow

-- | Local start and end of a programme or recording.
timeRange :: TimeZone -> Item -> Text
timeRange zone i = case itemStart i of
  Nothing -> ""
  Just s -> at s <> maybe "" (("-" <>) . at) (itemEnd i)
  where
    at = T.pack . formatTime defaultTimeLocale "%H:%M" . utcToLocalTime zone

speedText :: Double -> Text
speedText x = T.dropWhileEnd (== '.') (T.dropWhileEnd (== '0') (tshow (fromIntegral (round (x * 100) :: Int) / 100 :: Double))) <> "x"

speeds :: [Double]
speeds = [0.5, 0.75, 1, 1.25, 1.5, 1.75, 2]

stepSpeed :: Int -> Double -> Double
stepSpeed n x
  | n > 0 = fromMaybe (last speeds) (lookupFirst (> x + 0.01) speeds)
  | otherwise = fromMaybe (head' speeds) (lookupFirst (< x - 0.01) (reverse speeds))
  where
    lookupFirst p xs = case filter p xs of
      y : _ -> Just y
      [] -> Nothing
    head' = \case
      y : _ -> y
      [] -> 1

-- | ISO 639-2 codes as Jellyfin reports them.
languages :: [(Maybe Text, Text)]
languages =
  (Nothing, "Server default")
    : [ (Just c, n)
      | (c, n) <-
          [ ("eng", "English"), ("fre", "French"), ("ger", "German"), ("spa", "Spanish"), ("ita", "Italian")
          , ("por", "Portuguese"), ("jpn", "Japanese"), ("kor", "Korean"), ("chi", "Chinese"), ("rus", "Russian")
          ]
      ]

languageName :: Maybe Text -> Text
languageName code = case lookup code languages of
  Just n -> n
  Nothing -> if isNothing code then "Server default" else fromMaybe "" code

-- | Seconds, as milliseconds.
delayText :: Double -> Text
delayText x = tshow (round (x * 1000) :: Int) <> " ms"

-- | Bluetooth and HDMI are usually late by less than half a second.
audioDelays :: [Double]
audioDelays = map ((/ 1000) . fromIntegral) [-500, -450 .. 200 :: Int]

bitrates :: [Maybe Int]
bitrates = Nothing : map (Just . (* 1000000)) [120, 40, 20, 8, 4, 2]

bitrateName :: Maybe Int -> Text
bitrateName = maybe "No limit" (\b -> tshow (b `div` 1000000) <> " Mbps")

-- | 3000 as 3,000.
count :: Int -> Text
count = T.reverse . T.intercalate "," . T.chunksOf 3 . T.reverse . tshow

tshow :: (Show a) => a -> Text
tshow = T.pack . show

describeError :: ApiError -> Text
describeError = \case
  BadServerUrl -> "Not a server address"
  Unauthorized -> "Session expired"
  Forbidden -> "Not allowed"
  NotFound -> "Not found on the server"
  HttpStatus n -> "Server error " <> tshow n
  TimedOut -> "Server timed out"
  TlsFailure -> "Certificate rejected"
  Unreachable _ -> "Server unreachable"
  BadResponse _ -> "Unexpected reply from server"
  NotAllowed what -> clean what

-- | A name that stands on its own outside the item's list.
fullName :: Item -> Text
fullName i = case (itemKind i, itemSeriesName i, itemArtist i) of
  (Episode, Just s, _) -> s <> " · " <> itemName i
  (Song, _, Just a) -> a <> " · " <> itemName i
  _ -> itemName i

-- | Put the cursor on the queue entry that is playing.
toCurrentEntry :: View -> View
toCurrentEntry v = v{vCursor = fromMaybe (vCursor v) (Seq.findIndexL playingNow (vRows v))}
  where
    playingNow = \case
      QueueRow _ _ now -> now
      _ -> False
