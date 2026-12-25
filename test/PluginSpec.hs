module PluginSpec (spec) where

import Control.Concurrent
import Control.Exception (IOException, bracket, finally, handle)
import Control.Monad (forever, replicateM)
import qualified Data.ByteString as B
import Data.Bits ((.&.))
import Data.List (sort)
import Data.Maybe (listToMaybe)
import Data.Text (Text)
import qualified Data.Text as T
import Data.Text.Encoding (decodeUtf8)
import Network.Socket (Family (AF_UNIX), SockAddr (SockAddrUnix), SocketType (Stream), accept, bind, close, defaultProtocol, socket)
import qualified Network.Socket as Net
import Network.Socket.ByteString (recv, sendAll)
import System.Directory
import System.Environment (lookupEnv, setEnv, unsetEnv)
import System.Exit (ExitCode (ExitSuccess))
import System.FilePath ((</>))
import System.IO
import System.Process hiding (runCommand)
import System.Posix.Files (fileMode, getFileStatus)
import System.Posix.Temp (mkdtemp)
import System.Timeout (timeout)
import Test.Hspec

import Core.Types
import Jellyfin.Mock (mockBackend)
import Plugin

request :: PlayRequest
request = PlayRequest "http://unused" (Secret "") 5 "A film" [] DirectPlay [] Nothing Nothing 1 False 0

-- | Play through the given scripts: emit events, and wait for what comes back.
playing :: [(FilePath, String)] -> ((PlayerEvent -> IO ()) -> IO Text -> IO PlayerCommand -> IO a) -> IO a
playing scripts body = hosting scripts (\_ -> body)

hosting :: [(FilePath, String)] -> (Host -> (PlayerEvent -> IO ()) -> IO Text -> IO PlayerCommand -> IO a) -> IO a
hosting scripts body =
  bracket (mkdtemp "/tmp/lazyfin-plugins-") removeDirectoryRecursive $ \dir -> do
    mapM_ (\(f, s) -> writeFile (dir </> f) s) scripts
    program <- findExecutable "lazyfin" >>= maybe (fail "lazyfin is not built") pure
    host <- loadPlugins program ["--plugin-host"] dir
    said <- newChan
    told <- newChan
    onNotice host (writeChan said)
    events <- newEmptyMVar
    let fake _ emit = do
          putMVar events emit
          pure (Player (writeChan told) (pure ()))
    _ <- hookPlayer host fake request (\_ -> pure ())
    emit <- takeMVar events
    let next chan = timeout 5000000 (readChan chan) >>= maybe (fail "nothing came") pure
    body host emit (next said) (next told) `finally` closePlugins host

status :: Double -> Bool -> PlayerEvent
status at paused = Status (PlayerStatus at (Just 100) paused [] 1 100 Nothing)

