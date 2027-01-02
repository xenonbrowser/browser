// Builds xenonbrowser.com into dist/: each page in src/ wrapped in src/layout.html,
// static changelog pages (/changelog, /changelog/<version>, /changelog/latest, /changelog/index.json),
// beside the other files in src/ and the pinned @xenonbrowser/design package in /vendor/xenon-design/.
import { spawnSync } from "node:child_process";
import { cpSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { parseArgs } from "node:util";
import { releaseSources } from "./repository.mjs";
import { buildAppBundle } from "./app-bundle.mjs";
import {
  normalizeVersion, publicFeed, sourceLinks, normalizeReleases, renderChangelogIndex, renderReleasePage, fetchReleases,
  publishedReleases, wantsBuild, loadFallbackReleases, manifestFor
} from "./changelog.mjs";
import {
  SITE_ORIGIN, source, copyDesign, bimiLogo, template, pages, syncLaunched, applyLaunch, SYNC_INVENTORY, SYNC_DOCS, renderSyncComparison,
  SUPPORT_EMAIL, renderSyncClients, loadSyncClients, esc, wrapLayout, normalizeIntakeOrigin, requireIntakeAllowed,
  renderLayout, renderContributionPage, ERROR_PAGES, renderErrorPage, splitPage
} from "./pages.mjs";

// What the scripts and tests use of the site.
export { buildAppBundle } from "./app-bundle.mjs";
export { fetchReleases, parseReleaseBody, publishedReleases, wantsBuild } from "./changelog.mjs";
export { DESIGN_FILES, designFile, designRoot, normalizeIntakeOrigin, splitPage } from "./pages.mjs";

/**
 * Whether the commit at HEAD in `siteDir`'s checkout changed what the site builds from: the site itself, including the
 * package.json that pins @xenonbrowser/design, and the repository's pnpm lockfile and workspace, which hold that pin's
 * resolution, and the script that installs pnpm. A failed diff, such as a shallow clone without HEAD^, counts as changed.
 */
export function siteChanged(siteDir) {
  return spawnSync("git", ["diff", "--quiet", "HEAD^", "HEAD", "--", ".", "../pnpm-lock.yaml", "../pnpm-workspace.yaml",
    "../scripts/install-pnpm.mjs"], { cwd: siteDir }).status !== 0;
}

export function build(output, options = {}) {
  rmSync(output, { recursive: true, force: true });
  // Everything in src/ except HTML templates and the raw releases.json and sync-clients.json is served as it is.
  cpSync(source(""), output, {
    recursive: true,
    filter: (path) => !path.endsWith(".html") && !/\/(?:releases|sync-clients)\.json$/u.test(path),
  });
  copyDesign(output);
  writeFileSync(join(output, "bimi.svg"), bimiLogo());

  const env = options.env ?? process.env;
  const launched = syncLaunched(env);
  const intakeOrigin = normalizeIntakeOrigin(options.intakeOrigin ?? env.XENON_INTAKE_ORIGIN ?? "");
  if (intakeOrigin) requireIntakeAllowed(intakeOrigin);
  const contributions = renderContributionPage(env);
  const layout = renderLayout(Boolean(contributions), launched);
  // A page's `path` is its public address. Error pages have none, and /changelog/latest shares its version's.
  const paths = new Set();
  const writePage = (file, page) => {
    if (page.path) paths.add(page.path);
    mkdirSync(dirname(join(output, file)), { recursive: true });
    writeFileSync(join(output, file), wrapLayout(layout, page));
  };
  if (contributions) writePage("contribute.html", contributions);
  for (const [file, page] of Object.entries(pages)) {
    if (page.launch && !launched) continue;
    const raw = applyLaunch(template(file), launched)
      .replaceAll("{{syncInventory}}", SYNC_INVENTORY)
      .replace("{{syncComparison}}", renderSyncComparison)
      .replaceAll("{{syncDocs}}", SYNC_DOCS)
      .replace("{{syncClients}}", () => renderSyncClients(options.syncClients ?? loadSyncClients(), env))
      .replaceAll("{{supportEmail}}", SUPPORT_EMAIL)
      .replaceAll("{{intakeOrigin}}", esc(intakeOrigin))
      .replaceAll("{{websiteTips}}", contributions
        ? '<p><a href="/contribute">Website tips</a> use Stripe. They are separate from Apple purchases and don’t unlock anything in the app.</p>'
        : "");
    const [hero, content] = splitPage(raw, file);
    writePage(file, { ...page, path: file === "index.html" ? "/" : `/${page.current}`, hero, content });
  }
  for (const spec of ERROR_PAGES) {
    writePage(spec.file, renderErrorPage(spec));
  }

  const sample = options.releases === undefined;
  const releases = normalizeReleases(sample ? loadFallbackReleases() : options.releases, sourceLinks(options.sources), { archive: sample });
  writePage("changelog.html", { ...renderChangelogIndex(releases), current: "changelog" });
  for (const [i, release] of releases.entries()) {
    const page = { ...renderReleasePage(release, i, releases), current: "changelog" };
    writePage(`changelog/${release.version}/index.html`, page);
    if (release.latest) writePage("changelog/latest/index.html", page);
  }
  mkdirSync(join(output, "changelog"), { recursive: true });
  writeFileSync(join(output, "changelog/index.json"), JSON.stringify(manifestFor(releases), null, 2) + "\n");

  writeFileSync(join(output, "sitemap.xml"), `<?xml version="1.0" encoding="UTF-8"?>
<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">
${Array.from(paths, (path) => `  <url><loc>${esc(SITE_ORIGIN + path)}</loc></url>`).join("\n")}
</urlset>
`);
  writeFileSync(join(output, "robots.txt"), `User-agent: *\nAllow: /\n\nSitemap: ${SITE_ORIGIN}/sitemap.xml\n`);
}

/**
 * Vercel's Ignored Build Step. Only the release deploy hook needs GitHub's releases compared with the served changelog,
 * and it only builds production, so a preview that left the site alone skips without asking GitHub: every pull request,
 * agent branch and merge queue entry asking is what uses up GitHub's limit for requests without a token.
 */
export async function buildWanted({ changed, env, read = async () => ({ published: await publishedReleases(), releases: await releasesFor(env) }) }) {
  if (changed) return true;
  if (env.VERCEL_ENV === "preview") return false;
  return wantsBuild({ changed, ...(await read()) });
}

/** GitHub's releases for an online build. A preview that cannot read them shows the sample history; production fails, so a failed read never replaces its history. */
export async function releasesFor(env, read = fetchReleases) {
  if (env.XENON_PUBLIC_FEED) {
    // The public GitHub archive retains pre-Pipeline history and Xenon’s
    // original headings, anchors and PR links. Never use an unconfirmed body.
    const feed = await publicFeed(env.XENON_PUBLIC_FEED);
    return { ...feed, legacy: await read() };
  }
  try {
    return await read();
  } catch (err) {
    if (env.VERCEL_ENV !== "preview") throw err;
    console.warn(`[site/build] Preview uses src/releases.json: ${err.message}`);
    return undefined;
  }
}

// Run as a command, not when tests import it.
if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const { values: args } = parseArgs({
    options: {
      ignore: { type: "boolean" },
      "app-bundle": { type: "string" },
      version: { type: "string" },
      tag: { type: "string" },
      "notes-file": { type: "string" },
      limit: { type: "string" },
      prerelease: { type: "string" },
    },
  });

  // `--ignore` is Vercel's Ignored Build Step: exit 0 skips the build, 1 runs it. A push that leaves site/ and the
  // pnpm files that pin its design package alone needs none. The release workflow's deploy hook does: it builds
  // main's head, whatever that commit touched, to publish a release's notes, and Vercel does not say which of the two
  // started a build. Not knowing builds.
  if (args.ignore) {
    let wanted = true;
    try {
      const changed = siteChanged(fileURLToPath(new URL(".", import.meta.url)));
      wanted = await buildWanted({ changed, env: process.env });
    } catch (err) {
      console.warn(`[site/build] Building, as what is published could not be read: ${err.message}`);
    }
    process.exit(wanted ? 1 : 0);
  }

  const appBundleDir = args["app-bundle"];
  if (appBundleDir) {
    let releases = loadFallbackReleases();
    if (process.env.FETCH_RELEASES !== "0") {
      try {
        const live = await fetchReleases();
        if (Array.isArray(live) && live.length > 0) releases = live;
      } catch (err) {
        console.warn(`[site/build] Falling back to src/releases.json: ${err.message}`);
      }
    }
    const { version, tag, "notes-file": notesFile } = args;
    const current =
      version || tag
        ? {
            version: version || normalizeVersion(tag),
            tag: tag || `v${normalizeVersion(version)}`,
            prerelease: args.prerelease === "true",
            body: notesFile ? readFileSync(notesFile, "utf8") : "",
          }
        : undefined;
    buildAppBundle(appBundleDir, { releases, current, limit: Number.parseInt(args.limit, 10), sources: releaseSources(process.env.FETCH_RELEASES !== "0") });
    process.exit(0);
  }

  const online = process.env.XENON_PUBLIC_FEED || process.env.VERCEL || process.env.FETCH_RELEASES === "1";
  const releases = online ? await releasesFor(process.env) : undefined;
  build(fileURLToPath(new URL("dist", import.meta.url)), { releases, sources: releaseSources(online) });
}
