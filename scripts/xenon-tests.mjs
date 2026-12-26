// The command line for local and hosted Xenon simulator tests.
import { spawnSync } from "node:child_process";
import { appendFileSync, existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { changedPaths, gitIn } from "@maudecode/ci/lib/suites.js";
import { testCoverage } from "./ui-test-coverage.mjs";
import {
  run, fast, checkout, duo, full, buildLocalTests, builtTests, warmSimulator, simulate, receipt, validate
} from "./sim-runner.mjs";
import {
  hosted, ui, phone, regressionShards, packageInput, bundleInput, uiSources, changedPlan, queuePlan, withDuo, focus, splitPad273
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

async function main([mode, ...args]) {
  const queue = process.env.GITHUB_EVENT_NAME === "merge_group" && process.env.XENON_QUEUE
    ? JSON.parse(process.env.XENON_QUEUE) : undefined;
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
  if (mode === "failed") {
    if (args.length !== 1) throw new Error("Specify one .xcresult path");
    const report = readBundle(args[0]);
    if (report.devices.length !== 1) throw new Error("Expected one simulator for a focused rerun");
    const id = report.devices[0].deviceId;
    if (!id) throw new Error("Result bundle lacks a device ID");
    return simulate(failedSelection(report.tests), "id=" + id);
  }
  // The Mac that ends main's regression also holds the newer iOS that the Duo needs, and its iPhone must not move to it.
  const os = process.env.XENON_IOS || "latest";
  const pad = process.env.XENON_IPAD ? "id=" + process.env.XENON_IPAD : "name=iPad Pro 11-inch (M5),OS=" + os;
  const padLatest = process.env.XENON_IPAD ? "id=" + process.env.XENON_IPAD : "name=iPad Pro 11-inch (M5),OS=latest";
  const handset = process.env.XENON_IPHONE ? "id=" + process.env.XENON_IPHONE : "name=iPhone 18 Pro,OS=" + os;
  const affected = base => changedPlan(base, JSON.parse(process.env.FAILED_TESTS || "[]"));
  const ciAffected = async base => queue?.selected ?? splitPad273(await affected(base));
  // Tells the merge queue which Macs to start beside the first one. That one takes the iPhone tests when it has no iPad
  // tests, and keeps the size check either way (XEN-726).
  if (mode === "selects-devices") {
    const dispatch = process.env.GITHUB_EVENT_NAME === "merge_group" && process.env.QUEUE_MODE
      ? await queuePlan(args[0], process.env.ENTRY_BASE, process.env.QUEUE_MODE) : undefined;
    const { pad, handset, duo, pad273 } = dispatch?.selected ?? await ciAffected(args[0]);
    const devices = { handset: pad.length > 0 && handset.length > 0, duo: duo.length > 0 || pad273.length > 0 };
    if (dispatch) {
      const { suites, selected, shadow } = dispatch;
      const outputs = { ...devices, suites: JSON.stringify(suites), queue: JSON.stringify({ selected, shadow }),
        ...Object.fromEntries(["ios", "tooling", "rust", "site"].map(name => [name, suites.includes(name)])),
        package: selected.package, bundle: selected.bundle };
      appendFileSync(process.env.GITHUB_OUTPUT, Object.entries(outputs).map(([key, value]) => key + "=" + value + "\n").join(""));
    }
    console.log("handset=" + devices.handset);
    return console.log("duo=" + devices.duo);
  }
  const assigned = shard => [
    [shard.pad, pad, shard.skipPad?.length ? { skip: shard.skipPad } : {}, "pad"],
    [shard.handset, handset, {}, "handset"],
    [shard.pad273 ?? [], padLatest, { xcode273: true }, "pad273"],
    [shard.duo, duo, {}, "duo"],
  ].filter(([selection]) => selection.length);
  // On GetMac the iOS 27.3 tests (Duo and iPad 27.3) have a runner of their own, and so do the iPhone tests when the queue names a part.
  const part = (selection, only) => only === "duo"
    ? { ...selection, pad: [], handset: [], skipPad: [] }
    : only ? { ...selection, pad: [], handset: [], duo: [], pad273: [], skipPad: [], [only]: selection[only],
      ...(only === "pad" ? { skipPad: selection.skipPad } : {}) }
    : { ...selection, duo: [], pad273: [] };
  // CI starts this before the build. It holds the test lock, so ci-affected waits for it (XEN-508).
  if (mode === "ci-warm") {
    const [base, only] = args;
    if (!base) throw new Error("Expected a base commit");
    const warmed = {};
    for (const [, device] of assigned(part(await ciAffected(base), only))) warmed[device] = await warmSimulator(device) ?? null;
    mkdirSync(".build", { recursive: true });
    return writeFileSync(warmedDevices, JSON.stringify(warmed));
  }
  if (["ci-shard", "ci-affected", "ci-duo"].includes(mode)) {
    const products = args.pop();
    const [index, total] = args.map(Number);
    const only = mode === "ci-duo" ? "duo" : args[1];
    if (mode === "ci-duo" ? args.length !== 1
      : mode === "ci-affected" ? !args[0] || args.length > 2 || ![undefined, "pad", "handset"].includes(only)
      : args.length !== 2 || !Number.isInteger(index) || index < 1 || index > total) {
      throw new Error("Expected a base commit with an optional pad or handset, or shard index and total shards, then DerivedData");
    }
    // Without a base, the iOS 27.3 runner takes every test that needs it.
    const shard = mode === "ci-shard" ? regressionShards(uiSources(), total)[index - 1]
      : part(args[0] ? await ciAffected(args[0]) : splitPad273(withDuo({ pad: [hosted, ui], handset: [] })), only);
    const build = builtTests(resolve(products), { ...checkout(), shard: mode === "ci-shard" ? index : only ?? "affected" });
    // A package-only change selects no simulator tests, and in the whole-bundle fallback only one Mac runs UI
    // tests. Preserve an empty assignment explicitly for the artifact check.
    if (!assigned(shard).length) {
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
    for (const [selection, device, options, key] of assigned(shard)) {
      const warmed = device in ready ? ready[device] : await warmSimulator(device), first = reports.length;
      if (profiles) mkdirSync(profiles, { recursive: true });
      try {
        await simulate(selection, device, { ...build, ...options }, 2, reports);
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
  if (mode === "focus" || (mode === "phone" && args.length)) {
    const target = mode === "focus" && ["--phone", "--duo"].includes(args[0]) ? args.shift() : undefined;
    if (!args.length || args.some(id => !/^Xenon(?:UI)?Tests\/\w+(?:\/[^/]+)?$/.test(id))) {
      throw new Error("Specify XenonTests/Suite[/method] or XenonUITests/Suite[/method]");
    }
    if (mode === "phone" || target === "--phone") return simulate(args, handset);
    if (target === "--duo") return simulate(args, duo);
    const selection = focus(args), build = buildLocalTests();
    for (const [ids, device] of assigned(selection)) await simulate(ids, device, build);
    return;
  }
  if (mode === "affected") {
    if (args.length && args.join(" ") !== "--dry-run") throw new Error("Expected --dry-run or no options");
    const selection = await affected();
    console.log("Validation", selection);
    if (args.length) return;
    for (const check of selection.checks ?? []) run("node", [check]);
    if (selection.native) return validate(selection, pad, handset);
    return;
  }
  if (mode === "full" && args.length === 1 && args[0] === "--parallel") return full(pad, handset, true);
  if (args.length) throw new Error("Unexpected arguments for " + mode);
  switch (mode) {
    case "fast": return fast();
    case "prepush": return fast(false);
    case "phone": return simulate(phone, handset);
    case "integration": return simulate([hosted], pad);
    case "ui": return simulate([ui], pad);
    case "full": return full(pad, handset);
    default: throw new Error("Unknown test mode " + mode);
  }
}

if (import.meta.main) {
  const args = process.argv.slice(2);
  // A kernel lock survives neither a crash nor a killed process. Waiting here holds no lease.
  if (process.platform === "darwin" && !args.includes("--dry-run") && !["health", "fast", "prepush", "changed-inputs"].includes(args[0]) &&
      process.env.XENON_TEST_LOCK !== process.cwd()) {
    mkdirSync(".build", { recursive: true });
    const child = spawnSync("/usr/bin/lockf", ["-k", ".build/xenon-test.lock", process.execPath, process.argv[1], ...args], {
      stdio: "inherit", env: { ...process.env, XENON_TEST_LOCK: process.cwd() },
    });
    if (child.error) throw child.error;
    process.exitCode = child.status ?? 1;
  } else {
    try {
      await main(args);
    } catch (error) {
      // A failed explicit rerun supersedes earlier successful local evidence.
      if (["focus", "phone", "failed", "integration", "ui", "full"].includes(args[0])) rmSync(receipt, { force: true });
      throw error;
    }
  }
}
