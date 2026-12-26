// Which simulator tests a change runs, independent of Xcode.
import { existsSync, globSync, readFileSync, readdirSync } from "node:fs";
import { join } from "node:path";
import { gitIn, route, select, selectDiff } from "@maudecode/ci/lib/suites.js";
import routes from "../.github/ci-suites.json" with { type: "json" };
import ownership from "./test-ownership.json" with { type: "json" };
import { recordedMaps, unaffectedBy } from "./ui-test-coverage.mjs";

export const hosted = "XenonTests";
export const ui = "XenonUITests";
export const all = [hosted, ui];

// Which tests a changed file runs is data, in test-ownership.json. A name that starts with @ stands for that group.
const expand = ids => [ids].flat().flatMap(id => id.startsWith("@") ? expand(ownership.groups[id.slice(1)]) : [id]);
const expandAll = lists => Object.fromEntries(Object.entries(lists).map(([name, ids]) => [name, expand(ids)]));
const groups = expandAll(ownership.groups);
const owners = expandAll(ownership.app);
const core = expandAll(ownership.core);
const integrations = expandAll(ownership.integrations);
const fileOwners = expandAll(ownership.files);
const hostedTests = new Map(Object.entries(ownership.hostedSuites));
const packageTests = new Set(ownership.packageSuites);
const phoneOwners = new Set(ownership.phoneOwners);
const releasePhoneOwners = new Set([...phoneOwners, ...ownership.releasePhoneOwners]);
const duoOwners = expandAll(ownership.duoOwners);
export const phone = groups.phone;
const { phoneOnly, phoneSmoke, hostedSmoke, uiSmoke } = groups;
const session = hosted + "/BrowserSessionTests";
// On iPadOS 27.2, a tile with both .contextMenu and .draggable stalls XCTest's idle wait for 60 s per menu
// interaction (~326 s total), exceeding the 2-minute CI test timeout (XEN-727). Apple fixed this in iOS 27.3 (~30 s,
// 0 stalls). Run it on iPad iOS 27.3 alongside the Duo tests until XEN-248 moves CI to Xcode 27.3.
export const padIOS273 = [ui + "/StartPageUITests/testFavoriteMenuKeepsTheTitleAndRemovalVisible"];

function pad273Tests(files) {
  return padIOS273.filter(id => {
    const [, suite, method] = id.split("/");
    return files.some(([file, source]) => file === suite + ".swift" && source.includes(`func ${method}(`));
  });
}

// Separate iPad tests that require iOS 27.3 from the iOS 27.2 iPad selection, skipping them when a parent suite stays.
export function splitPad273(selection, files = uiSources()) {
  const newer = pad273Tests(files).filter(id => selection.pad.some(parent => id === parent || id.startsWith(parent + "/")));
  if (!newer.length) return { ...selection, pad273: [] };
  const pad = selection.pad.filter(id => !newer.includes(id));
  const skipPad = newer.filter(id => pad.some(parent => id.startsWith(parent + "/")));
  return { ...selection, pad, pad273: newer, ...(skipPad.length ? { skipPad } : {}) };
}

function assignPad273(shards, files, total) {
  const moved = [];
  for (const shard of shards) {
    const split = splitPad273(shard, files);
    shard.pad = split.pad;
    if (split.skipPad?.length) shard.skipPad = split.skipPad;
    moved.push(...split.pad273);
  }
  if (total === 5 && moved.length) shards.at(-1).pad273 = moved;
  return shards;
}

// Mean first-attempt seconds per iPad UI method across GetMac runs 50055995952
// and 50067331497, rounded by class. Count new tests even before they have timings.
const getMacSeconds = {
  AddressUITests: 51, EdgeToolbarUITests: 28, LibraryUITests: 40, PageToolsUITests: 32,
  SettingsUITests: 39, StartPageUITests: 67, TabOverviewUITests: 24, ViewportUITests: 36, XenonUITests: 19,
};

