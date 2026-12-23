{- | The only code that speaks the Kitty graphics protocol.

Lazyfin is the single writer to the terminal. Vty's output and our image
commands share one lock; mpv writes into a pipe and only its pixel data is
forwarded, inside commands built here.
-}
module Terminal.Graphics
  ( Info (..)
  , detect
  , Screen
  , newScreen
  , screenInfo
  , buildVty
  , Rect (..)
  , Frame (..)
  , setVideo
  , setBeneath
  , showFrame
  , showPixels
  , videoBox
  , endVideo
  , renderSize
  , setSize
  , videoArgs
  , sendImage
  , dropImages
  , placeholderRows
  , placeholderMax
  , release
  , sweep
    -- * Pure parts, for tests
  , parseFrames
  , fit
  ) where

import Control.Applicative ((<|>))
import Control.Concurrent.MVar
import Control.Exception
import Control.Monad
import qualified Data.ByteString as BS
import qualified Data.ByteString.Base64 as B64
import qualified Data.ByteString.Char8 as B
import Data.Char (isDigit)
import Data.IORef
import qualified Data.IntSet as IntSet
import Data.List (stripPrefix)
import Data.Maybe (fromMaybe)
import qualified Data.Text as T
import qualified Graphics.Vty as V
import Graphics.Vty.Platform.Unix.Input (buildInput)
import Graphics.Vty.Platform.Unix.Output (buildOutput)
import Graphics.Vty.Platform.Unix.Settings (defaultSettings)
import System.Directory (doesDirectoryExist, doesFileExist, listDirectory, removeFile)
import System.Environment (lookupEnv)
import System.IO (hFlush, stdout)
import System.Posix.IO (fdReadBuf, fdWriteBuf, stdInput, stdOutput)
import System.Posix.Process (getProcessID)
import System.Posix.Terminal
import System.Posix.Types (Fd)
import System.Timeout (timeout)
import Foreign (allocaBytes, castPtr, plusPtr)
import Control.Concurrent (threadWaitRead)

-- | What the terminal told us about itself.
data Info = Info
  { cellWidth, cellHeight :: Int -- ^ pixels
  , sharedMemory :: Bool -- ^ the terminal can read our POSIX shared memory
  , placeholders :: Bool -- ^ images can be laid out as text cells
  }
  deriving stock (Eq, Show)

-- | A region in character cells, zero-based.
data Rect = Rect {rLeft, rTop, rCols, rRows :: Int}
  deriving stock (Eq, Show)

-- | RGB24 pixels, still base64: inline, or the name of a shared memory object.
data Frame = Frame {fWidth, fHeight :: Int, fShared :: Bool, fData :: B.ByteString}
  deriving stock (Eq, Show)

-- Strict: a field left unevaluated refers to the record before it, and so on
-- back to the first frame.
data Video = Video
  { region :: !(Maybe Rect)
  , beneath :: !Bool -- ^ drawn under cell backgrounds, not only under text
  , shown :: !(Maybe (Int, (Int, Int))) -- ^ the image on screen and its pixel size
  , copies :: !Int -- ^ shared objects made so far
  , held :: !Int -- ^ frames dropped in a row because the terminal is behind
  , shmName :: !(Maybe FilePath)
  }

data Screen = Screen
  { screenInfo :: Info
  , lock :: MVar ()
  , video :: IORef Video
  , cells :: IORef (Int, Int) -- ^ terminal columns and rows
  , stills :: IORef IntSet.IntSet -- ^ uploaded posters the terminal still holds
  }

noVideo :: Video
noVideo = Video Nothing False Nothing 0 0 Nothing

newScreen :: Info -> IO Screen
newScreen info = Screen info <$> newMVar () <*> newIORef noVideo <*> newIORef (80, 24) <*> newIORef IntSet.empty

setSize :: Screen -> (Int, Int) -> IO ()
setSize screen = writeIORef (cells screen)

-- * Detection

