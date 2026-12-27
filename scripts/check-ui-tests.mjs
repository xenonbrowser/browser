// Run from the checkout root, before building anything for a simulator.
import { readFileSync } from "node:fs";
import { gitIn } from "@maudecode/ci/lib/suites.js";
import { declarations } from "./check-responsiveness.mjs";
import { uiSources } from "./test-selection.mjs";

const manifest = ".github/ui-tests.json";
const boundaries = new Set(["cold-relaunch", "system-ui", "webkit-gesture", "duo-hinge", "e2e-smoke"]);
const suites = new Set([
  "AddressUITests", "EdgeToolbarUITests", "LibraryUITests", "PageToolsUITests", "SettingsUITests",
  "StartPageUITests", "SyncUITests", "TabOverviewUITests", "ViewportUITests", "XenonUITests",
]);

function inventory(errors) {
  const methods = new Set();
  for (const [file, source] of uiSources()) {
    const suite = file.slice(0, -".swift".length);
    const allowed = suites.has(suite);
    if (!allowed && file.endsWith("UITests.swift") && file !== "BrowserUITests.swift") {
      errors.push(`UITests/${file}: no new UI suites. Extend an existing suite only for a closed boundary.`);
    }
    const { code, found } = declarations(source, file);
    const tests = found.filter(({ name }) => /(?:^|\.)test\w*\(\)$/.test(name));
    if (tests.length !== (code.match(/\bfunc\s+`?test/g) ?? []).length) {
      errors.push(`UITests/${file}: cannot identify every test. Use ordinary Swift test method names.`);
    }
    for (const { name } of tests) {
      const method = name.slice(0, -2).split(".").at(-1);
      const key = suite + "/" + method;
      if (!allowed || name !== suite + "." + method + "()") {
        errors.push(`UITests/${file}: ${name} must belong to the matching concrete UI suite.`);
      }
      if (methods.has(key)) errors.push(`Duplicate UI test: ${key}`);
      methods.add(key);
    }
  }
  return methods;
}

// Matching the count alone would allow swapping a deleted migration for a new one.
// The initial registration is the only change whose base has no manifest.
function previousTests(base) {
  const git = gitIn(process.cwd());
  if (git(["ls-tree", "--name-only", base, "--", manifest]).trim()) {
    return JSON.parse(git(["show", base + ":" + manifest])).tests;
  }
  if (git(["diff", "--name-only", base, "--", "UITests"]).trim()) {
    throw new Error("Register the initial UI inventory without changing UITests.");
  }
  return null;
}

function check(base) {
  const { migrateCap, tests } = JSON.parse(readFileSync(manifest, "utf8"));
  if (!tests || typeof tests !== "object" || Array.isArray(tests)) throw new Error("Expected a tests object.");
  const previous = previousTests(base);
  const errors = [];
  const methods = inventory(errors);
  for (const key of methods) if (!Object.hasOwn(tests, key)) errors.push(`Missing entry for ${key}`);
  let migrations = 0;
  for (const [key, entry] of Object.entries(tests)) {
    if (!methods.has(key)) errors.push(`Remove stale entry ${key}`);
    if (typeof entry?.reason !== "string" || !entry.reason.trim()) errors.push(`${key}: provide a non-empty reason.`);
    if (entry?.boundary === "migrate") {
      migrations++;
      if (previous && previous[key]?.boundary !== "migrate") errors.push(`${key}: cannot add a migrate entry.`);
    } else if (!boundaries.has(entry?.boundary)) {
      errors.push(`${key}: choose a boundary from ${[...boundaries].join(", ")}.`);
    }
  }
  if (migrateCap !== migrations) errors.push(`Set migrateCap to the exact remaining count (${migrations}).`);
  if (errors.length) throw new Error(errors.join("\n"));
  console.log(`Checked ${methods.size} UI tests (${migrations} remaining migrations).`);
}

try {
  check(process.argv[2] ?? "origin/main");
} catch (error) {
  console.error(`${manifest}: ${error.message}`);
  console.error("Use XenonCoreTests (swift test) or HostedTests/ (XenonTests) first. See Docs/testing.md.");
  process.exitCode = 1;
}
