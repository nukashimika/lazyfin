-- | Signing in: password, a discovered server, or Quick Connect.
module UI.SignIn (signInKey, signedIn) where

import Brick
import Brick.Widgets.Edit (editorText, getEditContents, handleEditorEvent)
import Control.Concurrent (forkIO, killThread)
import Control.Monad.IO.Class
import Data.Maybe (isJust)
import qualified Data.Text as T
import qualified Graphics.Vty as V

import Core.Types
import UI.Base
import UI.Browse
import UI.Model
import UI.Play
import UI.State

signedIn :: Env -> Account -> M ()
signedIn env a = do
  modify $ \st -> st{account = Just a, screen = Connecting}
  background env (safely (capabilities (backend env))) $ \case
    Left Unauthorized -> showSignIn env (accountUser a) (Just "Session expired")
    result -> do
      either (problem . describeError) (\c -> modify $ \st -> st{caps = c}) result
      startListening env
      goHome env
      api env (libraries (backend env)) $ \found -> modify $ \st -> st{libs = found}

put' :: Form -> M ()
put' f = modify $ \st -> st{screen = SignIn f}

-- | Apply a reply only to the sign-in attempt that asked for it.
forAttempt :: Int -> (Form -> M ()) -> M ()
forAttempt n k =
  gets screen >>= \case
    SignIn f | fAttempt f == n -> k f
    _ -> pure ()

rejected :: Form -> ApiError -> M ()
rejected f e = put' f{fBusy = False, fCode = Nothing, fError = Just why}
  where
    why = if e == Unauthorized then "Wrong user or password" else describeError e

signInKey :: Env -> Form -> BrickEvent Name Msg -> M ()
signInKey env f e = case e of
  VtyEvent (V.EvKey V.KEsc [])
    | fBusy f -> abandon
    | otherwise -> halt
  VtyEvent (V.EvKey V.KEnter []) | isJust (fCode f) -> abandon
  _ | fBusy f -> pure ()
  VtyEvent (V.EvKey k [])
    | k `elem` [V.KChar '\t', V.KDown] -> focus 1
    | k `elem` [V.KBackTab, V.KUp] -> focus (-1)
    | k == V.KEnter -> enter
  _ -> case fFocus f of
    ServerField -> edit (fServer f) (\x -> f{fServer = x})
    UserField -> edit (fUser f) (\x -> f{fUser = x})
    PasswordField -> edit (fPassword f) (\x -> f{fPassword = x})
    _ -> pure ()
  where
    order = [ServerField, UserField, PasswordField, SignInButton, QuickButton] <> [FoundEntry i | i <- [0 .. length (fFound f) - 1]]
    focus d =
      let here = length (takeWhile (/= fFocus f) order)
       in put' f{fFocus = order !! ((here + d) `mod` length order)}
    edit ed store = nestEventM' ed (handleEditorEvent e) >>= put' . store
    text = T.concat . getEditContents
    server = T.strip (text (fServer f))
    enter = case fFocus f of
      PasswordField -> submit
      SignInButton -> submit
      QuickButton -> quick
      FoundEntry i | found : _ <- drop i (fFound f) ->
        put' f{fServer = editorText ServerField (Just 1) (foundUrl found), fFocus = UserField}
      _ -> focus 1
    abandon = do
      mapM_ (liftIO . killThread . snd) (fCode f)
      put' f{fBusy = False, fCode = Nothing, fAttempt = fAttempt f + 1}
    begin = do
      let n = fAttempt f + 1
      put' f{fBusy = True, fError = Nothing, fAttempt = n}
      pure n
    submit
      | T.null server = put' f{fFocus = ServerField}
      | T.null (T.strip (text (fUser f))) = put' f{fFocus = UserField}
      | otherwise = do
          n <- begin
          background env (safely (login (backend env) server (T.strip (text (fUser f))) (Secret (text (fPassword f))))) $ \r ->
            forAttempt n $ \now -> either (rejected now) (signedIn env) r
    quick
      | T.null server = put' f{fFocus = ServerField}
      | otherwise = do
          n <- begin
          background env (safely (quickConnect (backend env) server)) $ \r -> forAttempt n $ \now -> case r of
            Left err -> rejected now err
            Right qc -> do
              tid <- liftIO . forkIO $ do
                outcome <- safely (quickWait qc)
                post env . Msg . forAttempt n $ \later -> either (rejected later) (signedIn env) outcome
              put' now{fCode = Just (quickCode qc, tid)}
