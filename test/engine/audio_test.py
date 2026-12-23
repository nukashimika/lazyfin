#!/usr/bin/env python3
"""Tests of cbits/audio.c and clock.c.

  audio_test.py            logic cases; silent, needs no sound server
  audio_test.py device     also plays into a null sink: clock against what is heard, and volume
  BUILD=DIR overrides /tmp/lazyfin-audio-test; CBITS=DIR tests other sources."""
import array, math, os, statistics, subprocess, sys

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path[:0] = [HERE, os.path.join(HERE, "..", "e2e")]
from av import NAME, NullSink, ffmpeg

CBITS = os.environ.get("CBITS", os.path.join(HERE, "..", "..", "cbits"))
BUILD = os.environ.get("BUILD", "/tmp/lazyfin-audio-test")
MEDIA = os.path.join(BUILD, "media")
CASES = ["clock", "late", "speed", "end", "seek", "change", "broken", "noserver"]


def build():
    os.makedirs(BUILD, exist_ok=True)
    flags = subprocess.check_output(["pkg-config", "--cflags", "--libs", "libavformat", "libavcodec",
                                     "libavfilter", "libavutil", "libswresample", "libpulse"], text=True).split()
    binary = os.path.join(BUILD, "audio_test")
    subprocess.run(["gcc", "-std=c11", "-D_GNU_SOURCE", "-Wall", "-Wextra", "-Werror", "-pthread", "-g",
                    *os.environ.get("CFLAGS", "").split(), "-I", CBITS, os.path.join(HERE, "audio_test.c"),
                    os.path.join(CBITS, "audio.c"), os.path.join(CBITS, "clock.c"),
                    os.path.join(CBITS, "queue.c"), "-o", binary,
                    *flags, "-lm"], check=True)
    subprocess.run([sys.executable, "-I", os.path.join(HERE, "fixtures.py"), MEDIA], check=True,
                   stdout=subprocess.DEVNULL)
    return binary


def samples(path):
    return array.array("h", subprocess.check_output(
        ["ffmpeg", "-v", "error", "-i", path, "-f", "s16le", "-ac", "1", "-ar", "48000", "-"]))


def on_sink(binary, sink, volume):
    """Play sync.mkv; returns (offsets in ms of each beep against the clock, peak sample)."""
    env = {**os.environ, "PULSE_SINK": sink.name, "PULSE_PROP_OVERRIDE": f"application.name={NAME}"}
    rec = os.path.join(BUILD, "rec.mkv")
    player = subprocess.Popen([binary, "device", os.path.join(MEDIA, "sync.mkv"), str(volume)], env=env,
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
    recorder = None
    try:
        if player.stdout.readline().strip() != "ready" or not sink.holds_player():
            raise SystemExit("player is not on the null sink; not unpausing")
        recorder = subprocess.Popen(["ffmpeg", "-v", "error", "-nostdin", "-y", "-copyts", "-t", "8", "-f", "pulse",
                                     "-i", f"{sink.name}.monitor", "-c:a", "pcm_s16le", rec])
        log, _ = player.communicate("go\n", timeout=30)
        recorder.wait(timeout=30)
    finally:
        for p in (player, recorder):
            if p and p.poll() is None:
                p.kill()
                p.wait()
    print(log[log.find("  "):].rstrip())
    start = float(subprocess.check_output(["ffprobe", "-v", "error", "-show_entries", "packet=pts_time",
                                           "-of", "csv=p=0", "-read_intervals", "%+#1", rec], text=True).split(",")[0])
    pairs = [tuple(map(float, l.split())) for l in log.splitlines() if l[:1].isdigit()]
    # clock = time + c, so media second m is due at m - c.
    c = statistics.median(m - t for t, m in pairs[25:])
    heard = samples(rec)
    peak = max(map(abs, heard), default=0)
    onsets, last = [], -48000
    for i, x in enumerate(heard):
        if abs(x) > peak / 4:
            if i - last > 24000:
                onsets.append(start + i / 48000)
            last = i
    # sync.mkv beeps at 1, 3, 5 ... seconds.
    return [1000 * (t - ((2 * round((t + c - 1) / 2) + 1) - c)) for t in onsets], peak


def device(binary):
    failed = False
    with NullSink() as sink:
        full, loud = on_sink(binary, sink, 100)
        _, half = on_sink(binary, sink, 50)
    offset = statistics.median(full) if full else float("inf")
    ok = len(full) >= 3 and abs(offset) < 80
    print(f"  {'ok  ' if ok else 'FAIL'} heard against the clock: median {offset:+.0f} ms of {len(full)} beeps "
          f"({' '.join(f'{d:+.0f}' for d in full)})")
    failed |= not ok
    ratio = half / loud if loud else 0
    ok = loud > 1000 and abs(ratio - 0.125) < 0.02
    print(f"  {'ok  ' if ok else 'FAIL'} volume 50 is {ratio:.3f} of volume 100 (cubic: 0.125)")
    return failed or not ok


def main():
    binary = build()
    failed = []
    for name in CASES:
        print(name, flush=True)
        env = {**os.environ}
        if name == "noserver":
            env["PULSE_SERVER"] = "unix:/nonexistent"
        try:
            if subprocess.run([binary, name, MEDIA], env=env, timeout=60).returncode:
                failed.append(name)
        except subprocess.TimeoutExpired:
            failed.append(name + " (hung)")
    if "device" in sys.argv[1:]:
        print("device", flush=True)
        if device(binary):
            failed.append("device")
    print("FAILED: " + ", ".join(failed) if failed else "passed")
    return bool(failed)


if __name__ == "__main__":
    sys.exit(main())
