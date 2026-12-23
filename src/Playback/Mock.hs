-- | A player without mpv: one tick per second, obeys the commands. For UI work.
module Playback.Mock (startMock) where

import Control.Concurrent
import Core.Types
import Data.Maybe (listToMaybe)
import Playback.Protocol (chapterAt, chapterTarget)
import System.Timeout (timeout)

startMock :: StartPlayer
startMock req emit = do
  queue <- newChan
  done <- newEmptyMVar
  let total = playStart req + 600 -- resuming must not start past the end
      chapters = playChapters req
      embedded =
        [ Track 1 AudioTrack "eng" True (Just "eng"),
          Track 2 AudioTrack "jpn" False (Just "jpn"),
          Track 1 SubtitleTrack "eng" False (Just "eng")
        ]
      external =
        [ Track i SubtitleTrack (subtitleTitle x) False (subtitleLanguage x)
          | (i, x) <- zip [2 ..] (playSubtitles req)
        ]
      initial =
        maybe id (select AudioTrack . Just) (playAudioTrack req) $
          maybe id (select SubtitleTrack . Just) (playSubtitleTrack req) $
            PlayerStatus (playStart req) (Just total) False (embedded <> external) (playSpeed req) 100 Nothing
      select k i s =
        s {statusTracks = [if trackKind t == k then t {trackSelected = Just (trackId t) == i} else t | t <- statusTracks s]}
      cycleKind k s =
        let ids = [trackId t | t <- statusTracks s, trackKind t == k]
            current = [trackId t | t <- statusTracks s, trackKind t == k, trackSelected t]
            next = case current of
              c : _ -> listToMaybe (drop 1 (dropWhile (/= c) ids))
              [] -> listToMaybe ids
         in select k next s
      seek t s = s {statusPosition = max 0 t}
      apply volume c s = case c of
        TogglePause -> (volume, s {statusPaused = not (statusPaused s)})
        SetPaused b -> (volume, s {statusPaused = b})
        SeekBy n -> (volume, seek (statusPosition s + n) s)
        SeekTo n -> (volume, seek n s)
        CycleAudio -> (volume, cycleKind AudioTrack s)
        CycleSubtitle -> (volume, cycleKind SubtitleTrack s)
        SelectTrack k i -> (volume, select k i s)
        SetSpeed x -> (volume, s {statusSpeed = min 4 (max 0.25 x)})
        SetVolume v -> let v' = min 100 (max 0 v) in (v', s {statusVolume = v'})
        ToggleMute -> (volume, s {statusVolume = if statusVolume s == 0 then volume else 0})
        ChapterStep n -> (volume, maybe s (`seek` s) (chapterTarget chapters (statusPosition s) n))
        AddSubtitle{} -> (volume, s) -- there is no picture to show it on
        Quit -> (volume, s)
      loop volume s0
        | statusPosition s >= total = emit (Ended Finished)
        | otherwise = do
            emit (Status s)
            -- One media second per tick.
            timeout (round (1000000 / statusSpeed s)) (readChan queue) >>= \case
              Nothing -> loop volume (if statusPaused s then s else seek (statusPosition s + 1) s)
              Just Quit -> emit (Ended Stopped)
              Just c -> uncurry loop (apply volume c s)
        where
          s = s0 {statusChapter = chapterAt chapters (statusPosition s0)}
  _ <- forkFinally (loop 100 initial) (\_ -> putMVar done ())
  pure Player {playerCommand = writeChan queue, playerWait = readMVar done}
