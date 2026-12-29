// Both queue planning and cleanup need workflows still waiting for their first runner.
import { fileURLToPath } from "node:url";
import { gh, SHA_RE } from "./lib/cli.mjs";

const { GITHUB_REPOSITORY: repo, GITHUB_RUN_ID: current, GITHUB_SHA: head } = process.env;
const actions = "repos/" + repo + "/actions/";
const api = (...args) => gh(["api", ...args], { timeout: 10000, stdio: "pipe" });
const read = path => JSON.parse(api(actions + path));
const states = ["pending", "queued", "in_progress"];

export function actionsPage(path, key) {
  const page = read(path + "&per_page=100");
  if (!Array.isArray(page[key]) || page.total_count !== page[key].length) throw new Error("Incomplete Actions page");
  return page[key];
}

export function activeRuns() {
  const runs = new Map();
  for (const status of states) {
    for (const run of actionsPage("runs?status=" + status, "workflow_runs")) {
      if (!Number.isSafeInteger(run.id)) throw new Error("Missing Actions run ID");
      runs.set(run.id, run);
    }
  }
  return runs.values();
}

const branch = /^gh-readonly-queue\/main\/pr-([1-9]\d*)-[a-f0-9]{40}$/u;
const query = `query($owner: String!, $name: String!) {
  repository(owner: $owner, name: $name) {
    mergeQueue(branch: "main") {
      entries(first: 100) {
        totalCount pageInfo { hasNextPage }
        nodes { position state pullRequest { number } headCommit { oid } }
      }
    }
    refs(refPrefix: "refs/heads/gh-readonly-queue/main/", first: 100) {
      totalCount pageInfo { hasNextPage }
      nodes { name target { oid } }
    }
  }
}`;

function complete({ nodes, totalCount, pageInfo }) {
  if (pageInfo.hasNextPage !== false || !Array.isArray(nodes) || nodes.length !== totalCount) {
    throw new Error("Incomplete main queue or refs");
  }
  return nodes;
}

// Read both connections together. Unbuilt entries have no commit or ref yet.
// A partial response or a ref left over from a rebuild cannot prove a run obsolete.
function snapshot() {
  const [owner, name] = repo.split("/");
  const result = JSON.parse(api("graphql", "-f", "query=" + query, "-f", "owner=" + owner, "-f", "name=" + name));
  if (result.errors) throw new Error("Queue query failed");
  const { mergeQueue, refs } = result.data.repository;
  const entries = complete(mergeQueue.entries);
  const heads = new Map();
  for (const [index, { position, state, pullRequest, headCommit }] of entries.entries()) {
    const pr = pullRequest.number;
    if (position !== index + 1 || !state || !Number.isSafeInteger(pr) || heads.has(pr)) {
      throw new Error("Invalid queue entry");
    }
    if (headCommit === null && ["QUEUED", "UNMERGEABLE"].includes(state)) heads.set(pr, null);
    else if (SHA_RE.test(headCommit.oid)) heads.set(pr, headCommit.oid);
    else throw new Error("Invalid queue head");
  }
  const live = new Set();
  for (const ref of complete(refs)) {
    const pr = Number(branch.exec("gh-readonly-queue/main/" + ref.name)?.[1]);
    const sha = ref.target.oid;
    if (!SHA_RE.test(sha) || heads.get(pr) !== sha) throw new Error("Queue ref mismatch");
    live.add(sha);
    heads.delete(pr);
  }
  if ([...heads.values()].some(Boolean) || !live.has(head)) throw new Error("Missing live queue ref");
  return { live, key: JSON.stringify([entries, refs.nodes]) };
}

function supersede() {
  const self = read("runs/" + current);
  const queueRun = run => run.event === "merge_group" && branch.test(run.head_branch) &&
    run.workflow_id === self.workflow_id && SHA_RE.test(run.head_sha) &&
    Number.isSafeInteger(run.run_attempt) && states.includes(run.status);
  if (!queueRun(self) || !Number.isSafeInteger(self.workflow_id) || self.id !== Number(current) || self.head_sha !== head) return;
  const runs = activeRuns();
  const before = snapshot();
  for (const run of runs) {
    if (!queueRun(run) || run.id >= self.id || before.live.has(run.head_sha)) continue;
    const fresh = read("runs/" + run.id);
    if (!queueRun(fresh) || fresh.id !== run.id || fresh.head_branch !== run.head_branch ||
        fresh.head_sha !== run.head_sha || fresh.run_attempt !== run.run_attempt) continue;
    if (snapshot().key !== before.key) throw new Error("Main queue changed during cleanup");
    api("-X", "POST", actions + "runs/" + run.id + "/cancel");
    console.log(`Cancelled run ${run.id} (${run.head_sha}): absent from the main queue and its refs`);
  }
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  try {
    supersede();
  } catch (error) {
    console.warn("::warning::Stopped queue cleanup: " + error.message.split("\n")[0]);
  }
}
