#!/usr/bin/env bash
# install.sh — install host-hygiene for one agent user on this host. Safe to re-run.
#
#   install.sh [--user U] [--prefix DIR] [--apply] [--yes] [--system] [--etc DIR]
#
# Default is DRY-RUN (prints what it would do). --apply copies files and writes config;
# --apply --yes additionally edits the user's crontab (a block between "# BEGIN host-hygiene" /
# "# END host-hygiene"; everything else in the crontab is preserved). Without --yes the block is
# printed for you to review. config.example is refreshed on every run; an existing `config` is
# NEVER overwritten (created from the example only when absent).
#
# User scope (default; run as the agent user, no root, no sudo):
#   scripts + hygiene-lib.sh  -> <prefix> (default ~/bin/host-hygiene; ~/bin is on the GC protected list)
#   config                    -> ~/.config/host-hygiene/{config.example,config,logrotate.conf}
#   relay unit drop-in        -> ~/.config/systemd/user/<HYGIENE_RELAY_UNIT>.service.d/10-resilient.conf
#   crontab block             -> guard, nightly GC, archive, /dev/shm sweep, reaper (inert until
#                                HYGIENE_REAPER=1), user-unit self-heal, weekly logrotate
# System scope (--system; needs root, or --etc DIR for a staged tree):
#   /etc/logrotate.d/host-hygiene-<user>, /etc/systemd/system/<unit>.service.d/10-resilient.conf
#   for HYGIENE_RESILIENT_UNITS (default "novnc"), /etc/cron.d/host-hygiene-heal (root heals system units)
# Installing for another user requires root.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APPLY=0; YES=0; SYSTEM=0; ETC=/etc; ETC_GIVEN=0; USER_="$(id -un)"; PREFIX=""
while [ $# -gt 0 ]; do
  case "$1" in
    --apply) APPLY=1 ;;
    --dry-run) APPLY=0 ;;
    --yes) YES=1 ;;
    --system) SYSTEM=1 ;;
    --etc) ETC="${2:?}"; ETC_GIVEN=1; shift ;;
    --user) USER_="${2:?}"; shift ;;
    --prefix) PREFIX="${2:?}"; shift ;;
    -h|--help) sed -n '2,24p' "$0"; exit 0 ;;
    *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
  shift
done
ME="$(id -un)"; MYUID="$(id -u)"
if [ "$USER_" != "$ME" ] && [ "$MYUID" != 0 ]; then echo "error: installing for '$USER_' needs root (you are '$ME')" >&2; exit 1; fi
if [ "$SYSTEM" = 1 ] && [ "$ETC_GIVEN" = 0 ] && [ "$MYUID" != 0 ]; then echo "error: --system needs root (or --etc DIR for a staged tree)" >&2; exit 1; fi
if [ "$USER_" = "$ME" ]; then UHOME="$HOME"; else UHOME="$(getent passwd "$USER_" | cut -d: -f6)"; fi
[ -n "$UHOME" ] && [ -d "$UHOME" ] || { echo "error: no home for $USER_" >&2; exit 1; }
UGROUP="$(id -gn "$USER_")"
PREFIX="${PREFIX:-$UHOME/bin/host-hygiene}"
CONF="$UHOME/.config/host-hygiene"
SYSTEMCTL="${HYGIENE_SYSTEMCTL:-systemctl}"
SCRIPTS=(workspace-gc.sh disk-guard.sh session-archive.sh shm-guard.sh reaper.sh unit-heal.sh hygiene-alert.sh hygiene-lib.sh render-logrotate.sh)
MODE=$([ "$APPLY" = 1 ] && echo APPLY || echo DRY-RUN)
say() { echo "[$MODE] $*"; }
CHANGED_UNITS=0

own() { [ "$MYUID" = 0 ] && [ "$USER_" != root ] && chown "$USER_:$UGROUP" "$@" 2>/dev/null || true; }
# put <src> <dst> <mode>: copy only when different; returns 0 when it changed something
put() {
  local src="$1" dst="$2" mode="$3"
  if [ -f "$dst" ] && cmp -s "$src" "$dst"; then return 1; fi
  if [ "$APPLY" = 1 ]; then mkdir -p "$(dirname "$dst")"; install -m "$mode" "$src" "$dst"; own "$dst"; say "installed $dst"
  else say "would install $dst"; fi
  return 0
}
# put_text <dst> <mode> <text>
put_text() {
  local dst="$1" mode="$2" text="$3" tmp
  tmp="$(mktemp)"; printf '%s\n' "$text" > "$tmp"
  put "$tmp" "$dst" "$mode"; local rc=$?
  rm -f "$tmp"; return $rc
}

