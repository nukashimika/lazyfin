-- | Start-up and key dispatch. Blocking calls run on their own threads and come back as 'Msg'.
module UI.App (runUI) where

import Brick
import Brick.BChan (newBChan, writeBChan)
import Brick.Widgets.Edit (editorText, getEditContents, handleEditorEvent)
import Control.Concurrent (forkIO, killThread, threadDelay)
import Control.Applicative ((<|>))
import Control.Concurrent.Chan
import Control.Exception (finally)
import Control.Monad
import Control.Monad.IO.Class
import Data.Char (digitToInt, isDigit)
import Data.IORef
import Data.List (elemIndex, isInfixOf)
import Data.Maybe (fromMaybe, isJust, isNothing)
import qualified Data.Text as T
import Data.Time (getCurrentTime, getCurrentTimeZone)
import qualified Graphics.Vty as V
import Graphics.Vty.CrossPlatform (mkVty)
import System.Environment (lookupEnv)

import qualified Core.Queue as Q
import Core.Types
import qualified Terminal.Graphics as Graphics
import UI.Base
import UI.Browse
import UI.Content (panelOverflow)
import UI.Draw
import UI.Keys
import UI.Layout
import UI.Menus
import UI.Model
import UI.Overlay
import UI.Play
import UI.SignIn
import UI.State
import UI.Theme

runUI :: Maybe Graphics.Screen -> Bool -> Backend -> Plugins -> StartPlayer -> IO ()
runUI screen' inside be hooks player = do
  -- An unbounded queue in front of the BChan, so callbacks never block.
  inbox <- newChan
  events <- newBChan 64
  void . forkIO . forever $ readChan inbox >>= writeBChan events
  playbacks <- newIORef []
  let env = Env be hooks player (writeChan inbox) screen' inside playbacks
      images = Graphics.screenInfo <$> screen'
  void . forkIO . forever $ threadDelay 5_000_000 >> post env (Msg (refresh env))
  saved <- loadPrefs be
  watchOffers hooks . post env . Msg $ do
    (found, bound, over) <- liftIO ((,,) <$> listThemes hooks <*> commandKeys hooks <*> listOverlays hooks)
    modify $ \st -> (showOverlays over st){themes = found, pluginKeys = bound}
  colourless <- maybe False (not . null) <$> lookupEnv "NO_COLOR"
  colorterm <- lookupEnv "COLORTERM"
  term <- lookupEnv "TERM"
  let truecolor = colorterm `elem` [Just "truecolor", Just "24bit"]
      rich = truecolor || maybe False ("256color" `isInfixOf`) term
  here <- getCurrentTimeZone
  let app =
        App
          { appDraw = draw
          , appChooseCursor = cursor
          , appHandleEvent = handle env
          , appStartEvent =
              measure >> background env (savedAccount be) (maybe (showSignIn env "" Nothing) (signedIn env))
          , appAttrMap = \st -> case chosenTheme st of
              Just t | richColor st, not (noColor st) -> pluginThemeMap t
              _ -> themeMap (noColor st) (richColor st) (prefTheme (prefs st))
          }
      vty = maybe (mkVty V.defaultConfig) Graphics.buildVty screen'
  initial <- vty
  let interface = do
        (final, lastVty) <-
          customMainWithVty initial vty (Just events) app initialState{prefs = saved, noColor = colourless, zone = here, trueColor = truecolor, richColor = rich, watchable = inside
            , cellPx = (\i -> (Graphics.cellWidth i, Graphics.cellHeight i)) <$> mfilter Graphics.placeholders images}
        V.shutdown lastVty
        mapM_ killThread (listener final)
  -- However we leave, a signal included, players stop and the last position reaches the server.
  interface `finally` (readIORef playbacks >>= stopAll 8_000_000)

