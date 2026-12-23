-- | One table for both dispatch and help, so they cannot disagree.
module UI.Keys (Action (..), lookupAction, builtinKey, cinemaAction, helpGroups) where

import Data.Maybe (isJust)
import Data.Text (Text)
import qualified Graphics.Vty as V

import Core.Types (Capabilities (..))

data Action
  = MoveDown | MoveUp | Top | Bottom | HalfDown | HalfUp | PageDown | PageUp
  | Activate | Open | Back | Leftward | Home | Search | Reload | ShowDetails | SortMenu | FilterMenu | Help
  | PlayResume | PlayStart | Favorite | Watched | Enqueue | PlayNextUp | AddToPlaylist | PlayOn | RecordOrRepeat
  | Pause | SeekBack | SeekForward | SeekBackFar | SeekForwardFar | Next | Previous | Stop
  | AudioMenu | SubtitleToggle | SubtitleMenu | SpeedMenu | Slower | Faster | ChapterBack | ChapterForward | ChapterMenu
  | VolumeDown | VolumeUp | Mute
  | ShowQueue | Remove | Shuffle
  | Devices | Settings | Theme | SignOut | QuitApp
  | FocusNext | FocusPrev | ToggleView | SelectText
  deriving stock (Eq, Show, Enum, Bounded)

data Binding = Binding
  { keys :: [(V.Key, [V.Modifier])]
  , shown :: Text
  , what :: Text
  , actions :: [Action] -- ^ one per key, or one for all
  }

plain :: Char -> (V.Key, [V.Modifier])
plain c = (V.KChar c, [])

key :: V.Key -> (V.Key, [V.Modifier])
key k = (k, [])

bind :: [(V.Key, [V.Modifier])] -> Text -> Text -> Action -> Binding
bind ks s w a = Binding ks s w [a]

pair :: Char -> Char -> Text -> Text -> Action -> Action -> Binding
pair x y s w a b = Binding [plain x, plain y] s w [a, b]

groups :: [(Text, [Binding])]
groups =
  [
    ( "Move"
    ,
      [ bind [plain 'j', key V.KDown] "j ↓" "down" MoveDown
      , bind [plain 'k', key V.KUp] "k ↑" "up" MoveUp
      , Binding [plain 'g', plain 'G'] "g G" "first, last" [Top, Bottom]
      , bind [key V.KHome] "home" "first" Top
      , bind [key V.KEnd] "end" "last" Bottom
      , Binding [(V.KChar 'd', [V.MCtrl]), (V.KChar 'u', [V.MCtrl])] "^d ^u" "half page" [HalfDown, HalfUp]
      , bind [key V.KPageDown] "pgdn" "page down" PageDown
      , bind [key V.KPageUp] "pgup" "page up" PageUp
      ]
    )
  ,
    ( "Browse"
    ,
      [ bind [key V.KEnter] "enter" "open or play" Activate
      , bind [plain 'l', key V.KRight] "l →" "open, right" Open
      , bind [plain 'h', key V.KLeft] "h ←" "left, back" Leftward
      , bind [key V.KEsc, key V.KBS] "esc" "back" Back
      , bind [key (V.KChar '\t')] "tab" "next panel" FocusNext
      , bind [key V.KBackTab, (V.KBackTab, [V.MShift])] "S-tab" "previous panel" FocusPrev
      , bind [] "1-9" "sidebar entry" FocusNext
      , bind [plain 'v'] "v" "posters or list, watch" ToggleView
      , bind [plain 'O'] "O" "select text" SelectText
      , bind [plain 'H'] "H" "home" Home
      , bind [plain '/'] "/" "search" Search
      , bind [plain 'i'] "i" "details" ShowDetails
      , bind [plain 'o'] "o" "sort" SortMenu
      , bind [plain 'f'] "f" "filter" FilterMenu
      , bind [plain 'r'] "r" "reload" Reload
      ]
    )
  ,
    ( "Item"
    ,
      [ pair 'p' 'P' "p P" "play, from start" PlayResume PlayStart
      , bind [plain '*'] "*" "favorite" Favorite
      , bind [plain 'w'] "w" "watched" Watched
      , bind [plain 'e'] "e" "add to queue" Enqueue
      , bind [plain 'E'] "E" "play next" PlayNextUp
      , bind [plain 'A'] "A" "add to playlist" AddToPlaylist
      , bind [plain 't'] "t" "play on device" PlayOn
      , bind [plain 'R'] "R" "record" RecordOrRepeat
      ]
    )
  ,
    ( "Playback"
    ,
      [ bind [plain ' '] "space" "pause" Pause
      , pair '[' ']' "[ ]" "seek -10 +30 s" SeekBack SeekForward
      , pair '{' '}' "{ }" "seek 1 min" SeekBackFar SeekForwardFar
      , pair 'n' 'N' "n N" "next, previous" Next Previous
      , bind [plain 's'] "s" "stop" Stop
      , bind [plain 'a'] "a" "audio track" AudioMenu
      , bind [plain 'c'] "c" "subtitles on/off" SubtitleToggle
      , bind [plain 'C'] "C" "subtitle track" SubtitleMenu
      , pair '<' '>' "< >" "slower, faster" Slower Faster
      , bind [plain 'z'] "z" "speed" SpeedMenu
      , pair ',' '.' ", ." "chapter" ChapterBack ChapterForward
      , bind [plain 'b'] "b" "chapters" ChapterMenu
      , Binding [plain '-', plain '+', plain '='] "- +" "volume" [VolumeDown, VolumeUp, VolumeUp]
      , bind [plain 'm'] "m" "mute, message" Mute
      ]
    )
  ,
    ( "Queue"
    ,
      [ bind [plain 'Q'] "Q" "show" ShowQueue
      , bind [plain 'd', key V.KDel] "d" "remove" Remove
      , bind [plain 'x'] "x" "shuffle" Shuffle
      , bind [] "R" "repeat" RecordOrRepeat
      ]
    )
  ,
    ( "Lazyfin"
    ,
      [ bind [plain 'D'] "D" "devices" Devices
      , bind [plain 'S'] "S" "settings" Settings
      , bind [plain 'T'] "T" "theme" Theme
      , bind [plain 'X'] "X" "sign out" SignOut
      , bind [plain '?'] "?" "keys" Help
      , bind [plain 'q'] "q" "quit" QuitApp
      ]
    )
  ]

