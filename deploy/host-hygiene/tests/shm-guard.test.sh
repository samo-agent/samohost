#!/usr/bin/env bash
# shm-guard.sh: keeps /dev/shm (RAM) from filling with agent scratch.
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
SG="$ROOT/shm-guard.sh"
[ -x "$SG" ] && ok "shm-guard.sh exists" || { bad "shm-guard.sh exists"; finish; exit 1; }
SHM="$T/shm"; mkdir -p "$SHM" "$T/state"
export GC_HOME="$H" HYGIENE_STATE_DIR="$T/state" SHM_DIR="$SHM" SHM_LOG="$T/shm.log" HYGIENE_ALERT_CMD="cat >> $T/alerts"
export GC_ROOTS="$SHM"
mkent() { mkdir -p "$SHM/$1"; echo x > "$SHM/$1/f"; age "$SHM/$1" "${2:-1}"; }   # days; 1d = older than 6h
mkent old-scratch; mkent young-scratch; touch_now "$SHM/young-scratch"
mkent PostgreSQL.12345; mkent sem-dir; mkdir -p "$SHM/x"; : > "$SHM/sem.lockfile"; touch -d "3 days ago" "$SHM/sem.lockfile"
mkent mixed; touch "$SHM/mixed/fresh-file"                        # old dir, fresh file inside
mkent open-file; spawn bash -c "exec 3<'$SHM/open-file/f'; exec sleep 300"
mkent cwd-dir;   spawn bash -c "cd '$SHM/cwd-dir' && exec sleep 300"
mkent mapped-dir; ( cd "$SHM/mapped-dir" && head -c 4096 /dev/zero > map.bin ); age "$SHM/mapped-dir" 1
spawn python3 -c "
import mmap,sys,time
f=open('$SHM/mapped-dir/map.bin','r+b'); m=mmap.mmap(f.fileno(),0); f.close(); time.sleep(300)"
mkent pg-live; echo "ignored" > "$SHM/pg-live/postmaster.pid"
spawn bash -c "exec sleep 300"; LIVE_PID=$!; printf '%s\n/x\n' "$LIVE_PID" > "$SHM/pg-live/postmaster.pid"; age "$SHM/pg-live" 1
mkent pg-stale; printf '99999999\n/x\n' > "$SHM/pg-stale/postmaster.pid"; age "$SHM/pg-stale" 1
mkent ref-dir;  echo "*/5 * * * * $SHM/ref-dir/run.sh" > "$T/crontab"
mkdir -p "$T/outside"; echo o > "$T/outside/f"; ln -s "$T/outside" "$SHM/link-out"
mkent keep-state; mv "$SHM/keep-state" "$SHM/disk-guard-last-gc"
sleep 0.5

echo "# below the threshold and not nightly: no action"
SHM_FAKE_PCT=10 "$SG" --apply > "$T/o1" 2>&1
exists "$SHM/old-scratch" "10% used: nothing removed"
echo "# dry-run default"
SHM_FAKE_PCT=60 "$SG" > "$T/o2" 2>&1
exists "$SHM/old-scratch" "no --apply: nothing removed"
grep -q 'old-scratch' "$T/o2" && ok "dry-run lists candidates" || bad "dry-run lists candidates"
echo "# over 50%: clean"
SHM_FAKE_PCT=60 "$SG" --apply > "$T/o3" 2>&1; rc=$?
[ "$rc" = 0 ] && ok "exit 0" || bad "exit 0 (rc=$rc)"
missing "$SHM/old-scratch" "old entry removed"
exists "$SHM/young-scratch" "entry younger than 6h kept"
exists "$SHM/PostgreSQL.12345" "PostgreSQL.* never removed"
exists "$SHM/sem.lockfile" "sem.* never removed"
exists "$SHM/mixed" "old dir with a fresh file inside kept (newest mtime in entry)"
exists "$SHM/open-file" "entry with an open file kept"
exists "$SHM/cwd-dir" "entry with a process cwd kept"
exists "$SHM/mapped-dir" "entry with a mapped file kept"
exists "$SHM/pg-live" "postgres data dir with live postmaster.pid kept"
missing "$SHM/pg-stale" "postgres data dir with a dead postmaster.pid removed"
exists "$SHM/ref-dir" "entry referenced by crontab kept"
exists "$SHM/link-out" "symlink entry not removed"
exists "$T/outside/f" "symlink target intact"
exists "$SHM/disk-guard-last-gc" "guard's own state kept"
grep -E "TOMB path=$SHM/old-scratch" "$T/shm.log" >/dev/null && ok "tombstone logged" || bad "tombstone logged"
echo "# other-uid entries untouched"
mkent other-uid
HYGIENE_TEST_UID=0 SHM_FAKE_PCT=60 "$SG" --apply >/dev/null 2>&1
exists "$SHM/other-uid" "entry owned by another uid kept"
echo "# nightly mode cleans regardless of usage"
SHM_FAKE_PCT=5 "$SG" --apply --nightly >/dev/null 2>&1
missing "$SHM/other-uid" "nightly removes old entries at 5% usage"
echo "# lsof failing or timing out => delete nothing"
mkent lsof-case
cat > "$T/stub/lsof" <<'STUB'
#!/usr/bin/env bash
exit 2
STUB
chmod +x "$T/stub/lsof"
SHM_FAKE_PCT=60 "$SG" --apply >/dev/null 2>&1
exists "$SHM/lsof-case" "lsof error -> nothing deleted"
cat > "$T/stub/lsof" <<'STUB'
#!/usr/bin/env bash
sleep 30
STUB
SHM_LSOF_TIMEOUT=1 SHM_FAKE_PCT=60 "$SG" --apply >/dev/null 2>&1
exists "$SHM/lsof-case" "lsof timeout -> nothing deleted"
cat > "$T/stub/lsof" <<STUB
#!/usr/bin/env bash
echo "p1"; echo "n$SHM/lsof-case/f"; exit 0
STUB
SHM_FAKE_PCT=60 "$SG" --apply >/dev/null 2>&1
exists "$SHM/lsof-case" "lsof reports it open -> kept"
cat > "$T/stub/lsof" <<'STUB'
#!/usr/bin/env bash
exit 1
STUB
SHM_FAKE_PCT=60 "$SG" --apply >/dev/null 2>&1
missing "$SHM/lsof-case" "lsof finds nothing (exit 1) -> removed"
rm -f "$T/stub/lsof"
echo "# alert above 80%"
: > "$T/alerts"
SHM_FAKE_PCT=95 "$SG" --apply >/dev/null 2>&1
grep -qi 'shm' "$T/alerts" && ok "alert sent above 80%" || bad "alert sent above 80%"
: > "$T/alerts"; SHM_FAKE_PCT=60 "$SG" --apply >/dev/null 2>&1
[ ! -s "$T/alerts" ] && ok "no alert at 60%" || bad "no alert at 60%"
finish
