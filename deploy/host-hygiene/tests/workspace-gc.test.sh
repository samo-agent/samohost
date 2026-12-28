#!/usr/bin/env bash
# Plain-shell test for ~/bin/workspace-gc.sh. Builds a fake $HOME in a temp dir,
# stubs glab, runs the GC in dry-run then apply, and asserts what survives.
set -euo pipefail
GC="${GC:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/workspace-gc.sh}"
T="$(mktemp -d)"; SLEEPER=""; SLEEPER2=""
cleanup() { kill ${SLEEPER:-} ${SLEEPER2:-} 2>/dev/null || true; sudo -n rm -rf "$T" 2>/dev/null || rm -rf "$T"; }
trap cleanup EXIT
H="$T/home"; W="$H/workspace"; mkdir -p "$W" "$H/identities/agent-a/worktrees" "$H/identities/agent-a/tmp" "$T/stub"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "ok   - $1"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL - $1"; }
exists()  { if [ -e "$1" ]; then ok "$2"; else bad "$2"; fi; }
missing() { if [ ! -e "$1" ]; then ok "$2"; else bad "$2"; fi; }
age() { find "$1" -exec touch -h -d "${2:-5} days ago" {} +; }

# stub glab: MR 1 merged, MR 2 opened, MR 3 closed; branch "feat-open" has an open MR
cat > "$T/stub/glab" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *merge_requests/1)  echo '{"state":"merged","source_branch":"feat-done"}' ;;
  *merge_requests/2)  echo '{"state":"opened","source_branch":"feat-done"}' ;;
  *merge_requests/3)  echo '{"state":"closed","source_branch":"feat-done"}' ;;
  *source_branch=feat-open*) echo '[{"iid":9}]' ;;
  *source_branch=*)   echo '[]' ;;
  *) exit 1 ;;
esac
STUB
chmod +x "$T/stub/glab"; export PATH="$T/stub:$PATH"

# "remote": bare repo + seed; remote URL mimics gitlab so the MR/branch checks run
git init -q --bare "$T/remote.git"
git clone -q "$T/remote.git" "$T/seed" 2>/dev/null
( cd "$T/seed" && git checkout -q -b main && echo a > a && git add a && git commit -qm init && git push -q origin main
  git checkout -q -b feat-open && echo b > b && git add b && git commit -qm b && git push -q origin feat-open
  git checkout -q -b feat-done && echo c > c && git add c && git commit -qm c && git push -q origin feat-done )

