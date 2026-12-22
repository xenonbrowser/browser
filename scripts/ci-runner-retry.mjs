// GitHub-hosted Macs (`xcode-27`) are short of capacity (XEN-205): GitHub can drop a main simulator shard after 15
// minutes without ever giving it a runner ("The job was not acquired by Runner of type hosted"). The
// ci-runner-retry.yml workflow reads a failed CI run's jobs (a JSON array on stdin), and this prints the jobs GitHub
// never started, one per line, when they alone explain the failure. A job that ran and failed prints nothing, so a
// real test failure is never retried.
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";

// Jobs that only report another job's result.
const CONSEQUENCES = new Set(["ios / native regression", "CI Gate"]);

export function lostRunners(jobs) {
  const failed = jobs.filter((job) => !["success", "skipped", "neutral"].includes(job.conclusion));
  const lost = failed.filter((job) => job.conclusion === "cancelled" && !job.runner_id);
  const explained = failed.every((job) => lost.includes(job) || CONSEQUENCES.has(job.name));
  return lost.length > 0 && explained ? lost.map((job) => job.name) : [];
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  for (const name of lostRunners(JSON.parse(readFileSync(0, "utf8")))) console.log(name);
}
