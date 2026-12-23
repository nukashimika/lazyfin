#!/bin/bash
# End-to-end: Lazyfin in Ghostty on a virtual display against a fake server.
#   e2e.sh check [seconds]   play, report fps / blank samples / memory, clean up
#   e2e.sh up | key <keys..> | shot <file.png> | down      to drive it by hand
# Every process started here carries LAZYFIN_E2E=1, and only those are ever stopped.
set -u
P=$(cd "$(dirname "$0")/../.." && pwd)
d=/tmp/lazyfin-e2e
build=${BUILDDIR:-$d/build} # off /home, which may be short of space
export DISPLAY=:99

mine() { local p; for p in /proc/[0-9]*; do grep -qz '^LAZYFIN_E2E=1$' "$p/environ" 2>/dev/null && echo "${p#/proc/}"; done; }
stop() { local p sig; for sig in TERM KILL; do for p in $(mine); do [ "$p" != $$ ] && [ "$p" != $PPID ] && kill -$sig "$p" 2>/dev/null; done; sleep 1; done; }
avail() { awk '/MemAvailable/{print int($2/1024)}' /proc/meminfo; }
listening() { grep -q ':46B0 [0-9A-F:]* 0A ' /proc/net/tcp; } # 0x46B0 = 18096
window() { xdotool search --class ghostty | tail -1; }
key() { local k; for k in "$@"; do xdotool key --window "$(window)" "$k"; sleep 0.5; done; }
memory() { local p; for p in $(mine); do awk '/^Name/{n=$2} /^VmRSS/{if($2>30000)printf "%s=%d ",n,$2/1024}' "/proc/$p/status" 2>/dev/null; done; }

watch() { # stop everything if free memory falls by more than 6 GB
  local floor=$(($(avail) - 6000))
  while sleep 1; do
    echo "avail=$(avail) shm=$(du -sm /dev/shm | cut -f1) $(memory)" >>$d/mem.log
    [ "$(avail)" -lt $floor ] && { echo KILLED >>$d/mem.log; env -u LAZYFIN_E2E "$0" down; exit; }
  done
}

media() {
  [ -f $d/media/video.mkv ] && return
  mkdir -p $d/media
  python3 -I -c 'import sys
open(sys.argv[1],"w").write("".join(f"{i+1}\n00:{i*4//60:02}:{i*4%60:02},000 --> 00:{(i*4+3)//60:02}:{(i*4+3)%60:02},500\nSUBTITLE LINE {i*4} seconds\n\n" for i in range(75)))' $d/media/sub.srt
  ffmpeg -loglevel error -y -f lavfi -i testsrc2=size=300x450:duration=1 -frames:v 1 $d/media/poster.png
  ffmpeg -loglevel error -y -f lavfi -i testsrc2=size=1280x720:rate=30:duration=300 -f lavfi -i sine=frequency=220:duration=300 \
    -c:v libx264 -preset ultrafast -crf 30 -c:a aac -b:a 48k $d/media/video.mkv
}

