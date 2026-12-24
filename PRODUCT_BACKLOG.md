# Product backlog: Operation We Have MPV at Home

Goal and team: `PROJECT_CHARTER.md`. Every story also meets `DEFINITION_OF_DONE.md`. Parity means what Lazyfin
does through mpv today (`src/Playback/`, `src/Jellyfin/Negotiate.hs`).

Points are **proposed** (by `owner`) until the story's owner has estimated; they are marked "proposed".
Ticked means Done (accepted by `main`); an open box is Todo, Doing or Review (code exists, not accepted). Evidence is stated as compiles /
mocks / real server.

Each Todo also says how sure we are: **Know how** (clear and small), **Takes time** (clear but large), **No clear idea yet** (an open question).

Until N50, the native engine is chosen by a development switch and mpv stays the default, so `main` keeps working.

## Sprint 0: plan

- [x] **N00** Backlog and integration audit · owner · 2 pts, proposed
  - Every charter "must not regress" item maps to a story; mpv-specific code listed with `file:line`
  - Checked 2026-12-23: the audit below lists mpv-tied code with `file:line`; each charter item has a story
- [x] **N01** Engine architecture · architect · 3 pts
  - `ARCHITECTURE.md` fixes the player boundary, threads, ownership of every FFmpeg object, shutdown order and libraries linked
- [x] **N02** Audio and clock design · audio · 2 pts
  - Output library, master clock, behaviour with no audio stream and with a stalled device are written down
  - Checked 2026-12-23: `ARCHITECTURE.md` covers output, master clock, no audio stream and stalled device

## Sprint 1: local video

- [x] **N10** As a developer, I want the FFmpeg libraries built into the project, so that the engine can be worked on · devops · 3 pts, proposed
  - `scripts/ci.sh` builds C with `-Wall -Wextra -Werror` and Haskell with `-Werror`; a missing library fails at configure with its name. Shown: `ci.sh` passes; a missing library stops dependency resolution naming the pkg-config package
- [x] **N11** As a user, I want a local file's picture in the terminal · graphics · 8 pts
  - H.264 MKV and MP4 and the demo clips play in Ghostty through the existing Kitty path at source rate (30 fps fixture, at least 25 shown, no blank samples); aspect ratio includes sample aspect and rotation; attached cover art is not treated as video
  - Checked 2026-12-23: demo clips play on the native engine in Ghostty on a virtual display, moving, no blank shot
- [x] **N12** As a user, I want playback to start, end and fail cleanly · graphics · 8 pts
  - `StartPlayer` contract holds: returns promptly, exactly one `Ended`, last; end of file is `Finished`, quit is `Stopped`, unreadable or corrupt input is `Failed`; quit returns within 2 s even while blocked on input; 100 start/stop cycles leak no memory, threads, descriptors or `/dev/shm` objects
  - Checked 2026-12-23: 12 play/stop cycles in the app: 0 `/dev/shm` objects after each stop and after quit; threads and descriptors flat from cycle 3. Engine cycles are covered by the `cycles` case
- [x] **N13** As a user, I want the picture to follow the window size · graphics · 2 pts
  - After resize, frames are rendered at the new size under the current cap; position and pause unchanged; a slow terminal drops frames without slowing playback
  - Checked 2026-12-23: engine `paused` case (resize keeps position and pause); `GraphicsSpec` slow terminal
- [x] **N14** As a user, I want other programs unable to make the engine print over my screen or see my files · graphics · 1 pts
  - Library logging never reaches stdout or stderr; the engine reads no user configuration file, except the font configuration libass reaches through fontconfig
  - Checked 2026-12-23: no file or environment reads in `cbits/`; `run.py` fails on any engine output

## Sprint 2: audio and A/V sync

- [x] **N20** As a user, I want to hear the file · audio · 5 pts
  - AAC, AC-3, E-AC-3, DTS, TrueHD, FLAC, MP3, Opus and Vorbis fixtures (those the CLI can generate) are audible on a capture sink; a sink with fewer speakers gets a downmix (N24); output goes to the system default device only (stakeholder decision; choosing a device is not required).
  - Checked 2026-12-23: all nine formats decode to audible 440 Hz (`audio_test.c` `codecs`). Checked on decoded samples, not by capture on a sink; the path after decoding is the same for every format
