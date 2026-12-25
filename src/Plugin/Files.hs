{- | @lazyfin.files@: what the comments at the top of a plugin's file name, and
nothing else; see docs/PLUGINS.md. It runs in the plugin's own process, so the
bytes are not passed through Lazyfin.

Every path is checked, and then opened, in its canonical form.
-}
module Plugin.Files (addFiles) where

import Control.Exception
import Control.Monad
import qualified Data.ByteString as B
import qualified Data.ByteString.Char8 as B8
import Data.Foldable (for_)
import Data.List (sort)
import Data.Maybe (catMaybes, fromMaybe)
import Data.Text (Text)
import qualified Data.Text as T
import Data.Text.Encoding (encodeUtf8)
import Foreign.C.Error (eNOENT, getErrno)
import Foreign.C.String (CString)
import Foreign.Marshal.Alloc (free)
import Foreign.Ptr (nullPtr)
import qualified GHC.Foreign
import GHC.IO.Encoding (getFileSystemEncoding)
import GHC.IO.Exception (ioe_description)
import qualified HsLua.Core as Lua
import System.Directory (XdgDirectory (XdgConfig, XdgData), getHomeDirectory, getXdgDirectory)
import System.FilePath (takeDirectory)
import System.IO
import System.Posix.ByteString (RawFilePath)
import System.Posix.Directory.ByteString (closeDirStream, openDirStream, readDirStream)
import System.Posix.Files.ByteString
import System.Posix.IO.ByteString
import System.Posix.Types (FileMode)

foreign import ccall safe "stdlib.h realpath"
  c_realpath :: CString -> CString -> IO CString

-- | The most one read gives.
most :: Int
most = 64 * 1024 * 1024

{- | Add @lazyfin.files@ for the plugin in this file, with these contents.
@moving@ is told of bytes that take a while to handle.
-}
addFiles :: FilePath -> B.ByteString -> (Int -> IO ()) -> Lua.LuaE Lua.Exception ()
addFiles plugin source moving = do
  _ <- Lua.getglobal "lazyfin"
  Lua.newtable
  offer "list" $ \asked ->
    perform False asked (fmap (Right . sort) . entries) $ \names -> do
      Lua.newtable
      for_ (zip [1 ..] names) $ \(i, n) -> Lua.pushstring n >> Lua.rawseti (-2) i
      pure 1
  offer "size" $ \asked ->
    perform False asked sizeOf (\n -> 1 <$ Lua.pushinteger (fromIntegral n))
  offer "read" $ \asked -> do
    offset <- count 2
    wanted <- count 3
    case (,) <$> offset <*> wanted of
      Nothing -> failure "an offset and a length are whole numbers from 0"
      Just (from, upto) ->
        perform False asked (part (fromMaybe 0 from) (maybe (most + 1) (min (most + 1)) upto)) $
          \bytes -> 1 <$ Lua.pushstring bytes
  offer "write" $ \asked ->
    Lua.tostring 2 >>= \case
      Nothing -> failure "what is written is a string"
      Just bytes -> perform True asked (replace bytes) (\() -> 1 <$ Lua.pushboolean True)
  Lua.setfield (-2) "files"
  Lua.pop 1
  where
    declared = declaredFiles source
    offer name act = do
      Lua.pushHaskellFunction $ Lua.tostring 1 >>= maybe (failure "a path is a string") act
      Lua.setfield (-2) name
    failure :: Text -> Lua.LuaE Lua.Exception Lua.NumResults
    failure why = 2 <$ (Lua.pushnil >> Lua.pushstring (encodeUtf8 why))
    -- Check the path, do this with the file it means, and hand back the result.
    perform writing asked act done =
      Lua.liftIO (try (permit plugin declared writing asked >>= either (pure . Left) act)) >>= \case
        Left (e :: IOException) -> failure (T.pack (ioe_description e))
        Right result -> either failure done result
    -- An argument that may be left out; Nothing if it is no count.
    count :: Lua.StackIndex -> Lua.LuaE Lua.Exception (Maybe (Maybe Int))
    count n =
      Lua.isnoneornil n >>= \case
        True -> pure (Just Nothing)
        False -> Lua.tointeger n >>= \i -> pure (Just . fromIntegral <$> mfilter (>= 0) i)
    sizeOf path = do
      info <- getSymbolicLinkStatus path
      pure $ if isRegularFile info then Right (fileSize info) else Left "not a file"
    part from upto path = withRegular path ReadOnly Nothing $ \h size -> do
      moving (fromIntegral (max 0 (min (size - toInteger from) (toInteger (min upto most)))))
      when (from > 0) $ hSeek h AbsoluteSeek (toInteger from)
      got <- upTo h upto
      pure $ if B.length got > most then Left "more than 64 MiB: read it in parts" else Right got
    replace bytes path = withRegular path WriteOnly (Just 0o666) $ \h _ -> do
      moving (B.length bytes)
      hSetFileSize h 0
      Right <$> B.hPut h bytes
    -- A size can be wrong (those in /sys are): read until there is no more.
    upTo h wanted = B.concat <$> go wanted
      where
        go 0 = pure []
        go left = do
          chunk <- B.hGet h (min left 1048576)
          if B.null chunk then pure [] else (chunk :) <$> go (left - B.length chunk)

