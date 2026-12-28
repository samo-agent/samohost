#!/usr/bin/env bash
# workspace-gc.sh — GC of stale agent git clones/worktrees, scratch dirs, old agent tmp
# scratch, and dangling docker images / old build cache.
#
# Default is DRY-RUN. Pass --apply to delete. Removal is performed by the running user
# only (no sudo); every target is checked by hy_path_ok (real dir strictly under a
# configured root, no symlink in the path, never "/", $HOME or a root itself).
#
# NEVER removed (any age, any rule): protected list (GC_PROTECTED), names containing
# "checkuploop"/"checkup-loop" (GC_NEVER_RE), base clones (dir name == origin repo name,
# "rev", "*-main-ro"), agent-home dirs (SOUL.md, or memory/ without a repo), paths
# referenced by crontab / agent config / systemd units / ~/bin / bot docs, .gc-keep,
# anything in use (a process cwd, an open file or a container bind mount) and dirs that
# hold files owned by another user.
#
# Rules, in order, for each candidate under workspace/*, identities/*/{worktrees,work}/*:
#   MR-state  dir named *-MR<n> whose origin resolves to a GitLab/GitHub project and whose
#             checked-out branch (or HEAD sha) equals the MR's source_branch/sha: MR
#             merged/closed => remove at any age; dirty/unpushed work is backed up and the
#             backup verified first. API absent/timeout/error/mismatch => unknown.
#   scratch   non-git dir named rev-* / *-scratch / _review / shots-* (and tmp* at the top
#             level of a GC_SCRATCH_ROOTS entry) whose newest file is >= GC_SCRATCH_AGE_D.
#   hard age  newest file (ignoring any .git and node_modules, at any depth, so `git fetch`
#             never refreshes a checkout) older than GC_OLD_D: removed even if dirty/unpushed.
#             Work younger than GC_NOBACKUP_D is backed up and verified first; older work
#             is stale by policy and is NOT backed up. Any backup failure keeps the dir.
#   soft      clean + fully pushed + untouched GC_AGE_H hours, no open MR on its branch.
# Every removal logs a TOMB line (path, HEAD sha, branch, dirty/unpushed counts).
#
# Env (all optional; see config.example): GC_HOME, GC_LOG, GC_ROOTS, GC_SCRATCH_ROOTS,
#   GC_AGE_H (48), GC_OLD_D (14), GC_SCRATCH_AGE_D (2), GC_NOBACKUP_D (30), GC_TMP_AGE_D (7),
#   GC_BACKUP, GC_BACKUP_D (60), GC_BACKUP_MAX_MB (2048), GC_BACKUP_MIN_FREE_MB (1024),
#   GC_API_TIMEOUT (20), GC_GLAB_BIN, GC_GH_BIN, GC_DF_PATH, GC_DF_ALERT (90),
#   GC_IMG_AGE_D (7), GC_SKIP_DOCKER=1, GC_PROTECTED, GC_NEVER_RE.
set -euo pipefail
export PATH="${PATH:-/usr/bin:/bin}:/usr/local/bin:/usr/bin:/bin"
# optional config file (KEY=value shell syntax), env vars win over it
HYGIENE_CONFIG="${HYGIENE_CONFIG:-${XDG_CONFIG_HOME:-$HOME/.config}/host-hygiene/config}"
# shellcheck disable=SC1090
[ -r "$HYGIENE_CONFIG" ] && . "$HYGIENE_CONFIG"

APPLY=0
for a in "$@"; do
  case "$a" in
    --apply) APPLY=1 ;;
    --dry-run) APPLY=0 ;;
    -h|--help) sed -n '2,32p' "$0"; exit 0 ;;
    *) echo "unknown arg: $a" >&2; exit 2 ;;
  esac
done

H="${GC_HOME:-$HOME}"
LOG="${GC_LOG:-$H/logs/workspace-gc.log}"
RELAY="${GC_RELAY_URL-${HYGIENE_ALERT_URL:-}}"
AGE_H="${GC_AGE_H:-48}"
TMP_AGE_D="${GC_TMP_AGE_D:-7}"
DF_PATH="${GC_DF_PATH:-/}"
DF_ALERT="${GC_DF_ALERT:-90}"
OLD_D="${GC_OLD_D:-14}"
SCRATCH_AGE_D="${GC_SCRATCH_AGE_D:-2}"
NOBACKUP_D="${GC_NOBACKUP_D:-30}"
BACKUP="${GC_BACKUP:-$H/backups/workspace-gc}"
BACKUP_D="${GC_BACKUP_D:-60}"
BACKUP_MAX_MB="${GC_BACKUP_MAX_MB:-2048}"
BACKUP_MIN_FREE_MB="${GC_BACKUP_MIN_FREE_MB:-1024}"
UNTRACKED_MAX_B=50000000
API_TIMEOUT="${GC_API_TIMEOUT:-20}"
GLAB="${GC_GLAB_BIN:-glab}"
GH="${GC_GH_BIN:-gh}"
IMG_AGE_D="${GC_IMG_AGE_D:-7}"
NEVER_RE="${GC_NEVER_RE:-checkuploop|checkup-loop}"
HOME_DIRS_RE='^(memory|skills|scripts|\.openclaw)$'
SCRATCH_ROOTS="${GC_SCRATCH_ROOTS:-$H/workspace:$H}"
ME="$(id -un)"