- [x] **N21** As a user, I want sound and picture in step · audio · 8 pts
  - `test/e2e/av.py` median offset under 80 ms at start; same check fails with a deliberate 300 ms delay; drift after 20 minutes still under 80 ms
- [x] **N22** As a user, I want music without a video surface · audio · 1 pts
  - `playAudioOnly` draws nothing, including embedded cover art; song duration and end are reported; queue advances
  - Checked 2026-12-23: `--demo` song on a virtual display: no video surface, the next song starts by itself (sound not checked there)
- [x] **N23** As a user, I want playback to survive the sound device · audio · 3 pts
  - No device or a removed device ends in `Failed` or continued playback, never a hang; a video without audio plays. Accepted on N27's evidence (qa, private null sinks) and the engine cases without audio
- [x] **N24** As a user with surround speakers, I want every channel on its own speaker · audio · 3 pts, proposed
  - A 5.1 file on a 5.1 sink puts each channel on its speaker; stereo and AUX sinks get a downmix (`test/engine/multichannel.py`); required before N50. qa reviewed (MSG-0041); `multichannel.py` 4/4; no real speakers
- [x] **N25** As a user whose sound arrives late, I want to set an audio delay · tui, audio · 2 pts, proposed
  - Settings > Playback > Audio delay, positive delays the sound (as in mpv and VLC), -500 to 200 ms in 50 ms steps, saved, applies from the next playback, honoured by both engines with the same sign. Not seen on screen, not heard on a device. qa reviewed (MSG-0075, MSG-0085); row seen on screen. Server delay is now automatic (N66), so this is for what the server does not know
- [x] **N26** As a user with no audio device, I want to be told · tui, audio · 3 pts, proposed
  - Banner shown from the engine reporting no sound until it clears or playback ends. Known limits: mpv does not reopen a device; on the native engine N27 retries and detects a lost device (dummy-only server unit-tested only); nothing checked while idle; not shown in the `--window` window. Not seen on screen, not tried with a real missing device. qa reviewed (MSG-0075, MSG-0085); banner seen on screen; no real missing device
- [x] **N27** As a user whose sound device goes away, I want sound to come back without restarting playback · audio · 5 pts, proposed
  - Both a device lost mid-playback and none at start are detected (N26 banner shown); when a default device is available again, sound resumes in the current playback, in sync, and the banner clears; playback never hangs meanwhile. Tested on private null sinks, never the real sound card. Limits: native engine only; private null sinks, no real hardware, plain PulseAudio or ALSA; about 0.2 s of sound lost per hotplug
- [ ] **N28** As a user, I want the native sync offset to be right: native reads a steady ~40 ms earlier than mpv (suspect: `latencyOf` in `Playback.Audio` counts the device buffer; unproven, R16) · **Doing** · audio · 2 pts, proposed
  - Cause shown by measurement; native and mpv median offsets on the same rig and run agree within 20 ms, or the difference is explained and recorded; N21 limits still met. Re-measure first: N66 changed what the native clock counts
  - 2026-12-23: the device buffer was counted on top of the server's delay; fixed. Before / after at start: 4096 frames -188 / -12 ms, 1024 frames -72 / -49 ms; mpv -1 ms. Loaded machine (5-17)
  - Left: 1024 frames is still ~45 ms from mpv, and 1.5x is over the 80 ms limit (-107 ms); measure on a quiet machine
  - 2026-12-23: stakeholder cannot tell at normal speed; still to be fixed for accuracy
  - 2026-12-23: video now opens the sound device with 4096 frames: 0 to 7 ms at normal speed and about 21 ms late at 1.5x, two runs on a private sound server. Why small buffers were 39 ms off is not known. Left: confirm on a real sound server
  - 2026-12-23: at 2x the picture runs about 109 ms late (11 of 16 pairs over 80 ms; load 10.5). Still to fix
  - 2026-12-23: on the stakeholder's own GPU (Ghostty, Hyprland) no frames queue or drop at 2x, 48 frames a second, full screen. The frame-backlog theory is out there; the 109 ms reading came from software rendering. Sync itself not re-measured on real hardware. Same day, four real videos with sound (VP9, 1080p24 to 4K30): every frame sent at 1x and 2x, none waiting or dropped, 1300x900 window. Stakeholder watching: something is off at the higher speeds when paying full attention; unsure it would show while watching a film. Stays open
