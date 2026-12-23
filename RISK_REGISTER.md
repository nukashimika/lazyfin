# Risk register

| Id | Risk | Likelihood / impact | Mitigation | Owner | State |
|---|---|---|---|---|---|
| R1 | mpv hides years of edge cases (timestamps, odd containers, subtitle formats) | high / high | parity criteria in the backlog; mpv removed last, only on acceptance | owner | open |
| R2 | A memory or thread bug in C crashes the whole TUI (mpv was a separate process) | medium / high | one owner per allocation; sanitizer runs in Sprint 6 | graphics | open |
| R3 | Token reaches FFmpeg log output | medium / high | silence or filter av_log; test with a marked token | owner | open; FFmpeg options alone are not enough, see R10 |
| R4 | Sync and hardware decode cannot be fully verified on a virtual display and null sink | certain / medium | state the limit; stakeholder checks on real hardware | audio | open |
| R5 | No real Jellyfin server available to agents | certain / medium | fake server; stakeholder feedback | owner | open |
| R6 | `/home` 95% full (5.7 GB free) | medium / medium | builds in /tmp; check `df` | graphics | open |
| R7 | Uncommitted `modul` typo in `app/Main.hs`, not made by this team, breaks the executable build | certain / medium | build library and tests only; stakeholder to decide before wiring | main | closed: fixed with the stakeholder's approval |
| R8 | TLS verification may not carry to HLS sub-requests (this FFmpeg build verifies by default, per `graphics`; set explicitly anyway); the token is in every request | medium / high | N41: test against a bad certificate, including segments | jellyfin | open; N41 now gates N40, N42 and N52 |
| R9 | Removing mpv would take `stripApiKey` (used by `Jellyfin.Client`) and the demo's `edl://` media with it | certain / low | move and replace before removal (N35) | owner | open |
| R10 | FFmpeg 9.1 sends our auth header to another origin after a 302 and for cross-origin HLS entries (reproduced by `audio`); blocks N41 | certain / high | engine must control sub-requests | graphics | open |
| R11 | SDL3 ignores `PULSE_SINK`, so a test can play on the real speakers | medium / medium | tests use null/dummy output or a pinned, verified null sink; `ci.sh` enforces it | audio | open |
| R12 | Engine case `play-hevc10` failed once under load (output cut), passed 28 reruns; cause unknown | unknown / medium | `qa` to reproduce under load before the engine becomes default | qa | open: not reproduced in 432 loaded runs; possible cause (in-place fixture rebuilds) fixed, unproven |
| R13 | N21 FAIL: with a real sound server, native playback runs at about 0.6x after a pause, until a seek (`qa`, `test/engine/device.py`); mpv is unaffected | certain / high | blocks native as default | audio | closed: fixed (MSG-0056); rate after pause rechecked on SDL3 (`device.py` 12/12) |
| R14 | Engine case `bitmap` failed once ("PGS never appeared while playing"), not reproduced in 50 runs; cause unknown | unknown / low | watch in `ci.sh` | qa | open |
| R15 | One `cabal test` run had 1 failure; test name lost with the log, passed in later runs; cause unknown | unknown / unknown | keep `ci.sh` logs until read | audio | open |
| R16 | Audio/picture offset on SDL3 passes narrowly and varies with load (quiet repeat passed (load 1.8); native reads a steady ~40 ms earlier than mpv, cause unproven) | medium / medium | repeat on a quiet machine; check the pass rule; stakeholder checks by ear | audio | open |
