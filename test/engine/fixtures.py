#!/usr/bin/env python3
"""Media for the engine tests, made with the ffmpeg CLI (allowed for fixtures only).

  fixtures.py [OUT_DIR]     default /tmp/lazyfin-engine-fixtures; then checks every file with ffprobe

sync.mkv      white flash + beep every 2 s (measure with test/e2e/av.py)
tracks.mkv    3 audio (eng aac 48k stereo 440 Hz, jpn mp3 44.1k mono 1320 Hz, ger ac3 48k 5.1 880 Hz),
              subtitles srt/eng, ass/jpn, pgs/ger (bitmap), dvdsub/fre (bitmap), 3 chapters
external.srt, external.ass, bitmap.sup
song.flac, cover.mp3          music, without and with attached picture
silent.mkv                    no audio stream (needs a non-audio clock)
late-audio.mkv                audio starts 2 s after video
short-audio.mkv               audio ends 10 s before video
change.ts                     44.1k mono becomes 48k stereo at 5 s, timestamps restart (resampler reconfigures)
hls/index.m3u8                what Jellyfin transcoding serves
hevc10.mkv                    10-bit HEVC
sync.mp4                      sync.mkv in MP4
anamorphic.mkv, rotated.mp4   2:1 sample aspect; rotated a quarter turn
truncated.mkv, garbage.mkv    must fail cleanly
"""
import json, os, struct, subprocess, sys, tempfile

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "e2e"))
from av import clip, ffmpeg

SECONDS = 20
VIDEO = ["-f", "lavfi", "-i", f"testsrc2=size=320x180:rate=30:duration={SECONDS}"]
X264 = ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "30"]


def tone(hz, rate=48000, seconds=SECONDS):
    return ["-f", "lavfi", "-i", f"sine=frequency={hz}:sample_rate={rate}:duration={seconds}"]


