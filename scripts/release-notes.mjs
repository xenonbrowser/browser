// Generates app-only Markdown release notes for a Xenon Browser release tag.
// Filters commits to user-facing app changes (feat/fix/perf touching XenonApp/, Core/, or Config/)
// so website (site/), CI (.github/), tooling, and internal build/docs commits never appear in app changelogs.
import { execFileSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import { createRequire } from "node:module";
import { history, plainNotes } from "../site/distribution.mjs";
import { REPO, releaseSources } from "../site/repository.mjs";

const APP_PATHS = ["XenonApp", "Core", "Config"];
const EXCLUDED_SCOPES = new Set(["site", "web", "ci", "tooling", "docs", "release"]);
const USER_GROUPS = [
  { types: new Set(["feat"]), heading: "What's New" },
  { types: new Set(["fix", "perf"]), heading: "Fixes" },
];

export function parseCommitSubject(subject, repo = REPO) {
  let text = String(subject ?? "").trim();
  if (!text) return null;

  let pr = null;
  const prMatch = text.match(/\s+\(#(\d+)\)\s*$/u);
  if (prMatch) {
    pr = Number(prMatch[1]);
    text = text.slice(0, prMatch.index).trim();
  }
  text = text.replace(/\s*\((?:[A-Z]+-\d+(?:,\s*)?)+\)\s*$/u, "").trim();

  const conv = text.match(/^([a-z]+)(?:\(([^)]+)\))?(!)?:\s+(.+)$/u);
  if (!conv) return null;

  const type = conv[1].toLowerCase();
  const scope = (conv[2] || "").trim().toLowerCase();
  if (scope && EXCLUDED_SCOPES.has(scope)) return null;

  const group = USER_GROUPS.find((g) => g.types.has(type));
  if (!group) return null;

  let summary = conv[4].trim();
  if (!summary) return null;
  summary = summary[0].toUpperCase() + summary.slice(1);

  return {
    heading: group.heading,
    summary,
    pr,
    prUrl: pr ? `https://github.com/${repo}/pull/${pr}` : null,
  };
}

export function formatReleaseNotes(subjects, { tag, prevTag = null, repo = REPO } = {}) {
  const buckets = new Map(USER_GROUPS.map((g) => [g.heading, []]));
  for (const subject of subjects) {
    const item = parseCommitSubject(subject, repo);
    if (!item) continue;
    buckets.get(item.heading).push(item);
  }

  const sections = [];
  for (const [heading, items] of buckets) {
    if (items.length === 0) continue;
    const bullets = items.map((item) =>
      item.prUrl ? `* ${item.summary} ([#${item.pr}](${item.prUrl}))` : `* ${item.summary}`
    );
    sections.push(`## ${heading}\n${bullets.join("\n")}`);
  }

  if (sections.length === 0) {
    sections.push("Maintenance and stability improvements.");
  }

  if (tag) {
    const compareUrl = prevTag
      ? `https://github.com/${repo}/compare/${prevTag}...${tag}`
      : `https://github.com/${repo}/commits/${tag}`;
    sections.push(`**Full Changelog**: ${compareUrl}`);
  }

  return sections.join("\n\n") + "\n";
}

export function sourceGit(args) {
  return execFileSync("git", args, { encoding: "utf8", maxBuffer: 16 * 1024 * 1024 }).trim();
}

export function findPreviousTag(ref, currentTag) {
  const tags = sourceGit(["tag", "--merged", ref, "--list", "v*", "--sort=-v:refname"])
    .split("\n")
    .map((t) => t.trim())
    .filter((t) => t && t !== currentTag);
  return tags[0] || null;
}

// Mark immutable source entries before the shared formatter groups and escapes them.
function fragmentNotes(sha, base, sources) {
  const notes = createRequire(import.meta.url)("@maudecode/ci/lib/notes.js");
  if (!/^[0-9a-f]{40}$/u.test(sha) || sourceGit(["rev-parse", "--is-shallow-repository"]) !== "false") {
    throw new Error("A complete release commit and history are required");
  }
  if (base) sourceGit(["merge-base", "--is-ancestor", base, sha]);
  const paths = base
    ? sourceGit(["diff", "--name-only", "--no-renames", "--diff-filter=A", base, sha, "--", "changelog.d"])
    : sourceGit(["ls-tree", "-r", "--name-only", sha, "--", "changelog.d"]);
  const live = new Map(sources?.filter(s => !s.until).map(s => [s.path, s.entries]));
  const entries = [];
  for (const path of paths.split("\n").filter(name => /^changelog\.d\/[^/]+\.json$/u.test(name))
    .sort((a, b) => a.localeCompare(b, "en", { numeric: true }))) {
    const parsed = live.get(path) ?? notes.parseFragment(path, sourceGit(["show", sha + ":" + path]));
    for (const { category, summary, anchor } of parsed) {
      entries.push({ category, summary: anchor ? summary + " <!-- " + anchor + " -->" : summary });
    }
  }
  const markdown = notes.format(entries).markdown.replace(/ \\<!-- (note-[a-f0-9]{32}) --\\>$/gmu, " <!-- $1 -->");
  return markdown || "Maintenance and stability improvements.";
}

export function buildSources(sha) {
  if (!/^[0-9a-f]{40}$/u.test(sha)) throw new Error("Invalid build commit");
  const { parseFragment } = createRequire(import.meta.url)("@maudecode/ci/lib/notes.js");
  return releaseSources(false, sha, { required: true, parseFragment });
}

// Mirror the preflight range, including the previous version's last rebuild.
// Historical/manual Markdown gets no guessed identity if the full range differs.
export function buildNotes({ sha, tag, store, delta, releases }, sources = buildSources(sha)) {
  if (!/^[0-9a-f]{40}$/u.test(sha) || (store && !/^[0-9a-f]{40}$/u.test(store))) throw new Error("Invalid build range");
  const notes = generateReleaseNotes({ sha, store: store ?? null, sources });
  const versions = createRequire(import.meta.url)("@maudecode/ci/lib/release.js");
  const current = versions.parseVersion(tag);
  if (!current) throw new Error("Invalid release tag");
  const previous = versions.latestVersion(sourceGit(["tag", "--merged", sha]).split("\n").filter(name => {
    const other = versions.parseVersion(name);
    return other && (current.prerelease.length || !other.prerelease.length) && versions.compareVersions(other, current) < 0;
  }));
  const prior = previous && releases.find(r => r.tag_name === previous && !r.draft);
  const cursor = prior && (history(prior).at(-1)?.sha ??
    prior.body?.match(/<!-- testflight-build:[\d.]+ ([a-f0-9]{40}) -->\s*$/u)?.[1]);
  const versionNotes = fragmentNotes(sha, cursor || previous, sources);
  return { notes, delta: annotateNotes(delta, versionNotes) };
}

export function annotateNotes(original, marked) {
  if (plainNotes(marked).trimEnd() !== original.trimEnd()) return original;
  return marked.trimEnd() + original.slice(original.trimEnd().length);
}

export function generateReleaseNotes({ tag, sha, prevTag, store, sources } = {}) {
  if (store !== undefined) return fragmentNotes(sha, store, sources);
  const ref = sha || tag || "HEAD";
  const resolvedPrev = prevTag !== undefined ? prevTag : findPreviousTag(ref, tag);
  const range = resolvedPrev ? `${resolvedPrev}..${ref}` : ref;
  const raw = sourceGit(["log", range, "--first-parent", "--pretty=format:%s", "--", ...APP_PATHS]);
  const subjects = raw ? raw.split("\n") : [];
  return formatReleaseNotes(subjects, { tag, prevTag: resolvedPrev });
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const args = process.argv.slice(2);
  const get = (flag) => {
    const i = args.indexOf(flag);
    return i !== -1 ? args[i + 1] : undefined;
  };
  const tag = get("--tag");
  const sha = get("--sha");
  const prevTag = args.includes("--prev") ? (get("--prev") || null) : undefined;
  process.stdout.write(generateReleaseNotes({ tag, sha, prevTag }));
}