spec :: Spec
spec = describe "plugins" $ do
  it "are told about playback and can steer it" $ do
    let script =
          "lazyfin.on('start', function(e) lazyfin.notify(e.title .. ' from ' .. math.floor(e.position)) end)\n\
          \lazyfin.on('pause', function() lazyfin.player.seek(42) end)\n\
          \lazyfin.on('end', function(e) lazyfin.notify(e.reason .. ' at ' .. math.floor(e.position)) end)\n"
    playing [("a.lua", script)] $ \emit said told -> do
      said `shouldReturn` "A film from 5"
      mapM_ emit [status 6 False, status 7 True]
      told `shouldReturn` SeekTo 42
      emit (Ended Stopped)
      said `shouldReturn` "stopped at 7"

  it "can control speed, volume, tracks and chapters" $ do
    let script =
          "lazyfin.on('start', function()\n\
          \  local p = lazyfin.player\n\
          \  p.speed(1.5) p.volume(30) p.toggle_mute() p.audio(2) p.audio('x') p.subtitle(nil) p.chapter_by(-1) p.add_subtitle() p.add_subtitle('text', 'Mine', 'eng')\n\
          \end)\n"
    playing [("a.lua", script)] (\_ _ told -> replicateM 7 told)
      `shouldReturn` [ SetSpeed 1.5, SetVolume 30, ToggleMute, SelectTrack AudioTrack (Just 2)
                     , SelectTrack SubtitleTrack Nothing, ChapterStep (-1), AddSubtitle "text" "Mine" "eng"
                     ]

  it "are told when the track, speed, volume or chapter changes" $ do
    let script =
          "lazyfin.on('track', function(e) lazyfin.notify('track ' .. e.audio .. ' ' .. tostring(e.subtitle)) end)\n\
          \lazyfin.on('speed', function(e) lazyfin.notify('speed ' .. e.speed) end)\n\
          \lazyfin.on('volume', function(e) lazyfin.notify('volume ' .. e.volume) end)\n\
          \lazyfin.on('chapter', function(e) lazyfin.notify('chapter ' .. e.chapter) end)\n"
        audio i = [Track i AudioTrack "" True Nothing]
    playing [("a.lua", script)] $ \emit said _ -> do
      emit (Status (PlayerStatus 1 Nothing False (audio 1) 1 100 (Just 0)))
      emit (Status (PlayerStatus 2 Nothing False (audio 2) 1.5 40 (Just 1)))
      replicateM 4 said `shouldReturn` ["track 2 nil", "speed 1.5", "volume 40", "chapter 2"]

  it "hear Lazyfin start and quit, without holding it up" $ do
    let script =
          "lazyfin.on('launch', function() lazyfin.notify('launch') end)\n\
          \lazyfin.on('end', function(e) lazyfin.notify(e.reason) end)\n\
          \lazyfin.on('quit', function() lazyfin.notify('quit') end)\n"
        stuck = "lazyfin.on('quit', function() while true do end end)"
    hosting [("a.lua", script), ("b.lua", stuck)] $ \host emit said _ -> do
      said `shouldReturn` "launch"
      -- As quitting during playback goes: the player ends, then the plugins close.
      emit (Ended Stopped)
      timeout 3000000 (closePlugins host) `shouldReturn` Just ()
      replicateM 2 said `shouldReturn` ["stopped", "quit"]

  it "can encode and decode JSON" $ do
    let script =
          "local j = lazyfin.json\n\
          \local v = j.decode('{\"a\":[1,2.5,true,\"x\"]}')\n\
          \lazyfin.notify(j.encode(v))\n\
          \local loop = {} loop.loop = loop\n\
          \lazyfin.notify(tostring(j.decode('{') or j.encode(loop) or j.encode({string.len}) or j.encode({1, a = 2})))\n"
    playing [("a.lua", script)] (\_ said _ -> replicateM 2 said)
      `shouldReturn` ["{\"a\":[1,2.5,true,\"x\"]}", "nil"]

  it "have the string, table and math libraries" $ do
    let script = "lazyfin.notify(table.concat({string.upper('a'), ('b'):rep(2), math.floor(1.5)}))"
    playing [("a.lua", script)] (\_ said _ -> said) `shouldReturn` "Abb1"

  it "cannot reach files, processes or the screen" $ do
    let script = "lazyfin.notify(tostring(io or os or require or load or dofile or loadfile or print or __notify))"
    playing [("a.lua", script)] (\_ said _ -> said) `shouldReturn` "nil"

  it "are switched off alone when they fail, hang or hide the hang in pcall" $ do
    said <-
      playing
        [ ("a.lua", "lazyfin.on('nothing', print)")
        , ("b.lua", "while true do pcall(function() while true do end end) end")
        , ("c.lua", "lazyfin.on('start', function() lazyfin.notify('\\27[2Jstill here') end)")
        , ("d.lua", "lazyfin.on('start', function() local s = string.rep('a', 5000) s:find(string.rep('.-', 8) .. 'b') end)")
        ]
        (\_ said _ -> sequence [said, said, said, said])
    sort (map (T.takeWhile (/= ':')) said)
      `shouldBe` ["Plugin a is off", "Plugin b is off", "Plugin d is off", "[2Jstill here"]

  it "are told what is playing and by whom, and can ask for it" $ do
    mock <- mockBackend
    item <- resumeItems mock >>= either (fail . show) (maybe (fail "no items") pure . listToMaybe)
    let script =
          "lazyfin.on('start', function(e) lazyfin.notify(e.user .. ' ' .. e.id .. ' ' .. e.kind) end)\n\
          \lazyfin.on('pause', function()\n\
          \  local now = lazyfin.player.state()\n\
          \  lazyfin.notify(now.name .. ' ' .. math.floor(now.position) .. ' ' .. now.volume)\n\
          \end)\n"
        ItemId ident = itemId item
        backend host =
          hookBackend host mock
            { savedAccount = pure (Just (Account "server" "alice"))
            , preparePlayback = \_ _ -> pure (Right (request, error "nothing is reported"))
            }
    bracket (mkdtemp "/tmp/lazyfin-plugins-") removeDirectoryRecursive $ \dir -> do
      writeFile (dir </> "a.lua") script
      program <- findExecutable "lazyfin" >>= maybe (fail "lazyfin is not built") pure
      host <- loadPlugins program ["--plugin-host"] dir
      said <- newChan
      onNotice host (writeChan said)
      events <- newEmptyMVar
      let fake _ emit = do
            putMVar events emit
            pure (Player (\_ -> pure ()) (pure ()))
          next = timeout 5000000 (readChan said) >>= maybe (fail "nothing came") pure
      flip finally (closePlugins host) $ do
        preparePlayback (backend host) item defaultOptions >>= either (fail . show) (\_ -> pure ())
        _ <- hookPlayer host fake request (\_ -> pure ())
        emit <- takeMVar events
        next >>= (`shouldBe` T.unwords ["alice", ident, T.toLower (T.pack (show (itemKind item)))])
        emit (status 7 True)
        next >>= (`shouldBe` T.unwords [itemName item, "7", "100"])

  it "are not timed while they wait for an answer" $
    bracket (mkdtemp "/tmp/lazyfin-plugins-") removeDirectoryRecursive $ \dir -> do
      writeFile (dir </> "a.lua") "lazyfin.on('start', function() local v, why = lazyfin.player.state() lazyfin.notify(why) end)"
      program <- findExecutable "lazyfin" >>= maybe (fail "lazyfin is not built") pure
      (Just to, Just from, _, child) <-
        createProcess (proc program ["--plugin-host", dir </> "a.lua"]){std_in = CreatePipe, std_out = CreatePipe}
      let next = timeout 8000000 (hGetLine from) >>= maybe (fail "nothing came") pure
          send line = hPutStrLn to line >> hFlush to
      next >>= (`shouldBe` "{\"done\":true}")
      send "{\"event\":\"start\",\"data\":{}}"
      next >>= (`shouldBe` "{\"ask\":\"state\"}")
      threadDelay 3500000
      send "{\"failure\":\"slow\"}"
      next >>= (`shouldBe` "{\"notify\":\"slow\"}")
      next >>= (`shouldBe` "{\"done\":true}")
      hClose to
      waitForProcess child >>= (`shouldBe` ExitSuccess)

  it "keep their own data from one run to the next" $
    bracket (mkdtemp "/tmp/lazyfin-data-") removeDirectoryRecursive $ \home -> do
      old <- lookupEnv "XDG_DATA_HOME"
      setEnv "XDG_DATA_HOME" home
      let script =
            "local s = lazyfin.storage\n\
            \lazyfin.on('launch', function()\n\
            \  local n = s.get('runs') or 0\n\
            \  s.set('runs', n + 1)\n\
            \  s.set('gone', { 1 }) s.set('gone', nil)\n\
            \  lazyfin.notify(n .. ' ' .. tostring(s.all().gone))\n\
            \end)\n"
          once said = playing [("a.lua", script)] (\_ notices _ -> notices `shouldReturn` said)
      flip finally (maybe (unsetEnv "XDG_DATA_HOME") (setEnv "XDG_DATA_HOME") old) $ do
        once "0 nil"
        once "1 nil"

  it "offer themes, which go when the plugin does" $ do
    let script =
          "lazyfin.theme('Nord', { text = { fg = '#d8dee9', bg = '#2e3440' }, accent = '#88c0d0', sel = { bg = '#88c0d0', bold = true } })\n\
          \lazyfin.theme('Bad', { accent = 'blue' })\n"
    hosting [("a.lua", script)] $ \host _ said _ -> do
      let hooks = interfaceHooks host
      said >>= (`shouldSatisfy` T.isInfixOf "#rrggbb")
      found <- listThemes hooks
      map themeName found `shouldBe` ["Nord"]
      (lookup "accent" . themePaints =<< listToMaybe found) `shouldBe` Just (Paint (Just (0x88, 0xc0, 0xd0)) Nothing False False)
      enablePlugin hooks "a" False
      listThemes hooks `shouldReturn` []

  it "bind free keys to commands, and say which they cannot have" $ do
    let script =
          "lazyfin.command('Mine', function() lazyfin.notify('ran') end, 'y')\n\
          \lazyfin.command('Theirs', function() end, 'q')\n"
    hosting [("a.lua", script)] $ \host _ said _ -> do
      let hooks = interfaceHooks host
      said >>= (`shouldSatisfy` T.isInfixOf "key q is Lazyfin's")
      threadDelay 500000
      commandKeys hooks `shouldReturn` [('y', "a", "Mine")]
      runCommand hooks "a" "Mine"
      said `shouldReturn` "ran"
      enablePlugin hooks "a" False
      commandKeys hooks `shouldReturn` []

  it "hear what is selected and opened" $ do
    mock <- mockBackend
    item <- resumeItems mock >>= either (fail . show) (maybe (fail "no items") pure . listToMaybe)
    let script =
          "lazyfin.on('select', function(e) lazyfin.notify('select ' .. e.id .. ' ' .. e.user) end)\n\
          \lazyfin.on('open', function(e) lazyfin.notify('open ' .. e.name) end)\n"
        ItemId ident = itemId item
    hosting [("a.lua", script)] $ \host _ said _ -> do
      itemSelected (interfaceHooks host) (Just (Account "server" "alice")) item
      itemOpened (interfaceHooks host) Nothing item
      replicateM 2 said `shouldReturn` ["select " <> ident <> " alice", "open " <> itemName item]

  it "can be disabled, which is remembered, and reloaded" $
    bracket (mkdtemp "/tmp/lazyfin-plugins-") removeDirectoryRecursive $ \dir -> do
      let script word = "lazyfin.on('launch', function() lazyfin.notify('" <> word <> "') end)"
      writeFile (dir </> "a.lua") (script "a")
      program <- findExecutable "lazyfin" >>= maybe (fail "lazyfin is not built") pure
      let load = do
            host <- loadPlugins program ["--plugin-host"] dir
            said <- newChan
            onNotice host (writeChan said)
            pure (host, interfaceHooks host, timeout 5000000 (readChan said) >>= maybe (fail "nothing came") pure)
          states hooks = map (\p -> (pluginName p, pluginState p)) <$> listPlugins hooks
      (host, hooks, next) <- load
      flip finally (closePlugins host) $ do
        next `shouldReturn` "a"
        enablePlugin hooks "a" False
        states hooks `shouldReturn` [("a", PluginOff)]
        writeFile (dir </> "b.lua") (script "b")
        reloadPlugins hooks
        next `shouldReturn` "b"
        states hooks `shouldReturn` [("a", PluginOff), ("b", PluginOn)]
      (again, hooks', next') <- load
      flip finally (closePlugins again) $ do
        next' `shouldReturn` "b"
        states hooks' `shouldReturn` [("a", PluginOff), ("b", PluginOn)]
        enablePlugin hooks' "a" True
        next' `shouldReturn` "a"

  it "get their own secrets only, kept private and never shown" $
    bracket (mkdtemp "/tmp/lazyfin-data-") removeDirectoryRecursive $ \home -> do
      old <- lookupEnv "XDG_DATA_HOME"
      setEnv "XDG_DATA_HOME" home
      let script =
            "lazyfin.on('open', function() lazyfin.notify(tostring(lazyfin.secret('key'))) end)\n\
            \lazyfin.on('select', function() error('bad ' .. lazyfin.secret('key')) end)\n"
      flip finally (maybe (unsetEnv "XDG_DATA_HOME") (setEnv "XDG_DATA_HOME") old) $ do
        mock <- mockBackend
        item <- resumeItems mock >>= either (fail . show) (maybe (fail "no items") pure . listToMaybe)
        hosting [("a.lua", script), ("b.lua", "lazyfin.on('open', function() lazyfin.notify('b ' .. tostring(lazyfin.secret('key'))) end)")] $
          \host _ said _ -> do
            let hooks = interfaceHooks host
                open = itemOpened hooks Nothing item
            open
            sort <$> replicateM 2 said `shouldReturn` ["b nil", "nil"]
            map pluginSecrets <$> listPlugins hooks `shouldReturn` [[("key", False)], [("key", False)]]
            setSecret hooks "a" "key" (Secret "hunter22") `shouldReturn` Right ()
            mode <- fileMode <$> getFileStatus (home </> "lazyfin/secrets/a.json")
            mode .&. 0o777 `shouldBe` 0o600
            open
            -- Even a plugin showing it is not let through.
            sort <$> replicateM 2 said `shouldReturn` ["b nil", "•••"]
            itemSelected hooks Nothing item
            failure <- said
            failure `shouldSatisfy` \m -> "•••" `T.isInfixOf` m && not ("hunter22" `T.isInfixOf` m)

  it "run timers once or repeatedly until cancelled" $ do
    let script =
          "local n, id = 0\n\
          \lazyfin.after(0.1, function() lazyfin.notify('after') end)\n\
          \id = lazyfin.every(0.3, function()\n\
          \  n = n + 1 lazyfin.notify('every ' .. n)\n\
          \  if n == 2 then lazyfin.cancel(id) lazyfin.after(0.6, function() lazyfin.notify('end ' .. n) end) end\n\
          \end)\n"
    playing [("a.lua", script)] (\_ said _ -> replicateM 4 said `shouldReturn` ["after", "every 1", "every 2", "end 2"])

  it "can search the library, mark items and play one" $ do
    mock <- mockBackend
    let script =
          "lazyfin.after(0.2, function()\n\
          \  local lib = lazyfin.library\n\
          \  local found = lib.search('quiet frontier')\n\
          \  local id = found[1].id\n\
          \  lib.set_favorite(id, true)\n\
          \  local nothing, why = lazyfin.play('nope')\n\
          \  local _, refused = lib.set_watched('../Users', true)\n\
          \  if refused ~= 'no such item' then return lazyfin.notify('took a path') end\n\
          \  lazyfin.notify(lib.item(id).name .. ' ' .. tostring(lib.item(id).favorite) .. ' ' .. tostring(why))\n\
          \  lazyfin.notify(#lib.libraries() > 0 and #lib.children(lib.libraries()[1].id) > 0 and 'listed' or 'empty')\n\
          \  lazyfin.play(id)\n\
          \end)\n"
    bracket (mkdtemp "/tmp/lazyfin-plugins-") removeDirectoryRecursive $ \dir -> do
      writeFile (dir </> "a.lua") script
      program <- findExecutable "lazyfin" >>= maybe (fail "lazyfin is not built") pure
      host <- loadPlugins program ["--plugin-host"] dir
      told <- newChan
      let next = timeout 5000000 (readChan told) >>= maybe (fail "nothing came") pure
      bracket (forkIO (listenRemote (hookBackend host mock) (writeChan told))) (\t -> killThread t >> closePlugins host) $ \_ -> do
        next >>= (`shouldBe` IncomingMessage "A Quiet Frontier true no such item")
        next >>= (`shouldBe` IncomingMessage "listed")
        next >>= \case
          IncomingPlay [item] -> itemName item `shouldBe` "A Quiet Frontier"
          other -> expectationFailure (show other)

  it "runs the example watchlist from an item's page to its list" $
    withExample "watchlist" $ \host next told -> do
      mock <- mockBackend
      item : _ <- either (fail . show) pure =<< resumeItems mock
      let hooks = interfaceHooks host
      [add] <- itemActions hooks
      (actionLabel add, actionKinds add) `shouldBe` ("Add to watchlist", ["movie", "episode"])
      commandKeys hooks `shouldReturn` [('W', "watchlist", "Watchlist")]
      runAction hooks add Nothing item
      next `shouldReturn` (itemName item <> " is on the watchlist")
      runCommand hooks "watchlist" "Watchlist"
      IncomingAsk _ ident (AskList _ [(title, _, art)] keys) <- told
      (title, art, keys) `shouldBe` (itemName item, Just (itemId item), [('d', "Remove")])
      chose hooks "watchlist" ident 0 Nothing
      told >>= \case
        IncomingPlay [played] -> itemId played `shouldBe` itemId item
        other -> expectationFailure (show other)
      chose hooks "watchlist" ident 0 (Just 'd')
      next `shouldReturn` "Watchlist: nothing there"

  it "runs the example sleep timer" $
    withExample "sleep" $ \host next told -> do
      let hooks = interfaceHooks host
      runCommand hooks "sleep" "Sleep timer"
      IncomingAsk _ ident (AskList _ rows _) <- told
      length rows `shouldBe` 6
      chose hooks "sleep" ident 0 Nothing
      next `shouldReturn` "Pausing in 15 minutes"
      runCommand hooks "sleep" "Sleep timer"
      IncomingAsk _ again (AskList _ ((_, note, _) : _) _) <- told
      note `shouldBe` "last"
      chose hooks "sleep" again 5 Nothing
      next `shouldReturn` "Sleep timer off"

  it "runs the example history plugin" $ do
    script <- readFile "examples/plugins/history.lua"
    bracket (mkdtemp "/tmp/lazyfin-plugins-") removeDirectoryRecursive $ \dir -> do
      writeFile (dir </> "history.lua") script
      createDirectory (dir </> "data")
      program <- findExecutable "lazyfin" >>= maybe (fail "lazyfin is not built") pure
      host <- loadPlugins program ["--plugin-host"] dir
      threadDelay 1000000
      states <- listPlugins (interfaceHooks host)
      closePlugins host
      map pluginState states `shouldBe` [PluginOn]

  it "puts overlays up, changes and removes them, and drops them with the plugin" $ do
    let script =
          "local a = lazyfin.overlay({ text = 'one', at = 'bottom-left' })\n\
          \local b = lazyfin.overlay({ poster = 'abc-1', height = 4 })\n\
          \lazyfin.on('start', function()\n\
          \  a:update({ text = 2 })\n\
          \  b:remove() b:update({ text = 'gone' })\n\
          \  lazyfin.overlay({ text = 'x', at = 'middle' })\n\
          \  lazyfin.overlay({ poster = '../Users' })\n\
          \  lazyfin.notify('done')\n\
          \end)\n"
    bracket (mkdtemp "/tmp/lazyfin-plugins-") removeDirectoryRecursive $ \dir -> do
      writeFile (dir </> "a.lua") script
      program <- findExecutable "lazyfin" >>= maybe (fail "lazyfin is not built") pure
      host <- loadPlugins program ["--plugin-host"] dir
      said <- newChan
      onNotice host (writeChan said)
      let hooks = interfaceHooks host
          next = timeout 5000000 (readChan said) >>= maybe (fail "nothing came") pure
      flip finally (closePlugins host) $ do
        threadDelay 500000
        listOverlays hooks
          `shouldReturn` [Overlay "one" Nothing 10 (GT, LT) Nothing, Overlay "" (Just (ItemId "abc-1")) 4 (LT, GT) Nothing]
        _ <- hookPlayer host (\_ _ -> pure (Player (\_ -> pure ()) (pure ()))) request (\_ -> pure ())
        replicateM 3 next
          `shouldReturn` ["Plugin a: no such place: middle", "Plugin a: no such item", "done"]
        listOverlays hooks `shouldReturn` [Overlay "2" Nothing 10 (LT, GT) Nothing]
        enablePlugin hooks "a" False
        listOverlays hooks `shouldReturn` []

  it "tells an overlay what was picked from it" $ do
    let script =
          "lazyfin.overlay({ text = 'two words', select = function(t, a, b) lazyfin.notify(t .. ' ' .. a .. '-' .. b) end })\n"
    bracket (mkdtemp "/tmp/lazyfin-plugins-") removeDirectoryRecursive $ \dir -> do
      writeFile (dir </> "a.lua") script
      program <- findExecutable "lazyfin" >>= maybe (fail "lazyfin is not built") pure
      host <- loadPlugins program ["--plugin-host"] dir
      said <- newChan
      onNotice host (writeChan said)
      let hooks = interfaceHooks host
      flip finally (closePlugins host) $ do
        threadDelay 500000
        [Overlay{overlaySelect = Just key}] <- listOverlays hooks
        key `shouldBe` ("a", 1)
        pickedText hooks key 0 1 "two words"
        timeout 5000000 (readChan said) `shouldReturn` Just "two words 1-2"

  it "offers a command that shows a list and a prompt" $ do
    mock <- mockBackend
    let script =
          "local rows = { 'one', 'two' }\n\
          \lazyfin.command('History', function()\n\
          \  lazyfin.list('History', {\n\
          \    items = function() return rows end,\n\
          \    show = function(x) return { title = x, detail = '!', poster = x == 'one' and 'abc1' or '../x' } end,\n\
          \    open = function(x) lazyfin.prompt('Note for ' .. x, function(t) lazyfin.notify(x .. ': ' .. t) end) end,\n\
          \    actions = { d = { 'Remove', function(x) table.remove(rows, 1) end } },\n\
          \  })\n\
          \end)\n"
    bracket (mkdtemp "/tmp/lazyfin-plugins-") removeDirectoryRecursive $ \dir -> do
      writeFile (dir </> "a.lua") script
      program <- findExecutable "lazyfin" >>= maybe (fail "lazyfin is not built") pure
      host <- loadPlugins program ["--plugin-host"] dir
      told <- newChan
      let next = timeout 5000000 (readChan told) >>= maybe (fail "nothing came") pure
          hooks = interfaceHooks host
      bracket (forkIO (listenRemote (hookBackend host mock) (writeChan told))) (\t -> killThread t >> closePlugins host) $ \_ -> do
        threadDelay 500000
        map pluginCommands <$> listPlugins hooks >>= (`shouldBe` [["History"]])
        runCommand hooks "a" "History"
        IncomingAsk "a" ident (AskList _ rows keys) <- next
        (rows, keys) `shouldBe` ([("one", "!", Just (ItemId "abc1")), ("two", "!", Nothing)], [('d', "Remove")])
        chose hooks "a" ident 0 (Just 'd')
        next >>= (`shouldBe` IncomingAsk "a" ident (AskList "History" [("two", "!", Nothing)] [('d', "Remove")]))
        chose hooks "a" ident 0 Nothing
        IncomingAsk "a" number (AskText "Note for two" False) <- next
        typed hooks "a" number "good"
        next >>= (`shouldBe` IncomingMessage "two: good")

  it "shows playback on Discord through a socket, named in its file" $ do
    script <- readFile "examples/plugins/discord.lua"
    bracket (mkdtemp "/tmp/lazyfin-plugins-") removeDirectoryRecursive $ \dir ->
      withEnv "XDG_DATA_HOME" dir . withEnv "XDG_RUNTIME_DIR" dir $ do
        writeFile (dir </> "discord.lua") script
        frames <- newChan
        bracket (fakeDiscord (dir </> "discord-ipc-0") frames) killThread $ \_ -> do
          program <- findExecutable "lazyfin" >>= maybe (fail "lazyfin is not built") pure
          host <- loadPlugins program ["--plugin-host"] dir
          flip finally (closePlugins host) $ do
            let next = timeout 5000000 (readChan frames) >>= maybe (fail "nothing came") pure
            threadDelay 500000
            events <- newEmptyMVar
            _ <- hookPlayer host (\_ emit -> putMVar events emit >> pure (Player (\_ -> pure ()) (pure ()))) request (\_ -> pure ())
            emit <- takeMVar events
            next >>= (`shouldSatisfy` (\(op, body) -> op == 0 && "\"client_id\":\"1585529512928477204\"" `T.isInfixOf` body))
            next >>= (`shouldSatisfy` (\(op, body) -> op == 1 && "\"details\":\"A film\"" `T.isInfixOf` body))
            emit (status 6 True)
            threadDelay 4500000
            next >>= (`shouldSatisfy` (T.isInfixOf "\"state\":\"Paused\"" . snd))
            emit (Ended Stopped)
            next >>= (`shouldSatisfy` (not . T.isInfixOf "\"activity\"" . snd))

  it "makes the plugin folder when there is none" $
    bracket (mkdtemp "/tmp/lazyfin-plugins-") removeDirectoryRecursive $ \dir -> do
      host <- loadPlugins "unused" [] (dir </> "lazyfin/plugins")
      closePlugins host
      doesDirectoryExist (dir </> "lazyfin/plugins") `shouldReturn` True

  it "refuses a socket the file does not name" $ do
    let script =
          "-- socket: discord-ipc-0\n\
          \lazyfin.on('launch', function() lazyfin.notify(select(2, lazyfin.socket('other'))) end)\n"
    hosting [("a.lua", script)] (\_ _ said _ -> said)
      `shouldReturn` "this socket is not named by the plugin"

  it "has longer than two seconds where a large body is handled" $ do
    let script =
          "lazyfin.on('start', function()\n\
          \  lazyfin.json.decode('\"' .. string.rep('x', 32 * 1024 * 1024) .. '\"')\n\
          \  local from = lazyfin.now()\n\
          \  while lazyfin.now() < from + 3 do end\n\
          \  lazyfin.notify('still on')\n\
          \end)\n"
    playing [("a.lua", script)] (\_ said _ -> said) `shouldReturn` "still on"

  it "rewrites subtitle lines, and leaves them when a plugin cannot" $ do
    let line = SubtitleLine 1 3 "Hello [door] there"
        rewritten host = subtitleFilter host >>= traverse ($ line)
        upper = "lazyfin.filter('subtitle.line', function(l) return (l.text:gsub('there', 'THERE')) end)\n"
        strip = "lazyfin.filter('subtitle.line', function(l) l.text = l.text:gsub(' %[.-%]', '') return l end)\n"
        keep = "lazyfin.filter('subtitle.line', function() end)\n"
        broken = "lazyfin.filter('subtitle.line', function() error('no') end)\n"
        stuck = "lazyfin.filter('subtitle.line', function() while true do end end)\n"
        ready host = threadDelay 500000 >> rewritten host
    hosting [("a.lua", "")] (\host _ _ _ -> ready host) `shouldReturn` Nothing
    hosting [("a.lua", upper), ("b.lua", strip), ("c.lua", keep)] (\host _ _ _ -> ready host)
      `shouldReturn` Just "Hello THERE"
    hosting [("a.lua", broken), ("b.lua", strip)] (\host _ _ _ -> ready host) `shouldReturn` Just "Hello there"
    hosting [("a.lua", stuck)] (\host _ _ _ -> timeout 4000000 (ready host)) `shouldReturn` Just (Just (lineText line))

  it "are told the subtitle text on screen, and can ask for it" $ do
    let script =
          "lazyfin.on('subtitle', function(e)\n\
          \  local s = lazyfin.player.state()\n\
          \  lazyfin.notify(tostring(e.text) .. ' / ' .. tostring(s.subtitle_line))\n\
          \end)\n"
    playing [("a.lua", script)] $ \emit said _ -> do
      emit (SubtitleShown (Just (SubtitleLine 1 3 "Hello")))
      said `shouldReturn` "Hello / Hello"
      emit (status 2 False)
      emit (SubtitleShown Nothing)
      said `shouldReturn` "nil / nil"

  it "can see the queue, add to it and step through it" $ do
    mock <- mockBackend
    item : _ <- either (fail . show) pure =<< resumeItems mock
    let script =
          "lazyfin.after(0.5, function()\n\
          \  local queue = lazyfin.queue.list()\n\
          \  lazyfin.notify(queue.current .. ' of ' .. #queue.items .. ' ' .. queue.items[1].name)\n\
          \  lazyfin.queue.add(queue.items[1].id)\n\
          \  lazyfin.queue.play_next(queue.items[1].id)\n\
          \  lazyfin.player.next()\n\
          \  lazyfin.player.previous()\n\
          \end)\n"
    bracket (mkdtemp "/tmp/lazyfin-plugins-") removeDirectoryRecursive $ \dir -> do
      writeFile (dir </> "a.lua") script
      program <- findExecutable "lazyfin" >>= maybe (fail "lazyfin is not built") pure
      host <- loadPlugins program ["--plugin-host"] dir
      queueChanged (interfaceHooks host) [item] 0
      told <- newChan
      let next = timeout 5000000 (readChan told) >>= maybe (fail "nothing came") pure
      bracket (forkIO (listenRemote (hookBackend host mock) (writeChan told))) (\t -> killThread t >> closePlugins host) $ \_ -> do
        next >>= (`shouldBe` IncomingMessage ("1 of 1 " <> itemName item))
        replicateM 4 next >>= \got -> map stepName got `shouldBe` ["add", "next in queue", "next", "previous"]
  where
    stepName = \case
      IncomingQueue False _ -> "add" :: String
      IncomingQueue True _ -> "next in queue"
      IncomingNext -> "next"
      IncomingPrevious -> "previous"
      other -> show other

