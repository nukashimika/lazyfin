-- | Views: opening, loading, paging and changing what is listed.
module UI.Browse where

import Brick
import Brick.Widgets.Edit (getEditContents)
import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (concurrently)
import Control.Monad
import Control.Monad.IO.Class
import Data.Foldable (toList)
import Data.List (find, nub)
import qualified Data.Map.Strict as Map
import Data.Maybe (fromMaybe, isJust)
import qualified Data.Sequence as Seq
import Data.Text (Text)
import qualified Data.Text as T

import qualified Core.Queue as Q
import Core.Types
import qualified Terminal.Graphics as Graphics
import UI.Base
import UI.Layout
import UI.Model
import UI.State

onTop :: (View -> View) -> St -> St
onTop f st = case views st of
  v : rest -> st{views = f v : rest}
  [] -> st

topView :: M (Maybe View)
topView = gets topOf

-- | Apply to every view, showing or not.
everyView :: (View -> View) -> St -> St
everyView f st = st{views = map f (views st), stash = [(d, map f vs) | (d, vs) <- stash st]}

allViews :: St -> [View]
allViews st = views st <> concatMap snd (stash st)

updateView :: Int -> (View -> View) -> M ()
updateView i f = modify $ everyView (\v -> if vId v == i then f v else v)

open :: Env -> Place -> Text -> M ()
open env place title = do
  i <- freshId
  library <- gets $ \st -> vLibrary =<< topOf st
  let own = case place of
        PList (Children p) | Nothing <- library -> Just p
        PList (Artists p) -> Just p
        PList (Albums p) -> Just p
        PList (Songs p) -> Just p
        PMusic p -> Just p
        _ -> library
      v = newView i place title own
  modify $ \st -> st{views = v : views st}
  request env v

-- | Show a sidebar destination, where it was left.
switchDest :: Env -> Dest -> M ()
switchDest env d = do
  -- Choosing the destination already showing returns to its top.
  modify $ \s -> if d == dest s && length (views s) > 1 then s{views = take 1 (reverse (views s))} else s
  st <- get
  let here = length (takeWhile (/= d) (sidebarDests st))
  if d == dest st && not (null (views st))
    then topView >>= mapM_ (\v -> when (vStale v) (reload env))
    else do
    let kept = (dest st, views st) : filter ((/= dest st) . fst) (stash st)
    put st{dest = d, stash = filter ((/= d) . fst) kept, views = fromMaybe [] (lookup d kept), cameFrom = dest st}
    topView >>= \case
      Nothing -> open env (destPlace d) (destName d)
      Just v
        | vPlace v == PQueue -> syncQueue
        | vPlace v == PSettings -> request env v
        | vStale v || vPlace v `elem` [PHome, PDevices] || vLoad v /= Ready -> reload env
        | otherwise -> pure ()
  modify $ \s -> s{sideAt = here, focus = if d == DSearch && length (views s) <= 1 then FSearch else FMain}

