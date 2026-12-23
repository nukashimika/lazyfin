# Scrum log

## Sprint 0 — planning (2026-12-22)

Goal: audit, architecture, backlog, estimates, player interface.
Commitments: `graphics` architecture, engine header, build wiring; `audio` test fixtures and estimates;
`owner` backlog and mpv-dependency audit. `main` charter, DoD, risks, board.

### Stand-up: `owner` (Sprint 0)
Done: `PRODUCT_BACKLOG.md` (N00-N63) with acceptance criteria and mpv audit; docs only. Next: merge estimates, N32.
Blockers: none.

Scrum Master rulings (from the no-regression rule; stakeholder may overrule):
- `--window` stays. It is the only video path without Kitty graphics; dropping it is a regression.
- `LAZYFIN_MPV_ARGS` goes with mpv; audio device choice must remain possible (`PULSE_SINK` with libpulse, to be verified).

### Stand-up: `audio` (Sprint 0)
Done: `test/engine/` fixtures and fake server; fixtures self-check and server self-test pass. No engine code.
Next: audio and clock C code against the internal header.
Blockers: R7 blocks app-level audio end-to-end tests.
Estimates (48 points, not blind: had seen the proposals): N02 2, N20 5, N21 8, N22 1, N23 3, N30 8, N31 5, N53 3,
N60 8, N61 5.
Open with `graphics`: null audio output for tests; start paused and volume at open.

### Change: project `CLAUDE.md` removed by the stakeholder
The four-agent limit no longer applies. Team size unchanged pending the stakeholder. Working practices continue:
one writer per file, only `main` commits, nothing pushed, builds under `/tmp`, tokens never logged.

### Stakeholder directive: nine agents, one per role
Deployed `architect`, `jellyfin`, `tui`, `qa`, `devops`; `owner`, `graphics` and `audio` narrowed to one role each.

### Estimate change: `graphics`
80 points for its backlog stories, replacing 42 (the 42 omitted `--window`, HDR/performance and read-ahead, and was coarser).
Made before the nine-role split, so some stories now belong to other agents.

### Sprint 0 check by `main`
`cabal test -fwerror-c`: 116 examples, 0 failures; library compiles (executable not built, R7). Nothing plays.
Not accepted as Done: review pending.

### Stand-up: `jellyfin`
`cbits/net.c` written; passes leaks.py, TLS and sub-request cases via a probe under ASan/UBSan (local fake servers). Not integrated, not in the build; N41 open.
Known limit: encrypted HLS from our own server would get 401 on key segments (unverified). Ruling: `jellyfin` writes `Playback/Protocol.hs`.

### Stand-up: `tui`
`Playback/Native.hsc` implements `StartPlayer` (not wired into the app). Tested on a fake engine and on the real engine with local fixtures, null audio, in a /tmp copy with net.c added to cabal. With the current engine one test fails: position reads 0 after a seek while paused (reported to `graphics`).
Blocked: cabal (`devops`), spec adoption (`qa`), raw RGB entry (`graphics`), R7 (stakeholder).

### `audio`: N01 reviewed and accepted by `main`
audio.c and clock.c written, await review; C-level tests on fixtures and a null sink. A/V lag 53-81 ms over seven runs (limit 80), cause unknown.
Ruling: stereo-only is a parity gap, to be closed before mpv removal.

### Stand-up: `devops`
`scripts/ci.sh` passes on the current tree (engine 31/31, cabal 129/0, -Werror, clean build dir); fixtures and null audio only. Build, CI and README changes await review; they are committed with the engine.

### Engine accepted for commit (opt-in)
`qa`: PASS. `main`: `scripts/ci.sh` exit 0, engine 31/31, cabal 129/0. N41 stays open until `qa` passes the certificate message.

### N41 accepted
`qa`: PASS on 75f4e73 (certificate message asserted; fake servers only, no real Jellyfin server).

### `qa`: N21 failed
Slow playback after pause with a real sound server. At start the offset is -24 ms; other phases not measurable until fixed.

### Incident: shared test rig
`tui` ran `e2e down` after `up` was refused, stopping `qa`s control run (one phase lost, not needed again). Rule: only tear down a rig your own `up` started.

## 2026-12-22: feature freeze, SDL migration (stakeholder directive)

- Checkpoint b745857 (tag `sdl-migration-checkpoint`); baseline `scripts/ci.sh` 32/32 and 129/0. Plan in
  `MIGRATION_PLAN.md`.
- `graphics` moved the window to the Haskell `sdl2` library and deleted `cbits/window.c`. `graphics` reports
  `scripts/ci.sh` passing. `qa` review pending.
- `architect` found three window faults (overlap on a slow close, F when maximized, a dead window thread); `graphics`
  fixed them. `devops` raised `sdl2` to 2.5.6.1. `qa` PASS; `main` reran `scripts/ci.sh` and audited. N64 done. Untested:
  the closed-unexpectedly path, software renderer, queue auto-advance, Wayland, HiDPI, a real desktop. Freeze lifted.

## 2026-12-22: move to SDL3 (stakeholder directive)

- Window and audio output move to the `sdl3-hs` binding (github.com/klukaszek/sdl3-hs); its own C is accepted.
  Checkpoint: tag `sdl3-migration-checkpoint`. FFmpeg decode, resampling and speed stay. Order: dependency, audio
  boundary design, audio, window, `qa`. `libpulse` goes only after the sync check passes on SDL3.

### Stakeholder decisions (2026-12-22)
- Device loss: detect and recover, after an experiment. Supersedes the limits listed with the no-device banner.
- Output device: system default only. This replaces the earlier ruling that device choice must stay possible
  (`PULSE_SINK`, which SDL3 ignores).
- `Playback/Mpv.hs` is assigned to `tui`.
