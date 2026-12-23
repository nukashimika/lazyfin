-- | The choice menus and text prompts.
module UI.Menus where

import Brick
import Brick.Widgets.Edit (editorText)
import Control.Applicative ((<|>))
import Control.Monad
import Control.Monad.IO.Class (liftIO)
import Data.List (elemIndex, find, findIndex)
import Data.Maybe (fromMaybe, isNothing, listToMaybe)
import Data.Text (Text)
import qualified Data.Text as T

import Core.Types
import UI.Base
import UI.Browse
import UI.Model
import UI.Play
import UI.State
import UI.Theme

openMenu :: Text -> [Entry] -> M ()
openMenu title entries = openMenuAt (fromMaybe 0 (findIndex ((== Just True) . eChecked) entries)) title entries

openMenuAt :: Int -> Text -> [Entry] -> M ()
openMenuAt at title entries
  | null entries = info ("No " <> T.toLower title <> " available")
  | otherwise = modify $ \st -> st{menu = Just (Menu title entries (max 0 (min at (length entries - 1))) [] Nothing)}

entry :: Text -> M () -> Entry
entry label = Entry label "" Nothing

check :: Bool -> Text -> M () -> Entry
check chosen label = Entry label "" (Just chosen)

detail :: Text -> Text -> M () -> Entry
detail label value = Entry label value Nothing

ask :: Text -> (Text -> M ()) -> M ()
ask = prompted False

prompted :: Bool -> Text -> (Text -> M ()) -> M ()
prompted masked label submit = modify $ \st -> st{prompt = Just (Prompt label (editorText PromptField (Just 1) "") submit masked)}

-- | On or off; with secrets to set, a menu that has both.
pluginMenu :: Env -> PluginInfo -> M ()
pluginMenu env shown = do
  p <- liftIO (fromMaybe shown . find ((== pluginName shown) . pluginName) <$> listPlugins (plugins env))
  pluginChoices env p

pluginChoices :: Env -> PluginInfo -> M ()
pluginChoices env p
  | null (pluginSecrets p) && null (pluginCommands p) && null (pluginSites p) = toggle
  | otherwise =
      openMenuAt 0 (clean plugin) $
        check enabled "Enabled" toggle
          : [entry (clean c) (background env (runCommand (plugins env) plugin c) (\() -> pure ())) | c <- pluginCommands p]
          <> [detail (clean key) (if set then "Set" else "") (prompted True (clean key) (\typed -> mapM_ (store key) (nonBlank typed))) | (key, set) <- pluginSecrets p]
          <> [entry ("Clear " <> clean key) (store key "") | (key, True) <- pluginSecrets p]
          <> [check ok ("Send data to " <> clean site) approve | (site, ok) <- pluginSites p]
  where
    plugin = pluginName p
    enabled = pluginState p /= PluginOff
    toggle = background env (enablePlugin (plugins env) plugin (not enabled)) (\() -> refresh env)
    -- The list is approved whole; once it all is, the same rows take it back.
    approve =
      background env (approveSites (plugins env) plugin [site | not (all snd (pluginSites p)), (site, _) <- pluginSites p]) $
        either problem (\() -> refresh env)
    store key value =
      background env (setSecret (plugins env) plugin key (Secret (T.strip value))) $
        either problem (\() -> refresh env)

sortMenu :: Env -> M ()
sortMenu env =
  topView >>= mapM_ (\v -> when (sortable (vPlace v)) $ do
    a <- gets (prefAsciiOnly . prefs)
    let q = vQuery v
        arrow s
          | s /= querySort q = ""
          | queryDescending q = gDescending (glyphs a)
          | otherwise = gAscending (glyphs a)
    openMenu "Sort" [Entry (sortName s) (arrow s) (Just (s == querySort q)) (setQuery env (chooseSort s)) | s <- [minBound ..]])

