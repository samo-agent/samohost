#!/usr/bin/env bash
# Hardening suite for workspace-gc.sh: freshness, MR-state rule, scratch rule,
# verified backups + tombstones, path safety, protected refs. Pairs with
# workspace-gc.test.sh (legacy behaviour).
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
GC="$ROOT/workspace-gc.sh"
BK="$H/backups/workspace-gc"

# ---- stubs --------------------------------------------------------------------
# glab: MR 1 merged(feat-done) 2 opened 3 closed(feat-done) 4 merged but source_branch=other
#       5 slow 6 error 7 merged (matched by sha only)
cat > "$T/stub/glab" <<STUB
#!/usr/bin/env bash
echo "\$*" >> "$T/glab.calls"
case "\$*" in
  *merge_requests/1)  echo '{"state":"merged","source_branch":"feat-done","sha":"$FEAT_DONE_SHA"}' ;;
  *merge_requests/2)  echo '{"state":"opened","source_branch":"feat-done","sha":"$FEAT_DONE_SHA"}' ;;
  *merge_requests/3)  echo '{"state":"closed","source_branch":"feat-done","sha":"$FEAT_DONE_SHA"}' ;;
  *merge_requests/4)  echo '{"state":"merged","source_branch":"other","sha":"0000000000000000000000000000000000000000"}' ;;
  *merge_requests/5)  sleep 6; echo '{"state":"merged","source_branch":"feat-done","sha":"$FEAT_DONE_SHA"}' ;;
  *merge_requests/7)  echo '{"state":"merged","source_branch":"other","sha":"$FEAT_DONE_SHA"}' ;;
  *source_branch=*)   echo '[]' ;;
  *) exit 1 ;;
esac
STUB
cat > "$T/stub/gh" <<STUB
#!/usr/bin/env bash
echo "\$*" >> "$T/gh.calls"
case "\$*" in
  *repos/own/repo-g/pulls/9) echo '{"state":"closed","merged":true,"head":{"ref":"feat-done","sha":"$FEAT_DONE_SHA"}}' ;;
  *) exit 1 ;;
esac
STUB
chmod +x "$T/stub/glab" "$T/stub/gh"

export GC_HOME="$H" GC_LOG="$T/gc.log" GC_RELAY_URL="" GC_SKIP_DOCKER=1 GC_API_TIMEOUT=2
export GC_ROOTS="$T/elsewhere" GC_SCRATCH_ROOTS="$H/top"
mkdir -p "$H/top" "$T/elsewhere"
run_gc() { "$GC" --apply > "$T/out.$1" 2>&1; }

# ---- 2. freshness: .git activity never refreshes a checkout ------------------------
mk fr-top feat-done;              age "$W/fr-top" 20; touch_now "$W/fr-top/.git"      # bot `git fetch`
mkdir -p "$W/fr-container";       git clone -q "$T/remote.git" "$W/fr-container/inner" 2>/dev/null
age "$W/fr-container" 20;         touch_now "$W/fr-container/inner/.git"                # nested clone fetched
mk fr-dirmtime feat-done;         age "$W/fr-dirmtime" 20; touch "$W/fr-dirmtime"       # only the dir mtime is fresh
mk fr-fresh-file feat-done;       age "$W/fr-fresh-file" 20; touch "$W/fr-fresh-file/c"
mkdir -p "$W/fr-nm/node_modules/x"; echo n > "$W/fr-nm/f"; echo n > "$W/fr-nm/node_modules/x/f"; age "$W/fr-nm" 20; touch "$W/fr-nm/node_modules/x/f"