mk() { # name branch
  git clone -q "$T/remote.git" "$W/$1" 2>/dev/null
  git -C "$W/$1" checkout -q "$2"
  git -C "$W/$1" remote set-url origin "https://gitlab.com/grp/repo-a.git"
  git -C "$W/$1" config "url.$T/remote.git.insteadOf" x   # keep git offline-safe
}
mk clean-old          feat-done;  age "$W/clean-old"
mk dirty-old          feat-done;  echo x >> "$W/dirty-old/c"; age "$W/dirty-old"
mk recent             feat-done
mk inuse-old          feat-done;  age "$W/inuse-old"
mk unpushed-old       feat-done;  ( cd "$W/unpushed-old" && echo u > u && git add u && git commit -qm u ); age "$W/unpushed-old"
mk openmr-branch-old  feat-open;  age "$W/openmr-branch-old"
mk fix-repo-a-MR1 feat-done; age "$W/fix-repo-a-MR1"
mk test-repo-a-MR2 feat-done; age "$W/test-repo-a-MR2"
mk fix-repo-d-MR3       feat-done;  age "$W/fix-repo-d-MR3"
mk fix-repo-d-MR4       feat-done;  age "$W/fix-repo-d-MR4"            # glab errors -> keep
mk air-reactivate     feat-done;  age "$W/air-reactivate"          # protected
mk locked-old         feat-done;  touch "$W/locked-old/.git/index.lock"; age "$W/locked-old"
# worktree under identities/agent-a/worktrees from a parent clone in the fake home
git clone -q "$T/remote.git" "$H/parent" 2>/dev/null
git -C "$H/parent" worktree add -q "$H/identities/agent-a/worktrees/wt-old" feat-done 2>/dev/null
age "$H/identities/agent-a/worktrees/wt-old"
# tmp scratch
mkdir -p "$H/identities/agent-a/tmp/old-scratch" "$H/identities/agent-a/tmp/new-scratch"
echo x > "$H/identities/agent-a/tmp/old-scratch/f"; age "$H/identities/agent-a/tmp/old-scratch" 10
echo y > "$H/identities/agent-a/tmp/new-scratch/f"
# ---- hard age (GC_OLD_D, default 14d): old checkouts go even if dirty/unpushed/open MR; work is backed up first
mk dirty-ancient      feat-done;  echo x >> "$W/dirty-ancient/c"; echo n > "$W/dirty-ancient/new-file"; age "$W/dirty-ancient" 20
mk unpushed-ancient   feat-done;  ( cd "$W/unpushed-ancient" && echo u > u && git add u && git commit -qm u ); age "$W/unpushed-ancient" 20
mk test-repo-b-MR2 feat-done; age "$W/test-repo-b-MR2" 20      # MR opened, but untouched 20d
mk fix-checkuploop-ancient feat-done; age "$W/fix-checkuploop-ancient" 20  # checkuploop -> never
mk repo-a       main;       age "$W/repo-a" 20             # base clone (dir == repo name) -> never
mk gckeep-ancient     feat-done;  touch "$W/gckeep-ancient/.gc-keep"; age "$W/gckeep-ancient" 20
mk inuse-ancient      feat-done;  age "$W/inuse-ancient" 20
mk upstream-mismatch  feat-done;  git -C "$W/upstream-mismatch" branch -q -u origin/main; age "$W/upstream-mismatch"  # pushed, upstream points elsewhere
mkdir -p "$W/plain-ancient/sub" "$W/plain-recent" "$W/checkuploop-notes"
echo x > "$W/plain-ancient/sub/f"; age "$W/plain-ancient" 20
echo x > "$W/plain-recent/f";      age "$W/plain-recent" 5
echo x > "$W/checkuploop-notes/f"; age "$W/checkuploop-notes" 20
mkdir -p "$W/nested-ancient"; git clone -q "$T/remote.git" "$W/nested-ancient/head" 2>/dev/null
( cd "$W/nested-ancient/head" && git checkout -q feat-done && echo z > z && git add z && git commit -qm nested-unpushed ); age "$W/nested-ancient" 20
mkdir -p "$H/identities/agent-b/work"; git clone -q "$T/remote.git" "$H/identities/agent-b/work/old-work" 2>/dev/null; git -C "$H/identities/agent-b/work/old-work" checkout -q main; age "$H/identities/agent-b/work/old-work" 20
mk parent-ancient     feat-done;  git -C "$W/parent-ancient" worktree add -q "$T/elsewhere/child-ancient" main 2>/dev/null
age "$W/parent-ancient" 20; age "$T/elsewhere/child-ancient" 20
mk parent-busy        feat-done;  git -C "$W/parent-busy" worktree add -q "$T/elsewhere/child-recent" main 2>/dev/null; age "$W/parent-busy" 20
git clone -q "$T/remote.git" "$T/gone-parent" 2>/dev/null
git -C "$T/gone-parent" worktree add -q "$H/identities/agent-a/worktrees/broken-ancient" feat-done 2>/dev/null
rm -rf "$T/gone-parent"; age "$H/identities/agent-a/worktrees/broken-ancient" 20
ROOTTEST=0
if sudo -n true 2>/dev/null; then ROOTTEST=1
  mk root-ancient feat-done; mkdir "$W/root-ancient/out"; echo r > "$W/root-ancient/out/r"; sudo -n chown -R root:root "$W/root-ancient/out"
  sudo -n touch -d "20 days ago" "$W/root-ancient/out/r" "$W/root-ancient/out"; age "$W/root-ancient" 20 2>/dev/null || true
fi
mkdir -p "$W/memory" "$W/tool-ref" "$H/bin"; echo n > "$W/memory/2026-01-01.md"; echo t > "$W/tool-ref/t"
age "$W/memory" 20; age "$W/tool-ref" 20
echo "*/5 * * * * $W/tool-ref/t >> /dev/null" > "$H/bin/some-cron.sh"      # referenced by a script -> never
mkdir -p "$W/bot-tools" "$H/identities/agent-c"; echo t > "$W/bot-tools/t"; age "$W/bot-tools" 20
echo '**Tools:** `~/workspace/bot-tools/task-status.py`' > "$H/identities/agent-c/SOUL.md"   # bot instructions, ~/ form
mk parent-ws          feat-done;  git -C "$W/parent-ws" worktree add -q "$W/zz-child-ws" main 2>/dev/null
age "$W/parent-ws" 20; age "$W/zz-child-ws" 20                              # child also in workspace: count once
BK="$H/backups/workspace-gc"; mkdir -p "$BK/2020-01-01/expired" "$BK/2026-01-01/fresh"
touch -d "70 days ago" "$BK/2020-01-01/expired" "$BK/2020-01-01"; touch -d "10 days ago" "$BK/2026-01-01/fresh" "$BK/2026-01-01"
( cd "$W/inuse-ancient" && exec sleep 300 ) & SLEEPER2=$!

