#!/usr/bin/env bash
# install.sh: idempotent installer. Runs entirely inside a sandbox $HOME / fake /etc.
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
IN="$ROOT/install.sh"
[ -x "$IN" ] && ok "install.sh exists" || { bad "install.sh exists"; finish; exit 1; }
export HOME="$H"; mkdir -p "$H/bin"
ME="$(id -un)"
# crontab stub with a persistent store
cat > "$T/stub/crontab" <<STUB
#!/usr/bin/env bash
STORE="$T/crontab.store"
case "\${1:-}" in
  -l) [ -f "\$STORE" ] && cat "\$STORE" || { echo "no crontab for x" >&2; exit 1; } ;;
  -)  cat > "\$STORE" ;;
  *)  exit 1 ;;
esac
STUB
chmod +x "$T/stub/crontab"
printf '%s\n' '# my own job' '0 1 * * * /usr/bin/true' > "$T/crontab.store"
cat > "$T/stub/systemctl" <<STUB
#!/usr/bin/env bash
echo "\$*" >> "$T/sc.calls"
exit 0
STUB
chmod +x "$T/stub/systemctl"
export HYGIENE_SYSTEMCTL="$T/stub/systemctl"
PFX="$H/bin/host-hygiene"
snapshot() { find "$H/bin" "$H/.config" -type f -exec sha256sum {} + 2>/dev/null | sort; }

echo "# default is dry-run"
"$IN" --user "$ME" > "$T/dry.out" 2>&1; rc=$?
[ "$rc" = 0 ] && ok "dry-run exit 0" || { bad "dry-run exit 0"; cat "$T/dry.out"; }
[ ! -e "$PFX" ] && ok "dry-run installs nothing" || bad "dry-run installs nothing"
grep -q 'host-hygiene' "$T/crontab.store" && bad "dry-run touched crontab" || ok "dry-run leaves crontab alone"
grep -qi 'would' "$T/dry.out" && ok "dry-run says what it would do" || bad "dry-run says what it would do"

echo "# --apply: files, config, no crontab edit without --yes"
echo 'HYGIENE_KEEP_ME=1' > "$H/.config-sentinel"
mkdir -p "$H/.config/host-hygiene"; echo '# operator config
GC_OLD_D=21' > "$H/.config/host-hygiene/config"
HYGIENE_RELAY_UNIT=relay.service "$IN" --user "$ME" --apply > "$T/apply.out" 2>&1; rc=$?
[ "$rc" = 0 ] && ok "apply exit 0" || { bad "apply exit 0"; cat "$T/apply.out"; }
for f in workspace-gc.sh disk-guard.sh session-archive.sh shm-guard.sh reaper.sh unit-heal.sh hygiene-alert.sh hygiene-lib.sh render-logrotate.sh; do
  [ -x "$PFX/$f" ] && ok "installed + executable: $f" || bad "installed + executable: $f"
