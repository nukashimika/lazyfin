-- | What the content region and the detail panel show.
module UI.Content (content, detailPanel, detailStrip, panelOverflow, artOr) where

import Brick
import Control.Monad (mfilter)
import Brick.Widgets.Edit (getEditContents, renderEditor)
import Data.Foldable (find, toList)
import Data.List (intercalate)
import qualified Data.Map.Strict as Map
import Data.List (inits)
import Data.Maybe (catMaybes, fromMaybe, isJust, isNothing, listToMaybe)
import qualified Data.Sequence as Seq
import Data.Text (Text)
import qualified Data.Text as T

import qualified Core.Queue as Q
import Core.Types
import UI.Layout
import UI.Model
import UI.State
import UI.Theme
import UI.Widgets

-- * The content region

content :: St -> Layout -> View -> [Widget Name]
content st l v = heading st l v : txt " " : body
  where
    lk = look st
    width = lMain l
    height = max 1 (lBody l - 2)
    body = case vLoad v of
      Loading | Seq.null (vRows v) -> [message lk width height dim ("Loading" <> gEllipsis (g lk)) []]
      LoadFailed e -> [message lk width height bad ("! " <> describeError e) [("r", "Retry")]]
      _
        | PDetails i <- vPlace v -> [detailPage st l v i]
        | vPlace v == PQueue, Just p <- playing st -> [nowPage st l v p]
        | otherwise -> search <> [listBody]
    search = concat [[searchBox st (min 100 width), txt " "] | dest st == DSearch]
    listBody
      | not (any selectable (toList (vRows v))) && not (hasInfo v) = emptyState st width (lList l) v
      | Just gr <- gridFor st v = tiles st gr width v
      | otherwise =
          let from = offsetFor st v
           in vBox (map (row st (min 100 width) v) (zip [from ..] (toList (Seq.take (lList l) (Seq.drop from (vRows v))))))
    hasInfo x = any (\case InfoRow _ _ -> True; _ -> False) (vRows x)

-- | Art in a fixed column, the rest beside it.
beside :: St -> Layout -> Item -> Widget Name -> (Int, Widget Name)
beside st l i column = case lArt l of
  Just (w, h) -> (textW, hBox [hLimit w (artOr st w h (itemId i) (itemName i)), txt " ", hLimit textW column])
  Nothing -> (textW, hLimit textW column)
  where
    textW = columnWidth l

-- | The width of the column beside the art: rows need 3 cells before their text.
columnWidth :: Layout -> Int
columnWidth l = max 20 (min 75 (lMain l - maybe 0 ((+ 1) . fst) (lArt l)))

-- | Everything about one item, scrolling in the column beside its art.
detailPage :: St -> Layout -> View -> Item -> Widget Name
detailPage st l v i = snd (beside st l i (vBox (take height (drop from column))))
  where
    width = columnWidth l
    height = max 1 (lBody l - 2)
    about = map (txt "   " <+>) (aboutLines st (width - 3) i)
    rows = map (row st width v) (zip [0 ..] (toList (vRows v)))
    column = about <> [txt " "] <> rows
    at = length about + 1 + vCursor v
    from
      | at < height - 1 = 0
      | otherwise = max 0 (min (length column - height) (at - height + 3))

-- | What plays, its controls beside the art, and the queue below.
nowPage :: St -> Layout -> View -> Playing -> Widget Name
nowPage st l v p = vBox (top : queued)
  where
    lk = look st
    i = pItem p
    width = columnWidth l
    height = max 1 (lBody l - 2)
    indexed = zip [0 ..] (toList (vRows v))
    controls = [(n, r) | (n, r@(ControlRow _)) <- indexed]
    entries = [(n, r) | (n, r@(QueueRow {})) <- indexed]
    about = map (txt "   " <+>) (playLines st (width - 3) p)
    column = about <> [txt " "] <> map (row st width v) controls
    top = snd (beside st l i (vBox column))
    topHeight = max (length column) (maybe 0 snd (lArt l))
    room = max 1 (height - topHeight - 2)
    from = scrollFor room (length entries) (vCursor v - length controls) 0
    wide = min 100 (lMain l)
    queued
      | null entries = []
      | otherwise =
          [txt " ", header]
            <> map (row st wide v) (take room (drop from entries))
    header =
      let title = "Queue " <> tshow (maybe 1 ((+ 1) . Q.position) (queue st)) <> " / " <> tshow (length entries)
          repeating = case maybe Q.RepeatOff Q.repeatMode (queue st) of
            Q.RepeatOff -> ""
            Q.RepeatOne -> "Repeat one"
            Q.RepeatAll -> "Repeat all"
       in hBox [withAttr strong (txt title), txt (T.replicate (max 1 (wide - textWidth title - textWidth repeating - 1)) " "), withAttr dim (label lk repeating)]

