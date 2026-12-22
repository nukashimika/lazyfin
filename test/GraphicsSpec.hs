{-# LANGUAGE OverloadedStrings #-}

module GraphicsSpec (spec) where

import qualified Data.ByteString.Char8 as B
import Test.Hspec hiding (fit)

import Terminal.Graphics

spec :: Spec
spec = do
  describe "parseFrames" $ do
    let noise = "\ESC[?25l\ESC_Ga=d\ESC\\\ESC[1;1f"
        shared = noise <> "\ESC_Ga=T,t=s,f=24,s=4,v=2,q=2,m=1;L25hbWU=\ESC\\"
        inline = noise <> "\ESC_Ga=T,f=24,s=4,v=2,m=1\ESC\\\ESC_Gm=1;AAAA\ESC\\\ESC_Gm=0;BBBB\ESC\\"
        seen = map (\f -> (fWidth f, fHeight f, fShared f, fData f)) . fst
    it "keeps frames and discards everything else" $ do
      seen (parseFrames (shared <> shared)) `shouldBe` replicate 2 (4, 2, True, "L25hbWU=")
      seen (parseFrames inline) `shouldBe` [(4, 2, False, "AAAABBBB")]
    it "gets the same frames however the pipe splits them" $ do
      let stream = shared <> inline
          fed (got, rest) chunk = let (new, left) = parseFrames (rest <> chunk) in (got <> new, left)
          inPieces size = seen (foldl fed ([], "") (chunksOf size stream))
      mapM_ (\size -> inPieces size `shouldBe` seen (parseFrames stream)) [1 .. 40]

  it "fits a picture inside a region without stretching it" $ do
    let info = Info 8 16 True True
    fit info (Rect 0 0 100 40) (1280, 720) `shouldBe` Rect 0 6 100 28
    fit info (Rect 0 0 200 20) (1280, 720) `shouldBe` Rect 64 0 71 20
  where
    chunksOf n s = if B.null s then [] else B.take n s : chunksOf n (B.drop n s)