HY_HOME="$H"; export HY_HOME
export HY_ROOTS="${HY_ROOTS:-$H/workspace:$H/identities:${GC_ROOTS-/tmp:/dev/shm}}"
export HY_LEAF_ROOTS="${HY_LEAF_ROOTS:-$SCRATCH_ROOTS}"
# shellcheck source=hygiene-lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/hygiene-lib.sh"

PROTECTED=(
  "$H/bin" "$H/bin/*"
  "$H/.openclaw" "$H/.openclaw/*"
  "$H/.secrets" "$H/.secrets/*"
)
# extra protected globs: GC_PROTECTED, colon-separated, absolute or relative to $H
if [ -n "${GC_PROTECTED:-}" ]; then
  IFS=: read -r -a _extra <<<"$GC_PROTECTED"
  for _p in "${_extra[@]}"; do case "$_p" in /*) PROTECTED+=("$_p");; *) PROTECTED+=("$H/$_p");; esac; done
fi

mkdir -p "$(dirname "$LOG")"
if [ "$(stat -c %s "$LOG" 2>/dev/null || echo 0)" -gt 20000000 ]; then mv -f "$LOG" "$LOG.1"; fi
exec 9>"$LOG.lock"
flock -n 9 || { echo "another workspace-gc run holds $LOG.lock" >&2; exit 0; }

MODE=$([ "$APPLY" = 1 ] && echo APPLY || echo DRY-RUN)
RUN_ID="$(date -u +%Y%m%dT%H%M%SZ)-$$"
log() { printf '%s [%s] %s\n' "$(date -u +%FT%TZ)" "$MODE" "$*" | tee -a "$LOG"; }

FREED=0; REMOVED=0; SKIPPED=0; ERRORS=0
START_ISO="$(date -u +%FT%TZ)"
declare -A PRUNE_PARENTS=()
declare -A HANDLED=()   # paths already removed/counted this run (dry-run would otherwise count twice)

is_protected() {
  local p="$1" pat
  for pat in "${PROTECTED[@]}"; do
    # shellcheck disable=SC2053
    [[ "$p" == $pat ]] && return 0
  done
  return 1
}

hy_snapshot_use
hy_refs_load
in_use() { hy_in_use "$1"; }
referenced() { hy_referenced "$1"; }
foreign_owned() { hy_foreign_owned "$1"; }

# newest regular file/symlink under $1 newer than spec? Any .git (file or dir, any depth) and
# node_modules are ignored: bot `git fetch`, index refreshes and installs must not keep a
# checkout "fresh".
recent() {
  [ -n "$(find "$1" \( -name .git -o -name node_modules \) -prune -o \( -type f -o -type l \) -newermt "$2" -print -quit 2>/dev/null)" ]
}
old() { ! recent "$1" "-${OLD_D} days"; }

bytes() { local b; b="$(du -sb "$1" 2>/dev/null)"; echo "${b%%[[:space:]]*}" | grep -E '^[0-9]+$' || echo 0; }
gb() { awk -v b="$1" 'BEGIN{printf "%.2f", b/1073741824}'; }
skip() { SKIPPED=$((SKIPPED+1)); log "KEEP  $1 — $2"; }

# ---- forge APIs (glab/gh), cached per run, bounded by a timeout; failure => empty ----------
declare -A API_CACHE=()
API_OUT=""
api_json() { # key, cmd... -> sets API_OUT (empty on any failure); cached for the run
  local key="$1"; shift
  if [ -n "${API_CACHE[$key]+x}" ]; then API_OUT="${API_CACHE[$key]}"; return 0; fi
  API_OUT="$(timeout "$API_TIMEOUT" "$@" 2>/dev/null || true)"
  jq -e . >/dev/null 2>&1 <<<"$API_OUT" || API_OUT=""
  API_CACHE["$key"]="$API_OUT"
}
parse_remote() { # url -> sets R_HOST R_PATH ("" when not parseable)
  local u="$1"
  R_HOST=""; R_PATH=""
  if [[ "$u" =~ ^[a-z+]+://([^@/]+@)?([^/:]+)(:[0-9]+)?/(.+)$ ]]; then R_HOST="${BASH_REMATCH[2]}"; R_PATH="${BASH_REMATCH[4]}"
  elif [[ "$u" =~ ^[^@/]+@([^:/]+):(.+)$ ]]; then R_HOST="${BASH_REMATCH[1]}"; R_PATH="${BASH_REMATCH[2]}"
  else return 1; fi
  R_PATH="${R_PATH%.git}"; R_PATH="${R_PATH%/}"
  [[ "$R_PATH" == */* ]] || { R_HOST=""; R_PATH=""; return 1; }
}
forge_of() { case "$1" in github.com) echo github;; gitlab.*|*.gitlab.*) echo gitlab;; *) echo "";; esac; }
urlenc() { jq -rn --arg s "$1" '$s|@uri'; }

