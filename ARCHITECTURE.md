# Native engine architecture

Replaces mpv with our own player on the FFmpeg libraries. The interface is fixed in
[cbits/lazyfin_engine.h](cbits/lazyfin_engine.h) (Haskell to engine), [cbits/lf_internal.h](cbits/lf_internal.h)
(video side to audio side) and [cbits/lf_net.h](cbits/lf_net.h) (all input opening). State: **under construction;
nothing plays end to end yet.** [docs/DESIGN.md](docs/DESIGN.md) describes the mpv player until it is removed.

## Shape

The engine is C (FFmpeg structs and threads are safer there than through hand-written bindings). Haskell
(`Playback.Native`, a `StartPlayer`) **pulls**: C never calls into Haskell. Pictures go through the existing
`Terminal.Graphics` kitty path; only `--window` uses a window of our own (SDL2, through the Haskell `sdl2` package).

```
          demux ──packets──> video queue ──> [Haskell pump: lf_video_next] ──> Graphics
            │  └─packets──> audio queue ──> audio thread ──> PulseAudio
            │                                     │ sets
            └─ subtitles (decoded in place)     clock <── read by video
```

## Threads

| Thread | Does | Owner |
|---|---|---|
| demux (C) | open, read, seek, retry, decode subtitles, load external subtitles | `graphics` |
| video decode (C) | decode, VA-API transfer to system memory, queue `AVFrame`s (ring of 4) | `graphics` |
| audio (C) | decode, resample, tempo, gain, write to PulseAudio (async API, `libpulse`), set clock | `audio` |
| picture pump (Haskell) | `lf_video_next` (safe FFI) waits for the due time, scales to RGB, blends subtitles; then `sinkShow` | `graphics` |
| status poll (Haskell) | `lf_get_status` every 100 ms, emit `PlayerEvent` on change (position once a second) | `tui` |

Commands from the UI only record the wish under a mutex and signal; the owning thread acts on it.

## Queues

Packet queues never block the producer. The demux thread stops reading when every active queue has enough
(over 2 s and 32 packets) or the total passes 64 MiB, so a badly interleaved file cannot deadlock it. Subtitle
packets are few and are decoded in the demux thread (into a libass track, or a list of bitmaps) under one mutex.

## Clock and A/V sync

One master clock (`clock.c`): the media time being heard. Audio sets it from written PTS minus output latency.
Without audio (no stream, or `audio_failed`) the video side starts it from the first picture and it runs on the
monotonic clock. The clock stops advancing past its horizon, so a starved output stops the picture too. If it
stands still while the audio queue is empty and pictures are waiting (short audio, lost device), the video side
takes over.
`lf_video_next` waits until a picture's PTS is due, drops pictures that are late while a newer one is ready,
and delivers one picture at once after a seek, even paused.

## Seek and flush

1. `lf_seek` stores the target and returns; status shows it. It stays pending until the clock is set for its serial:
   a relative seek is based on the pending target, else on the clock; an absolute one replaces it. So held arrow keys
   accumulate even while the demuxer is busy with an earlier seek.
2. Demux takes it, `avformat_seek_file` backwards to a keyframe, increments the **serial**, flushes both queues with
   it, pushes `LF_ITEM_STREAM` first, and stamps `skip_until = target` on what follows (the start position counts as
   the first seek).
3. Decoders see the new serial: flush codec, discard output before `skip_until`; audio also flushes its output.
4. The video ring drops pictures of old serials. The clock reads NAN until set for the new serial.

A track switch is a seek to the current position with the new stream in that serial's `LF_ITEM_STREAM`, so there is
one path to get right. EOF sends `LF_ITEM_EOF`; `Finished` needs the last picture shown and `lf_audio_drained`.
External subtitle files are read whole before the state becomes playing, so a slow server delays the first picture.
libass draws on the pump thread, under `subtitle.c`'s own lock.

Audio output is stereo at 48 kHz (surround is downmixed, unlike mpv; product decision open), through libpulse's async
API with a main loop owned by the audio thread, so a stalled server cannot hang close. No stream, a failure, or 5 s
of stall sets `audio_failed`, and the video side runs the clock.

Speed: `atempo` (libavfilter) in audio; the clock runs at that rate. Pause: the audio stream is corked
(PulseAudio async API, buffer about 100 ms) and `lf_audio_set_paused` freezes the clock. Null output (tests) opens
no device and consumes in real time. Start paused and volume need no open parameter: the engine sets them right after
`lf_audio_open`, before anything is queued.

**End of file** is `Finished` only if the input was really complete. It is `Failed` if `lf_net_failures` grew since
the last seek (HLS skips a failed segment and reports a normal end), or if it falls more than min(5 s, 10 %) short of
a known duration. A dropped plain HTTP file already reads as an I/O error.

## Video

Fit to the requested box keeping the display aspect (sample aspect included), then `swscale` to RGB24. A resize is
just a new box: no restart, also while paused, because scaling happens in `lf_video_next`: the current `AVFrame` is
kept and scaled again. The `SwsContext` belongs to that thread alone. `Terminal.Graphics` needs one new entry taking raw RGB (shared memory
or inline, same back-pressure as now). VA-API: `hwdevice_ctx` + `get_format`, `av_hwframe_transfer_data`; if the
device, the codec or the first picture fails, reopen in software (`LAZYFIN_HWDEC=no` forces it). Embedded fonts are
given to libass.

## Network and the token

FFmpeg's defaults **leak the header**. Observed here (FFmpeg 9.1, two local servers, `ffprobe -headers`):
a 302 to another origin receives it, and so does an HLS segment with an absolute URL elsewhere;
`-max_redirects 0` stops the first only. Therefore `net.c` (`lf_net.h`):

