{- | Experimental Lua plugins (api 0); see docs/PLUGINS.md. Expect it to change.

Each plugin is a process of its own ('pluginProcess', this same program), so one
that hangs or crashes is killed without touching anything else, and it never
holds the Jellyfin token. The two talk in lines of JSON over its stdin and
stdout: an event goes in, any number of calls come back, then @done@.

A plugin sees playback by wrapping 'StartPlayer', so the interface knows nothing
of it.
-}
module Plugin (Host, loadPlugins, closePlugins, hookPlayer, onNotice, pluginProcess) where

import Control.Concurrent
import Control.Exception
import Control.Monad
import Data.Aeson
import qualified Data.Aeson.Key as Key
import qualified Data.Aeson.KeyMap as KeyMap
import Data.Aeson.Types (Pair, parseMaybe)
import qualified Data.ByteString as B
import qualified Data.ByteString.Char8 as B8
import qualified Data.ByteString.Lazy as BL
import Data.Char (isControl)
import Data.Foldable (for_)
import Data.IORef
import Data.List (sort)
import Data.Text (Text)
import qualified Data.Text as T
import Data.Text.Encoding (decodeUtf8Lenient, encodeUtf8)
import qualified HsLua.Core as Lua
import System.Directory (doesDirectoryExist, listDirectory)
import System.Exit (ExitCode (ExitFailure))
import System.FilePath (takeBaseName, takeExtension, (</>))
import System.IO
import System.Posix.Process (exitImmediately)
import System.Posix.Signals (sigKILL, signalProcess)
import System.Process
import System.Timeout (timeout)

import Core.Types

-- | Microseconds a plugin may take over one event before it is killed.
limit :: Int
limit = 2000000

data Host = Host
  { queues :: [Chan Value] -- ^ one per plugin
  , children :: IORef [ProcessHandle]
  , current :: IORef (Maybe Player)
  , notices :: IORef (Either [Text] (Text -> IO ())) -- ^ waiting until someone shows them
  }

{- | Start every @*.lua@ in the directory: putting a file there is what turns it
on. @program@ and @args@ run 'pluginProcess' on the file named after them.
-}
loadPlugins :: FilePath -> [String] -> FilePath -> IO Host
loadPlugins program args dir = do
  present <- doesDirectoryExist dir
  files <- if present then sort . filter ((== ".lua") . takeExtension) <$> listDirectory dir else pure []
  host <- Host [] <$> newIORef [] <*> newIORef Nothing <*> newIORef (Left [])
  running <- forM files $ \file -> do
    queue <- newChan
    void . forkIO $ serve host (T.pack (takeBaseName file)) program (args ++ [dir </> file]) queue
    pure queue
  pure host{queues = running}

closePlugins :: Host -> IO ()
closePlugins host = readIORef (children host) >>= mapM_ kill

kill :: ProcessHandle -> IO ()
kill child = getPid child >>= mapM_ (\pid -> void (try (signalProcess sigKILL pid) :: IO (Either IOException ())))

-- | One plugin's life: start it, hand it events one at a time, drop it when it fails.
serve :: Host -> Text -> FilePath -> [String] -> Chan Value -> IO ()
serve host name program args queue =
  try live >>= \case
    Left (e :: IOException) -> off (T.pack (show e))
    Right () -> pure ()
  where
    off why = notify host ("Plugin " <> name <> " is off: " <> why)
    live = withFile "/dev/null" WriteMode $ \nowhere -> do
      (Just to, Just from, _, child) <-
        createProcess
          (proc program args)
            {std_in = CreatePipe, std_out = CreatePipe, std_err = UseHandle nowhere, close_fds = True}
      atomicModifyIORef' (children host) ((,()) . (child :))
      let -- Its answers to the last thing sent; False when it is finished with.
          answers = do
            line <- B8.hGetLine from
            case decodeStrict line of
              Just said
                | KeyMap.member "done" said -> pure True
                | Just why <- field said "error" -> False <$ off why
                | otherwise -> obey said >> answers
              Nothing -> False <$ off "it made no sense"
          heard =
            timeout limit (try answers) >>= \case
              Nothing -> False <$ off "took too long"
              Just (Left (_ :: IOException)) -> False <$ off "it stopped"
              Just (Right going) -> pure going
          events = do
            event <- readChan queue
            B.hPut to (BL.toStrict (encode event) <> "\n") >> hFlush to
            going <- heard
            when going events
      (heard >>= \ready -> when ready events)
        `finally` (kill child >> waitForProcess child >> (try (hClose to) :: IO (Either IOException ())))
    field :: (FromJSON a) => Object -> Key.Key -> Maybe a
    field said key = KeyMap.lookup key said >>= parseMaybe parseJSON
    obey said = do
      for_ (field said "notify") (notify host)
      let command = case field said "command" :: Maybe Text of
            Just "pause" -> SetPaused <$> field said "value"
            Just "seek" -> SeekTo <$> field said "value"
            Just "seek_by" -> SeekBy <$> field said "value"
            Just "stop" -> Just Quit
            _ -> Nothing
      for_ command $ \c -> readIORef (current host) >>= mapM_ (\p -> playerCommand p c)

