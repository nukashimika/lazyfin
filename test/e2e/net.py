#!/usr/bin/env python3
"""N62: the app against a server that fails. Silent and headless: the app runs in a pseudo-terminal that answers
the graphics query, with LAZYFIN_AUDIO=null (no sound server is opened) and a configuration of its own.

  net.py BINARY WORKDIR [SCENARIO...]

The fake server is in this process, on a free loopback port. Each scenario prints what the screen said and what
the server was told; judging is left to the reader, except that a hung or dead app is reported."""
import fcntl, json, os, pty, re, select, shutil, signal, socket, struct, subprocess, sys, termios, threading, time
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
TOKEN = "fixture-not-a-secret"
ROWS, COLS = 36, 120


def fixture(name):
    with open(os.path.join(ROOT, "fixtures", name), "rb") as f:
        return f.read()


MOVIE = {"Id": "4" * 32, "Name": "Test Film", "Type": "Movie", "ProductionYear": 2026, "RunTimeTicks": 3000000000,
         "UserData": {"PlaybackPositionTicks": 300000000, "Played": False, "IsFavorite": False, "PlayCount": 0,
                      "Key": "k", "ItemId": "4"}}


class Fake:
    """faults: {"media"|"info"|"report"|"all": "500"|"hang"|"close"|"stall"|"freeze"};
    for media, stall sends 512 KiB of each request and then nothing; freeze sends no further byte at all."""

    def __init__(self, media):
        self.media, self.faults, self.log, self.conns = media, {}, [], set()
        self.t0 = time.time()
        self.release = threading.Event()
        self.port = 0
        self.server = None
        self.up()

    def note(self, text):
        self.log.append(f"{time.time() - self.t0:6.1f} {text}")

    def up(self):
        fake = self

        class H(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, *_):
                pass

            def setup(self):
                super().setup()
                fake.conns.add(self.connection)

            def reply(self, code, body=b""):
                self.send_response(code)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def go(self):
                body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
                p = self.path.split("?")[0]
                kind = ("media" if p.startswith("/Videos/") else "info" if p.endswith("/PlaybackInfo")
                        else "report" if "/Sessions/Playing" in p else "other")
                fault = fake.faults.get(kind) or fake.faults.get("all")
                if kind == "report":
                    j = json.loads(body)
                    fake.note(f"{p.removeprefix('/Sessions/')} at={(j.get('PositionTicks') or 0) / 1e7:.1f}"
                              f"{' Failed' if j.get('Failed') else ''}{f' [{fault}]' if fault else ''}")
                elif kind in ("media", "info"):
                    fake.note(f"GET {kind} {self.headers.get('Range') or ''}{f' [{fault}]' if fault else ''}")
                if fault == "500":
                    return self.reply(500)
                if fault == "close":
                    self.close_connection = True
                    return
                if fault == "hang":
                    fake.release.wait(120)
                    self.close_connection = True
                    return
                if kind == "media":
                    return self.video(fault)
                table = {"/System/Info/Public": b'{"Version":"10.11.0","ServerName":"fake","Id":"f"}',
                         "/Users/Me": fixture("user.json"), "/UserViews": fixture("userviews.json"),
                         "/UserItems/Resume": json.dumps({"Items": [MOVIE], "TotalRecordCount": 1}).encode(),
                         "/Items/Latest": b"[]"}
                if p in table:
                    return self.reply(200, table[p])
                if kind == "info":
                    info = json.loads(fixture("playbackinfo.json"))
                    for m in info["MediaSources"]:
                        m["MediaStreams"] = [{"Type": "Video", "Index": 0, "IsExternal": False},
                                             {"Type": "Audio", "Index": 1, "IsExternal": False}]
                    return self.reply(200, json.dumps(info).encode())
                if p == "/Items/" + MOVIE["Id"]:
                    return self.reply(200, json.dumps(MOVIE).encode())
                if p.endswith(("LocalTrailers", "SpecialFeatures")):
                    return self.reply(200, b"[]")
                if "/Images/" in p:
                    return self.reply(404)
                if self.command != "GET":
                    return self.reply(204)
                return self.reply(200, b'{"Items":[],"TotalRecordCount":0}')

            def video(self, fault):
                size = os.path.getsize(fake.media)
                m = re.match(r"bytes=(\d+)-(\d*)", self.headers.get("Range") or "")
                a = int(m[1]) if m else 0
                self.send_response(206 if m else 200)
                self.send_header("Content-Length", str(size - a))
                self.send_header("Accept-Ranges", "bytes")
                if m:
                    self.send_header("Content-Range", f"bytes {a}-{size - 1}/{size}")
                self.end_headers()
                sent = 0
                try:
                    with open(fake.media, "rb") as f:
                        f.seek(a)
                        while chunk := f.read(1 << 16):
                            mode = fault or fake.faults.get("media")
                            if mode == "freeze" or (mode == "stall" and sent >= 1 << 19):
                                self.wfile.flush()
                                fake.release.wait(300)
                                break
                            self.wfile.write(chunk)
                            sent += len(chunk)
                except OSError:
                    pass
                self.close_connection = True

            do_GET = do_POST = do_DELETE = go

        class Server(ThreadingHTTPServer):
            daemon_threads = True
            allow_reuse_address = True

            def handle_error(self, *_):
                pass

        self.server = Server(("127.0.0.1", self.port), H)
        self.port = self.server.server_port
        threading.Thread(target=self.server.serve_forever, args=(0.05,), daemon=True).start()

    def down(self):
        """The whole server goes: nothing listens and every connection is cut."""
        self.note("-- server gone --")
        self.server.shutdown()
        self.server.server_close()
        self.cut()
        self.server = None

    def cut(self):
        for c in list(self.conns):
            try:
                c.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
        self.conns.clear()


