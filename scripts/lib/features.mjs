// XcodeGen and the CI router use the same registry. Product inspection deliberately
// knows nothing about the build variant, release plan or expected outcome.
import { hash } from "node:crypto";
import { globSync, readFileSync, writeFileSync } from "node:fs";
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
      text(decision.review) && SEMVER_RE.test(decision.review), label + "needs a matching release decision and review version");
    const { completed, approval, deferral, review } = decision;
    requireValue(Object.keys(decision).every(key => ["id", "decision", "review", "completed", "approval", "deferral"].includes(key)),
      label + "unknown release decision field. Check version and variant scope.");
    requireValue(Array.isArray(completed) && new Set(completed).size === completed.length &&
      completed.every(key => prerequisites.includes(key)), label + "record completed prerequisites");
    requireValue(approval === resolution?.approval && (!included || completed.length === prerequisites.length),
      label + "requires completed prerequisites and matching owner approval");
    if (deferral !== undefined) {
      requireValue(!resolution && deferral?.activation === activation && deferral.review === review &&
        isDeepStrictEqual(deferral.completed, completed) && text(deferral.approval) && text(deferral.reason),
        label + "needs a scoped owner deferral for this review and prerequisite set");
    }
    result.set(id, { feature, decision });
    decisions.delete(id);
  }
  requireValue(!decisions.size, "orphan release decision " + [...decisions.keys()].join(", "));
  return result;
}

function transition(previous, current, approvals) {
  for (const [id, before] of previous) {
    const after = current.get(id);
    requireValue(after && after.feature.owner === before.feature.owner && after.feature.activation === before.feature.activation &&
      isDeepStrictEqual(after.feature.prerequisites, before.feature.prerequisites) &&
      before.decision.completed.every(key => after.decision.completed.includes(key)) &&
      (!before.feature.resolution || isDeepStrictEqual(before, after)), id + " lost its identity or resolution history");
  }
  for (const [id, { feature, decision }] of current) {
    const before = previous.get(id);
    if (!before) {
      requireValue(!feature.resolution && !decision.deferral && decision.completed.length < feature.prerequisites.length,
        id + " must be registered with unfinished prerequisites before resolution or deferral");
    } else if (feature.resolution) {
      requireValue(!approvals.has(feature.resolution.approval), id + " needs separate resolution approval");
      requireValue(isDeepStrictEqual(before.feature.proof, feature.proof) && isDeepStrictEqual(before.feature.files, feature.files),
        id + " must retain its product proof during resolution");
    } else if (decision.review !== before.decision.review || (decision.deferral &&
      !isDeepStrictEqual(decision.deferral, before.decision.deferral))) {
      requireValue(decision.deferral && decision.deferral.approval !== before.decision.deferral?.approval &&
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
    transition(frozen, next, approvals);
    frozen = next;
  }
  return { frozen, approvals };
}

function checkHistory(current, base) {
  const { frozen: previous, approvals } = git(["ls-tree", "--name-only", base, "--", registry])
    ? reviewedPlan(base) : { frozen: new Map(), approvals: new Set() };
  transition(previous, current, approvals);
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
    ["XENON_PENDING_CONDITIONS =", ...conditions].join(" ") + "\nXENON_EXCLUDED_FILES =\n";
  if (generate) writeFileSync(generated, dev);
  else requireValue(readFileSync(generated, "utf8") === dev, "Run pnpm xcodegen generate");
  const files = [...pending.values()].flatMap(feature => feature.files).sort();
  return files.length ? { XENON_EXCLUDED_FILES: files.join(" "), EXCLUDED_SOURCE_FILE_NAMES: "$(inherited) $(XENON_EXCLUDED_FILES)" } : {};
}

// Reconcile the two immutable trees. A candidate cannot forget a gate by
// predating its declaration, nor authorize itself with an older decision.
export function releaseFeatures(dispatch, { sha, version, variant }) {
  requireValue(SHA_RE.test(dispatch) && SHA_RE.test(sha) && SEMVER_RE.test(version) && ["", "internal"].includes(variant),
    "Expected full dispatch and selected SHAs, marketing version and TestFlight variant");
  git(["merge-base", "--is-ancestor", sha, dispatch]);
  const { frozen } = reviewedPlan(dispatch);
  const selected = git(["ls-tree", "--name-only", sha, "--", registry, decisionsPath]) ? planAt(sha) : new Map();
  const target = version + " " + (variant || "release") + " " + sha;
  for (const [id, { feature, decision }] of frozen) {
    const { owner, activation, resolution, prerequisites, reason } = feature;
    const { completed, deferral, review } = decision;
    const label = target + " " + id + " (" + owner + ", " + activation + ") ";
    const due = version.localeCompare(review, "en", { numeric: true });
    if (!resolution) {
      requireValue(due < 0 && (completed.length < prerequisites.length || deferral),
        label + "exclusion expired at " + review + " or final prerequisite. Activate or record a new owner deferral.");
    } else if (resolution.outcome === "activated") {
      requireValue(due >= 0, label + "activation approved from " + review + ". Review the target.");
    }
    requireValue(isDeepStrictEqual(selected.get(id)?.feature, feature) &&
      (!resolution || isDeepStrictEqual(selected.get(id)?.decision, decision)),
      label + "selected commit lacks the reviewed declaration or activation. Check the pinned SHA.");
    selected.delete(id);
    const why = resolution ? resolution.outcome + " by " + resolution.approval : deferral?.reason ?? reason;
    console.log(label + decision.decision + " — " + why + " (review " + review + ")");
  }
  requireValue(!selected.size, "Untracked selected features: " + [...selected.keys()].join(", "));
  return [...frozen.values()];
}

// A missing executable is an error, never evidence of exclusion. Keep individual
// observations so a partial leak cannot be reported as either included or absent.
export function inspect(app, features = declarations(read(registry)).values()) {
  const products = new Map();
  const paths = globSync("**/*", { cwd: app });
  return [...features].map(({ id, proof, files }) => {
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
  const [mode, input, sha, version, channel] = process.argv.slice(2);
  if (mode === "check") buildFeatures({ base: input });
  else if (mode === "inspect" && input) console.log(JSON.stringify(inspect(input), null, 2));
  else if (mode === "release" && ["internal", "release"].includes(channel)) {
    const features = releaseFeatures(input, { sha, version, variant: channel === "internal" ? channel : "" });
    if (!features.length) console.log("No registered features for " + version + " " + channel + " " + sha);
  } else throw new Error("Use check [base], inspect <app> or release <dispatch SHA> <selected SHA> <version> <internal|release>");
}
