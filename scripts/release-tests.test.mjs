import { test } from "node:test";
import assert from "node:assert/strict";

import { releaseTests } from "./release-tests.mjs";

const gate = (conclusion) => ({ name: "ios / native regression", conclusion });
const shard = (n, conclusion, published = "success") => ({ name: `ios / simulator ${n} of 5`, conclusion, run_attempt: 2,
  steps: [{ name: "Publish compact test health report", conclusion: published }] });
const history = ["release", "older", "passed"];
const failing = (id, modelName, ...results) => ({ id, modelName, attempts: results.map((result) => ({ result })) });
const select = (jobs, reports = {}, commits = history) => releaseTests(commits,
  Object.keys(jobs).map((sha) => ({ head_sha: sha })), ({ head_sha }) => jobs[head_sha], ({ head_sha }) => reports[head_sha] ?? {});

test("a release starts from main's newest full pass and repeats what failed for good since then", () => {
  const passed = [shard(1, "success"), gate("success")];
  const jobs = {
    // Neither shard ran a test: one never got a Mac and the other failed while preparing.
    release: [shard(1, "cancelled"), shard(3, "failure", "skipped"), gate("failure")],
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
  assert.deepEqual(select({ older: [{ ...shard(1, "cancelled"), steps: [{ name: "Run the simulator tests", conclusion: "cancelled" }] },
    gate("failure")], passed: [gate("success")] }), everything);
  // One failed shard's report expired or never uploaded, even though the other's is readable.
  assert.deepEqual(select({ older: [shard(2, "failure"), shard(3, "failure"), gate("failure")], passed: [gate("success")] },
    { older: { "xenon-health-3-attempt-2": { findings: [] } } }), everything);
  // A report from a shard that did not get through all its tests.
  assert.deepEqual(select({ older: [shard(3, "failure"), gate("failure")], passed: [gate("success")] },
    { older: { "xenon-health-3-attempt-2": { complete: false, findings: [] } } }), everything);
});
