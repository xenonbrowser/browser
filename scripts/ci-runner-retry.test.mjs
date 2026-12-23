import { test } from "node:test";
import assert from "node:assert/strict";

import { lostRunners, needsMacs } from "./ci-runner-retry.mjs";

const job = (name, conclusion, runner_id = 1000008226) => ({ name, conclusion, runner_id });
const passed = [job("Changes", "success"), job("Supersede", "skipped", null), job("site / build", "success")];
const shard = (n, conclusion, runner_id) => job(`ios / simulator ${n} of 5`, conclusion, runner_id);
const consequences = [job("ios / native regression", "failure"), job("CI Gate", "failure")];

// Run 50973572591: GitHub gave none of the five shards a runner.
test("a run that failed only because shards never got a runner retries those shards", () => {
  const jobs = [...passed, ...[1, 2, 3, 4, 5].map((n) => shard(n, "cancelled", 0)), ...consequences];
  assert.deepEqual(lostRunners(jobs, 5), [1, 2, 3, 4, 5].map((n) => `ios / simulator ${n} of 5`));
  assert.deepEqual(lostRunners(jobs, 6), [], "the last attempt");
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
  const run = { status: "completed", conclusion: "failure", run_attempt: 2, updated_at: "2026-12-23T00:58:00Z" };
  const lost = [...passed, shard(1, "cancelled", 0), shard(2, "success"), ...consequences];
  const waits = (change, jobs = lost) => needsMacs({ ...run, ...change }, () => jobs, now);
  assert.equal(waits({ status: "in_progress", conclusion: null }), true);
  assert.equal(waits({}), true);
  assert.equal(waits({ run_attempt: 6 }), false, "no attempt left");
  assert.equal(waits({ updated_at: "2026-12-23T00:45:00Z" }), false, "the rerun never started");
  assert.equal(waits({ conclusion: "success" }), false);
  assert.equal(waits({}, [...lost, shard(3, "failure")]), false, "a test failed");
});