artOr :: St -> Int -> Int -> ItemId -> Text -> Widget Name
artOr st w h i name
  | Just ident <- Map.lookup (i, w, h * 2) (artIds st) = imageCells w h ident
  | otherwise = case Map.lookup (i, w, h * 2) (posters st) of
    Just (Fetched (Just p)) -> artImage w (min h (max 1 (posterHeight p `div` 2))) p
    _ -> placeholder (look st) w h name

aboutLines :: St -> Int -> Item -> [Widget Name]
aboutLines st width i = top <> [txt " " | not (null overview)] <> overview
  where
    lk = look st
    top = heading' lk width i <> facts lk st width i
    overview = maybe [] (map txt . wrap lk (min 72 width) 6) (itemOverview i)

-- | The series above an episode's title, the artist under a song's or album's.
heading' :: Look -> Int -> Item -> [Widget Name]
heading' lk width i =
  [withAttr accent (txt (fit lk width (tidy lk s))) | itemKind i == Episode, Just s <- [itemSeriesName i]]
    <> map (withAttr strong . txt) (wrap lk width 3 (itemName i))
    <> [withAttr accent (txt (fit lk width (tidy lk s))) | s <- under, s /= ""]
  where
    under = case itemKind i of
      Song -> [fromMaybe "" (itemArtist i)]
      MusicAlbum -> [fromMaybe "" (itemArtist i)]
      _ -> []

heading :: St -> Layout -> View -> Widget Name
heading st l v = hBox [withAttr dim (txt parents), withAttr strong (txt here), txt (T.replicate gap " "), withAttr dim (txt right)]
  where
    lk = look st
    width = lMain l
    (parents, here) = if T.null sep || not (sep `T.isInfixOf` crumbs) then ("", crumbs) else T.breakOnEnd sep crumbs
    sep = gCrumb (g lk)
    trail = tidy lk (T.intercalate (gCrumb (g lk)) (map vTitle (reverse (views st))))
    -- The position survives; the description of the query gives way first.
    right = tidy lk (T.intercalate (gSep (g lk)) (filter (/= "") [fit lk described (describeQuery lk (vQuery v)), position]))
    described = width * 2 `div` 3 - textWidth position - 5
    crumbs = keepEnd lk (width - textWidth right - (if right == "" then 0 else 2)) trail
    gap = max 0 (width - textWidth crumbs - textWidth right)
    position = case vPlace v of
      PList _
        | vFetching v && vTotal v > Seq.length (vRows v) -> "loading" <> gEllipsis (g lk)
        | vTotal v > 0 -> count (vCursor v + 1) <> " / " <> count (vTotal v)
      _ -> ""

describeQuery :: Look -> Query -> Text
describeQuery l q =
  T.intercalate (gSep (g l)) $
    [sortName (querySort q) <> " " <> (if queryDescending q then gDescending (g l) else gAscending (g l)) | querySort q /= SortDefault]
      <> map filterName (queryFilters q)
      <> maybe [] pure (queryGenre q)

searchBox :: St -> Int -> Widget Name
searchBox st width =
  withAttr (if active then fieldOn else field) . hLimit width $
    txt (if active then gHeld (g lk) else " ") <+> renderSearch <+> txt " "
  where
    active = focus st == FSearch && isNothing (prompt st)
    lk = look st
    term = T.concat (getEditContents (searchEd st))
    renderSearch
      | active = renderEditor (label lk . T.concat) True (searchEd st)
      | term == "" = padRight Max (withAttr field (txt "/  Search"))
      | otherwise = padRight Max (label lk term)