# ---- 3. MR-state rule ------------------------------------------------------------------
mk w-MR1 feat-done                                 # merged, branch matches, clean -> removed (young)
mk w-MR2 feat-done                                 # opened -> kept
mk w-MR3 feat-done                                 # closed -> removed
mk w-MR4 feat-open                                 # merged but checkout is on another branch -> kept
mk w-MR5 feat-done                                 # API slower than timeout -> unknown -> kept
mk w-MR6 feat-done                                 # API error -> kept
mk w-MR7 feat-done; git -C "$W/w-MR7" checkout -q --detach "$FEAT_DONE_SHA"   # sha matches -> removed
mk fix-MR1-extra feat-done                         # not `-MR<n>$` -> kept
mk mr1-thing feat-done; mk x-mr1 feat-done; mk rev-1 feat-done
mk cache-a-MR1 feat-done; mk cache-b-MR1 feat-done # one API call for both
mk dirty-MR1 feat-done; echo wip >> "$W/dirty-MR1/c"; echo new > "$W/dirty-MR1/untracked.txt"   # merged+dirty -> verified backup then removed
mk gh-MR9 feat-done "https://github.com/own/repo-g.git"
mk local-MR1 feat-done "$T/remote.git"             # origin does not resolve to a forge project -> kept

# ---- 4. scratch rule (non-git dirs untouched >=2d) -----------------------------------
mkscratch() { mkdir -p "$1"; echo x > "$1/f"; age "$1" "${2:-3}"; }
mkscratch "$W/rev-old"; mkscratch "$W/rev-young" 1; mkscratch "$W/foo-scratch"; mkscratch "$W/_review"
mkscratch "$W/shots-1"; mkscratch "$H/top/tmp-a"; mkscratch "$H/top/other-a"
mkscratch "$W/holder/tmp-nested"; echo k > "$W/holder/keep"; age "$W/holder" 1      # tmp* only at top level of a root
mkscratch "$W/rev-open"; spawn bash -c "exec 3<'$W/rev-open/f'; exec sleep 300"
mkscratch "$W/rev-cwd";  spawn bash -c "cd '$W/rev-cwd' && exec sleep 300"
mkscratch "$W/rev-nested"; git clone -q "$T/remote.git" "$W/rev-nested/repo" 2>/dev/null; age "$W/rev-nested" 3   # holds a repo -> git rules, not scratch
mkscratch "$W/rev-keep"; touch "$W/rev-keep/.gc-keep"; age "$W/rev-keep" 3
mkscratch "$W/rev-checkuploop"
mkscratch "$W/rev-soul"; echo s > "$W/rev-soul/SOUL.md"; age "$W/rev-soul" 3
mkdir -p "$T/outside"; echo o > "$T/outside/file"; age "$T/outside" 30
ln -s "$T/outside" "$W/link-out"
mkscratch "$W/rev-sl"; ln -s "$T/outside" "$W/rev-sl/escape"; age "$W/rev-sl" 3

# ---- protected refs survive EVERY rule (cron / user unit / openclaw.json) -----------
mkdir -p "$H/.config/systemd/user" "$H/.openclaw"
mkscratch "$W/ref-age" 20                                    # hard-age rule
mk ref-mr-MR1 feat-done                                      # MR rule
mkscratch "$W/rev-ref" 3                                     # scratch rule
echo "*/5 * * * * $W/ref-age/run.sh" > "$T/crontab"
printf '[Service]\nExecStart=%s/rev-ref/x\n' "$W" > "$H/.config/systemd/user/t.service"
printf '{"cwd":"%s/ref-mr-MR1"}\n' "$W" > "$H/.openclaw/openclaw.json"

# ---- 5. backups (verified) + tombstones -----------------------------------------------
mk bk-dirty feat-done; echo wip >> "$W/bk-dirty/c"; echo n > "$W/bk-dirty/new-file"
mkdir -p "$W/bk-dirty/node_modules/m"; echo big > "$W/bk-dirty/node_modules/m/x"; age "$W/bk-dirty" 20
mk bk-detached feat-done; ( cd "$W/bk-detached" && git checkout -q --detach && echo d > d && git add d && git commit -qm detached-work ); age "$W/bk-detached" 20
DET_SHA="$(git -C "$W/bk-detached" rev-parse HEAD)"
mkdir -p "$W/bk-norem"; ( cd "$W/bk-norem" && git init -q . && echo a > a && git add a && git commit -qm a && echo b >> a ); age "$W/bk-norem" 20
mk bk-ancient feat-done; ( cd "$W/bk-ancient" && echo u > u && git add u && git commit -qm u && echo w >> c ); age "$W/bk-ancient" 40
mk bk-clean feat-done; age "$W/bk-clean" 20

