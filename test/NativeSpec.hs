module NativeSpec (spec) where

import Control.Concurrent
import Control.Monad
import Data.ByteString qualified as BS
import Data.IORef
import Data.List (nub)
import Data.Text qualified as T
import Data.String (fromString)
import Jellyfin.Mock (mockBackendIn)
import System.FilePath ((</>))
import System.Posix.Temp (mkdtemp)
import Control.Exception (bracket)
import Data.Maybe (isJust)
import System.Directory (doesFileExist, getTemporaryDirectory, removeDirectoryRecursive)
import System.Timeout (timeout)
import Test.Hspec

import Core.Types
import Playback.Audio
import Playback.Native

request :: PlayRequest
request = PlayRequest "/nonexistent" (Secret "") 42 "t" [] DirectPlay [] Nothing Nothing 1 False 0

playing :: Snapshot
playing = Snapshot Playing 42 (Just 600) False 1 100 False 1 False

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
      engineAddSubtitle = \_ title _ -> note ("add " <> show title),
      engineSelect = \_ i -> note ("select " <> show i),
      engineResize = \w h -> note ("resize " <> show (w, h)),
      engineNext = do
        -- Decided before the wait: a picture can be in flight when stop arrives.
        stopped <- elem "stop" <$> readIORef calls
        threadDelay 50000
        pure (if stopped then NoMore else Picture (Poster 2 1 (BS.replicate 6 0))),
      engineSound = pure (),
      engineFilter = pure (),
      engineLine = pure Nothing,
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
  it "reads a subtitle line's words and puts others back as words" $ do
    plainLine "{\\an8}{\\i1}Hello{\\i0}\\Nthere\\h!" `shouldBe` Just ("{\\an8}{\\i1}", "Hello\nthere !")
    plainLine "{\\p1}m 0 0 l 1 1{\\p0}" `shouldBe` Nothing
    plainLine "{\\pos(1,2)}Sign" `shouldBe` Just ("{\\pos(1,2)}", "Sign")
    plainLine "{\\an8}" `shouldBe` Nothing
    assLine "a {b}\nc\\N" `shouldBe` "a \\{b\\}\\Nc\\\x2060N"
    fmap snd (plainLine (assLine "{x}\ny")) `shouldBe` Just "{x}\ny"

  it "hands the filter the lines coming up, as words" $ fixture "sync.mkv" $ \file -> do
    asked <- newIORef []
    let filtering = pure . Just $ \line -> atomicModifyIORef' asked (\ls -> (ls <> [line], ())) >> pure "changed"
        -- Without somewhere to draw there is no video, and no subtitles.
        output = Sink (pure (320, 180)) (\_ -> pure ()) (pure ())
        cfg = defaultNativeConfig {sink = Just output, hardwareDecode = False, nullAudio = True, lineFilter = filtering}
        subtitle = ExternalSubtitle (fromString "/tmp/lazyfin-engine-fixtures/external.srt") "Text" (Just "eng")
    player <- startNativeWith cfg request {playUrl = fromString file, playStart = 0, playSubtitles = [subtitle], playSubtitleTrack = Just 1} (\_ -> pure ())
    threadDelay 2500000
    playerCommand player Quit
    timeout 5000000 (playerWait player) >>= (`shouldSatisfy` isJust)
    lines_ <- readIORef asked
    lines_ `shouldSatisfy` (not . null)
    map lineStart lines_ `shouldSatisfy` all (> 0)
    lines_ `shouldSatisfy` all (\l -> lineEnd l > lineStart l && not (T.null (lineText l)) && not (T.any (== '{') (lineText l)))
    map lineStart lines_ `shouldBe` nub (map lineStart lines_)

  it "says which subtitle text is on screen, and when it goes" $ fixture "sync.mkv" $ \file -> do
    seen <- newIORef []
    let output = Sink (pure (320, 180)) (\_ -> pure ()) (pure ())
        cfg = defaultNativeConfig {sink = Just output, hardwareDecode = False, nullAudio = True}
        subtitle = ExternalSubtitle (fromString "/tmp/lazyfin-engine-fixtures/external.srt") "Text" (Just "eng")
    player <- startNativeWith cfg request {playUrl = fromString file, playStart = 0, playSubtitles = [subtitle], playSubtitleTrack = Just 1} $ \case
      SubtitleShown line -> modifyIORef' seen (<> [fmap lineText line])
      _ -> pure ()
    threadDelay 4000000
    playerCommand player Quit
    timeout 5000000 (playerWait player) >>= (`shouldSatisfy` isJust)
    readIORef seen `shouldReturn` [Just "English line 0", Nothing]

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

  it "says when the sound output is lost" $ do
    r <- start Nothing playing
    set r (\s -> s {snapNoDevice = True})
    send r Quit
    wait r
    es <- events r
    [b | AudioMissing b <- es] `shouldBe` [True]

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

  it "closes the engine even if the sound output never returns" $ do
    log_ <- newIORef []
    state <- newIORef playing {snapPhase = Over Finished}
    never <- newEmptyMVar
    let engine = (fake state log_) {engineSound = takeMVar never}
    player <- startEngine Nothing (pure (Just engine)) request (\_ -> pure ())
    timeout 3000000 (playerWait player) >>= (`shouldSatisfy` isJust)
    last <$> readIORef log_ `shouldReturn` "close"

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

  it "resumes and seeks in the demo's film" $
    bracket (getTemporaryDirectory >>= \t -> mkdtemp (t </> "lazyfin-demo-")) removeDirectoryRecursive $ \dir -> do
      backend <- mockBackendIn dir
      Right resumable <- resumeItems backend
      film : _ <- pure [i | i <- resumable, itemName i == "Paper Lanterns"]
      Right (asked, _) <- preparePlayback backend film defaultOptions
      seen <- newIORef []
      -- Somewhere to draw: the demo film has no sound.
      let output = Sink (pure (320, 180)) (\_ -> pure ()) (pure ())
      player <- startNativeWith defaultNativeConfig {sink = Just output, hardwareDecode = False, nullAudio = True} asked (\e -> modifyIORef' seen (<> [e]))
      let reaches from = timeout 2000000 (let go = do
                                                 ps <- positions <$> readIORef seen
                                                 unless (any (\p -> p > from && p < from + 10) ps) (threadDelay 50000 >> go)
                                           in go)
      reaches (playStart asked) `shouldReturn` Just ()
      playerCommand player (SeekTo 1200)
      reaches 1200 `shouldReturn` Just ()
      playerCommand player Quit
      timeout 2000000 (playerWait player) >>= (`shouldSatisfy` isJust)

  it "steps through the file's own chapters when the server has none" $ fixture "tracks.mkv" $ \file -> do
    (_, es) <- real file 0 [ChapterStep 1, ChapterStep 1, Quit]
    -- Chapters start at 0, 6.7 and 13.3 s; playing on alone would reach neither.
    positions es `shouldSatisfy` any (\p -> p >= 6 && p < 9)
    last (positions es) `shouldSatisfy` (>= 13)

  -- On a machine without a usable GPU both runs take the CPU path and agree.
  forM_ [("silent.mkv", 6), ("hdr.mkv", 14 :: Int), ("rotated.mp4", 8), ("anamorphic.mkv", 8)] $ \(name, slack) ->
    it ("draws much the same with and without the GPU: " <> name) $ fixture name $ \file -> do
      let picture gpu = do
            drawn <- newIORef BS.empty
            let output = Sink (pure (320, 180)) (\(Poster _ _ rgb) -> modifyIORef' drawn (\d -> if BS.null d then rgb else d)) (pure ())
                cfg = defaultNativeConfig {sink = Just output, hardwareDecode = gpu, nullAudio = True}
            player <- startNativeWith cfg request {playUrl = fromString file, playStart = 1} (\_ -> pure ())
            _ <- timeout 3000000 (let wait = readIORef drawn >>= \d -> when (BS.null d) (threadDelay 50000 >> wait) in wait)
            playerCommand player Quit
            _ <- timeout 2000000 (playerWait player)
            readIORef drawn
      cpu <- picture False
      gpu <- picture True
      BS.length gpu `shouldBe` BS.length cpu
      BS.length cpu `shouldSatisfy` (> 0)
      let off = sum [abs (fromIntegral a - fromIntegral b) | (a, b) <- BS.zip cpu gpu] `div` BS.length cpu
      off `shouldSatisfy` (< slack)

  it "goes on drawing in a box too small for a picture" $ fixture "sync.mkv" $ \file -> do
    (pictures, es) <- realIn (1, 1) file 18 []
    pictures `shouldSatisfy` (> 0)
    last es `shouldBe` Ended Finished

  it "plays without anywhere to draw" $ fixture "sync.mkv" $ \file -> do
    seen <- newIORef []
    player <- startNativeWith defaultNativeConfig {nullAudio = True} request {playUrl = fromString file, playStart = 0} (\e -> modifyIORef' seen (<> [e]))
    timeout 30000000 (playerWait player) >>= (`shouldSatisfy` isJust)
    last <$> readIORef seen `shouldReturn` Ended Finished

  -- 'runAudio' counts the other way: how much later the sound arrives than the output says.
  it "gives the sound output the audio delay, reversed, for either sign" $ fixture "sync.mkv" $ \file -> forM_ [0.25, -0.1] $ \delay -> do
    given <- newIORef Nothing
    let cfg = defaultNativeConfig {nullAudio = True, runSound = \output d source -> writeIORef given (Just d) >> runSound defaultNativeConfig output d source}
    player <- startNativeWith cfg request {playUrl = fromString file, playStart = 18, playAudioDelay = delay} (\_ -> pure ())
    timeout 30000000 (playerWait player) >>= (`shouldSatisfy` isJust)
    readIORef given `shouldReturn` Just (negate delay)

  it "shows and clears the no-device warning as the output reports it" $ fixture "sync.mkv" $ \file -> do
    es <- withOutput file $ \source -> do
      pcmMissing source True
      threadDelay 400000
      pcmMissing source False
      threadDelay 400000
    [b | AudioMissing b <- es] `shouldBe` [True, False]

  -- An output that breaks and reopens within a moment is not a missing device.
  it "does not warn for a lost output by itself" $ fixture "sync.mkv" $ \file -> do
    es <- withOutput file $ \source -> do
      pcmLost source
      threadDelay 400000
      pcmFound source
    [b | AudioMissing b <- es] `shouldBe` []

  it "gets samples from the engine again once the output is found" $ fixture "sync.mkv" $ \file -> do
    heard <- newIORef (False, False)
    _ <- withOutput file $ \source -> do
      let samples = maybe False (not . BS.null . snd) <$> pcmRead source 2 4800
          within n = samples >>= \got ->
            if got || n == (0 :: Int) then pure got else threadDelay 10000 >> within (n - 1)
      pcmLost source
      whileLost <- samples
      pcmFound source
      within 200 >>= writeIORef heard . (whileLost,)
    readIORef heard `shouldReturn` (False, True)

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

    -- The end of a file, with @first@ run on the sound source before the null output takes over.
    withOutput file first = do
      seen <- newIORef []
      let run = runSound defaultNativeConfig
          cfg = defaultNativeConfig {nullAudio = True, runSound = \output d source -> first source >> run output d source}
      player <- startNativeWith cfg request {playUrl = fromString file, playStart = 18} (\e -> modifyIORef' seen (<> [e]))
      timeout 30000000 (playerWait player) >>= (`shouldSatisfy` isJust)
      readIORef seen

    real = realIn (320, 180)

    realIn box file from commands = do
      drawn <- newIORef (0 :: Int)
      seen <- newIORef []
      let output = Sink (pure box) (\(Poster w h rgb) -> when (BS.length rgb == w * h * 3) (modifyIORef' drawn (+ 1))) (pure ())
          cfg = defaultNativeConfig {sink = Just output, hardwareDecode = False, nullAudio = True}
      player <- startNativeWith cfg request {playUrl = fromString file, playStart = from} (\e -> modifyIORef' seen (<> [e]))
      forM_ commands $ \c -> threadDelay 600000 >> playerCommand player c
      timeout 30000000 (playerWait player) >>= (`shouldSatisfy` isJust)
      (,) <$> readIORef drawn <*> readIORef seen
