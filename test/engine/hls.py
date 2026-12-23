#!/usr/bin/env python3
"""hls.py HARNESS vod|live|gap|first|back|gone|cut|hang|hang-quit: serves fixtures/hls the way a Jellyfin transcode does (auth header, master
playlist, queries on every URL) and runs the harness against it. live: no end mark until the playlist,
which grows a segment a second, is complete. gap, first, back: the sixth, first or sixth segment is refused once.
gone: the sixth is always refused. cut: its connection always closes halfway. hang, hang-quit: nothing from the sixth on is ever answered."""
import os, subprocess, sys, threading, time
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import server

harness, mode = sys.argv[1], sys.argv[2]
root = "/tmp/lazyfin-engine-fixtures/hls"
name, value = server.DEFAULT_AUTH.split(": ", 1)
with open(os.path.join(root, "index.m3u8")) as f:
    lines = f.read().split()
head = [l for l in lines if l.startswith("#") and not l.startswith(("#EXTINF", "#EXT-X-ENDLIST", "#EXT-X-PLAYLIST"))]
segments = [(a, b + "?ApiKey=fixture-not-a-secret") for a, b in zip(lines, lines[1:]) if a.startswith("#EXTINF")]
started, asked = [], []
broken = {"gap": "index5.ts", "back": "index5.ts", "first": "index0.ts", "gone": "index5.ts", "cut": "index5.ts"}.get(mode)
served = []


def playlist():
    if mode != "live":
        shown, end = len(segments), True
    else:
        started.append(time.monotonic()) if not started else None
        shown = min(len(segments), 3 + int(time.monotonic() - started[0]))
        end = shown == len(segments)
    body = head + [l for s in segments[:shown] for l in s] + (["#EXT-X-ENDLIST"] if end else [])
    return ("\n".join(body) + "\n").encode()


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_GET(self):
        path = self.path.split("?")[0].lstrip("/")
        asked.append(path)
        if self.headers.get(name) != value:
            code, body = 401, b""
        elif path == "master.m3u8":
            code, body = 200, b"#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1000000\nmain.m3u8?ApiKey=fixture-not-a-secret\n"
        elif path == "main.m3u8":
            code, body = 200, playlist()
        else:
            file = os.path.join(root, os.path.basename(path))
            code, body = (200, open(file, "rb").read()) if os.path.isfile(file) else (404, b"")
        if mode.startswith("hang") and path.endswith(".ts") and path >= "index5":
            time.sleep(3600)
        short, start = False, int((self.headers.get("Range") or "bytes=0-")[6:].split("-")[0])
        if path == broken and (mode == "gone" or (mode in ("gap", "first", "back") and asked.count(path) == 1)):
            code, body = 404, b""
        elif path == broken and mode == "cut":
            # Half of it, and nothing when asked for the rest.
            short, code, body = start == 0, (200, 404)[start > 0], (body, b"")[start > 0]
        elif code == 200:
            served.append(path)
            if start:
                code, body = 206, body[start:]
        self.send_response(code)
        if code == 206:
            self.send_header("Content-Range", f"bytes {start}-{start + len(body) - 1}/{start + len(body)}")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        try:
            self.wfile.write(body[: len(body) // 2] if short else body)
            self.close_connection = self.close_connection or short
        except OSError:
            pass


web = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
web.handle_error = lambda *_: None
web.daemon_threads = True
threading.Thread(target=web.serve_forever, daemon=True).start()
code = subprocess.run([harness, "hls-" + mode, f"http://127.0.0.1:{web.server_port}/master.m3u8",
                       server.DEFAULT_AUTH]).returncode
if code == 0 and mode == "live" and asked.count("main.m3u8") < 3:
    code = f"the playlist was read {asked.count('main.m3u8')} times"
if code == 0 and mode in ("gap", "first", "back") and broken not in served:
    code = f"{broken} was skipped"
if code:
    print(code, file=sys.stderr)
sys.exit(bool(code))