echo "# no sudo anywhere, no hard-coded home"
if ! grep -nE '(^|[^A-Za-z])sudo( |$)' "$ROOT"/workspace-gc.sh "$ROOT"/hygiene-lib.sh 2>/dev/null | grep -v '^[^:]*:[0-9]*:[[:space:]]*#' | grep -q .; then ok "no sudo in workspace-gc.sh / hygiene-lib.sh"; else bad "sudo present"; fi
[ -f "$ROOT/hygiene-lib.sh" ] && ok "hygiene-lib.sh exists" || bad "hygiene-lib.sh exists"

echo "# dry-run is the default and removes nothing"
"$GC" > "$T/out.dry" 2>&1
exists "$W/fr-top" "default run is dry-run"
exists "$W/w-MR1" "default run is dry-run (MR)"

echo "# path-safety unit checks (hy_path_ok)"
# shellcheck disable=SC1090
export HY_HOME="$H" HY_ROOTS="$W:$T/elsewhere"
. "$ROOT/hygiene-lib.sh"
if declare -F hy_path_ok >/dev/null; then
  mkdir -p "$W/okdir"
  hy_path_ok "$W/okdir"            && ok "path ok: dir under root"       || bad "path ok: dir under root"
  hy_path_ok "/"                   && bad "refuse /"                     || ok "refuse /"
  hy_path_ok "$H"                  && bad "refuse \$HOME"                || ok "refuse \$HOME"
  hy_path_ok "$W"                  && bad "refuse the root itself"       || ok "refuse the root itself"
  hy_path_ok "$W/link-out"         && bad "refuse symlink"               || ok "refuse symlink"
  hy_path_ok "$W/rev-sl/escape/file" && bad "refuse path through symlink" || ok "refuse path through symlink"
  hy_path_ok "$T/outside"          && bad "refuse path outside roots"    || ok "refuse path outside roots"
  hy_path_ok "$W/nonexistent"      && bad "refuse nonexistent"           || ok "refuse nonexistent"
  hy_path_ok "$W/../home"          && bad "refuse dotdot"                || ok "refuse dotdot"
else bad "hy_path_ok defined"; fi
unset HY_HOME HY_ROOTS

