/**
 * src/doctor/host-hygiene.ts — doctor probes for agent-VM hygiene (disk, /dev/shm, dead
 * units, alert path, scheduled GC, oversize logs, unit resilience).
 *
 * Group: "host-hygiene". Every probe is read-only, needs no sudo, and rides the ONE audit
 * script that buildAuditScript() already sends (see checks.ts) — no second SSH connection.
 *
 * Warnings are reported as `pass` + a finding (the doctor has no separate warn status);
 * only fail-level conditions turn the exit code non-zero.
 *
 * The probes read the login user's state (~/.local/state/host-hygiene, its crontab and
 * user units). A non-fleet agent VM is checked by registering it with `samohost adopt`
 * using the agent user as --ssh-user; see docs/stack/host-hygiene.md.
 */

import type { DoctorCheck } from "./checks.ts";

export const ROOT_DISK_WARN_PCT = 85;
export const ROOT_DISK_FAIL_PCT = 95;
export const SHM_WARN_PCT = 50;
export const SHM_FAIL_PCT = 80;
export const GC_MAX_AGE_H = 36;
export const BIG_LOG_BYTES = 200 * 1024 * 1024;

type Parsed = {
  status: "pass" | "fail" | "unknown" | "skip";
  stdout: string;
  stderr: string;
  findings?: string[];
};

const STATE_DIR = '${HYGIENE_STATE_DIR:-$HOME/.local/state/host-hygiene}';
const SHM_STATE = '/dev/shm/host-hygiene-$(id -u)';
// Config values are read in a subshell so a broken config cannot break the audit script.
const CFG = '"$HOME/.config/host-hygiene/config"';

export const hostHygieneChecks: DoctorCheck[] = [
  {
    id: "hh-root-disk",
    description: `root disk usage below ${ROOT_DISK_FAIL_PCT}% (warn at ${ROOT_DISK_WARN_PCT}%)`,
    probeCommand: `echo "pct=$(df --output=pcent / | tail -1 | tr -dc 0-9)"`,
    expect: /pct=\d+/,
    group: "host-hygiene",
    kind: "hygiene",
  },
  {
    id: "hh-shm",
    description: `/dev/shm (RAM) usage below ${SHM_FAIL_PCT}% (warn at ${SHM_WARN_PCT}%)`,
    probeCommand: `echo "pct=$(df --output=pcent /dev/shm 2>/dev/null | tail -1 | tr -dc 0-9)"`,
    expect: /pct=\d+/,
    group: "host-hygiene",
    kind: "hygiene",
  },
  {
    id: "hh-failed-units",
    description: "no enabled long-running unit is failed or in a dependency-failed state",
    probeCommand:
      `for s in system user; do echo "SCOPE $s"; f=; [ $s = user ] && f=--user; ` +
      `systemctl $f show '*.service' -p Id -p Type -p ActiveState -p Result -p UnitFileState 2>/dev/null; done; echo END`,
    expect: /END/,
    group: "host-hygiene",
    kind: "hygiene",
  },
  {
    id: "hh-alert-relay",
    description: "alert relay delivers (no sticky failure in alert-status.json)",
    probeCommand:
      `for d in "${STATE_DIR}" "${SHM_STATE}"; do ` +
      `[ -f "$d/alert-status.json" ] && { echo "FILE $d/alert-status.json"; cat "$d/alert-status.json"; echo; }; done; echo END`,
    expect: /END/,
    group: "host-hygiene",
    kind: "hygiene",
  },
  {
    id: "hh-installed",
    description: `hygiene scheduled (cron/timers) and last GC run < ${GC_MAX_AGE_H}h with progress`,
    probeCommand:
      `echo "NOW $(date +%s)"; echo CRON; ` +
      `{ crontab -l 2>/dev/null | grep -E 'host-hygiene|workspace-gc|disk-guard' | grep -v '^#'; ls /etc/cron.d 2>/dev/null | grep hygiene; }; ` +
      `echo TIMERS; systemctl --user list-timers --all --no-legend 2>/dev/null | grep -oE '[A-Za-z0-9@_.-]*(hygiene|workspace-gc|disk-guard)[A-Za-z0-9@_.-]*\\.timer'; ` +
      `echo STATE; [ -d "${STATE_DIR}" ] && echo present; echo GC; ` +
      `for f in "${STATE_DIR}/gc-last.json" "${SHM_STATE}/gc-last.json"; do [ -f "$f" ] && { cat "$f"; echo; }; done; echo END`,
    expect: /END/,
    group: "host-hygiene",
    kind: "hygiene",
  },
  {
    id: "hh-big-logs",
    description: "no agent log file over 200 MB (HYGIENE_LOG_GLOBS)",
    probeCommand:
      `globs="$( ( [ -r ${CFG} ] && . ${CFG} >/dev/null 2>&1; echo "\${HYGIENE_LOG_GLOBS:-$HOME/identities/*/memory/*.log $HOME/.openclaw/logs/*.log $HOME/logs/*.log}" ) )"; ` +
      `for g in $globs; do for f in $g; do [ -f "$f" ] && s=$(stat -c %s "$f") && [ "$s" -gt ${BIG_LOG_BYTES} ] && echo "$s $f"; done; done; echo END`,
    expect: /END/,
    group: "host-hygiene",
    kind: "hygiene",
  },
  {
    id: "hh-unit-resilience",
    description: "allowlisted units are not exposed to permanent start-limit death (StartLimit + file output)",
    probeCommand:
      `units="$( ( [ -r ${CFG} ] && . ${CFG} >/dev/null 2>&1; echo "\${HEAL_UNITS:-novnc vncserver@* \${HYGIENE_RELAY_UNIT:-}}" ) )"; ` +
      `for s in system user; do echo "SCOPE $s"; f=; [ $s = user ] && f=--user; ` +
      `for u in $units; do systemctl $f show "\${u%.service}.service" -p Id -p LoadState -p StartLimitIntervalUSec -p StandardOutput -p StandardError 2>/dev/null; echo; done; done; echo END`,
    expect: /END/,
    group: "host-hygiene",
    kind: "hygiene",
  },
];

