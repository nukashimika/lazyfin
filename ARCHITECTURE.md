# Native engine architecture

Replaces mpv with our own player on the FFmpeg libraries. The interface is fixed in
[cbits/lazyfin_engine.h](cbits/lazyfin_engine.h) (Haskell to engine), [cbits/lf_internal.h](cbits/lf_internal.h)
(video side to audio side) and [cbits/lf_net.h](cbits/lf_net.h) (all input opening). State: **under construction;
nothing plays end to end yet.** [docs/DESIGN.md](docs/DESIGN.md) describes the mpv player until it is removed.

## Shape

The engine is C (FFmpeg structs and threads are safer there than through hand-written bindings). Haskell
(`Playback.Native`, a `StartPlayer`) **pulls**: C never calls into Haskell. Pictures go through the existing
`Terminal.Graphics` kitty path; only `--window` uses a window of our own. Window and sound output are SDL3, through the
Haskell `sdl3` package (`sdl3-hs`). We do not link `libpulse`.

```
          demux ──packets──> video queue ──> [Haskell pump: lf_video_next] ──> Graphics
            │  └─packets──> audio queue ──> [Haskell audio: lf_pcm_read] ──> SDL3 audio stream
            │                                     │ lf_pcm_heard
            └─ subtitles (decoded in place)     clock <── read by video
```

## Threads

| Thread | Does | Owner |
|---|---|---|
| demux (C) | open, read, seek, retry, decode subtitles, load external subtitles | `graphics` |
| video decode (C) | decode, VA-API transfer to system memory, queue `AVFrame`s (ring of 4) | `graphics` |
| audio (Haskell, `Playback.Audio`) | `lf_pcm_read` (safe FFI: decode, resample, tempo run on this thread), put into the SDL3 stream, report the clock | `audio` |
| window (Haskell, bound) | every video and event call | `graphics` |
| picture pump (Haskell) | `lf_video_next` (safe FFI) waits for the due time, scales to RGB, blends subtitles; then `sinkShow` | `graphics` |
| status poll (Haskell) | `lf_get_status` every 100 ms, emit `PlayerEvent` on change (position once a second) | `tui` |

Commands from the UI only record the wish under a mutex and signal; the owning thread acts on it.

## Queues

Packet queues never block the producer. The demux thread stops reading when every active queue has enough
(over 2 s and 32 packets) or the total passes 64 MiB, so a badly interleaved file cannot deadlock it. Subtitle
packets are few and are decoded in the demux thread (into a libass track, or a list of bitmaps) under one mutex.

## Clock and A/V sync

One master clock (`clock.c`): the media time being heard. The audio thread sets it from the delivered PTS minus output latency.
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

## Sound output

Approved by the stakeholder: C decodes and `Playback.Audio` feeds SDL3; latency is estimated, plus a manual delay;
`sdl3-hs` is a patched local copy. SDL chooses the backend (unless the stakeholder objects). Output goes to the system
default device only: choosing a device is not a requirement (stakeholder), and SDL3 ignores `PULSE_SINK`.

**No `libpulse` in the build**: not in `lazyfin.cabal`, the C sources or the harness link lists. SDL3 itself loads
PipeWire, `libpulse` or ALSA at run time, whichever it uses; that is SDL's dependency, not ours. The one thing SDL3
cannot replace is the **output latency query**, which we put to `libpipewire` ourselves; see Server delay below. Also coarser: speaker
positions are inferred from the channel count. The test rigs keep `pactl` and FFmpeg's `pulse` input to make and record
null sinks: test tools, not build dependencies.

C never calls SDL and never calls Haskell: `Playback.Audio` pulls PCM and pushes it into an SDL3 audio stream opened
on the default playback device with no callback (`sdlOpenAudioDeviceStream`). No audio thread exists in C.

```haskell
data PcmSource = PcmSource  -- built by Playback.Native over lf_pcm_*
  { pcmRead :: Int {- channels -} -> Int {- max frames -} -> IO (Maybe (Pcm, ByteString)),  -- Nothing: over
    pcmHeard :: Word -> Double -> Double -> Double -> IO (),       -- serial, pts, speed, horizon
    pcmDrained :: Word -> IO (),
    pcmLost, pcmFound :: IO (),
    pcmMissing :: Bool -> IO () }
data AudioOutput = SdlOutput | NullOutput
runAudio :: AudioOutput -> Double {- delay, s -} -> PcmSource -> IO ()
```

