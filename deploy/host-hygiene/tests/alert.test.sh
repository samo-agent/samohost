#!/usr/bin/env bash
# hygiene-alert.sh: loud-when-broken alert path (relay -> heal relay -> fallback -> sticky status).
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
AL="$ROOT/hygiene-alert.sh"
export HYGIENE_STATE_DIR="$T/state"; mkdir -p "$T/state"
export HYGIENE_ALERT_TIMEOUT=3
S="$T/state/alert-status.json"
unset HYGIENE_ALERT_URL HYGIENE_ALERT_CMD HYGIENE_ALERT_FALLBACK_CMD HYGIENE_RELAY_UNIT HYGIENE_SYSTEMCTL
[ -x "$AL" ] && ok "hygiene-alert.sh exists" || { bad "hygiene-alert.sh exists"; finish; exit 1; }

# systemctl stub: `start relay.service` brings the relay back (creates $T/relay-up)
cat > "$T/stub/systemctl" <<STUB
#!/usr/bin/env bash
echo "\$*" >> "$T/sc.calls"
case "\$*" in *"start relay.service"*) touch "$T/relay-up";; esac
exit 0
STUB
chmod +x "$T/stub/systemctl"

echo "# success path (CMD)"
HYGIENE_ALERT_CMD="cat > $T/got" "$AL" "disk is 97 percent"; rc=$?
[ "$rc" = 0 ] && ok "exit 0" || bad "exit 0"
grep -q 'disk is 97 percent' "$T/got" && ok "CMD receives the text on stdin" || bad "CMD receives the text on stdin"
jq -e '.ok==true and .consecutive_fail==0 and (.last_ok|length>0)' "$S" >/dev/null 2>&1 && ok "status ok after success" || bad "status ok after success"
jq -e 'keys==["consecutive_fail","last_error","last_fail","last_ok","ok"]' "$S" >/dev/null 2>&1 && ok "status has exactly the documented keys" || bad "status keys: $(cat "$S")"

echo "# URL success"
PORT=$((20000 + RANDOM % 20000))
python3 - "$PORT" "$T/relay.body" <<'PY' & PIDS+=($!)
import sys, http.server
port, out = int(sys.argv[1]), sys.argv[2]
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        open(out, "wb").write(self.rfile.read(int(self.headers["Content-Length"])))
        self.send_response(200); self.end_headers(); self.wfile.write(b'{"ok":true}')
    def log_message(self, *a): pass
http.server.HTTPServer(("127.0.0.1", port), H).handle_request()
PY
sleep 0.6
HYGIENE_ALERT_URL="http://127.0.0.1:$PORT/x" "$AL" "via url"
jq -e '.text=="via url"' "$T/relay.body" >/dev/null 2>&1 && ok "URL: POST {text}" || bad "URL: POST {text}"

echo "# relay down: sticky status, fallback, never fails the caller"
DEAD=$((41000 + RANDOM % 5000))
export HYGIENE_ALERT_URL="http://127.0.0.1:$DEAD/x"
start=$SECONDS
HYGIENE_ALERT_FALLBACK_CMD="cat > $T/fallback" "$AL" "relay is dead"; rc=$?
[ "$rc" = 0 ] && ok "exit 0 when relay fails" || bad "exit 0 when relay fails"
[ $((SECONDS-start)) -lt 15 ] && ok "returns promptly" || bad "returns promptly"
jq -e '.ok==false and .consecutive_fail==1 and (.last_fail|length>0) and (.last_error|length>0)' "$S" >/dev/null 2>&1 && ok "sticky status: failed once" || bad "sticky status: failed once: $(cat "$S")"
grep -q 'relay is dead' "$T/fallback" && ok "fallback channel got the text" || bad "fallback channel got the text"
"$AL" "again" ; jq -e '.consecutive_fail==2' "$S" >/dev/null 2>&1 && ok "consecutive_fail increments" || bad "consecutive_fail increments"

