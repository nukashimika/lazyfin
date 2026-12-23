{-# LANGUAGE OverloadedStrings #-}

module GraphicsSpec (spec) where

import Control.Concurrent
import Control.Exception (bracket, finally)
import Control.Monad (forM_, unless)
import Data.List (sort)
import qualified Data.ByteString.Base64 as B64
import qualified Data.ByteString.Char8 as B
import System.Directory
import System.IO (hFlush, stdout)
import System.Timeout (timeout)
import System.Posix.IO
import System.Posix.Process (getProcessID)
import Test.Hspec hiding (fit)

import Terminal.Graphics

spec :: Spec
spec = do
  describe "parseFrames" $ do
    let noise = "\ESC[?25l\ESC_Ga=d\ESC\\\ESC[1;1f"
        shared = noise <> "\ESC_Ga=T,t=s,f=24,s=4,v=2,q=2,m=1;L25hbWU=\ESC\\"
        inline = noise <> "\ESC_Ga=T,f=24,s=4,v=2,m=1\ESC\\\ESC_Gm=1;AAAA\ESC\\\ESC_Gm=0;BBBB\ESC\\"
        seen = map (\f -> (fWidth f, fHeight f, fShared f, fData f)) . fst
    it "keeps frames and discards everything else" $ do
      seen (parseFrames (shared <> shared)) `shouldBe` replicate 2 (4, 2, True, "L25hbWU=")
      seen (parseFrames inline) `shouldBe` [(4, 2, False, "AAAABBBB")]
    it "gets the same frames however the pipe splits them" $ do
      let stream = shared <> inline
          fed (got, rest) chunk = let (new, left) = parseFrames (rest <> chunk) in (got <> new, left)
          inPieces size = seen (foldl fed ([], "") (chunksOf size stream))
      mapM_ (\size -> inPieces size `shouldBe` seen (parseFrames stream)) [1 .. 40]

  it "fits a picture inside a region without stretching it" $ do
    let info = Info 8 16 True True
    fit info (Rect 0 0 100 40) (1280, 720) `shouldBe` Rect 0 6 100 28
    fit info (Rect 0 0 200 20) (1280, 720) `shouldBe` Rect 64 0 71 20
  describe "on a terminal that is gone" $ do
    it "still removes the shared memory, without throwing" $ withVideo $ \screen mpv copy frame -> do
      showFrame screen frame
      mapM doesFileExist [mpv, copy] `shouldReturn` [True, True]
      writingTo "/dev/full" (release screen)
      mapM doesFileExist [mpv, copy] `shouldReturn` [False, False]

    it "takes a frame without throwing" $ withVideo $ \screen _ _ frame ->
      writingTo "/dev/full" (showFrame screen frame)

  it "drops a frame it cannot copy" $ withVideo $ \screen _ copy frame -> do
    createDirectory copy -- stands in for a full /dev/shm
    writingTo "/dev/null" (showFrame screen frame) `finally` removeDirectory copy

  it "keeps nothing of the shared frames it has shown" $ do
    pid <- show <$> getProcessID
    -- A long name, so that anything holding on to one per frame shows.
    let name = "lazyfin-spec-" <> pid <> replicate 200 'x'
        object = "/dev/shm/" <> name
        resident = do
          status <- B.readFile "/proc/self/status"
          pure $ sum [read (B.unpack kb) :: Int | l <- B.lines status, "VmRSS:" : kb : _ <- [B.words l]]
    B.writeFile object "rgbrgb"
    screen <- newScreen (Info 8 16 True True)
    let show' count = writingTo "/dev/null" $
          forM_ [1 .. count :: Int] $ \_ -> showFrame screen (Frame 2 1 True (B64.encode (B.pack ('/' : name))))
    writingTo "/dev/null" (setVideo screen (Just (Rect 0 0 10 5)))
    gained <- flip finally (removePathForcibly object >> writingTo "/dev/null" (endVideo screen)) $ do
      show' 2000
      start <- resident
      show' 30000
      subtract start <$> resident
    gained `shouldSatisfy` (< 50000) -- kilobytes

  it "keeps the shape of the picture on screen when a hidden frame has another" $ do
    screen <- newScreen (Info 8 16 True True)
    let out = "/tmp/lazyfin-graphics-spec"
        area = Just (Rect 0 0 40 10)
    writeFile out ""
    writingTo out $ do
      setVideo screen area
      showFrame screen (Frame 320 180 False "AAAA")
      setVideo screen Nothing
      showFrame screen (Frame 100 100 False "AAAA")
    writeFile out ""
    writingTo out (setVideo screen area)
    sent <- B.readFile out
    removeFile out
    sent `shouldSatisfy` B.isInfixOf "c=36,r=10"

  it "moves the picture beneath cell backgrounds only when asked" $ do
    screen <- newScreen (Info 8 16 True True)
    let out = "/tmp/lazyfin-graphics-spec-under"
        sent act = writeFile out "" >> writingTo out act >> B.readFile out <* removeFile out
    writingTo "/dev/null" (setVideo screen (Just (Rect 0 0 40 10)))
    sent (showFrame screen (Frame 320 180 False "AAAA")) >>= (`shouldSatisfy` B.isInfixOf "z=-1,")
    sent (setBeneath screen True) >>= (`shouldSatisfy` B.isInfixOf "z=-1073741825")
    sent (setBeneath screen True) `shouldReturn` ""

  it "sweeps away what a killed Lazyfin left, and nothing else" $ do
    pid <- show <$> getProcessID
    let dir = "/tmp/lazyfin-sweep-spec-" <> pid
        gone = "999999999" -- above the kernel's highest process id
        stale = ["lazyfin-" <> gone <> "-0", "lazyfin-" <> gone <> "-41", "lazyfin-probe-" <> gone]
        others =
          [ "lazyfin-" <> pid <> "-0", "lazyfin-probe-" <> pid -- still running
          , "lazyfin-" <> gone <> "-0.bak", "lazyfin-" <> gone, "lazyfin--1", "lazyfin-spec-" <> gone <> "-0"
          , "mpv-kitty-0x5632831b2270", "other-" <> gone <> "-0"
          ]
    createDirectory dir
    flip finally (removePathForcibly dir) $ do
      forM_ (stale <> others) $ \name -> writeFile (dir <> "/" <> name) ""
      sweep dir
      sort <$> listDirectory dir `shouldReturn` sort others

  it "drops frames, not the picture, while the terminal is behind" $ withVideo $ \screen _ copy frame -> do
    let copies = [take (length copy - 1) copy <> show k | k <- [0 .. 9 :: Int]]
    flip finally (mapM_ removePathForcibly copies) $ do
      -- Nothing reads them, as with a terminal that has stopped reading.
      writingTo "/dev/null" (forM_ [1 .. 10 :: Int] (\_ -> showFrame screen frame))
      mapM doesFileExist copies `shouldReturn` (replicate 8 True <> [False, False])
      -- One that never reads an object must not freeze the picture for good.
      writingTo "/dev/null" (forM_ [1 .. 100 :: Int] (\_ -> showFrame screen frame))
      doesFileExist (copies !! 8) `shouldReturn` True

  it "does not make an unchanged view wait for a frame still being written" $ do
    screen <- newScreen (Info 8 16 True True)
    let area = Just (Rect 0 0 10 5)
    writingTo "/dev/null" (setVideo screen area)
    (from, to) <- createPipe
    done <- newEmptyMVar
    hFlush stdout
    answered <- bracket (dup stdOutput) (\saved -> dupTo saved stdOutput >> closeFd saved) $ \_ -> do
      _ <- dupTo to stdOutput
      closeFd to
      -- Far more than a pipe holds, and nobody is reading yet.
      _ <- forkIO (showFrame screen (Frame 2 1 False (B.replicate 1000000 'A')) `finally` putMVar done ())
      threadDelay 200000
      answered <- timeout 1000000 (setVideo screen area)
      reader <- fdToHandle from
      let drain = B.hGetSome reader 65536 >>= \got -> unless (B.null got) drain
      _ <- forkIO drain
      takeMVar done
      pure answered
    answered `shouldBe` Just ()

  it "does not render a tall window at its full height" $ do
    let info = Info 8 16 True True
    renderSize info (135, 120) `shouldBe` (1080, 810)
    renderSize info (240, 65) `shouldBe` (1280, 692)
    renderSize info{sharedMemory = False} (60, 60) `shouldBe` (480, 360)

  it "shows our own pixels through shared memory, and only when there is a picture area" $ do
    pid <- show <$> getProcessID
    let copy = "/dev/shm/lazyfin-" <> pid <> "-0"
    screen <- newScreen (Info 8 16 True True)
    writingTo "/dev/null" (showPixels screen (2, 1) "rgbRGB")
    doesFileExist copy `shouldReturn` False
    flip finally (removePathForcibly copy) $ do
      writingTo "/dev/null" $ do
        setVideo screen (Just (Rect 0 0 10 5))
        showPixels screen (2, 1) "rgbRGB"
      B.readFile copy `shouldReturn` "rgbRGB"

  it "sends our own pixels inline without shared memory" $ do
    screen <- newScreen (Info 8 16 False True)
    let out = "/tmp/lazyfin-graphics-spec"
    writeFile out ""
    writingTo out $ do
      setVideo screen (Just (Rect 0 0 10 5))
      showPixels screen (2, 1) "rgbRGB"
    sent <- B.readFile out
    removeFile out
    sent `shouldSatisfy` B.isInfixOf "s=2,v=1,"
    sent `shouldSatisfy` B.isInfixOf (B64.encode "rgbRGB")
    sent `shouldSatisfy` (not . B.isInfixOf "t=s")

  it "renders video two rows short of the terminal" $ do
    let info = Info 8 16 True True
    screen <- newScreen info
    setSize screen (80, 24)
    videoBox screen `shouldReturn` renderSize info (80, 22)
    setSize screen (80, 1)
    videoBox screen `shouldReturn` renderSize info (80, 1)

  it "deletes the posters it still holds when it leaves" $ do
    screen <- newScreen (Info 8 16 True True)
    let out = "/tmp/lazyfin-graphics-spec"
    writeFile out ""
    writingTo out $ do
      forM_ [101, 102] $ \i -> sendImage screen i (1, 1) (1, 1) "rgb"
      dropImages screen [101]
    writeFile out ""
    writingTo out (release screen)
    sent <- B.readFile out
    removeFile out
    sent `shouldSatisfy` B.isInfixOf "a=d,d=I,i=102,"
    sent `shouldSatisfy` (not . B.isInfixOf "i=101,")
  where
    -- A screen showing video, an object standing in for mpv's, and where the first copy goes.
    withVideo act = do
      pid <- show <$> getProcessID
      let name = "lazyfin-spec-" <> pid
          mpv = "/dev/shm/" <> name
          copy = "/dev/shm/lazyfin-" <> pid <> "-0"
      B.writeFile mpv "rgbrgb"
      screen <- newScreen (Info 8 16 True True)
      writingTo "/dev/null" (setVideo screen (Just (Rect 0 0 10 5)))
      act screen mpv copy (Frame 2 1 True (B64.encode (B.pack ('/' : name))))
        `finally` (removePathForcibly mpv >> removePathForcibly copy)
    -- The module writes straight to descriptor 1.
    writingTo path act = do
      hFlush stdout
      bracket (dup stdOutput) (\saved -> dupTo saved stdOutput >> closeFd saved) $ \_ -> do
        bracket (openFd path WriteOnly defaultFileFlags) closeFd $ \fd -> () <$ dupTo fd stdOutput
        act
    chunksOf n s = if B.null s then [] else B.take n s : chunksOf n (B.drop n s)