for f in "${SCRIPTS[@]}"; do put "$HERE/$f" "$PREFIX/$f" 0755 || true; done
put "$HERE/systemd/resilient.conf" "$PREFIX/systemd/resilient.conf" 0644 || true
put "$HERE/config.example" "$CONF/config.example" 0644 || true
if [ ! -e "$CONF/config" ]; then
  if [ "$APPLY" = 1 ]; then mkdir -p "$CONF"; install -m 0644 "$HERE/config.example" "$CONF/config"; own "$CONF/config"; say "created $CONF/config from the example"
  else say "would create $CONF/config from the example"; fi
else say "kept existing $CONF/config"; fi

# logrotate config for the user's logs
LR="$("$HERE/render-logrotate.sh" --user "$USER_" --group "$UGROUP" --home "$UHOME")"
put_text "$CONF/logrotate.conf" 0644 "$LR" || true

# relay unit: resilient drop-in (user scope)
if [ -n "${HYGIENE_RELAY_UNIT:-}" ]; then
  RU="${HYGIENE_RELAY_UNIT%.service}"
  if put "$HERE/systemd/resilient.conf" "$UHOME/.config/systemd/user/$RU.service.d/10-resilient.conf" 0644; then CHANGED_UNITS=1; fi
fi
if [ "$CHANGED_UNITS" = 1 ] && [ "$APPLY" = 1 ]; then "$SYSTEMCTL" --user daemon-reload >/dev/null 2>&1 || say "WARN daemon-reload failed (user bus unavailable?)"; fi

# crontab block
PATHSET="PATH=$UHOME/.local/bin:/usr/local/bin:/usr/bin:/bin"
BLOCK="# BEGIN host-hygiene (managed by install.sh; edit config, not this block)
*/5 * * * * $PATHSET $PREFIX/disk-guard.sh --apply >/dev/null 2>&1
17 3 * * * $PATHSET $PREFIX/workspace-gc.sh --apply >/dev/null 2>&1
27 3 * * * $PATHSET $PREFIX/session-archive.sh --apply >/dev/null 2>&1
37 3 * * * $PATHSET $PREFIX/shm-guard.sh --apply --nightly >/dev/null 2>&1
47 3 * * * $PATHSET $PREFIX/reaper.sh --apply >/dev/null 2>&1
*/10 * * * * $PATHSET $PREFIX/unit-heal.sh --apply --scope user >/dev/null 2>&1"
if command -v logrotate >/dev/null 2>&1; then
  BLOCK="$BLOCK
7 4 * * 0 $PATHSET logrotate -s $CONF/logrotate.state $CONF/logrotate.conf >/dev/null 2>&1"
fi
BLOCK="$BLOCK
# END host-hygiene"
CUR="$(crontab -l 2>/dev/null || true)"
STRIPPED="$(printf '%s\n' "$CUR" | awk '/^# BEGIN host-hygiene/{skip=1} !skip{print} /^# END host-hygiene/{skip=0}' | sed -e :a -e '/^\n*$/{$d;N;ba' -e '}')"
NEW="${STRIPPED:+$STRIPPED
}$BLOCK"
if [ "$YES" = 1 ] && [ "$APPLY" = 1 ]; then
  if [ "$NEW" = "$CUR" ]; then say "crontab already up to date"
  else
    if [ "$MYUID" = 0 ] && [ "$USER_" != root ]; then printf '%s\n' "$NEW" | crontab -u "$USER_" -; else printf '%s\n' "$NEW" | crontab -; fi
    say "crontab block written"
  fi
else
  say "crontab NOT modified (needs --apply --yes). Block to review:"
  printf '%s\n' "$BLOCK"
fi

# system scope
if [ "$SYSTEM" = 1 ]; then
  put_text "$ETC/logrotate.d/host-hygiene-$USER_" 0644 "$LR" || true
  for u in ${HYGIENE_RESILIENT_UNITS:-novnc}; do
    put "$HERE/systemd/resilient.conf" "$ETC/systemd/system/${u%.service}.service.d/10-resilient.conf" 0644 && CHANGED_UNITS=1 || true
  done
  put_text "$ETC/cron.d/host-hygiene-heal" 0644 "# managed by host-hygiene install.sh: root heals allowlisted system units
*/5 * * * * root PATH=/usr/local/bin:/usr/bin:/bin HYGIENE_CONFIG=$CONF/config HOME=$UHOME $PREFIX/unit-heal.sh --apply --scope system >/dev/null 2>&1" || true
  if [ "$CHANGED_UNITS" = 1 ] && [ "$APPLY" = 1 ] && [ "$ETC" = /etc ]; then "$SYSTEMCTL" daemon-reload >/dev/null 2>&1 || say "WARN daemon-reload failed"; fi
fi
say "done"
