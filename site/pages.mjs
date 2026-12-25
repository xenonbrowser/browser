// The site's page templates, shared layout and pages other than the changelog, and the pinned
// @xenonbrowser/design package they are drawn with.
import { createRequire } from "node:module";
import { cpSync, readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { REPO, TESTFLIGHT_URL } from "./repository.mjs";

export const SITE_ORIGIN = "https://xenonbrowser.com";
export const source = (name) => fileURLToPath(new URL(`src/${name}`, import.meta.url));

// The pinned @xenonbrowser/design package (site/package.json) supplies the tokens, the Unbounded font and the X
// artwork. Its styles, assets (with the font's licence) and NOTICE.md sit side by side in /vendor/xenon-design/, so
// the stylesheets' relative ../assets/ URLs stay local. Resolved on use: Vercel's Ignored Build Step runs this file
// before installing dependencies.
export const DESIGN_DIR = "vendor/xenon-design";
export const DESIGN_FILES = { styles: "src/styles", assets: "src/assets", "NOTICE.md": "NOTICE.md" };
export const designRoot = () => dirname(createRequire(import.meta.url).resolve("@xenonbrowser/design/package.json"));

/** The installed package file served at `name` (such as vendor/xenon-design/styles/tokens.css), if it is one. */
export function designFile(name, root = designRoot) {
  const [top, ...rest] = name.startsWith(`${DESIGN_DIR}/`) ? name.slice(DESIGN_DIR.length + 1).split("/") : [];
  return Object.hasOwn(DESIGN_FILES, top ?? "") ? join(root(), DESIGN_FILES[top], ...rest) : undefined;
}

export function copyDesign(output) {
  const root = designRoot();
  for (const [to, from] of Object.entries(DESIGN_FILES)) {
    cpSync(join(root, from), join(output, DESIGN_DIR, to), { recursive: true });
  }
}

/**
 * The logo mail apps show beside messages from xenonbrowser.com, which the domain's `default._bimi` DNS record names:
 * the package's X on an opaque square, as SVG Tiny PS. That profile takes a title and decimals, never percentages.
 */
export function bimiLogo() {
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

// Artwork used more than once. A mark is only the path, as each place draws it at its own size.
const TESTFLIGHT_MARK = '<path fill="currentColor" d="M12 10.2a1.8 1.8 0 1 0 0 3.6 1.8 1.8 0 0 0 0-3.6Zm0-8.2c1.15 0 2.05 1.15 1.85 2.45l-.95 5.1a2.6 2.6 0 0 0-1.8 0l-.95-5.1C9.95 3.15 10.85 2 12 2Zm8.66 15c-.58 1-2.02 1.2-3.04.38l-3.95-3.38a2.6 2.6 0 0 0 .9-1.56l4.9 1.72c1.22.43 1.77 1.84 1.19 2.84Zm-17.32 0c-.58-1-.03-2.41 1.19-2.84l4.9-1.72a2.6 2.6 0 0 0 .9 1.56l-3.95 3.38c-1.02.82-2.46.62-3.04-.38Z"/>';
const GITHUB_MARK = '<path fill="currentColor" d="M12 2C6.477 2 2 6.484 2 12.017c0 4.425 2.865 8.18 6.839 9.504.5.092.682-.217.682-.483 0-.237-.008-.868-.013-1.703-2.782.605-3.369-1.343-3.369-1.343-.454-1.158-1.11-1.466-1.11-1.466-.908-.62.069-.608.069-.608 1.003.07 1.53 1.032 1.53 1.032.892 1.53 2.341 1.088 2.91.832.092-.647.35-1.088.636-1.338-2.22-.253-4.555-1.113-4.555-4.951 0-1.093.39-1.988 1.029-2.688-.103-.253-.446-1.272.098-2.65 0 0 .84-.27 2.75 1.026A9.564 9.564 0 0 1 12 6.844a9.59 9.59 0 0 1 2.504.337c1.909-1.296 2.747-1.027 2.747-1.027.546 1.379.202 2.398.1 2.651.64.7 1.028 1.595 1.028 2.688 0 3.848-2.339 4.695-4.566 4.943.359.309.678.92.678 1.855 0 1.338-.012 2.419-.012 2.747 0 .268.18.58.688.482A10.02 10.02 0 0 0 22 12.017C22 6.484 17.522 2 12 2Z"/>';
export const EXTERNAL_ARROW = `<svg class="arrow" viewBox="0 0 16 16" width="14" height="14" aria-hidden="true"><path fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round" d="M4.5 11.5 11.5 4.5M6 4.5h5.5V10"/></svg>`;

export const template = (file) => readFileSync(source(file), "utf8")
  .replaceAll("{{repository}}", REPO)
  .replaceAll("{{testflightUrl}}", TESTFLIGHT_URL)
  .replaceAll("{{testflightMark}}", TESTFLIGHT_MARK)
  .replaceAll("{{githubMark}}", GITHUB_MARK)
  .replaceAll("{{externalArrow}}", EXTERNAL_ARROW);

export const pages = {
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
export const syncLaunched = (env) => env.XENON_SYNC_LAUNCH === "1";
export const applyLaunch = (html, launched) =>
  html.replace(/<!--(pre)?launch-->\n?([\s\S]*?)<!--\/\1launch-->\n?/gu, (_, pre, body) => (Boolean(pre) !== launched ? body : ""));

// What a Xenon Account syncs, shared by the comparison on /sync and the sentence in the privacy policy. A self-hosted
// server syncs all of it and history too.
const SYNC_COLLECTIONS = ["bookmarks", "open tabs", "tab groups", "restore points", "tabs you send"];
export const SYNC_INVENTORY = new Intl.ListFormat("en-GB").format(SYNC_COLLECTIONS);
const syncMark = (yes) => `<td><svg class="ic" viewBox="0 0 24 24" width="20" height="20" role="img" aria-label="${yes ? "Yes" : "No"}"><path d="${yes ? "m5 12.5 4.5 4.5L19 7.5" : "M7 12h10"}"/></svg></td>`;
export const renderSyncComparison = () => [...SYNC_COLLECTIONS.map((name) => [name, true]), ["browsing history", false]]
  .map(([name, account]) => `            <tr><th scope="row">${name[0].toUpperCase()}${name.slice(1)}</th>${syncMark(account)}${syncMark(true)}</tr>`)
  .join("\n");

// The canonical self-hosting guide and operator documentation live with the server, so commands and storage options
// never drift here.
export const SYNC_DOCS = "https://github.com/xenonbrowser/sync/blob/main/docs";

// The support address, written as character references so harvesters that scan the HTML source don't collect it.
const obscure = (text) => Array.from(text, (character) => `&#${character.codePointAt(0)};`).join("");
export const SUPPORT_EMAIL = `<a href="${obscure("mailto:support@xenonbrowser.com")}">${obscure("support@xenonbrowser.com")}</a>`;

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

export function renderSyncClients(clients, env) {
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

export function loadSyncClients() {
  return JSON.parse(readFileSync(source("sync-clients.json"), "utf8")).clients;
}

export function esc(value) {
  return String(value ?? "")
    .replaceAll("&", "&amp;")
    .replaceAll("<", "&lt;")
    .replaceAll(">", "&gt;")
    .replaceAll('"', "&quot;");
}

export function renderInline(text) {
  const escaped = esc(text);
  return escaped
    .replace(/`([^`]+)`/gu, "<code>$1</code>")
    .replace(/\*\*([^*]+)\*\*/gu, "<strong>$1</strong>")
    // A release note escapes punctuation Markdown would read as markup, as in "Settings \> About". The page
    // shows the character and not the backslash, except in code, which is shown as it was written.
    .replace(/<code>.*?<\/code>|\\([!-/:-@[-`{-~])/gu, (match, escaped) => escaped ?? match);
}

export function wrapLayout(layout, { title, description, hero, content, current, path, noindex = false }) {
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
export function requireIntakeAllowed(origin) {
  const { headers } = JSON.parse(readFileSync(new URL("vercel.json", import.meta.url), "utf8"));
  const [, sources] = JSON.stringify(headers).match(/connect-src ([^;"]*)/u) ?? [];
  // A source is an exact origin or https://*.<domain>, the two forms this site uses.
  const allowed = sources?.split(" ").some((source) => source === origin
    || (source.startsWith("https://*.") && origin.endsWith(source.slice("https://*".length))));
  if (!allowed) throw new Error(`XENON_INTAKE_ORIGIN ${origin} is not in the connect-src of site/vercel.json`);
}

export function renderLayout(contributions = false, launched = false) {
  const iconLink = (href, label, title, path) => `<a class="icon-link" href="${href}" aria-label="${label}" title="${title}">
            <svg class="ic" viewBox="0 0 24 24" width="18" height="18" aria-hidden="true">${path}</svg>
          </a>`;
  const heart = contributions ? iconLink("/contribute", "Support Xenon", "Support Xenon",
    '<path fill="none" stroke="currentColor" stroke-width="1.8" stroke-linejoin="round" d="M12 21 3.5 12.4C-1.5 6.7 6.2-.6 12 5.7 17.8-.6 25.5 6.7 20.5 12.4Z"/>') : "";
  const github = iconLink(`https://github.com/${REPO}`, "Xenon Browser on GitHub", "GitHub repository",
    GITHUB_MARK);
  return applyLaunch(template("layout.html"), launched).replaceAll("{{contributionLink}}", heart).replaceAll("{{githubLink}}", github);
}

export function renderContributionPage(env) {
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

export const ERROR_PAGES = [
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

export function renderErrorPage({ status, title, description, heading, leadHtml, secondaryHref, secondaryLabel, reload, hud, canvasLabel }) {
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