# process holding cwd
( cd "$W/inuse-old" && exec sleep 300 ) & SLEEPER=$!
sleep 0.3

export GC_HOME="$H" GC_LOG="$T/gc.log" GC_RELAY_URL="" GC_SKIP_DOCKER=1 GC_PROTECTED="workspace/air-reactivate" GC_ROOTS="$T/elsewhere"

echo "# dry-run"
"$GC" > "$T/dry.out"
EXP=17   # root-owned leftovers are no longer removed (no sudo): ROOTTEST dir is kept
if grep -q "SUMMARY freed .* GB | removed $EXP | skipped .* | df [0-9]*%" "$T/dry.out"; then ok "dry-run summary line reports $EXP candidates"; else bad "dry-run summary (want $EXP)"; grep SUMMARY "$T/dry.out"; fi
exists "$W/clean-old" "dry-run deletes nothing"
exists "$W/dirty-ancient" "dry-run deletes nothing (hard age)"
if [ ! -d "$BK/$(date +%F)" ]; then ok "dry-run writes no backups"; else bad "dry-run writes no backups"; fi

echo "# apply"
"$GC" --apply > "$T/apply.out"
missing "$W/clean-old"             "clean+pushed+old -> removed"
exists  "$W/dirty-old"             "dirty -> kept"
exists  "$W/recent"                "recent (<48h) -> kept"
exists  "$W/inuse-old"             "in-use (process cwd) -> kept"
exists  "$W/unpushed-old"          "unpushed commit -> kept"
exists  "$W/openmr-branch-old"     "branch with open MR -> kept"
missing "$W/fix-repo-a-MR1"  "MR merged -> removed"
exists  "$W/test-repo-a-MR2" "MR opened -> kept"
missing "$W/fix-repo-d-MR3"          "MR closed -> removed"
exists  "$W/fix-repo-d-MR4"          "MR API error -> kept"
exists  "$W/air-reactivate"        "protected path -> kept"
exists  "$W/locked-old"            "git lock file -> kept"
missing "$H/identities/agent-a/worktrees/wt-old" "old clean worktree -> removed"
if git -C "$H/parent" worktree list | grep -q wt-old; then bad "worktree pruned from parent"; else ok "worktree pruned from parent"; fi
exists  "$H/parent"                "worktree parent repo kept"
missing "$H/identities/agent-a/tmp/old-scratch" "tmp >7d -> removed"
exists  "$H/identities/agent-a/tmp/new-scratch" "tmp <7d -> kept"
if grep -q "SUMMARY freed .* | removed $EXP | skipped" "$T/apply.out"; then ok "apply summary: removed $EXP"; else bad "apply summary (want $EXP)"; grep -E "SUMMARY|KEEP" "$T/apply.out"; fi
echo "# hard age"
missing "$W/dirty-ancient"          "dirty but untouched 20d -> removed"
missing "$W/unpushed-ancient"       "unpushed but untouched 20d -> removed"
missing "$W/test-repo-b-MR2"    "open MR but untouched 20d -> removed"
missing "$W/upstream-mismatch"      "pushed (upstream points at another branch) -> removed"
exists  "$W/fix-checkuploop-ancient" "checkuploop checkout -> never removed"
exists  "$W/checkuploop-notes"      "checkuploop non-git dir -> never removed"
exists  "$W/repo-a"           "base clone (dir == repo name) -> never removed"
exists  "$W/gckeep-ancient"         ".gc-keep -> kept even when old"
exists  "$W/inuse-ancient"          "in use -> kept even when old"
missing "$W/plain-ancient"          "non-git dir untouched 20d -> removed"
exists  "$W/plain-recent"           "non-git dir 5d -> kept"
exists  "$W/memory"                 "agent-home dir (memory/) -> never removed"
exists  "$W/tool-ref"               "dir referenced by cron/config/scripts -> never removed"
exists  "$W/bot-tools"              "dir named in a bot's SOUL.md as ~/workspace/... -> never removed"
missing "$W/parent-ws"              "old parent with old child in workspace -> removed"
missing "$W/zz-child-ws"            "its child -> removed (counted once)"
missing "$W/nested-ancient"         "non-git dir with nested repo, 20d -> removed"
missing "$H/identities/agent-b/work/old-work" "identities/*/work clone 20d -> removed"
missing "$T/elsewhere/child-ancient" "old linked worktree outside workspace -> removed with its old parent"
missing "$W/parent-ancient"         "old parent whose worktrees are all old -> removed"
exists  "$W/parent-busy"            "old parent with a recent linked worktree -> kept"
exists  "$T/elsewhere/child-recent" "recent linked worktree -> kept"
missing "$H/identities/agent-a/worktrees/broken-ancient" "broken worktree (parent gone), 20d -> removed"
if [ "$ROOTTEST" = 1 ]; then exists "$W/root-ancient" "old checkout with root-owned files -> kept (no sudo rm)"; fi
D="$BK/$(date +%F)"
if [ -s "$D/workspace__dirty-ancient/uncommitted.patch" ] && grep -q '^+x' "$D/workspace__dirty-ancient/uncommitted.patch"; then ok "backup: uncommitted diff saved"; else bad "backup: uncommitted diff saved"; ls -R "$D" 2>/dev/null | head -30; fi
if tar -tzf "$D/workspace__dirty-ancient/untracked.tgz" 2>/dev/null | grep -q new-file; then ok "backup: untracked files saved"; else bad "backup: untracked files saved"; fi
if git bundle list-heads "$D/workspace__unpushed-ancient/unpushed.bundle" >/dev/null 2>&1; then ok "backup: unpushed commits saved as bundle"; else bad "backup: unpushed bundle"; fi
if git bundle list-heads "$D/workspace__nested-ancient__head/unpushed.bundle" >/dev/null 2>&1; then ok "backup: nested repo unpushed commits saved"; else bad "backup: nested repo bundle"; ls -R "$D" 2>/dev/null | head -30; fi
if [ ! -e "$D/workspace__clean-old" ]; then ok "backup: nothing saved for clean+pushed"; else bad "backup: nothing saved for clean+pushed"; fi
missing "$BK/2020-01-01"            "backups older than 60d -> pruned"
exists  "$BK/2026-01-01/fresh"      "backups younger than 60d -> kept"
if grep -q 'SUMMARY' "$T/gc.log"; then ok "summary written to log"; else bad "summary written to log"; fi

