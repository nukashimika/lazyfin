# Lazyfin

Lazyfin is a keyboard-driven Jellyfin client for the terminal, written in Haskell using Brick. It has its own FFmpeg-based player and uses the Kitty graphics protocol to display video and artwork directly in the terminal.

## Building and running

Building Lazyfin requires GHC 9.10, Cabal, a C compiler, `pkg-config` and the development files for the following libraries:

- FFmpeg (`libavcodec`, `libavfilter`, `libavformat`, `libavutil`, `libswresample`, `libswscale`)
- libass
- libpipewire
- SDL3 (3.3 or later)

On Arch Linux and Artix, the corresponding packages are `ghc`, `cabal-install`, `pkgconf`, `ffmpeg`, `libass`, `libpipewire` and `sdl3`.

The versions used for development are FFmpeg 9.1, libass 0.17.5 and SDL 3.4.20. Older versions have not been tested. The Haskell SDL3 binding is vendored with a few [local patches](vendor/sdl3-hs/PATCHES.md).

The runtime requires the shared libraries above and a working PipeWire, PulseAudio or ALSA setup. Use Ghostty or kitty for video playback within the terminal; other terminals require mpv and a graphical desktop session for video.

From the project directory:

```sh
cabal run lazyfin
```

To keep Cabal's package index and store within the project, set `CABAL_DIR` before running Cabal:

```sh
export CABAL_DIR="$PWD/.cabal-home"
```

Enter your Jellyfin server address and credentials when prompted. Addresses without a URL scheme default to HTTPS, except local addresses on port 8096, which default to HTTP. The access token is stored in the XDG configuration directory with file permissions of `0600`. The password is not stored.

## Navigation and playback

`Tab` moves between the sidebar, content and detail panes, `Enter` activates the selected item, and `Esc` goes back. Press `?` for the full list of key bindings.

During video playback in the terminal:

| Key | Action |
|---|---|
| `Space` | Pause or resume |
| `←` / `→` | Seek |
| `↑` / `↓` | Adjust volume |
| `a` | Select an audio track |
| `c` / `C` | Toggle subtitles / select a subtitle track |
| `n` / `p` | Next / previous item |
| `b` | Open chapter list |
| `z` | Change playback speed |
| `s` | Stop playback |
| `f` | Toggle controls |
| `Esc` | Return to the library without stopping playback |

Press `v` on the Now Playing page to return to the video.

In terminals without Kitty graphics support, video opens in a separate mpv window and uses mpv's playback controls. Without a graphical desktop session or terminal graphics support, only audio playback is available.

Artwork is rendered graphically in Ghostty and kitty, and approximated with block characters in other terminals supporting 256 colours or true colour. Artwork is omitted in the Mono theme, ASCII-only mode and when `NO_COLOR` is set.

### Playback engine

Lazyfin uses its own player by default. Two environment variables allow you to change this behaviour:

| Variable | Effect |
|---|---|
| `LAZYFIN_ENGINE=mpv` | Use mpv instead of the native player, with Kitty graphics output where available |
| `LAZYFIN_HWDEC=no` | Disable hardware decoding in the native player |

### mpv configuration

When using mpv, Lazyfin disables the loading of mpv configuration files, scripts (including system-wide scripts such as `mpv-mpris`) and custom key bindings. This is intentional: a script, IPC socket or log file configured outside Lazyfin could expose the Jellyfin access token.

Individual mpv options can be supplied through `LAZYFIN_MPV_ARGS`, which is split on whitespace. For example:

```sh
LAZYFIN_MPV_ARGS="--hwdec=auto-safe --audio-device=..." cabal run lazyfin
```

Avoid using `--include` to load your usual `mpv.conf`, as this defeats the isolation described above.

## Plugins

Lazyfin has an experimental Lua plugin API for playback events and commands, custom themes and lists, overlays on library pages and video, additional entries on item pages, HTTP requests and local sockets. Plugins can also modify text subtitles during playback in the native player. Overlays are not rendered in mpv's separate window.

To select text in a plugin overlay, press `O`. Use `Tab` to move between words, `v` to begin a range selection and `Enter` to pass the selection to the plugin. `Esc` leaves selection mode.

See the [plugin API documentation](docs/PLUGINS.md) and [example plugins](examples/plugins/), including a Discord Rich Presence integration. The API is experimental and may change.

## Limitations and testing

### Jellyfin and the interface

- Lazyfin has been used with one real Jellyfin server. Transcoding has not yet been tested against a real server.
- Only locally hosted trailers are supported; YouTube trailers are not.
- The lists on Home, search results, History, playlists and Live TV cannot be sorted or filtered.
- Changing audio or subtitle tracks during transcoding restarts playback at the current position.
- External subtitle files that fail to load remain listed but display nothing. With mpv, a failed load also shifts the numbering of subsequent tracks.
- The chapter list contains only chapters reported by Jellyfin, although the chapter navigation keys can also follow chapters embedded in the file.
- A crash or termination with `SIGKILL` prevents the final playback-stopped report from reaching Jellyfin.

### Video and audio

- Automated video tests run in Ghostty 1.4 on a virtual X display. Playback in kitty and over SSH has not been tested. tmux is unsupported.
- Terminal video frames are limited to 1280 pixels in width, or 480 pixels when shared memory is unavailable (for example, over SSH). Larger display areas upscale the resulting frames.
- The native player performs scaling and tone mapping on the GPU when available, falling back to the CPU otherwise. GPU initialisation can take place while the menus are open; compiled shaders are cached in `~/.cache/lazyfin/shaders`.
- HDR10 and Dolby Vision (profiles 5 and 8.1) have been tested with sample clips, but not on an HDR display. HLG is untested. HDR playback drops frames without a working GPU.
- Hardware decoding has only been tested on NVIDIA hardware.
- In the most recent audio synchronisation tests, the measured audio/video offset was 0–7 ms at normal speed, approximately 21 ms at 1.5× and 109 ms at 2× on a loaded machine. These measurements were taken using a test sound server. Bluetooth audio has not been tested. An audio delay adjustment is available in Settings.

## Source layout

| Path | Contents |
|---|---|
| `src/Core/` | Shared backend and player interfaces, playback queue and session reporting |
| `src/Jellyfin/` | Jellyfin HTTP client and configuration |
| `src/Playback/` | Native player bindings, audio output and mpv JSON IPC |
| `cbits/` | Native playback engine, written in C |
| `vendor/sdl3-hs/` | Patched Haskell SDL3 binding |
| `src/Terminal/` | Kitty graphics detection and rendering, including coordination with Vty |
| `src/UI/` | Brick interface |
| `src/Plugin.hs`, `src/Plugin/` | Lua plugin host and networking |
| `examples/plugins/` | Example Lua plugins |

The playback layer is independent of Jellyfin. `Core.Types` defines the backend and player interfaces as records and functions, `Core.Queue` manages the playback queue, and `Core.Session` handles session reporting. Blocking operations run outside the UI thread.

## Licence

Lazyfin is licensed under the GPL-3.0-or-later ([LICENSE](LICENSE)). Its dynamically linked dependencies have their own licence terms, which must also be observed when distributing binaries.

| Dependency | Licence |
|---|---|
| FFmpeg | LGPL or GPL, depending on build configuration |
| libass | ISC |
| libpipewire | MIT |
| SDL3 | zlib |
| [Haskell SDL3 binding](vendor/sdl3-hs/LICENSE) | BSD-3-Clause |
| Lua and hslua | MIT |

The FFmpeg packages used on Arch and Artix are GPL-3.0 builds; binaries linked against them must comply with the applicable GPL terms.