class App:
    """The app in a pseudo-terminal, and just enough of a screen to read it back."""

    def __init__(self, binary, work, port):
        cfg = os.path.join(work, "cfg")
        shutil.rmtree(cfg, ignore_errors=True)
        os.makedirs(os.path.join(cfg, "lazyfin"), mode=0o700)
        with open(os.path.join(cfg, "lazyfin", "session.json"), "w") as f:
            json.dump({"server": f"http://127.0.0.1:{port}", "userName": "nobody", "token": TOKEN}, f)
        env = {k: v for k, v in os.environ.items()
               if not k.startswith(("PIPEWIRE", "PULSE", "SDL_", "LAZYFIN", "SSH_", "KITTY", "TERM"))}
        env.update(TERM="xterm-256color", TERM_PROGRAM="ghostty", XDG_CONFIG_HOME=cfg, XDG_CACHE_HOME=os.path.join(work, "cache"),
                   LAZYFIN_ENGINE="native", LAZYFIN_AUDIO="null", SDL_AUDIO_DRIVER="dummy",
                   PULSE_SERVER="unix:/nonexistent", PIPEWIRE_REMOTE="nonexistent")
        self.screen = [[" "] * COLS for _ in range(ROWS)]
        self.at = [0, 0]
        self.pending = b""
        self.answered = False
        self.raw = b""
        master, slave = pty.openpty()
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", ROWS, COLS, COLS * 8, ROWS * 16))
        self.err = open(os.path.join(work, "app.err"), "wb")
        self.p = subprocess.Popen([binary], stdin=slave, stdout=slave, stderr=self.err, env=env,
                                  start_new_session=True,
                                  preexec_fn=lambda: fcntl.ioctl(0, termios.TIOCSCTTY, 0))
        os.close(slave)
        self.fd = master
        self.lock = threading.Lock()
        threading.Thread(target=self.read, daemon=True).start()

    def read(self):
        while True:
            try:
                data = os.read(self.fd, 1 << 16)
            except OSError:
                return
            if not data:
                return
            with self.lock:
                if len(self.raw) < 1 << 16:
                    self.raw += data
                self.feed(self.pending + data)
            if not self.answered and b"\x1b[16t" in self.raw:
                self.answered = True
                os.write(self.fd, b"\x1b_Gi=31;OK\x1b\\\x1b[6;16;8t\x1b[?62c")

    def feed(self, data):
        token = re.compile(rb"\x1b\[([0-?]*)[ -/]*([@-~])|\x1b[_\]P].*?(?:\x1b\\|\x07)|\x1b[()].|\x1b[^\[_\]P()]"
                           rb"|([^\x1b\x00-\x1f]+)|[\x00-\x1f]", re.S)
        i = 0
        while i < len(data):
            m = token.match(data, i)
            if not m or (m[0] == b"\x1b" and len(data) - i < 4096):
                break  # an unfinished sequence waits for the rest
            i = m.end()
            if m[2]:
                nums = [int(x) if x.isdigit() else 0 for x in m[1].split(b";")]
                if m[2] in b"Hf":
                    self.at = [(nums[0] or 1) - 1, (nums[1] if len(nums) > 1 and nums[1] else 1) - 1]
                elif m[2] == b"J" and nums[0] == 2:
                    self.screen = [[" "] * COLS for _ in range(ROWS)]
                elif m[2] == b"K":
                    if self.at[0] < ROWS:
                        self.screen[self.at[0]][self.at[1]:] = [" "] * max(0, COLS - self.at[1])
                elif m[2] == b"C":
                    self.at[1] += nums[0] or 1
                elif m[2] == b"G":
                    self.at[1] = (nums[0] or 1) - 1
                elif m[2] == b"X":
                    r, c = self.at
                    if r < ROWS:
                        self.screen[r][c:c + nums[0]] = [" "] * len(self.screen[r][c:c + nums[0]])
            elif m[3]:
                for ch in m[3].decode("utf-8", "replace"):
                    r, c = self.at
                    if r < ROWS and c < COLS:
                        self.screen[r][c] = ch
                    self.at[1] += 1
        self.pending = data[i:]

    def text(self):
        with self.lock:
            return "\n".join("".join(r).rstrip() for r in self.screen)

    def lines(self):
        """The screen's non-blank lines, squeezed."""
        return [re.sub(r"\s{2,}", "  ", l.strip()) for l in self.text().split("\n") if l.strip()]

    def key(self, k):
        os.write(self.fd, k.encode())

    def until(self, pattern, seconds):
        """Seconds until the screen matches, or None."""
        start = time.time()
        while time.time() - start < seconds:
            if re.search(pattern, self.text()):
                return time.time() - start
            if self.p.poll() is not None:
                return None
            time.sleep(0.1)
        return None

    def close(self):
        """Seconds from q (twice, to leave the player) to exit; None: had to be killed."""
        start = time.time()
        for _ in range(3):
            if self.p.poll() is not None:
                break
            self.key("q")
            try:
                self.p.wait(1.5 if _ == 0 else 8)
            except subprocess.TimeoutExpired:
                pass
        took = time.time() - start if self.p.poll() is not None else None
        if took is None:
            self.p.kill()
            self.p.wait()
        self.err.close()
        return took


