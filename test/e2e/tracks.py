#!/usr/bin/env python3
"""S3: choosing another audio track while watching changes what is heard,
without restarting playback. Runs Lazyfin in the e2e rig, into a null sink."""

import array, math, os, signal, subprocess, sys, tempfile, time, wave

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # also under python -I
from av import NullSink, ffmpeg

TONES = {"eng": 440, "jpn": 1320}


def clip(out):
    args = ["-f", "lavfi", "-i", "testsrc2=size=1280x720:rate=30:duration=300"]
    for hz in TONES.values():
        args += ["-f", "lavfi", "-i", f"sine=frequency={hz}:sample_rate=48000:duration=300"]
    args += ["-map", "0", "-map", "1", "-map", "2", "-c:v", "libx264", "-preset", "ultrafast", "-c:a", "aac"]
    for i, language in enumerate(TONES):
        args += [f"-metadata:s:a:{i}", f"language={language}"]
    ffmpeg(*args, out)


def heard(path):
    """The language whose tone carries the recording (Goertzel at each tone)."""
    with wave.open(path) as w:
        rate = w.getframerate()
        samples = array.array("h", w.readframes(w.getnframes()))[::w.getnchannels()]
    def power(hz):
        k, a, b = 2 * math.cos(2 * math.pi * hz / rate), 0.0, 0.0
        for x in samples:
            a, b = x + k * a - b, a
        return a * a + b * b - k * a * b
    found = {language: power(hz) for language, hz in TONES.items()}
    best, other = sorted(found, key=found.get, reverse=True)
    rms = math.sqrt(sum(x * x for x in samples) / max(1, len(samples)))
    return best if rms > 100 and found[best] > 100 * found[other] else None


def record(sink, out):
    ffmpeg("-f", "pulse", "-i", f"{sink.name}.monitor", "-t", "2", "-c:a", "pcm_s16le", out)
    return heard(out)


def main():
    rig = os.path.join(os.path.dirname(os.path.abspath(__file__)), "e2e.sh")
    with tempfile.TemporaryDirectory(prefix="lazyfin-tracks-") as tmp:
        media, rec = os.path.join(tmp, "clip.mkv"), os.path.join(tmp, "rec.wav")
        clip(media)
        with NullSink() as sink:
            env = {**os.environ, "E2E_VIDEO": media, "E2E_SECOND_AUDIO": "1",
                   "MPV_ARGS": " ".join(sink.mpv_args())}
            # A refused "up" has started nothing, and "down" would stop someone else's run.
            if subprocess.run([rig, "up"], env=env).returncode:
                raise SystemExit("the rig did not start")
            try:
                def keys(*names):
                    subprocess.run([rig, "key", *names], env={**env, "DISPLAY": ":99"}, check=True)

                def reports():
                    with open("/tmp/lazyfin-e2e/req.log") as log:
                        return [line.split()[0] for line in log]

                keys("Return")
                for _ in range(100):
                    if sink.holds_player():
                        break
                    time.sleep(0.1)
                else:
                    raise SystemExit("no player on the null sink")
                time.sleep(4)
                got = [record(sink, rec)]
                # The menu opens on the current track.
                for step in ("Down", "Up"):
                    keys("a", step, "Return")
                    time.sleep(2)
                    got.append(record(sink, rec))
                seen = reports()
            finally:
                subprocess.run([rig, "down"], env=env)
    starts, stops = seen.count("/Sessions/Playing"), seen.count("/Sessions/Playing/Stopped")
    print(f"heard: {got}; playback started {starts}x, stopped {stops}x")
    return got != ["eng", "jpn", "eng"] or starts != 1 or stops != 0


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
    sys.exit(main())
