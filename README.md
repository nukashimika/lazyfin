# Lazyfin

### WARNING ! 
Vibecoded slop :) bugs beware ! 

Lazyfin is a keyboard-driven Jellyfin client for the terminal, written in Haskell with Brick. It features an integrated FFmpeg-based media player and renders video and artwork using the Kitty graphics protocol.


## Features

- Browse and search your Jellyfin library, including music, playlists and Live TV.
- Play video directly in the terminal, with hardware decoding, HDR tone mapping and subtitle support.
- Browse the library without interrupting playback.
- Manage the playback queue, select audio and subtitle tracks, navigate chapters and adjust playback speed.
- Extend the interface and playback functionality through Lua plugins.
- Use mpv as an alternative playback engine.

## Installation

### Dependencies

- GHC 9.10 and Cabal
- A C compiler and `pkg-config`
- FFmpeg, libass, libpipewire and SDL3 (3.3 or later), including development headers
- PipeWire, PulseAudio or ALSA for audio output

On Arch Linux and Artix:

```sh
sudo pacman -S ghc cabal-install pkgconf ffmpeg libass libpipewire sdl3
```

Ghostty or kitty is recommended for in-terminal video playback. Other terminals require mpv and a graphical desktop session for video.

### Running

From the project directory:

```sh
cabal run lazyfin
```

Enter your Jellyfin server address and credentials when prompted. Server addresses without a URL scheme default to HTTPS, except local addresses on port 8096, which default to HTTP.

Lazyfin stores the access token in the XDG configuration directory with restricted file permissions. Passwords are not stored.

## Usage

Use `Tab` to move between panes, `Enter` to activate the selected item and `Esc` to go back. Press `?` to view all key bindings.

### Playback controls

| Key | Action |
|---|---|
| `Space` | Pause or resume |
| `←` / `→` | Seek |
| `↑` / `↓` | Adjust volume |
| `a` | Select audio track |
| `c` / `C` | Toggle subtitles / select subtitle track |
| `n` / `p` | Next / previous item |
| `b` | Chapters |
| `z` | Playback speed |
| `s` | Stop playback |
| `f` | Toggle controls |
| `Esc` | Return to the library |

Playback continues while browsing the library. Press `v` on the Now Playing page to return to the video.

### Terminal support

Video and artwork are rendered directly in terminals supporting the Kitty graphics protocol. In other terminals, video opens in a separate mpv window and artwork is rendered using block characters where colour support permits.

Artwork is disabled in the Mono theme, ASCII-only mode and when `NO_COLOR` is set. Audio playback does not require a graphical session.

## Configuration

Lazyfin uses its integrated player by default. Playback behaviour can be configured through the following environment variables:

| Variable | Description |
|---|---|
| `LAZYFIN_ENGINE=mpv` | Use mpv instead of the integrated player |
| `LAZYFIN_HWDEC=no` | Disable hardware decoding in the integrated player |
| `LAZYFIN_MPV_ARGS` | Additional space-separated mpv options |

### mpv

Lazyfin runs mpv without loading its configuration files, scripts or custom key bindings to prevent unintended exposure of Jellyfin access tokens.

Additional options can be supplied explicitly:

```sh
LAZYFIN_MPV_ARGS="--hwdec=auto-safe" cabal run lazyfin
```

Loading an existing `mpv.conf` through `--include` bypasses this protection.

## Plugins

The experimental Lua plugin API supports custom commands, themes, lists, overlays, item-page entries, HTTP requests and local sockets. Plugins can also modify text subtitles in the integrated player.

Press `O` to select text in a plugin overlay. Use `Tab` to move between words, `v` to begin a range selection, `Enter` to submit the selection and `Esc` to exit selection mode.

See the [plugin documentation](docs/PLUGINS.md) and [example plugins](examples/plugins/), including Discord Rich Presence integration.

## Known limitations

- Transcoding support is experimental. Changing audio or subtitle tracks during transcoding restarts playback at the current position.
- External trailers, including YouTube trailers, are not supported.
- Home, search results, History, playlists and Live TV lists do not support sorting or filtering.
- Terminal video is limited to 1280 pixels in width, or 480 pixels without shared memory.
- HDR playback may drop frames without GPU acceleration.
- Hardware decoding support beyond NVIDIA is unverified.
- tmux is not supported.
- Plugin overlays are unavailable in mpv's separate window.

## Licence

Lazyfin is licensed under the [GNU General Public License v3.0 or later](LICENSE).

Its dynamically linked dependencies are subject to their respective licences. FFmpeg is licensed under the LGPL or GPL depending on its build configuration; distributions using GPL-enabled builds must comply with the applicable GPL terms. The vendored [SDL3 Haskell binding](vendor/sdl3-hs/) is BSD-3-Clause licensed and includes [local patches](vendor/sdl3-hs/PATCHES.md).