# mr_info <dir> <n> -> sets MR_STATE (merged|closed|opened|""), MR_BRANCH, MR_SHA
mr_info() {
  local d="$1" n="$2" url forge enc
  MR_STATE=""; MR_BRANCH=""; MR_SHA=""
  url="$(git -C "$d" remote get-url origin 2>/dev/null || true)"
  parse_remote "$url" || return 0
  forge="$(forge_of "$R_HOST")"
  case "$forge" in
    gitlab)
      command -v "$GLAB" >/dev/null 2>&1 || return 0
      enc="$(urlenc "$R_PATH")"
      if [ "$R_HOST" = gitlab.com ]; then api_json "gl:$R_HOST/$R_PATH!$n" "$GLAB" api "projects/$enc/merge_requests/$n"
      else api_json "gl:$R_HOST/$R_PATH!$n" "$GLAB" api --hostname "$R_HOST" "projects/$enc/merge_requests/$n"; fi
      [ -n "$API_OUT" ] || return 0
      MR_STATE="$(jq -r '.state // empty' <<<"$API_OUT")"; MR_BRANCH="$(jq -r '.source_branch // empty' <<<"$API_OUT")"; MR_SHA="$(jq -r '.sha // empty' <<<"$API_OUT")" ;;
    github)
      command -v "$GH" >/dev/null 2>&1 || return 0
      api_json "gh:$R_PATH#$n" "$GH" api "repos/$R_PATH/pulls/$n"
      [ -n "$API_OUT" ] || return 0
      MR_STATE="$(jq -r 'if .merged==true then "merged" elif .state=="closed" then "closed" elif .state=="open" then "opened" else empty end' <<<"$API_OUT")"
      MR_BRANCH="$(jq -r '.head.ref // empty' <<<"$API_OUT")"; MR_SHA="$(jq -r '.head.sha // empty' <<<"$API_OUT")" ;;
  esac
}
# open_mr_count <dir> <branch> -> prints count, or nothing when unknown / not a forge project
open_mr_count() {
  local d="$1" br="$2" url forge enc
  url="$(git -C "$d" remote get-url origin 2>/dev/null || true)"
  parse_remote "$url" || return 0
  forge="$(forge_of "$R_HOST")"
  case "$forge" in
    gitlab)
      command -v "$GLAB" >/dev/null 2>&1 || return 0
      enc="$(urlenc "$R_PATH")"
      api_json "glopen:$R_HOST/$R_PATH:$br" "$GLAB" api "projects/$enc/merge_requests?state=opened&source_branch=$(urlenc "$br")"
      [ -n "$API_OUT" ] && jq -r 'length' <<<"$API_OUT" 2>/dev/null || true ;;
    github)
      command -v "$GH" >/dev/null 2>&1 || return 0
      api_json "ghopen:$R_PATH:$br" "$GH" api "repos/$R_PATH/pulls?state=open&head=${R_PATH%%/*}:$(urlenc "$br")"
      [ -n "$API_OUT" ] && jq -r 'length' <<<"$API_OUT" 2>/dev/null || true ;;
  esac
}

never() { # $1 dir -> 0 if it must never be removed, reason on stdout
  local d="$1" name url base
  name="$(basename "$d")"
  is_protected "$d" && { echo protected; return 0; }
  [[ "$name" =~ $NEVER_RE ]] && { echo "checkuploop (never removed)"; return 0; }
  [[ "$name" =~ $HOME_DIRS_RE ]] && { echo "agent-home dir (never removed)"; return 0; }
  [ -e "$d/SOUL.md" ] && { echo "agent-home dir (SOUL.md, never removed)"; return 0; }
  [ -d "$d/memory" ] && [ ! -e "$d/.git" ] && { echo "agent-home dir (memory/, never removed)"; return 0; }
  referenced "$d" && { echo "referenced by cron/config/scripts (never removed)"; return 0; }
  [[ "$name" == rev || "$name" == *-main-ro ]] && { echo "base clone (never removed)"; return 0; }
  if [ -e "$d/.git" ]; then
    url="$(git -C "$d" remote get-url origin 2>/dev/null || true)"; base="${url##*/}"; base="${base%.git}"
    [ -n "$base" ] && [ "$name" = "$base" ] && { echo "base clone (never removed)"; return 0; }
  fi
  [ -e "$d/.gc-keep" ] && { echo ".gc-keep marker"; return 0; }
  return 1
}