emptyState :: St -> Int -> Int -> View -> Widget Name
emptyState st width height v = case vPlace v of
  PSearch "" -> say "Movies, shows, episodes and music" []
  PSearch q -> say ("No results for “" <> q <> "”") [("/", "Search again") | focus st /= FSearch]
  PQueue -> say "Nothing playing" [("/", "Search"), ("H", "Home")]
  PDevices -> say "No other devices" [("r", "Reload")]
  PList _
    | vQuery v /= defaultQuery -> say "Nothing matches" [("f", "Changes filters")]
  PList Favorites -> say "No favorites yet" [("*", "Marks one")]
  PList History -> say "Nothing watched yet" []
  PHome -> say "Nothing to continue yet" [("tab", "Browse a library")]
  _ -> say "Nothing here" [("h", "Back")]
  where
    say = message (look st) width height dim

-- * Rows

emphasisAt :: St -> View -> Int -> Emphasis
emphasisAt st v n
  | n /= vCursor v = Unselected
  | focus st == FMain, isNothing (menu st), help st == Nothing = Selected
  | otherwise = Held

row :: St -> Int -> View -> (Int, Row) -> Widget Name
row st width v (n, r) = case r of
  Gap -> txt " "
  Heading t -> withAttr strong (label lk t)
  InfoRow name value -> txt "   " <+> withAttr dim (txt (padTo lk 20 name)) <+> txt (fit lk (width - 23) (tidy lk value))
  NavRow t _ -> plain " " (t <> " " <> gMore (g lk)) ""
  PlayRow from
    | from > 0 -> plain (gPlaying (g lk)) ("Resume at " <> clock from) ""
    | resumable -> plain (gPlaying (g lk)) "Play from start" ""
    | otherwise -> plain (gPlaying (g lk)) "Play" ""
  TranscodedRow -> plain " " "Play transcoded" ""
  ChoiceRow c -> choice st width emphasis v c
  PersonRow p -> plain " " (personName p) (personRole p)
  DeviceRow s ->
    let taken = fmap remoteId (target st) == Just (remoteId s)
        about = T.intercalate (gSep (g lk)) (filter (/= "") [remoteClient s, remoteUser s])
        doing = fromMaybe "" (remoteNowPlaying s)
        notes
          | remoteControllable s = [T.intercalate "  " (filter (/= "") [about, doing]), about, remoteClient s]
          | otherwise = ["view only"]
        fits m = textWidth (tidy lk (remoteDevice s)) + 4 + textWidth (tidy lk m) + 2 <= width
        note = fromMaybe "" (find fits notes)
     in rowLine lk width emphasis (if taken then gOn (g lk) else " ") (if remoteControllable s then mempty else rule) (remoteDevice s) note
  ControlRow c -> control st width emphasis c
  SettingRow s -> setting st width emphasis s
  ActionRow a -> plain " " (clean (actionLabel a)) ""
  PluginRow p ->
    let state = case pluginState p of
          PluginOn -> "On"
          PluginOff -> "Off"
          PluginFailed -> "Failed"
     in rowLine lk width emphasis " " mempty (padTo lk 20 (clean (pluginName p)) <> state) ""
  QueueRow k i current ->
    let played = maybe False ((k <) . Q.position) (queue st)
        glyph
          | current = gPlaying (g lk)
          | played = gWatched (g lk)
          | otherwise = " "
     in plain glyph (fullName i) (maybe "" duration (itemRuntime i))
  ItemRow i -> itemRow st width emphasis v i
  where
    lk = look st
    emphasis = emphasisAt st v n
    plain state name note = rowLine lk width emphasis state mempty name note
    resumable = case vPlace v of
      PDetails i -> itemPosition i > 0
      _ -> False

