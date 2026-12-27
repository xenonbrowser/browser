// Generates app-only Markdown release notes for a Xenon Browser release tag.
// Filters commits to user-facing app changes (feat/fix/perf touching APP_PATHS)
// so website (site/), CI (.github/), tooling, and internal build/docs commits never appear in app changelogs.
import { hash } from "node:crypto";
import { readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { createRequire } from "node:module";
import { parseArgs } from "node:util";
import { SHA_RE, git as sourceGit } from "./lib/cli.mjs";
import { history, plainNotes } from "../site/distribution.mjs";
import { REPO, releaseSources } from "../site/repository.mjs";

const APP_PATHS = ["XenonApp", "Core/Sources", "Core/AdblockFFI", "Extensions", "Config"];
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
  if (!SHA_RE.test(sha) || sourceGit(["rev-parse", "--is-shallow-repository"]) !== "false") {
    throw new Error("A complete release commit and history are required");
  }
  if (base) sourceGit(["merge-base", "--is-ancestor", base, sha]);
  const paths = base
    ? sourceGit(["diff", "--name-only", "--no-renames", "--diff-filter=A", base, sha, "--", "changelog.d"])
    : sourceGit(["ls-tree", "-r", "--name-only", sha, "--", "changelog.d"]);
  const live = new Map(sources?.filter(s => !s.until).map(s => [s.path, s.entries]));
  return formatFragments(paths.split("\n"), path =>
    live.get(path) ?? notes.parseFragment(path, sourceGit(["show", sha + ":" + path])));
}

function formatFragments(paths, read) {
  const notes = createRequire(import.meta.url)("@maudecode/ci/lib/notes.js");
  const entries = [];
  for (const path of paths.filter(name => /^changelog\.d\/[^/]+\.json$/u.test(name))
    .sort((a, b) => a.localeCompare(b, "en", { numeric: true }))) {
    const parsed = read(path);
    for (const { category, summary, anchor } of parsed) {
      entries.push({ category, summary: anchor ? summary + " <!-- " + anchor + " -->" : summary });
    }
  }
  const markdown = notes.format(entries).markdown.replace(/ \\<!-- (note-[a-f0-9]{32}) --\\>$/gmu, " <!-- $1 -->");
  return markdown || "Maintenance and stability improvements.";
}

// Include changes merged since this branch split, but never merge or edit
// the checkout. A local change to a fragment wins over its main copy.
function developmentNotes() {
  const main = sourceGit(["rev-parse", "origin/main"]);
  const base = sourceGit(["merge-base", main, "HEAD"]);
  const previous = findPreviousTag(main);
  const sources = buildSources(main).filter(source => !source.until);
  const existing = new Set(previous ? sourceGit(["ls-tree", "-r", "--name-only", previous, "--", "changelog.d"]).split("\n") : []);
  const live = new Map(sources.filter(s => !existing.has(s.path)).map(s => [s.path, s.entries]));
  const session = new Set([
    ...sourceGit(["diff", "--name-only", "--no-renames", base, "--", "changelog.d"]).split("\n"),
    ...sourceGit(["ls-files", "--others", "--exclude-standard", "--", "changelog.d"]).split("\n"),
  ]);
  const { parseFragment } = createRequire(import.meta.url)("@maudecode/ci/lib/notes.js");
  const sample = [];
  for (const path of session) {
    if (!/^changelog\.d\/[^/]+\.json$/u.test(path)) continue;
    let raw;
    try { raw = readFileSync(path, "utf8"); } catch (error) {
      if (error.code !== "ENOENT") throw error;
      live.delete(path);
      continue;
    }
    const entries = parseFragment(path, raw).map((entry, index) => ({
      ...entry, anchor: "note-" + hash("sha256", JSON.stringify([path, raw, index])).slice(0, 32),
    }));
    live.set(path, entries);
    sample.push(...entries.map(e => e.anchor));
  }
  const body = formatFragments([...live.keys()], path => live.get(path));
  // The first sample follows the session. A second can demonstrate that
  // opening the page from Settings also marks every other matching fix.
  const anchors = [...new Set([...sample, ...[...live.values()].flat().map(e => e.anchor)])];
  return { body, sources, sample: anchors.slice(0, 2) };
}

