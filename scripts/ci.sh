#!/bin/sh
# Build with warnings as errors, then run the tests.
set -e
cd "$(dirname "$0")/.."
export CABAL_DIR="$PWD/.cabal-home"
cabal build --builddir="${BUILDDIR:-dist-newstyle/ci}" --enable-tests --ghc-options=-Werror all
cabal test --builddir="${BUILDDIR:-dist-newstyle/ci}" --ghc-options=-Werror
