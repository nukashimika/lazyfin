-- | What plugins put over pages and video, and picking words from it.
module UI.Overlay
  ( overlayLayers, showOverlays, pickable, startPick, movePick, settlePick, pickedWords
  ) where

import Brick
import Data.List (find, findIndex)
import qualified Data.Map.Strict as Map
import Data.Maybe (fromMaybe, listToMaybe)
import Data.Text (Text)
import qualified Data.Text as T

import Core.Types
import Terminal.Graphics (Rect (..))
import UI.Layout
import UI.Model (clean)
import UI.State
import UI.Theme
import UI.Widgets

-- | Part of a line: the words it lies between, one and the same for a word.
type Piece = (Int, Int, Text)

data Box = Box
  { boxOverlay :: Overlay
  , boxWidth :: Int -- ^ of what is inside
  , boxArt :: Maybe (Int, Int, Maybe Int) -- ^ cells of the poster, and its image once there
  , boxText :: [[Piece]]
  }

boxHeight :: Box -> Int
boxHeight b = artRows b + length (boxText b)

artRows :: Box -> Int
artRows b = maybe 0 (\(_, h, _) -> h) (boxArt b)

{- | Where each box goes, and how many of its rows fit. Those with the same place
stack in the order they were made, a line apart.
-}
placed :: St -> [(Location, Int, Box)]
placed st = concatMap stack [(down, across) | down <- [LT, EQ, GT], across <- [LT, EQ, GT]]
  where
    Rect left top cols rows = overlayArea st
    boxes = [b | o <- overlays st, Just b <- [box st o]]
    stack at@(down, across) = go (top + along down (rows - total)) here
      where
        here = [b | b <- boxes, overlayAt (boxOverlay b) == at]
        total = sum (map boxHeight here) + length here - 1
        go y (b : rest)
          | y < top + rows =
              (Location (left + along across (cols - boxWidth b - 2), y), min (boxHeight b) (top + rows - y), b)
                : go (y + boxHeight b + 1) rest
        go _ _ = []
    along side spare = case side of
      LT -> 0
      EQ -> max 0 (spare `div` 2)
      GT -> max 0 spare

-- | One layer a box.
overlayLayers :: St -> [Widget Name]
overlayLayers st = [translateLayer at (vLimit shownRows (draw b)) | (at, shownRows, b) <- placed st]
  where
    draw b = hLimit (boxWidth b + 2) (withAttr card (vBox (image b <> map (line b) (boxText b))))
    blank b = txt (T.replicate (boxWidth b + 2) " ")
    line b pieces =
      hBox $
        [txt " "]
          <> map (piece (overlaySelect (boxOverlay b))) pieces
          <> [txt (T.replicate (boxWidth b - sum [textWidth t | (_, _, t) <- pieces] + 1) " ")]
    piece key (i, j, t) = case picking st of
      Just p
        | Just (pickOf p) == key ->
            let from = fromMaybe (pickAt p) (pickFrom p)
                inside = min from (pickAt p) <= i && j <= max from (pickAt p)
                shown' = if inside then withAttr marked (txt t) else txt t
             in if i == pickAt p && j == i then showCursor WordCursor (Location (0, 0)) shown' else shown'
      _ -> txt t
    image b = case boxArt b of
      Nothing -> []
      Just (_, h, Nothing) -> replicate h (blank b)
      Just (w, h, Just ident) ->
        let before = 1 + (boxWidth b - w) `div` 2
            margin n = vBox (replicate h (txt (T.replicate n " ")))
         in [hBox [margin before, withCurrent (\base -> imageCellsOn base w h ident), margin (boxWidth b + 2 - before - w)]]
    withCurrent f = Widget Fixed Fixed $ do
      c <- getContext
      render (f (attrMapLookup (ctxAttrName c) (ctxAttrMap c)))

-- | What there is to draw of an overlay, if anything.
box :: St -> Overlay -> Maybe Box
box st o
  | inner < 1 || (null text && null art) = Nothing
  | otherwise = Just (Box o width art text)
  where
    lk = look st
    Rect _ _ cols rows = overlayArea st
    inner = cols - 2
    text = take rows (concatMap (flow inner . map plain) (paragraphs (overlayText o)))
    plain (i, gap, word) = (i, gap, plainText lk word)
    -- The poster: blank while it is on its way, gone if the item has none.
    art = case overlayArt st o of
      Just (item, w, h)
        | Just ident <- Map.lookup (item, w, h * 2) (artIds st) -> Just (w, h, Just ident)
        | Just (Fetched Nothing) <- Map.lookup (item, w, h * 2) (posters st) -> Nothing
        | otherwise -> Just (w, h, Nothing)
      Nothing -> Nothing
    width = maximum (0 : [w | Just (w, _, _) <- [art]] <> map (sum . map (\(_, _, t) -> textWidth t)) text)

