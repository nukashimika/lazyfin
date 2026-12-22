module QueueSpec (spec) where

import Data.List (sort)
import System.Random (mkStdGen)
import Test.Hspec
import Test.QuickCheck hiding (shuffle)

import Core.Queue

spec :: Spec
spec = describe "queue" $ do
  let q = maybe (error "empty") id (fromList "abc" 1)
  it "stops at the ends unless repeating" $ do
    fmap current (skip 1 q) `shouldBe` Just 'c'
    skip 2 q `shouldBe` Nothing
    fmap current (skip 2 (setRepeat RepeatAll q)) `shouldBe` Just 'a'
    fmap current (finished (setRepeat RepeatOne q)) `shouldBe` Just 'b'
  it "keeps the current entry when editing" $ do
    items (playNext 'x' q) `shouldBe` "abxc"
    current (remove 0 q) `shouldBe` 'b'
    remove 1 q `shouldBe` q
  it "shuffles only what is still to come" $
    property $ \(NonEmpty xs) i seed ->
      let original = maybe (error "empty queue") id (fromList (xs :: [Int]) i)
          shuffled = shuffle (mkStdGen seed) original
          keep = take (position original + 1)
       in keep (items shuffled) == keep (items original) && sort (items shuffled) == sort xs
