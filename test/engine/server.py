#!/usr/bin/env python3
"""Serves fixtures over HTTP like a Jellyfin that wants its auth header.

  server.py DIR [--port N] [--drop-after BYTES] [--drops K] [--stall-after BYTES] [--rate BYTES]

Prints "PORT OTHERPORT". The required header is $FIXTURE_AUTH ("Name: value"), default below;
never a real token. stderr logs one line per request: path, range, auth=ok|missing|wrong.
  --drop-after   close the connection after that many body bytes, for the first K requests (default 1)
  --rate         send that many bytes a second (a link slower than the media)
  --stall-after  send that many bytes, then nothing (tests cancellation and timeouts)
  /redirect/F    302 to F on OTHERPORT, a different origin that logs what reaches it: the token must not
  --self-test    check the above and exit
"""
import argparse, os, re, sys, tempfile, threading, time, urllib.error, urllib.request
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler

DEFAULT_AUTH = 'Authorization: MediaBrowser Token="fixture-not-a-secret"'


def serve(root, port=0, drop_after=None, drops=1, stall_after=None, auth=DEFAULT_AUTH, log=None, rate=None):
    """Returns (server, other_origin, lines); both run on daemon threads."""
    name, value = auth.split(": ", 1)
    lines, left, lock = [], [drops], threading.Lock()

    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"
        other = False

        def log_message(self, *_):
            pass

        def empty(self, code, **headers):
            self.send_response(code)
            for k, v in headers.items():
                self.send_header(k, v)
            self.send_header("Content-Length", "0")
            self.end_headers()

        def do_GET(self):
            got = self.headers.get(name)
            state = "ok" if got == value else "missing" if got is None else "wrong"
            line = f"{'other ' if self.other else ''}{self.path} range={self.headers.get('Range')} auth={state}"
            lines.append(line)
            if log:
                print(line, file=log, flush=True)
            path = self.path.split("?")[0].lstrip("/")
            if not self.other and state != "ok":
                return self.empty(401)
            if not self.other and path.startswith("redirect/"):
                target = f"http://127.0.0.1:{other.server_port}/{path[len('redirect/'):]}"
                return self.empty(302, Location=target)
            file = os.path.realpath(os.path.join(root, path))
            if not file.startswith(os.path.realpath(root) + os.sep) or not os.path.isfile(file):
                return self.empty(404)
            size = os.path.getsize(file)
            m = re.match(r"bytes=(\d+)-(\d*)", self.headers.get("Range") or "")
            a = int(m[1]) if m else 0
            b = min(int(m[2]), size - 1) if m and m[2] else size - 1
            if a >= size:
                return self.empty(416, **{"Content-Range": f"bytes */{size}"})
            self.send_response(206 if m else 200)
            self.send_header("Content-Length", str(b - a + 1))
            self.send_header("Accept-Ranges", "bytes")
            if m:
                self.send_header("Content-Range", f"bytes {a}-{b}/{size}")
            self.end_headers()
            with lock:
                drop = drop_after is not None and b - a + 1 > drop_after and left[0] > 0
                if drop:
                    left[0] -= 1
            limit = drop_after if drop else stall_after
            try:
                with open(file, "rb") as f:
                    f.seek(a)
                    todo = b - a + 1 if limit is None else min(limit, b - a + 1)
                    while todo > 0:
                        chunk = f.read(min(todo, 1 << 16 if rate is None else rate // 20))
                        todo -= len(chunk)
                        self.wfile.write(chunk)
                        if rate:
                            time.sleep(len(chunk) / rate)
                self.wfile.flush()
                if stall_after is not None and not drop:
                    time.sleep(3600)
            except OSError:
                pass
            if drop:
                self.close_connection = True

    class Other(Handler):
        other = True

    class Server(ThreadingHTTPServer):
        def handle_error(self, *_):
            pass  # players reset connections when they seek or quit

    server = Server(("127.0.0.1", port), Handler)
    other = Server(("127.0.0.1", 0), Other)
    for s in (server, other):
        s.daemon_threads = True
        threading.Thread(target=s.serve_forever, daemon=True).start()
    return server, other, lines


def self_test():
    name, value = DEFAULT_AUTH.split(": ", 1)

    def get(url, headers):
        with urllib.request.urlopen(urllib.request.Request(url, headers=headers), timeout=5) as r:
            return r.status, r.read()

    with tempfile.TemporaryDirectory() as d:
        with open(os.path.join(d, "f"), "wb") as f:
            f.write(bytes(range(256)) * 16)
        server, _, lines = serve(d, drop_after=100)
        base = f"http://127.0.0.1:{server.server_port}"
        try:
            get(base + "/f", {})
            raise AssertionError("served without the header")
        except urllib.error.HTTPError as e:
            assert e.code == 401
        try:
            get(base + "/f", {name: value})
            raise AssertionError("did not drop")
        except Exception as e:
            assert "IncompleteRead" in type(e).__name__, e
        status, body = get(base + "/f", {name: value, "Range": "bytes=100-"})
        assert status == 206 and len(body) == 3996 and body[0] == 100
        get(base + "/redirect/f", {name: value})  # urllib forwards headers: the leak we look for
        assert lines[-1].startswith("other ") and lines[-1].endswith("auth=ok"), lines[-1]
    print("server self-test passed")


if __name__ == "__main__":
    a = argparse.ArgumentParser()
    a.add_argument("dir", nargs="?")
    a.add_argument("--port", type=int, default=0)
    a.add_argument("--drop-after", type=int)
    a.add_argument("--drops", type=int, default=1)
    a.add_argument("--stall-after", type=int)
    a.add_argument("--rate", type=int)
    a.add_argument("--self-test", action="store_true")
    o = a.parse_args()
    if o.self_test:
        sys.exit(self_test())
    server, other, _ = serve(o.dir, o.port, o.drop_after, o.drops, o.stall_after,
                             os.environ.get("FIXTURE_AUTH", DEFAULT_AUTH), sys.stderr, o.rate)
    print(server.server_port, other.server_port, flush=True)
    threading.Event().wait()
