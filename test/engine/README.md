# Engine test plan

    python3 -I test/engine/run.py [--tsan] [CASE...]   # everything below that is automated: ASan/UBSan, silent

`run.py` builds `harness.c` with all of `cbits/*.c`, makes the fixtures in `/tmp/lazyfin-engine-fixtures` (which
`test/NativeSpec.hs` reads too, so run it before `cabal test`), then runs each case in its own process, with
`subs_check.c` (local and over HTTP), `leaks.py` against the engine, `tls.py` (net.c alone) and `audio_test.py`. It fails on any sanitizer report or any engine output on
stdout/stderr. `tsan.supp` ignores only calls made from inside FFmpeg. valgrind is not installed here.

    python3 -I test/engine/audio_test.py           # audio.c and clock.c; silent
    python3 -I test/engine/fixtures.py          # media in /tmp/lazyfin-engine-fixtures (checks itself)
    python3 -I test/engine/server.py --self-test
    python3 -I test/engine/leaks.py [PLAYER...]   # N41; fails with plain FFmpeg
    python3 -I test/engine/server.py DIR [--drop-after N] [--stall-after N]

Levels: unit (pure clock, ring and command logic, no devices), engine on fixtures (audio to a null output or a
null sink), e2e (`test/e2e`, virtual display and null sink). Every new check is seen failing first.

## Safety: sound

SDL3 ignores `PULSE_SINK`, and a stream whose sink is missing goes to the **default, audible** one. The device
tests below therefore run a private PipeWire server with null sinks only (`pwrig.py`), which cannot reach the real
server or any hardware. A test through the real server (`test/e2e`) must use `NullSink` from `test/e2e/av.py` with
`NullSink.native_env()` (SDL held to PipeWire, `target.object` and `node.dont-fallback`), start paused, call
`holds_player()` before unpausing, and end the player before unloading the sink. Anything else uses the engine's
null output.

    python3 -I test/engine/device.py            # speed, pause, seek; server delay; sink lost and found, server restart or hang (not in run.py)
    python3 -I test/engine/multichannel.py      # which tone comes out of which speaker (not in run.py)
    LAZYFIN_ENGINE=native python3 -I test/e2e/av.py lazyfin     # N21 through the app; AUDIO_SHIFT=0.3 must fail

## Cases

| Story | Fixture | Pass |
|---|---|---|
| N12 | `garbage.mkv`, `truncated.mkv`, missing file, `--stall-after` | one `Ended`, last; garbage/missing/truncated `Failed`; quit under 2 s while stalled |
| N20 | `tracks.mkv`, `change.ts`, `song.flac` | tone heard (Goertzel, as `tracks.py`); `change.ts` keeps its pitch across 44.1k mono to 48k stereo |
| N21, N31 | `sync.mkv`, `av.py` | median under 80 ms at start, pause, seek, 1.5x; fails with 300 ms injected |
| N22 | `cover.mp3`, `song.flac` | no frames; duration and `Finished` reported |
| N23 | `silent.mkv`, `short-audio.mkv`, `late-audio.mkv`, `PULSE_SERVER=unix:/nonexistent` | picture keeps playing at source rate without or after audio; no server gives `Failed` or silent playback, no hang; late audio is not shifted to 0 |
| N30 | `sync.mkv`, `hls/` | seek while paused shows the new picture, stays paused, no sound leaks; ten seeks in a second end at the last target; past end is `Finished` |
| N33, N53 | `tracks.mkv` | 3 chapters; ids 1..3 audio and 1..4 subtitles in container order; switching audio changes the tone without restart or position jump |
| N40, N41 | `server.py`, `leaks.py` | 401 without header; `/redirect/` log on the other origin shows `auth=missing`; token absent from all output; same for HLS segments |
| N42, N45 | `hls/`, `hls.py` (master playlist, growing live playlist; a segment refused once, always, or cut), `--drop-after` (`--drops K`) | short drop bridged by a `Range` request; repeated drops `Failed`, never `Finished` |
| N51, N56 | `tracks.mkv`, `external.srt`, `external.ass`, `bitmap.sup` | visible 1-3 s of each 4 s, also after seek and while paused |
| N61 | all, looped | RSS, threads, descriptors, `/dev/shm` flat; `-fsanitize=address,undefined` run clean |

Not covered by fixtures: TLS certificates (N41 needs a self-signed server), E-AC-3/DTS/TrueHD (add when N20 starts),
real hardware latency and decode (stakeholder).