def show(app, label, bottom=8):
    print(f"  [{label}]")
    for line in app.lines()[-bottom:]:
        print("    | " + line[:110])


def playing(fake, app, seconds=20):
    app.key("\r")
    start = time.time()
    while time.time() - start < seconds:
        if any("Playing " in l or l.split()[1] == "Playing" for l in fake.log):
            return True
        time.sleep(0.1)
    return False


FAILED = r"(?i)failed|error|cannot|unreachable|timed out|ended early|refused"


def watch(app, seconds, label):
    took = app.until(FAILED, seconds)
    print(f"  {label}: " + (f"message after {took:.1f} s" if took is not None else f"no message in {seconds} s"))


def start_down(f, app_of):
    f.down()
    app = app_of()
    watch(app, 40, "launch with the server gone")
    show(app, "screen", 12)
    return app


def play_down(f, app_of, kind="down"):
    app = app_of()
    print("  home:", app.until("Test Film", 15))
    if kind == "down":
        f.down()
    else:
        f.faults["info"] = kind
    app.key("\r")
    watch(app, 45, f"Play with PlaybackInfo {kind}")
    show(app, "screen")
    return app


def media_fault(f, app_of, fault):
    app = app_of()
    app.until("Test Film", 15)
    f.faults["media"] = fault
    app.key("\r")
    watch(app, 50, f"Play with media {fault}")
    show(app, "screen")
    return app


