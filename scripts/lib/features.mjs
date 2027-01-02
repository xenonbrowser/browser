// XcodeGen and the CI router use the same registry. Product inspection deliberately
// knows nothing about the build variant, release plan or expected outcome.
import { execFileSync } from "node:child_process";
import { hash } from "node:crypto";
import { appendFileSync, existsSync, globSync, lstatSync, mkdirSync, readFileSync, readdirSync, rmSync, unlinkSync, writeFileSync } from "node:fs";
import { basename, dirname, join, resolve } from "node:path";
import { isDeepStrictEqual, parseArgs } from "node:util";
import { git, SEMVER_RE, SHA_RE } from "./cli.mjs";

export const registry = "Config/Features.json";
export const pipelineManifest = ".github/feature-flags.json";
const generated = "Config/DevFeatures.xcconfig";
export const flag = id => "XENON_FEATURE_" + id;
const pageFlag = id => "XENON_HIGHLIGHT_" + id.replaceAll("-", "_").toUpperCase();
const ticket = value => typeof value === "string" && /^XEN-[1-9]\d*$/u.test(value);
const text = value => typeof value === "string" && value.trim().length > 0;
const read = path => JSON.parse(readFileSync(path, "utf8"));

function requireValue(condition, message) {
  if (!condition) throw new Error(message);
}

function indexed(entries, name) {
  requireValue(Array.isArray(entries), "Expected an array of " + name + " records");
  const result = new Map();
  for (const entry of entries) {
    requireValue(typeof entry.id === "string" && /^[A-Z][A-Z0-9_]*$/u.test(entry.id), "Invalid " + name + " id");
    requireValue(!result.has(entry.id), "duplicate " + name + " " + entry.id);
    result.set(entry.id, entry);
  }
  return result;
}

function declarations(entries) {
  const features = indexed(entries, "feature");
  const tickets = new Set(), files = new Set(), probes = new Set(), pages = new Set();
  for (const feature of features.values()) {
    const { id, kind, reason, owner, activation, prerequisites, proof, resolution } = feature;
    requireValue(Object.keys(feature).every(key => ["id", "name", "kind", "reason", "owner", "activation",
      "prerequisites", "config", "files", "proof", "resolution", "root", "extensions", "highlights"].includes(key)),
      id + " unsupported feature field");
    requireValue(feature.root !== undefined || feature.extensions === undefined, id + " extensions require an owned root");
    requireValue(kind === "inseparable-multi-pr", id + " must be an inseparable multi-PR feature");
    requireValue(text(reason), id + " needs a reason");
    for (const [field, key] of Object.entries({ owner, activation })) {
      requireValue(ticket(key) && !tickets.has(key), id + " missing or duplicate " + field);
      tickets.add(key);
    }
    requireValue(Array.isArray(prerequisites) && prerequisites.length && prerequisites.every(ticket) &&
      new Set([owner, activation, ...prerequisites]).size === prerequisites.length + 2, id + " needs distinct prerequisites");
    if (resolution !== undefined) {
      requireValue(["activated", "cancelled"].includes(resolution?.outcome) &&
        text(resolution.approval) && text(resolution.evidence), id + " needs an outcome, owner approval and evidence");
      if (resolution.retirement !== undefined) {
        const { revision, cleanup, digest } = resolution.retirement ?? {};
        requireValue(resolution.outcome === "activated" && Number.isSafeInteger(revision) && revision > 0 &&
          ticket(cleanup) && /^[a-f0-9]{64}$/u.test(digest), id + " invalid Store retirement evidence");
      }
    }
    if (feature.config !== undefined) {
      requireValue(text(feature.config) && /^[A-Za-z0-9_-]+\.xcconfig$/u.test(feature.config), id + " invalid Dev config");
    }
    requireValue(Array.isArray(feature.files), id + " needs a files array");
    for (const file of feature.files) {
      requireValue(text(file) && /^[\w-]+[\w.-]*$/u.test(file) && !files.has(file.toLowerCase()), id + " invalid or duplicate file " + file);
      files.add(file.toLowerCase());
    }
    requireValue(Array.isArray(proof) && proof.length, id + " needs product proof");
    const { highlights = [] } = feature;
    requireValue(Array.isArray(highlights), id + " needs a highlight list");
    const owned = new Set();
    for (const page of highlights) {
      requireValue(typeof page?.id === "string" && /^[a-zA-Z0-9_-]{1,100}$/u.test(page.id) && !pages.has(pageFlag(page.id)) &&
        Object.keys(page).every(key => ["id", "files", "approval", "internal", "distribution"].includes(key)) &&
        (page.approval === undefined || text(page.approval)) &&
        proof.some(p => p.highlight === page.id && (p.path === "Xenon" || p.path === "Contents/MacOS/Xenon")), id + " invalid or duplicate highlight");
      pages.add(pageFlag(page.id));
      for (const audience of ["internal", "distribution"]) {
        const first = page[audience];
        if (first === undefined) continue;
        requireValue(resolution?.outcome === "activated" && text(page.approval) && text(first?.version) && SEMVER_RE.test(first.version) &&
          typeof first.number === "string" && /^[1-9]\d{0,14}$/u.test(first.number) && Object.keys(first).length === 2,
          id + " needs page approval and first eligible version and build for " + audience);
      }
      requireValue(Array.isArray(page.files ?? []), id + " invalid highlight files");
      for (const file of page.files ?? []) {
        requireValue((feature.root || feature.files.includes(file)) && !owned.has(file), id + " invalid highlight file " + file);
        owned.add(file);
      }
    }
    for (const { path, contains, highlight } of proof) {
      requireValue(highlight === undefined || highlights.some(page => page.id === highlight), id + " unknown highlight proof");
      requireValue(text(path) && path.split("/").every(part => /^[\w-]+[\w.-]*$/u.test(part)) && text(contains),
        id + " invalid proof path or bytes");
      const key = JSON.stringify([path, contains]);
      requireValue(!probes.has(key), id + " duplicate product proof");
      probes.add(key);
    }
    if (feature.root !== undefined) validateTree(feature);
    requireValue(proof.some(p => !p.highlight && (p.path === "Xenon" || p.path === "Contents/MacOS/Xenon")), id + " needs executable proof");
  }
  return features;
}

// The owned trees are outside both the synchronized app folder and SwiftPM's
// automatic source discovery. Only these explicit build inputs enter a target.
const trees = "Core/Sources/Features";
export const mirrors = "Core/Sources/XenonCore/GeneratedFeatures";
export const json = value => JSON.stringify(value, null, 2) + "\n";

