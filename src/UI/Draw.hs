-- | The shell: sidebar, content, detail panel, the bottom bars and dialogs.
{-# LANGUAGE MultiWayIf #-}
module UI.Draw (draw, cursor) where

import Brick
import Brick.Widgets.Center (hCenter)
import Brick.Widgets.Edit (renderEditor)
import Data.List (elemIndex)
import Data.Maybe (fromMaybe, isJust, isNothing, listToMaybe)
import Data.Text (Text)
import qualified Data.Text as T
import qualified Graphics.Vty as V

import qualified Core.Queue as Q
import Core.Types
import UI.Content
import UI.Keys
import UI.Layout
import UI.Model
import UI.Overlay
import UI.SignInView
import UI.State
import UI.Theme
import UI.Widgets

-- | The terminal cursor marks the focused line, for screen readers and magnifiers.
cursor :: St -> [CursorLocation Name] -> Maybe (CursorLocation Name)
cursor st locations = showCursorNamed focused locations
  where
    focused = case (screen st, prompt st, menu st) of
      (SignIn f, _, _) -> fFocus f
      (_, Nothing, Nothing) | isJust (picking st), isNothing (help st) -> WordCursor
      (_, Just _, _) -> PromptField
      (_, _, Just _) -> MenuCursor
      _ | focus st == FSearch -> SearchField
      _ -> RowCursor

draw :: St -> [Widget Name]
-- The last layer paints the theme's background under everything else.
draw st = layers st <> [fill ' ']

layers :: St -> [Widget Name]
layers st = case screen st of
  Connecting -> [message lk (fst (termSize st)) (snd (termSize st)) dim ("Connecting" <> gEllipsis (g lk)) [("q", "quit")]]
  SignIn f -> signInView lk (termSize st) f
  Browse
    | cinema st, Just p <- playing st, isNothing (help st), isNothing (prompt st) -> overlayLayers st <> [cinemaView st p]
    | otherwise -> overlay <> overlayLayers st <> [shell st]
  where
    lk = look st
    overlay
      | Just p <- prompt st = [promptDialog st p]
      | Just m <- menu st = [menuDialog st m]
      | Just at <- help st = [helpDialog st at]
      | otherwise = []

shell :: St -> Widget Name
shell st = vBox (banner st <> [main'] <> [playerLine | lNowBar l] <> [keyBar st])
  where
    l = layout st
    lk = look st
    body = lBody l
    playerLine = case (target st, playing st) of
      (Just t, _) -> deviceBar st t
      (_, Just p) -> nowBar st p
      _ -> emptyWidget
    region width inner = padLeftRight 1 (hLimit width (vLimit body (padBottom Max (padRight Max inner))))
    separator = withAttr rule (vBox (replicate body (txt (gRule (g lk)))))
    -- The detail strip is pinned below the content when there is no panel.
    page v
      | lStrip l > 0 = vBox [vLimit (body - lStrip l) (padBottom Max (vBox (content st l v))), detailStrip st l]
      | otherwise = vBox (content st l v)
    main' =
      hBox . concat $
        [ [region (lSide l - 2) (sidebar st (lSide l - 2) body) | lSide l > 0]
        , [separator | lSide l > 0]
        , [region (lMain l) (maybe emptyWidget page (topOf st))]
        , concat [[separator, region (lPanel l) (detailPanel st l)] | lPanel l > 0]
        ]

banner :: St -> [Widget Name]
banner st = [withAttr alarm (hCenter (txt "It appears you have no working audio device !")) | bannerRows st > 0]

-- | Destinations in groups; the groups close up when height is short.
sidebar :: St -> Int -> Int -> Widget Name
sidebar st width height = vBox (map line shownLines)
  where
    lk = look st
    groups = destinations (caps st) (isJust (playing st)) (libs st)
    total = length (concat groups) + length groups - 1
    numbered = zip [0 :: Int ..] (concat groups)
    entries
      | total <= height = drop 1 (concatMap (\gr -> Nothing : map Just gr) grouped)
      | otherwise = map Just numbered
    grouped = split (map length groups) numbered
    split [] _ = []
    split (n : ns) xs = take n xs : split ns (drop n xs)
    at = fromMaybe 0 (elemIndex (Just (sideAt st)) (map (fmap fst) entries))
    from = max 0 (min (length entries - height) (at - height `div` 2))
    shownLines = take height (drop from entries)
    focused = focus st == FSide && isNothing (menu st) && isNothing (help st)
    line Nothing = txt " "
    line (Just (n, d)) =
      let active = d == dest st
          mark
            | d == DNow, isJust (playing st) = gPlaying (g lk)
            | otherwise = " "
          content' =
            hBox
              [ txt (if focused && n == sideAt st then gCursor (g lk) else if active then gHeld (g lk) else " ")
              , txt (padTo lk (width - 3) (tidy lk (destName d)))
              , withAttr accent (txt (" " <> mark))
              ]
       in if focused && n == sideAt st
            then showCursor RowCursor (Location (0, 0)) (forceAttr sel content')
            else
              if active
                then forceAttr accent content'
                else content'

nowBar :: St -> Playing -> Widget Name
nowBar st p = Widget Greedy Fixed $ do
  c <- getContext
  let w = availWidth c - 2
      lk = look st
      name = fullName (pItem p)
  render . padLeftRight 1 $ case pStatus p of
    Nothing -> withAttr dim (txt (fit lk w (tidy lk ("Starting " <> name))))
    Just s ->
      let time = clock (statusPosition s) <> maybe "" ((" / " <>) . clock) (statusDuration s)
          extra = T.concat ["  " <> speedText (statusSpeed s) | statusSpeed s /= 1]
          barWidth = if w >= 70 then min 36 (w `div` 4) else 0
          ratio = case statusDuration s of
            Just d | d > 0 -> statusPosition s / d
            _ -> 0
          nameWidth = max 1 (w - 2 - textWidth time - textWidth extra - 2 - (if barWidth > 0 then barWidth + 2 else 0))
       in hBox
            [ withAttr accent (txt ((if statusPaused s then gPaused (g lk) else gPlaying (g lk)) <> " "))
            , withAttr strong (txt (padTo lk nameWidth (tidy lk name)))
            , txt "  "
            , if barWidth > 0 then bar lk barWidth ratio <+> txt "  " else emptyWidget
            , txt time
            , withAttr dim (txt extra)
            ]

-- | Controls under the video; the cells above are left for the terminal to fill.
cinemaView :: St -> Playing -> Widget Name
cinemaView st p = vBox (banner st <> (picture : under))
  where
    -- Beneath cell backgrounds, video shows only through the terminal's own.
    picture
      | overVideo st = updateAttrMap (setDefaultAttr V.defAttr) (fill ' ')
      | otherwise = fill ' '
    lk = look st
    (w, _) = termSize st
    under = case menu st of
      Just m ->
        let rows = menuRows st m
            from = max 0 (min (length (mEntries m) - rows) (mCursor m - rows `div` 2))
         in padLeftRight 1 (withAttr strong (txt (mTitle m)))
              : map (padLeftRight 1) (searchLine st m (w - 2))
              <> map entry (take rows (drop from (zip [0 ..] (mEntries m))))
              <> [padLeftRight 1 (keyHints lk (w - 2) [("enter", "Choose"), ("esc", "Close")])]
      Nothing
        | bare st -> [padLeftRight 1 below | isJust (notice st)]
        | otherwise -> [nowBar st p, padLeftRight 1 below]
    entry (i, e) =
      let here = i == mCursor m'
          m' = fromMaybe (error "no menu") (menu st)
          state = case eChecked e of
            Just True -> gOn (g lk)
            Just False -> gOff (g lk)
            Nothing -> " "
          line = padLeftRight 1 (rowLine lk (w - 4) (if here then Selected else Unselected) state mempty (eLabel e) (eDetail e))
       in if here && maybe True (not . sTyping) (mSearch m') then showCursor MenuCursor (Location (0, 0)) line else line
    below = case notice st of
      Just (Problem t) -> withAttr bad (txt (fit lk (w - 2) (tidy lk ("! " <> t))))
      Just (Info t) -> txt (fit lk (w - 2) (tidy lk t))
      Nothing -> keyHints lk (w - 2) (if isJust (picking st) then pickKeys else videoKeys)
    -- Dropped from the right when narrow, so the conventional volume arrows go last.
    videoKeys =
      [("space", "Pause"), ("\8592 \8594", "Seek")]
        <> [("O", "Select text") | not (null (pickable st))]
        <> (if maybe False ((> 1) . length . Q.items) (queue st) then [("n p", "Skip"), ("Q", "Queue")] else [])
        <> [("a", "Audio"), ("c", "Subtitles"), ("esc", "Back"), ("f", "Hide"), ("\8593 \8595", "Volume")]

-- | What the taken device is doing.
deviceBar :: St -> RemoteSession -> Widget Name
deviceBar st t = Widget Greedy Fixed $ do
  c <- getContext
  let lk = look st
      glyph = if remotePaused t then gPaused (g lk) else gPlaying (g lk)
      what = remoteDevice t <> maybe "" (": " <>) (remoteNowPlaying t)
  render . padLeftRight 1 $
    withAttr accent (txt (glyph <> " ")) <+> withAttr strong (txt (fit lk (availWidth c - 4) (tidy lk what)))

-- | A notice if there is one, otherwise the keys that matter here.
keyBar :: St -> Widget Name
keyBar st = Widget Greedy Fixed $ do
  c <- getContext
  let w = availWidth c - 2
      lk = look st
      more = "? Keys" :: Text
      room = w - textWidth more - 2
      left = case notice st of
        Just (Problem t) -> withAttr bad (txt (fit lk room (tidy lk ("! " <> t))))
        Just (Info t) -> txt (fit lk room (tidy lk t))
        Nothing -> keyHints lk room (hints st)
  render . padLeftRight 1 $
    hBox [padRight Max left, if focus st == FSearch then emptyWidget else withAttr keycap (txt "?") <+> withAttr dim (txt " Keys")]

pickKeys :: [(Text, Text)]
pickKeys = [("tab", "Next"), ("v", "Range"), ("enter", "Pick"), ("esc", "Done")]

-- | The few keys that act on what has focus.
hints :: St -> [(Text, Text)]
hints st
  | Just m <- menu st = case mSearch m of
      Just s | sTyping s -> [("enter", "Done"), ("esc", "Clear")]
      found ->
        [("enter", "Choose")] <> [("/", "Search") | isJust found] <> [(T.singleton k, clean what) | (k, what, _) <- mKeys m]
          <> [("esc", maybe "Close" (\s -> if sQuery s == "" then "Close" else "Clear") found)]
  | isJust (picking st), focus st /= FSearch = pickKeys
  | otherwise = take 6 $ [("O", "Select text") | focus st /= FSearch, not (null (pickable st))] <> watch <> case focus st of
      FSearch -> [("enter", "Results"), ("esc", "Back")]
      FSide -> [("/", "Search")]
      FPanel -> [("j k", "Scroll"), ("esc", "Back")]
      FMain -> case topOf st >>= selectedRow of
        Just (ItemRow i) -> itemHints i
        Just (ControlRow _) -> [("enter", "Change"), ("space", "Pause"), ("[ ]", "Seek"), ("s", "Stop"), ("n", "Next")]
        Just (QueueRow _ _ _) -> [("enter", "Play"), ("d", "Remove"), ("x", "Shuffle"), ("R", "Repeat")]
        Just (DeviceRow _) -> [("enter", "Control"), ("m", "Message")]
        Just (SettingRow _) -> [("enter", "Change")]
        Just (PluginRow _) -> [("enter", "Change")]
        Just (ActionRow _) -> [("enter", "Choose"), ("esc", "Back")]
        Just (PlayRow _) -> [("enter", "Play"), ("esc", "Back")]
        Just TranscodedRow -> [("enter", "Play"), ("esc", "Back")]
        Just (ChoiceRow _) -> [("enter", "Choose"), ("p", "Play"), ("esc", "Back")]
        Just (PersonRow _) -> [("p", "Play"), ("esc", "Back")]
        Just _ -> [("enter", "Open"), ("esc", "Back")]
        Nothing -> [("esc", "Back"), ("/", "Search")]
  where
    watch = [("v", "Watch") | watchable st, dest st == DNow, maybe False ((/= Song) . itemKind . pItem) (playing st)]
    itemHints i =
      let kind = itemKind i
       in if
            | kind == Program -> [("R", if isJust (itemTimerId i) then "Cancel" else "Record") | canManageRecordings (caps st)]
            | kind == Channel -> [("enter", "Watch"), ("l", "Guide"), ("*", "Favorite")]
            | playable kind ->
                [("enter", if itemPosition i > 0 then "Resume" else "Play")]
                  <> [("P", "From start") | itemPosition i > 0]
                  <> [("i", "Details"), ("e", "Queue"), ("*", "Favorite"), ("w", "Watched")]
            | otherwise -> [("p", "Play all"), ("*", "Favorite"), ("w", "Watched")] <> listing
    listing = case topOf st of
      Just v | sortable (vPlace v) -> [("o", "Sort"), ("f", "Filter")]
      _ -> []

menuDialog :: St -> Menu -> Widget Name
menuDialog st m = dialog lk (mTitle m) width body
  where
    lk = look st
    (w, h) = termSize st
    art = menuArt st
    beside = maybe 0 ((+ 2) . fst) art
    width = min (48 + beside) (w - 4)
    inner = width - 2 - beside
    listed = searchLine st m inner <> map one shownLines
    body = case art of
      Nothing -> listed
      Just (aw, ah) ->
        let picture = case highlighted m of
              Just (_, Just i) -> artOr st aw ah i (maybe "" eLabel (listToMaybe (drop (mCursor m) (mEntries m))))
              _ -> txt " "
         in [hBox [hLimit aw (vLimit ah (padBottom Max (padRight Max picture))), txt "  ", vBox (map (padRight Max) listed)]]
    height = max 1 (min (length (mEntries m)) (h - 6 - length (searchLine st m inner)))
    from = max 0 (min (length (mEntries m) - height) (mCursor m - height `div` 2))
    shownLines = take height (drop from (zip [0 ..] (mEntries m)))
    one (i, e) =
      let here = i == mCursor m
          state = case eChecked e of
            Just True -> gOn (g lk)
            Just False -> gOff (g lk)
            Nothing -> " "
          line = rowLine lk inner (if here then Selected else Unselected) state mempty (eLabel e) (eDetail e)
       in if here && maybe True (not . sTyping) (mSearch m) then showCursor MenuCursor (Location (0, 0)) line else line

-- | What a list is narrowed by, while it is.
searchLine :: St -> Menu -> Int -> [Widget Name]
searchLine st m width = case mSearch m of
  Just (Find _ query typing) | typing || query /= "" ->
    let shown = fit lk (width - 3) ("/ " <> query)
        line = withAttr (if typing then fieldOn else field) (txt shown)
     in [if typing then showCursor MenuCursor (Location (textWidth shown, 0)) line else line]
  _ -> []
  where
    lk = look st

promptDialog :: St -> Prompt -> Widget Name
promptDialog st p =
  dialog lk (prLabel p) (min 60 (fst (termSize st) - 4))
    [ withAttr accent (txt (gHeld (g lk) <> " ")) <+> withAttr fieldOn (renderEditor (label lk . masked . T.concat) True (prEditor p))
    , txt " "
    , keyHints lk 40 [("enter", if prSecret p then "Save" else "Send"), ("esc", "Cancel")]
    ]
  where
    lk = look st
    masked = if prSecret p then T.concatMap (const (gMask (g lk))) else id

helpDialog :: St -> Int -> Widget Name
helpDialog st at = dialog lk "Keys" width shown'
  where
    lk = look st
    (w, h) = termSize st
    columns = if w >= 70 then 2 else 1
    colWidth = (min 76 (w - 2) - 4) `div` columns
    width = min 76 (w - 2) - 2
    groups =
      [(t, [e | e@(k, _) <- es, k /= "O" || not (null (pickable st))]) | (t, es) <- helpGroups (caps st)]
        <> [("Plugins", [(T.singleton k, clean name) | (k, _, name) <- pluginKeys st]) | not (null (pluginKeys st))]
    -- Move and Browse, then Item on the left; Playback, Queue and General on the right.
    arranged
      | columns == 2 = [[x' | (t, x') <- named, t `elem` ["Move", "Browse", "Item"]], [x' | (t, x') <- named, t `notElem` ["Move", "Browse", "Item"]]]
      | otherwise = [groups]
    named = [(fst x', x') | x' <- groups]
    arrows
      | tidy lk "→" == "→" = id
      | otherwise = T.replace "↓" "down" . T.replace "↑" "up" . T.replace "←" "left" . T.replace "→" "right"
    entry (k, what) = withAttr keycap (txt (padTo lk 11 (arrows k))) <+> txt (padTo lk (colWidth - 12) what)
    section (title, es) = withAttr strong (txt title) : map entry es <> [txt " "]
    cols = map (concatMap section) arranged
    tallest = maximum (map length cols)
    height = max 1 (min tallest (h - 2))
    from = max 0 (min at (tallest - height))
    shown' =
      [ hBox [hLimit colWidth (padRight Max (fromMaybe (txt " ") (index (from + n) c))) | c <- cols]
      | n <- [0 .. height - 1]
      ]
    index n xs = case drop n xs of
      x : _ -> Just x
      [] -> Nothing
