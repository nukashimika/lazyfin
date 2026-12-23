# Required feature matrix (from the project owner: all of it)

Status: todo / doing / mock-tested / server-tested. A row is mock-tested only when it is reachable from the UI and covered by a test or a tmux run.

| # | Feature | Acceptance | Jellyfin (sputnik) | Playback (kino) | UI (canvas) |
|---|---|---|---|---|---|
| 1 | Server discovery, login, Quick Connect, logout | discovered servers pickable; code shown and login completes; logout revokes the token | mock-tested | — | mock-tested |
| 2 | Browse, sort, filter, search | every `SortBy`, `ItemFilter` and genre reachable | mock-tested | — | mock-tested |
| 3 | Movies, collections, trailers, extras | box sets browsable; trailers and extras playable | mock-tested | mock-tested | mock-tested |
| 4 | Seasons, episodes, next up | next episode follows automatically when enabled | mock-tested | — | mock-tested |
| 5 | Music: artists, albums, songs, playlists, queue | queue view, next/previous, repeat, shuffle, add to playlist; audio has no video window | mock-tested | mock-tested | mock-tested |
| 6 | Direct Play, Direct Stream, transcoding | chosen from server PlaybackInfo and our device profile; bitrate cap; method not shown | mock-tested | mock-tested | mock-tested |
| 7 | Seek, resume, chapters, speed | keys for each | — | mock-tested | mock-tested |
| 8 | Audio track selection, language preference | picker; preference applied on start; reported to server | mock-tested | mock-tested | mock-tested |
| 9 | Subtitles internal and external | picker incl. off; preference applied | mock-tested | mock-tested | mock-tested |
| 10 | Favorites, watched, progress | toggle from any list; history view | mock-tested | — | mock-tested |
| 11 | Live TV: channels, guide, recordings | watch a channel; schedule and cancel; play recordings | mock-tested | mock-tested | mock-tested |
| 12 | Remote control | list sessions and command them; be controllable ourselves | mock-tested | mock-tested | mock-tested |
| 13 | Accessible navigation and playback | keyboard only; NO_COLOR and high contrast; ASCII mode; cursor follows selection; no colour-only state | — | — | mock-tested |
| 14 | Permissions and server capabilities | hidden or explained when not allowed; unsupported server version reported | mock-tested | — | mock-tested |

Core (lambda): contract, queue, report glue, wiring.

"Mock-tested" covers fixtures, stubs, the mock backend, fake servers, and both players on local media with silent output.
No row is server-tested in full. The project owner has played a film from their server on the native engine, with resume and seeking working.
