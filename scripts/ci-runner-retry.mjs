// GitHub-hosted Macs (`xcode-27`) are short of capacity (XEN-205): GitHub can drop a main simulator shard after 15
// minutes without ever giving it a runner ("The job was not acquired by Runner of type hosted"). A run that failed only
// because of that is rerun on its commit, which keeps the shards that passed, and the next push waits for it (XEN-509).
//   lost <attempt>  reads a failed CI run's jobs (a JSON array on stdin) and prints the ones to rerun, one per line
//   wait <run>      returns when the push before this run needs no more Macs
import { execFileSync } from "node:child_process";
import { readFileSync } from "node:fs";
import { setTimeout as sleep } from "node:timers/promises";
import { fileURLToPath } from "node:url";

// About half the shards found no Mac on 2026-12-22. Six attempts at those odds give all five one in 9 of 10 runs, and
// a shortage that lasts through them must not hold main any longer.
const ATTEMPTS = 6;
const MINUTE = 60_000;

// Jobs that only report another job's result.
const CONSEQUENCES = new Set(["ios / native regression", "CI Gate"]);

// Prints nothing for a job that ran and failed, so a real test failure is never retried.
export function lostRunners(jobs, attempt) {
  if (attempt >= ATTEMPTS) return [];
  const failed = jobs.filter((job) => !["success", "skipped", "neutral"].includes(job.conclusion));
  const lost = failed.filter((job) => job.conclusion === "cancelled" && !job.runner_id);
  const explained = failed.every((job) => lost.includes(job) || CONSEQUENCES.has(job.name));
  return lost.length > 0 && explained ? lost.map((job) => job.name) : [];
}

/** Whether a push must wait for the one before it. `read` gets a path of the Actions API. */
export function needsMacs(run, read, now = Date.now()) {
  if (run.status !== "completed") return true;
  // ci-runner-retry.yml starts the rerun within a minute or two. If it never does, main moves on.
  if (run.conclusion !== "failure" || now - Date.parse(run.updated_at) >= 10 * MINUTE) return false;
  // Name the attempt: the rerun can start between the two reads, and its jobs have no result yet.
  const { jobs } = read(`runs/${run.id}/attempts/${run.run_attempt}/jobs?per_page=100`);
  return lostRunners(jobs, run.run_attempt).length > 0;
}

async function wait(id) {
  const repo = "repos/" + process.env.GITHUB_REPOSITORY;
  const read = (path) => JSON.parse(execFileSync("gh", ["api", `${repo}/actions/${path}`], { encoding: "utf8", maxBuffer: 1 << 28, timeout: MINUTE }));
  // A job can run for six hours at most.
  for (const end = Date.now() + 300 * MINUTE; Date.now() < end; await sleep(MINUTE)) {
    try {
      // A push that a newer one replaced while it waited is cancelled and never had a Mac.
      const before = read("workflows/ci.yml/runs?branch=main&event=push&per_page=50").workflow_runs
        .find((run) => run.id < id && run.conclusion !== "cancelled");
      if (!before || !needsMacs(before, read)) return;
      console.log(`Waiting for ${before.html_url} (attempt ${before.run_attempt}, ${before.status})`);
    } catch (error) {
      console.warn("Could not read the earlier run: " + error.message.split("\n")[0]);
    }
  }
  console.log("::warning::The earlier run still needs Macs after five hours. Testing this commit now.");
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const [mode, value] = process.argv.slice(2);
  if (mode === "wait") await wait(Number(value));
  else for (const name of lostRunners(JSON.parse(readFileSync(0, "utf8")), Number(value))) console.log(name);
}
