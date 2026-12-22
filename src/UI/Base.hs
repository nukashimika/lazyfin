-- | Effects shared by the event handlers: background calls, notices, signing out.
module UI.Base where

import Brick
import Control.Concurrent (forkIO, killThread)
import Control.Exception (SomeAsyncException (..), SomeException, fromException, throwIO, try)
import Control.Monad
import Control.Monad.IO.Class
import qualified Data.Map.Strict as Map
import Data.Text (Text)

import Core.Types
import UI.Model
import UI.State

background :: Env -> IO a -> (a -> M ()) -> M ()
background env io k = liftIO . void . forkIO $ io >>= post env . Msg . k

-- | A backend call that throws must not leave a view loading forever.
safely :: IO (Either ApiError a) -> IO (Either ApiError a)
safely io =
  try io >>= \case
    Right r -> pure r
    Left (e :: SomeException)
      | Just (SomeAsyncException _) <- fromException e -> throwIO e
      | otherwise -> pure (Left (BadResponse ""))

-- | Run a call; failures are reported, success continues.
api :: Env -> IO (Either ApiError a) -> (a -> M ()) -> M ()
api env io k = background env (safely io) (either (failed env) k)

failed :: Env -> ApiError -> M ()
failed env = \case
  Unauthorized -> expire env
  e -> problem (describeError e)

problem, info :: Text -> M ()
problem t = modify $ \st -> st{notice = Just (Problem t)}
info t = modify $ \st -> st{notice = Just (Info t)}

freshId :: M Int
freshId = do
  i <- gets nextId
  modify $ \st -> st{nextId = i + 1}
  pure i

savePreferences :: Env -> (Prefs -> Prefs) -> M ()
savePreferences env f = do
  modify $ \st -> st{prefs = f (prefs st)}
  p <- gets prefs
  liftIO (void (forkIO (savePrefs (backend env) p)))

command :: PlayerCommand -> M ()
command c = gets playing >>= mapM_ (mapM_ (\p -> liftIO (playerCommand p c)) . pPlayer)

-- | Stop the player and the remote listener and forget what belonged to the session.
endSession :: M ()
endSession = do
  command Quit
  gets listener >>= mapM_ (liftIO . killThread)
  modify $ \st ->
    st
      { views = []
      , prompt = Nothing
      , menu = Nothing
      , help = Nothing
      , notice = Nothing
      , playing = Nothing
      , queue = Nothing
      , listener = Nothing
      , caps = noCapabilities
      , stash = []
      , libs = []
      , posters = Map.empty
      , dest = DHome
      , focus = FMain
      }

showSignIn :: Env -> Text -> Maybe Text -> M ()
showSignIn env user err = do
  server <- gets (maybe "" accountServer . account)
  endSession
  modify $ \st -> st{screen = SignIn (newForm server user err)}
  background env (discoverServers (backend env)) $ \found -> modify $ \st -> case screen st of
    SignIn f -> st{screen = SignIn f{fFound = found}}
    _ -> st

expire :: Env -> M ()
expire env =
  gets screen >>= \case
    Browse -> do
      user <- gets (maybe "" accountUser . account)
      showSignIn env user (Just "Session expired")
    _ -> pure () -- already signed out
