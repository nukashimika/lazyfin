-- | The application state shared by drawing and event handling.
module UI.State where

import Brick (EventM)
import Brick.Widgets.Edit (Editor, editorText)
import Control.Concurrent (ThreadId)
import Control.Concurrent.Async (Async)
import Data.IORef (IORef)
import Data.List (find)
import Data.Map.Strict (Map)
import qualified Data.Map.Strict as Map
import Data.Maybe (isNothing)
import Data.Text (Text)
import qualified Data.Text as T
import Data.Time (TimeZone, utc)

import Core.Queue (Queue)
import Core.Types
import qualified Terminal.Graphics as Graphics
import UI.Model

data Name
  = ServerField | UserField | PasswordField | SignInButton | QuickButton | FoundEntry Int
  | PromptField | SearchField | RowCursor | MenuCursor | WordCursor
  deriving stock (Eq, Ord, Show)

type M = EventM Name St

-- | Every asynchronous result is the action it causes.
newtype Msg = Msg (M ())

data Env = Env
  { backend :: Backend
  , plugins :: Plugins
  , startPlayer :: StartPlayer
  , post :: Msg -> IO () -- ^ never blocks
  , graphics :: Maybe Graphics.Screen -- ^ a terminal that shows real images
  , integrated :: Bool -- ^ video plays inside this terminal
  , starts :: IORef [Async (Either ApiError Player)] -- ^ every play, for leaving cleanly
  }

data Form = Form
  { fServer, fUser, fPassword :: Editor Text Name
  , fFocus :: Name
  , fBusy :: Bool
  , fError :: Maybe Text
  , fFound :: [FoundServer]
  , fCode :: Maybe (Text, ThreadId) -- ^ Quick Connect code awaiting approval
  , fAttempt :: Int -- ^ drops replies to abandoned sign-ins
  }

newForm :: Text -> Text -> Maybe Text -> Form
newForm server user err =
  Form
    (editorText ServerField (Just 1) server)
    (editorText UserField (Just 1) user)
    (editorText PasswordField (Just 1) "")
    focus
    False
    err
    []
    Nothing
    0
  where
    focus
      | server == "" = ServerField
      | user == "" = UserField
      | otherwise = PasswordField

-- | The region keys act on. 'FSearch' is typing into the search field.
data Focus = FSide | FSearch | FMain | FPanel
  deriving stock (Eq, Show)

-- | A poster asked for; 'Nothing' inside 'Fetched' means the item has none.
data Art = Fetching | Fetched (Maybe Poster)

data Screen = Connecting | SignIn Form | Browse

-- | A short list of choices shown beside the list.
data Menu = Menu
  { mTitle :: Text
  , mEntries :: [Entry]
  , mCursor :: Int
  , mKeys :: [(Char, Text, Int -> M ())] -- ^ keys of its own, given the row
  , mSearch :: Maybe Find -- ^ for lists that can be narrowed
  }

data Entry = Entry
  { eLabel :: Text
  , eDetail :: Text
  , eChecked :: Maybe Bool
  , eRun :: M () -- ^ the menu is closed first
  }

data Find = Find
  { sAll :: [(Entry, Maybe ItemId)] -- ^ every row, with its poster
  , sQuery :: Text
  , sTyping :: Bool
  }

-- | The rows a query leaves, each with its place among all of them.
matching :: Text -> [(Entry, a)] -> [(Int, (Entry, a))]
matching query rows = [row | row@(_, (e, _)) <- zip [0 ..] rows, has (eLabel e) || has (eDetail e)]
  where
    has = T.isInfixOf (T.toCaseFold query) . T.toCaseFold

-- | Show only what matches, from the top.
narrowMenu :: Text -> Menu -> Menu
narrowMenu query m = case mSearch m of
  Just s -> m{mEntries = [e | (_, (e, _)) <- matching query (sAll s)], mCursor = 0, mSearch = Just s{sQuery = query}}
  Nothing -> m

-- | The highlighted row's place among all of them, and its poster.
highlighted :: Menu -> Maybe (Int, Maybe ItemId)
highlighted m = case drop (mCursor m) rows of
  row : _ -> Just row
  [] -> Nothing
  where
    rows = case mSearch m of
      Just s -> [(n, art) | (n, (_, art)) <- matching (sQuery s) (sAll s)]
      Nothing -> [(n, Nothing) | (n, _) <- zip [0 ..] (mEntries m)]

-- | One line of text input.
data Prompt = Prompt
  { prLabel :: Text
  , prEditor :: Editor Text Name
  , prSubmit :: Text -> M ()
  , prSecret :: Bool -- ^ masked
  }

-- | The word under the cursor of an overlay, and where a range was begun.
data Pick = Pick {pickOf :: (Text, Int), pickAt :: Int, pickFrom :: Maybe Int}
  deriving stock (Eq, Show)

data Notice = Info Text | Problem Text
  deriving stock (Eq, Show)

data Playing = Playing
  { pId :: Int -- ^ tags events, so a replaced player's events are ignored
  , pItem :: Item
  , pStatus :: Maybe PlayerStatus
  , pPlayer :: Maybe Player
  , pMethod :: Maybe PlayMethod
  , pChapters :: [Chapter]
  , pOptions :: PlayOptions -- ^ what this play was asked for, to restart it with one change
  , pNoAudio :: Bool -- ^ no working audio device
  }

