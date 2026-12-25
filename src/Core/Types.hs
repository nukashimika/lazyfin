-- | Shared contract between UI, Jellyfin and Playback. Times are in seconds.
module Core.Types where

import Data.ByteString (ByteString)
import Data.Text (Text)
import Data.Time (UTCTime)
import Data.Word (Word8)

newtype Secret = Secret {reveal :: Text}
  deriving newtype (Eq)

instance Show Secret where
  show _ = "<secret>"

-- * Library

newtype ItemId = ItemId Text
  deriving stock (Eq, Ord, Show)

data ItemKind
  = Movie | Series | Season | Episode | Video | Folder
  | BoxSet | Trailer
  | MusicArtist | MusicAlbum | Song | Playlist
  | Channel | Program | Recording
  | OtherKind
  deriving stock (Eq, Show)

data Item = Item
  { itemId :: ItemId
  , itemName :: Text
  , itemOriginalTitle :: Maybe Text
  , itemKind :: ItemKind
  , itemYear :: Maybe Int
  , itemOverview :: Maybe Text
  , itemRuntime :: Maybe Double
  , itemPosition :: Double
  , itemPlayed :: Bool
  , itemUnplayed :: Maybe Int
  , itemRating :: Maybe Double
  , itemOfficialRating :: Maybe Text
  , itemGenres :: [Text]
  , itemSeriesId :: Maybe ItemId
  , itemSeriesName :: Maybe Text
  , itemSeason :: Maybe Int
  , itemEpisode :: Maybe Int -- ^ also the track number of a 'Song'
  , itemFavorite :: Bool
  , itemArtist :: Maybe Text
  , itemAlbum :: Maybe Text
  , itemChannelName :: Maybe Text
  , itemStart :: Maybe UTCTime -- ^ programmes and recordings
  , itemEnd :: Maybe UTCTime
  , itemTimerId :: Maybe Text -- ^ set when a recording is scheduled
  , itemImdb :: Maybe Text
  , itemTmdb :: Maybe Text
  }
  deriving stock (Eq, Show)

data LibraryKind
  = MovieLibrary | ShowLibrary | MusicLibrary | CollectionLibrary
  | PlaylistLibrary | LiveTvLibrary | OtherLibrary
  deriving stock (Eq, Show)

data Library = Library
  { libraryId :: ItemId
  , libraryName :: Text
  , libraryKind :: LibraryKind
  }
  deriving stock (Eq, Show)

data Page a = Page {pageItems :: [a], pageStart :: Int, pageTotal :: Int}
  deriving stock (Eq, Show, Functor)

-- * Browsing

-- | What to list. 'ItemId's name the library or parent item.
data Source
  = Children ItemId -- ^ folders, series, seasons, box sets, albums
  | Artists ItemId
  | Albums ItemId
  | Songs ItemId
  | ArtistAlbums ItemId
  | PlaylistEntries ItemId
  | Favorites
  | History -- ^ watched, most recent first
  | Channels
  | Guide ItemId -- ^ programmes of one channel
  | Recordings
  deriving stock (Eq, Show)

data SortBy = SortDefault | SortName | SortDateAdded | SortReleased | SortRating | SortRuntime | SortRandom
  deriving stock (Eq, Show, Enum, Bounded)

data ItemFilter = OnlyUnplayed | OnlyPlayed | OnlyFavorites | OnlyResumable
  deriving stock (Eq, Show, Enum, Bounded)

data Query = Query
  { querySort :: SortBy
  , queryDescending :: Bool
  , queryFilters :: [ItemFilter]
  , queryGenre :: Maybe Text
  }
  deriving stock (Eq, Show)

defaultQuery :: Query
defaultQuery = Query SortDefault False [] Nothing

data Chapter = Chapter {chapterName :: Text, chapterStart :: Double}
  deriving stock (Eq, Show)

-- | A server-side stream; 'streamIndex' is Jellyfin's, not mpv's.
data MediaStream = MediaStream
  { streamIndex :: Int
  , streamKind :: TrackKind
  , streamLabel :: Text
  , streamLanguage :: Maybe Text
  , streamDefault :: Bool
  }
  deriving stock (Eq, Show)

data Person = Person {personName :: Text, personRole :: Text}
  deriving stock (Eq, Show)

data Details = Details
  { detailPeople :: [Person]
  , detailChapters :: [Chapter]
  , detailStreams :: [MediaStream]
  , detailTrailers :: [Item]
  , detailExtras :: [Item]
  }
  deriving stock (Eq, Show)

-- | Decoded artwork: row-major RGB8, @3 * width * height@ bytes.
data Poster = Poster {posterWidth :: Int, posterHeight :: Int, posterRgb :: ByteString}
  deriving stock (Eq, Show)

