// Release notes from GitHub releases: reading them, and the changelog's pages and index.json.
import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { consistentDistribution, distribution, history, receiptDistribution } from "./distribution.mjs";
import { REPO, TESTFLIGHT_URL } from "./repository.mjs";
import { SITE_ORIGIN, source, esc, renderInline, EXTERNAL_ARROW } from "./pages.mjs";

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

export function sourceLinks(sources = []) {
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

export function normalizeReleases(raw, links = new Map(), { archive = false } = {}) {
  const feed = !archive && raw?.schema === 1 ? raw : null;
  const eligible = (feed?.legacy ?? (Array.isArray(raw) ? raw : []))
    .filter(r => r && !r.draft && /^\d+\.\d+\.\d+(?:-[a-zA-Z0-9.-]+)?$/u.test(normalizeVersion(r.version || r.tag_name || r.tag)))
    .map(r => {
      const version = normalizeVersion(r.version || r.tag_name || r.tag);
      const tag = String(r.tag_name || r.tag || `v${version}`);
      if (!archive && tag !== "v" + version) return null;
      const builds = history(r);
      const selected = archive ? receiptDistribution(builds, r.body) : distribution(builds, tag);
      return selected && { r, tag, version, selected, builds };
    })
    .filter(Boolean);
  // Check GitHub’s own snapshot before overlaying newer Pipeline selections.
  if (!archive && !consistentDistribution(eligible.flatMap(row => row.builds), { allowLegacy: true })) {
    for (const { selected } of eligible) if (selected.status === "testflight") selected.status = "historical";
  }
  if (feed) {
    for (const row of feed.versions) {
      const tag = "v" + row.version;
      const old = eligible.find(item => item.tag === tag);
      const store = row.channel === "store";
      const selected = {
        status: store ? "store" : row.active ? "testflight" : "historical",
        number: row.number, publicBeta: row.history.some(h => h.channel === "beta"),
        publicAt: row.releasedAt, storeAt: store ? row.releasedAt : null,
      };
      if (old && old.selected.number === row.number && Boolean(old.selected.storeAt) === store) {
        Object.assign(old.selected, selected);
      } else {
        // The feed can advance before the archived, sectioned copy arrives.
        const items = row.notes.map(n => ({ text: n.text, anchor: "note-" + n.anchor }));
        selected.parsed = { intro: [], sections: [{ title: "Changes", items }], compareUrl: null };
        const entry = { r: {}, tag, version: row.version, selected, builds: [] };
        if (old) Object.assign(old, entry);
        else eligible.push(entry);
      }
    }
  }
  const tags = new Set(eligible.map(row => row.tag));
  const rows = eligible
    .map(({ r, tag, version, selected }) => {
      const { body, number, storeAt, publicAt, publicBeta } = selected;
      const { status } = selected;
      const publishedAt = storeAt || (archive ? r.published_at || r.publishedAt || "" : publicAt);
      const parsed = selected.parsed ?? parseReleaseBody(body);
      // A public release can compare against the last Git tag even if it never shipped.
      if (!archive && parsed.compareUrl) {
        const base = `https://github.com/${REPO}`;
        const from = parsed.compareUrl.split("/").at(-1).split("...")[0];
        if (parsed.compareUrl !== `${base}/commits/${tag}` &&
            !(tags.has(from) && parsed.compareUrl === `${base}/compare/${from}...${tag}`)) parsed.compareUrl = null;
      }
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
        githubUrl: archive && r.html_url ? releaseLink(r.html_url) : `https://github.com/${REPO}/releases/tag/${encodeURIComponent(tag)}`,
        url: `/changelog/${version}`,
        notesHash,
        ...parsed,
      };
    });
  rows.sort((a, b) => (Date.parse(b.publishedAt) || 0) - (Date.parse(a.publishedAt) || 0));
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

export function renderChangelogIndex(releases, { hasMore = false } = {}) {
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

export function renderReleasePage(release, index, releases) {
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
    (release.status === "testflight" ? `        <a href="${TESTFLIGHT_URL}">Join TestFlight beta</a>\n` : "") +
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

/** Reads JSON, failing on an error status and after 15 seconds, so a stalled server cannot hold a deployment. */
async function fetchJson(url, headers) {
  const response = await fetch(url, { headers, signal: AbortSignal.timeout(15_000) });
  if (!response.ok) {
    const limited = response.headers.get("x-ratelimit-remaining") === "0" ? ", GitHub's request limit for this address is used up" : "";
    throw new Error(`${url} returned ${response.status}${limited}`);
  }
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

export function manifestFor(releases) {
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

// Pipeline names the exact public builds. Never publish an upload or a draft
// from the release list just because its version matches.
export async function publicFeed(url) {
  const endpoint = new URL(url);
  if (endpoint.protocol !== "https:" || endpoint.username || endpoint.password || endpoint.search || endpoint.hash) {
    throw new Error("Expected an anonymous HTTPS changelog feed");
  }
  const response = await fetch(url, { redirect: "error", cache: "no-store", signal: AbortSignal.timeout(15000) });
  if (!response.ok) throw new Error("Public feed HTTP " + response.status);
  const feed = await response.json();
  const valid = row => ["beta", "store"].includes(row.channel) && typeof row.number === "string" &&
    /^\d+(?:\.\d+)*$/u.test(row.number) && Date.parse(row.releasedAt) <= Date.now();
  if (feed?.schema !== 1 || !Array.isArray(feed.versions) ||
      new Set(feed.versions.map(v => v.version)).size !== feed.versions.length) throw new Error("Invalid public feed");
  for (const row of feed.versions) {
    if (!/^\d+\.\d+\.\d+$/u.test(row.version) || !valid(row) || typeof row.active !== "boolean" ||
        !Array.isArray(row.notes) || !Array.isArray(row.history) || !row.history.every(valid) ||
        !row.history.some(h => h.channel === row.channel && h.number === row.number && h.releasedAt === row.releasedAt) ||
        row.notes.some(n => !n.text?.trim() || !/^[a-f0-9]{32}$/u.test(n.anchor))) throw new Error("Invalid public release");
  }
  // Apple keeps older betas open, but the public link installs only the newest version.
  const [newest] = feed.versions.map(v => v.version).sort((a, b) => b.localeCompare(a, "en", { numeric: true }));
  for (const row of feed.versions) row.active &&= row.version === newest;
  return feed;
}
