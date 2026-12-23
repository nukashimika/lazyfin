#!/usr/bin/env python3
"""Which tone comes out of which speaker, on null sinks of several shapes. Silent: null sinks only.
By audio. Exit 0: every speaker got what it should. BUILD=DIR as for audio_test.py."""
import array, math, os, subprocess, sys
sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path[:0] = [HERE, os.path.join(HERE, "..", "e2e")]
import audio_test
BIN, WORK = audio_test.build(), audio_test.BUILD
NAME = f"lazyfin-audio-mc-{os.getpid()}"
failed = []
SPEAKERS = ["front-left", "front-right", "front-center", "lfe", "rear-left", "rear-right"]
HZ = [300, 500, 700, 90, 1100, 1300]           # in FFmpeg's 5.1 order: FL FR FC LFE BL BR
def run(*a): return subprocess.check_output(a, text=True)
def make(path, exprs, layout):
    run("ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i",
        f"aevalsrc='{'|'.join(exprs)}':s=48000:d=8:c={layout}", "-c:a", "pcm_f32le", path)
six = os.path.join(WORK, "six.wav"); two = os.path.join(WORK, "two.wav")
make(six, [f"0.1*sin(2*PI*{f}*t)" for f in HZ], "5.1")
make(two, [f"0.1*sin(2*PI*{f}*t)" for f in HZ[:2]], "stereo")

def power(x, hz):
    k, a, b = 2*math.cos(2*math.pi*hz/48000), 0.0, 0.0
    for v in x: a, b = v + k*a - b, a
    return math.sqrt(max(a*a+b*b-k*a*b, 0))*2/len(x)

def play(media, channel_map, speed=None):
    name = f"lazyfin_mc_{os.getpid()}"
    n = len(channel_map)
    module = run("pactl", "load-module", "module-null-sink", f"sink_name={name}",
                 f"channels={n}", "channel_map=" + ",".join(channel_map)).strip()
    env = {**os.environ, "PULSE_SINK": name, "PULSE_PROP_OVERRIDE":
           f"application.name={NAME} node.dont-fallback=true node.dont-move=true"}
    p = subprocess.Popen([BIN, "device", media], env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
    try:
        ready = p.stdout.readline().strip()
        import json
        sinks = {s["index"]: s["name"] for s in json.loads(run("pactl", "-f", "json", "list", "sinks"))}
        ours = [s for s in json.loads(run("pactl", "-f", "json", "list", "sink-inputs"))
                if s["properties"].get("application.name") == NAME]
        if ready != "ready" or len(ours) != 1 or sinks[ours[0]["sink"]] != name:
            raise SystemExit(f"not on the null sink ({ready}, {len(ours)} streams)")
        stream = ours[0]["channel_map"]
        raw = os.path.join(WORK, "rec.f32")
        rec = subprocess.Popen(["ffmpeg", "-v", "error", "-nostdin", "-y", "-f", "pulse", "-channels", str(n),
                                "-channel_layout", {2: "stereo", 6: "5.1"}[n], "-i", f"{name}.monitor",
                                "-t", "3", "-f", "f32le", raw])
        p.stdin.write("go\n"); p.stdin.flush()
        rec.wait(timeout=20); p.communicate(timeout=20)
        data = array.array("f", open(raw, "rb").read())
        out = []
        for c in range(n):
            x = data[c::n][48000:96000]
            found = {f: round(power(x, f), 3) for f in HZ}
            out.append({f: v for f, v in found.items() if v > 0.01})
        return stream, out
    finally:
        if p.poll() is None: p.kill(); p.wait()
        run("pactl", "unload-module", module)

left, right = {300, 700, 1100}, {500, 700, 1300}  # 5.1 folded down; the LFE is dropped
for label, media, cmap, stream_wanted, wanted in [
        ("5.1 on 5.1", six, SPEAKERS, SPEAKERS, [{f} for f in HZ]),
        ("stereo on 5.1", two, SPEAKERS, SPEAKERS, [{300}, {500}, set(), set(), set(), set()]),
        ("5.1 on stereo", six, SPEAKERS[:2], SPEAKERS[:2], [left, right]),
        ("5.1 on 6 aux", six, [f"aux{i}" for i in range(6)], SPEAKERS[:2], None)]:
    stream, out = play(media, cmap)
    ok = stream == ",".join(stream_wanted) and (wanted is None or [set(t) for t in out] == wanted)
    print(f"{'ok  ' if ok else 'FAIL'} {label}: stream = {stream}")
    if not ok:
        failed.append(label)
        for speaker, tones in zip(cmap, out):
            print(f"    {speaker:12} {tones}")
sys.exit(bool(failed))
