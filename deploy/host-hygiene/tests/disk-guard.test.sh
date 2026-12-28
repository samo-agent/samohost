#!/usr/bin/env bash
# Suite for disk-guard.sh. All thresholds forced via env so no real disk state matters.
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
DG="$ROOT/disk-guard.sh"
mkdir -p "$T/tmp" "$T/state"
cat > "$T/stub/docker" <<'STUB'
#!/usr/bin/env bash
exit 0
STUB
chmod +x "$T/stub/docker"
export GC_HOME="$H" GUARD_LOG="$T/guard.log" GUARD_STATE_DIR="$T/state" GUARD_TMP_DIR="$T/tmp" \
  GUARD_T1_MB=999999999 GUARD_T2_MB=0 GUARD_FLOOR_MB=0 GUARD_GC_BIN=/bin/true HYGIENE_ALERT_URL=""
mkdir -p "$T/tmp/old-entry"; echo x > "$T/tmp/old-entry/f"; age "$T/tmp/old-entry" 10
mkdir -p "$T/tmp/new-entry"; echo x > "$T/tmp/new-entry/f"

"$DG" > "$T/dry.out" 2>&1
exists "$T/tmp/old-entry" "no flag = dry-run: nothing removed"
"$DG" --dry-run > /dev/null 2>&1
exists "$T/tmp/old-entry" "--dry-run: nothing removed"
"$DG" --apply > "$T/apply.out" 2>&1
missing "$T/tmp/old-entry" "--apply removes old tmp entry"
exists "$T/tmp/new-entry" "--apply keeps young tmp entry"
echo "# /dev/shm is checked on every run, even when the root disk is healthy"
cat > "$T/shmstub" <<STUB
#!/usr/bin/env bash
echo "\$*" >> "$T/shm.calls"
STUB
chmod +x "$T/shmstub"
: > "$T/shm.calls"
GUARD_SHM_BIN="$T/shmstub" GUARD_T1_MB=0 "$DG" --apply >/dev/null 2>&1
grep -qx -- '--apply' "$T/shm.calls" && ok "apply run: shm-guard --apply even with a healthy disk" || { bad "apply run: shm-guard --apply even with a healthy disk"; cat "$T/shm.calls"; }
: > "$T/shm.calls"
GUARD_SHM_BIN="$T/shmstub" GUARD_T1_MB=0 "$DG" >/dev/null 2>&1
! grep -q -- '--apply' "$T/shm.calls" && [ -s "$T/shm.calls" ] && ok "dry-run: shm-guard called without --apply" || bad "dry-run: shm-guard called without --apply"
finish