up() {
  { [ -e /tmp/.X99-lock ] || [ -e /tmp/.X11-unix/X99 ] || grep -q "X11-unix/X99$" /proc/net/unix; } && { echo "display :99 is in use; is another run active?" >&2; exit 1; }
  # A second fake server could not listen, and the run would talk to the first one.
  listening && { echo "port 18096 is in use; is another run active?" >&2; exit 1; }
  mkdir -p -m 700 $d && [ -O $d ] || { echo "$d belongs to someone else" >&2; exit 1; }
  # Only now, so that a refused run never stops another one's processes.
  if [ "${checking:-}" ]; then trap stop EXIT; trap 'exit 130' INT TERM; fi
  mkdir -p $d/cfg/mpv $d/cfg/ghostty && rm -rf $d/cfg/lazyfin $d/*.log $d/exit.code
  media
  printf 'font-size = 11\nwindow-decoration = none\nconfirm-close-surface = false\n' >$d/cfg/ghostty/config
  local bin
  bin=${BIN:-$(cd "$P" && export CABAL_DIR="$P/.cabal-home" && cabal build -v0 --builddir="$build" exe:lazyfin &&
    cabal list-bin -v0 --builddir="$build" exe:lazyfin | tail -1)} || exit 1
  printf '#!/bin/sh\nexport XDG_CONFIG_HOME=%s LAZYFIN_ENGINE="${LAZYFIN_ENGINE:-mpv}" LAZYFIN_MPV_ARGS="--loop-file=inf ${MPV_ARGS:---ao=null}"\n%s 2>%s/app.err; echo $? >%s/exit.code; sleep 3600\n' $d/cfg "$bin" $d $d >$d/run.sh
  chmod +x $d/run.sh
  export LAZYFIN_E2E=1
  setsid Xvfb $DISPLAY -screen 0 1280x800x24 >$d/xvfb.log 2>&1 &
  setsid python3 -I "$P/test/e2e/fake.py" "$P/fixtures" $d/media $d/req.log >$d/fake.err 2>&1 &
  setsid "$0" watch >/dev/null 2>&1 &
  sleep 2
  env -u WAYLAND_DISPLAY -u TERM_PROGRAM GDK_BACKEND=x11 LIBGL_ALWAYS_SOFTWARE=1 XDG_CONFIG_HOME=$d/cfg \
    setsid dbus-run-session -- ghostty --gtk-single-instance=false -e $d/run.sh >$d/ghostty.log 2>&1 &
  sleep 6
  xdotool windowsize "$(window)" 1280 800 windowmove "$(window)" 0 0
  xdotool windowfocus --sync "$(window)" 2>/dev/null
  sleep 2
}

signin() {
  local field
  for field in 'http://127.0.0.1:18096' nobody pw; do
    xdotool type --window "$(window)" --delay 20 "$field"
    [ $field = pw ] || key Tab
  done
  key Return
  sleep 3
}

# 1 when a point inside the picture is dark: the app's background, or nothing at all.
blank() { import -window root -crop 1x1+110+300 miff:- | magick - -format '%[fx:maxima<0.25?1:0]' info:; }

check() {
  checking=1
  up
  signin
  key Return
  sleep 6
  ffmpeg -loglevel error -y -f x11grab -framerate 60 -video_size 1270x700 -i $DISPLAY+0,20 -t 6 -f framemd5 $d/frames.md5
  local fps n=0 i k s reports bad=()
  fps=$(grep -v '^#' $d/frames.md5 | awk -F, '{gsub(/ /,"",$6); if($6!=p){c++; p=$6}} END{printf "%d", c/6}')
  for i in 1 2 3 4; do for k in C Escape; do key $k; for s in 1 2; do n=$((n + $(blank))); done; done; done
  sleep "$1"
  n=$((n + $(blank)))
  reports=$(grep -c . $d/req.log)
  echo "displayed fps: $fps"
  echo "blank samples: $n/17"
  echo "playback reports: $reports"
  echo "memory MB: $(memory)"
  [ "$fps" -ge 25 ] || bad+=("fps below 25")
  [ "$n" -eq 0 ] || bad+=("blank picture")
  [ "$reports" -gt 0 ] || bad+=("no playback reports")
  [ ! -e $d/exit.code ] || bad+=("Lazyfin exited")
  ! grep -q KILLED $d/mem.log || bad+=("memory guard fired")
  [ ${#bad[@]} -eq 0 ] || { printf 'FAIL: %s\n' "${bad[@]}"; exit 1; }
  echo PASS
}

case ${1:-check} in
  up) up && signin ;;
  down) stop ;;
  watch) watch ;;
  key) shift; key "$@" ;;
  shot) import -window root "$2" ;;
  check) check "${2:-0}" ;;
esac