-- | Audio, subtitles or chapter of what plays.
control :: St -> Int -> Emphasis -> Control -> Widget Name
control st width emphasis c = rowLine lk width emphasis " " attr (padTo lk 12 name <> value) key
  where
    lk = look st
    status = playing st >>= pStatus
    tracks kind = [t | Just s <- [status], t <- statusTracks s, trackKind t == kind]
    restarts = maybe False serverTracks (playing st)
    track kind none = case filter trackSelected (tracks kind) of
      t : _ -> (maybe (trackLabel t) (languageName . Just) (trackLanguage t), False)
      [] -> (none, null (tracks kind) && not restarts)
    chapters = maybe [] pChapters (playing st)
    (name, (value, disabled), key) = case c of
      CAudio -> ("Audio", track AudioTrack "Default", "a")
      CSubtitles -> ("Subtitles", track SubtitleTrack "Off", "c")
      CChapters ->
        ( "Chapter"
        , case status >>= statusChapter >>= \k -> listToMaybe (drop k chapters) of
            Just x -> (chapterName x, False)
            Nothing -> if null chapters then ("None", True) else (tshow (length chapters), False)
        , "b"
        )
    attr = if disabled then rule else mempty

-- | The same three on a details page, choosing what the next play will use.
choice :: St -> Int -> Emphasis -> View -> Control -> Widget Name
choice st width emphasis v c = rowLine lk width emphasis " " mempty (padTo lk 12 name <> value) ""
  where
    lk = look st
    opts = vOptions v
    (name, value) = case (c, vDetails v) of
      (CAudio, Just d) -> ("Audio", maybe "" streamLabel (chosenAudio (prefs st) d opts))
      (CSubtitles, Just d) -> ("Subtitles", maybe "Off" streamLabel (effectiveSubtitle (prefs st) d opts))
      (CChapters, Just d) -> ("Chapters", tshow (length (detailChapters d)))
      _ -> ("", "")

setting :: St -> Int -> Emphasis -> Setting -> Widget Name
setting st width emphasis s = rowLine lk width emphasis " " mempty (padTo lk 20 name <> value) ""
  where
    lk = look st
    p = prefs st
    onOff b = if b then "On" else "Off"
    (name, value) = case s of
      SAutoplay -> ("Autoplay next", onOff (prefAutoplayNext p))
      SSubtitles -> ("Show subtitles", onOff (prefSubtitles p))
      SAudioLanguage -> ("Audio language", languageName (prefAudioLanguage p))
      SSubtitleLanguage -> ("Subtitle language", languageName (prefSubtitleLanguage p))
      SSpeed -> ("Speed", speedText (prefSpeed p))
      SAudioDelay -> ("Audio delay", delayText (prefAudioDelay p))
      SBitrate -> ("Max bitrate", bitrateName (prefMaxBitrate p))
      STheme -> ("Theme", maybe (themeNames !! (prefTheme p `mod` length themeNames)) (clean . themeName) (chosenTheme st))
      SAscii -> ("ASCII only", onOff (prefAsciiOnly p))
      SReloadPlugins -> ("Reload", "")
      SSignOut -> ("Sign out", "")

itemRow :: St -> Int -> Emphasis -> View -> Item -> Widget Name
itemRow st width emphasis v i = rowLine lk width emphasis state mempty name note
  where
    lk = look st
    name = rowName st v i
    state
      | Just p <- playing st, itemId (pItem p) == itemId i = if maybe False statusPaused (pStatus p) then gPaused (g lk) else gPlaying (g lk)
      | otherwise = stateMark lk i
    favorite = [gFavorite (g lk) | itemFavorite i]
    -- Meta gives way before the title does: the first that leaves the title whole.
    note = fromMaybe "" (find fits candidates)
    fits n = textWidth (tidy lk name) + 4 + (if n == "" then 0 else textWidth (tidy lk n) + 2) <= width
    candidates = case itemRuntime i of
      Just d
        | vPlace v `elem` [PHome, PResume], itemPosition i > 0 ->
            let done = max 1 (min 7 (round (8 * itemPosition i / d)))
                cells = T.replicate done (gDone (g lk)) <> T.replicate (8 - done) (gTodo (g lk)) <> " "
                left = T.justifyRight 11 ' ' (duration (max 0 (d - itemPosition i)) <> " left")
             in [cells <> left, left]
      _ -> map (T.intercalate "  ") (reverse (drop 1 (inits (favorite <> aside v i))))