-- * Server, session and permissions

data FoundServer = FoundServer {foundName :: Text, foundUrl :: Text}
  deriving stock (Eq, Show)

data QuickConnect = QuickConnect
  { quickCode :: Text -- ^ shown to the user
  , quickWait :: IO (Either ApiError Account) -- ^ blocks until approved; cancel by killing the thread
  }

-- | What this user and server allow. The UI hides what is False.
data Capabilities = Capabilities
  { canTranscode :: Bool
  , canLiveTv :: Bool
  , canManageRecordings :: Bool
  , canControlOthers :: Bool
  , serverVersion :: Text
  }
  deriving stock (Eq, Show)

-- | Local preferences, persisted with the config.
data Prefs = Prefs
  { prefAudioLanguage :: Maybe Text -- ^ ISO 639-2, as Jellyfin reports it
  , prefSubtitleLanguage :: Maybe Text
  , prefSubtitles :: Bool
  , prefMaxBitrate :: Maybe Int -- ^ bits per second
  , prefSpeed :: Double
  , prefAutoplayNext :: Bool
  , prefTheme :: Int
  , prefAsciiOnly :: Bool
  , prefAudioDelay :: Double -- ^ seconds the sound is delayed against the picture, as in mpv
  , prefPluginTheme :: Maybe Text -- ^ by name; while no plugin offers it, 'prefTheme' shows
  }
  deriving stock (Eq, Show)

defaultPrefs :: Prefs
defaultPrefs = Prefs Nothing Nothing False Nothing 1 True 0 False 0 Nothing

-- * Remote control

data RemoteSession = RemoteSession
  { remoteId :: Text
  , remoteDevice :: Text
  , remoteClient :: Text
  , remoteUser :: Text
  , remoteNowPlaying :: Maybe Text
  , remotePosition :: Double
  , remotePaused :: Bool
  , remoteControllable :: Bool
  }
  deriving stock (Eq, Show)

-- | Sent to another session.
data RemoteCommand
  = RemotePlay [ItemId]
  | RemoteTogglePause
  | RemoteStop
  | RemoteSeek Double
  | RemoteNext
  | RemotePrevious
  | RemoteVolume Int
  | RemoteMessage Text
  deriving stock (Eq, Show)

-- | Received from another client that controls us.
data Incoming
  = IncomingPlay [Item]
  | IncomingCommand PlayerCommand
  | IncomingNext
  | IncomingPrevious
  | IncomingQueue Bool [Item] -- ^ True: play them next
  | IncomingMessage Text
  | IncomingAsk Text Int Ask -- ^ a plugin's list or prompt, and its number
  deriving stock (Eq, Show)

-- | What a plugin asks the viewer.
data Ask
  = AskList Text [(Text, Text, Maybe ItemId)] [(Char, Text)] -- ^ title; rows with detail and poster; extra keys
  | AskText Text Bool -- ^ label; True masks what is typed
  deriving stock (Eq, Show)

data ApiError
  = BadServerUrl
  | Unauthorized -- ^ wrong password at login; expired session elsewhere
  | Forbidden
  | NotFound
  | HttpStatus Int
  | TimedOut
  | TlsFailure
  | Unreachable Text
  | BadResponse Text
  | NotAllowed Text -- ^ the server or user policy refuses; says what
  deriving stock (Eq, Show)

data Account = Account {accountServer :: Text, accountUser :: Text}
  deriving stock (Eq, Show)

-- * Playback

data PlayMethod = DirectPlay | DirectStream | Transcode
  deriving stock (Eq, Show)

-- | Per-play choices. Anything Nothing falls back to 'Prefs'.
data PlayOptions = PlayOptions
  { optAudioStream :: Maybe Int -- ^ 'streamIndex'
  , optSubtitleStream :: Maybe Int -- ^ 'streamIndex'; -1 for none
  , optForceTranscode :: Bool
  , optStart :: Maybe Double -- ^ start here, whatever the saved position says
  }
  deriving stock (Eq, Show)

defaultOptions :: PlayOptions
defaultOptions = PlayOptions Nothing Nothing False Nothing

data ExternalSubtitle = ExternalSubtitle
  { subtitleUrl :: Text
  , subtitleTitle :: Text
  , subtitleLanguage :: Maybe Text
  }
  deriving stock (Eq, Show)