def started(f, app_of, warm=14):
    app = app_of()
    app.until("Test Film", 15)
    if not playing(f, app):
        print("  playback did not start")
    time.sleep(warm)
    show(app, "playing", 3)
    return app


def mid_gone(f, app_of):
    app = started(f, app_of)
    f.down()
    watch(app, 60, "server gone mid-play")
    show(app, "screen")
    f.up()
    f.note("-- server back --")
    time.sleep(12)
    return app


def mid_media(f, app_of, fault):
    app = started(f, app_of)
    f.faults["media"] = fault
    f.note(f"-- media now {fault}, connections cut --")
    f.cut()
    watch(app, int(os.environ.get("WAIT", "60")), f"media {fault} mid-play")
    show(app, "screen")
    return app


def seek_fault(f, app_of, how, keys="]"):
    app = started(f, app_of)
    if how == "gone":
        f.down()
    else:
        f.faults["media"] = how
        f.cut() if how != "stall" else None
    app.key(keys)
    f.note(f"-- seek, media {how} --")
    watch(app, 60, f"seek with media {how}")
    show(app, "screen")
    if how == "gone":
        f.up()
        f.note("-- server back --")
    time.sleep(3)
    return app


def stall_quit(f, app_of):
    app = started(f, app_of)
    f.faults["media"] = "stall"
    app.key("]" * 5)
    f.note("-- seek into a stall --")
    time.sleep(6)
    show(app, "stalled", 4)
    t = time.time()
    app.key("s")
    took = app.until(r"Test Film[\s\S]*(Continue|Movies)|Continue[\s\S]*Test Film", 15)
    print(f"  stop while stalled: {'library after %.1f s' % (time.time() - t) if took is not None else 'no library in 15 s'}")
    show(app, "screen")
    return app


def report_fault(f, app_of, fault):
    app = app_of()
    app.until("Test Film", 15)
    f.faults["report"] = fault
    app.key("\r")
    time.sleep(16)
    show(app, f"playing, reports {fault}", 3)
    t = time.time()
    app.key("s")
    time.sleep(1)
    app.until("Continue", 15)
    print(f"  stop with reports {fault}: {time.time() - t:.1f} s to the library")
    show(app, "screen")
    return app


def quit_report_hang(f, app_of):
    app = started(f, app_of, warm=6)
    f.faults["report"] = "hang"
    return app


def gone_then_stop(f, app_of):
    app = started(f, app_of)
    f.down()
    time.sleep(0.5)
    t = time.time()
    app.key("s")
    app.until("Continue", 30)
    print(f"  stop just after the server went: {time.time() - t:.1f} s")
    time.sleep(3)
    show(app, "screen")
    return app


def position(app):
    found = re.findall(r"\d+:\d\d(?= / )", app.text())
    return found[-1] if found else None


def n45_ends(f, app_of, how):
    """N45: a stalled stream ends as Failed within 60 s, resume point kept."""
    if how == "mid" or how == "seek":
        app = started(f, app_of)
    else:
        app = app_of()
        app.until("Test Film", 15)
    before = position(app)
    f.faults["media"] = "stall" if how == "trickle" else "freeze"
    f.note(f"-- stall ({how}); screen position {before} --")
    start = time.time()
    if how == "seek":
        app.key("]")
    elif how != "mid":
        app.key("\r")
    took = app.until(FAILED, 60)
    print(f"  {how}: " + (f"failed after {time.time() - start:.1f} s" if took is not None
                          else f"NOT failed within 60 s; screen position {position(app)}"))
    show(app, "screen", 3)
    if took is None:
        app.key("s")
        time.sleep(2)
    return app


