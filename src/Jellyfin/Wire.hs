-- | JSON shapes of the Jellyfin API (OpenAPI 12.4.0), decoded into Core types.
module Jellyfin.Wire
  ( WItem (..)
  , WLibraries (..)
  , WPage (..)
  , WAuth (..)
  , WDetails (..)
  , WArtParents (..)
  , WNames (..)
  , WUser (..)
  , WVersion (..)
  , WSessions (..)
  , WQuick (..)
  , ticksToSeconds
  , secondsToTicks
  ) where

import Core.Types
import Control.Applicative ((<|>))
import Data.Aeson
import Data.Aeson.Types (Parser)
import Data.Int (Int64)
import Data.List (nub, sortOn)
import Data.Maybe (catMaybes, fromMaybe, listToMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (UTCTime)

ticksToSeconds :: Int64 -> Double
ticksToSeconds t = fromIntegral t / 1e7

secondsToTicks :: Double -> Int64
secondsToTicks s = round (max 0 s * 1e7)

newtype WItem = WItem {unWItem :: Item}

instance FromJSON WItem where
  parseJSON = withObject "BaseItemDto" $ \o -> do
    ident <- ItemId <$> o .: "Id"
    name <- fromMaybe "" <$> o .:? "Name"
    original <- o .:? "OriginalTitle"
    kind <- maybe OtherKind toKind <$> o .:? "Type"
    year <- o .:? "ProductionYear"
    overview <- o .:? "Overview"
    runtime <- fmap ticksToSeconds <$> o .:? "RunTimeTicks"
    rating <- o .:? "CommunityRating"
    official <- o .:? "OfficialRating"
    genres <- o .:? "Genres" .!= []
    userData <- o .:? "UserData" .!= mempty
    position <- maybe 0 ticksToSeconds <$> userData .:? "PlaybackPositionTicks"
    played <- userData .:? "Played" .!= False
    unplayed <- userData .:? "UnplayedItemCount"
    seriesId <- fmap ItemId <$> o .:? "SeriesId"
    seriesName <- o .:? "SeriesName"
    parentIndex <- o .:? "ParentIndexNumber"
    index <- o .:? "IndexNumber"
    favorite <- userData .:? "IsFavorite" .!= False
    albumArtist <- o .:? "AlbumArtist"
    artists <- o .:? "Artists" .!= []
    album <- o .:? "Album"
    channel <- o .:? "ChannelName"
    start <- o .:? "StartDate" :: Parser (Maybe UTCTime)
    end <- o .:? "EndDate"
    timer <- o .:? "TimerId"
    providers <- o .:? "ProviderIds" .!= mempty
    imdb <- providers .:? "Imdb"
    tmdb <- providers .:? "Tmdb"
    pure . WItem $
      Item
        { itemId = ident
        , itemName = name
        , itemOriginalTitle = original
        , itemKind = kind
        , itemYear = year
        , itemOverview = overview
        , itemRuntime = runtime
        , itemPosition = position
        , itemPlayed = played
        , itemUnplayed = unplayed
        , itemRating = rating
        , itemOfficialRating = official
        , itemGenres = genres
        , itemSeriesId = seriesId
        , itemSeriesName = seriesName
        , itemSeason = if kind == Episode then parentIndex else Nothing
        , itemEpisode = if kind `elem` [Episode, Song] then index else Nothing
        , itemFavorite = favorite
        , itemArtist = albumArtist <|> listToMaybe artists
        , itemAlbum = album
        , itemChannelName = channel
        , itemStart = start
        , itemEnd = end
        , itemTimerId = timer
        , itemImdb = imdb
        , itemTmdb = tmdb
        }

toKind :: Text -> ItemKind
toKind = \case
  "Movie" -> Movie
  "Series" -> Series
  "Season" -> Season
  "Episode" -> Episode
  "Video" -> Video
  "MusicVideo" -> Video
  "Folder" -> Folder
  "CollectionFolder" -> Folder
  "UserView" -> Folder
  "BoxSet" -> BoxSet
  "Trailer" -> Trailer
  "MusicArtist" -> MusicArtist
  "MusicAlbum" -> MusicAlbum
  "Audio" -> Song
  "Playlist" -> Playlist
  "TvChannel" -> Channel
  "LiveTvChannel" -> Channel
  "Program" -> Program
  "TvProgram" -> Program
  "LiveTvProgram" -> Program
  "Recording" -> Recording
  _ -> OtherKind

-- | BaseItemDtoQueryResult
newtype WPage = WPage (Page Item)

instance FromJSON WPage where
  parseJSON = withObject "BaseItemDtoQueryResult" $ \o -> do
    found <- map unWItem <$> o .: "Items"
    start <- o .:? "StartIndex" .!= 0
    total <- o .:? "TotalRecordCount" .!= (start + length found)
    pure (WPage (Page found start total))

-- | \/UserViews, keeping the libraries that hold something playable.
newtype WLibraries = WLibraries [Library]

instance FromJSON WLibraries where
  parseJSON = withObject "BaseItemDtoQueryResult" $ \o ->
    WLibraries . catMaybes <$> (o .: "Items" >>= traverse library)
    where
      library :: Value -> Parser (Maybe Library)
      library = withObject "view" $ \o -> do
        ident <- ItemId <$> o .: "Id"
        name <- fromMaybe "" <$> o .:? "Name"
        collection <- o .:? "CollectionType"
        let lib = Just . Library ident name
        pure $ case collection :: Maybe Text of
          Just "movies" -> lib MovieLibrary
          Just "tvshows" -> lib ShowLibrary
          Just "music" -> lib MusicLibrary
          Just "boxsets" -> lib CollectionLibrary
          Just "playlists" -> lib PlaylistLibrary
          Just "livetv" -> lib LiveTvLibrary
          Just c | c `elem` ["books", "photos"] -> Nothing
          _ -> lib OtherLibrary

-- | AuthenticationResult
data WAuth = WAuth {authToken :: Secret, authUserName :: Text}

instance FromJSON WAuth where
  parseJSON = withObject "AuthenticationResult" $ \o -> do
    user <- o .: "User"
    WAuth . Secret <$> o .: "AccessToken" <*> (user .:? "Name" .!= "")

-- | The parts of a full BaseItemDto that 'Item' does not carry.
data WDetails = WDetails
  { wPeople :: [Person]
  , wChapters :: [Chapter]
  , wStreams :: [MediaStream]
  }

instance FromJSON WDetails where
  parseJSON = withObject "BaseItemDto" $ \o -> do
    -- The audio the server would pick for this user, which need not be the file's default.
    preferred <-
      o .:? "MediaSources" .!= [] >>= \case
        source : _ -> source .:? "DefaultAudioStreamIndex"
        [] -> pure Nothing
    let serverDefault s = case preferred of
          Just i | streamKind s == AudioTrack -> s{streamDefault = streamIndex s == i}
          _ -> s
    WDetails
      <$> (o .:? "People" .!= [] >>= traverse person)
      <*> (o .:? "Chapters" .!= [] >>= traverse chapter)
      <*> (map serverDefault . sortOn streamIndex . catMaybes <$> (o .:? "MediaStreams" .!= [] >>= traverse stream))
    where
      person = withObject "BaseItemPerson" $ \o -> do
        name <- o .:? "Name" .!= ""
        role <- o .:? "Role" .!= ""
        kind <- o .:? "Type" .!= ""
        pure (Person name (if role == "" then kind else role))
      chapter = withObject "ChapterInfo" $ \o ->
        Chapter <$> o .:? "Name" .!= "" <*> (ticksToSeconds <$> o .: "StartPositionTicks")
      stream = withObject "MediaStream" $ \o -> do
        kind <- o .:? "Type"
        index <- o .: "Index"
        title <- o .:? "DisplayTitle"
        language <- o .:? "Language"
        def <- o .:? "IsDefault" .!= False
        let make k = MediaStream index k (fromMaybe (fromMaybe ("Track " <> T.pack (show index)) language) title) language def
        pure $ case kind :: Maybe Text of
          Just "Audio" -> Just (make AudioTrack)
          Just "Subtitle" -> Just (make SubtitleTrack)
          _ -> Nothing

-- | The items an image-less BaseItemDto can borrow artwork from, nearest first.
newtype WArtParents = WArtParents [Text]

instance FromJSON WArtParents where
  parseJSON = withObject "BaseItemDto" $ \o ->
    WArtParents . nub . catMaybes <$> traverse (o .:?) ["AlbumId", "ParentPrimaryImageItemId", "SeriesId"]

-- | Names of a BaseItemDtoQueryResult (genres).
newtype WNames = WNames [Text]

instance FromJSON WNames where
  parseJSON = withObject "BaseItemDtoQueryResult" $ \o ->
    WNames <$> (o .: "Items" >>= traverse (withObject "item" (.: "Name")))

-- | UserDto with the policy bits that matter here.
data WUser = WUser
  { userId :: Text
  , mayTranscode :: Bool
  , mayLiveTv :: Bool
  , mayRecord :: Bool
  , mayControl :: Bool
  }

instance FromJSON WUser where
  parseJSON = withObject "UserDto" $ \o -> do
    ident <- o .: "Id"
    policy <- o .:? "Policy" .!= mempty
    let may key = policy .:? key .!= False
    others <- may "EnableRemoteControlOfOtherUsers"
    shared <- may "EnableSharedDeviceControl"
    WUser ident
      <$> may "EnableVideoPlaybackTranscoding"
      <*> may "EnableLiveTvAccess"
      <*> may "EnableLiveTvManagement"
      <*> pure (others || shared)

-- | PublicSystemInfo
newtype WVersion = WVersion Text

instance FromJSON WVersion where
  parseJSON = withObject "PublicSystemInfo" $ \o -> WVersion <$> o .: "Version"

-- | [SessionInfoDto], each with the device id it belongs to.
newtype WSessions = WSessions [(Text, RemoteSession)]

instance FromJSON WSessions where
  parseJSON v = WSessions <$> (parseJSON v >>= traverse session)
    where
      session = withObject "SessionInfoDto" $ \o -> do
        ident <- o .: "Id"
        device <- o .:? "DeviceId" .!= ""
        name <- o .:? "DeviceName" .!= ""
        client <- o .:? "Client" .!= ""
        user <- o .:? "UserName" .!= ""
        playing <- o .:? "NowPlayingItem" >>= traverse (withObject "NowPlayingItem" (\i -> i .:? "Name" .!= ""))
        state <- o .:? "PlayState" .!= mempty
        position <- maybe 0 ticksToSeconds <$> state .:? "PositionTicks"
        paused <- state .:? "IsPaused" .!= False
        controllable <- o .:? "SupportsRemoteControl" .!= False
        pure (device, RemoteSession ident name client user playing position paused controllable)

-- | QuickConnectResult
data WQuick = WQuick {quickSecret :: Secret, quickShown :: Text, quickApproved :: Bool}

instance FromJSON WQuick where
  parseJSON = withObject "QuickConnectResult" $ \o ->
    WQuick . Secret <$> o .: "Secret" <*> o .: "Code" <*> o .:? "Authenticated" .!= False
