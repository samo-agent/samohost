#!/usr/bin/env bash
# reaper.sh: conservative, default-OFF reaper for leaked test-rig processes.
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
RP="$ROOT/reaper.sh"
[ -x "$RP" ] && ok "reaper.sh exists" || { bad "reaper.sh exists"; finish; exit 1; }
export HYGIENE_STATE_DIR="$T/state" REAPER_LOG="$T/reaper.log" REAPER_MIN_AGE_S=1 REAPER_GRACE_S=2 REAPER_SCOPE_DIRS="/tmp:$T"
export GC_HOME="$H"
alive() { kill -0 "$1" 2>/dev/null; }
# leak <argv0 string> [ignore-term]: orphan process whose full argv is <argv0 string>
leak() {
  local argv="$1" mode="${2:-}" out="$T/pid.$RANDOM"
  if [ "$mode" = ignoreterm ]; then
    setsid bash -c "cd '$T'; ( trap '' TERM; exec -a '$argv' sleep 300 ) & echo \$! > '$out'" </dev/null >/dev/null 2>&1
  else
    setsid bash -c "cd '$T'; ( exec -a '$argv' sleep 300 ) & echo \$! > '$out'" </dev/null >/dev/null 2>&1
  fi
  sleep 0.3; cat "$out"
}
P_HTTP="$(leak 'python3 -m http.server 8999')"
P_GIT="$(leak 'git daemon --base-path=/tmp/x')"
P_STUBBUN="$(leak 'bun /tmp/rig/my-stub-server.ts')"
P_TERMIGN="$(leak 'asciinema rec /tmp/x.cast' ignoreterm)"
P_PG="$(leak "postgres -D $T/pgdata")"
P_OTHER="$(leak 'python3 -m http.server 8998 && rm -rf /')"           # not an anchored match (shell metachars)
P_UGREP="$(leak 'ugrep -r foo /tmp')"                                  # dropped from allowlist
P_SERVE="$(leak 'serve -s build')"                                     # dropped from allowlist
P_RANDOM="$(leak 'sleep 4321')"
P_OUTSIDE="$(leak 'python3 -m http.server 8997')"                     # scope check below uses a different cwd
INIT_PARENT="$(ps -o ppid= -p "$P_HTTP" | tr -d ' ')"
export REAPER_INIT_PIDS="$INIT_PARENT"
for p in $P_HTTP $P_GIT $P_STUBBUN $P_TERMIGN $P_PG $P_OTHER $P_UGREP $P_SERVE $P_RANDOM $P_OUTSIDE; do PIDS+=("$p"); done

echo "# default OFF: with --apply but without HYGIENE_REAPER=1 nothing dies, would-kill is logged"
"$RP" --apply > "$T/r0" 2>&1
alive "$P_HTTP" && ok "reaper off: process alive" || bad "reaper off: process alive"
grep -q 'would kill' "$T/r0" && ok "dry-run lines logged" || bad "dry-run lines logged"
echo "# HYGIENE_REAPER=1 without --apply: still dry-run"
HYGIENE_REAPER=1 "$RP" > "$T/r1" 2>&1
alive "$P_HTTP" && ok "no --apply: alive" || bad "no --apply: alive"
echo "# enabled"
HYGIENE_REAPER=1 "$RP" --apply > "$T/r2" 2>&1; rc=$?
[ "$rc" = 0 ] && ok "exit 0" || bad "exit 0"
sleep 0.5
alive "$P_HTTP" && bad "http.server killed" || ok "http.server killed"
alive "$P_GIT" && bad "git daemon killed" || ok "git daemon killed"
alive "$P_STUBBUN" && bad "bun stub killed" || ok "bun stub killed"
alive "$P_TERMIGN" && bad "SIGTERM-ignoring process SIGKILLed after grace" || ok "SIGTERM-ignoring process SIGKILLed after grace"
alive "$P_PG" && bad "test postgres in scratch killed" || ok "test postgres in scratch killed"
alive "$P_OTHER" && ok "argv with shell metachars not matched (anchored)" || bad "argv with shell metachars not matched"
alive "$P_UGREP" && ok "ugrep not in allowlist" || bad "ugrep not in allowlist"
alive "$P_SERVE" && ok "serve -s not in allowlist" || bad "serve -s not in allowlist"
alive "$P_RANDOM" && ok "unlisted command untouched" || bad "unlisted command untouched"
grep -q 'python3 -m http.server 8999' "$T/reaper.log" && ok "full cmdline logged" || bad "full cmdline logged"

