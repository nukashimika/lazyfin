-- | 'Backend' over a real server.
module Jellyfin.Client
  ( newBackend
  , jellyfinBackend
  , displayTitle
  , sourceRequest
  , decodePoster
  ) where

import Codec.Picture (Image (..), PixelRGB8 (..), convertRGB8, decodeImage, generateImage, pixelAt)
import Control.Concurrent (threadDelay)
import Control.Exception (IOException, SomeAsyncException (..), SomeException, evaluate, fromException, throwIO, try)
import Control.Monad (void)
import Core.Types
import Data.Aeson (FromJSON, Value, object, (.=))
import Data.Aeson qualified as A
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as BL
import Data.IORef
import Data.List (find)
import Data.Maybe (fromMaybe, isJust, mapMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Vector.Storable qualified as VS
import Jellyfin.Config
import Jellyfin.Http
import Jellyfin.Negotiate
import Jellyfin.Remote
import Jellyfin.Wire
import Network.HTTP.Client.TLS (newTlsManager)
import System.Timeout (timeout)

-- | The backend the app uses, with state in the XDG config directory.
newBackend :: IO Backend
newBackend = defaultConfigDir >>= jellyfinBackend

jellyfinBackend :: FilePath -> IO Backend
jellyfinBackend dir = do
  manager <- newTlsManager
  device <- deviceId dir
  current <- loadSession dir >>= newIORef
  kinds <- newIORef [] -- library id to kind, filled by 'libraries'
  art <- newIORef ([] :: [(ArtKey, Maybe Poster)]) -- most recently used first
  let authorized :: (Session -> IO (Either ApiError a)) -> IO (Either ApiError a)
      authorized act = readIORef current >>= maybe (pure (Left Unauthorized)) act

      header session = authorization device (Just (sessionToken session))
      call session verb path params body =
        send manager (sessionServer session) (header session) verb path params body
      anonymous base verb path params body =
        send manager base (authorization device Nothing) verb path params body

      get :: (FromJSON a) => Text -> [(Text, Text)] -> IO (Either ApiError a)
      get path params = authorized $ \s -> (>>= parse) <$> call s "GET" path params Nothing

      change verb path params body = authorized $ \s -> fmap (const ()) <$> call s verb path params body
      post path body = change "POST" path [] body

      page path params = fmap (\(WPage p) -> p) <$> get path params
      list path params = fmap pageItems <$> page path (params <> [fields])
      plainList path params = fmap (map unWItem) <$> get path params

      started base name token = do
        let session = Session base name token
        writeIORef current (Just session)
        writeIORef art []
        -- An unwritable config only costs logging in again next time.
        _ <- try @IOException (saveSession dir session)
        pure (Right (Account base name))

      signedIn base response = case response >>= parse of
        Left e -> pure (Left e)
        Right (WAuth token name) -> started base name token

      signIn server user (Secret password) =
        case normalizeServer server of
          Left e -> pure (Left e)
          Right base -> do
            let body = object ["Username" .= user, "Pw" .= password]
            anonymous base "POST" "/Users/AuthenticateByName" [] (Just body) >>= signedIn base

      quick server = case normalizeServer server of
        Left e -> pure (Left e)
        Right base -> do
          enabled <- (>>= parse) <$> anonymous base "GET" "/QuickConnect/Enabled" [] Nothing
          case enabled of
            Left e -> pure (Left e)
            Right False -> pure (Left (NotAllowed "Quick Connect is turned off on this server"))
            Right True -> do
              initiated <- (>>= parse) <$> anonymous base "POST" "/QuickConnect/Initiate" [] Nothing
              pure $ do
                WQuick (Secret secret) code _ <- initiated
                -- Poll every 3 s for up to 10 minutes.
                let wait 0 = pure (Left TimedOut)
                    wait n = do
                      state <- (>>= parse) <$> anonymous base "GET" "/QuickConnect/Connect" [("secret", secret)] Nothing
                      case state of
                        Left e -> pure (Left e)
                        Right q
                          | quickApproved q ->
                              anonymous base "POST" "/Users/AuthenticateWithQuickConnect" [] (Just (object ["Secret" .= secret]))
                                >>= signedIn base
                          | otherwise -> threadDelay 3_000_000 >> wait (n - 1)
                Right (QuickConnect code (wait (200 :: Int)))

      me = get "/Users/Me" []

      allowed = do
        user <- me
        version <- get "/System/Info/Public" []
        pure $ do
          u <- user
          WVersion v <- version
          if supported v
            then Right (Capabilities (mayTranscode u) (mayLiveTv u) (mayRecord u) (mayControl u) v)
            else Left (NotAllowed ("Jellyfin " <> v <> " is too old; 10.9 or newer is needed"))

      browseSource source q start = case source of
        Channels -> page "/LiveTv/Channels" (paging <> [fields, ("addCurrentProgram", "true")])
        Guide (ItemId c) ->
          page "/LiveTv/Programs" (paging <> [fields, ("channelIds", c), ("hasAired", "false"), ("sortBy", "StartDate")])
        Recordings ->
          fmap (fmap (\i -> i{itemKind = Recording})) <$> page "/LiveTv/Recordings" (paging <> [fields])
        _ -> do
          kind <- case source of
            Children parent -> lookup parent <$> readIORef kinds
            _ -> pure Nothing
          let (path, params) = sourceRequest kind source q
          page path (params <> paging <> [fields])
        where
          paging = [("startIndex", number start), limit 100]

      details (ItemId i) = do
        full <- get ("/Items/" <> i) []
        -- Not every kind has these; a refusal just means none.
        trailers <- plainList ("/Items/" <> i <> "/LocalTrailers") []
        extras <- plainList ("/Items/" <> i <> "/SpecialFeatures") []
        pure $ do
          WDetails people chapters streams <- full
          Right (Details people chapters streams (orNone trailers) (orNone extras))

      artwork ident@(ItemId i) w h
        | w <= 0 || h <= 0 = pure Nothing
        | otherwise = do
            let key = (ident, w, h)
            hit <- lookup key <$> readIORef art
            case hit of
              Just known -> remember key known >> pure known
              Nothing -> do
                outcome <- try (fetchArt i w h)
                case outcome of
                  Right (Right found) -> remember key found >> pure found
                  -- Transient: ask again next time.
                  Right (Left _) -> pure Nothing
                  Left (e :: SomeException)
                    | isJust (fromException e :: Maybe SomeAsyncException) -> throwIO e
                    | otherwise -> pure Nothing

      remember key value = atomicModifyIORef' art $ \old -> (cached key value old, ())

      -- Right Nothing means there is certainly no artwork, and is cached.
      fetchArt i w h = do
        own <- image i w h
        case own of
          Right Nothing -> do
            -- Songs borrow the album's cover, episodes the season's or series'.
            parents <- get ("/Items/" <> i) []
            case parents of
              Right (WArtParents ids) -> firstArt [image p w h | p <- ids]
              Left NotFound -> pure (Right Nothing)
              Left e -> pure (Left e)
          _ -> pure own

      firstArt [] = pure (Right Nothing)
      firstArt (next : rest) =
        next >>= \case
          Right Nothing -> firstArt rest
          found -> pure found

      image i w h = do
        response <-
          authorized $ \s ->
            call s "GET" ("/Items/" <> i <> "/Images/Primary")
              [("maxWidth", number w), ("maxHeight", number h), ("format", "Jpg"), ("quality", "90")]
              Nothing
        case response of
          Right body -> Right <$> evaluate (decodePoster w h (BL.toStrict body))
          Left NotFound -> pure (Right Nothing)
          Left e -> pure (Left e)

      record it on
        | on = do
            defaults <- get "/LiveTv/Timers/Defaults" [("programId", unId (itemId it))]
            either (pure . Left) (post "/LiveTv/Timers" . Just) (defaults :: Either ApiError Value)
        | Just timer <- itemTimerId it = change "DELETE" ("/LiveTv/Timers/" <> timer) [] Nothing
        | otherwise = pure (Left (NotAllowed "nothing is scheduled for this programme"))

      sessions = do
        user <- me
        case user of
          Left e -> pure (Left e)
          Right u -> do
            found <- get "/Sessions" [("controllableByUserId", userId u), ("activeWithinSeconds", "960")]
            pure (fmap (\(WSessions l) -> [s | (d, s) <- l, d /= device]) found)

      remote target command = case command of
        RemotePlay ids ->
          change "POST" (to "/Playing") [("playCommand", "PlayNow"), ("itemIds", T.intercalate "," (map unId ids))] Nothing
        RemoteTogglePause -> playstate "PlayPause" []
        RemoteStop -> playstate "Stop" []
        RemoteSeek s -> playstate "Seek" [("seekPositionTicks", T.pack (show (secondsToTicks s)))]
        RemoteNext -> playstate "NextTrack" []
        RemotePrevious -> playstate "PreviousTrack" []
        RemoteVolume v ->
          post (to "/Command") . Just $
            object ["Name" .= text "SetVolume", "Arguments" .= object ["Volume" .= show v]]
        RemoteMessage m -> post (to "/Message") (Just (object ["Header" .= text "Lazyfin", "Text" .= m]))
        where
          to suffix = "/Sessions/" <> target <> suffix
          playstate name params = change "POST" (to ("/Playing/" <> name)) params Nothing

      -- Reconnects for ever; killing the thread is the way out.
      listen emit = do
        readIORef current >>= \case
          Nothing -> pure ()
          Just s -> do
            outcome <- try (connectSocket (sessionServer s) (header s) register (obey emit))
            case outcome of
              Left (e :: SomeException)
                | isJust (fromException e :: Maybe SomeAsyncException) -> throwIO e
              _ -> pure ()
        threadDelay 5_000_000
        listen emit

      register =
        void . post "/Sessions/Capabilities/Full" . Just $
          object
            [ "PlayableMediaTypes" .= [text "Video", text "Audio"]
            , "SupportedCommands" .= [text "PlayState", "SetVolume", "ToggleMute", "DisplayMessage"]
            , "SupportsMediaControl" .= True
            ]

      obey emit message = case parseMessage message of
        Do incoming -> emit incoming
        PlayItems ids position -> do
          found <- list "/Items" [("ids", T.intercalate "," (map unId ids))]
          case found of
            Right items@(_ : _) -> do
              let ordered = [it | i <- ids, Just it <- [find ((== i) . itemId) items]]
              case ordered of
                first : rest -> emit (IncomingPlay (first{itemPosition = position} : rest))
                [] -> pure ()
            _ -> pure ()
        _ -> pure ()

      -- A zero position on the given item means "from the start"; otherwise the
      -- server is asked again, in case it was continued on another device.
      play it options
        | itemKind it `notElem` [Movie, Episode, Video, Song, Trailer, Recording, Channel] =
            pure (Left (NotAllowed "this cannot be played directly"))
        | otherwise = do
            let ident = unId (itemId it)
            prefs <- loadPreferences dir
            full <- get ("/Items/" <> ident) []
            case (,) <$> (full >>= asItem) <*> (full >>= asDetails) of
              Left e -> pure (Left e)
              Right (now, WDetails _ chapters streams) -> do
                let chosen = chooseStreams prefs options streams
                    body = playbackBody (prefMaxBitrate prefs) options chosen (itemKind it == Channel)
                response <- authorized $ \s -> (>>= parse) <$> call s "POST" ("/Items/" <> ident <> "/PlaybackInfo") [] (Just body)
                case response >>= plan chosen of
                  Left e -> do
                    -- No report will follow, so release an opened live stream here.
                    mapM_ (mapM_ close . mapMaybe sourceLiveStream . infoSources) response
                    pure (Left e)
                  Right p -> authorized $ \s -> Right <$> ready s prefs options it now chapters p

      close live = change "POST" "/LiveStreams/Close" [("liveStreamId", live)] Nothing

      ready s prefs asked wanted now chapters p = do
        let ident = unId (itemId wanted)
            base = sessionServer s
            audio = itemKind wanted == Song
            file = base <> (if audio then "/Audio/" else "/Videos/") <> ident <> "/stream"
            static =
              file
                <> query
                  ( [("static", "true"), ("mediaSourceId", planSource p), ("playSessionId", planSession p), ("deviceId", device)]
                      <> [("liveStreamId", l) | Just l <- [planLiveStream p]]
                  )
            absolute path = stripApiKey (base <> path)
            request =
              PlayRequest
                { playUrl = maybe static absolute (planPath p)
                , playAuthHeader = tokenHeader (sessionToken s)
                -- A channel is joined live: seeking it would wait for that much broadcast.
                , playStart =
                    if itemKind wanted == Channel
                      then 0
                      else fromMaybe (if itemPosition wanted > 0 then itemPosition now else 0) (optStart asked)
                , playTitle = displayTitle now{itemName = itemName wanted} -- a plugin may have renamed it
                , playSubtitles = [sub{subtitleUrl = absolute (subtitleUrl sub)} | sub <- planSubtitles p]
                , playMethod = planMethod p
                , playChapters = chapters
                , playAudioTrack = planAudioTrack p
                , playSubtitleTrack = planSubtitleTrack p
                , playSpeed = if itemKind wanted == Channel then 1 else prefSpeed prefs
                , playAudioOnly = audio
                , playAudioDelay = prefAudioDelay prefs
                , playOriginal =
                    if planMethod p == DirectPlay || isJust (planLiveStream p) || itemKind wanted == Channel
                      then Nothing
                      else
                        -- No play session or device: the server must not take this for the
                        -- player and disturb the conversion it is running for it.
                        Just . uncurry (Original (file <> query [("static", "true"), ("mediaSourceId", planSource p)])) $
                          planOriginalAudio p
                }
            reporter state status = do
              -- ReportFailed is a Stopped with @Failed@: the server leaves the
              -- resume point alone but still kills the transcode and closes the
              -- live stream. Closing it again here would drop another viewer.
              let path = case state of
                    ReportStarted -> "/Sessions/Playing"
                    ReportProgress -> "/Sessions/Playing/Progress"
                    _ -> "/Sessions/Playing/Stopped"
              -- Best effort, and short: quitting waits for the last report.
              void . timeout 5_000_000 . post path . Just $ reportBody ident p state status
        pure (request, reporter)

  pure
    Backend
      { savedAccount = fmap (\s -> Account (sessionServer s) (sessionUserName s)) <$> readIORef current
      , login = signIn
      , logout = do
          -- Forget the token locally even when the server cannot be told.
          _ <- post "/Sessions/Logout" Nothing
          writeIORef current Nothing
          writeIORef art []
          clearSession dir
      , libraries = do
          found <- fmap (\(WLibraries ls) -> ls) <$> get "/UserViews" []
          mapM_ (\ls -> writeIORef kinds [(libraryId l, libraryKind l) | l <- ls]) found
          pure found
      , browse = browseSource
      , genres = \(ItemId i) -> fmap (\(WNames n) -> n) <$> get "/Genres" [("parentId", i), ("sortBy", "SortName")]
      , details = details
      , poster = artwork
      , setFavorite = \(ItemId i) on -> change (if on then "POST" else "DELETE") ("/UserFavoriteItems/" <> i) [] Nothing
      , setPlayed = \(ItemId i) on -> change (if on then "POST" else "DELETE") ("/UserPlayedItems/" <> i) [] Nothing
      , addToPlaylist = \(ItemId playlist) ids ->
          change "POST" ("/Playlists/" <> playlist <> "/Items") [("ids", T.intercalate "," (map unId ids))] Nothing
      , setRecording = record
      , discoverServers = discover
      , quickConnect = quick
      , capabilities = allowed
      , loadPrefs = loadPreferences dir
      , savePrefs = savePreferences dir
      , remoteSessions = sessions
      , sendRemote = remote
      , listenRemote = listen
      , resumeItems = list "/UserItems/Resume" [("mediaTypes", "Video"), limit 24]
      , nextUp = list "/Shows/NextUp" [limit 24]
      , latestItems = plainList "/Items/Latest" [limit 24, fields]
      , searchItems = \term ->
          list
            "/Items"
            [("searchTerm", term), ("recursive", "true"), ("includeItemTypes", searchable), limit 100]
      , itemsById = \ids -> list "/Items" [("ids", T.intercalate "," (map unId ids))]
      , preparePlayback = play
      }
  where
    text = id @Text
    orNone = either (const []) id
    unId (ItemId i) = i
    asItem = fmap unWItem . reparse
    asDetails = reparse
    reparse :: (FromJSON b) => Value -> Either ApiError b
    reparse v = case A.fromJSON v of
      A.Success x -> Right x
      A.Error m -> Left (BadResponse (T.pack m))
    searchable = "Movie,Series,Episode,Video,BoxSet,MusicArtist,MusicAlbum,Audio,Playlist"
    fields = ("fields", "Overview,Genres,ChannelInfo,ProviderIds,OriginalTitle")
    supported v = case map (T.takeWhile (`elem` ['0' .. '9'])) (T.splitOn "." v) of
      major : minor : _ -> (number' major, number' minor) >= (10, 9)
      _ -> False
    number' t = if T.null t then 0 else read (T.unpack t) :: Int

type ArtKey = (ItemId, Int, Int)

-- | The artwork cache after using @key@: at most 256 entries and 32 MiB.
cached :: ArtKey -> Maybe Poster -> [(ArtKey, Maybe Poster)] -> [(ArtKey, Maybe Poster)]
cached key value old = map fst (takeWhile ((<= 32 * 1024 * 1024) . snd) (zip kept (scanl1 (+) (map size kept))))
  where
    kept = take 256 ((key, value) : filter ((/= key) . fst) old)
    size = maybe 0 (BS.length . posterRgb) . snd

-- | A JPEG or PNG as RGB8, shrunk (never enlarged) to fit the box.
decodePoster :: Int -> Int -> BS.ByteString -> Maybe Poster
decodePoster boxW boxH bytes
  | BS.length bytes > 16 * 1024 * 1024 = Nothing
  | otherwise = either (const Nothing) (shrink . convertRGB8) (decodeImage bytes)
  where
    shrink source@(Image w h _)
      | w <= 0 || h <= 0 || boxW <= 0 || boxH <= 0 = Nothing
      | otherwise =
          let (nw, nh)
                | w <= boxW && h <= boxH = (w, h)
                | w * boxH >= h * boxW = (boxW, max 1 (h * boxW `div` w))
                | otherwise = (max 1 (w * boxH `div` h), boxH)
              -- The mean of the source pixels under each target pixel.
              mean x y =
                let span' i from to = [i * from `div` to .. max (i * from `div` to) ((i + 1) * from `div` to - 1)]
                    under = [pixelAt source sx sy | sx <- span' x w nw, sy <- span' y h nh]
                    channel f = fromIntegral (sum [fromIntegral (f p) :: Int | p <- under] `div` length under)
                 in PixelRGB8 (channel (\(PixelRGB8 r _ _) -> r)) (channel (\(PixelRGB8 _ g _) -> g)) (channel (\(PixelRGB8 _ _ b) -> b))
              fitted = if (nw, nh) == (w, h) then source else generateImage mean nw nh
           in Just (Poster nw nh (BS.pack (VS.toList (imageData fitted))))

limit :: Int -> (Text, Text)
limit n = ("limit", number n)

number :: Int -> Text
number = T.pack . show

-- | Endpoint and parameters for a browse source other than live TV. @kind@ is
-- the library kind when the source is a library's children.
sourceRequest :: Maybe LibraryKind -> Source -> Query -> (Text, [(Text, Text)])
sourceRequest kind source (Query sortBy descending filters genre) = case source of
  Children (ItemId p) -> case kind of
    Just MovieLibrary -> ("/Items", ("parentId", p) : everything "Movie" <> ordered "SortName")
    Just ShowLibrary -> ("/Items", ("parentId", p) : everything "Series" <> ordered "SortName")
    Just MusicLibrary -> ("/Items", ("parentId", p) : everything "MusicAlbum" <> ordered "SortName")
    _ -> ("/Items", ("parentId", p) : ordered "IsFolder,SortName")
  Artists (ItemId p) -> ("/Artists/AlbumArtists", ("parentId", p) : ordered "SortName")
  Albums (ItemId p) -> ("/Items", ("parentId", p) : everything "MusicAlbum" <> ordered "SortName")
  Songs (ItemId p) -> ("/Items", ("parentId", p) : everything "Audio" <> ordered "AlbumArtist,Album,ParentIndexNumber,IndexNumber,SortName")
  ArtistAlbums (ItemId a) -> ("/Items", ("albumArtistIds", a) : everything "MusicAlbum" <> ordered "PremiereDate,SortName")
  -- The playlist endpoint keeps the playlist's own order and takes no filters.
  PlaylistEntries (ItemId p) -> ("/Playlists/" <> p <> "/Items", [])
  Favorites ->
    ("/Items", everything "Movie,Series,Episode,Video,BoxSet,MusicArtist,MusicAlbum,Audio,Playlist" <> filtered [OnlyFavorites] <> sorted "SortName" False)
  History -> ("/Items", everything "Movie,Episode,Video,Audio" <> filtered [OnlyPlayed] <> sorted "DatePlayed" True)
  Channels -> ("/LiveTv/Channels", [])
  Guide _ -> ("/LiveTv/Programs", [])
  Recordings -> ("/LiveTv/Recordings", [])
  where
    everything types = [("recursive", "true"), ("includeItemTypes", types)]
    ordered natural = filtered [] <> sorted natural False
    filtered always =
      let names = map filterName (always <> [f | f <- filters, f `notElem` always])
       in [("filters", T.intercalate "," names) | not (null names)]
            <> [("genres", g) | Just g <- [genre]]
    sorted natural naturalDescending =
      let (by, down) = case sortBy of
            SortDefault -> (natural, naturalDescending /= descending)
            SortName -> ("SortName", descending)
            SortDateAdded -> ("DateCreated", descending)
            SortReleased -> ("PremiereDate", descending)
            SortRating -> ("CommunityRating", descending)
            SortRuntime -> ("Runtime", descending)
            SortRandom -> ("Random", descending)
       in [("sortBy", by), ("sortOrder", if down then "Descending" else "Ascending")]
    filterName = \case
      OnlyUnplayed -> "IsUnplayed"
      OnlyPlayed -> "IsPlayed"
      OnlyFavorites -> "IsFavorite"
      OnlyResumable -> "IsResumable"

-- | Window title: episodes carry their series and number, songs their artist.
displayTitle :: Item -> Text
displayTitle it = case (itemSeriesName it, itemSeason it, itemEpisode it) of
  (Just series, Just s, Just e) -> series <> " S" <> two s <> "E" <> two e <> " - " <> itemName it
  _
    | itemKind it == Song, Just artist <- itemArtist it -> artist <> " - " <> itemName it
    | otherwise -> itemName it
  where
    two n = T.justifyRight 2 '0' (T.pack (show n))
