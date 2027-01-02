// Which simulator tests a change runs, independent of Xcode.
import { existsSync, globSync, readFileSync, readdirSync } from "node:fs";
import { join } from "node:path";
import { gitIn, route, select, selectDiff } from "@maudecode/ci/lib/suites.js";
import routes from "../.github/ci-suites.json" with { type: "json" };
import timings from "./getmac-seconds.json" with { type: "json" };
import ownership from "./test-ownership.json" with { type: "json" };
import { recordedMaps, changedContracts, coverage } from "./ui-test-coverage.mjs";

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
const { mandatory, regressions, representatives, declarations, shellOwners } = ownership.queue;
const required = new Set(expand([...mandatory, ...regressions]));
const contracts = new Map(Object.entries(declarations).flatMap(([type, members]) =>
  Object.entries(members).map(([name, ids]) => [type + "." + name, { feature: shellOwners[type], ids: expand(ids) }])));
const journeys = Object.entries(expandAll(representatives)).map(([group, keep]) => ({ all: groups[group], keep }));
const protectedTest = id => !id.startsWith(ui + "/") || required.has(id) ||
  /Private|Privacy|Unrecorded|Relaunch|Session|Lock|Permission|OptOut|Consent/.test(id);

const session = hosted + "/BrowserSessionTests";

// Rounded mean first-attempt iPad seconds from GetMac queue runs 51928399078, 51953468292,
// 51970382371, 52020897536 and 52026244562. New methods use their class mean.
const classSeconds = new Map(Object.entries(timings).map(([name, methods]) => {
  const values = Object.values(methods);
  return [name, Math.round(values.reduce((a, b) => a + b) / values.length)];
}));
const uiSeconds = (name, method) => timings[name]?.[method] ?? classSeconds.get(name) ?? 35;

function sources(target) {
  const roots = target === ui ? ["UITests"] : ["Core/Tests/XenonCoreTests", "HostedTests"];
  return roots.flatMap(swiftSources);
}

function swiftSources(directory) {
  if (!existsSync(directory)) return [];
  return readdirSync(directory, { recursive: true }).filter(file => file.endsWith(".swift"))
    .map(file => readFileSync(join(directory, file), "utf8"));
}

// XCTest builds without SWIFT_PACKAGE. A package guard can surround a file or just
// one declaration in a shared suite. Keep both sides of unrelated build conditions.
function hostedSource(source) {
  if (!source.includes("SWIFT_PACKAGE")) return source;
  const branches = [];
  return source.split("\n").filter(line => {
    const directive = /^\s*#(if|elseif|else|endif)\b\s*(.*)$/.exec(line.split("//", 1)[0].trimEnd());
    if (!directive) return branches.every(branch => branch.active);
    const [, kind, condition] = directive;
    if (kind === "endif") branches.pop();
    else {
      if (kind === "if") branches.push({ taken: false });
      const branch = branches.at(-1);
      branch.active = !branch.taken && condition !== "SWIFT_PACKAGE";
      if (condition === "!SWIFT_PACKAGE" || condition === "!SWIFT_PACKAGE && os(iOS)") branch.taken = true;
    }
    return false;
  }).join("\n");
}

