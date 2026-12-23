-- | Drawing primitives of the design system: text, lines, posters, dialogs.
module UI.Widgets
  ( Look (..), look, tidy, label, padTo, fit, wrap, keepEnd
  , rowLine, Emphasis (..), bar, headBar, bigCode, framed, keyHints, artImage, imageCells, imageCellsOn, placeholder, dialog, message
  ) where

import Brick
import Brick.Widgets.Border (border, borderAttr, borderWithLabel)
import Brick.Widgets.Border.Style (ascii, unicodeRounded)
import Brick.Widgets.Center (centerLayer)
import qualified Data.ByteString as BS
import Data.Text (Text)
import qualified Data.Text as T
import qualified Graphics.Vty as V

import Core.Types
import Terminal.Graphics (placeholderRows)
import UI.Model
import UI.State
import UI.Theme

-- | How text and glyphs are drawn.
data Look = Look {g :: Glyphs, plainText :: Text -> Text}

look :: St -> Look
look st = Look (glyphs a) (if a then asciiOnly else id)
  where
    a = prefAsciiOnly (prefs st)

-- | Make any text safe to draw.
tidy :: Look -> Text -> Text
tidy l = plainText l . clean

label :: Look -> Text -> Widget n
label l = txt . tidy l

-- | Cut to at most @n@ columns, marking the cut.
fit :: Look -> Int -> Text -> Text
fit l n t
  | n <= 0 = ""
  | textWidth t <= n = t
  | otherwise = shrink (T.take n t) <> gEllipsis (g l)
  where
    shrink s = if textWidth s > n - 1 then shrink (T.dropEnd 1 s) else T.stripEnd s

padTo :: Look -> Int -> Text -> Text
padTo l n t = let c = fit l n t in c <> T.replicate (n - textWidth c) " "

keepEnd :: Look -> Int -> Text -> Text
keepEnd l n t
  | textWidth t <= n = t
  | otherwise = gEllipsis (g l) <> T.takeEnd (max 0 (n - 1)) t

-- | Greedy word wrap into at most @maxLines@ lines of @width@ columns.
wrap :: Look -> Int -> Int -> Text -> [Text]
wrap l width maxLines = cut . go "" . T.words . tidy l
  where
    go current [] = [current | current /= ""]
    go current (w : ws)
      | current == "", textWidth w > width = let (a, b) = T.splitAt width w in a : go "" (b : ws)
      | current == "" = go w ws
      | textWidth current + 1 + textWidth w <= width = go (current <> " " <> w) ws
      | otherwise = current : go "" (w : ws)
    cut ls
      | maxLines <= 0 = []
      | length ls <= maxLines = ls
      | otherwise = case splitAt (maxLines - 1) ls of
          (front, rest) -> front <> [fit l width (T.unwords (take 2 rest))]

data Emphasis = Unselected | Selected | Held -- ^ selected in a region without focus
  deriving stock (Eq)