-- | Ask the terminal. Call before Vty owns it; Nothing means no Kitty graphics.
detect :: IO (Maybe Info)
detect = do
  sweep "/dev/shm"
  tty <- queryTerminal stdInput
  if not tty then pure Nothing else do
    pid <- getProcessID
    let probe = "lazyfin-probe-" <> show pid
    ssh <- lookupEnv "SSH_CONNECTION"
    BS.writeFile ("/dev/shm/" <> probe) (BS.pack [0, 0, 0]) `catch` \(_ :: IOException) -> pure ()
    old <- getTerminalAttributes stdInput
    let raw = foldl withoutMode old [ProcessInput, EnableEcho]
    reply <-
      bracket_ (setTerminalAttributes stdInput raw Immediately) (setTerminalAttributes stdInput old Immediately) $ do
        hFlush stdout
        writeAll $
          "\ESC_Gi=31,s=1,v=1,a=q,t=d,f=24;AAAA\ESC\\"
            <> "\ESC_Gi=32,s=1,v=1,a=q,t=s,f=24;" <> B64.encode (B.pack ('/' : probe)) <> "\ESC\\"
            <> "\ESC[16t\ESC[c" -- every terminal answers the last one
        readReply ""
    removeFile ("/dev/shm/" <> probe) `catch` \(_ :: IOException) -> pure ()
    program <- lookupEnv "TERM_PROGRAM"
    term <- lookupEnv "TERM"
    kittyWindow <- lookupEnv "KITTY_WINDOW_ID"
    let answered i = ("\ESC_Gi=" <> i <> ";OK") `B.isInfixOf` reply
        (cw, ch) = fromMaybe (8, 16) (cellPixels reply)
        cells = program == Just "ghostty" || term `elem` [Just "xterm-kitty", Just "xterm-ghostty"] || kittyWindow /= Nothing
    pure $ if answered "31" then Just (Info cw ch (answered "32" && ssh == Nothing) cells) else Nothing
  where
    readReply acc
      | deviceAttributes acc = pure acc
      | otherwise =
          timeout 1000000 (readSome stdInput) >>= \case
            Just chunk | not (B.null chunk) -> readReply (acc <> chunk)
            _ -> pure acc
    deviceAttributes s = case B.breakSubstring "\ESC[?" s of
      (_, rest) -> 'c' `B.elem` rest

-- | The reply to @CSI 16 t@ is @CSI 6 ; height ; width t@.
cellPixels :: B.ByteString -> Maybe (Int, Int)
cellPixels s = do
  let (_, rest) = B.breakSubstring "\ESC[6;" s
  (h, after) <- B.readInt (B.drop 4 rest)
  (w, _) <- B.readInt (B.drop 1 after)
  if w > 0 && h > 0 then Just (w, h) else Nothing

readSome :: Fd -> IO B.ByteString
readSome fd = do
  threadWaitRead fd
  allocaBytes 256 $ \buf -> do
    got <- fdReadBuf fd buf 256
    BS.packCStringLen (castPtr buf, fromIntegral got)

-- | A terminal that has gone is not an error: what follows a write still has to run.
writeAll :: B.ByteString -> IO ()
writeAll bytes = BS.useAsCStringLen bytes (\(start, len) -> go (castPtr start) len) `catch` \(_ :: IOException) -> pure ()
  where
    go _ 0 = pure ()
    go p left = do
      wrote <- fromIntegral <$> fdWriteBuf stdOutput p (fromIntegral left)
      go (p `plusPtr` wrote) (left - wrote)

-- * Sharing the terminal with Vty

-- | A Vty whose writes take our lock and keep the video placed after a redraw.
buildVty :: Screen -> IO V.Vty
buildVty screen = do
  settings <- defaultSettings
  input <- buildInput V.defaultConfig settings
  out <- buildOutput V.defaultConfig settings
  V.mkVtyFromPair input out
    { V.outputByteBuffer = \bytes -> withMVar (lock screen) $ \_ -> do
        V.outputByteBuffer out bytes
        readIORef (video screen) >>= writeAll . place (screenInfo screen)
    }

