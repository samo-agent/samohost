/**
 * Runs the bash test suites under deploy/host-hygiene/tests/ and syntax-checks
 * every shell asset. The suites build their own sandboxed fake $HOME; nothing
 * touches the real home directory or any remote host.
 */
import { describe, expect, test } from "bun:test";
import { readdirSync } from "node:fs";
import { join } from "node:path";

const ROOT = join(import.meta.dir, "..", "deploy", "host-hygiene");
const TESTS = join(ROOT, "tests");

function run(cmd: string[]): { code: number; out: string } {
  const p = Bun.spawnSync(cmd, { cwd: ROOT, stdout: "pipe", stderr: "pipe" });
  return { code: p.exitCode ?? 1, out: p.stdout.toString() + p.stderr.toString() };
}

describe("host-hygiene shell assets", () => {
  const scripts = [
    ...readdirSync(ROOT).filter((f) => f.endsWith(".sh")).map((f) => join(ROOT, f)),
    ...readdirSync(TESTS).filter((f) => f.endsWith(".sh")).map((f) => join(TESTS, f)),
  ];
  for (const s of scripts) {
    test(`bash -n ${s.replace(ROOT + "/", "")}`, () => {
      const r = run(["bash", "-n", s]);
      expect(r.out).toBe("");
      expect(r.code).toBe(0);
    });
  }
  for (const t of readdirSync(TESTS).filter((f) => f.endsWith(".test.sh"))) {
    test(`suite ${t}`, () => {
      const r = run(["bash", join(TESTS, t)]);
      if (r.code !== 0) console.error(r.out);
      expect(r.out).toMatch(/\d+ passed, 0 failed/);
      expect(r.code).toBe(0);
    }, 300_000);
  }
});
