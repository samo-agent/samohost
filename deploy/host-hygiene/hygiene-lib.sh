#!/usr/bin/env bash
# shellcheck disable=SC2034
# hygiene-lib.sh — shared helpers for the host-hygiene scripts. Source, do not execute.
# Never uses sudo; every removal is performed by the running user only.
#
# Inputs (set by the caller or the environment):
#   HY_HOME   home of the agent user being cleaned (default $HOME)
#   HY_ROOTS  colon-separated roots a removal target must live strictly under
#             (default: $HY_HOME/workspace:$HY_HOME/identities plus GC_ROOTS,
#              which itself defaults to /tmp:/dev/shm)
#   HY_LEAF_ROOTS  colon-separated dirs whose direct children (not deeper) may be removed

HY_HOME="${HY_HOME:-${GC_HOME:-$HOME}}"
HY_ME="$(id -un)"
HY_LEAF_ROOTS="${HY_LEAF_ROOTS:-}"
HY_ROOTS="${HY_ROOTS:-$HY_HOME/workspace:$HY_HOME/identities:${GC_ROOTS-/tmp:/dev/shm}}"

# hy_path_ok <path> — 0 only when <path> is an existing, non-symlink entry that
# lives strictly under a configured root, with no symlink component, and is not
# "/", $HOME or a root itself. Anything else is refused.
hy_path_ok() {
  local p="${1:-}" rp root rroot rhome
  [ -n "$p" ] || return 1
  case "$p" in /*) ;; *) return 1 ;; esac
  case "/$p/" in */../*|*/./*) return 1 ;; esac
  p="${p%/}"; [ -n "$p" ] || return 1
  [ -L "$p" ] && return 1
  [ -e "$p" ] || return 1
  rp="$(realpath -e -- "$p" 2>/dev/null)" || return 1
  [ "$rp" = "$p" ] || return 1                     # a symlink somewhere in the path
  [ "$rp" = "/" ] && return 1
  rhome="$(realpath -e -- "$HY_HOME" 2>/dev/null || echo "$HY_HOME")"
  [ "$rp" = "$rhome" ] && return 1
  local IFS=:
  for root in $HY_LEAF_ROOTS; do   # roots whose direct children (only) may be removed
    [ -n "$root" ] && [ -d "$root" ] || continue
    rroot="$(realpath -e -- "$root" 2>/dev/null)" || continue
    [ "$(dirname "$rp")" = "$rroot" ] && [ "$rp" != "$rroot" ] && return 0
  done
  for root in $HY_ROOTS; do
    [ -n "$root" ] && [ -d "$root" ] || continue
    rroot="$(realpath -e -- "$root" 2>/dev/null)" || continue
    [ "$rroot" = "$rp" ] && return 1
    case "$rp" in "$rroot"/*) return 0 ;; esac
  done
  return 1
}

# hy_snapshot_use — record every cwd, open file and container bind mount visible to the
# running user in $HY_USE (newline separated). Other users' processes are not visible
# without privileges; callers also refuse dirs holding files owned by someone else.
# shellcheck disable=SC2034
HY_USE=""; HY_USE_AT=0
hy_snapshot_use() {
  local c
  HY_USE="$( { for c in /proc/[0-9]*/cwd /proc/[0-9]*/fd/*; do readlink "$c" 2>/dev/null || true; done
               if command -v docker >/dev/null 2>&1; then
                 for c in $(docker ps -q 2>/dev/null); do
                   docker inspect -f '{{range .Mounts}}{{.Source}}{{"\n"}}{{end}}' "$c" 2>/dev/null
                 done
               fi; } | sort -u || true)"
  HY_USE_AT=$SECONDS
}
# hy_in_use <dir> — true when some snapshot entry is the dir or inside it
hy_in_use() {
  local d="$1" c
  while IFS= read -r c; do
    [ -n "$c" ] || continue
    [[ "$c" == "$d" || "$c" == "$d"/* ]] && return 0
  done <<<"$HY_USE"
  return 1
}

# hy_refs_load — collect every file that may name a path the agents depend on
HY_REFS=""
hy_refs_load() {
  local H="$HY_HOME"
  HY_REFS="$( { crontab -l 2>/dev/null
                cat "$H"/.openclaw/*.json "$H"/.config/systemd/user/*.service "$H"/.config/systemd/user/*.timer \
                    /etc/systemd/system/*.service "$H"/bin/* "$H"/identities/*/scripts/* \
                    "$H"/identities/*/*.md "$H"/workspace/*.md "$H"/.openclaw/workspace/*.md 2>/dev/null; } \
              | grep -aE '/' || true)"   # any line that names a path (home, /dev/shm, /tmp ...)
}
# hy_referenced <path> — exact path ($H/x or ~/x) followed by a non-name char or EOL
hy_referenced() {
  local p re
  # shellcheck disable=SC2088
  for p in "$1" "~/${1#"$HY_HOME"/}"; do
    re="$(printf '%s' "$p" | sed 's/[][\.*^$+?(){}|/]/\\&/g')"
    grep -qE "${re}([^A-Za-z0-9_.-]|\$)" <<<"$HY_REFS" && return 0
  done
  return 1
}

# hy_foreign_owned <dir> — true when anything inside is not owned by the running user
hy_foreign_owned() { [ -n "$(find "$1" ! -user "$HY_ME" -print -quit 2>/dev/null)" ]; }

# ---- state / alert plumbing --------------------------------------------------------------
# State must stay writable when the root disk is full: write to HYGIENE_STATE_DIR, fall back
# to HYGIENE_STATE_FALLBACK (tmpfs). Readers use whichever copy is newer.
HYGIENE_STATE_DIR="${HYGIENE_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/host-hygiene}"
HYGIENE_STATE_FALLBACK="${HYGIENE_STATE_FALLBACK:-/dev/shm/host-hygiene-$(id -u)}"
hy_uid() { echo "${HYGIENE_TEST_UID:-$(id -u)}"; }
hy_now_iso() { date -u +%FT%TZ; }
# hy_state_write <name> <content>: atomic; 0 when some copy was written
hy_state_write() {
  local name="$1" content="$2" d
  for d in "$HYGIENE_STATE_DIR" "$HYGIENE_STATE_FALLBACK"; do
    if mkdir -p "$d" 2>/dev/null && printf '%s\n' "$content" > "$d/.$name.$$" 2>/dev/null && mv -f "$d/.$name.$$" "$d/$name" 2>/dev/null; then
      return 0
    fi
    rm -f "$d/.$name.$$" 2>/dev/null
  done
  return 1
}
# hy_state_path <name>: prints the newest existing copy ("" when none)
hy_state_path() {
  local name="$1" best="" d
  for d in "$HYGIENE_STATE_DIR" "$HYGIENE_STATE_FALLBACK"; do
    [ -f "$d/$name" ] || continue
    if [ -z "$best" ] || [ "$d/$name" -nt "$best" ]; then best="$d/$name"; fi
  done
  echo "$best"
}
# hy_alert <text>: send through hygiene-alert.sh; never fails, never blocks (bounded)
hy_alert() {
  local here; here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  timeout -k 2 "${HYGIENE_ALERT_TOTAL_TIMEOUT:-60}" "$here/hygiene-alert.sh" "$1" >/dev/null 2>&1 || true
  return 0
}
