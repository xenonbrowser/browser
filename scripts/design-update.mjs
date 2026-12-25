#!/usr/bin/env node
// `pnpm design-update`, run from the repository root: the one updater for xenonbrowser.com's @xenonbrowser/design pin
// in site/package.json. It selects the newest stable design release with the package's shared update-proposal check
// and reports it. With --write it pins that release's full source commit, regenerates pnpm-lock.yaml with
// `pnpm install`, checks the pin, the lockfile and the installed files against the release with the same shared
// check, and prints the pull request body. A failed check puts both files back. Exit 0: current or written,
// 1: an update is available, 2: error.
// --releases <file> reads the release list ({ "releases": [{ tag, version, commit, draft?, prerelease?, manifest?,
// files? }] }) from a file instead of GitHub, for a reviewed or offline run.
import { createHash } from "node:crypto";
import { spawnSync } from "node:child_process";
import { createRequire } from "node:module";
import { existsSync, readdirSync, readFileSync, statSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { parseArgs } from "node:util";
import { selectNextDesignRelease, validateUpdateProposal } from "@xenonbrowser/design/check/update-proposal";
import { DESIGN_FILES } from "../site/build.mjs";
import { DESIGN_PIN_RE } from "./lib/cli.mjs";

const NAME = "@xenonbrowser/design";
const REPO = "xenonbrowser/design";
const MANIFEST = "site/package.json";
const LOCKFILE = "pnpm-lock.yaml";
const installed = join("node_modules", NAME);

class Stop extends Error {}
const issues = (result) => result.issues.map((issue) => `  ${issue.code}: ${issue.message}`).join("\n");
const sha256 = (file) => createHash("sha256").update(readFileSync(file)).digest("hex");

/** Every design release on GitHub with its tag's commit and, from its manifest asset, its file checksums. */
async function fetchReleases() {
  const { api } = createRequire(import.meta.url)("./tool-updates.cjs");
  const releases = (await api(`repos/${REPO}/releases?per_page=100`)).filter((release) => !release.draft);
  return {
    releases: await Promise.all(releases.map(async (release) => {
      const version = release.tag_name.replace(/^v/u, "");
      const { sha: commit } = await api(`repos/${REPO}/commits/${encodeURIComponent(release.tag_name)}`);
      const asset = release.assets.find((file) => file.name === `xenonbrowser-design-${version}.manifest.json`);
      if (!asset) return { tag: release.tag_name, version, commit, prerelease: release.prerelease };
      const response = await fetch(asset.browser_download_url);
      if (!response.ok) throw new Error(`GET ${asset.browser_download_url}: ${response.status}`);
      const { files, ...manifest } = await response.json();
      return { tag: release.tag_name, version, commit, prerelease: release.prerelease, manifest, files };
    })),
  };
}

/** The served design files (site/build.mjs copies them to /vendor/xenon-design/), each with its checksum. */
function servedFiles() {
  const files = {};
  const add = (path, served) => {
    if (statSync(path).isDirectory()) {
      for (const name of readdirSync(path)) add(join(path, name), `${served}/${name}`);
    } else {
      files[served] = sha256(path);
    }
  };
  for (const [to, from] of Object.entries(DESIGN_FILES)) {
    if (existsSync(join(installed, from))) add(join(installed, from), `/vendor/xenon-design/${to}`);
  }
  return files;
}

function body({ current, next, before, after }) {
  const changed = [...new Set([...Object.keys(before), ...Object.keys(after)])]
    .filter((file) => before[file] !== after[file]).sort()
    .map((file) => `- \`${file}\`${!before[file] ? " (added)" : !after[file] ? " (removed)" : ""}`);
  const link = (release) => `[${release.tag}](https://github.com/${REPO}/releases/tag/${release.tag})`;
  return `Updates xenonbrowser.com's ${NAME} from ${current.tag} to ${next.tag}.

| | Release | Source commit |
| --- | --- | --- |
| From | ${link(current)} | \`${current.commit}\` |
| To | ${link(next)} | \`${next.commit}\` |

Design changes: https://github.com/${REPO}/compare/${current.commit}...${next.commit}

\`pnpm design-update\` pinned the release commit in ${MANIFEST}, regenerated ${LOCKFILE} and checked both, and the
installed files, against the release with the design package's shared update-proposal check.

## Served files that change

${changed.length ? changed.join("\n") : "None. The site serves the same design files."}

## Visual difference

${changed.length ? "Compare this pull request's Vercel preview with https://xenonbrowser.com on every page that uses a changed file, at the desktop, phone and iPhone Duo viewports, and attach both sets of screenshots here before merging." : "No served file changes, so the pages look the same."}

## Hold or roll back

To hold this update, leave this pull request open or close it. To roll it back after merging, revert its merge commit.
`;
}

async function main(args) {
  const { values: { write, releases } } = parseArgs({ args, options: { write: { type: "boolean" }, releases: { type: "string" } } });
  const releaseMetadata = releases === undefined ? await fetchReleases() : JSON.parse(readFileSync(releases, "utf8"));

  const original = { [MANIFEST]: readFileSync(MANIFEST, "utf8"), [LOCKFILE]: readFileSync(LOCKFILE, "utf8") };
  const specifier = JSON.parse(original[MANIFEST]).dependencies?.[NAME] ?? "";
  const pinned = specifier.match(DESIGN_PIN_RE)?.[1];
  if (!pinned) throw new Stop(`${MANIFEST} must pin ${NAME} to github:${REPO}#<40-character release commit>, found "${specifier}".`);
  // A Git pin keeps the version committed in the design repository, which can trail the release tag, so the pinned
  // commit, not the lockfile's version, says which release is installed.
  const matches = releaseMetadata.releases.filter((release) => release.commit === pinned && !release.draft);
  if (matches.length !== 1) {
    throw new Stop(matches.length
      ? `The pinned commit ${pinned} belongs to several releases (${matches.map((release) => release.tag).join(", ")}). Fix the design releases first.`
      : `The pinned commit ${pinned} is no published ${REPO} release: its tag moved or was deleted. Pin a release's commit by hand, then rerun.`);
  }
  const current = matches[0];

  const choice = selectNextDesignRelease({ current: { version: current.version, commit: pinned }, releaseMetadata });
  if (!choice.ok) throw new Stop(`${choice.reason}:\n${issues(choice)}`);
  if (choice.action === "noop") {
    console.log(`current  ${NAME} ${current.tag} (${pinned})`);
    return 0;
  }
  const next = choice.selected;
  if (!write) {
    console.log(`update   ${NAME} ${current.tag} -> ${next.tag} (${next.commit}). Run with --write to propose it.`);
    return 1;
  }
  if (!next.files) throw new Stop(`${next.tag} has no release manifest with file checksums, so its install cannot be checked.`);

  const before = servedFiles();
  const nextSpecifier = `github:${REPO}#${next.commit}`;
  const install = () => spawnSync("pnpm", ["install"], { stdio: ["ignore", 2, 2] }).status === 0;
  writeFileSync(MANIFEST, original[MANIFEST].replace(specifier, nextSpecifier));
  try {
    if (!install()) throw new Stop("pnpm install failed.");
    // The release archive's package.json carries the tag's version and the Git pin's the committed one, so the
    // installed files match the release's checksums apart from package.json.
    const { "package.json": _, ...expectedPackageFiles } = next.files;
    const files = Object.fromEntries(Object.keys(expectedPackageFiles)
      .filter((file) => existsSync(join(installed, file))).map((file) => [file, sha256(join(installed, file))]));
    const result = validateUpdateProposal({
      mode: "release",
      proposed: { version: next.version, tag: next.tag, commit: next.commit, specifier: nextSpecifier },
      current: { version: current.version, commit: pinned },
      releaseMetadata,
      consumerPackageJson: JSON.parse(readFileSync(MANIFEST, "utf8")),
      lockfile: readFileSync(LOCKFILE, "utf8"),
      buildAssetManifest: { packageName: NAME, files },
      expectedPackageFiles,
    });
    if (!result.ok) throw new Stop(`The proposed ${next.tag} pin failed the shared update-proposal check:\n${issues(result)}`);
  } catch (error) {
    for (const [file, text] of Object.entries(original)) writeFileSync(file, text);
    install();
    throw error;
  }
  console.log(body({ current, next, before, after: servedFiles() }));
  return 0;
}

main(process.argv.slice(2)).then((code) => {
  process.exitCode = code;
}, (error) => {
  console.error(error instanceof Stop ? error.message : error.stack);
  process.exitCode = 2;
});
