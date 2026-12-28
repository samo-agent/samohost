#!/usr/bin/env bash
# session-archive.sh — archive (zstd) then delete agent session transcripts older than
# SA_AGE_D days; prune archives older than SA_RETAIN_D days.
#
# Default is DRY-RUN; pass --apply to archive + delete. Originals are deleted ONLY after
# `zstd -t` passes AND the tar listing of the archive has exactly as many entries as files
# were archived. Any failure keeps the originals and makes the exit status non-zero.
# No sudo; files are removed by the running user only.
#
# Archives: $SA_BACKUP/session-archive/<YYYY-MM-DD>/<label>.tar.zst, paths relative to
# SA_HOME. Restore:  zstd -dc <archive> | tar -C ~ -x
#
# Never archived: files named in the agent's sessions.json (OpenClaw sessions, by id),
# sessions.json itself, and any file whose path is referenced by crontab / agent config /
# systemd units (same protected-ref scan as workspace-gc.sh).
#
# Env (see config.example): SA_HOME ($HOME), SA_BACKUP ($SA_HOME/backups), SA_LOG,
#   SA_AGE_D (30), SA_RETAIN_D (180), SA_ZSTD_BIN (zstd),
#   SA_CODEX_GLOB  (.openclaw/agents/*/agent/codex-home/sessions),
#   SA_OPENCLAW_GLOB (.openclaw/agents/*/sessions),
#   SA_CLAUDE_GLOB (.claude/projects)   — globs are relative to SA_HOME, *.jsonl only.
set -uo pipefail
export PATH="${PATH:-/usr/bin:/bin}:/usr/local/bin:/usr/bin:/bin"
HYGIENE_CONFIG="${HYGIENE_CONFIG:-${XDG_CONFIG_HOME:-$HOME/.config}/host-hygiene/config}"
# shellcheck disable=SC1090
[ -r "$HYGIENE_CONFIG" ] && . "$HYGIENE_CONFIG"

APPLY=0
for a in "$@"; do
  case "$a" in
    --apply) APPLY=1 ;;
    --dry-run) APPLY=0 ;;
    -h|--help) sed -n '2,19p' "$0"; exit 0 ;;
    *) echo "unknown arg: $a" >&2; exit 2 ;;
  esac
done

SA_HOME="${SA_HOME:-$HOME}"
SA_BACKUP="${SA_BACKUP:-$SA_HOME/backups}"
SA_LOG="${SA_LOG:-$SA_HOME/logs/session-archive.log}"
SA_AGE_D="${SA_AGE_D:-30}"
SA_RETAIN_D="${SA_RETAIN_D:-180}"
ZSTD="${SA_ZSTD_BIN:-zstd}"
CODEX_GLOB="${SA_CODEX_GLOB:-.openclaw/agents/*/agent/codex-home/sessions}"
OPENCLAW_GLOB="${SA_OPENCLAW_GLOB:-.openclaw/agents/*/sessions}"
CLAUDE_GLOB="${SA_CLAUDE_GLOB:-.claude/projects}"
MODE=$([ "$APPLY" = 1 ] && echo APPLY || echo DRY-RUN)
OUT="$SA_BACKUP/session-archive/$(date +%F)"
RC=0

mkdir -p "$(dirname "$SA_LOG")" 2>/dev/null || true
log() { printf '%s [%s] %s\n' "$(date -u +%FT%TZ)" "$MODE" "$*" | tee -a "$SA_LOG"; }

export HY_HOME="$SA_HOME" HY_ROOTS="$SA_HOME"
# shellcheck source=hygiene-lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/hygiene-lib.sh"
hy_refs_load

command -v "$ZSTD" >/dev/null 2>&1 || { log "ERROR zstd not found ($ZSTD): nothing archived, nothing deleted"; exit 1; }

