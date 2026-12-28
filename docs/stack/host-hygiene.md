# Host hygiene (agent-VM disk, /dev/shm and unit self-care)

Status: shipped code under `deploy/host-hygiene/`; doctor group `host-hygiene`.
Scope: **agent VMs** (a VM where bots check out repos, run tests and keep session
transcripts). It is not part of the per-client project VM bootstrap and does nothing
unless the installer is run on a host. Nothing here touches other users' homes or
processes, and nothing runs on the control plane.

## Why it exists

An internal agent VM hit 100% root disk and 100% `/dev/shm`:

- the nightly GC freed ~0 for weeks. Checkouts for merged/closed MRs and old scratch dirs
  stayed, and a non-git container dir holding nested clones counted nested `.git` activity
  (`git fetch` by bots) as "fresh";
- bots used `/dev/shm` (RAM) as scratch for months; nothing watched or cleaned it, and Chrome
  then crashed at launch;
- a service with `Requires=` on a bounced dependency got "Dependency failed", which systemd
  never retries, so a site stayed down for two days;
- the alert relay died because a full disk made its own log write fail; its start-limit then left
  it dead, so every disk alert went nowhere for weeks.

Each item below is the fix for one of those.

## What runs, when (installed by `install.sh --apply --yes`)

| Script | Schedule | Does |
|---|---|---|
| `disk-guard.sh --apply` | every 5 min | `/dev/shm` pass (`shm-guard.sh`); below ~8 GB free: old `/tmp` entries, docker prune; below ~6 GB: runs the GC with a 24h/7d age; alerts below 7 GB |
| `workspace-gc.sh --apply` | nightly | removes stale checkouts and scratch dirs (rules below), writes `gc-last.json` |
| `session-archive.sh --apply` | nightly | zstd-archives transcripts older than 30 days, then deletes them |
| `shm-guard.sh --apply --nightly` | nightly | `/dev/shm` sweep regardless of usage |
| `reaper.sh --apply` | nightly | **inert** unless `HYGIENE_REAPER=1`; kills leaked test-rig processes |
| `unit-heal.sh --apply --scope user` | every 10 min | restarts dead allowlisted user units |
| `logrotate` (user cron) | weekly | rotates logs from `HYGIENE_LOG_GLOBS` |

With `--system` (root, or `--etc DIR` for a staged tree): `/etc/logrotate.d/host-hygiene-<user>`,
resilient drop-ins for system units (`HYGIENE_RESILIENT_UNITS`, default `novnc`), and a root cron
that heals *system* units (`unit-heal.sh --scope system`). **There is no sudo anywhere in these
scripts**: as an unprivileged user, healing a system unit is not possible; that is why the root
cron exists. Without it the failed start is logged and alerted, and the doctor flags it.

Every destructive script is **dry-run by default**; `--apply` is explicit. The installer itself is
dry-run until `--apply`, and edits the crontab only with `--apply --yes`.

## What gets deleted

`workspace-gc.sh`, for candidates under `workspace/*`, `identities/*/{worktrees,work}/*`
(+ `tmp*` at the top level of `GC_SCRATCH_ROOTS`, linked worktrees under `GC_ROOTS`):

1. **MR-state rule.** Only dirs whose name ends `-MR<n>`. The origin must resolve to a
   GitLab/GitHub project (`glab`/`gh`, cached per run, `timeout`-bounded) and the checked-out
   branch or HEAD sha must equal that MR's `source_branch`/`sha`. Merged/closed: removed at any age,
   but dirty/unpushed work needs a verified backup first. Tool absent, timeout, error or mismatch
   means "unknown" and only the age rules apply.
2. **Scratch rule.** Non-git dirs named `rev-*`, `*-scratch`, `_review`, `shots-*` (and `tmp*` at
   the top of a scratch root) whose newest *file* is at least 2 days old. A dir that holds any git
   repo goes through the git rules instead.
3. **Hard age** (`GC_OLD_D`, 14 days). Freshness = newest file mtime ignoring any `.git` and
   `node_modules` at any depth. Removed even if dirty/unpushed. Work younger than 30 days is backed
   up first; **work older than 30 days is not backed up (owner policy: a month-old unpushed
   checkout is stale)**.
4. **Soft rule.** Clean + fully pushed + untouched 48h + no open MR on its branch.

Every removal logs `TOMB path= head= branch= dirty= unpushed=`.

### Never removed (any rule, any age)

Protected globs (`GC_PROTECTED`, `~/bin`, `~/.openclaw`, `~/.secrets`); names matching
`GC_NEVER_RE` (default `checkuploop|checkup-loop`); base clones (dir name == origin repo name,
`rev`, `*-main-ro`); agent-home dirs (`SOUL.md`, or `memory/` without a repo); anything referenced
from crontab, user/system unit files, `~/.openclaw/*.json`, `~/bin/*` or bot docs; `.gc-keep`;
anything in use (a process cwd, an open file via `/proc/*/fd`, a container bind mount); dirs holding
files owned by another user; symlinks. Removal additionally requires the path to be a real dir
strictly under a configured root (`hy_path_ok`: no symlink in the path, never `/`, `$HOME` or a root).

Limitation: without sudo the GC only sees *its own user's* processes. Another user running inside a
checkout is protected indirectly (their files make the dir "foreign owned").

## Backups and how to restore

Before removing dirty/unpushed work younger than 30 days the GC writes
`$GC_BACKUP/<date>/<path with / as __>/` (default `~/backups/workspace-gc`, kept 60 days):