// ---------------------------------------------------------------------------
// helpers
// ---------------------------------------------------------------------------

function pctOf(out: string): number | undefined {
  const m = /^pct=(\d+)\s*$/m.exec(out);
  return m ? Number(m[1]) : undefined;
}

function pctCheck(out: string, what: string, warn: number, fail: number): Parsed {
  const pct = pctOf(out);
  if (pct === undefined) return { status: "unknown", stdout: out, stderr: `could not read ${what} usage` };
  if (pct >= fail) return { status: "fail", stdout: `${what} ${pct}% (fail at ${fail}%)`, stderr: "" };
  if (pct >= warn) return { status: "pass", stdout: `${what} ${pct}%`, stderr: "", findings: [`${what} at ${pct}% (warn at ${warn}%)`] };
  return { status: "pass", stdout: `${what} ${pct}%`, stderr: "" };
}

/** Split `systemctl show` output (blank-line separated blocks, preceded by SCOPE lines). */
function blocks(out: string): { scope: string; props: Record<string, string> }[] {
  const res: { scope: string; props: Record<string, string> }[] = [];
  let scope = "system";
  let cur: Record<string, string> = {};
  const flush = () => {
    if (Object.keys(cur).length > 0) res.push({ scope, props: cur });
    cur = {};
  };
  for (const raw of out.split("\n")) {
    const line = raw.trim();
    const sm = /^SCOPE (\S+)/.exec(line);
    if (sm) {
      flush();
      scope = sm[1]!;
      continue;
    }
    if (line === "END") {
      flush();
      continue;
    }
    if (line === "") {
      flush();
      continue;
    }
    const eq = line.indexOf("=");
    if (eq > 0) cur[line.slice(0, eq)] = line.slice(eq + 1);
  }
  flush();
  return res;
}

const hasEnd = (out: string) => /^END\s*$/m.test(out);

