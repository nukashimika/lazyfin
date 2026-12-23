-- | Renders whole screens to text, to check what is actually shown.
module UIDrawSpec (spec) where

import Data.List (isInfixOf)
import Brick (renderWidget)
import Data.Char (isAscii)
import Data.Foldable (toList)
import qualified Data.Text as T
import qualified Data.Text.Lazy as TL
import qualified Graphics.Vty as V
import Graphics.Vty.PictureToSpans (displayOpsForPic)
import Graphics.Vty.Span (SpanOp (..))
import Test.Hspec

import qualified Core.Queue as Q
import Core.Types
import Terminal.Graphics (Rect (..))
import UI.Content (panelOverflow)
import UI.Draw
import UI.Layout (layout, posterSlots, videoRect)
import UI.Model
import UI.Overlay
import UI.State
import UI.Theme
import UIFixtures

render :: (Int, Int) -> St -> String
render size st = unlines (map (concatMap text . toList) (toList (displayOpsForPic picture size)))
  where
    picture = renderWidget (Just (themeMap False True 0)) (draw st{termSize = size}) size :: V.Picture
    text = \case
      TextSpan{textSpanText = t} -> TL.unpack t
      Skip n -> replicate n ' '
      RowEnd n -> replicate n ' '

showing :: [Row] -> St
showing rows =
  initialState
    { screen = Browse
    , caps = allowed
    , libs = [Library (ItemId "m") "Movies" MovieLibrary]
    , dest = DFavorites
    , views = [setRows rows (length rows) (newView 1 (PList Favorites) "Favorites" Nothing)]
    }

watched, partial :: Item
watched = (movie "Seen"){itemPlayed = True, itemFavorite = True}
partial = (movie "Half"){itemPosition = 3000, itemOverview = Just "An overview."}

