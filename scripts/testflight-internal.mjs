// Selects the target commit, next-patch marketing version, and TestFlight notes
// for the internal-only TestFlight workflow (.github/workflows/testflight-internal.yml).
// `next-version` prints that marketing version for Xenon Dev archives (Docs/building.md, Xenon Dev).
import { execFileSync } from "node:child_process";
import { createPrivateKey, randomBytes, sign as signData } from "node:crypto";
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";

const ASC_ORIGIN = "https://api.appstoreconnect.apple.com";
export const WHATS_NEW_LIMIT = 4000;

export const APP_PATHS = [
  "XenonApp",
  "Core/Sources",
  "Config",
  "project.yml",
  "Xenon.xcodeproj",
  "Package.swift",
  "Package.resolved",
  "LICENSE",
  "changelog.d",
  // The archive is checked against the size recorded at its own commit, so a corrected size needs a new build.
  ".github/app-size.json",
];

const STABLE_TAG_RE = /^v(\d+)\.(\d+)\.(\d+)$/u;

export function nextPatchVersion(tags) {
  let best = null;
  for (const raw of tags) {
    const tag = String(raw ?? "").trim();
    const match = tag.match(STABLE_TAG_RE);
    if (!match) continue;
    const tuple = [Number(match[1]), Number(match[2]), Number(match[3])];
    if (
      !best ||
      tuple[0] > best.tuple[0] ||
      (tuple[0] === best.tuple[0] && tuple[1] > best.tuple[1]) ||
      (tuple[0] === best.tuple[0] && tuple[1] === best.tuple[1] && tuple[2] > best.tuple[2])
    ) {
      best = { tag, tuple };
    }
  }
  if (!best) {
    return { latestTag: null, version: "0.1.0", tag: "v0.1.0" };
  }
  const [major, minor, patch] = best.tuple;
  const version = `${major}.${minor}.${patch + 1}`;
  return { latestTag: best.tag, version, tag: `v${version}` };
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

function createAscJwt({ keyId, issuerId, privateKey }) {
  const pem = String(privateKey ?? "").trim().replace(/\\n/g, "\n");
  const key = createPrivateKey(pem);
  const now = Math.floor(Date.now() / 1000);
  const encode = (value) => Buffer.from(JSON.stringify(value)).toString("base64url");
  const payload = `${encode({ alg: "ES256", kid: keyId, typ: "JWT" })}.${encode({
    iss: issuerId,
    iat: now - 30,
    exp: now + 15 * 60,
    aud: "appstoreconnect-v1",
  })}`;
  const signature = signData("sha256", Buffer.from(payload), {
    key,
    dsaEncoding: "ieee-p1363",
  }).toString("base64url");
  return `${payload}.${signature}`;
}

async function ascGet(location, params, token) {
  const url = new URL(`${location}?${new URLSearchParams(params)}`, ASC_ORIGIN);
  if (url.origin !== ASC_ORIGIN) {
    throw new Error(`Refusing App Store Connect credentials for ${url.origin}.`);
  }
  const response = await fetch(url, {
    method: "GET",
    headers: { authorization: `Bearer ${token}`, accept: "application/json" },
    redirect: "error",
    signal: AbortSignal.timeout(60_000),
  });
  const text = await response.text();
  const data = text ? JSON.parse(text) : null;
  if (!response.ok) {
    const detail = (data?.errors ?? []).map((e) => e.detail ?? e.title).join(" ");
    throw new Error(`App Store Connect GET ${url.pathname} failed: HTTP ${response.status} ${detail}`.trim());
  }
  return data?.data ?? [];
}

export async function checkCompletedBuild({ bundleId, version, buildNumber, keyId, issuerId, privateKey }) {
  const token = createAscJwt({ keyId, issuerId, privateKey });
  const apps = await ascGet("/v1/apps", { "filter[bundleId]": bundleId, "fields[apps]": "bundleId" }, token);
  const app = apps.find((row) => row?.attributes?.bundleId === bundleId);
  if (!app) {
    throw new Error(`App Store Connect has no app with bundle identifier ${bundleId}.`);
  }
  const builds = await ascGet(
    "/v1/builds",
    {
      "filter[app]": app.id,
      "filter[preReleaseVersion.version]": version,
      "filter[preReleaseVersion.platform]": "IOS",
      "filter[version]": buildNumber,
      "fields[builds]": "version,processingState,expired",
    },
    token
  );
  return evaluateBuildReadiness(builds);
}

function runGit(args, cwd) {
  return execFileSync("git", args, { cwd, encoding: "utf8" }).trim();
}

function isAncestor(ancestor, descendant, cwd) {
  try {
    execFileSync("git", ["merge-base", "--is-ancestor", ancestor, descendant], {
      cwd,
      stdio: "ignore",
    });
    return true;
  } catch (err) {
    if (err && typeof err === "object" && err.status === 1) return false;
    throw err;
  }
}

export function selectInternalBuild({ shaInput = "", force = false, cwd = process.cwd() } = {}) {
  const rawTags = runGit(["tag", "--merged", "HEAD", "--list", "v*"], cwd);
  const tags = rawTags ? rawTags.split("\n") : [];
  const { latestTag, version, tag } = nextPatchVersion(tags);

  const explicitSha = String(shaInput ?? "").trim();
  let sha;
  let hasChanges = true;
  let reason;

  if (explicitSha) {
    if (!/^[0-9a-f]{4,40}$/iu.test(explicitSha)) throw new Error("Expected a full or short commit SHA");
    sha = runGit(["rev-parse", "--verify", `${explicitSha}^{commit}`], cwd);
    if (!isAncestor(sha, "HEAD", cwd)) throw new Error("The selected commit is not on main");
    reason = `Explicit commit ${sha.slice(0, 7)}.`;
  } else if (force) {
    sha = runGit(["rev-parse", "HEAD"], cwd);
    reason = "Forced upload of main head.";
  } else {
    sha =
      runGit(["log", "-n", "1", "--format=%H", "--", ...APP_PATHS], cwd) ||
      runGit(["rev-parse", "HEAD"], cwd);
    if (latestTag && isAncestor(sha, latestTag, cwd)) {
      hasChanges = false;
      reason = `No shipped app changes since ${latestTag}.`;
    } else {
      reason = latestTag ? `Shipped app changed since ${latestTag}.` : "No prior release tag.";
    }
  }

  const subject = runGit(["show", "-s", "--format=%s", sha], cwd);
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

function formatGithubOutput(record) {
  const lines = [];
  for (const [key, rawValue] of Object.entries(record)) {
    const value = String(rawValue ?? "");
    if (value.includes("\n") || value.includes("\r")) {
      const delimiter = `EOF_${randomBytes(12).toString("hex")}`;
      lines.push(`${key}<<${delimiter}`, value, delimiter);
    } else {
      lines.push(`${key}=${value}`);
    }
  }
  return `${lines.join("\n")}\n`;
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const [command, ...args] = process.argv.slice(2);
  const get = (flag) => {
    const i = args.indexOf(flag);
    return i !== -1 ? args[i + 1] : undefined;
  };

  if (command === "select") {
    const result = selectInternalBuild({
      shaInput: get("--sha") ?? "",
      force: args.includes("--force"),
    });
    process.stdout.write(
      formatGithubOutput({
        sha: result.sha,
        "short-sha": result.shortSha,
        subject: result.subject,
        "latest-tag": result.latestTag,
        version: result.version,
        tag: result.tag,
        "has-changes": result.hasChanges ? "true" : "false",
        reason: result.reason,
      })
    );
  } else if (command === "next-version") {
    // A shallow clone reaches no release tag; refuse rather than stamp the 0.1.0 placeholder.
    const { latestTag, version } = selectInternalBuild();
    if (!latestTag) {
      console.error("No release tag is reachable from HEAD. Fetch full history and tags: git fetch --unshallow --tags");
      process.exit(1);
    }
    process.stdout.write(`${version}\n`);
  } else if (command === "whats-new") {
    const notesFile = get("--notes-file");
    const notesText = notesFile ? readFileSync(notesFile, "utf8") : "";
    process.stdout.write(
      `${formatInternalWhatsNew({
        sha: get("--sha") ?? "",
        subject: get("--subject") ?? "",
        notesText,
      })}\n`
    );
  } else if (command === "check-build") {
    const result = await checkCompletedBuild({
      bundleId: get("--bundle-id") ?? "",
      version: get("--version") ?? "",
      buildNumber: get("--build-number") ?? "",
      keyId: process.env.APP_STORE_CONNECT_KEY_ID ?? "",
      issuerId: process.env.APP_STORE_CONNECT_ISSUER_ID ?? "",
      privateKey: process.env.APP_STORE_CONNECT_PRIVATE_KEY ?? "",
    });
    process.stdout.write(
      formatGithubOutput({
        ready: result.ready ? "true" : "false",
        state: result.state,
      })
    );
  } else {
    console.error("Usage: node scripts/testflight-internal.mjs <select|next-version|whats-new|check-build> [options]");
    process.exit(1);
  }
}
