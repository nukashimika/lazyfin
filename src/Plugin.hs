{- | Experimental Lua plugins (api 0); see PLUGINS.md. Expect it to change.

Each plugin is a process of its own ('pluginProcess', this same program), so one
that hangs or crashes is killed without touching anything else, and it never
holds the Jellyfin token. The two talk in lines of JSON over its stdin and
stdout: an event goes in, any number of calls come back, then @done@. A call
that wants something is an @ask@, answered with a @reply@ or a @failure@ line.

A plugin sees playback by wrapping 'StartPlayer' and 'Backend', so the interface
knows nothing of it.
-}
module Plugin (Host, loadPlugins, closePlugins, hookPlayer, hookBackend, interfaceHooks, subtitleFilter, onNotice, pluginProcess) where

import Control.Applicative ((<|>))
import Control.Concurrent
import Control.Exception
import Control.Monad
import Data.Aeson
import qualified Data.Aeson.Key as Key
import qualified Data.Aeson.KeyMap as KeyMap
import Data.Aeson.Types (Pair, Parser, parseEither, parseMaybe)
import qualified Data.ByteString as B
import qualified Data.ByteString.Base64 as Base64
import qualified Data.ByteString.Char8 as B8
import qualified Data.ByteString.Lazy as BL
import Data.Char (isAsciiLower, isAsciiUpper, isControl, isDigit, isHexDigit)
import Data.Foldable (for_)
import Data.IORef
import Data.List (nubBy, sort, sortOn, stripPrefix)
import qualified Data.Map.Strict as Map
import Data.Maybe (fromMaybe, isJust, isNothing, listToMaybe)
import Data.Text (Text)
import qualified Data.Text as T
import Data.Text.Encoding (decodeUtf8', decodeUtf8Lenient, encodeUtf8)
import Data.Time.Clock.POSIX (getPOSIXTime)
import Data.Word (Word8)
import Numeric (readHex)
import qualified Data.Vector as V
import GHC.Clock (getMonotonicTimeNSec)
import qualified HsLua.Core as Lua
import System.Directory
  (XdgDirectory (XdgData), createDirectoryIfMissing, doesDirectoryExist, doesFileExist, getXdgDirectory, listDirectory, renameFile)
import System.Exit (ExitCode (ExitFailure))
import System.FilePath (takeBaseName, takeDirectory, takeExtension, takeFileName, (</>))
import System.IO
import System.Posix.Process (exitImmediately, getProcessID)
import System.Posix.Signals (sigKILL, signalProcess)
import System.Process hiding (runCommand)
import System.Timeout (timeout)
import Text.Read (readMaybe)

import Core.Types
import Playback.Clip
import Plugin.Files
import Plugin.Socket
import Plugin.Web
import UI.Browse (browseUpTo)
import UI.Keys (builtinKey)
import Jellyfin.Config (writePrivate)

-- | Microseconds a plugin may take over one event before it is killed.
limit :: Int
limit = 2000000

{- | The extra time, in microseconds, for handling this many bytes: a large web
response takes longer than 'limit' just to be read.
-}
allowance :: Int -> Int
allowance bytes = max 0 (min bytes (2 ^ (31 :: Int))) `div` 4 -- 4 MiB a second

data Host = Host
  { folder :: FilePath
  , web :: Net
  , sockets :: Sockets
  , command :: (FilePath, [String]) -- ^ how to run one plugin, less its file
  , loaded :: IORef [Loaded]
  , managing :: MVar () -- ^ held while plugins are started or stopped
  , vault :: MVar () -- ^ held over the secrets files
  , handed :: IORef [Text] -- ^ secrets given out, never to be shown
  , children :: IORef [ProcessHandle]
  , current :: IORef (Maybe Player)
  , prepared :: IORef (Maybe (Text, [Pair])) -- ^ what was last asked for, by its URL
  , playback :: IORef (Maybe [Pair]) -- ^ what is playing, as of now
  , cuttable :: IORef (Maybe (PlayRequest, Double, Maybe Track)) -- ^ its source, position and audio track
  , queued :: IORef ([Item], Int) -- ^ the queue, as the interface last had it
  , signedIn :: IORef (Maybe (Backend, Incoming -> IO ())) -- ^ the library, and the way to the interface
  , notices :: IORef (Either [Text] (Text -> IO ())) -- ^ waiting until someone shows them
  , commands :: IORef [(Text, Text, Maybe Char)] -- ^ plugin, command, its key
  , offeredThemes :: IORef [(Text, PluginTheme)] -- ^ by plugin
  , entries :: IORef [ItemAction] -- ^ for items' pages
  , repaint :: IORef (IO ()) -- ^ tells the interface that themes, keys or overlays changed
  , filtering :: IORef [(Text, Text)] -- ^ what is rewritten, and by which plugin
  , rewrites :: IORef (Int, Map.Map Int (Text, MVar (Maybe Text))) -- ^ what is out with a plugin, by number
  , shownOverlays :: IORef [((Text, Int), Overlay)] -- ^ by plugin and its number for it
  }

-- | A plugin file, and its process unless it is disabled.
data Loaded = Loaded {name :: Text, running :: Maybe Running}

data Running = Running
  { queue :: Chan (Maybe Value) -- ^ Nothing: no more will come
  , over :: MVar () -- ^ filled when the plugin is finished with
  , worker :: ThreadId
  , failed :: IORef Bool
  }

{- | Start every @*.lua@ in the directory: putting a file there is what turns it
on. @program@ and @args@ run 'pluginProcess' on the file named after them.
-}
loadPlugins :: FilePath -> [String] -> FilePath -> IO Host
loadPlugins program args dir = do
  net <- newNet
  open <- newSockets
  host <-
    Host dir net open (program, args)
      <$> newIORef [] <*> newMVar () <*> newMVar () <*> newIORef [] <*> newIORef []
      <*> newIORef Nothing <*> newIORef Nothing <*> newIORef Nothing <*> newIORef Nothing <*> newIORef ([], 0) <*> newIORef Nothing <*> newIORef (Left []) <*> newIORef [] <*> newIORef [] <*> newIORef [] <*> newIORef (pure ()) <*> newIORef [] <*> newIORef (0, Map.empty) <*> newIORef []
  scan host >>= writeIORef (loaded host)
  pure host

scan :: Host -> IO [Loaded]
scan host = do
  -- So that there is somewhere to put a plugin. Without it there are none, which is no error.
  _ <- try (createDirectoryIfMissing True (folder host)) :: IO (Either IOException ())
  present <- doesDirectoryExist (folder host)
  files <- if present then sort . filter ((== ".lua") . takeExtension) <$> listDirectory (folder host) else pure []
  off <- disabled host
  forM files $ \file -> do
    let plugin = T.pack (takeBaseName file)
    Loaded plugin <$> if plugin `elem` off then pure Nothing else Just <$> start host plugin

start :: Host -> Text -> IO Running
start host plugin = do
  inbox <- newChan
  finished <- newEmptyMVar
  broken <- newIORef False
  atomicModifyIORef' (filtering host) ((,()) . filter ((/= plugin) . snd))
  writeChan inbox (Just (eventMessage "launch" []))
  let (program, args) = command host
      file = folder host </> T.unpack plugin <> ".lua"
  thread <- forkFinally (serve host plugin program (args ++ [file]) broken inbox) (\_ -> putMVar finished ())
  pure (Running inbox finished thread broken)

-- | Say goodbye, wait a moment for what is still queued, then end what is left.
stop :: [Running] -> IO ()
stop plugins = do
  for_ plugins $ \r -> writeChan (queue r) (Just (eventMessage "quit" [])) >> writeChan (queue r) Nothing
  void . timeout limit $ mapM_ (readMVar . over) plugins
  mapM_ (killThread . worker) plugins

runningNow :: Host -> IO [Running]
runningNow host = concatMap (maybe [] pure . running) <$> readIORef (loaded host)

broadcast :: Host -> Text -> [Pair] -> IO ()
broadcast host event fields = runningNow host >>= mapM_ (\r -> writeChan (queue r) (Just (eventMessage event fields)))

tellPlugin :: Host -> Text -> Text -> [Pair] -> IO ()
tellPlugin host plugin event fields = do
  all' <- readIORef (loaded host)
  for_ [r | l <- all', name l == plugin, Just r <- [running l]] $ \r ->
    writeChan (queue r) (Just (eventMessage event fields))

-- | A list or a prompt, as the prelude words it.
asked' :: Value -> Parser (Int, Ask)
asked' = withObject "ui" $ \o ->
  (,) <$> o .: "list" <*> (AskList <$> o .: "title" <*> (map line <$> o .: "rows") <*> (keyed <$> o .:? "keys" .!= []))
    <|> (,) <$> o .: "prompt" <*> (AskText <$> o .: "label" <*> o .:? "secret" .!= False)
  where
    line = \case
      [label] -> (label, "", Nothing)
      label : extra : more -> (label, extra, listToMaybe [ItemId i | i <- more, plainId i])
      [] -> ("", "", Nothing)
    keyed named = [(k, label) | (key, label) <- named, Just (k, "") <- [T.uncons key]]

eventMessage :: Text -> [Pair] -> Value
eventMessage event fields = object ["event" .= event, "data" .= object fields]

closePlugins :: Host -> IO ()
closePlugins host = do
  void . timeout limit . withMVar (managing host) $ \_ -> runningNow host >>= stop
  readIORef (children host) >>= mapM_ kill

-- | The names of the plugins the user turned off.
disabled :: Host -> IO [Text]
disabled host =
  either (\(_ :: IOException) -> []) (fromMaybe [] . decodeStrict) <$> try (B.readFile (folder host </> "disabled.json"))

enable :: Host -> Text -> Bool -> IO ()
enable host plugin on = withMVar (managing host) $ \_ -> do
  others <- filter (/= plugin) <$> disabled host
  let off = [plugin | not on] ++ others
  try (B.writeFile (folder host </> "disabled.json") (BL.toStrict (encode off))) >>= \case
    Left (_ :: IOException) -> notify host "Could not save which plugins are off"
    Right () -> pure ()
  before <- readIORef (loaded host)
  for_ [l | l <- before, name l == plugin] $ \l -> do
    let set r = atomicModifyIORef' (loaded host) (\ls -> ([if name x == plugin then x{running = r} else x | x <- ls], ()))
    set Nothing
    stop (maybe [] pure (running l))
    withdraw host (== plugin)
    when on $ start host plugin >>= set . Just

reload :: Host -> IO ()
reload host = withMVar (managing host) $ \_ -> do
  old <- runningNow host
  writeIORef (loaded host) []
  stop old
  withdraw host (const True)
  scan host >>= writeIORef (loaded host)

-- | Change what themes there are, and have the interface look again.
retheme :: Host -> ([(Text, PluginTheme)] -> [(Text, PluginTheme)]) -> IO ()
retheme host f = atomicModifyIORef' (offeredThemes host) ((,()) . f) >> join (readIORef (repaint host))

withdraw :: Host -> (Text -> Bool) -> IO ()
withdraw host gone = do
  atomicModifyIORef' (commands host) ((,()) . filter (\(p, _, _) -> not (gone p)))
  atomicModifyIORef' (entries host) ((,()) . filter (not . gone . actionPlugin))
  atomicModifyIORef' (shownOverlays host) ((,()) . filter (not . gone . fst . fst))
  retheme host (filter (not . gone . fst))

-- | Put up, change in place or (Nothing) take down one overlay.
reoverlay :: Host -> (Text, Int) -> Maybe Overlay -> IO ()
reoverlay host key new = do
  changed <- atomicModifyIORef' (shownOverlays host) $ \old ->
    let next = case new of
          Just o
            | key `elem` map fst old -> [(k, if k == key then o else v) | (k, v) <- old]
            | otherwise -> old ++ [(key, o)]
          Nothing -> filter ((/= key) . fst) old
     in (next, next /= old)
  when changed $ join (readIORef (repaint host))

-- | An overlay as the prelude words it; one with nothing to show is taken down.
overlaid :: Text -> Value -> Parser (Int, Maybe Overlay)
overlaid plugin = withObject "overlay" $ \o -> do
  number <- o .: "id"
  picks <- o .:? "select" .!= False
  text <- o .:? "text" .!= ""
  poster <- o .:? "poster"
  -- It goes into a request's path, sent with the token.
  unless (all plainId poster) $ fail "no such item"
  rows <- o .:? "height" .!= 10
  when (rows < 1) $ fail "an overlay's height is at least 1"
  at <- o .:? "at" .!= "top-right"
  place <- maybe (fail ("no such place: " <> T.unpack at)) pure (lookup at places)
  pure (number, if T.null text && isNothing poster then Nothing else Just (Overlay text (ItemId <$> poster) rows place ((plugin, number) <$ guard picks)))
  where
    places =
      [ (name', (down, across))
      | (down, row) <- [(LT, ["top-left", "top", "top-right"]), (EQ, ["left", "center", "right"]), (GT, ["bottom-left", "bottom", "bottom-right"])]
      , (across, name') <- zip [LT, EQ, GT] row
      ]

-- | An id that cannot steer the request it becomes part of.
plainId :: Text -> Bool
plainId i = not (T.null i) && T.all (\c -> isAsciiLower c || isAsciiUpper c || isDigit c || c == '-') i

-- | Keys of the plugins that are running; of two claiming one, the first by name has it.
keysNow :: Host -> IO [(Char, Text, Text)]
keysNow host = do
  live <- healthy host
  bound <- readIORef (commands host)
  pure . nubBy (\(a, _, _) (b, _, _) -> a == b) $
    sortOn (\(_, p, _) -> p) [(k, p, c) | (p, c, Just k) <- bound, p `elem` live]

-- | The plugins that are running and have not failed.
healthy :: Host -> IO [Text]
healthy host = do
  plugins <- readIORef (loaded host)
  fmap concat . forM [(name l, r) | l <- plugins, Just r <- [running l]] $ \(plugin, r) ->
    (\broken -> [plugin | not broken]) <$> readIORef (failed r)

-- | Take a plugin's entry for items' pages, as the prelude words it.
offerAction :: Host -> Text -> Value -> IO ()
offerAction host plugin raw = case parseEither worded raw of
  Left why -> notify host ("Plugin " <> plugin <> ": " <> T.pack why)
  Right new ->
    atomicModifyIORef' (entries host) $ \all' ->
      ([a | a <- all', (actionPlugin a, actionLabel a) /= (plugin, actionLabel new)] ++ [new], ())
  where
    worded = withObject "item command" $ \o -> do
      label <- o .: "label"
      when (T.null label || T.length label > 64) $ fail "an item command's name is 1 to 64 characters"
      kinds <- o .:? "kinds" .!= []
      for_ (filter (`notElem` known) kinds) $ \k -> fail ("no such kind of item: " <> T.unpack k)
      pure (ItemAction plugin label kinds)
    known = T.words "movie series season episode video folder boxset trailer musicartist musicalbum song playlist channel program recording otherkind"

-- | Take a plugin's command; a key it cannot have is said, and the command stays without.
offer :: Host -> Text -> Text -> Maybe Text -> IO ()
offer host plugin c wanted = do
  others <- readIORef (commands host)
  let refuse why = Nothing <$ notify host ("Plugin " <> plugin <> ": " <> why)
  key <- case T.unpack <$> wanted of
    Nothing -> pure Nothing
    Just [k]
      | builtinKey k -> refuse ("key " <> T.singleton k <> " is Lazyfin's")
      | isControl k -> refuse "a key is one printable character"
      | otherwise -> do
          for_ (take 1 [p | (p, _, Just k') <- others, k' == k, p /= plugin]) $ \other ->
            notify host ("Key " <> T.singleton k <> " is wanted by " <> min plugin other <> " and " <> max plugin other <> "; " <> min plugin other <> " has it")
          pure (Just k)
    Just _ -> refuse "a key is one printable character"
  atomicModifyIORef' (commands host) (\cs -> ([x | x@(p, c', _) <- cs, (p, c') /= (plugin, c)] ++ [(plugin, c, key)], ()))
  join (readIORef (repaint host))

-- | A theme as a plugin words it: colours by attribute, each a colour or a table.
themed :: Value -> Parser PluginTheme
themed = withObject "theme" $ \o -> do
  title <- o .: "name"
  when (T.null title) $ fail "a theme needs a name"
  colours <- o .: "colours" :: Parser Object
  PluginTheme title <$> mapM role (KeyMap.toList colours)
  where
    role (key, value) = do
      let named = Key.toText key
      unless (named `elem` roles) $ fail ("no such colour: " <> T.unpack named)
      (named,) <$> case value of
        String s -> (\c -> Paint (Just c) Nothing False False) <$> colour s
        _ -> flip (withObject "paint") value $ \p ->
          Paint
            <$> (p .:? "fg" >>= mapM colour)
            <*> (p .:? "bg" >>= mapM colour)
            <*> p .:? "bold" .!= False
            <*> p .:? "underline" .!= False
    roles = ["text", "accent", "dim", "strong", "bad", "alarm", "rule", "sel", "held", "field", "fieldOn", "keycap", "surface"]
    colour s = case T.unpack s of
      '#' : hex | length hex == 6, all isHexDigit hex, [(n, "")] <- readHex hex -> pure (byte (n `div` 65536), byte (n `div` 256), byte n)
      _ -> fail "a colour is written #rrggbb"
    byte = fromIntegral :: Int -> Word8

listing :: Host -> IO [PluginInfo]
listing host =
  readIORef (loaded host) >>= mapM (\l -> do
    state <- case running l of
      Nothing -> pure PluginOff
      Just r -> (\broken -> if broken then PluginFailed else PluginOn) <$> readIORef (failed r)
    kept <- withMVar (vault host) $ \_ -> secretsFile (name l) >>= readStore
    offered <- readIORef (commands host)
    pure $
      PluginInfo
        (name l)
        state
        [(Key.toText k, v /= Null) | Right o <- [kept], (k, v) <- KeyMap.toList o]
        [c | state == PluginOn, (plugin, c, _) <- offered, plugin == name l])

-- | The sites a plugin's file names.
declaredBy :: Host -> Text -> IO (Either Text [Site])
declaredBy host plugin =
  either (\(_ :: IOException) -> Left "its file cannot be read") declaredSites
    <$> try (B.readFile (folder host </> T.unpack plugin <> ".lua"))

-- | The local sockets a plugin's file names.
socketsOf :: Host -> Text -> IO [Text]
socketsOf host plugin =
  either (\(_ :: IOException) -> []) declaredSockets
    <$> try (B.readFile (folder host </> T.unpack plugin <> ".lua"))

-- | A socket request, held to the sockets the plugin's file names.
socketFor :: Host -> Text -> Text -> IO Value
socketFor host plugin question = do
  named <- socketsOf host plugin
  got <- socketQuestion (sockets host) plugin named question
  pure $ either (\why -> object ["failure" .= why]) (\v -> object ["reply" .= v]) got

-- | A web request, held to the sites the plugin's file names.
webFor :: Host -> Text -> Text -> IO Value
webFor host plugin question = do
  sites <- declaredBy host plugin
  got <- case sites of
    Left why -> pure (Left why)
    Right [] -> pure (Left "this plugin names no sites")
    Right named -> webQuestion (web host) named question
  pure $ either (\why -> object ["failure" .= why]) (\v -> object ["reply" .= v]) got

-- | One file per plugin, apart from what the plugin itself may read and write.
secretsFile :: Text -> IO FilePath
secretsFile plugin = getXdgDirectory XdgData ("lazyfin/secrets" </> T.unpack plugin <> ".json")

writeSecrets :: FilePath -> Object -> IO (Either Text ())
writeSecrets path kept =
  try (writePrivate (takeDirectory path) (takeFileName path) (BL.toStrict (encode kept))) >>= \case
    Left (e :: IOException) -> pure (Left (T.pack (show e)))
    Right () -> pure (Right ())

storeSecret :: Host -> Text -> Text -> Secret -> IO (Either Text ())
storeSecret host plugin key (Secret value) = withMVar (vault host) $ \_ -> do
  path <- secretsFile plugin
  readStore path >>= \case
    Left why -> pure (Left why)
    Right kept -> writeSecrets path (KeyMap.insert (Key.fromText key) (if T.null value then Null else String value) kept)

-- | A plugin asks for one of its own secrets; asking is what lists it in Settings.
secret :: Host -> Text -> Text -> IO Value
secret host plugin key
  | T.null key || T.length key > 64 = pure $ object ["failure" .= ("a secret's name is 1 to 64 characters" :: Text)]
  | otherwise = withMVar (vault host) $ \_ -> do
      path <- secretsFile plugin
      let k = Key.fromText key
      readStore path >>= \case
        Left why -> pure $ object ["failure" .= why]
        Right kept -> do
          let found = KeyMap.lookup k kept
          when (isNothing found) . void $ writeSecrets path (KeyMap.insert k Null kept)
          for_ found $ \case
            String value -> atomicModifyIORef' (handed host) (\seen -> (value : filter (/= value) seen, ()))
            _ -> pure ()
          pure $ object ["reply" .= fromMaybe Null found]

interfaceHooks :: Host -> Plugins
interfaceHooks host =
  Plugins
    { listPlugins = listing host
    , enablePlugin = enable host
    , reloadPlugins = reload host
    , listThemes = nubBy (\a b -> themeName a == themeName b) . map snd <$> readIORef (offeredThemes host)
    , commandKeys = keysNow host
    , itemActions = do
        live <- healthy host
        sortOn actionPlugin . filter ((`elem` live) . actionPlugin) <$> readIORef (entries host)
    , runAction = \a account item ->
        tellPlugin host (actionPlugin a) "action" $
          ["label" .= actionLabel a, "item" .= object (("title" .= itemName item) : itemEntry item ++ ["user" .= accountUser u | Just u <- [account]])]
    , watchOffers = \changed -> writeIORef (repaint host) changed >> changed
    , listOverlays = map snd <$> readIORef (shownOverlays host)
    , pickedText = \(plugin, number) from to text ->
        tellPlugin host plugin "picked" ["id" .= number, "first" .= (from + 1), "last" .= (to + 1), "text" .= text]
    , setSecret = storeSecret host
    , itemSelected = browsed "select"
    , itemOpened = browsed "open"
    , runCommand = \plugin c -> tellPlugin host plugin "command" ["name" .= c]
    , chose = \plugin ident at key ->
        tellPlugin host plugin "chose" (["id" .= ident, "index" .= (at + 1)] ++ ["key" .= T.singleton k | Just k <- [key]])
    , typed = \plugin ident text -> tellPlugin host plugin "typed" ["id" .= ident, "text" .= text]
    , queueChanged = \items at -> writeIORef (queued host) (items, at)
    }
  where
    browsed event account item =
      broadcast host event (("title" .= itemName item) : describe item ++ ["user" .= accountUser a | Just a <- [account]])

kill :: ProcessHandle -> IO ()
kill child = getPid child >>= mapM_ (\pid -> void (try (signalProcess sigKILL pid) :: IO (Either IOException ())))

-- | One plugin's life: start it, hand it events one at a time, drop it when it fails.
serve :: Host -> Text -> FilePath -> [String] -> IORef Bool -> Chan (Maybe Value) -> IO ()
serve host plugin program args broken inbox =
  try (live `finally` closeSockets (sockets host) (== plugin)) >>= \case
    Left (e :: IOException) -> off (T.pack (show e))
    Right () -> pure ()
  where
    off why = do
      writeIORef broken True
      unanswered host plugin
      atomicModifyIORef' (shownOverlays host) ((,()) . filter ((/= plugin) . fst . fst))
      join (readIORef (repaint host))
      notify host ("Plugin " <> plugin <> " is off: " <> why)
    live = withFile "/dev/null" WriteMode $ \nowhere -> do
      -- A group of its own: a closing terminal must not end it before it hears "quit".
      (Just to, Just from, _, child) <-
        createProcess
          (proc program args)
            {std_in = CreatePipe, std_out = CreatePipe, std_err = UseHandle nowhere, close_fds = True, create_group = True}
      atomicModifyIORef' (children host) ((,()) . (child :))
      let send message = BL.hPut to (encode message <> "\n") >> hFlush to
          -- Its answers to the last thing sent; False when it is finished with.
          -- Only the time spent waiting for the plugin counts against it.
          heard left = do
            before <- getMonotonicTimeNSec
            got <- timeout (max 0 left) (try (B8.hGetLine from))
            after <- getMonotonicTimeNSec
            let remaining = left - fromIntegral ((after - before) `div` 1000)
            case got of
              Nothing -> False <$ off "took too long"
              Just (Left (_ :: IOException)) -> False <$ off "it stopped"
              Just (Right line) -> case decodeStrict line of
                Just said
                  | KeyMap.member "done" said -> pure True
                  | Just why <- field said "error" -> False <$ off why
                  | Just question <- field said "ask" -> answer host plugin question >>= send >> heard remaining
                  | Just seconds <- field said "timer"
                  , Just ident <- field said "id" -> later seconds (ident :: Int) >> heard remaining
                  | Just bytes <- field said "moving" -> heard (remaining + allowance bytes)
                  | otherwise -> obey said >> heard remaining
                Nothing -> False <$ off "it made no sense"
          -- Queued like any event; dropped if the plugin is gone by then.
          later seconds ident = void . forkIO $ do
            threadDelay (round (max 0 (min 1e12 seconds) * 1000000 :: Double)) -- the cap only keeps Int from overflowing
            writeChan inbox (Just (eventMessage "timer" ["id" .= ident]))
          events =
            readChan inbox >>= mapM_ (\message -> do
              send message
              going <- heard limit
              when going events)
      (heard limit >>= \ready -> when ready events)
        `finally` (kill child >> waitForProcess child >> (try (hClose to) :: IO (Either IOException ())))
    field :: (FromJSON a) => Object -> Key.Key -> Maybe a
    field said key = KeyMap.lookup key said >>= parseMaybe parseJSON
    obey said = do
      for_ (field said "notify") (notify host)
      for_ (field said "theme" >>= decodeStrict . encodeUtf8) $ \raw ->
        case parseEither themed raw of
          Left why -> notify host ("Plugin " <> plugin <> ": " <> T.pack why)
          Right theme ->
            retheme host $ \ts -> [t | t@(p, old) <- ts, (p, themeName old) /= (plugin, themeName theme)] ++ [(plugin, theme)]
      for_ (field said "filter" :: Maybe Text) $ \what ->
        when (what `elem` ["subtitle.line", "item.name"]) $
          atomicModifyIORef' (filtering host) (\ps -> (filter (/= (what, plugin)) ps ++ [(what, plugin)], ()))
      for_ (field said "filtered") $ \ident -> do
        (_, out) <- readIORef (rewrites host)
        for_ (Map.lookup ident out) $ \(asked, box) ->
          when (asked == plugin) (void (tryPutMVar box (field said "text")))
      for_ (field said "overlay" >>= decodeStrict . encodeUtf8) $ \raw ->
        case parseEither (overlaid plugin) raw of
          Left why -> notify host ("Plugin " <> plugin <> ": " <> T.pack (fromMaybe why (stripPrefix "Error in $: " why)))
          Right (number, o) -> reoverlay host (plugin, number) o
      for_ (field said "item_command" >>= decodeStrict . encodeUtf8) (offerAction host plugin)
      for_ (field said "register") $ \c -> offer host plugin c (field said "key")
      for_ (field said "ui" >>= decodeStrict . encodeUtf8 >>= parseMaybe asked') $ \(ident, what) ->
        readIORef (signedIn host) >>= mapM_ (\(_, emit) -> emit (IncomingAsk plugin ident what))
      let asked = case field said "command" :: Maybe Text of
            Just "pause" -> SetPaused <$> field said "value"
            Just "seek" -> SeekTo <$> field said "value"
            Just "seek_by" -> SeekBy <$> field said "value"
            Just "stop" -> Just Quit
            Just "speed" -> SetSpeed <$> field said "value"
            Just "volume" -> SetVolume . round <$> (field said "value" :: Maybe Double)
            Just "toggle_mute" -> Just ToggleMute
            Just "chapter_by" -> ChapterStep <$> field said "value"
            Just "audio" -> SelectTrack AudioTrack <$> field said "value"
            Just "subtitle" -> SelectTrack SubtitleTrack <$> field said "value"
            Just "add_subtitle" ->
              AddSubtitle <$> field said "value" <*> field said "title" <*> field said "language"
            _ -> Nothing
      for_ asked $ \c -> readIORef (current host) >>= mapM_ (\p -> playerCommand p c)

-- | Microseconds a filter may be out with one plugin, what it asks for included.
rewriteLimit :: Int
rewriteLimit = 5000000

{- | The plugins that rewrite subtitle lines, one after another in name order.
One that is off, slow or failing leaves the text it was given.
-}
subtitleFilter :: Host -> LineFilter
subtitleFilter host = do
  chosen <- filtersFor host "subtitle.line"
  pure $
    if null chosen
      then Nothing
      else Just (\line -> foldM (rewritten line) (lineText line) chosen)
  where
    rewritten line text chosen = do
      let shown = object ["text" .= text, "start" .= lineStart line, "end" .= lineEnd line]
      maybe text (T.take 2000) <$> throughPlugin host chosen ["line" .= shown]

-- | Items under the names the plugins give them, asked a list at a time.
renamed :: Host -> [Item] -> IO [Item]
renamed _ [] = pure []
renamed host found = filtersFor host "item.name" >>= foldM through found
  where
    through items chosen = do
      said <- throughPlugin host chosen ["items" .= map (object . itemEntry) items]
      pure $ case said >>= decodeStrict . encodeUtf8 of
        Just names | length names == length items -> zipWith called items names
        _ -> items
    -- It ends up on the terminal: no escape sequences.
    called item new = item{itemName = T.take 500 (T.filter (not . isControl) new)}

-- | The working plugins that rewrite this, in name order.
filtersFor :: Host -> Text -> IO [(Text, Running)]
filtersFor host what = do
  names <- readIORef (filtering host)
  now <- readIORef (loaded host)
  filterM (\(_, r) -> not <$> readIORef (failed r)) [(name l, r) | l <- now, (what, name l) `elem` names, Just r <- [running l]]

-- | What one plugin's filters make of this; Nothing if it does not say in time.
throughPlugin :: Host -> (Text, Running) -> [Pair] -> IO (Maybe Text)
throughPlugin host (plugin, r) payload = do
  box <- newEmptyMVar
  ident <- atomicModifyIORef' (rewrites host) (\(n, out) -> ((n + 1, Map.insert n (plugin, box) out), n))
  writeChan (queue r) (Just (eventMessage "filter" (("id" .= ident) : payload)))
  said <- timeout rewriteLimit (takeMVar box)
  atomicModifyIORef' (rewrites host) (\(n, out) -> ((n, Map.delete ident out), ()))
  pure (join said)

-- | No answer is coming from this plugin: stop waiting for one.
unanswered :: Host -> Text -> IO ()
unanswered host plugin = do
  (_, out) <- readIORef (rewrites host)
  for_ [box | (asked, box) <- Map.elems out, asked == plugin] (\box -> void (tryPutMVar box Nothing))

-- | What a plugin's question gets back.
answer :: Host -> Text -> Text -> IO Value
answer host plugin = \case
  "state" -> do
    now <- readIORef (playback host)
    pure $ object ["reply" .= fmap object now]
  "queue" -> do
    (items, at) <- readIORef (queued host)
    pure $ object ["reply" .= object ["items" .= map (object . itemEntry) items, "current" .= (at + 1)]]
  other
    | Just key <- T.stripPrefix "secret:" other -> secret host plugin key
    | Just request <- T.stripPrefix "web:" other -> webFor host plugin request
    | Just request <- T.stripPrefix "socket:" other -> socketFor host plugin request
    | verb : times <- T.splitOn ":" other, verb `elem` ["clip", "screenshot"] -> cut host verb times
    | otherwise ->
        readIORef (signedIn host) >>= \case
          Nothing -> pure $ object ["failure" .= ("not signed in" :: Text)]
          Just (backend, emit) -> either (\why -> object ["failure" .= why]) (\v -> object ["reply" .= v]) <$> libraryCall backend emit other

-- | Sound or a picture from what is playing, as base64: the bytes, never where they are from.
cut :: Host -> Text -> [Text] -> IO Value
cut host verb times =
  readIORef (cuttable host) >>= \case
    Nothing -> failure "nothing is playing"
    Just (request, at, audio) -> case (verb, mapM (readMaybe . T.unpack) times) of
      ("clip", Just [from, to]) -> clipAudio request audio from to >>= reply
      ("screenshot", Just []) -> grabFrame request at >>= reply
      ("screenshot", Just [wanted]) -> grabFrame request wanted >>= reply
      _ -> failure "a time is a number of seconds"
  where
    reply = either failure (\bytes -> pure (object ["reply" .= decodeUtf8Lenient (Base64.encode bytes)]))
    failure :: Text -> IO Value
    failure why = pure (object ["failure" .= why])

{- | A question about the library: its name, and after a colon what it is about.
Nothing here carries an address or the token.
-}
libraryCall :: Backend -> (Incoming -> IO ()) -> Text -> IO (Either Text Value)
libraryCall backend emit question = case verb of
  -- An id goes into a request's path, sent with the token: nothing that could steer it.
  _ | verb `elem` aboutOne, not (plainId about) -> pure (Left "no such item")
  "search" -> items (searchItems backend about)
  "resume" -> items (resumeItems backend)
  "next_up" -> items (nextUp backend)
  "latest" -> items (latestItems backend)
  "children" -> items (fmap (fmap pageItems) (browseUpTo backend (Children (ItemId about)) defaultQuery maxBound))
  "libraries" ->
    said (libraries backend) $ \found ->
      toJSON
        [ object ["id" .= i, "name" .= libraryName l, "kind" .= T.toLower (T.replace "Library" "" (T.pack (show (libraryKind l))))]
        | l <- found
        , let ItemId i = libraryId l
        ]
  "item" -> one (pure . Right . entry)
  "play" -> one (\i -> send (IncomingPlay [i]))
  "play_next" -> one (\i -> send (IncomingQueue True [i]))
  "queue_add" -> one (\i -> send (IncomingQueue False [i]))
  "next" -> send IncomingNext
  "previous" -> send IncomingPrevious
  "watched" -> done (setPlayed backend (ItemId about) True)
  "unwatched" -> done (setPlayed backend (ItemId about) False)
  "favorite" -> done (setFavorite backend (ItemId about) True)
  "unfavorite" -> done (setFavorite backend (ItemId about) False)
  _ -> pure (Left ("unknown question " <> verb))
  where
    (verb, about) = T.drop 1 <$> T.breakOn ":" question
    aboutOne = ["children", "item", "play", "play_next", "queue_add", "watched", "unwatched", "favorite", "unfavorite"]
    send message = Right (Bool True) <$ emit message
    said :: IO (Either ApiError a) -> (a -> Value) -> IO (Either Text Value)
    said act shape = either (Left . T.pack . show) (Right . shape) <$> act
    items act = said act (toJSON . map entry)
    done act = said act (const (Bool True))
    one act =
      itemsById backend [ItemId about] >>= \case
        Left e -> pure (Left (T.pack (show e)))
        Right (found : _) -> act found
        Right [] -> pure (Left "no such item")
    entry = object . itemEntry

{- | The plugins' view of the library: what is being played, and by whom. Their
messages arrive the way another device's would. Items pass through the
@item.name@ filters on the way to the interface; what a plugin asks for itself
does not, as it would be waiting on its own answer.
-}
hookBackend :: Host -> Backend -> Backend
hookBackend host backend =
  backend
    { listenRemote = \emit -> do
        writeIORef (signedIn host) (Just (backend, emit))
        onNotice host (emit . IncomingMessage)
        listenRemote backend emit
    , preparePlayback = \item options -> do
        -- What another device sent has not been through the filters yet.
        shown <- fromMaybe item . listToMaybe <$> renamed host [item]
        result <- preparePlayback backend shown options
        for_ result $ \(request, _) -> do
          account <- savedAccount backend
          writeIORef (prepared host) (Just (playUrl request, describe shown ++ ["user" .= accountUser a | Just a <- [account]]))
        pure result
    , browse = \source query from ->
        browse backend source query from >>= traverse (\page -> (\items -> page{pageItems = items}) <$> renamed host (pageItems page))
    , searchItems = named . searchItems backend
    , resumeItems = named (resumeItems backend)
    , nextUp = named (nextUp backend)
    , latestItems = named (latestItems backend)
    , itemsById = named . itemsById backend
    }
  where
    named act = act >>= traverse (renamed host)

-- | An item as the library and the queue give it.
itemEntry :: Item -> [Pair]
itemEntry i =
  describe i
    ++ ["position" .= itemPosition i, "watched" .= itemPlayed i, "favorite" .= itemFavorite i]
    ++ ["duration" .= d | Just d <- [itemRuntime i]]

-- | An item as plugins see it.
describe :: Item -> [Pair]
describe item =
  ["id" .= ident (itemId item), "kind" .= T.toLower (T.pack (show (itemKind item))), "name" .= itemName item]
    ++ ["original_title" .= n | Just n <- [itemOriginalTitle item]]
    ++ ["year" .= n | Just n <- [itemYear item]]
    ++ ["series" .= n | Just n <- [itemSeriesName item]]
    ++ ["series_id" .= ident n | Just n <- [itemSeriesId item]]
    ++ ["season" .= n | Just n <- [itemSeason item]]
    ++ ["episode" .= n | Just n <- [itemEpisode item]]
    ++ ["imdb" .= n | Just n <- [itemImdb item]]
    ++ ["tmdb" .= n | Just n <- [itemTmdb item]]
  where
    ident (ItemId i) = i

-- | Where plugin messages go. Those from before now are delivered at once.
onNotice :: Host -> (Text -> IO ()) -> IO ()
onNotice host shown = atomicModifyIORef' (notices host) (Right shown,) >>= either (mapM_ shown . reverse) (\_ -> pure ())

notify :: Host -> Text -> IO ()
notify host raw = do
  secrets <- readIORef (handed host)
  -- It ends up on the terminal: no secrets, no escape sequences, and one line's worth.
  let hidden = foldr (\s -> T.replace s "•••") raw (filter ((>= 4) . T.length) secrets)
      message = T.take 200 (T.filter (not . isControl) hidden)
  now <- atomicModifyIORef' (notices host) $ \case
    Left kept -> (Left (take 8 (message : kept)), Nothing)
    Right shown -> (Right shown, Just shown)
  mapM_ ($ message) now

-- | Tell the plugins about everything this player plays, and let them steer it.
hookPlayer :: Host -> StartPlayer -> StartPlayer
hookPlayer host begin request emit = do
  -- Position, and pause, as last reported: at most one "progress" a second.
  seen <- newIORef (playStart request, False, Nothing :: Maybe Double)
  previous <- newIORef Nothing
  onScreen <- newIORef Nothing
  known <- readIORef (prepared host)
  let item = ("title" .= playTitle request) : concat [fields | Just (url, fields) <- [known], url == playUrl request]
      send :: Text -> [Pair] -> IO ()
      send event fields = broadcast host event (item ++ fields)
      chosen kind s = listToMaybe [trackId t | t <- statusTracks s, trackKind t == kind, trackSelected t]
      changes old s = do
        let selection x = (chosen AudioTrack x, chosen SubtitleTrack x)
        -- Tracks turning up for the first time are not a change.
        when (not (null (statusTracks old)) && selection old /= selection s) $
          send "track" $
            ["audio" .= i | Just i <- [chosen AudioTrack s]] ++ ["subtitle" .= i | Just i <- [chosen SubtitleTrack s]]
        when (statusSpeed old /= statusSpeed s) $ send "speed" ["speed" .= statusSpeed s]
        when (statusVolume old /= statusVolume s) $ send "volume" ["volume" .= statusVolume s]
        when (statusChapter old /= statusChapter s) $ for_ (statusChapter s) $ \i ->
          send "chapter" $
            ("chapter" .= (i + 1)) : ["chapter_name" .= chapterName c | c <- take 1 (drop i (playChapters request))]
      watched event = do
        case event of
          Status s -> do
            writeIORef (cuttable host) (Just (request, statusPosition s, listToMaybe [t | t <- statusTracks s, trackKind t == AudioTrack, trackSelected t]))
            (_, wasPaused, told) <- readIORef seen
            let at = statusPosition s
                paused = statusPaused s
                fields = ["position" .= at, "paused" .= paused] ++ ["duration" .= d | Just d <- [statusDuration s]]
                due = maybe True ((>= 1) . abs . subtract at) told
            said <- readIORef onScreen
            writeIORef (playback host) (Just (item ++ fields ++ detail s ++ subtitled said))
            when (paused /= wasPaused) $ send (if paused then "pause" else "resume") fields
            when due $ send "progress" fields
            atomicModifyIORef' previous (Just s,) >>= mapM_ (`changes` s)
            writeIORef seen (at, paused, if due then Just at else told)
          Ended reason -> do
            (at, _, _) <- readIORef seen
            writeIORef (current host) Nothing
            writeIORef (playback host) Nothing
            writeIORef (cuttable host) Nothing
            send "end" ["position" .= at, "reason" .= word reason]
          AudioMissing _ -> pure ()
          SubtitleShown line -> do
            writeIORef onScreen line
            modifyIORef' (playback host) (fmap ((++ subtitled line) . filter ((/= "subtitle_line") . fst)))
            send "subtitle" $ case line of
              Nothing -> []
              Just l -> ["text" .= lineText l, "start" .= lineStart l, "end" .= lineEnd l]
        emit event
      subtitled line = ["subtitle_line" .= lineText l | Just l <- [line]]
      word :: EndReason -> Text
      word = \case
        Finished -> "finished"
        Stopped -> "stopped"
        Failed _ -> "failed"
      detail s =
        [ "speed" .= statusSpeed s
        , "volume" .= statusVolume s
        , "tracks"
            .= [ object
                  [ "id" .= trackId t
                  , "kind" .= (if trackKind t == AudioTrack then "audio" else "subtitle" :: Text)
                  , "label" .= trackLabel t
                  , "language" .= fromMaybe "" (trackLanguage t)
                  , "selected" .= trackSelected t
                  ]
               | t <- statusTracks s
               ]
        , "chapters" .= [object ["name" .= chapterName c, "start" .= chapterStart c] | c <- playChapters request]
        ]
  writeIORef (playback host) (Just (item ++ ["position" .= playStart request]))
  writeIORef (cuttable host) (Just (request, playStart request, Nothing))
  player <- begin request watched
  writeIORef (current host) (Just player)
  send "start" ["position" .= playStart request, "audio_only" .= playAudioOnly request]
  pure player

-- * Inside the plugin's process

type L = Lua.LuaE Lua.Exception

tell :: [Pair] -> IO ()
tell fields = BL.putStr (encode (object fields) <> "\n") >> hFlush stdout

{- | Run one plugin file: load it, then an event a line from stdin until it closes.
It ends itself when it takes too long, so that none is left spinning if Lazyfin
dies first. That needs the threaded runtime.
-}
pluginProcess :: FilePath -> IO ()
pluginProcess file = do
  -- Which piece of work is running; 0: none.
  running <- newIORef (0 :: Int)
  count <- newIORef 0
  extra <- newIORef 0
  void . forkIO . forever $ do
    before <- readIORef running
    threadDelay (limit + 500000)
    readIORef extra >>= threadDelay
    now <- readIORef running
    when (before /= 0 && before == now) $ exitImmediately (ExitFailure 1)
  l <- Lua.newstate
  directory <- getXdgDirectory XdgData "lazyfin/plugins"
  let stored = directory </> takeBaseName file <> ".json"
  let begin = writeIORef extra 0 >> atomicModifyIORef' count (\n -> (n + 1, n + 1)) >>= writeIORef running
      -- Both clocks are told, this one and Lazyfin's.
      moving bytes = when (bytes > 1024 * 1024) $ do
        atomicModifyIORef' extra (\had -> (had + allowance bytes, ()))
        tell ["moving" .= bytes]
      -- Waiting for Lazyfin is not the plugin taking too long.
      ask question = do
        writeIORef running 0
        tell ["ask" .= question]
        line <- try (B8.getLine)
        begin
        mapM_ (moving . B.length) line
        pure $ case line of
          Left (e :: IOException) -> Left (T.pack (show e))
          Right said -> case decodeStrict said :: Maybe Object of
            Just o | Just v <- KeyMap.lookup "reply" o -> Right v
            Just o | Just (String why) <- KeyMap.lookup "failure" o -> Left why
            _ -> Left "no answer"
      guarded act = do
        begin
        outcome <- try (Lua.runWith l act)
        writeIORef running 0
        case outcome of
          Left (e :: SomeException) -> tell ["error" .= T.take 2000 (T.pack (displayException e))] >> pure False
          Right () -> tell ["done" .= True] >> pure True
      serveEvents = do
        closed <- isEOF
        unless closed $ do
          line <- B8.getLine
          going <- guarded (for_ (decodeStrict line) dispatch)
          when going serveEvents
  loaded <- guarded $ do
    setUp stored ask moving
    run prelude "api"
    code <- Lua.liftIO (B.readFile file)
    addFiles file code moving
    run code (encodeUtf8 (T.pack (takeBaseName file)))
  when loaded serveEvents
  where
    dispatch :: Object -> L ()
    dispatch message = for_ (KeyMap.lookup "event" message) $ \event -> do
      _ <- Lua.getglobal "__emit"
      push event
      push (maybe Null id (KeyMap.lookup "data" message))
      call 2

{- | What a plugin has kept: one JSON file each.

ponytail: read and rewritten whole on every call, and two Lazyfins at once would
overwrite each other; SQLite if a plugin ever keeps enough to notice.
-}
readStore :: FilePath -> IO (Either Text Object)
readStore path =
  try (doesFileExist path >>= \there -> if there then eitherDecodeStrict <$> B.readFile path else pure (Right mempty)) >>= \case
    Left (e :: IOException) -> pure (Left (T.pack (show e)))
    Right (Left _) -> pure (Left "the stored data is damaged")
    Right (Right kept) -> pure (Right kept)

-- | Keep a value under a key; 'Null' forgets it.
writeStore :: FilePath -> Text -> Value -> IO (Either Text ())
writeStore path key value =
  readStore path >>= \case
    Left why -> pure (Left why)
    Right kept -> do
      let k = Key.fromText key
          new = BL.toStrict (encode (if value == Null then KeyMap.delete k kept else KeyMap.insert k value kept))
      try (createDirectoryIfMissing True (takeDirectory path) >> B.writeFile (path <> ".new") new >> renameFile (path <> ".new") path) >>= \case
        Left (e :: IOException) -> pure (Left (T.pack (show e)))
        Right () -> pure (Right ())

push :: Value -> L ()
push = \case
  String t -> Lua.pushstring (encodeUtf8 t)
  -- Whole numbers as Lua integers, so that they print as such.
  Number n
    | fromInteger whole == n -> Lua.pushinteger (fromInteger whole)
    | otherwise -> Lua.pushnumber (realToFrac n)
    where
      whole = round n
  Bool b -> Lua.pushboolean b
  Object fields -> do
    deeper
    Lua.newtable
    for_ (KeyMap.toList fields) $ \(key, value) ->
      push value >> Lua.setfield (-2) (Lua.Name (encodeUtf8 (Key.toText key)))
  Array values -> do
    deeper
    Lua.newtable
    for_ (zip [1 ..] (V.toList values)) $ \(i, value) -> push value >> Lua.rawseti (-2) i
  Null -> Lua.pushnil
  where
    deeper = Lua.checkstack 3 >>= \room -> unless room (Lua.failLua "nested too deeply")

{- | The value on top of the stack as JSON. A table counting from 1 is an array,
any other an object. The depth limit also catches a table that holds itself.
-}
peekJson :: Int -> L (Either Text Value)
peekJson depth =
  Lua.ltype (-1) >>= \case
    Lua.TypeNil -> pure (Right Null)
    Lua.TypeBoolean -> Right . Bool <$> Lua.toboolean (-1)
    Lua.TypeNumber ->
      Lua.tointeger (-1) >>= \case
        Just n -> pure (Right (toJSON (fromIntegral n :: Integer)))
        Nothing -> do
          n <- maybe 0 realToFrac <$> Lua.tonumber (-1)
          pure $ if isNaN n || isInfinite n then Left "not a finite number" else Right (toJSON (n :: Double))
    Lua.TypeString -> fmap String <$> text
    Lua.TypeTable
      | depth > 0 -> do
          room <- Lua.checkstack 3
          if room then Lua.absindex (-1) >>= \table -> Lua.pushnil >> fields table [] else pure tooDeep
      | otherwise -> pure tooDeep
    _ -> pure (Left "only tables, strings, numbers and booleans can be encoded")
  where
    tooDeep = Left "nested too deeply"
    text = Lua.tostring (-1) >>= \raw -> pure (maybe (Left "not UTF-8 text") Right (raw >>= either (const Nothing) Just . decodeUtf8'))
    fields table found =
      Lua.next table >>= \case
        False -> pure (shape found)
        True -> do
          value <- peekJson (depth - 1)
          Lua.pop 1
          -- tostring on a number key would change it under 'Lua.next'.
          key <-
            Lua.ltype (-1) >>= \case
              Lua.TypeString -> fmap Right <$> text
              Lua.TypeNumber -> maybe (Left badKey) (Right . Left) <$> Lua.tointeger (-1)
              _ -> pure (Left badKey)
          case (,) <$> key <*> value of
            Left why -> pure (Left why)
            Right pair -> fields table (pair : found)
    badKey = "table keys must be strings, or count from 1"
    shape found
      | not (null found), Just numbered <- traverse (\(k, v) -> (,v) <$> either Just (const Nothing) k) found
      , let ordered = sortOn fst numbered
      , map fst ordered == take (length ordered) [1 ..] =
          Right (Array (V.fromList (map snd ordered)))
      | Just named <- traverse (\(k, v) -> (,v) . Key.fromText <$> either (const Nothing) Just k) found =
          Right (object named)
      | otherwise = Left badKey

-- | Compile and run a chunk.
run :: B.ByteString -> B.ByteString -> L ()
run code chunk = do
  status <- Lua.loadbuffer code (Lua.Name chunk)
  unless (status == Lua.OK) Lua.throwErrorAsException
  call 0

call :: Lua.NumArgs -> L ()
call n = Lua.pcall n 0 Nothing >>= \status -> unless (status == Lua.OK) Lua.throwErrorAsException

-- | The base libraries, less what reaches outside, and the calls into Lazyfin.
setUp :: FilePath -> (Text -> IO (Either Text Value)) -> (Int -> IO ()) -> L ()
setUp stored ask moving = do
  Lua.openbase
  Lua.liftIO getProcessID >>= \pid -> Lua.pushinteger (fromIntegral pid) >> Lua.setglobal "__pid"
  -- These only push their table: naming it is up to us.
  for_ [("string", Lua.openstring), ("table", Lua.opentable), ("math", Lua.openmath)] $ \(n, open) -> open >> Lua.setglobal n
  -- openbase leaves these; print would break the line protocol.
  for_ ["dofile", "loadfile", "load", "require", "print", "warn"] $ \gone -> Lua.pushnil >> Lua.setglobal gone
  register "__notify" $ do
    message <- Lua.tostring 1
    for_ message $ \m -> Lua.liftIO (tell ["notify" .= decodeUtf8Lenient (B.take 1000 m)])
  register "__ui" $ Lua.tostring 1 >>= mapM_ (\raw -> Lua.liftIO (tell ["ui" .= decodeUtf8Lenient raw]))
  register "__register" $ do
    given <- mapM Lua.tostring [1, 2]
    case map (fmap (decodeUtf8Lenient . B.take 100)) given of
      [Just c, key] -> Lua.liftIO (tell (["register" .= c] ++ ["key" .= k | Just k <- [key]]))
      _ -> pure ()
  register "__overlay" $ Lua.tostring 1 >>= mapM_ (\raw -> Lua.liftIO (tell ["overlay" .= decodeUtf8Lenient raw]))
  register "__item_command" $ Lua.tostring 1 >>= mapM_ (\raw -> Lua.liftIO (tell ["item_command" .= decodeUtf8Lenient raw]))
  register "__theme" $ Lua.tostring 1 >>= mapM_ (\raw -> Lua.liftIO (tell ["theme" .= decodeUtf8Lenient raw]))
  register "__filter" $ Lua.tostring 1 >>= mapM_ (\raw -> Lua.liftIO (tell ["filter" .= decodeUtf8Lenient raw]))
  register "__filtered" $ do
    ident <- Lua.tointeger 1
    text <- Lua.tostring 2
    for_ ((,) <$> ident <*> text) $ \(i, t) ->
      Lua.liftIO (tell ["filtered" .= (fromIntegral i :: Int), "text" .= decodeUtf8Lenient (B.take 262144 t)])
  register "__moving" $ Lua.tointeger 1 >>= mapM_ (Lua.liftIO . moving . fromIntegral)
  register "__pause" $ Lua.toboolean 1 >>= \paused -> command "pause" ["value" .= paused]
  register "__seek" $ number "seek"
  register "__seek_by" $ number "seek_by"
  register "__stop" $ command "stop" []
  register "__speed" $ number "speed"
  register "__volume" $ number "volume"
  register "__toggle_mute" $ command "toggle_mute" []
  register "__chapter_by" $ Lua.tointeger 1 >>= mapM_ (\n -> command "chapter_by" ["value" .= (fromIntegral n :: Int)])
  register "__audio" $ track "audio"
  register "__subtitle" $ track "subtitle"
  register "__add_subtitle" $ do
    given <- mapM Lua.tostring [1, 2, 3]
    case map (fmap decodeUtf8Lenient) given of
      [Just text, title, language] ->
        command
          "add_subtitle"
          ["value" .= text, "title" .= fromMaybe "" title, "language" .= fromMaybe "" language]
      _ -> pure ()
  -- A value, or nil and why not.
  function "__decode" $
    Lua.tostring 1 >>= \case
      Nothing -> failure "not a string"
      Just raw -> Lua.liftIO (moving (B.length raw)) >> either (failure . T.pack) success (eitherDecodeStrict raw)
  function "__encode" $ do
    Lua.settop 1
    peekJson 100 >>= either failure (\v -> 1 <$ Lua.pushstring (BL.toStrict (encode v)))
  Lua.pushHaskellFunction (Lua.liftIO getPOSIXTime >>= \t -> 1 <$ Lua.pushnumber (realToFrac t)) >> Lua.setglobal "__now"
  register "__timer" $ do
    seconds <- Lua.tonumber 1
    ident <- Lua.tointeger 2
    for_ ((,) <$> seconds <*> ident) $ \(s, i) ->
      Lua.liftIO (tell ["timer" .= (realToFrac s :: Double), "id" .= (fromIntegral i :: Int)])
  function "__store_get" $
    Lua.tostring 1 >>= \case
      Nothing -> failure "the key must be a string"
      Just key ->
        Lua.liftIO (readStore stored) >>= \case
          Left why -> failure why
          Right kept -> success (fromMaybe Null (KeyMap.lookup (Key.fromText (decodeUtf8Lenient key)) kept))
  function "__store_all" $ Lua.liftIO (readStore stored) >>= either failure (success . Object)
  function "__store_set" $ do
    Lua.settop 2
    key <- Lua.tostring 1
    value <- peekJson 100
    case (key, value) of
      (Nothing, _) -> failure "the key must be a string"
      (_, Left why) -> failure why
      (Just k, Right v) -> Lua.liftIO (writeStore stored (decodeUtf8Lenient k) v) >>= either failure (success . Bool . const True)
  -- Operation, socket name, then bytes to send or how many to read.
  function "__socket" $ do
    Lua.settop 3
    op <- Lua.tostring 1
    name <- Lua.tostring 2
    third <- Lua.ltype 3
    bytes <- if third == Lua.TypeString then Lua.tostring 3 else pure Nothing
    count <- if third == Lua.TypeNumber then Lua.tointeger 3 else pure Nothing
    case (op, name) of
      (Just o, Just n) -> do
        let request =
              object $
                ["op" .= decodeUtf8Lenient o, "name" .= decodeUtf8Lenient n]
                  ++ ["data" .= decodeUtf8Lenient (Base64.encode b) | Just b <- [bytes]]
                  ++ ["count" .= (fromIntegral c :: Int) | Just c <- [count]]
        Lua.liftIO (ask ("socket:" <> decodeUtf8Lenient (BL.toStrict (encode request)))) >>= \case
          Right (String got) | Right raw <- Base64.decode (encodeUtf8 got) -> 1 <$ Lua.pushstring raw
          Right _ -> failure "no answer"
          Left why -> failure why
      _ -> failure "a socket takes a name"
  function "__ask" $
    Lua.tostring 1 >>= \question ->
      Lua.liftIO (ask (maybe "" decodeUtf8Lenient question)) >>= either failure success
  where
    function :: Lua.Name -> L Lua.NumResults -> L ()
    function n f = Lua.pushHaskellFunction f >> Lua.setglobal n
    success v = 1 <$ push v
    failure :: Text -> L Lua.NumResults
    failure why = 2 <$ (Lua.pushnil >> Lua.pushstring (encodeUtf8 why))
    -- nil or nothing turns the track off; anything else but an id does nothing.
    track :: Text -> L ()
    track c = do
      off <- Lua.isnoneornil 1
      chosen <- Lua.tointeger 1
      let value = fromIntegral <$> chosen :: Maybe Int
      when (off || isJust value) $ command c ["value" .= value]
    register :: Lua.Name -> L () -> L ()
    register n f = Lua.pushHaskellFunction (0 <$ f) >> Lua.setglobal n
    number :: Text -> L ()
    number c = Lua.tonumber 1 >>= mapM_ (\n -> command c ["value" .= (realToFrac n :: Double)])
    command :: Text -> [Pair] -> L ()
    command c fields = Lua.liftIO (tell (("command" .= c) : fields))

prelude :: B.ByteString
prelude =
  "local handlers = { start = {}, progress = {}, pause = {}, resume = {}, ['end'] = {}, select = {}, open = {},\n\
  \  track = {}, speed = {}, volume = {}, chapter = {}, launch = {}, quit = {}, subtitle = {} }\n\
  \local timers, last = {}, 0\n\
  \local start, store_get, store_set, store_all = __timer, __store_get, __store_set, __store_all\n\
  \local function timer(seconds, fn, again)\n\
  \  if type(seconds) ~= 'number' or type(fn) ~= 'function' then error('a timer takes seconds and a function', 3) end\n\
  \  last = last + 1\n\
  \  timers[last] = { fn = fn, again = again and seconds }\n\
  \  start(seconds, last)\n\
  \  return last\n\
  \end\n\
  \lazyfin = {\n\
  \  api = 0,\n\
  \  pid = __pid,\n\
  \  notify = __notify,\n\
  \  now = __now,\n\
  \  player = { pause = __pause, seek = __seek, seek_by = __seek_by, stop = __stop, speed = __speed,\n\
  \    volume = __volume, toggle_mute = __toggle_mute, chapter_by = __chapter_by, audio = __audio,\n\
  \    subtitle = __subtitle, add_subtitle = __add_subtitle },\n\
  \  json = { encode = __encode, decode = __decode },\n\
  \  storage = { get = store_get, set = store_set, all = store_all },\n\
  \  after = function(seconds, fn) return timer(seconds, fn, false) end,\n\
  \  every = function(seconds, fn) return timer(seconds, fn, true) end,\n\
  \  cancel = function(id) timers[id] = nil end,\n\
  \  on = function(event, fn)\n\
  \    local list = handlers[event]\n\
  \    if not list then error('unknown event ' .. tostring(event), 2) end\n\
  \    list[#list + 1] = fn\n\
  \  end,\n\
  \}\n\
  \local ask = __ask\n\
  \local sock = __socket\n\
  \function lazyfin.socket(name)\n\
  \  local ok, why = sock('open', name)\n\
  \  if not ok then return nil, why end\n\
  \  return {\n\
  \    send = function(bytes) local ok, why = sock('send', name, bytes) return ok and true, why end,\n\
  \    receive = function(count) return sock('receive', name, count) end,\n\
  \    close = function() sock('close', name) end,\n\
  \  }\n\
  \end\n\
  \function lazyfin.player.state() return ask('state') end\n\
  \function lazyfin.player.clip(start, stop) return ask('clip:' .. tostring(start) .. ':' .. tostring(stop)) end\n\
  \function lazyfin.player.screenshot(at) return ask(at and 'screenshot:' .. tostring(at) or 'screenshot') end\n\
  \local function about(verb) return function(x) return ask(verb .. ':' .. tostring(x)) end end\n\
  \local function plain(verb) return function() return ask(verb) end end\n\
  \local function flag(yes, no) return function(id, on) return ask((on and yes or no) .. ':' .. tostring(id)) end end\n\
  \local theme, __e = __theme, __encode\n\
  \function lazyfin.theme(name, colours) theme(assert(__e({ name = name, colours = colours }))) end\n\
  \lazyfin.play = about('play')\n\
  \lazyfin.player.next, lazyfin.player.previous = plain('next'), plain('previous')\n\
  \lazyfin.queue = { add = about('queue_add'), play_next = about('play_next'), list = plain('queue') }\n\
  \lazyfin.library = { search = about('search'), children = about('children'), item = about('item'),\n\
  \  resume = plain('resume'), next_up = plain('next_up'), latest = plain('latest'), libraries = plain('libraries'),\n\
  \  set_watched = flag('watched', 'unwatched'), set_favorite = flag('favorite', 'unfavorite') }\n\
  \function lazyfin.secret(name) return ask('secret:' .. tostring(name)) end\n\
  \local ui, encode, offer, moving = __ui, __encode, __register, __moving\n\
  \local lists, prompts, commands, asked = {}, {}, {}, 0\n\
  \local function show(id)\n\
  \  local l = lists[id]\n\
  \  local items = l.spec.items\n\
  \  if type(items) == 'function' then items = items() end\n\
  \  l.items = items or {}\n\
  \  local rows, keys = {}, {}\n\
  \  for i, item in ipairs(l.items) do\n\
  \    local row = item\n\
  \    if l.spec.show then row = l.spec.show(item) end\n\
  \    if type(row) ~= 'table' then row = { title = row } end\n\
  \    rows[i] = { tostring(row.title), tostring(row.detail or ''), row.poster and tostring(row.poster) }\n\
  \  end\n\
  \  if #rows == 0 then return lazyfin.notify(l.title .. ': nothing there') end\n\
  \  for key, action in pairs(l.spec.actions or {}) do keys[#keys + 1] = { key, action[1] } end\n\
  \  if #keys == 0 then keys = nil end\n\
  \  ui(encode({ list = id, title = l.title, rows = rows, keys = keys }))\n\
  \end\n\
  \function lazyfin.list(title, spec)\n\
  \  asked = asked + 1\n\
  \  lists = { [asked] = { title = tostring(title), spec = spec } }\n\
  \  show(asked)\n\
  \end\n\
  \function lazyfin.prompt(label, done, options)\n\
  \  asked = asked + 1\n\
  \  prompts = { [asked] = done }\n\
  \  ui(encode({ prompt = asked, label = tostring(label), secret = options and options.secret or false }))\n\
  \end\n\
  \function lazyfin.confirm(question, done)\n\
  \  lazyfin.list(question, { items = { 'Yes', 'No' }, open = function(answer) done(answer == 'Yes') end })\n\
  \end\n\
  \local put, overlays, picks = __overlay, 0, {}\n\
  \function lazyfin.overlay(spec)\n\
  \  overlays = overlays + 1\n\
  \  local id, live = overlays, true\n\
  \  local function set(s)\n\
  \    if type(s) ~= 'table' then error('an overlay is a table', 3) end\n\
  \    if s.select ~= nil and type(s.select) ~= 'function' then error('select takes a function', 3) end\n\
  \    picks[id] = s.select\n\
  \    put(assert(encode({ id = id, text = s.text and tostring(s.text), poster = s.poster, height = s.height, at = s.at,\n\
  \      select = s.select ~= nil })))\n\
  \  end\n\
  \  set(spec)\n\
  \  return {\n\
  \    update = function(_, s) if live then set(s) end end,\n\
  \    remove = function() live, picks[id] = false, nil put(encode({ id = id })) end,\n\
  \  }\n\
  \end\n\
  \function lazyfin.command(name, fn, key)\n\
  \  commands[name] = fn\n\
  \  offer(name, key)\n\
  \end\n\
  \local offer_filter, filtered = __filter, __filtered\n\
  \local filters = { ['subtitle.line'] = {}, ['item.name'] = {} }\n\
  \function lazyfin.filter(what, fn)\n\
  \  if not filters[what] then error('unknown filter ' .. tostring(what), 2) end\n\
  \  if type(fn) ~= 'function' then error('a filter takes a function', 2) end\n\
  \  filters[what][#filters[what] + 1] = fn\n\
  \  offer_filter(what)\n\
  \end\n\
  \local offer_action, item_commands = __item_command, {}\n\
  \function lazyfin.item_command(name, fn, kinds)\n\
  \  item_commands[name] = fn\n\
  \  if kinds and #kinds == 0 then kinds = nil end\n\
  \  offer_action(assert(encode({ label = name, kinds = kinds })))\n\
  \end\n\
  \function __emit(event, data)\n\
  \  if event == 'action' then\n\
  \    if item_commands[data.label] then return item_commands[data.label](data.item) end\n\
  \    return\n\
  \  end\n\
  \  if event == 'filter' and data.items then\n\
  \    local names = {}\n\
  \    for i, item in ipairs(data.items) do\n\
  \      for _, fn in ipairs(filters['item.name']) do\n\
  \        local out = fn(item)\n\
  \        if type(out) == 'string' and out ~= '' then item.name = out end\n\
  \      end\n\
  \      names[i] = item.name\n\
  \    end\n\
  \    return filtered(data.id, encode(names))\n\
  \  end\n\
  \  if event == 'filter' then\n\
  \    local text = data.line.text\n\
  \    for _, fn in ipairs(filters['subtitle.line']) do\n\
  \      local out = fn({ text = text, start = data.line.start, ['end'] = data.line['end'] })\n\
  \      if type(out) == 'table' then out = out.text end\n\
  \      if type(out) == 'string' then text = out end\n\
  \    end\n\
  \    return filtered(data.id, text)\n\
  \  end\n\
  \  if event == 'picked' then\n\
  \    if picks[data.id] then return picks[data.id](data.text, data.first, data.last) end\n\
  \    return\n\
  \  end\n\
  \  if event == 'command' then\n\
  \    if commands[data.name] then return commands[data.name]() end\n\
  \    return\n\
  \  elseif event == 'typed' then\n\
  \    local done = prompts[data.id]\n\
  \    prompts[data.id] = nil\n\
  \    if done then return done(data.text) end\n\
  \    return\n\
  \  elseif event == 'chose' then\n\
  \    local l = lists[data.id]\n\
  \    if not l then return end\n\
  \    local item = l.items[data.index]\n\
  \    if not data.key then\n\
  \      if l.spec.open then return l.spec.open(item) end\n\
  \      return\n\
  \    end\n\
  \    l.spec.actions[data.key][2](item)\n\
  \    if lists[data.id] then show(data.id) end\n\
  \    return\n\
  \  end\n\
  \  if event == 'timer' then\n\
  \    local t = timers[data.id]\n\
  \    if not t then return end\n\
  \    if t.again then start(t.again, data.id) else timers[data.id] = nil end\n\
  \    return t.fn()\n\
  \  end\n\
  \  for _, fn in ipairs(handlers[event] or {}) do fn(data) end\n\
  \end\n\
  \__notify, __pause, __seek, __seek_by, __stop, __now, __ask = nil\n\
  \__speed, __volume, __toggle_mute, __chapter_by, __audio, __subtitle, __add_subtitle, __encode, __decode = nil\n\
  \__timer, __store_get, __store_set, __store_all, __ui, __register, __theme, __moving, __filter, __filtered, __overlay, __item_command = nil\n\
  \__socket, __pid = nil\n"
  <> webPrelude