echo "# second apply is a no-op"
"$GC" --apply > "$T/apply2.out"
if grep -q 'removed 0 |' "$T/apply2.out"; then ok "idempotent"; else bad "idempotent"; cat "$T/apply2.out"; fi

echo "# df alert posts one JSON line to the relay (threshold forced to 0, fake relay)"
PORT=$((20000 + RANDOM % 20000))
python3 - "$PORT" "$T/relay.body" <<'PY' & RELAY_PID=$!
import sys, http.server
port, out = int(sys.argv[1]), sys.argv[2]
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        open(out, "wb").write(self.rfile.read(int(self.headers["Content-Length"])))
        self.send_response(200); self.end_headers(); self.wfile.write(b'{"ok":true}')
    def log_message(self, *a): pass
http.server.HTTPServer(("127.0.0.1", port), H).handle_request()
PY
sleep 0.5
GC_DF_ALERT=0 GC_RELAY_URL="http://127.0.0.1:$PORT/test" "$GC" --apply > "$T/apply3.out"
wait "$RELAY_PID" 2>/dev/null || true
if jq -e '.text | test("disk still [0-9]+% after GC")' "$T/relay.body" >/dev/null 2>&1; then ok "relay got {text: ...}"; else bad "relay payload"; cat "$T/relay.body" 2>/dev/null; fi
if "$GC" --apply >/dev/null && ! grep -q "ALERT" <(tail -3 "$T/gc.log"); then ok "no alert below threshold / relay disabled"; else bad "unexpected alert"; fi