echo "# young processes are never touched (default 7d minimum)"
P_Y="$(leak 'python3 -m http.server 8996')"; PIDS+=("$P_Y")
REAPER_MIN_AGE_S="" HYGIENE_REAPER=1 "$RP" --apply >/dev/null 2>&1
alive "$P_Y" && ok "young process alive with the default age" || bad "young process alive"
echo "# other-user processes are never touched"
HYGIENE_TEST_UID=0 HYGIENE_REAPER=1 "$RP" --apply >/dev/null 2>&1
alive "$P_Y" && ok "other uid: untouched" || bad "other uid: untouched"
echo "# not an orphan => untouched"
setsid bash -c "cd '$T'; exec -a 'python3 -m http.server 8995' sleep 300" </dev/null >/dev/null 2>&1 & PARENT_PID=$!; PIDS+=("$PARENT_PID")
sleep 0.3
export REAPER_INIT_PIDS="1"
spawn bash -c "cd '$T'; exec -a 'python3 -m http.server 8994' sleep 300"; P_CHILD=$!
sleep 0.3
HYGIENE_REAPER=1 "$RP" --apply >/dev/null 2>&1
alive "$P_CHILD" && ok "live non-init parent => not an orphan => kept" || bad "non-orphan kept"
echo "# outside scope dirs (cwd and argv away from scratch roots) => untouched"
export REAPER_INIT_PIDS="$INIT_PARENT"
P_S="$(leak 'python3 -m http.server 8993')"; PIDS+=("$P_S")
REAPER_SCOPE_DIRS="/nonexistent-scope" HYGIENE_REAPER=1 "$RP" --apply >/dev/null 2>&1
alive "$P_S" && ok "out of scope => kept" || bad "out of scope => kept"
echo "# descendant with an established connection => kept"
PORT=$((30000 + RANDOM % 9000))
spawn python3 -c "
import socket,time
s=socket.socket(); s.bind(('127.0.0.1',$PORT)); s.listen(1); c,_=s.accept(); time.sleep(300)"
sleep 0.5
P_TALK="$(setsid bash -c "cd '$T'; ( exec -a 'python3 -m http.server 8992' bash -c 'python3 -c \"import socket,time; s=socket.create_connection((\\\"127.0.0.1\\\",$PORT)); time.sleep(300)\" & wait' ) & echo \$! > '$T/pid.talk'" </dev/null >/dev/null 2>&1; sleep 0.8; cat "$T/pid.talk")"
PIDS+=("$P_TALK")
HYGIENE_REAPER=1 "$RP" --apply >/dev/null 2>&1
alive "$P_TALK" && ok "live descendant with established connection => kept" || bad "established-connection guard"

echo "# PID reuse guard"
# shellcheck disable=SC1090
REAPER_SOURCE_ONLY=1 . "$RP"
P_R="$(leak 'python3 -m http.server 8991')"; PIDS+=("$P_R")
ST="$(reaper_starttime "$P_R")"; CMD="$(reaper_cmdline "$P_R")"
reaper_same_proc "$P_R" "$ST" "$CMD" && ok "same start time + cmdline => same process" || bad "same process recognised"
reaper_same_proc "$P_R" "$((ST+1))" "$CMD" && bad "different start time must not match" || ok "different start time => PID reused"
reaper_same_proc "$P_R" "$ST" "other cmd" && bad "different cmdline must not match" || ok "different cmdline => PID reused"
reaper_same_proc 99999999 "$ST" "$CMD" && bad "dead pid must not match" || ok "dead pid => no match"
finish
