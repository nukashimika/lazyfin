-- | Screen geometry, shared by drawing, scrolling and poster loading so they cannot disagree.
module UI.Layout
  ( Layout (..), Grid (..), themeIndex, layout, topOf, shownItem, sidebarDests, onPage, videoRect, menuRows, bannerRows, gridFor, offsetFor, posterSlots, posterAhead, hasArt, menuArt, overlayArea, overlayArt, overVideo
  ) where

import Data.Maybe (fromMaybe, isJust, isNothing, mapMaybe)
import qualified Data.Sequence as Seq

import Terminal.Graphics (Rect (..), placeholderMax)
import Core.Types
import UI.Model
import UI.State
import UI.Theme

data Layout = Layout
  { lBody :: Int -- ^ rows above the bottom bars
  , lSide :: Int -- ^ sidebar width, 0 when hidden
  , lMain :: Int -- ^ text width of the content region
  , lPanel :: Int -- ^ text width of the detail panel, 0 when there is none
  , lStrip :: Int -- ^ rows of the detail strip used when there is no panel
  , lHead :: Int -- ^ rows above the list inside the content region
  , lList :: Int -- ^ rows left for the list
  , lArt :: Maybe (Int, Int) -- ^ cells of the poster in the panel or strip
  , lNowBar :: Bool
  }

data Grid = Grid {gCols, gRows, gArtW, gArtH, gCellW, gCellH :: Int}

topOf :: St -> Maybe View
topOf st = case views st of
  v : _ -> Just v
  [] -> Nothing

-- | Where the video goes: the whole screen but the controls and any open list.
videoRect :: St -> Maybe Rect
videoRect st
  | cinema st, Browse <- screen st, isJust (playing st), isNothing (help st), isNothing (prompt st) =
      Just (Rect 0 (bannerRows st) w (max 1 (h - below - bannerRows st)))
  | otherwise = Nothing
  where
    (w, h) = termSize st
    below = case menu st of
      Just m -> menuRows st m + 2 + length [() | Just s <- [mSearch m], sTyping s || sQuery s /= ""]
      Nothing
        | not (bare st) -> 2
        | isJust (notice st) -> 1
        | otherwise -> 0

-- | Where plugin overlays go: over the video, or over the page above the bars.
overlayArea :: St -> Rect
overlayArea st = fromMaybe (Rect 0 (bannerRows st) (fst (termSize st)) (lBody (layout st))) (videoRect st)

-- | An overlay's poster as (item, cells wide, cells high), where it can be a real image.
overlayArt :: St -> Overlay -> Maybe (ItemId, Int, Int)
overlayArt st o
  | hasArt st, isJust (cellPx st), Just item <- overlayPoster o, rows > 0 = Just (item, (rows * 4 + 2) `div` 3, rows)
  | otherwise = Nothing
  where
    Rect _ _ w h = overlayArea st
    -- No taller than the space, nor wider with a column each side.
    rows = minimum [overlayRows o, h, placeholderMax, ((w - 2) * 3 - 2) `div` 4]

-- | Whether anything must be solid over the video.
overVideo :: St -> Bool
overVideo = not . null . overlays

-- | Rows the warning at the top takes.
bannerRows :: St -> Int
bannerRows st = if maybe False pNoAudio (playing st) then 1 else 0

-- | Lines of a list shown under the video.
menuRows :: St -> Menu -> Int
menuRows st m = max 1 (min (length (mEntries m)) (snd (termSize st) `div` 3))

-- | Whether posters are drawn: they need true colour, and are not text.
hasArt :: St -> Bool
hasArt st = richColor st && not (noColor st) && not (prefAsciiOnly (prefs st)) && themeIndex st /= 3

themeIndex :: St -> Int
themeIndex st = prefTheme (prefs st) `mod` length themeNames

-- | The item the detail panel describes.
shownItem :: St -> Maybe Item
shownItem st = case topOf st of
  Nothing -> Nothing
  Just v -> case (selectedItem v, vPlace v) of
    (Just i, _) -> Just i
    (Nothing, PDetails i) -> Just i
    (Nothing, PQueue) -> pItem <$> playing st
    _ -> Nothing

sidebarDests :: St -> [Dest]
sidebarDests st = concat (destinations (caps st) (isJust (playing st)) (libs st))

-- | A page that shows its subject itself, across content and panel.
onPage :: St -> Bool
onPage st = case vPlace <$> topOf st of
  Just (PDetails _) -> True
  Just PQueue -> isJust (playing st)
  _ -> False

