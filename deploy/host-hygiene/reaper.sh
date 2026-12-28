#!/usr/bin/env bash
# reaper.sh — conservative reaper for leaked test-rig processes (stub servers, http.server,
# git daemon, asciinema, test postgres ...). DEFAULT OFF: it only logs what it would kill
# unless BOTH HYGIENE_REAPER=1 is set and --apply is passed.
#
# A process is a candidate only when ALL hold:
#   - owned by the running user (never other users', never root's)
#   - elapsed > REAPER_MIN_AGE_S (default 7 days) and it has no controlling tty
#   - orphaned: parent is init (pid 1 / systemd / REAPER_INIT_PIDS) or gone
#   - its FULL argv matches an anchored allowlist regex (see ALLOW below; extend with
#     REAPER_EXTRA_ALLOW, one regex per line) — deliberately excludes ugrep and `serve -s`
#   - its cwd or argv points into REAPER_SCOPE_DIRS (default /tmp, /dev/shm, /run/user/<uid>,
#     $HOME/workspace, $HOME/identities)
#   - none of its live descendants holds an established TCP connection
# Kill: SIGTERM, wait REAPER_GRACE_S (5), re-verify start time + cmdline (PID reuse), SIGKILL.
# The full cmdline of every victim is logged.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HYGIENE_CONFIG="${HYGIENE_CONFIG:-${XDG_CONFIG_HOME:-$HOME/.config}/host-hygiene/config}"
# shellcheck disable=SC1090
[ -r "$HYGIENE_CONFIG" ] && . "$HYGIENE_CONFIG"
# shellcheck source=hygiene-lib.sh
. "$HERE/hygiene-lib.sh"

reaper_starttime() { # pid -> start time (clock ticks since boot), "" if gone
  local s; s="$(cat "/proc/$1/stat" 2>/dev/null)" || return 1
  s="${s##*) }"; set -- $s; echo "${20}"
}
reaper_cmdline() { tr '\0' ' ' < "/proc/$1/cmdline" 2>/dev/null | sed 's/ *$//'; }
reaper_ppid() { local s; s="$(cat "/proc/$1/stat" 2>/dev/null)" || return 1; s="${s##*) }"; set -- $s; echo "$2"; }
reaper_tty() { local s; s="$(cat "/proc/$1/stat" 2>/dev/null)" || return 1; s="${s##*) }"; set -- $s; echo "$5"; }
# reaper_same_proc <pid> <starttime> <cmdline>: true only if pid still is that very process
reaper_same_proc() {
  [ -d "/proc/$1" ] || return 1
  [ "$(reaper_starttime "$1")" = "$2" ] && [ "$(reaper_cmdline "$1")" = "$3" ]
}

[ "${REAPER_SOURCE_ONLY:-0}" = 1 ] && return 0 2>/dev/null

APPLY=0
for a in "$@"; do
  case "$a" in
    --apply) APPLY=1 ;;
    --dry-run) APPLY=0 ;;
    -h|--help) sed -n '2,20p' "$0"; exit 0 ;;
    *) echo "unknown arg: $a" >&2; exit 2 ;;
  esac
done
ENABLED="${HYGIENE_REAPER:-0}"
MIN_AGE="${REAPER_MIN_AGE_S:-604800}"
GRACE="${REAPER_GRACE_S:-5}"
SCOPE="${REAPER_SCOPE_DIRS:-/tmp:/dev/shm:/run/user/$(id -u):$HY_HOME/workspace:$HY_HOME/identities}"
INIT_PIDS=" 1 ${REAPER_INIT_PIDS:-} "
LOG="${REAPER_LOG:-$HOME/logs/reaper.log}"
mkdir -p "$(dirname "$LOG")" 2>/dev/null || true
if [ "$ENABLED" = 1 ] && [ "$APPLY" = 1 ]; then MODE=ENABLED; else MODE=DRY-RUN; fi
log() { local l; l="$(date -u +%FT%TZ) [$MODE] $*"; echo "$l"; { echo "$l" >> "$LOG"; } 2>/dev/null || true; }

SAFE='[-A-Za-z0-9_./:=@, ]*'
ALLOW=(
  "^(/[^ ]*/)?python3? -m http\\.server( $SAFE)?\$"
  "^(/[^ ]*/)?bun [^ ;&|\$\`]*stub[^ ;&|\$\`]*\\.ts( $SAFE)?\$"
  "^(/[^ ]*/)?bun /tmp/[^ ;&|\$\`]+\\.ts( $SAFE)?\$"
  "^(/[^ ]*/)?git daemon( $SAFE)?\$"
  "^(/[^ ]*/)?asciinema rec( $SAFE)?\$"
  "^(/[^ ]*/)?node( [^ ]*)?/docusaurus serve( $SAFE)?\$"
  "^(/[^ ]*/)?node ([^ ]*/)?proxy\\.mjs( $SAFE)?\$"
  "^(/[^ ]*/)?postgres -D (/dev/shm|/tmp|/run/user/[0-9]+)/[^ ;&|\$\`]+( $SAFE)?\$"
)
if [ -n "${REAPER_EXTRA_ALLOW:-}" ]; then while IFS= read -r r; do [ -n "$r" ] && ALLOW+=("$r"); done <<<"$REAPER_EXTRA_ALLOW"; fi

