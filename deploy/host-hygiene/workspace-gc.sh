#!/usr/bin/env bash
# workspace-gc.sh — daily GC of stale agent git clones/worktrees, old agent tmp scratch,
# and dangling docker images / old build cache.
#
# Default is DRY-RUN. Pass --apply to delete.
#
# A git dir is removed only if ALL hold:
#   - not on the protected list, not a symlink, entirely owned by the running user
#   - no git lock file (<gitdir>/*.lock), no `locked` worktree marker, no .gc-keep file
#   - `git status --porcelain` succeeds and is empty
#   - no unpushed commits: upstream ahead-count 0, or (no upstream) HEAD contained in a remote branch
#   - newest file (outside .git) older than 48h
#   - no process has its cwd inside it
#   - {test,fix}-<repo>-MR<n>: MR state is merged or closed
#   - any other clone whose origin is in GC_GITLAB_GROUP: no open MR with that source branch
# Any failed check / API error => keep.
# Worktrees are removed via the parent repo (`git worktree remove` + `git worktree prune`).
#
# HARD AGE (policy: stale means delete; the soft rules
# above kept ~300 dirs forever and freed 0 GB/day while the disk hit 100%):
# a dir in workspace/*, identities/*/worktrees/*, identities/*/work/* whose newest file
# (outside .git/node_modules) is older than GC_OLD_D days is removed EVEN IF dirty,
# unpushed, on an open MR, without upstream, a broken worktree or holding root-owned
# files (sudo rm). Non-git scratch dirs too. Before removal, unique work is saved to
# $GC_BACKUP/<date>/<path>/ (unpushed.bundle, uncommitted.patch, untracked.tgz <=20MB),
# pruned after GC_BACKUP_D days. Linked worktrees of an old clone (anywhere, e.g.
# /tmp, /dev/shm) are removed with it when they are old too; a recent one keeps it.
# NEVER removed (any age): protected list, names containing "checkuploop"/"checkup-loop",
# base clones (dir name == origin repo name, or "rev", "*-main-ro"), agent-home dirs
# (memory, skills, scripts: ~/workspace is an agent home with AGENTS.md/SOUL.md),
# paths referenced by crontab / openclaw config / systemd units / ~/bin / bot scripts,
# .gc-keep, in use.
# Docker: unused images last pulled/built > GC_IMG_AGE_D days ago and dangling volumes
# older than GC_OLD_D days (never checkuploop ones) are removed explicitly: on this
# host `docker image prune -a` reclaims nothing.
#
# Env overrides (for tests): GC_HOME, GC_LOG, GC_RELAY_URL, GC_SKIP_DOCKER=1,
#   GC_AGE_H (48), GC_TMP_AGE_D (7), GC_DF_PATH (/), GC_DF_ALERT (90),
#   GC_OLD_D (14), GC_BACKUP ($GC_HOME/backups/workspace-gc), GC_BACKUP_D (60), GC_IMG_AGE_D (7)
set -euo pipefail
# optional config file (KEY=value shell syntax), env vars win over it
HYGIENE_CONFIG="${HYGIENE_CONFIG:-${XDG_CONFIG_HOME:-$HOME/.config}/host-hygiene/config}"
# shellcheck disable=SC1090
[ -r "$HYGIENE_CONFIG" ] && . "$HYGIENE_CONFIG"
export PATH="${PATH:-/usr/bin:/bin}:/usr/local/bin:/usr/bin:/bin"

APPLY=0
for a in "$@"; do
  case "$a" in
    --apply) APPLY=1 ;;
    --dry-run) APPLY=0 ;;
    -h|--help) sed -n '2,22p' "$0"; exit 0 ;;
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
BACKUP="${GC_BACKUP:-$H/backups/workspace-gc}"
BACKUP_D="${GC_BACKUP_D:-60}"
IMG_AGE_D="${GC_IMG_AGE_D:-7}"
NEVER_RE="${GC_NEVER_RE:-checkuploop|checkup-loop}"
HOME_DIRS_RE='^(memory|skills|scripts|\.openclaw)$'
ME="$(id -un)"
GITLAB_GROUP="${GC_GITLAB_GROUP:-}"   # GitLab group whose MR/branch state is consulted (empty = rule disabled)
REPOS="${GC_MR_REPOS:-}"              # space-separated repo names eligible for the {test,fix}-<repo>-MR<n> rule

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

FREED=0; REMOVED=0; SKIPPED=0
declare -A PRUNE_PARENTS=()

is_protected() {
  local p="$1" pat
  for pat in "${PROTECTED[@]}"; do
    # shellcheck disable=SC2053
    [[ "$p" == $pat ]] && return 0
  done
  return 1
}

