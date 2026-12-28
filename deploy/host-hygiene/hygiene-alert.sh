#!/usr/bin/env bash
# hygiene-alert.sh "<text>" — loud-when-broken alert delivery. Always exits 0 and is
# time-bounded: an alert problem must never crash or block the caller (the disk guard).
#
# Channels (no tokens live in this repo; set them in the config file / environment):
#   HYGIENE_ALERT_CMD          shell command; receives the text on stdin (and in
#                              $HYGIENE_ALERT_TEXT). Wins over HYGIENE_ALERT_URL.
#   HYGIENE_ALERT_URL          webhook; receives POST {"text": "..."}
#   HYGIENE_ALERT_FALLBACK_CMD secondary channel (e.g. wall, a direct webhook); used
#                              only when the primary channel failed
#   HYGIENE_RELAY_UNIT         systemd unit of the relay; on failure it is reset-failed
#                              + started (unit-heal.sh) and the send retried once
#   HYGIENE_RELAY_SCOPE        user (default) | system
#   HYGIENE_ALERT_TIMEOUT      seconds per send (default 10)
# Sticky status: $HYGIENE_STATE_DIR/alert-status.json
#   {"ok":bool,"last_ok":iso,"last_fail":iso,"consecutive_fail":n,"last_error":str}
# (falls back to a tmpfs dir when the state dir is not writable, e.g. full disk).
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HYGIENE_CONFIG="${HYGIENE_CONFIG:-${XDG_CONFIG_HOME:-$HOME/.config}/host-hygiene/config}"
# shellcheck disable=SC1090
[ -r "$HYGIENE_CONFIG" ] && . "$HYGIENE_CONFIG" 2>/dev/null
# shellcheck source=hygiene-lib.sh
. "$HERE/hygiene-lib.sh" 2>/dev/null || exit 0
TEXT="${1:-}"
[ -n "$TEXT" ] || exit 0
TMO="${HYGIENE_ALERT_TIMEOUT:-10}"
ERR=""

send_once() { # 0 ok, 1 failed (ERR set), 2 no primary channel configured
  local out rc
  ERR=""
  if [ -n "${HYGIENE_ALERT_CMD:-}" ]; then
    out="$(printf '%s' "$TEXT" | HYGIENE_ALERT_TEXT="$TEXT" timeout -k 1 "$TMO" bash -c "$HYGIENE_ALERT_CMD" 2>&1)"; rc=$?
  elif [ -n "${HYGIENE_ALERT_URL:-}" ]; then
    local body; body="$(jq -cn --arg t "$TEXT" '{text:$t}' 2>/dev/null)" || body="{\"text\":\"alert\"}"
    out="$(printf '%s' "$body" | timeout -k 1 "$((TMO + 2))" curl -sf -m "$TMO" -o /dev/null -X POST -H 'Content-Type: application/json' --data-binary @- "$HYGIENE_ALERT_URL" 2>&1)"; rc=$?
  else
    return 2
  fi
  if [ "$rc" != 0 ]; then ERR="${out:-exit $rc}"; ERR="${ERR:0:200}"; [ "$rc" = 124 ] && ERR="timeout after ${TMO}s ${ERR}"; return 1; fi
  return 0
}

write_status() { # ok(true|false) error
  local p ok="$1" err="$2" last_ok="" last_fail="" n=0 now json
  now="$(hy_now_iso)"
  p="$(hy_state_path alert-status.json)"
  if [ -n "$p" ]; then
    last_ok="$(jq -r '.last_ok // ""' "$p" 2>/dev/null)"; last_fail="$(jq -r '.last_fail // ""' "$p" 2>/dev/null)"; n="$(jq -r '.consecutive_fail // 0' "$p" 2>/dev/null)"
  fi
  if [ "$ok" = true ]; then last_ok="$now"; n=0; err=""; else last_fail="$now"; n=$((n + 1)); fi
  json="$(jq -cn --argjson ok "$ok" --arg lo "$last_ok" --arg lf "$last_fail" --argjson n "${n:-0}" --arg e "$err" \
          '{ok:$ok,last_ok:$lo,last_fail:$lf,consecutive_fail:$n,last_error:$e}' 2>/dev/null)" || return 0
  hy_state_write alert-status.json "$json" || echo "hygiene-alert: cannot write status file" >&2
}

send_once; rc=$?
if [ "$rc" = 2 ]; then
  if [ -n "${HYGIENE_ALERT_FALLBACK_CMD:-}" ]; then printf '%s' "$TEXT" | timeout -k 1 "$TMO" bash -c "$HYGIENE_ALERT_FALLBACK_CMD" >/dev/null 2>&1; fi
  exit 0
fi
if [ "$rc" != 0 ] && [ -n "${HYGIENE_RELAY_UNIT:-}" ]; then
  timeout -k 2 40 "$HERE/unit-heal.sh" --apply --quiet --scope "${HYGIENE_RELAY_SCOPE:-user}" --unit "$HYGIENE_RELAY_UNIT" >/dev/null 2>&1
  sleep "${HYGIENE_HEAL_WAIT:-1}"
  FIRST_ERR="$ERR"
  send_once; rc=$?
  [ "$rc" != 0 ] && ERR="${ERR:-$FIRST_ERR}"
fi
if [ "$rc" = 0 ]; then
  write_status true ""
else
  write_status false "$ERR"
  if [ -n "${HYGIENE_ALERT_FALLBACK_CMD:-}" ]; then
    printf '%s' "$TEXT" | timeout -k 1 "$TMO" bash -c "$HYGIENE_ALERT_FALLBACK_CMD" >/dev/null 2>&1 || echo "hygiene-alert: fallback channel failed too" >&2
  fi
fi
exit 0
