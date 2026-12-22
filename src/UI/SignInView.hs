-- | The sign-in form and the Quick Connect dialog.
module UI.SignInView (signInView) where

import Brick
import Brick.Widgets.Center (hCenter)
import Brick.Widgets.Edit (renderEditor)
import Data.Text (Text)
import qualified Data.Text as T

import Core.Types
import UI.State
import UI.Theme
import UI.Widgets

signInView :: Look -> (Int, Int) -> Form -> [Widget Name]
signInView lk (w, h) f = case fCode f of
  Just (code, _) -> [quickDialog lk (min 52 (w - 4)) code, padTop (Pad (max 0 (h - 1))) (keys [("esc", "Cancel")])]
  Nothing -> [vBox [body, keys hints]]
  where
    width = min 56 (w - 2)
    hints
      | fBusy f = [("esc", "Cancel")]
      | otherwise = [("tab", "Next")] <> submits <> [("esc", "Quit")]
    submits = case fFocus f of
      QuickButton -> [("enter", "Get code")]
      FoundEntry _ -> [("enter", "Use server")]
      SignInButton -> [("enter", "Sign in")]
      PasswordField -> [("enter", "Sign in")]
      _ -> []
    keys hs = padLeft (Pad 1) (keyHints lk (w - 2) hs)
    body = padBottom Max . hCenter . padTop (Pad (max 0 ((h - tall - 1) `div` 2))) . hLimit width $ vBox (box : found)
    tall = 13 + (if null (fFound f) then 0 else 1 + length (fFound f))
    roomy = h >= 18
    gap = [txt " " | roomy]
    box = framed lk "Sign in" (width - 2) form
    form =
      gap
        <> [input "Server" ServerField (fServer f) id]
        <> gap -- adjacent field backgrounds would merge into one block
        <> [input "Username" UserField (fUser f) id]
        <> gap
        <> [input "Password" PasswordField (fPassword f) (T.concatMap (const (gMask (g lk))))]
        <> status
        <> [txt " ", buttons]
        <> gap
    input name ref ed mask =
      let active = fFocus f == ref && not (fBusy f)
       in hBox
            [ withAttr accent (txt (if active then gHeld (g lk) else " "))
            , withAttr (if active then accent else dim) (txt (padTo lk 10 name))
            , withAttr (if active then fieldOn else field) (renderEditor (label lk . mask . T.concat) active ed)
            ]
    buttons
      | fBusy f = hCenter (withAttr dim (txt ("Signing in" <> gEllipsis (g lk))))
      | otherwise = hCenter (hBox [button SignInButton "Sign in", txt "    ", button QuickButton "Quick Connect"])
    button ref name
      | fFocus f == ref = showCursor ref (Location (0, 0)) (forceAttr sel (txt ("[ " <> name <> " ]")))
      | otherwise = txt ("[ " <> name <> " ]")
    status = case fError f of
      Just err | not (fBusy f) -> txt " " : map (withAttr bad . txt) (wrap lk (width - 6) 2 err)
      _ -> []
    found
      | null (fFound f) = []
      | otherwise =
          withAttr strong (txt " On this network")
            : [server i s | (i, s) <- zip [0 ..] (fFound f)]
    server i s =
      let active = fFocus f == FoundEntry i
          half = width `div` 3
          line = txt ((if active then " " <> gCursor (g lk) else "  ") <> " " <> padTo lk half (tidy lk (foundName s)) <> " ")
          url = txt (padTo lk (width - half - 5) (tidy lk (foundUrl s)))
       in if active
            then showCursor (FoundEntry i) (Location (0, 0)) (forceAttr sel (hBox [line, url]))
            else hBox [line, withAttr dim url]

quickDialog :: Look -> Int -> Text -> Widget Name
quickDialog lk width code =
  dialog lk "Quick Connect" width $
    [txt " "]
      <> map (centred . withAttr accent . txt) (bigCode lk code)
      <> [txt " "]
      <> map (centred . txt) (wrap lk (width - 6) 3 ("In a signed-in Jellyfin app, open Settings " <> gCrumb' <> " Quick Connect and enter this code."))
      <> [ txt " "
         , centred (withAttr dim (txt ("Waiting for approval" <> gEllipsis (g lk))))
         , txt " "
         , centred (showCursor QuickButton (Location (0, 0)) (forceAttr sel (txt (gCursor (g lk) <> " Cancel  "))))
         ]
  where
    centred = hCenter
    gCrumb' = "›"
