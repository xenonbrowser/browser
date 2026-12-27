// Selects the target commit, next-patch marketing version, and TestFlight notes
// for the internal-only TestFlight workflow (.github/workflows/testflight-internal.yml).
// `next-version` prints that marketing version for Xenon Dev archives (Docs/building.md, Xenon Dev).
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { parseArgs } from "node:util";
import ios from "@maudecode/ci/lib/ios.js";
import { latestVersion, parseVersion } from "@maudecode/ci/lib/release.js";
import routes from "../.github/ci-suites.json" with { type: "json" };
import { appleClient, xenonApp } from "./distribution.mjs";
import { git } from "./lib/cli.mjs";
import { pipelineManifest } from "./lib/features.mjs";

export const WHATS_NEW_LIMIT = 4000;

// What an archive is made from: every path that only the app's own suites test, and the files CI has no test for. The
// tooling suite covers the scripts that only run locally or in CI. Tests and checks never reach the archive.
const APP_PATHS = [
  ...routes.rules.filter(({ suites }) => suites.includes("ios") && !suites.includes("tooling")).flatMap(({ paths }) => paths),
  "LICENSE", pipelineManifest,
  "changelog.d/**",
].map((path) => ":(glob)" + path).concat(
  ["UITests/**", "HostedTests/**", "Core/Tests/**", "**/*.test.*", "scripts/check-responsiveness.mjs"]
    .map((path) => ":(exclude,glob)" + path)
);

export function nextPatchVersion(tags) {
  const latestTag = latestVersion(tags.filter((tag) => parseVersion(tag)?.prerelease.length === 0)) ?? null;
  // The first version is 0.1.0.
  const [major, minor, patch] = latestTag ? parseVersion(latestTag).numbers : [0, 1, -1];
  const version = `${major}.${minor}.${patch + 1}`;
  return { latestTag, version, tag: `v${version}` };
}

function truncateToLimit(text, limit) {
  if (text.length <= limit) return text;
  if (limit <= 3) return text.slice(0, Math.max(0, limit));
  const ellipsis = "...";
  const maxBody = limit - ellipsis.length;
  const lines = text.split("\n");
  const kept = [];
  let length = 0;
  for (const line of lines) {
    const addition = kept.length ? line.length + 1 : line.length;
    if (length + addition > maxBody - 1) break;
    kept.push(line);
    length += addition;
  }
  if (kept.length) {
    return `${kept.join("\n").trimEnd()}\n${ellipsis}`;
  }
  return `${text.slice(0, maxBody).trimEnd()}${ellipsis}`;
}

export function formatInternalWhatsNew({ sha, subject = "", notesText = "", limit = WHATS_NEW_LIMIT }) {
  const shortSha = String(sha ?? "").trim().slice(0, 7);
  const header = shortSha ? `Internal build (${shortSha})` : "Internal build";
  const trimmedNotes = String(notesText ?? "").trim();
  if (trimmedNotes) {
    const combined = `${header}\n\n${trimmedNotes}`;
    if (combined.length <= limit) return combined;
    const bodyBudget = limit - header.length - 2;
    if (bodyBudget <= 3) return truncateToLimit(header, limit);
    return `${header}\n\n${truncateToLimit(trimmedNotes, bodyBudget)}`;
  }
  const trimmedSubject = String(subject ?? "").trim();
  if (trimmedSubject) {
    return truncateToLimit(`${header}: ${trimmedSubject}`, limit);
  }
  return truncateToLimit(header, limit);
}

export function evaluateBuildReadiness(builds) {
  const rows = Array.isArray(builds) ? builds : [];
  const valid = rows.find(
    (row) => row?.attributes?.processingState === "VALID" && row?.attributes?.expired !== true
  );
  if (valid) return { ready: true, state: "VALID" };
  if (rows.length === 0) return { ready: false, state: "MISSING" };
  const expired = rows.find((row) => row?.attributes?.expired === true);
  if (expired) return { ready: false, state: "EXPIRED" };
  return { ready: false, state: rows[0]?.attributes?.processingState || "UNKNOWN" };
}

