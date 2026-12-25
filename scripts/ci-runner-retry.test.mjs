import { test } from "node:test";
import assert from "node:assert/strict";

import { lostRunners, needsMacs } from "./ci-runner-retry.mjs";

const job = (name, conclusion, runner_id = 1000008226) => ({ name, conclusion, runner_id });
const passed = [job("Changes", "success"), job("Supersede", "skipped", null), job("site / build", "success")];
const shard = (n, conclusion, runner_id) => job(`ios / simulator ${n} of 5`, conclusion, runner_id);
const consequences = [job("ios / native regression", "failure"), job("CI Gate", "failure")];

// Run 50973572591: GitHub gave none of the five shards a runner. Run 51374279016, Release v1.9.0: GitHub gave the
// TestFlight job none.
test("a run that failed only because jobs never got a runner retries those jobs", () => {
  const jobs = [...passed, ...[1, 2, 3, 4, 5].map((n) => shard(n, "cancelled", 0)), ...consequences];
  assert.deepEqual(lostRunners(jobs, 5), [1, 2, 3, 4, 5].map((n) => `ios / simulator ${n} of 5`));
  assert.deepEqual(lostRunners(jobs, 6), [], "the last attempt");

  const testflight = "Publish to TestFlight / publish / Publish to TestFlight";
  const release = [job("Preflight", "success"), job("Freeze Workflow Changes", "success"),
    job("ios / build and affected tests", "success", 2126), job("Publish to TestFlight / Reserve and verify archive notes", "success"),
    job("ios / native regression", "skipped", null), job(testflight, "cancelled", 0),
    job("Thaw Workflow Changes", "success"), job("Publish release notes", "skipped", null)];
  assert.deepEqual(lostRunners(release, 1), [testflight]);
});

// Run 50917728634 failed tests on shard 4; a superseded run cancels shards that had runners.
test("a shard that ran and failed or was cancelled on its runner is never retried", () => {
  for (const ran of [shard(4, "failure", 1000008033), shard(2, "cancelled", 1000008210)]) {
    const jobs = [...passed, shard(1, "cancelled", 0), ran, ...consequences];
    assert.deepEqual(lostRunners(jobs, 1), [], ran.name);
  }
});

test("a push waits for the one before it only while that run holds Macs or will ask for its lost ones again", () => {
  const now = Date.parse("2026-12-23T01:00:00Z");
  const run = { id: 7, status: "completed", conclusion: "failure", run_attempt: 2, updated_at: "2026-12-23T00:58:00Z" };
  const lost = [...passed, shard(1, "cancelled", 0), shard(2, "success"), ...consequences];
  // Run 51271075672 went ahead because the rerun had just restarted the lost jobs, which clears their results.
  const restarted = lost.map((job) => job.conclusion === "cancelled" ? { ...job, conclusion: null } : job);
  const waits = (change, jobs = lost) => needsMacs({ ...run, ...change },
    (path) => ({ jobs: path.startsWith("runs/7/attempts/2/jobs") ? jobs : restarted }), now);
  assert.equal(waits({ status: "in_progress", conclusion: null }), true);
  assert.equal(waits({}), true);
  assert.equal(waits({ run_attempt: 6 }), false, "no attempt left");
  assert.equal(waits({ updated_at: "2026-12-23T00:45:00Z" }), false, "the rerun never started");
  assert.equal(waits({ conclusion: "success" }), false);
  assert.equal(waits({}, [...lost, shard(3, "failure")]), false, "a test failed");
});