handle :: Env -> BrickEvent Name Msg -> M ()
handle env e = do
  measure
  gets termSize >>= \size -> forM_ (graphics env) $ \g -> liftIO (Graphics.setSize g size)
  before <- gets notice
  dispatch env e
  after <- gets notice
  -- News goes away by itself; problems wait for a key.
  case after of
    Just (Info _) | after /= before ->
      background env (threadDelay 4_000_000) $ \() -> modify $ \st -> if notice st == after then st{notice = Nothing} else st
    _ -> pure ()
  modify $ \st -> onTop (\v -> v{vOffset = offsetFor st v}) st
  modify settlePick
  -- A resize or a new selection can take the panel away from under the cursor.
  modify $ \st -> if focus st == FPanel && FPanel `notElem` regions st then st{focus = FMain} else st
  wantPosters env
  noteSelection env
  noteQueue env
  -- Said after every event, so the video can never outlive the view that shows it.
  forM_ (graphics env) $ \g -> do
    gets overVideo >>= liftIO . Graphics.setBeneath g
    gets videoRect >>= liftIO . Graphics.setVideo g

noteQueue :: Env -> M ()
noteQueue env = do
  now <- gets (maybe ([], 0) (\q -> (Q.items q, Q.position q)) . queue)
  let brief = (map itemId (fst now), snd now)
  seen <- gets queueSeen
  unless (brief == seen) $ do
    modify $ \st -> st{queueSeen = brief}
    liftIO (uncurry (queueChanged (plugins env)) now)

