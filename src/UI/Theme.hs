-- | Colour themes and glyph sets. Attributes name meanings, not looks; no state is carried by colour alone.
module UI.Theme
  ( themeNames, themeMap
  , accent, dim, strong, bad, alarm, rule, sel, held, field, fieldOn, keycap, surface
  , Glyphs (..), glyphs
  ) where

import Brick (AttrMap, AttrName, attrMap, attrName)
import Brick.Widgets.Edit (editAttr, editFocusedAttr)
import Data.Text (Text)
import qualified Graphics.Vty as V

accent, dim, strong, bad, alarm, rule, sel, held, field, fieldOn, keycap, surface :: AttrName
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
            , (editAttr, V.withStyle (both white V.black) V.underline)
            , (editFocusedAttr, V.withStyle (both white V.black) V.underline)
            ]
    mono =
      attrMap
        V.defAttr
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
        , (editAttr, on V.underline)
        , (editFocusedAttr, on V.underline)
        ]

data Glyphs = Glyphs
  { gCursor, gWatched, gQuarter, gHalf, gMost, gFavorite, gPlaying, gPaused, gDone, gTodo :: Text
  , gEllipsis, gCrumb, gSep, gMask, gRecord, gOn, gOff, gDescending, gAscending, gRule, gMore, gHeld, gTimes, gBlock, gHead :: Text
  }

-- | 'True' for ASCII only. Every glyph is one column wide.
glyphs :: Bool -> Glyphs
glyphs False = Glyphs "▌" "✓" "◔" "◑" "◕" "★" "▶" "‖" "━" "─" "…" " › " "  ·  " "•" "●" "●" "○" "↓" "↑" "│" "›" "›" "×" "█" "●"
glyphs True = Glyphs ">" "v" "~" "~" "~" "*" ">" "=" "=" "-" "~" " > " "  |  " "*" "R" "x" "." "v" "^" "|" ">" "-" "x" "#" "o"