{- | The text as lines of (number, space before, word). Words are what spaces
part; Chinese and Japanese have none, so each of their characters counts.
-}
paragraphs :: Text -> [[(Int, Text, Text)]]
paragraphs text
  | T.null said = []
  | otherwise = number 0 (map (tokens . clean) (T.splitOn "\n" said))
  where
    said = T.dropWhileEnd (== '\n') text
    number _ [] = []
    number n (ts : rest) = [(i, gap, word) | (i, (gap, word)) <- zip [n ..] ts] : number (n + length ts) rest
    tokens s
      | T.null rest = []
      | otherwise = (gap, word) : tokens more
      where
        (gap, rest) = T.span (== ' ') s
        (word, more) = case T.uncons rest of
          Just (c, after) | ideograph c -> (T.singleton c, after)
          _ -> T.break (\c -> c == ' ' || ideograph c) rest
    ideograph c = any (\(a, b) -> c >= a && c <= b) [('\x3040', '\x30ff'), ('\x3400', '\x4dbf'), ('\x4e00', '\x9fff'), ('\xf900', '\xfaff'), ('\x20000', '\x3ffff')]

-- | Wrap one line, keeping its spacing; a word too long is cut across lines.
flow :: Int -> [(Int, Text, Text)] -> [[Piece]]
flow width = go True [] 0
  where
    go _ line _ [] = [reverse line]
    go first line used all'@((i, space, word) : rest)
      | used + textWidth gap + textWidth word <= width =
          go first ((i, i, word) : [(i - 1, i, gap) | not (T.null gap)] <> line) (used + textWidth gap + textWidth word) rest
      | not (null line) = reverse line : go False [] 0 all'
      | not (T.null gap) = go first line used ((i, "", word) : rest)
      | otherwise =
          let (now, later) = cut word
           in [(i, i, now)] : if T.null later then go False [] 0 rest else go False [] 0 ((i, "", later) : rest)
      where
        -- A wrapped line does not start with the space it broke at.
        gap = if null line && not first then "" else space
    cut word =
      let fitting = length (takeWhile ((<= width) . textWidth) (drop 1 (T.inits word)))
       in T.splitAt (max 1 fitting) word

-- | The words that can be picked, as (overlay, word), in reading order.
pickable :: St -> [((Text, Int), Int)]
pickable st = case screen st of
  Browse ->
    once
      [ (key, i)
      | (_, shownRows, b) <- placed st
      , Just key <- [overlaySelect (boxOverlay b)]
      , line <- take (shownRows - artRows b) (boxText b)
      , (i, j, _) <- line
      , i == j
      ]
  _ -> []
  where
    -- A word cut across lines is there twice running.
    once (a : b : rest) | a == b = once (b : rest)
    once (a : rest) = a : once rest
    once [] = []

startPick :: St -> St
startPick st = st{picking = (\(key, i) -> Pick key i Nothing) <$> listToMaybe (pickable st)}

-- | On to the next word, around at the ends; a range stays in its overlay.
movePick :: Int -> St -> St
movePick d st = case picking st of
  Just p
    | words' <- [w | w@(key, _) <- pickable st, pickFrom p == Nothing || key == pickOf p]
    , Just at <- findIndex (== (pickOf p, pickAt p)) words'
    , (key, i) : _ <- drop ((at + d) `mod` length words') words' ->
        st{picking = Just p{pickOf = key, pickAt = i}}
  _ -> st

-- | Keep the cursor on a word that is there, as text and space change.
settlePick :: St -> St
settlePick st = case picking st of
  Just p
    | (pickOf p, pickAt p) `notElem` words' ->
        let same = [i | (key, i) <- words', key == pickOf p]
         in case reverse (takeWhile (<= pickAt p) same) <> same of
              i : _ -> st{picking = Just (Pick (pickOf p) i Nothing)}
              [] -> startPick st
  _ -> st
  where
    words' = pickable st

-- | Take what plugins now want shown. New text puts the cursor at its start.
showOverlays :: [Overlay] -> St -> St
showOverlays new st = settlePick st{overlays = new, picking = fresh <$> picking st}
  where
    fresh p
      | textOf (overlays st) == textOf new = p
      | otherwise = Pick (pickOf p) 0 Nothing
      where
        textOf = fmap overlayText . find ((== Just (pickOf p)) . overlaySelect)

-- | The words chosen, numbered from 0, and their text.
pickedWords :: St -> Maybe (Int, Int, Text)
pickedWords st = do
  p <- picking st
  o <- find ((== Just (pickOf p)) . overlaySelect) (overlays st)
  let other = fromMaybe (pickAt p) (pickFrom p)
      (from, to) = (min other (pickAt p), max other (pickAt p))
      parts = [chosen | line <- paragraphs (overlayText o), let chosen = [t | t@(i, _, _) <- line, i >= from, i <= to], not (null chosen)]
      joined = \case
        (_, _, first) : rest -> first <> T.concat [gap <> word | (_, gap, word) <- rest]
        [] -> ""
  pure (from, to, T.intercalate " " (map joined parts))
