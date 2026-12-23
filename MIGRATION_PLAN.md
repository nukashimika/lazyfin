# Migration: SDL2 C API to the Haskell `sdl2` library

Checkpoint: tag `sdl-migration-checkpoint` (b745857). Feature work is frozen until this is done.

## Scope

"The C library" means SDL2. The FFmpeg, libass and PulseAudio engine in `cbits/` does not use SDL and is not part of
this migration.

## Audit

| Where | Use | Action |
|---|---|---|
| `cbits/window.c`, `cbits/window.h` | the only SDL calls | delete |
| `src/Playback/Window.hs` | FFI bindings to `window.c` | rewrite on `SDL` |
| `lazyfin.cabal` | `c-sources: cbits/window.c`, `pkgconfig: sdl2` | drop both, depend on the `sdl2` package |
| `test/engine/run.py`, `device.py` | link `sdl2` because they compile all of `cbits/` | drop from `LIBS` |
| `README.md`, `ARCHITECTURE.md` | describe the SDL2 window | update |
| `app/Main.hs` | calls `windowed` | unchanged |

## Design

One bound thread (`forkOS`) owns SDL. The sink leaves the newest picture in an `IORef`; that thread uploads it,
handles events and sends player commands. Only the high-level `SDL` modules: no `SDL.Raw`, no new FFI.

| C | Haskell (`sdl2` 2.5.6.1) |
|---|---|
| `SDL_InitSubSystem`, `SDL_QuitSubSystem` | `initialize [InitVideo]`, `quit` (no per-subsystem quit; SDL has no other user here) |
| `SDL_CreateWindow`, `SDL_CreateRenderer` | `createWindow`, `createRenderer` |
| `SDL_GetRendererOutputSize` | `rendererViewport`, else `windowSize` (no direct equivalent) |
| `SDL_CreateTexture`, `SDL_UpdateTexture` | `createTexture .. RGB24`, `updateTexture` (takes a `ByteString`) |
| `SDL_WaitEventTimeout`, `SDL_PollEvent` | `waitEventTimeout`, `pollEvents` |
| fullscreen, cursor | `setWindowMode`, `cursorVisible` |
| `SDL_HINT_RENDER_SCALE_QUALITY` | `HintRenderScaleQuality` |

## Limitations

- No `SDL_HINT_NO_SIGNAL_HANDLERS` in the library. Set the environment variable of that name before `initialize`.
- The `sdl2` package is itself a binding: the system SDL2 library is still required at build and run time.

## Order

1. Baseline: `scripts/ci.sh` on the checkpoint.
2. `graphics`: rewrite the window, delete the C, update build, harness and documents.
3. `qa`: review and run the acceptance list.
4. `main`: final audit, `scripts/ci.sh`, commit.

## Acceptance

- `scripts/ci.sh` passes.
- On a virtual display: open, picture, resize, pause, seek, fullscreen and back, `q`, close button, SIGTERM; a stopped
  report is sent; an unopenable display ends in `Failed`.
- No `SDL_` call, `SDL.h` or pkg-config `sdl2` remains in the repository's code.
- `qa` reviews.