// Keep each class and its fixture together. Place the most expensive classes first, breaking
// ties in file order so independent machines always agree on the partition.
export function regressionShards(files, total) {
  if (total !== 3 && total !== 5) throw new Error("Expected three or five regression shards");
  const shards = Array.from({ length: total }, () => ({ pad: [], handset: [], duo: [] }));
  shards[0].pad.push(hosted);
  shards.at(-1).handset = phone;
  // On GitHub the Duo follows the phone on the last Mac, and on GetMac it has a runner of its own. The iPad classes keep
  // their Duo-only tests, which skip there.
  if (total === 5) shards.at(-1).duo = withDuo({ pad: all, handset: [] }, files).duo;
  const classes = [];
  for (const [file, source] of files) {
    const name = file.replace(/\.swift$/, "");
    const declarations = [...source.matchAll(/\bclass\s+(\w+)\s*:/g)];
    const count = source.match(/\bfunc\s+test\w*\s*\(/g)?.length ?? 0;
    if (name === "BrowserUITests" && declarations.length === 1 && !count) continue;
    if (declarations.length !== 1 || declarations[0][1] !== name || !name.endsWith("UITests") || !count) {
      // New file conventions must not silently drop any UI tests.
      shards[1].pad.push(ui);
      return assignPad273(shards, files, total);
    }
    const cost = total === 3 ? count * (getMacSeconds[name] ?? 35) : count;
    classes.push({ id: ui + "/" + name, cost });
  }
  if (!classes.length) throw new Error("No UI test classes found");
  // Reserve seconds on GetMac for hosted iPad tests, package checks and the phone run.
  // GitHub uses method counts and runs the phone independently on its fifth Mac.
  const loads = total === 3 ? [360, 120, 300] : [8, 2, 0, 0];
  // Exercise WebKit on the hosted target before the address suite's loopback pages.
  const addressClass = classes.findIndex(item => item.id === ui + "/AddressUITests");
  if (addressClass >= 0) {
    const [item] = classes.splice(addressClass, 1);
    shards[0].pad.push(item.id);
    loads[0] += item.cost;
  }
  for (const { id, cost } of classes.sort((a, b) => b.cost - a.cost)) {
    const index = loads.indexOf(Math.min(...loads));
    shards[index].pad.push(id);
    loads[index] += cost;
  }
  return assignPad273(shards, files, total);
}

// Drop a child only when the parent selector really runs it.
function compact(ids) {
  const selected = [...ids];
  return selected.filter(id => !selected.some(parent => id.startsWith(parent + "/")));
}

// An explicit selector must actually run (xcresult-health.verify). Both standard
// destinations run iOS 27 or later. Leave unfamiliar conditions to XCTest.
function hostedSelection(name, members, tests, device) {
  if (!tests.length || members.layout.includes("XCTSkip")) return;
  const gates = [], otherDevice = new Set();
  const runtime = process.env.XENON_IOS || "latest";
  for (const [key, body] of members.methods) {
    if (!body.includes("XCTSkip")) continue;
    // Only viewport edits always run on both devices. Omit a test on one
    // device only for an unconditional first statement in the test itself.
    const only = /^[^{]*\{\s*try XCTSkipUnless\(UIDevice\.current\.userInterfaceIdiom == \.(pad|phone),/.exec(body);
    if (name === "SessionViewportTests" && key.startsWith("test") && only && only[1] !== device) otherDevice.add(key);
    let unresolved = body.replaceAll("XCTSkipUnless(UIDevice.current.userInterfaceIdiom == ." + device + ",", "");
    if (runtime === "latest" || Number.parseInt(runtime, 10) >= 26) {
      unresolved = unresolved.replace(/guard #available\(iOS 26(?:\.0)?, \*\) else \{ throw XCTSkip\("[^"\n]*"\) \}/g, "");
    }
    if (unresolved.includes("XCTSkip")) gates.push(key);
  }
  const runnable = tests.filter(key => !otherDevice.has(key));
  if (gates.length) {
    const gated = callers(members, gates);
    if (!gated || runnable.some(key => gated.has(key))) return;
  }
  return runnable.map(key => testOwner(name) + "/" + key);
}

// Only extensions need enumeration. An independent class already has a
// selector that includes every sibling and lets XCTest handle runtime skips.
function sessionFallback(file, device) {
  if (file === "BrowserSessionTests") return groups.sessions;
  if (hostedTests.has(file)) return [testOwner(file)];
  const path = "Core/Tests/XenonCoreTests/" + file + ".swift";
  if (!existsSync(path)) return [session];
  const source = readFileSync(path, "utf8");
  const members = testMembers(source);
  const names = [...members.methods.keys()].filter(key => key.startsWith("test"));
  if (names.length !== source.match(/\bfunc\s+test/g)?.length) return [session];
  return hostedSelection(file, members, names, device) ?? [session];
}

const isSession = name => hostedTests.has(name)
  ? groups.sessions.includes(hosted + "/" + hostedTests.get(name))
  : /^(BrowserSession|Session\w+)Tests$/.test(name);
export function testSuite(path) {
  const name = /^Core\/Tests\/XenonCoreTests\/(\w+)\.swift$/.exec(path)?.[1];
  return hostedTests.has(name) || isSession(name) ? name : /^UITests\/(\w+UITests)\.swift$/.exec(path)?.[1];
}

export function testOwner(name) {
  if (hostedTests.has(name)) return hosted + "/" + hostedTests.get(name);
  return isSession(name) ? session : ui + "/" + name;
}

const converterInput = path => path.startsWith("Core/AdblockFFI/") || path === "rust-toolchain.toml";
export const packageInput = path => converterInput(path) || path.startsWith("Core/") || path === "Package.swift" || path === "Package.resolved" || path.startsWith("patches/");

// What the icon and bundle script tests read, and what can change the compiled app icons.
export const bundleInput = path => path.startsWith("XenonApp/Resources/") || path === "project.yml" ||
  /^scripts\/(actool$|app-icon|third-party|check-filter-catalog)/.test(path);

// A page script is tested by whatever tests the Swift file that calls it.
function scriptCaller(path) {
  const name = /\/PageScripts\/(\w+)\.js$/.exec(path)?.[1];
  return name && globSync(["XenonApp/**/*.swift", "Core/Sources/**/*.swift"])
    .find(file => new RegExp(`PageScripts\\.\\w+\\.call\\(\\s*"${name}"`).test(readFileSync(file, "utf8")));
}

function featureOwner(path) {
  const app = /^XenonApp\/(.+)\.swift$/.exec(path)?.[1];
  const feature = app ?? /^Core\/Sources\/XenonCore\/(\w+)\.swift$/.exec(path)?.[1];
  const table = app ? owners : core;
  return { feature, ids: feature && Object.hasOwn(table, feature) ? table[feature] : undefined };
}

// `unaffected` says whether a UI test of a changed file's list is known not to run the change (ui-test-coverage.mjs).
export function plan(paths, methods = new Map(), {
  release = false, failed = [], unaffected = () => false, folding = duoTests(uiSources()), phoneEdits = methods,
} = {}) {
  // Collect Duo candidates per path. A layout edit must not promote an unrelated profile edit in the same queue batch.
  const duoCandidates = new Set();
  const chosen = new Set();
  const phoneMethods = new Set();
  const checks = new Set(paths.filter(path =>
    ["scripts/check-responsiveness.mjs", "scripts/third-party.test.mjs", "scripts/app-icon-bitmaps.test.mjs"].includes(path)));
  let native = false, fallback;
  const add = ids => ids.forEach(id => chosen.add(id));
  const onPhone = ids => ids.forEach(id => phoneMethods.add(id));
  for (const entry of select(routes, paths).paths) {
    if (!entry.suites.includes("ios")) continue;
    const path = scriptCaller(entry.path) ?? entry.path;
    if (checks.has(path)) continue;
    // Suite infrastructure may select all of hosted CI without changing any native binaries.
    if (entry.rule !== null && (path.startsWith(".github/") ||
        [".node-version", "package.json", "XenonApp/AGENTS.md"].includes(path))) continue;
    native = true;
    // Every surface can draw this artwork, so the smoke tests below still run.
    if (path.startsWith("XenonApp/Resources/Assets.xcassets/")) add([...groups.artwork, ...groups.holidays]);
    // The manifest also bundles other packages, so it keeps the smoke tests too.
    if (path === "scripts/third-party.json") add(groups.filters);
    if (path === "patches/darkreader.patch") add(groups.darkPages);
    add(integrations[/^Extensions\/(\w+)\.swift$/.exec(path)?.[1]] ?? []);
    const { feature, ids } = featureOwner(path);
    const suite = /^Core\/Tests\/XenonCoreTests\/(\w+)\.swift$/.exec(path)?.[1];
    if (converterInput(path)) {
      add(groups.filters);
    } else if (Object.hasOwn(fileOwners, path)) {
      add(fileOwners[path]);
    } else if (ids) {
      const affected = (ids, phone) => ids.filter(id => !id.startsWith(ui + "/") || !unaffected(entry.path, id, phone));
      add(affected(ids, false));
      if (release) {
        if (releasePhoneOwners.has(feature)) onPhone(phoneSmoke);
        if (["Browser/BrowserWebView", "UI/BrowserChrome", "BrowserLayout", "PageTools"].includes(feature)) onPhone(groups.webFields);
      } else {
        if (phoneOwners.has(feature)) onPhone(affected(phoneOnly, true));
        for (const id of duoOwners[feature] ?? []) duoCandidates.add(id);
      }
    } else if (path.startsWith("UITests/")) {
      const name = /^UITests\/(\w+UITests)\.swift$/.exec(path)?.[1];
      const ids = methods.get(path);
      if (!ids && (!name || name === "BrowserUITests")) {
        add(uiSmoke);
        if (release) onPhone(groups.address);
        continue;
      }
      for (const id of ids ?? [ui + "/" + name]) {
        if (!phoneOnly.includes(id)) chosen.add(id);
        onPhone((release ? phone : phoneOnly).filter(test => matches(test, id)));
        duoCandidates.add(id);
      }
    } else if (suite && isSession(suite)) {
      const ids = methods.get(path) ?? sessionFallback(suite, "pad");
      add(ids);
      if (suite === "SessionViewportTests" || (release && ["SessionLaunchTests", "SessionTabTests"].includes(suite))) {
        onPhone(phoneEdits.get(path) ?? sessionFallback(suite, "phone"));
      } else if (suite === "BrowserSessionTests" && !methods.get(path)) {
        onPhone([testOwner("SessionViewportTests")]);
      }
    } else if (["BrowserFixture", "StandInHost"].includes(suite)) {
      add(hostedSmoke);
    } else if (hostedTests.has(suite)) {
      add(methods.get(path) ?? [testOwner(suite)]);
    } else if (!packageTests.has(suite)) {
      // Never discard explicit proof from another path, even for unknown inputs.
      fallback ??= path;
      add(hostedSmoke);
      add(uiSmoke);
      if (release) onPhone(phoneSmoke);
    }
  }
  if (release) onPhone(groups.releasePhoneJourneys.filter(id => chosen.has(id)));
  const result = { native, pad: compact(chosen), handset: compact(phoneMethods) };
  if (paths.some(packageInput)) result.swift = true;
  if (fallback) result.fallback = fallback;
  if (native) checks.delete("scripts/check-responsiveness.mjs");
  if (checks.size) result.checks = [...checks];
  return release ? assignDuo(withFailed(result, failed), folding) : assignDuo(result, folding, [...duoCandidates]);
}

export function uiSources() {
  return readdirSync("UITests", { recursive: true }).filter(file => file.endsWith(".swift")).sort()
    .map(file => [file, readFileSync(join("UITests", file), "utf8")]);
}

// A parameter's default value can be a closure or a call, whose own brackets come in pairs.
const closure = String.raw`\{(?:[^{}]|\{[^{}]*\})*\}`;
const call = String.raw`\((?:[^(){}]|\([^()]*\)|${closure})*\)`;
const parameters = String.raw`\((?:[^(){}]|${closure}|${call})*\)`;
const attribute = String.raw`@(?:MainActor|discardableResult|objc|available\([^)\n]*\))`;
const attributes = String.raw`(?:${attribute}(?:\s*\n    | ))*`;
const modifiers = String.raw`(?:(?:private|fileprivate|internal|static|nonisolated) )*`;
const body = String.raw`\{(?:[^\n]*\}|\n[\s\S]*?^    \})`;
const member = new RegExp(
  String.raw`^    ${attributes}${modifiers}(?:func (\w+)(?:<[^>\n]+>)?${parameters}[^{}]*|var (\w+)\s*:\s*[^={}\n]+)${body}$`,
  "gm"
);

// Only extract ordinary methods and computed properties in the suite's four-space layout.
// Lifecycle overrides, stored properties and unfamiliar declarations stay in the fixture.
export function testMembers(text) {
  const methods = new Map();
  const fixture = text.replace(member, (source, fnName, varName) => {
    const method = fnName ?? varName;
    if (methods.has(method) || /^(setUp|tearDown)/.test(method)) return source;
    if (method.startsWith("test") && !/\bfunc test\w+\(\)/.test(source)) return source;
    methods.set(method, source);
    return "";
  });
  const layout = fixture.replace(/^\s*\/\/.*$/gm, "").replace(/^\s*\n/gm, "");
  return { methods, fixture, layout };
}

// Follow helper references through other helpers, even when a caller's file
// didn't change. A reference outside a method can affect every test in scope.
function callers({ methods, layout }, changed) {
  const affected = new Set(changed);
  // Interpolations can contain nested quotes and use raw-string delimiters.
  // Keep those lines intact so stripping a literal never hides a caller.
  const references = source => source.split("\n").map(line =>
    /\\#*\(/.test(line) ? line : line.replace(/"(?:\\.|[^"\\])*"|\/\/.*/g, " ")).join("\n");
  const outside = references(layout);
  const bodies = [...methods].map(([key, source]) => [key, references(source)]);
  // Set iteration visits newly discovered callers and terminates even for cycles.
  for (const method of affected) {
    const reference = new RegExp("\\b" + method + "\\b");
    if (reference.test(outside)) return;
    for (const [key, source] of bodies) {
      if (!affected.has(key) && reference.test(source)) affected.add(key);
    }
  }
  return affected;
}

export function changedMethods(name, before, after, files = [], device = "pad") {
  // Base helpers can have callers in any subclass, outside this file.
  if (name === "BrowserSessionTests") {
    const base = source => source.split("final class BrowserSessionTests:", 1)[0];
    if (base(before) !== base(after)) return;
  }
  const first = testMembers(before), last = testMembers(after);
  if (first.layout !== last.layout) return;
  const changed = [...new Set([...first.methods.keys(), ...last.methods.keys()])]
    .filter(key => first.methods.get(key) !== last.methods.get(key));
  const affected = callers(last, changed);
  if (!affected?.size) return;
  // A method selected alone must execute. Keep the suite when the changed
  // hosted method can skip, even through a helper (e.g. a legacy viewport).
  if (hostedTests.has(name) || isSession(name)) {
    const tests = [...last.methods.keys()].filter(key => key.startsWith("test") && affected.has(key));
    return hostedSelection(name, last, tests, device);
  }
  const selected = new Set();
  const representatives = new Map();
  const folding = duoTests(files);
  function addTests(suite, members, users) {
    for (const [method, body] of members.methods) {
      if (!method.startsWith("test") || !users.has(method)) continue;
      const id = testOwner(suite) + "/" + method;
      selected.add(id);
      // Prefer an ordinary journey over one that requires a special screen size.
      if (!body.includes("XCTSkip") && !folding.has(id) && !representatives.has(suite)) representatives.set(suite, id);
    }
  }
  if (name === "BrowserUITests") {
    for (const [file, source] of files) {
      if (file === "BrowserUITests.swift") continue;
      const suite = /^(\w+UITests)\.swift$/.exec(file)?.[1];
      if (!suite || !source.includes("class " + suite + ": BrowserUITests")) return;
      const members = testMembers(source);
      const users = callers(members, affected);
      if (!users) return;
      addTests(suite, members, users);
    }
  } else {
    addTests(name, last, affected);
  }
  // A common helper can reach nearly every class. Sample two distinct
  // classes in stable file order plus phone journeys. Direct edits are
  // always unioned separately by plan().
  if (name === "BrowserUITests" && selected.size > 8) {
    const sample = new Set([...representatives.values()].slice(0, 2));
    for (const id of phone) if (selected.has(id)) sample.add(id);
    if (sample.size) return [...sample];
  }
  if (selected.size) return [...selected];
}

// The UI tests that need an iPhone Duo, by what they reach themselves or through helpers: a skip reason that starts with
// "Requires the Duo", or the simulator's hinge. The value says whether a test runs only there. One that folds the Duo
// without that skip also has an iPad or iPhone run of its own.
function duoTests(files) {
  const parsed = files.map(([file, source]) => [file.replace(/\.swift$/, ""), testMembers(source)]);
  // A shared setUp or tearDown that restores the hinge does not make every test a Duo test.
  const shared = { methods: new Map(), ...parsed.find(([name]) => name === "BrowserUITests")?.[1], layout: "" };
  const reach = seeds => {
    const helpers = callers(shared, seeds(shared));
    // Outside its methods, such as in its own setUp, a class's reference counts for all its tests.
    return ({ methods, layout }) => callers({ methods, layout }, [...helpers, ...seeds({ methods })]) ?? new Set(methods.keys());
  };
  const skips = reach(({ methods }) => [...methods].filter(([, body]) => body.includes('"Requires the Duo ')).map(([name]) => name));
  const folds = reach(() => ["simulatorHinge"]);
  return new Map(parsed.filter(([name]) => name !== "BrowserUITests").flatMap(([name, members]) => {
    const only = skips(members), hinge = folds(members);
    return [...members.methods.keys()].filter(key => key.startsWith("test") && (only.has(key) || hinge.has(key)))
      .map(key => [ui + "/" + name + "/" + key, only.has(key)]);
  }));
}

const matches = (id, parent) => id === parent || id.startsWith(parent + "/");

export function withDuo(selection, files = uiSources()) {
  return assignDuo(selection, duoTests(files));
}

// Always remove exclusive methods from other devices, even when this run has no Duo candidates.
function assignDuo(selection, tests, chosen = [...selection.pad, ...selection.handset]) {
  const elsewhere = ids => ids.filter(id => !tests.get(id));
  return { ...selection, pad: elsewhere(selection.pad), handset: elsewhere(selection.handset),
    duo: [...tests.keys()].filter(id => chosen.some(parent => matches(id, parent))) };
}

export function focus(ids) {
  const pad = ids.filter(id => !phoneOnly.includes(id));
  const handset = phoneOnly.filter(test => ids.some(id => matches(test, id)));
  const exclusive = new Map([...duoTests(uiSources())].filter(([, only]) => only));
  return assignDuo({ pad, handset }, exclusive);
}

// A checkout is compared with its merge base on main, uncommitted work included. CI names the base commit instead.
export async function changedPlan(from, failed = []) {
  const git = gitIn(process.cwd());
  const base = from ?? git(["merge-base", "origin/main", "HEAD"]).trim();
  const paths = [
    git(["diff", "--no-renames", "--name-only", "-z", base, "--"]),
    from ? "" : git(["ls-files", "--others", "--exclude-standard", "-z"]),
  ].join("").split("\0").filter(Boolean);
  const { methods, options } = changedTestMethods(paths, git, base);
  const changed = paths.map(testPath);
  // Only a checkout and the merge queue leave tests out. Main still runs everything after them, but nothing runs after
  // a release.
  if (from && process.env.GITHUB_EVENT_NAME !== "merge_group") return plan(changed, methods, { ...options, release: true, failed });
  return affectedPlan(changed, methods, options, git, base, () => recordedMaps(git));
}

const testPath = path => path.startsWith("UITests/") && !existsSync(path) ? "UITests/" : path;

function changedTestMethods(paths, git, base, files = uiSources()) {
  const methods = new Map();
  const phoneEdits = new Map();
  for (const path of paths) {
    const name = testSuite(path);
    if (!name || !existsSync(path) || !git(["ls-tree", base, "--", path])) continue;
    const before = git(["show", base + ":" + path]), after = readFileSync(path, "utf8");
    const ids = changedMethods(name, before, after, name === "BrowserUITests" ? files : []);
    if (isSession(name)) phoneEdits.set(path, after.includes("userInterfaceIdiom")
      ? changedMethods(name, before, after, [], "phone") : ids);
    if (ids) methods.set(path, ids);
    else if (name !== "BrowserUITests") {
      const prefix = process.env.GITHUB_ACTIONS ? "::warning::" : "Warning: ";
      const target = isSession(name) ? "its suite" : testOwner(name);
      console.warn(`${prefix}${path} could not be narrowed to individual test methods and expanded to ${target} (the diff touched fixture layout, a skipping helper, or an unrecognized declaration).`);
    }
  }
  return { methods, options: { folding: duoTests(files), phoneEdits } };
}

async function affectedPlan(changed, methods, options, git, base, recordings, previous) {
  const { folding } = options;
  // Only request coverage when at least one test can use it. Main records no run on the Duo.
  let needsMaps = false;
  const listed = plan(changed, methods, { ...options, unaffected(_, id) {
    if (!folding.has(id)) needsMaps = true;
    return false;
  } });
  if (!needsMaps && !previous) return listed;
  const maps = needsMaps ? await recordings() : [];
  const unaffected = unaffectedBy(maps, git, base);
  const selection = plan(changed, methods, { ...options, unaffected: (path, id, phone) =>
    !folding.has(id) && !previous?.[phone ? "handset" : "pad"].some(parent => matches(id, parent) || matches(parent, id)) &&
    unaffected(path, id, phone) });
  // Shared launch, navigation, storage and privacy journeys exercise both changes on the combined binary.
  if (previous) selection.pad = compact(new Set([...selection.pad, ...groups.shared]));
  const left = [...listed.pad.filter(id => !selection.pad.includes(id)),
    ...listed.handset.filter(id => !selection.handset.includes(id)).map(id => id + " (iPhone)")];
  if (left.length) {
    console.log("Left out " + left.length + " UI tests that ran none of the changed code when main recorded them at " +
      [...new Set(maps.map(({ commit }) => commit.slice(0, 8)))].join(", ") + ":\n  " + left.join("\n  "));
  }
  return selection;
}

// Only narrow between resolved, feature-local edits. Shared app foundations, fixtures, build inputs,
// routing changes and unrecognised paths stay cumulative, even if they have smoke coverage.
function localOwner({ path, suites, rule }, methods) {
  if (rule === null) return false;
  if (!suites.includes("ios")) return !/^(?:scripts\/|\.github\/(?:ci-suites\.json|workflows\/ci\.yml))/.test(path);
  if (methods.has(path)) return testSuite(path) !== "BrowserUITests";
  const { ids } = featureOwner(path);
  return ids?.length && !groups.shared.every(id => ids.includes(id));
}

const devices = ["pad", "handset", "duo", "pad273"];
const pathsOf = diff => diff.paths.map(item => item.path);
const ios = diff => diff.selected.includes("ios");

export async function queuePlan(landingBase, entryBase, mode) {
  const git = gitIn(process.cwd());
  const batch = selectDiff(routes, git, landingBase, "HEAD");
  if (batch.why && !batch.compared) throw new Error(batch.why);
  const paths = pathsOf(batch);
  const files = uiSources();
  const { methods, options } = changedTestMethods(paths, git, landingBase, files);
  let maps;
  const selection = async (inputs, base, previous) => {
    const tests = await affectedPlan(inputs.map(testPath), methods, options, git, base, () => maps ??= recordedMaps(git), previous);
    const { pad, handset, duo, pad273, skipPad } = splitPad273(tests, files);
    return { pad, handset, duo, pad273, skipPad, package: inputs.some(packageInput), bundle: inputs.some(bundleInput) };
  };
  const cumulative = await selection(paths, landingBase);
  let candidate = cumulative, reason = "no verified predecessor";
  // In shadow mode the action stays cumulative. Ask the same pinned router for a hypothetical
  // entry, without ever using it as proof that a predecessor has to pass.
  if (mode === "shadow") {
    const trial = await route(routes, { git }, { eventName: "merge_group", incremental: true,
      event: JSON.parse(readFileSync(process.env.GITHUB_EVENT_PATH, "utf8")), sha: process.env.GITHUB_SHA });
    if (trial.landingBase === landingBase) entryBase = trial.entryBase;
  }
  let skipIOS = false;
  if (entryBase && entryBase !== landingBase && mode !== "off" && ios(batch)) {
    const entry = selectDiff(routes, git, entryBase, "HEAD");
    const prior = selectDiff(routes, git, landingBase, entryBase);
    const earlier = new Set(pathsOf(prior));
    // Keep any suite added by the routing rules on main, even if the predecessor rewrote those rules.
    if (batch.why || entry.why || prior.why || batch.paths.some(item => item.earlier) ||
        entry.paths.some(({ path }) => earlier.has(path))) {
      reason = "uncertain or overlapping diffs";
    } else if (!ios(entry)) {
      reason = "no iOS inputs";
      skipIOS = true;
      candidate = await selection([], entryBase);
    } else if (![...prior.paths, ...entry.paths].every(item => localOwner(item, methods))) {
      reason = "shared or unresolved input";
    } else if (ios(prior)) {
      reason = "entry and interaction guards";
      candidate = await selection(pathsOf(entry), entryBase, plan([...earlier], methods, options));
    } else {
      reason = "no previous iOS inputs";
    }
  }
  const active = mode === "incremental";
  const suites = batch.selected.filter(name => !(active && skipIOS && name === "ios"));
  const selected = active ? candidate : cumulative;
  const shadow = mode === "shadow" && candidate !== cumulative ? candidate : undefined;
  console.log("Queue selection " + JSON.stringify({ mode, landingBase, entryBase, reason, skipIOS,
    skipped: Object.fromEntries(devices.map(device => [device, cumulative[device].filter(id =>
      !candidate[device].some(parent => matches(id, parent)))])),
    cumulative, incremental: candidate }));
  return { suites, selected, shadow };
}

// A release also repeats the tests that main left failing (release-tests.mjs). One that was renamed or removed since
// then cannot run, and the change that did it already selects the tests of its file.
function withFailed(selection, failed) {
  const sources = target => {
    const directory = target === ui ? "UITests" : "Core/Tests/XenonCoreTests";
    return readdirSync(directory, { recursive: true }).filter(file => file.endsWith(".swift"))
      .map(file => readFileSync(join(directory, file), "utf8"));
  };
  const remaining = failed.filter(({ id }) => {
    const [target, suite, method] = id.replace(/\(.*/, "").split("/");
    return sources(target).some(text => new RegExp(`\\b${RegExp.escape(suite)}\\b`).test(text) && text.includes(`func ${method}(`));
  });
  const add = (ids, onPhone) => compact(new Set([...ids, ...remaining.filter(({ phone }) => phone === onPhone).map(({ id }) => id)]));
  return { ...selection, pad: add(selection.pad, false), handset: add(selection.handset, true) };
}
