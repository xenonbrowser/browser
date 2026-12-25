import { execFileSync } from "node:child_process";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import assert from "node:assert/strict";

import { releaseTests } from "./release-tests.mjs";

const gate = (conclusion) => ({ name: "ios / native regression", conclusion });
const shard = (n, conclusion, tests = conclusion, published = "success") => ({ name: `ios / simulator ${n} of 5`, conclusion, run_attempt: 2,
  steps: [{ name: "Run the simulator tests", conclusion: tests }, { name: "Publish compact test health report", conclusion: published }] });
const history = ["release", "older", "passed"];
const failing = (id, modelName, ...results) => ({ id, modelName, attempts: results.map((result) => ({ result })) });
const select = (jobs, reports = {}, commits = history) => releaseTests(commits,
  Object.keys(jobs).map((sha) => ({ head_sha: sha })), ({ head_sha }) => jobs[head_sha], ({ head_sha }) => reports[head_sha] ?? {});

test("a release starts from main's newest full pass and repeats what failed for good since then", () => {
  const passed = [shard(1, "success"), gate("success")];
  const jobs = {
    // Neither shard ran a test: one never got a Mac and the other failed while preparing.
    release: [shard(1, "cancelled", null, null), shard(3, "failure", "skipped", "skipped"), gate("failure")],
    older: [shard(3, "failure"), shard(5, "failure"), gate("failure")],
    passed, ancient: passed,
  };
  const reports = { older: {
    "xenon-health-3-attempt-2": { findings: [
      failing("XenonUITests/SettingsUITests/testA", "iPad Pro 11-inch (M5)", "Failed", "Failed"),
      failing("XenonUITests/SettingsUITests/testFlaky", "iPad Pro 11-inch (M5)", "Failed", "Passed"),
    ] },
    "xenon-health-5-attempt-2": { findings: [failing("XenonUITests/XenonUITests/testB", "iPhone 18 Pro", "Failed")] },
  } };
  assert.deepEqual(select(jobs, reports), { base: "passed", failed: [
    { id: "XenonUITests/SettingsUITests/testA", phone: false }, { id: "XenonUITests/XenonUITests/testB", phone: true },
  ] });
});

test("a release runs every test without an earlier full pass or when main's failures cannot be read", () => {
  const everything = { base: "", failed: [] };
  // The merge queue's build skips the regression on the same commit, which is not a pass.
  assert.deepEqual(select({ older: [gate("skipped")] }), everything);
  // A pass on a commit outside the release's history proves nothing about it.
  assert.deepEqual(select({ later: [gate("success")] }), everything);
  // A shard stopped during its tests, such as by its time limit.
  assert.deepEqual(select({ older: [shard(1, "cancelled"), gate("failure")], passed: [gate("success")] }), everything);
  // Its tests crashed before they wrote a report.
  assert.deepEqual(select({ older: [shard(2, "failure", "failure", "skipped"), gate("failure")], passed: [gate("success")] }), everything);
  // One failed shard's report expired or never uploaded, even though the other's is readable.
  assert.deepEqual(select({ older: [shard(2, "failure"), shard(3, "failure"), gate("failure")], passed: [gate("success")] },
    { older: { "xenon-health-3-attempt-2": { findings: [] } } }), everything);
  // A report from a shard that did not get through all its tests.
  assert.deepEqual(select({ older: [shard(3, "failure"), gate("failure")], passed: [gate("success")] },
    { older: { "xenon-health-3-attempt-2": { complete: false, findings: [] } } }), everything);
});

test("a release finds the last full pass behind more than one page of newer runs", (t) => {
  const cwd = mkdtempSync(join(tmpdir(), "xenon-release-tests-"));
  t.after(() => rmSync(cwd, { recursive: true, force: true }));
  const git = (...args) => execFileSync("git", args, { cwd, encoding: "utf8" }).trim();
  git("init", "-q");
  git("-c", "user.name=Fixture", "-c", "user.email=fixture@example.com", "-c", "commit.gpgSign=false",
    "commit", "-q", "--allow-empty", "-m", "fixture");
  const passed = git("rev-parse", "HEAD");
  const newer = Array.from({ length: 100 }, (_, id) => ({ id, event: "push", head_sha: "f".repeat(40) }));
  // GitHub's CLI returns the first page unless it is asked for them all, and --slurp makes them one array.
  writeFileSync(join(cwd, "gh"), `#!/usr/bin/env node
    const args = process.argv.slice(2);
    const pages = [{ workflow_runs: ${JSON.stringify(newer)} },
      { workflow_runs: [{ id: 100, event: "push", head_sha: "${passed}" }] }];
    const jobs = { jobs: [{ name: "ios / native regression", conclusion: "success" }] };
    const all = args.includes("--paginate") && args.includes("--slurp");
    console.log(JSON.stringify(args.some((arg) => arg.includes("/jobs")) ? jobs : all ? pages : pages[0]));
  `, { mode: 0o755 });
  const read = execFileSync(process.execPath, [join(import.meta.dirname, "release-tests.mjs"), passed],
    { cwd, encoding: "utf8", env: { ...process.env, PATH: `${cwd}:${process.env.PATH}`, GITHUB_REPOSITORY: "example/browser" } });
  assert.deepEqual(JSON.parse(read), { base: passed, failed: [] });
});