rel() { local r="${1#"$H"/}"; r="${r#/}"; echo "${r//\//__}"; }

# ---- verified backups -------------------------------------------------------------------
repo_facts() { # dir -> sets F_HEAD F_BRANCH F_DIRTY F_UNPUSHED F_REMOTES
  local d="$1"
  F_HEAD="$(git -C "$d" rev-parse -q --verify HEAD 2>/dev/null || echo none)"
  F_BRANCH="$(git -C "$d" rev-parse --abbrev-ref HEAD 2>/dev/null || echo '?')"
  F_DIRTY="$(git -C "$d" status --porcelain 2>/dev/null | wc -l | tr -d ' ')"
  F_REMOTES="$(git -C "$d" remote 2>/dev/null | wc -l | tr -d ' ')"
  if [ "$F_REMOTES" = 0 ]; then F_UNPUSHED="$(git -C "$d" rev-list --count --all 2>/dev/null || echo 0)"
  else F_UNPUSHED="$(git -C "$d" rev-list --count HEAD --branches --not --remotes 2>/dev/null || echo 0)"; fi
}

free_mb() { df -Pm "$1" 2>/dev/null | awk 'NR==2{print $4}'; }

backup_repo() { # $1 repo dir, $2 dest dir; 0 = nothing to save or saved AND verified; 1 = failure
  local d="$1" dst="$2" fm
  if ! git -C "$d" rev-parse --git-dir >/dev/null 2>&1; then
    mkdir -p "$dst" && { echo "unreadable git dir (broken worktree?)"; ls -la "$d"; } > "$dst/info.txt" 2>&1; return
  fi
  repo_facts "$d"
  [ "$F_UNPUSHED" = 0 ] && [ "$F_DIRTY" = 0 ] && return 0
  mkdir -p "$dst" || return 1
  fm="$(free_mb "$dst")"
  [ -n "$fm" ] && [ "$fm" -ge "$BACKUP_MIN_FREE_MB" ] || { log "WARN  backup: only ${fm:-?} MB free (< $BACKUP_MIN_FREE_MB) for $d"; return 1; }
  { echo "path: $d"; echo "branch: $F_BRANCH"; echo "head: $F_HEAD"; echo "origin: $(git -C "$d" remote get-url origin 2>/dev/null || true)"
    echo "unpushed commits: $F_UNPUSHED"; echo "dirty entries: $F_DIRTY"; } > "$dst/info.txt" || return 1
  if [ "$F_UNPUSHED" != 0 ]; then
    if [ "$F_REMOTES" = 0 ]; then git -C "$d" bundle create -q "$dst/unpushed.bundle" --all >/dev/null 2>&1 || return 1
    elif [ "$F_HEAD" = none ]; then git -C "$d" bundle create -q "$dst/unpushed.bundle" --branches --not --remotes >/dev/null 2>&1 || return 1
    else git -C "$d" bundle create -q "$dst/unpushed.bundle" HEAD --branches --not --remotes >/dev/null 2>&1 || return 1; fi
    git -C "$d" bundle verify "$dst/unpushed.bundle" >/dev/null 2>&1 || { log "WARN  backup: bundle verify failed for $d"; return 1; }
  fi
  if [ "$F_HEAD" != none ] && ! git -C "$d" diff --quiet HEAD 2>/dev/null; then
    git -C "$d" diff --binary HEAD > "$dst/uncommitted.patch" 2>/dev/null || return 1
    [ -s "$dst/uncommitted.patch" ] || { log "WARN  backup: empty patch for $d"; return 1; }
  fi
  local list sz
  list="$(mktemp)" || return 1
  if [ "$F_HEAD" = none ]; then git -C "$d" ls-files -z --cached --others --exclude-standard > "$list"
  else git -C "$d" ls-files -z --others --exclude-standard > "$list"; fi
  grep -zv '\(^\|/\)node_modules/' "$list" > "$list.f" 2>/dev/null || true
  if [ -s "$list.f" ]; then
    sz="$( (cd "$d" && xargs -0r du -cb < "$list.f" 2>/dev/null) | tail -1 | cut -f1 || true)"
    if [ "${sz:-0}" -gt "$UNTRACKED_MAX_B" ]; then log "WARN  backup: untracked files of $d exceed $UNTRACKED_MAX_B bytes"; rm -f "$list" "$list.f"; return 1; fi
    tr '\0' '\n' < "$list.f" > "$dst/untracked-files.txt"
    if ! tar -C "$d" --null -T "$list.f" -czf "$dst/untracked.tgz" 2>/dev/null || [ ! -s "$dst/untracked.tgz" ] || ! tar -tzf "$dst/untracked.tgz" >/dev/null 2>&1; then
      log "WARN  backup: tar of untracked files failed/unverifiable for $d"; rm -f "$list" "$list.f"; return 1
    fi
  fi
  rm -f "$list" "$list.f"
  sz="$(du -sm "$dst" 2>/dev/null | cut -f1)"
  [ "${sz:-0}" -le "$BACKUP_MAX_MB" ] || { log "WARN  backup: ${sz} MB exceeds cap $BACKUP_MAX_MB for $d"; return 1; }
  return 0
}

