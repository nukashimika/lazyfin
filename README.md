# Lazyfin

Keyboard-first Jellyfin client for the terminal. Haskell, Brick and its own FFmpeg player.

## Run

Needs Ghostty or kitty for video in the terminal (or `--window`), and:

| To | Install |
|---|---|
| build | GHC 9.10, Cabal, a C compiler, `pkg-config`, and the development files of FFmpeg (`libavcodec`, `libavfilter`, `libavformat`, `libavutil`, `libswresample`, `libswscale`), `libass`, `libpipewire` and SDL3 (3.3 or later) |
| run | the libraries above, and PipeWire, PulseAudio or ALSA |

On Arch and Artix: `ghc cabal-install pkgconf ffmpeg libass libpipewire sdl3`. Built against FFmpeg 9.1, libass 0.17.5
and SDL 3.4.20; older versions are untried. SDL3 is used through a [patched](vendor/sdl3-hs/PATCHES.md) copy of the Haskell
`sdl3` binding.

Lazyfin plays video itself. Until Lazyfin ships, mpv stays as a fallback: `LAZYFIN_ENGINE=mpv` uses it instead,
with the `kitty` video output in the terminal. `LAZYFIN_HWDEC=no` turns off hardware decoding in Lazyfin's own player.

    cabal run lazyfin               # your server
    cabal run lazyfin -- --demo     # no server; test clips go in ~/.cache/lazyfin (9 MB)
    cabal run lazyfin -- --window   # play video in a window of its own instead

To keep Cabal's store and index inside the project, export `CABAL_DIR="$PWD/.cabal-home"` first.

`Tab` moves between sidebar, content and detail, `Enter` acts, `Esc` goes back, `?` lists all keys.

A server address without a scheme means `https`, except `:8096` on a local host.
The access token is saved in the XDG config directory (mode 0600); the password is never stored.

## Watching

Video plays inside the terminal. `Space` pauses, `←` `→` seek, `↑` `↓` set volume, `a` audio, `c` subtitles on/off (`C` to choose),
`n` `p` next and previous, `b` chapters, `z` speed, `s` stop, `f` hides the controls,
`Esc` returns to the library while playback continues.
`v` on Now Playing goes back to the video.

In a terminal without the Kitty graphics protocol only music plays, unless you pass `--window`.
Posters are real images in Ghostty and kitty, block characters in other terminals with 256 or true colour,
and left out with the Mono theme, ASCII only or `NO_COLOR`.

`O` picks words from a plugin's overlay: `Tab` moves, `v` starts a range, `Enter` hands them to the plugin, `Esc` ends.

In the `--window` window, `Space` pauses, `←` `→` seek, `↑` `↓` set volume, `f` toggles full screen and `q` stops.

## mpv settings

These apply with `LAZYFIN_ENGINE=mpv`. Lazyfin does **not** read your `mpv.conf`, scripts (including system ones such as `mpv-mpris`) or key bindings: a control socket, script or log file named there
could hand your Jellyfin token to other programs or to the network. To pass a setting, use
`LAZYFIN_MPV_ARGS` (split on spaces), for example `LAZYFIN_MPV_ARGS="--hwdec=auto-safe --audio-device=..."`.
Don't pass `--include` with your whole `mpv.conf`; that brings the problem back.

## Licences

The libraries are linked dynamically. A binary you give to others must meet their terms:

| Library | Licence |
|---|---|
| FFmpeg | LGPL or GPL, depending on how it was built; the Arch and Artix build is GPL-3.0, which then covers the distributed binary |
| libass | ISC |
| libpipewire | MIT |
| SDL3 | zlib |
| `sdl3` Haskell binding ([vendor/sdl3-hs](vendor/sdl3-hs/LICENSE)) | BSD-3-Clause |

Lazyfin itself is GPL-3.0-or-later ([LICENSE](LICENSE)).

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
| `src/Playback/` | Native engine binding, sound output, `--window`, mpv over JSON IPC, mock |
| `cbits/` | Native engine in C ([architecture](ARCHITECTURE.md)) |
| `vendor/sdl3-hs/` | SDL3 binding, [patched](vendor/sdl3-hs/PATCHES.md) |
| `src/Terminal/` | Kitty graphics: detection, video frames, images, sharing output with Vty |
| `src/UI/` | Brick interface ([design](docs/DESIGN.md)) |
| `src/Plugin.hs`, `src/Plugin/` | Lua plugin host and web requests ([API](docs/PLUGINS.md)) |
| `examples/plugins/` | Example plugins |

`Core.Queue` is the playback queue. `Backend` and `StartPlayer` are plain records and functions; real and mock are two values.
Blocking calls run off the UI thread. Playback knows nothing about Jellyfin.

## Known limitations

- Used against one real Jellyfin server so far; most testing is against fake ones. Transcoding has not been tried against a real server. See [the feature matrix](docs/FEATURES.md).
- On a test sound server, sound was last measured 0 to 7 ms from the picture at normal speed, about 21 ms at 1.5x and about 109 ms at 2x (on a loaded machine). Bluetooth is untried. Settings has an audio delay.
- Trailers are local files only; YouTube trailers are not supported.
- Home's lists, search results, History, playlists and Live TV lists cannot be sorted or filtered.
- While transcoding, changing audio or subtitles restarts playback at the same position.
- A subtitle file that fails to load stays in the list and shows nothing; with mpv it shifts the numbering of the later ones.
- Automated video checks run in Ghostty 1.4 on a virtual X display. kitty and SSH are untried. tmux is not supported.
- `--window` has been checked on a virtual display only; Wayland, HiDPI and styled or bitmap subtitles in it are untried.
- The native engine scales and tone-maps on the GPU, or on the CPU without one. It opens the card at the main menu and keeps compiled shaders in `~/.cache/lazyfin/shaders`. HDR10 and Dolby Vision (profile 5 and 8.1 test clips) are checked; HLG is not, and none of it has been seen on an HDR screen. Without a working GPU, HDR drops frames. Hardware decoding has only been tried on NVIDIA.
- In the terminal, frames are at most 1280 pixels wide (480 without shared memory, as over SSH); larger windows scale them up.
- `kill -9` or a crash sends Jellyfin no final "stopped" report.
- The chapter list shows only chapters the server reports; the chapter keys also follow the file's own.

## Plugins

Experimental Lua plugins: commands, themes, lists, overlays over pages and video, entries on an item's page, web requests
and rewriting subtitle lines (text subtitles in Lazyfin's own player only). Overlays are not shown in the `--window` window.
See [docs/PLUGINS.md](docs/PLUGINS.md). Lua and `hslua` are MIT-licensed.

