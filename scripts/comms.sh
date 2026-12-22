#!/bin/sh
# Team channel in TEAM_COMMS.txt: append-only, locked, one read cursor per agent.
#   scripts/comms.sh post <from> <to> <subject> <<'END'   (body on stdin; <to> like "@audio @qa" or @everyone)
#   scripts/comms.sh read <agent>                          prints unprocessed messages, marks them processed
set -eu
root=${COMMS_ROOT:-$(cd "$(dirname "$0")/.." && pwd)}
log=$root/TEAM_COMMS.txt
state=$root/.comms
mkdir -p "$state"
exec 9>"$state/lock"
flock 9
touch "$log"
last=$(grep -c '^### MSG-' "$log" || true)
case ${1:-} in
  post)
    [ $# -eq 4 ] || { echo "usage: $0 post <from> <to> <subject>" >&2; exit 2; }
    for r in $(printf %s "$3" | tr ',' ' '); do
      case $r in
        @everyone | @main | @owner | @architect | @graphics | @audio | @jellyfin | @tui | @qa | @devops) ;;
        *) echo "unknown recipient: $r" >&2; exit 2 ;;
      esac
    done
    body=$(sed 's/^/  /') # indented, so a body can never look like a header
    [ -n "$body" ] || { echo "empty body" >&2; exit 2; }
    id=$(printf 'MSG-%04d' $((last + 1)))
    printf '### %s | %s | from: @%s | to: %s | subject: %s\n%s\n\n' \
      "$id" "$(date +%Y-%m-%dT%H:%M:%S%z)" "${2#@}" "$3" "$(printf %s "$4" | tr '\n|' '  ')" "$body" >>"$log"
    echo "$id"
    ;;
  read)
    [ $# -eq 2 ] || { echo "usage: $0 read <agent>" >&2; exit 2; }
    me=${2#@}
    seen=$(cat "$state/$me" 2>/dev/null || echo 0)
    # The Scrum Master (main) sees everything.
    awk -v me="$me" -v seen="$seen" '
      /^### MSG-/ {
        n = substr($2, 5) + 0
        split($0, f, /\|/); from = f[3]; to = f[4] " "
        gsub(/from: |to: |,| *$/, " ", from); gsub(/to: |,/, " ", to)
        show = n > seen && index(from " ", "@" me " ") == 0 &&
               (me == "main" || index(to, "@everyone ") || index(to, "@" me " "))
      }
      show' "$log"
    echo "$last" >"$state/$me"
    ;;
  *) sed -n '2,4p' "$0" >&2; exit 2 ;;
esac