function extensionTargets() {
  const spec = readFileSync("project.yml", "utf8");
  if (spec.trimStart().startsWith("{")) {
    return Object.entries(JSON.parse(spec).targets).filter(([, target]) => target.type === "app-extension").map(([name]) => name);
  }
  return [...spec.matchAll(/^  (\w+):\n    templates: \[BrowserExtension(?:, [\w, ]+)?\]$/gmu)].map(match => match[1]);
}

function validateTree(feature) {
  const { id, root, name, extensions = [], config, proof } = feature;
  requireValue(root === trees + "/" + id, id + " invalid or overlapping feature root");
  requireValue(text(name) && name === name.trim() && !/[\r\n]/u.test(name), id + " needs a name");
  requireValue(config === undefined || config === id + ".xcconfig", id + " needs its own Dev config");
  requireValue(Array.isArray(extensions) && new Set(extensions).size === extensions.length, id + " invalid extensions");
  for (const target of extensions) {
    requireValue(typeof target === "string" && /^\w+$/u.test(target) && proof.some(probe =>
      probe.path.endsWith("/" + target + ".appex/" + target) ||
      probe.path.endsWith("/" + target + ".appex/Contents/MacOS/" + target)), id + " needs extension proof for " + target);
  }
}

// Validate each path component before traversing it, including catalog contents.
function children(path) {
  requireValue(lstatSync(path).isDirectory(), "Expected a directory, not a link: " + path);
  return readdirSync(path, { withFileTypes: true }).sort((a, b) => a.name < b.name ? -1 : 1).filter(entry => {
    if (entry.name === ".DS_Store" || entry.name === ".gitkeep") return false;
    requireValue((entry.isFile() || entry.isDirectory()) && /^[\w-]+[\w.-]*$/u.test(entry.name),
      "Unsupported feature input " + path + "/" + entry.name);
    return true;
  });
}

function catalogNames(path) {
  const names = [];
  for (const entry of children(path)) {
    if (!entry.isDirectory()) continue;
    // actool replaces the Small renditions with the alternate's real name.
    const asset = /^(.*)(?:\.(?:imageset|colorset|dataset)|Small\.appiconset)$/u.exec(entry.name);
    requireValue(asset || !entry.name.includes("."), "Unsupported catalog input " + entry.name);
    if (asset) names.push(asset[1]);
    names.push(...catalogNames(join(path, entry.name)));
  }
  return names;
}

