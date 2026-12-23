"""A private PipeWire server with null sinks only, and the player that uses it. Nothing started here can reach the
real server or any sound hardware: own XDG_RUNTIME_DIR, and the session manager's hardware monitors are off.
By audio."""
import json, os, queue, shutil, signal, subprocess, tempfile, threading, time

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
CONF = """wireplumber.profiles = {
  main = { hardware.audio = disabled, hardware.bluetooth = disabled, hardware.video-capture = disabled }
}
"""


def driver():
    """The player (Player.hs). DRIVER=path skips the build."""
    if os.environ.get("DRIVER"):
        return os.environ["DRIVER"]
    args = ["--builddir=" + os.environ.get("BUILDDIR", "/tmp/lazyfin-playdriver"), "-ftest-driver"]
    env = {**os.environ, "CABAL_DIR": os.path.join(ROOT, ".cabal-home")}
    subprocess.run(["cabal", "build", "-v0", *args, "exe:lazyfin-playdriver"], cwd=ROOT, env=env, check=True)
    return subprocess.check_output(["cabal", "list-bin", "-v0", *args, "exe:lazyfin-playdriver"], cwd=ROOT, env=env,
                                   text=True).split()[-1]


class Server:
    def __enter__(self):
        self.dir = tempfile.mkdtemp(prefix="lazyfin-pw-", dir="/tmp")
        os.makedirs(os.path.join(self.dir, "wireplumber", "wireplumber.conf.d"))
        with open(os.path.join(self.dir, "wireplumber", "wireplumber.conf.d", "50-no-hardware.conf"), "w") as f:
            f.write(CONF)
        self.env = {k: v for k, v in os.environ.items() if not k.startswith(("PIPEWIRE", "PULSE", "SDL_"))}
        self.env.update(XDG_RUNTIME_DIR=self.dir, XDG_CONFIG_HOME=self.dir, XDG_STATE_HOME=self.dir,
                        XDG_CACHE_HOME=self.dir, DBUS_SESSION_BUS_ADDRESS="unix:path=/nonexistent",
                        SDL_AUDIO_DRIVER="pipewire")
        self.procs = []
        try:
            self.server = self.start("pipewire")
            self.wait(lambda: os.path.exists(os.path.join(self.dir, "pipewire-0")), "no private server")
            self.start("wireplumber")
            self.wait(lambda: any(o["type"].endswith("Metadata") for o in self.dump()), "no session manager")
            self.check()
        except BaseException:
            self.__exit__()
            raise
        return self

    def __exit__(self, *_):
        for p in reversed(self.procs):
            if p.poll() is None:
                p.send_signal(signal.SIGCONT)
                p.kill()
                p.wait()
        shutil.rmtree(self.dir, ignore_errors=True)

    def start(self, *argv, **kw):
        kw.setdefault("stdout", subprocess.DEVNULL)
        kw.setdefault("stderr", subprocess.DEVNULL)
        p = subprocess.Popen(argv, env=self.env, **kw)
        self.procs.append(p)
        return p

    def wait(self, what, message, seconds=8):
        end = time.time() + seconds
        while time.time() < end:
            try:
                if what():
                    return
            except (subprocess.CalledProcessError, ValueError):
                pass
            time.sleep(0.1)
        raise SystemExit(message)

    def dump(self):
        return json.loads(subprocess.check_output(["pw-dump"], env=self.env, timeout=5, stderr=subprocess.DEVNULL))

    def nodes(self):
        return {o["id"]: o["info"]["props"] for o in self.dump() if o["type"].endswith("Node")}

    def check(self):
        names = [p.get("node.name", "") for p in self.nodes().values()]
        if any(n.startswith(("alsa", "bluez", "v4l2")) for n in names):
            raise SystemExit(f"hardware in the private server: {names}")

    def add_sink(self, name, positions):
        props = (f"{{ factory.name=support.null-audio-sink node.name={name} node.description={name} "
                 f"media.class=Audio/Sink object.linger=true audio.position=[{' '.join(positions)}] }}")
        subprocess.run(["pw-cli", "create-node", "adapter", props], env=self.env, check=True,
                       stdout=subprocess.DEVNULL, timeout=5)
        self.wait(lambda: name in [p.get("node.name") for p in self.nodes().values()], f"no sink {name}")
        time.sleep(0.5)

    def remove_sink(self, name):
        subprocess.run(["pw-cli", "destroy", name], env=self.env, check=True, stdout=subprocess.DEVNULL, timeout=5)

    def playing_into(self):
        """The sinks the player's streams are linked to."""
        dump = self.dump()
        nodes = {o["id"]: o["info"]["props"] for o in dump if o["type"].endswith("Node")}
        return {nodes[o["info"]["input-node-id"]].get("node.name") for o in dump if o["type"].endswith("Link")
                and nodes[o["info"]["output-node-id"]].get("media.class") == "Stream/Output/Audio"}

    def record(self, sink, channels, path):
        return self.start("pw-record", "--target", sink, "-P", "{ stream.capture.sink=true }", "--format", "f32",
                          "--rate", "48000", "--channels", str(len(channels)), "--channel-map", ",".join(channels), path)


class Player:
    def __init__(self, server, binary, media):
        self.p = server.start(binary, media, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
        self.lines, self.seen = queue.Queue(), []
        threading.Thread(target=lambda: [self.lines.put(l.split()) for l in self.p.stdout], daemon=True).start()

    def say(self, command):
        self.p.stdin.write(command + "\n")
        self.p.stdin.flush()

    def listen(self, seconds):
        """The events of the next `seconds`."""
        end, got = time.time() + seconds, []
        while (left := end - time.time()) > 0:
            try:
                got.append(self.lines.get(timeout=left))
            except queue.Empty:
                break
        self.seen += got
        return got

    def quit(self):
        """Seconds until it has gone."""
        start = time.time()
        self.say("quit")
        self.p.wait(timeout=10)
        return time.time() - start


def rate(events):
    """Seconds of media per second, from the status events."""
    at = [(float(e[0]), float(e[2])) for e in events if e[1] == "status" and e[3] == "False"]
    return (at[-1][1] - at[0][1]) / (at[-1][0] - at[0][0]) if len(at) > 1 else 0.0