- Every open, nested ones included, goes through our `AVFormatContext.io_open`. The hook **adds** the header when the
  URL's origin (scheme, host, port, parsed by `av_url_split` as FFmpeg's http does) equals the main URL's, and removes
  `headers` and `cookies` otherwise. The header is never in the options given to `avformat_open_input`, so a demuxer
  that opens without the hook sends none.
- Each open also gets `max_redirects=0`, `tls_verify=1`, a `protocol_whitelist` (network:
  `http,https,tcp,tls,crypto,httpproxy`; local: `file,crypto`) and `rw_timeout`. So a network source can never open a
  local file, and a local one never reaches the network (nor can it take an http external subtitle). Redirects are refused, as
  `Jellyfin.Http` already does. A URL with no parsable http(s) origin counts as foreign.
- HLS `http_persistent=0` and `http_multiple=0`: connection reuse would bypass the hook.
- A header with CR or LF is rejected. The token is never in argv or the environment; it is wiped on close.
- `av_log` goes to a callback that prints nothing, as do libass messages. It only notes that the TLS layer complained,
  because FFmpeg reports a bad certificate as a plain I/O error (`lf_net_tls_failed`). Errors are fixed text plus
  `av_strerror`.
- `api_key` is stripped from URLs by the Haskell caller (`stripApiKey`, to be moved out of `Playback.Protocol`).

`jellyfin` reports (MSG-0006) that `test/engine/leaks.py` and the TLS cases pass through the public engine API with a
probe (ASan/UBSan, fake servers). Not yet covered: the cabal build, the Haskell side, a real server.

Test with a marked token against a redirecting and cross-origin HLS fake server (`test/engine/server.py`).

Recovery: FFmpeg `reconnect*` options with `rw_timeout`; if a read still fails, reopen and seek to the last position,
3 times, with `buffering` set; then `Failed`. The interrupt callback aborts on stop. DNS lookup cannot be
interrupted, so the Haskell side keeps its time limit on waiting for a player to end.

## Haskell side

`Playback.Native` (`tui`) exports `startNativeWith :: NativeConfig -> StartPlayer`:

```haskell
data NativeConfig = NativeConfig {sink :: Maybe Sink, hardwareDecode, nullAudio :: Bool}
data Sink = Sink
  { sinkSize :: IO (Int, Int),     -- pixels to fit pictures into
    sinkShow :: Poster -> IO (),   -- one picture, RGB24
    sinkEnd :: IO ()
  }
```

- Structs are marshalled with `hsc2hs`, never by hand-counted offsets.
- Two threads: the status poll, the only caller of `emit` (so `Ended` is last), and the picture pump, which passes
  a changed `sinkSize` to `lf_set_video_size`, then `lf_video_next`, then `sinkShow`. With no sink, Native
  sets `audio_only`; otherwise the pump must run, or the demuxer stalls.
- Commands map one to one to `lf_*`. Native itself does: the status reports volume 0 while muted and `SetVolume`
  also unmutes; `CycleAudio`/`CycleSubtitle` from `lf_tracks` (subtitles include off); `ChapterStep` with
  `chapterTarget` on a status read just before (server chapters, else `lf_chapters`).
- Test switches (null audio, software decode, choosing the native engine) are read in `app/`, not in the engine.

## Ownership and shutdown

- `lf_engine` owns every FFmpeg, libass and thread object. `lf_close` is the only free; Haskell uses `bracket`.
- A queue item owns its `AVPacket`/`AVCodecParameters`; push takes it (even on failure), pop hands it on,
  `lf_item_free` frees it. Frames never cross threads except through the mutex-guarded ring (and the
  `current` picture it hands to the pump).
- `lf_video_next` copies into the caller's buffer; no C pointer to pixels escapes.
- Stop: set abort, abort queues, broadcast conditions; `lf_video_next` returns `LF_ERR_STOPPED`; join the pump,
  then `lf_close` joins demux, video and audio and frees. No `pthread_cancel`.

## Errors

C returns `LF_OK` or a negative `LF_ERR_*`. Anything that ends playback goes into `lf_status`
(`LF_END_FAILED` + message). Degradations continue: no sound server (`audio_failed`), no VA-API (software), an
unreadable subtitle (none). A damaged packet is skipped.

## Files (one writer each)

| Writer | Files |
|---|---|
| `architect` | the other `cbits/*.h`, this file |
| `graphics` | `cbits/video_priv.h` (private to `engine.c` and `video.c`), `cbits/engine.c`, `queue.c`, `video.c`, `subtitle.c`, window output, `Terminal/Graphics.hs` |
| `audio` | `cbits/audio.c`, `cbits/clock.c` |
| `jellyfin` | `cbits/net.c`, `src/Jellyfin/` |
| `tui` | `src/Playback/Native.hs(c)`, `src/UI/`, `app/` |
| `devops` | `lazyfin.cabal`, `scripts/` |

`scripts/ci.sh` builds with `-fwerror-c` (C warnings are errors).

## Open decisions and risks

- **`--window` stays** (N36): our own SDL2 window (`Playback.Window`, on the Haskell `sdl2` package) as another `Sink`, with its keys
  turned into player commands. The
  playback interface does not change. One bound thread owns SDL.
- mpv does much silently that we must do or give up: HDR tone mapping, deinterlacing, rotation, broken timestamps.
- A crash in C takes the whole TUI down: sanitizer runs on the fixtures.
- VA-API decode can be tried on the render node, but smoothness on real screens cannot be judged on a virtual
  display; terminal output latency is not part of the clock.