reload :: Env -> M ()
reload env =
  topView >>= mapM_ (\v -> do
    i <- freshId -- replies to the previous request no longer apply
    let v' = v{vId = i, vLoad = Loading, vFetching = True}
    modify $ onTop (const v')
    request env v')

request :: Env -> View -> M ()
request env v = case vPlace v of
  PHome -> fetch (home (backend env)) (\rows -> setRows rows (length rows))
  -- A reload fetches as many pages as were showing, so the cursor keeps its place.
  PList source ->
    fetch (browseUpTo (backend env) source (vQuery v) (Seq.length (vRows v))) $ \p ->
      setRows (map ItemRow (pageItems p)) (pageTotal p)
  PSearch "" -> now []
  PSearch q -> fetch (searchItems (backend env) q) (\is -> let rows = searchRows is in setRows rows (length rows))
  PResume -> items (resumeItems (backend env))
  PNextUp -> items (nextUp (backend env))
  PLatest -> items (latestItems (backend env))
  PDetails item -> do
    c <- gets caps
    actions <- liftIO (itemActions (plugins env))
    fetch (details (backend env) (itemId item)) $ \d view ->
      let rows = detailRows c actions item d
       in setRows rows (length rows) view{vDetails = Just d}
  PDevices -> fetch (remoteSessions (backend env)) $ \ss -> setRows (map DeviceRow ss) (length ss)
  PSettings -> do
    found <- liftIO (listPlugins (plugins env))
    gets (\st -> settingRows (caps st) (account st) found) >>= now
  PQueue -> syncQueue
  -- Recordings, then the channels themselves.
  PLive ->
    fetch (browseUpTo (backend env) Channels defaultQuery maxBound) $ \p ->
      let rows = NavRow "Recordings" (PList Recordings) : Gap : map ItemRow (pageItems p)
       in setRows rows (length rows)
  place -> now (concat (staticRows place))
  where
    now rows = updateView (vId v) (setRows rows (length rows))
    items io = fetch io (\is -> setRows (map ItemRow is) (length is))
    fetch :: IO (Either ApiError a) -> (a -> View -> View) -> M ()
    fetch io f = background env (safely io) (deliver env (vId v) . fmap f)

-- | Apply a reply to the view that asked for it, if it is still around.
deliver :: Env -> Int -> Either ApiError (View -> View) -> M ()
deliver env i reply = do
  mine <- gets (filter ((== i) . vId) . allViews)
  case (mine, reply) of
    ([], _) -> pure ()
    (_, Left Unauthorized) -> expire env
    (v : _, Left e)
      | Seq.null (vRows v) -> updateView i (\x -> x{vLoad = LoadFailed e, vFetching = False})
      | otherwise -> do
          updateView i (\x -> x{vLoad = Ready, vFetching = False, vTotal = Seq.length (vRows x)})
          problem (describeError e)
    (_, Right f) -> do
      updateView i f
      modify $ \st -> st{target = target st >>= \t -> Just (fromMaybe t (find ((== remoteId t) . remoteId) (sessionsIn st)))}
      navigate env id
  where
    sessionsIn st = [s | v <- allViews st, DeviceRow s <- toList (vRows v)]

-- | The first pages of a listing, covering at least @n@ items.
browseUpTo :: Backend -> Source -> Query -> Int -> IO (Either ApiError (Page Item))
browseUpTo be source query n = go 0
  where
    go start =
      browse be source query start >>= \case
        Left e -> pure (Left e)
        Right p -> do
          let got = start + length (pageItems p)
          if null (pageItems p) || got >= min n (pageTotal p)
            then pure (Right p{pageStart = 0})
            else fmap (\rest -> rest{pageItems = pageItems p <> pageItems rest}) <$> go got

home :: Backend -> IO (Either ApiError [Row])
home be = do
  (resume, (upNext, latest)) <- concurrently (resumeItems be) (concurrently (nextUp be) (latestItems be))
  pure (homeRows <$> resume <*> upNext <*> latest)

-- | A fresh start on Home, forgetting what every destination showed.
goHome :: Env -> M ()
goHome env = do
  modify $ \st -> st{screen = Browse, views = [], stash = [], dest = DHome, sideAt = 0, focus = FMain, prompt = Nothing, menu = Nothing}
  open env PHome "Home"

back :: Env -> M ()
back env =
  gets views >>= \case
    _ : parent : rest -> do
      modify $ \st -> st{views = parent : rest}
      when (vStale parent) (reload env)
      when (vPlace parent == PQueue) syncQueue
    _ -> modify $ \st -> st{focus = FSide}

-- | Move the cursor, keep it on screen and fetch the next page when nearing the end.
navigate :: Env -> (View -> View) -> M ()
navigate env f = do
  modify (onTop f)
  modify $ \st -> (onTop (\v -> v{vOffset = offsetFor st v}) st){panelAt = 0}
  topView >>= \case
    Just v@View{vPlace = PList source} | wantsMore v -> do
      modify $ onTop (const v{vFetching = True})
      let start = Seq.length (vRows v)
      background env (safely (browse (backend env) source (vQuery v) start)) $
        deliver env (vId v) . fmap (\p view ->
          if pageStart p == Seq.length (vRows view)
            then appendRows (map ItemRow (pageItems p)) (pageTotal p) view
            else view{vFetching = False})
    _ -> pure ()

-- | To the last item, loading the pages in between first.
toEnd :: Env -> M ()
toEnd env =
  topView >>= mapM_ (\v -> case vPlace v of
    PList source
      | Seq.length (vRows v) < vTotal v -> do
          i <- freshId
          modify $ onTop (const v{vId = i, vFetching = True})
          background env (safely (browseUpTo (backend env) source (vQuery v) (vTotal v))) $
            deliver env i . fmap (\p view -> toBottom (setRows (map ItemRow (pageItems p)) (pageTotal p) view))
    _ -> navigate env toBottom)

setQuery :: Env -> (Query -> Query) -> M ()
setQuery env f = do
  -- A new order starts from the top.
  modify $ onTop (\v -> v{vQuery = f (vQuery v), vRows = Seq.empty, vCursor = 0, vOffset = 0})
  reload env

-- | Replace what was found with the results for the typed text.
runSearch :: Env -> M ()
runSearch env = do
  term <- gets (T.strip . T.concat . getEditContents . searchEd)
  gets views >>= \case
    [v] | vPlace v == PSearch term -> pure ()
    _ -> do
      modify $ \st -> st{views = []}
      open env (PSearch term) "Search"

-- | Search as the user types, once they pause.
searchSoon :: Env -> M ()
searchSoon env = do
  modify $ \st -> st{searchGen = searchGen st + 1}
  n <- gets searchGen
  background env (threadDelay 250_000) $ \() -> do
    st <- get
    when (searchGen st == n && dest st == DSearch && length (views st) <= 1) (runSearch env)

-- | Ask for posters a few at a time: those on screen first, then ahead of it.
wantPosters :: Env -> M ()
wantPosters env = do
  st <- get
  case screen st of
    Browse -> do
      let slots = posterSlots st
          busy = length [() | Fetching <- Map.elems (posters st)]
          missing ks = nub [k | k <- ks, Map.notMember k (posters st)]
          ahead = posterAhead st
          -- Loading ahead leaves room, so what scrolls into view does not queue behind it.
          new
            | null (missing slots) = take (3 - busy) (missing ahead)
            | otherwise = take (6 - busy) (missing slots)
          keep
            | Map.size (posters st) > 400 = Map.filterWithKey (\k a -> k `elem` slots || k `elem` ahead || fetching a) (posters st)
            | otherwise = posters st
          gone = Map.difference (artIds st) keep
          fetching = \case
            Fetching -> True
            Fetched _ -> False
      unless (null new) $ do
        forM_ (graphics env) $ \g -> liftIO (Graphics.dropImages g (Map.elems gone))
        put st{posters = foldr (\k -> Map.insert k Fetching) keep new, artIds = Map.difference (artIds st) gone}
        forM_ new $ \k@(item, w, h) -> do
          -- A real image is asked for at the cells' own resolution; half blocks at two dots a cell.
          let (pw, ph) = maybe (w, h) (\(cw, ch) -> (w * cw, h `div` 2 * ch)) (cellPx st)
          background env (safely (Right <$> poster (backend env) item pw ph)) $ \r -> do
            let art = either (const Nothing) id r
            modify $ \s -> s{posters = Map.insert k (Fetched art) (posters s)}
            case (graphics env, cellPx st, art) of
              (Just g, Just _, Just (Poster iw ih rgb)) -> do
                ident <- freshId
                -- 1 and 2 belong to the video.
                liftIO (Graphics.sendImage g (ident + 100) (w, h `div` 2) (iw, ih) rgb)
                modify $ \s -> s{artIds = Map.insert k (ident + 100) (artIds s), posters = Map.insert k (Fetched Nothing) (posters s)}
              _ -> pure ()
    _ -> pure ()

-- | Rebuild the Now Playing rows after the queue or the player changed.
syncQueue :: M ()
syncQueue = do
  st <- get
  let rows = nowRows (isJust (playing st)) (maybe [] Q.items (queue st)) (maybe 0 Q.position (queue st))
  put $ everyView (\v -> if vPlace v == PQueue then setRows rows (length rows) v else v) st

-- | Apply a change to an item wherever it is shown or queued.
patchItem :: ItemId -> (Item -> Item) -> M ()
patchItem ident f = do
  let g i = if itemId i == ident then f i else i
  modify $ \st ->
    (everyView (\v -> (mapItems g v){vStale = vStale v || vPlace v `elem` [PHome, PResume, PNextUp]}) st)
      { queue = queue st >>= \q -> fmap (Q.setRepeat (Q.repeatMode q)) (Q.fromList (map g (Q.items q)) (Q.position q))
      , playing = fmap (\p -> p{pItem = g (pItem p)}) (playing st)
      }

-- | Plugins stop and start off the interface's thread.
reloadAll :: Env -> M ()
reloadAll env = background env (reloadPlugins (plugins env)) (\() -> refresh env)

-- | Re-read the current view without flashing it, for things that change on their own.
refresh :: Env -> M ()
refresh env =
  topView >>= mapM_ (\v ->
    when (vPlace v `elem` [PDevices, PSettings] && vLoad v == Ready) (request env v))

viewRows :: View -> [Row]
viewRows = toList . vRows