TOMBS=()
backup_tree() { # $1 dir, $2 want-backup(1/0): back up the dir's own repo and nested repos (depth <= 5)
  local d="$1" want="$2" g r dst
  dst="$BACKUP/$(date +%F)"
  TOMBS=()
  while IFS= read -r g; do
    r="$(dirname "$g")"
    git -C "$r" rev-parse --git-dir >/dev/null 2>&1 || continue
    repo_facts "$r"
    TOMBS+=("TOMB path=$r head=$F_HEAD branch=$F_BRANCH dirty=$F_DIRTY unpushed=$F_UNPUSHED")
    [ "$want" = 1 ] || continue
    backup_repo "$r" "$dst/$(rel "$r")" || return 1
  done < <(find "$d" -maxdepth 5 -name node_modules -prune -o -name .git -print -prune 2>/dev/null)
  return 0
}

do_rm() { # $1 path -> 0 when gone; the running user only
  hy_path_ok "$1" || { log "WARN  refusing unsafe path: $1"; return 1; }
  chmod -R u+rwX -- "$1" 2>/dev/null || true
  rm -rf -- "$1" 2>>"$LOG"
  [ ! -e "$1" ]
}

# hard_remove <dir> <what> [backup=auto|always|never]
hard_remove() {
  local d="$1" what="$2" mode="${3:-auto}" sz want=0 parent="" t
  [ -n "${HANDLED[$d]:-}" ] && return 0
  HANDLED["$d"]=1
  hy_path_ok "$d" || { skip "$d" "unsafe path (symlink / outside roots)"; return 1; }
  if foreign_owned "$d"; then skip "$d" "contains files not owned by $ME (no sudo; remove by hand)"; return 1; fi
  if [ $((SECONDS - HY_USE_AT)) -gt 30 ]; then hy_snapshot_use; fi
  hy_in_use "$d" && { skip "$d" "in use (became busy during the run)"; return 1; }
  sz="$(bytes "$d")"
  case "$mode" in
    always) want=1 ;;
    never) want=0 ;;
    *) recent "$d" "-${NOBACKUP_D} days" && want=1 ;;   # younger than the no-backup horizon
  esac
  if [ -f "$d/.git" ]; then parent="$(git -C "$d" rev-parse --path-format=absolute --git-common-dir 2>/dev/null || true)"; fi
  if [ "$APPLY" = 1 ]; then
    backup_tree "$d" "$want" || { ERRORS=$((ERRORS+1)); skip "$d" "backup failed or unverified, kept"; return 1; }
    do_rm "$d" || { ERRORS=$((ERRORS+1)); skip "$d" "rm failed (see log)"; return 1; }
    for t in "${TOMBS[@]}"; do log "$t"; done
    [ -n "$parent" ] && [ -d "$parent" ] && PRUNE_PARENTS["${parent%/.git}"]=1
  fi
  FREED=$((FREED+sz)); REMOVED=$((REMOVED+1))
  log "RM    $d ($what, $(gb "$sz") GB)"
}

# ---- MR-state rule -------------------------------------------------------------------------
# returns 0 when handled (removed or kept with a log line), 1 when not applicable / unknown
MR_NAMED=0
mr_rule() {
  local d="$1" name n cur sha
  name="$(basename "$d")"; MR_NAMED=0
  [[ "$name" =~ -MR([0-9]+)$ ]] || return 1
  n="${BASH_REMATCH[1]}"; MR_NAMED=1
  mr_info "$d" "$n"
  [ -n "$MR_STATE" ] || return 1
  cur="$(git -C "$d" rev-parse --abbrev-ref HEAD 2>/dev/null || true)"
  sha="$(git -C "$d" rev-parse -q --verify HEAD 2>/dev/null || true)"
  if ! { { [ -n "$MR_BRANCH" ] && [ "$cur" = "$MR_BRANCH" ]; } || { [ -n "$MR_SHA" ] && [ "$sha" = "$MR_SHA" ]; }; }; then
    log "INFO  $d: MR !$n is $MR_STATE but checkout (${cur:-?}) does not match its source branch/sha — treating as unknown"
    MR_STATE=""; return 1
  fi
  case "$MR_STATE" in
    merged|closed)
      [ -n "$(find "$d/.git" -maxdepth 1 -name '*.lock' -print -quit 2>/dev/null)" ] 2>/dev/null && { skip "$d" "git lock file present"; return 0; }
      hard_remove "$d" "MR !$n $MR_STATE" always || true
      return 0 ;;
  esac
  return 1
}

