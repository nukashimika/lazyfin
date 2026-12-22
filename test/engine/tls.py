#!/usr/bin/env python3
"""N41 over TLS, on net.c through netprobe.c: certificates and host names verified, nested requests included.

  tls.py [HARNESS]  with run.py's harness binary, also through the whole engine
  builds the probe with ASan/UBSan; needs openssl. Exit 0: all passed. By jellyfin."""
import glob, os, shlex, ssl, subprocess, sys, tempfile, threading
sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import server
from functools import partial
from http.server import ThreadingHTTPServer, SimpleHTTPRequestHandler
H = server.DEFAULT_AUTH
CBITS = os.path.join(HERE, "..", "..", "cbits")
failed = []
with tempfile.TemporaryDirectory(prefix="lazyfin-tls-") as r:
    probe = os.path.join(r, "netprobe")
    flags = shlex.split(subprocess.check_output(
        ["pkg-config", "--cflags", "--libs", "libavformat", "libavcodec", "libavutil"], text=True))
    subprocess.run([os.environ.get("CC", "cc"), "-std=c11", "-D_GNU_SOURCE", "-Wall", "-Wextra", "-Werror", "-g",
                    "-fsanitize=address,undefined", "-fno-sanitize-recover=all", "-I" + CBITS, "-o", probe,
                    os.path.join(HERE, "netprobe.c"), os.path.join(CBITS, "net.c"), *flags], check=True)
    run = lambda *a: subprocess.run(a, check=True, capture_output=True)
    run("ffmpeg","-v","error","-f","lavfi","-i","sine=duration=3","-c:a","aac","-f","hls","-hls_time","1","-hls_playlist_type","vod",f"{r}/h.m3u8")
    run("ffmpeg","-v","error","-f","lavfi","-i","sine=duration=1","-c:a","aac",f"{r}/a.ts")
    def cert(n, san):
        run("openssl","req","-x509","-newkey","rsa:2048","-nodes","-days","2","-subj","/CN=t","-addext","subjectAltName="+san,"-keyout",f"{r}/{n}.key","-out",f"{r}/{n}.crt")
    cert("good","IP:127.0.0.1"); cert("name","DNS:elsewhere.invalid")
    seen = []
    class Q(SimpleHTTPRequestHandler):
        def log_message(s,*a): seen.append((s.server.server_port, s.path, s.headers.get("Authorization")))
    def tls(n):
        s = ThreadingHTTPServer(("127.0.0.1",0), partial(Q, directory=r))
        c = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER); c.load_cert_chain(f"{r}/{n}.crt", f"{r}/{n}.key")
        s.socket = c.wrap_socket(s.socket, server_side=True); s.handle_error = lambda *a: None
        threading.Thread(target=s.serve_forever, daemon=True).start(); return s.server_port
    good, bad = tls("good"), tls("name")
    main, other, lines = server.serve(r)
    base = f"http://127.0.0.1:{main.server_port}"
    def play(label, url, ok, ca=None):
        """ok: everything is read. Otherwise something must be refused."""
        del seen[:]; del lines[:]
        p = subprocess.run([probe, url, H] + ([ca] if ca else []), capture_output=True, text=True, timeout=30)
        got = dict(f.split("=") for f in p.stdout.split())
        read = got.get("open") == "1" and int(got.get("packets", 0)) > 0 and got.get("failures") == "0"
        refused = bool(got) and (got["open"] == "0" or got["failures"] != "0")
        leaked = [l for l in lines if l.startswith("other ") and not l.endswith("auth=missing")]
        good_result = (read if ok else refused) and not p.stderr and not leaked
        print(f"{'ok  ' if good_result else 'FAIL'} {label}")
        if not good_result:
            failed.append(label)
            print(f"  {p.stdout.strip()} {lines} {p.stderr[:600]}")
    def pl(name, body): open(f"{r}/{name}","w").write("#EXTM3U\n#EXT-X-TARGETDURATION:2\n"+body+"#EXT-X-ENDLIST\n")
    play("https self-signed", f"https://127.0.0.1:{good}/a.ts", False)
    play("https trusted ca", f"https://127.0.0.1:{good}/a.ts", True, f"{r}/good.crt")
    play("https wrong name, trusted ca", f"https://127.0.0.1:{bad}/a.ts", False, f"{r}/name.crt")
    pl("tlsseg.m3u8", f"#EXTINF:1,\nhttps://127.0.0.1:{good}/a.ts\n")
    play("http list, self-signed https segment", base+"/tlsseg.m3u8", False)
    pl("file.m3u8", f"#EXTINF:1,\nfile://{r}/a.ts\n")
    play("http list, file: segment", base+"/file.m3u8", False)
    pl("path.m3u8", f"#EXTINF:1,\n{r}/a.ts\n")
    play("http list, absolute path segment", base+"/path.m3u8", False)
    open(f"{r}/k","wb").write(bytes(16))
    pl("key.m3u8", f'#EXT-X-KEY:METHOD=AES-128,URI="http://127.0.0.1:{other.server_port}/k"\n#EXTINF:1,\na.ts\n')
    play("foreign key", base+"/key.m3u8", False)
    if not any(l.startswith("other /k") for l in lines):
        failed.append("foreign key never requested")
    play("same-origin hls", base+"/h.m3u8", True)
    play("local file", f"{r}/a.ts", True)

    pl("tlskey.m3u8", f'#EXT-X-KEY:METHOD=AES-128,URI="https://127.0.0.1:{good}/k"\n#EXTINF:1,\na.ts\n')
    for label, url in ([("self-signed", f"https://127.0.0.1:{good}/a.ts"),
                        ("self-signed, HTTPS:// typed", f"HTTPS://127.0.0.1:{good}/a.ts"),
                        ("self-signed segment", base + "/tlsseg.m3u8"),
                        ("self-signed key", base + "/tlskey.m3u8")] if len(sys.argv) > 1 else []):
        del seen[:]
        p = subprocess.run([sys.argv[1], "fetch", url, H], capture_output=True, text=True, timeout=40)
        said = p.stderr.strip()
        ok = p.returncode == 0 and said == "end=2 error=Certificate rejected or TLS handshake failed" and not seen
        print(f"{'ok  ' if ok else 'FAIL'} engine, {label}: {said[:200]}")
        if not ok:
            failed.append("engine " + label)
sys.exit(bool(failed))