# "in use" = some process (any user, via sudo when available) has its cwd inside, or a
# running container bind-mounts it (review rigs mount workspace dirs).
CWDS="$( { sudo -n find /proc -maxdepth 2 -name cwd -path '/proc/[0-9]*' -exec readlink {} + 2>/dev/null ||
           for c in /proc/[0-9]*/cwd; do readlink "$c" 2>/dev/null || true; done
           # Container mounts protect checkouts even when Docker cleanup is disabled.
           if command -v docker >/dev/null 2>&1; then
             for c in $(docker ps -q 2>/dev/null); do docker inspect -f '{{range .Mounts}}{{.Source}}{{"\n"}}{{end}}' "$c" 2>/dev/null; done
           fi; } | sort -u || true)"
in_use() {
  local d="$1" c
  while IFS= read -r c; do
    [ -n "$c" ] || continue
    [[ "$c" == "$d" || "$c" == "$d"/* ]] && return 0
  done <<<"$CWDS"
  return 1
}

# bot instruction files (SOUL.md, TOOLS.md, AGENTS.md...) name tool dirs as ~/workspace/x
REFS="$( { crontab -l 2>/dev/null; cat "$H"/.openclaw/*.json "$H"/.config/systemd/user/*.service \
           /etc/systemd/system/*.service "$H"/bin/* "$H"/identities/*/scripts/* \
           "$H"/identities/*/*.md "$H"/workspace/*.md "$H"/.openclaw/workspace/*.md 2>/dev/null; } | grep -aE "$H/|~/" || true)"
referenced() { # exact path ($H/x or ~/x) followed by a non-name char or EOL
  local p re
  # shellcheck disable=SC2088
  for p in "$1" "~/${1#"$H"/}"; do
    re="$(printf '%s' "$p" | sed 's/[][\.*^$+?(){}|/]/\\&/g')"
    grep -qE "${re}([^A-Za-z0-9_.-]|\$)" <<<"$REFS" && return 0
  done
  return 1
}
declare -A HANDLED=()   # paths already removed/counted this run (dry-run would otherwise count twice)

foreign_owned() { [ -n "$(find "$1" ! -user "$ME" -print -quit 2>/dev/null)" ]; }

recent() { # $1 dir, $2 find -newermt spec; true if any file newer (outside .git)
  [ -n "$(find "$1" \( -path "$1/.git" -o -name node_modules \) -prune -o \( -type f -o -type l \) -newermt "$2" -print -quit 2>/dev/null)" ]
}

bytes() { local b; b="$(du -sb "$1" 2>/dev/null)"; echo "${b%%[[:space:]]*}" | grep -E '^[0-9]+$' || echo 0; }
gb() { awk -v b="$1" 'BEGIN{printf "%.2f", b/1073741824}'; }

skip() { SKIPPED=$((SKIPPED+1)); log "KEEP  $1 — $2"; }

glab_state() { # repo n -> state or empty
  glab api "projects/${GITLAB_GROUP}%2F$1/merge_requests/$2" 2>/dev/null | jq -r '.state // empty' 2>/dev/null || true
}
open_mr_for_branch() { # repo branch -> count or empty on error
  local enc; enc="$(jq -rn --arg b "$2" '$b|@uri')"
  glab api "projects/${GITLAB_GROUP}%2F$1/merge_requests?state=opened&source_branch=$enc" 2>/dev/null | jq -r 'length' 2>/dev/null || true
}

never() { # $1 dir -> 0 if it must never be removed, reason on stdout
  local d="$1" name url base
  name="$(basename "$d")"
  is_protected "$d" && { echo protected; return 0; }
  [[ "$name" =~ $NEVER_RE ]] && { echo "checkuploop (never removed)"; return 0; }
  [[ "$name" =~ $HOME_DIRS_RE ]] && { echo "agent-home dir (never removed)"; return 0; }
  referenced "$d" && { echo "referenced by cron/config/scripts (never removed)"; return 0; }
  [[ "$name" == rev || "$name" == *-main-ro ]] && { echo "base clone (never removed)"; return 0; }
  if [ -e "$d/.git" ]; then
    url="$(git -C "$d" remote get-url origin 2>/dev/null || true)"; base="${url##*/}"; base="${base%.git}"
    [ -n "$base" ] && [ "$name" = "$base" ] && { echo "base clone (never removed)"; return 0; }
  fi
  [ -e "$d/.gc-keep" ] && { echo ".gc-keep marker"; return 0; }
  return 1
}

old() { ! recent "$1" "-${OLD_D} days"; }

rel() { local r="${1#"$H"/}"; r="${r#/}"; echo "${r//\//__}"; }

backup_repo() { # $1 repo dir, $2 dest dir; saves unique work. Fails (non-zero) only if a write fails.
  local d="$1" dst="$2" n st un
  if ! git -C "$d" rev-parse --git-dir >/dev/null 2>&1; then
    mkdir -p "$dst" && { echo "unreadable git dir (broken worktree?)"; ls -la "$d"; } > "$dst/info.txt" 2>&1; return
  fi
  n="$(git -C "$d" rev-list --count HEAD --not --remotes 2>/dev/null || echo 0)"
  st="$(git -C "$d" status --porcelain --untracked-files=no 2>/dev/null || true)"
  un="$(git -C "$d" ls-files --others --exclude-standard 2>/dev/null | head -1 || true)"
  [ "$n" = 0 ] && [ -z "$st" ] && [ -z "$un" ] && return 0
  mkdir -p "$dst" || return 1
  { echo "path: $d"; echo "branch: $(git -C "$d" rev-parse --abbrev-ref HEAD 2>/dev/null)";
    echo "head: $(git -C "$d" rev-parse HEAD 2>/dev/null)"; echo "origin: $(git -C "$d" remote get-url origin 2>/dev/null)";
    echo "unpushed commits: $n"; } > "$dst/info.txt" || return 1
  if [ "$n" != 0 ]; then git -C "$d" bundle create -q "$dst/unpushed.bundle" HEAD --not --remotes >/dev/null 2>&1 || return 1; fi
  if [ -n "$st" ]; then git -C "$d" diff --binary HEAD > "$dst/uncommitted.patch" 2>/dev/null || return 1; fi
  if [ -n "$un" ]; then
    local sz
    sz="$(git -C "$d" ls-files -z --others --exclude-standard | (cd "$d" && xargs -0r du -cb 2>/dev/null) | tail -1 | cut -f1 || true)"
    git -C "$d" ls-files --others --exclude-standard > "$dst/untracked-files.txt" || return 1
    if [ "${sz:-0}" -le 20000000 ]; then
      git -C "$d" ls-files -z --others --exclude-standard | tar -C "$d" --null -T - -czf "$dst/untracked.tgz" 2>/dev/null || return 1
    fi
  fi
}

backup_tree() { # $1 dir: back up the dir's own repo (if any) and every nested repo (depth <= 4)
  local d="$1" g r dst
  dst="$BACKUP/$(date +%F)"
  [ "$APPLY" = 1 ] || return 0
  while IFS= read -r g; do
    r="$(dirname "$g")"
    backup_repo "$r" "$dst/$(rel "$r")" || return 1
  done < <(find "$d" -maxdepth 5 -name node_modules -prune -o -name .git -print -prune 2>/dev/null)
}

hard_rm() { # $1 path; sudo for root leftovers
  if foreign_owned "$1"; then sudo -n rm -rf -- "$1" 2>>"$LOG"; else rm -rf -- "$1" 2>>"$LOG"; fi
  [ ! -e "$1" ]
}

hard_remove() { # $1 dir, $2 what -> removes after backup; counts + logs
  local d="$1" what="$2" sz
  [ -n "${HANDLED[$d]:-}" ] && return 0
  HANDLED["$d"]=1
  sz="$(bytes "$d")"
  if [ "$APPLY" = 1 ]; then
    backup_tree "$d" || { skip "$d" "backup failed, kept"; return 1; }
    hard_rm "$d" || { skip "$d" "rm failed (see log)"; return 1; }
  fi
  FREED=$((FREED+sz)); REMOVED=$((REMOVED+1))
  log "RM    $d ($what, untouched >${OLD_D}d, $(gb "$sz") GB)"
}

consider_old() { # hard-age path for git dirs; returns 0 if handled (removed or kept)
  local d="$1" parent wt kept=0
  if [ -f "$d/.git" ]; then
    parent="$(git -C "$d" rev-parse --path-format=absolute --git-common-dir 2>/dev/null || true)"
    hard_remove "$d" "old worktree" || return 0
    [ -n "$parent" ] && [ -d "$parent" ] && PRUNE_PARENTS["${parent%/.git}"]=1
    return 0
  fi
  [ "$APPLY" = 1 ] && git -C "$d" worktree prune 2>/dev/null || true
  while IFS= read -r wt; do
    [ "$wt" = "$d" ] && continue
    [ -e "$wt" ] || continue   # stale entry; prune handles it (or dry-run would)
    if in_use "$wt" || ! old "$wt" || never "$wt" >/dev/null; then kept=1; continue; fi
    hard_remove "$wt" "old linked worktree of $(basename "$d")" || kept=1
  done < <(git -C "$d" worktree list --porcelain 2>/dev/null | sed -n 's/^worktree //p')
  [ "$kept" = 1 ] && { skip "$d" "old, but has a recent/in-use linked worktree"; return 0; }
  hard_remove "$d" "old clone"
  return 0
}

consider_plain() { # non-git dir: only the hard-age rule applies
  local d="$1" why
  [ -L "$d" ] && return
  why="$(never "$d")" && { skip "$d" "$why"; return; }
  in_use "$d" && { skip "$d" "a process has cwd inside"; return; }
  old "$d" || { skip "$d" "non-git dir modified within ${OLD_D}d"; return; }
  hard_remove "$d" "old non-git dir"
}

consider_git() {
  local d="$1" name gitdir kind parent="" br ahead remote repo st n mrst=""
  name="$(basename "$d")"
  local why
  [ -L "$d" ] && { skip "$d" "symlink"; return; }
  why="$(never "$d")" && { skip "$d" "$why"; return; }
  in_use "$d" && { skip "$d" "a process has cwd inside"; return; }
  if old "$d"; then consider_old "$d"; return; fi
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
  foreign_owned "$d" && { skip "$d" "contains files not owned by $ME (root leftovers)"; return; }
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
  if [[ "$name" =~ ^(test|fix)-(.+)-MR([0-9]+)$ ]] && [[ " $REPOS " == *" ${BASH_REMATCH[2]} "* ]]; then
    repo="${BASH_REMATCH[2]}"; n="${BASH_REMATCH[3]}"
    mrst="$(glab_state "$repo" "$n")"
    case "$mrst" in
      merged|closed) : ;;
      "") skip "$d" "MR $repo!$n state unknown (API error)"; return ;;
      *) skip "$d" "MR MR $repo!$n is $mrst"; return ;;
    esac
  else
    remote="$(git -C "$d" remote get-url origin 2>/dev/null || true)"
    if [[ "$remote" =~ gitlab\.com[:/]${GITLAB_GROUP}/([^/]+)(\.git)?$ ]] && [ -n "$GITLAB_GROUP" ] && [[ "$br" != main && "$br" != master && "$br" != HEAD && "$br" != '?' ]]; then
      repo="${BASH_REMATCH[1]%.git}"
      n="$(open_mr_for_branch "$repo" "$br")"
      [ -z "$n" ] && { skip "$d" "open-MR lookup failed for $repo:$br"; return; }
      [ "$n" = 0 ] || { skip "$d" "open MR on $repo:$br"; return; }
    fi
  fi
  local sz; sz="$(bytes "$d")"
  if [ "$APPLY" = 1 ]; then
    if [ "$kind" = worktree ]; then
      # git refuses worktrees with submodules; the checks above proved it clean + pushed
      if git -C "$parent" worktree remove "$d" >>"$LOG" 2>&1 || hard_rm "$d"; then
        PRUNE_PARENTS["$parent"]=1
      else
        skip "$d" "git worktree remove failed (see log)"; return
      fi
    else
      rm -rf -- "$d" 2>>"$LOG" || { skip "$d" "rm failed"; return; }
    fi
  fi
  FREED=$((FREED+sz)); REMOVED=$((REMOVED+1))
  log "RM    $d ($kind, $(gb "$sz") GB, branch=$br${mrst:+, mr=$mrst})"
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
  [ -d "$e" ] && in_use "$e" && { skip "$e" "a process has cwd inside"; return; }
  [ -n "$(find "$e" -path '*/.git/*.lock' -print -quit 2>/dev/null)" ] && { skip "$e" "git lock file present"; return; }
  sz="$(bytes "$e")"
  if [ "$APPLY" = 1 ]; then rm -rf -- "$e" 2>>"$LOG" || { skip "$e" "rm failed"; return; }; fi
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

if [ "$APPLY" = 1 ] && [ "$DF" -ge "$DF_ALERT" ] && [ -n "$RELAY" ]; then
  host="$(hostname -s)"
  body="$(jq -cn --arg t "workspace-gc on $host: root disk still ${DF}% after GC ($SUMMARY) — log $LOG" '{text:$t}')"
  if /usr/bin/curl -s -m 15 -X POST "$RELAY" -H 'Content-Type: application/json' -d "$body" >>"$LOG" 2>&1; then
    log "ALERT posted to relay ($RELAY)"
  else
    log "WARN  relay post failed ($RELAY)"
  fi
fi