consider_old() { # hard-age path for git dirs
  local d="$1" wt kept=0
  if [ -f "$d/.git" ]; then hard_remove "$d" "old worktree, untouched >${OLD_D}d" || true; return 0; fi
  [ "$APPLY" = 1 ] && git -C "$d" worktree prune 2>/dev/null || true
  while IFS= read -r wt; do
    [ "$wt" = "$d" ] && continue
    [ -e "$wt" ] || continue   # stale entry; prune handles it (or dry-run would)
    if hy_in_use "$wt" || ! old "$wt" || never "$wt" >/dev/null; then kept=1; continue; fi
    hard_remove "$wt" "old linked worktree of $(basename "$d")" || kept=1
  done < <(git -C "$d" worktree list --porcelain 2>/dev/null | sed -n 's/^worktree //p')
  [ "$kept" = 1 ] && { skip "$d" "old, but has a recent/in-use linked worktree"; return 0; }
  hard_remove "$d" "old clone, untouched >${OLD_D}d" || true
  return 0
}

is_scratch_name() { # name top_level_in_scratch_root
  case "$1" in rev-*|*-scratch|_review|shots-*) return 0 ;; esac
  [ "$2" = 1 ] && [[ "$1" == tmp* ]] && return 0
  return 1
}
in_scratch_root() { local IFS=:; local r; for r in $SCRATCH_ROOTS; do [ "$(dirname "$1")" = "${r%/}" ] && return 0; done; return 1; }
has_nested_git() { [ -n "$(find "$1" -maxdepth 6 -name node_modules -prune -o -name .git -print -quit 2>/dev/null)" ]; }

consider_plain() { # non-git dir: scratch rule, then the hard-age rule
  local d="$1" why top=0
  [ -L "$d" ] && return
  why="$(never "$d")" && { skip "$d" "$why"; return; }
  hy_in_use "$d" && { skip "$d" "in use (process cwd or open file inside)"; return; }
  in_scratch_root "$d" && top=1
  if is_scratch_name "$(basename "$d")" "$top" && ! has_nested_git "$d" && ! recent "$d" "-${SCRATCH_AGE_D} days"; then
    hard_remove "$d" "scratch, untouched >=${SCRATCH_AGE_D}d" never || true
    return
  fi
  old "$d" || { skip "$d" "non-git dir modified within ${OLD_D}d"; return; }
  hard_remove "$d" "old non-git dir, untouched >${OLD_D}d" || true
}

consider_git() {
  local d="$1" gitdir kind parent="" br ahead st n why cnt
  [ -L "$d" ] && { skip "$d" "symlink"; return; }
  why="$(never "$d")" && { skip "$d" "$why"; return; }
  hy_in_use "$d" && { skip "$d" "in use (process cwd or open file inside)"; return; }
  if mr_rule "$d"; then return; fi
  if old "$d"; then consider_old "$d"; return; fi
  [ "$MR_NAMED" = 1 ] && { skip "$d" "MR-named checkout, MR state unknown/open: only the ${OLD_D}d age rule applies"; return; }
  if [ -f "$d/.git" ]; then
    kind=worktree
    gitdir="$(git -C "$d" rev-parse --absolute-git-dir 2>/dev/null)" || { skip "$d" "broken worktree (gitdir unreadable)"; return; }
    parent="$(git -C "$d" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" || { skip "$d" "broken worktree (no common dir)"; return; }
    parent="${parent%/.git}"
    [ -d "$parent" ] || { skip "$d" "worktree parent missing"; return; }
    [ -e "$gitdir/locked" ] && { skip "$d" "worktree locked"; return; }
  else
    kind=clone; gitdir="$d/.git"
  fi
  [ -n "$(find "$gitdir" -maxdepth 1 -name '*.lock' -print -quit 2>/dev/null)" ] && { skip "$d" "git lock file present"; return; }
  if [ "$kind" = clone ] && [ "$(git -C "$d" worktree list --porcelain 2>/dev/null | grep -c '^worktree ')" -gt 1 ]; then
    skip "$d" "has linked worktrees"; return
  fi
  st="$(git -C "$d" status --porcelain 2>/dev/null)" || { skip "$d" "git status failed"; return; }
  [ -n "$st" ] && { skip "$d" "dirty ($(wc -l <<<"$st") entries)"; return; }
  br="$(git -C "$d" rev-parse --abbrev-ref HEAD 2>/dev/null || echo '?')"
  git -C "$d" rev-parse -q --verify HEAD >/dev/null 2>&1 || { skip "$d" "no HEAD"; return; }
  ahead="$(git -C "$d" rev-list --count HEAD --not --remotes 2>/dev/null || echo err)"
  [ "$ahead" = 0 ] || { skip "$d" "commits not on any remote ($ahead)"; return; }
  recent "$d" "-${AGE_H} hours" && { skip "$d" "files modified within ${AGE_H}h"; return; }
  if [[ "$br" != main && "$br" != master && "$br" != HEAD && "$br" != '?' ]]; then
    cnt="$(open_mr_count "$d" "$br")"
    if [ -n "$cnt" ] && [ "$cnt" != 0 ]; then skip "$d" "open MR on branch $br"; return; fi
    if [ -z "$cnt" ] && parse_remote "$(git -C "$d" remote get-url origin 2>/dev/null || true)" && [ -n "$(forge_of "$R_HOST")" ]; then
      skip "$d" "open-MR lookup failed for $br"; return
    fi
  fi
  hard_remove "$d" "$kind, clean+pushed, branch=$br" never || true
}

