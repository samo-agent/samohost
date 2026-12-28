#!/bin/bash
# disk-guard.sh — keeps / from filling up (policy: never reach 99%,
# keep at least 7 GB free; the disk hit 100% over the 10-04/05 weekend and broke
# the agents, the pollers and the npm-global install).
# Runs from cron every 5 minutes. Tiers, each only while free space is still low:
#   1 (< 8 GB): /tmp entries owned by the running user, untouched 72h, not open by any process;
#               docker stopped containers, unused images and build cache older than 24h,
#               unused anonymous volumes
#   2 (< 6 GB): the same /tmp rule at 24h; workspace-gc.sh --apply with a 24h age
#               and a 7-day hard age (GC_OLD_D=7; nightly run uses 14)
#               (at most once an hour: each run makes ~100 GitLab API calls)
#   alert (< 7 GB after both): the alert relay (HYGIENE_ALERT_URL) (at most
#               once an hour, every 10 min under 2 GB) and "$STATE/disk-guard-alert.txt"
# Freed sizes are measured: du before and after each rm, df before and after each step.
# A /tmp path that rm cannot fully remove is logged as FAIL once, listed in
# /dev/shm/disk-guard-unremovable and in the alert, and retried after 24h.
# State lives in /dev/shm, which stays writable when / is full. Log lines that
# cannot go to ~/logs go to /dev/shm/disk-guard.log.
# Default (and --dry-run) only lists tier-1 /tmp candidates; --apply is required to delete.
# Cron must call it with --apply.
set -u
# optional config file (KEY=value shell syntax), env vars win over it
HYGIENE_CONFIG="${HYGIENE_CONFIG:-${XDG_CONFIG_HOME:-$HOME/.config}/host-hygiene/config}"
# shellcheck disable=SC1090
[ -r "$HYGIENE_CONFIG" ] && . "$HYGIENE_CONFIG"
HOME_DIR="${GC_HOME:-$HOME}"
ME="$(id -un)"
LOG="${GUARD_LOG:-$HOME_DIR/logs/disk-guard.log}"
STATE="${GUARD_STATE_DIR:-/dev/shm}"      # must stay writable when / is full
SHMLOG="$STATE/disk-guard.log"
FAILED="$STATE/disk-guard-unremovable"   # lines: epoch<TAB>KB left<TAB>path
GC_STAMP="$STATE/disk-guard-last-gc"
GC_BIN="${GUARD_GC_BIN:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/workspace-gc.sh}"
DF_PATH="${GUARD_DF_PATH:-/}"
TMP_DIR="${GUARD_TMP_DIR:-/tmp}"
FLOOR_MB="${GUARD_FLOOR_MB:-7168}"
SHM_BIN="${GUARD_SHM_BIN:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/shm-guard.sh}"
# shellcheck source=hygiene-lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/hygiene-lib.sh"
# Destructive by explicit flag only: no flag / --dry-run lists tier-1 /tmp candidates and exits.
DRY=1
for _a in "$@"; do
  case "$_a" in
    --apply) DRY=0 ;;
    --dry-run) DRY=1 ;;
    *) echo "unknown arg: $_a" >&2; exit 2 ;;
  esac
done
T1_MB="${GUARD_T1_MB:-8192}"
T2_MB="${GUARD_T2_MB:-6144}"
free_kb() { df -k --output=avail "$DF_PATH" | tail -1 | tr -dc 0-9; }
free_mb() { echo $(( $(free_kb) / 1024 )); }
mb() { awk -v k="$1" 'BEGIN{v=k/1024; if (v > -0.05 && v < 0.05) v=0; printf "%.1f", v}'; }
ts() { date -u +%FT%TZ; }
log() {
  local line; line="$(ts) $*"
  { echo "$line" >> "$LOG"; } 2>/dev/null || echo "$line" >> "$SHMLOG"
}

# Keep only failures younger than 24h whose path still exists.
prune_failed() {
  local now cut tmp
  [ -s "$FAILED" ] || return 0
  now=$(date +%s); cut=$((now - 86400)); tmp="$FAILED.tmp"
  : > "$tmp"
  while IFS=$'\t' read -r t k p; do
    [ "$t" -gt "$cut" ] 2>/dev/null && [ -e "$p" ] && printf '%s\t%s\t%s\n' "$t" "$k" "$p" >> "$tmp"
  done < "$FAILED"
  mv -f "$tmp" "$FAILED"
}
failed_recently() { [ -s "$FAILED" ] && cut -f3- "$FAILED" | grep -qxF -- "$1"; }