function parseFailedUnits(out: string): Parsed {
  if (!hasEnd(out)) return { status: "unknown", stdout: out, stderr: "systemctl output missing (no systemd?)" };
  const bad = blocks(out).filter((b) => {
    const p = b.props;
    if (p.UnitFileState !== "enabled") return false;
    if (p.Type === "oneshot") return false;
    return p.ActiveState === "failed" || (p.ActiveState === "inactive" && p.Result === "dependency");
  });
  if (bad.length === 0) return { status: "pass", stdout: "no enabled long-running unit is failed", stderr: "" };
  const lines = bad.map((b) => `${b.scope}/${b.props.Id} (${b.props.ActiveState}, result ${b.props.Result})`);
  return { status: "fail", stdout: lines.join("\n"), stderr: "" };
}

function parseAlertRelay(out: string): Parsed {
  const entries: { ok: boolean; last_ok: string; last_fail: string; consecutive_fail: number; last_error: string }[] = [];
  const lines = out.split("\n");
  for (let i = 0; i < lines.length; i++) {
    if (!lines[i]!.startsWith("FILE ")) continue;
    try {
      const j = JSON.parse(lines[i + 1] ?? "") as Record<string, unknown>;
      if (typeof j.ok !== "boolean") continue;
      entries.push({
        ok: j.ok,
        last_ok: String(j.last_ok ?? ""),
        last_fail: String(j.last_fail ?? ""),
        consecutive_fail: Number(j.consecutive_fail ?? 0),
        last_error: String(j.last_error ?? ""),
      });
    } catch {
      /* corrupt copy: ignored */
    }
  }
  const sawFile = lines.some((l) => l.startsWith("FILE "));
  // Nothing has ever tried to alert on this host (no status file): not applicable, so a fleet VM
  // that has not opted in to host-hygiene does not show up as "unknown".
  if (!sawFile) return { status: "skip", stdout: "no alert-status.json: alerting not in use on this host", stderr: "" };
  if (entries.length === 0) return { status: "unknown", stdout: out, stderr: "alert-status.json unreadable" };
  const latest = (e: (typeof entries)[number]) => (e.last_ok > e.last_fail ? e.last_ok : e.last_fail);
  const e = entries.reduce((a, b) => (latest(b) > latest(a) ? b : a));
  if (e.ok) return { status: "pass", stdout: `last alert delivered ${e.last_ok}`, stderr: "" };
  return {
    status: "fail",
    stdout: `alert relay failing since ${e.last_fail}: ${e.consecutive_fail} consecutive failures; last error: ${e.last_error}`,
    stderr: "",
  };
}

function section(out: string, name: string): string[] {
  const lines = out.split("\n");
  const names = new Set(["NOW", "CRON", "TIMERS", "STATE", "GC", "END"]);
  const res: string[] = [];
  let on = false;
  for (const l of lines) {
    const head = l.split(" ")[0]!;
    if (names.has(head) && l.trim() === head) {
      on = head === name;
      continue;
    }
    if (on) res.push(l);
  }
  return res.filter((l) => l.trim() !== "");
}

function parseInstalled(out: string, now: number): Parsed {
  if (!hasEnd(out)) return { status: "unknown", stdout: out, stderr: "probe output incomplete" };
  const epoch = Number(/^NOW (\d+)/m.exec(out)?.[1] ?? now);
  const cron = section(out, "CRON").join("\n");
  const timers = section(out, "TIMERS").join("\n");
  const statePresent = section(out, "STATE").length > 0;
  if (cron === "" && timers === "" && !statePresent) {
    return { status: "skip", stdout: "host-hygiene not installed on this host (opt-in)", stderr: "" };
  }
  const sched = `${cron}\n${timers}`;
  const missing = ["workspace-gc", "disk-guard"].filter((n) => !sched.includes(n));
  if (missing.length > 0) {
    return { status: "fail", stdout: `not scheduled: ${missing.join(", ")}`, stderr: "" };
  }
  const gcLines = section(out, "GC");
  let gc: { end: string; removed: number; freed_mb: number; eligible: number; errors: number } | undefined;
  for (const l of gcLines) {
    try {
      const j = JSON.parse(l) as Record<string, unknown>;
      if (typeof j.end === "string") {
        const cand = { end: j.end, removed: Number(j.removed ?? 0), freed_mb: Number(j.freed_mb ?? 0), eligible: Number(j.eligible ?? 0), errors: Number(j.errors ?? 0) };
        if (!gc || cand.end > gc.end) gc = cand;
      }
    } catch {
      /* ignore */
    }
  }
  if (!gc) return { status: "unknown", stdout: "scheduled, but no gc-last.json yet", stderr: "" };
  const endMs = Date.parse(gc.end);
  if (Number.isNaN(endMs)) return { status: "unknown", stdout: `unparseable gc end time: ${gc.end}`, stderr: "" };
  const ageH = (epoch * 1000 - endMs) / 3_600_000;
  if (ageH > GC_MAX_AGE_H) return { status: "fail", stdout: `last GC run ${ageH.toFixed(1)}h ago (> ${GC_MAX_AGE_H}h)`, stderr: "" };
  if (gc.eligible > 0 && gc.removed === 0 && gc.freed_mb === 0) {
    return { status: "fail", stdout: `last GC found ${gc.eligible} eligible but freed nothing (${gc.errors} errors)`, stderr: "" };
  }
  const findings = gc.errors > 0 ? [`last GC reported ${gc.errors} errors`] : [];
  return {
    status: "pass",
    stdout: `last GC ${ageH.toFixed(1)}h ago: removed ${gc.removed}, freed ${gc.freed_mb} MB, eligible ${gc.eligible}`,
    stderr: "",
    ...(findings.length > 0 ? { findings } : {}),
  };
}

