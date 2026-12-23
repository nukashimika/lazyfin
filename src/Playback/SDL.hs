{- | The only place that initialises SDL. The window and the sound output each
hold the part they use; SDL counts them, so they start and stop independently.
-}
module Playback.SDL (withSubSystem) where

import Control.Concurrent.MVar
import Control.Exception (bracket, bracket_)
import Control.Monad (unless, void, when)
import Data.Maybe (isJust)
import SDL3 (SDLInitFlags, sdlGetError, sdlInitSubSystem, sdlQuitSubSystem, sdlSetHint)
import System.IO.Unsafe (unsafePerformIO)
import System.Timeout (timeout)

-- | SDL's init and quit must not overlap.
initLock :: MVar ()
initLock = unsafePerformIO (newMVar ())
{-# NOINLINE initLock #-}

{- | Run @act@ with the subsystem up. The lock is not held while it runs. Throws
'IOError' if SDL cannot start it, or if an init or quit elsewhere has held the
lock for 2 s: a stuck sound server must not block the next window.
-}
withSubSystem :: SDLInitFlags -> IO a -> IO a
withSubSystem flag = bracket_ up down
  where
    up = locked $ \held -> do
      unless held $ ioError (userError "SDL is busy")
      -- The application handles its own signals.
      void (sdlSetHint "SDL_NO_SIGNAL_HANDLERS" "1")
      ok <- sdlInitSubSystem [flag]
      unless ok $ sdlGetError >>= ioError . userError
    -- Without the lock the subsystem stays up, which costs nothing but its memory.
    down = locked $ \held -> when held (sdlQuitSubSystem [flag])

-- | Run with whether the lock was got in time.
locked :: (Bool -> IO a) -> IO a
locked act =
  bracket
    (timeout 2000000 (takeMVar initLock))
    (mapM_ (putMVar initLock))
    (act . isJust)