-- * Video

{- | The largest cell rectangle inside @area@ with the frame's aspect ratio,
centred.
-}
fit :: Info -> Rect -> (Int, Int) -> Rect
fit info (Rect x y cols rows) (w, h) = Rect (x + (cols - c) `div` 2) (y + (rows - r) `div` 2) c r
  where
    boxW = fromIntegral (cols * cellWidth info) :: Double
    boxH = fromIntegral (rows * cellHeight info)
    scale = min (boxW / fromIntegral (max 1 w)) (boxH / fromIntegral (max 1 h))
    cells size cell limit = max 1 (min limit (round (fromIntegral size * scale / fromIntegral cell)))
    c = cells w (cellWidth info) cols
    r = cells h (cellHeight info) rows

-- | Run a graphics command with the cursor at the frame's place, then put it back.
positioned :: Info -> Bool -> Rect -> (Int, Int) -> (B.ByteString -> B.ByteString) -> B.ByteString
positioned info under area size command =
  "\ESC7\ESC[" <> n (y + 1) <> ";" <> n (x + 1) <> "H"
    <> command ("c=" <> n c <> ",r=" <> n r <> ",C=1,z=" <> z)
    <> "\ESC8"
  where
    Rect x y c r = fit info area size
    -- Below INT32_MIN/2 is under cell backgrounds too.
    z = if under then "-1073741825" else "-1"

-- | Re-display the pixels already sent; cheap, and needed after a redraw.
place :: Info -> Video -> B.ByteString
place info v = case (region v, shown v) of
  (Just area, Just (i, size)) -> positioned info (beneath v) area size $ \geometry -> apc ("a=p,i=" <> n i <> ",p=1,q=2," <> geometry) ""
  _ -> ""

