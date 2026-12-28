#!/usr/bin/env bash
# workspace-gc.sh writes a per-run JSON summary the doctor check parses.
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
GC="$ROOT/workspace-gc.sh"
export GC_HOME="$H" GC_LOG="$T/gc.log" GC_RELAY_URL="" GC_SKIP_DOCKER=1 HYGIENE_STATE_DIR="$T/state"
mkdir -p "$T/state"
mk g-old feat-done; age "$W/g-old" 20
mkdir -p "$W/plain-old"; echo x > "$W/plain-old/f"; age "$W/plain-old" 20
"$GC" > /dev/null 2>&1
[ ! -e "$T/state/gc-last.json" ] && ok "dry-run does not write gc-last.json" || bad "dry-run does not write gc-last.json"
"$GC" --apply > /dev/null 2>&1
J="$T/state/gc-last.json"
jq -e 'keys==["eligible","end","errors","freed_mb","removed","start"]' "$J" >/dev/null 2>&1 && ok "keys: start,end,removed,freed_mb,eligible,errors" || bad "keys: $(cat "$J" 2>/dev/null)"
jq -e '.removed==2 and .errors==0 and .eligible==2 and (.start|test("^[0-9]{4}-")) and (.end|test("^[0-9]{4}-")) and (.freed_mb|type=="number")' "$J" >/dev/null 2>&1 && ok "values: removed=2 eligible=2 errors=0" || bad "values: $(cat "$J")"
echo "# failures are counted"
mk g-fail feat-done; echo w >> "$W/g-fail/c"; age "$W/g-fail" 20
: > "$T/notdir"; GC_BACKUP="$T/notdir/bk" "$GC" --apply > /dev/null 2>&1
jq -e '.removed==0 and .errors>=1 and .eligible>=1' "$J" >/dev/null 2>&1 && ok "backup failure => errors>=1, eligible>removed" || bad "failure counted: $(cat "$J")"
finish