async function previewBundle(simulator) {
  const version = process.env.MARKETING_VERSION;
  const number = process.env.CURRENT_PROJECT_VERSION;
  if (!number || !version) throw new Error("Missing preview build identity");
  const { buildAppBundle, fetchReleases } = await import("../site/build.mjs");
  const directory = join("XenonApp/Resources/Changelog", simulator ? "Preview" : "Dev");
  const anchor = "note-0123456789abcdef0123456789abcdef";
  const other = "note-fedcba9876543210fedcba9876543210";
  const preview = simulator ? {
    body: "### New\n- Find a saved bookmark faster. <!-- " + other + " -->\n\n### Fixed\n- Tabs reopen in the right order. <!-- " + anchor + " -->",
    sources: [], sample: [anchor, other],
  } : developmentNotes();
  const { body, sources, sample } = preview;
  let releases = [];
  if (!simulator) {
    try { releases = await fetchReleases(); }
    catch { console.warn("Previous releases unavailable. Bundling the current development notes only."); }
  }
  buildAppBundle(directory, { current: { version, number, body, delta: body }, releases, sources });
  writeFileSync(join(directory, "sample.txt"), sample.join("\n"));
}

export function buildSources(sha) {
  if (!SHA_RE.test(sha)) throw new Error("Invalid build commit");
  const { parseFragment } = createRequire(import.meta.url)("@maudecode/ci/lib/notes.js");
  return releaseSources(false, sha, { required: true, parseFragment });
}

// Mirror the preflight range, including the previous version's last rebuild.
// Historical/manual Markdown gets no guessed identity if the full range differs.
export function buildNotes({ sha, tag, store, delta, releases, features = [], variant, whatsNew }, sources = buildSources(sha)) {
  if (!SHA_RE.test(sha) || (store && !SHA_RE.test(store))) throw new Error("Invalid build range");
  const notes = generateReleaseNotes({ sha, store: store ?? null, sources });
  const versions = createRequire(import.meta.url)("@maudecode/ci/lib/release.js");
  const current = versions.parseVersion(tag);
  if (!current) throw new Error("Invalid release tag");
  const previous = versions.latestVersion(sourceGit(["tag", "--merged", sha]).split("\n").filter(name => {
    const other = versions.parseVersion(name);
    return other && (current.prerelease.length || !other.prerelease.length) && versions.compareVersions(other, current) < 0;
  }));
  const prior = previous && releases.find(r => r.tag_name === previous && !r.draft);
  const lastBuild = release => history(release).at(-1)?.sha ??
    release.body?.match(/<!-- testflight-build:[\d.]+ ([a-f0-9]{40}) -->\s*$/u)?.[1];
  const cursor = prior && lastBuild(prior);
  const versionNotes = fragmentNotes(sha, cursor || previous, sources);
  const marked = annotateNotes(delta, versionNotes);
  // Version pages include earlier rebuilds. What to Test covers just the new build.
  const release = features.length && !variant && releases.find(r => r.tag_name === tag);
  const base = release && (lastBuild(release) ?? tag);
  for (const { feature: { activation }, decision } of features) {
    const path = "changelog.d/" + activation + ".json";
    const entries = sources.find(s => s.path === path && !s.until)?.entries ?? [];
    if (Boolean(entries.length) !== (decision.decision === "include")) {
      throw new Error(activation + " release notes disagree with the reviewed decision");
    }
    for (const { anchor, summary } of entries) {
      if (!versionNotes.includes(anchor)) continue;
      if (!marked.includes(anchor) || (!(base && sourceGit(["ls-tree", "--name-only", base, "--", path])) &&
          !whatsNew.split("\n").includes("- " + summary))) {
        throw new Error(activation + " missing from the version notes or What to Test. Check the selected release range.");
      }
    }
  }
  return { notes, delta: marked };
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
  const { values } = parseArgs({ options: {
    tag: { type: "string" }, sha: { type: "string" }, prev: { type: "string" },
    dev: { type: "boolean" }, "preview-bundle": { type: "boolean" }, simulator: { type: "boolean" },
  } });
  if (values["preview-bundle"]) {
    await previewBundle(values.simulator);
    process.exit(0);
  }
  if (values.dev) {
    process.stdout.write(developmentNotes().body);
    process.exit(0);
  }
  const { tag, sha, prev } = values;
  // An empty --prev is a first release. Without the flag, the newest earlier tag is the start.
  process.stdout.write(generateReleaseNotes({ tag, sha, prevTag: prev === "" ? null : prev }));
}