-- | The server's stream, remux included, holds one audio track and only the
-- subtitles it serves: another choice needs a new stream.
serverTracks :: Playing -> Bool
serverTracks = maybe False (/= DirectPlay) . pMethod

data St = St
  { screen :: Screen
  , account :: Maybe Account
  , views :: [View] -- ^ innermost first; never empty while browsing
  , prompt :: Maybe Prompt
  , menu :: Maybe Menu
  , help :: Maybe Int -- ^ scroll offset while the keys are shown
  , notice :: Maybe Notice
  , playing :: Maybe Playing
  , queue :: Maybe (Queue Item)
  , prefs :: Prefs
  , themes :: [PluginTheme] -- ^ what plugins offer
  , pluginKeys :: [(Char, Text, Text)] -- ^ key, plugin, command
  , overlays :: [Overlay] -- ^ what plugins want on screen
  , picking :: Maybe Pick -- ^ choosing words of an overlay
  , caps :: Capabilities
  , listener :: Maybe ThreadId -- ^ receives remote control
  , noColor :: Bool
  , zone :: TimeZone
  , nextId :: Int
  , dest :: Dest
  , stash :: [(Dest, [View])] -- ^ the views of destinations not showing
  , libs :: [Library]
  , focus :: Focus
  , sideAt :: Int -- ^ sidebar cursor
  , cameFrom :: Dest -- ^ where Now playing returns to
  , searchEd :: Editor Text Name
  , searchGen :: Int -- ^ drops searches overtaken by typing
  , termSize :: (Int, Int)
  , richColor :: Bool -- ^ 256 colours or more: the Dusk theme and posters
  , trueColor :: Bool -- ^ 24-bit colour
  , target :: Maybe RemoteSession -- ^ the device the playback keys act on
  , panelAt :: Int -- ^ how far the focused panel is scrolled
  , posters :: Map (ItemId, Int, Int) Art
  , gridOff :: Bool -- ^ the user chose lists over poster tiles
  , cellPx :: Maybe (Int, Int) -- ^ pixel size of a cell, when posters are real images
  , artIds :: Map (ItemId, Int, Int) Int -- ^ posters held by the terminal
  , cinema :: Bool -- ^ the video fills the screen
  , bare :: Bool -- ^ cinema without controls
  , watchable :: Bool -- ^ video plays inside this terminal
  , lastSubtitle :: Maybe (ItemId, Int) -- ^ what the subtitle key last turned off
  , selSeen :: Maybe ItemId -- ^ the selection plugins are, or are about to be, told of
  , selGen :: Int -- ^ drops selections that did not rest
  , queueSeen :: ([ItemId], Int) -- ^ as plugins last heard it
  }

-- | Nothing is offered until the server says it is allowed.
noCapabilities :: Capabilities
noCapabilities = Capabilities False False False False ""

initialState :: St
initialState =
  St
    { screen = Connecting, account = Nothing, views = [], prompt = Nothing, menu = Nothing, help = Nothing
    , notice = Nothing, playing = Nothing, queue = Nothing, prefs = defaultPrefs, themes = [], pluginKeys = [], overlays = [], picking = Nothing, caps = noCapabilities
    , listener = Nothing, noColor = False, zone = utc, nextId = 0
    , dest = DHome, stash = [], libs = [], focus = FMain, sideAt = 0, cameFrom = DHome
    , searchEd = editorText SearchField (Just 1) "", searchGen = 0, termSize = (80, 24)
    , richColor = False, trueColor = False, target = Nothing, panelAt = 0, posters = Map.empty, gridOff = False, cellPx = Nothing, artIds = Map.empty, cinema = False, bare = False, watchable = False, lastSubtitle = Nothing, selSeen = Nothing, selGen = 0, queueSeen = ([], 0)
    }

-- | The plugin's theme in use, if the chosen one is on offer.
chosenTheme :: St -> Maybe PluginTheme
chosenTheme st = find ((== prefPluginTheme (prefs st)) . Just . themeName) (themes st)

-- | The device the playback keys act on.
controlled :: St -> Maybe RemoteSession
controlled st
  | cinema st = Nothing -- the video in front of you, whatever else is taken
  | otherwise = target st

-- | What the video view holds, put away.
leftCinema :: St -> St
leftCinema st
  | cinema st = st{cinema = False, bare = False, menu = Nothing}
  | otherwise = st

-- | An item of this kind is about to play.
startingOn :: ItemKind -> St -> St
startingOn = \case
  Song -> leftCinema
  _ -> id

-- | Give up on a player that has not arrived yet; it is told to quit when it does.
abandonStart :: St -> St
abandonStart st = case playing st of
  Just p | isNothing (pPlayer p) -> st{playing = Nothing}
  _ -> st

-- | Nothing that belonged to the session remains.
signedOut :: St -> St
signedOut st =
  (leftCinema st)
    { views = []
    , prompt = Nothing
    , menu = Nothing
    , help = Nothing
    , picking = Nothing
    , notice = Nothing
    , playing = Nothing
    , queue = Nothing
    , listener = Nothing
    , caps = noCapabilities
    , stash = []
    , libs = []
    , selSeen = Nothing
    , posters = Map.empty
    , dest = DHome
    , focus = FMain
    }

-- | Where to go back to when an item of this kind fails to play.
afterFailure :: ItemKind -> St -> Maybe Dest
afterFailure kind st
  | kind /= Song && dest st == DNow = Just (cameFrom st)
  | otherwise = Nothing