| File | Content | Restore |
|---|---|---|
| `unpushed.bundle` | `HEAD` + branches not on any remote (`--all` if the repo had no remote); verified with `git bundle verify` | `git clone unpushed.bundle dir` or `git fetch unpushed.bundle '*:refs/recovered/*'` |
| `uncommitted.patch` | `git diff --binary HEAD` | `git apply uncommitted.patch` |
| `untracked.tgz` | untracked files (<= 50 MB, no `node_modules`) | `tar -xzf untracked.tgz -C <dir>` |
| `info.txt` | origin, branch, head, counts | |

If any backup step fails (verify, empty patch, size cap, low free space) the dir is **kept** and
logged. Session archives: `$SA_BACKUP/session-archive/<date>/<label>.tar.zst`, paths relative to the
home; restore with `zstd -dc <archive> | tar -C ~ -x`. Archives are pruned after 180 days.

## /dev/shm guard

At usage > 50% (or `--nightly`) removes top-level entries whose newest mtime is older than 6 h, are
owned by the running user, are not `PostgreSQL.*`/`sem.*`/the tools' own state, are not referenced,
open, mapped or any process cwd (`/proc` plus `lsof +D`), and contain no live `postmaster.pid`. If
`lsof` errors or times out, nothing is deleted. Alerts when still above 80%.

## Reaper (default OFF)

`HYGIENE_REAPER=1` **and** `--apply` are both required to kill; otherwise it logs
`would kill ...`. Candidates: same user only, older than 7 days, no tty, orphaned (parent is init or
gone), full argv matching an *anchored* allowlist (`python3 -m http.server`, bun stub servers,
`git daemon`, `asciinema rec`, `docusaurus serve`, `node proxy.mjs`, test `postgres -D /tmp|/dev/shm|/run/user/..`),
cwd/argv inside a scratch dir, and no descendant with an established TCP connection. SIGTERM, 5 s,
re-check start time + cmdline (PID reuse), SIGKILL. `ugrep` and `serve -s` are deliberately not on the
list.

## Alert path

`hygiene-alert.sh` is the only sender. Configure through the environment or
`~/.config/host-hygiene/config` (never commit values): `HYGIENE_ALERT_CMD` (stdin = text) or
`HYGIENE_ALERT_URL` (POST `{"text": ...}`), optional `HYGIENE_ALERT_FALLBACK_CMD`,
`HYGIENE_RELAY_UNIT` (+ `HYGIENE_RELAY_SCOPE`). On failure: heal the relay unit (`reset-failed` +
`start`), retry once, then use the fallback channel, and write the sticky
`$HYGIENE_STATE_DIR/alert-status.json` (`ok,last_ok,last_fail,consecutive_fail,last_error`; copied to a
tmpfs dir when the root disk is full). It always exits 0 and is time-bounded, so a broken relay never
stops `disk-guard`.

`unit-heal.sh` allowlist (`HEAL_UNITS`, default `novnc vncserver@* <relay>`): enabled, not masked, not
`oneshot`, `failed` (or `inactive` with `Result=dependency`); cleanly stopped units are left alone;
`reset-failed` before `start`; at most 3 attempts per unit per hour (state in `unit-heal.tsv`).

`systemd/resilient.conf` is the drop-in the installer places for the relay (user scope) and
`HYGIENE_RESILIENT_UNITS` (system scope): `StartLimitIntervalSec=0`, `Restart=always`, journald output.

## Doctor checks (group `host-hygiene`)

Probed inside the existing single audit SSH call (no second connection), read-only, no sudo:

| id | pass | warn (pass + finding) | fail |
|---|---|---|---|
| `hh-root-disk` | < 85% | 85-94% | >= 95% |
| `hh-shm` | < 50% | 50-79% | >= 80% |
| `hh-failed-units` | none | | an enabled, non-oneshot unit `failed` / `inactive+dependency` |
| `hh-alert-relay` | last send ok | | sticky `ok:false` (shows error + count); `skip` if no status file |
| `hh-installed` | scheduled; last GC < 36h; freed > 0 or nothing eligible | GC reported errors | not scheduled; GC older than 36h; eligible but nothing removed. `skip` when hygiene is not installed (opt-in) |
| `hh-big-logs` | none | | a `HYGIENE_LOG_GLOBS` file > 200 MB |
| `hh-unit-resilience` | | one of: `StartLimitIntervalSec > 0`, or output to a file | both on an allowlisted unit (the exact way the relay died) |

**Non-fleet agent VMs.** The doctor needs a VM record. Register the agent VM once with
`samohost adopt --name <n> --ip <ip> --ssh-user <agent user> --ssh-key <key> --host-key-fingerprint <fp>`
(no provider call). The probes run as that SSH user, so use the agent user: its crontab, user units and
`~/.local/state/host-hygiene` are what they read. Then `samohost doctor <n>` / `samohost fleet-doctor`
include the group. Hosts that did not opt in show `skip`/pass, not `unknown`.

## Install

```
deploy/host-hygiene/install.sh --user <agent>                 # dry-run: shows everything
deploy/host-hygiene/install.sh --user <agent> --apply         # files + config (never overwrites config)
deploy/host-hygiene/install.sh --user <agent> --apply --yes   # + crontab block
sudo deploy/host-hygiene/install.sh --user <agent> --apply --system   # logrotate.d, drop-ins, root heal cron
```
Re-running is safe: files are copied only when they differ, the crontab block is replaced in place and
other crontab lines are preserved. Settings live in `~/.config/host-hygiene/config` (see
`config.example`).