allowed() { local r; for r in "${ALLOW[@]}"; do [[ "$1" =~ $r ]] && return 0; done; return 1; }
in_scope() { # cwd cmd
  local d IFS=:
  for d in $SCOPE; do
    [ -n "$d" ] || continue
    [[ "$1" == "$d" || "$1" == "$d"/* ]] && return 0
    [[ "$2" == *"$d/"* ]] && return 0
  done
  return 1
}
orphaned() { # pid
  local pp comm; pp="$(reaper_ppid "$1")" || return 1
  [[ "$INIT_PIDS" == *" $pp "* ]] && return 0
  [ -d "/proc/$pp" ] || return 0
  comm="$(cat "/proc/$pp/comm" 2>/dev/null)"
  [ "$comm" = systemd ] || [ "$comm" = init ]
}
tree_pids() { local q="$1" c; for c in $(descendants_of "$q"); do echo "$c"; tree_pids "$c"; done; }
descendants_of() {
  local want="$1" p s pp
  for p in /proc/[0-9]*; do
    s="$(cat "$p/stat" 2>/dev/null)" || continue
    s="${s##*) }"; read -r _ pp _ <<<"$s"
    [ "$pp" = "$want" ] && echo "${p#/proc/}"
  done
}
has_established() { # pid: any live descendant with an ESTABLISHED tcp socket
  local c f ino
  for c in $(tree_pids "$1"); do
    for f in /proc/"$c"/fd/*; do
      ino="$(readlink "$f" 2>/dev/null)"; case "$ino" in socket:\[*) ino="${ino#socket:[}"; ino="${ino%]}" ;; *) continue ;; esac
      awk -v i="$ino" '$4=="01" && $10==i {f=1} END{exit !f}' /proc/net/tcp /proc/net/tcp6 2>/dev/null && return 0
    done
  done
  return 1
}
elapsed() { ps -o etimes= -p "$1" 2>/dev/null | tr -d ' '; }

kill_proc() { # pid cmd
  local pid="$1" cmd="$2" st i
  st="$(reaper_starttime "$pid")"
  log "KILL  pid=$pid SIGTERM cmdline=\"$cmd\""
  kill -TERM "$pid" 2>/dev/null
  for ((i = 0; i < GRACE * 5; i++)); do [ -d "/proc/$pid" ] || break; sleep 0.2; done
  [ -d "/proc/$pid" ] || { log "DONE  pid=$pid exited after SIGTERM"; return 0; }
  if reaper_same_proc "$pid" "$st" "$cmd"; then
    log "KILL  pid=$pid SIGKILL (ignored SIGTERM for ${GRACE}s) cmdline=\"$cmd\""
    kill -KILL "$pid" 2>/dev/null
  else
    log "SKIP  pid=$pid start time/cmdline changed (PID reuse); not sending SIGKILL"
  fi
}

ME_PID=$$
for p in /proc/[0-9]*; do
  pid="${p#/proc/}"
  [ "$pid" = "$ME_PID" ] && continue
  [ "$(stat -c %u "$p" 2>/dev/null)" = "$(hy_uid)" ] || continue
  cmd="$(reaper_cmdline "$pid")"; [ -n "$cmd" ] || continue
  allowed "$cmd" || continue
  [ "$(reaper_tty "$pid")" = 0 ] || continue
  el="$(elapsed "$pid")"; [ -n "$el" ] && [ "$el" -gt "$MIN_AGE" ] || continue
  orphaned "$pid" || continue
  cwd="$(readlink "$p/cwd" 2>/dev/null)"
  in_scope "$cwd" "$cmd" || continue
  if has_established "$pid"; then log "KEEP  pid=$pid has a descendant with an established connection cmdline=\"$cmd\""; continue; fi
  if [ "$MODE" = ENABLED ]; then kill_proc "$pid" "$cmd"
  elif [ "$ENABLED" = 1 ]; then log "would kill pid=$pid (dry-run; pass --apply) age=${el}s cmdline=\"$cmd\""
  else log "would kill pid=$pid (reaper disabled; set HYGIENE_REAPER=1 and --apply) age=${el}s cmdline=\"$cmd\""; fi
done
exit 0
