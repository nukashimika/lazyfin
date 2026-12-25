-- | Turning PlaybackInfo into a 'PlayRequest': our mpv device profile, stream
-- choice, and the mapping between Jellyfin stream indexes and mpv track ids.
-- Pure.
module Jellyfin.Negotiate
  ( deviceProfile
  , chooseStreams
  , playbackBody
  , MediaSource (..)
  , Info (..)
  , Plan (..)
  , plan
  , reportBody
  ) where

import Control.Applicative ((<|>))
import Core.Types
import Data.Aeson
import Data.Aeson.Types (Parser)
import Data.List (elemIndex, find, sortOn)
import Data.Maybe (catMaybes, fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Text.Read (readMaybe)
import Jellyfin.Wire (secondsToTicks)

-- | Both players decode through FFmpeg, so only the bitrate cap forces a transcode.
-- ponytail: claims HDR too; the native engine maps HDR10, Dolby Vision is untested (N43).
deviceProfile :: Maybe Int -> Value
deviceProfile cap =
  object
    [ "Name" .= t "Lazyfin"
    , "MaxStreamingBitrate" .= bitrate
    , "MaxStaticBitrate" .= bitrate
    , "MaxStaticMusicBitrate" .= bitrate
    , "DirectPlayProfiles" .= [object ["Type" .= t "Video"], object ["Type" .= t "Audio"]]
    , "TranscodingProfiles"
        .= [ object
              [ "Type" .= t "Video"
              , "Container" .= t "ts"
              , "Protocol" .= t "hls"
              , "VideoCodec" .= t "h264"
              , "AudioCodec" .= t "aac,mp3,ac3"
              , "Context" .= t "Streaming"
              , "BreakOnNonKeyFrames" .= True
              ]
           , object
              [ "Type" .= t "Audio"
              , "Container" .= t "mp3"
              , "Protocol" .= t "http"
              , "AudioCodec" .= t "mp3"
              , "Context" .= t "Streaming"
              ]
           ]
    , "SubtitleProfiles"
        .= ( [subtitle f "Embed" | f <- ["srt", "subrip", "ass", "ssa", "vtt", "mov_text", "pgssub", "pgs", "dvdsub", "vobsub", "dvbsub"]]
              <> [subtitle f "External" | f <- ["srt", "subrip", "ass", "ssa", "vtt"]]
           )
    ]
  where
    bitrate = fromMaybe 200_000_000 cap
    subtitle :: Text -> Text -> Value
    subtitle format method = object ["Format" .= format, "Method" .= method]
    t = id @Text

-- | Audio and subtitle stream to ask for: explicit choice, then preference.
-- Audio 'Nothing' leaves it to the server; subtitle @Just (-1)@ is off.
chooseStreams :: Prefs -> PlayOptions -> [MediaStream] -> (Maybe Int, Maybe Int)
chooseStreams prefs options streams =
  ( optAudioStream options <|> (streamIndex <$> preferred AudioTrack (prefAudioLanguage prefs))
  , optSubtitleStream options <|> Just (if prefSubtitles prefs then subtitle else -1)
  )
  where
    of' kind = [s | s <- streams, streamKind s == kind]
    preferred kind language = language >>= \l -> find ((== Just l) . streamLanguage) (of' kind)
    subtitle =
      maybe (-1) streamIndex $
        preferred SubtitleTrack (prefSubtitleLanguage prefs)
          <|> find streamDefault (of' SubtitleTrack)
          <|> case prefSubtitleLanguage prefs of
            Nothing -> first (of' SubtitleTrack)
            Just _ -> Nothing
    first = foldr (const . Just) Nothing

-- | PlaybackInfoDto. @live@ (channels) always goes through the server's
-- stream: the source path may point at a third party.
playbackBody :: Maybe Int -> PlayOptions -> (Maybe Int, Maybe Int) -> Bool -> Value
playbackBody cap options (audio, subtitle) live =
  object . catMaybes $
    [ Just ("DeviceProfile" .= deviceProfile cap)
    , ("MaxStreamingBitrate" .=) <$> cap
    , ("AudioStreamIndex" .=) <$> audio
    , ("SubtitleStreamIndex" .=) <$> subtitle
    , Just ("EnableDirectPlay" .= not (live || force))
    , Just ("EnableDirectStream" .= not force)
    , Just ("EnableTranscoding" .= True)
    , Just ("AllowVideoStreamCopy" .= not force)
    , Just ("AutoOpenLiveStream" .= True)
    ]
  where
    force = optForceTranscode options

-- | PlaybackInfoResponse
data Info = Info
  { infoSession :: Maybe Text
  , infoError :: Maybe Text
  , infoSources :: [MediaSource]
  }

-- | MediaSourceInfo
data MediaSource = MediaSource
  { sourceId :: Text
  , sourceDirect :: Bool
  , sourceTranscodingUrl :: Maybe Text
  , sourceLiveStream :: Maybe Text
  , sourceDefaultAudio :: Maybe Int
  , sourceStreams :: [Stream]
  }

data Stream = Stream
  { index :: Int
  , kind :: Text
  , external :: Bool
  , title :: Text
  , language :: Maybe Text
  , delivery :: Maybe Text -- ^ server-relative URL of a separately served subtitle
  }

instance FromJSON Info where
  parseJSON = withObject "PlaybackInfoResponse" $ \o ->
    Info <$> o .:? "PlaySessionId" <*> o .:? "ErrorCode" <*> o .:? "MediaSources" .!= []

instance FromJSON MediaSource where
  parseJSON = withObject "MediaSourceInfo" $ \o ->
    MediaSource
      <$> o .: "Id"
      <*> o .:? "SupportsDirectPlay" .!= False
      <*> o .:? "TranscodingUrl"
      <*> o .:? "LiveStreamId"
      <*> o .:? "DefaultAudioStreamIndex"
      <*> (o .:? "MediaStreams" .!= [] >>= traverse stream)
    where
      stream :: Value -> Parser Stream
      stream = withObject "MediaStream" $ \o -> do
        i <- o .: "Index"
        k <- o .:? "Type" .!= ""
        ext <- o .:? "IsExternal" .!= False
        name <- o .:? "DisplayTitle" .!= ""
        lang <- o .:? "Language"
        method <- o .:? "DeliveryMethod"
        url <- o .:? "DeliveryUrl"
        thirdParty <- o .:? "IsExternalUrl" .!= False
        pure . Stream i k ext name lang $
          if method == Just ("External" :: Text) && not thirdParty then url else Nothing

-- | What to play and how to talk about it afterwards.
data Plan = Plan
  { planMethod :: PlayMethod
  , planSource :: Text
  , planSession :: Text
  , planLiveStream :: Maybe Text
  , planPath :: Maybe Text
    -- ^ Server-relative transcoding URL; 'Nothing': build the static stream.
  , planSubtitles :: [ExternalSubtitle] -- ^ URLs still server-relative
  , planAudioTrack :: Maybe Int
  , planOriginalAudio :: (Maybe Int, Maybe Text)
    -- ^ The audio asked for, as the file has it: which of its own audio
    -- tracks (from 1), and the language.
  , planSubtitleTrack :: Maybe Int
  , planStreams :: [Track] -> (Maybe Int, Maybe Int)
    -- ^ mpv's tracks to (audio, subtitle) stream indexes; subtitle -1 is off.
  }

plan :: (Maybe Int, Maybe Int) -> Info -> Either ApiError Plan
plan (wantAudio, wantSubtitle) info = do
  mapM_ (Left . NotAllowed . refusal) (infoError info)
  (source, session) <- case (infoSources info, infoSession info) of
    (s : _, Just p) -> Right (s, p)
    _ -> Left (BadResponse "no playable media source")
  method <- case sourceTranscodingUrl source of
    _ | sourceDirect source -> Right DirectPlay
    Just url -> Right (if remux url then DirectStream else Transcode)
    Nothing -> Left (NotAllowed "the server offers no stream this account may play")
  let streams = sortOn index (sourceStreams source)
      embedded k = [index s | s <- streams, kind s == k, not (external s)]
      served =
        [ (index s, ExternalSubtitle url (title s) (language s))
        | s <- streams
        , kind s == "Subtitle"
        , method /= DirectPlay || external s
        , Just url <- [delivery s]
        ]
      direct = method == DirectPlay
      -- Stream indexes in mpv id order (ids start at 1).
      audios = if direct then embedded "Audio" else []
      subtitles = (if direct then embedded "Subtitle" else []) <> map fst served
      audio = wantAudio <|> sourceDefaultAudio source
      -- A transcoding URL says which track the server is really converting.
      heard = (sourceTranscodingUrl source >>= lookup "AudioStreamIndex" . urlParams >>= readIndex) <|> audio
      readIndex = readMaybe . T.unpack
      mpvId i ids = (+ 1) <$> elemIndex i ids
      at ids n = if n >= 1 then lookup n (zip [1 ..] ids) else Nothing
      selected k tracks = trackId <$> find (\t -> trackKind t == k && trackSelected t) tracks
  Right
    Plan
      { planMethod = method
      , planSource = sourceId source
      , planSession = session
      , planLiveStream = sourceLiveStream source
      , planPath = if direct then Nothing else sourceTranscodingUrl source
      , planSubtitles = map snd served
      -- mpv picks by the file's flags, so the server's choice has to be said.
      , planAudioTrack = audio >>= (`mpvId` audios)
      , planOriginalAudio =
          ( heard >>= (`mpvId` embedded "Audio")
          , heard >>= \i -> find ((== i) . index) streams >>= language
          )
      , planSubtitleTrack = case wantSubtitle of
          Just (-1) -> Just 0
          Just i -> mpvId i subtitles <|> if direct then Nothing else Just 0
          Nothing -> Nothing
      , planStreams = \tracks ->
          if null tracks
            then (audio, wantSubtitle)
            else
              ( (selected AudioTrack tracks >>= at audios) <|> audio
              , case selected SubtitleTrack tracks of
                  Just n -> at subtitles n
                  -- Nothing selected in mpv: off, unless burned into the picture.
                  Nothing
                    | not direct, Just i <- wantSubtitle, i `notElem` subtitles -> Just i
                    | otherwise -> Just (-1)
              )
      }
  where
    refusal = \case
      "NotAllowed" -> "playback is not allowed for this account"
      "NoCompatibleStream" -> "no compatible stream"
      "RateLimitExceeded" -> "too many streams"
      code -> code

-- | The server does not say whether a transcoding URL re-encodes the picture.
-- Read it from the reasons: container or audio trouble alone means it is copied.
remux :: Text -> Bool
remux url =
  not ("allowVideoStreamCopy=false" `T.isInfixOf` url)
    && not (null reasons)
    && all (\r -> r == "ContainerNotSupported" || "Audio" `T.isPrefixOf` r || r == "SecondaryAudioNotSupported") reasons
  where
    reasons =
      [ r
      | ("TranscodeReasons", value) <- urlParams url
      , r <- T.splitOn "," (T.replace "%2C" "," value)
      , not (T.null r)
      ]

urlParams :: Text -> [(Text, Text)]
urlParams url =
  [ (name, T.drop 1 value)
  | part <- T.splitOn "&" (T.drop 1 (T.dropWhile (/= '?') url))
  , let (name, value) = T.breakOn "=" part
  ]

-- | PlaybackStartInfo, PlaybackProgressInfo or PlaybackStopInfo.
reportBody :: Text -> Plan -> ReportState -> PlayerStatus -> Value
reportBody item p state status =
  object $
    [ "ItemId" .= item
    , "MediaSourceId" .= planSource p
    , "PlaySessionId" .= planSession p
    , "PositionTicks" .= secondsToTicks (statusPosition status)
    ]
      <> ["LiveStreamId" .= live | Just live <- [planLiveStream p]]
      <> case state of
        ReportStopped -> ["Failed" .= False]
        ReportFailed -> ["Failed" .= True]
        _ ->
          [ "IsPaused" .= statusPaused status
          , "CanSeek" .= True
          , "PlayMethod" .= show (planMethod p)
          , "VolumeLevel" .= statusVolume status
          ]
            <> ["AudioStreamIndex" .= a | Just a <- [audio]]
            <> ["SubtitleStreamIndex" .= s | Just s <- [subtitle]]
  where
    (audio, subtitle) = planStreams p (statusTracks status)