layout :: St -> Layout
layout st =
  Layout body side mainW panel strip headRows (max 1 (body - 2 - headRows - strip)) art nowBar
  where
    (w, h) = termSize st
    nowBar = isJust (target st) || (isJust (playing st) && dest st /= DNow)
    body = max 1 (h - 1 - bannerRows st - (if nowBar then 1 else 0))
    side
      | w >= 120 = 18
      | w >= 56 = 16
      | focus st == FSide = 18
      | otherwise = 0
    described = dest st /= DSettings && not (onPage st)
    wide = w - (if side > 0 then side + 1 else 0) - 2
    -- Below 104 columns a panel would leave no room for tiles.
    gridOnly = w < 104 && maybe False (isGridAt st wide (body - 2)) (topOf st)
    panel
      | described, not gridOnly, w >= 80 = max 24 (min 56 (w * 3 `div` 10))
      | otherwise = 0
    mainW = max 10 (wide - (if panel > 0 then panel + 3 else 0))
    strip
      | panel > 0 || not described || w >= 80 || body < 22 = 0
      | dest st == DDevices || maybe False (isGridAt st mainW (body - 2)) (topOf st) = 0
      | otherwise = 6
    headRows
      | dest st == DSearch = 2
      | otherwise = 0
    isGridAt s width rows v = isJust (gridAt s width rows v)
    art
      | not (hasArt st) = Nothing
      | onPage st =
          -- Up to 24x18, leaving a readable column beside it.
          let ah = min 18 (min (body - 6) ((mainW - 38) * 3 `div` 4))
           in if ah >= 6 then Just (poster ah) else Nothing
      | panel > 0 =
          let ah = min 18 (min (body * 2 `div` 5) (panel * 3 `div` 4))
           in if ah >= 8 then Just (poster ah) else Nothing
      | strip > 0 = Just (6, 5)
      | otherwise = Nothing
    poster ah = ((ah * 4 + 2) `div` 3, ah)

gridFor :: St -> View -> Maybe Grid
gridFor st = gridAt st (lMain l) (lBody l - 2)
  where
    l = layout st

gridAt :: St -> Int -> Int -> View -> Maybe Grid
gridAt st width rows v
  | hasArt st, not (gridOff st), tiles, cols >= 3, rows >= cellH = Just (Grid cols shownRows aw ah cellW (cellH + gap))
  | otherwise = Nothing
  where
    tiles = case (vPlace v, Seq.lookup 0 (vRows v)) of
      (PList _, Just (ItemRow i)) -> itemKind i `elem` [Movie, Series, Season, BoxSet, MusicAlbum]
      _ -> False
    (aw, ah)
      | rows >= 42 = (14, 10)
      | rows >= 24 = (12, 9)
      | otherwise = (10, 7)
    cellW = aw + 2
    cellH = ah + 3
    cols = width `div` cellW
    shownRows = (rows + 1) `div` cellH
    -- A blank row between tile rows, when it costs none of them.
    gap = if (rows + 2) `div` (cellH + 1) == shownRows then 1 else 0

-- | The first line (or tile row) to show, keeping the cursor in view.
offsetFor :: St -> View -> Int
offsetFor st v = case gridFor st v of
  Just gr -> scrollFor (gRows gr) ((n + gCols gr - 1) `div` gCols gr) (vCursor v `div` gCols gr) (vOffset v)
  Nothing -> scrollFor (lList (layout st)) n (vCursor v) (vOffset v)
  where
    n = Seq.length (vRows v)

-- | The size of the poster beside a list, when one of its rows has one and it
-- can be a real image.
menuArt :: St -> Maybe (Int, Int)
menuArt st
  | Just s <- mSearch =<< menu st
  , any (isJust . snd) (sAll s)
  , hasArt st, isJust (cellPx st), not (cinema st)
  , fst (termSize st) >= 70, snd (termSize st) >= 16 =
      Just (14, 10)
  | otherwise = Nothing

-- | Posters now on screen, as (item, pixel width, pixel height).
posterSlots :: St -> [(ItemId, Int, Int)]
posterSlots st
  | not (hasArt st) = []
  | otherwise = [(i, w, h * 2) | (i, w, h) <- mapMaybe (overlayArt st) (overlays st)] <> listed <> detail <> tiles
  where
    l = layout st
    listed = [(i, w, h * 2) | Just (w, h) <- [menuArt st], Just (_, Just i) <- [menu st >>= highlighted]]
    detail = case (lArt l, shownItem st) of
      (Just (w, h), Just i) -> [(itemId i, w, h * 2)]
      _ -> []
    tiles = case topOf st of
      Just v | Just gr <- gridFor st v ->
        let from = offsetFor st v * gCols gr
            visible = Seq.take (gCols gr * gRows gr) (Seq.drop from (vRows v))
         in [(itemId i, gArtW gr, gArtH gr * 2) | ItemRow i <- foldr (:) [] visible]
      _ -> []

-- | Posters likely to be shown soon, so scrolling does not find them missing:
-- the next two screens of tiles and the one before, and the panel's next few.
posterAhead :: St -> [(ItemId, Int, Int)]
posterAhead st = case topOf st of
  Just v | hasArt st -> panel v <> tiles v
  _ -> []
  where
    panel v = case lArt (layout st) of
      Just (w, h) -> slots w h (span' (vCursor v + 1) 8 v <> span' (vCursor v - 2) 2 v)
      Nothing -> []
    tiles v = case gridFor st v of
      Just gr ->
        let page = gCols gr * gRows gr
            from = offsetFor st v * gCols gr
         in slots (gArtW gr) (gArtH gr) (span' (from + page) (2 * page) v <> span' (from - page) page v)
      Nothing -> []
    span' from n v = foldr (:) [] (Seq.take (n + min 0 from) (Seq.drop (max 0 from) (vRows v)))
    slots w h rows = [(itemId i, w, h * 2) | ItemRow i <- rows]
