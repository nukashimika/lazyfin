#!/usr/bin/env python3
"""Playback speed with a real sound server, which the null output cannot show: play, pause, resume, seek.

  device.py     sound goes only to a null sink this script creates and removes. Exit 0: media time kept pace."""
import glob, os, re, shlex, subprocess, sys, tempfile

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
sys.path.insert(0, os.path.join(HERE, "..", "e2e"))
from av import NullSink, clip

LIBS = "libass libavcodec libavfilter libavformat libavutil libpulse libswresample libswscale sdl2".split()


def main():
    with tempfile.TemporaryDirectory(prefix="lazyfin-device-") as tmp:
        binary = os.path.join(tmp, "harness")
        flags = shlex.split(subprocess.check_output(["pkg-config", "--cflags", "--libs", *LIBS], text=True))
        subprocess.run(["cc", "-std=c11", "-D_GNU_SOURCE", "-pthread", "-g", "-O1", "-I" + os.path.join(ROOT, "cbits"),
                        "-o", binary, os.path.join(HERE, "harness.c"),
                        *glob.glob(os.path.join(ROOT, "cbits", "*.c")), *flags, "-lm"], check=True)
        clip(os.path.join(tmp, "clip.mkv"), 60)
        with NullSink() as sink:
            player = subprocess.Popen([binary, "device", tmp], env={**os.environ, **sink.native_env()},
                                      stdin=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
            try:
                first = player.stderr.readline().strip()
                if first != "ready" or not sink.holds_player() or sink.strays():
                    raise SystemExit(f"player is not on the null sink; not unpausing ({first})")
                _, said = player.communicate("go\n", timeout=60)
            finally:
                if player.poll() is None:
                    player.kill()
                    player.wait()
    print(said.rstrip())
    rates = [float(r) for r in re.findall(r"([\d.]+) s of media per second", said)]
    ok = player.returncode == 0 and len(rates) == 4 and all(0.9 < r < 1.1 for r in rates)
    print(f"load {os.getloadavg()[0]:.1f}: {'ok' if ok else 'FAIL'}")
    return not ok


if __name__ == "__main__":
    sys.exit(main())