data PlayRequest = PlayRequest
  { playUrl :: Text
  , playAuthHeader :: Secret -- ^ full "Name: value" HTTP header; never in argv
  , playStart :: Double
  , playTitle :: Text
  , playSubtitles :: [ExternalSubtitle]
  , playMethod :: PlayMethod
  , playChapters :: [Chapter]
  , playAudioTrack :: Maybe Int -- ^ mpv audio id to select; Nothing: mpv decides
  , playSubtitleTrack :: Maybe Int -- ^ mpv subtitle id; Just 0: off
  , playSpeed :: Double
  , playAudioOnly :: Bool -- ^ music: no video window
  , playAudioDelay :: Double -- ^ 'prefAudioDelay'
  , playOriginal :: Maybe Original
    -- ^ what 'playUrl' was converted from. Nothing for 'DirectPlay', where
    -- 'playUrl' is that itself, and for live streams, which have none.
  }
  deriving stock (Eq, Show)

-- | The server's file behind a converted stream, for cutting clips from.
data Original = Original
  { originalUrl :: Text
  , originalAudio :: Maybe Int -- ^ the track being heard, counted among the file's audio tracks from 1
  , originalLanguage :: Maybe Text -- ^ of the track being heard
  }
  deriving stock (Eq, Show)

data TrackKind = AudioTrack | SubtitleTrack
  deriving stock (Eq, Show)

data Track = Track
  { trackId :: Int
  , trackKind :: TrackKind
  , trackLabel :: Text
  , trackSelected :: Bool
  , trackLanguage :: Maybe Text
  }
  deriving stock (Eq, Show)

data PlayerStatus = PlayerStatus
  { statusPosition :: Double
  , statusDuration :: Maybe Double
  , statusPaused :: Bool
  , statusTracks :: [Track]
  , statusSpeed :: Double
  , statusVolume :: Int -- ^ percent
  , statusChapter :: Maybe Int -- ^ index into 'playChapters'
  }
  deriving stock (Eq, Show)

data EndReason = Finished | Stopped | Failed Text
  deriving stock (Eq, Show)

data PlayerEvent
  = Status PlayerStatus
  | Ended EndReason
  | AudioMissing Bool -- ^ there is no working audio device; playback goes on
  | SubtitleShown (Maybe SubtitleLine) -- ^ the text on screen changed; own player only
  deriving stock (Eq, Show)

data PlayerCommand
  = TogglePause
  | SeekBy Double
  | SeekTo Double
  | CycleAudio
  | CycleSubtitle
  | SetPaused Bool
  | SetSpeed Double
  | SetVolume Int
  | ToggleMute
  | ChapterStep Int
  | SelectTrack TrackKind (Maybe Int)
  | AddSubtitle Text Text Text -- ^ a subtitle file's contents, title, language
  | Quit
  deriving stock (Eq, Show)

-- | A text subtitle line about to be shown; times in seconds.
data SubtitleLine = SubtitleLine
  { lineStart :: Double
  , lineEnd :: Double
  , lineText :: Text -- ^ without markup; lines split by newlines
  }
  deriving stock (Eq, Show)

{- | What rewrites subtitle lines just now; 'Nothing': nothing does. The rewrite
may take a while, and gives the text it got when it has no other.
-}
type LineFilter = IO (Maybe (SubtitleLine -> IO Text))

data Player = Player
  { playerCommand :: PlayerCommand -> IO () -- ^ non-blocking
  , playerWait :: IO () -- ^ returns after 'Ended' was delivered
  }

{- | Returns promptly. The callback runs on one thread, off the UI thread, and
receives exactly one 'Ended' as its last event, also when launching fails.
-}
type StartPlayer = PlayRequest -> (PlayerEvent -> IO ()) -> IO Player

-- * Backend

-- | 'ReportFailed': nothing ever played. Release server resources (live stream,
-- transcode) without touching the resume point.
data ReportState = ReportStarted | ReportProgress | ReportStopped | ReportFailed
  deriving stock (Eq, Show)

-- | Sends one playback report. Blocking is fine; must not throw.
type Reporter = ReportState -> PlayerStatus -> IO ()

