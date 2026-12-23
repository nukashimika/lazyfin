module PluginSpec (spec) where

import Control.Concurrent
import Control.Exception (bracket, finally)
import Data.List (sort)
import Data.Text (Text)
import qualified Data.Text as T
import System.Directory
import System.FilePath ((</>))
import System.Posix.Temp (mkdtemp)
import System.Timeout (timeout)
import Test.Hspec

import Core.Types
import Plugin

request :: PlayRequest
request = PlayRequest "http://unused" (Secret "") 5 "A film" [] DirectPlay [] Nothing Nothing 1 False 0

-- | Play through the given scripts: emit events, and wait for what comes back.
playing :: [(FilePath, String)] -> ((PlayerEvent -> IO ()) -> IO Text -> IO PlayerCommand -> IO a) -> IO a
playing scripts body =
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
    body emit (next said) (next told) `finally` closePlugins host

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
