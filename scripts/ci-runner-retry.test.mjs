import { test } from "node:test";
import assert from "node:assert/strict";

import { lostRunners } from "./ci-runner-retry.mjs";

const job = (name, conclusion, runner_id = 1000008226) => ({ name, conclusion, runner_id });
const passed = [job("Changes", "success"), job("Supersede", "skipped", null), job("site / build", "success")];
const shard = (n, conclusion, runner_id) => job(`ios / simulator ${n} of 5`, conclusion, runner_id);
const consequences = [job("ios / native regression", "failure"), job("CI Gate", "failure")];

// Run 50973572591: GitHub gave none of the five shards a runner.
test("a run that failed only because shards never got a runner retries those shards", () => {
  const jobs = [...passed, ...[1, 2, 3, 4, 5].map((n) => shard(n, "cancelled", 0)), ...consequences];
  assert.deepEqual(lostRunners(jobs), [1, 2, 3, 4, 5].map((n) => `ios / simulator ${n} of 5`));
});

// Run 50917728634 failed tests on shard 4; a superseded run cancels shards that had runners.
test("a shard that ran and failed or was cancelled on its runner is never retried", () => {
  for (const ran of [shard(4, "failure", 1000008033), shard(2, "cancelled", 1000008210)]) {
    const jobs = [...passed, shard(1, "cancelled", 0), ran, ...consequences];
    assert.deepEqual(lostRunners(jobs), [], ran.name);
  }
});
