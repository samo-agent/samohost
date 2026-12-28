#!/usr/bin/env bash
# shellcheck disable=SC2034
# Shared helpers for the host-hygiene bash suites. Source, do not execute.
# Builds a sandbox ($T) with a fake $HOME ($H); nothing outside $T is touched.
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(dirname "$HERE")"
T="$(mktemp -d)"
PIDS=()
cleanup() {
  for p in "${PIDS[@]:-}"; do [ -n "$p" ] && kill "$p" 2>/dev/null || true; done
  chmod -R u+rwX "$T" 2>/dev/null || true
  rm -rf "$T"
}
trap cleanup EXIT
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "ok   - $1"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL - $1"; }
exists()  { if [ -e "$1" ] || [ -L "$1" ]; then ok "$2"; else bad "$2"; fi; }
missing() { if [ ! -e "$1" ] && [ ! -L "$1" ]; then ok "$2"; else bad "$2"; fi; }
check() { # description, command...
  local d="$1"; shift
  if "$@" >/dev/null 2>&1; then ok "$d"; else bad "$d"; fi
}
age() { find "$1" -exec touch -h -d "${2:-5} days ago" {} +; }
touch_now() { find "$1" -exec touch -h {} +; }
spawn() { "$@" & PIDS+=($!); }
finish() { echo "# $PASS passed, $FAIL failed"; [ "$FAIL" = 0 ]; }

# sandbox: $H fake home, $W workspace, $T/stub first on PATH
H="$T/home"; W="$H/workspace"
mkdir -p "$W" "$H/logs" "$T/stub"
export PATH="$T/stub:$PATH"
# crontab stub: prints $T/crontab (so tests can reference paths from "cron")
cat > "$T/stub/crontab" <<STUB
#!/usr/bin/env bash
[ "\${1:-}" = "-l" ] && { cat "$T/crontab" 2>/dev/null; exit 0; }
exit 1
STUB
chmod +x "$T/stub/crontab"; : > "$T/crontab"

# git remote with branches main, feat-done, feat-open
git init -q --bare "$T/remote.git"
git clone -q "$T/remote.git" "$T/seed" 2>/dev/null
( cd "$T/seed" && git checkout -q -b main && echo a > a && git add a && git commit -qm init && git push -q origin main
  git checkout -q -b feat-open && echo b > b && git add b && git commit -qm b && git push -q origin feat-open
  git checkout -q -b feat-done && echo c > c && git add c && git commit -qm c && git push -q origin feat-done )
FEAT_DONE_SHA="$(git -C "$T/seed" rev-parse feat-done)"

# mk <dir-name> <branch> [origin-url]  -> clone under $W
mk() {
  git clone -q "$T/remote.git" "$W/$1" 2>/dev/null
  git -C "$W/$1" checkout -q "$2"
  git -C "$W/$1" remote set-url origin "${3:-https://gitlab.com/grp/repo-a.git}"
}