done
[ -f "$H/.config/host-hygiene/config.example" ] && ok "config.example installed" || bad "config.example installed"
grep -q 'GC_OLD_D=21' "$H/.config/host-hygiene/config" && ok "existing config never overwritten" || bad "existing config never overwritten"
grep -q 'host-hygiene' "$T/crontab.store" && bad "crontab edited without --yes" || ok "crontab untouched without --yes"
[ -f "$H/.config/systemd/user/relay.service.d/10-resilient.conf" ] && ok "relay resilient drop-in installed (user scope)" || bad "relay resilient drop-in installed"
grep -q 'daemon-reload' "$T/sc.calls" 2>/dev/null && ok "daemon-reload after drop-in" || bad "daemon-reload after drop-in"
[ -f "$H/.config/host-hygiene/logrotate.conf" ] && ok "logrotate.conf rendered for the user" || bad "logrotate.conf rendered"
for f in "$PFX"/*.sh; do bash -n "$f" 2>/dev/null || bad "syntax: $f"; done

echo "# fresh install creates config from the example"
H2="$T/home2"; mkdir -p "$H2/bin"
HOME="$H2" "$IN" --user "$ME" --apply >/dev/null 2>&1
[ -f "$H2/.config/host-hygiene/config" ] && ok "config created when absent" || bad "config created when absent"

echo "# --apply --yes: crontab block, idempotent, other lines preserved"
"$IN" --user "$ME" --apply --yes > "$T/yes.out" 2>&1
grep -q '^# BEGIN host-hygiene' "$T/crontab.store" && grep -q '^# END host-hygiene' "$T/crontab.store" && ok "marked block written" || { bad "marked block written"; cat "$T/yes.out"; }
grep -q 'my own job' "$T/crontab.store" && grep -q '0 1 \* \* \* /usr/bin/true' "$T/crontab.store" && ok "foreign crontab lines preserved" || bad "foreign crontab lines preserved"
grep -qE "^\*/5 \* \* \* \* .*disk-guard\.sh --apply" "$T/crontab.store" && ok "disk-guard every 5 min with --apply" || bad "disk-guard cron entry"
grep -qE "workspace-gc\.sh --apply" "$T/crontab.store" && ok "nightly GC with --apply" || bad "GC cron entry"
grep -qE "session-archive\.sh --apply" "$T/crontab.store" && ok "session archive entry" || bad "session archive entry"
grep -qE "shm-guard\.sh --apply --nightly" "$T/crontab.store" && ok "nightly shm sweep" || bad "shm sweep entry"
grep -qE "unit-heal\.sh --apply" "$T/crontab.store" && ok "unit heal entry" || bad "unit heal entry"
grep -qE "reaper\.sh --apply" "$T/crontab.store" && ok "reaper entry (inert unless HYGIENE_REAPER=1)" || bad "reaper entry"
grep -q "$PFX" "$T/crontab.store" && ok "cron uses the install prefix" || bad "cron uses the install prefix"
cp "$T/crontab.store" "$T/crontab.after1"; s1="$(snapshot)"
"$IN" --user "$ME" --apply --yes >/dev/null 2>&1
cmp -s "$T/crontab.store" "$T/crontab.after1" && ok "re-run: crontab byte-identical" || bad "re-run: crontab byte-identical"
[ "$(grep -c '^# BEGIN host-hygiene' "$T/crontab.store")" = 1 ] && ok "single block after re-run" || bad "single block after re-run"
[ "$s1" = "$(snapshot)" ] && ok "re-run: installed files unchanged" || bad "re-run: installed files unchanged"

echo "# --system (fake /etc): logrotate, resilient drop-ins, root heal cron"
ETC="$T/etc"; mkdir -p "$ETC"
HYGIENE_RESILIENT_UNITS="novnc" "$IN" --user "$ME" --apply --system --etc "$ETC" > "$T/sys.out" 2>&1; rc=$?
[ "$rc" = 0 ] && ok "system install exit 0 (fake etc)" || { bad "system install exit 0"; cat "$T/sys.out"; }
grep -q "su $ME " "$ETC/logrotate.d/host-hygiene-$ME" 2>/dev/null && ok "/etc/logrotate.d entry with su" || bad "/etc/logrotate.d entry with su"
grep -q 'StartLimitIntervalSec=0' "$ETC/systemd/system/novnc.service.d/10-resilient.conf" 2>/dev/null && ok "system unit drop-in" || bad "system unit drop-in"
grep -q 'unit-heal.sh --apply --scope system' "$ETC/cron.d/host-hygiene-heal" 2>/dev/null && ok "root cron heals system units" || bad "root cron heals system units"
grep -q '^[^#].* root ' "$ETC/cron.d/host-hygiene-heal" 2>/dev/null && ok "cron.d entry runs as root" || bad "cron.d entry runs as root"
e1="$(find "$ETC" -type f -exec sha256sum {} + | sort)"
HYGIENE_RESILIENT_UNITS="novnc" "$IN" --user "$ME" --apply --system --etc "$ETC" >/dev/null 2>&1
[ "$e1" = "$(find "$ETC" -type f -exec sha256sum {} + | sort)" ] && ok "system install idempotent" || bad "system install idempotent"
echo "# guards"
"$IN" --user someone-else --apply > "$T/other.out" 2>&1 && bad "installing for another user as non-root must fail" || ok "refuses another user when not root"
"$IN" --apply --system --user "$ME" > "$T/noroot.out" 2>&1 && [ "$(id -u)" != 0 ] && bad "--system without root and without --etc must fail" || ok "--system needs root (or a fake --etc)"
! grep -rIlE '/home/agent|pgai|xox|glpat' "$PFX" "$ETC" >/dev/null 2>&1 && ok "no hard-coded hosts/users/tokens in installed files" || bad "installed files are clean"
finish
