module PlaybackSpec (spec) where

import Control.Concurrent
import Control.Exception
import Control.Monad
import Core.Types
import Data.Aeson
import Data.ByteString.Builder (byteString, hPutBuilder, string7, word16LE, word32LE)
import Data.ByteString.Char8 qualified as B
import Data.ByteString.Lazy.Char8 qualified as BL
import Data.IORef
import Data.List (isInfixOf, isPrefixOf)
import Data.Maybe (isJust, isNothing)
import Data.Text qualified as T
import Playback.Mock
import Playback.Mpv
import Playback.Protocol
import Terminal.Graphics (Frame (..))
import Network.Socket
import Network.Socket.ByteString (recv, sendAll)
import System.Directory
import System.FilePath ((</>))
import System.Posix.Files (ownerModes, setFileMode)
import System.Posix.Temp (mkdtemp)
import System.Process (callProcess)
import System.IO
import System.Timeout (timeout)
import Test.Hspec

request :: PlayRequest
request = PlayRequest
  { playUrl = "",
    playAuthHeader = Secret header,
    playStart = 0,
    playTitle = "Test",
    playSubtitles = [],
    playMethod = DirectPlay,
    playChapters = [],
    playAudioTrack = Nothing,
    playSubtitleTrack = Nothing,
    playSpeed = 1,
    playAudioOnly = False,
    playAudioDelay = 0
  }

header :: T.Text
header = "Authorization: MediaBrowser Token=\"s3cr3t\""

feed :: [Value] -> MpvState
feed = foldl (flip step) (initialState request {playStart = 42})

change :: T.Text -> Value -> Value
change name d = object ["event" .= String "property-change", "name" .= name, "data" .= d]

-- | Real mpv without window or sound card.
headless :: MpvConfig
headless = defaultMpvConfig {extraArgs = ["--no-config", "--vo=null", "--ao=null"]}

-- | Play, sending commands on the first status; collect all events.
run :: PlayRequest -> [PlayerCommand] -> IO [PlayerEvent]
run req cmds = do
  events <- newIORef []
  first <- newEmptyMVar
  p <- startMpvWith headless req $ \e -> do
    modifyIORef' events (e :)
    case e of
      Status _ -> void (tryPutMVar first ())
      Ended _ -> void (tryPutMVar first ())
      AudioMissing _ -> pure ()
      SubtitleShown _ -> pure ()
  takeMVar first
  mapM_ (\c -> threadDelay 500000 >> playerCommand p c) cmds
  timeout 20000000 (playerWait p) >>= (`shouldSatisfy` isJust)
  reverse <$> readIORef events

-- | A seekable 30 s silent WAV (8 kHz, mono, 8 bit).
withWav :: (PlayRequest -> IO a) -> IO a
withWav act = do
  dir <- getTemporaryDirectory
  bracket (openBinaryTempFile dir "lazyfin-test.wav") (removeFile . fst) $ \(path, h) -> do
    let n = 30 * 8000
    hPutBuilder h $
      string7 "RIFF" <> word32LE (36 + n) <> string7 "WAVEfmt " <> word32LE 16
        <> word16LE 1 <> word16LE 1 <> word32LE 8000 <> word32LE 8000 <> word16LE 1 <> word16LE 8
        <> string7 "data" <> word32LE n <> byteString (B.replicate (fromIntegral n) '\128')
    hClose h
    act request {playUrl = T.pack path}

-- | Accept one HTTP request, answer 404, return what was received.
withServer :: (String -> IO ()) -> IO String
withServer act =
  bracket (socket AF_INET Stream defaultProtocol) close $ \s -> do
    bind s (SockAddrInet 0 (tupleToHostAddress (127, 0, 0, 1)))
    listen s 4
    port <- socketPort s
    got <- newEmptyMVar
    _ <- forkIO $ do
      (c, _) <- accept s
      recv c 4096 >>= putMVar got . B.unpack
      sendAll c "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
      close c
    act ("http://127.0.0.1:" <> show port <> "/v?api_key=s3cr3t&x=1")
    takeMVar got