-- | Plugins hear of a selection once it has rested.
noteSelection :: Env -> M ()
noteSelection env = do
  st <- get
  forM_ (subject' st) $ \i -> unless (selSeen st == Just (itemId i)) $ do
    let n = selGen st + 1
    put st{selSeen = Just (itemId i), selGen = n}
    background env (threadDelay 500_000) $ \() -> do
      later <- get
      when (selGen later == n) $
        if (itemId <$> subject' later) == Just (itemId i)
          then liftIO (itemSelected (plugins env) (account later) i)
          else put later{selSeen = Nothing}

measure :: M ()
measure = do
  vty <- getVtyHandle
  size <- liftIO (V.displayBounds (V.outputIface vty))
  modify $ \st -> st{termSize = size}

dispatch :: Env -> BrickEvent Name Msg -> M ()
dispatch env = \case
  AppEvent (Msg action) -> action
  VtyEvent (V.EvKey (V.KChar 'c') [V.MCtrl]) -> halt
  e -> do
    st <- get
    case (screen st, e) of
      (SignIn f, _) -> signInKey env f e
      (Connecting, VtyEvent (V.EvKey (V.KChar 'q') [])) -> halt
      (Browse, _)
        | Just p <- prompt st -> promptKey p e
        | VtyEvent (V.EvKey k mods) <- e -> case (menu st, help st) of
            (Just m, _) -> menuKey m k
            (_, Just at) -> helpKey at k
            _
              | Just p <- picking st, cinema st || focus st /= FSearch, Just go <- pickKey env p k -> go
              | cinema st -> cinemaKey env k mods
              | focus st == FSearch -> searchKey env e
              | V.KChar c <- k, null mods, isDigit c, c /= '0' ->
                  mapM_ (switchDest env) (take 1 (drop (digitToInt c - 1) (sidebarDests st)))
              | otherwise -> do
                  put st{notice = Nothing}
                  maybe (pluginKey env k mods) (act env) (lookupAction k mods)
      _ -> pure ()

-- | The keys selecting text takes; every other does what it did before.
pickKey :: Env -> Pick -> V.Key -> Maybe (M ())
pickKey env p = \case
  V.KChar '\t' -> Just (modify (movePick 1))
  V.KBackTab -> Just (modify (movePick (-1)))
  V.KChar 'v' -> set p{pickFrom = maybe (Just (pickAt p)) (const Nothing) (pickFrom p)}
  V.KEsc -> Just (modify $ \st -> st{picking = Nothing})
  V.KEnter -> Just $ do
    st <- get
    forM_ (pickedWords st) $ \(from, to, text) -> do
      put st{picking = Just p{pickFrom = Nothing}}
      background env (pickedText (plugins env) (pickOf p) from to text) (\() -> pure ())
  _ -> Nothing
  where
    set new = Just (modify $ \st -> st{picking = Just new})

-- | A key Lazyfin has no use for may start a plugin's command.
pluginKey :: Env -> V.Key -> [V.Modifier] -> M ()
pluginKey env k mods = do
  bound <- gets pluginKeys
  case k of
    V.KChar c
      | null mods
      , (plugin, name) : _ <- [(p, n) | (key, p, n) <- bound, key == c] ->
          background env (runCommand (plugins env) plugin name) (\() -> pure ())
    _ -> pure ()

-- | The video is the content: arrows seek and set volume, the rest is playback.
cinemaKey :: Env -> V.Key -> [V.Modifier] -> M ()
cinemaKey env k mods = do
  modify $ \st -> st{notice = Nothing}
  case k of
    _ | k `elem` [V.KEsc, V.KBS, V.KChar 'q'] -> leaveCinema env
    V.KChar 'f' -> modify $ \st -> st{bare = not (bare st)}
    _ | Nothing <- lookupAction k mods, Nothing <- cinemaAction k mods -> pluginKey env k mods
    _ -> forM_ (cinemaAction k mods) $ \a -> do
      when (a == ShowQueue) $ modify leftCinema
      act env a
      when (a == ShowQueue) $ modify (onTop toCurrentEntry)

-- | Keys while typing a search: text goes to the field, the rest leaves it.
searchKey :: Env -> BrickEvent Name Msg -> M ()
searchKey env e = case e of
  VtyEvent (V.EvKey k _)
    | k == V.KEsc -> do
        typed <- gets (not . T.null . T.concat . getEditContents . searchEd)
        if typed
          then do
            modify $ \st -> st{searchEd = editorText SearchField (Just 1) ""}
            runSearch env
          else leave FSide
    | k == V.KBackTab -> leave FSide
    | k `elem` [V.KEnter, V.KDown, V.KChar '\t'] -> do
        runSearch env
        leave FMain
  _ -> do
    before <- gets (getEditContents . searchEd)
    ed <- gets searchEd >>= \ed -> nestEventM' ed (handleEditorEvent e)
    modify $ \st -> st{searchEd = ed, notice = Nothing}
    when (getEditContents ed /= before) (searchSoon env)
  where
    leave to = modify $ \st -> st{focus = to}

promptKey :: Prompt -> BrickEvent Name Msg -> M ()
promptKey p = \case
  VtyEvent (V.EvKey V.KEsc []) -> close
  VtyEvent (V.EvKey V.KEnter []) -> close >> prSubmit p (T.concat (getEditContents (prEditor p)))
  e -> do
    ed <- nestEventM' (prEditor p) (handleEditorEvent e)
    modify $ \st -> st{prompt = Just p{prEditor = ed}}
  where
    close = modify $ \st -> st{prompt = Nothing}

menuKey :: Menu -> V.Key -> M ()
menuKey m = \case
  -- Typing narrows the list; leaving the field keeps what was typed.
  k | Just s <- mSearch m, sTyping s -> case k of
        V.KEsc -> set (narrowMenu "" m){mSearch = (\x -> x{sQuery = "", sTyping = False}) <$> mSearch m}
        _ | k `elem` [V.KEnter, V.KDown, V.KChar '\t'] -> set m{mSearch = Just s{sTyping = False}}
        V.KUp -> at (mCursor m - 1)
        V.KBS -> set (narrowMenu (T.dropEnd 1 (sQuery s)) m)
        V.KChar c -> set (narrowMenu (T.snoc (sQuery s) c) m)
        _ -> pure ()
    | V.KChar '/' <- k, Just s <- mSearch m -> set m{mSearch = Just s{sTyping = True}}
    | V.KEsc <- k, Just s <- mSearch m, sQuery s /= "" -> set (narrowMenu "" m)
    | k `elem` [V.KChar 'j', V.KDown] -> at (mCursor m + 1)
    | k `elem` [V.KChar 'k', V.KUp] -> at (mCursor m - 1)
    | k `elem` [V.KChar 'g', V.KHome] -> at 0
    | k `elem` [V.KChar 'G', V.KEnd] -> at maxBound
    | k `elem` [V.KEnter, V.KChar 'l', V.KRight, V.KChar ' '], e : _ <- drop (mCursor m) (mEntries m) -> close >> eRun e
    | k `elem` [V.KEsc, V.KChar 'h', V.KLeft, V.KChar 'q', V.KBS] -> close
  V.KChar c | (run : _) <- [r | (key, _, r) <- mKeys m, key == c], Just (row, _) <- highlighted m -> close >> run row
  _ -> pure ()
  where
    close = modify $ \st -> st{menu = Nothing}
    set new = modify $ \st -> st{menu = Just new}
    at n = set m{mCursor = max 0 (min n (length (mEntries m) - 1))}

helpKey :: Int -> V.Key -> M ()
helpKey at = \case
  k | k `elem` [V.KChar 'j', V.KDown] -> scroll (at + 1)
    | k `elem` [V.KChar 'k', V.KUp] -> scroll (max 0 (at - 1))
  _ -> modify $ \st -> st{help = Nothing}
  where
    scroll n = modify $ \st -> st{help = Just (min 40 n)}

-- | The item keys act on: none while the sidebar has focus.
subject' :: St -> Maybe Item
subject' st
  | focus st == FSide = Nothing
  | otherwise = shownItem st

-- | Regions Tab walks through, in order.
regions :: St -> [Focus]
regions st = [FSide] <> [FSearch | dest st == DSearch, length (views st) <= 1] <> [FMain] <> [FPanel | lPanel (layout st) > 0, panelOverflow st (layout st) > 0]

sideIndex :: St -> Int
sideIndex st = maybe 0 id (elemIndex (dest st) (sidebarDests st))

cycleFocus :: Int -> M ()
cycleFocus d = modify $ \st ->
  let order = regions st
      at = fromMaybe 0 (elemIndex (focus st) order)
      to = order !! ((at + d) `mod` length order)
   in st{focus = to, panelAt = 0, sideAt = if to == FSide then sideIndex st else sideAt st}

toSidebar :: M ()
toSidebar = modify $ \st -> st{focus = FSide, sideAt = sideIndex st}

-- | Vertical movement in whichever region has focus; @n@ lines.
vertical :: Env -> Int -> M ()
vertical env n = do
  st <- get
  case focus st of
    FSide -> put st{sideAt = max 0 (min (length (sidebarDests st) - 1) (sideAt st + n))}
    FPanel -> put st{panelAt = max 0 (min (panelOverflow st (layout st)) (panelAt st + n))}
    _
      | n < 0, dest st == DSearch, length (views st) <= 1, atTop st -> put st{focus = FSearch}
      | otherwise -> navigate env (move (n * perLine st))
  where
    atTop st = maybe True (\v -> vCursor (move (-1) v) == vCursor v) (topOf st)
    perLine st = maybe 1 gCols (topOf st >>= gridFor st)

page :: Env -> Int -> M ()
page env d = do
  st <- get
  let l = layout st
      lines' = maybe (lList l) gRows (topOf st >>= gridFor st)
  vertical env (d * max 1 (lines' `div` 2))

-- | The column of the cursor in a grid, if a grid is showing.
column :: St -> Maybe Int
column st = do
  v <- topOf st
  gr <- gridFor st v
  pure (vCursor v `mod` gCols gr)

act :: Env -> Action -> M ()
act env action = do
  st <- get
  view <- topView
  let row = if focus st == FSide then Nothing else view >>= selectedRow
      place = vPlace <$> view
      item = subject' st
      device = case row of
        Just (DeviceRow s) -> Just s
        _ -> Nothing
      -- Once a device is taken, the playback keys act on it wherever you are.
      transport remote local = maybe local (sendTo env `flip` remote) (controlled st)
      remoteAt f = maybe 0 (max 0 . f . remotePosition) (target st)
      seek d = transport (RemoteSeek (remoteAt (+ d))) (command (SeekBy d))
      speed n = setSpeed env (stepSpeed n (maybe (prefSpeed (prefs st)) statusSpeed (playing st >>= pStatus)))
      volume n = maybe (changeVolume n) (volumeMenu env) (controlled st)
  case action of
    MoveDown -> vertical env 1
    MoveUp -> vertical env (-1)
    Top -> if focus st == FMain then navigate env toTop else vertical env minStep
    Bottom -> if focus st == FMain then toEnd env else vertical env maxStep
    HalfDown -> page env 1
    HalfUp -> page env (-1)
    PageDown -> page env 2
    PageUp -> page env (-2)
    Activate -> case focus st of
      FSide -> enterSide
      FPanel -> pure ()
      _ -> activate env True
    Open -> case focus st of
      FPanel -> pure ()
      FSide -> enterSide
      _
        | Just _ <- column st -> navigate env (move 1)
        | opens row -> activate env False
        -- A playable item opens its details.
        | Just (ItemRow i) <- row -> openItem env (PDetails i) i
        | otherwise -> pure ()
    Leftward -> case focus st of
      FSide -> pure ()
      FPanel -> modify $ \s -> s{focus = FMain}
      _
        | maybe False (> 0) (column st) -> navigate env (move (-1))
        | otherwise -> leave
    Back -> case focus st of
      FSide -> modify $ \s -> s{focus = FMain}
      FPanel -> modify $ \s -> s{focus = FMain}
      _
        -- Now playing is somewhere you are taken; back returns you.
        | dest st == DNow, length (views st) <= 1 -> switchDest env (cameFrom st)
        | otherwise -> leave
    FocusNext -> cycleFocus 1
    FocusPrev -> cycleFocus (-1)
    ToggleView
      | dest st == DNow, integrated env, maybe False ((/= Song) . itemKind . pItem) (playing st) -> put st{cinema = True}
      | otherwise -> do
          put st{gridOff = not (gridOff st)}
          navigate env (\v -> v{vOffset = 0})
    Home -> switchDest env DHome
    Search -> do
      switchDest env DSearch
      modify $ \s -> s{views = take 1 (reverse (views s)), focus = FSearch}
    Reload
      | place == Just PSettings -> reloadAll env
      | otherwise -> reload env
    ShowDetails -> forM_ item $ \i ->
      unless (place == Just (PDetails i)) $ openItem env (PDetails i) i
    SortMenu -> sortMenu env
    FilterMenu -> filterMenu env 0
    Help -> modify $ \s -> s{help = Just 0}
    SelectText -> modify startPick
    PlayResume -> unless (focus st == FSide) (playSelected env False)
    PlayStart -> unless (focus st == FSide) (playSelected env True)
    Favorite -> forM_ item $ \i -> do
      let value = not (itemFavorite i)
      api env (setFavorite (backend env) (itemId i) value) $ \() -> do
        patchItem (itemId i) (\x -> x{itemFavorite = value})
        info (if value then "Added to favorites" else "Removed from favorites")
    Watched -> forM_ item $ \i -> do
      let value = not (itemPlayed i)
      api env (setPlayed (backend env) (itemId i) value) $ \() -> do
        patchItem (itemId i) (\x -> x{itemPlayed = value, itemPosition = 0})
        info (if value then "Marked watched" else "Marked unwatched")
    Enqueue -> forM_ item $ \i -> withPlayables env i (enqueueItems False)
    PlayNextUp -> forM_ item $ \i -> withPlayables env i (enqueueItems True)
    AddToPlaylist -> forM_ item (playlistMenu env)
    PlayOn -> when (canControlOthers (caps st)) $ forM_ item (playOnMenu env)
    RecordOrRepeat
      | place == Just PQueue -> cycleRepeat
      | canManageRecordings (caps st), Just i <- item, itemKind i `elem` [Program, Recording] -> do
          let schedule = isNothing (itemTimerId i)
          api env (setRecording (backend env) i schedule) $ \() -> do
            info (if schedule then "Recording scheduled" else "Recording cancelled")
            reload env
      | otherwise -> pure ()
    Pause -> transport RemoteTogglePause (command TogglePause)
    SeekBack -> seek (-10)
    SeekForward -> seek 30
    SeekBackFar -> seek (-60)
    SeekForwardFar -> seek 60
    Next -> transport RemoteNext (skipBy env 1)
    Previous -> transport RemotePrevious (skipBy env (-1))
    Stop -> transport RemoteStop (stopPlayback env)
    AudioMenu -> trackMenu env AudioTrack
    SubtitleToggle -> toggleSubtitles env
    -- With nothing playing, a details page chooses for the next play.
    SubtitleMenu
      | Nothing <- playing st, Just v@View{vPlace = PDetails _} <- view -> choiceMenu env v CSubtitles
      | otherwise -> trackMenu env SubtitleTrack
    SpeedMenu -> speedMenu env
    Slower -> speed (-1)
    Faster -> speed 1
    ChapterBack -> command (ChapterStep (-1))
    ChapterForward -> command (ChapterStep 1)
    ChapterMenu -> chapterMenu
    VolumeDown -> volume (-5)
    VolumeUp -> volume 5
    Mute -> maybe (command ToggleMute) (messagePrompt env) (device <|> controlled st)
    ShowQueue -> switchDest env DNow
    Remove -> case row of
      Just (QueueRow n _ _) -> removeQueued n
      _ -> pure ()
    Shuffle -> shuffleQueue
    Devices -> when (canControlOthers (caps st)) $ switchDest env DDevices
    Settings -> switchDest env DSettings
    Theme -> savePreferences env (nextTheme (themes st))
    SignOut -> confirmSignOut (signOut env)
    QuitApp -> halt
  where
    minStep = -1000000
    maxStep = 1000000
    opens = \case
      Just (ItemRow i) -> isJust (openPlace i)
      Just (NavRow _ _) -> True
      Just (DeviceRow _) -> True
      Just (SettingRow _) -> True
      Just (PluginRow _) -> True
      _ -> False
    leave =
      gets (length . views) >>= \n ->
        if n > 1 then back env else toSidebar
    enterSide = do
      st <- get
      forM_ (take 1 (drop (sideAt st) (sidebarDests st))) (switchDest env)

signOut :: Env -> M ()
signOut env = do
  endSession
  liftIO (void (forkIO (logout (backend env))))
  showSignIn env "" Nothing

openItem :: Env -> Place -> Item -> M ()
openItem env place i = do
  gets account >>= \who -> liftIO (itemOpened (plugins env) who i)
  open env place (itemName i)

-- | Enter opens or plays; @l@ only ever opens.
activate :: Env -> Bool -> M ()
activate env enter =
  topView >>= mapM_ (\v -> forM_ (selectedRow v) $ \case
    NavRow title place -> open env place title
    DeviceRow s
      | remoteControllable s ->
          modify $ \st -> st{target = if fmap remoteId (target st) == Just (remoteId s) then Nothing else Just s}
      | otherwise -> info (remoteDevice s <> " is view only")
    SettingRow s -> changeSetting env s (signOut env)
    PluginRow p -> pluginMenu env p
    ControlRow c | enter -> case c of
      CAudio -> trackMenu env AudioTrack
      CSubtitles -> trackMenu env SubtitleTrack
      CChapters -> chapterMenu
    ItemRow i
      | enter, playable (itemKind i) -> playSelected env False
      | enter, itemKind i == Program -> watchProgramme env v i
      | Just place <- openPlace i -> openItem env place i
      | otherwise -> pure ()
    _ | not enter -> pure ()
    PlayRow from -> forM_ (subject v) $ playOne env (vOptions v) False . (\i -> i{itemPosition = from})
    TranscodedRow -> forM_ (subject v) $ playOne env (vOptions v){optForceTranscode = True} False
    ChoiceRow c -> choiceMenu env v c
    ActionRow a -> forM_ (subject v) $ \i -> do
      who <- gets account
      background env (runAction (plugins env) a who i) (\() -> pure ())
    QueueRow n _ _ -> jumpTo env n
    _ -> pure ())
  where
    subject v = case vPlace v of
      PDetails i -> Just i
      _ -> Nothing

playSelected :: Env -> Bool -> M ()
playSelected env fromStart =
  topView >>= mapM_ (\v -> case (selectedRow v, vPlace v) of
    (Just (QueueRow n _ _), _) -> jumpTo env n
    (Just (ItemRow i), _)
      -- A song brings its neighbours: an album or list plays on.
      | itemKind i == Song -> do
          let songs = filter ((== Song) . itemKind) (viewItems v)
          playItems env defaultOptions True songs (length (takeWhile ((/= itemId i) . itemId) songs))
      | playable (itemKind i) -> playOne env defaultOptions fromStart i
      | itemKind i /= Program -> withPlayables env i (\is -> playItems env defaultOptions fromStart is 0)
    (_, PDetails i) | playable (itemKind i) -> playOne env (vOptions v) fromStart i
    _ -> pure ())

-- | A programme on air now plays its channel.
watchProgramme :: Env -> View -> Item -> M ()
watchProgramme env v programme = do
  now <- liftIO getCurrentTime
  let onAir = maybe False (<= now) (itemStart programme) && maybe False (now <) (itemEnd programme)
  case vPlace v of
    PList (Guide channel)
      | onAir ->
          playOne env defaultOptions True
            programme{itemId = channel, itemKind = Channel, itemName = maybe (vTitle v) id (itemChannelName programme), itemPosition = 0}
    _ -> info (if onAir then "Open the channel to watch" else "Not on air")