{- | The @-- read:@ and @-- write:@ lines in the comments at the top of a file:
whether it may be written, and what is named.
-}
declaredFiles :: B.ByteString -> [(Bool, RawFilePath)]
declaredFiles source =
  [ (writes, B8.strip path)
  | line <- takeWhile heading (map B8.strip (B8.lines source))
  , let comment = B8.strip (B.drop 2 line)
  , (writes, Just path) <- [(False, B.stripPrefix "read:" comment), (True, B.stripPrefix "write:" comment)]
  ]
  where
    heading l = B.null l || "--" `B.isPrefixOf` l

-- | The canonical path of what was asked for, or why it may not be touched.
permit :: FilePath -> [(Bool, RawFilePath)] -> Bool -> RawFilePath -> IO (Either Text RawFilePath)
permit plugin declared writing asked = do
  home <- getHomeDirectory >>= raw
  let absolute path
        | B.elem 0 path = Nothing
        | Just rest <- B.stripPrefix "~/" path = Just (home <> "/" <> rest)
        | "/" `B.isPrefixOf` path = Just path
        | otherwise = Nothing
  case absolute asked of
    Nothing -> pure (Left "a path is absolute or starts with ~/")
    Just full ->
      canonical full >>= \case
        Nothing -> pure (Left "that path cannot be followed")
        Just real -> do
          roots <- forM declared $ \(writes, path) -> (writes,) <$> maybe (pure Nothing) canonical (absolute path)
          let covering = [writes | (writes, Just root) <- roots, within root real]
          private <- kept plugin real
          pure $ case () of
            _ | private -> Left "Lazyfin keeps that to itself"
              | null covering -> Left "this plugin does not name that file"
              | writing, not (or covering) -> Left "this plugin names that file only to read it"
              | otherwise -> Right real

{- | Whether this is out of every plugin's reach: Lazyfin's configuration (the
session token, and the plugins, so none can name itself more), the plugins'
secrets, wherever links have put any of them, and /proc.
-}
kept :: FilePath -> RawFilePath -> IO Bool
kept plugin real = do
  config <- getXdgDirectory XdgConfig "lazyfin" >>= raw
  secrets <- getXdgDirectory XdgData "lazyfin/secrets" >>= raw
  folder <- raw (takeDirectory plugin)
  let folders = [config, config <> "/plugins", folder, secrets]
  inside <- forM folders $ \dir -> do
    names <- entries dir `catch` \(_ :: IOException) -> pure []
    pure (map ((dir <> "/") <>) names)
  private <- ("/proc" :) . catMaybes <$> mapM (follow (40 :: Int)) (folders ++ concat inside)
  -- By the file itself too: a hard link, or a name in other capitals.
  theirs <- catMaybes <$> mapM identity private
  above <- catMaybes <$> mapM identity (ancestors real)
  pure $ any (`within` real) private || any (`elem` theirs) above
  where
    -- Where a chain of links ends, even with nothing there yet.
    follow hops path =
      try (readSymbolicLink path) >>= \case
        Right to
          | hops > 0 -> follow (hops - 1) (if "/" `B.isPrefixOf` to then to else fst (B8.spanEnd (/= '/') path) <> to)
        (_ :: Either IOException RawFilePath) -> canonical path
    identity path =
      try (getFileStatus path) >>= \case
        Left (_ :: IOException) -> pure Nothing
        Right info -> pure (Just (deviceID info, fileID info))
    ancestors path = path : [a | path /= "/", a <- ancestors (parent path)]
    parent path = case B8.dropWhileEnd (== '/') (fst (B8.spanEnd (/= '/') path)) of
      "" -> "/"
      up -> up

within :: RawFilePath -> RawFilePath -> Bool
within root path = path == root || (if "/" `B.isSuffixOf` root then root else root <> "/") `B.isPrefixOf` path

{- | An absolute path with its symlinks and @..@ followed as the system would;
what does not exist yet is kept as written. Nothing if that part climbs back up,
or the path cannot be followed for another reason.
-}
canonical :: RawFilePath -> IO (Maybe RawFilePath)
canonical path = do
  found <- B.useAsCString path (\name -> c_realpath name nullPtr)
  if found /= nullPtr
    then Just <$> B.packCString found `finally` free found
    else do
      errno <- getErrno
      case B8.spanEnd (/= '/') (B8.dropWhileEnd (== '/') path) of
        (up, name)
          | errno /= eNOENT || B.null up || name == ".." -> pure Nothing
          | otherwise -> fmap (`under` name) <$> canonical up
  where
    under dir name
      | name == "." = dir
      | "/" `B.isSuffixOf` dir = dir <> name
      | otherwise = dir <> "/" <> name

-- | The names in a folder.
entries :: RawFilePath -> IO [RawFilePath]
entries dir = bracket (openDirStream dir) closeDirStream next
  where
    next stream =
      readDirStream stream >>= \case
        "" -> pure []
        name
          | name `elem` [".", ".."] -> next stream
          | otherwise -> (name :) <$> next stream

-- | Open a plain file, never through a link and never waiting on a pipe; with its size.
withRegular :: RawFilePath -> OpenMode -> Maybe FileMode -> (Handle -> Integer -> IO a) -> IO a
withRegular path mode creating use = do
  fd <- openFd path mode defaultFileFlags{nofollow = True, nonBlock = True, noctty = True, creat = creating}
  (info, h) <-
    ( do
        info <- getFdStatus fd
        unless (isRegularFile info) $ ioError (userError "not a file")
        (info,) <$> fdToHandle fd
      )
      `onException` closeFd fd
  use h (toInteger (fileSize info)) `finally` hClose h

raw :: FilePath -> IO RawFilePath
raw path = getFileSystemEncoding >>= \encoding -> GHC.Foreign.withCString encoding path B.packCString