// Permanent settings use the same restricted substitutions as their Dev overrides.
function substitutions(feature) {
  const { id } = feature;
  const setting = new RegExp("^(XENON_" + id + "_[A-Z0-9_]+)\\s*=\\s*(.*)$");
  const config = feature.config ? readFileSync(join("Config", feature.config), "utf8") : "";
  const settings = {};
  for (const line of config.split("\n").map(line => line.trim())) {
    if (!line || line.startsWith("//")) continue;
    const match = setting.exec(line);
    requireValue(match && !["XENON_EXCLUDED_FILES", "XENON_PENDING_CONDITIONS"].includes(match[1]) &&
      !line.endsWith("\\"), id + " unsupported Dev override: " + line);
    if (feature.resolution?.retirement) {
      requireValue(!match[2].includes("//") && !/["\\]/u.test(match[2]) && !(match[1] in settings),
        id + " simplify this setting manually before retirement: " + line);
      settings[match[1]] = match[2];
    }
  }
  return settings;
}

function treeInputs(features, generate) {
  const targets = {}, core = new Map(), exclusions = new Map();
  const roots = new Set([...features.values()].filter(f => f.root && !f.resolution).map(f => f.root));
  if (existsSync(trees)) {
    for (const entry of children(trees)) requireValue(roots.has(join(trees, entry.name)), "Unowned feature root " + entry.name);
  }
  const settings = {};
  for (const feature of features.values()) {
    if (!feature.resolution?.retirement) continue;
    if (!feature.root) continue;
    for (const [key, value] of Object.entries(substitutions(feature))) {
      requireValue(!(key in settings), "Conflicting promoted setting " + key);
      settings[key] = value;
    }
    for (const target of feature.extensions ?? []) {
      const path = "Extensions/" + target + "/" + feature.id;
      if (existsSync(path)) (targets[target] ??= { sources: [] }).sources.push({ path });
    }
  }
  if (!roots.size) return { targets, core, exclusions, settings };
  const used = new Set(globSync(["XenonApp/**/*", "Extensions/**/*", "Core/Sources/XenonCore/**/*.swift",
    "Core/Tests/**/*.swift", "HostedTests/**/*.swift", "UITests/**/*.swift"])
    .filter(path => !path.startsWith(mirrors + "/")).map(path => basename(path).toLowerCase()));
  let changed = false;
  for (const feature of features.values()) {
    const { root, id, extensions = [], resolution } = feature;
    if (!root || resolution) continue;
    substitutions(feature);
    const files = [], excluded = [];
    exclusions.set(id, excluded);
    function walk(path, target, resources = false) {
      for (const entry of children(path)) {
        const file = join(path, entry.name);
        const catalog = entry.name.endsWith(".xcassets");
        if (entry.isDirectory() && !catalog && !entry.name.includes(".")) {
          walk(file, target, resources);
          continue;
        }
        if (resources) {
          const icon = entry.name.endsWith(".icon");
          requireValue(catalog || icon ? entry.isDirectory() : entry.isFile() && /\.(?:txt|json|png|jpe?g|heic|pdf|html|js|css|svg)$/u.test(file),
            "Unsupported feature resource " + file);
          if (catalog) {
            const names = catalogNames(file);
            requireValue(names.length && names.every(name => feature.proof.some(probe =>
              basename(probe.path) === "Assets.car" && probe.contains === name && probe.highlight === filePage(feature, entry.name))), id + " missing compiled catalog proof");
          }
          if (icon) {
            const name = basename(file, ".icon");
            requireValue(children(file).some(input => input.name === "icon.json") &&
              ["Info.plist", "Assets.car"].every(product => feature.proof.some(probe =>
                probe.path === product && probe.contains === name)), id + " missing alternate icon proof");
          }
          files.push(entry.name);
        } else {
          requireValue(entry.isFile() && file.endsWith(".swift"), "Unsupported feature source " + file);
          if (target === "XenonCore") {
            const source = readFileSync(file, "utf8");
            const output = id + "_" + entry.name;
            requireValue(!used.has(output.toLowerCase()), "Duplicate package source " + file);
            used.add(output.toLowerCase());
            core.set(output, "#if " + flag(id) + '\n#sourceLocation(file: "' + file + '", line: 1)\n' + source + "\n#endif\n");
            continue;
          }
        }
        // EXCLUDED_SOURCE_FILE_NAMES is project-wide and matches basenames.
        const key = entry.name.toLowerCase();
        requireValue(!used.has(key), "Duplicate feature input " + file);
        used.add(key);
        excluded.push(entry.name);
        (targets[target] ??= { sources: [] }).sources.push({ path: file, buildPhase: resources ? "resources" : "sources" });
      }
    }
    const dirs = children(root).map(entry => entry.name);
    requireValue(dirs.every(dir => ["App", "Core", "Resources", "Extensions"].includes(dir)), id + " unknown input directory");
    walk(root + "/App", "Xenon");
    walk(root + "/Core", "XenonCore");
    walk(root + "/Resources", "Xenon", true);
    if (extensions.length || dirs.includes("Extensions")) {
      const declared = children(root + "/Extensions").map(entry => entry.name);
      requireValue(isDeepStrictEqual(declared, [...extensions].sort()), id + " undeclared or missing extension");
      for (const target of extensions) {
        requireValue(extensionTargets().includes(target), "Unknown extension " + target);
        walk(root + "/Extensions/" + target, target);
      }
    }
    for (const page of feature.highlights ?? []) {
      requireValue((page.files ?? []).every(file => files.includes(file)), id + " missing highlight resource");
    }
    if (!isDeepStrictEqual(files.sort(), feature.files)) {
      requireValue(generate, id + " resources changed. Run pnpm xcodegen generate");
      feature.files = files;
      changed = true;
    }
  }
  if (changed) declarations([...features.values()]);
  return { targets, core, exclusions, changed, settings };
}

// SwiftPM does not inherit project exclusions. Give it one guarded source per
// original so imports, file-private scope and compiler locations stay local.
function generateCore(core) {
  if (core.size) mkdirSync(mirrors, { recursive: true });
  if (!existsSync(mirrors)) return;
  for (const entry of children(mirrors)) {
    const path = join(mirrors, entry.name);
    requireValue(entry.isFile() && readFileSync(path, "utf8").startsWith("#if XENON_FEATURE_"), "Unexpected file " + path);
    if (!core.has(entry.name)) unlinkSync(path);
  }
  for (const [name, contents] of core) {
    const path = join(mirrors, name);
    if (!existsSync(path) || readFileSync(path, "utf8") !== contents) writeFileSync(path, contents);
  }
}

// Existing permanent switches.
const existing = new Set(["XENON_DEV", "XENON_WIDGET", "XENON_PREVIEW_FEEDBACK", "XENON_PREVIEW_HIGHLIGHTS"]);

// Shared code becomes permanent as soon as any one of its features ships.
// Keep validation and retirement on exactly the same positive-only grammar.
export function featureGuard(code) {
  const match = /^\s*#if\s+(XENON_FEATURE_\w+(?:\s*\|\|\s*XENON_FEATURE_\w+)*|XENON_HIGHLIGHT_\w+)\s*$/u.exec(code);
  return match ? match[1].split(/\s*\|\|\s*/u) : [];
}

function checkSources(pending, features, requireConnections) {
  const seen = new Set();
  const paths = globSync(["XenonApp/**/*.swift", "Extensions/**/*.swift", "Core/Sources/**/*.swift",
    "Core/Tests/**/*.swift", "HostedTests/**/*.swift", "UITests/**/*.swift",
    "Config/**/*.xcconfig", "Package.swift", "project.yml", "Xenon.xcodeproj/project.pbxproj"]);
  for (const path of paths) {
    if (path === generated || path.startsWith(mirrors + "/")) continue;
    for (const line of readFileSync(path, "utf8").split("\n")) {
      const code = line.split("//", 1)[0];
      const swiftGuard = /^\s*#(?:if|elseif)\b/u.test(code);
      const tokens = swiftGuard ? /\bXENON_\w+/gu : /XENON_(?:FEATURE|HIGHLIGHT)_\w*/gu;
      for (const [condition] of code.matchAll(tokens)) {
        if (existing.has(condition)) continue;
        requireValue(path.endsWith(".swift") && path !== "Package.swift" && featureGuard(code).includes(condition) && pending.has(condition),
          path + ": unregistered or misplaced " + condition);
        if (/^(XenonApp|Extensions|Core\/Sources\/XenonCore)\//u.test(path)) seen.add(condition);
      }
    }
  }
  for (const condition of pending.keys()) {
    // A scaffold can generate locally. CI still requires a real shared entry point.
    requireValue(seen.has(condition) || (!requireConnections && pending.get(condition).root), "orphan condition " + condition);
  }
  // The router runs before dependency installation. Count explicit package resources from the spec.
  const spec = existsSync("project.yml") ? readFileSync("project.yml", "utf8") : "";
  const packages = [...spec.matchAll(/^\s*- path: (node_modules\/\S+)$/gmu)]
    .map(([, path]) => path.split("/").at(-1));
  for (const feature of features.values()) {
    const cancelled = feature.resolution?.outcome === "cancelled";
    if (feature.resolution && !cancelled) continue;
    if (feature.config && !cancelled) requireValue(existsSync(join("Config", feature.config)), feature.id + " missing Dev config");
    if (feature.root && !cancelled) continue;
    for (const file of feature.files) {
      const matches = globSync(["XenonApp/**/" + file, "Extensions/**/" + file]);
      matches.push(...packages.filter(name => name === file));
      if (file.endsWith(".xcassets") && !cancelled) {
        const names = globSync(matches.map(path => path + "/**/*.imageset"))
          .map(path => path.split("/").at(-1).replace(/\.imageset$/u, ""));
        requireValue(names.length && names.every(name => feature.proof.some(probe =>
          probe.path === "Assets.car" && probe.contains === name && probe.highlight === filePage(feature, file))), feature.id + " missing compiled catalog proof");
      }
      requireValue(matches.length === (cancelled ? 0 : 1), feature.id + " unexpected build input count for " + file);
    }
  }
}

export const decisionsPath = "Config/FeatureReleases.json";

function plan(readJSON, pipeline = false) {
  const features = declarations(readJSON(registry));
  // The checkout declares build inputs. Only a reserved snapshot can turn on
  // a pending feature. Keep legacy inputs readable for pre-enrollment commits.
  if (pipeline) {
    return new Map([...features].map(([id, feature]) => {
      const activated = feature.resolution?.outcome === "activated";
      return [id, { feature, decision: { id, decision: activated ? "include" : "exclude", completed: [] } }];
    }));
  }
  const decisions = indexed(readJSON(decisionsPath), "release decision");
  const result = new Map();
  for (const [id, feature] of features) {
    const { activation, prerequisites, resolution } = feature;
    const decision = decisions.get(id);
    const label = id + " (" + feature.owner + ", " + activation + ") ";
    const included = resolution?.outcome === "activated";
    requireValue(decision?.decision === (included ? "include" : "exclude") &&
      ((!included && decision.review === undefined) || (text(decision.review) && SEMVER_RE.test(decision.review))),
      label + "needs a matching release decision and an approved version for activation");
    const { completed, approval, deferral, review, hold } = decision;
    requireValue(Object.keys(decision).every(key => ["id", "decision", "review", "completed", "approval", "deferral", "hold"].includes(key)),
      label + "unknown release decision field. Check version and variant scope.");
    requireValue(Array.isArray(completed) && new Set(completed).size === completed.length &&
      completed.every(key => prerequisites.includes(key)), label + "record completed prerequisites");
    requireValue(approval === resolution?.approval && (!included || completed.length === prerequisites.length),
      label + "requires completed prerequisites and matching owner approval");
    if (hold !== undefined) {
      requireValue(!resolution && deferral === undefined && hold?.activation === activation &&
        text(hold.approval) && text(hold.reason) &&
        Object.keys(hold).every(key => ["activation", "approval", "reason", "excludeNextAfter"].includes(key)) &&
        (hold.excludeNextAfter === undefined || (text(hold.excludeNextAfter) && SEMVER_RE.test(hold.excludeNextAfter))),
        label + "needs an explicit owner hold for this activation");
    }
    if (deferral !== undefined) {
      requireValue(!resolution && review && deferral?.activation === activation && deferral.review === review &&
        Array.isArray(deferral.completed) && deferral.completed.every(key => completed.includes(key)) &&
        text(deferral.approval) && text(deferral.reason),
        label + "needs a scoped owner deferral for this review and prerequisite set");
    }
    result.set(id, { feature, decision });
    decisions.delete(id);
  }
  requireValue(!decisions.size, "orphan release decision " + [...decisions.keys()].join(", "));
  return result;
}

// The original Sync declaration omitted one blocker. Permit only this reviewed
// addition, keeping the earlier declaration and receipts readable as written.
function syncMigration(before, { feature, decision }) {
  return feature.id === "SYNC" && feature.owner === "XEN-770" && feature.activation === "XEN-767" &&
    isDeepStrictEqual(before.feature.prerequisites, ["XEN-89", "XEN-765"]) &&
    isDeepStrictEqual(before.decision, { id: "SYNC", decision: "exclude", review: "1.10.0", completed: ["XEN-765"] }) &&
    isDeepStrictEqual(feature, { ...before.feature, reason: feature.reason, prerequisites: ["XEN-89", "XEN-765", "XEN-781"] }) &&
    decision.hold?.excludeNextAfter === "1.9.1" && !decision.review &&
    isDeepStrictEqual(decision.completed, before.decision.completed);
}

const compareVersions = (a, b) => a.localeCompare(b, "en", { numeric: true });

function transition(previous, current, approvals, base) {
  for (const [id, before] of previous) {
    const after = current.get(id);
    requireValue(after && after.feature.owner === before.feature.owner && after.feature.activation === before.feature.activation &&
      (isDeepStrictEqual(after.feature.prerequisites, before.feature.prerequisites) || syncMigration(before, after)) &&
      before.decision.completed.every(key => after.decision.completed.includes(key)) &&
      (!before.feature.resolution || isDeepStrictEqual(before, after)), id + " lost its identity or resolution history");
  }
  for (const [id, { feature, decision }] of current) {
    const before = previous.get(id);
    if (before?.feature.resolution) continue;
    if (!before) {
      requireValue(!feature.resolution && !decision.deferral && decision.completed.length < feature.prerequisites.length,
        id + " must be registered with unfinished prerequisites before resolution or deferral");
    }
    for (const page of before?.feature.highlights ?? []) {
      const next = feature.highlights?.find(item => item.id === page.id);
      requireValue(next && ["internal", "distribution"].every(audience =>
        !page[audience] || isDeepStrictEqual(page[audience], next[audience])),
        id + " lost a permanent highlight ID or first introduction");
    }
    if (feature.resolution) {
      requireValue(!approvals.has(feature.resolution.approval), id + " needs separate resolution approval");
      requireValue(isDeepStrictEqual(before.feature.proof, feature.proof) && isDeepStrictEqual(before.feature.files, feature.files),
        id + " must retain its product proof during resolution");
      const boundary = before.decision.hold?.excludeNextAfter;
      if (boundary && decision.decision === "include") {
        // Only a shipped stable release on the pre-activation branch counts.
        const excluded = git(["tag", "--merged", base, "--list", "v*"]).split("\n").map(tag => tag.slice(1))
          .filter(version => SEMVER_RE.test(version) && compareVersions(version, boundary) > 0).sort(compareVersions)[0];
        requireValue(excluded && compareVersions(decision.review, excluded) > 0,
          id + " requires a later activation after the excluded release following " + boundary);
      }
      approvals.add(feature.resolution.approval);
      continue;
    }
    const old = before?.decision;
    // Once Pipeline decides what ships, its hold is the only one a feature needs. This one can go, not change.
    if (old?.hold) requireValue(isDeepStrictEqual(old.hold, decision.hold) ||
      (!decision.hold && git(["ls-tree", "--name-only", base, "--", pipelineManifest])), id + " cannot drop or edit an owner hold");
    if (decision.hold && !old?.hold) {
      requireValue(!decision.review || decision.review === old?.review, id + " cannot set a review version with a hold");
      requireValue(!approvals.has(decision.hold.approval), id + " needs separate hold approval");
      approvals.add(decision.hold.approval);
    } else if (old && (decision.review !== old.review || !isDeepStrictEqual(decision.deferral, old.deferral))) {
      // A legacy deferral records the snapshot at issue, not a renewal requirement.
      requireValue(decision.deferral && isDeepStrictEqual(decision.deferral.completed, decision.completed) &&
        !approvals.has(decision.deferral.approval),
        id + " " + feature.activation + " requires a fresh owner deferral to change the review");
      approvals.add(decision.deferral.approval);
    }
  }
}

function pipelineOnly(ref) {
  return git(["ls-tree", "--name-only", ref, "--", pipelineManifest, decisionsPath]) === pipelineManifest;
}

function checkoutPlan() {
  return plan(read, existsSync(pipelineManifest) && !existsSync(decisionsPath));
}

export function planAt(ref) {
  return plan(path => JSON.parse(git(["show", ref + ":" + path])), pipelineOnly(ref));
}

// Keep past owner decisions even after a later review replaces a deferral.
function reviewedPlan(ref) {
  if (pipelineOnly(ref)) return { frozen: planAt(ref), approvals: new Set() };
  const approvals = new Set();
  const commits = git(["log", "--first-parent", "--reverse", "--format=%H", ref, "--", registry, decisionsPath]);
  let frozen = new Map();
  requireValue(commits, "Missing feature registry. Check both Config files and fetch full history.");
  for (const commit of commits.split("\n").filter(Boolean)) {
    const next = planAt(commit);
    transition(frozen, next, approvals, commit + "^");
    frozen = next;
  }
  return { frozen, approvals };
}

function checkHistory(current, base) {
  const { frozen: previous, approvals } = git(["ls-tree", "--name-only", base, "--", registry])
    ? reviewedPlan(base) : { frozen: new Map(), approvals: new Set() };
  if (existsSync(pipelineManifest) && !existsSync(decisionsPath)) {
    for (const [id, { feature }] of previous) {
      const next = current.get(id)?.feature;
      requireValue(next && next.activation === feature.activation && (!feature.resolution || isDeepStrictEqual(next, feature)),
        id + " lost its identity or resolution history");
    }
    for (const [id, { feature }] of current) {
      requireValue(previous.has(id) || !feature.resolution, id + " cannot start as retired");
    }
  } else {
    requireValue(!pipelineOnly(base), "Pipeline owns feature decisions");
    transition(previous, current, approvals, base);
  }
  for (const [id, { feature: { activation, resolution } }] of current) {
    if (resolution?.outcome !== "activated" || previous.get(id)?.feature.resolution) continue;
    const before = previous.get(id);
    const enrolled = before && git(["ls-tree", "--name-only", base, "--", pipelineManifest]);
    if (resolution.retirement || enrolled) {
      const retained = { ...current.get(id).feature };
      delete retained.resolution;
      if (retained.highlights) retained.highlights = retained.highlights.map(({ internal, distribution, ...page }) => page);
      requireValue(isDeepStrictEqual(before?.feature, retained) &&
        enrolled && existsSync(pipelineManifest) && resolution.retirement,
        id + " needs an eligible Pipeline retirement");
      continue;
    }
    const note = "changelog.d/" + activation + ".json";
    requireValue(!git(["ls-tree", "--name-only", base, "--", note]) &&
      read(note).entries?.some(entry => text(entry.summary)), id + " needs a new release note");
  }
}

function descriptor({ id, name, reason, owner, activation, prerequisites, resolution }) {
  return { id, name: name ?? id[0] + id.slice(1).toLowerCase(), reason, owner, activation, prerequisites,
    ...(resolution && { resolution: resolution.outcome }) };
}

// Pipeline imports declarations only. The presence of this reviewed projection
// opts the dispatch tree into the authenticated build contract.
export function manifest(rows) {
  return { version: 1, features: [...rows].filter(({ feature }) => !feature.resolution).map(({ feature }) => {
    const { id, name, reason, owner, activation, prerequisites } = descriptor(feature);
    return { id: id.toLowerCase(), name, rationale: reason, owner, activationTicket: activation, prerequisites };
  }) };
}

export function buildDeclarations(dispatch, sha) {
  const expected = manifest(planAt(dispatch).values());
  for (const ref of new Set([dispatch, sha])) {
    requireValue(git(["ls-tree", "--name-only", ref, "--", pipelineManifest]) &&
      isDeepStrictEqual(JSON.parse(git(["show", ref + ":" + pipelineManifest])), expected),
      "Missing or stale Pipeline declarations at " + ref);
  }
  return expected.features.map(row => row.id).sort();
}

function createFeature(args) {
  const multiple = { type: "string", multiple: true };
  const { positionals, values } = parseArgs({ args, allowPositionals: true, options: {
    reason: { type: "string" }, owner: { type: "string" }, activation: { type: "string" },
    prerequisite: multiple, proof: multiple, extension: multiple, "dry-run": { type: "boolean" },
  } });
  requireValue(positionals.length === 2, 'Use create ID "Name" --reason ... --owner ... --activation ... --prerequisite ... --proof path=value');
  const [id, name] = positionals;
  const root = trees + "/" + id;
  const extensions = (values.extension ?? []).sort();
  const feature = { id, name, kind: "inseparable-multi-pr", reason: values.reason, owner: values.owner,
    activation: values.activation, prerequisites: values.prerequisite, root, extensions, config: id + ".xcconfig", files: [],
    proof: (values.proof ?? []).map(value => {
      const at = value.indexOf("=");
      requireValue(at > 0, "Expected --proof path=value");
      return { path: value.slice(0, at), contains: value.slice(at + 1) };
    }) };
  const entries = [...read(registry), feature];
  const decisions = existsSync(decisionsPath) && [...read(decisionsPath), { id, decision: "exclude", completed: [] }];
  plan(path => path === registry ? entries : decisions, !decisions && existsSync(pipelineManifest));
  for (const target of extensions) requireValue(extensionTargets().includes(target), "Unknown extension " + target);
  const config = join("Config", feature.config);
  const tests = "Core/Tests/XenonCoreTests/" + id + "Tests.swift";
  for (const path of [root, config, tests]) {
    requireValue(!lstatSync(path, { throwIfNoEntry: false }), "Already exists: " + path);
  }
  const parent = lstatSync(trees, { throwIfNoEntry: false });
  requireValue(!parent || parent.isDirectory(), "Invalid feature directory " + trees);
  if (!values["dry-run"]) {
    const originals = new Map([registry, ...(decisions ? [decisionsPath] : []), generated,
      ...(existsSync(pipelineManifest) ? [pipelineManifest] : [])].map(path => [path, readFileSync(path)]));
    const created = [];
    try {
      mkdirSync(trees, { recursive: true });
      mkdirSync(root);
      created.push(root);
      for (const dir of ["App", "Core", "Resources", ...extensions.map(target => "Extensions/" + target)]) {
        mkdirSync(join(root, dir), { recursive: true });
        writeFileSync(join(root, dir, ".gitkeep"), "");
      }
      mkdirSync(dirname(tests), { recursive: true });
      writeFileSync(tests, "#if " + flag(id) + "\nimport Testing\n@testable import XenonCore\n\n" +
        "@Suite struct " + id + "Tests {\n    // Add the first behavior test before connecting the shared entry point.\n}\n#endif\n", { flag: "wx" });
      created.push(tests);
      writeFileSync(config, "// Dev-only XENON_" + id + "_ values for shared plist substitutions.\n", { flag: "wx" });
      created.push(config);
      writeFileSync(registry, json(entries));
      if (decisions) writeFileSync(decisionsPath, json(decisions));
      execFileSync(process.execPath, ["scripts/xcodegen.cjs", "generate"], { stdio: ["ignore", "inherit", "inherit"] });
    } catch (error) {
      for (const [path, contents] of originals) writeFileSync(path, contents);
      for (const path of created) rmSync(path, { recursive: true, force: true });
      throw error;
    }
  }
  console.log(json(descriptor(feature)).trimEnd());
}

function selection(features, ids) {
  const selected = new Set(ids);
  requireValue(selected.size === ids.length, "Duplicate feature selection");
  for (const id of selected) requireValue(features.has(id) && !features.get(id).resolution, "Unknown or resolved feature " + id);
  return selected;
}

function filePage(feature, file) {
  return feature.highlights?.find(page => page.files?.includes(file))?.id;
}

// Only a confirmed publication consumes an introduction. Project the private
// history down to build identities for the exact approved pages in this edition.
export function firstHighlights(snapshot, entries, publications) {
  const internal = snapshot.variant === "internalOnly";
  const first = [];
  for (const { featureId, sourceId, highlights = [] } of entries) {
    if (!snapshot.included.includes(featureId)) continue;
    for (const id of highlights) {
      const rows = publications.filter(p => (internal ? p.channel === "internal" : ["beta", "store"].includes(p.channel)) &&
        p.delta.some(n => n.featureId === featureId && n.sourceId === sourceId && n.highlights?.includes(id)));
      if (rows.length) {
        const [{ version, number }] = rows.sort((a, b) =>
          a.version.localeCompare(b.version, "en", { numeric: true }) || Number(a.number) - Number(b.number));
        first.push({ featureId, id, version, number });
      }
    }
  }
  return first;
}

// A reservation pins both the reviewed registry and the variant. Never infer a
// launch from the feature's current availability, a tag or the age of its code.
function introductions(feature, snapshot, edition, dev = false) {
  const id = feature.id.toLowerCase();
  if (!dev && !snapshot?.included.includes(id) && feature.resolution?.outcome !== "activated") return [];
  if (!dev && snapshot && feature.highlights?.length) {
    requireValue(["internalOnly", "distribution"].includes(snapshot.variant) && SEMVER_RE.test(snapshot.version) &&
      typeof snapshot.number === "string" && /^[1-9]\d{0,14}$/u.test(snapshot.number), "Invalid highlight snapshot");
  }
  const audience = dev ? "dev" : snapshot?.variant === "internalOnly" ? "internal" : "distribution";
  return (feature.highlights ?? []).flatMap(page => {
    const first = dev ? { version: "0", number: "0" } : feature.resolution ? page[audience] :
      edition?.highlights?.find(row => row.featureId === id && row.id === page.id);
    if (!dev) {
      if (!snapshot || !page.approval || !first) return [];
      requireValue(text(first.version) && SEMVER_RE.test(first.version) && typeof first.number === "string" &&
        /^[1-9]\d{0,14}$/u.test(first.number), "Invalid highlight introduction");
      const order = compareVersions(snapshot.version, first.version);
      if (order < 0 || (!order && Number(snapshot.number) < Number(first.number))) return [];
    }
    return [{ id: page.id, record: [audience, id, page.id, first.version, first.number].join(":") }];
  });
}

export function highlightSetting(features) {
  return (features ?? []).flatMap(row => row.highlights ?? []).map(page => page.record).join(" ");
}

const reportContainer = "iCloud.dev.kil.xenon";
const cloudFeatures = ["report_sync", "stats_sync"];
const cloudIdentifiers = "com.apple.developer.icloud-container-identifiers";
const cloudEnvironment = "com.apple.developer.icloud-container-environment";
const cloudServices = "com.apple.developer.icloud-services";
const browserEntitlement = "com.apple.developer.web-browser";
const signingKeys = ["application-identifier", "com.apple.developer.team-identifier", "beta-reports-active",
  "keychain-access-groups", "get-task-allow"];

export function usesPrivateCloud(ids) {
  return cloudFeatures.some(id => ids?.includes(id));
}

export function writeCloudEntitlements(source, output, environment) {
  const base = JSON.parse(execFileSync("plutil", ["-convert", "json", "-o", "-", source]));
  execFileSync("plutil", ["-convert", "xml1", "-o", output, "-"], {
    input: JSON.stringify({ ...base, [cloudIdentifiers]: ["$(XENON_REPORT_SYNC_CONTAINER)"],
      [cloudEnvironment]: environment, [cloudServices]: ["CloudKit"] }),
  });
}

// A target is signed with its entitlements file and the keys that signing adds, nothing else.
function checkEntitlements(name, signed, file) {
  const expected = JSON.parse(JSON.stringify(file).replaceAll("$(APP_IDENTIFIER_SUFFIX)", "")
    .replaceAll("$(XENON_REPORT_SYNC_CONTAINER)", reportContainer));
  const added = key => !(key in expected) && signingKeys.includes(key) && (key !== "get-task-allow" || signed[key] === false);
  const wrong = Object.keys({ ...expected, ...signed }).find(key => !added(key) && !isDeepStrictEqual(signed[key], expected[key]));
  requireValue(!wrong, name + " is signed with the wrong entitlement: " + wrong);
}

// `files` are the archive checkout's entitlements files, so a wrong one would match its own signature. Check what
// distribution needs separately, and iCloud against the snapshot.
export function checkReportSigning(snapshot, { container, signed, extensions, files, profile }) {
  checkEntitlements("Xenon.app", signed, files.app);
  for (const extension of extensions) checkEntitlements(extension.name, extension.signed, files.extension);
  requireValue(signed[browserEntitlement] === true, "Missing app entitlement: " + browserEntitlement);
  requireValue(signed["aps-environment"] === "production", "Wrong app entitlement: aps-environment");
  const cloudKey = entitlements => Object.keys(entitlements).find(key => key.startsWith("com.apple.developer.icloud-"));
  for (const { signed: entitlements } of extensions) {
    const key = browserEntitlement in entitlements ? browserEntitlement : cloudKey(entitlements);
    requireValue(!key, "Unexpected extension entitlement: " + key);
  }
  if (!usesPrivateCloud(snapshot?.included)) {
    requireValue(!container && !cloudKey(signed), "Unexpected CloudKit app entitlement or container");
    return;
  }
  const expected = [reportContainer];
  requireValue(container === reportContainer && isDeepStrictEqual(signed[cloudIdentifiers], expected) &&
    signed[cloudEnvironment] === "Production" && isDeepStrictEqual(signed[cloudServices], ["CloudKit"]),
    "Wrong CloudKit app signing");
  requireValue(isDeepStrictEqual(profile[cloudIdentifiers], expected) &&
    profile[cloudEnvironment]?.includes("Production") &&
    (profile[cloudServices] === "*" || profile[cloudServices]?.includes("CloudKit")) &&
    profile[browserEntitlement] === true, "Wrong CloudKit provisioning profile");
}

function override(features, exclusions, selected, { dev = false, snapshot, edition } = {}) {
  const active = [...selected].sort().map(id => features.get(id));
  const pages = [...features.values()].filter(feature => feature.resolution?.outcome !== "cancelled")
    .flatMap(feature => introductions(feature, snapshot, edition, dev));
  const enabled = new Set(pages.map(page => page.id));
  const files = [...features.values()].flatMap(feature => {
    if (feature.resolution?.outcome === "cancelled") return [];
    if (!feature.resolution && !selected.has(feature.id)) return exclusions.get(feature.id) ?? feature.files;
    return (feature.highlights ?? []).flatMap(page => enabled.has(page.id) ? [] : page.files ?? []);
  }).sort();
  const config = "// Generated by pnpm xcodegen generate from " + registry + "\n" +
    ["XENON_PENDING_CONDITIONS =", ...active.map(feature => flag(feature.id)), ...pages.map(page => pageFlag(page.id))].join(" ") + "\n" +
    (pages.length ? "XENON_HIGHLIGHTS = " + pages.map(page => page.record).join(" ") + "\n" : "") +
    ["XENON_EXCLUDED_FILES =", ...files].join(" ") + "\n" +
    (snapshot && usesPrivateCloud(snapshot.included) ? "XENON_REPORT_SYNC_CONTAINER = " + reportContainer + "\n" : "") +
    "SWIFT_ACTIVE_COMPILATION_CONDITIONS = $(inherited) $(XENON_PENDING_CONDITIONS)\n" +
    active.map(feature => feature.config).filter(Boolean).map(file =>
      '#include "' + (dev ? file : resolve("Config", file)) + '"\n').join("");
  return { config, files };
}

export function buildFeatures({ generate = false, base, ids, snapshot, edition } = {}) {
  const current = checkoutPlan();
  const features = new Map(), pending = new Map();
  for (const [id, { feature }] of current) {
    features.set(id, feature);
    if (!feature.resolution) pending.set(flag(id), feature);
    if (feature.resolution?.outcome !== "cancelled") {
      for (const page of feature.highlights ?? []) pending.set(pageFlag(page.id), feature);
    }
  }
  const { targets, exclusions, core, changed, settings } = treeInputs(features, generate);
  checkSources(pending, features, Boolean(base));
  if (base) checkHistory(current, base);
  if (existsSync(pipelineManifest)) {
    const catalog = manifest(current.values());
    if (generate) writeFileSync(pipelineManifest, json(catalog));
    else requireValue(isDeepStrictEqual(read(pipelineManifest), catalog), "Refresh Pipeline declarations with pnpm xcodegen generate");
  }
  const active = new Set([...features.values()].filter(f => !f.resolution).map(f => f.id));
  const dev = override(features, exclusions, active, { dev: true }).config;
  // Internal archives skip XcodeGen. SwiftPM still needs the guarded sources from the selected checkout.
  if (generate || snapshot) generateCore(core);
  if (generate) {
    if (changed) writeFileSync(registry, json([...features.values()]));
    writeFileSync(generated, dev);
  } else requireValue(readFileSync(generated, "utf8") === dev, "Run pnpm xcodegen generate");
  const selected = snapshot ? snapshot.included.map(id => id.toUpperCase()) : ids ?? [];
  const { files, config } = override(features, exclusions, selection(features, selected), { snapshot, edition });
  if (files.length) Object.assign(settings, { XENON_EXCLUDED_FILES: files.join(" "), EXCLUDED_SOURCE_FILE_NAMES: "$(inherited) $(XENON_EXCLUDED_FILES)" });
  // Existing in-place features can own an xcconfig with conditional linker
  // settings. Keep it intact when the feature becomes permanent.
  const permanent = [...features.values()].filter(f => !f.root && f.resolution?.retirement && f.config);
  requireValue(permanent.length <= 1, "Combine permanent project settings before retirement");
  const path = permanent.length ? "Config/" + permanent[0].config : undefined;
  return { settings, targets, config, configFiles: path && { Debug: path, Release: path } };
}

// SwiftPM has no xcconfig input. Only explicit test runs opt into pending package code.
export function swiftTestFlags(ids = []) {
  const config = ids.length ? buildFeatures({ ids }).config : readFileSync(new URL("../../" + generated, import.meta.url), "utf8");
  const conditions = config.match(/^XENON_PENDING_CONDITIONS =.*$/mu)?.[0] ?? "";
  return (conditions.match(/\bXENON_(?:FEATURE|HIGHLIGHT)_\w+/gu) ?? []).flatMap(flag => ["-Xswiftc", "-D" + flag]);
}

// Reconcile the two immutable trees. A candidate cannot forget a gate by
// predating its declaration, nor authorize itself with an older decision.
export function releaseFeatures(dispatch, { sha, version, variant }, summary, snapshot) {
  requireValue(SHA_RE.test(dispatch) && SHA_RE.test(sha) && SEMVER_RE.test(version) && ["", "internal"].includes(variant),
    "Expected full dispatch and selected SHAs, marketing version and TestFlight variant");
  git(["merge-base", "--is-ancestor", sha, dispatch]);
  const { frozen } = reviewedPlan(dispatch);
  const selected = git(["ls-tree", "--name-only", sha, "--", registry, decisionsPath]) ? planAt(sha) : new Map();
  if (snapshot) {
    const ids = manifest(frozen.values()).features.map(row => row.id).sort();
    requireValue(isDeepStrictEqual(ids, snapshot.declared) && Array.isArray(snapshot.flags) &&
      isDeepStrictEqual(ids, snapshot.flags.map(row => row.id).sort()) && Array.isArray(snapshot.included) &&
      new Set(snapshot.included).size === snapshot.included.length && snapshot.included.every(id => ids.includes(id)),
      "Pipeline declarations differ from the reviewed registry");
    for (const row of snapshot.flags) {
      const id = row.id.toUpperCase();
      const entry = frozen.get(id);
      const enabled = snapshot.included.includes(row.id);
      const allowed = row.availability === "distribution" || (variant === "internal" && row.availability === "internal");
      requireValue(["dev", "internal", "distribution"].includes(row.availability) &&
        enabled === row.included && enabled === (allowed && !row.hold) &&
        !(enabled && (entry.decision.hold || entry.decision.deferral)), id + " conflicts with the frozen audience or owner hold");
      if (enabled) entry.decision = { ...entry.decision, decision: "include" };
    }
  }
  const target = version + " " + (variant || "release") + " " + sha;
  const lines = [], problems = [];
  for (const [id, { feature, decision }] of frozen) {
    const { owner, activation, resolution, prerequisites, reason } = feature;
    const { completed, review } = decision;
    const hold = decision.hold ?? decision.deferral;
    const pending = prerequisites.filter(key => !completed.includes(key));
    const label = target + " " + id + " (" + owner + ", " + activation + ") ";
    const details = [decision.decision];
    if (resolution) {
      details.push(resolution.outcome + " by " + resolution.approval);
      if (resolution.outcome === "activated") {
        if (review) details.push("approved from " + review);
        if (review && compareVersions(version, review) < 0) problems.push(label + "activation approved from " + review);
      }
    } else if (snapshot) {
      // Where the flag is set in Pipeline decides. Open tickets are shown and stop nothing.
      const row = snapshot.flags.find(item => item.id === id.toLowerCase());
      details.push("Pipeline revision " + snapshot.revision, hold?.reason ?? (row.hold ? "owner hold" : row.availability));
    } else if (pipelineOnly(dispatch)) {
      problems.push(label + "Pipeline snapshot required");
    } else {
      if (pending.length) details.push("pending " + pending.join(", "));
      if (hold) details.push("owner hold by " + hold.approval + " — " + hold.reason);
      else if (pending.length) details.push(reason);
      else {
        details.push("awaiting owner decision");
        problems.push(label + "all prerequisites complete. An owner decision is required to activate or withhold.");
      }
    }
    if (!isDeepStrictEqual(selected.get(id)?.feature, feature) ||
      (resolution && !isDeepStrictEqual(selected.get(id)?.decision, decision))) {
      problems.push(label + "selected commit lacks the reviewed declaration or activation. Check the pinned SHA.");
    }
    selected.delete(id);
    lines.push(label + details.join(" — "));
  }
  if (selected.size) problems.push("Untracked selected features: " + [...selected.keys()].join(", "));
  for (const line of lines) console.log(line);
  if (summary && (lines.length || problems.length)) {
    const report = [...lines, ...problems.map(problem => "BLOCKED " + problem)];
    appendFileSync(summary, "### TestFlight features\n\n" + report.map(line => "    " + line.replace(/\s+/gu, " ")).join("\n") + "\n");
  }
  requireValue(!problems.length, problems.join("\n"));
  return [...frozen.values()];
}

export function withHighlights(features, snapshot, edition) {
  return features.map(row => {
    const highlights = introductions(row.feature, snapshot, edition);
    return highlights.length ? { ...row, highlights } : row;
  });
}

// A missing executable is an error, never evidence of exclusion. Keep individual
// observations so a partial leak cannot be reported as either included or absent.
export function inspect(app, features = declarations(read(registry)).values()) {
  const products = new Map();
  const paths = globSync("**/*", { cwd: app });
  return [...features].map(feature => {
    const observations = productProbes(feature).map(({ path, contains, file }) => {
      if (file) {
        const matches = paths.filter(path => path.split("/").at(-1) === file).sort();
        return { file, matches, present: matches.length > 0 };
      }
      if (!products.has(path)) {
        const bytes = readFileSync(join(app, path));
        const assets = basename(path) === "Assets.car" ? JSON.parse(execFileSync("xcrun", ["assetutil", "--info", join(app, path)],
          { encoding: "utf8", maxBuffer: 32 << 20 })) : undefined;
        products.set(path, { bytes, assets, sha256: hash("sha256", bytes) });
      }
      const { bytes, assets, sha256 } = products.get(path);
      const present = assets ? assets.some(asset => asset.Name === contains) : bytes.includes(contains);
      return { path, sha256, contains, present };
    });
    return { id: feature.id, observations };
  });
}

// Catalogs are separate build inputs but actool merges their images into Assets.car.
// Keep each logical asset and the digest of the compiled catalog in the receipt.
function productProbes(feature) {
  const copied = feature.files.filter(file => !/\.(?:xcassets|icon)$/u.test(file));
  return [...feature.proof, ...copied.map(file => ({ file, highlight: filePage(feature, file) }))];
}

export function checkObservations(features, observed, dev = false) {
  for (const [index, { feature, decision, highlights }] of features.entries()) {
    const row = observed[index];
    const expected = decision.decision === "include" || (!feature.resolution && (dev === true || dev instanceof Set && dev.has(feature.id)));
    const probes = productProbes(feature);
    const label = feature.id + " " + feature.activation + " expected " + (expected ? "include" : "exclude");
    if (row.id !== feature.id || row.observations.length !== probes.length) throw new Error(label + ": missing probes");
    for (const [i, probe] of probes.entries()) {
      const seen = row.observations[i];
      const wanted = probe.highlight ? expected && (dev === true || Boolean(highlights?.some(page => page.id === probe.highlight))) : expected;
      const valid = probe.file
        ? seen.file === probe.file && Array.isArray(seen.matches) && seen.matches.length === Number(wanted) &&
          seen.matches.every(path => path.split("/").at(-1) === probe.file)
        : seen.path === probe.path && seen.contains === probe.contains && /^[a-f0-9]{64}$/u.test(seen.sha256);
      if (!valid || seen.present !== wanted) {
        const page = probe.highlight ? " (highlight " + probe.highlight + " expected " + wanted + ")" : "";
        const location = (probe.path ?? probe.file) + (probe.contains ? " (" + probe.contains + ")" : "");
        throw new Error(label + page + " in " + location + ". Check the build.");
      }
    }
  }
}

if (import.meta.main) {
  const [mode, input, sha, version, channel] = process.argv.slice(2);
  if (mode === "create") createFeature(process.argv.slice(3));
  else if (mode === "retire") import("./retire.mjs").then(module => module.retire(process.argv.slice(3))).catch(error => {
    console.error(error.message);
    process.exitCode = 1;
  });
  else if (mode === "pipeline") process.stdout.write(json(manifest(checkoutPlan().values())));
  else if (mode === "catalog") {
    const features = [...checkoutPlan().values()].map(({ feature }) => descriptor(feature));
    console.log(json({ schemaVersion: 1, features }).trimEnd());
  } else if (mode === "select") process.stdout.write(buildFeatures({ ids: process.argv.slice(3) }).config);
  else if (mode === "check") buildFeatures({ base: input });
  else if (mode === "swift-flags") console.log(swiftTestFlags(process.argv.slice(3)).join(" "));
  else if (mode === "inspect" && input) {
    const variant = sha;
    const observed = inspect(input);
    if (variant !== undefined) {
      requireValue(["dev", "distribution", "selected"].includes(variant), "Expected dev, distribution or selected");
      const features = [...checkoutPlan().values()];
      requireValue(features.length, "No registered features to verify");
      const selected = variant === "selected" ? selection(declarations(read(registry)), process.argv.slice(5)) : variant === "dev";
      checkObservations(features, observed, selected);
    }
    console.log(JSON.stringify(observed, null, 2));
  } else if (mode === "release" && ["internal", "release"].includes(channel)) {
    const features = releaseFeatures(input, { sha, version, variant: channel === "internal" ? channel : "" });
    if (!features.length) console.log("No registered features for " + version + " " + channel + " " + sha);
  } else throw new Error('Use create ID "Name" [options], retire ID [--dry-run] [--stdin], catalog, select [IDs], swift-flags [IDs], check [base], ' +
    "inspect <app> [dev|distribution|selected IDs] or release <dispatch SHA> <selected SHA> <version> <internal|release>");
}
