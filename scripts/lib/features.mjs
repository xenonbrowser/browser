// XcodeGen and the CI router use the same registry. Product inspection deliberately
// knows nothing about the build variant, release plan or expected outcome.
import { execFileSync } from "node:child_process";
import { hash } from "node:crypto";
import { appendFileSync, existsSync, globSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { isDeepStrictEqual } from "node:util";
import { git, SEMVER_RE, SHA_RE } from "./cli.mjs";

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

function declarations(entries) {
  const features = indexed(entries, "feature");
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
    if (feature.config !== undefined) {
      requireValue(text(feature.config) && /^[A-Za-z0-9_-]+\.xcconfig$/u.test(feature.config), id + " invalid Dev config");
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

// Existing permanent switches.
const existing = new Set(["XENON_DEV", "XENON_WIDGET", "XENON_PREVIEW_FEEDBACK", "XENON_PREVIEW_HIGHLIGHTS"]);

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
  // The router runs before dependency installation. Count explicit package resources from the spec.
  const spec = existsSync("project.yml") ? readFileSync("project.yml", "utf8") : "";
  const packages = [...spec.matchAll(/^\s*- path: (node_modules\/\S+)$/gmu)]
    .map(([, path]) => path.split("/").at(-1));
  for (const feature of features.values()) {
    const cancelled = feature.resolution?.outcome === "cancelled";
    if (feature.resolution && !cancelled) continue;
    if (feature.config && !cancelled) requireValue(existsSync(join("Config", feature.config)), feature.id + " missing Dev config");
    for (const file of feature.files) {
      const matches = globSync(["XenonApp/**/" + file, "Extensions/**/" + file]);
      matches.push(...packages.filter(name => name === file));
      if (file.endsWith(".xcassets") && !cancelled) {
        const names = globSync(matches.map(path => path + "/**/*.imageset"))
          .map(path => path.split("/").at(-1).replace(/\.imageset$/u, ""));
        requireValue(names.length && names.every(name => feature.proof.some(probe =>
          probe.path === "Assets.car" && probe.contains === name)), feature.id + " missing compiled catalog proof");
      }
      requireValue(matches.length === (cancelled ? 0 : 1), feature.id + " unexpected build input count for " + file);
    }
  }
}

const decisionsPath = "Config/FeatureReleases.json";

function plan(readJSON) {
  const features = declarations(readJSON(registry));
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
    if (old?.hold) requireValue(isDeepStrictEqual(old.hold, decision.hold), id + " cannot drop or edit an owner hold");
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

function planAt(ref) {
  return plan(path => JSON.parse(git(["show", ref + ":" + path])));
}

// Keep past owner decisions even after a later review replaces a deferral.
function reviewedPlan(ref) {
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
  transition(previous, current, approvals, base);
  for (const [id, { feature: { activation, resolution } }] of current) {
    if (resolution?.outcome !== "activated" || previous.get(id)?.feature.resolution) continue;
    const note = "changelog.d/" + activation + ".json";
    requireValue(!git(["ls-tree", "--name-only", base, "--", note]) &&
      read(note).entries?.some(entry => text(entry.summary)), id + " needs a new release note");
  }
}

export function buildFeatures({ generate = false, base } = {}) {
  const current = plan(read);
  const features = new Map(), pending = new Map();
  for (const [id, { feature }] of current) {
    features.set(id, feature);
    if (!feature.resolution) pending.set(flag(id), feature);
  }
  checkSources(pending, features);
  if (base) checkHistory(current, base);
  const conditions = [...pending.keys()].sort();
  const dev = "// Generated by pnpm xcodegen generate from " + registry + "\n" +
    ["XENON_PENDING_CONDITIONS =", ...conditions].join(" ") + "\nXENON_EXCLUDED_FILES =\n" +
    "SWIFT_ACTIVE_COMPILATION_CONDITIONS = $(inherited) $(XENON_PENDING_CONDITIONS)\n" +
    conditions.map(key => pending.get(key).config).filter(Boolean).map(file => '#include "' + file + '"\n').join("");
  if (generate) writeFileSync(generated, dev);
  else requireValue(readFileSync(generated, "utf8") === dev, "Run pnpm xcodegen generate");
  const files = [...pending.values()].flatMap(feature => feature.files).sort();
  return files.length ? { XENON_EXCLUDED_FILES: files.join(" "), EXCLUDED_SOURCE_FILE_NAMES: "$(inherited) $(XENON_EXCLUDED_FILES)" } : {};
}

// SwiftPM has no xcconfig input. Only explicit test runs opt into pending package code.
export function swiftTestFlags() {
  const config = readFileSync(new URL("../../" + generated, import.meta.url), "utf8");
  return (config.match(/\bXENON_FEATURE_\w+/gu) ?? []).flatMap(flag => ["-Xswiftc", "-D" + flag]);
}

// Reconcile the two immutable trees. A candidate cannot forget a gate by
// predating its declaration, nor authorize itself with an older decision.
export function releaseFeatures(dispatch, { sha, version, variant }, summary) {
  requireValue(SHA_RE.test(dispatch) && SHA_RE.test(sha) && SEMVER_RE.test(version) && ["", "internal"].includes(variant),
    "Expected full dispatch and selected SHAs, marketing version and TestFlight variant");
  git(["merge-base", "--is-ancestor", sha, dispatch]);
  const { frozen } = reviewedPlan(dispatch);
  const selected = git(["ls-tree", "--name-only", sha, "--", registry, decisionsPath]) ? planAt(sha) : new Map();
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
        details.push("approved from " + review);
        if (compareVersions(version, review) < 0) problems.push(label + "activation approved from " + review);
      }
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
        const assets = path === "Assets.car" ? JSON.parse(execFileSync("xcrun", ["assetutil", "--info", join(app, path)],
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
  const copied = feature.files.filter(file => !file.endsWith(".xcassets"));
  return [...feature.proof, ...copied.map(file => ({ file }))];
}

export function checkObservations(features, observed, dev = false) {
  for (const [index, { feature, decision }] of features.entries()) {
    const row = observed[index];
    const expected = dev ? feature.resolution?.outcome !== "cancelled" : decision.decision === "include";
    const probes = productProbes(feature);
    const label = feature.id + " " + feature.activation + " expected " + (expected ? "include" : "exclude");
    if (row.id !== feature.id || row.observations.length !== probes.length) throw new Error(label + ": missing probes");
    for (const [i, probe] of probes.entries()) {
      const seen = row.observations[i];
      const valid = probe.file
        ? seen.file === probe.file && Array.isArray(seen.matches) && seen.matches.length === Number(expected) &&
          seen.matches.every(path => path.split("/").at(-1) === probe.file)
        : seen.path === probe.path && seen.contains === probe.contains && /^[a-f0-9]{64}$/u.test(seen.sha256);
      if (!valid || seen.present !== expected) {
        throw new Error(label + " in " + (probe.path ?? probe.file) + (probe.contains ? " (" + probe.contains + ")" : "") + ". Check the build.");
      }
    }
  }
}

if (import.meta.main) {
  const [mode, input, sha, version, channel] = process.argv.slice(2);
  if (mode === "check") buildFeatures({ base: input });
  else if (mode === "swift-flags") console.log(swiftTestFlags().join(" "));
  else if (mode === "inspect" && input) {
    const variant = sha;
    const observed = inspect(input);
    if (variant !== undefined) {
      requireValue(["dev", "distribution"].includes(variant), "Expected dev or distribution");
      const features = [...plan(read).values()];
      requireValue(features.length, "No registered features to verify");
      checkObservations(features, observed, variant === "dev");
    }
    console.log(JSON.stringify(observed, null, 2));
  } else if (mode === "release" && ["internal", "release"].includes(channel)) {
    const features = releaseFeatures(input, { sha, version, variant: channel === "internal" ? channel : "" });
    if (!features.length) console.log("No registered features for " + version + " " + channel + " " + sha);
  } else throw new Error("Use check [base], inspect <app> [dev|distribution] or release <dispatch SHA> <selected SHA> <version> <internal|release>");
}
