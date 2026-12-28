#!/usr/bin/env bash
# render-logrotate.sh: templated logrotate config; globs come from config, not hard-coded paths.
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
RL="$ROOT/render-logrotate.sh"
[ -x "$RL" ] && ok "render-logrotate.sh exists" || { bad "render-logrotate.sh exists"; finish; exit 1; }
out="$("$RL" --user agent-a --group grp-a --home /srv/agent-a 2>&1)"; rc=$?
[ "$rc" = 0 ] && ok "exit 0" || bad "exit 0"
for d in weekly 'maxsize 20M' 'rotate 4' compress delaycompress missingok notifempty copytruncate 'su agent-a grp-a'; do
  grep -qx "[[:space:]]*$d" <<<"$out" || grep -q "^[[:space:]]*$d\$" <<<"$out" && ok "directive: $d" || bad "directive: $d"
done
grep -q '/srv/agent-a/identities/\*/memory/\*.log' <<<"$out" && ok "default glob: identities memory logs" || bad "default glob: identities memory logs"
grep -q '/srv/agent-a/.openclaw/logs/\*.log' <<<"$out" && ok "default glob: openclaw logs" || bad "default glob: openclaw logs"
grep -q '/srv/agent-a/logs/\*.log' <<<"$out" && ok "default glob: logs" || bad "default glob: logs"
out2="$(HYGIENE_LOG_GLOBS='/data/a/*.log /data/b/*.out' "$RL" --user agent-a --group grp-a --home /srv/agent-a)"
grep -q '/data/a/\*.log' <<<"$out2" && grep -q '/data/b/\*.out' <<<"$out2" && ok "globs from config replace the defaults" || bad "globs from config"
! grep -q '/srv/agent-a/logs' <<<"$out2" && ok "defaults not mixed in when configured" || bad "defaults not mixed in"
! grep -q '/home/' <<<"$out" && ok "no hard-coded /home path" || bad "no hard-coded /home path"
"$RL" --user a >/dev/null 2>&1 && bad "missing --group/--home rejected" || ok "missing --group/--home rejected"
if command -v logrotate >/dev/null 2>&1; then
  mkdir -p "$T/lr/logs"; head -c 100 /dev/zero > "$T/lr/logs/a.log"
  "$RL" --user "$(id -un)" --group "$(id -gn)" --home "$T/lr" > "$T/lr.conf"
  logrotate -d -s "$T/lr.state" "$T/lr.conf" >/dev/null 2>&1 && ok "logrotate accepts the config (-d)" || bad "logrotate accepts the config"
fi
finish
