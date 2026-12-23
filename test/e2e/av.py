#!/usr/bin/env python3
"""Audio/picture offset, measured from a screen and a sound server's monitor.

  av.py clip OUT.mkv          white flash and beep together, every 2 s
  av.py measure FILE          offset in a recording (positive: sound is late)
  av.py calibrate             check the rig itself against plain mpv
  av.py lazyfin               Lazyfin in the e2e rig: at start, after pause, seek and speed change
                              (MPV_ARGS=--audio-delay=0.3 must then fail)
  LAZYFIN_ENGINE=native av.py lazyfin
                              the same for the native engine (AUDIO_SHIFT=0.3, a clip with late sound, must fail)
                              DRIFT=1200: measure at start and again after that many seconds, nothing else

Sound only ever goes to a null sink that this script creates and removes."""

import json, os, re, signal, socket, statistics, subprocess, sys, tempfile, time

LIMIT_MS = 80
NAME = f"lazyfin-test-{os.getpid()}"  # per run: two runs must not see each other's streams


def ffmpeg(*args):
    run = subprocess.run(["ffmpeg", "-hide_banner", "-nostdin", "-y", *args], capture_output=True, text=True)
    if run.returncode:
        raise SystemExit("ffmpeg failed:\n" + run.stderr[-1500:])
    return run.stderr


def clip(out, seconds=300):
    on = "lt(mod(t+1,2),0.1)"
    ffmpeg("-f", "lavfi", "-i",
           f"color=black:size=1280x720:rate=30:duration={seconds},"
           f"drawbox=color=white:t=fill:enable='{on}'",
           "-f", "lavfi", "-i", f"aevalsrc='0.2*sin(2*PI*1000*t)*{on}':s=48000:d={seconds}",
           "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac", out)


def offsets(path):
    """Milliseconds from each flash to the nearest beep, and seconds between flashes."""
    with tempfile.NamedTemporaryFile("r") as luma:
        log = ffmpeg("-copyts", "-i", path,
                     "-vf", f"signalstats,metadata=print:key=lavfi.signalstats.YAVG:file={luma.name}",
                     "-af", "silencedetect=noise=-45dB:duration=0.2", "-f", "null", "-")
        text = luma.read()
    frames = [(float(t), float(y)) for t, y in
              re.findall(r"pts_time:([\d.]+)\s*\n.*YAVG=([\d.]+)", text)]
    low, high = min(y for _, y in frames), max(y for _, y in frames)
    if high - low < 50:
        raise SystemExit("no flashes in the recording")
    mid = (low + high) / 2
    flashes = [t for (_, a), (t, b) in zip(frames, frames[1:]) if a < mid <= b]
    beeps = [float(t) for t in re.findall(r"silence_end: ([\d.]+)", log)]
    near = [min(beeps, key=lambda b: abs(b - f), default=1e18) - f for f in flashes]
    apart = statistics.median(b - a for a, b in zip(flashes, flashes[1:])) if len(flashes) > 1 else 0
    return [1000 * d for d in near if abs(d) < 1], apart


def report(path, label="", speed=None):
    found, apart = offsets(path)
    # Flashes are 2 s of film apart, so their spacing shows the speed actually played.
    if speed and abs(apart - 2 / speed) > 0.1:
        raise SystemExit(f"{label}flashes {apart:.2f} s apart; not playing at {speed}x")
    if len(found) < 3:
        raise SystemExit(f"{label}only {len(found)} flash/beep pairs")
    median = statistics.median(found)
    print(f"{label}offset median {median:+.0f} ms, range {min(found):+.0f}..{max(found):+.0f}, "
          f"{sum(abs(d) >= LIMIT_MS for d in found)} of {len(found)} pairs over {LIMIT_MS} ms")
    print("    " + " ".join(f"{d:+.0f}" for d in found))
    return abs(median)