echo "# docker: old unused images + old dangling volumes (stubbed docker)"
NOW_ISO="$(date -u +%FT%TZ)"
cat > "$T/stub/docker" <<STUB
#!/usr/bin/env bash
echo "\$*" >> "$T/docker.calls"
case "\$*" in
  "ps -aq") echo c1 ;;
  "inspect -f {{.Image}} c1") echo sha256:used ;;
  "images -q --no-trunc") printf 'sha256:used\nsha256:oldrig\nsha256:cl\nsha256:cl2\nsha256:new\n' ;;
  "image inspect -f {{.Id}}|{{join .RepoTags \",\"}}|{{.Metadata.LastTagTime}}|{{.Created}} sha256:used")   echo "sha256:used|spilo:1|2020-01-01T00:00:00Z|2020-01-01T00:00:00Z" ;;
  "image inspect -f {{.Id}}|{{join .RepoTags \",\"}}|{{.Metadata.LastTagTime}}|{{.Created}} sha256:oldrig") echo "sha256:oldrig|mr1-test-runner:latest|2020-01-01T00:00:00Z|2020-01-01T00:00:00Z" ;;
  "image inspect -f {{.Id}}|{{join .RepoTags \",\"}}|{{.Metadata.LastTagTime}}|{{.Created}} sha256:cl")     echo "sha256:cl|registry.gitlab.com/x/checkup-loop-worker:old|2020-01-01T00:00:00Z|2020-01-01T00:00:00Z" ;;
  "image inspect -f {{.Id}}|{{join .RepoTags \",\"}}|{{.Metadata.LastTagTime}}|{{.Created}} sha256:cl2")    echo "sha256:cl2|checkuploop-pi-worker:rollback|2020-01-01T00:00:00Z|2020-01-01T00:00:00Z" ;;
  "image inspect -f {{.Id}}|{{join .RepoTags \",\"}}|{{.Metadata.LastTagTime}}|{{.Created}} sha256:new")    echo "sha256:new|postgres:13|$NOW_ISO|2020-01-01T00:00:00Z" ;;
  "volume ls -q --filter dangling=true") printf 'old_pgdata\ncheckuploop_data\nnew_vol\n' ;;
  "volume inspect -f {{.CreatedAt}} old_pgdata") echo 2020-01-01T00:00:00Z ;;
  "volume inspect -f {{.CreatedAt}} checkuploop_data") echo 2020-01-01T00:00:00Z ;;
  "volume inspect -f {{.CreatedAt}} new_vol") echo "$NOW_ISO" ;;
  *prune*) echo "Total reclaimed space: 0B" ;;
esac
exit 0
STUB
chmod +x "$T/stub/docker"; : > "$T/docker.calls"
GC_SKIP_DOCKER=0 "$GC" --apply > "$T/apply-docker.out"
GC_SKIP_DOCKER=0 "$GC" > "$T/dry-docker.out"; : > "$T/docker.calls.dry"
if grep -q 'DOCKER would rmi sha256:oldrig' "$T/dry-docker.out" && grep -q 'DOCKER would volume rm old_pgdata' "$T/dry-docker.out"; then ok "docker: dry-run lists candidates"; else bad "docker dry-run listing"; grep DOCKER "$T/dry-docker.out"; fi
if grep -qx 'rmi sha256:oldrig' "$T/docker.calls"; then ok "docker: old unused image removed"; else bad "docker: old unused image removed"; cat "$T/docker.calls"; fi
if ! grep -qE '^rmi .*(sha256:used|sha256:cl|sha256:new)' "$T/docker.calls"; then ok "docker: in-use / checkuploop / recently pulled images kept"; else bad "docker: wrong image removed"; grep '^rmi' "$T/docker.calls"; fi
if grep -qx 'volume rm old_pgdata' "$T/docker.calls" && ! grep -qE '^volume rm (checkuploop_data|new_vol)' "$T/docker.calls"; then ok "docker: only old non-checkuploop dangling volume removed"; else bad "docker volumes"; grep '^volume' "$T/docker.calls"; fi
echo "# mounted checkouts stay protected when Docker cleanup is disabled"
mk mounted-ancient feat-done; age "$W/mounted-ancient" 20
cat > "$T/stub/docker" <<STUB
#!/usr/bin/env bash
echo "\$*" >> "$T/docker.mount.calls"
case "\$*" in
  "ps -q") echo mounted ;;
  inspect*) echo "$W/mounted-ancient" ;;
esac
STUB
chmod +x "$T/stub/docker"
GC_SKIP_DOCKER=1 "$GC" --apply > "$T/apply-mounted.out"
exists "$W/mounted-ancient" "container bind mount protected with GC_SKIP_DOCKER=1"
if ! grep -qE '^(rmi |volume rm |.*prune)' "$T/docker.mount.calls"; then ok "Docker cleanup stays disabled"; else bad "Docker cleanup ran despite GC_SKIP_DOCKER=1"; fi
rm -f "$T/stub/docker"

echo "# $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