stateMark :: Look -> Item -> Text
stateMark lk i
  | itemKind i == Program = if isJust (itemTimerId i) then gRecord (g lk) else " "
  | itemPlayed i = gWatched (g lk)
  | itemPosition i > 0 = case itemRuntime i of
      Just d
        | 3 * itemPosition i < d -> gQuarter (g lk)
        | 3 * itemPosition i >= 2 * d, d > 0 -> gMost (g lk)
      _ -> gHalf (g lk)
  | otherwise = " "

-- | Outside its own list an item needs its series or artist to be recognised.
standalone :: View -> Bool
standalone v = case vPlace v of
  PList (Children _) -> False
  PList (PlaylistEntries _) -> True
  PDetails _ -> False
  _ -> True

rowName :: St -> View -> Item -> Text
rowName st v i = case itemKind i of
  Program -> timeRange (zone st) i <> "  " <> itemName i
  Song
    | not (standalone v) -> numbered
  _
    | standalone v -> fullName i
    | itemKind i == Episode -> numbered
    | otherwise -> itemName i
  where
    numbered = maybe "" (\n -> tshow n <> ". ") (itemEpisode i) <> itemName i

-- | Meta fields, most important first.
aside :: View -> Item -> [Text]
aside v i = filter (/= "") $ case itemKind i of
  Episode
    | standalone v -> [maybe "" (\(s, e) -> "S" <> tshow s <> " E" <> tshow e) ((,) <$> itemSeason i <*> itemEpisode i)]
    | otherwise -> [runtime]
  Series -> [new, year]
  Season -> [new, year]
  BoxSet -> [new, year]
  Song -> [maybe "" clock (itemRuntime i), if standalone v then "" else fromMaybe "" (itemArtist i)]
  MusicAlbum
    | PList (ArtistAlbums _) <- vPlace v -> [year] -- the artist is the heading
    | otherwise -> [fromMaybe "" (itemArtist i), year]
  Program -> []
  _ -> [year, if runtime == "" then "" else T.justifyRight 6 ' ' runtime]
  where
    year = maybe "" tshow (itemYear i)
    runtime = maybe "" duration (itemRuntime i)
    new = case itemUnplayed i of
      Just n | n > 0 -> tshow n <> " new"
      _ -> ""

-- * Poster tiles

tiles :: St -> Grid -> Int -> View -> Widget Name
tiles st gr width v = vBox (map line [0 .. gRows gr - 1])
  where
    lk = look st
    from = offsetFor st v
    cols = gCols gr
    -- Spread the spare columns between the tiles.
    spare = max 0 ((width - cols * gCellW gr) `div` cols)
    line k =
      let start = (from + k) * cols
       in vLimit (gCellH gr) . padBottom Max $
            hBox [tile n i | (n, ItemRow i) <- zip [start ..] (toList (Seq.take cols (Seq.drop start (vRows v))))]
    tile n i =
      let emphasis = emphasisAt st v n
          w = gArtW gr
          art = case Map.lookup (itemId i, w, gArtH gr * 2) (posters st) of
            _ | Just ident <- Map.lookup (itemId i, w, gArtH gr * 2) (artIds st) -> imageCells w (gArtH gr) ident
            Just (Fetched (Just p)) -> artImage w (gArtH gr) p
            _ -> placeholder lk w (gArtH gr) (itemName i)
          side = case emphasis of
            Unselected -> txt " "
            Selected -> withAttr accent (vBox (replicate (gArtH gr) (txt (gCursor (g lk)))))
            Held -> withAttr accent (txt (gHeld (g lk)))
          names = wrap lk w 2 (itemName i)
          mark = case stateMark lk i of
            " " -> ""
            m -> m <> " "
          under = fit lk w (mark <> T.intercalate " " (filter (/= "") [maybe "" tshow (itemYear i), if itemFavorite i then gFavorite (g lk) else ""]))
          paint = case emphasis of
            Unselected -> id
            Selected -> showCursor RowCursor (Location (0, 0)) . forceAttr sel
            Held -> forceAttr held
       in hLimit (gCellW gr + spare) . padRight Max . hBox $
            [ side
            , vBox
                [ art
                , paint (vBox [txt (padTo lk w t) | t <- names])
                , withAttr dim (txt under)
                , vBox (replicate (2 - length names) (txt " "))
                ]
            ]