function parseBigLogs(out: string): Parsed {
  if (!hasEnd(out)) return { status: "unknown", stdout: out, stderr: "probe output incomplete" };
  const big = out
    .split("\n")
    .map((l) => /^(\d+) (.+)$/.exec(l.trim()))
    .filter((m): m is RegExpExecArray => m !== null)
    .map((m) => `${m[2]} (${Math.round(Number(m[1]) / 1048576)} MB)`);
  if (big.length === 0) return { status: "pass", stdout: "no log over 200 MB", stderr: "" };
  return { status: "fail", stdout: big.join("\n"), stderr: "" };
}

function parseResilience(out: string): Parsed {
  if (!hasEnd(out)) return { status: "unknown", stdout: out, stderr: "systemctl output missing (no systemd?)" };
  const fails: string[] = [];
  const warns: string[] = [];
  for (const b of blocks(out)) {
    const p = b.props;
    if (p.LoadState !== "loaded") continue;
    const interval = (p.StartLimitIntervalUSec ?? "0").trim();
    const limited = !(interval === "" || interval === "0" || interval === "0s");
    const fileOut = [p.StandardOutput, p.StandardError].some((v) => /^(file|append|truncate):/.test(v ?? ""));
    const name = `${b.scope}/${p.Id}`;
    if (limited && fileOut) fails.push(`${name}: StartLimitIntervalSec=${interval} and output to a file (a failed log write can kill it permanently)`);
    else if (limited) warns.push(`${name}: StartLimitIntervalSec=${interval} (use StartLimitIntervalSec=0)`);
    else if (fileOut) warns.push(`${name}: output goes to a file on disk (journald preferred)`);
  }
  if (fails.length > 0) return { status: "fail", stdout: fails.join("\n"), stderr: "", ...(warns.length ? { findings: warns } : {}) };
  return { status: "pass", stdout: "no unit exposed to start-limit death", stderr: "", ...(warns.length ? { findings: warns } : {}) };
}

/** Parse one host-hygiene probe's output. `now` (epoch seconds) is injectable for tests. */
export function parseHostHygieneOutput(id: string, observed: string, now: number = Math.floor(Date.now() / 1000)): Parsed {
  switch (id) {
    case "hh-root-disk":
      return pctCheck(observed, "root disk", ROOT_DISK_WARN_PCT, ROOT_DISK_FAIL_PCT);
    case "hh-shm":
      return pctCheck(observed, "/dev/shm", SHM_WARN_PCT, SHM_FAIL_PCT);
    case "hh-failed-units":
      return parseFailedUnits(observed);
    case "hh-alert-relay":
      return parseAlertRelay(observed);
    case "hh-installed":
      return parseInstalled(observed, now);
    case "hh-big-logs":
      return parseBigLogs(observed);
    case "hh-unit-resilience":
      return parseResilience(observed);
    default:
      return { status: "unknown", stdout: observed, stderr: `unknown host-hygiene check ${id}` };
  }
}
