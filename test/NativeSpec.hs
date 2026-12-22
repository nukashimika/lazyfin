module NativeSpec (spec) where

import Control.Concurrent
import Control.Monad
import Data.ByteString qualified as BS
import Data.IORef
import Data.String (fromString)
import Data.Maybe (isJust)
import System.Directory (doesFileExist)
import System.Timeout (timeout)
import Test.Hspec

import Core.Types
import Playback.Native

request :: PlayRequest
request = PlayRequest "/nonexistent" (Secret "") 42 "t" [] DirectPlay [] Nothing Nothing 1 False

playing :: Snapshot
playing = Snapshot Playing 42 (Just 600) False 1 100 False 1

tracks :: [Track]
tracks = [Track 1 AudioTrack "eng" True (Just "eng"), Track 2 AudioTrack "jpn" False (Just "jpn")]

-- | An engine that records what it is told and reports what the test sets.
fake :: IORef Snapshot -> IORef [String] -> Engine
fake state calls =
  Engine
    { engineStatus = readIORef state,
      engineTracks = pure tracks,
      engineChapters = pure [0, 100, 200],
      engineSeek = \t r -> note ("seek " <> show t <> " " <> show r),
      enginePause = \b -> note ("pause " <> show b),
      engineSpeed = \x -> note ("speed " <> show x),
      engineVolume = \v -> note ("volume " <> show v),
      engineMute = \b -> note ("mute " <> show b),
      engineSelect = \_ i -> note ("select " <> show i),
      engineResize = \w h -> note ("resize " <> show (w, h)),
      engineNext = do
        -- Decided before the wait: a picture can be in flight when stop arrives.
        stopped <- elem "stop" <$> readIORef calls
        threadDelay 50000
        pure (if stopped then NoMore else Picture (Poster 2 1 (BS.replicate 6 0))),
      engineStop = note "stop",
      engineClose = note "close"
    }
  where
    note s = atomicModifyIORef' calls (\l -> (l <> [s], ()))

data Run = Run
  { set :: (Snapshot -> Snapshot) -> IO (),
    send :: PlayerCommand -> IO (),
    events :: IO [PlayerEvent],
    calls :: IO [String],
    wait :: IO ()
  }

start :: Maybe Sink -> Snapshot -> IO Run
start output initial = do
  state <- newIORef initial
  log_ <- newIORef []
  seen <- newIORef []
  player <- startEngine output (pure (Just (fake state log_))) request $ \e ->
    atomicModifyIORef' seen (\l -> (l <> [e], ()))
  let settle = threadDelay 250000
  settle
  pure
    Run
      { set = \f -> atomicModifyIORef' state (\s -> (f s, ())) >> settle,
        send = \c -> playerCommand player c >> settle,
        events = readIORef seen,
        calls = readIORef log_,
        wait = timeout 2000000 (playerWait player) >>= (`shouldSatisfy` isJust)
      }

positions :: [PlayerEvent] -> [Double]
positions es = [statusPosition s | Status s <- es]