filterMenu :: Env -> Int -> M ()
filterMenu env at =
  topView >>= mapM_ (\v -> when (sortable (vPlace v)) $ do
    let q = vQuery v
        toggles =
          [ check (f `elem` queryFilters q) (filterName f) (setQuery env (toggleFilter f) >> filterMenu env n)
          | (n, f) <- zip [0 ..] [minBound ..]
          ]
        genre = [detail "Genre" (maybe "Any" clean (queryGenre q)) (genreMenu env lib) | Just lib <- [vLibrary v]]
    openMenuAt at "Filter" (toggles <> genre))

genreMenu :: Env -> ItemId -> M ()
genreMenu env lib = api env (genres (backend env) lib) $ \names -> do
  chosen <- gets (\st -> queryGenre . vQuery =<< headMay (views st))
  let pick g = setQuery env (\q -> q{queryGenre = g})
  openMenu "Genres" $
    check (chosen == Nothing) "Any" (pick Nothing) : [check (chosen == Just g) (clean g) (pick (Just g)) | g <- names]
  where
    headMay = \case
      x : _ -> Just x
      [] -> Nothing

-- | On a server stream, switching restarts it ('serverTracks').
trackMenu :: Env -> TrackKind -> M ()
trackMenu env kind =
  gets playing >>= \case
    Just p
      | serverTracks p ->
          api env (details (backend env) (itemId (pItem p))) $ \d -> do
            let opts = pOptions p
                streams = [s | s <- detailStreams d, streamKind s == kind]
                chosen = case kind of
                  AudioTrack -> optAudioStream opts
                  SubtitleTrack -> optSubtitleStream opts
                current s = maybe (kind == AudioTrack && streamDefault s) (== streamIndex s) chosen
                pick n = restartWith env $ case kind of
                  AudioTrack -> opts{optAudioStream = Just n}
                  SubtitleTrack -> opts{optSubtitleStream = Just n}
                off = [check (chosen == Just (-1)) "Off" (pick (-1)) | kind == SubtitleTrack, not (null streams)]
            openMenu title (off <> [check (current s) (clean (streamLabel s)) (pick (streamIndex s)) | s <- streams])
      | Just status <- pStatus p -> do
          let tracks = [t | t <- statusTracks status, trackKind t == kind]
              off = [check (not (any trackSelected tracks)) "Off" (command (SelectTrack kind Nothing)) | kind == SubtitleTrack, not (null tracks)]
          openMenu title (off <> [check (trackSelected t) (clean (trackName t)) (command (SelectTrack kind (Just (trackId t)))) | t <- tracks])
    _ -> info "Nothing is playing"
  where
    title = if kind == AudioTrack then "Audio" else "Subtitles"

-- | Subtitles on or off without a list: for what is playing, else for the next
-- play from a details page.
toggleSubtitles :: Env -> M ()
toggleSubtitles env = do
  st <- get
  view <- topView
  let language = prefSubtitleLanguage (prefs st)
      best d = effectiveSubtitle (prefs st){prefSubtitles = True} d defaultOptions
      streams d = [s | s <- detailStreams d, streamKind s == SubtitleTrack]
      firstChoice d = streamIndex <$> (best d <|> listToMaybe (streams d))
      none = info "No subtitles"
  case playing st of
    Just p -> do
      let item = itemId (pItem p)
          lastUsed = [n | Just (i, n) <- [lastSubtitle st], i == item]
          remember n = modify $ \s -> s{lastSubtitle = Just (item, n)}
      if serverTracks p
        then api env (details (backend env) item) $ \d -> do
          let opts = pOptions p
              set n = restartWith env opts{optSubtitleStream = Just n}
          case streamIndex <$> effectiveSubtitle (prefs st) d opts of
            Just n -> remember n >> set (-1)
            Nothing -> maybe none set (listToMaybe lastUsed <|> firstChoice d)
        else forM_ (pStatus p) $ \status -> do
          let subs = [t | t <- statusTracks status, trackKind t == SubtitleTrack]
          case subtitlePick language (listToMaybe lastUsed) subs of
            Just n -> command (SelectTrack SubtitleTrack (Just n))
            Nothing
              | t : _ <- filter trackSelected subs -> do
                  remember (trackId t)
                  command (SelectTrack SubtitleTrack Nothing)
              | otherwise -> none
    Nothing -> case view of
      Just v@View{vPlace = PDetails _, vDetails = Just d} -> do
        let set n = updateView (vId v) (\x -> x{vOptions = (vOptions x){optSubtitleStream = Just n}})
        case effectiveSubtitle (prefs st) d (vOptions v) of
          Just _ -> set (-1)
          Nothing -> maybe none set (firstChoice d)
      _ -> info "Nothing is playing"

