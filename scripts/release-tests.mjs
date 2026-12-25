// Which simulator tests a release needs when main has no full pass on its commit (XEN-502). Prints, as JSON, the
// newest earlier commit on main whose full regression passed, and the tests that failed for good on main since then.
// The release runs those tests and the ones its changes since that commit select. Prints an empty base when there is
// no such commit or main's failures cannot be read, and the release then runs every test.
import { execFileSync } from "node:child_process";
import { mkdtempSync, readdirSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

const GATE = "ios / native regression";
// Before XEN-503 this step was called "Run simulator regression", and each push to main cancelled the run before it.
// Those cancellations say nothing about the tests, so only the current name counts.
const TESTS = "Run the simulator tests";
const ended = ({ steps = [] }, step) => steps.find(({ name }) => name === step)?.conclusion;
const EVERYTHING = { base: "", failed: [] };

/** `commits` is main's history from the release commit back, `runs` main's CI runs, and `jobs` and
 * `reports` read one: its latest jobs, and its health reports by artifact name. */
export function releaseTests(commits, runs, jobs, reports) {
  const failed = new Map();
  for (const commit of commits) {
    for (const run of runs.filter(({ head_sha }) => head_sha === commit)) {
      const ran = jobs(run);
      const gate = ran.find(({ name }) => name === GATE);
      if (gate?.conclusion === "success") return { base: commit, failed: [...failed.values()] };
      const all = ran.filter(({ name }) => name.startsWith("ios / simulator "));
      // Stopped during its tests, by its time limit or by hand, a shard leaves no report of what had failed.
      if (all.some((shard) => shard.conclusion !== "failure" && ended(shard, TESTS) === "cancelled")) return EVERYTHING;
      // A shard that never got a Mac is cancelled, and one that failed while preparing skipped its tests. Neither failed
      // a test. Any other missing or incomplete report hides what failed, such as when the tests crashed before writing it.
      const shards = all.filter((shard) => shard.conclusion === "failure" && ended(shard, TESTS) !== "skipped");
      if (!shards.length) continue;
      const found = reports(run);
      for (const { name, run_attempt } of shards) {
        const report = found[`xenon-health-${name.match(/\d+/)[0]}-attempt-${run_attempt}`];
        if (!report || report.complete === false) return EVERYTHING;
        for (const { id, modelName, attempts } of report.findings) {
          if (attempts.at(-1).result === "Failed") failed.set(modelName + id, { id, phone: modelName.startsWith("iPhone") });
        }
      }
    }
  }
  return EVERYTHING;
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const { GITHUB_REPOSITORY: repo } = process.env;
  const gh = (...args) => execFileSync("gh", args, { encoding: "utf8", maxBuffer: 1 << 28, stdio: "pipe" });
  const log = execFileSync("git", ["log", "--first-parent", "-100", "--format=%H %ct", process.argv[2]], { encoding: "utf8" })
    .trim().split("\n").map((line) => line.split(" "));
  const commits = log.map(([sha]) => sha);
  // No run is older than the commit it tested, so the oldest commit's time ends the pages.
  const since = new Date(log.at(-1)[1] * 1000).toISOString();
  const runs = JSON.parse(gh("api", "--paginate", "--slurp",
    `repos/${repo}/actions/workflows/ci.yml/runs?branch=main&per_page=100&created=>=${since}`)).flatMap((page) => page.workflow_runs);
  const read = releaseTests(commits, runs.filter(({ event }) => event !== "pull_request" && event !== "merge_group"),
    ({ id }) => JSON.parse(gh("api", `repos/${repo}/actions/runs/${id}/jobs?per_page=100`)).jobs,
    ({ id }) => {
      const directory = mkdtempSync(join(tmpdir(), "xenon-health-"));
      try {
        gh("run", "download", String(id), "--repo", repo, "--pattern", "xenon-health-*", "--dir", directory);
        return Object.fromEntries(readdirSync(directory)
          .map((name) => [name, JSON.parse(readFileSync(join(directory, name, "test-health.json"), "utf8"))]));
      } catch {
        return {}; // expired, or never uploaded
      } finally {
        rmSync(directory, { recursive: true, force: true });
      }
    });
  console.log(JSON.stringify(read));
}
