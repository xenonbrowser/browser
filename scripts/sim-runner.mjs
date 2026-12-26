// Builds, warms simulators, runs a selection and recovers from stalls. Local runs keep receipts of what passed.
import { execFileSync, spawn, spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { once } from "node:events";
import { createServer } from "node:http";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { gitIn } from "@maudecode/ci/lib/suites.js";
import { bundleId } from "./distribution.mjs";
import { install } from "./pinned-releases.cjs";
import { ui, all, phone, testSuite, testOwner, testMembers, withDuo } from "./test-selection.mjs";
import { selectedCases, verify, failedSelection, readBundle, describe } from "./xcresult-health.mjs";

export function run(command, args, env = process.env) {
  const child = spawnSync(command, args, { stdio: "inherit", env });
  if (child.error) throw child.error;
  if (child.status !== 0) throw new Error(command + " exited with " + (child.signal || child.status));
}

// A local run can build both SwiftPM and Xcode products, or just one of them.
let builtDependencies = false;
function buildDependencies() {
  if (builtDependencies) return;
  run("scripts/third-party.sh", ["--build"]);
  builtDependencies = true;
}

export function fast(swift = true) {
  buildDependencies();
  run("node", ["scripts/check-responsiveness.mjs"]);
  if (swift) run("xcrun", ["swift", "test", "--jobs", "3"]);
}

export function checkout() {
  const git = gitIn(process.cwd());
  return { commit: git(["rev-parse", "HEAD"]).trim(), dirty: !!git(["status", "--porcelain"]) };
}

export const duo = process.env.XENON_DUO ? "id=" + process.env.XENON_DUO : "name=iPhone Duo,OS=latest";

export async function runDestinations(pad, handset, parallel = false) {
  if (!parallel) {
    await pad();
    return handset();
  }
  // Keep the shared binaries alive until both runners have closed, even if one fails.
  const results = await Promise.allSettled([pad, handset].map(async start => start()));
  const failures = results.filter(r => r.status === "rejected").map(r => r.reason);
  if (failures.length) throw new AggregateError(failures, "Simulator validation failed");
}

const udid = /^id=[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/i;

export async function full(pad, handset, parallel) {
  if (parallel) {
    if (!udid.test(pad) || !udid.test(handset) || pad.toLowerCase() === handset.toLowerCase()) {
      throw new Error("Parallel runs need separate simulator UDIDs in XENON_IPAD and XENON_IPHONE");
    }
  }
  const source = checkout();
  fast();
  const build = buildLocalTests(source);
  await runDestinations(() => simulate(all, pad, build), () => simulate(phone, handset, build), parallel);
  const folding = withDuo({ pad: all, handset: [] }).duo;
  if (folding.length) await simulate(folding, duo, build);
}

// Compile without reserving a device. Once this process exits, the pool can
// build another checkout while Simlock leases a simulator for XCTest.
export function buildLocalTests(source = checkout()) {
  buildDependencies();
  const derivedData = resolve("DerivedData");
  run("xcodebuild", ["build-for-testing", "-project", "Xenon.xcodeproj", "-scheme", "Xenon",
    "-derivedDataPath", derivedData, "-destination", "generic/platform=iOS Simulator",
    "-jobs", "3", "ARCHS=arm64", "CODE_SIGNING_ALLOWED=NO", "COMPILER_INDEX_STORE_ENABLE=NO"]);
  const current = checkout();
  if (current.commit !== source.commit || current.dirty !== source.dirty) {
    throw new Error("Checkout changed during the build. Cannot attribute these binaries.");
  }
  return builtTests(derivedData, source);
}

export function builtTests(derivedData, source) {
  const products = join(derivedData, "Build/Products");
  const runs = readdirSync(products).filter(file => file.endsWith(".xctestrun"));
  if (runs.length !== 1) throw new Error("Expected exactly one test run specification in " + products);
  return { ...source, xctestrun: join(products, runs[0]) };
}

// XCTest ends a CI test that hangs, records it as failed and goes on with the next one (XEN-727). It rounds an allowance
// up to whole minutes, so 90 s allows two. The slowest healthy test on CI takes about 77 s with its launches.
const testTimeouts = ["-test-timeouts-enabled", "YES", "-default-test-execution-time-allowance", "90",
  "-maximum-test-execution-time-allowance", "180"];

function simulatorArgs(build, device, selection) {
  const skipped = (build.skip ?? []).filter(id => selection.some(parent => id.startsWith(parent + "/")));
  return ["test-without-building", "-xctestrun", build.xctestrun, "-destination", "platform=iOS Simulator," + device,
    "-parallel-testing-enabled", "NO", ...build.shard ? testTimeouts : [],
    ...selection.map(id => "-only-testing:" + id), ...skipped.map(id => "-skip-testing:" + id)];
}

function localRecoveryEnv() {
  return { ...process.env, TEST_POOL_HOST: "local", TEST_POOL_REQUIRE_SIMLOCK: "1" };
}

// A method result alone cannot prove that a class or target is exhausted.
// Ask the original build for the enabled methods only when that ambiguity arises.
function remainingSelectors(path, build, destination, selection, completed) {
  const pending = selection.filter(id => !completed.has(id));
  const suites = pending.filter(id => [...completed].some(done => done.startsWith(id + "/")));
  if (!suites.length) return pending;
  const output = path + ".inventory.json";
  run("xcodebuild", [...simulatorArgs(build, destination, suites), "-enumerate-tests",
    "-test-enumeration-style", "flat", "-test-enumeration-format", "json",
    "-test-enumeration-output-path", resolve(output)], localRecoveryEnv());
  const { errors, values } = JSON.parse(readFileSync(output, "utf8"));
  if (errors?.length || !values?.length) throw new Error("Cannot enumerate tests. Check " + output);
  const enabled = values.flatMap(value => value.enabledTests.map(test => test.identifier));
  return pending.filter(id => {
    if (!suites.includes(id)) return true;
    const methods = enabled.filter(name => name.startsWith(id + "/"));
    if (!methods.length) throw new Error("No enabled tests found for " + id);
    // Flat Xcode enumeration includes () on XCTest selectors. Swift Testing
    // signatures may already include them in the original result bundle.
    return methods.some(name => !completed.has(name) && !completed.has(name.replace(/\(\)$/, "")));
  });
}

// Only the local queue emits this receipt. A retired lease ID resolves to
// another simulator of the same model and runtime, using the same products.
async function recoverIdleStall(path, selection, build, recovery) {
  // Existing queues omit the source for SpringBoard timeouts.
  const { test, device, source = "springboard" } = JSON.parse(readFileSync(path + ".springboard.json", "utf8"));
  const destination = "id=" + device;
  if (!["springboard", "application"].includes(source) || typeof test !== "string"
      || !/^XenonUITests\/\w+\/test\w+$/.test(test) || !udid.test(destination)
      || !selection.some(id => test === id || test.startsWith(id + "/"))) {
    throw new Error("Unexpected idle stall receipt for " + path);
  }
  const processName = source === "application" ? "Xenon" : "SpringBoard";
  if (recovery?.retry || recovery?.skip.includes(test)) {
    throw new Error(processName + " stalled again during " + test + ". Check " + path);
  }
  console.warn(processName, "stalled twice during", test, "in", path, "Retrying only that method on a fresh lease.");
  const retry = await simulate([test], destination, build, 0, undefined, { device, retry: true, skip: [] });
  if (selection.length === 1 && selection[0] === test) return retry;

  // An interrupted class is not a class pass. Keep the raw bundles separate
  // and never cache a partial result as evidence for the whole selection.
  const partial = readBundle(path);
  describe(partial);
  const siblings = partial.tests.filter(t => t.id !== test);
  if (siblings.some(t => t.result === "Failed")) throw new Error("Other tests failed. Check " + path);
  const completed = new Set([test, ...recovery?.skip ?? []]);
  for (const sibling of siblings) {
    if (["Passed", "Expected Failure"].includes(sibling.result)) completed.add(sibling.id);
  }
  const pending = remainingSelectors(path, build, destination, selection, completed);
  if (!pending.length) return retry;
  const skip = [...completed].filter(id => pending.some(parent => id.startsWith(parent + "/")));
  console.warn("Continuing unrun tests on a fresh lease", pending, "excluding", skip);
  return simulate(pending, destination, build, 0, undefined, { device, skip });
}

function simulatorID(destination) {
  const id = destination.match(/^id=(.+)$/)?.[1];
  if (id) return id;
  const [, name, os] = destination.match(/^name=([^,]+),OS=(.+)$/) ?? [];
  if (!name) return;
  const { devices } = JSON.parse(execFileSync("xcrun", ["simctl", "list", "devices", "available", "-j"],
    { encoding: "utf8", timeout: 60_000 }));
  const runtime = Object.keys(devices)
    .filter(key => os === "latest" ? /\.iOS-[\d-]+$/.test(key) : key.endsWith(".iOS-" + os.replaceAll(".", "-")))
    .sort((a, b) => b.localeCompare(a, "en", { numeric: true }))
    .find(key => devices[key].some(device => device.name === name));
  return runtime && devices[runtime].find(device => device.name === name).udid;
}

// A stock first boot starts about 280 simulator processes, and on a 3-core hosted Mac their threads keep every core
// busy for the whole shard, so WebKit waits seconds for a CPU and misses the 5 s commit stage (XEN-320). Turn off the
// services the tests don't use (scripts/simslim.json) while the simulator is still shut down, boot it, then load
// loopback pages in Safari until one commits within a second or five in a row within 2.5 s. GetMac settles at 1.4 to 2 s
// and never reached the first rule, so it spent the whole 3 minutes on every simulator (XEN-502). A failed
// warm-up leaves xcodebuild to boot.
export async function warmSimulator(destination) {
  const started = Date.now();
  const server = createServer((request, response) => {
    server.emit(request.url);
    response.setHeader("Content-Type", "text/html");
    response.end("<!doctype html><title>Warm-up</title><script>fetch('/committed' + location.search)</script>");
  });
  let id;
  try {
    id = simulatorID(destination);
    if (!id) throw new Error("no simulator matches " + destination);
    // simslim leaves the simulator booted slim; its stderr names the cause if it cannot.
    execFileSync(install("simslim"), ["on", id, "--profile", "scripts/simslim.json"], { timeout: 600_000 });
    execFileSync("xcrun", ["simctl", "bootstatus", id, "-b"], { stdio: "ignore", timeout: 600_000 });
    const booted = Date.now();
    server.listen(0, "127.0.0.1");
    await once(server, "listening");
    const pages = [];
    for (let page = 1; Date.now() - booted < 180_000; page++) {
      const opened = Date.now();
      // The synchronous launch blocks the event loop, so the page cannot report before the wait starts.
      try {
        execFileSync("xcrun", ["simctl", "openurl", id, `http://127.0.0.1:${server.address().port}/?page=${page}`]);
        await once(server, "/committed?page=" + page, { signal: AbortSignal.timeout(60_000) });
      } catch (error) {
        // Beside a build, the first page can time out on a simulator that is otherwise fine.
        if (page > 1) throw error;
        continue;
      }
      pages.push((Date.now() - opened) / 1000);
      if (pages.at(-1) < 1 || (pages.length >= 5 && pages.slice(-5).every(seconds => seconds < 2.5))) break;
    }
    console.log("Warmed", destination, id, "booted in", (booted - started) / 1000 + "s, pages in", pages.join("s, ") + "s");
    return id;
  } catch (error) {
    console.warn("::warning::Simulator warm-up for " + destination + " failed: " + error.message);
  } finally {
    // An abandoned page would keep Safari's WebKit busy through the tests.
    if (id) spawnSync("xcrun", ["simctl", "terminate", id, "com.apple.mobilesafari"], { stdio: "ignore" });
    server.close();
    server.closeAllConnections();
  }
}

// A wedged CI simulator can leave xcodebuild waiting forever without a word. The longest silence of a healthy run is
// the minute XCTest waits for an app to idle.
const stallSeconds = 180;

// Forwards what xcodebuild prints and kills it once it has been silent for too long. No signal makes a stalled
// xcodebuild finish its result bundle, so nothing is lost by the one that always works.
async function runWatched(args, env) {
  const child = spawn("xcodebuild", args, { stdio: ["inherit", "pipe", "pipe"], env });
  let timer, stalled = false;
  const wait = () => {
    clearTimeout(timer);
    timer = setTimeout(() => {
      stalled = true;
      child.kill("SIGKILL");
      // A process it started can still hold the pipes open.
      child.stdout.destroy();
      child.stderr.destroy();
    }, stallSeconds * 1000);
  };
  child.stdout.on("data", wait).pipe(process.stdout);
  child.stderr.on("data", wait).pipe(process.stderr);
  wait();
  try {
    return [...await once(child, "close"), stalled];
  } finally {
    clearTimeout(timer);
  }
}

// Returns the ID of the simulator, for the retry to name. If the restart fails, xcodebuild boots the simulator.
function restartSimulator(destination) {
  let id;
  try {
    id = simulatorID(destination);
    if (!id) throw new Error("no simulator matches " + destination);
    spawnSync("xcrun", ["simctl", "shutdown", id], { stdio: "ignore", timeout: 60_000, killSignal: "SIGKILL" });
    execFileSync("xcrun", ["simctl", "bootstatus", id, "-b"], { stdio: "ignore", timeout: 300_000, killSignal: "SIGKILL" });
  } catch (error) {
    console.warn("::warning::Simulator restart for " + destination + " failed: " + error.message);
  }
  return id;
}

export async function simulate(selection, device, build = buildLocalTests(), retries = 0, reports, recovery, retried = false) {
  // Retries name the simulator by its ID, so the build carries this on to them.
  if (device === duo) build = { ...build, duo: true, xcode273: true };
  const root = ".build/xenon-results";
  mkdirSync(root, { recursive: true });
  const dir = mkdtempSync(join(root, "run-"));
  const path = join(dir, "tests.xcresult");
  const args = simulatorArgs(build, device, selection);
  const action = args[0];
  const metadata = { ...build, checkout: checkout(), selection, device, action, recovery };
  writeFileSync(join(dir, "run.json"), JSON.stringify(metadata, null, 2));
  console.log("Results", path, metadata);
  args.push("-resultBundlePath", path);
  if (recovery) args.push(...recovery.skip.map(id => "-skip-testing:" + id));
  const env = recovery ? localRecoveryEnv() : { ...process.env };
  if (!build.shard && selection.some(id => id === ui || id.startsWith(ui + "/"))) {
    env.TEST_POOL_WATCH_SPRINGBOARD = "1";
    env.TEST_POOL_WATCH_APP = bundleId;
  } else {
    delete env.TEST_POOL_WATCH_SPRINGBOARD;
    delete env.TEST_POOL_WATCH_APP;
  }
  if (build.xcode273 && process.env.XENON_DUO_XCODE) {
    // Only Xcode 27.3 can fold a Duo or avoid the iOS 27.2 Favorites long-press idle stall (XEN-248).
    // CI names it here, because it builds with the version the archives use.
    env.DEVELOPER_DIR = process.env.XENON_DUO_XCODE;
  }
  if (build.duo) delete env.TEST_RUNNER_XENON_COVERAGE;
  const [status, signal, stalled] = build.shard ? await runWatched(args, env)
    : await once(spawn("xcodebuild", args, { stdio: "inherit", env }), "close");
  if (stalled) {
    const message = `xcodebuild printed nothing for ${stallSeconds} s on ${device}. Check ${path}`;
    if (!retries) throw new Error(message);
    console.warn("::warning::" + message + ". Restarting the simulator and running the same tests again.");
    const id = restartSimulator(device);
    return simulate(selection, id ? "id=" + id : device, build, retries - 1, reports, undefined, retried);
  }
  if (!build.shard && status !== 0 && existsSync(path + ".springboard.json")) {
    return recoverIdleStall(path, selection, build, recovery);
  }
  if (!existsSync(path)) throw new Error(`No result bundle for ${device} (xcodebuild ${signal ?? status})`);
  // The relaunch and all focused retries pin the simulator by ID.
  const report = readBundle(path, build.shard && status === 65 && !device.startsWith("id="));
  writeFileSync(join(dir, "results.json"), JSON.stringify(report, null, 2));
  const id = report.devices.length === 1 && report.devices[0].deviceId;
  if (recovery && (!id || id.toUpperCase() === recovery.device.toUpperCase())) {
    throw new Error("Idle recovery requires a fresh simulator. Check " + path);
  }
  if (recovery?.retry && report.tests.some(t => t.id !== selection[0])) {
    throw new Error("Unexpected test in focused idle retry. Check " + path);
  }
  if (build.shard && (!id || (device.startsWith("id=") && device !== "id=" + id))) {
    throw new Error("Unexpected regression simulator for " + path);
  }
  if (report.stalled) {
    console.warn("::warning::XCTest failed before running any tests. Relaunching once on " + id);
    return simulate(selection, "id=" + id, build, retries, reports, undefined, retried);
  }
  describe(report);
  // Every test chosen for the Duo must run there, so a skip on a retry is no outcome either.
  verify(report.tests, selection, retried && !build.duo);
  const failed = report.tests.some(t => t.result === "Failed");
  // A failed test can have passing siblings. Infrastructure errors cannot
  // supply reusable evidence, even if Xcode wrote a partial bundle.
  if (build.shard || status === 0 || (failed && status === 65)) reports?.push({ ...report, path });
  if (failed && retries && id && (status === 65 || status === 0)) {
    const subset = failedSelection(report.tests);
    console.warn("::warning::Retrying only failed tests on " + id + ": " + subset.join(", "));
    return simulate(subset, "id=" + id, build, retries - 1, reports, undefined, true);
  }
  if (status !== 0 || failed) throw new Error("Check " + path);
  return path;
}

export const receipt = ".build/xenon-validation.json";
const digest = value => createHash("sha256").update(value).digest("hex");

// Only isolate ordinary XCTest methods. Helpers, fixture code, app sources,
// tooling, file modes and unrecognized inputs are shared by every method.
function validationKeys(source, selection, pad, handset) {
  if (source.dirty || process.env.TEST_POOL_HOST === "remote") return;
  const version = execFileSync("xcodebuild", ["-version"], { encoding: "utf8" });
  const runtime = selection.pad.length || selection.handset.length || selection.duo.length
    ? execFileSync("xcrun", ["simctl", "list", "runtimes", "-j"], { encoding: "utf8" }) : undefined;
  const context = JSON.stringify({ pad, handset, duo, version, runtime, sdk: process.env.SDKROOT,
    toolchains: process.env.TOOLCHAINS, developer: process.env.DEVELOPER_DIR,
    duoDeveloper: process.env.XENON_DUO_XCODE, host: process.env.TEST_POOL_HOST });
  const tree = gitIn(process.cwd())(["ls-tree", "-r", "-z", source.commit]);
  const full = createHash("sha256").update(context);
  const common = full.copy();
  const methods = new Map();
  const referenced = new Set();
  for (const entry of tree.split("\0")) {
    const path = entry.slice(entry.indexOf("\t") + 1);
    if (!path || /^(?:(?:README|AGENTS|ENGINE|NOTICE)\.md$|Docs\/|changelog\.d\/|site\/)/.test(path)) continue;
    full.update(entry + "\0");
    const suite = testSuite(path);
    if (!suite || !entry.startsWith("100644 blob ")) {
      common.update(entry + "\0");
      continue;
    }
    const text = readFileSync(path, "utf8");
    // A test called as a helper can affect a different method's proof.
    for (const match of text.matchAll(/(?<!func )\btest\w+\b/g)) referenced.add(match[0]);
    const { methods: members, fixture } = testMembers(text);
    common.update(path + "\0" + fixture + "\0");
    for (const [name, body] of members) {
      if (name.startsWith("test")) methods.set(testOwner(suite) + "/" + name, digest(body));
      else common.update(body + "\0");
    }
  }
  for (const [id, hash] of methods) {
    if (referenced.has(id.split("/").at(-1))) common.update(id + "\0" + hash);
  }
  // A whole suite or an unrecognized method needs the exact source tree.
  const base = common.digest("hex");
  const key = full.digest("hex");
  return { key, method: id => methods.has(id) ? base + methods.get(id) : key };
}

export async function validate(selection, pad, handset) {
  const source = checkout();
  const keys = validationKeys(source, selection, pad, handset);
  const previous = keys && existsSync(receipt) ? JSON.parse(readFileSync(receipt, "utf8")) : {};
  rmSync(receipt, { force: true });
  const passes = {};
  const pending = [];
  for (const [ids, device] of [[selection.pad, pad], [selection.handset, handset], [selection.duo, duo]]) {
    const remaining = ids.filter(id => {
      const name = device + "/" + id;
      const saved = previous.passes?.[name];
      if (!saved || saved.key !== keys.method(id) || !existsSync(saved.bundle)) return true;
      console.log("Reusing", id, "on", device, "from", saved.commit, saved.bundle);
      passes[name] = saved;
      return false;
    });
    if (remaining.length) pending.push([remaining, device]);
  }
  const reused = keys && previous.key === keys.key && (!selection.swift || previous.swift);
  if (reused) console.log("Reusing verified validation from", previous.commit, "for", source.commit, "(non-simulator checks)");
  else fast(!!selection.swift);
  const build = pending.length ? buildLocalTests(source) : undefined;
  for (const [ids, device] of pending) {
    const reports = [];
    try {
      await simulate(ids, device, build, 0, reports);
    } finally {
      if (keys && reports.length) {
        const [report] = reports;
        for (const id of ids) {
          const matches = selectedCases(report.tests, id);
          if (matches.length && matches.every(test => test.result === "Passed")) {
            passes[device + "/" + id] = { key: keys.method(id), commit: source.commit, bundle: report.path };
          }
        }
        save();
      }
    }
  }
  if (!pending.length) save();

  function save() {
    if (!keys || JSON.stringify(checkout()) !== JSON.stringify(source)) return;
    mkdirSync(".build", { recursive: true });
    writeFileSync(receipt, JSON.stringify({ key: keys.key, commit: reused ? previous.commit : source.commit,
      swift: selection.swift, passes }));
  }
}
