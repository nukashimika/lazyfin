-- | Colour themes and glyph sets. Attributes name meanings, not looks; no state is carried by colour alone.
module UI.Theme
  ( themeNames, themeMap, pluginThemeMap
  , accent, dim, strong, bad, alarm, rule, sel, held, field, fieldOn, keycap, surface, card, marked
  , Glyphs (..), glyphs
  ) where

import Brick (AttrMap, AttrName, attrMap, attrName)
import Brick.Widgets.Edit (editAttr, editFocusedAttr)
import Data.Maybe (isJust)
import Data.Text (Text)
import qualified Data.Text as T
import Data.Word (Word8)
import qualified Graphics.Vty as V

import Core.Types (Paint (..), PluginTheme (..))

accent, dim, strong, bad, alarm, rule, sel, held, field, fieldOn, keycap, surface, card, marked :: AttrName
accent = attrName "accent" -- keys, progress, active destination
dim = attrName "dim" -- muted: meta, labels
strong = attrName "strong" -- titles
bad = attrName "bad" -- errors
alarm = attrName "alarm" -- the warning banner
rule = attrName "rule" -- faint: separators, empty bar, disabled
sel = attrName "sel" -- the focus bar
held = attrName "held" -- the cursor of a region without focus
field = attrName "field" -- text input, button
fieldOn = attrName "fieldOn" -- focused text input
keycap = attrName "keycap" -- a key name
surface = attrName "surface" -- popups and placeholders
card = attrName "card" -- plugin overlays; needs a background to be solid over video
marked = attrName "marked" -- words selected in one

themeNames :: [Text]
themeNames = ["Dusk", "Terminal", "High contrast", "Mono"]

-- | @noColor@ (the NO_COLOR convention) forces Mono; without 256 colours Dusk behaves as Terminal.
themeMap :: Bool -> Bool -> Int -> AttrMap
themeMap noColor rich n
  | noColor = mono
  | otherwise = case n `mod` length themeNames of
      0 | rich -> dusk
        | otherwise -> terminal
      1 -> terminal
      2 -> contrast
      _ -> mono
  where
    on style = V.withStyle V.defAttr style
    fore c = V.withForeColor V.defAttr c
    both f b = fore f `V.withBackColor` b
    bold a = a `V.withStyle` V.bold
    rgb = V.linearColor :: Int -> Int -> Int -> V.Color
    ink = rgb 0x16 0x16 0x1e
    amber = rgb 0xe5 0xb5 0x67
    text = rgb 0xd8 0xd8 0xe2
    muted = rgb 0x90 0x90 0xa6
    faint = rgb 0x45 0x45 0x5a
    raised = rgb 0x23 0x23 0x30
    dusk =
      attrMap
        (both text ink)
        [ (accent, fore amber)
        , (dim, fore muted)
        , (strong, on V.bold)
        , (bad, bold (fore (rgb 0xf7 0x76 0x8e)))
        , (alarm, bold (both (rgb 0xff 0xff 0xff) (rgb 0xc0 0x1c 0x28)))
        , (rule, fore faint)
        , (sel, bold (both ink amber))
        , (held, on V.bold)
        , (field, both text raised)
        , (fieldOn, both text raised)
        , (surface, V.defAttr `V.withBackColor` raised)
        , (card, both text raised)
        , (marked, bold (both ink amber))
        , (keycap, bold (fore amber))
        , (editAttr, both text raised)
        , (editFocusedAttr, both text raised)
        ]
    terminal =
      attrMap
        V.defAttr
        [ (accent, fore V.yellow)
        , (dim, fore V.brightBlack)
        , (strong, on V.bold)
        , (bad, bold (fore V.red))
        , (alarm, bold (both V.brightWhite V.red))
        , (rule, fore V.brightBlack)
        , (sel, bold (both V.black V.yellow))
        , (held, on V.bold)
        , (keycap, bold (fore V.yellow))
        -- Not black: terminals often have it as their own background.
        , (card, both V.brightWhite V.brightBlack)
        , (marked, bold (both V.black V.yellow))
        ]
    contrast =
      let white = V.brightWhite
          yellow = V.brightYellow
       in attrMap
            (both white V.black)
            [ (accent, both yellow V.black)
            , (dim, both V.white V.black)
            , (strong, bold (both white V.black))
            , (bad, bold (both V.brightRed V.black))
            , (alarm, bold (both V.brightWhite V.red))
            , (rule, both V.white V.black)
            , (sel, bold (both V.black yellow))
            , (held, bold (both white V.black))
            , (field, V.withStyle (both white V.black) V.underline)
            , (fieldOn, V.withStyle (both white V.black) V.underline)
            , (keycap, bold (both yellow V.black))
            , (card, both V.black white)
            , (marked, bold (both V.black yellow))
            , (editAttr, V.withStyle (both white V.black) V.underline)
            , (editFocusedAttr, V.withStyle (both white V.black) V.underline)
            ]
    mono = attrMap V.defAttr monoStyles