async function checkCompletedBuild({ version, buildNumber }) {
  const api = appleClient();
  return evaluateBuildReadiness(await ios.list(api, "/v1/builds", {
    "filter[app]": await xenonApp(api),
    "filter[preReleaseVersion.version]": version,
    "filter[preReleaseVersion.platform]": "IOS",
    "filter[version]": buildNumber,
    "fields[builds]": "version,processingState,expired",
  }));
}

function isAncestor(ancestor, descendant, cwd) {
  try {
    git(["merge-base", "--is-ancestor", ancestor, descendant], { cwd, stdio: "ignore" });
    return true;
  } catch (err) {
    if (err && typeof err === "object" && err.status === 1) return false;
    throw err;
  }
}

export function selectInternalBuild({ shaInput = "", force = false, cwd = process.cwd() } = {}) {
  const rawTags = git(["tag", "--merged", "HEAD", "--list", "v*"], { cwd });
  const tags = rawTags ? rawTags.split("\n") : [];
  const { latestTag, version, tag } = nextPatchVersion(tags);

  const explicitSha = String(shaInput ?? "").trim();
  let sha;
  let hasChanges = true;
  let reason;

  if (explicitSha) {
    if (!/^[0-9a-f]{4,40}$/iu.test(explicitSha)) throw new Error("Expected a full or short commit SHA");
    sha = git(["rev-parse", "--verify", `${explicitSha}^{commit}`], { cwd });
    if (!isAncestor(sha, "HEAD", cwd)) throw new Error("The selected commit is not on main");
    reason = `Explicit commit ${sha.slice(0, 7)}.`;
  } else if (force) {
    sha = git(["rev-parse", "HEAD"], { cwd });
    reason = "Forced upload of main head.";
  } else {
    sha =
      git(["log", "-n", "1", "--format=%H", "--", ...APP_PATHS], { cwd }) ||
      git(["rev-parse", "HEAD"], { cwd });
    if (latestTag && isAncestor(sha, latestTag, cwd)) {
      hasChanges = false;
      reason = `No shipped app changes since ${latestTag}.`;
    } else {
      reason = latestTag ? `Shipped app changed since ${latestTag}.` : "No prior release tag.";
    }
  }

  const subject = git(["show", "-s", "--format=%s", sha], { cwd });
  return {
    sha,
    shortSha: sha.slice(0, 7),
    subject,
    latestTag: latestTag ?? "",
    version,
    tag,
    hasChanges,
    reason,
  };
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const { values, positionals: [command] } = parseArgs({ allowPositionals: true, options: {
    sha: { type: "string" }, force: { type: "boolean" }, subject: { type: "string" }, "notes-file": { type: "string" },
    version: { type: "string" }, "build-number": { type: "string" },
  } });
  // Printed when run by hand.
  const output = process.env.GITHUB_OUTPUT || "/dev/stdout";

  if (command === "select") {
    const result = selectInternalBuild({
      shaInput: values.sha,
      force: values.force,
    });
    ios.record(output, {
      sha: result.sha,
      "short-sha": result.shortSha,
      subject: result.subject,
      "latest-tag": result.latestTag,
      version: result.version,
      tag: result.tag,
      "has-changes": result.hasChanges,
      reason: result.reason,
    });
  } else if (command === "next-version") {
    // A shallow clone reaches no release tag; refuse rather than stamp the 0.1.0 placeholder.
    const { latestTag, version } = selectInternalBuild();
    if (!latestTag) {
      console.error("No release tag is reachable from HEAD. Fetch full history and tags: git fetch --unshallow --tags");
      process.exit(1);
    }
    process.stdout.write(`${version}\n`);
  } else if (command === "whats-new") {
    const notesFile = values["notes-file"];
    const notesText = notesFile ? readFileSync(notesFile, "utf8") : "";
    // JSON keeps the text on the one line that an output has. The workflow reads it with fromJSON.
    ios.record(output, { "whats-new": JSON.stringify(formatInternalWhatsNew({
      sha: values.sha,
      subject: values.subject,
      notesText,
    })) });
  } else if (command === "check-build") {
    ios.record(output, await checkCompletedBuild({
      version: values.version ?? "",
      buildNumber: values["build-number"] ?? "",
    }));
  } else {
    console.error("Usage: node scripts/testflight-internal.mjs <select|next-version|whats-new|check-build> [options]");
    process.exit(1);
  }
}
