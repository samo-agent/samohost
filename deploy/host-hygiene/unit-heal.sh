#!/usr/bin/env bash
# unit-heal.sh — restart allowlisted, enabled, long-running systemd units that died.
#
# Default is DRY-RUN; pass --apply to act. No sudo: system units can only be healed when this
# runs with enough rights (a root timer with HEAL_SCOPES=system, or a polkit rule); otherwise
# the failed start is logged and alerted, which is what the doctor check keys on.
#
# A unit is healed when ALL hold: its name matches HEAL_UNITS (globs, default
# "novnc vncserver@* <HYGIENE_RELAY_UNIT>"), it is enabled, not masked, Type != oneshot, and it
# is `failed` or `inactive` with Result=dependency. Units stopped cleanly (inactive,
# Result=success) are left alone. `reset-failed` runs before `start` so units stuck on
# start-limit-hit can come back; our own rate limit (HEAL_MAX_PER_HOUR, default 3 attempts per
# unit per hour, persisted in $HYGIENE_STATE_DIR/unit-heal.tsv) bounds the retries.
#
# Options: --apply  --scope system|user (repeatable; default HEAL_SCOPES="system user")
#          --unit NAME  heal exactly that unit (used by hygiene-alert.sh for the relay),
#                       skipping the state checks but keeping the rate limit
#          --quiet      do not send alerts (avoids alert -> heal -> alert loops)
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HYGIENE_CONFIG="${HYGIENE_CONFIG:-${XDG_CONFIG_HOME:-$HOME/.config}/host-hygiene/config}"
# shellcheck disable=SC1090
[ -r "$HYGIENE_CONFIG" ] && . "$HYGIENE_CONFIG"
# shellcheck source=hygiene-lib.sh
. "$HERE/hygiene-lib.sh"

APPLY=0; QUIET=0; ONLY=""; SCOPES=()
while [ $# -gt 0 ]; do
  case "$1" in
    --apply) APPLY=1 ;;
    --dry-run) APPLY=0 ;;
    --quiet) QUIET=1 ;;
    --scope) shift; SCOPES+=("${1:-}") ;;
    --unit) shift; ONLY="${1:-}" ;;
    -h|--help) sed -n '2,19p' "$0"; exit 0 ;;
    *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
  shift
done
[ ${#SCOPES[@]} -gt 0 ] || read -r -a SCOPES <<<"${HEAL_SCOPES:-system user}"
SYSTEMCTL="${HYGIENE_SYSTEMCTL:-systemctl}"
RELAY="${HYGIENE_RELAY_UNIT:-}"
ALLOW="${HEAL_UNITS:-novnc vncserver@* ${RELAY%.service}}"
MAX="${HEAL_MAX_PER_HOUR:-3}"
LOG="${UH_LOG:-$HOME/logs/unit-heal.log}"
MODE=$([ "$APPLY" = 1 ] && echo APPLY || echo DRY-RUN)
mkdir -p "$(dirname "$LOG")" 2>/dev/null || true
log() { local l; l="$(date -u +%FT%TZ) [$MODE] $*"; echo "$l"; { echo "$l" >> "$LOG"; } 2>/dev/null || true; }
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
export DBUS_SESSION_BUS_ADDRESS="${DBUS_SESSION_BUS_ADDRESS:-unix:path=$XDG_RUNTIME_DIR/bus}"

sc() { local scope="$1"; shift; if [ "$scope" = user ]; then "$SYSTEMCTL" --user "$@"; else "$SYSTEMCTL" "$@"; fi; }
allowed() { local n="${1%.service}" p; for p in $ALLOW; do
  # shellcheck disable=SC2053
  [[ "$n" == $p || "$1" == $p ]] && return 0; done; return 1; }
prop() { sed -n "s/^$1=//p" <<<"$2" | head -1; }

STATE_FILE="$(hy_state_path unit-heal.tsv)"
STATE=""; [ -n "$STATE_FILE" ] && STATE="$(cat "$STATE_FILE" 2>/dev/null)"
NOW="$(date +%s)"
# keep only attempts from the last hour
STATE="$(awk -F'\t' -v c="$((NOW-3600))" '$1>c' <<<"$STATE")"
attempts() { awk -F'\t' -v s="$1" -v u="$2" '$2==s && $3==u' <<<"$STATE" | wc -l | tr -d ' '; }
record() { STATE="${STATE:+$STATE
}$NOW	$1	$2"; hy_state_write unit-heal.tsv "$STATE" || log "WARN  cannot persist attempt state"; }

heal() { # scope unit force(0/1)
  local scope="$1" u="$2" force="$3" show type active result load enabled n alerttext st
  if [ "$force" != 1 ]; then
    show="$(sc "$scope" show "$u" -p Type -p ActiveState -p Result -p LoadState -p UnitFileState 2>/dev/null)"
    type="$(prop Type "$show")"; active="$(prop ActiveState "$show")"; result="$(prop Result "$show")"
    load="$(prop LoadState "$show")"; enabled="$(prop UnitFileState "$show")"
    [ "$load" = masked ] && return 0
    [ "$enabled" = enabled ] || return 0
    [ "$type" = oneshot ] && return 0
    case "$active:$result" in
      failed:*|inactive:dependency) ;;
      *) return 0 ;;
    esac
  else
    active="?"; result="?"
  fi
  n="$(attempts "$scope" "$u")"
  if [ "$n" -ge "$MAX" ]; then log "RATE  $scope/$u already attempted $n times this hour; waiting"; return 0; fi
  if [ "$APPLY" != 1 ]; then log "would heal $scope/$u (state=$active result=$result)"; return 0; fi
  record "$scope" "$u"
  sc "$scope" reset-failed "$u" >/dev/null 2>&1 || true
  if sc "$scope" start "$u" >/dev/null 2>&1; then st=ok; else st=FAILED; fi
  log "HEAL  $scope/$u (was $active/$result): reset-failed + start -> $st (attempt $((n+1))/$MAX)"
  alerttext="unit-heal on $(hostname -s): $scope unit $u was $active/$result; reset-failed + start -> $st (attempt $((n+1))/$MAX this hour)"
  [ "$st" = FAILED ] && [ $((n+1)) -ge "$MAX" ] && alerttext="$alerttext; giving up until the hour rolls over"
  [ "$QUIET" = 1 ] || hy_alert "$alerttext"
}

for scope in "${SCOPES[@]}"; do
  [ "$scope" = system ] || [ "$scope" = user ] || { log "WARN  bad scope '$scope'"; continue; }
  if [ -n "$ONLY" ]; then heal "$scope" "${ONLY%.service}.service" 1; continue; fi
  while read -r u _; do
    [ -n "$u" ] && allowed "$u" || continue
    heal "$scope" "$u" 0
  done < <(sc "$scope" list-units --type=service --all --plain --no-legend 2>/dev/null)
done
exit 0