withEnv :: String -> String -> IO a -> IO a
withEnv key value act = do
  old <- lookupEnv key
  setEnv key value
  act `finally` maybe (unsetEnv key) (setEnv key) old

-- | Discord's side of its socket: every frame goes to the channel and is answered.
fakeDiscord :: FilePath -> Chan (Int, Text) -> IO ThreadId
fakeDiscord path frames = do
  server <- socket AF_UNIX Stream defaultProtocol
  bind server (SockAddrUnix path)
  Net.listen server 1
  forkIO . handle (\(_ :: IOException) -> pure ()) . (`finally` close server) $ do
    (client, _) <- accept server
    let exactly 0 = pure ""
        exactly n = do
          got <- recv client n
          if B.null got then ioError (userError "closed") else (got <>) <$> exactly (n - B.length got)
        word = B.foldr (\b n -> n * 256 + fromIntegral b) 0
    forever $ do
      header <- exactly 8
      body <- exactly (word (B.drop 4 header))
      writeChan frames (word (B.take 4 header), decodeUtf8 body)
      sendAll client (B.pack [1, 0, 0, 0, 2, 0, 0, 0] <> "{}")

-- | Load one of examples/plugins with its own data folder, signed in to the mock:
-- its notices, and what else it sends the interface.
withExample :: String -> (Host -> IO Text -> IO Incoming -> IO a) -> IO a
withExample which body = do
  script <- readFile ("examples/plugins/" <> which <> ".lua")
  mock <- mockBackend
  bracket (mkdtemp "/tmp/lazyfin-plugins-") removeDirectoryRecursive $ \dir -> do
    writeFile (dir </> (which <> ".lua")) script
    old <- lookupEnv "XDG_DATA_HOME"
    setEnv "XDG_DATA_HOME" dir
    flip finally (maybe (unsetEnv "XDG_DATA_HOME") (setEnv "XDG_DATA_HOME") old) $ do
      program <- findExecutable "lazyfin" >>= maybe (fail "lazyfin is not built") pure
      host <- loadPlugins program ["--plugin-host"] dir
      said <- newChan
      sent <- newChan
      let next chan = timeout 5000000 (readChan chan) >>= maybe (fail "nothing came") pure
          listen = listenRemote (hookBackend host mock) $ \case
            IncomingMessage t -> writeChan said t
            other -> writeChan sent other
      bracket (forkIO listen) (\t -> killThread t >> closePlugins host) $ \_ -> do
        threadDelay 500000
        body host (next said) (next sent)