spec :: Spec
spec = do
  let st = showing [ItemRow partial, ItemRow watched]
      ascii = st{prefs = defaultPrefs{prefAsciiOnly = True}}
      sizes = [(200, 50), (120, 35), (80, 24), (60, 20)]

  it "marks selection, progress, watched and favorite without colour" $ do
    let screen' = render (120, 35) st
    mapM_ (screen' `shouldContain`) ["▌◑ Half", "✓ Seen", "★", "50m left"]

  it "lists plugins and their state in the settings" $ do
    let rows = settingRows allowed Nothing [PluginInfo "scrobble" PluginFailed [] [] []]
        screen' = render (120, 35) (showing rows){dest = DSettings}
    mapM_ (screen' `shouldContain`) ["Plugins", "scrobble            Failed", "Reload"]

  it "narrows a list and still knows which row is which" $ do
    let line name = (Entry name "" Nothing (pure ()), Just (ItemId name))
        found = map line ["Alpha", "Beta", "Alphabet"]
        full = Menu "History" (map fst found) 0 [] (Just (Find found "" True))
        narrowed = (narrowMenu "alp" full){mCursor = 1}
    highlighted narrowed `shouldBe` Just (2, Just (ItemId "Alphabet"))
    highlighted (narrowMenu "zzz" full) `shouldBe` Nothing
    let screen' = render (120, 35) (showing []){menu = Just narrowed}
    mapM_ (screen' `shouldContain`) ["/ alp", "Alphabet"]
    screen' `shouldNotContain` "Beta"
    -- With real graphics the highlighted row's poster is asked for, and only then.
    let seen = (showing []){menu = Just narrowed, richColor = True, cellPx = Just (10, 20), termSize = (120, 35)}
    posterSlots seen `shouldBe` [(ItemId "Alphabet", 14, 20)]
    posterSlots seen{cellPx = Nothing} `shouldBe` []

  it "keeps the sidebar at every size" $
    mapM_ (\size -> mapM_ (render size st `shouldContain`) ["Home", "Movies", "Settings"]) sizes

  it "uses only ASCII in ASCII mode" $ do
    let screen' = render (120, 35) ascii
    screen' `shouldSatisfy` all isAscii
    screen' `shouldContain` ">~ Half"

  it "shows a detail panel from 80 columns and a strip only when narrower but tall" $ do
    -- A panel adds a second rule between regions; the strip does not.
    let rules size = maximum (map (length . filter (== '│')) (lines (render size st)))
    (rules (120, 35), rules (80, 24), rules (70, 30)) `shouldBe` (2, 2, 1)
    render (70, 30) st `shouldContain` "An overview."
    render (120, 35) st `shouldNotContain` "Play from start"

  it "drops the bar, then the time, before cutting a title" $ do
    let long = partial{itemName = "A Title Long Enough To Need The Room"}
        home = (showing [ItemRow long]){dest = DHome}
        at w = render (w, 20) home{views = [v{vPlace = PHome} | v <- views home]}
    mapM_ (\w -> at w `shouldContain` T.unpack (itemName long)) [60, 70, 100]

  it "fills the partly-watched mark with the share watched" $ do
    let at position runtime = render (120, 35) (showing [ItemRow partial{itemPosition = position, itemRuntime = runtime}])
        of6000 position = at position (Just 6000)
    mapM_
      (\(position, mark) -> of6000 position `shouldContain` (mark <> " Half"))
      [(1, "◔"), (1999, "◔"), (2000, "◑"), (3999, "◑"), (4000, "◕"), (5999, "◕")]
    at 3000 Nothing `shouldContain` "◑ Half"

  it "gives the panel focus only when there is something to scroll" $ do
    let l = layout st{termSize = (120, 35)}
        long = showing [ItemRow partial{itemOverview = Just (T.replicate 500 "word ")}]
    panelOverflow st{termSize = (120, 35)} l `shouldBe` 0
    panelOverflow long{termSize = (120, 35)} l `shouldSatisfy` (> 0)

  it "keeps every line within the terminal at small sizes" $
    mapM_ (\size@(w, _) -> lines (render size st) `shouldSatisfy` all ((<= w) . length)) ((30, 8) : sizes)

  it "lists only what the server allows in the keys" $ do
    let keys c = render (120, 50) st{help = Just 0, caps = c}
    keys allowed `shouldContain` "play on device"
    keys forbidden `shouldNotContain` "play on device"
    keys forbidden `shouldNotContain` "record"

  it "shows a choice menu with its current value" $ do
    let m = Menu "Sort" [Entry "Name" "" (Just True) (pure ()), Entry "Rating" "" (Just False) (pure ())] 0 [] Nothing
    let screen' = render (100, 20) st{menu = Just m}
    screen' `shouldContain` "● Name"
    screen' `shouldContain` "○ Rating"

  it "says what is being played and how" $ do
    let status = PlayerStatus 90 (Just 600) True [] 1.5 0 Nothing
        playing' = Playing 1 partial (Just status) Nothing (Just Transcode) [] defaultOptions False
    render (100, 20) st{playing = Just playing'} `shouldContain` "1:30 / 10:00"
    let now = showing (nowRows True [partial] 0)
        screen' = render (120, 35) now{dest = DNow, playing = Just playing', views = [v{vPlace = PQueue} | v <- views now]}
    mapM_ (screen' `shouldContain`) ["Paused", "1.5×", "Muted", "Audio", "Subtitles"]

  it "names states plainly" $ do
    render (80, 20) (showing []) `shouldContain` "No favorites yet"
    let failed' = st{views = [(newView 1 PHome "Home" Nothing){vLoad = LoadFailed TimedOut}]}
    render (80, 20) failed' `shouldContain` "! Server timed"

  it "shows a problem even with the video controls hidden" $ do
    let film = Playing 1 partial Nothing Nothing Nothing [] defaultOptions False
    render (80, 20) st{playing = Just film, cinema = True, bare = True, notice = Just (Problem "End of queue")}
      `shouldContain` "! End of queue"

  it "offers skipping and the queue under the video only when there is a queue" $ do
    let film = Playing 1 partial Nothing Nothing Nothing [] defaultOptions False
        watching = st{playing = Just film, cinema = True}
        both = watching{queue = Q.fromList [partial, watched] 0}
    mapM_ (render (80, 20) both `shouldContain`) ["Skip", "Queue", "esc Back"]
    render (80, 20) watching `shouldNotContain` "Queue"
    render (80, 20) watching `shouldContain` "f Hide"

  it "warns across the top while there is no audio device, over pages and video" $ do
    let film = Playing 1 partial Nothing Nothing Nothing [] defaultOptions True
        warning = "It appears you have no working audio device !"
    mapM_
      (\s -> take 1 (lines (render (80, 20) s)) `shouldSatisfy` any (warning `isInfixOf`))
      [st{playing = Just film}, st{playing = Just film, cinema = True}, st{playing = Just film, cinema = True, bare = True}]
    render (80, 20) st{playing = Just film{pNoAudio = False}} `shouldNotContain` warning

  it "starts the video below the no-audio banner" $ do
    let film missing = Playing 1 partial Nothing Nothing Nothing [] defaultOptions missing
        top missing = rTop <$> videoRect st{termSize = (80, 20), playing = Just (film missing), cinema = True}
    (top False, top True) `shouldBe` (Just 0, Just 1)

  it "lays overlays over pages and video, solid, inside the space above the bars" $ do
    let note at text = Overlay text Nothing 10 at Nothing
        over = st{overlays = [note (LT, GT) "First\nSecond  line", note (LT, GT) "Stacked", note (GT, LT) "Low"]}
        film = Playing 1 partial Nothing Nothing Nothing [] defaultOptions False
        rows s = lines (render (80, 20) s)
        found what = map fst . filter ((what `isInfixOf`) . snd) . zip [0 :: Int ..] . rows
    mapM_ (\s -> (found "First" s, found "Second  line" s, found "Stacked" s) `shouldBe` ([0], [1], [3])) [over, over{playing = Just film, cinema = True}]
    -- Above the key bar, and above the video controls.
    found "Low" over `shouldBe` [18]
    found "Low" over{playing = Just film, cinema = True} `shouldBe` [17]
    map (drop 66) (take 1 (rows over)) `shouldBe` [" First        "]
    -- What is not covered is left as it was.
    concat (take 1 (rows over)) `shouldContain` "Home"
    render (20, 5) over `shouldContain` "First"

  it "draws only an overlay's text without images" $ do
    let s = st{overlays = [Overlay "Words" (Just (ItemId "p")) 6 (LT, LT) Nothing, Overlay "" (Just (ItemId "p")) 6 (GT, GT) Nothing]}
    posterSlots s{richColor = True} `shouldNotContain` [(ItemId "p", 8, 12)]
    render (80, 20) s `shouldContain` "Words"
    posterSlots s{richColor = True, cellPx = Just (8, 16), termSize = (80, 20)} `shouldContain` [(ItemId "p", 8, 12)]

  it "moves through the words of selectable overlays, and picks a word or a range" $ do
    let note text key = Overlay text Nothing 10 (LT, GT) key
        over = st{overlays = [note "not these" Nothing, note "Hello,  there\nworld" (Just ("a", 1)), note "\26085\26412 go" (Just ("a", 2))]}
        began = startPick over{termSize = (80, 20)}
        word = fmap (\(_, _, t) -> t) . pickedWords
        step n s = iterate (movePick 1) s !! n
        ranged s = s{picking = (\p -> p{pickFrom = Just (pickAt p)}) <$> picking s}
    render (80, 20) over `shouldContain` "Select text"
    render (80, 20) st{overlays = [note "no" Nothing]} `shouldNotContain` "Select text"
    map (word . (`step` began)) [0 .. 6] `shouldBe` map Just ["Hello,", "there", "world", "\26085", "\26412", "go", "Hello,"]
    word (movePick (-1) began) `shouldBe` Just "go"
    word (step 2 (ranged began)) `shouldBe` Just "Hello,  there world"
    -- A range stays in its overlay.
    word (step 3 (ranged began)) `shouldBe` Just "Hello,"
    -- A word cut over two lines is still one.
    let long = startPick st{termSize = (12, 20), overlays = [note "abcdefghijklmnop z" (Just ("a", 1))]}
    map (word . (`step` long)) [0, 1] `shouldBe` map Just ["abcdefghijklmnop", "z"]
    -- New text starts over; text that is gone ends it.
    (picking (showOverlays [note "other words" (Just ("a", 1))] (step 1 began))) `shouldBe` Just (Pick ("a", 1) 0 Nothing)
    picking (showOverlays [] began) `shouldBe` Nothing

  it "offers both ways to sign in" $ do
    let screen' = render (60, 20) initialState{screen = SignIn (newForm "http://host" "me" Nothing)}
    mapM_ (screen' `shouldContain`) ["Sign in", "Quick Connect", "Password"]
