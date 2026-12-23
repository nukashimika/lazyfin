module UIModelSpec (spec) where

import Control.Concurrent
import Control.Monad (void)
import Control.Concurrent.Async (async, cancel)
import Data.IORef
import Data.List (nub)
import System.Timeout (timeout)
import qualified Data.Sequence as Seq
import qualified Graphics.Vty as V
import Test.Hspec

import Core.Types
import Terminal.Graphics (Rect (..))
import UI.Keys
import UI.Layout (posterAhead, posterSlots, videoRect)
import UI.State
import UI.Model
import UI.Play (inTurn, stopAll)
import UIFixtures
import qualified Data.Text as T

spec :: Spec
spec = do
  it "offers more room to bring the sound forward than to delay it" $
    (minimum audioDelays, maximum audioDelays) `shouldBe` (-0.5, 0.2)

  describe "subtitle key" $ do
    let sub n l on = Track n SubtitleTrack l on (Just l)
        off = [sub 1 "fre" False, sub 2 "eng" False, sub 3 "eng" False]
    it "turns on the preferred language, else the first" $
      map (\l -> subtitlePick l Nothing off) [Just "eng", Just "ger", Nothing] `shouldBe` [Just 2, Just 1, Just 1]
    it "brings back the one last turned off" $
      subtitlePick (Just "eng") (Just 3) off `shouldBe` Just 3
    it "turns off whatever is on" $
      subtitlePick (Just "eng") (Just 3) [sub 1 "fre" True] `shouldBe` Nothing

  describe "cursor" $ do
    let view = setRows (homeRows [movie "a"] [] [movie "b"]) 0 (newView 1 PHome "Home" Nothing)
    it "starts on the first selectable row and skips headings" $ do
      selectedRow view `shouldBe` Just (ItemRow (movie "a"))
      selectedRow (move 1 view) `shouldBe` Just (ItemRow (movie "b"))
      selectedRow (move (-1) view) `shouldBe` selectedRow view
    it "stays on the same item when the rows are reloaded" $ do
      let rows names = map (ItemRow . movie) names
          v = move 1 (setRows (rows ["a", "b"]) 2 (newView 1 PHome "" Nothing))
      selectedItem (setRows (rows ["new", "a", "b"]) 3 v) `shouldBe` Just (movie "b")
    it "asks for another page only near the end of a partial list" $ do
      let v = setRows (replicate 100 (ItemRow (movie "a"))) 140 (newView 1 (PList Favorites) "" Nothing)
      wantsMore v `shouldBe` False
      wantsMore v{vCursor = 90} `shouldBe` True
      wantsMore (appendRows (replicate 40 (ItemRow (movie "a"))) 140 v){vCursor = 139} `shouldBe` False
    it "scrolls only as far as it takes to keep the cursor in view" $ do
      scrollFor 10 100 0 0 `shouldBe` 0
      scrollFor 10 100 8 0 `shouldBe` 1
      scrollFor 10 100 5 3 `shouldBe` 3
      scrollFor 10 100 99 0 `shouldBe` 90

  describe "home" $ do
    it "shows a few of each list and the way to the rest" $ do
      let many = [movie (T.pack (show n)) | n <- [1 .. 9 :: Int]]
          rows = homeRows many [] []
      length [() | ItemRow _ <- rows] `shouldBe` 4
      rows `shouldSatisfy` elem (NavRow "All in progress" PResume)
    it "omits empty sections" $
      homeRows [] [] [] `shouldBe` []
    it "groups search results by kind" $
      searchRows [(movie "s"){itemKind = Song}, movie "m"] `shouldBe` [Heading "Movies", ItemRow (movie "m"), Gap, Heading "Songs", ItemRow (movie "s"){itemKind = Song}]
    it "lists Live TV in the sidebar only when allowed" $ do
      let entries c = concat (destinations c False [Library (ItemId "tv") "Live TV" LiveTvLibrary])
      entries allowed `shouldSatisfy` elem (DLibrary (Library (ItemId "tv") "Live TV" LiveTvLibrary))
      entries forbidden `shouldSatisfy` all ((/= "Live TV") . destName)

  describe "track keys" $
    it "restarts the server's stream, which holds one track of each, remux included" $
      let by method = serverTracks (Playing 1 (movie "a") Nothing Nothing method [] defaultOptions False)
       in map by [Just Transcode, Just DirectStream, Just DirectPlay, Nothing] `shouldBe` [True, True, False, False]

  describe "details" $ do
    let d = Details [] [Chapter "One" 0] [stream 1 AudioTrack True, stream 2 SubtitleTrack False] [] []
        rows caps = detailRows caps [] (movie "a"){itemPosition = 60} d
        stream n k def = MediaStream n k "s" Nothing def
    it "offers resume, play, and one line each for audio, subtitles and chapters" $
      rows allowed `shouldSatisfy` \r -> all (`elem` r) [PlayRow 60, PlayRow 0, ChoiceRow CAudio, ChoiceRow CSubtitles, ChoiceRow CChapters]
    it "hides transcoding when not allowed" $ do
      rows allowed `shouldSatisfy` elem TranscodedRow
      rows forbidden `shouldSatisfy` notElem TranscodedRow
    it "plays the default audio stream until one is chosen" $ do
      let both = d{detailStreams = [stream 1 AudioTrack False, stream 3 AudioTrack True]}
      chosenAudio defaultPrefs both defaultOptions `shouldBe` Just (stream 3 AudioTrack True)
      chosenAudio defaultPrefs both defaultOptions{optAudioStream = Just 1} `shouldBe` Just (stream 1 AudioTrack False)

  describe "queries" $ do
    it "reverses the order when chosen again" $
      let once = chooseSort SortName defaultQuery
       in (queryDescending once, queryDescending (chooseSort SortName once)) `shouldBe` (False, True)
    it "never combines watched with unwatched" $
      queryFilters (toggleFilter OnlyPlayed (toggleFilter OnlyUnplayed defaultQuery)) `shouldBe` [OnlyPlayed]
    it "toggles a filter off" $
      queryFilters (toggleFilter OnlyFavorites (toggleFilter OnlyFavorites defaultQuery)) `shouldBe` []

  describe "text" $ do
    it "removes control characters from server strings" $
      clean "a\ESC[2Jb\n" `shouldBe` "a [2Jb "
    it "has an ASCII form" $ asciiOnly "a · b… é" `shouldBe` "a - b~ ?"
    it "formats times" $ do
      clock 3723 `shouldBe` "1:02:03"
      duration 6240 `shouldBe` "1h 44m"
    it "steps through speeds and stops at the ends" $
      (stepSpeed 1 1, stepSpeed (-1) 0.5, stepSpeed 1 2) `shouldBe` (1.25, 0.5, 2)

  describe "posters" $
    it "asks for the next ones before they are scrolled to" $ do
      let names = [T.pack ('m' : show n) | n <- [1 .. 30 :: Int]]
          view = setRows (map (ItemRow . movie) names) 30 (newView 1 (PList Favorites) "" Nothing)
          st = initialState{screen = Browse, richColor = True, trueColor = True, termSize = (120, 40), views = [view]}
          ids slots = [i | (i, _, _) <- slots]
          listed = st{gridOff = True}
      ids (posterSlots listed) `shouldBe` [ItemId "m1"]
      take 8 (ids (posterAhead listed)) `shouldBe` map ItemId (take 8 (drop 1 names))
      -- As tiles: the screen after this one, none of them on it already.
      posterSlots st `shouldSatisfy` ((> 1) . length)
      posterAhead st `shouldSatisfy` any (`notElem` posterSlots st)

  describe "video view" $ do
    let tv = RemoteSession "s" "TV" "app" "me" Nothing 0 False True
        film = Playing 1 (movie "a") Nothing Nothing Nothing [] defaultOptions False
        watching = initialState{screen = Browse, playing = Just film, cinema = True, termSize = (100, 30)}
    it "keys act on the video shown, not on a taken device" $ do
      fmap remoteId (controlled watching{target = Just tv}) `shouldBe` Nothing
      fmap remoteId (controlled watching{target = Just tv, cinema = False}) `shouldBe` Just "s"
    it "does not survive signing out" $
      (cinema (signedOut watching{bare = True}), bare (signedOut watching{bare = True})) `shouldBe` (False, False)
    it "closes when music starts and stays for the next video" $ do
      cinema (startingOn Song watching) `shouldBe` False
      cinema (startingOn Episode watching) `shouldBe` True
    it "can be stopped before the player has arrived" $
      fmap pId (playing (abandonStart watching)) `shouldBe` Nothing
    it "keeps a row for a notice while the controls are hidden" $ do
      videoRect watching{bare = True} `shouldBe` Just (Rect 0 0 100 30)
      videoRect watching{bare = True, notice = Just (Problem "no")} `shouldBe` Just (Rect 0 0 100 29)

  describe "failed playback" $ do
    let onNow = initialState{dest = DNow, cameFrom = DSearch}
    it "returns to the previous page, with or without the video view" $ do
      afterFailure Movie onNow{cinema = True} `shouldBe` Just DSearch
      afterFailure Movie onNow `shouldBe` Just DSearch
    it "stays put when browsing elsewhere or when music fails" $ do
      afterFailure Movie onNow{dest = DHome} `shouldBe` Nothing
      afterFailure Song onNow `shouldBe` Nothing

  describe "binge watching" $ do
    it "moves through the queue and opens it from the video" $ do
      map (\c -> cinemaAction (V.KChar c) []) "npNQ" `shouldBe` map Just [Next, Previous, Previous, ShowQueue]
      cinemaAction V.KLeft [] `shouldBe` Just SeekBack
      cinemaAction (V.KChar 'd') [] `shouldBe` Nothing
    it "opens the queue on what is playing" $ do
      let v = setRows (nowRows True [movie "a", movie "b", movie "c"] 1) 0 (newView 1 PQueue "" Nothing)
      selectedRow (toCurrentEntry v) `shouldBe` Just (QueueRow 1 (movie "b") True)
    it "starts the next player only after the last has finished" $ do
      done <- newEmptyMVar
      order <- newIORef []
      let note x = modifyIORef order (<> [x])
          quit _ = void (forkIO (threadDelay 50_000 >> note "old ended" >> putMVar done ()))
      old <- async (pure (Right (Player quit (readMVar done))))
      inTurn [old] (note "new started")
      void (timeout 1_000_000 (readMVar done))
      readIORef order `shouldReturn` ["old ended", "new started" :: String]

  describe "leaving" $ do
    it "quits a player that is still starting and waits for it" $ do
      done <- newEmptyMVar
      heard <- newIORef []
      late <- async $ do
        threadDelay 50_000
        pure (Right (Player (\c -> modifyIORef heard (c :) >> putMVar done ()) (readMVar done)))
      stopAll 1_000_000 [late]
      readIORef heard `shouldReturn` [Quit]
    it "gives up on a player that never arrives, without forgetting the others" $ do
      done <- newEmptyMVar
      never <- async (newEmptyMVar >>= readMVar)
      ready <- async (pure (Right (Player (\_ -> putMVar done ()) (readMVar done))))
      timeout 1_000_000 (stopAll 100_000 [never, ready]) `shouldReturn` Just ()
      tryReadMVar done `shouldReturn` Just ()
      cancel never

  describe "keys" $ do
    it "binds every action" $
      nub [a | (k, m) <- everyKey, Just a <- [lookupAction k m]] `shouldSatisfy` \bound ->
        all (`elem` bound) [minBound .. maxBound :: Action]
    it "lists only permitted actions in help" $ do
      let entries caps = concatMap (map snd . snd) (helpGroups caps)
      entries forbidden `shouldSatisfy` \e -> all (`notElem` e) ["record", "devices", "play on device"]
      entries allowed `shouldSatisfy` \e -> all (`elem` e) ["record", "devices", "play on device"]
    it "has no empty selection in an empty view" $
      selectedRow (newView 1 PQueue "" Nothing){vRows = Seq.empty} `shouldBe` Nothing
  where
    everyKey =
      [(V.KChar c, m) | c <- '\t' : [' ' .. '~'], m <- [[], [V.MCtrl]]]
        <> map (,[]) [V.KBackTab, V.KUp, V.KDown, V.KLeft, V.KRight, V.KEnter, V.KEsc, V.KBS, V.KDel, V.KHome, V.KEnd, V.KPageUp, V.KPageDown]
