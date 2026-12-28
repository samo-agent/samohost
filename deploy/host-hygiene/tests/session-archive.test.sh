#!/usr/bin/env bash
# Suite for session-archive.sh: archive (zstd) + verify + delete transcripts >30d.
set -uo pipefail
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
SA="$ROOT/session-archive.sh"
export SA_HOME="$H" SA_BACKUP="$T/bk" SA_LOG="$T/sa.log" SA_AGE_D=30 SA_RETAIN_D=180
UUID_OLD=11111111-1111-4111-8111-111111111111
UUID_REF=22222222-2222-4222-8222-222222222222
UUID_CRON=33333333-3333-4333-8333-333333333333
OC="$H/.openclaw/agents"
mkdir -p "$OC/agent-a/agent/codex-home/sessions/2026/11" "$OC/agent-a/sessions" "$OC/agent-b/sessions" "$OC/agent-b/agent/codex-home/sessions" "$H/.claude/projects/p1/s" "$H/.claude/projects/p2"
f() { mkdir -p "$(dirname "$1")"; echo "payload $1" > "$1"; [ -n "${2:-}" ] && touch -d "$2 days ago" "$1"; return 0; }
f "$OC/agent-a/agent/codex-home/sessions/2026/11/rollout-old.jsonl" 40
f "$OC/agent-a/agent/codex-home/sessions/2026/11/rollout-new.jsonl" 1
f "$OC/agent-a/sessions/$UUID_OLD.jsonl" 40
f "$OC/agent-a/sessions/$UUID_REF.jsonl" 40
f "$OC/agent-a/sessions/$UUID_CRON.jsonl" 40
f "$OC/agent-a/sessions/young.jsonl" 2
echo "{\"s\":{\"id\":\"$UUID_REF\"}}" > "$OC/agent-a/sessions/sessions.json"; touch -d "40 days ago" "$OC/agent-a/sessions/sessions.json"
f "$OC/agent-b/sessions/bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb.jsonl" 45     # agent-b has no sessions.json
f "$OC/agent-b/agent/codex-home/sessions/r-old.jsonl" 50
f "$H/.claude/projects/p1/s/old.jsonl" 40
f "$H/.claude/projects/p2/old2.jsonl" 40
f "$H/.claude/projects/p1/s/new.jsonl" 3
f "$H/.claude/projects/p1/notes.txt" 40
echo "*/5 * * * * cat $OC/agent-a/sessions/$UUID_CRON.jsonl" > "$T/crontab"
mkdir -p "$T/bk/session-archive/2020-01-01" "$T/bk/session-archive/2026-01-01"
touch -d "200 days ago" "$T/bk/session-archive/2020-01-01"; touch -d "100 days ago" "$T/bk/session-archive/2026-01-01"

[ -x "$SA" ] && ok "session-archive.sh exists" || { bad "session-archive.sh exists"; finish; exit 1; }

echo "# dry-run default"
"$SA" > "$T/dry.out" 2>&1
exists "$OC/agent-a/sessions/$UUID_OLD.jsonl" "dry-run deletes nothing"
[ ! -d "$T/bk/session-archive/$(date +%F)" ] && ok "dry-run writes no archive" || bad "dry-run writes no archive"
grep -q 'would archive' "$T/dry.out" && ok "dry-run lists what it would archive" || bad "dry-run lists what it would archive"

echo "# apply"
"$SA" --apply > "$T/apply.out" 2>&1; rc=$?
[ "$rc" = 0 ] && ok "exit 0" || { bad "exit 0 (got $rc)"; cat "$T/apply.out"; }
missing "$OC/agent-a/agent/codex-home/sessions/2026/11/rollout-old.jsonl" "codex rollout >30d archived+removed"
exists  "$OC/agent-a/agent/codex-home/sessions/2026/11/rollout-new.jsonl" "codex rollout <30d kept"
missing "$OC/agent-a/sessions/$UUID_OLD.jsonl" "unreferenced openclaw session >30d removed"
exists  "$OC/agent-a/sessions/$UUID_REF.jsonl" "session referenced by sessions.json kept"
exists  "$OC/agent-a/sessions/sessions.json" "sessions.json kept"
exists  "$OC/agent-a/sessions/young.jsonl" "young session kept"
exists  "$OC/agent-a/sessions/$UUID_CRON.jsonl" "session path referenced by crontab kept"
missing "$OC/agent-b/sessions/bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb.jsonl" "agent without sessions.json: old session removed"
missing "$OC/agent-b/agent/codex-home/sessions/r-old.jsonl" "second agent codex rollout removed"
missing "$H/.claude/projects/p1/s/old.jsonl" "claude project jsonl >30d removed"
missing "$H/.claude/projects/p2/old2.jsonl" "claude project jsonl (nested) removed"
exists  "$H/.claude/projects/p1/s/new.jsonl" "young claude jsonl kept"
exists  "$H/.claude/projects/p1/notes.txt" "non-jsonl kept"
A="$T/bk/session-archive/$(date +%F)"
ls "$A"/*.tar.zst >/dev/null 2>&1 && ok "archives written under dated dir" || bad "archives written under dated dir"
all="$(for a in "$A"/*.tar.zst; do zstd -dc "$a" | tar -t; done 2>/dev/null)"
grep -q 'rollout-old.jsonl' <<<"$all" && grep -q "$UUID_OLD.jsonl" <<<"$all" && grep -q 'p1/s/old.jsonl' <<<"$all" && ok "archives contain the removed files (paths relative to home)" || { bad "archives contain the removed files"; echo "$all"; }
! grep -q "$UUID_REF" <<<"$all" && ok "archives do not contain kept files" || bad "archives do not contain kept files"
missing "$T/bk/session-archive/2020-01-01" "archives older than retention pruned"
exists  "$T/bk/session-archive/2026-01-01" "archives within retention kept"

echo "# restore"
mkdir -p "$T/restore"; for a in "$A"/*.tar.zst; do zstd -dc "$a" | tar -C "$T/restore" -x; done
exists "$T/restore/.claude/projects/p1/s/old.jsonl" "tar -C <dir> restores original relative paths"

echo "# idempotent"
"$SA" --apply > "$T/apply2.out" 2>&1 && ok "second run ok" || bad "second run ok"

echo "# verification failure keeps originals"
f "$H/.claude/projects/p3/old3.jsonl" 40
mkdir -p "$T/zwrap"; REALZ="$(command -v zstd)"
cat > "$T/zwrap/zstd" <<STUB
#!/usr/bin/env bash
for a in "\$@"; do [ "\$a" = "-t" ] && exit 1; done
exec "$REALZ" "\$@"
STUB
chmod +x "$T/zwrap/zstd"
PATH="$T/zwrap:$PATH" "$SA" --apply > "$T/fail.out" 2>&1; rc=$?
exists "$H/.claude/projects/p3/old3.jsonl" "zstd -t fails -> original kept"
[ "$rc" != 0 ] && ok "non-zero exit on verification failure" || bad "non-zero exit on verification failure"
echo "# zstd absent => skip, keep"
SA_ZSTD_BIN=/nonexistent/zstd "$SA" --apply > "$T/nozstd.out" 2>&1
exists "$H/.claude/projects/p3/old3.jsonl" "zstd absent -> original kept"
echo "# archive then delete"
"$SA" --apply > "$T/ok.out" 2>&1
missing "$H/.claude/projects/p3/old3.jsonl" "recovers once verification passes"
finish
