# Lazyfin

Keyboard-first Jellyfin client for the terminal. Haskell, Brick, mpv.

## Run

Needs GHC 9.10, Cabal, mpv built with the `kitty` video output, and Ghostty or kitty.

The native engine (in development, mpv still does playback) also needs, to build, a C compiler, `pkg-config` and the
development files of FFmpeg (`libavcodec`, `libavfilter`, `libavformat`, `libavutil`, `libswresample`, `libswscale`),
`libass`, `libpipewire` and SDL3 (3.3 or later); on Arch and Artix that is `ffmpeg libass libpipewire sdl3 pkgconf`. At run time it needs the same
libraries and a sound system SDL3 can use (PipeWire, PulseAudio or ALSA). Built against FFmpeg 9.1, libass 0.17.5 and SDL 3.4.20;
older versions are untried. The window and sound use a patched copy of the Haskell `sdl3` binding in
[vendor/sdl3-hs](vendor/sdl3-hs/PATCHES.md), over the system SDL3. The libraries are linked dynamically; a distributed binary must meet their licences
(FFmpeg is LGPL or GPL depending on how it was built).

    cabal run lazyfin               # your server
    cabal run lazyfin -- --demo     # no server; test clips go in ~/.cache/lazyfin (9 MB)
    cabal run lazyfin -- --window   # play in mpv's own window instead

To keep Cabal's store and index inside the project, export `CABAL_DIR="$PWD/.cabal-home"` first.

`Tab` moves between sidebar, content and detail, `Enter` acts, `Esc` goes back, `?` lists all keys.
## Watching

Video plays inside the terminal. `Space` pauses, `←` `→` seek, `↑` `↓` set volume, `a` audio, `c` subtitles on/off (`C` to choose),
`n` `p` next and previous, `f` hides the controls, `Esc` returns to the library while playback continues.
`v` on Now Playing goes back to the video.

In a terminal without the Kitty graphics protocol only music plays, unless you pass `--window`.
Posters are real images in Ghostty and kitty, block characters in other true-colour terminals, and text otherwise.


A server address without a scheme means `https`, except `:8096` on a local host.
The access token is saved in the XDG config directory (mode 0600); the password is never stored.

## mpv settings

Lazyfin does **not** read your `mpv.conf`, scripts (including system ones such as `mpv-mpris`) or key bindings: a control socket, script or log file named there
could hand your Jellyfin token to other programs or to the network. To pass a setting, use
`LAZYFIN_MPV_ARGS`, for example `LAZYFIN_MPV_ARGS="--hwdec=auto-safe --audio-device=..."`.
Don't pass `--include` with your whole `mpv.conf`; that brings the problem back.

## Testing

    scripts/ci.sh              # build with warnings as errors (C and Haskell), then tests
    SANITIZE=1 scripts/ci.sh   # the same with AddressSanitizer and UBSan in the C code cabal builds
    test/e2e/e2e.sh check      # play in Ghostty on a virtual display against a fake server

`scripts/ci.sh` also runs the C engine checks in [test/engine](test/engine/README.md), which always use sanitizers and
need Python 3 and the `ffmpeg` command.

Cabal does not recompile C objects or `.hsc` output when only a header in `cbits/` changes. `scripts/ci.sh` always
does; after a plain `cabal build`, delete `build/cbits` and the generated `build/Playback/Native.hs` in the build directory.

## Layout

| Path | Contents |
|---|---|
| `src/Core/` | Shared types (`Backend`, `Player`) and report glue (`Session`) |
| `src/Jellyfin/` | HTTP client, config, mock |
| `src/Playback/` | mpv over JSON IPC, native engine binding, mock |
| `cbits/` | Native engine in C ([architecture](ARCHITECTURE.md)) |
| `vendor/sdl3-hs/` | SDL3 binding, [patched](vendor/sdl3-hs/PATCHES.md) |
| `src/Terminal/` | Kitty graphics: detection, video frames, images, sharing output with Vty |
| `src/UI/` | Brick interface ([design](docs/DESIGN.md)) |

`Core.Queue` is the playback queue. `Backend` and `StartPlayer` are plain records and functions; real and mock are two values.
Blocking calls run off the UI thread. Playback knows nothing about Jellyfin.

## Known limitations

- Never run against a real Jellyfin server. See [the feature matrix](docs/FEATURES.md).
- Trailers are local files only; YouTube trailers are not supported.
- Search results, playlists and Live TV lists cannot be sorted or filtered.
- "Direct stream" is inferred from the server's transcode reasons.
- While transcoding, changing audio or subtitles restarts playback at the same position.
- A subtitle file that fails to load shifts the numbering of the later ones.
- Video was verified in Ghostty 1.4 only, on a virtual X display with software rendering. Not yet tried
  in kitty, on Wayland, over SSH or on a real GPU. tmux is not supported.
- Frames are at most 1280 pixels wide (480 over SSH); larger windows scale them up.
- `kill -9` or a crash sends Jellyfin no final "stopped" report.
- The chapter list shows only chapters the server reports; the chapter keys also follow the file's own.