consider_tmp() {
  local e="$1" sz
  [ -L "$e" ] && { skip "$e" "symlink"; return; }
  is_protected "$e" && { skip "$e" "protected"; return; }
  if [ -d "$e" ]; then
    recent "$e" "-${TMP_AGE_D} days" && { skip "$e" "tmp entry modified within ${TMP_AGE_D}d"; return; }
  else
    [ -n "$(find "$e" -maxdepth 0 -newermt "-${TMP_AGE_D} days" -print 2>/dev/null)" ] && { skip "$e" "tmp entry modified within ${TMP_AGE_D}d"; return; }
  fi
  foreign_owned "$e" && { skip "$e" "contains files not owned by $ME (root leftovers)"; return; }
  [ -d "$e" ] && hy_in_use "$e" && { skip "$e" "in use"; return; }
  [ -n "$(find "$e" -path '*/.git/*.lock' -print -quit 2>/dev/null)" ] && { skip "$e" "git lock file present"; return; }
  sz="$(bytes "$e")"
  if [ "$APPLY" = 1 ]; then rm -rf -- "$e" 2>>"$LOG" || { ERRORS=$((ERRORS+1)); skip "$e" "rm failed"; return; }; fi
  FREED=$((FREED+sz)); REMOVED=$((REMOVED+1))
  log "RM    $e (tmp, $(gb "$sz") GB)"
}

to_bytes() { # "1.2GB" / "512MB" / "0B" -> bytes
  awk -v s="$1" 'BEGIN{ n=s+0; u=s; sub(/^[0-9.]+/,"",u); m=1;
    if(u~/^k/||u~/^K/)m=1e3; else if(u~/^M/)m=1e6; else if(u~/^G/)m=1e9; else if(u~/^T/)m=1e12;
    printf "%d", n*m }'
}

log "start run=$RUN_ID"

shopt -s nullglob
for d in "$H"/workspace/*/ "$H"/identities/*/worktrees/*/ "$H"/identities/*/work/*/; do
  d="${d%/}"
  [ -e "$d" ] && [ -z "${HANDLED[$d]:-}" ] || continue   # already handled as a linked worktree of an old clone
  if [ -e "$d/.git" ]; then consider_git "$d"; else consider_plain "$d"; fi
done
# tmp* at the top level of a scratch root (not already covered by the scan above)
_IFS="$IFS"; IFS=:
for r in $SCRATCH_ROOTS; do
  IFS="$_IFS"
  for d in "${r%/}"/tmp*/; do
    d="${d%/}"
    [ -d "$d" ] && [ -z "${HANDLED[$d]:-}" ] && [ ! -L "$d" ] || continue
    [ "$(dirname "$d")" = "$H/workspace" ] && continue
    if [ -e "$d/.git" ]; then consider_git "$d"; else consider_plain "$d"; fi
  done
  IFS=:
done
IFS="$_IFS"
for p in "${!PRUNE_PARENTS[@]}"; do
  [ -d "$p" ] || continue
  git -C "$p" worktree prune >>"$LOG" 2>&1 || log "WARN  git worktree prune failed in $p"
done
# backup retention
if [ -d "$BACKUP" ]; then
  while IFS= read -r b; do
    if [ "$APPLY" = 1 ]; then rm -rf -- "$b"; fi
    log "RM    $b (backup older than ${BACKUP_D}d)"
  done < <(find "$BACKUP" -mindepth 1 -maxdepth 1 -type d -mtime "+$BACKUP_D" 2>/dev/null)