-- | Run a real player; 'await' blocks until the latest status satisfies a predicate.
driving :: StartPlayer -> PlayRequest -> (Player -> ((PlayerStatus -> Bool) -> IO PlayerStatus) -> IO a) -> IO a
driving start req act = do
  latest <- newIORef Nothing
  final <- newIORef Nothing
  p <- start req $ \case
    Status s -> writeIORef latest (Just s)
    Ended r -> writeIORef final (Just r)
    AudioMissing _ -> pure ()
    SubtitleShown _ -> pure ()
  let await ok = do
        found <- timeout 10000000 poll
        maybe (readIORef latest >>= \l -> readIORef final >>= \f -> fail ("never satisfied; last " <> show (l, f))) pure found
        where
          poll =
            readIORef latest >>= \case
              Just s | ok s -> pure s
              _ -> threadDelay 20000 >> poll
  act p await `finally` (playerCommand p Quit >> playerWait p)

selectedIds :: TrackKind -> PlayerStatus -> [Int]
selectedIds k s = [trackId t | t <- statusTracks s, trackKind t == k, trackSelected t]

-- | A temporary directory with @a.mkv@ (video, eng and jpn audio, eng subtitle),
-- @ext.srt@ and, made from the first, a finished and a live HLS playlist.
withMedia :: (FilePath -> IO a) -> IO a
withMedia act = do
  tmp <- getTemporaryDirectory
  bracket (mkdtemp (tmp </> "lazyfin-test-")) removeDirectoryRecursive $ \dir -> do
    let srt = "1\n00:00:00,000 --> 00:00:20,000\nhello\n"
        ffmpeg args = callProcess "ffmpeg" (["-loglevel", "error", "-nostdin"] <> args)
    writeFile (dir </> "ext.srt") srt
    ffmpeg $
      ["-f", "lavfi", "-i", "testsrc=size=64x64:rate=10", "-f", "lavfi", "-i", "sine=frequency=300", "-f", "lavfi", "-i", "sine=frequency=600"]
        <> ["-i", dir </> "ext.srt", "-map", "0", "-map", "1", "-map", "2", "-map", "3", "-t", "20"]
        <> ["-c:v", "mpeg2video", "-c:a", "aac", "-c:s", "srt"]
        <> ["-metadata:s:a:0", "language=eng", "-metadata:s:a:1", "language=jpn", "-metadata:s:s:0", "language=eng"]
        <> [dir </> "a.mkv"]
    ffmpeg ["-i", dir </> "a.mkv", "-map", "0:v", "-map", "0:a:0", "-c", "copy", "-f", "hls", "-hls_time", "2", "-hls_playlist_type", "vod", dir </> "vod.m3u8"]
    playlist <- readFile (dir </> "vod.m3u8")
    writeFile (dir </> "live.m3u8") (unlines [l | l <- lines playlist, l /= "#EXT-X-ENDLIST", not ("#EXT-X-PLAYLIST-TYPE" `isPrefixOf` l)])
    act dir

-- | Serve a directory over HTTP, recording each request.
serving :: FilePath -> (T.Text -> IO [String] -> IO a) -> IO a
serving dir act =
  bracket (socket AF_INET Stream defaultProtocol) close $ \s -> do
    bind s (SockAddrInet 0 (tupleToHostAddress (127, 0, 0, 1)))
    listen s 16
    port <- socketPort s
    seen <- newIORef []
    let answer c = do
          got <- B.unpack <$> recv c 8192
          atomicModifyIORef' seen (\l -> (got : l, ()))
          let path = takeWhile (`notElem` (" ?" :: String)) (drop 5 got)
          found <- doesFileExist (dir </> path)
          body <- if found then B.readFile (dir </> path) else pure ""
          sendAll c . B.pack $
            "HTTP/1.1 " <> (if found then "200 OK" else "404 Not Found")
              <> "\r\nContent-Length: " <> show (B.length body) <> "\r\nConnection: close\r\n\r\n"
          sendAll c body
        accepting = forever $ accept s >>= \(c, _) -> forkFinally (answer c) (\_ -> close c)
    bracket (forkIO accepting) killThread $ \_ ->
      act (T.pack ("http://127.0.0.1:" <> show port <> "/")) (reverse <$> readIORef seen)

