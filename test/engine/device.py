#!/usr/bin/env python3
"""Playback.Audio on real SDL3 output, which the null output cannot show: speed through play, pause and seek,
a server with no sink, a sink that comes
and goes, and a server that restarts or hangs. Silent: a private sound server with null sinks only.

  device.py     exit 0: all passed"""
import os, signal, sys, tempfile, time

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


def back(server, player, what, seconds=8):
    """After the sink `silent` is there: the warning goes, sound is on it, media keeps pace."""
    events = player.listen(seconds)
    check(missing(events) == ["False"], f"{what}: warning cleared", missing(events))
    check(server.playing_into() == {"silent"}, f"{what}: playing into the sink", server.playing_into())
    r = rate(events[len(events) // 2:])
    check(0.9 < r < 1.1, f"{what}: media seconds per second", f"{r:.2f}")


def late_sink(binary, media):
    with Server() as server:
        player = Player(server, binary, media)
        player.say("resume")
        player.listen(4)
        server.add_sink("silent", ["FL", "FR"])
        back(server, player, "sink plugged in late")
        check(player.quit() < 2, "sink plugged in late: quits", "ok")


def unplugged(binary, media):
    with Server() as server:
        server.add_sink("silent", ["FL", "FR"])
        player = start(server, binary, media)
        player.listen(2)
        server.remove_sink("silent")
        events = player.listen(4)
        check(missing(events) == ["True"], "unplugged: sound reported missing", missing(events))
        r = rate(events[len(events) // 2:])
        check(0.9 < r < 1.1, "unplugged: playback goes on", f"{r:.2f}")
        server.add_sink("silent", ["FL", "FR"])
        back(server, player, "plugged back")
        check(player.quit() < 2, "plugged back: quits", "ok")


def flapping(binary, media):
    """Unplugged and straight back, again and again: SDL 3.4.20 loses the stream in such a move."""
    with Server() as server:
        server.add_sink("silent", ["FL", "FR"])
        player = start(server, binary, media)
        player.listen(2)
        for n, gap in enumerate((0.3, 0.3, 0.3, 3, 3), 1):
            server.remove_sink("silent")
            player.listen(gap)
            server.add_sink("silent", ["FL", "FR"])
            events = player.listen(3)
            r = rate(events[-4:])
            check(server.playing_into() == {"silent"} and 0.9 < r < 1.1,
                  f"replug {n} after {gap} s: playing on the sink at speed", f"{server.playing_into()} {r:.2f}")
        check(missing(player.seen)[-1:] != ["True"], "replugs: no warning left", missing(player.seen))
        check(player.quit() < 2, "replugs: quits", "ok")


def restarted(binary, media):
    with Server() as server:
        server.add_sink("silent", ["FL", "FR"])
        player = start(server, binary, media)
        player.listen(2)
        server.server.kill()
        server.server.wait()
        time.sleep(1)
        server.server = server.start("pipewire")
        time.sleep(0.5)
        server.start("wireplumber")
        time.sleep(1)
        server.check()
        server.add_sink("silent", ["FL", "FR"])
        events = player.listen(16)
        check(missing(events) == ["True", "False"], "server restarted: warned, then cleared", missing(events))
        check(server.playing_into() == {"silent"}, "server restarted: playing into the sink", server.playing_into())
        r = rate(events[-6:])
        check(0.9 < r < 1.1, "server restarted: media seconds per second", f"{r:.2f}")
        check(player.quit() < 2, "server restarted: quits", "ok")


def main():
    binary = driver()
    with tempfile.TemporaryDirectory(prefix="lazyfin-device-") as tmp:
        media = os.path.join(tmp, "clip.mkv")
        clip(media, 90)
        for case in (speed, no_sink, late_sink, unplugged, flapping, restarted, hung):
            case(binary, media)
    print("FAILED: " + ", ".join(failed) if failed else "passed")
    return bool(failed)


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
    sys.exit(main())
