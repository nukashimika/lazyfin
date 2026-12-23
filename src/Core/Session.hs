-- | Glues a 'Backend' to a player: server reports follow player events.
module Core.Session (PlayItem, playItem, playItemEvery) where

import Control.Concurrent.Async (async, wait)
import Control.Concurrent.Chan
import Control.Monad (void)
import Data.IORef
import GHC.Clock (getMonotonicTime)
import System.Timeout (timeout)

import Core.Types

type PlayItem = Item -> PlayOptions -> (PlayerEvent -> IO ()) -> IO (Either ApiError Player)

-- | Reports are sent in order on their own thread, so a slow server never stalls the player.
playItem :: Backend -> StartPlayer -> PlayItem
playItem = playItemEvery 10_000_000

{- | 'playItem' with the heartbeat interval in microseconds. A paused player
emits nothing, and Jellyfin drops sessions that stay silent for 5 minutes.
-}
playItemEvery :: Int -> Backend -> StartPlayer -> PlayItem
playItemEvery heartbeat backend start item options notify =
  preparePlayback backend item options >>= traverse run
  where
    run (request, report) = do
      queue <- newChan
      sent <- newIORef Nothing -- last reported status
      latest <- newIORef Nothing
      over <- newIORef False
      let send state status = do
            writeIORef sent (Just status)
            writeChan queue (Just (state, status))
          -- @slow@: the last report took over a second.
          drain slow =
            timeout heartbeat (readChan queue) >>= \case
              Nothing -> readIORef latest >>= traverse (timed ReportProgress) >>= drain . (== Just True)
              Just Nothing -> pure ()
              Just (Just (state, status)) -> do
                -- The final report supersedes queued progress, which a slow
                -- server would otherwise make it wait behind.
                ended <- readIORef over
                if ended && slow && state == ReportProgress
                  then drain slow
                  else timed state status >>= drain
          timed state status = do
            before <- getMonotonicTime
            _ <- report state status
            (> before + 1) <$> getMonotonicTime
      worker <- async (drain False)
      player <- start request $ \event -> do
        case event of
          Status now -> do
            previous <- readIORef latest
            writeIORef latest (Just now)
            readIORef sent >>= \case
              Nothing -> send ReportStarted now
              Just old | due old previous now -> send ReportProgress now
              _ -> pure ()
          AudioMissing _ -> pure ()
          SubtitleShown _ -> pure ()
          Ended _ -> do
            writeIORef over True
            readIORef latest >>= \case
              Just final -> send ReportStopped final
              Nothing -> send ReportFailed (PlayerStatus (playStart request) Nothing False [] 1 100 Nothing)
            writeChan queue Nothing
            -- Flush before the caller hears 'Ended', so a reload sees the new resume point.
            -- Bounded so a hung server cannot block quitting.
            void (timeout 5_000_000 (wait worker))
        notify event
      pure player

    due sentStatus previous now =
      statusPaused sentStatus /= statusPaused now
        || statusVolume sentStatus /= statusVolume now
        || statusTracks sentStatus /= statusTracks now
        || moved sentStatus >= 10
        || maybe False ((>= 3) . moved) previous -- a seek
      where
        moved from = abs (statusPosition now - statusPosition from)