- [x] **N29** Defect (N27): as a user who replugs my sound device quickly, I want the picture to keep moving · audio · 3 pts, proposed
  - qa, MSG-0092: sink removed and re-added 0.3 s later leaves no output stream; the banner clears, picture and position freeze about 5.7 s until the 5 s stall detection reopens (6 of 6; 3 of 6 with a 3 s gap; recovers each time). Cause per `audio` (MSG-0097): SDL 3.4.20 on PipeWire; fixed, `qa` passed. Done when replug at 0.3 s and 3 s gaps never freezes the picture for more than 1 s, on private null sinks. Limits: native engine only; private null sinks, no real hardware, plain PulseAudio or ALSA; about 0.2 s of sound lost per hotplug
- [x] **N66** As a user whose sound arrives late, I want the player to allow for it by itself · audio · 5 pts, proposed
  - PipeWire's delay for our stream drives the native clock; no answer keeps the old estimate. qa: private server only (9a87879, b21d37c). Not tried: Bluetooth, real hardware beyond the stakeholder's wired run

## Sprint 3: controls, state and TUI

- [x] **N30** As a user, I want to pause and seek · audio, graphics · 8 pts
  - `TogglePause`, `SetPaused`, `SeekBy`, `SeekTo` work, also while paused (new picture shown); absolute seek and resume start land within 1 s on a long-GOP file; repeated key presses stay responsive; seeking past the end is `Finished`; sync holds after seek and pause
  - Checked 2026-12-23: engine `seek` and `wake` cases, `NativeSpec`; sync after pause and seek in `av.py` (N21)
- [x] **N31** As a user, I want volume, mute and speed · audio · 5 pts
  - Volume 0-100 with mpv's cubic loudness curve; muted reports 0; `SetVolume` unmutes; speed 0.25-4 keeps pitch and sync under 80 ms at 1.5x
  - Checked 2026-12-23: pitch stays at 440 Hz at 0.25, 1.5 and 4 times speed (`audio_test.c` `speed`)
- [x] **N32** As a user, I want the controls to show what is really happening · tui · 5 pts, proposed
  - Status carries position, duration (none for live), pause, speed, volume, tracks, chapter; position never reports 0 before a resume point loads or after a failed load; updates on change and about once a second
  - Checked 2026-12-23: `NativeSpec` status cases, engine `seek` case; unknown duration reads as none
- [x] **N33** As a user, I want chapters · tui · 2 pts, proposed
  - Keys and list work with server chapters; without them the keys step through the file's own; stepping back more than 3 s into a chapter returns to its start
  - Checked 2026-12-23: `NativeSpec` steps through a file's own chapters; server chapters and `b` pass `chapters.py`
- [x] **N34** As a user, I want the native player behind every existing control · **Done** · tui · 5 pts, proposed
  - Cinema view, Now Playing, queue next/previous, autoplay, remote commands, SIGTERM/SIGHUP stopped report and return-after-failure behave as with mpv; `test/e2e/e2e.sh check` passes on the native engine, with a test-only replacement for `--loop-file=inf`
  - Checked 2026-12-23 in the app on a virtual display, fake server, no sound output: every listed behaviour passed; remote Play was broken (nothing played, start position ignored), fixed and rechecked
- [x] **N35** As a user, I want `--demo` to resume and seek · jellyfin, graphics · 3 pts
  - Demo film has a 30-minute timeline without mpv's `edl://`; resume picture within 2 s
  - Checked 2026-12-23: FFmpeg concat list; `NativeSpec` resumes and seeks the demo film within 2 s; mpv's demo tests pass (554ac32); not watched on screen