{- | Put the video beneath cell backgrounds, so that what is drawn over it is
solid. The cells it shows through must then have the terminal's own background.
-}
setBeneath :: Screen -> Bool -> IO ()
setBeneath screen under = do
  current <- beneath <$> readIORef (video screen)
  unless (current == under) . withMVar (lock screen) $ \_ -> do
    v <- readIORef (video screen)
    let v' = v{beneath = under}
    writeIORef (video screen) v'
    writeAll (place (screenInfo screen) v')

{- | Where the video goes; Nothing hides it (the pixels are kept).

Called after every event, so an unchanged view must not wait for the lock, which
a frame on a slow link holds for a while. Only this function changes the region.
-}
setVideo :: Screen -> Maybe Rect -> IO ()
setVideo screen area = do
  current <- region <$> readIORef (video screen)
  unless (current == area) . withMVar (lock screen) $ \_ -> do
    v <- readIORef (video screen)
    let v' = v{region = area}
    writeIORef (video screen) v'
    writeAll $ case area of
      Nothing | Just (i, _) <- shown v -> apc ("a=d,d=i,i=" <> n i <> ",q=2") ""
      _ -> place (screenInfo screen) v'

{- | Each frame goes into whichever of two images is not on screen, and the old
one is removed only afterwards: a terminal drops an image the moment it starts
receiving a new one under the same number.

mpv rewrites one shared object for every frame, while the terminal reads at its
own pace and unlinks what it has read. So each frame is copied into an object of
our own, used once.
-}
showFrame :: Screen -> Frame -> IO ()
showFrame screen f = withMVar (lock screen) $ \_ -> do
  v <- readIORef (video screen)
  let mpvObject = if fShared f then decodeName (fData f) else Nothing
      v' = v{shmName = mpvObject <|> shmName v}
      size = (fWidth f, fHeight f)
  case region v of
    -- Not on screen: dropped.
    Nothing -> writeIORef (video screen) v'
    Just area -> case mpvObject of
      Nothing
        | fShared f -> drop' v'
        | otherwise -> transmit screen v' area size False (fData f)
      Just path ->
        share v' (fWidth f * fHeight f * 3) ((Just <$> BS.readFile path) `catch` \(_ :: IOException) -> pure Nothing)
          >>= maybe (drop' v') (transmit screen v' area size True)
  where
    drop' v = writeIORef (video screen) v{held = held v + 1}
    decodeName = either (const Nothing) (Just . ("/dev/shm" <>) . B.unpack) . B64.decode

-- | Show a picture of our own making: width and height, then packed RGB24.
showPixels :: Screen -> (Int, Int) -> BS.ByteString -> IO ()
showPixels screen size@(w, h) rgb = withMVar (lock screen) $ \_ -> do
  v <- readIORef (video screen)
  forM_ (region v) $ \area ->
    if sharedMemory (screenInfo screen)
      then
        share v (w * h * 3) (pure (Just rgb))
          >>= maybe (writeIORef (video screen) v{held = held v + 1}) (transmit screen v area size True)
      else transmit screen v area size False (B64.encode rgb)

{- | Copy pixels into a shared object of our own and give its encoded name.
Nothing: drop this frame. The pixels are only fetched if they can be taken.
-}
share :: Video -> Int -> IO (Maybe BS.ByteString) -> IO (Maybe B.ByteString)
share v expected fetch = do
  -- The terminal unlinks what it has read, so an old copy still there means
  -- it is behind: drop this frame rather than take that one from under it.
  oldest <- ("/dev/shm/" <>) <$> ownName (copies v - kept)
  behind <- doesFileExist oldest
  raw <- if behind && held v < patience then pure Nothing else fetch
  case raw of
    -- A short read means mpv was between frames.
    Just bytes | BS.length bytes >= expected -> do
      name <- ownName (copies v)
      -- Only there if the terminal never will read it; this bounds what piles up.
      remove oldest
      let path = "/dev/shm/" <> name
      try (BS.writeFile path bytes) >>= \case
        -- No room: drop the frame rather than stop the video.
        Left (_ :: IOException) -> Nothing <$ remove path
        Right () -> pure (Just (B64.encode (B.pack ('/' : name))))
    _ -> pure Nothing

-- | Send a frame to the image that is not on screen, then remove the other.
transmit :: Screen -> Video -> Rect -> (Int, Int) -> Bool -> B.ByteString -> IO ()
transmit screen v area size@(w, h) shared payload = do
  let next = if fmap fst (shown v) == Just 1 then 2 else 1
      header geometry =
        "a=T,f=24,s=" <> n w <> ",v=" <> n h <> ",i=" <> n next <> ",p=1,q=2," <> geometry
          <> (if shared then ",t=s" else "")
      send geometry
        | shared = apc (header geometry) payload
        | otherwise = chunked (header geometry) payload
      old = maybe "" (\(i, _) -> apc ("a=d,d=i,i=" <> n i <> ",q=2") "") (shown v)
  writeAll (positioned (screenInfo screen) (beneath v) area size send <> old)
  writeIORef (video screen) v{shown = Just (next, size), copies = copies v + 1, held = 0}

-- | How many of our shared objects may exist at once.
kept :: Int
kept = 8

-- | How many frames to drop before giving up on a copy ever being read.
patience :: Int
patience = 60

ownName :: Int -> IO String
ownName k = (\pid -> "lazyfin-" <> show pid <> "-" <> show k) <$> getProcessID

remove :: FilePath -> IO ()
remove path = removeFile path `catch` \(_ :: IOException) -> pure ()

-- | Playback is over: free the images and mpv's shared memory object.
endVideo :: Screen -> IO ()
endVideo screen = withMVar (lock screen) $ \_ -> do
  v <- readIORef (video screen)
  writeAll (apc "a=d,d=I,i=1,q=2" "" <> apc "a=d,d=I,i=2,q=2" "")
  mapM_ remove (shmName v)
  forM_ [copies v - kept .. copies v] (ownName >=> remove . ("/dev/shm/" <>))
  writeIORef (video screen) noVideo{region = region v, beneath = beneath v, copies = copies v}

{- | The pixel size mpv should render for a region of this many cells. Capped:
inline transfer costs bandwidth, and past 720p the terminal only works harder.
-}
renderSize :: Info -> (Int, Int) -> (Int, Int)
renderSize info (cols, rows) = (even' width, even' (min (scaled h) (width * 3 `div` 4)))
  where
    -- A tall window gets black bars from 'fit' for free; rendering them would not be.
    width = scaled w
    w = cols * cellWidth info
    h = rows * cellHeight info
    limit = if sharedMemory info then 1280 else 480 :: Int
    shrink = min 1 (fromIntegral limit / fromIntegral (max 1 w)) :: Double
    scaled v = round (fromIntegral v * shrink)
    even' v = max 2 (v - v `mod` 2)

-- | The pixel size to render video at, leaving two rows for the controls.
videoBox :: Screen -> IO (Int, Int)
videoBox screen = do
  (cols, rows) <- readIORef (cells screen)
  pure (renderSize (screenInfo screen) (cols, max 1 (rows - 2)))

-- | What makes mpv render for this terminal, into its standard output.
videoArgs :: Screen -> IO [String]
videoArgs screen = do
  (cols, rows) <- readIORef (cells screen)
  (w, h) <- videoBox screen
  let info = screenInfo screen
  pure
    [ "--vo=kitty"
    , "--vo-kitty-use-shm=" <> (if sharedMemory info then "yes" else "no")
    , "--vo-kitty-width=" <> show w
    , "--vo-kitty-height=" <> show h
    , "--vo-kitty-cols=" <> show cols
    , "--vo-kitty-rows=" <> show rows
    , "--vo-kitty-alt-screen=no"
    , "--vo-kitty-config-clear=no"
    , "--force-window=no"
    , "--sws-fast=yes"
    ]

{- | Pull complete frames out of mpv's output, returning the unfinished tail.
Cursor movement, mode changes and deletes are all discarded.
-}
parseFrames :: B.ByteString -> ([Frame], B.ByteString)
parseFrames input = case B.breakSubstring start input of
  (before, rest)
    | B.null rest -> ([], B.takeEnd (min 2 (B.length before)) before) -- a split introducer
    | otherwise -> case command rest of
        Nothing -> ([], rest)
        Just (keys, payload, after)
          | lookup "a" keys /= Just "T" -> parseFrames after
          | lookup "t" keys == Just "s" -> emit keys True payload after
          | otherwise -> chunks keys [payload] (lookup "m" keys) after rest
  where
    start = "\ESC_G"
    command s = do
      let (body, end) = B.breakSubstring "\ESC\\" (B.drop (B.length start) s)
      guard (not (B.null end))
      let (header, payload) = B.break (== ';') body
          keys = [(k, B.drop 1 v) | pair <- B.split ',' header, let (k, v) = B.break (== '=') pair]
      pure (keys, B.drop 1 payload, B.drop 2 end)
    emit keys shared payload after =
      let (more, tail') = parseFrames after
          frame = Frame <$> number "s" keys <*> number "v" keys <*> pure shared <*> pure payload
       in (maybe more (: more) frame, tail')
    number k keys = fst <$> (lookup k keys >>= B.readInt)
    -- An inline frame continues in further commands until one says m=0.
    chunks keys got (Just "1") s whole = case B.breakSubstring start s of
      (_, next) -> case command next of
        Nothing -> ([], whole)
        Just (ks, payload, after) -> chunks keys (payload : got) (lookup "m" ks) after whole
    chunks keys got _ after _ = emit keys False (B.concat (reverse got)) after

apc :: B.ByteString -> B.ByteString -> B.ByteString
apc header payload = "\ESC_G" <> header <> (if B.null payload then "" else ";" <> payload) <> "\ESC\\"

-- | The protocol limits one command's payload to 4096 bytes.
chunked :: B.ByteString -> B.ByteString -> B.ByteString
chunked header payload = go True payload
  where
    go first s =
      let (now, later) = B.splitAt 4096 s
          more = if B.null later then "m=0" else "m=1"
          keys = if first then header <> "," <> more else more <> ",q=2"
       in apc keys now <> if B.null later then "" else go False later

n :: Int -> B.ByteString
n = B.pack . show

-- * Still images (posters)

{- | Upload RGB pixels as image @i@, to be shown by 'placeholderRows' of the same
size. The terminal scales to fit the cells, keeping the aspect ratio.
-}
sendImage :: Screen -> Int -> (Int, Int) -> (Int, Int) -> BS.ByteString -> IO ()
sendImage screen i (cols, rows) (w, h) rgb = withMVar (lock screen) $ \_ -> do
  modifyIORef' (stills screen) (IntSet.insert i)
  writeAll $
    chunked
      ("a=T,U=1,f=24,i=" <> n i <> ",s=" <> n w <> ",v=" <> n h <> ",c=" <> n cols <> ",r=" <> n rows <> ",q=2")
      (B64.encode rgb)

dropImages :: Screen -> [Int] -> IO ()
dropImages screen ids = unless (null ids) $ withMVar (lock screen) $ \_ -> do
  modifyIORef' (stills screen) (\held -> foldr IntSet.delete held ids)
  writeAll (deleteImages ids)

deleteImages :: [Int] -> B.ByteString
deleteImages ids = mconcat [apc ("a=d,d=I,i=" <> n i <> ",q=2") "" | i <- ids]

{- | Text that the terminal replaces with image cells. Each row's first cell
names its row; the rest follow on. The text colour must be the image number.
-}
placeholderRows :: Int -> Int -> [T.Text]
placeholderRows cols rows =
  [ T.pack ('\x10EEEE' : mark : '\x305' : replicate (cols - 1) '\x10EEEE') | mark <- take rows rowMarks ]

-- | The most rows 'placeholderRows' can number.
placeholderMax :: Int
placeholderMax = length rowMarks

-- | Row numbers, as the combining marks the protocol assigns to them.
rowMarks :: String
rowMarks =
  "\x305\x30D\x30E\x310\x312\x33D\x33E\x33F\x346\x34A\x34B\x34C\x350\x351\x352\x357\x35B\x363\x364\x365\x366\x367\x368\x369\x36A\x36B\x36C\x36D\x36E\x36F\x483\x484\x485\x486\x487\x592\x593\x594\x595\x597"

{- | Remove the shared objects of Lazyfins that were killed before they could:
those named as ours are, for a process that no longer exists. mpv's own object
is left alone, as its name does not say whose it is.
-}
sweep :: FilePath -> IO ()
sweep dir = do
  names <- listDirectory dir `catch` \(_ :: IOException) -> pure []
  forM_ names $ \name -> forM_ (maker name) $ \pid -> do
    running <- doesDirectoryExist ("/proc/" <> pid)
    unless running $ remove (dir <> "/" <> name)
  where
    maker name = stripPrefix "lazyfin-" name >>= \rest -> case stripPrefix "probe-" rest of
      Just pid | number pid -> Just pid
      _ | (pid, '-' : k) <- break (== '-') rest, number pid, number k -> Just pid
      _ -> Nothing
    number s = not (null s) && all isDigit s

-- | Leave nothing behind: every image, and the video's shared memory.
release :: Screen -> IO ()
release screen = do
  setVideo screen Nothing
  endVideo screen
  withMVar (lock screen) $ \_ -> do
    -- Posters are virtual placements, which "delete all" does not reach.
    held <- readIORef (stills screen)
    writeAll (deleteImages (IntSet.toList held) <> apc "a=d,d=A,q=2" "")
