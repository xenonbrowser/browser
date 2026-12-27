// XcodeGen and the CI router use the same registry. Product inspection deliberately
// knows nothing about the build variant, release plan or expected outcome.
import { hash } from "node:crypto";
import { globSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { isDeepStrictEqual } from "node:util";
import { git, SEMVER_RE } from "./cli.mjs";

const registry = "Config/Features.json";
const generated = "Config/DevFeatures.xcconfig";
const flag = id => "XENON_FEATURE_" + id;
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

function declarations() {
  const features = indexed(read(registry), "feature");
  const tickets = new Set(), files = new Set(), probes = new Set();
  for (const feature of features.values()) {
    const { id, kind, reason, owner, activation, prerequisites, proof, resolution } = feature;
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
    }
    requireValue(Array.isArray(feature.files), id + " needs a files array");
    for (const file of feature.files) {
      requireValue(text(file) && /^[\w-]+[\w.-]*$/u.test(file) && !files.has(file.toLowerCase()), id + " invalid or duplicate file " + file);
      files.add(file.toLowerCase());
    }
    requireValue(Array.isArray(proof) && proof.length, id + " needs product proof");
    for (const { path, contains } of proof) {
      requireValue(text(path) && path.split("/").every(part => /^[\w-]+[\w.-]*$/u.test(part)) && text(contains),
        id + " invalid proof path or bytes");
      const key = JSON.stringify([path, contains]);
      requireValue(!probes.has(key), id + " duplicate product proof");
      probes.add(key);
    }
    requireValue(proof.some(p => p.path === "Xenon" || p.path === "Contents/MacOS/Xenon"), id + " needs executable proof");
  }
  return features;
}

// Existing permanent switches and the separately owned Accounts migration.
const existing = new Set(["XENON_DEV", "XENON_WIDGET", "XENON_ACCOUNTS", "XENON_PREVIEW_FEEDBACK", "XENON_PREVIEW_HIGHLIGHTS"]);

function checkSources(pending, features) {
  const seen = new Set();
  const paths = globSync(["XenonApp/**/*.swift", "Extensions/**/*.swift", "Core/Sources/**/*.swift",
    "Core/Tests/**/*.swift", "HostedTests/**/*.swift", "UITests/**/*.swift",
    "Config/**/*.xcconfig", "Package.swift", "project.yml", "Xenon.xcodeproj/project.pbxproj"]);
  for (const path of paths) {
    if (path === generated) continue;
    for (const line of readFileSync(path, "utf8").split("\n")) {
      const code = line.split("//", 1)[0];
      const swiftGuard = /^\s*#(?:if|elseif)\b/u.test(code);
      const tokens = swiftGuard ? /\bXENON_\w+/gu : /XENON_FEATURE_\w*/gu;
      for (const [condition] of code.matchAll(tokens)) {
        if (existing.has(condition)) continue;
        const guard = /^\s*#if\s+(\w+)\s*$/u.exec(code)?.[1];
        requireValue(path.endsWith(".swift") && path !== "Package.swift" && guard === condition && pending.has(condition),
          path + ": unregistered or misplaced " + condition);
        if (/^(XenonApp|Extensions|Core\/Sources)\//u.test(path)) seen.add(condition);
      }
    }
  }
  for (const condition of pending.keys()) {
    requireValue(seen.has(condition), "orphan condition " + condition);
  }
  for (const feature of features.values()) {
    const cancelled = feature.resolution?.outcome === "cancelled";
    if (feature.resolution && !cancelled) continue;
    for (const file of feature.files) {
      const matches = globSync(["XenonApp/**/" + file, "Extensions/**/" + file]);
      requireValue(matches.length === (cancelled ? 0 : 1), feature.id + " unexpected build input count for " + file);
    }
  }
}

function checkHistory(features, base) {
  const previous = git(["ls-tree", "--name-only", base, "--", registry])
    ? indexed(JSON.parse(git(["show", base + ":" + registry])), "feature") : new Map();
  for (const [id, before] of previous) {
    const after = features.get(id);
    requireValue(after && after.owner === before.owner && after.activation === before.activation &&
      (!before.resolution || isDeepStrictEqual(before, after)), id + " lost its identity or resolution history");
  }
  for (const { id, activation, resolution, proof, files } of features.values()) {
    if (!resolution || previous.get(id)?.resolution) continue;
    requireValue(previous.has(id), id + " must be registered before resolution");
    const before = previous.get(id);
    requireValue(isDeepStrictEqual(before.proof, proof) && isDeepStrictEqual(before.files, files),
      id + " must retain its product proof during resolution");
    if (resolution.outcome === "activated") {
      const note = "changelog.d/" + activation + ".json";
      requireValue(!git(["ls-tree", "--name-only", base, "--", note]) &&
        read(note).entries?.some(entry => text(entry.summary)), id + " needs a new release note");
    }
  }
}

export function buildFeatures({ generate = false, base } = {}) {
  const features = declarations();
  const decisions = indexed(read("Config/FeatureReleases.json"), "release decision");
  const pending = new Map();
  for (const [id, feature] of features) {
    const decision = decisions.get(id);
    const expected = feature.resolution?.outcome === "activated" ? "include" : "exclude";
    requireValue(decision?.decision === expected && text(decision.review) && SEMVER_RE.test(decision.review), id + " needs a matching release decision and review version");
    decisions.delete(id);
    if (!feature.resolution) pending.set(flag(id), feature);
  }
  requireValue(!decisions.size, "orphan release decision " + [...decisions.keys()].join(", "));
  checkSources(pending, features);
  if (base) checkHistory(features, base);
  const conditions = [...pending.keys()].sort();
  const dev = "// Generated by pnpm xcodegen generate from " + registry + "\n" +
    ["XENON_PENDING_CONDITIONS =", ...conditions].join(" ") + "\nXENON_EXCLUDED_FILES =\n";
  if (generate) writeFileSync(generated, dev);
  else requireValue(readFileSync(generated, "utf8") === dev, "Run pnpm xcodegen generate");
  const files = [...pending.values()].flatMap(feature => feature.files).sort();
  return files.length ? { XENON_EXCLUDED_FILES: files.join(" "), EXCLUDED_SOURCE_FILE_NAMES: "$(inherited) $(XENON_EXCLUDED_FILES)" } : {};
}

// A missing executable is an error, never evidence of exclusion. Keep individual
// observations so a partial leak cannot be reported as either included or absent.
function inspect(app) {
  const products = new Map();
  const paths = globSync("**/*", { cwd: app });
  return [...declarations().values()].map(({ id, proof, files }) => {
    const observations = proof.map(({ path, contains }) => {
      if (!products.has(path)) {
        const bytes = readFileSync(join(app, path));
        products.set(path, { bytes, sha256: hash("sha256", bytes) });
      }
      const { bytes, sha256 } = products.get(path);
      return { path, sha256, contains, present: bytes.includes(contains) };
    });
    for (const file of files) {
      const matches = paths.filter(path => path.split("/").at(-1) === file).sort();
      observations.push({ file, matches, present: matches.length > 0 });
    }
    return { id, observations };
  });
}

if (import.meta.main) {
  const [mode, input] = process.argv.slice(2);
  if (mode === "check") buildFeatures({ base: input });
  else if (mode === "inspect" && input) console.log(JSON.stringify(inspect(input), null, 2));
  else throw new Error("Use check [base] or inspect <path to Xenon.app>");
}
