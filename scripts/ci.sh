#!/bin/sh
# Build with warnings as errors, then run the tests.
# SANITIZE=1 builds the C engine with AddressSanitizer and UBSan, in a separate build directory.
set -e
cd "$(dirname "$0")/.."
export CABAL_DIR="$PWD/.cabal-home"
# Nothing here may reach a real sound server.
export SDL_AUDIO_DRIVER=dummy PULSE_SERVER=unix:/nonexistent PIPEWIRE_REMOTE=nonexistent
builddir="${BUILDDIR:-dist-newstyle/ci}"
flags="--ghc-options=-Werror -fwerror-c"
if [ -n "$SANITIZE" ]; then
  builddir="$builddir-sanitize"
  flags="$flags -fsanitize"
  # GHC's runtime never frees everything, so leak reports would be noise.
  export ASAN_OPTIONS="${ASAN_OPTIONS:-detect_leaks=0}"
fi
# Cabal reuses C objects and hsc2hs output when only a header changed: always redo them.
rm -rf "$builddir"/build/*/ghc-*/lazyfin-*/build/cbits "$builddir"/build/*/ghc-*/lazyfin-*/build/Playback/Native.hs
cabal build --builddir="$builddir" --enable-tests $flags all
# C engine checks: silent, loopback only. First, because NativeSpec uses the fixtures run.py makes.
ENGINE_BUILDDIR="$builddir/engine" python3 -I test/engine/run.py
cabal test --builddir="$builddir" $flags