echo "# apply run 1"
: > "$T/glab.calls"
run_gc 1
echo "## freshness"
missing "$W/fr-top"        ".git touched, tree old -> removed"
missing "$W/fr-container"  "container with fetched nested clone, tree old -> removed"
missing "$W/fr-dirmtime"   "only dir mtime fresh -> removed"
exists  "$W/fr-fresh-file" "tree file fresh -> kept"
missing "$W/fr-nm"         "fresh file only inside node_modules -> removed"
echo "## MR rule"
missing "$W/w-MR1" "MR merged + branch match + clean -> removed (young)"
exists  "$W/w-MR2" "MR opened -> kept"
missing "$W/w-MR3" "MR closed -> removed"
exists  "$W/w-MR4" "MR merged but branch differs from source_branch -> kept"
exists  "$W/w-MR5" "MR API timeout -> unknown -> kept"
exists  "$W/w-MR6" "MR API error -> unknown -> kept"
missing "$W/w-MR7" "detached HEAD == MR sha -> removed"
exists  "$W/fix-MR1-extra" "name not ending -MR<n> -> kept"
exists  "$W/mr1-thing" "mr<n> inside name -> kept"
exists  "$W/x-mr1" "lowercase mr1 -> kept"
exists  "$W/rev-1" "rev-<n> -> kept"
exists  "$W/local-MR1" "origin without forge project -> kept"
missing "$W/cache-a-MR1" "cache dir a removed"; missing "$W/cache-b-MR1" "cache dir b removed"
n="$(grep -c 'merge_requests/1$' "$T/glab.calls" || true)"
[ "$n" = 1 ] && ok "MR state cached per run (1 call for merged MR 1... got $n)" || { bad "MR state cached per run (got $n calls)"; }
missing "$W/gh-MR9" "GitHub PR closed/merged -> removed"
missing "$W/dirty-MR1" "merged + dirty + verified backup -> removed"
D="$BK/$(date +%F)"
[ -s "$D/workspace__dirty-MR1/uncommitted.patch" ] && ok "merged+dirty: patch saved" || bad "merged+dirty: patch saved"
echo "## scratch rule"
missing "$W/rev-old" "rev-* 3d -> removed"; exists "$W/rev-young" "rev-* 1d -> kept"
missing "$W/foo-scratch" "*-scratch 3d -> removed"; missing "$W/_review" "_review 3d -> removed"
missing "$W/shots-1" "shots-* 3d -> removed"
missing "$H/top/tmp-a" "tmp* at top of scratch root -> removed"; exists "$H/top/other-a" "non-scratch name at scratch root -> kept"
exists "$W/holder/tmp-nested" "tmp* nested below top level -> kept"
exists "$W/rev-open" "scratch dir with an open file -> kept"
exists "$W/rev-cwd"  "scratch dir with process cwd -> kept"
exists "$W/rev-nested" "scratch dir holding a git repo -> kept (git rules)"
exists "$W/rev-keep" ".gc-keep -> kept"
exists "$W/rev-checkuploop" "checkuploop name -> kept"
exists "$W/rev-soul" "agent-home (SOUL.md) -> kept"
echo "## symlinks"
exists "$W/link-out" "symlink in workspace not followed/removed"
exists "$T/outside/file" "symlink target outside roots intact"
# rev-sl is removed (scratch, 3d) but the symlink target must survive
missing "$W/rev-sl" "scratch dir containing a symlink -> removed"
exists "$T/outside/file" "symlink inside removed dir not followed"
echo "## protected refs survive every rule"
exists "$W/ref-age" "referenced by crontab survives hard-age rule"
exists "$W/ref-mr-MR1" "referenced by openclaw.json survives MR rule"
exists "$W/rev-ref" "referenced by user unit survives scratch rule"
echo "## backups"
D="$BK/$(date +%F)"
missing "$W/bk-dirty" "dirty 20d -> removed"
[ -s "$D/workspace__bk-dirty/uncommitted.patch" ] && grep -q '^+wip' "$D/workspace__bk-dirty/uncommitted.patch" && ok "patch non-empty with change" || bad "patch non-empty with change"
tar -tzf "$D/workspace__bk-dirty/untracked.tgz" 2>/dev/null | grep -q new-file && ok "untracked tgz has new-file" || bad "untracked tgz has new-file"
! tar -tzf "$D/workspace__bk-dirty/untracked.tgz" 2>/dev/null | grep -q node_modules && ok "untracked tgz excludes node_modules" || bad "untracked tgz excludes node_modules"
missing "$W/bk-detached" "detached-HEAD commit 20d -> removed"
if git -C "$T/seed" bundle verify "$D/workspace__bk-detached/unpushed.bundle" >/dev/null 2>&1 && git bundle list-heads "$D/workspace__bk-detached/unpushed.bundle" 2>/dev/null | grep -q "$DET_SHA"; then ok "bundle verifies and contains the detached HEAD commit"; else bad "bundle verifies and contains the detached HEAD commit"; fi
missing "$W/bk-norem" "repo with no remote -> removed"
git bundle verify "$D/workspace__bk-norem/unpushed.bundle" >/dev/null 2>&1 && ok "no-remote repo: bundle (--all) verifies" || bad "no-remote repo: bundle (--all) verifies"
[ -s "$D/workspace__bk-norem/uncommitted.patch" ] && ok "no-remote repo: patch saved" || bad "no-remote repo: patch saved"
missing "$W/bk-ancient" "dirty+unpushed 40d -> removed"
[ ! -e "$D/workspace__bk-ancient" ] && ok ">=30d: no backup (owner policy)" || bad ">=30d: no backup (owner policy)"
missing "$W/bk-clean" "clean pushed 20d -> removed"
[ ! -e "$D/workspace__bk-clean" ] && ok "clean+pushed: nothing to back up" || bad "clean+pushed: nothing to back up"
echo "## tombstones"
grep -E "TOMB path=$W/bk-dirty head=[0-9a-f]{40} branch=feat-done dirty=[1-9]+ unpushed=0" "$T/gc.log" >/dev/null && ok "tombstone: path/head/branch/dirty/unpushed" || { bad "tombstone: path/head/branch/dirty/unpushed"; grep TOMB "$T/gc.log" | head -3; }
grep -E "TOMB path=$W/bk-ancient head=[0-9a-f]{40} branch=feat-done dirty=[1-9]+ unpushed=1" "$T/gc.log" >/dev/null && ok "tombstone for unbacked-up 40d repo" || bad "tombstone for unbacked-up 40d repo"
echo "## in-use survive"
# (rev-open / rev-cwd above)

