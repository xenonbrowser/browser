// What an xcodebuild result bundle says happened, and the health report built from it.
import { execFileSync } from "node:child_process";
import { appendFileSync, writeFileSync } from "node:fs";
import durations from "../.github/test-durations.json" with { type: "json" };
import { ui, all } from "./test-selection.mjs";

// Parameterized Swift Testing cases put their diagnostics under the failing argument.
function failureMessages(nodes = []) {
  return nodes.flatMap(node => node.nodeType === "Failure Message" ? [node.name] : failureMessages(node.children));
}

export function cases(nodes) {
  return nodes.flatMap(node => {
    if (node.nodeType !== "Test Case") return cases(node.children ?? []);
    if (!node.nodeIdentifierURL) {
      throw new Error([node.name ?? "Missing test identifier", ...failureMessages(node.children)].join(": "));
    }
    // URLs retain the bundle and Swift Testing signature. Display names may be localized.
    const [, scheme, target, ...parts] = new URL(node.nodeIdentifierURL).pathname.split("/");
    if (scheme !== "Xenon" || !all.includes(target) || parts.length < 2) {
      throw new Error("Unexpected Xenon test identifier " + node.nodeIdentifierURL);
    }
    return [{
      id: decodeURIComponent([target, ...parts].join("/")),
      result: node.result, seconds: node.durationInSeconds,
      failures: failureMessages(node.children),
    }];
  });
}

export function selectedCases(results, id) {
  return results.filter(test => test.id === id || test.id.startsWith(id + "/"));
}

// A retried method that now skips failed before reaching its device check: the skip is its outcome there.
export function verify(results, selection, retried = false, expanded = []) {
  const ran = ["Passed", "Failed", "Expected Failure", ...retried ? ["Skipped"] : []];
  for (const id of selection) {
    const matches = selectedCases(results, id);
    // A whole class can contain a phone-only method. Even when split, require its explicit
    // skip and an executed class sibling. Never excuse an absent result or a direct selector.
    const parent = expanded.find(suite => id.startsWith(suite + "/"));
    if (parent && matches.some(test => test.result === "Skipped") &&
        selectedCases(results, parent).some(test => ran.includes(test.result))) continue;
    if (!matches.some(test => ran.includes(test.result))) {
      throw new Error("No test executed for " + id);
    }
  }
}

export function failedSelection(results) {
  const ids = [...new Set(results.filter(t => t.result === "Failed").map(t => t.id))];
  if (!ids.length) throw new Error("No failed test identifiers. Refusing an unfiltered run.");
  return ids;
}

export function readBundle(path, allowRelaunch = false) {
  const { devices, testNodes } = JSON.parse(execFileSync("xcrun", ["xcresulttool", "get", "test-results", "tests", "--path", path],
    { encoding: "utf8", maxBuffer: 32 * 1024 * 1024 }));
  if (allowRelaunch && startupStall(testNodes)) return { devices, stalled: true };
  return { devices, tests: cases(testNodes) };
}

// Xcode reports a pre-test runner startup crash, signal, timeout or UI-testing initialization failure
// as a synthetic case under System Failures, sometimes without a symbolicated handleStalledWait: frame.
// It reports "server died" or "Channel disconnected" when CoreSimulator's SimLaunchHost crashes under the launch and
// shuts the simulator down. launchd restarts that service, so the relaunch boots the simulator again. Any other
// install or launch error can be the build's own and fails.
// Require a single path down the entire tree so a partially executed suite never restarts.
function startupStall(nodes) {
  while (nodes?.length === 1) {
    const [node] = nodes;
    if (node.nodeType === "Test Suite" && node.name === "System Failures" && node.children?.length === 1) {
      const [issue] = node.children;
      return issue.nodeType === "Test Case" && !issue.nodeIdentifierURL && issue.result === "Failed"
        && failureMessages(issue.children).some(message =>
          /^(?:(?:The test runner (?:crashed|timed out)|Test crashed with signal \w+) while preparing to run tests|The test runner failed to initialize for UI testing)\b|^Failed to install or launch the test runner\b.*\(ipc\/mig\) server died\b|^Failed to establish communication with the test runner\b.*\bChannel disconnected\b/.test(message));
    }
    if (node.nodeType === "Test Case") return false;
    nodes = node.children;
  }
  return false;
}

export function describe({ devices, tests }) {
  console.log(devices.map(d => d.modelName + " " + d.osVersion).join(", "));
  const counts = {};
  for (const { result } of tests) counts[result] = (counts[result] ?? 0) + 1;
  console.log(tests.length, "tests", counts);
  for (const t of tests.filter(t => t.result !== "Passed")) console.log(t.result, t.id, ...t.failures);
  for (const t of tests.filter(t => t.seconds != null).sort((a, b) => b.seconds - a.seconds).slice(0, 5)) {
    console.log(t.seconds.toFixed(2) + "s", t.id);
  }
}

// XCTest's own launch of the app failed before any app or test code ran. On hosted iPads testmanagerd has
// relayed a launched app's process ID over a minute late, while its background-priority RunningBoard queue
// waited for one of the runner's three CPUs (XEN-319). Report these apart from app and test stages.
const xctestLaunch = /^(?:Application '[\w.]+' does not have a process ID|Failed to terminate [\w.]+:\d+)/;

