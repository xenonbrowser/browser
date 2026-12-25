// Builds xenonbrowser.com into dist/: each page in src/ wrapped in src/layout.html,
// static changelog pages (/changelog, /changelog/<version>, /changelog/latest, /changelog/index.json),
// beside the other files in src/ and the pinned @xenonbrowser/design package in /vendor/xenon-design/.
import { createHash } from "node:crypto";
import { spawnSync } from "node:child_process";
import { createRequire } from "node:module";
import { cpSync, mkdirSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { history, distribution } from "./distribution.mjs";
import { REPO, releaseSources } from "./repository.mjs";

const SITE_ORIGIN = "https://xenonbrowser.com";
const source = (name) => fileURLToPath(new URL(`src/${name}`, import.meta.url));

// The pinned @xenonbrowser/design package (site/package.json) supplies the tokens, the Unbounded font and the X
// artwork. Its styles, assets (with the font's licence) and NOTICE.md sit side by side in /vendor/xenon-design/, so
// the stylesheets' relative ../assets/ URLs stay local. Resolved on use: Vercel's Ignored Build Step runs this file
// before installing dependencies.
const DESIGN_DIR = "vendor/xenon-design";
export const DESIGN_FILES = { styles: "src/styles", assets: "src/assets", "NOTICE.md": "NOTICE.md" };
export const designRoot = () => dirname(createRequire(import.meta.url).resolve("@xenonbrowser/design/package.json"));

/** The installed package file served at `name` (such as vendor/xenon-design/styles/tokens.css), if it is one. */
export function designFile(name, root = designRoot) {
  const [top, ...rest] = name.startsWith(`${DESIGN_DIR}/`) ? name.slice(DESIGN_DIR.length + 1).split("/") : [];
  return Object.hasOwn(DESIGN_FILES, top ?? "") ? join(root(), DESIGN_FILES[top], ...rest) : undefined;
}

function copyDesign(output) {
  const root = designRoot();
  for (const [to, from] of Object.entries(DESIGN_FILES)) {
    cpSync(join(root, from), join(output, DESIGN_DIR, to), { recursive: true });
  }
}

/**
 * The logo mail apps show beside messages from xenonbrowser.com, which the domain's `default._bimi` DNS record names:
 * the package's X on an opaque square, as SVG Tiny PS. That profile takes a title and decimals, never percentages.
 */
function bimiLogo() {
  const design = (file) => readFileSync(join(designRoot(), "src", file), "utf8");
  const [, navy] = design("styles/tokens.css").match(/--xn-brand-indigo-900: (#[\da-f]{6});/u);
  // The 1024-unit artwork is drawn on an 800-unit square, so the X fills more of a small avatar and clears a round crop.
  return design("assets/symbol.svg")
    .replace(/^<svg [^>]*>/u, `<svg xmlns="http://www.w3.org/2000/svg" version="1.2" baseProfile="tiny-ps" width="512" height="512" viewBox="0 0 800 800">
  <title>Xenon Browser</title>
  <rect width="800" height="800" fill="${navy}"/>`)
    .replace("</defs>", '</defs>\n  <g transform="translate(-112 -112)">')
    .replace("</svg>", "</g>\n</svg>\n")
    .replace(/"(\d+)%"/gu, (_, percent) => `"${percent / 100}"`);
}

const template = (file) => readFileSync(source(file), "utf8").replaceAll("{{repository}}", REPO);

const pages = {
  "index.html": {
    title: "Xenon Browser",
    description: "A native WebKit browser for iPhone, iPad, and iPhone Duo with built-in ad blocking, floating controls, and split-screen browsing.",
  },
  "privacy.html": {
    title: "Privacy policy · Xenon Browser",
    description: "What Xenon Browser keeps on your device, what leaves it, and where it goes.",
    current: "privacy",
  },
  "faq.html": {
    title: "Frequently asked questions · Xenon Browser",
    description: "Help using Xenon on iPhone, iPad and Duo, from opening a closed tab to reading offline and managing purchases.",
    current: "faq",
  },
  "support.html": {
    title: "Support · Xenon Browser",
    description: "Get help with Xenon Browser, troubleshoot content blocking, or report a broken page.",
    current: "support",
  },
  "sync.html": {
    title: "Xenon Sync · Xenon Browser",
    description: "Set up Xenon Sync with a free Xenon Account or your own server, keep a recovery kit, and see what the service can read.",
    current: "sync",
    launch: true,
  },
};

// Xenon Sync launch. Before launch (the default) the site is built without /sync, its navigation and the Sync sections
// of other pages. XENON_SYNC_LAUNCH=1 builds the launch variant: templates keep <!--launch-->…<!--/launch--> blocks and
// drop <!--prelaunch-->…<!--/prelaunch--> ones, and the other way round before launch.
const syncLaunched = (env) => env.XENON_SYNC_LAUNCH === "1";
const applyLaunch = (html, launched) =>
  html.replace(/<!--(pre)?launch-->\n?([\s\S]*?)<!--\/\1launch-->\n?/gu, (_, pre, body) => (Boolean(pre) !== launched ? body : ""));

// One wording for what a Xenon Account syncs, shared by /sync and the privacy policy.
const SYNC_INVENTORY = "bookmarks, open tabs, settings, sync rules, restore points and tabs you send between devices";
// The canonical self-hosting guide and operator documentation live with the server, so commands and storage options
// never drift here.
const SYNC_DOCS = "https://github.com/xenonbrowser/sync/blob/main/docs";

// The support address, written as character references so harvesters that scan the HTML source don't collect it.
const obscure = (text) => Array.from(text, (character) => `&#${character.codePointAt(0)};`).join("");
const SUPPORT_EMAIL = `<a href="${obscure("mailto:support@xenonbrowser.com")}">${obscure("support@xenonbrowser.com")}</a>`;

// Apps and extensions come from src/sync-clients.json. A listing is public only when it is verified, has an HTTPS URL
// without a query or fragment, and its kind is enabled for this build. XSYNC-46 checks the file against the packages.
const SYNC_CLIENT_KINDS = [
  { kind: "desktop", flag: "XENON_SYNC_DESKTOP", heading: "Desktop browsers" },
  { kind: "phone", flag: "XENON_SYNC_PHONE", heading: "iPhone and iPad" },
];
const DOWNLOAD_ICON = `<svg class="ic" viewBox="0 0 24 24" width="18" height="18" aria-hidden="true"><path fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" d="M12 4v11m-4.5-4.5L12 15l4.5-4.5M5 20h14"/></svg>`;

function publicListingUrl(value) {
  try {
    const url = new URL(value);
    // An empty query or fragment ("…?" or "…#") leaves search and hash empty but keeps its delimiter in href.
    return url.protocol === "https:" && !/[?#]/u.test(url.href) && !url.username && !url.password ? url.href : "";
  } catch {
    return "";
  }
}

function renderSyncClients(clients, env) {
  const groups = SYNC_CLIENT_KINDS.filter(({ flag }) => env[flag] === "1").map(({ kind, heading }) => {
    const rows = clients
      .filter((client) => client.kind === kind && client.status === "verified" && publicListingUrl(client.url))
      .map((client) => {
        const syncs = client.syncs?.length ? `\n              <p>Syncs ${esc(client.syncs.join(", "))}.</p>` : "";
        const setup = client.setup?.length
          ? `\n              <ol>${client.setup.map((step) => `<li>${esc(step)}</li>`).join("")}</ol>` : "";
        const label = `Get Xenon Sync for ${esc(client.name)}`;
        return `          <li>
            <div>
              <h4>${esc(client.name)}</h4>${syncs}${setup}
            </div>
            <a class="icon-link" href="${esc(publicListingUrl(client.url))}" aria-label="${label}" title="${label}">${DOWNLOAD_ICON}</a>
          </li>`;
      });
    return rows.length ? `        <h3>${heading}</h3>\n        <ul class="sync-clients" role="list">\n${rows.join("\n")}\n        </ul>` : "";
  }).filter(Boolean);
  return groups.length ? groups.join("\n")
    : "        <p>No Xenon Sync apps or extensions are available yet. You can create an account now and connect browsers once they are listed here.</p>";
}

function loadSyncClients() {
  return JSON.parse(readFileSync(source("sync-clients.json"), "utf8")).clients;
}

function esc(value) {
  return String(value ?? "")
    .replaceAll("&", "&amp;")
    .replaceAll("<", "&lt;")
    .replaceAll(">", "&gt;")
    .replaceAll('"', "&quot;");
}

function renderInline(text) {
  const escaped = esc(text);
  return escaped
    .replace(/`([^`]+)`/gu, "<code>$1</code>")
    .replace(/\*\*([^*]+)\*\*/gu, "<strong>$1</strong>")
    // A release note escapes punctuation Markdown would read as markup, as in "Settings \> About". The page
    // shows the character and not the backslash, except in code, which is shown as it was written.
    .replace(/<code>.*?<\/code>|\\([!-/:-@[-`{-~])/gu, (match, escaped) => escaped ?? match);
}

export function normalizeVersion(tag) {
  return String(tag ?? "").trim().replace(/^v/iu, "");
}

function formatDate(iso) {
  if (!iso) return "";
  const date = new Date(iso);
  if (Number.isNaN(date.getTime())) return "";
  return new Intl.DateTimeFormat("en-US", {
    month: "long",
    day: "numeric",
    year: "numeric",
    timeZone: "UTC",
  }).format(date);
}

const COMMIT_GROUPS = [
  { key: "new", title: "What's new", prefixes: ["feat"] },
  { key: "fixes", title: "Fixes", prefixes: ["fix", "perf"] },
];
const IGNORED_COMMIT_PREFIXES = new Set(["refactor", "build", "ci", "docs", "chore", "style", "test"]);
const IGNORED_SCOPES = new Set(["site", "web", "ci", "tooling", "docs", "release"]);

// Older releases still link to the repository's pre-transfer address.
function releaseLink(url) {
  return url.replace(/^https:\/\/github\.com\/kiliantyler\/xenon-browser\//iu, `https://github.com/${REPO}/`);
}

export function parseReleaseBody(body) {
  const lines = String(body ?? "").replaceAll("\r\n", "\n").split("\n");
  const groups = new Map();
  let currentHeading = null;
  let skipSection = false;
  let compareUrl = null;
  const intro = [];

  const addItem = (title, item) => {
    if (!groups.has(title)) groups.set(title, []);
    groups.get(title).push(item);
  };

  for (const rawLine of lines) {
    const line = rawLine.trim();
    if (!line || line.startsWith("<!-- testflight-build:")) continue;

    const compareMatch = line.match(/^\*\*Full Changelog\*\*:\s*(https:\/\/\S+)$/u);
    if (compareMatch) {
      compareUrl = releaseLink(compareMatch[1]);
      continue;
    }

    const headingMatch = line.match(/^#{2,3}\s+(.+)$/u);
    if (headingMatch) {
      const heading = headingMatch[1].trim();
      skipSection = /^(?:new contributors|under the hood)$/iu.test(heading);
      if (/^what'?s changed$/iu.test(heading)) currentHeading = null;
      else if (/^what'?s new$/iu.test(heading)) currentHeading = "What's new";
      else currentHeading = heading;
      continue;
    }
    if (skipSection) continue;

    const bulletMatch = line.match(/^[-*]\s+(.+)$/u);
    if (bulletMatch) {
      const marker = bulletMatch[1].match(/ <!-- (note-[a-f0-9]{32}) -->$/u);
      let text = bulletMatch[1].slice(0, marker?.index).trim();
      let pr = null;
      let prUrl = null;

      // Support both markdown links "([#12](https://github.com/.../pull/12))" and GitHub's "in https://github.com/.../pull/12".
      const mdPrMatch = text.match(/\s*\(\[#(\d+)\]\((https:\/\/github\.com\/[^/\s]+\/[^/\s]+\/pull\/\d+)\)\)\s*$/u);
      const rawPrMatch = !mdPrMatch && text.match(/\s+in\s+(https:\/\/github\.com\/[^/\s]+\/[^/\s]+\/pull\/(\d+))\s*$/u);
      if (mdPrMatch) {
        pr = Number(mdPrMatch[1]);
        prUrl = mdPrMatch[2];
        text = text.slice(0, mdPrMatch.index).trim();
      } else if (rawPrMatch) {
        prUrl = rawPrMatch[1];
        pr = Number(rawPrMatch[2]);
        text = text.slice(0, rawPrMatch.index).trim();
      }
      text = text.replace(/\s+by\s+@[\w-]+\s*$/u, "").trim();
      text = text.replace(/\s*\((?:[A-Z]+-\d+(?:,\s*)?)+\)\s*$/u, "").trim();

      let groupTitle = currentHeading || "Highlights";
      const convMatch = text.match(/^([a-z]+)(?:\(([^)]+)\))?(!)?:\s+(.+)$/u);
      if (convMatch) {
        const type = convMatch[1].toLowerCase();
        const scope = (convMatch[2] || "").trim().toLowerCase();
        if (IGNORED_COMMIT_PREFIXES.has(type) || (scope && IGNORED_SCOPES.has(scope))) continue;
        const found = COMMIT_GROUPS.find((g) => g.prefixes.includes(type));
        if (found && !currentHeading) groupTitle = found.title;
        text = convMatch[4].trim();
      }
      if (text) text = text[0].toUpperCase() + text.slice(1);
      addItem(groupTitle, { text, pr, prUrl: prUrl && releaseLink(prUrl), ...(marker && { anchor: marker[1] }) });
      continue;
    }

    if (!currentHeading && groups.size === 0) intro.push(line);
  }

  const preferredOrder = ["New", "Added", "What's new", "Changed", "Fixed", "Fixes", "Security"];
  const rank = (title) => {
    const index = preferredOrder.findIndex((known) => known.toLowerCase() === title.toLowerCase());
    return index === -1 ? preferredOrder.length : index;
  };
  const sections = [...groups.entries()]
    .filter(([, items]) => items.length > 0)
    .sort(([a], [b]) => rank(a) - rank(b))
    .map(([title, items]) => ({ title, items }));

  const seen = new Map();
  for (const { items } of sections) {
    for (const item of items) {
      if (!item.anchor) continue;
      const prior = seen.get(item.anchor);
      if (prior) {
        delete prior.anchor;
        delete item.anchor;
      } else seen.set(item.anchor, item);
    }
  }
  return { intro, sections, compareUrl };
}

// The release parser capitalizes the first letter and unescapes Markdown punctuation.
// Do not guess between different PRs with the same user-facing change.
function noteKey(text) {
  return renderInline(text[0].toUpperCase() + text.slice(1));
}

function sourceLinks(sources = []) {
  const links = new Map();
  for (const { pr, entries } of sources) {
    for (const { summary, anchor } of entries) {
      if (anchor) links.set("#" + anchor, pr);
      if (!summary) continue;
      const key = noteKey(summary);
      links.set(key, links.has(key) && links.get(key) !== pr ? null : pr);
    }
  }
  return links;
}

function normalizeReleases(raw, links = new Map()) {
  const rows = (Array.isArray(raw) ? raw : [])
    .filter(r => r && !r.draft && /^\d+\.\d+\.\d+(?:-[a-zA-Z0-9.-]+)?$/u.test(normalizeVersion(r.version || r.tag_name || r.tag)))
    .map((r) => {
      const tag = String(r.tag_name || r.tag || `v${normalizeVersion(r.version)}`);
      const version = normalizeVersion(r.version || tag);
      const { body, number, status, storeAt, publicBeta } = distribution(history(r));
      const publishedAt = storeAt || r.published_at || r.publishedAt || "";
      const parsed = parseReleaseBody(body ?? r.body);
      // Deployment freshness depends on published notes, not the build's history depth.
      const notesHash = createHash("sha256").update(JSON.stringify(parsed)).digest("hex");
      for (const { items } of parsed.sections) {
        for (const item of items) {
          if (!item.text && item.pr) item.text = `Pull request #${item.pr}`;
          if (item.prUrl || !item.text) continue;
          const pr = links.get(item.anchor ? "#" + item.anchor : noteKey(item.text));
          if (pr) {
            item.pr = pr;
            item.prUrl = `https://github.com/${REPO}/pull/${pr}`;
          }
        }
      }
      return {
        tag,
        version,
        name: r.name || tag,
        publishedAt,
        dateLabel: formatDate(publishedAt),
        prerelease: !storeAt, status, number, publicBeta, storeAt,
        githubUrl: r.html_url ? releaseLink(r.html_url) : `https://github.com/${REPO}/releases/tag/${encodeURIComponent(tag)}`,
        url: `/changelog/${version}`,
        notesHash,
        ...parsed,
      };
    })
    .sort((a, b) => (Date.parse(b.publishedAt) || 0) - (Date.parse(a.publishedAt) || 0));
  const latest = rows.find(r => r.storeAt);
  const badges = { testflight: "TestFlight", historical: "TestFlight only", pre: "Pre-release" };
  for (const row of rows) {
    row.latest = row === latest;
    row.badge = badges[row.status];
  }
  return rows;
}

function releaseMeta(release) {
  const badges = [
    release.latest ? '<span class="cl-badge cl-latest">Latest</span>' : "",
    release.badge ? `<span class="cl-badge cl-pre">${esc(release.badge)}</span>` : "",
  ].join("");
  const date = release.dateLabel
    ? `<time datetime="${esc(release.publishedAt)}">${esc(release.dateLabel)}</time>`
    : "";
  return `<span class="cl-meta">${badges}${date}</span>`;
}

// Keep navigation breadcrumbs in the full note, but lead the preview with the change.
function releaseNote(text, { preview = false } = {}) {
  const path = text.match(/^([^—]+ · [^—]+) — /u);
  if (!path) return renderInline(text);
  const change = renderInline(text.slice(path[0].length));
  if (preview) return change;
  const location = path[1].replaceAll(" · heart · ", " → ♡ ").replaceAll(" · ", " → ");
  return `<span class="cl-location">${esc(location)}</span> ${change}`;
}

function changeKind(title) {
  return esc(title.toLowerCase().replace(/^what's new$/u, "new").replace(/^fixes$/u, "fixed"));
}

function renderReleaseSections(release) {
  const parts = [];
  for (const para of release.intro) {
    parts.push(`      <p class="cl-intro">${renderInline(para)}</p>`);
  }
  const jumps = [];
  for (const [index, sec] of release.sections.entries()) {
    const id = `notes-${index + 1}`;
    const kind = changeKind(sec.title);
    jumps.push(`<a data-kind="${kind}" href="#${id}">${esc(sec.title)} <span>${sec.items.length}</span></a>`);
    const items = sec.items
      .map((item) => {
        const label = `Open pull request #${item.pr} on GitHub`;
        const prTag = item.prUrl
          ? `<a class="cl-pr" href="${esc(item.prUrl)}" aria-label="${label}" title="${label}">${EXTERNAL_ARROW}</a>`
          : "";
        return `          <li${item.anchor ? ' id="' + item.anchor + '"' : ""}>${releaseNote(item.text)}${prTag}</li>`;
      })
      .join("\n");
    parts.push(`      <section class="cl-group" data-kind="${kind}" id="${id}">
        <h2>${esc(sec.title)}</h2>
        <ul class="cl-list">
${items}
        </ul>
      </section>`);
  }
  if (jumps.length > 1) {
    parts.unshift(`      <nav class="cl-jumps" aria-label="Jump to changes">${jumps.join("")}</nav>`);
  }
  if (parts.length === 0) {
    parts.push(`      <p class="cl-intro">Release notes are published on <a href="${esc(release.githubUrl)}">GitHub</a>.</p>`);
  }
  return parts.join("\n");
}

function renderChangelogIndex(releases, { hasMore = false } = {}) {
  const hero = `    <section class="wrap hero plain cl-hero">
      <h1>Changelog</h1>
    </section>`;

  const entries = releases.map(rel => {
    const notes = [...rel.intro, ...rel.sections.flatMap(section => section.items.map(item => item.text))];
    const counts = rel.sections.map(({ title, items }) => {
      const label = changeKind(title);
      return `<span data-kind="${label}">${items.length} ${label}</span>`;
    }).join("");
    // releaseNote escapes the source first. Strip only the markup it adds, so the
    // attribute decodes to the same text the reader sees, including literal code.
    const channels = rel.installedChannel ?? [rel.storeAt && "store", rel.publicBeta && "testflight"].filter(Boolean).join(" ");
    const search = ` data-channels="${channels}" data-notes="${notes.map(text =>
      releaseNote(text).replace(/<[^>]+>/gu, "")
    ).join("\n")}"`;
    return `    <a class="cl-entry" id="v${esc(rel.version)}" href="${esc(rel.url)}"${search}>
      <span class="cl-aside">
        <span class="cl-ver">${esc(rel.version)}</span>
        ${releaseMeta(rel)}
      </span>
      <span class="cl-excerpt">
        <span class="cl-highlight">${releaseNote(notes[0] || "Release on GitHub", { preview: true })}</span>
        <span class="cl-counts">${counts}</span>
      </span>
    </a>`;
  }).join("\n");
  const filters = releases.length ? `
      <div class="cl-tools" data-default="${releases.some(r => r.latest) ? "store" : "all"}" hidden>
        <span class="cl-total" role="status"></span>
        <button class="cl-clear cl-channel" type="button" title="Show all releases" aria-label="Show all releases" hidden><span></span> ×</button>
        <button class="cl-clear cl-query" type="button" title="Clear filter" aria-label="Clear filter" hidden><span></span> ×</button>
        <button class="icon-link" type="button" popovertarget="cl-filter" aria-label="Filter releases" title="Filter releases">
          <svg class="ic" viewBox="0 0 24 24" width="20" height="20" aria-hidden="true"><path d="M3 6h18M6 12h12M10 18h4" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"/></svg>
        </button>
        <div id="cl-filter" popover class="report-field">
          <label for="cl-channel">Distribution</label>
          <select id="cl-channel">
            <option value="all">All releases</option>
            <option value="store">App Store</option>
            <option value="testflight">TestFlight</option>
          </select>
          <label for="cl-query">Search releases</label>
          <input id="cl-query" type="search" placeholder="Version or keyword" autocomplete="off" autofocus>
        </div>
      </div>` : "";

  const moreLink = hasMore
    ? `\n    <div class="cl-links">\n      <a href="${SITE_ORIGIN}/changelog">Older releases on xenonbrowser.com</a>\n    </div>`
    : "";
  const content = `    <div class="wrap cl-feed">${filters}
${entries || '<p class="cl-empty">No releases published yet.</p>'}${moreLink}
    </div>`;
  return {
    path: "/changelog",
    title: "Changelog · Xenon Browser",
    description: "Release notes and version history for Xenon Browser on iPhone, iPad, and iPhone Duo.",
    hero,
    content,
  };
}

function renderReleasePage(release, index, releases) {
  const newer = index > 0 ? releases[index - 1] : null;
  const older = index < releases.length - 1 ? releases[index + 1] : null;
  const hero = `    <section class="wrap hero plain cl-hero">
      <a class="cl-back" href="/changelog">&larr; All releases</a>
      <h1>Xenon ${esc(release.version)}</h1>
      ${releaseMeta(release)}
    </section>`;

  const compareLink = release.compareUrl
    ? `<a href="${esc(release.compareUrl)}">Full diff on GitHub</a>`
    : "";

  const navLinks = [];
  if (older) {
    navLinks.push(`<a class="cl-pager-link" href="${esc(older.url)}"><span class="cl-pager-k">Previous</span><span class="cl-pager-v">Xenon ${esc(older.version)}</span></a>`);
  }
  if (newer) {
    navLinks.push(`<a class="cl-pager-link cl-pager-next" href="${esc(newer.url)}"><span class="cl-pager-k">Next</span><span class="cl-pager-v">Xenon ${esc(newer.version)}</span></a>`);
  }

  const installed = release.installedBuild
    ? ` data-installed="${esc(release.installedChannel)}:${esc(release.version)}:${esc(release.installedBuild)}"` : "";
  const content =
    `    <article class="wrap cl-single"${installed}>\n` +
    `${renderReleaseSections(release)}\n` +
    `      <div class="cl-links">\n` +
    `        <a href="${esc(release.githubUrl)}">Release on GitHub</a>\n` +
    (compareLink ? `        ${compareLink}\n` : "") +
    (release.status === "testflight" ? `        <a href="https://testflight.apple.com/join/JKPsp9T6">Join TestFlight beta</a>\n` : "") +
    `      </div>\n` +
    (navLinks.length
      ? `      <nav class="cl-pager" aria-label="Adjacent releases">\n        ${navLinks.join("\n        ")}\n      </nav>\n`
      : "") +
    `    </article>`;

  return {
    title: `Xenon ${release.version} · Changelog · Xenon Browser`,
    description: `What's new in Xenon Browser ${release.version}${release.dateLabel ? ` (${release.dateLabel})` : ""}.`,
    path: release.url,
    hero,
    content,
  };
}

function wrapLayout(layout, { title, description, hero, content, current, path, noindex = false }) {
  // The global beta invitation is unrelated to a particular release.
  if (current === "changelog") layout = layout.replace(/<a\b[^>]*href="https:\/\/testflight\.apple\.com[^"]*"[^>]*>[\s\S]*?<\/a>/gu, "");
  let html = layout
    .replaceAll("{{title}}", esc(title))
    .replaceAll("{{description}}", esc(description))
    .replace("{{hero}}", () => hero)
    .replace("{{content}}", () => content);
  const headExtras = [];
  // Changelogs already use a dark palette, including when opened from the app bundle.
  if (current === "changelog") headExtras.push('  <meta name="darkreader-lock">');
  if (noindex) headExtras.push('  <meta name="robots" content="noindex">');
  if (path) {
    const address = esc(SITE_ORIGIN + path);
    headExtras.push(`  <link rel="canonical" href="${address}">`, `  <meta property="og:url" content="${address}">`);
  }
  if (headExtras.length) {
    html = html.replace(
      '  <link rel="stylesheet" href="/style.css">',
      `${headExtras.join("\n")}\n  <link rel="stylesheet" href="/style.css">`
    );
  }
  if (current) html = html.replace(`href="/${current}"`, `href="/${current}" aria-current="page"`);
  return html;
}

/** Reads JSON, failing on an error status and after 15 seconds, so a stalled server cannot hold a deployment. */
async function fetchJson(url, headers) {
  const response = await fetch(url, { headers, signal: AbortSignal.timeout(15_000) });
  if (!response.ok) throw new Error(`${url} returned ${response.status}`);
  return response.json();
}

export async function fetchReleases() {
  const headers = {
    Accept: "application/vnd.github+json",
    "User-Agent": "xenonbrowser-site-build",
  };
  if (process.env.GITHUB_TOKEN) headers.Authorization = `Bearer ${process.env.GITHUB_TOKEN}`;
  const releases = [];
  for (let page = 1; ; page++) {
    const batch = await fetchJson(`https://api.github.com/repos/${REPO}/releases?per_page=100&page=${page}`, headers);
    releases.push(...batch);
    if (batch.length < 100) return releases;
  }
}

/** The releases in the changelog xenonbrowser.com serves now. */
export async function publishedReleases() {
  return (await fetchJson(`${SITE_ORIGIN}/changelog/index.json`)).releases;
}

/**
 * Whether the commit at HEAD in `siteDir`'s checkout changed what the site builds from: the site itself, including the
 * package.json that pins @xenonbrowser/design, and the repository's pnpm lockfile and workspace, which hold that pin's
 * resolution. A failed diff, such as a shallow clone without HEAD^, counts as changed.
 */
export function siteChanged(siteDir) {
  return spawnSync("git", ["diff", "--quiet", "HEAD^", "HEAD", "--", ".", "../pnpm-lock.yaml", "../pnpm-workspace.yaml"],
    { cwd: siteDir }).status !== 0;
}

// A new TestFlight build can revise the notes without changing the version.
export function wantsBuild({ changed, releases, published }) {
  if (changed) return true;
  const expected = manifestFor(normalizeReleases(releases)).releases;
  return expected.length !== published.length || expected.some((row, i) =>
    Object.keys(row).some(key => row[key] !== published[i]?.[key]));
}

export function loadFallbackReleases() {
  return JSON.parse(readFileSync(source("releases.json"), "utf8"));
}

export function normalizeIntakeOrigin(value) {
  const trimmed = String(value ?? "").trim();
  if (!trimmed) return "";
  try {
    const parsed = new URL(trimmed);
    return parsed.protocol === "https:" && parsed.hostname ? parsed.origin : "";
  } catch {
    return "";
  }
}

/**
 * Fails a build whose support form posts to an origin that vercel.json's connect-src leaves out: browsers would block
 * every report.
 */
function requireIntakeAllowed(origin) {
  const { headers } = JSON.parse(readFileSync(new URL("vercel.json", import.meta.url), "utf8"));
  const [, sources] = JSON.stringify(headers).match(/connect-src ([^;"]*)/u) ?? [];
  // A source is an exact origin or https://*.<domain>, the two forms this site uses.
  const allowed = sources?.split(" ").some((source) => source === origin
    || (source.startsWith("https://*.") && origin.endsWith(source.slice("https://*".length))));
  if (!allowed) throw new Error(`XENON_INTAKE_ORIGIN ${origin} is not in the connect-src of site/vercel.json`);
}

function renderLayout(contributions = false, launched = false) {
  const iconLink = (href, label, title, path) => `<a class="icon-link" href="${href}" aria-label="${label}" title="${title}">
            <svg class="ic" viewBox="0 0 24 24" width="18" height="18" aria-hidden="true">${path}</svg>
          </a>`;
  const heart = contributions ? iconLink("/contribute", "Support Xenon", "Support Xenon",
    '<path fill="none" stroke="currentColor" stroke-width="1.8" stroke-linejoin="round" d="M12 21 3.5 12.4C-1.5 6.7 6.2-.6 12 5.7 17.8-.6 25.5 6.7 20.5 12.4Z"/>') : "";
  const github = iconLink(`https://github.com/${REPO}`, "Xenon Browser on GitHub", "GitHub repository",
    '<path fill="currentColor" d="M12 2C6.477 2 2 6.484 2 12.017c0 4.425 2.865 8.18 6.839 9.504.5.092.682-.217.682-.483 0-.237-.008-.868-.013-1.703-2.782.605-3.369-1.343-3.369-1.343-.454-1.158-1.11-1.466-1.11-1.466-.908-.62.069-.608.069-.608 1.003.07 1.53 1.032 1.53 1.032.892 1.53 2.341 1.088 2.91.832.092-.647.35-1.088.636-1.338-2.22-.253-4.555-1.113-4.555-4.951 0-1.093.39-1.988 1.029-2.688-.103-.253-.446-1.272.098-2.65 0 0 .84-.27 2.75 1.026A9.564 9.564 0 0 1 12 6.844a9.59 9.59 0 0 1 2.504.337c1.909-1.296 2.747-1.027 2.747-1.027.546 1.379.202 2.398.1 2.651.64.7 1.028 1.595 1.028 2.688 0 3.848-2.339 4.695-4.566 4.943.359.309.678.92.678 1.855 0 1.338-.012 2.419-.012 2.747 0 .268.18.58.688.482A10.02 10.02 0 0 0 22 12.017C22 6.484 17.522 2 12 2Z"/>');
  return applyLaunch(template("layout.html"), launched).replaceAll("{{contributionLink}}", heart).replaceAll("{{githubLink}}", github);
}

const EXTERNAL_ARROW = `<svg class="arrow" viewBox="0 0 16 16" width="14" height="14" aria-hidden="true"><path fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round" d="M4.5 11.5 11.5 4.5M6 4.5h5.5V10"/></svg>`;

function renderContributionPage(env) {
  const choices = [
    { key: "ONCE", period: "once", label: "Choose a one-time amount" },
    ...[3, 5, 10].map((amount) => ({ key: `MONTHLY_${amount}`, period: "month", amount })),
    ...[30, 50, 100].map((amount) => ({ key: `ANNUAL_${amount}`, period: "year", amount })),
  ].map((choice) => ({ ...choice, url: env[`XENON_STRIPE_${choice.key}`]?.trim() }))
    .filter(({ url }) => /^https:\/\/buy\.stripe\.com\/(?:test_)?[a-zA-Z0-9]+$/u.test(url))
    // A changelog rebuild can run between staging live URLs and approving publication.
    .filter(({ url }) => url.includes("/test_")
      ? env.VERCEL_ENV !== "production"
      : env.XENON_STRIPE_ENABLED === "1");

  // A reused destination can't represent two different prices. Hide both until corrected.
  const groups = { once: [], month: [], year: [] };
  for (const choice of choices) {
    if (choices.filter((other) => other.url === choice.url).length !== 1) continue;
    const once = choice.period === "once";
    const label = once ? choice.label
      : `<span class="tip-price"><span class="tip-amount">$${choice.amount}</span> <span class="tip-period">/ ${choice.period}</span></span>`;
    groups[choice.period].push(
      `<a class="cta-pill ${once ? "tip-once-cta" : "tip-pill"}" href="${esc(choice.url)}">${label}${EXTERNAL_ARROW}</a>`
    );
  }
  const recurringGroups = [
    ["Monthly", groups.month],
    ["Annual", groups.year],
  ]
    .filter(([, items]) => items.length)
    .map(([heading, items]) => `<div class="tip-group">
            <h3>${heading}</h3>
            <div class="tip-prices">${items.join("\n              ")}</div>
          </div>`)
    .join("\n          ");
  if (!groups.once.length && !recurringGroups) return null;
  const sections = [];
  if (groups.once.length) {
    sections.push(`<section class="tip-section tip-section-once">
        <div class="tip-copy">
          <h2>One-time tip</h2>
          <p>Enter your amount in USD on Stripe. This tip never renews.</p>
        </div>
        <div class="tip-actions">
          ${groups.once[0]}
        </div>
      </section>`);
  }
  if (recurringGroups) {
    sections.push(`<section class="tip-section">
        <div class="tip-copy">
          <h2>Recurring tip</h2>
          <p>Each tip renews automatically in USD until you cancel.</p>
        </div>
        <div class="tip-actions tip-cadences">
          ${recurringGroups}
          <p class="tip-portal">Use the customer portal link in your Stripe email to manage or cancel your subscription.</p>
        </div>
      </section>`);
  }
  return {
    title: "Support Xenon · Xenon Browser",
    path: "/contribute",
    current: "contribute",
    description: "Leave a voluntary tip for using Xenon Browser through Stripe.",
    hero: `    <section class="wrap hero plain tip-hero">
      <div>
        <h1>Support Xenon</h1>
        <p class="lead">Enjoy using Xenon? Leave an optional tip through Stripe. ${syncLaunched(env)
          ? "Browsing, Xenon accounts and Sync stay free." : "Browsing and every core feature stay free."}</p>
      </div>
      <div class="pledge-emblem tip-emblem" aria-hidden="true">
        <span class="emblem-glow"></span>
        <img src="/vendor/xenon-design/assets/symbol.svg" alt="" width="180" height="180">
      </div>
    </section>`,
    content: `    <div class="wrap tips">
      ${sections.join("\n      ")}
      <p class="tip-footnote">Website tips go through Stripe and don’t unlock anything in the app. For purchases made in Xenon, see <a href="/support#purchases">in-app purchase help</a>.</p>
    </div>`,
  };
}

const BACK_ARROW = `<svg class="ic back-arrow" viewBox="0 0 16 16" width="14" height="14" aria-hidden="true"><path fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round" d="M12.5 8h-9M7 4.5 3.5 8 7 11.5"/></svg>`;
const FORWARD_ARROW = `<svg class="ic error-route-arrow" viewBox="0 0 16 16" width="14" height="14" aria-hidden="true"><path fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round" d="M3.5 8h9M9 4.5 12.5 8 9 11.5"/></svg>`;
const RELOAD_ICON = `<svg class="ic" viewBox="0 0 24 24" width="18" height="18" aria-hidden="true"><path fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" d="M20 11a8 8 0 1 0 2 5.3M20 4v7h-7"/></svg>`;
const RESET_GAME_ICON = `<svg class="ic" viewBox="0 0 24 24" width="17" height="17" aria-hidden="true"><path fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" d="M4 11a8 8 0 1 1 2 5.3M4 4v7h7"/></svg>`;

const ERROR_DESTINATIONS = [
  { href: "/changelog", name: "Changelog", desc: "Release notes and version history" },
  { href: "/faq", name: "FAQ", desc: "Tabs, privacy, offline reading and purchases" },
  { href: "/privacy", name: "Privacy", desc: "What stays on your device and what leaves it" },
  { href: "/support", name: "Support", desc: "Send a report or troubleshoot a site" },
];

const ERROR_PAGES = [
  {
    file: "404.html",
    status: 404,
    title: "404 · Page not found · Xenon Browser",
    description: "This address doesn’t match a page on xenonbrowser.com.",
    heading: "Page not found",
    leadHtml: 'No page exists at <span data-error-path>this address</span>.',
    secondaryHref: "/support",
    secondaryLabel: "Report a broken link",
    reload: false,
    hud: [
      ["Blocked", "primary", "0"],
      ["Streak", "secondary", "0x"],
      ["Best", "best", "0"],
    ],
    canvasLabel: "Interactive Xenon tracker zapper. Click, tap, or press Space to zap stray trackers.",
  },
  {
    file: "500.html",
    status: 500,
    title: "500 · Something went wrong · Xenon Browser",
    description: "This page couldn’t be loaded right now on xenonbrowser.com.",
    heading: "Something went wrong",
    leadHtml: "This page couldn’t be loaded right now.",
    secondaryHref: "/support",
    secondaryLabel: "Support",
    reload: true,
    hud: [
      ["Core", "primary", "500"],
      ["Zapped", "secondary", "0"],
      ["200 OKs", "best", "0"],
    ],
    canvasLabel: "Interactive Xenon core cooldown game. Click, tap, or press Space to zap glitch packets and cool the core to 200 OK.",
  },
];

function renderErrorPage({ status, title, description, heading, leadHtml, secondaryHref, secondaryLabel, reload, hud, canvasLabel }) {
  const reloadButton = reload
    ? `\n          <button type="button" class="icon-link error-reload" data-reload aria-label="Reload page" title="Reload page">${RELOAD_ICON}</button>`
    : "";
  const stats = hud
    .map(([label, slot, initial]) =>
      `          <span class="error-stat"><span>${esc(label)}</span><strong data-game-${slot}>${esc(initial)}</strong></span>`
    )
    .join("\n");
  const routes = ERROR_DESTINATIONS
    .map(({ href, name, desc }) =>
      `      <a class="error-route" href="${href}">\n` +
      `        <span class="error-route-name">${esc(name)}</span>\n` +
      `        <span class="error-route-desc">${esc(desc)}</span>\n` +
      `        ${FORWARD_ARROW}\n` +
      `      </a>`
    )
    .join("\n");

  return {
    title,
    description,
    noindex: true,
    hero: `    <section class="wrap hero plain error-hero">
      <p class="error-code">${status}</p>
      <h1>${esc(heading)}</h1>
      <p class="lead">${leadHtml}</p>
      <div class="error-actions">
        <a class="cta-pill" href="/">${BACK_ARROW}<span>Back to home</span></a>${reloadButton}
        <a class="ghost-link" href="${secondaryHref}">${esc(secondaryLabel)}</a>
      </div>
    </section>`,
    content: `    <section class="wrap error-arcade" data-error-game="${status}">
      <div class="error-hud">
        <div class="error-stats">
${stats}
        </div>
        <p class="error-status" role="status"></p>
        <button type="button" class="icon-link error-reset" data-game-reset aria-label="Reset game" title="Reset game">${RESET_GAME_ICON}</button>
      </div>
      <canvas class="error-canvas" tabindex="0" role="application" aria-label="${esc(canvasLabel)}"></canvas>
      <script src="/error-game.js" defer></script>
    </section>
    <nav class="wrap error-routes" aria-label="Pages on xenonbrowser.com">\n${routes}\n    </nav>`,
  };
}

/** A page template's hero and content, which its <!--main--> line separates. */
export function splitPage(html, file) {
  const parts = html.split(/<!--main-->\r?\n/u).map((part) => part.trimEnd());
  if (parts.length !== 2) throw new Error(`${file} needs exactly one <!--main--> line between its hero and its content`);
  return parts;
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

  const releases = normalizeReleases(options.releases ?? loadFallbackReleases(), sourceLinks(options.sources));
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

function manifestFor(releases) {
  return {
    latest: releases.find(r => r.latest)?.version ?? null,
    releases: releases.map((r) => ({
      version: r.version,
      notesHash: r.notesHash,
      status: r.status,
      publicBeta: r.publicBeta,
      build: r.number,
      storeAt: r.storeAt,
      tag: r.tag,
      publishedAt: r.publishedAt,
      prerelease: r.prerelease,
      url: r.url,
      githubUrl: r.githubUrl,
    })),
  };

}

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
  const previous = normalizeReleases(options.releases ?? loadFallbackReleases(), links);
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
    const [installed] = normalizeReleases([{
      version: current.version,
      tag_name: current.tag || `v${normalizeVersion(current.version)}`,
      published_at: publishedAt,
      body,
    }], links);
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

// Run as a command, not when tests import it.
if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const args = process.argv.slice(2);
  const argValue = (flag) => {
    const idx = args.indexOf(flag);
    return idx !== -1 ? args[idx + 1] : undefined;
  };

  // `--ignore` is Vercel's Ignored Build Step: exit 0 skips the build, 1 runs it. A push that leaves site/ and the
  // pnpm files that pin its design package alone needs none. The release workflow's deploy hook does: it builds
  // main's head, whatever that commit touched, to publish a release's notes, and Vercel does not say which of the two
  // started a build. Not knowing builds.
  if (args[0] === "--ignore") {
    let wanted = true;
    try {
      const changed = siteChanged(fileURLToPath(new URL(".", import.meta.url)));
      if (!changed) {
        const published = await publishedReleases();
        wanted = wantsBuild({ changed, releases: await fetchReleases(), published });
      }
    } catch (err) {
      console.warn(`[site/build] Building, as what is published could not be read: ${err.message}`);
    }
    process.exit(wanted ? 1 : 0);
  }

  const appBundleDir = argValue("--app-bundle");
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
    const version = argValue("--version");
    const tag = argValue("--tag");
    const notesFile = argValue("--notes-file");
    const limitArg = argValue("--limit");
    const limit = limitArg ? Number.parseInt(limitArg, 10) : 4;
    const current =
      version || tag
        ? {
            version: version || normalizeVersion(tag),
            tag: tag || `v${normalizeVersion(version)}`,
            prerelease: argValue("--prerelease") === "true",
            body: notesFile ? readFileSync(notesFile, "utf8") : "",
          }
        : undefined;
    buildAppBundle(appBundleDir, { releases, current, limit, sources: releaseSources(process.env.FETCH_RELEASES !== "0") });
    process.exit(0);
  }

  const online = process.env.VERCEL || process.env.FETCH_RELEASES === "1";
  // A failed API read must not replace production history with sample data.
  const releases = online ? await fetchReleases() : loadFallbackReleases();
  build(fileURLToPath(new URL("dist", import.meta.url)), { releases, sources: releaseSources(online) });
}