- [x] **N36** As a user of a terminal without Kitty graphics, I want `--window` to keep showing video · graphics · 8 pts
  - Our own window (no external player) with picture, subtitles and aspect handled as in the terminal; all TUI controls work; in the window space pauses, left/right seek and up/down set volume, with the same steps as the terminal video view (keys match the terminal, not mpv's window), `f` toggles fullscreen, `q` or closing it stops with a final report; music opens no window; without the flag no window ever opens. A window under 2 px must not freeze the video (fixed, MSG-0072). Limits: virtual display only; maximize emulated; no ASS/PGS in the window, Wayland, HiDPI or real desktop; tiny-window fix and no-window-without-flag checked by reading, not run
- [x] **N67** As a user, I want the partly watched mark to say how far I got · tui · 1 pts, proposed
  - ◔ ◑ ◕ by thirds; ASCII `~` (b8483ea, qa); font falls back for the glyphs
- [x] **N68** As a user, I want one key to switch subtitles on, and another to choose · main · 2 pts, proposed
  - `c` on/off (last used, else preferred language, else first), `C` list, chapter list moves to `b`. 161/0, `ci.sh` 32/32 (9df1933); not seen on screen, no second reviewer
  - Checked 2026-12-23: stakeholder confirms `c` works; `b` passes `chapters.py`. No on/off message, at their request

## Sprint 4: Jellyfin streaming

**Token protection (N41) is Done** on fake servers only; no real Jellyfin server has been used.

- [x] **N41** As a user, I want my token to stay between me and my server · jellyfin · 5 pts
  - Certificate and host name verified on **every** request including HLS playlists, segments and keys (self-signed fixture fails as `TlsFailure`-like message); network input cannot open `file:` or other local protocols; the header is never sent to another origin by redirect or playlist entry; `test/engine/leaks.py` passes with the engine's command (then added to `scripts/ci.sh`)
- [x] **N40** As a user, I want to direct play from my server · jellyfin · 3 pts
  - Static stream plays over HTTP and HTTPS with the `Authorization` header; resume and seek use range requests; no token in URL, argv, logs or errors (`api_key` stripped)
  - 2026-12-23: stakeholder played *The Room* from their server it resumes and seeking works; their server is reachable only on their own network. HTTPS and the token checks are covered on fake servers. Played on the native engine (stakeholder)
- [x] **N42** As a user, I want direct stream and transcoding · **Done** · jellyfin · 5 pts
  - HLS `ts` transcode and remux play, resume and seek; live HLS plays and follows the playlist; the play method is not shown (stakeholder, 2026-12-23); changing audio or subtitle restarts at the same position
  - Checked 2026-12-23 against fake servers: HLS transcode resumes and seeks, live HLS follows its playlist, remux and channel track changes fixed. Not tried: a real server transcoding
- [x] **N43** As a user, I want the server told what this player can really do · **Done** · jellyfin · 3 pts
  - `DeviceProfile` matches the linked build and current abilities (see audit); fixtures show transcode requested for what is not supported; nothing advertised that fails to play or render
  - Checked 2026-12-23: Jellyfin's published profile 5 clip renders like its 8.1 version (mean difference 1 of 255), GPU and CPU decoding
  - Checked 2026-12-23: a test holds the claimed subtitle formats, so the server converts the rest; video and audio are claimed whole, FFmpeg decodes them
- [x] **N44** As a user, I want reporting and resume to stay right · jellyfin · 2 pts
  - Start, progress, stop and failed reports as today, including the 10 s heartbeat of progress and flush before `Ended`; a failure never moves the resume point
- [x] **N45** As a user, I want a dropped network not to lose my place · **Done** · jellyfin · 5 pts
  - Short outage is bridged by reconnect; a stall ends in `Failed` within 60 s; a truncated stream is `Failed`, never `Finished` (no false watched mark or autoplay); the same for a missing HLS segment, which FFmpeg skips and then ends normally; quit stays under 2 s meanwhile
  - 2026-12-23: short drops reconnect and a lost HLS piece is fetched again, then `Failed` with the place kept. A live stream cannot go back, so it only ends `Failed`
  - 2026-12-23: a stalled or lost stream ends Failed in 30-51 s with the last played position kept; quit 0.2-0.75 s (test/e2e/net.py, fake server)
- [x] **N46** As a user with an expired session, I want to be asked to sign in · jellyfin · 2 pts
  - 401 on PlaybackInfo shows sign-in with "Session expired"; 401 on the media stream fails playback and the following reload reaches the same screen; no retry loop
  - Checked 2026-12-23: fake server with `E2E_EXPIRE=info` and `=stream`, native engine: both reach "Session expired", no retry loop
- [x] **N47** As a user, I want starting and seeking over the network to be quick and smooth · **Done** · graphics · 5 pts
  - Read-ahead is bounded in memory; on a local stub, picture within 3 s of play and of a seek; a link slower than the bitrate pauses and recovers in sync
  - 2026-12-23: a link slower than the video now pauses, refills and resumes in sync (engine case `slow`); start about 0.1 s on a local fake server

## Sprint 5: subtitles, tracks, hardware, performance

- [x] **N56** As a user, I want text subtitles · graphics · 8 pts
  - SRT, VTT, mov_text and ASS/SSA (styles and embedded fonts) show at the right time, also after seek and while paused
  - Checked 2026-12-23: `subs_check.c` shows VTT, mov_text and a font carried by the file; SRT and ASS as before
- [x] **N51** As a user, I want picture subtitles · graphics · 5 pts
  - PGS, DVD and DVB subtitles show, scaled with the picture
  - Checked 2026-12-23: `bitmap` case: PGS, DVD, DVB and external PGS
- [x] **N52** As a user, I want external subtitles from the server · jellyfin · 2 pts
  - Listed after embedded ones in order with title and language, fetched with the header and N41's rules; one that fails to load leaves the others' numbering intact
  - Checked 2026-12-23: `subs` and `subs-http` cases: order, titles, a missing file, the header
- [x] **N53** As a user, I want to choose audio and subtitle tracks while playing · **Done** · audio, graphics · 3 pts
  - Audio switch is audible without restarting playback; subtitle switch including off; initial choice and preferences applied; selection reported with Jellyfin indexes (`test/e2e/tracks.py`). Left: `tracks.py` on the native engine; keys change with N68
  - Checked 2026-12-23 in the app on a private null sink: audio and subtitle switching, preferences and reported indexes. Done by hand; `tracks.py` itself only redirects mpv and was not run
- [x] **N54** As a user, I want hardware decoding where it works · **Done** · graphics · 5 pts
  - Used when available, software otherwise or on mid-stream error, without the user choosing; no worse sync or leak
  - Closed 2026-12-23: falls back to software, no leak on the GPU path, sync no worse than on the CPU. Not tried: VA-API. Under load both missed the 80 ms sync limit
- [x] **N69** As a user, I want the video work done on my GPU · **Done** · graphics · 8 pts, proposed
  - Decoding, scaling and HDR tone mapping run on the GPU where there is one, with today's CPU path as the fallback; CPU use measured before and after. Frames still reach the terminal through the CPU
  - Measured 2026-12-23 (generated HEVC/H.264 clips, 1280x720 output): GPU decoding is used on the RTX 2070 (NVIDIA path; VA-API does not start). Cores without/with GPU: 1080p SDR 0.2/0.1, 1080p HDR 3.4/3.2, 4K SDR 0.8/0.2, 4K HDR 4.9/5.8. Tone mapping on the CPU is the cost; decoding is not
  - 2026-12-23: built with FFmpeg's `libplacebo` filter. 1080p HDR 3.2 -> 0.4 cores, 4K HDR 5.8 -> 0.5 (standalone probe, 24 fps held). `ci.sh` 33/33, 167/0
  - Closed 2026-12-23 by the stakeholder without the on-screen HDR check (no HDR monitor). Revisit if Lazyfin is distributed
- [ ] **N55** As a user, I want heavy files to play · **Doing** · graphics · 8 pts
  - 1080p H.264 and HEVC at source rate in software on this machine; 4K and 10-bit/HDR measured and recorded, HDR tone-mapped to SDR; frames dropped before audio suffers; CPU and memory compared with mpv
  - 2026-12-23, stakeholder: 1080p is the target (their server and monitor do not do 4K); generated files are enough
  - 2026-12-23: HDR10 tone-mapped by FFmpeg `zscale`/`tonemap`; 4K 24 fps HEVC test clip played at 23 fps, 0/17 blank, lazyfin 830 MB flat, about 4.5 cores (virtual display, silent output)
  - Left: a real film, sync under load, 1080p figures, frame dropping before audio suffers

## Sprint 6: regression and removal

- [x] **N60** Full parity regression · **Done** · qa · 8 pts, proposed
  - All e2e checks and tests pass on the native engine; each charter item has recorded evidence
  - Closed 2026-12-23 with limits: behaviour matches mpv or is better (exact final position; a truncated file fails rather than finishes). Not run on the native engine: tracks.py (mpv only), the separate window. About 5 KB per 6 minutes leaks inside NVIDIA's decoder library. Server failures tried on a fake server only
- [x] **N61** Leaks and resources · **Done** · qa · 5 pts, proposed
  - 20-minute soak and repeated seek, resize, track switch and next/previous: growth under 50 MB over the last 10 minutes; sanitizer run of the C code clean
  - Checked 2026-12-23: 20-minute soak flat over the last 10 minutes with `malloc_trim` in `lf_close` (measured in a probe with the same call); engine cases clean under ASan, LSan and UBSan. About 5 KB per 6 minutes leaks inside NVIDIA's decoder library
- [x] **N62** Network failure suite · **Done** · qa · 3 pts, proposed
  - Server gone at start, mid-play, during seek and during report: clear outcome, no hang, resume point kept
  - 2026-12-23: test/e2e/net.py fails the server at each stage; the defects it found are fixed. Fake server only. A server gone mid-play ends on "Server unreachable"
- [ ] **N63** Packaging and docs · **Doing** · devops · 1 pts, proposed
  - README lists build and run dependencies and drops mpv settings; limitations updated; FFmpeg and libass licence obligations noted
  - Left: drop the mpv settings and dependency, after N50. Dependencies, limitations and licences are in the README
- [ ] **N50** As a user, I no longer need mpv installed · **Todo** · devops · 3 pts, proposed
  - `Playback.Mpv`, `Playback.Protocol`, `LAZYFIN_MPV_ARGS` and mpv-based tests removed; no playback process is spawned; clean build and demo on a PATH without mpv
  - **Know how**: delete the mpv code and its tests, once the items above are done
  - 2026-12-23: stakeholder: keep mpv as a fallback for now; remove it when Lazyfin ships

## SDL migration (stakeholder directives)

N64 (SDL2 binding, plan `MIGRATION_PLAN.md`) is superseded by N65: window and sound go to `sdl3-hs`.

- [x] **N64** As a developer, I want `--window` written against the Haskell `sdl2` library instead of our C, so that the project has no SDL code of its own in C · graphics · 5 pts, proposed
  - Reviewer `qa`. `scripts/ci.sh` passes; on a virtual display: open, picture, resize, pause, seek, fullscreen and back, `q`, close button and SIGTERM work, with a stopped report sent; an unopenable display ends in `Failed`; no `SDL_` call, `SDL.h` or pkg-config `sdl2` remains in the repository's code
- [x] **N65** As a developer, I want window and sound output on `sdl3-hs` · graphics, audio, devops · 8 pts, proposed
  - Reviewer `qa`. Window and sound through `vendor/sdl3-hs`; `scripts/ci.sh` passes; N36 window list rerun; sync check (N21) passes on SDL3, then `libpulse` leaves the build; no test can reach the real sound card. Not covered: ASS/PGS in the window, Wayland, HiDPI, a real desktop; maximize was emulated

**Evidence after the SDL3 move.** Committed in fb68edc; `qa` PASS with limits (MSG-0085): `ci.sh` 32/32 and 146/0,
audio tests on private null sinks, window on a virtual display. Sync (N21) on SDL3: one run passed, one failed under
load (MSG-0088), a quiet repeat (load 1.8) passed (R16); `qa`'s verdict is PASS (drift -42 to -46 ms over 20 minutes, the
delayed control fails; null sink and virtual display), so N21 is Done. `libpulse` is out of the build
and N27 is committed (0838f0b); `qa` passed the removal (`ci.sh` 32/32 and 155/0); N27 and its replug defect N29 are Done. `qa` then passed the
window list on SDL3 (8437f31, MSG-0094; maximize emulated; not ASS/PGS in the window, Wayland, HiDPI or a real desktop),
and `main` accepted N65. Nothing has been tried on real hardware or a real server.