// Preserve call order rather than sorting randomly named result directories. Do not
// export raw failure messages, URLs or device identifiers in the triage artifact.
function testHistories(reports) {
  const rows = new Map();
  for (const { devices, tests, path } of reports) {
    if (devices.length !== 1) throw new Error("Compare single-device bundles only");
    const [{ modelName, osVersion }] = devices;
    for (const { id, result, seconds, failures = [] } of tests) {
      const key = JSON.stringify([modelName, osVersion, id]);
      const row = rows.get(key) ?? { modelName, osVersion, id, attempts: [] };
      const launch = result === "Failed" && failures.length && failures.every(message => xctestLaunch.test(message));
      row.attempts.push({ result, seconds, ...launch && { stage: "XCTest launch" } });
      // Kept off the artifact: only a slow attempt reads its bundle again.
      Object.defineProperty(row.attempts.at(-1), "bundle", { value: path });
      rows.set(key, row);
    }
  }
  return [...rows.values()];
}

// A mix of passes and failures warrants investigation. The inputs can span different commits.
export function recurring(reports) {
  return testHistories(reports).map(({ modelName, osVersion, id, attempts }) => ({
    test: [modelName, osVersion, id].join(" "), runs: attempts.length,
    failures: attempts.filter(a => a.result === "Failed").length,
    skips: attempts.filter(a => a.result === "Skipped").length,
  })).filter(row => row.runs > 1 && (row.failures || row.skips))
    .sort((a, b) => b.failures - a.failures || b.skips - a.skips);
}

// XCTest's launch of an app (ending the instance still running, attaching to the new one and waiting for it to go
// idle) took a median 10 s on hosted iPads (run 50548537991), and launching the system Settings app took as long as
// Xenon on a local iPad (XEN-337). Count each launch and terminate apart from the budget, which measures the test's own
// stages, from each step to the test's next one.
const launches = step => /^(?:Open [\w.-]+|Terminate [\w.-]+:\d+)$/.test(step.title);

function launchSeconds(steps) {
  return steps.reduce((total, step, index) => launches(step)
    && index + 1 < steps.length ? total + steps[index + 1].startTime - step.startTime : total, 0);
}

export const animationsNeverEnded = /^App animations complete notification not received\b/;

// XCTest gives up on an app whose animations never report their end after 60 s, and says so inside the wait. Name that
// time, which can belong to the app an earlier test left (XEN-960). It stays in the budget: the app may be at fault.
// A launch already counts the waits inside it.
function idleSeconds(steps) {
  return steps.reduce((total, step) => total + (step.childActivities ?? []).reduce((sum, child) =>
    animationsNeverEnded.test(child.title) ? sum + child.startTime - step.startTime : sum,
  idleSeconds(step.childActivities ?? [])), 0);
}

export function stageSeconds({ testRuns: [run] = [] }) {
  const steps = run?.activities ?? [];
  return { launch: launchSeconds(steps), idle: idleSeconds(steps.filter(step => !launches(step))) };
}

function stageTimes(bundle, id) {
  // xcresulttool names an XCTest method by its class and signature, without the target.
  const test = id.split("/").slice(1).join("/") + "()";
  try {
    const activities = execFileSync("xcrun", ["xcresulttool", "get", "test-results", "activities", "--path", bundle,
      "--test-id", test], { encoding: "utf8", maxBuffer: 64 * 1024 * 1024, stdio: ["ignore", "pipe", "pipe"] });
    const { launch, idle } = stageSeconds(JSON.parse(activities));
    if (!Number.isFinite(launch + idle)) throw new Error("activity log has no step times");
    return { launch: Math.round(launch * 10) / 10, ...idle && { idle: Math.round(idle * 10) / 10 } };
  } catch (error) {
    // The whole duration then counts against the budget.
    console.warn("::warning::No activity log for " + id + ": " + error.message.split("\n")[0]);
    return { launch: 0 };
  }
}

// `complete` is false when a device stopped before it ran its whole selection, so failures may be missing here.
export function reportHealth({ commit, shard }, reports, complete) {
  const { budgetSeconds } = durations;
  const findings = testHistories(reports).flatMap(row => {
    const failed = row.attempts.some(a => a.result === "Failed");
    const flaky = failed && row.attempts.at(-1).result === "Passed";
    for (const a of row.attempts) {
      if (a.seconds > budgetSeconds && a.bundle && row.id.startsWith(ui + "/")) Object.assign(a, stageTimes(a.bundle, row.id));
    }
    const slow = row.attempts.some(a => a.seconds - (a.launch ?? 0) > budgetSeconds && a.result !== "Skipped");
    return failed || slow ? [{ ...row, flaky, slow }] : [];
  });
  writeFileSync(".build/test-health.json", JSON.stringify({ commit, shard, complete, budgetSeconds, findings }, null, 2));
  if (!process.env.GITHUB_STEP_SUMMARY) return;
  const lines = ["### Simulator health", "",
    "Tests over " + budgetSeconds + "s without XCTest's app launches, or with failures, in attempt order.", ""];
  if (!complete) lines.push("**A device stopped before it ran all its tests. Failures may be missing here.**", "");
  if (!findings.length) lines.push("No slow or failed cases recorded.");
  for (const row of findings) {
    const label = [row.id, row.modelName, row.osVersion].join(" ").replace(/[^a-zA-Z0-9_./():, -]/g, "_");
    const outcomes = row.attempts.map(a => a.result + (a.seconds == null ? "" : " " + a.seconds.toFixed(1) + "s")
      + (a.launch ? " with " + a.launch.toFixed(1) + "s XCTest launch" : "")
      + (a.idle ? " with " + a.idle.toFixed(1) + "s waiting for animations that never ended" : "") + (a.stage ? " in " + a.stage : ""));
    lines.push("- `" + label + "` " + outcomes.join(" → ") + (row.flaky ? " **Recovered on retry**" : ""));
  }
  appendFileSync(process.env.GITHUB_STEP_SUMMARY, lines.join("\n") + "\n");
}