class NullSink:
    """Unload only after every player that uses it has exited: its streams would
    otherwise move to the speakers."""

    def __enter__(self):
        self.name = f"lazyfin_test_{os.getpid()}"
        self.module = subprocess.check_output(
            ["pactl", "load-module", "module-null-sink", f"sink_name={self.name}"], text=True).strip()
        return self

    def __exit__(self, *_):
        if self.players():
            print(f"a player is still on {self.name}; left loaded (module {self.module})", file=sys.stderr)
            return
        subprocess.run(["pactl", "unload-module", self.module], check=True)

    def mpv_args(self):
        return ["--no-config", "--ao=pulse", f"--audio-device=pulse/{self.name}",
                f"--audio-client-name={NAME}", "--audio-fallback-to-null=yes"]

    def native_env(self):
        """For the native engine, which takes the default device: name ours, and forbid any other. SDL3 ignores
        PULSE_SINK, so SDL is held to its PipeWire backend, whose streams take their properties from here."""
        return {"SDL_AUDIO_DRIVER": "pipewire", "PIPEWIRE_PROPS":
                f'{{ application.name = "{NAME}" target.object = "{self.name}" node.dont-fallback = true '
                "node.dont-reconnect = true node.dont-move = true }"}

    def strays(self):
        """Is a stream of Lazyfin's anywhere but here? Under either name, in case the override was lost."""
        mine = next(s["index"] for s in pactl_list("sinks") if s["name"] == self.name)
        return any(s["sink"] != mine for s in pactl_list("sink-inputs")
                   if s["properties"].get("application.name") in (NAME, "lazyfin"))

    def players(self):
        """The sink of each stream our players have open."""
        return [s["sink"] for s in pactl_list("sink-inputs") if s["properties"].get("application.name") == NAME]

    def holds_player(self):
        """Is our player's stream there, and on this sink and no other?"""
        mine = next(s["index"] for s in pactl_list("sinks") if s["name"] == self.name)
        ours = self.players()
        return bool(ours) and all(s == mine for s in ours)


def pactl_list(kind):
    return json.loads(subprocess.check_output(["pactl", "-f", "json", "list", kind]))


def capture(out, sink, display, size, seconds):
    # Both inputs stamp with the wall clock; -copyts keeps them comparable.
    ffmpeg("-copyts",
           "-t", str(seconds),
           "-f", "x11grab", "-framerate", "60", "-video_size", size, "-i", display,
           "-t", str(seconds),
           "-f", "pulse", "-i", f"{sink.name}.monitor",
           "-vf", "scale=64:36", "-fps_mode", "passthrough",
           "-c:v", "libx264", "-preset", "ultrafast", "-c:a", "pcm_s16le", out)


def play_and_record(media, sink, display, tmp, delay):
    ipc, out = os.path.join(tmp, "ipc"), os.path.join(tmp, "rec.mkv")
    env = {k: v for k, v in os.environ.items() if k != "WAYLAND_DISPLAY"}
    mpv = subprocess.Popen(
        ["mpv", *sink.mpv_args(), "--pause", "--no-terminal", "--vo=x11", "--fs",
         "--osd-level=0", "--no-osc", f"--audio-delay={delay}", f"--input-ipc-server={ipc}", media],
        env={**env, "DISPLAY": display})
    try:
        for _ in range(50):
            time.sleep(0.1)
            if os.path.exists(ipc) and sink.holds_player():
                break
        else:
            raise SystemExit("player is not on the null sink; not unpausing")
        with socket.socket(socket.AF_UNIX) as s:
            s.connect(ipc)
            s.sendall(b'{"command":["set_property","pause",false]}\n')
            capture(out, sink, display, "640x360", 12)
    finally:
        mpv.terminate()
        mpv.wait()
        if os.path.exists(ipc):
            os.remove(ipc)
    return out


def calibrate():
    with tempfile.TemporaryDirectory(prefix="lazyfin-av-") as tmp:
        media = os.path.join(tmp, "clip.mkv")
        clip(media, 30)
        report(media, "the clip itself: ")
        # A fixed number that nobody listens on. Never -displayfd: it can take over the
        # session's own socket (Hyprland holds :0 open without a matching lock).
        with open("/proc/net/unix") as sockets:
            taken = os.path.exists("/tmp/.X98-lock") or os.path.lexists("/tmp/.X11-unix/X98")
            if taken or "/tmp/.X11-unix/X98\n" in sockets.read():
                raise SystemExit("display :98 is in use")
        display = ":98"
        xvfb = subprocess.Popen(["Xvfb", display, "-screen", "0", "640x360x24"], stderr=subprocess.DEVNULL)
        try:
            time.sleep(1)
            if xvfb.poll() is not None:
                raise SystemExit("Xvfb did not start")
            with NullSink() as sink:
                for delay in (0, 0.3, -0.3):
                    report(play_and_record(media, sink, display, tmp, delay),
                           f"mpv, audio delayed {delay * 1000:+.0f} ms: ")
        finally:
            xvfb.terminate()
            xvfb.wait()