spec :: Spec
spec = describe "Playback.Native" $ do
  it "says nothing about media that never played" $ do
    r <- start Nothing playing {snapPhase = Opening, snapPosition = 0}
    set r (\s -> s {snapPhase = Over (Failed "no such file")})
    wait r
    events r `shouldReturn` [Ended (Failed "no such file")]

  it "reports position once a second and the exact one at the end" $ do
    r <- start Nothing playing
    set r (\s -> s {snapPosition = 42.5})
    set r (\s -> s {snapPosition = 43.2})
    set r (\s -> s {snapPosition = 43.7})
    send r Quit
    wait r
    es <- events r
    positions es `shouldBe` [42, 43.2, 43.7]
    last es `shouldBe` Ended Stopped

  it "reports status for media over before it was ever polled" $ do
    r <- start Nothing playing {snapPhase = Over Finished, snapPosition = 600}
    wait r
    es <- events r
    positions es `shouldBe` [600]
    last es `shouldBe` Ended Finished

  it "shows 0 volume while muted and unmutes on a new volume" $ do
    r <- start Nothing playing {snapMuted = True}
    es <- events r
    [statusVolume s | Status s <- es] `shouldBe` [0]
    send r (SetVolume 130)
    send r Quit
    calls r >>= (`shouldSatisfy` (\c -> take 2 c == ["volume 100", "mute False"]))

  it "turns commands into engine calls" $ do
    r <- start Nothing playing
    mapM_ (send r) [TogglePause, SeekBy 10, SeekTo 5, SetSpeed 9, ToggleMute, ChapterStep 1, CycleAudio, CycleSubtitle, SelectTrack SubtitleTrack Nothing]
    send r Quit
    wait r
    calls r
      `shouldReturn` ["pause True", "seek 10.0 True", "seek 5.0 False", "speed 4.0", "mute True", "seek 100.0 False", "select 2", "select 0", "stop", "stop", "close"]

  it "draws pictures, and has stopped drawing before it closes the engine" $ do
    shown <- newIORef (0 :: Int)
    ended <- newEmptyMVar
    let output = Sink (pure (640, 360)) (\_ -> modifyIORef' shown (+ 1)) (readIORef shown >>= putMVar ended)
    r <- start (Just output) playing
    send r Quit
    wait r
    atEnd <- takeMVar ended
    atEnd `shouldSatisfy` (> 0)
    threadDelay 100000
    readIORef shown `shouldReturn` atEnd
    c <- calls r
    take 1 c `shouldBe` ["resize (640,360)"]
    last c `shouldBe` "close"

  -- The real engine on the fixtures of test/engine/fixtures.py, without a sound server.
  it "plays a file to the end, with pictures, tracks and an exact last position" $ fixture "tracks.mkv" $ \file -> do
    (pictures, es) <- real file 0 []
    pictures `shouldSatisfy` (> 0)
    last es `shouldBe` Ended Finished
    let statuses = [x | Status x <- es]
    positions es `shouldSatisfy` (\ps -> not (null ps) && all (>= 0) ps && maximum ps > 1)
    map statusDuration statuses `shouldSatisfy` all isJust
    let ids k = [trackId t | t <- statusTracks (last statuses), trackKind t == k]
    (ids AudioTrack, ids SubtitleTrack) `shouldSatisfy` (\(a, b) -> take 1 a == [1] && take 1 b == [1])

  it "never reports a position before the resume point, and obeys pause and seek" $ fixture "sync.mkv" $ \file -> do
    (_, es) <- real file 3 [TogglePause, SeekTo 1, SeekBy 2, Quit]
    take 1 (positions es) `shouldSatisfy` all (>= 3)
    [statusPaused x | Status x <- es] `shouldSatisfy` or
    last (positions es) `shouldSatisfy` (\p -> p > 2.9 && p < 3.1)
    last es `shouldBe` Ended Stopped

  it "plays without anywhere to draw" $ fixture "sync.mkv" $ \file -> do
    seen <- newIORef []
    player <- startNativeWith defaultNativeConfig {nullAudio = True} request {playUrl = fromString file, playStart = 0} (\e -> modifyIORef' seen (<> [e]))
    timeout 30000000 (playerWait player) >>= (`shouldSatisfy` isJust)
    last <$> readIORef seen `shouldReturn` Ended Finished

  it "says only Failed for a missing file" $ do
    (_, es) <- real "/nonexistent.mkv" 42 []
    es `shouldSatisfy` \case
      [Ended (Failed _)] -> True
      _ -> False
  where
    fixture name act = do
      let file = "/tmp/lazyfin-engine-fixtures/" <> name
      there <- doesFileExist file
      if there then act file else pendingWith "no engine fixtures"

    real file from commands = do
      drawn <- newIORef (0 :: Int)
      seen <- newIORef []
      let output = Sink (pure (320, 180)) (\(Poster w h rgb) -> when (BS.length rgb == w * h * 3) (modifyIORef' drawn (+ 1))) (pure ())
          cfg = defaultNativeConfig {sink = Just output, hardwareDecode = False, nullAudio = True}
      player <- startNativeWith cfg request {playUrl = fromString file, playStart = from} (\e -> modifyIORef' seen (<> [e]))
      forM_ commands $ \c -> threadDelay 600000 >> playerCommand player c
      timeout 30000000 (playerWait player) >>= (`shouldSatisfy` isJust)
      (,) <$> readIORef drawn <*> readIORef seen