needsFfmpeg :: IO () -> IO ()
needsFfmpeg act = needsMpv $ findExecutable "ffmpeg" >>= maybe (pendingWith "ffmpeg not installed") (const act)

needsMpv :: IO () -> IO ()
needsMpv act = findExecutable "mpv" >>= maybe (pendingWith "mpv not installed") (const act)

spec :: Spec
spec = do
  describe "protocol" $ do
    it "keeps the resume position until mpv reports one" $
      statusPosition (status (feed [change "time-pos" Null])) `shouldBe` 42
    it "reads tracks, skipping video" $ do
      let entry t i = object ["type" .= String t, "id" .= (i :: Int), "lang" .= String "eng"]
      statusTracks (status (feed [change "track-list" (toJSON [entry "video" 1, entry "audio" 1])]))
        `shouldBe` [Track 1 AudioTrack "eng" False (Just "eng")]
    it "distinguishes end reasons" $ do
      let end r = endReason (Just 0) (feed [object ["event" .= String "end-file", "reason" .= String r, "file_error" .= String "nope"]])
      map end ["eof", "quit", "error"] `shouldBe` [Finished, Stopped, Failed "nope"]
      endReason (Just 2) (feed []) `shouldBe` Failed "mpv exited with status 2"
    it "drops api_key from URLs" $
      stripApiKey "http://h/v.m3u8?a=1&api_key=x&ApiKey=y&b=2" `shouldBe` "http://h/v.m3u8?a=1&b=2"
    it "sends the token as a header before loading, and never shows it" $ do
      let sent = map (BL.unpack . encode) (setupCommands request)
      last sent `shouldSatisfy` ("loadfile" `isInfixOf`)
      init sent `shouldSatisfy` any ("s3cr3t" `isInfixOf`)
      show request `shouldSatisfy` (not . ("s3cr3t" `isInfixOf`))

  describe "mpv" $ do
    it "resumes, reports status and tracks, seeks and quits" $ needsMpv $ withWav $ \w -> do
      events <- run w {playStart = 5} [TogglePause, SeekBy 10, Quit]
      let seen = [s | Status s <- events]
      seen `shouldSatisfy` all ((>= 5) . statusPosition)
      seen `shouldSatisfy` any statusPaused
      seen `shouldSatisfy` any ((>= 15) . statusPosition)
      map trackKind (statusTracks (last seen)) `shouldBe` [AudioTrack]
      last events `shouldBe` Ended Stopped
    it "finishes at end of file" $ needsMpv $ withWav $ \w -> do
      events <- run w {playStart = 29} []
      last events `shouldBe` Ended Finished
    it "sends the token as a header and keeps it out of the URL" $ needsMpv $ do
      got <- withServer $ \u -> () <$ run request {playUrl = T.pack u} []
      got `shouldSatisfy` ("Authorization: MediaBrowser Token=\"s3cr3t\"" `isInfixOf`)
      takeWhile (/= '\r') got `shouldBe` "GET /v?x=1 HTTP/1.1"
    it "plays on and says so when there is no audio device" $ needsMpv $ withWav $ \w -> do
      missing <- newEmptyMVar
      let silent = headless {extraArgs = ["--no-config", "--vo=null", "--ao=pulse", "--pulse-host=unix:/nonexistent"]}
      player <- startMpvWith silent w $ \case
        AudioMissing b -> void (tryPutMVar missing b)
        _ -> pure ()
      timeout 10000000 (takeMVar missing) `shouldReturn` Just True
      playerCommand player Quit
      timeout 10000000 (playerWait player) >>= (`shouldSatisfy` isJust)

    it "tells mpv the audio delay as it is, and nothing for none" $ do
      tmp <- getTemporaryDirectory
      bracket (mkdtemp (tmp </> "lazyfin-argv-")) removeDirectoryRecursive $ \dir -> do
        let fake = dir </> "mpv"
        writeFile fake ("#!/bin/sh\nprintf '%s\\n' \"$@\" > " <> dir </> "argv\n")
        setFileMode fake ownerModes
        let argv delay = do
              done <- newEmptyMVar
              _ <- startMpvWith headless {mpvPath = fake} request {playAudioDelay = delay} $ \case
                Ended _ -> putMVar done ()
                _ -> pure ()
              timeout 10000000 (takeMVar done) `shouldReturn` Just ()
              filter ("--audio-delay" `isPrefixOf`) . lines <$> (readFile (dir </> "argv") >>= \s -> length s `seq` pure s)
        argv 0.25 `shouldReturn` ["--audio-delay=0.25"]
        argv (-0.25) `shouldReturn` ["--audio-delay=-0.25"]
        argv 0 `shouldReturn` []

    it "reports a load failure" $ needsMpv $ do
      events <- run request {playUrl = "/nonexistent"} []
      events `shouldSatisfy` \case
        [Ended (Failed _)] -> True
        _ -> False
    it "reports a missing mpv binary" $ do
      done <- newEmptyMVar
      _ <- startMpvWith defaultMpvConfig {mpvPath = "/nonexistent-mpv"} request (putMVar done)
      takeMVar done >>= (`shouldSatisfy` \case Ended (Failed _) -> True; _ -> False)

  -- The user's config can name a control socket, and a script of theirs can bridge it to the network;
  -- through either, anyone could read the token.
  it "opens no control socket and loads no user script, whatever mpv.conf says" $
    withWav $ \req -> do
      tmp <- getTemporaryDirectory
      bracket (mkdtemp (tmp </> "lazyfin-conf-")) removeDirectoryRecursive $ \dir -> do
        createDirectory (dir </> "scripts")
        writeFile (dir </> "scripts" </> "mark.lua") ("io.open('" <> (dir </> "ran") <> "', 'w'):close()\n")
        writeFile (dir </> "asked.lua") ("io.open('" <> (dir </> "asked") <> "', 'w'):close()\n")
        -- A script named outright and a conditional profile both get past the individual switches.
        writeFile (dir </> "mpv.conf") . unlines $
          [ "input-ipc-server=" <> (dir </> "sock")
          , "script=" <> (dir </> "asked.lua")
          , "[sneaky]"
          , "profile-cond=true"
          , "input-ipc-server=" <> (dir </> "sock2")
          ]
        let cfg = defaultMpvConfig {extraArgs = ["--config-dir=" <> dir, "--vo=null", "--ao=null"]}
        driving (startMpvWith cfg) req $ \_ await -> do
          _ <- await (const True)
          threadDelay 500000 -- conditional profiles apply a moment later
          mapM (doesPathExist . (dir </>)) ["sock", "sock2", "ran", "asked"] `shouldReturn` replicate 4 False

  describe "video and IPC faults" $ do
    let video frame end = headless {videoOut = Just (VideoOut (pure kitty) frame end)}
        kitty = ["--vo=kitty", "--vo-kitty-width=320", "--vo-kitty-height=240", "--vo-kitty-cols=40", "--vo-kitty-rows=12"]

    it "keeps playing when a frame cannot be shown" $ needsFfmpeg $ withMedia $ \dir -> do
      reached <- newEmptyMVar
      p <- startMpvWith (video (\_ -> ioError (userError "no space")) (pure ())) request {playUrl = T.pack (dir </> "a.mkv")} $ \case
        Status s | statusPosition s >= 3 -> void (tryPutMVar reached ())
        _ -> pure ()
      timeout 10000000 (takeMVar reached) `shouldReturn` Just ()
      playerCommand p Quit
      timeout 10000000 (playerWait p) `shouldReturn` Just ()

    it "takes the picture down even when playback fails" $ needsFfmpeg $ withMedia $ \dir -> do
      removed <- newIORef False
      done <- newEmptyMVar
      _ <- startMpvWith (video (\_ -> pure ()) (writeIORef removed True)) request {playUrl = T.pack (dir </> "a.mkv")} $ \case
        Status _ -> ioError (userError "broken")
        Ended r -> putMVar done r
        AudioMissing _ -> pure ()
        SubtitleShown _ -> pure ()
      timeout 10000000 (takeMVar done) >>= (`shouldSatisfy` \case Just (Failed _) -> True; _ -> False)
      readIORef removed `shouldReturn` True

    it "renders at the new size after a resize, keeping position and pause" $ needsFfmpeg $ withMedia $ \dir -> do
      size <- newIORef (320 :: Int, 240 :: Int, 40 :: Int)
      drawn <- newIORef []
      let args (w, h, cols) =
            ["--vo=kitty", "--vo-kitty-use-shm=no", "--vo-kitty-width=" <> show w, "--vo-kitty-height=" <> show h, "--vo-kitty-cols=" <> show cols, "--vo-kitty-rows=12"]
          sink = VideoOut (args <$> readIORef size) (\f -> modifyIORef' drawn ((fWidth f, fHeight f) :)) (pure ())
          frameAt wanted = timeout 5000000 (poll wanted) `shouldReturn` Just ()
          poll wanted = readIORef drawn >>= \fs -> unless (take 1 fs == [wanted]) (threadDelay 20000 >> poll wanted)
      driving (startMpvWith headless {videoOut = Just sink}) request {playUrl = T.pack (dir </> "a.mkv")} $ \p await -> do
        _ <- await ((>= 3) . statusPosition)
        playerCommand p (SetPaused True)
        earlier <- statusPosition <$> await statusPaused
        writeIORef size (640, 480, 80)
        frameAt (640, 480)
        -- More columns at the same pixel size is nothing to redraw for.
        threadDelay 500000
        writeIORef drawn []
        writeIORef size (640, 480, 100)
        threadDelay 1000000
        readIORef drawn `shouldReturn` []
        later <- await (const True)
        statusPaused later `shouldBe` True
        abs (statusPosition later - earlier) `shouldSatisfy` (<= 1)
        writeIORef size (160, 120, 20)
        frameAt (160, 120)
        playerCommand p (SetPaused False)
        resumed <- await (not . statusPaused)
        abs (statusPosition resumed - earlier) `shouldSatisfy` (<= 1)

    it "kills an mpv that ignores being told to quit" $ do
      tmp <- getTemporaryDirectory
      bracket (mkdtemp (tmp </> "lazyfin-test-")) removeDirectoryRecursive $ \dir -> do
        let fake = dir </> "mpv"
        -- Deaf to the command and to SIGTERM; gives up by itself in the end.
        writeFile fake . unlines $
          [ "#!/usr/bin/env python3",
            "import signal, socket, sys, time",
            "signal.signal(signal.SIGTERM, signal.SIG_IGN)",
            "s = socket.socket(fileno=int(sys.argv[1].rsplit('/', 1)[1]))",
            "s.sendall(b'{\"event\":\"file-loaded\"}\\n')",
            "time.sleep(20)"
          ]
        getPermissions fake >>= setPermissions fake . setOwnerExecutable True
        done <- newEmptyMVar
        ready <- newEmptyMVar
        p <- startMpvWith defaultMpvConfig {mpvPath = fake} request $ \case
          Status _ -> void (tryPutMVar ready ())
          Ended r -> putMVar done r
          AudioMissing _ -> pure ()
          SubtitleShown _ -> pure ()
        timeout 5000000 (takeMVar ready) `shouldReturn` Just ()
        playerCommand p Quit
        timeout 10000000 (takeMVar done) `shouldReturn` Just Stopped

    it "never merges two commands on the wire" $ do
      tmp <- getTemporaryDirectory
      bracket (mkdtemp (tmp </> "lazyfin-test-")) removeDirectoryRecursive $ \dir -> do
        let fake = dir </> "mpv"
            n = 5000 :: Int
        -- Announces the file as loaded and records what arrives until it goes quiet.
        writeFile fake . unlines $
          [ "#!/usr/bin/env python3",
            "import socket, sys",
            "s = socket.socket(fileno=int(sys.argv[1].rsplit('/', 1)[1]))",
            "s.sendall(b'{\"event\":\"file-loaded\"}\\n')",
            "s.settimeout(2)",
            "got = b''",
            "try:",
            "    while chunk := s.recv(65536): got += chunk",
            "except TimeoutError: pass",
            "open('" <> (dir </> "wire") <> "', 'wb').write(got)"
          ]
        getPermissions fake >>= setPermissions fake . setOwnerExecutable True
        done <- newEmptyMVar
        let subs = replicate n (ExternalSubtitle "http://x/s" "t" Nothing)
        p <- startMpvWith defaultMpvConfig {mpvPath = fake} request {playSubtitles = subs} $ \case
          Ended _ -> putMVar done ()
          _ -> pure ()
        replicateM_ n (playerCommand p (SeekBy 1))
        timeout 30000000 (takeMVar done) `shouldReturn` Just ()
        sent <- B.lines <$> B.readFile (dir </> "wire")
        filter (isNothing . (decodeStrict :: B.ByteString -> Maybe Value)) sent `shouldBe` []
        length (filter ("\"seek\"" `B.isInfixOf`) sent) `shouldBe` n
        length (filter ("\"sub-add\"" `B.isInfixOf`) sent) `shouldBe` n

  describe "controls" $ do
    it "sets speed, volume, mute and pause" $ needsMpv $ withWav $ \w ->
      driving (startMpvWith headless) w {playSpeed = 1.5} $ \p await -> do
        first <- await (const True)
        statusSpeed first `shouldBe` 1.5
        let send = playerCommand p
        send (SetPaused True) >> void (await statusPaused)
        send (SetSpeed 2) >> void (await ((== 2) . statusSpeed))
        send (SetVolume 40) >> void (await ((== 40) . statusVolume))
        send ToggleMute >> void (await ((== 0) . statusVolume))
        send ToggleMute >> void (await ((== 40) . statusVolume))
        send ToggleMute >> send (SetVolume 55) >> void (await ((== 55) . statusVolume))
        send (SetPaused False) >> void (await (not . statusPaused))

    it "reports and steps through server chapters" $ needsMpv $ withWav $ \w -> do
      let cs = [Chapter "a" 0, Chapter "b" 10, Chapter "c" 20]
      driving (startMpvWith headless) w {playChapters = cs, playStart = 15} $ \p await -> do
        void (await ((== Just 1) . statusChapter))
        playerCommand p (ChapterStep 1)
        void (await (\s -> statusChapter s == Just 2 && statusPosition s >= 20))
        playerCommand p (ChapterStep (-1))
        void (await (\s -> statusChapter s == Just 1 && statusPosition s < 13))

    it "picks chapter targets" $ do
      let cs = [Chapter "a" 0, Chapter "b" 10]
      map (chapterTarget cs 15) [1, -1, -2] `shouldBe` [Nothing, Just 10, Just 0]
      chapterTarget cs 11 (-1) `shouldBe` Just 0

    it "starts music without a window and keeps secrets out of argv" $ do
      tmp <- getTemporaryDirectory
      bracket (mkdtemp (tmp </> "lazyfin-test-")) removeDirectoryRecursive $ \dir -> do
        let fake = dir </> "mpv"
        writeFile fake ("#!/bin/sh\nprintf '%s\\n' \"$@\" >'" <> dir </> "argv'\n")
        getPermissions fake >>= setPermissions fake . setOwnerExecutable True
        done <- newEmptyMVar
        _ <- startMpvWith defaultMpvConfig {mpvPath = fake} request {playAudioOnly = True, playUrl = "http://x/y"} $ \case
          Ended _ -> putMVar done ()
          _ -> pure ()
        takeMVar done
        argv <- lines <$> readFile (dir </> "argv")
        argv `shouldContain` ["--vid=no", "--audio-display=no", "--force-window=no"]
        unlines argv `shouldSatisfy` (\a -> not ("s3cr3t" `isInfixOf` a) && not ("http://" `isInfixOf` a))

  describe "tracks" $ do
    it "applies the initial audio and subtitle choice and reports languages" $ needsFfmpeg $ withMedia $ \dir ->
      driving (startMpvWith headless) request {playUrl = T.pack (dir </> "a.mkv"), playAudioTrack = Just 2, playSubtitleTrack = Just 1} $ \p await -> do
        s <- await (\s -> selectedIds AudioTrack s == [2] && selectedIds SubtitleTrack s == [1])
        [trackLanguage t | t <- statusTracks s, trackKind t == AudioTrack] `shouldBe` [Just "eng", Just "jpn"]
        playerCommand p (SelectTrack SubtitleTrack Nothing)
        void (await (null . selectedIds SubtitleTrack))
        playerCommand p CycleAudio
        void (await ((/= [2]) . selectedIds AudioTrack))

    it "loads external subtitles with title and language, numbered after the embedded ones" $ needsFfmpeg $ withMedia $ \dir ->
      serving dir $ \base requests -> do
        let ext = ExternalSubtitle (base <> "ext.srt") "Commentary" (Just "fre")
        driving (startMpvWith headless) request {playUrl = T.pack (dir </> "a.mkv"), playSubtitles = [ext], playSubtitleTrack = Just 2} $ \_ await -> do
          s <- await ((== [2]) . selectedIds SubtitleTrack)
          [(trackLabel t, trackLanguage t) | t <- statusTracks s, trackId t == 2, trackKind t == SubtitleTrack]
            `shouldBe` [("fre · Commentary", Just "fre")]
        requests >>= (`shouldSatisfy` all (T.unpack header `isInfixOf`))

    it "can start with subtitles off" $ needsFfmpeg $ withMedia $ \dir ->
      driving (startMpvWith headless) request {playUrl = T.pack (dir </> "a.mkv"), playSubtitleTrack = Just 0} $ \_ await ->
        void (await (\s -> not (null (statusTracks s)) && null (selectedIds SubtitleTrack s)))

  describe "HLS" $ do
    it "resumes a transcode-style stream, authenticating every request" $ needsFfmpeg $ withMedia $ \dir ->
      serving dir $ \base requests -> do
        driving (startMpvWith headless) request {playUrl = base <> "vod.m3u8?api_key=s3cr3t", playStart = 9, playMethod = Transcode} $ \_ await -> do
          s <- await ((>= 10) . statusPosition)
          statusDuration s `shouldSatisfy` maybe False (> 18)
        got <- requests
        length got `shouldSatisfy` (> 1)
        got `shouldSatisfy` all (T.unpack header `isInfixOf`)
        got `shouldSatisfy` all (not . ("api_key" `isInfixOf`))

    it "plays a live playlist" $ needsFfmpeg $ withMedia $ \dir ->
      serving dir $ \base requests -> do
        driving (startMpvWith headless) request {playUrl = base <> "live.m3u8"} $ \_ await -> do
          a <- await (const True)
          void (await ((> statusPosition a + 1) . statusPosition))
        requests >>= (`shouldSatisfy` all (T.unpack header `isInfixOf`))

  describe "mock" $
    it "follows the same commands" $
      driving startMock request {playAudioTrack = Just 2, playChapters = [Chapter "a" 0, Chapter "b" 100], playSpeed = 2} $ \p await -> do
        void (await ((== [2]) . selectedIds AudioTrack))
        playerCommand p (ChapterStep 1) >> void (await ((== Just 1) . statusChapter))
        playerCommand p ToggleMute >> void (await ((== 0) . statusVolume))