- **Format and channels.** F32, 48 kHz, the device's channel count from `sdlGetAudioDeviceFormat`, clamped to 1..8
  (2 if unknown). The engine produces SDL3's layout for that count (FFmpeg's default except quad for 4 and
  FL FR LFE BL BR for 5), so swresample does the up and downmix and no channel map is set. A device that changes layout mid-playback is remixed by SDL.
- **Feeding.** Keep about 200 ms queued (`sdlGetAudioStreamQueued`, bytes in our format). Read every round, asking for
  at most the room left, 0 frames when there is none: the chunk still reports pause, volume and a new serial, which a
  full queue would otherwise hide. This also fills while paused, so a decoder failure is known then.
- **Volume.** Stream gain `(volume/100)^3`, 0 when muted.
- **Pause.** Pause or resume the stream's device; the engine already freezes the clock. The stream starts paused.
- **Seek.** A new serial: clear the stream before putting anything, also when the chunk is empty.
- **Clock.** `latency = queued seconds + device buffer (sample frames / device rate) + server delay + delay`, not below 0. Report
  `pts = end - latency * speed` with horizon `latency + 0.1`. Report **only when the device has taken data** since the
  last look (queued is less than the previous value plus what was put): queued moves in device periods, and
  re-reporting an unchanged value would hold the clock still.