-- | Blocking calls: run them off the UI thread. Real and mock are two values.
data Backend = Backend
  { savedAccount :: IO (Maybe Account)
  , login :: Text -> Text -> Secret -> IO (Either ApiError Account) -- ^ server, user, password
  , logout :: IO ()
  , libraries :: IO (Either ApiError [Library])
  , browse :: Source -> Query -> Int -> IO (Either ApiError (Page Item)) -- ^ last: start index
  , genres :: ItemId -> IO (Either ApiError [Text])
  , details :: ItemId -> IO (Either ApiError Details)
  , poster :: ItemId -> Int -> Int -> IO (Maybe Poster)
    -- ^ primary image fitted within width x height pixels; Nothing if there is none
  , setFavorite :: ItemId -> Bool -> IO (Either ApiError ())
  , setPlayed :: ItemId -> Bool -> IO (Either ApiError ())
  , addToPlaylist :: ItemId -> [ItemId] -> IO (Either ApiError ()) -- ^ playlist, items
  , setRecording :: Item -> Bool -> IO (Either ApiError ()) -- ^ schedule or cancel
  , discoverServers :: IO [FoundServer] -- ^ LAN broadcast; returns after a short wait
  , quickConnect :: Text -> IO (Either ApiError QuickConnect) -- ^ server
  , capabilities :: IO (Either ApiError Capabilities)
  , loadPrefs :: IO Prefs
  , savePrefs :: Prefs -> IO ()
  , remoteSessions :: IO (Either ApiError [RemoteSession])
  , sendRemote :: Text -> RemoteCommand -> IO (Either ApiError ()) -- ^ 'remoteId'
  , listenRemote :: (Incoming -> IO ()) -> IO () -- ^ makes us controllable; blocks, reconnects
  , resumeItems :: IO (Either ApiError [Item])
  , nextUp :: IO (Either ApiError [Item])
  , latestItems :: IO (Either ApiError [Item])
  , searchItems :: Text -> IO (Either ApiError [Item])
  , itemsById :: [ItemId] -> IO (Either ApiError [Item]) -- ^ those that exist, in any order
  , preparePlayback :: Item -> PlayOptions -> IO (Either ApiError (PlayRequest, Reporter))
  }

-- * Plugins, as the interface sees them

data PluginState = PluginOn | PluginOff | PluginFailed
  deriving stock (Eq, Show)

data PluginInfo = PluginInfo
  { pluginName :: Text
  , pluginState :: PluginState
  , pluginSecrets :: [(Text, Bool)] -- ^ those it has asked for, and whether each is set
  , pluginCommands :: [Text] -- ^ what the viewer can start
  }
  deriving stock (Eq, Show)

-- | How one of the interface's meanings looks; colours are red, green, blue.
data Paint = Paint
  { paintFg, paintBg :: Maybe (Word8, Word8, Word8)
  , paintBold, paintUnderline :: Bool
  }
  deriving stock (Eq, Show)

-- | Colours a plugin offers, by the names of the attributes in "UI.Theme".
data PluginTheme = PluginTheme {themeName :: Text, themePaints :: [(Text, Paint)]}
  deriving stock (Eq, Show)

-- | Something a plugin wants on screen; Lazyfin lays it out and draws it.
data Overlay = Overlay
  { overlayText :: Text
  , overlayPoster :: Maybe ItemId
  , overlayRows :: Int -- ^ height of the poster in lines
  , overlayAt :: (Ordering, Ordering) -- ^ down, across: 'LT' top or left, 'EQ' middle, 'GT' bottom or right
  , overlaySelect :: Maybe (Text, Int) -- ^ words can be picked: the plugin, and its number for this
  }
  deriving stock (Eq, Show)

-- | An entry a plugin puts on an item's page.
data ItemAction = ItemAction
  { actionPlugin :: Text
  , actionLabel :: Text
  , actionKinds :: [Text] -- ^ lower case; none: every kind
  }
  deriving stock (Eq, Show)

data Plugins = Plugins
  { listPlugins :: IO [PluginInfo]
  , listThemes :: IO [PluginTheme]
  , commandKeys :: IO [(Char, Text, Text)] -- ^ key, plugin, command
  , watchOffers :: IO () -> IO () -- ^ runs it now and whenever themes, keys or overlays change
  , listOverlays :: IO [Overlay] -- ^ oldest first
  , pickedText :: (Text, Int) -> Int -> Int -> Text -> IO () -- ^ overlay, first and last word from 0, the text
  , itemActions :: IO [ItemAction]
  , runAction :: ItemAction -> Maybe Account -> Item -> IO ()
  , enablePlugin :: Text -> Bool -> IO () -- ^ remembered; may wait for the plugin to stop
  , reloadPlugins :: IO () -- ^ read the folder again; may wait likewise
  , setSecret :: Text -> Text -> Secret -> IO (Either Text ()) -- ^ plugin, name; empty forgets it
  , itemSelected :: Maybe Account -> Item -> IO ()
  , itemOpened :: Maybe Account -> Item -> IO ()
  , runCommand :: Text -> Text -> IO () -- ^ plugin, command
  , chose :: Text -> Int -> Int -> Maybe Char -> IO () -- ^ plugin, list, row from 0, extra key
  , typed :: Text -> Int -> Text -> IO () -- ^ plugin, prompt, what was typed
  , queueChanged :: [Item] -> Int -> IO () -- ^ what is queued, and which of them is current
  }