-- | Attributes that need no colour.
monoStyles :: [(AttrName, V.Attr)]
monoStyles =
  [ (accent, on V.bold)
  , (dim, on V.dim)
  , (strong, on V.bold)
  , (bad, on V.bold)
  , (alarm, bold (on V.reverseVideo))
  , (rule, on V.dim)
  , (sel, bold (on V.reverseVideo))
  , (held, on V.bold)
  , (field, on V.underline)
  , (fieldOn, on V.underline)
  , (keycap, on V.bold)
  , (card, on V.reverseVideo)
  -- Reversed like its box, or video would show behind it.
  , (marked, on V.reverseVideo `V.withStyle` V.underline)
  , (editAttr, on V.underline)
  , (editFocusedAttr, on V.underline)
  ]
  where
    on = V.withStyle V.defAttr
    bold a = a `V.withStyle` V.bold

{- | A plugin's colours. @text@ is everything's ground; what a theme leaves out
looks as in Mono, so that the cursor can always be seen.
-}
pluginThemeMap :: PluginTheme -> AttrMap
pluginThemeMap theme = attrMap (maybe V.defAttr paint (lookup "text" paints)) (monoStyles ++ concatMap named paints)
  where
    paints = themePaints theme
    named (role, p) = case role of
      "text" -> []
      -- The editor draws with its own names.
      "field" -> [(field, paint p), (editAttr, paint p)]
      "fieldOn" -> [(fieldOn, paint p), (editFocusedAttr, paint p)]
      "surface" -> (surface, paint p) : [(card, paint p) | isJust (paintBg p)]
      "sel" -> [(sel, paint p), (marked, paint p)]
      _ -> [(attrName (T.unpack role), paint p)]
    paint (Paint fg bg b u) =
      let colour set = maybe id (\(r, g, bl) a -> set a (V.linearColor (int r) (int g) (int bl)))
          styled on style a = if on then a `V.withStyle` style else a
       in styled b V.bold . styled u V.underline . colour V.withForeColor fg . colour V.withBackColor bg $ V.defAttr
    int = fromIntegral :: Word8 -> Int

data Glyphs = Glyphs
  { gCursor, gWatched, gQuarter, gHalf, gMost, gFavorite, gPlaying, gPaused, gDone, gTodo :: Text
  , gEllipsis, gCrumb, gSep, gMask, gRecord, gOn, gOff, gDescending, gAscending, gRule, gMore, gHeld, gTimes, gBlock, gHead :: Text
  }

-- | 'True' for ASCII only. Every glyph is one column wide.
glyphs :: Bool -> Glyphs
glyphs False = Glyphs "▌" "✓" "◔" "◑" "◕" "★" "▶" "‖" "━" "─" "…" " › " "  ·  " "•" "●" "●" "○" "↓" "↑" "│" "›" "›" "×" "█" "●"
glyphs True = Glyphs ">" "v" "~" "~" "~" "*" ">" "=" "=" "-" "~" " > " "  |  " "*" "R" "x" "." "v" "^" "|" ">" "-" "x" "#" "o"
