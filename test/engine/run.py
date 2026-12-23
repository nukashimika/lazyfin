#!/usr/bin/env python3
"""Build the engine with sanitizers and run harness.c against the fixtures. Silent, no display, no network
beyond loopback.

  run.py [--tsan] [CASE...]

Build products and fixtures go to $ENGINE_BUILDDIR (default /tmp/lazyfin-engine-build). Exit 0: all passed."""
import glob, os, shlex, subprocess, sys

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import server

ROOT = os.path.dirname(os.path.dirname(HERE))
LIBS = "libass libavcodec libavfilter libavformat libavutil libpipewire-0.3 libswresample libswscale".split()
CASES = """arguments play play-mp4 play-silent play-short-audio play-late-audio play-hevc10 play-hls
play-ts-change play-flac play-mp3 truncated missing garbage rate paused aspect hdr cover-art added-subtitle tracks stop wake
stall cycles concurrent hls-vod hls-live hls-gap hls-first hls-back hls-gone hls-cut drop slow hung hls-hang hls-hang-quit gpu-quiet seek estimated-duration subs subs-http bitmap leaks tls audio""".split()


def main(args):
    tsan = "--tsan" in args
    cases = [a for a in args if a != "--tsan"] or CASES
    if tsan and not [a for a in args if a != "--tsan"]:
        # NVIDIA's driver threads crash libtsan inside calloc, in their own code.
        cases = [c for c in cases if c not in ("hdr", "gpu-quiet")]
    out = os.environ.get("ENGINE_BUILDDIR", "/tmp/lazyfin-engine-build")
    os.makedirs(out, exist_ok=True)

    # NativeSpec.hs reads them from here too.
    media = "/tmp/lazyfin-engine-fixtures"
    stamp = os.path.join(media, ".stamp")
    script = os.path.join(HERE, "fixtures.py")
    if not os.path.exists(stamp) or os.path.getmtime(stamp) < os.path.getmtime(script):
        subprocess.run([sys.executable, "-I", script, media], check=True)
        open(stamp, "w").close()

    flags = shlex.split(subprocess.check_output(["pkg-config", "--cflags", "--libs", *LIBS], text=True))
    suffix = "-tsan" if tsan else ""
    binary, subs = os.path.join(out, "harness" + suffix), os.path.join(out, "subs_check" + suffix)
    bitmap = os.path.join(out, "bitmap_check" + suffix)
    sanitize = "thread" if tsan else "address,undefined"
    for program, source in ((binary, "harness.c"), (subs, "subs_check.c"), (bitmap, "bitmap_check.c")):
        subprocess.run([os.environ.get("CC", "cc"), "-std=c11", "-D_GNU_SOURCE", "-Wall", "-Wextra", "-Werror",
                        "-pthread", "-g", "-O1", "-fno-omit-frame-pointer", f"-fsanitize={sanitize}",
                        "-fno-sanitize-recover=all", "-I" + os.path.join(ROOT, "cbits"), "-o", program,
                        os.path.join(HERE, source), *sorted(glob.glob(os.path.join(ROOT, "cbits", "*.c"))),
                        *flags, "-lm"], check=True)

    log = os.path.join(out, "sanitizer")
    env = dict(os.environ,
               ASAN_OPTIONS=f"log_path={log}:detect_leaks=1",
               UBSAN_OPTIONS=f"log_path={log}:print_stacktrace=1",
               TSAN_OPTIONS=f"log_path={log}:exitcode=66:suppressions={os.path.join(HERE, 'tsan.supp')}:print_suppressions=0",
               LSAN_OPTIONS=f"suppressions={os.path.join(HERE, 'lsan.supp')}:print_suppressions=0")
    # Nothing here may reach a real sound server.
    env["PULSE_SERVER"] = "unix:/nonexistent"

    failed = []
    for case in cases:
        env["BUILD"] = os.path.join(out, "audio")  # audio_test.py
        # A driver that cannot load: libva then has something to say.
        env.pop("LIBVA_DRIVER_NAME", None)
        if case == "gpu-quiet":
            env["LIBVA_DRIVER_NAME"] = "none-such"
        for old in glob.glob(log + ".*"):
            os.remove(old)
        if case == "subs":
            argv = [subs, media]
        elif case == "subs-http":
            web = server.serve(media)[0]
            argv = [subs, media, f"http://127.0.0.1:{web.server_port}", server.DEFAULT_AUTH]
        elif case == "bitmap":
            argv = [bitmap, media]
        elif case == "leaks":
            argv = [sys.executable, "-I", os.path.join(HERE, "leaks.py"), binary, "fetch", "{url}", "{header}"]
        elif case == "audio":
            argv = [sys.executable, "-I", os.path.join(HERE, "audio_test.py")]
        elif case == "drop":
            web = server.serve(media, drop_after=60000, drops=2)[0]
            argv = [binary, case, f"http://127.0.0.1:{web.server_port}/sync.mkv", server.DEFAULT_AUTH]
        elif case == "slow":
            # sync.mkv needs about 6.3 kB/s.
            web = server.serve(media, rate=4500)[0]
            argv = [binary, case, f"http://127.0.0.1:{web.server_port}/sync.mkv", server.DEFAULT_AUTH]
        elif case == "hung":
            # A second of media, then nothing; each reconnect gets as much again.
            web = server.serve(media, stall_after=100_000)[0]
            argv = [binary, case, f"http://127.0.0.1:{web.server_port}/silent.mkv", server.DEFAULT_AUTH]
        elif case.startswith("hls-"):
            argv = [sys.executable, "-I", os.path.join(HERE, "hls.py"), binary, case[4:]]
        elif case == "tls":
            argv = [sys.executable, "-I", os.path.join(HERE, "tls.py"), binary]
        else:
            argv = [binary, case, media]
        try:
            r = subprocess.run(argv, env=env, timeout=200 if case in ("cycles", "slow", "hung", "hls-hang", "audio", "subs", "subs-http", "bitmap") or tsan else 40,
                               stdin=subprocess.DEVNULL, capture_output=True, text=True, errors="replace")
            code, said = r.returncode, r.stdout + r.stderr
        except subprocess.TimeoutExpired as e:
            code, said = "timeout", (e.stderr or b"").decode(errors="replace") + "  hung\n"
        reports = "".join(open(f, errors="replace").read() for f in glob.glob(log + ".*"))
        ok = code == 0 and not reports
        print(f"{'ok  ' if ok else 'FAIL'} {case}" + ("" if ok else f" (exit {code})"), flush=True)
        if not ok:
            failed.append(case)
            sys.stdout.write(said[-2000:] + reports[:4000])
    print(f"{len(cases) - len(failed)}/{len(cases)} passed" + (f"; failed: {' '.join(failed)}" if failed else ""))
    return bool(failed)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