-- * Detail panel

-- | How many lines of the panel do not fit; nothing to scroll means nothing to focus.
panelOverflow :: St -> Layout -> Int
panelOverflow st l = case shownItem st of
  Just i -> max 0 (length (itemLines st{focus = FMain, panelAt = 0} l i) + maybe 0 (subtract 1 . snd) (lArt l) - lBody l)
  Nothing -> 0

detailPanel :: St -> Layout -> Widget Name
detailPanel st l = case (deviceRow, shownItem st) of
  (Just s, _) -> vBox (deviceLines (look st) width s)
  (_, Just i) -> vBox (take (lBody l) (itemLines st l i))
  _ -> txt " "
  where
    width = lPanel l
    deviceRow = case topOf st >>= selectedRow of
      Just (DeviceRow s) -> Just s
      _ -> Nothing

deviceLines :: Look -> Int -> RemoteSession -> [Widget Name]
deviceLines lk width s =
  map (withAttr strong . txt) (wrap lk width 2 (remoteDevice s))
    <> [withAttr dim (txt (fit lk width (tidy lk (remoteClient s <> gSep (g lk) <> remoteUser s)))), txt " "]
    <> map (txt) (maybe [] (wrap lk width 2) (remoteNowPlaying s))
    <> [withAttr dim (label lk ((if remotePaused s then "Paused at " else "Playing, at ") <> clock (remotePosition s))) | isJust (remoteNowPlaying s)]
    <> [withAttr dim (txt "Cannot be controlled") | not (remoteControllable s)]

-- | Poster and title stay; the rest scrolls when the panel has focus.
itemLines :: St -> Layout -> Item -> [Widget Name]
itemLines st l i = txt " " : art <> title <> drop (panelAt st) rest
  where
    lk = look st
    width = lPanel l
    art = case lArt l of
      Just (w, h) -> [padLeft (Pad (max 0 ((width - w) `div` 2))) (hLimit w (artOr st w h (itemId i) (itemName i))), txt " "]
      Nothing -> []
    named = heading' lk width i
    title
      | focus st == FPanel = [showCursor RowCursor (Location (0, 0)) (forceAttr sel (vBox (map (padRight Max) named)))]
      | otherwise = named
    rest = facts lk st width i <> overview
    overview = case itemOverview i of
      Just o -> txt " " : map txt (wrap lk width 40 o)
      Nothing -> []

-- | Figures, progress and genres of an item, one line each.
facts :: Look -> St -> Int -> Item -> [Widget Name]
facts lk st width i =
  concat
    [ lineOf dim (T.intercalate (gSep (g lk)) context)
    , concatMap (lineOf dim) (joined (if textWidth (T.intercalate sep numbers) <= width then numbers else narrow))
    , progress
    , lineOf dim (T.intercalate ", " (take 3 (itemGenres i)))
    ]
  where
    sep = gSep (g lk)
    lineOf a t = [withAttr a (txt (fit lk width (tidy lk t))) | t /= ""]
    joined = \case
      [] -> []
      x : xs -> foldl (\acc y -> let lst = last acc in if textWidth (lst <> sep <> y) <= width then init acc <> [lst <> sep <> y] else acc <> [y]) [x] xs
    context = case itemKind i of
      Program -> catMaybes [itemChannelName i, Just (timeRange (zone st) i)]
      _ -> []
    numbers = catMaybes [episode, year, runtime, itemOfficialRating i, score <$> itemRating i, recording]
    -- Too wide for one line: the certificate goes, and the score never wraps alone.
    narrow = catMaybes [episode, year, nonEmpty (T.intercalate sep (catMaybes [runtime, score <$> itemRating i])), recording]
    episode = (\n e -> "S" <> tshow n <> " E" <> tshow e) <$> itemSeason i <*> (if itemKind i == Episode then itemEpisode i else Nothing)
    year = tshow <$> itemYear i
    runtime = (if itemKind i == Song then clock else duration) <$> itemRuntime i
    recording = "Recording scheduled" <$ itemTimerId i
    score x = gFavorite (g lk) <> " " <> tshow (fromIntegral (round (x * 10) :: Int) / 10 :: Double)
    nonEmpty t = if t == "" then Nothing else Just t
    progress = case itemRuntime i of
      Just d
        | d > 0, itemPosition i > 0, itemPosition i < d ->
            let left = duration (d - itemPosition i) <> " left"
                len = max 4 (min 24 (width - textWidth left - 2))
             in [bar lk len (itemPosition i / d) <+> txt ("  " <> left)]
      _ -> []