## Scope rulings (Scrum Master)

- `--window` stays: it is the only video path without Kitty graphics (N36).
- `LAZYFIN_MPV_ARGS` goes with mpv. Output is the system default device only (stakeholder decision).

## Not losses

MPRIS and media keys: mpv runs with `--no-config --load-scripts=no`, so there is none today.

mpv's `--window` also has an on-screen controller for the mouse and many more key bindings than N36 lists;
those are not carried over.

## Audit: what is tied to mpv

### Jellyfin

| Where | Now | Change |
|---|---|---|
| `src/Jellyfin/Negotiate.hs:25-29` | Profile named "Lazyfin mpv", "plays anything, so only the bitrate cap forces a transcode" | Rename; state real abilities (N43) |
| `src/Jellyfin/Negotiate.hs:33` | `DirectPlayProfiles` match every container and codec | List what the linked FFmpeg decodes; add `CodecProfiles` limits (resolution, bit depth, HDR) only as N55 measurements require |
| `src/Jellyfin/Negotiate.hs:34-51` | `ts`/HLS h264 + aac,mp3,ac3; mp3 audio | Keep; verify on the engine |
| `src/Jellyfin/Negotiate.hs:52-55` | Claims embedded and external text and picture subtitles | Before N56/N51, advertise none of the unrendered formats so the server burns them in |
| `src/Jellyfin/Negotiate.hs:162-165, 188-209, 210-220` | Stream index to mpv track id (1-based per kind, container order, external subtitles appended; `Just 0` off) | Keep the numbering as the engine's contract; rename `mpvId` and comments. Engine must count tracks the same way, including unplayable ones |
| `src/Jellyfin/Client.hs` | Imported `stripApiKey` from the mpv protocol module | Done: moved to `Jellyfin.Http` (reported by `jellyfin`) |
| `src/Jellyfin/Http.hs:60-62` | Header shaped for mpv's comma-split list | Same value works; engine adds CRLF |
| `src/Jellyfin/Mock.hs:144-156` | Demo media is an `edl://` URL, which only mpv reads | N35 |

