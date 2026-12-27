// The command line for local and hosted Xenon simulator tests.
import { spawnSync } from "node:child_process";
import { appendFileSync, existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { changedPaths, gitIn } from "@maudecode/ci/lib/suites.js";
import { gh } from "./lib/cli.mjs";
import { testCoverage } from "./ui-test-coverage.mjs";
import {
  run, fast, checkout, simulator, duo, full, buildLocalTests, builtTests, warmSimulator, simulate, receipt, validate
} from "./sim-runner.mjs";
import {
  hosted, ui, all, phone, regressionShards, packageInput, bundleInput, uiSources, changedPlan, queuePlan, queueShards, focus, withDuo, estimate
} from "./test-selection.mjs";
import { failedSelection, readBundle, describe, recurring, reportHealth } from "./xcresult-health.mjs";

const warmedDevices = ".build/warmed-simulators.json";

// The map only guides later selections, so a gap in it warns and never changes the regression's result.
function recordCoverage(profiles, products, reports) {
  try {
    const app = join(products, "Build/Products/Debug-iphonesimulator/Xenon.app");
    const tests = testCoverage(profiles, app);
    const results = reports.flatMap(report => report.tests).filter(test => test.id.startsWith(ui + "/"));
    const ran = new Set(results.filter(test => test.result !== "Skipped").map(test => test.id));
    // A test that never passed may have stopped before the code it checks.
    for (const { id } of results) if (!results.some(test => test.id === id && test.result === "Passed")) delete tests[id];
    const missing = [...ran].filter(id => !tests[id]);
    if (missing.length) console.warn("::warning::No recorded app code for " + missing.join(", "));
    const [{ modelName, osVersion }] = reports[0].devices;
    return [{ modelName, osVersion, tests }];
  } catch (error) {
    console.warn("::warning::UI test coverage was not recorded: " + error.message.split("\n")[0]);
    return [];
  } finally {
    rmSync(profiles, { recursive: true, force: true });
  }
}

const localModes = ["affected", "focus", "phone", "failed", "integration", "ui", "full"];

function preview(mode, destinations, owners, broadReason, dryRun) {
  let methods = 0, uiCount = 0, seconds = 0, wholeUI = false;
  for (const [ids, device] of destinations) {
    const cost = estimate(ids);
    methods += cost.expandedMethodCount;
    uiCount += cost.uiCount;
    seconds += cost.seconds;
    for (const id of ids) {
      if (id.split("/").length > 2) continue;
      if (id === ui || id.startsWith(ui + "/")) wholeUI = true;
      const paths = owners.get(id);
      console.log(id, "on", device, "—", paths ? [...paths].join(", ") : "explicit " + mode + " selection");
    }
  }
  console.log(`Local preview: ${methods} expanded methods (${uiCount} UI), predicted ${Math.ceil(seconds)}s`);
  if (broadReason) console.log("Broad run reason:", broadReason);
  if (["affected", "focus"].includes(mode) && (wholeUI || uiCount > 15) && !broadReason) {
    const message = 'Whole UI suites or more than 15 UI methods: use pnpm test:focus for changed methods or --allow-broad "<reason>" for a deliberate sweep.';
    if (dryRun) console.log(message);
    else {
      console.error(message);
      process.exitCode = 1;
      return false;
    }
  }
  return true;
}

// Changes prefers unused slots, reserving a full fallback while another run is still
// planning. Slot concurrency in ios-verify is authoritative even if two snapshots race.
function availableSlots() {
  const { GITHUB_REPOSITORY: repo, GITHUB_RUN_ID: current } = process.env;
  const read = (path, key) => {
    const page = JSON.parse(gh(["api", "repos/" + repo + "/actions/" + path + "&per_page=100"],
      { timeout: 10000, stdio: "pipe" }));
    if (page.total_count > page[key].length) throw new Error("Incomplete Actions page");
    return page[key];
  };
  const free = new Set([4, 5, 6, 1, 2, 3]);
  let reserved = 0;
  try {
    const runs = read("runs?status=in_progress", "workflow_runs");
    for (const { id, event, path } of runs) {
      const release = path === ".github/workflows/release.yml";
      if (String(id) === current || (!release && event !== "merge_group")) continue;
      const jobs = read("runs/" + id + "/jobs?filter=latest", "jobs");
      let planned = false;
      for (const job of jobs) {
        const slot = /\(GetMac ([1-6])\)$/.exec(job.name);
        if (!slot) {
          if (job.status !== "completed" && job.labels?.some(label => label.startsWith("getmac-"))) return [];
          continue;
        }
        planned = true;
        if (job.status !== "completed") {
          reserved++;
          free.delete(Number(slot[1]));
        }
      }
      if (!planned) {
        // Earlier queue entries prefer 4–6. A release or a full regression uses 1–3.
        reserved += 3;
        for (const slot of release || id > Number(current) ? [1, 2, 3] : [4, 5, 6]) free.delete(slot);
      }
    }
    // Even pending jobs that collide on one slot each consume a reservation.
    return [...free].slice(0, Math.max(0, 6 - reserved));
  } catch {
    console.warn("::warning::GetMac capacity unknown. Keeping only required jobs.");
    return [];
  }
}

// Stay below both the job output limit and the per-string environment limit on the runners.
function queueOutput({ selected, shadow, suites }) {
  const { matrix, shards, expanded } = queueShards(selected, suites.includes("ios") ? availableSlots() : []);
  const json = JSON.stringify({ selected, shadow, matrix, shards, expanded });
  if (Buffer.byteLength(json) <= 64 * 1024) return json;
  writeFileSync(join(process.env.RUNNER_TEMP, "queue.json"), json);
  // The workflow checks shadow package failures without loading the test lists into an expression.
  return JSON.stringify({ matrix, artifact: "xenon-queue-" + process.env.GITHUB_RUN_ATTEMPT,
    shadow: shadow && { package: shadow.package, bundle: shadow.bundle } });
}

function readQueue(mode) {
  if (process.env.GITHUB_EVENT_NAME !== "merge_group") return;
  const input = process.env.XENON_QUEUE;
  if (input === undefined || !["changed-inputs", "ci-warm", "ci-affected"].includes(mode)) return;
  const inline = JSON.parse(input || "{}");
  const queue = inline.artifact ? JSON.parse(readFileSync(join(process.env.RUNNER_TEMP, "queue.json"), "utf8")) : inline;
  if (!queue.selected) throw new Error("Missing frozen queue selection");
  const shard = process.env.XENON_SHARD;
  if (mode !== "changed-inputs") {
    const assignment = queue.shards?.[shard];
    if (!assignment) throw new Error("Missing frozen queue shard " + shard);
    return { ...queue, selected: assignment };
  }
  return queue;
}

async function main([mode, ...args], lockWaitSeconds) {
  const queue = readQueue(mode);
  if (mode === "changed-inputs") {
    const [base] = args;
    // Run every check if the base is missing or not in the checkout.
    let paths;
    try {
      if (base && !queue) paths = changedPaths(gitIn(process.cwd()), base, "HEAD");
    } catch {}
    console.log("package=" + (queue?.selected.package ?? (!paths || paths.some(packageInput))));
    return console.log("bundle=" + (queue?.selected.bundle ?? (!paths || paths.some(bundleInput))));
  }
  if (mode === "health") {
    if (!args.length) throw new Error("Specify one or more .xcresult paths");
    const reports = [...new Set(args.map(path => resolve(path)))].map(path => readBundle(path));
    if (reports.length === 1) return describe(reports[0]);
    return console.table(recurring(reports));
  }
  const pad = simulator(process.env.XENON_IPAD, "iPad Pro 11-inch (M5)");
  const handset = simulator(process.env.XENON_IPHONE, "iPhone 18 Pro");
  const affected = base => changedPlan(base, JSON.parse(process.env.FAILED_TESTS || "[]"));
  const ciAffected = base => queue?.selected ?? affected(base);
  if (mode === "selects-devices") {
    const dispatch = process.env.GITHUB_EVENT_NAME === "merge_group" && process.env.QUEUE_MODE
      ? await queuePlan(args[0], process.env.ENTRY_BASE, process.env.QUEUE_MODE) : undefined;
    const { pad, handset, duo } = dispatch?.selected ?? await ciAffected(args[0]);
    const devices = { handset: pad.length > 0 && handset.length > 0, duo: duo.length > 0 };
    if (dispatch) {
      const { suites, selected } = dispatch;
      const outputs = { ...devices, suites: JSON.stringify(suites), queue: queueOutput(dispatch),
        ...Object.fromEntries(["ios", "tooling", "rust", "site"].map(name => [name, suites.includes(name)])),
        package: selected.package, bundle: selected.bundle };
      appendFileSync(process.env.GITHUB_OUTPUT, Object.entries(outputs).map(([key, value]) => key + "=" + value + "\n").join(""));
    }
    console.log("handset=" + devices.handset);
    return console.log("duo=" + devices.duo);
  }
  const assigned = shard => [
    [shard.pad, pad, "pad"],
    [shard.handset, handset, "handset"],
    [shard.duo, duo, "duo"],
  ].filter(([selection]) => selection.length);
  // CI starts this before the build. It holds the test lock, so ci-affected waits for it (XEN-508).
  if (mode === "ci-warm") {
    const [base] = args;
    if (!base) throw new Error("Expected a base commit");
    const warmed = {};
    for (const [, device] of assigned(await ciAffected(base))) warmed[device] = await warmSimulator(device) ?? null;
    mkdirSync(".build", { recursive: true });
    return writeFileSync(warmedDevices, JSON.stringify(warmed));
  }
  if (["ci-shard", "ci-affected"].includes(mode)) {
    const products = args.pop();
    const [index, total] = args.map(Number);
    if (mode === "ci-affected" ? !args[0] || args.length !== 1
      : args.length !== 2 || !Number.isInteger(index) || index < 1 || index > total) {
      throw new Error("Expected a base commit, or shard index and total shards, then DerivedData");
    }
    const shard = mode === "ci-shard" ? regressionShards(uiSources(), total)[index - 1] : await ciAffected(args[0]);
    const destinations = assigned(shard);
    const build = builtTests(resolve(products), { ...checkout(), shard: mode === "ci-shard" ? index : process.env.XENON_SHARD || "affected" });
    // A package-only change selects no simulator tests, and in the whole-bundle fallback only one Mac runs UI
    // tests. Preserve an empty assignment explicitly for the artifact check.
    if (!destinations.length) {
      mkdirSync(".build/xenon-results", { recursive: true });
      writeFileSync(".build/xenon-results/assignment.json", JSON.stringify({ ...build, ...shard }));
      return;
    }
    const errors = [], reports = [], coverage = [];
    let complete = true;
    const profiles = process.env.RECORD_COVERAGE === "true" ? resolve(".build/ui-profiles") : undefined;
    // xcodebuild passes it to the UI tests as XENON_COVERAGE.
    if (profiles) process.env.TEST_RUNNER_XENON_COVERAGE = profiles;
    const ready = existsSync(warmedDevices) ? JSON.parse(readFileSync(warmedDevices, "utf8")) : {};
    for (const [selection, device, key] of destinations) {
      const warmed = device in ready ? ready[device] : await warmSimulator(device), first = reports.length;
      if (profiles) mkdirSync(profiles, { recursive: true });
      try {
        await simulate(selection, device, key === "pad" && queue?.expanded ? { ...build, expanded: queue.expanded } : build, 2, reports);
      } catch (error) {
        errors.push(error);
      }
      if (queue?.shadow) {
        const missed = new Set(reports.slice(first).flatMap(report => report.tests)
          .filter(test => test.result === "Failed" && !queue.shadow[key].some(parent => test.id === parent || test.id.startsWith(parent + "/")))
          .map(test => test.id));
        for (const id of missed) console.warn("::warning::Incremental selection would miss a failure on " + key + ": " + id);
      }
      // simulate() keeps a bundle only once every requested test has run in it.
      if (reports.length === first) complete = false;
      // The recording decides which iPad and iPhone runs to leave out, and the Duo's run follows theirs.
      if (profiles && device !== duo) coverage.push(...recordCoverage(profiles, products, reports.slice(first)));
      const ran = reports[first]?.devices[0]?.deviceId;
      if (warmed && ran && ran.toUpperCase() !== warmed.toUpperCase()) {
        console.warn("::warning::Warmed simulator " + warmed + " but " + device + " ran on " + ran);
      }
    }
    reportHealth(build, reports, complete);
    if (coverage.length) {
      writeFileSync(".build/ui-coverage.json", JSON.stringify({ commit: build.commit, shard: Number.isInteger(index) ? index : null, devices: coverage }));
    }
    if (errors.length) throw new AggregateError(errors, "Simulator regression failed");
    return;
  }
  if (mode === "fast" && !args.length) return fast();
  if (mode === "prepush" && !args.length) return fast(false);
  if (!localModes.includes(mode)) throw new Error("Unknown test mode " + mode);
  const local = { lockWaitSeconds, reusedCount: 0 };
  const flag = args.indexOf("--allow-broad");
  if (flag !== -1) {
    const reason = args.splice(flag, 2)[1]?.trim();
    if (!reason || reason.startsWith("--") || args.includes("--allow-broad")) {
      throw new Error('Specify --allow-broad "<reason>" once with a nonempty reason');
    }
    local.broadReason = reason;
  }
  const owners = new Map();
  let destinations;
  if (mode === "affected") {
    if (args.length && args.join(" ") !== "--dry-run") throw new Error("Expected --dry-run or no options");
    const selection = await changedPlan(undefined, [], owners);
    console.log("Validation", selection);
    if (!preview(mode, assigned(selection), owners, local.broadReason, args.length) || args.length) return;
    for (const check of selection.checks ?? []) run("node", [check]);
    if (selection.native) return validate(selection, pad, handset, local);
    return;
  }
  if (mode === "failed") {
    if (args.length !== 1) throw new Error("Specify one .xcresult path");
    const report = readBundle(args[0]);
    if (report.devices.length !== 1) throw new Error("Expected one simulator for a focused rerun");
    const id = report.devices[0].deviceId;
    if (!id) throw new Error("Result bundle lacks a device ID");
    destinations = [[failedSelection(report.tests), "id=" + id]];
  } else if (mode === "focus" || (mode === "phone" && args.length)) {
    const target = mode === "focus" && ["--phone", "--duo"].includes(args[0]) ? args.shift() : undefined;
    if (!args.length || args.some(id => !/^Xenon(?:UI)?Tests(?:\/\w+(?:\/[^/]+)?)?$/.test(id))) {
      throw new Error("Specify XenonTests or XenonUITests with optional /Suite[/method]");
    }
    const ids = [...new Set(args)];
    if (mode === "phone" || target === "--phone") destinations = [[ids, handset]];
    else if (target === "--duo") destinations = [[ids, duo]];
    else destinations = assigned(focus(ids));
  } else if (mode === "full") {
    if (args.length && args.join(" ") !== "--parallel") throw new Error("Expected --parallel or no options");
    const folding = withDuo({ pad: all, handset: [] }).duo;
    preview(mode, [[all, pad], [phone, handset], [folding, duo]], owners, local.broadReason);
    return full(pad, handset, !!args.length, folding, local);
  } else {
    if (args.length) throw new Error("Unexpected arguments for " + mode);
    const target = mode === "ui" ? ui : hosted;
    destinations = mode === "phone" ? [[phone, handset]] : [[[target], pad]];
  }
  if (!preview(mode, destinations, owners, local.broadReason)) return;
  const build = buildLocalTests(checkout(), local);
  if (mode === "failed") process.env.TEST_RUNNER_XENON_COLD = "1";
  for (const [ids, device] of destinations) await simulate(ids, device, build);
}

if (import.meta.main) {
  const args = process.argv.slice(2);
  // A kernel lock survives neither a crash nor a killed process. Waiting here holds no lease.
  if (process.platform === "darwin" && !args.includes("--dry-run") && !["health", "fast", "prepush", "changed-inputs"].includes(args[0]) &&
      process.env.XENON_TEST_LOCK !== process.cwd()) {
    mkdirSync(".build", { recursive: true });
    const child = spawnSync("/usr/bin/lockf", ["-k", ".build/xenon-test.lock", process.execPath, process.argv[1], ...args], {
      stdio: "inherit", env: { ...process.env, XENON_TEST_LOCK: process.cwd(),
        ...localModes.includes(args[0]) && { XENON_LOCK_START: String(Date.now()) } },
    });
    if (child.error) throw child.error;
    process.exitCode = child.status ?? 1;
  } else {
    try {
      const start = Number(process.env.XENON_LOCK_START);
      await main(args, start ? Math.max(0, (Date.now() - start) / 1000) : 0);
    } catch (error) {
      // A failed explicit rerun supersedes earlier successful local evidence.
      if (["focus", "phone", "failed", "integration", "ui", "full"].includes(args[0])) rmSync(receipt, { force: true });
      throw error;
    }
  }
}