{- | One list line of exactly @width@ columns: marker, state glyph, name and a
right-aligned note. A selected line is one solid bar.
-}
rowLine :: Look -> Int -> Emphasis -> Text -> AttrName -> Text -> Text -> Widget Name
rowLine l width emphasis state nameAttr name note = case emphasis of
  Unselected -> content
  Selected -> showCursor RowCursor (Location (0, 0)) (forceAttr sel content)
  Held -> forceAttr held content
  where
    marker = case emphasis of
      Unselected -> " "
      Selected -> gCursor (g l)
      Held -> gHeld (g l)
    note' = fit l (max 0 (width * 3 `div` 5)) (tidy l note)
    noteWidth = if note' == "" then 0 else textWidth note' + 2
    nameWidth = max 1 (width - 4 - noteWidth)
    content =
      hBox
        [ withAttr accent (txt marker)
        , withAttr accent (txt state)
        , txt " "
        , withAttr nameAttr (txt (padTo l nameWidth (tidy l name)))
        , txt (if note' == "" then "" else "  ")
        , withAttr dim (txt note')
        , txt " "
        ]

bar :: Look -> Int -> Double -> Widget n
bar l len ratio =
  withAttr accent (txt (T.replicate done (gDone (g l))))
    <+> withAttr rule (txt (T.replicate (len - done) (gTodo (g l))))
  where
    done
      | ratio <= 0 = 0
      | otherwise = max 1 (min len (round (fromIntegral len * ratio)))

-- | A progress bar with a playhead.
headBar :: Look -> Int -> Double -> Widget n
headBar l len ratio =
  withAttr accent (txt (T.replicate done (gDone (g l)) <> gHead (g l)))
    <+> withAttr rule (txt (T.replicate (len - done - 1) (gTodo (g l))))
  where
    done = max 0 (min (len - 1) (round (fromIntegral (len - 1) * ratio)))

-- | As many @key what@ pairs as fit, in order.
keyHints :: Look -> Int -> [(Text, Text)] -> Widget n
keyHints l width = hBox . go 0
  where
    go _ [] = []
    go used ((k, what) : rest)
      | used' > width = []
      | otherwise = withAttr keycap (txt k') : withAttr dim (txt (" " <> what <> "   ")) : go (used' + 3) rest
      where
        k' = tidy l k
        used' = used + textWidth k' + textWidth what + 1

-- | A poster as half-block cells, centred in a box of @w@ by @h@ cells.
artImage :: Int -> Int -> Poster -> Widget n
artImage w h (Poster pw ph rgb) = raw (V.translateX left (V.vertCat (top' : map line [0 .. rows - 1])) `place` h)
  where
    cols = min w pw
    rows = min h (max 1 (ph `div` 2)) -- an odd last line has no lower half to colour
    left = (w - cols) `div` 2
    top' = V.backgroundFill w ((h - rows) `div` 2)
    place img height = V.resizeHeight height (V.resizeWidth w img)
    line y = V.horizCat [cell x (2 * y) | x <- [0 .. cols - 1]]
    cell x y = V.char (attr x y) '▀'
    attr x y =
      let top = V.withForeColor V.defAttr (colour x y)
       in if y + 1 < ph then V.withBackColor top (colour x (y + 1)) else top
    colour x y =
      let at = 3 * (y * pw + x)
          channel k = if at + k < BS.length rgb then BS.index rgb (at + k) else 0
       in V.linearColor (channel 0) (channel 1) (channel 2)

-- | An image the terminal already holds, as cells that stand for it.
imageCells :: Int -> Int -> Int -> Widget n
imageCells = imageCellsOn V.defAttr

-- | The same with a background of its own, for margins the image leaves.
imageCellsOn :: V.Attr -> Int -> Int -> Int -> Widget n
imageCellsOn base w h ident = raw (V.vertCat (map (V.text' attr) (placeholderRows w h)))
  where
    attr = V.withForeColor base (V.linearColor (byte 16) (byte 8) (byte 0))
    byte s = (ident `div` (2 ^ (s :: Int))) `mod` 256

-- | Where a poster would be: a surface box with the first letter.
placeholder :: Look -> Int -> Int -> Text -> Widget n
placeholder l w h name =
  withSurface . vBox $ map (txt . centre) (replicate topRows "" <> [initial] <> replicate (h - topRows - 1) "")
  where
    initial = T.take 1 (tidy l name)
    topRows = max 0 ((h - 1) `div` 2)
    centre t =
      let gap = w - textWidth t
       in T.replicate (gap `div` 2) " " <> t <> T.replicate (gap - gap `div` 2) " "

-- | Everything inside sits on the theme's raised surface.
withSurface :: Widget n -> Widget n
withSurface = updateAttrMap (\m -> setDefaultAttr (attrMapLookup surface m) m)

-- | A rounded box with an optional title.
framed :: Look -> Text -> Int -> [Widget n] -> Widget n
framed l title width rows =
  updateAttrMap (mapAttrNames [(rule, borderAttr)]) . withBorderStyle borderStyle . frame . hLimit width . padLeftRight 1 $ vBox (map (padRight Max) rows)
  where
    borderStyle = if plainText l "é" == "é" then unicodeRounded else ascii
    frame
      | title == "" = border
      | otherwise = borderWithLabel (withAttr strong (txt (" " <> fit l (width - 4) (tidy l title) <> " ")))

-- | A bounded box over the page.
dialog :: Look -> Text -> Int -> [Widget n] -> Widget n
dialog l title width = centerLayer . withSurface . framed l title width

-- | A centred state: what is the case, and what to do about it.
message :: Look -> Int -> Int -> AttrName -> Text -> [(Text, Text)] -> Widget n
message l width height a what hints =
  padTop (Pad (max 0 (height `div` 3))) . vBox $
    map (centre . withAttr a . txt) what' <> [txt " "] <> [centre (keyHints l width hints) | not (null hints)]
  where
    what' = wrap l (max 1 width) 3 what
    centre w = Widget Greedy Fixed $ do
      r <- render w
      let gap = max 0 (width - V.imageWidth (image r))
      render (padLeft (Pad (gap `div` 2)) (raw (image r)))

-- | A code in half-block digits, to be read across a room; spaced text when it cannot be.
bigCode :: Look -> Text -> [Text]
bigCode l code = case traverse (`lookup` digits) (T.unpack code) of
  Just big | not (null big), plainText l "█" == "█" -> [T.intercalate " " (map (!! row) big) | row <- [0, 1, 2]]
  _ -> [T.intersperse ' ' (tidy l code)]
  where
    digits =
      zip
        "0123456789"
        [ ["█▀█", "█ █", "▀▀▀"], ["▀█ ", " █ ", "▀▀▀"], ["▀▀█", "█▀▀", "▀▀▀"], ["▀▀█", " ▀█", "▀▀▀"], ["█ █", "▀▀█", "  ▀"]
        , ["█▀▀", "▀▀█", "▀▀▀"], ["█▀▀", "█▀█", "▀▀▀"], ["▀▀█", "  █", "  ▀"], ["█▀█", "█▀█", "▀▀▀"], ["█▀█", "▀▀█", "▀▀▀"]
        ]
