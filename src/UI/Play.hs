-- | The queue, the local player and control of or by other sessions.
module UI.Play where

import Brick
import Control.Concurrent (forkIO)
import Control.Concurrent.Async (Async, async, mapConcurrently_, waitCatch)
import Control.Monad
import Control.Monad.IO.Class
import Data.IORef
import Data.List (findIndex)
import Data.Maybe (isJust, isNothing, listToMaybe)
import Data.Text (Text)
import qualified Data.Text as T
import System.Random (newStdGen)
import System.Timeout (timeout)

import qualified Core.Queue as Q
import Core.Session (playItem)
import Brick.Widgets.Edit (editorText)
import Core.Types
import UI.Base
import UI.Browse
import UI.Model
import UI.State

-- | Replace the queue and play from the given index.
playItems :: Env -> PlayOptions -> Bool -> [Item] -> Int -> M ()
playItems env opts fromStart items i = do
  repeating <- gets (maybe Q.RepeatOff Q.repeatMode . queue)
  case Q.fromList items i of
    Nothing -> info "Nothing to play"
    Just q -> do
      modify $ \st -> st{queue = Just (Q.setRepeat repeating q)}
      startCurrent env opts fromStart
      -- Video takes you to the controls; music plays on while you browse.
      when (itemKind (Q.current q) /= Song) $ do
        switchDest env DNow
        modify $ \st -> st{cinema = integrated env}

startCurrent :: Env -> PlayOptions -> Bool -> M ()
startCurrent env opts fromStart =
  gets (fmap Q.current . queue) >>= mapM_ (\item -> do
    command Quit
    modify (startingOn (itemKind item))
    i <- freshId
    let wanted = if fromStart then item{itemPosition = 0} else item
        -- The request says how the item is delivered; note it on the way to the player.
        noting delivery emit = do
          post env . Msg . withPlaying i $ \p ->
            Just p{pMethod = Just (playMethod delivery), pChapters = playChapters delivery}
          startPlayer env delivery emit
    -- The last one is enough: it waited for those before it.
    previous <- liftIO (take 1 <$> readIORef (starts env))
    starting <- liftIO . async $ do
      r <- inTurn previous (safely (playItem (backend env) noting wanted opts (post env . Msg . played env i)))
      post env (Msg (started env i r))
      pure r
    liftIO (modifyIORef (starts env) (starting :))
    -- A requested start position is for this play only, not for what follows.
    modify $ \st -> st{playing = Just (Playing i item Nothing Nothing Nothing [] opts{optStart = Nothing} False), notice = Nothing}
    syncQueue)

-- | Start the current entry again, from where it is, with other options.
restartWith :: Env -> PlayOptions -> M ()
restartWith env opts =
  gets playing >>= mapM_ (\p -> do
    let position = maybe (itemPosition (pItem p)) statusPosition (pStatus p)
    patchItem (itemId (pItem p)) (\i -> i{itemPosition = position})
    startCurrent env opts{optStart = Just position} False)

withPlaying :: Int -> (Playing -> Maybe Playing) -> M ()
withPlaying i f = modify $ \st -> case playing st of
  Just p | pId p == i -> st{playing = f p}
  _ -> st

isCurrent :: Int -> M Bool
isCurrent i = gets ((== Just i) . fmap pId . playing)

started :: Env -> Int -> Either ApiError Player -> M ()
started env i result = do
  current <- isCurrent i
  case result of
    Right p
      | current -> withPlaying i (\now -> Just now{pPlayer = Just p})
      | otherwise -> liftIO (playerCommand p Quit) -- replaced while it was still starting
    Left e -> when current $ do
      was <- gets (fmap pItem . playing)
      modify $ \st -> st{playing = Nothing}
      syncQueue
      mapM_ (goBack env . itemKind) was
      failed env e

