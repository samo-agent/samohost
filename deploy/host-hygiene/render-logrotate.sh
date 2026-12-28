#!/usr/bin/env bash
# render-logrotate.sh --user U --group G --home H [--maxsize 20M] — print a logrotate config
# for the agent's logs. Globs come from HYGIENE_LOG_GLOBS (whitespace separated, config file
# or env); defaults, relative to --home:
#   identities/*/memory/*.log   .openclaw/logs/*.log   logs/*.log
# Output is meant for /etc/logrotate.d/<name> (installed by install.sh as root) or for a
# user-run `logrotate -s <state> <conf>` cron.
set -euo pipefail
HYGIENE_CONFIG="${HYGIENE_CONFIG:-${XDG_CONFIG_HOME:-$HOME/.config}/host-hygiene/config}"
# shellcheck disable=SC1090
[ -r "$HYGIENE_CONFIG" ] && . "$HYGIENE_CONFIG"
USER_="" GROUP_="" HOME_="" MAXSIZE="${HYGIENE_LOG_MAXSIZE:-20M}"
while [ $# -gt 0 ]; do
  case "$1" in
    --user) USER_="${2:-}"; shift ;;
    --group) GROUP_="${2:-}"; shift ;;
    --home) HOME_="${2:-}"; shift ;;
    --maxsize) MAXSIZE="${2:-}"; shift ;;
    -h|--help) sed -n '2,8p' "$0"; exit 0 ;;
    *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
  shift
done
{ [ -n "$USER_" ] && [ -n "$GROUP_" ] && [ -n "$HOME_" ]; } || { echo "usage: $0 --user U --group G --home H" >&2; exit 2; }
HOME_="${HOME_%/}"
GLOBS="${HYGIENE_LOG_GLOBS:-$HOME_/identities/*/memory/*.log $HOME_/.openclaw/logs/*.log $HOME_/logs/*.log}"
echo "# managed by host-hygiene (render-logrotate.sh); edits are overwritten on install"
echo "$GLOBS {"
cat <<CONF
    weekly
    maxsize $MAXSIZE
    rotate 4
    compress
    delaycompress
    missingok
    notifempty
    copytruncate
    su $USER_ $GROUP_
}
CONF