fi
for e in "$H"/identities/*/tmp/* "$H"/identities/*/tmp/.[!.]*; do
  consider_tmp "$e"
done
shopt -u nullglob

if [ "${GC_SKIP_DOCKER:-0}" != 1 ] && command -v docker >/dev/null 2>&1; then
  epoch() { date -d "$1" +%s 2>/dev/null || echo 0; }
    used="$(for c in $(docker ps -aq 2>/dev/null); do docker inspect -f '{{.Image}}' "$c" 2>/dev/null; done | sort -u)"
    for id in $(docker images -q --no-trunc 2>/dev/null | sort -u); do
      IFS='|' read -r iid tags last created < <(docker image inspect -f '{{.Id}}|{{join .RepoTags ","}}|{{.Metadata.LastTagTime}}|{{.Created}}' "$id" 2>/dev/null) || continue
      grep -qxF "$iid" <<<"$used" && continue
      [[ "$tags" =~ $NEVER_RE ]] && continue
      t="$(epoch "$last")"; [ "$t" -gt 0 ] || t="$(epoch "$created")"
      [ "$t" -gt 0 ] && [ $(( ($(date +%s) - t) / 86400 )) -ge "$IMG_AGE_D" ] || continue
      if [ "$APPLY" != 1 ]; then log "DOCKER would rmi $iid (${tags:-<untagged>}, unused, last pulled/built >${IMG_AGE_D}d)"
      elif docker rmi "$iid" >/dev/null 2>>"$LOG"; then log "DOCKER rmi $iid (${tags:-<untagged>}, unused, last pulled/built >${IMG_AGE_D}d)"
      else log "WARN  docker rmi $iid (${tags}) failed"; fi
    done
    for v in $(docker volume ls -q --filter dangling=true 2>/dev/null); do
      [[ "$v" =~ $NEVER_RE ]] && continue
      t="$(epoch "$(docker volume inspect -f '{{.CreatedAt}}' "$v" 2>/dev/null)")"
      [ "$t" -gt 0 ] && [ $(( ($(date +%s) - t) / 86400 )) -ge "$OLD_D" ] || continue
      if [ "$APPLY" != 1 ]; then log "DOCKER would volume rm $v (dangling, >${OLD_D}d)"
      elif docker volume rm "$v" >/dev/null 2>>"$LOG"; then log "DOCKER volume rm $v (dangling, >${OLD_D}d)"
      else log "WARN  docker volume rm $v failed"; fi
    done
  if [ "$APPLY" = 1 ]; then
    for cmd in "docker image prune -f" "docker builder prune -f --filter until=72h"; do
      out="$($cmd 2>&1)" || { log "WARN  $cmd failed: $(tail -1 <<<"$out")"; continue; }
      rec="$(grep -Eo '(Total reclaimed space|Total):[[:space:]]*[0-9.]+[kKMGT]?B' <<<"$out" | tail -1 | awk '{print $NF}' || true)"
      b="$(to_bytes "${rec:-0B}")"; FREED=$((FREED+b))
      log "DOCKER $cmd -> reclaimed ${rec:-0B}"
    done
  else
    log "DOCKER would run: docker image prune -f ($(docker images -qf dangling=true 2>/dev/null | wc -l) dangling images); docker builder prune -f --filter until=72h"
  fi
fi

DF="$(df --output=pcent "$DF_PATH" | tail -1 | tr -dc 0-9)"
SUMMARY="freed $(gb "$FREED") GB | removed $REMOVED | skipped $SKIPPED | df ${DF}%"
log "SUMMARY $SUMMARY"
if [ "$APPLY" = 1 ]; then
  # machine-readable run summary for the doctor check (state dir, tmpfs fallback when / is full)
  hy_state_write gc-last.json "$(jq -cn --arg s "$START_ISO" --arg e "$(date -u +%FT%TZ)" --argjson r "$REMOVED" \
      --argjson f "$((FREED / 1048576))" --argjson el "$((REMOVED + ERRORS))" --argjson er "$ERRORS" \
      '{start:$s,end:$e,removed:$r,freed_mb:$f,eligible:$el,errors:$er}')" || log "WARN  could not write gc-last.json"
fi

if [ "$APPLY" = 1 ] && [ "$DF" -ge "$DF_ALERT" ] && [ -n "$RELAY" ]; then
  host="$(hostname -s)"
  body="$(jq -cn --arg t "workspace-gc on $host: root disk still ${DF}% after GC ($SUMMARY) — log $LOG" '{text:$t}')"
  if curl -s -m 15 -X POST "$RELAY" -H 'Content-Type: application/json' -d "$body" >>"$LOG" 2>&1; then
    log "ALERT posted to relay ($RELAY)"
  else
    log "WARN  relay post failed ($RELAY)"
  fi
fi