played :: Env -> Int -> PlayerEvent -> M ()
played env i = \case
  Status s -> withPlaying i (\now -> Just now{pStatus = Just s})
  AudioMissing b -> withPlaying i (\now -> Just now{pNoAudio = b})
  SubtitleShown _ -> pure ()
  Ended reason -> do
    current <- isCurrent i
    when current $ do
      was <- gets (fmap pItem . playing)
      modify $ \st -> (everyView (\v -> v{vStale = True}) st){playing = Nothing}
      syncQueue
      case reason of
        Failed why -> do
          problem ("Playback failed: " <> why)
          mapM_ (goBack env . itemKind) was
        Finished -> advance env was
        Stopped -> pure ()
      gets (isJust . playing) >>= \going -> unless going (leaveCinema env)
      topView >>= mapM_ (\v -> unless (vPlace v `elem` [PQueue, PDevices, PSettings]) (reload env))

-- | Back to where the video was chosen from.
leaveCinema :: Env -> M ()
leaveCinema env = do
  st <- get
  when (cinema st) $ do
    put (leftCinema st)
    when (dest st == DNow) $ switchDest env (cameFrom st)

-- | A player still starting cannot be told anything, so it is given up on.
stopPlayback :: Env -> M ()
stopPlayback env = do
  st <- get
  let st' = abandonStart st
  if isJust (playing st) && isNothing (playing st')
    then put st' >> syncQueue >> leaveCinema env
    else command Quit

-- | After a failure, the page the item was chosen from, ready to try something else.
goBack :: Env -> ItemKind -> M ()
goBack env kind = do
  st <- get
  forM_ (afterFailure kind st) $ \from -> do
    put (leftCinema st)
    switchDest env from
    modify $ \s -> s{focus = FMain} -- on the results, not in the search field

-- | Music always continues; video only when autoplay is on.
advance :: Env -> Maybe Item -> M ()
advance env was = do
  st <- get
  let music = fmap itemKind was == Just Song
  when (music || prefAutoplayNext (prefs st)) $
    forM_ (queue st >>= Q.finished) $ \q -> do
      put st{queue = Just q, playing = Nothing, notice = Nothing}
      startCurrent env defaultOptions (music || Q.repeatMode q == Q.RepeatOne)

skipBy :: Env -> Int -> M ()
skipBy env n =
  gets queue >>= \case
    Nothing -> pure ()
    Just q -> case Q.skip n q of
      Nothing -> info (if n > 0 then "End of queue" else "Start of queue")
      Just q' -> do
        modify $ \st -> st{queue = Just q'}
        startCurrent env defaultOptions (itemKind (Q.current q') == Song)

jumpTo :: Env -> Int -> M ()
jumpTo env n = do
  modify $ \st -> st{queue = Q.jump n <$> queue st}
  startCurrent env defaultOptions False

-- | Play one item. An episode brings the rest of its series along as the queue.
playOne :: Env -> PlayOptions -> Bool -> Item -> M ()
playOne env opts fromStart item = do
  playItems env opts fromStart [item] 0
  forM_ (itemSeriesId item) $ \series ->
    when (itemKind item == Episode) $
      api env (collect (backend env) 2 (PList (Children series))) $ \episodes -> do
        alone <- gets (maybe False (\q -> map itemId (Q.items q) == [itemId item]) . queue)
        forM_ (findIndex ((== itemId item) . itemId) episodes) $ \at ->
          when alone $ do
            modify $ \st -> st{queue = queue st >>= \q -> Q.setRepeat (Q.repeatMode q) <$> Q.fromList episodes at}
            syncQueue

-- | Everything playable under a place, descending at most @depth@ levels.
collect :: Backend -> Int -> Place -> IO (Either ApiError [Item])
collect be depth = \case
  PList source ->
    browseUpTo be source defaultQuery maxBound >>= \case
      Left e -> pure (Left e)
      Right page -> fmap concat . sequence <$> mapM expand (pageItems page)
  _ -> pure (Right [])
  where
    expand i
      | playable (itemKind i) && itemKind i /= Channel = pure (Right [i])
      | depth > 0, Just place <- openPlace i = collect be (depth - 1) place
      | otherwise = pure (Right [])

-- | Run @k@ on the item itself, or on everything inside it.
withPlayables :: Env -> Item -> ([Item] -> M ()) -> M ()
withPlayables env item k
  | playable (itemKind item) = k [item]
  | Just place <- openPlace item = api env (collect (backend env) 2 place) k
  | otherwise = pure ()

enqueueItems :: Bool -> [Item] -> M ()
enqueueItems next new = do
  modify $ \st ->
    st
      { queue = case (queue st, new) of
          (Nothing, _) -> Q.fromList new 0
          (Just q, _)
            | next -> Just (foldr Q.playNext q new)
            | otherwise -> Just (foldl (flip Q.enqueue) q new)
      }
  syncQueue
  info $ case new of
    [] -> "Nothing to add"
    [one] -> (if next then "Playing next: " else "Queued: ") <> itemName one
    _ -> "Queued " <> tshow (length new) <> " items"

removeQueued :: Int -> M ()
removeQueued n = modify (\st -> st{queue = Q.remove n <$> queue st}) >> syncQueue

shuffleQueue :: M ()
shuffleQueue = do
  gen <- liftIO newStdGen
  modify $ \st -> st{queue = Q.shuffle gen <$> queue st}
  syncQueue
  info "Shuffled what comes next"

cycleRepeat :: M ()
cycleRepeat =
  modify $ \st -> st{queue = (\q -> Q.setRepeat (next (Q.repeatMode q)) q) <$> queue st}
  where
    next = \case
      Q.RepeatOff -> Q.RepeatAll
      Q.RepeatAll -> Q.RepeatOne
      Q.RepeatOne -> Q.RepeatOff

setSpeed :: Env -> Double -> M ()
setSpeed env x = do
  command (SetSpeed x)
  savePreferences env (\p -> p{prefSpeed = x})

changeVolume :: Int -> M ()
changeVolume d =
  gets (\st -> playing st >>= pStatus) >>= mapM_ (command . SetVolume . max 0 . min 100 . (+ d) . statusVolume)

-- | Quit every player ever started, including any still on its way, and wait so
-- that the last position reaches the server; give up after @limit@ microseconds.
stopAll :: Int -> [Async (Either ApiError Player)] -> IO ()
stopAll limit starts = void . timeout limit $ mapConcurrently_ stop starts
  where
    stop starting =
      waitCatch starting >>= \case
        Right (Right running) -> playerCommand running Quit >> playerWait running
        _ -> pure ()

-- | Run @next@ once the earlier players have quit: one that is still closing
-- would take the new picture down with it.
inTurn :: [Async (Either ApiError Player)] -> IO a -> IO a
inTurn earlier next = stopAll 8_000_000 earlier >> next

-- * Remote control

-- | What another client asked us to do.
incoming :: Env -> Incoming -> M ()
incoming env = \case
  IncomingPlay items -> playItems env defaultOptions{optStart = itemPosition <$> listToMaybe items} False items 0
  IncomingCommand Quit -> stopPlayback env
  IncomingCommand c -> command c
  IncomingNext -> skipBy env 1
  IncomingPrevious -> skipBy env (-1)
  IncomingQueue next new -> enqueueItems next new
  IncomingMessage t -> info t
  IncomingAsk plugin ident (AskText label masked) ->
    modify $ \st -> st{prompt = Just (Prompt (clean label) (editorText PromptField (Just 1) "") (liftIO . typed (plugins env) plugin ident) masked)}
  IncomingAsk plugin ident (AskList title rows keys) -> do
    let pick at key = liftIO (chose (plugins env) plugin ident at key)
        found = [(Entry (clean label) (clean extra) Nothing (pick at Nothing), art) | (at, (label, extra, art)) <- zip [0 ..] rows]
        bound = [(k, label, \at -> pick at (Just k)) | (k, label) <- keys]
    modify $ \st -> st{menu = Just (Menu (clean title) (map fst found) 0 bound (Just (Find found "" False)))}

startListening :: Env -> M ()
startListening env = do
  tid <- liftIO . forkIO $ listenRemote (backend env) (post env . Msg . incoming env)
  modify $ \st -> st{listener = Just tid}

sendTo :: Env -> RemoteSession -> RemoteCommand -> M ()
sendTo env session c
  | not (remoteControllable session) = problem (remoteDevice session <> " cannot be controlled")
  | otherwise = api env (sendRemote (backend env) (remoteId session) c) $ \() -> do
      info ("Sent to " <> remoteDevice session)
      refresh env

nonBlank :: Text -> Maybe Text
nonBlank t = if T.null (T.strip t) then Nothing else Just (T.strip t)
