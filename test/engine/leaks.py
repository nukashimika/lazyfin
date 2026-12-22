#!/usr/bin/env python3
"""N41: the auth header must not reach another origin.

  leaks.py [PLAYER ARGS...]

PLAYER is run once per case with {url} and {header} replaced in its arguments; with none, plain ffprobe,
which leaks both ways (FFmpeg 9.1), so this fails. Exit 0: no leak. Not following at all also passes."""
import os, subprocess, sys, tempfile

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import server

PLAIN = ["ffprobe", "-v", "quiet", "-headers", "{header}\r\n", "{url}"]


def main(player):
    failed = False
    with tempfile.TemporaryDirectory(prefix="lazyfin-leaks-") as root:
        subprocess.run(["ffmpeg", "-v", "error", "-nostdin", "-f", "lavfi", "-i", "sine=duration=1",
                        "-c:a", "aac", os.path.join(root, "a.ts")], check=True)
        main_server, other, lines = server.serve(root)
        with open(os.path.join(root, "cross.m3u8"), "w") as f:
            f.write("#EXTM3U\n#EXT-X-TARGETDURATION:2\n#EXTINF:1,\n"
                    f"http://127.0.0.1:{other.server_port}/a.ts\n#EXT-X-ENDLIST\n")
        # Users type the scheme in any case.
        for scheme, case, path in [(s, c, p) for s in ("http", "HTTP") for c, p in
                                   (("302 redirect", "redirect/a.ts"), ("HLS entry", "cross.m3u8"))]:
            case = f"{case} ({scheme})"
            lines.clear()
            argv = [a.replace("{url}", f"{scheme}://127.0.0.1:{main_server.server_port}/{path}")
                     .replace("{header}", server.DEFAULT_AUTH) for a in player]
            try:
                subprocess.run(argv, stdout=subprocess.DEVNULL, timeout=30)
            except subprocess.TimeoutExpired:
                pass
            # A player that never asked, or without the header, proves nothing.
            if not any(l.startswith("/" + path) and l.endswith("auth=ok") for l in lines):
                result = "FAIL: the header never reached our own server"
            elif any(l.startswith("other ") and not l.endswith("auth=missing") for l in lines):
                result = "FAIL: the header reached the other origin"
            else:
                result = "ok"
            failed |= result != "ok"
            print(f"{case}: {result}")
    return failed


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:] or PLAIN))
