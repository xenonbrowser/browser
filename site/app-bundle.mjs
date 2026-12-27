// The offline changelog the iOS app carries.
import { cpSync, mkdirSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import {
  normalizeVersion, sourceLinks, normalizeReleases, renderChangelogIndex, renderReleasePage, loadFallbackReleases
} from "./changelog.mjs";
import { SITE_ORIGIN, source, DESIGN_DIR, copyDesign, wrapLayout, renderLayout } from "./pages.mjs";

function stylesheetAssets(css) {
  const assets = new Set();
  for (const match of css.matchAll(/url\(\s*["']?\/([^"')]+)["']?\s*\)/gu)) {
    if (!match[1].startsWith(`${DESIGN_DIR}/`)) assets.add(match[1]);
  }
  return [...assets].sort();
}

function prepareAppBundleHtml(html, localPaths) {
  return html
    .replace(/\s*<link rel="(?:icon|apple-touch-icon)" href="[^"]*">\n?/gu, "\n")
    .replace(/\s*<link rel="preload" href="\/vendor\/xenon-design\/assets\/fonts\/Unbounded\.woff2"[^>]*>\n?/gu, "\n")
    // Root-relative links inherit the bundle scheme. The explicit full-history link is already HTTPS.
    .replace(/(<a\b[^>]*\bhref=")(\/[^"]*)"/gu, (link, prefix, path) =>
      localPaths.has(path) ? link : prefix + SITE_ORIGIN + path + '"');
}

/**
 * Builds the offline changelog bundle copied into the iOS app: raw `style.css`, its referenced
 * static assets, the pinned design package, `icon.png`, the `/changelog` index, and up to `limit` (default 4)
 * version pages. When `current` is passed (for a release not yet tagged on GitHub), it is
 * prepended as the newest release.
 */
export function buildAppBundle(output, options = {}) {
  const limit = Number.isInteger(options.limit) && options.limit > 0 ? options.limit : 4;
  mkdirSync(output, { recursive: true });
  for (const entry of readdirSync(output)) {
    if (entry === "README.md") continue;
    rmSync(join(output, entry), { recursive: true, force: true });
  }

  const links = sourceLinks(options.sources);
  const archive = releases => normalizeReleases(releases, links, { archive: true });
  const previous = archive(options.releases ?? loadFallbackReleases());
  for (const release of previous) {
    release.latest = false;
    release.badge = undefined;
    release.status = "offline";
  }
  const { current } = options;
  const publishedAt = current?.publishedAt || new Date().toISOString();
  function withInstalled(body, channel) {
    if (!current) return previous;
    if (!/^\d+\.\d+\.\d+$/u.test(current.version) || !body?.trim()) {
      throw new Error("Missing current version or release notes");
    }
    const [installed] = archive([{
      version: current.version,
      tag_name: current.tag || `v${normalizeVersion(current.version)}`,
      published_at: publishedAt,
      body,
    }]);
    if (!installed.intro.length && !installed.sections.length) throw new Error("Empty installed notes");
    installed.latest = false;
    installed.status = "offline";
    installed.installedChannel = channel;
    installed.installedBuild = current.number;
    installed.badge = "Installed build" + (current.number ? " " + current.number : "");
    return [installed, ...previous.filter(rel => rel.version !== installed.version && rel.tag !== installed.tag)];
  }

  const layout = renderLayout();
  const css = readFileSync(source("style.css"), "utf8");
  writeFileSync(join(output, "style.css"), css);
  cpSync(source("icon.png"), join(output, "icon.png"));
  cpSync(source("site.js"), join(output, "site.js"));
  copyDesign(output);
  for (const asset of stylesheetAssets(css)) {
    const dest = join(output, asset);
    mkdirSync(dirname(dest), { recursive: true });
    cpSync(source(asset), dest);
  }

  function writePages(directory, releases, count) {
    mkdirSync(directory, { recursive: true });
    const bundled = releases.slice(0, limit);
    const localPaths = new Set(["/changelog", ...bundled.map(rel => rel.url)]);
    const write = (name, page) => writeFileSync(join(directory, name),
      prepareAppBundleHtml(wrapLayout(layout, { ...page, current: "changelog" }), localPaths));
    write("index.html", renderChangelogIndex(bundled, { hasMore: releases.length > limit }));
    for (const [i, rel] of releases.slice(0, count).entries()) {
      write(`${rel.version}.html`, renderReleasePage(rel, i, releases));
    }
  }

  writePages(output, withInstalled(current?.body, "store"), limit);
  // The two channels share older pages and assets. Only the installed page and its index entry differ.
  if (current?.delta !== undefined) {
    writePages(join(output, "testflight"), withInstalled(current.delta, "testflight"), 1);
  }
}