-- | Where plugin messages go. Those from before now are delivered at once.
onNotice :: Host -> (Text -> IO ()) -> IO ()
onNotice host shown = atomicModifyIORef' (notices host) (Right shown,) >>= either (mapM_ shown . reverse) (\_ -> pure ())

notify :: Host -> Text -> IO ()
notify host raw = do
  -- It ends up on the terminal: no escape sequences, and one line's worth.
  let message = T.take 200 (T.filter (not . isControl) raw)
  now <- atomicModifyIORef' (notices host) $ \case
    Left kept -> (Left (take 8 (message : kept)), Nothing)
    Right shown -> (Right shown, Just shown)
  mapM_ ($ message) now

-- | Tell the plugins about everything this player plays, and let them steer it.
hookPlayer :: Host -> StartPlayer -> StartPlayer
hookPlayer host start request emit
  | null (queues host) = start request emit
  | otherwise = do
      -- Position, and pause, as last reported: at most one "progress" a second.
      seen <- newIORef (playStart request, False, Nothing :: Maybe Double)
      let send :: Text -> [Pair] -> IO ()
          send event fields =
            let message = object ["event" .= event, "data" .= object (("title" .= playTitle request) : fields)]
             in mapM_ (`writeChan` message) (queues host)
          watched event = do
            case event of
              Status s -> do
                (_, wasPaused, told) <- readIORef seen
                let at = statusPosition s
                    paused = statusPaused s
                    fields = ["position" .= at, "paused" .= paused] ++ ["duration" .= d | Just d <- [statusDuration s]]
                    due = maybe True ((>= 1) . abs . subtract at) told
                when (paused /= wasPaused) $ send (if paused then "pause" else "resume") fields
                when due $ send "progress" fields
                writeIORef seen (at, paused, if due then Just at else told)
              Ended reason -> do
                (at, _, _) <- readIORef seen
                writeIORef (current host) Nothing
                send "end" ["position" .= at, "reason" .= word reason]
              AudioMissing _ -> pure ()
            emit event
          word :: EndReason -> Text
          word = \case
            Finished -> "finished"
            Stopped -> "stopped"
            Failed _ -> "failed"
      player <- start request watched
      writeIORef (current host) (Just player)
      send "start" ["position" .= playStart request, "audio_only" .= playAudioOnly request]
      pure player

-- * Inside the plugin's process

type L = Lua.LuaE Lua.Exception

tell :: [Pair] -> IO ()
tell fields = B8.putStrLn (BL.toStrict (encode (object fields))) >> hFlush stdout