lookupAction :: V.Key -> [V.Modifier] -> Maybe Action
lookupAction k mods =
  lookup (k, mods) [(kk, a) | (_, bs) <- groups, b <- bs, (kk, a) <- zip (keys b) (spread b)]
  where
    spread b = case actions b of
      [a] -> repeat a
      as -> as

-- | Whether Lazyfin uses the character itself: an action, or a sidebar entry.
builtinKey :: Char -> Bool
builtinKey c = isJust (lookupAction (V.KChar c) []) || c `elem` ['1' .. '9']

-- | Help entries the server and user permit, grouped.
helpGroups :: Capabilities -> [(Text, [(Text, Text)])]
helpGroups caps =
  [ (title, [(shown b, what b) | b <- bs, allowed b, what b `notElem` hidden])
  | (title, bs) <- groups
  ]
  where
    hidden = ["first", "last", "page down", "page up"]
    allowed b = case (what b, actions b) of
      ("record", _) -> canManageRecordings caps
      (_, a : _)
        | a == Devices || a == PlayOn -> canControlOthers caps
      _ -> True


-- | What a key does while the video is the content.
cinemaAction :: V.Key -> [V.Modifier] -> Maybe Action
cinemaAction k mods = case k of
  V.KEnter -> Just Pause
  V.KLeft -> Just SeekBack
  V.KRight -> Just SeekForward
  V.KChar 'h' -> Just SeekBack
  V.KChar 'l' -> Just SeekForward
  V.KUp -> Just VolumeUp
  V.KDown -> Just VolumeDown
  V.KChar 'k' -> Just VolumeUp
  V.KChar 'j' -> Just VolumeDown
  V.KChar 'p' -> Just Previous
  _ -> case lookupAction k mods of
    Just a | a `elem` allowed -> Just a
    _ -> Nothing
  where
    allowed =
      [ Pause, SeekBack, SeekForward, SeekBackFar, SeekForwardFar, Next, Previous, Stop, AudioMenu, SubtitleToggle, SubtitleMenu
      , SpeedMenu, Slower, Faster, ChapterBack, ChapterForward, ChapterMenu, VolumeDown, VolumeUp, Mute, Help, ShowQueue, SelectText ]