def srt(path, language):
    with open(path, "w") as f:
        for i in range(SECONDS // 4):
            f.write(f"{i + 1}\n00:00:{i * 4 + 1:02},000 --> 00:00:{i * 4 + 3:02},000\n{language} line {i}\n\n")


def sup(path):
    """PGS: a white box, shown 1-3 s of every 4 s. ffmpeg cannot make bitmap subtitles from text."""
    def segment(t, kind, data):
        return b"PG" + struct.pack(">IIBH", int(t * 90000), 0, kind, len(data)) + data

    w, h, x, y = 100, 20, 110, 140
    line = bytes([0, 0xC0 | (w >> 8), w & 0xFF, 1, 0, 0])  # a run of w pixels of colour 1, then end of line
    rle = line * h
    window = struct.pack(">BBHHHH", 1, 0, x, y, w, h)
    # An empty set at 0: ffmpeg shifts each input so that its first packet is at 0.
    empty = struct.pack(">HHBHBBBB", 320, 180, 0x10, 0, 0x80, 0, 0, 0)
    out = segment(0, 0x16, empty) + segment(0, 0x17, window) + segment(0, 0x80, b"")
    for i in range(SECONDS // 4):
        show, hide = i * 4 + 1, i * 4 + 3
        out += segment(show, 0x16, struct.pack(">HHBHBBBBHBBHH", 320, 180, 0x10, 2 * i + 1, 0x80, 0, 0, 1, 0, 0, 0, x, y))
        out += segment(show, 0x17, window)
        out += segment(show, 0x14, bytes([0, 0, 1, 235, 128, 128, 255]))
        out += segment(show, 0x15, struct.pack(">HBB", 0, 0, 0xC0) + (len(rle) + 4).to_bytes(3, "big")
                       + struct.pack(">HH", w, h) + rle)
        out += segment(show, 0x80, b"")
        out += segment(hide, 0x16, struct.pack(">HHBHBBBB", 320, 180, 0x10, 2 * i + 2, 0, 0, 0, 0))
        out += segment(hide, 0x17, window)
        out += segment(hide, 0x80, b"")
    with open(path, "wb") as f:
        f.write(out)


def build(out):
    os.makedirs(os.path.join(out, "hls"), exist_ok=True)
    p = lambda name: os.path.join(out, name)
    clip(p("sync.mkv"), SECONDS)

    srt(p("external.srt"), "English")
    ffmpeg("-i", p("external.srt"), p("external.ass"))
    sup(p("bitmap.sup"))
    with open(p("chapters.txt"), "w") as f:
        f.write(";FFMETADATA1\n")
        for i, name in enumerate(("Opening", "Middle", "End")):
            start, end = i * SECONDS * 1000 // 3, (i + 1) * SECONDS * 1000 // 3
            f.write(f"[CHAPTER]\nTIMEBASE=1/1000\nSTART={start}\nEND={end}\ntitle={name}\n")

    meta = []
    for i, language in enumerate(("eng", "jpn", "ger")):
        meta += [f"-metadata:s:a:{i}", f"language={language}"]
    for i, language in enumerate(("eng", "jpn", "ger", "fre")):
        meta += [f"-metadata:s:s:{i}", f"language={language}"]
    ffmpeg(*VIDEO, *tone(440), *tone(1320, 44100), *tone(880),
           "-i", p("external.srt"), "-i", p("external.ass"), "-i", p("bitmap.sup"),
           "-fix_sub_duration", "-i", p("bitmap.sup"),  # or dvdsub lines never end
           "-f", "ffmetadata", "-i", p("chapters.txt"),
           "-map", "0:v", "-map", "1:a", "-map", "2:a", "-map", "3:a",
           "-map", "4:s", "-map", "5:s", "-map", "6:s", "-map", "7:s", "-map_chapters", "8", *X264,
           "-c:a:0", "aac", "-ac:a:0", "2", "-c:a:1", "libmp3lame", "-ac:a:1", "1", "-c:a:2", "ac3", "-ac:a:2", "6",
           "-c:s:0", "srt", "-c:s:1", "ass", "-c:s:2", "copy", "-c:s:3", "dvdsub", *meta, p("tracks.mkv"))

    ffmpeg(*VIDEO, "-fix_sub_duration", "-i", p("bitmap.sup"), "-map", "0:v", "-map", "1:s", *X264,
           "-c:s", "dvbsub", p("dvb.mkv"))
    ffmpeg(*tone(440), "-c:a", "flac", p("song.flac"))
    ffmpeg("-f", "lavfi", "-i", "testsrc2=size=300x300:duration=1", "-frames:v", "1", p("cover.png"))
    ffmpeg(*tone(440, 44100), "-i", p("cover.png"), "-map", "0", "-map", "1", "-c:a", "libmp3lame",
           "-c:v", "png", "-disposition:v", "attached_pic", p("cover.mp3"))
    ffmpeg(*VIDEO, *X264, p("silent.mkv"))
    ffmpeg(*VIDEO, "-itsoffset", "2", *tone(440, seconds=SECONDS - 2), *X264, "-c:a", "aac", p("late-audio.mkv"))
    ffmpeg(*VIDEO, *tone(440, seconds=SECONDS - 10), *X264, "-c:a", "aac", p("short-audio.mkv"))

    parts = []
    for i, (rate, channels) in enumerate(((44100, 1), (48000, 2))):
        parts.append(p(f"part{i}.ts"))
        ffmpeg("-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30:duration=5", *tone(440, rate, 5),
               *X264, "-c:a", "aac", "-ac", str(channels), parts[-1])
    with open(p("change.ts"), "wb") as f:
        for part in parts:
            with open(part, "rb") as g:
                f.write(g.read())
            os.remove(part)

    ffmpeg("-i", p("sync.mkv"), *X264, "-c:a", "aac", "-f", "hls", "-hls_time", "2",
           "-hls_playlist_type", "vod", p("hls/index.m3u8"))
    ffmpeg(*VIDEO, "-c:v", "libx265", "-preset", "ultrafast", "-pix_fmt", "yuv420p10le",
           "-x265-params", "log-level=error", p("hevc10.mkv"))
    # HDR10 grey patches of 30, 100, 200 and 1000 nits.
    ffmpeg("-f", "lavfi", "-i", "nullsrc=s=320x180:r=30:d=3,format=yuv420p10le,"
           "geq=lum='if(lt(X,80),396,if(lt(X,160),509,if(lt(X,240),573,723)))':cb=512:cr=512",
           "-c:v", "libx265", "-preset", "ultrafast", "-x265-params",
           "log-level=error:colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc:hdr10=1:"
           "master-display=G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(10000000,50):max-cll=1000,400",
           p("hdr.mkv"))
    # Three seconds of 440 Hz in each audio format people's files use.
    for name, codec in (("aac.mka", "aac"), ("ac3.mka", "ac3"), ("eac3.mka", "eac3"), ("dts.mka", "dca"),
                        ("truehd.mka", "truehd"), ("flac.mka", "flac"), ("mp3.mka", "libmp3lame"),
                        ("opus.mka", "libopus"), ("vorbis.mka", "libvorbis")):
        ffmpeg(*tone(440, seconds=3), "-ac", "2", "-strict", "-2", "-c:a", codec, p("codec-" + name))

    srt_path = p("external.srt")
    ffmpeg("-i", srt_path, p("external.vtt"))
    ffmpeg(*VIDEO, "-i", srt_path, "-map", "0", "-map", "1", *X264, "-c:s", "mov_text", p("movtext.mp4"))
    # A font only the file has: a system one under a new family name of the same length.
    with open(subprocess.check_output(["fc-match", "-f", "%{file}", "DejaVu Sans Mono"], text=True), "rb") as f:
        font = f.read()
    for encoding in ("utf-16-be", "latin-1"):
        font = font.replace("DejaVu Sans Mono".encode(encoding), "Lazyfin Tst Mono".encode(encoding))
    with open(p("own.ttf"), "wb") as f:
        f.write(font)
    with open(p("external.ass"), encoding="utf-8") as f:
        styled = f.read().replace("Style: Default,Arial,", "Style: Default,Lazyfin Tst Mono,")
    assert "Lazyfin Tst Mono" in styled
    with open(p("own.ass"), "w", encoding="utf-8") as f:
        f.write(styled)
    for name, attach in (("font.mkv", ["-attach", p("own.ttf"), "-metadata:s:t", "mimetype=font/ttf"]), ("nofont.mkv", [])):
        ffmpeg(*VIDEO, "-i", p("own.ass"), "-map", "0", "-map", "1", *X264, "-c:s", "ass", *attach, p(name))
    ffmpeg("-i", p("sync.mkv"), "-c", "copy", p("sync.mp4"))
    ffmpeg(*VIDEO, "-vf", "setsar=2", *X264, p("anamorphic.mkv"))
    ffmpeg("-display_rotation", "90", "-i", p("sync.mp4"), "-c", "copy", p("rotated.mp4"))
    # A VBR MP3 without its index: the duration is only an estimate from the quiet start's bitrate.
    ffmpeg("-f", "lavfi", "-i", "anullsrc=r=44100:cl=mono:d=4", "-f", "lavfi", "-i", "anoisesrc=r=44100:d=6:a=0.5",
           "-filter_complex", "[0][1]concat=n=2:v=0:a=1", "-c:a", "libmp3lame", "-q:a", "2", "-write_xing", "0",
           p("estimated.mp3"))
    with open(p("sync.mkv"), "rb") as f, open(p("truncated.mkv"), "wb") as g:
        g.write(f.read(os.path.getsize(p("sync.mkv")) // 2))
    with open(p("garbage.mkv"), "wb") as f:
        f.write(b"not media\n" * 1000)


def probe(path):
    return json.loads(subprocess.check_output(
        ["ffprobe", "-v", "error", "-of", "json", "-show_streams", "-show_chapters", path]))


def check(out):
    """The properties the tests rely on; a fixture that lost one would make a test pass for nothing."""
    p = lambda name: os.path.join(out, name)
    t = probe(p("tracks.mkv"))
    got = [(s["codec_name"], s.get("tags", {}).get("language")) for s in t["streams"]]
    want = [("h264", None), ("aac", "eng"), ("mp3", "jpn"), ("ac3", "ger"), ("subrip", "eng"), ("ass", "jpn"),
            ("hdmv_pgs_subtitle", "ger"), ("dvd_subtitle", "fre")]
    assert [g[0] for g in got] == [w[0] for w in want], got
    assert [g[1] for g in got[1:]] == [w[1] for w in want[1:]], got
    assert len(t["chapters"]) == 3, t["chapters"]
    for track in (2, 3):  # both bitmap tracks: a box from 1 to 3 s, nothing before or after
        box = [subprocess.check_output(
            ["ffmpeg", "-v", "error", "-nostdin", "-i", p("tracks.mkv"), "-filter_complex",
             f"color=black:s=320x180:r=10:d=8[b];[b][0:s:{track}]overlay,select='gte(t,{at})'",
             "-frames:v", "1", "-f", "rawvideo", "-pix_fmt", "gray", "-"])[150 * 320 + 160] for at in (0.5, 2, 3.5)]
        assert box[0] < 40 and box[1] > 200 and box[2] < 40, (track, box)
    assert [s["codec_type"] for s in probe(p("silent.mkv"))["streams"]] == ["video"]
    late = [s for s in probe(p("late-audio.mkv"))["streams"] if s["codec_type"] == "audio"][0]
    assert float(late["start_time"]) > 1.9, late["start_time"]
    assert probe(p("anamorphic.mkv"))["streams"][0]["sample_aspect_ratio"] == "2:1"
    side = probe(p("rotated.mp4"))["streams"][0]["side_data_list"]
    assert any(abs(d.get("rotation", 0)) == 90 for d in side), side
    guess = float(json.loads(subprocess.check_output(["ffprobe", "-v", "error", "-of", "json", "-show_format",
                                                      p("estimated.mp3")]))["format"]["duration"])
    assert guess > 20, guess  # the file holds 10 s
    assert probe(p("cover.mp3"))["streams"][1]["disposition"]["attached_pic"] == 1
    with open(p("hls/index.m3u8")) as f:
        assert f.read().count(".ts") >= 5, "HLS did not segment"
    seen = subprocess.check_output(["ffprobe", "-v", "error", "-select_streams", "a", "-show_entries",
                                    "frame=sample_rate,channels", "-of", "csv=p=0", p("change.ts")], text=True)
    shapes = {line.strip().rstrip(",") for line in seen.splitlines() if line.strip()}
    assert len(shapes) == 2, shapes


if __name__ == "__main__":
    out = sys.argv[1] if len(sys.argv) > 1 else "/tmp/lazyfin-engine-fixtures"
    # Built aside and moved in file by file: runs may share the folder, and must never read half a file.
    os.makedirs(out, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=".new-", dir=out) as new:
        build(new)
        check(new)
        for folder, _, names in os.walk(new):
            to = os.path.join(out, os.path.relpath(folder, new))
            os.makedirs(to, exist_ok=True)
            for name in names:
                os.replace(os.path.join(folder, name), os.path.join(to, name))
    print(out)
