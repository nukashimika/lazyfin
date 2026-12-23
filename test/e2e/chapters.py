#!/usr/bin/env python3
"""S7: the chapter keys and the chapter list move around a file with chapters.
Runs Lazyfin in the e2e rig, silently; positions are read from what it reports."""

import os, re, signal, subprocess, sys, tempfile, time

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # also under python -I
from av import ffmpeg

CHAPTERS = [("Zero", 0), ("One", 25), ("Two", 100), ("Three", 200), ("Four", 250)]


def clip(out, metadata):
    with open(metadata, "w") as f:
        f.write(";FFMETADATA1\n")
        for (name, start), end in zip(CHAPTERS, [t for _, t in CHAPTERS[1:]] + [300]):
            f.write(f"[CHAPTER]\nTIMEBASE=1/1\nSTART={start}\nEND={end}\ntitle={name}\n")
    ffmpeg("-f", "lavfi", "-i", "testsrc2=size=1280x720:rate=30:duration=300", "-i", metadata,
           "-map_chapters", "1", "-c:v", "libx264", "-preset", "ultrafast", "-crf", "30", out)


def main():
    rig = os.path.join(os.path.dirname(os.path.abspath(__file__)), "e2e.sh")
    with tempfile.TemporaryDirectory(prefix="lazyfin-chapters-") as tmp:
        media = os.path.join(tmp, "clip.mkv")
        clip(media, os.path.join(tmp, "chapters.txt"))
        env = {**os.environ, "E2E_VIDEO": media, "MPV_ARGS": "--ao=null",
               "E2E_CHAPTERS": ",".join(f"{n}@{t}" for n, t in CHAPTERS)}
        # A refused "up" has started nothing, and "down" would stop someone else's run.
        if subprocess.run([rig, "up"], env=env).returncode:
            raise SystemExit("the rig did not start")
        failed = []
        try:
            def press(what, expected, *keys):
                subprocess.run([rig, "key", *keys], env={**env, "DISPLAY": ":99"}, check=True)
                time.sleep(2)
                with open("/tmp/lazyfin-e2e/req.log") as log:
                    at = int(re.findall(r"ticks=(\d+)", log.read())[-1]) / 1e7
                # A report may trail the seek by the seconds that have played since.
                ok = expected <= at < expected + 15
                print(f"{what}: at {at:.0f} s, expected {expected} s{'' if ok else '  FAIL'}")
                if not ok:
                    failed.append(what)

            press("play, resumed", 30, "Return")
            press("next chapter", 100, "period")
            press("next chapter", 200, "period")
            press("previous chapter", 100, "comma")
            # The list opens on the current chapter.
            press("list, two further down", 250, "b", "Down", "Down", "Return")
        finally:
            subprocess.run([rig, "down"], env=env)
    return bool(failed)


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
    sys.exit(main())
