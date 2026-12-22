-- | Pure half of mpv's JSON IPC.
module Playback.Protocol
  ( MpvState (..),
    initialState,
    step,
    endReason,
    setupCommands,
    loadedCommands,
    encodeCommand,
    chapterAt,
    chapterTarget,
    stripApiKey,
  )
where

import Data.Aeson
import Data.Aeson.Types (Parser, parseMaybe)
import Data.Maybe (fromMaybe, listToMaybe, mapMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Core.Types

data MpvState = MpvState
  { loaded :: Bool,
    status :: PlayerStatus,
    ended :: Maybe EndReason,
    -- | mpv keeps the volume while muted; the status shows 0 then.
    volume :: Int,
    muted :: Bool,
    chapters :: [Chapter]
  }
  deriving stock (Eq, Show)

-- | Position starts at the resume point, so a failed load never reports 0.
initialState :: PlayRequest -> MpvState
initialState r =
  MpvState False start Nothing 100 False (playChapters r)
  where
    start =
      PlayerStatus (playStart r) Nothing False [] (playSpeed r) 100 (chapterAt (playChapters r) (playStart r))

-- | The chapter containing a position; chapters are in ascending order.
chapterAt :: [Chapter] -> Double -> Maybe Int
chapterAt cs t = case length (takeWhile ((<= t + 0.5) . chapterStart) cs) of
  0 -> Nothing
  n -> Just (n - 1)

-- | Where 'ChapterStep' goes. Stepping back from well inside a chapter first
-- returns to its start. 'Nothing' past the last chapter.
chapterTarget :: [Chapter] -> Double -> Int -> Maybe Double
chapterTarget cs t n
  | i < 0 = Just 0
  | otherwise = case drop i cs of
      c : _ -> Just (chapterStart c)
      [] -> Nothing
  where
    current = maybe (-1) id (chapterAt cs t)
    inside = maybe False (\c -> t - chapterStart c > 3) (listToMaybe (drop current cs))
    i
      | n < 0 && current >= 0 && inside = current + n + 1
      | otherwise = current + n

-- | Apply one message from mpv. Unknown or unparsable input changes nothing.
step :: Value -> MpvState -> MpvState
step v s = derive (fromMaybe s (parseMaybe (withObject "mpv" message) v))
  where
    derive n =
      n
        { status =
            (status n)
              { statusVolume = if muted n then 0 else volume n,
                statusChapter = chapterAt (chapters n) (statusPosition (status n))
              }
        }
    message o =
      (o .:? "event" :: Parser (Maybe Text)) >>= \case
        Just "file-loaded" -> pure s {loaded = True}
        Just "end-file" -> do
          reason <- o .: "reason"
          err <- o .:? "file_error"
          pure s {ended = endFile reason err}
        Just "property-change" -> do
          name <- o .: "name"
          o .:? "data" >>= maybe (pure s) (property name)
        _ -> pure s
    st0 = status s
    property :: Text -> Value -> Parser MpvState
    property name d = case name of
      "time-pos" -> with (\x -> st0 {statusPosition = max 0 x}) <$> parseJSON d
      "duration" -> with (\x -> st0 {statusDuration = Just x}) <$> parseJSON d
      "pause" -> with (\x -> st0 {statusPaused = x}) <$> parseJSON d
      "speed" -> with (\x -> st0 {statusSpeed = x}) <$> parseJSON d
      "volume" -> (\x -> s {volume = round (x :: Double)}) <$> parseJSON d
      "mute" -> (\x -> s {muted = x}) <$> parseJSON d
      "track-list" -> with (\xs -> st0 {statusTracks = mapMaybe (parseMaybe track) xs}) <$> parseJSON d
      _ -> pure s
    with :: (a -> PlayerStatus) -> a -> MpvState
    with f x = s {status = f x}
    endFile :: Text -> Maybe Text -> Maybe EndReason
    endFile reason err = case reason of
      "eof" -> Just Finished
      "error" -> Just (Failed (fromMaybe "playback error" err))
      "redirect" -> Nothing
      _ -> Just Stopped
    track = withObject "track" $ \o -> do
      kind <-
        o .: "type" >>= \case
          "audio" -> pure AudioTrack
          "sub" -> pure SubtitleTrack
          (_ :: Text) -> fail "not selectable"
      i <- o .: "id"
      name <- o .:? "title"
      lang <- o .:? "lang"
      codec <- o .:? "codec"
      sel <- o .:? "selected" .!= False
      let parts = [x | Just x <- [lang, name]]
          text
            | null parts = fromMaybe ("Track " <> T.pack (show i)) codec
            | otherwise = T.intercalate " · " parts
      pure (Track i kind text sel lang)

-- | Reason to report once the IPC connection is gone; 'Nothing' for the
-- exit code means mpv had to be killed.
endReason :: Maybe Int -> MpvState -> EndReason
endReason code s = case ended s of
  Just r -> r
  Nothing -> case code of
    Just 0 -> Stopped
    Just n -> Failed ("mpv exited with status " <> T.pack (show n))
    Nothing -> Failed "lost connection to mpv"

cmd :: [Value] -> Value
cmd args = object ["command" .= args]

str :: Text -> Value
str = String

-- | Sent right after connecting; the header must precede @loadfile@.
setupCommands :: PlayRequest -> [Value]
setupCommands r =
  [ cmd [str "observe_property", toJSON (i :: Int), str name]
    | (i, name) <- zip [1 ..] ["time-pos", "duration", "pause", "track-list", "speed", "volume", "mute"]
  ]
    <> [ set "http-header-fields" (toJSON [reveal (playAuthHeader r)]),
         set "force-media-title" (str (playTitle r))
       ]
    <> [set "start" (str (T.pack (show (playStart r)))) | playStart r > 0]
    <> [set "speed" (toJSON (playSpeed r)) | playSpeed r /= 1]
    <> [cmd [str "loadfile", str (stripApiKey (playUrl r))]]
  where
    set name value = cmd [str "set_property", str name, value]

-- | External subtitles first, in order, so that their mpv ids are known when
-- the initial tracks are selected.
loadedCommands :: PlayRequest -> [Value]
loadedCommands r =
  [ cmd ([str "sub-add", str (stripApiKey u), str "auto", str t] <> [str l | Just l <- [lang]])
    | ExternalSubtitle u t lang <- playSubtitles r
  ]
    <> [select AudioTrack (Just i) | Just i <- [playAudioTrack r]]
    <> [select SubtitleTrack (if i == 0 then Nothing else Just i) | Just i <- [playSubtitleTrack r]]

select :: TrackKind -> Maybe Int -> Value
select k i =
  cmd [str "set_property", str (if k == AudioTrack then "aid" else "sid"), maybe (str "no") toJSON i]

-- | 'Nothing': nothing to do.
encodeCommand :: MpvState -> PlayerCommand -> Maybe Value
encodeCommand s = \case
  TogglePause -> just [str "cycle", str "pause"]
  SetPaused b -> set "pause" (Bool b)
  SeekBy n -> just [str "seek", toJSON n, str "relative"]
  SeekTo n -> just [str "seek", toJSON n, str "absolute"]
  CycleAudio -> just [str "cycle", str "aid"]
  CycleSubtitle -> just [str "cycle", str "sid"]
  SetSpeed x -> set "speed" (toJSON (min 4 (max 0.25 x)))
  SetVolume v -> set "volume" (toJSON (min 100 (max 0 v)))
  ToggleMute -> just [str "cycle", str "mute"]
  ChapterStep n
    -- Without server chapters, leave it to whatever the file has.
    | null (chapters s) -> just [str "add", str "chapter", toJSON n]
    | otherwise ->
        (\t -> cmd [str "seek", toJSON t, str "absolute+exact"])
          <$> chapterTarget (chapters s) (statusPosition (status s)) n
  SelectTrack k i -> Just (select k i)
  Quit -> just [str "quit"]
  where
    just = Just . cmd
    set name value = just [str "set_property", str name, value]

-- | Jellyfin puts @api_key@ into transcoding URLs. We authenticate by header,
-- so drop it: the URL is visible to mpv scripts and MPRIS.
stripApiKey :: Text -> Text
stripApiKey u = case T.breakOn "?" u of
  (_, "") -> u
  (base, query) ->
    let kept = filter (not . isKey) (T.splitOn "&" (T.drop 1 query))
     in if null kept then base else base <> "?" <> T.intercalate "&" kept
  where
    isKey p = T.toLower (T.takeWhile (/= '=') p) `elem` ["api_key", "apikey"]