// Count declarations before Xcode starts. Swift Testing argument rows are one method.
// Accumulate extensions under their declaring type, including the session tests.
const inventory = new Map();
function methodCounts(target) {
  if (inventory.has(target)) return inventory.get(target);
  const counts = new Map();
  for (const source of sources(target)) {
    let suite;
    const declarations = /^(?:(?:[\w@]+ )*(?:class|struct|extension) (\w+)\b|[ \t]+(?:@\w+ )?(?:@Test\b|func\s+test\w*\s*\())/gm;
    const active = target === hosted ? hostedSource(source) : source;
    for (const [, name] of active.matchAll(declarations)) {
      if (name) suite = name;
      else if (suite) counts.set(suite, (counts.get(suite) ?? 0) + 1);
    }
  }
  inventory.set(target, counts);
  return counts;
}

export function estimate(ids) {
  let expandedMethodCount = 0, uiCount = 0, seconds = 0;
  for (const id of compact(new Set(ids))) {
    const [target, suite, method] = id.split("/");
    const counts = method ? [[suite, 1]] : suite ? [[suite, methodCounts(target).get(suite) ?? 0]] : methodCounts(target);
    for (const [name, count] of counts) {
      expandedMethodCount += count;
      if (target === ui) {
        uiCount += count;
        seconds += count * uiSeconds(name, method);
      }
    }
  }
  if (expandedMethodCount > uiCount) {
    // Run 51970382371 executed 306 hosted tests in 376s before focused retries.
    seconds += (expandedMethodCount - uiCount) * 376 / 306;
  }
  return { expandedMethodCount, uiCount, seconds };
}

// Keep each class and its fixture together. Place the most expensive classes first, breaking
// ties in file order so independent machines always agree on the partition.
export function regressionShards(files, total) {
  if (total !== 3 && total !== 5) throw new Error("Expected three or five regression shards");
  const shards = Array.from({ length: total }, () => ({ pad: [], handset: [], duo: [] }));
  shards[0].pad.push(hosted);
  shards.at(-1).handset = phone;
  // Both regression plans run the Duo after the iPhone with the same test products.
  shards.at(-1).duo = withDuo({ pad: all, handset: [] }, files).duo;
  const classes = [];
  for (const [file, source] of files) {
    const name = file.replace(/\.swift$/, "");
    const declarations = [...source.matchAll(/\bclass\s+(\w+)\s*:/g)];
    const count = source.match(/\bfunc\s+test\w*\s*\(/g)?.length ?? 0;
    if (name === "BrowserUITests" && declarations.length === 1 && !count) continue;
    if (declarations.length !== 1 || declarations[0][1] !== name || !name.endsWith("UITests") || !count) {
      // New file conventions must not silently drop any UI tests.
      shards[1].pad.push(ui);
      return shards;
    }
    const cost = total === 3 ? count * uiSeconds(name) : count;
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
  return shards;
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
// Keep the target on a synced suite so even a moved Session*Tests or *UITests
// file cannot inherit its old target or session extension owner.
export function testSuite(path) {
  const screen = /^HostedTests\/(?:.*\/)?(\w+)\.swift$/.exec(path)?.[1];
  if (screen && !["HostedView", "HostedBrowser"].includes(screen)) return hosted + "/" + screen;
  const name = /^Core\/Tests\/XenonCoreTests\/(\w+)\.swift$/.exec(path)?.[1];
  return hostedTests.has(name) || isSession(name) ? name : /^UITests\/(\w+UITests)\.swift$/.exec(path)?.[1];
}

export function testOwner(name) {
  if (name.startsWith(hosted + "/")) return name;
  if (hostedTests.has(name)) return hosted + "/" + hostedTests.get(name);
  return isSession(name) ? session : ui + "/" + name;
}

const converterInput = path => path.startsWith("Core/AdblockFFI/") || path === "rust-toolchain.toml";
export const packageInput = path => converterInput(path) || path.startsWith("Core/") || path === "Package.swift" || path === "Package.resolved" || path.startsWith("patches/");

// Inputs to the disposable bundle, icon and development feature builds.
export const bundleInput = path => path.startsWith("XenonApp/Resources/") || path === "project.yml" ||
  path.startsWith("Core/Sources/Features/") ||
  /^Config\/(?:.*\.xcconfig|Feature(?:Releases|s)\.json)$/.test(path) ||
  ["scripts/xcodegen.cjs", "scripts/pinned-releases.cjs", "scripts/lib/cli.mjs", "scripts/lib/features.mjs",
    "scripts/lib/filter-lists.mjs", "scripts/lib/retire.mjs", "scripts/feature-products.test.mjs", "Package.swift"].includes(path) ||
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
  localOwners, members = new Map(),
} = {}) {
  // Collect Duo candidates per path. A layout edit must not promote an unrelated profile edit in the same queue batch.
  const duoCandidates = new Set();
  const chosen = new Set();
  const phoneMethods = new Set();
  const checks = new Set(paths.filter(path =>
    ["scripts/check-responsiveness.mjs", "scripts/third-party.test.mjs", "scripts/app-icon-bitmaps.test.mjs", "scripts/feature-products.test.mjs"].includes(path)));
  let native = false, fallback;
  for (const entry of select(routes, paths).paths) {
    if (!entry.suites.includes("ios")) continue;
    const path = scriptCaller(entry.path) ?? entry.path;
    const include = (set, ids) => {
      for (const id of ids) {
        set.add(id);
        if (localOwners && id.split("/").length < 3) {
          if (!localOwners.has(id)) localOwners.set(id, new Set());
          localOwners.get(id).add(entry.path);
        }
      }
    };
    const add = ids => include(chosen, ids);
    const onPhone = ids => include(phoneMethods, ids);
    // The short rail supplies its own phone-sized window on the hosted runner.
    const compactLayout = () => {
      add(groups.shortRail);
      onPhone(release ? phoneSmoke : phoneOnly);
    };
    if (checks.has(path)) continue;
    // Suite infrastructure normally selects no simulator tests. Explicit owners cover runtime-sensitive journeys.
    if (entry.rule !== null && !Object.hasOwn(fileOwners, path) && (path.startsWith(".github/") ||
        [".node-version", "package.json", "XenonApp/AGENTS.md"].includes(path))) continue;
    native = true;
    // The generated project still needs a build. Its inputs select their own tests.
    if (path === "Xenon.xcodeproj/project.pbxproj") continue;
    // Every surface can draw this artwork, so the smoke tests below still run.
    if (path.startsWith("XenonApp/Resources/Assets.xcassets/")) add(groups.artwork);
    // The manifest also bundles other packages, so it keeps the smoke tests too.
    if (path === "scripts/third-party.json") add(groups.filters);
    if (path === "patches/darkreader.patch") add(groups.darkPages);
    add(integrations[/^Extensions\/(\w+)\.swift$/.exec(path)?.[1]] ?? []);
    const { feature, ids } = featureOwner(path);
    const member = members.get(path);
    if (member) {
      add(member.ids);
      // A split extension keeps its original protections even after the file move has landed.
      for (const original of member.features) {
        if (original === feature) continue;
        add((owners[original] ?? core[original]).filter(id => protectedTest(id) || folding.has(id)));
      }
    }
    if (!release && (ids || member)) {
      for (const owner of new Set([feature, ...(member?.features ?? [])])) {
        if (phoneOwners.has(owner)) compactLayout();
        for (const id of duoOwners[owner] ?? []) duoCandidates.add(id);
      }
    }
    const suite = /^Core\/Tests\/XenonCoreTests\/(\w+)\.swift$/.exec(path)?.[1];
    if (converterInput(path)) {
      add(groups.filters);
    } else if (Object.hasOwn(fileOwners, path)) {
      add(fileOwners[path]);
    } else if (ids) {
      const candidates = member && !member.unknown ? ids.filter(id => protectedTest(id) || folding.has(id)) : ids;
      add(candidates.flatMap(id => {
        if (!id.startsWith(ui + "/")) return id;
        const keep = method => protectedTest(method) || folding.has(method) || !unaffected(entry.path, method, candidates);
        const expanded = localOwners && ownerMethods(id);
        if (!Array.isArray(expanded)) return keep(id) ? id : [];
        const kept = expanded.filter(keep);
        return kept.length === expanded.length ? id : kept;
      }));
      if (release) {
        if (releasePhoneOwners.has(feature)) compactLayout();
        if (["Browser/BrowserWebView", "UI/BrowserChrome", "BrowserLayout", "PageTools"].includes(feature)) onPhone(groups.webFields);
      }
    } else if (path.startsWith("HostedTests/")) {
      const name = testSuite(path);
      add(name ? methods.get(path) ?? [testOwner(name)] : hostedSmoke);
    } else if (path.startsWith("UITests/")) {
      const name = /^UITests\/(\w+UITests)\.swift$/.exec(path)?.[1];
      const ids = methods.get(path);
      if (!ids && (!name || name === "BrowserUITests")) {
        add(uiSmoke);
        if (release) onPhone(groups.address);
        continue;
      }
      for (const id of ids ?? [ui + "/" + name]) {
        if (!phoneOnly.includes(id)) add([id]);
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
      if (release) compactLayout();
    }
  }
  if (release) for (const id of groups.releasePhoneJourneys) if (chosen.has(id)) phoneMethods.add(id);
  const result = { native, pad: compact(chosen), handset: compact(phoneMethods) };
  if (paths.some(packageInput)) result.swift = true;
  if (fallback) result.fallback = fallback;
  if (native) checks.delete("scripts/check-responsiveness.mjs");
  // Classify deleted scripts above so they never fall back to native smoke tests.
  const runnable = [...checks].filter(existsSync);
  if (runnable.length) result.checks = runnable;
  return release ? assignDuo(withFailed(result, failed), folding) : assignDuo(result, folding, [...duoCandidates]);
}

// Only split an incidental app owner when the existing recordings actually rule out a method.
// Direct edits and uncertain fixtures retain their own independent selectors.
function ownerMethods(id, partition = false) {
  const suite = /^XenonUITests\/(\w+)$/.exec(id)?.[1];
  if (!suite) return id;
  const file = "UITests/" + suite + ".swift";
  if (!existsSync(file)) return id;
  const source = readFileSync(file, "utf8");
  const names = [...testMembers(source).methods.keys()].filter(name => name.startsWith("test"));
  if ((!partition && source.includes("XCTSkip")) || !names.length || names.length !== methodCounts(ui).get(suite)
      || names.length !== source.match(/\bfunc\s+test\w*\s*\(/g)?.length) return id;
  return names.map(name => id + "/" + name);
}

// A queue entry always builds once. Reuse the second build for both phones and spare iPad
// work. Compare the balanced plan with one more build only for a long critical path.
export function queueShards(selected, { slots = [], capacity = slots.length }) {
  const { pad, handset, duo } = selected;
  const split = pad.length > 0 && handset.length > 0;
  const primary = pad.filter(id => !matches(id, ui));
  const expanded = [];
  const items = pad.filter(id => matches(id, ui)).flatMap(id => {
    const methods = ownerMethods(id, true);
    if (Array.isArray(methods)) expanded.push(id);
    return methods;
  }).map(id => ({ id, cost: estimate([id]).seconds })).sort((a, b) => b.cost - a.cost);
  // Package tests run with a shared-path SwiftPM cache (~25s); bundle takes ~30s.
  // Budget one second each for size and responsiveness.
  const fixed = estimate(primary).seconds + 2 + (selected.package ? 25 : 0) + (selected.bundle ? 30 : 0);
  const phones = estimate(handset).seconds + estimate(duo).seconds;
  function balance(extra) {
    const shards = { 0: { pad: [...primary], handset: split ? [] : handset, duo: split ? [] : duo } };
    const loads = [fixed + (split ? 0 : phones)];
    if (split) {
      shards.handset = { pad: [], handset, duo };
      loads.push(phones);
    }
    if (extra) {
      shards.overflow = { pad: [], handset: [], duo: [] };
      loads.push(0);
    }
    const workers = Object.values(shards);
    for (const { id, cost } of items) {
      const next = loads.indexOf(Math.min(...loads));
      workers[next].pad.push(id);
      loads[next] += cost;
    }
    return { shards, seconds: Math.max(...loads) };
  }
  let plan = balance(false);
  // A cached GetMac build takes ~2 minutes, so add a free overflow runner once the critical
  // path exceeds 8 minutes and the extra runner shaves at least 2 minutes off it.
  if (plan.seconds > 480 && capacity > Object.keys(plan.shards).length) {
    const wider = balance(true);
    if (plan.seconds - wider.seconds >= 120 && wider.shards.overflow.pad.length) plan = wider;
  }
  const { shards } = plan;
  // No partition needed. Preserve the original selectors and their class skip semantics.
  if (!split && !shards.overflow) {
    shards[0].pad = pad;
    expanded.length = 0;
  }
  const order = [...new Set([...slots, 4, 5])];
  const include = Object.keys(shards).map((key, i) => ({ shard: key === "0" ? 0 : key, slot: order[i] }));
  return { matrix: { include }, shards, expanded };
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
  if (testOwner(name).startsWith(hosted + "/")) {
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
export async function changedPlan(from, failed = [], localOwners) {
  const git = gitIn(process.cwd());
  const base = from ?? git(["merge-base", "origin/main", "HEAD"]).trim();
  const paths = [
    git(["diff", "--no-renames", "--name-only", "-z", base, "--"]),
    from ? "" : git(["ls-files", "--others", "--exclude-standard", "-z"]),
  ].join("").split("\0").filter(Boolean);
  const { methods, options } = changedTestMethods(paths, git, base);
  options.localOwners = localOwners;
  const changed = paths.map(testPath);
  // Only a checkout and the merge queue leave tests out. Main still runs everything after them, but nothing runs after
  // a release.
  if (from && process.env.GITHUB_EVENT_NAME !== "merge_group") return plan(changed, methods, { ...options, release: true, failed });
  return affectedPlan(changed, methods, options, git, base, () => recordedMaps(git));
}

function testPath(path) {
  const root = /^(?:UI|Hosted)Tests\//.exec(path)?.[0];
  return root && !existsSync(path) ? root : path;
}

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

function memberOwners(paths, git, base) {
  const members = new Map();
  for (const path of paths) {
    if (!/^(XenonApp|Core\/Sources)\/.*\.swift$/.test(path)) continue;
    try {
      const edits = changedContracts(path, git, base, contracts);
      if (edits.ids.length) members.set(path, edits);
    } catch {
      // Unknown syntax or unreadable history keeps the entire file owner.
    }
  }
  return members;
}

async function affectedPlan(changed, methods, options, git, base, recordings, previous) {
  const { folding } = options;
  const members = memberOwners(changed, git, base);
  // Only request recordings for UI tests that can be narrowed. Never substitute a
  // representative for a lone test explicitly owned by a different feature.
  const optional = new Map(), pinned = new Map();
  const eligible = (path, id) => !pinned.get(path).has(id) &&
    !previous?.pad.some(parent => matches(id, parent) || matches(parent, id));
  let needsMaps = false;
  const listed = plan(changed, methods, { ...options, members, unaffected(path, id, ids) {
    if (!optional.has(path)) {
      const complete = journeys.filter(group => group.all.every(test => ids.includes(test)));
      optional.set(path, new Set(complete.flatMap(group => group.all)));
      pinned.set(path, new Set(complete.flatMap(group => group.keep)));
    }
    if (eligible(path, id)) needsMaps = true;
    return false;
  } });
  const maps = needsMaps ? await recordings() : [];
  const evidence = coverage(maps, git, base);
  if (needsMaps) options.localOwners?.clear();
  const selection = !needsMaps ? listed : plan(changed, methods, { ...options, members, unaffected(path, id) {
    if (!eligible(path, id)) return false;
    const result = evidence.compare(path, id);
    // An actual gap on an executable edit outweighs the representative policy. When
    // there is no recording at all, ownership alone decides the initial journey set.
    return result === "pruned" || (optional.get(path).has(id) && (result === "startup" || result === "no-record"));
  } });
  // Shared launch, navigation, storage and privacy journeys exercise both changes on the combined binary.
  if (previous) selection.pad = compact(new Set([...selection.pad, ...groups.shared]));
  const listedPad = options.localOwners ? listed.pad.flatMap(id => selection.pad.includes(id) ? id : ownerMethods(id)) : listed.pad;
  const left = listedPad.filter(id => !selection.pad.includes(id));
  if (left.length && maps.length) {
    console.log("Left out " + left.length + " UI tests after ownership and coverage checks. main recorded them at " +
      [...new Set(maps.map(({ commit }) => commit.slice(0, 8)))].join(", ") + ":\n  " + left.join("\n  "));
  }
  if (process.env.QUEUE_MODE) console.log(evidence.summary());
  else if (needsMaps) console.warn(evidence.summary());
  return { ...selection, pruning: evidence.pruning };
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

const devices = ["pad", "handset", "duo"];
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
    const { pad, handset, duo, pruning } = await affectedPlan(inputs.map(testPath), methods, options, git, base, () => maps ??= recordedMaps(git), previous);
    // Xcode 27.3 runs the entire iPad assignment. No tests need a second runtime or exclusions.
    return { pad, handset, duo, pad273: [], skipPad: [], pruning, package: inputs.some(packageInput), bundle: inputs.some(bundleInput) };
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
  const remaining = failed.filter(({ id }) => {
    const [target, suite, method] = id.replace(/\(.*/, "").split("/");
    return sources(target).some(text => new RegExp(`\\b${RegExp.escape(suite)}\\b`).test(text) && text.includes(`func ${method}(`));
  });
  const add = (ids, onPhone) => compact(new Set([...ids, ...remaining.filter(({ phone }) => phone === onPhone).map(({ id }) => id)]));
  return { ...selection, pad: add(selection.pad, false), handset: add(selection.handset, true) };
}