- **Server delay.** SDL has no latency query, so `cbits/latency.c` asks PipeWire from outside: it finds this
  process's output stream and adds the driver's delay (the profiler's clock) to the port's downstream `Latency`,
  the figure `pw_stream_get_time_n` gives the stream's owner. A thread beside each open output asks once a second
  (every 0.2 s while there is no answer), one connection per question. No answer (PulseAudio, ALSA, no stream) or
  one outside 0..3 s keeps the last figure, at first 0. A context that is never destroyed keeps PipeWire's modules
  loaded; without it each question leaked about 4 KB. Measured on a private server with null and filter sinks only.
- **Delay.** What the server is not told (some Bluetooth and HDMI hardware) stays unknown to us. The user sets
  it: `playAudioDelay` (seconds) on `PlayRequest`, filled from preferences like `playSpeed`; positive delays the
  sound, as in mpv and VLC. `Playback.Native` passes its negation to `runAudio`, whose delay is how much later sound
  arrives than SDL says (the picture waits). UI is `tui`'s. A change applies from the next playback.
- **Drain.** On `eof`: flush the stream, wait until queued is 0 and one latency has passed, then `pcmDrained`. A new
  serial cancels the wait.
- **Device loss** (stakeholder: detect and recover). Measured by `audio` on SDL 3.4.20, PipeWire driver, private
  server: the device list updates without event pumping; SDL does not reliably move a stream when devices change (a quick
  replug can leave it linked to nothing, with removed devices still listed; a plain C program does the same); with
  `pipewire-pulse` and no hardware the one device is "Dummy Output", which consumes; a stream opened with no device,
  or left over from a server restart, recovers only after the audio subsystem is quit and started again. Plain
  PulseAudio, ALSA and real hardware are not measured. Any change of devices reopens; two separate states:
  - **Changed** (the ids from `sdlGetAudioPlaybackDevices`, checked every 0.2 s, differ from those at the open and
    the list is not empty): destroy the stream, leave `withSubSystem` (restarting the subsystem) and open at once. No
    `pcmLost` or `pcmFound`; what was queued (about 0.2 s) is lost. A failed reopen is **broken**.
  - **Broken** (open or put fails, or nothing is taken for 5 s while unpaused): `pcmLost`, destroy the stream, leave
    `withSubSystem`, discard for 2 s, try again. A successful open calls `pcmFound`. Repeat until playback ends.
  - **Missing** (the banner): broken, or, asked every 0.2 s while streaming, `sdlGetAudioPlaybackDevices` is empty
    or lists only "Dummy Output" (matched by name). `pcmMissing` reports changes. A device that is only missing keeps
    being fed, so the clock works; the next change of devices reopens. After a stall, broken ends only when the
    new stream has taken data, so that a server that opens but never plays does not make the banner blink.
  - `PcmSource` has `pcmLost`, `pcmFound` (engine state: `lf_pcm_lost`, `lf_pcm_found`) and `pcmMissing :: Bool -> IO ()`
    (banner only). `Playback.Native` turns `pcmMissing` into `AudioMissing`, no longer `pcmLost`.
  - `lf_audio_set_found` clears lost; unless the decoder failed, it flushes decoder, resampler, tempo graph and pending
    samples, and sets `skip_until` to the clock (unchanged if unset). The held packet and EOF state stay. The existing
    gap filling then pads with silence, about 1 s, since discarding runs that far ahead. When sound takes the clock
    back the picture may wait up to one latency, once.
  - `sdlGetAudioPlaybackDevices` and `sdlGetAudioDeviceName` must be `safe` imports in `vendor/`.
  - No recovery after a hung call: the abandoned worker keeps its hold on SDL, so the subsystem cannot restart.
- **Hung sound server.** See Time limits below.
- **Null output** (tests, `LAZYFIN_AUDIO=null`): no SDL at all; a queue that empties in real time, same loop, latency
  0 plus delay. The C harnesses pull `lf_pcm_read` themselves.

Speed stays `atempo` (libavfilter) in C; the SDL frequency ratio is not used.

### Time limits

Any SDL audio call, init and quit included, may block for as long as the server does. A safe foreign call cannot be
interrupted, so the limit is always on a *different* thread that waits, never `timeout` around the call itself.

- `runAudio` runs the loop above on a worker thread and supervises it. The worker records a heartbeat each iteration.
- **Hang during playback** (no beat for 5 s, opening included): the supervisor marks the worker abandoned, calls
  `pcmLost` and does the discarding reads itself, so video plays on.
- **Close:** after `engineStop`, `Playback.Native` waits at most 1 s for `runAudio`, then stops waiting and goes on to
  `lf_close`.
- **An abandoned worker** may return from SDL much later. It then only releases SDL resources. Every `PcmSource` call
  goes through one `MVar` in `Playback.Native` holding whether the engine is open; it is cleared (after any call in
  progress) before `lf_close`, and afterwards `pcmRead` gives `Nothing` and the rest do nothing. That also keeps
  `lf_pcm_*` to one caller at a time.
- **The SDL lock** must not spread the hang: `withSubSystem` waits at most 2 s for it and then fails (no sound, or
  `Failed "Cannot open a window"`).

Test with a server that accepts and never answers (a private socket named by `PULSE_SERVER`, with
`SDL_AUDIO_DRIVER=pulseaudio`), never by stopping the user's own. That process exit is not held up by a thread stuck
in SDL is expected of the RTS but unverified; the same test must check it.

## SDL3

`Playback.SDL` (`graphics`) is the only place that initialises SDL: `withSubSystem flag act`, a bracket around
`sdlInitSubSystem`/`sdlQuitSubSystem` under one process-wide lock held for those two calls only, not for `act`. SDL counts references, so window and sound start
and stop independently. `sdlQuit` is never called by a user of SDL. Before the first init it sets
`SDL_HINT_NO_SIGNAL_HANDLERS` (audio alone also starts SDL's event subsystem). Video and event calls stay on the
window's bound thread; stream calls are thread-safe and stay on the audio thread. Observed on SDL 3.4.20 with dummy
drivers: video initialises from a thread other than the one that first initialised audio. Not tried on a real display.

`sdl3-hs` is used from `vendor/`, patched (`devops`):

- `Storable SDLAudioSpec`'s `poke` prints to stdout, which would corrupt the terminal UI. Remove the prints.
- It writes `format` as 16 bits into a 32-bit C enum; callers other than `sdlOpenAudioDeviceStream` leave the rest
  uninitialised. Write 32 bits.
- Import as `safe`, not `unsafe`, every call that reaches the sound server or takes a stream or device lock:
  `SDL_InitSubSystem`, `SDL_QuitSubSystem`, `SDL_OpenAudioDeviceStream`, `SDL_DestroyAudioStream`,
  `SDL_GetAudioDeviceFormat`, `SDL_GetAudioStreamDevice`, `SDL_PutAudioStreamData`, `SDL_GetAudioStreamQueued`,
  `SDL_FlushAudioStream`, `SDL_ClearAudioStream`, `SDL_SetAudioStreamGain`, `SDL_PauseAudioStreamDevice`,
  `SDL_ResumeAudioStreamDevice`. A blocked unsafe call stalls every Haskell thread at the next GC, and then no time
  limit can fire. Executables and tests must be `-threaded` (they are).

**Buffering** (network input of known length): once a decoder has run out and under a second is left for the other,
picture and sound are held as by a pause until the queues are as full as the demuxer fills them (`lf_status.buffering`).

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

Recovery: FFmpeg `reconnect` (as mpv) with `rw_timeout`. HLS would skip a segment that fails to open or breaks off, so
the demuxer goes back to just before it and reads again, 3 times (1, 2, 4 s apart), then `Failed`; a live stream cannot
go back and fails at its end. The interrupt callback aborts on stop. DNS lookup cannot be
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
- Besides the audio thread (`runAudio`, `NullOutput` if `nullAudio`), two: the status poll, the only caller of `emit` (so `Ended` is last), and the picture pump, which passes
  a changed `sinkSize` to `lf_set_video_size`, then `lf_video_next`, then `sinkShow`. With no sink, Native
  sets `audio_only`; otherwise the pump must run, or the demuxer stalls.
- Commands map one to one to `lf_*`. Native itself does: the status reports volume 0 while muted and `SetVolume`
  also unmutes; `CycleAudio`/`CycleSubtitle` from `lf_tracks` (subtitles include off); `ChapterStep` with
  `chapterTarget` on a status read just before (server chapters, else `lf_chapters`).
- Test switches (null audio, software decode, choosing the native engine) are read in `app/`, not in the engine.

## Ownership and shutdown

- `lf_engine` owns every FFmpeg, libass and thread object. `lf_close` is the only free; Haskell uses `bracket`.
- The SDL audio stream belongs to the audio worker, which opens and destroys it inside `withSubSystem`. Closing waits
  at most 1 s for it (Sound output, Time limits).
- A queue item owns its `AVPacket`/`AVCodecParameters`; push takes it (even on failure), pop hands it on,
  `lf_item_free` frees it. Frames never cross threads except through the mutex-guarded ring (and the
  `current` picture it hands to the pump).
- `lf_video_next` copies into the caller's buffer; no C pointer to pixels escapes.
- Stop: set abort, abort queues, broadcast conditions; `lf_video_next` returns `LF_ERR_STOPPED`; join the pump, wait
  (bounded) for audio, then `lf_close` joins demux and video and frees. No `pthread_cancel`.

## Errors

C returns `LF_OK` or a negative `LF_ERR_*`. Anything that ends playback goes into `lf_status`
(`LF_END_FAILED` + message). Degradations continue: no sound server (`audio_failed`, until found again), no VA-API (software), an
unreadable subtitle (none). A damaged packet is skipped.

## Files (one writer each)

| Writer | Files |
|---|---|
| `architect` | the other `cbits/*.h`, this file |
| `graphics` | `src/Playback/SDL.hs`, `cbits/video_priv.h` (private to `engine.c` and `video.c`), `cbits/engine.c`, `queue.c`, `video.c`, `subtitle.c`, window output, `Terminal/Graphics.hs` |
| `audio` | `cbits/audio.c`, `cbits/clock.c`, `src/Playback/Audio.hs` |
| `jellyfin` | `cbits/net.c`, `src/Jellyfin/` |
| `tui` | `src/Playback/Native.hs(c)`, `src/UI/`, `app/` |
| `devops` | `lazyfin.cabal`, `scripts/` |

`scripts/ci.sh` builds with `-fwerror-c` (C warnings are errors).

## Open decisions and risks

- **`--window` stays** (N36): our own SDL3 window (`Playback.Window`) as another `Sink`, with its keys
  turned into player commands. The
  playback interface does not change. One bound thread owns SDL.
- mpv does much silently that we must do or give up: HDR tone mapping, deinterlacing, rotation, broken timestamps.
- A crash in C takes the whole TUI down: sanitizer runs on the fixtures.
- VA-API decode can be tried on the render node, but smoothness on real screens cannot be judged on a virtual
  display; terminal output latency is not part of the clock.