speedMenu :: Env -> M ()
speedMenu env = do
  now <- gets (\st -> maybe (prefSpeed (prefs st)) statusSpeed (playing st >>= pStatus))
  openMenu "Speed" [check (x == now) (speedText x) (setSpeed env x) | x <- speeds]

chapterMenu :: M ()
chapterMenu = do
  chapters <- gets (maybe [] pChapters . playing)
  here <- gets (\st -> playing st >>= pStatus >>= statusChapter)
  openMenu "Chapters" [Entry (clean (chapterName c)) (clock (chapterStart c)) (Just (here == Just n)) (command (SeekTo (chapterStart c))) | (n, c) <- zip [0 ..] chapters]

-- | Change the setting on a line of the settings page.
changeSetting :: Env -> Setting -> M () -> M ()
changeSetting env setting signOut = do
  p <- gets prefs
  let save = savePreferences env
  case setting of
    SAutoplay -> save (\x -> x{prefAutoplayNext = not (prefAutoplayNext x)})
    SSubtitles -> save (\x -> x{prefSubtitles = not (prefSubtitles x)})
    SAudioLanguage -> languageMenu env (prefAudioLanguage p) (\l x -> x{prefAudioLanguage = l})
    SSubtitleLanguage -> languageMenu env (prefSubtitleLanguage p) (\l x -> x{prefSubtitleLanguage = l})
    SSpeed -> speedMenu env
    SAudioDelay ->
      openMenu "Audio delay" [check (d == prefAudioDelay p) (delayText d) (save (\x -> x{prefAudioDelay = d})) | d <- audioDelays]
    SBitrate -> bitrateMenu env
    STheme -> do
      offered <- gets themes
      chosen <- gets (fmap themeName . chosenTheme)
      openMenu "Theme" $
        [ check (isNothing chosen && n == prefTheme p `mod` length themeNames) name (save (\x -> x{prefTheme = n, prefPluginTheme = Nothing}))
        | (n, name) <- zip [0 ..] themeNames
        ]
          <> [ check (chosen == Just name) (clean name) (save (\x -> x{prefTheme = 0, prefPluginTheme = Just name}))
             | name <- map themeName offered
             ]
    SAscii -> save (\x -> x{prefAsciiOnly = not (prefAsciiOnly x)})
    SReloadPlugins -> reloadAll env
    SSignOut -> confirmSignOut signOut

-- | A label that is only a language code reads as the language.
trackName :: Track -> Text
trackName t = if Just (trackLabel t) == trackLanguage t then languageName (trackLanguage t) else trackLabel t

