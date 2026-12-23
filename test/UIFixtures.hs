-- | Values shared by the UI specs.
module UIFixtures where

import Data.Text (Text)

import Core.Types

movie :: Text -> Item
movie name =
  Item (ItemId name) name Movie Nothing Nothing (Just 6000) 0 False Nothing Nothing Nothing [] Nothing Nothing Nothing Nothing False Nothing Nothing Nothing Nothing Nothing Nothing Nothing Nothing

allowed, forbidden :: Capabilities
allowed = Capabilities True True True True "10.11.0"
forbidden = Capabilities False False False False "10.11.0"
