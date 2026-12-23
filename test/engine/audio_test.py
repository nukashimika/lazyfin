#!/usr/bin/env python3
"""Tests of cbits/audio.c and clock.c.

  audio_test.py            logic cases; silent, needs no sound server
  BUILD=DIR overrides /tmp/lazyfin-audio-test; CBITS=DIR tests other sources."""
import os, subprocess, sys

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))

CBITS = os.environ.get("CBITS", os.path.join(HERE, "..", "..", "cbits"))
BUILD = os.environ.get("BUILD", "/tmp/lazyfin-audio-test")
MEDIA = os.path.join(BUILD, "media")
CASES = ["clock", "codecs", "late", "speed", "end", "seek", "change", "broken", "lost", "found"]


def build():
    os.makedirs(BUILD, exist_ok=True)
    flags = subprocess.check_output(["pkg-config", "--cflags", "--libs", "libavformat", "libavcodec",
                                     "libavfilter", "libavutil", "libswresample"], text=True).split()
    binary = os.path.join(BUILD, "audio_test")
    subprocess.run(["gcc", "-std=c11", "-D_GNU_SOURCE", "-Wall", "-Wextra", "-Werror", "-pthread", "-g",
                    *os.environ.get("CFLAGS", "").split(), "-I", CBITS, os.path.join(HERE, "audio_test.c"),
                    os.path.join(CBITS, "audio.c"), os.path.join(CBITS, "clock.c"),
                    os.path.join(CBITS, "queue.c"), "-o", binary,
                    *flags, "-lm"], check=True)
    subprocess.run([sys.executable, "-I", os.path.join(HERE, "fixtures.py"), MEDIA], check=True,
                   stdout=subprocess.DEVNULL)
    return binary


def main():
    binary = build()
    failed = []
    for name in CASES:
        print(name, flush=True)
        try:
            if subprocess.run([binary, name, MEDIA], timeout=60).returncode:
                failed.append(name)
        except subprocess.TimeoutExpired:
            failed.append(name + " (hung)")
    print("FAILED: " + ", ".join(failed) if failed else "passed")
    return bool(failed)


if __name__ == "__main__":
    sys.exit(main())