### Contract and UI

| Where | Change |
|---|---|
| `src/Core/Types.hs:106, 250-251` | Comments only: "mpv" track ids become engine track ids. No type change needed |
| `src/Core/Types.hs:244, 309` | Unchanged: `Secret` header and `StartPlayer` are engine-neutral |
| `src/UI/` | No mpv dependency. `UI/Menus.hs` transcode restart and `UI/Play.hs` `inTurn` stay |
| `app/Main.hs:16, 27-33` | `startMpvWith`, `LAZYFIN_MPV_ARGS`, `VideoOut` wiring: add the engine switch, later replace |
| `app/Main.hs:24-25, 46-51` | `--window`, its usage line and message stay; route them to the engine's window (N36) |

### Playback, rendering, tests

| Where | Change |
|---|---|
| `src/Playback/Mpv.hs` | Replaced by the engine; its behaviour list: resume not saved locally, TLS verify on, token not in argv, music has no video, frames drained so audio keeps time, kill if quit is ignored, resize |
| `src/Playback/Protocol.hs:43-61, 193-200` | `chapterAt`, `chapterTarget` are not mpv: keep elsewhere (`Playback/Mock.hs:8` imports the first two). The rest goes |
| `src/Terminal/Graphics.hs:235-260, 297-305` | `showFrame`/`endVideo` expect mpv's reused shared-memory object; `graphics` decides the frame hand-off |
| `src/Terminal/Graphics.hs:321-360` | `videoArgs` (mpv flags) and `parseFrames` (mpv's escape output) go; `renderSize` stays |
| `lazyfin.cabal` | Modules `Playback.Mpv`, `Playback.Protocol`; C sources and libraries to add |
| `test/PlaybackSpec.hs`, `test/JellyfinSpec.hs:31, 314-345` | Real-mpv tests become engine tests with the same assertions |
| `test/JellyfinSpec.hs:99-125` | Stays (numbering contract) |
| `test/GraphicsSpec.hs` | Frame cases follow the new hand-off |
| `test/e2e/e2e.sh:51`, `av.py:84-134`, `tracks.py:52`, `chapters.py:28` | `MPV_ARGS` (looping, silent or capture sink) needs a test-only equivalent |
| `README.md:3-11, 29-34, 47` | N63 |

- [ ] **N70** As a user, I can customise Lazyfin in a file I write myself · **Todo** · proposed
  - Customisation only, such as themes and translations; everyday choices stay on the Settings screen
  - Without the file, nothing changes

## Hardware checklist (stakeholder)

Real speakers, screen and Jellyfin server. In the project directory, run `LAZYFIN_ENGINE=native cabal run lazyfin`
in Ghostty or kitty and sign in (`--demo` does not play on the native engine yet). For each step note pass or fail;
for a failure, what you saw, and the file's codecs. No banner should appear while a device works.

**Stakeholder run, 2026-12-23:** played part of a film on the native engine, amp and wired headphones: no noticeable
delay. The other steps are not reported; Bluetooth is untested.

- [ ] **1.** Play a film (`p`)
  - Expect: Picture and sound within a few seconds; no stray text on screen
- [ ] **2.** `space`, `[`, `]`, `{`, `}`, `-`, `+`, `m`
  - Expect: Each acts at once; sound and position follow
- [ ] **3.** Watch someone talking: at the start, after a pause, after a seek, at 1.5x (`>`)
  - Expect: Lips and voice agree each time; if not, note whether sound is early or late
- [ ] **4.** As 3, after 20 minutes
  - Expect: Still agree
- [ ] **5.** Only if sound is late (Bluetooth, HDMI): the delay the server reports is allowed for by itself; if still late, `S` > Audio delay, negative value, play again
  - Expect: Sync improves; a positive value makes it worse
- [ ] **6.** Play music
  - Expect: Sound, no picture or window; next track follows
- [ ] **7.** Play a film with several audio and subtitle tracks: `a`, `C` to choose, `c` off and on (needs N68); try text, ASS or PGS, and external subtitles if available
  - Expect: The choice takes effect at the same position; subtitles appear in time with speech
- [ ] **8.** Stop halfway (`s`; under 5% Jellyfin keeps no resume point), check the Jellyfin web client, then `p` again
  - Expect: Server shows the position; playback resumes there
- [ ] **9.** `S` > Max bitrate, set low, play a film; pause, seek
  - Expect: Server dashboard shows a transcode; it plays, pauses and seeks (N42 is not accepted yet, so a failure is possible)
- [ ] **10.** Quit, then `LAZYFIN_ENGINE=native cabal run lazyfin -- --window`; play a film
  - Expect: A window of ours with picture, subtitles and right aspect
- [ ] **11.** In the window: `space`, left, right, `f`, maximize then `f`, resize, `q`; play again and close it
  - Expect: Pause and seek work; up and down change the volume by 5; picture follows the size; closing stops and saves the position. Other keys work only in the terminal
- [ ] **12.** With `--window`, play music
  - Expect: No window
- [ ] **13.** Unplug or switch off the output device during a film, wait 10 s, plug it back (about 0.2 s of sound is lost at each hotplug)
  - Expect: Picture goes on; banner appears; sound returns in sync and the banner goes
- [ ] **14.** Start a film with no output device, then connect one (native engine only)
  - Expect: Banner; then sound without restarting playback
- [ ] **15.** Play a 4K or 10-bit HEVC film for a few minutes
  - Expect: Smooth, sound stays in step (N55 is not built, so this may fail)
- [ ] **16.** With surround speakers, play a 5.1 film
  - Expect: Voices from the centre, rear effects from the rears
- [ ] **17.** During a film in the terminal, press `q` (back to the library), then `q` again
  - Expect: The app quits, the terminal is normal, the server shows the position