def n45_quit(f, app_of, how, means):
    """N45: quitting while the connection is stalled or dropped takes under 2 s."""
    if how == "opening":
        app = app_of()
        app.until("Test Film", 15)
        f.faults["media"] = "freeze"
        app.key("\r")
        time.sleep(3)
    else:
        app = started(f, app_of, warm=6)
        if how in ("mid", "seek"):
            f.faults["media"] = "freeze"
            if how == "seek":
                app.key("]")
            time.sleep(12)  # past what was already buffered
        elif how == "dropped":
            f.faults["media"] = "close"
            f.cut()
            time.sleep(12)
        else:
            f.down()
            time.sleep(12)
    f.note(f"-- quit ({means}) while {how} --")
    start = time.time()
    if means == "SIGTERM":
        app.p.send_signal(signal.SIGTERM)
    while app.p.poll() is None and time.time() - start < 15:
        if means == "q":
            app.key("q")
        time.sleep(0.25)
    print(f"  {how}, {means}: " + (f"gone after {time.time() - start:.2f} s, exit {app.p.returncode}"
                                   if app.p.poll() is not None else "STILL RUNNING after 15 s"))
    return app


SCENARIOS = {
    "start-down": start_down,
    "play-down": play_down,
    "play-info-500": lambda f, a: play_down(f, a, "500"),
    "play-info-hang": lambda f, a: play_down(f, a, "hang"),
    "start-media-500": lambda f, a: media_fault(f, a, "500"),
    "start-media-close": lambda f, a: media_fault(f, a, "close"),
    "start-media-hang": lambda f, a: media_fault(f, a, "hang"),
    "start-media-stall": lambda f, a: media_fault(f, a, "stall"),
    "mid-gone": mid_gone,
    "mid-media-500": lambda f, a: mid_media(f, a, "500"),
    "mid-media-hang": lambda f, a: mid_media(f, a, "hang"),
    "seek-gone": lambda f, a: seek_fault(f, a, "gone"),
    "seek-500": lambda f, a: seek_fault(f, a, "500", "]]]"),
    "seek-hang": lambda f, a: seek_fault(f, a, "hang", "]]]"),
    "stall-stop": stall_quit,
    "report-500": lambda f, a: report_fault(f, a, "500"),
    "report-hang": lambda f, a: report_fault(f, a, "hang"),
    "report-close": lambda f, a: report_fault(f, a, "close"),
    "quit-report-hang": quit_report_hang,
    "gone-then-stop": gone_then_stop,
    **{f"n45-end-{how}": lambda f, a, how=how: n45_ends(f, a, how) for how in ("start", "trickle", "mid", "seek")},
    **{f"n45-quit-{how}-{means}": lambda f, a, how=how, means=means: n45_quit(f, a, how, means)
       for how in ("opening", "mid", "seek", "dropped", "gone") for means in ("q", "SIGTERM")},
}


def media(work):
    path = os.path.join(work, "net.mkv")
    if not os.path.exists(path):
        subprocess.run(["ffmpeg", "-loglevel", "error", "-nostdin", "-f", "lavfi", "-i",
                        "testsrc2=size=640x360:rate=30:duration=300", "-f", "lavfi", "-i",
                        "sine=frequency=220:duration=300", "-vf", "noise=alls=20:allf=t", "-c:v", "libx264",
                        "-preset", "ultrafast", "-b:v", "4M", "-g", "60", "-threads", "4", "-c:a", "aac", path],
                       check=True)
    return path


def main(binary, work, names):
    os.makedirs(work, exist_ok=True)
    clip = media(work)
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
    for name in names or SCENARIOS:
        print(f"== {name}", flush=True)
        fake = Fake(clip)
        apps = []

        def app_of():
            apps.append(App(binary, work, fake.port))
            return apps[-1]

        try:
            SCENARIOS[name](fake, app_of)
            for app in apps:
                alive = app.p.poll() is None
                took = app.close()
                print(f"  app alive at the end: {alive}; quit: {'%.1f s' % took if took is not None else 'HUNG, killed'};"
                      f" exit {app.p.returncode}")
        finally:
            for app in apps:
                if app.p.poll() is None:
                    app.p.kill()
                    app.p.wait()
            fake.release.set()
            if fake.server:
                fake.down()
        print("  server saw:")
        for line in fake.log:
            if "server gone" not in line or line is not fake.log[-1]:
                print("    " + line)
        sys.stdout.flush()


if __name__ == "__main__":
    if len(sys.argv) < 3:
        sys.exit(__doc__)
    main(os.path.abspath(sys.argv[1]), os.path.abspath(sys.argv[2]), sys.argv[3:])