echo "# backup failure blocks removal"
# (a) bundle verify fails
mk bf-verify feat-done; ( cd "$W/bf-verify" && echo u > u && git add u && git commit -qm u ); age "$W/bf-verify" 20
mkdir -p "$T/gitwrap"; REALGIT="$(command -v git)"
cat > "$T/gitwrap/git" <<STUB
#!/usr/bin/env bash
case "\$*" in *"bundle verify"*) exit 1;; esac
exec "$REALGIT" "\$@"
STUB
chmod +x "$T/gitwrap/git"
PATH="$T/gitwrap:$PATH" run_gc bf1
exists "$W/bf-verify" "bundle verify fails -> kept"
grep -q 'KEEP.*bf-verify' "$T/gc.log" && ok "kept with a log line" || bad "kept with a log line"
# (b) backup dir not writable
mk bf-nowrite feat-done; echo w >> "$W/bf-nowrite/c"; age "$W/bf-nowrite" 20
: > "$T/not-a-dir"; GC_BACKUP="$T/not-a-dir/bk" run_gc bf2
exists "$W/bf-nowrite" "backup dir unwritable -> kept"
# (c) not enough free space
mk bf-space feat-done; echo w >> "$W/bf-space/c"; age "$W/bf-space" 20
GC_BACKUP_MIN_FREE_MB=999999999 run_gc bf3
exists "$W/bf-space" "insufficient free space for backup -> kept"
# (d) once the failure condition is gone the same dirs are removed
run_gc bf4
missing "$W/bf-verify" "bundle verify ok again -> removed"
missing "$W/bf-nowrite" "backup works again -> removed"
missing "$W/bf-space" "space ok again -> removed"

echo "# tool absent / unknown MR state falls through to age rules"
mk abs-MR1 feat-done; GC_GLAB_BIN=/nonexistent/glab run_gc abs
exists "$W/abs-MR1" "glab absent -> unknown -> kept (young)"
mk abs-old-MR1 feat-done; age "$W/abs-old-MR1" 20; GC_GLAB_BIN=/nonexistent/glab run_gc abs2
missing "$W/abs-old-MR1" "glab absent but untouched 20d -> removed by age rule"

echo "# in-use survive even when the MR is merged"
mk busy-MR1 feat-done; spawn bash -c "cd '$W/busy-MR1' && exec sleep 300"; sleep 0.3
run_gc busy
exists "$W/busy-MR1" "merged MR checkout with a process cwd inside -> kept"

echo "# idempotent"
run_gc idem
grep -q 'removed 0 |' "$T/out.idem" && ok "second apply removes nothing" || bad "second apply removes nothing"
exists "$T/outside/file" "outside target still intact at the end"
finish