-- | The compact detail shown under the list when there is no room for a panel.
detailStrip :: St -> Layout -> Widget Name
detailStrip st l = vBox [withAttr rule (txt (T.replicate width (gTodo' lk))), body]
  where
    lk = look st
    width = lMain l
    gTodo' x = plainText x "─"
    height = lStrip l - 1
    body = vLimit height . padBottom Max $ case shownItem st of
      Nothing -> txt " "
      Just i ->
        let (artW, pic) = case lArt l of
              Just (w, h) ->
                ( w + 2
                , [ hLimit w (artOr st w h (itemId i) (itemName i)), txt "  "]
                )
              Nothing -> (0, [])
            textW = width - artW
            top = withAttr strong (txt (fit lk textW (tidy lk (fullName i)))) : facts lk st textW i
            rest = height - length top
            overview = maybe [] (map txt . wrap lk textW (min 1 rest)) (itemOverview i)
         in hBox (pic <> [vBox (intercalate [] [take height top, overview])])

-- * Now playing

playLines :: St -> Int -> Playing -> [Widget Name]
playLines st width p =
  [ withAttr strong (txt (fit lk width (tidy lk (itemName i))))
  , withAttr accent . txt . fit lk width . tidy lk $
      T.intercalate (gSep (g lk)) (catMaybes [itemSeriesName i, itemArtist i, itemAlbum i, tshow <$> itemYear i])
  , txt " "
  , progress
  , txt " "
  , state
  ]
  where
    lk = look st
    i = pItem p
    status = pStatus p
    progress = case status of
      Nothing -> withAttr dim (txt ("Starting" <> gEllipsis (g lk)))
      Just s ->
        let now = clock (statusPosition s)
         in case statusDuration s of
              Just d
                | d > 0, itemKind i /= Channel ->
                    let total = clock d
                        len = max 4 (min 60 (width - textWidth now - textWidth total - 4))
                     in hBox [txt (now <> "  "), headBar lk len (statusPosition s / d), txt ("  " <> total)]
              _ -> txt (now <> "  Live")
    paused = maybe False statusPaused status
    state =
      vBox . map (withAttr dim . txt . fit lk width . tidy lk) . flow . catMaybes $
        [ Just (if paused then gPaused (g lk) <> " Paused" else gPlaying (g lk) <> " Playing")
        , times . statusSpeed <$> mfilter ((/= 1) . statusSpeed) status
        , (\s -> if statusVolume s == 0 then "Muted" else "Volume " <> tshow (statusVolume s) <> "%") <$> mfilter ((/= 100) . statusVolume) status
        ]
    -- One line if it fits, else continued on the next.
    flow = foldl add []
      where
        add ls part = case reverse ls of
          lst : before | textWidth lst + textWidth part + 3 <= width -> reverse before <> [lst <> "   " <> part]
          _ -> ls <> [part]
    times x = let t = T.dropEnd 1 (speedText x) in (if T.any (== '.') t then t else t <> ".0") <> gTimes (g lk)
