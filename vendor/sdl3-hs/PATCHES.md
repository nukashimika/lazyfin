# Local copy of sdl3-hs

Source: github.com/klukaszek/sdl3-hs at `d4a6b6e21f48cafb40028537a6cc9f55aa0943d3`, BSD-3-Clause (`LICENSE`).
Library only: no `examples/`, `test/` or `SDL3` submodule. The system SDL3 is linked.

## Changes

`src/SDL3/Audio.hsc`

- `Storable SDLAudioSpec`: `poke` no longer prints to stdout (it corrupted the terminal UI).
- `format` is read and written at the width of the C `SDL_AudioFormat` enum (32 bits), not as `Word16`, which left
  half the field uninitialised. The Haskell type is unchanged.
- `safe` instead of `unsafe` imports, so a call blocked on the sound server does not stall the runtime at a GC:
  `SDL_OpenAudioDevice`, `SDL_CloseAudioDevice`, `SDL_OpenAudioDeviceStream`, `SDL_DestroyAudioStream`,
  `SDL_GetAudioDeviceFormat`, `SDL_GetAudioStreamDevice`, `SDL_PutAudioStreamData`, `SDL_GetAudioStreamQueued`,
  `SDL_FlushAudioStream`, `SDL_ClearAudioStream`, `SDL_SetAudioStreamGain`, `SDL_PauseAudioStreamDevice`,
  `SDL_ResumeAudioStreamDevice`, `SDL_GetAudioPlaybackDevices`, `SDL_GetAudioDeviceName`.

`src/SDL3/Init.hsc`

- `safe` imports for `SDL_Init`, `SDL_InitSubSystem`, `SDL_QuitSubSystem`, `SDL_Quit`.

`src/SDL3/Video.hsc`, `src/SDL3/Hints.hsc`

- `sdlCreateWindow`, `sdlSetWindowTitleEx` and `sdlSetHint` pass strings as UTF-8, which SDL expects, not in the
  locale encoding (a non-ASCII title failed to open a window in a non-UTF-8 locale). Other strings in the binding
  are still locale-encoded.

`sdl3.cabal`

- Library only, so `cabal build all` builds nothing else. Removed the example executables, the `examples` flag, the example data files and `binding-checker`.
- Removed `-Wall`.
