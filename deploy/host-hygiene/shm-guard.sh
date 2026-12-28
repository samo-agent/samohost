#!/usr/bin/env bash
# shm-guard.sh — keep /dev/shm (tmpfs = RAM) from filling with leaked agent scratch.
#
# Default is DRY-RUN; --apply deletes. Runs every disk-guard pass and, with --nightly, as a
# nightly sweep. Cleaning starts when usage is above SHM_CLEAN_PCT (default 50) or --nightly;
# an alert goes out when usage is still above SHM_ALERT_PCT (default 80) afterwards.
#
# A top-level entry is removed only when ALL hold: not a symlink; owned by the running user
# (other users' and root's entries are never touched); not PostgreSQL.* / sem.* / this
# tool's own state; newest mtime anywhere inside older than SHM_MIN_AGE_H (6); not referenced
# by crontab/config/units; not open or mapped by any visible process, not any process cwd,
# and lsof (when installed) reports nothing — if lsof errors or times out NOTHING is deleted;
# no live postmaster.pid inside; no file owned by another user inside.
#
# Env: SHM_DIR (/dev/shm), SHM_CLEAN_PCT, SHM_ALERT_PCT, SHM_MIN_AGE_H, SHM_LSOF_TIMEOUT (20),
#      SHM_LOG, SHM_FAKE_PCT (tests only).
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HYGIENE_CONFIG="${HYGIENE_CONFIG:-${XDG_CONFIG_HOME:-$HOME/.config}/host-hygiene/config}"
# shellcheck disable=SC1090
[ -r "$HYGIENE_CONFIG" ] && . "$HYGIENE_CONFIG"
SHM_DIR="${SHM_DIR:-/dev/shm}"
export HY_ROOTS="$SHM_DIR" HY_LEAF_ROOTS=""
# shellcheck source=hygiene-lib.sh
. "$HERE/hygiene-lib.sh"

APPLY=0; NIGHTLY=0
for a in "$@"; do
  case "$a" in
    --apply) APPLY=1 ;;
    --dry-run) APPLY=0 ;;
    --nightly) NIGHTLY=1 ;;
    -h|--help) sed -n '2,16p' "$0"; exit 0 ;;
    *) echo "unknown arg: $a" >&2; exit 2 ;;
  esac
done
CLEAN_PCT="${SHM_CLEAN_PCT:-50}"; ALERT_PCT="${SHM_ALERT_PCT:-80}"; MIN_AGE_H="${SHM_MIN_AGE_H:-6}"
LSOF_T="${SHM_LSOF_TIMEOUT:-20}"
LOG="${SHM_LOG:-$HOME/logs/shm-guard.log}"
MODE=$([ "$APPLY" = 1 ] && echo APPLY || echo DRY-RUN)
mkdir -p "$(dirname "$LOG")" 2>/dev/null || true
log() { local l; l="$(date -u +%FT%TZ) [$MODE] $*"; echo "$l"; { echo "$l" >> "$LOG"; } 2>/dev/null || true; }

pct() { if [ -n "${SHM_FAKE_PCT:-}" ]; then echo "$SHM_FAKE_PCT"; else df --output=pcent "$SHM_DIR" 2>/dev/null | tail -1 | tr -dc 0-9; fi; }
[ -d "$SHM_DIR" ] || { log "ERROR $SHM_DIR missing"; exit 0; }
P="$(pct)"; P="${P:-0}"

clean() {
  local e name newest cutoff pidf pid used lsof_out rc removed=0 sz
  hy_snapshot_use
  hy_refs_load
  HY_USE="$HY_USE
$(cat /proc/[0-9]*/maps 2>/dev/null | grep -F "$SHM_DIR" | awk '{print $6}' | sort -u)"
  if command -v lsof >/dev/null 2>&1; then
    lsof_out="$(timeout -k 2 "$LSOF_T" lsof -F n +D "$SHM_DIR" 2>/dev/null)"; rc=$?
    if [ "$rc" != 0 ] && [ "$rc" != 1 ]; then log "ERROR lsof failed or timed out (rc=$rc): deleting nothing"; return 0; fi
    HY_USE="$HY_USE
$(sed -n 's/^n//p' <<<"$lsof_out")"
  fi
  cutoff="$(awk -v n="$(date +%s)" -v h="$MIN_AGE_H" 'BEGIN{print n-h*3600}')"
  while IFS= read -r -d '' e; do
    name="$(basename "$e")"
    [ -L "$e" ] && continue
    [ "$(stat -c %u "$e" 2>/dev/null)" = "$(hy_uid)" ] || continue
    case "$name" in PostgreSQL.*|sem.*|disk-guard*|host-hygiene-*|shm-guard*) continue ;; esac
    hy_referenced "$e" && { log "KEEP  $e — referenced by cron/config/units"; continue; }
    hy_in_use "$e" && { log "KEEP  $e — open, mapped or process cwd"; continue; }
    newest="$(find "$e" -printf '%T@\n' 2>/dev/null | sort -n | tail -1)"
    [ -n "$newest" ] && awk -v n="$newest" -v c="$cutoff" 'BEGIN{exit !(n>=c)}' && continue
    if [ -n "$(find "$e" ! -user "$HY_ME" -print -quit 2>/dev/null)" ]; then log "KEEP  $e — holds files of another owner"; continue; fi
    used=0
    while IFS= read -r pidf; do
      pid="$(head -1 "$pidf" 2>/dev/null | tr -dc 0-9)"
      [ -n "$pid" ] && [ -d "/proc/$pid" ] && used=1
    done < <(find "$e" -maxdepth 3 -name postmaster.pid 2>/dev/null)
    [ "$used" = 1 ] && { log "KEEP  $e — live postmaster.pid"; continue; }
    sz="$(du -sk "$e" 2>/dev/null | cut -f1)"
    if [ "$APPLY" != 1 ]; then log "would remove $e (${sz:-0} KB)"; continue; fi
    hy_path_ok "$e" || { log "WARN  refusing unsafe path $e"; continue; }
    log "TOMB path=$e kb=${sz:-0}"
    chmod -R u+rwX -- "$e" 2>/dev/null || true
    rm -rf -- "$e" 2>/dev/null
    [ ! -e "$e" ] && removed=$((removed+1)) || log "WARN  could not remove $e"
  done < <(find "$SHM_DIR" -mindepth 1 -maxdepth 1 -print0 2>/dev/null)
  log "removed $removed entries from $SHM_DIR (usage was ${P}%)"
}

if [ "$NIGHTLY" = 1 ] || [ "$P" -gt "$CLEAN_PCT" ]; then clean; P2="$(pct)"; P2="${P2:-$P}"; else P2="$P"; fi
if [ "$P2" -gt "$ALERT_PCT" ]; then
  stamp="$HYGIENE_STATE_DIR/shm-alert-stamp"
  if [ -z "$(find "$stamp" -mmin -60 2>/dev/null)" ]; then
    log "ALERT $SHM_DIR at ${P2}%"
    hy_alert "$(hostname -s): $SHM_DIR (RAM) is ${P2}% full after cleanup; something is leaking scratch there."
    mkdir -p "$HYGIENE_STATE_DIR" 2>/dev/null; touch "$stamp" 2>/dev/null || true
  fi
fi
exit 0