# archive_list <label> <listfile>   (null-delimited paths relative to SA_HOME)
archive_list() {
  local label="$1" list="$2" n sz arch want got f
  n="$(tr -cd '\0' < "$list" | wc -c)"
  [ "$n" -gt 0 ] || return 0
  sz="$( (cd "$SA_HOME" && xargs -0r du -cb < "$list" 2>/dev/null) | tail -1 | cut -f1)"
  if [ "$APPLY" != 1 ]; then log "would archive $label files=$n raw=$(( ${sz:-0} / 1048576 ))MB"; return 0; fi
  mkdir -p "$OUT" || { log "ERROR cannot create $OUT"; RC=1; return 0; }
  arch="$OUT/$label.tar.zst"; [ -e "$arch" ] && arch="$OUT/$label.$(date +%H%M%S).$$.tar.zst"
  if ! tar -C "$SA_HOME" --null -T "$list" -cf - 2>/dev/null | "$ZSTD" -q -T0 -10 -o "$arch"; then
    log "ERROR archive failed for $label; originals kept"; rm -f "$arch"; RC=1; return 0
  fi
  if ! "$ZSTD" -t "$arch" >/dev/null 2>&1; then log "ERROR zstd -t failed for $arch; originals kept"; rm -f "$arch"; RC=1; return 0; fi
  want="$n"; got="$("$ZSTD" -dc "$arch" 2>/dev/null | tar -t 2>/dev/null | wc -l)"
  if [ "$got" != "$want" ]; then log "ERROR archive listing has $got entries, expected $want ($arch); originals kept"; rm -f "$arch"; RC=1; return 0; fi
  while IFS= read -r -d '' f; do
    [ -f "$SA_HOME/$f" ] && [ ! -L "$SA_HOME/$f" ] && rm -f -- "$SA_HOME/$f"
  done < "$list"
  log "archived $label files=$n raw=$(( ${sz:-0} / 1048576 ))MB archive=$(du -m "$arch" | cut -f1)MB -> $arch"
}

# build_list <dir> <maxdepth-or-empty> <exclude-ids-file-or-empty> -> list file on stdout
build_list() {
  local dir="$1" depth="$2" ids="$3" list f rel
  list="$(mktemp)"
  local args=(-type f -name '*.jsonl' -mtime "+$SA_AGE_D")
  [ -n "$depth" ] && args=(-maxdepth "$depth" "${args[@]}")
  while IFS= read -r -d '' f; do
    [ "$(basename "$f")" = sessions.json ] && continue
    [ -n "$ids" ] && [ -s "$ids" ] && grep -qFf "$ids" <<<"$(basename "$f")" && continue
    hy_referenced "$f" && continue
    rel="${f#"$SA_HOME"/}"
    printf '%s\0' "$rel" >> "$list"
  done < <(find "$dir" "${args[@]}" -print0 2>/dev/null)
  echo "$list"
}

shopt -s nullglob
label_of() { local r="${1#"$SA_HOME"/}"; echo "${r//\//__}" | sed 's/^\.//'; }
for d in "$SA_HOME"/$CODEX_GLOB; do
  [ -d "$d" ] || continue
  l="$(build_list "$d" "" "")"; archive_list "codex-$(label_of "$d")" "$l"; rm -f "$l"
done
for d in "$SA_HOME"/$OPENCLAW_GLOB; do
  [ -d "$d" ] || continue
  ids="$(mktemp)"
  if [ -f "$d/sessions.json" ]; then grep -oE '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}' "$d/sessions.json" | sort -u > "$ids"; fi
  l="$(build_list "$d" 1 "$ids")"; archive_list "openclaw-$(label_of "$d")" "$l"; rm -f "$l" "$ids"
done
for d in "$SA_HOME"/$CLAUDE_GLOB; do
  [ -d "$d" ] || continue
  l="$(build_list "$d" "" "")"; archive_list "claude-$(label_of "$d")" "$l"; rm -f "$l"
done
shopt -u nullglob

# archive retention
if [ -d "$SA_BACKUP/session-archive" ]; then
  while IFS= read -r b; do
    [ "$APPLY" = 1 ] && rm -rf -- "$b"
    log "RM    $b (archive older than ${SA_RETAIN_D}d)"
  done < <(find "$SA_BACKUP/session-archive" -mindepth 1 -maxdepth 1 -type d -mtime "+$SA_RETAIN_D" 2>/dev/null)
fi
exit "$RC"