def told_sink(sink):
    """The running Lazyfin has the null sink in its environment: checked before anything can sound."""
    found = []
    for pid in filter(str.isdigit, os.listdir("/proc")):
        try:
            with open(f"/proc/{pid}/comm") as c, open(f"/proc/{pid}/environ", "rb") as e:
                if c.read().strip() == "lazyfin":
                    env = e.read().split(b"\0")
                    if b"LAZYFIN_E2E=1" in env:
                        wanted = [f"{k}={v}".encode() for k, v in sink.native_env().items()]
                        found.append(all(w in env for w in wanted) and b"LAZYFIN_ENGINE=native" in env)
        except OSError:
            pass
    return found == [True]


def lazyfin():
    native = os.environ.get("LAZYFIN_ENGINE") == "native"
    rig = os.path.join(os.path.dirname(os.path.abspath(__file__)), "e2e.sh")
    with tempfile.TemporaryDirectory(prefix="lazyfin-av-") as tmp:
        media = os.path.join(tmp, "clip.mkv")
        drift = int(os.environ.get("DRIFT", "0"))
        clip(media, 300 + drift)
        shift = float(os.environ.get("AUDIO_SHIFT", "0"))
        if shift:
            late = os.path.join(tmp, "late.mkv")
            ffmpeg("-i", media, "-itsoffset", str(shift), "-i", media, "-map", "0:v", "-map", "1:a", "-c", "copy", late)
            media = late
        with NullSink() as sink:
            env = {**os.environ, "E2E_VIDEO": media,
                   # The caller's own arguments first: the sink always wins.
                   "MPV_ARGS": " ".join([os.environ.get("MPV_ARGS", ""), *sink.mpv_args()])}
            if native:
                env.pop("LAZYFIN_AUDIO", None)
                env.update(sink.native_env())
            # A refused "up" has started nothing, and "down" would stop someone else's run.
            if subprocess.run([rig, "up"], env=env).returncode:
                raise SystemExit("the rig did not start")
            try:
                def key(name):
                    subprocess.run([rig, "key", name], env={**env, "DISPLAY": ":99"}, check=True)

                def measure(label, speed=1):
                    time.sleep(4)
                    out = os.path.join(tmp, "rec.mkv")
                    if sink.strays():
                        raise SystemExit("a stream left the null sink")
                    label = f"load {os.getloadavg()[0]:.1f}, {label}"
                    capture(out, sink, ":99", "1280x800", 16)
                    return report(out, label, speed)

                if native and not told_sink(sink):
                    raise SystemExit("Lazyfin was not told to use the null sink; not playing")
                key("Return")
                for _ in range(100):
                    if sink.strays():
                        raise SystemExit("a stream is not on the null sink")
                    if sink.holds_player():
                        break
                    time.sleep(0.1)
                else:
                    raise SystemExit("no player on the null sink")
                worst = [measure("at start: ")]
                if drift:
                    for _ in range(drift // 10):
                        time.sleep(10)
                        if sink.strays():
                            raise SystemExit("a stream left the null sink")
                    worst.append(measure(f"after {drift // 60} minutes: "))
                    return max(worst) >= LIMIT_MS
                key("space")
                time.sleep(3)
                key("space")
                worst.append(measure("after pause: "))
                key("bracketright")
                worst.append(measure("after seek: "))
                key("greater")
                key("greater")
                worst.append(measure("at 1.5x: ", 1.5))
                key("less")
                key("less")
                worst.append(measure("back at 1x: "))
            finally:
                subprocess.run([rig, "down"], env=env)
    return max(worst) >= LIMIT_MS


if __name__ == "__main__":
    # A terminated run must still stop its player and remove its sink.
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
    match sys.argv[1:]:
        case ["clip", out]:
            clip(out)
        case ["measure", path]:
            sys.exit(report(path) >= LIMIT_MS)
        case ["calibrate"]:
            calibrate()
        case ["lazyfin"]:
            sys.exit(lazyfin())
        case _:
            sys.exit(__doc__)
