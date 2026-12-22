-- | The playback queue: a non-empty list with a cursor. Pure.
module Core.Queue
  ( Queue
  , Repeat (..)
  , fromList
  , items
  , position
  , current
  , repeatMode
  , setRepeat
  , skip
  , finished
  , jump
  , enqueue
  , playNext
  , remove
  , shuffle
  ) where

import Data.Sequence (Seq)
import Data.Sequence qualified as Seq
import Data.Foldable (toList)
import System.Random (RandomGen, uniformR)

data Repeat = RepeatOff | RepeatOne | RepeatAll
  deriving stock (Eq, Show, Enum, Bounded)

-- Invariant: entries is non-empty and position is a valid index.
data Queue a = Queue {entries :: Seq a, position :: Int, repeatMode :: Repeat}
  deriving stock (Eq, Show)

-- | Nothing for an empty list; the start index is clamped.
fromList :: [a] -> Int -> Maybe (Queue a)
fromList [] _ = Nothing
fromList xs i = Just (Queue (Seq.fromList xs) (max 0 (min i (length xs - 1))) RepeatOff)

items :: Queue a -> [a]
items = toList . entries

current :: Queue a -> a
current q = Seq.index (entries q) (position q)

setRepeat :: Repeat -> Queue a -> Queue a
setRepeat r q = q{repeatMode = r}

-- | The user pressing next or previous. Nothing past either end unless repeating all.
skip :: Int -> Queue a -> Maybe (Queue a)
skip n q
  | repeatMode q == RepeatAll = Just q{position = target `mod` size}
  | target < 0 || target >= size = Nothing
  | otherwise = Just q{position = target}
  where
    target = position q + n
    size = Seq.length (entries q)

-- | The current entry played to its end.
finished :: Queue a -> Maybe (Queue a)
finished q
  | repeatMode q == RepeatOne = Just q
  | otherwise = skip 1 q

jump :: Int -> Queue a -> Queue a
jump i q = q{position = max 0 (min i (Seq.length (entries q) - 1))}

-- | Add to the end.
enqueue :: a -> Queue a -> Queue a
enqueue x q = q{entries = entries q Seq.|> x}

-- | Add right after the current entry.
playNext :: a -> Queue a -> Queue a
playNext x q = q{entries = Seq.insertAt (position q + 1) x (entries q)}

-- | The current entry and unknown indexes are left alone.
remove :: Int -> Queue a -> Queue a
remove i q
  | i == position q || i < 0 || i >= Seq.length (entries q) = q
  | otherwise = q{entries = Seq.deleteAt i (entries q), position = position q - fromEnum (i < position q)}

-- | Shuffles what is still to come; played entries and the current one stay.
shuffle :: RandomGen g => g -> Queue a -> Queue a
shuffle gen q = q{entries = done <> Seq.fromList (go gen (toList rest))}
  where
    (done, rest) = Seq.splitAt (position q + 1) (entries q)
    go _ [] = []
    go g xs =
      let (i, g') = uniformR (0, length xs - 1) g
       in case splitAt i xs of
            (before, x : after) -> x : go g' (before <> after)
            (before, []) -> before -- unreachable: i < length xs
