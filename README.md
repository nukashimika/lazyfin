# Lazyfin

Keyboard-first Jellyfin client for the terminal. Haskell, Brick, mpv.

## Run

Needs GHC 9.10, Cabal, mpv built with the `kitty` video output, and Ghostty or kitty.

    cabal run lazyfin               # your server
    cabal run lazyfin -- --demo     # no server; test clips go in ~/.cache/lazyfin (9 MB)
    cabal run lazyfin -- --window   # play in mpv's own window instead

To keep Cabal's store and index inside the project, export `CABAL_DIR="$PWD/.cabal-home"` first.

`Tab` moves between sidebar, content and detail, `Enter` acts, `Esc` goes back, `?` lists all keys.
## Watching

Video plays inside the terminal. `Space` pauses, `←` `→` seek, `↑` `↓` set volume, `a` audio, `c` subtitles,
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

    scripts/ci.sh              # build with warnings as errors, then tests
    test/e2e/e2e.sh check      # play in Ghostty on a virtual display against a fake server

## Layout

| Path | Contents |
|---|---|
| `src/Core/` | Shared types (`Backend`, `Player`) and report glue (`Session`) |
| `src/Jellyfin/` | HTTP client, config, mock |
| `src/Playback/` | mpv over JSON IPC, mock |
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
- Frames are at most 1280 pixels wide (480 over SSH), sized when playback starts; enlarging the window
  scales them up.
- `kill -9` or a crash sends Jellyfin no final "stopped" report.
- The chapter list shows only chapters the server reports; the chapter keys also follow the file's own.