{- | Run one plugin file: load it, then an event a line from stdin until it closes.
It ends itself when it takes too long, so that none is left spinning if Lazyfin
dies first. That needs the threaded runtime.
-}
pluginProcess :: FilePath -> IO ()
pluginProcess file = do
  -- Which piece of work is running; 0: none.
  running <- newIORef (0 :: Int)
  count <- newIORef 0
  void . forkIO . forever $ do
    before <- readIORef running
    threadDelay (limit + 500000)
    now <- readIORef running
    when (before /= 0 && before == now) $ exitImmediately (ExitFailure 1)
  l <- Lua.newstate
  let guarded act = do
        atomicModifyIORef' count (\n -> (n + 1, n + 1)) >>= writeIORef running
        outcome <- try (Lua.runWith l act)
        writeIORef running 0
        case outcome of
          Left (e :: SomeException) -> tell ["error" .= T.take 200 (T.pack (displayException e))] >> pure False
          Right () -> tell ["done" .= True] >> pure True
      serveEvents = do
        closed <- isEOF
        unless closed $ do
          line <- B8.getLine
          going <- guarded (for_ (decodeStrict line) dispatch)
          when going serveEvents
  loaded <- guarded $ do
    setUp
    run prelude "api"
    Lua.liftIO (B.readFile file) >>= \code -> run code (encodeUtf8 (T.pack (takeBaseName file)))
  when loaded serveEvents
  where
    dispatch :: Object -> L ()
    dispatch message = for_ (KeyMap.lookup "event" message) $ \event -> do
      _ <- Lua.getglobal "__emit"
      push event
      push (maybe Null id (KeyMap.lookup "data" message))
      call 2

push :: Value -> L ()
push = \case
  String t -> Lua.pushstring (encodeUtf8 t)
  Number n -> Lua.pushnumber (realToFrac n)
  Bool b -> Lua.pushboolean b
  Object fields -> do
    Lua.newtable
    for_ (KeyMap.toList fields) $ \(key, value) ->
      push value >> Lua.setfield (-2) (Lua.Name (encodeUtf8 (Key.toText key)))
  _ -> Lua.pushnil

-- | Compile and run a chunk.
run :: B.ByteString -> B.ByteString -> L ()
run code chunk = do
  status <- Lua.loadbuffer code (Lua.Name chunk)
  unless (status == Lua.OK) Lua.throwErrorAsException
  call 0

call :: Lua.NumArgs -> L ()
call n = Lua.pcall n 0 Nothing >>= \status -> unless (status == Lua.OK) Lua.throwErrorAsException

-- | The base libraries, less what reaches outside, and the calls into Lazyfin.
setUp :: L ()
setUp = do
  Lua.openbase
  -- These only push their table: naming it is up to us.
  for_ [("string", Lua.openstring), ("table", Lua.opentable), ("math", Lua.openmath)] $ \(n, open) -> open >> Lua.setglobal n
  -- openbase leaves these; print would break the line protocol.
  for_ ["dofile", "loadfile", "load", "require", "print", "warn"] $ \gone -> Lua.pushnil >> Lua.setglobal gone
  register "__notify" $ do
    message <- Lua.tostring 1
    for_ message $ \m -> Lua.liftIO (tell ["notify" .= decodeUtf8Lenient (B.take 1000 m)])
  register "__pause" $ Lua.toboolean 1 >>= \paused -> command "pause" ["value" .= paused]
  register "__seek" $ number "seek"
  register "__seek_by" $ number "seek_by"
  register "__stop" $ command "stop" []
  where
    register :: Lua.Name -> L () -> L ()
    register n f = Lua.pushHaskellFunction (0 <$ f) >> Lua.setglobal n
    number :: Text -> L ()
    number c = Lua.tonumber 1 >>= mapM_ (\n -> command c ["value" .= (realToFrac n :: Double)])
    command :: Text -> [Pair] -> L ()
    command c fields = Lua.liftIO (tell (("command" .= c) : fields))

prelude :: B.ByteString
prelude =
  "local handlers = { start = {}, progress = {}, pause = {}, resume = {}, ['end'] = {} }\n\
  \lazyfin = {\n\
  \  api = 0,\n\
  \  notify = __notify,\n\
  \  player = { pause = __pause, seek = __seek, seek_by = __seek_by, stop = __stop },\n\
  \  on = function(event, fn)\n\
  \    local list = handlers[event]\n\
  \    if not list then error('unknown event ' .. tostring(event), 2) end\n\
  \    list[#list + 1] = fn\n\
  \  end,\n\
  \}\n\
  \function __emit(event, data)\n\
  \  for _, fn in ipairs(handlers[event] or {}) do fn(data) end\n\
  \end\n\
  \__notify, __pause, __seek, __seek_by, __stop = nil\n"