-- | Choose what the next play from a details page will use.
choiceMenu :: Env -> View -> Control -> M ()
choiceMenu env v c = case (vPlace v, vDetails v) of
  (PDetails item, Just d) -> gets prefs >>= \prefs' -> case c of
    CAudio ->
      openMenu "Audio"
        [check (fmap streamIndex (chosenAudio prefs' d opts) == Just (streamIndex s)) (clean (streamLabel s)) (set (\o -> o{optAudioStream = Just (streamIndex s)})) | s <- streams AudioTrack]
    CSubtitles ->
      openMenu "Subtitles" $
        check (isNothing (effectiveSubtitle prefs' d opts)) "Off" (set (\o -> o{optSubtitleStream = Just (-1)}))
          : [check (fmap streamIndex (effectiveSubtitle prefs' d opts) == Just (streamIndex s)) (clean (streamLabel s)) (set (\o -> o{optSubtitleStream = Just (streamIndex s)})) | s <- streams SubtitleTrack]
    CChapters ->
      openMenu "Chapters" [detail (clean (chapterName ch)) (clock (chapterStart ch)) (playOne env opts{optStart = Just (chapterStart ch)} False item) | ch <- detailChapters d]
    where
      streams k = [s | s <- detailStreams d, streamKind s == k]
  _ -> pure ()
  where
    opts = vOptions v
    set f = updateView (vId v) (\x -> x{vOptions = f (vOptions x)})

-- | Round the built-in themes, then the plugins'.
nextTheme :: [PluginTheme] -> Prefs -> Prefs
nextTheme offered p
  | next < builtin = p{prefTheme = next, prefPluginTheme = Nothing}
  | otherwise = p{prefTheme = 0, prefPluginTheme = Just (names !! (next - builtin))}
  where
    builtin = length themeNames
    names = map themeName offered
    here = maybe (prefTheme p `mod` builtin) (+ builtin) (prefPluginTheme p >>= (`elemIndex` names))
    next = (here + 1) `mod` (builtin + length names)

languageMenu :: Env -> Maybe Text -> (Maybe Text -> Prefs -> Prefs) -> M ()
languageMenu env chosen set =
  openMenu "Language" [check (code == chosen) name (savePreferences env (set code)) | (code, name) <- languages]

bitrateMenu :: Env -> M ()
bitrateMenu env = do
  chosen <- gets (prefMaxBitrate . prefs)
  openMenu "Max bitrate" [check (b == chosen) (bitrateName b) (savePreferences env (\p -> p{prefMaxBitrate = b})) | b <- bitrates]

playlistMenu :: Env -> Item -> M ()
playlistMenu env item = withPlayables env item $ \parts ->
  api env (playlists (backend env)) $ \lists ->
    openMenu "Playlists"
      [ entry (clean (itemName l)) $
          api env (addToPlaylist (backend env) (itemId l) (map itemId parts)) $ \() -> info ("Added to " <> clean (itemName l))
      | l <- lists
      ]

playlists :: Backend -> IO (Either ApiError [Item])
playlists be =
  libraries be >>= \case
    Left e -> pure (Left e)
    Right libs -> case [libraryId l | l <- libs, libraryKind l == PlaylistLibrary] of
      lib : _ -> fmap (filter ((== Playlist) . itemKind) . pageItems) <$> browseUpTo be (Children lib) defaultQuery maxBound
      [] -> pure (Right [])

playOnMenu :: Env -> Item -> M ()
playOnMenu env item = api env (remoteSessions (backend env)) $ \sessions ->
  openMenu "Devices"
    [ detail (clean (remoteDevice s)) (clean (remoteClient s)) $
        withPlayables env item (sendTo env s . RemotePlay . map itemId)
    | s <- sessions
    , remoteControllable s
    ]

-- | Sign out, after asking.
confirmSignOut :: M () -> M ()
confirmSignOut signOut = openMenu "Sign out?" [entry "Cancel" (pure ()), entry "Sign out" signOut]

volumeMenu :: Env -> RemoteSession -> M ()
volumeMenu env s = openMenu "Volume" [entry (tshow v <> "%") (sendTo env s (RemoteVolume v)) | v <- [0, 20 .. 100 :: Int]]

messagePrompt :: Env -> RemoteSession -> M ()
messagePrompt env s = ask ("Message to " <> clean (remoteDevice s)) (mapM_ (sendTo env s . RemoteMessage) . nonBlank)
