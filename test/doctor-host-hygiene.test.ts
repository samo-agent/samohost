/**
 * Doctor checks for host hygiene (group "host-hygiene"): root disk, /dev/shm, failed
 * enabled units, alert relay, hygiene scheduled + last GC, oversize logs, unit resilience.
 * All probes ride the existing single-SSH audit script (no second connection).
 */
import { describe, test, expect } from "bun:test";
import { mkdtempSync, mkdirSync, writeFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import {
  hostHygieneChecks,
  parseHostHygieneOutput,
  ROOT_DISK_WARN_PCT,
  ROOT_DISK_FAIL_PCT,
  SHM_WARN_PCT,
  SHM_FAIL_PCT,
} from "../src/doctor/host-hygiene.ts";
import { buildDoctorChecks } from "../src/doctor/checks.ts";
import { buildAuditScript } from "../src/audit/batch.ts";
import { auditVm } from "../src/commands/doctor.ts";
import type { RemoteRunner } from "../src/commands/status.ts";
import type { VmRecord } from "../src/types.ts";

const NOW = 1_800_000_000; // fixed epoch for age math
const iso = (secAgo: number) => new Date((NOW - secAgo) * 1000).toISOString().replace(/\.\d+Z$/, "Z");
const p = (id: string, out: string) => parseHostHygieneOutput(id, out, NOW);

describe("thresholds", () => {
  test("documented thresholds", () => {
    expect([ROOT_DISK_WARN_PCT, ROOT_DISK_FAIL_PCT, SHM_WARN_PCT, SHM_FAIL_PCT]).toEqual([85, 95, 50, 80]);
  });
});

describe("hh-root-disk", () => {
  test("pass below 85", () => expect(p("hh-root-disk", "pct=40").status).toBe("pass"));
  test("pass + warning finding at 85..94", () => {
    const r = p("hh-root-disk", "pct=88");
    expect(r.status).toBe("pass");
    expect((r.findings ?? []).join(" ")).toMatch(/88%/);
  });
  test("fail at 95 and 100", () => {
    expect(p("hh-root-disk", "pct=95").status).toBe("fail");
    expect(p("hh-root-disk", "pct=100").status).toBe("fail");
  });
  test("garbage => unknown", () => expect(p("hh-root-disk", "df: not found").status).toBe("unknown"));
});

describe("hh-shm", () => {
  test("pass below 50", () => expect(p("hh-shm", "pct=3").status).toBe("pass"));
  test("warn at 50..79 is pass + finding", () => {
    const r = p("hh-shm", "pct=60");
    expect(r.status).toBe("pass");
    expect((r.findings ?? []).length).toBe(1);
  });
  test("fail at 80+", () => {
    expect(p("hh-shm", "pct=80").status).toBe("fail");
    expect(p("hh-shm", "pct=100").status).toBe("fail");
  });
  test("missing => unknown", () => expect(p("hh-shm", "").status).toBe("unknown"));
});

const unitBlock = (id: string, type: string, active: string, result: string, enabled: string) =>
  `Id=${id}\nType=${type}\nActiveState=${active}\nResult=${result}\nUnitFileState=${enabled}\n`;

describe("hh-failed-units", () => {
  test("healthy fleet => pass", () => {
    const out = `SCOPE system\n${unitBlock("ssh.service", "notify", "active", "success", "enabled")}\nSCOPE user\nEND`;
    expect(p("hh-failed-units", out).status).toBe("pass");
  });
  test("enabled long-running failed unit => fail, listed", () => {
    const out = `SCOPE system\n${unitBlock("novnc.service", "simple", "failed", "dependency", "enabled")}\nSCOPE user\n${unitBlock("relay.service", "simple", "failed", "exit-code", "enabled")}\nEND`;
    const r = p("hh-failed-units", out);
    expect(r.status).toBe("fail");
    expect(r.stdout).toMatch(/system\/novnc\.service/);
    expect(r.stdout).toMatch(/user\/relay\.service/);
  });
  test("inactive with result dependency counts", () => {
    const out = `SCOPE system\n${unitBlock("novnc.service", "simple", "inactive", "dependency", "enabled")}\nEND`;
    expect(p("hh-failed-units", out).status).toBe("fail");
  });
  test("oneshot, disabled, and cleanly stopped units are ignored", () => {
    const out = `SCOPE system\n${unitBlock("a.service", "oneshot", "failed", "exit-code", "enabled")}\n${unitBlock("b.service", "simple", "failed", "exit-code", "disabled")}\n${unitBlock("c.service", "simple", "inactive", "success", "enabled")}\n${unitBlock("d.service", "simple", "failed", "exit-code", "masked")}\nEND`;
    expect(p("hh-failed-units", out).status).toBe("pass");
  });
  test("no END marker (systemctl missing) => unknown", () => {
    expect(p("hh-failed-units", "bash: systemctl: command not found").status).toBe("unknown");
  });
});

const alertJson = (o: Record<string, unknown>) => JSON.stringify({ ok: true, last_ok: "", last_fail: "", consecutive_fail: 0, last_error: "", ...o });
describe("hh-alert-relay", () => {
  test("ok => pass", () => {
    const out = `FILE /s/alert-status.json\n${alertJson({ last_ok: iso(60) })}\nEND`;
    expect(p("hh-alert-relay", out).status).toBe("pass");
  });
  test("sticky failure => fail with the error and count", () => {
    const out = `FILE /s/alert-status.json\n${alertJson({ ok: false, last_fail: iso(10), consecutive_fail: 7, last_error: "connection refused" })}\nEND`;
    const r = p("hh-alert-relay", out);
    expect(r.status).toBe("fail");
    expect(r.stdout).toMatch(/connection refused/);
    expect(r.stdout).toMatch(/7/);
  });
  test("two copies: the newest event wins", () => {
    const out = `FILE /a\n${alertJson({ ok: false, last_fail: iso(5000) })}\nFILE /b\n${alertJson({ ok: true, last_ok: iso(10) })}\nEND`;
    expect(p("hh-alert-relay", out).status).toBe("pass");
  });
  test("no status file => skip (alerting not in use; keeps fleet VMs that did not opt in out of 'unknown')", () => {
    expect(p("hh-alert-relay", "END").status).toBe("skip");
  });
  test("corrupt JSON => unknown", () => {
    expect(p("hh-alert-relay", "FILE /x\n{nope\nEND").status).toBe("unknown");
  });
});

const gcJson = (o: Record<string, unknown>) => JSON.stringify({ start: iso(100), end: iso(60), removed: 3, freed_mb: 900, eligible: 3, errors: 0, ...o });
const installed = (cron: string, gc: string, state = "present") => `NOW ${NOW}\nCRON\n${cron}\nTIMERS\nSTATE\n${state}\nGC\n${gc}\nEND`;
const CRON_OK = "17 3 * * * /h/bin/host-hygiene/workspace-gc.sh --apply\n*/5 * * * * /h/bin/host-hygiene/disk-guard.sh --apply";
describe("hh-installed (scheduled + last GC)", () => {
  test("not installed anywhere => skip (opt-in)", () => {
    expect(p("hh-installed", `NOW ${NOW}\nCRON\nTIMERS\nSTATE\nGC\nEND`).status).toBe("skip");
  });
  test("scheduled + recent GC that freed space => pass", () => {
    expect(p("hh-installed", installed(CRON_OK, gcJson({ end: iso(3600) }))).status).toBe("pass");
  });
  test("recent GC with nothing eligible => pass", () => {
    expect(p("hh-installed", installed(CRON_OK, gcJson({ removed: 0, freed_mb: 0, eligible: 0 }))).status).toBe("pass");
  });
  test("GC older than 36h => fail", () => {
    expect(p("hh-installed", installed(CRON_OK, gcJson({ end: iso(37 * 3600) }))).status).toBe("fail");
  });
  test("GC just under 36h => pass", () => {
    expect(p("hh-installed", installed(CRON_OK, gcJson({ end: iso(35 * 3600) }))).status).toBe("pass");
  });
  test("eligible work but freed nothing => fail", () => {
    expect(p("hh-installed", installed(CRON_OK, gcJson({ removed: 0, freed_mb: 0, eligible: 12 }))).status).toBe("fail");
  });
  test("errors are surfaced as a finding", () => {
    const r = p("hh-installed", installed(CRON_OK, gcJson({ errors: 2 })));
    expect(r.status).toBe("pass");
    expect((r.findings ?? []).join(" ")).toMatch(/2 error/);
  });
  test("state present but gc missing from the schedule => fail naming it", () => {
    const r = p("hh-installed", installed("*/5 * * * * /x/disk-guard.sh --apply", gcJson({})));
    expect(r.status).toBe("fail");
    expect(r.stdout).toMatch(/workspace-gc/);
  });
  test("scheduled but no gc-last.json yet => unknown", () => {
    expect(p("hh-installed", installed(CRON_OK, "")).status).toBe("unknown");
  });
  test("systemd timers count as scheduled", () => {
    const out = `NOW ${NOW}\nCRON\nTIMERS\nhost-hygiene-workspace-gc.timer\nhost-hygiene-disk-guard.timer\nSTATE\npresent\nGC\n${gcJson({})}\nEND`;
    expect(p("hh-installed", out).status).toBe("pass");
  });
});

describe("hh-big-logs", () => {
  test("none => pass", () => expect(p("hh-big-logs", "END").status).toBe("pass"));
  test("a >200MB log => fail listing it", () => {
    const r = p("hh-big-logs", "314572800 /h/logs/x.log\nEND");
    expect(r.status).toBe("fail");
    expect(r.stdout).toMatch(/x\.log/);
  });
  test("no END => unknown", () => expect(p("hh-big-logs", "").status).toBe("unknown"));
});

const rb = (id: string, interval: string, out: string, load = "loaded") =>
  `Id=${id}\nLoadState=${load}\nStartLimitIntervalUSec=${interval}\nStandardOutput=${out}\nStandardError=${out}\n`;
describe("hh-unit-resilience", () => {
  test("interval 0 + journal => pass", () => {
    expect(p("hh-unit-resilience", `SCOPE user\n${rb("relay.service", "0", "journal")}\nEND`).status).toBe("pass");
  });
  test("interval>0 AND file output => fail (the crash recipe)", () => {
    const r = p("hh-unit-resilience", `SCOPE user\n${rb("relay.service", "1min", "append:/h/x.log")}\nEND`);
    expect(r.status).toBe("fail");
    expect(r.stdout).toMatch(/relay\.service/);
  });
  test("only one of the two => pass with a finding", () => {
    const r = p("hh-unit-resilience", `SCOPE system\n${rb("novnc.service", "10s", "journal")}\nEND`);
    expect(r.status).toBe("pass");
    expect((r.findings ?? []).length).toBe(1);
  });
  test("unit not installed (not-found) is ignored", () => {
    expect(p("hh-unit-resilience", `SCOPE system\n${rb("novnc.service", "10s", "append:/x", "not-found")}\nEND`).status).toBe("pass");
  });
  test("no END => unknown", () => expect(p("hh-unit-resilience", "").status).toBe("unknown"));
});

describe("wiring", () => {
  const ids = ["hh-root-disk", "hh-shm", "hh-failed-units", "hh-alert-relay", "hh-installed", "hh-big-logs", "hh-unit-resilience"];
  test("all checks exist in group host-hygiene", () => {
    expect(hostHygieneChecks.map((c) => c.id)).toEqual(ids);
    for (const c of hostHygieneChecks) expect(c.group).toBe("host-hygiene");
  });
  test("buildDoctorChecks includes them (single audit script, one SSH connection)", () => {
    const checks = buildDoctorChecks(2223, undefined);
    for (const id of ids) expect(checks.some((c) => c.id === id)).toBe(true);
    const script = buildAuditScript(checks);
    for (const id of ids) expect(script).toContain(`<<<SAMOHOST_AUDIT:${id}>>>`);
    expect(script.match(/ssh /g)).toBeNull();
  });
  test("probes never need sudo and never write", () => {
    for (const c of hostHygieneChecks) {
      expect(c.requiresSudo).toBeFalsy();
      expect(c.probeCommand).not.toMatch(/\bsudo\b|\brm\b|>>?\s*(?!\/dev\/null|&)[\w$"\/.]|\bsystemctl\s+(start|stop|restart)/);
    }
  });
  test("auditVm returns host-hygiene results from the one runner call", async () => {
    let calls = 0;
    const runner: RemoteRunner = (_vm, script) => {
      calls++;
      const parts = ["set -u"];
      void parts;
      const bodies: Record<string, string> = { "hh-root-disk": "pct=97", "hh-shm": "pct=1" };
      const out: string[] = [];
      const re = /echo\s+"<<<SAMOHOST_AUDIT:([^>]+)>>>"/g;
      let m: RegExpExecArray | null;
      while ((m = re.exec(script)) !== null) out.push(`<<<SAMOHOST_AUDIT:${m[1]}>>>\n${bodies[m[1]!] ?? ""}`);
      return Promise.resolve({ code: 0, stdout: out.join("\n") + "\n", stderr: "" });
    };
    const vm = { id: "v", provider: "hetzner", providerId: "1", name: "n", ip: "10.0.0.1", sshKeyPath: "/k", sshPort: 2223, sshUser: "agent",
      hostKeyFingerprint: "SHA256:" + "A".repeat(43), region: "x", type: "cx23", modules: [], lifecycleState: "ready", createdAt: "", updatedAt: "" } as unknown as VmRecord;
    const results = await auditVm(vm, undefined, runner);
    expect(calls).toBe(1);
    const disk = results.find((r) => r.id === "hh-root-disk");
    expect(disk?.status).toBe("fail");
    expect(disk?.group).toBe("host-hygiene");
    expect(results.find((r) => r.id === "hh-shm")?.status).toBe("pass");
  });
});

describe("probes run for real in a sandbox (bash, read-only)", () => {
  function runProbe(id: string, env: Record<string, string>, extraPath?: string): string {
    const c = hostHygieneChecks.find((x) => x.id === id)!;
    const r = Bun.spawnSync(["bash", "-c", `set -u\n{ ${c.probeCommand} ; } 2>&1 || true`], {
      env: { PATH: `${extraPath ? extraPath + ":" : ""}${process.env.PATH}`, ...env },
    });
    return r.stdout.toString();
  }
  test("root disk + shm probes print pct=<n> that the parser accepts", () => {
    for (const id of ["hh-root-disk", "hh-shm"]) {
      const out = runProbe(id, { HOME: tmpdir() });
      expect(out).toMatch(/^pct=\d+$/m);
      expect(["pass", "fail"]).toContain(p(id, out).status);
    }
  });
  test("alert + gc probes read the state dir; big-log probe honours configured globs", () => {
    const home = mkdtempSync(join(tmpdir(), "hh-"));
    try {
      const st = join(home, ".local/state/host-hygiene");
      mkdirSync(st, { recursive: true });
      writeFileSync(join(st, "alert-status.json"), alertJson({ ok: false, last_fail: iso(5), consecutive_fail: 2, last_error: "boom" }));
      writeFileSync(join(st, "gc-last.json"), gcJson({}));
      expect(p("hh-alert-relay", runProbe("hh-alert-relay", { HOME: home })).status).toBe("fail");
      expect(runProbe("hh-installed", { HOME: home })).toMatch(/gc-last|"removed"/);
      mkdirSync(join(home, "logs"), { recursive: true });
      Bun.spawnSync(["truncate", "-s", "250M", join(home, "logs/big.log")]);
      mkdirSync(join(home, ".config/host-hygiene"), { recursive: true });
      expect(p("hh-big-logs", runProbe("hh-big-logs", { HOME: home })).status).toBe("fail");
      writeFileSync(join(home, ".config/host-hygiene/config"), `HYGIENE_LOG_GLOBS="${home}/elsewhere/*.log"\n`);
      expect(p("hh-big-logs", runProbe("hh-big-logs", { HOME: home })).status).toBe("pass");
    } finally {
      rmSync(home, { recursive: true, force: true });
    }
  });
  test("systemctl-based probes parse a stubbed systemctl", () => {
    const home = mkdtempSync(join(tmpdir(), "hh-"));
    try {
      const bin = join(home, "bin");
      mkdirSync(bin, { recursive: true });
      writeFileSync(join(bin, "systemctl"), `#!/usr/bin/env bash
case "$*" in
  *"show *.service"*) printf 'Id=novnc.service\\nType=simple\\nActiveState=failed\\nResult=dependency\\nUnitFileState=enabled\\n\\n' ;;
  *"show novnc.service"*) printf 'Id=novnc.service\\nLoadState=loaded\\nStartLimitIntervalUSec=0\\nStandardOutput=journal\\nStandardError=journal\\n\\n' ;;
esac
`, { mode: 0o755 });
      const failed = p("hh-failed-units", runProbe("hh-failed-units", { HOME: home }, bin));
      expect(failed.status).toBe("fail");
      expect(failed.stdout).toMatch(/novnc\.service/);
      expect(p("hh-unit-resilience", runProbe("hh-unit-resilience", { HOME: home }, bin)).status).toBe("pass");
    } finally {
      rmSync(home, { recursive: true, force: true });
    }
  });
});