clean_tmp() {  # $1 = age in hours
  local age=$1 inuse e before left err nerr
  inuse=$( { lsof -u "$ME" -Fn 2>/dev/null | sed -n "s#^n\\($TMP_DIR/[^/]*\\).*#\\1#p"
             for p in /proc/[0-9]*; do readlink "$p/cwd" 2>/dev/null; done | sed -n "s#^\\($TMP_DIR/[^/]*\\).*#\\1#p"; } | sort -u )
  for e in "$TMP_DIR"/* "$TMP_DIR"/.[!.]*; do
    [ -e "$e" ] || continue
    [ "$(stat -c %U "$e" 2>/dev/null)" = "$ME" ] || continue
    case "$e" in "$TMP_DIR"/claude-"$(id -u)"|"$TMP_DIR"/openclaw-"$(id -u)"|"$TMP_DIR"/.X*|"$TMP_DIR"/.ICE*|"$TMP_DIR"/tmux-*|"$TMP_DIR"/systemd-*|"$TMP_DIR"/snap-*) continue;; esac
    grep -qxF "$e" <<<"$inuse" && continue
    [ -n "$(find "$e" -newermt "-${age} hours" -print -quit 2>/dev/null)" ] && continue
    if failed_recently "$e"; then
      [ "$DRY" = 1 ] && echo "$e skipped: rm failed within 24h"
      continue
    fi
    before=$(du -sk "$e" 2>/dev/null | cut -f1); before=${before:-0}
    if [ "$DRY" = 1 ]; then echo "$e $(mb "$before")MB"; continue; fi
    err=$(rm -rf -- "$e" 2>&1)
    if [ -e "$e" ]; then
      left=$(du -sk "$e" 2>/dev/null | cut -f1); left=${left:-0}
      nerr=$(grep -c . <<<"$err")
      log "FAIL $e freed=$(mb $((before - left)))MB left=$(mb "$left")MB (tmp ${age}h; $nerr rm errors, first: ${err%%$'\n'*}); next try after 24h"
      printf '%s\t%s\t%s\n' "$(date +%s)" "$left" "$e" >> "$FAILED"
    else
      log "RM $e freed=$(mb "$before")MB (tmp ${age}h)"
    fi
  done
}

step() {  # $1 = label, rest = command; logs the command's last line and the df change
  local label=$1 a out; shift
  a=$(free_kb)
  out=$("$@" 2>&1 | tail -1)
  log "$label: ${out//$'\t'/ } (freed $(mb $(( $(free_kb) - a )))MB)"
}

clean_docker() {
  step "DOCKER containers" docker container prune -f --filter until=24h
  step "DOCKER images" docker image prune -af --filter until=24h
  step "DOCKER build cache" docker builder prune -af --filter until=24h
  step "DOCKER volumes" docker volume prune -f
}

run_workspace_gc() {
  local a l
  if [ -n "$(find "$GC_STAMP" -mmin -60 2>/dev/null)" ]; then
    log "workspace-gc: skipped, last run under 60 min ago"; return
  fi
  touch "$GC_STAMP"
  a=$(free_kb)
  # Full output goes to workspace-gc.log; keep only the summary and warnings here.
  while IFS= read -r l; do log "workspace-gc: ${l#* }"; done < <(
    GC_HOME="$HOME_DIR" GC_AGE_H=24 GC_OLD_D=7 "$GC_BIN" --apply 2>&1 | grep -E 'SUMMARY|WARN|another workspace-gc')
  log "workspace-gc: freed $(mb $(( $(free_kb) - a )))MB"
}

alert() {  # $1 = free MB, $2 = freed KB this run
  local f=$1 freed=$2 stamp="$STATE/disk-guard-last-alert" every=60 stuck img top text p
  [ "$f" -lt 2048 ] && every=10
  stuck=$( [ -s "$FAILED" ] && sort -t$'\t' -k2,2nr "$FAILED" | head -5 |
           awk -F'\t' '{printf "%s%s (%.0f MB)", (NR>1?", ":""), $3, $2/1024}' )
  img=$(docker system df --format '{{.Type}} {{.Reclaimable}}' 2>/dev/null | sed -n 's/^Images //p')
  text="$(hostname -s) disk: only ${f} MB free after disk-guard cleanup (floor 7 GB). This run freed $(mb "$freed") MB."
  [ -n "$stuck" ] && text="$text rm failed (root-owned or read-only files, remove by hand): $stuck."
  [ -n "$img" ] && text="$text Unused docker images: $img reclaimable; docker image prune -a needs the owner's words."
  echo "$(ts) $text" > "$STATE/disk-guard-alert.txt"
  log "ALERT free=${f}MB freed=$(mb "$freed")MB"
  [ -n "$(find "$stamp" -mmin -"$every" 2>/dev/null)" ] && return
  top=$(docker ps --format '{{.Names}} {{.RunningFor}}' 2>/dev/null | head -8 | tr '\n' ';')
  # hy_alert never fails or blocks (bounded, status in alert-status.json); an alert problem
  # must not stop the guard.
  hy_alert ":warning: $text Running containers: $top"
  p="$(hy_state_path alert-status.json)"
  if [ -n "$p" ] && [ "$(jq -r '.ok' "$p" 2>/dev/null)" = true ]; then
    touch "$stamp" 2>/dev/null; log "ALERT sent"
  else
    log "ALERT delivery FAILED (see alert-status.json); retry next run"
  fi
}

run_shm() {  # /dev/shm is RAM: checked on every run, whatever the root disk looks like
  local a=(); [ "$DRY" = 0 ] && a=(--apply)
  timeout -k 5 "${GUARD_SHM_TIMEOUT:-120}" "$SHM_BIN" "${a[@]}" >/dev/null 2>&1 || log "WARN  shm-guard failed or timed out"
}

prune_failed
run_shm
if [ "$DRY" = 1 ]; then clean_tmp 72; exit 0; fi
f0k=$(free_kb); f=$((f0k / 1024))
[ "$f" -ge "$T1_MB" ] && { rm -f "$STATE/disk-guard-alert.txt"; exit 0; }
# Rotate at 20 MB so the guard's own log cannot fill the disk.
[ "$(stat -c %s "$LOG" 2>/dev/null || echo 0)" -gt 20971520 ] && mv -f "$LOG" "$LOG.1"
log "start free=${f}MB"
clean_tmp 72; clean_docker
f=$(free_mb)
if [ "$f" -lt "$T2_MB" ]; then
  log "tier 2 free=${f}MB"
  clean_tmp 24
  run_workspace_gc
fi
freed=$(( $(free_kb) - f0k )); f=$(free_mb)
log "end free=${f}MB freed=$(mb "$freed")MB"
[ "$f" -lt "$FLOOR_MB" ] && alert "$f" "$freed"
exit 0
