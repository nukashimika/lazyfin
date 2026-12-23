#!/usr/bin/env python3
"""Playback.Audio on real SDL3 output, which the null output cannot show: speed through play, pause and seek,
a server with no sink, and a server that hangs. Silent: a private sound server with null sinks only.

  device.py     exit 0: all passed"""
import os, signal, sys, tempfile

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path[:0] = [HERE, os.path.join(HERE, "..", "e2e")]
from av import clip
from pwrig import Player, Server, driver, rate

failed = []


def check(ok, what, got):
    print(f"{'ok  ' if ok else 'FAIL'} {what} ({got})", flush=True)
    if not ok:
        failed.append(what)


def start(server, binary, media):
    """A player, paused, its stream seen on the null sink and nowhere else."""
    player = Player(server, binary, media)
    server.wait(lambda: server.playing_into() == {"silent"}, "the player is not on the silent sink; not unpausing")
    player.listen(0.5)
    player.say("resume")
    return player


def missing(events):
    return [e[2] for e in events if e[1] == "missing"]


def speed(binary, media):
    with Server() as server:
        server.add_sink("silent", ["FL", "FR"])
        player = start(server, binary, media)
        player.listen(1)

        def measure(label, seconds):
            r = rate(player.listen(seconds))
            check(0.9 < r < 1.1, f"{label}: media seconds per second", f"{r:.2f}")

        measure("playing", 4)
        player.say("pause")
        player.listen(3)
        player.say("resume")
        player.listen(0.5)
        measure("after pause", 4)
        player.say("seek 20")
        player.listen(1)
        measure("after seek", 4)
        check(not missing(player.seen), "sound never reported missing", missing(player.seen))
        check(server.playing_into() == {"silent"}, "still on the silent sink", server.playing_into())
        check(player.quit() < 2, "quits", "ok")


def no_sink(binary, media):
    with Server() as server:
        player = Player(server, binary, media)
        player.say("resume")
        events = player.listen(8)
        check(missing(events) == ["True"], "no sink: sound reported missing", missing(events))
        r = rate(events[len(events) // 2:])
        check(0.9 < r < 1.1, "no sink: playback goes on", f"{r:.2f}")
        check(player.quit() < 2, "no sink: quits", "ok")


def hung(binary, media):
    with Server() as server:
        server.add_sink("silent", ["FL", "FR"])
        player = start(server, binary, media)
        player.listen(2)
        server.server.send_signal(signal.SIGSTOP)
        events = player.listen(12)
        check(missing(events) == ["True"], "hung server: sound reported missing", missing(events))
        r = rate(events[-4:])
        check(0.9 < r < 1.1, "hung server: playback goes on", f"{r:.2f}")
        took = player.quit()
        check(took < 3, "hung server: quits", f"{took:.1f} s")


def main():
    binary = driver()
    with tempfile.TemporaryDirectory(prefix="lazyfin-device-") as tmp:
        media = os.path.join(tmp, "clip.mkv")
        clip(media, 90)
        for case in (speed, no_sink, hung):
            case(binary, media)
    print("FAILED: " + ", ".join(failed) if failed else "passed")
    return bool(failed)


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
    sys.exit(main())