echo "# relay unit is self-healed and the send retried"
rm -f "$T/fallback" "$T/relay-up"; : > "$T/sc.calls"
HYGIENE_ALERT_CMD="test -e $T/relay-up && cat > $T/healed.got" HYGIENE_RELAY_UNIT=relay.service HYGIENE_ALERT_FALLBACK_CMD="cat > $T/fallback" \
  HYGIENE_SYSTEMCTL="$T/stub/systemctl" HYGIENE_STATE_DIR="$T/state" HEAL_SCOPES=user HYGIENE_ALERT_URL="" "$AL" "heal me"
grep -q 'reset-failed relay.service' "$T/sc.calls" && grep -q 'start relay.service' "$T/sc.calls" && ok "relay unit reset-failed + started" || { bad "relay unit reset-failed + started"; cat "$T/sc.calls"; }
grep -q 'heal me' "$T/healed.got" 2>/dev/null && ok "retry after heal delivers" || bad "retry after heal delivers"
[ ! -e "$T/fallback" ] && ok "fallback not used when the retry works" || bad "fallback not used when the retry works"
jq -e '.ok==true and .consecutive_fail==0' "$S" >/dev/null 2>&1 && ok "status back to ok" || bad "status back to ok"

echo "# a hanging relay never blocks the caller"
start=$SECONDS
HYGIENE_ALERT_CMD="sleep 60" HYGIENE_ALERT_URL="" HYGIENE_ALERT_TIMEOUT=2 "$AL" "slow"; rc=$?
[ "$rc" = 0 ] && [ $((SECONDS-start)) -lt 20 ] && ok "timeout bounds the send" || bad "timeout bounds the send (took $((SECONDS-start))s)"
jq -e '.ok==false' "$S" >/dev/null 2>&1 && ok "timeout recorded as failure" || bad "timeout recorded as failure"

echo "# a crashing / missing relay command never crashes the caller"
HYGIENE_ALERT_CMD="/nonexistent/relay-cmd" HYGIENE_ALERT_URL="" "$AL" "x"; [ "$?" = 0 ] && ok "missing command: exit 0" || bad "missing command: exit 0"

echo "# state dir unwritable (full disk): status falls back to the secondary dir"
: > "$T/notadir"
HYGIENE_STATE_DIR="$T/notadir/sub" HYGIENE_STATE_FALLBACK="$T/shmstate" HYGIENE_ALERT_CMD="false" HYGIENE_ALERT_URL="" "$AL" "disk full"; [ "$?" = 0 ] && ok "exit 0 with unwritable state dir" || bad "exit 0 with unwritable state dir"
[ -s "$T/shmstate/alert-status.json" ] && ok "status written to fallback dir" || bad "status written to fallback dir"

echo "# disk-guard: a broken alert path never crashes or blocks the guard"
mkdir -p "$T/tmp" "$T/gstate"
cat > "$T/stub/docker" <<'STUB'
#!/usr/bin/env bash
exit 0
STUB
chmod +x "$T/stub/docker"
start=$SECONDS
GC_HOME="$H" GUARD_LOG="$T/guard.log" GUARD_STATE_DIR="$T/gstate" GUARD_TMP_DIR="$T/tmp" GUARD_T1_MB=999999999 GUARD_T2_MB=0 \
  GUARD_FLOOR_MB=999999999 GUARD_GC_BIN=/bin/true GUARD_SHM_BIN=/bin/true HYGIENE_ALERT_URL="http://127.0.0.1:$DEAD/x" HYGIENE_STATE_DIR="$T/state2" \
  HYGIENE_ALERT_FALLBACK_CMD="cat > $T/guard.fallback" "$ROOT/disk-guard.sh" --apply; rc=$?
[ "$rc" = 0 ] && ok "guard exits 0 though the relay is dead" || bad "guard exits 0 though the relay is dead (rc=$rc)"
[ $((SECONDS-start)) -lt 30 ] && ok "guard not blocked by the relay" || bad "guard not blocked by the relay"
jq -e '.ok==false' "$T/state2/alert-status.json" >/dev/null 2>&1 && ok "guard failure is in the sticky status file" || bad "guard failure is in the sticky status file"
grep -q 'free' "$T/guard.fallback" 2>/dev/null && ok "guard alert reached the fallback channel" || bad "guard alert reached the fallback channel"
finish
