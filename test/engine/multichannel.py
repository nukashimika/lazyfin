#!/usr/bin/env python3
"""Which tone comes out of which speaker, through real SDL3 output, on null sinks of several shapes. Silent: a
private sound server with null sinks only. By audio. Exit 0: every speaker got what it should."""
import array, math, os, signal, subprocess, sys, tempfile

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
from pwrig import Player, Server, driver

SIX = ["FL", "FR", "FC", "LFE", "RL", "RR"]
HZ = [300, 500, 700, 90, 1100, 1300]  # in FFmpeg's 5.1 order: FL FR FC LFE BL BR
LEFT, RIGHT = {300, 700, 1100}, {500, 700, 1300}  # 5.1 folded down; the LFE is dropped


def make(path, tones, layout):
    exprs = "|".join(f"0.1*sin(2*PI*{f}*t)" for f in tones)
    subprocess.run(["ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", f"aevalsrc='{exprs}':s=48000:d=20:c={layout}",
                    "-c:a", "pcm_f32le", path], check=True)


def power(x, hz):
    k, a, b = 2 * math.cos(2 * math.pi * hz / 48000), 0.0, 0.0
    for v in x:
        a, b = v + k * a - b, a
    return math.sqrt(max(a * a + b * b - k * a * b, 0)) * 2 / len(x)


def play(binary, media, speakers, tmp):
    """The tones heard in each speaker of a sink with these speakers."""
    with Server() as server:
        server.add_sink("silent", speakers)
        player = Player(server, binary, media)
        server.wait(lambda: server.playing_into() == {"silent"}, "the player is not on the silent sink; not unpausing")
        path = os.path.join(tmp, "rec.wav")
        recorder = server.record("silent", speakers, path)
        player.say("resume")
        player.listen(4)
        recorder.send_signal(signal.SIGINT)
        recorder.wait(timeout=10)
        player.quit()
    data = array.array("f", subprocess.check_output(["ffmpeg", "-v", "error", "-i", path, "-f", "f32le", "-"]))
    heard = []
    for c in range(len(speakers)):
        x = data[c::len(speakers)]
        x = x[len(x) // 2 - 12000:len(x) // 2 + 12000]
        heard.append({f for f in HZ if len(x) and power(x, f) > 0.01})
    return heard


def main():
    binary, failed = driver(), []
    with tempfile.TemporaryDirectory(prefix="lazyfin-mc-") as tmp:
        six, two = os.path.join(tmp, "six.wav"), os.path.join(tmp, "two.wav")
        make(six, HZ, "5.1")
        make(two, HZ[:2], "stereo")
        for label, media, speakers, wanted in [
                ("5.1 on 5.1", six, SIX, [{f} for f in HZ]),
                ("stereo on 5.1", two, SIX, [{300}, {500}, set(), set(), set(), set()]),
                ("5.1 on stereo", six, SIX[:2], [LEFT, RIGHT]),
                ("5.1 on quad", six, ["FL", "FR", "RL", "RR"], [{300, 700}, {500, 700}, {1100}, {1300}])]:
            heard = play(binary, media, speakers, tmp)
            ok = heard == wanted
            print(f"{'ok  ' if ok else 'FAIL'} {label}", flush=True)
            if not ok:
                failed.append(label)
                for speaker, tones in zip(speakers, heard):
                    print(f"    {speaker:4} {sorted(tones)}")
    return bool(failed)


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
    sys.exit(main())
