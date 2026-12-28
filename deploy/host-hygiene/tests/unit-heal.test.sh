#!/usr/bin/env bash
# unit-heal.sh: allowlisted self-heal of enabled long-running units, rate-limited via a state file.
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
UH="$ROOT/unit-heal.sh"
[ -x "$UH" ] && ok "unit-heal.sh exists" || { bad "unit-heal.sh exists"; finish; exit 1; }
SC="$T/sc"; mkdir -p "$SC/system" "$SC/user" "$T/state"
export HYGIENE_STATE_DIR="$T/state" HYGIENE_SYSTEMCTL="$T/stub/systemctl" HYGIENE_RELAY_UNIT=relay.service
export HYGIENE_ALERT_CMD="cat >> $T/alerts"
cat > "$T/stub/systemctl" <<STUB
#!/usr/bin/env bash
SC="$SC"; scope=system; args=()
for a in "\$@"; do if [ "\$a" = --user ]; then scope=user; else args+=("\$a"); fi; done
set -- "\${args[@]}"
case "\$1" in
  list-unit-files)
    for f in "\$SC/\$scope"/*.service; do [ -e "\$f" ] || continue
      grep -q '^UnitFileState=enabled' "\$f" && echo "\$(basename "\$f") enabled"; done ;;
  show) cat "\$SC/\$scope/\$2" 2>/dev/null ;;
  reset-failed) echo "\$scope reset-failed \$2" >> "$T/sc.calls" ;;
  start) echo "\$scope start \$2" >> "$T/sc.calls"
    [ -e "\$SC/\$scope/\$2.startfails" ] && exit 1
    sed -i 's/^ActiveState=.*/ActiveState=active/; s/^Result=.*/Result=success/' "\$SC/\$scope/\$2" ;;
esac
exit 0
STUB
chmod +x "$T/stub/systemctl"
unit() { # scope name active result type load fileState
  printf 'Type=%s\nActiveState=%s\nResult=%s\nLoadState=%s\nUnitFileState=%s\n' "${5:-simple}" "$3" "$4" "${6:-loaded}" "${7:-enabled}" > "$SC/$1/$2"
}
unit system novnc.service failed dependency
unit system vncserver@1.service failed exit-code
unit system vncserver@2.service inactive success          # stopped cleanly
unit system vncserver@3.service failed exit-code oneshot  # oneshot
unit system vncserver@4.service failed exit-code simple masked
unit system vncserver@5.service failed start-limit-hit
unit system random.service failed exit-code               # not allowlisted
unit system vncserver@6.service failed exit-code simple loaded disabled   # not enabled
unit system healthy.service active success
unit system vncserver@7.service inactive dependency       # inactive + last result dependency
unit user relay.service failed exit-code
: > "$T/sc.calls"

echo "# heal run"
"$UH" --apply > "$T/heal1.out" 2>&1; rc=$?
[ "$rc" = 0 ] && ok "exit 0" || { bad "exit 0 (rc=$rc)"; cat "$T/heal1.out"; }
grep -qx 'system start novnc.service' "$T/sc.calls" && ok "novnc (dependency failed) started" || bad "novnc started"
grep -qx 'system start vncserver@1.service' "$T/sc.calls" && ok "vncserver@* glob allowlisted" || bad "vncserver@1 started"
grep -qx 'user start relay.service' "$T/sc.calls" && ok "relay unit healed with systemctl --user" || bad "relay unit healed"
grep -qx 'system start vncserver@7.service' "$T/sc.calls" && ok "inactive + dependency result healed" || bad "inactive+dependency healed"
for u in vncserver@2.service vncserver@3.service vncserver@4.service vncserver@6.service random.service healthy.service; do
  grep -q " start $u\$" "$T/sc.calls" && bad "must NOT start $u" || ok "left alone: $u"
done
l1="$(grep -n 'system reset-failed vncserver@5.service' "$T/sc.calls" | cut -d: -f1)"; l2="$(grep -n 'system start vncserver@5.service' "$T/sc.calls" | cut -d: -f1)"
[ -n "$l1" ] && [ -n "$l2" ] && [ "$l1" -lt "$l2" ] && ok "start-limit-hit unit: reset-failed before start" || bad "reset-failed before start"
grep -q 'novnc' "$T/alerts" 2>/dev/null && ok "attempt alerted" || bad "attempt alerted"
[ -s "$T/state/unit-heal.tsv" ] && ok "attempts persisted in a state file" || bad "attempts persisted in a state file"
echo "# dry-run default"
unit system novnc.service failed dependency; : > "$T/sc.calls"
"$UH" > /dev/null 2>&1
! grep -q ' start ' "$T/sc.calls" && ok "no flag = dry-run (no start)" || bad "no flag = dry-run"

echo "# rate limit: 3 attempts per unit per hour"
rm -f "$T/state/unit-heal.tsv"; : > "$T/sc.calls"
unit system vncserver@1.service failed exit-code; touch "$SC/system/vncserver@1.service.startfails"
for _ in 1 2 3 4 5; do unit system vncserver@1.service failed exit-code; "$UH" --apply >/dev/null 2>&1; done
n="$(grep -c 'system start vncserver@1.service' "$T/sc.calls")"
[ "$n" = 3 ] && ok "only 3 start attempts in an hour (got $n)" || bad "rate limit (got $n attempts)"
# age the state file past one hour: attempts allowed again
awk -F'\t' -v OFS='\t' '{ $1=$1-7200; print }' "$T/state/unit-heal.tsv" > "$T/state/x" && mv "$T/state/x" "$T/state/unit-heal.tsv"
: > "$T/sc.calls"; "$UH" --apply >/dev/null 2>&1
grep -q 'system start vncserver@1.service' "$T/sc.calls" && ok "attempts older than 1h do not count" || bad "attempts older than 1h do not count"
echo "# scopes can be limited (system-only root timer / user-only agent cron)"
rm -f "$T/state/unit-heal.tsv"; unit system novnc.service failed dependency; unit user relay.service failed exit-code; rm -f "$SC"/system/*.startfails; : > "$T/sc.calls"
HEAL_SCOPES=user "$UH" --apply >/dev/null 2>&1
! grep -q '^system start' "$T/sc.calls" && grep -q '^user start relay' "$T/sc.calls" && ok "HEAL_SCOPES=user touches only user units" || bad "HEAL_SCOPES=user"
finish
