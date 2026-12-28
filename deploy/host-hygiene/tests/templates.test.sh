#!/usr/bin/env bash
# systemd drop-in template that keeps a unit (novnc, the alert relay) from dying for good.
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
D="$ROOT/systemd/resilient.conf"
[ -f "$D" ] && ok "systemd/resilient.conf exists" || { bad "systemd/resilient.conf exists"; finish; exit 1; }
for l in '\[Unit\]' 'StartLimitIntervalSec=0' '\[Service\]' 'Restart=always' 'RestartSec=5' 'StandardOutput=journal' 'StandardError=journal'; do
  grep -qE "^$l\$" "$D" && ok "has $l" || bad "has $l"
done
! grep -qE '^(StandardOutput|StandardError)=(append|file):' "$D" && ok "no file output on the root disk" || bad "no file output on the root disk"
! grep -q '/home/' "$D" && ok "no hard-coded home" || bad "no hard-coded home"
finish
