import { after, before, describe, test } from "node:test";
import assert from "node:assert/strict";
import { existsSync, statSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { join, relative } from "node:path";
import { observation, publication } from "./distribution.mjs";
import { tmpdir } from "node:os";
import { defineDesignCheckConfig, launchPinnedBrowser, runBrowserAudit, runSourceAudit, VIEWPORT_MATRIX } from "@xenonbrowser/design/check";

import { build, buildAppBundle, buildWanted, fetchReleases, normalizeIntakeOrigin, parseReleaseBody, publishedReleases, releasesFor, siteChanged, splitPage, wantsBuild } from "./build.mjs";
import { makeTempRepo } from "../scripts/test-helpers.mjs";
import { message as supportMessage, send as sendSupportReport } from "./src/support.js";

function collectHtml(root, dir = root) {
  const files = [];
  for (const entry of readdirSync(dir, { withFileTypes: true })) {
    const full = join(dir, entry.name);
    if (entry.isDirectory()) files.push(...collectHtml(root, full));
    else if (entry.name.endsWith(".html")) files.push(relative(root, full));
  }
  return files.sort();
}

const output = mkdtempSync(join(tmpdir(), "xenon-site-"));
const read = (file) => readFileSync(join(output, file), "utf8");
const stripeLinks = {
  XENON_STRIPE_ONCE: "https://buy.stripe.com/test_A",
  XENON_STRIPE_MONTHLY_3: "https://buy.stripe.com/test_B",
  XENON_STRIPE_MONTHLY_5: "https://buy.stripe.com/test_C",
  XENON_STRIPE_MONTHLY_10: "https://buy.stripe.com/test_D",
  XENON_STRIPE_ANNUAL_30: "https://buy.stripe.com/test_E",
  XENON_STRIPE_ANNUAL_50: "https://buy.stripe.com/test_F",
  XENON_STRIPE_ANNUAL_100: "https://buy.stripe.com/test_G",
};
build(output, { env: stripeLinks });
const pages = collectHtml(output);
after(() => rmSync(output, { recursive: true, force: true }));

// The Xenon Sync launch variant, with desktop listings enabled. Only the verified listing with a clean HTTPS URL is
// public; the phone listing stays hidden because phone listings are not enabled.
const syncListings = [
  { id: "verified", kind: "desktop", name: "Firefox", status: "verified", url: "https://addons.example/xenon-sync", syncs: ["bookmarks", "tabs"], setup: ["Install the extension."] },
  { id: "pending", kind: "desktop", name: "Pending Browser", status: "pending", url: "https://pending.example/xenon-sync" },
  { id: "rejected", kind: "desktop", name: "Rejected Browser", status: "rejected", url: "https://rejected.example/xenon-sync" },
  { id: "missing", kind: "desktop", name: "Missing Browser", status: "verified", url: null },
  { id: "tracked", kind: "desktop", name: "Tracked Browser", status: "verified", url: "https://tracked.example/xenon-sync?ref=site" },
  { id: "empty-query", kind: "desktop", name: "Empty Query Browser", status: "verified", url: "https://empty.example/xenon-sync?" },
  { id: "phone", kind: "phone", name: "Xenon Browser", status: "verified", url: "https://apps.example/xenon" },
];
const launchEnv = { ...stripeLinks, XENON_SYNC_LAUNCH: "1", XENON_SYNC_DESKTOP: "1" };
const launchOutput = mkdtempSync(join(tmpdir(), "xenon-site-launch-"));
build(launchOutput, { env: launchEnv, syncClients: syncListings });
after(() => rmSync(launchOutput, { recursive: true, force: true }));
const appBundle = mkdtempSync(join(tmpdir(), "xenon-app-bundle-"));
buildAppBundle(appBundle);
after(() => rmSync(appBundle, { recursive: true, force: true }));
const variants = [["prelaunch", output], ["launch", launchOutput]];
const readFrom = (root, file) => readFileSync(join(root, file), "utf8");

// The privacy policy says this site loads nothing from other sites.
for (const [variant, root] of variants) {
  for (const page of collectHtml(root)) {
    test(`${variant} ${page} loads every script, style and image from this site`, () => {
      const html = readFrom(root, page);
      const css = readFrom(root, "style.css");
      const loads = [
        ...html.matchAll(/<(?:script|img|iframe|video|audio|source)\b[^>]*\bsrc="([^"]*)"/gu),
        ...html.matchAll(/<(?:source|img|video)\b[^>]*\b(?:srcset|poster)="([^"]*)"/gu),
        ...html.matchAll(/<link\b[^>]*\bhref="([^"]*)"/gu),
        ...css.matchAll(/url\(\s*["']?([^"')]*)/gu),
        ...css.matchAll(/@import\s+["']([^"']*)/gu),
      ]
        .filter((match) => !/\brel="canonical"/u.test(match[0]))
        .map((match) => match[1]);
      assert.ok(loads.length > 0);
      for (const url of loads) {
        assert.match(url, /^\/(?!\/)/u, url);
        if (url.startsWith("/shots/")) assert.ok(existsSync(join(root, url)), `Missing ${url} on ${page}`);
      }
    });

    test(`${variant} ${page} fills every placeholder in the layout`, () => {
      assert.doesNotMatch(readFrom(root, page), /\{\{\w+\}\}|<!--\/?(?:pre)?launch-->/u);
    });
  }
}

// Every link within the site reaches a built page, and every fragment an element on it, in both variants.
test("site links and fragments resolve in the prelaunch and launch builds", () => {
  for (const [variant, root] of variants) {
    for (const page of collectHtml(root)) {
      const html = readFrom(root, page);
      for (const [, href] of html.matchAll(/<a\b[^>]*\bhref="((?:\/(?!\/)|#)[^"]*)"/gu)) {
        const [path, fragment] = href.split("#");
        const file = !path ? page
          : [`${path.slice(1)}.html`, join(path.slice(1), "index.html"), path.slice(1)]
            .find((name) => existsSync(join(root, name)) && statSync(join(root, name)).isFile());
        assert.ok(file, `${variant} ${page}: ${href}`);
        if (fragment) assert.match(readFrom(root, file), new RegExp(`\\bid="${fragment}"`, "u"), `${variant} ${page}: ${href}`);
      }
    }
  }
});

const SYNC_DOCS = "https://github.com/xenonbrowser/sync/blob/main/docs";
const main = (html) => html.split("<main>")[1].split("</main>")[0];
const launchPage = (name) => {
  assert.ok(existsSync(join(launchOutput, name)), `The launch builds ${name}`);
  return readFrom(launchOutput, name);
};

test("before the Xenon Sync launch the site keeps its shipping disclosures and neither names nor links to Xenon Sync", () => {
  assert.ok(!pages.includes("sync.html"));
  for (const page of pages) {
    assert.doesNotMatch(read(page), /href="\/sync|account\.xenonbrowser\.com|status\.xenonbrowser\.com|github\.com\/xenonbrowser\/sync/u, page);
    // Copy counts too: "sync" as a verb describes the app's own receipts, so only the product's names are refused.
    assert.doesNotMatch(read(page), /Xenon Accounts?\b/iu, page);
    // Exempt just the two independent iCloud controls in their disclosures.
    const html = read(page);
    const publicCopy = page === "privacy.html" ? html
      .replace("In versions with Sync Stats with iCloud,", "")
      .replace("In versions that offer <strong>Sync Feedback with iCloud</strong>,", "") : html;
    assert.doesNotMatch(publicCopy, /\bSync\b/u, page);
  }
  const privacy = read("privacy.html");
  assert.match(privacy, /Xenon Browser has no account/u);
  assert.doesNotMatch(privacy, /id="sync"/u);
});

test("the Xenon Sync launch adds /sync to the navigation and explains accounts, recovery and the service's view", () => {
  const sync = launchPage("sync.html");
  const privacy = launchPage("privacy.html");
  for (const page of collectHtml(launchOutput)) {
    const html = readFrom(launchOutput, page);
    assert.match(html.split("<header")[1].split("</header>")[0], /href="\/sync"/u, page);
    assert.match(html.split("<footer")[1].split("</footer>")[0], /href="\/sync"/u, page);
  }
  assert.match(sync, /<a href="\/sync" aria-current="page">Sync<\/a>/u);
  for (const [label, href] of [["Open Xenon Account", "https://account.xenonbrowser.com"], ["Xenon Sync service status", "https://status.xenonbrowser.com"]]) {
    assert.match(sync, new RegExp(`<a class="icon-link" href="${href}" aria-label="${label}" title="[^"]+">\\s*<svg`, "u"));
  }

  // The comparison and the policy name the same collections, and history is the one only a self-hosted server syncs.
  const synced = Array.from(main(sync).matchAll(/<th scope="row">([^<]+)<\/th><td><svg[^>]*aria-label="(Yes|No)".*?<td><svg[^>]*aria-label="(Yes|No)"/gu), ([, name, account, server]) => [name.toLowerCase(), account, server]);
  const inventory = main(privacy).match(/A Xenon Account syncs ([^.]+)\./u)?.[1].split(/, | and /u);
  assert.deepEqual(synced, [...inventory.map((name) => [name, "Yes", "Yes"]), ["browsing history", "No", "Yes"]]);
  assert.ok(inventory.includes("tab groups"));
  assert.match(main(privacy), /self-hosted server<\/a> can also sync history\./u);
  for (const html of [main(sync), main(privacy)]) {
    assert.match(html, /passkey, Apple, Google or GitHub/u);
    assert.match(html, /after you approve it in the Xenon Sync extension/u);
  }
  assert.match(main(sync), /Those sites see your IP address/u);
  assert.match(main(sync), /sign in and use it to connect one/u);
  assert.match(main(privacy), /Your IP address, if you check for dead links/u);
  assert.doesNotMatch(privacy, /Xenon Browser has no account|Nothing leaves your device/u);
  for (const disclosure of [/keyed fingerprint/u, /That you signed in and when/u, /The service can read<\/h3>\s*<ul>\s*<li>Your account name and picture/u,
    /last connected and last sent a change/u, /up to 12 hours/u, /email code, 15 minutes/u, /Convex/u, /Resend/u, /rounded down to tens/u,
    /expire after 7 days/u, /One random internal ID stays/u, /random IDs for 35 days, or longer/u, /US for 30 days/u, /US for 12 months/u, /never linked to a Xenon Account/u, /This site has no sign-in/u]) {
    assert.match(main(privacy), disclosure);
  }
  assert.match(main(sync), /If you lose every connected browser and your recovery kit, your synced data can’t be recovered/u);
  assert.match(sync, /Xenon Accounts and Sync are free/u);
  assert.match(launchPage("contribute.html"), /Browsing, Xenon accounts and Sync stay free\./u);

  // Nothing on the launch site tracks a reader or carries an account session into a link.
  for (const page of collectHtml(launchOutput)) {
    const html = readFrom(launchOutput, page);
    for (const [, href] of html.matchAll(/href="(https:[^"]+)"/gu)) {
      if (!href.startsWith("https://buy.stripe.com/")) assert.doesNotMatch(href, /[?]/u, `${page}: ${href}`);
    }
    assert.doesNotMatch(html, /<iframe|<form\b(?![^>]*class="report-form")/u, page);
  }
});

test("the launch links Sync and support to the canonical self-hosting guide without a Xenon Account", () => {
  const sync = main(launchPage("sync.html"));
  const support = main(launchPage("support.html"));
  for (const href of [
    `${SYNC_DOCS}/installation.md#quick-start-one-container-with-sqlite`,
    `${SYNC_DOCS}/installation.md#a-docker-compose-with-prebuilt-images-recommended`,
    `${SYNC_DOCS}/installation.md#updating-and-backups`,
    `${SYNC_DOCS}/installation.md#the-servers-address`,
    `${SYNC_DOCS}/deployment.md#file-storage`,
    `${SYNC_DOCS}/deployment.md#moving-an-installation`,
    `${SYNC_DOCS}/troubleshooting.md`,
  ]) {
    assert.ok(sync.includes(`href="${href}"`), href);
  }
  // The quick start leads, ahead of the PostgreSQL path.
  assert.ok(sync.indexOf("#quick-start-one-container-with-sqlite") < sync.indexOf("#a-docker-compose-with-prebuilt-images"));
  for (const href of ["/sync#self-host", `${SYNC_DOCS}/installation.md`, `${SYNC_DOCS}/troubleshooting.md`]) {
    assert.ok(support.includes(`href="${href}"`), href);
  }
  assert.match(sync, /<h2 id="self-host">Self-host Xenon Sync<\/h2>/u);
  assert.match(sync, /needs no Xenon Account/u);
  assert.match(support, /needs no Xenon Account/u);
  assert.match(sync, /one HTTPS address with no path/u);
  assert.match(sync, /never moves your synced data/u);
  assert.doesNotMatch(sync + support, /(?:requires?|needs?) an? Xenon Account|data (?:moves|migrates|transfers)/iu);
});

test("Xenon Sync lists only verified, enabled apps and extensions with clean HTTPS links", (t) => {
  const listed = (html) => Array.from(main(html).matchAll(/<h4>([^<]+)<\/h4>/gu), ([, name]) => name);

  // Desktop preview: only the verified listing with a clean URL. Phone listings are not enabled.
  const sync = launchPage("sync.html");
  assert.deepEqual(listed(sync), ["Firefox"]);
  assert.match(sync, /<a class="icon-link" href="https:\/\/addons\.example\/xenon-sync" aria-label="Get Xenon Sync for Firefox" title="Get Xenon Sync for Firefox">/u);
  assert.match(sync, /Syncs bookmarks, tabs\./u);
  // Safari drops list semantics from a list without markers unless the role is explicit.
  assert.match(sync, /<ul class="sync-clients" role="list">/u);
  assert.doesNotMatch(sync, /iPhone and iPad|pending\.example|rejected\.example|tracked\.example|empty\.example|apps\.example/u);

  const build2 = (env, syncClients) => {
    const dir = mkdtempSync(join(tmpdir(), "xenon-site-sync-"));
    t.after(() => rmSync(dir, { recursive: true, force: true }));
    build(dir, { env: { XENON_SYNC_LAUNCH: "1", ...env }, syncClients });
    assert.ok(existsSync(join(dir, "sync.html")), "The launch builds /sync");
    return readFrom(dir, "sync.html");
  };
  // Phone listings appear only when enabled on their own.
  assert.deepEqual(listed(build2({ XENON_SYNC_PHONE: "1" }, syncListings)), ["Xenon Browser"]);
  // Accounts only: the shipped fixture publishes no app or extension, even with every kind enabled.
  const accountsOnly = build2({ XENON_SYNC_DESKTOP: "1", XENON_SYNC_PHONE: "1" });
  assert.deepEqual(listed(accountsOnly), []);
  assert.match(accountsOnly, /No Xenon Sync apps or extensions are available yet/u);
});

// The pinned @xenonbrowser/design package supplies the tokens, the Unbounded font and the X artwork. Its shared audit
// fails on hardcoded brand colours, duplicate fonts or logos, missing notices, changed package files and broken local
// asset URLs, nested ones included.
test("the site and the app's offline changelog pass the shared design audit", () => {
  for (const root of [output, launchOutput, appBundle]) {
    const { findings } = runSourceAudit(defineDesignCheckConfig({
      consumer: "xenonbrowser/browser",
      targets: [],
      sourceAudit: { roots: [root], allowedVendoredDirs: ["vendor/xenon-design"], allowRootRelative: true },
    }));
    // Vercel's clean URLs serve page links such as /privacy from privacy.html.
    assert.deepEqual(findings.filter((finding) => !/ in <a>$/u.test(finding.message)), [], root);
  }
});

// Mail apps drop the sender logo without a word when it leaves SVG Tiny PS, so a design update must not bring in
// percentages, filters or other elements the profile refuses.
test("the sender logo for mail apps stays within SVG Tiny PS", () => {
  assert.ok(existsSync(join(output, "bimi.svg")), "The site serves /bimi.svg");
  const logo = read("bimi.svg");
  assert.match(logo, /^<svg xmlns="[^"]+" version="1\.2" baseProfile="tiny-ps" width="512" height="512" viewBox="0 0 800 800">\s*<title>Xenon Browser<\/title>\s*<rect width="800" height="800" fill="#[\da-f]{6}"\/>/u);
  assert.doesNotMatch(logo, /%"|\s(?:filter|style|clip-path|mask|(?:xlink:)?href)=/u);
  const tags = (pattern) => Array.from(logo.matchAll(pattern), ([, name]) => name);
  const allowed = ["svg", "title", "rect", "defs", "linearGradient", "stop", "g", "path"];
  assert.deepEqual(tags(/<(\w+)/gu).filter((name) => !allowed.includes(name)), []);
  assert.deepEqual(tags(/<(\w+)\b[^>]*(?<!\/)>/gu).sort(), tags(/<\/(\w+)>/gu).sort(), "Every element is closed");
  assert.ok(Buffer.byteLength(logo) <= 32 * 1024, "BIMI limits the logo to 32 KB");
});

let sharedBrowser;
before(async () => {
  sharedBrowser = await launchPinnedBrowser();
});
after(async () => {
  await sharedBrowser?.close();
});

const intakeOrigin = "https://cheerful-zebra-124.convex.site";
const headerRules = JSON.parse(readFileSync(new URL("vercel.json", import.meta.url), "utf8")).headers;

function headersFor(pathname) {
  return Object.fromEntries(headerRules
    .filter(({ source }) => source === "/(.*)" || source === pathname)
    .flatMap(({ headers }) => headers.map(({ key, value }) => [key, value])));
}

test("site headers isolate pages and permit only support to contact the intake", () => {
  const global = headersFor("/");
  const csp = global["Content-Security-Policy"];
  assert.match(csp, /(?:^|; )connect-src 'none';/u);
  assert.equal(global["Strict-Transport-Security"], "max-age=63072000; includeSubDomains");
  assert.equal(global["X-Frame-Options"], "DENY");
  assert.equal(global["Cross-Origin-Opener-Policy"], "same-origin");
  assert.equal(global["Cross-Origin-Resource-Policy"], "same-origin");
  assert.deepEqual(headersFor("/support"), {
    ...global, "Content-Security-Policy": csp.replace("connect-src 'none'", `connect-src ${intakeOrigin}`),
  });
});

// Opens a built page as Vercel serves it, with clean URLs and the deployed content security policy. Requests to
// another site go to `external`, and fail without one. `requests` collects the paths asked of this site, and `init`
// runs before the page's own scripts.
async function openPage(t, root, path, { external, init, requests = [], ...options } = {}) {
  const context = await sharedBrowser.browser.newContext(options);
  t.after(() => context.close());
  if (init) await context.addInitScript(init);
  await context.route("**/*", (route) => {
    const { origin, pathname } = new URL(route.request().url());
    if (origin !== "https://site.test") return external ? external(route) : route.abort();
    requests.push(pathname);
    const file = [pathname, `${pathname}.html`, `${pathname}index.html`].map((name) => join(root, name))
      .find((name) => existsSync(name) && statSync(name).isFile());
    return file ? route.fulfill({ path: file, headers: headersFor(pathname) }) : route.fulfill({ status: 404 });
  });
  const page = await context.newPage();
  page.setDefaultTimeout(5000);
  await page.goto(`https://site.test${path}`);
  return page;
}

// WCAG 1.4.4 / 1.4.10: every page reflows at 200% root font size across @xenonbrowser/design's VIEWPORT_MATRIX and
// the iPhone Duo Safari 27.1 viewports without horizontal scrolling.
const DUO_SAFARI_VIEWPORTS = [
  { id: "duo-safari-outer-portrait", width: 382, height: 580, deviceScaleFactor: 2, hasTouch: true, isMobile: true, category: "duo" },
  { id: "duo-safari-outer-landscape", width: 594, height: 368, deviceScaleFactor: 2, hasTouch: true, isMobile: true, category: "duo" },
  { id: "duo-safari-inner-portrait", width: 669, height: 867, deviceScaleFactor: 2, hasTouch: true, isMobile: true, category: "duo" },
  { id: "duo-safari-inner-landscape", width: 951, height: 585, deviceScaleFactor: 2, hasTouch: true, isMobile: true, category: "duo" },
  { id: "duo-safari-split-view", width: 385, height: 571, deviceScaleFactor: 2, hasTouch: true, isMobile: true, category: "duo" },
];
const REFLOW_VIEWPORTS = [...VIEWPORT_MATRIX, ...DUO_SAFARI_VIEWPORTS];

describe("built pages reflow at 200% text without horizontal overflow", () => {
  async function assertLargeTextReflow(label, rootDir, entryPath) {
    const { findings } = await runBrowserAudit(defineDesignCheckConfig({
      consumer: "xenonbrowser/browser",
      targets: [{
        id: `${label}:${entryPath}`,
        kind: "static",
        rootDir,
        entryPath,
        profiles: ["marketing"],
        viewports: REFLOW_VIEWPORTS,
        modes: ["large-text"],
        allowRootRelative: true,
      }],
    }), { sharedBrowser });
    const overflows = findings
      .filter((finding) => finding.rule === "layout-overflow")
      .map((finding) => `${finding.target} @ ${finding.viewport}: ${finding.message}`);
    assert.deepEqual(overflows, []);
    // Navigating between viewports can abort a demo video that index.html started as it came near;
    // the per-page asset check above already verifies every /shots/ file exists in the build.
    const unexpected = findings.filter(
      (finding) => !(finding.rule === "broken-runtime-asset" && /\.mp4: net::ERR_ABORTED$/u.test(finding.message)),
    );
    assert.deepEqual(unexpected, []);
  }

  for (const [label, rootDir] of [["prelaunch", output], ["launch", launchOutput], ["app-bundle", appBundle]]) {
    for (const entryPath of collectHtml(rootDir)) {
      test(`${label} ${entryPath}`, () => assertLargeTextReflow(label, rootDir, entryPath));
    }
  }
});

function checkouts(html) {
  return Array.from(html.matchAll(/<a\b[^>]*href="(https:\/\/buy\.stripe\.com\/[^"]+)"[^>]*>([\s\S]*?)<\/a>/gu),
    ([, url, body]) => [body.replace(/<[^>]+>/gu, " ").replace(/\s+/gu, " ").trim(), url]);
}

test("the header and footer offer the same support and GitHub icons on every page", () => {
  for (const [root, page] of variants.flatMap(([, root]) => collectHtml(root).map((page) => [root, page]))) {
    const html = readFrom(root, page);
    for (const region of ["header", "footer"]) {
      const content = html.split(`<${region}`)[1].split(`</${region}>`)[0];
      const links = [...content.matchAll(/<a\b([^>]+)>([\s\S]*?)<\/a>/gu)];
      if (region === "footer") {
        const reportLinks = links.filter(([, attrs, body]) => /report an issue/iu.test(attrs + body));
        assert.equal(reportLinks.length, 2, page);
        for (const [, attrs] of reportLinks) assert.match(attrs, /href="\/support#send-report"/u, page);
      }
      for (const [href, label] of [
        ["/contribute", "Support Xenon"],
        ["https://github.com/xenonbrowser/browser", "Xenon Browser on GitHub"],
      ]) {
        const matches = links.filter(([, attrs]) => attrs.includes(`href="${href}"`) && attrs.includes(`aria-label="${label}"`));
        assert.equal(matches.length, 1, `${page} ${region} ${label}`);
        assert.match(matches[0][2].trim(), /^<svg\b[\s\S]*<\/svg>$/u);
        assert.match(matches[0][1], /title="[^"]+"/u);
      }
    }
  }
});

test("the app FAQ is reachable with and without website tips and has unique link targets", (t) => {
  const dir = mkdtempSync(join(tmpdir(), "xenon-faq-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  build(dir, { env: {} });
  for (const root of [dir, output]) {
    const load = (name) => readFileSync(join(root, name + ".html"), "utf8");
    assert.ok(existsSync(join(root, "faq.html")), "The static build must serve /faq");
    assert.match(load("faq"), /href="\/faq" aria-current="page"/u);
    for (const page of ["index", "support"]) {
      for (const region of ["header", "footer"]) {
        const html = load(page).split(`<${region}`)[1].split(`</${region}>`)[0];
        assert.match(html, /href="\/faq"/u);
      }
    }
    const faq = load("faq");
    const targets = Array.from(faq.matchAll(/\bid="([^"]+)"/gu), ([, id]) => id);
    assert.equal(new Set(targets).size, targets.length, "Every answer needs a unique destination");
    for (const [, id] of faq.matchAll(/href="#([^"]+)"/gu)) assert.ok(targets.includes(id), id);
    assert.match(faq, /href="\/support#purchases"/u);
  }
});

test("the contribution page offers a one-time tip first, then explicitly renewing USD choices", () => {
  const html = read("contribute.html");
  assert.ok(html.includes('href="/support#purchases"'), "Website contributors need a route to in-app purchase help");
  assert.match(read("support.html"), /id="purchases"/u);
  assert.match(read("support.html").split("<main>")[1].split("</main>")[0], /href="\/contribute"/u);
  assert.match(html, /renews automatically/iu);
  assert.deepEqual(checkouts(html), [
    ["Choose a one-time amount", stripeLinks.XENON_STRIPE_ONCE],
    ["$3 / month", stripeLinks.XENON_STRIPE_MONTHLY_3],
    ["$5 / month", stripeLinks.XENON_STRIPE_MONTHLY_5],
    ["$10 / month", stripeLinks.XENON_STRIPE_MONTHLY_10],
    ["$30 / year", stripeLinks.XENON_STRIPE_ANNUAL_30],
    ["$50 / year", stripeLinks.XENON_STRIPE_ANNUAL_50],
    ["$100 / year", stripeLinks.XENON_STRIPE_ANNUAL_100],
  ]);
});

test("partial Stripe configuration omits invalid or missing choices and hides an empty page", (t) => {
  const dir = mkdtempSync(join(tmpdir(), "xenon-tips-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const invalid = {
    XENON_STRIPE_ENABLED: "1",
    XENON_STRIPE_ONCE: "http://buy.stripe.com/insecure",
    XENON_STRIPE_MONTHLY_3: "https://buy.stripe.com.example.org/wrong",
    XENON_STRIPE_MONTHLY_5: "https://buy.stripe.com/",
    XENON_STRIPE_MONTHLY_10: "https://user@buy.stripe.com/credentials",
    XENON_STRIPE_ANNUAL_30: "https://buy.stripe.com:8443/port",
  };
  const annual = stripeLinks.XENON_STRIPE_ANNUAL_50;
  build(dir, { env: { ...invalid, XENON_STRIPE_ANNUAL_50: annual } });
  const html = readFileSync(join(dir, "contribute.html"), "utf8");
  assert.deepEqual(checkouts(html), [["$50 / year", annual]]);
  assert.doesNotMatch(html, /one-time|monthly/iu);
  const once = "https://buy.stripe.com/ExampleOnce";
  const staged = { ...stripeLinks, VERCEL_ENV: "production", XENON_STRIPE_ONCE: once };
  build(dir, { env: { ...staged, XENON_STRIPE_ENABLED: "1" } });
  const production = readFileSync(join(dir, "contribute.html"), "utf8");
  assert.deepEqual(checkouts(production), [["Choose a one-time amount", once]]);
  assert.doesNotMatch(production, /recurring|subscription/iu);
  const duplicate = { XENON_STRIPE_MONTHLY_5: annual, XENON_STRIPE_ANNUAL_50: annual };
  for (const env of [invalid, duplicate, {}, staged]) {
    build(dir, { env });
    assert.ok(!collectHtml(dir).includes("contribute.html"));
    assert.doesNotMatch(readFileSync(join(dir, "index.html"), "utf8"), /\/contribute/u);
    const support = readFileSync(join(dir, "support.html"), "utf8");
    assert.match(support, /id="purchases"/u);
    assert.doesNotMatch(support, /href="\/contribute"/u);
  }
});

test("custom 404 and 500 error pages are emitted at the site root with noindex and recovery links", () => {
  assert.ok(pages.includes("404.html"));
  assert.ok(pages.includes("500.html"));

  for (const [file, code, heading] of [
    ["404.html", "404", "Page not found"],
    ["500.html", "500", "Something went wrong"],
  ]) {
    const html = read(file);
    assert.match(html, /<meta name="robots" content="noindex">/u, file);
    assert.match(html, new RegExp(`<p class="error-code">${code}</p>`, "u"), file);
    assert.match(html, new RegExp(`<h1>${heading}</h1>`, "u"), file);
    assert.match(html, new RegExp(`data-error-game="${code}"`, "u"), file);
    assert.match(html, /<script src="\/error-game\.js" defer><\/script>/u, file);
    assert.match(html, /<button\b[^>]*data-game-reset[^>]*aria-label="Reset game"[^>]*title="Reset game"/u, file);
    for (const href of ["/", "/changelog", "/faq", "/privacy", "/support"]) {
      assert.ok(html.includes(`href="${href}"`), `${file} missing ${href}`);
    }
  }
  assert.ok(existsSync(join(output, "error-game.js")));

  assert.match(read("404.html"), /data-error-path/u);
  assert.doesNotMatch(read("404.html"), /data-reload/u);
  assert.match(read("500.html"), /<button\b[^>]*data-reload[^>]*aria-label="Reload page"[^>]*title="Reload page"/u);
  assert.doesNotMatch(read("500.html"), /::vercel:/u);
});

test("search engines and link previews get one address for every public page, with Xenon Sync only after launch", () => {
  const publicPages = ["/", "/changelog", "/changelog/0.1.0", "/changelog/0.2.0", "/contribute", "/faq", "/privacy", "/support"];
  for (const [root, expected] of [[output, publicPages], [launchOutput, [...publicPages, "/sync"]]]) {
    const found = [];
    for (const file of collectHtml(root)) {
      const html = readFrom(root, file);
      const values = (pattern) => Array.from(html.matchAll(pattern), ([, value]) => value);
      assert.deepEqual(values(/<meta property="og:type" content="([^"]*)">/gu), ["website"], file);
      const [image] = values(/<meta property="og:image" content="https:\/\/xenonbrowser\.com\/([^"]+)">/gu);
      assert.ok(existsSync(join(root, image)), `${file} ${image}`);
      const canonical = values(/<link rel="canonical" href="([^"]*)">/gu);
      assert.deepEqual(values(/<meta property="og:url" content="([^"]*)">/gu), canonical, file);
      if (/^(?:404|500)\.html$/u.test(file)) {
        assert.deepEqual(canonical, [], file);
        continue;
      }
      const path = "/" + file.replace(/(?:^|\/)index\.html$|\.html$/u, "");
      assert.deepEqual(canonical, [`https://xenonbrowser.com${path}`], file);
      found.push(path);
    }
    assert.deepEqual(found.sort(), expected);
    const listed = Array.from(readFrom(root, "sitemap.xml").matchAll(/<loc>([^<]*)<\/loc>/gu), ([, url]) => url);
    assert.deepEqual(listed.sort(), expected.map((path) => `https://xenonbrowser.com${path}`));
    assert.match(readFrom(root, "robots.txt"), /^User-agent: \*\nAllow: \/\n\nSitemap: https:\/\/xenonbrowser\.com\/sitemap\.xml\n$/u);
  }
});

// Observers report in the order they were made, so the page's own have heard of the last scroll once this resolves.
const observersReport = (page, selector) => page.evaluate((target) => new Promise((resolve) =>
  new IntersectionObserver(() => resolve()).observe(document.querySelector(target))), selector);
async function scrollInto(page, selector) {
  await page.locator(selector).scrollIntoViewIfNeeded();
  await observersReport(page, selector);
}

const demoClips = (requests) => [...new Set(requests.filter((path) => path.endsWith(".mp4")))];

test("a home page demo fetches only the active theme's video, once it comes near", async (t) => {
  const requests = [];
  const page = await openPage(t, output, "/", { requests, colorScheme: "light" });
  assert.deepEqual(demoClips(requests), []);
  const demos = page.locator(".video-demo");
  await demos.nth(0).scrollIntoViewIfNeeded();
  await demos.nth(0).locator("video").waitFor();
  await demos.nth(1).scrollIntoViewIfNeeded();
  await demos.nth(1).locator("video").waitFor();
  assert.deepEqual(demoClips(requests), ["/shots/reading-light.mp4", "/shots/tabs-light.mp4"]);

  const dark = page.waitForRequest("**/shots/tabs-dark.mp4");
  await page.emulateMedia({ colorScheme: "dark" });
  await dark;
  assert.ok(!requests.includes("/shots/reading-dark.mp4"), "The demo out of view waits");
});

test("home page demos stay still images under Reduce Motion", async (t) => {
  const requests = [];
  const page = await openPage(t, output, "/", { requests, colorScheme: "light", reducedMotion: "reduce" });
  const demo = page.locator(".video-demo").first();
  await demo.scrollIntoViewIfNeeded();
  await demo.locator("img").evaluate((image) => image.decode());
  assert.ok(await demo.locator("img").isVisible());
  assert.deepEqual(demoClips(requests), []);

  await page.emulateMedia({ reducedMotion: "no-preference" });
  await demo.locator("video").waitFor();
  await page.emulateMedia({ reducedMotion: "reduce" });
  await demo.locator("img").waitFor();
  assert.ok(await demo.locator("video").evaluate((video) => video.paused));
});

test("the Element 54 emblem changes without spinning or sliding under Reduce Motion", async (t) => {
  const page = await openPage(t, output, "/", { reducedMotion: "reduce" });
  const changes = await page.evaluate(() => Array.from({ length: 10 }, (_, index) => {
    const emblem = document.querySelector(".pledge-emblem");
    document.getElementById(`xe-${index + 1}`).checked = true;
    // Reading the style starts any transition, which is listed until it ends.
    const { rotate } = getComputedStyle(emblem.querySelector("img"));
    return [rotate, ...emblem.getAnimations({ subtree: true }).map((animation) => animation.transitionProperty)
      .filter((property) => /^(?:transform|translate|rotate|scale)$/u.test(property))];
  }));
  assert.deepEqual(changes, Array(10).fill(["0deg"]));
});

test("screen readers get the Element 54 facts as one named choice and only the fact on show", async (t) => {
  const page = await openPage(t, output, "/");
  const facts = page.getByRole("group", { name: "Element 54 facts" });
  const names = await facts.getByRole("radio").evaluateAll((radios) => radios.map((radio) => radio.getAttribute("aria-label")));
  assert.deepEqual(names, ["Xenon emblem idle", ...Array.from({ length: 10 }, (_, index) => `Xenon fact ${index + 1} of 10`)]);
  // Visibility changes at the end of the fade, including when the initial styles take effect.
  async function readableFacts() {
    await page.waitForFunction(() => {
      const items = document.querySelectorAll(".xe-fact-item");
      return items.length > 0 && [...items].every(item => !item.getAnimations().length);
    });
    return facts.getByRole("paragraph").allTextContents();
  }
  assert.equal((await readableFacts()).length, 0, "No fact is read before one is chosen");
  for (const [number, text] of [[3, /IMAX projectors/u], [10, /neutron stars/u]]) {
    await facts.getByRole("radio", { name: `Xenon fact ${number} of 10`, exact: true }).focus();
    await page.keyboard.press("Space");
    await facts.getByRole("paragraph").filter({ hasText: text }).waitFor();
    assert.match((await readableFacts()).join("|"), new RegExp(`^[^|]*${text.source}[^|]*$`, "u"));
  }
});

// Large text narrows the layout, which container queries measure, but not the viewport that media queries measure.
const largeText = (page) => page.evaluate(() => { document.documentElement.style.fontSize = "200%"; });

const topicsSettle = (page, open) => page.waitForFunction((expected) => document.querySelector(".topics").open === expected, open);

test("the FAQ topics fold and open with the page's layout, not the window's width", async (t) => {
  const page = await openPage(t, output, "/faq", { viewport: { width: 1200, height: 800 } });
  await topicsSettle(page, true);
  await page.setViewportSize({ width: 700, height: 800 });
  await topicsSettle(page, false);
  await page.setViewportSize({ width: 1200, height: 800 });
  await topicsSettle(page, true);
  await largeText(page);
  await topicsSettle(page, false);
  await page.locator(".topics summary").click();
  await page.locator(".topics").getByRole("link", { name: "Saved pages" }).click();
  await topicsSettle(page, false);
});

test("a resize that keeps the FAQ's layout keeps the topics as the reader left them", async (t) => {
  const page = await openPage(t, output, "/faq", { viewport: { width: 1200, height: 800 } });
  await topicsSettle(page, true);
  await page.locator(".topics summary").click();
  await page.setViewportSize({ width: 1100, height: 800 });
  await observersReport(page, ".faq");
  assert.equal(await page.locator(".topics").evaluate((details) => details.open), false);
});

test("the contribution page draws its rays once, behind the logo when it shows and beside the heading when it does not", async (t) => {
  const page = await openPage(t, output, "/contribute", { viewport: { width: 1200, height: 800 } });
  const rays = () => page.evaluate(() => [...document.querySelectorAll("*")].flatMap((element) => ["", "::before", "::after"]
    .map((pseudo) => [element, getComputedStyle(element, pseudo)])
    .filter(([, style]) => style.backgroundImage.includes("warp.svg") && style.display !== "none" && style.content !== "none")
    .filter(([box]) => box.checkVisibility()).map(([box]) => box.classList.contains("tip-emblem") ? "logo" : "heading")));
  assert.deepEqual(await rays(), ["logo"]);
  await largeText(page);
  assert.deepEqual(await rays(), ["heading"]);
  await page.evaluate(() => { document.documentElement.style.fontSize = ""; });
  await page.setViewportSize({ width: 1200, height: 400 });
  assert.deepEqual(await rays(), ["heading"]);
});

test("hovering moves nothing under Reduce Motion", async (t) => {
  const placement = (element) => [element, ...element.querySelectorAll("*")].map((node) => {
    getComputedStyle(node).transform;
    node.getAnimations().filter((animation) => animation instanceof CSSTransition).forEach((animation) => animation.finish());
    const { transform, translate, rotate, scale } = getComputedStyle(node);
    return [node.getAttribute("class"), transform, translate, rotate, scale].join(" ");
  });
  for (const [path, targets] of [
    ["/", [".hero .cta-pill", ".video-demo", ".link-prompt", ".pledge-emblem", ".site-footer .icon-link"]],
    ["/contribute", [".tip-pill"]],
    ["/404", [".cta-pill", ".error-route"]],
  ]) {
    const page = await openPage(t, output, path, { reducedMotion: "reduce" });
    for (const target of targets) {
      const element = page.locator(target).first();
      await element.scrollIntoViewIfNeeded();
      await page.mouse.move(0, 0);
      const resting = await element.evaluate(placement);
      await element.hover();
      assert.ok(await element.evaluate((node) => node.matches(":hover")));
      assert.deepEqual(await element.evaluate(placement), resting, `${path} ${target}`);
    }
  }
});

test("the header brand returns to the top without scrolling through the page under Reduce Motion", async (t) => {
  const page = await openPage(t, output, "/", { reducedMotion: "reduce" });
  assert.equal(await page.evaluate(() => {
    scrollTo(0, 2000);
    document.querySelector("header .brand").click();
    return scrollY;
  }), 0);
});

// A resize makes the viewer draw. This callback runs after the viewer's in the same frame, while its pixels are readable.
const duoPicture = (page) => page.evaluate(() => new Promise((resolve) => {
  dispatchEvent(new Event("resize"));
  requestAnimationFrame(() => resolve(document.querySelector(".duo3d-canvas").toDataURL()));
}));
// Load events reach requests for one image in order, so the viewer has its screens once these have loaded.
const duoScreensLoaded = (page, theme) => page.evaluate((suffix) => Promise.all(["split", "page"].map((name) =>
  new Promise((resolve, reject) => Object.assign(new Image(), {
    onload: resolve, onerror: reject, src: `/shots/duo-${name}-${suffix}.webp`,
  })))), theme);
async function openDuo(t) {
  const page = await openPage(t, output, "/", { colorScheme: "light", reducedMotion: "reduce" });
  await scrollInto(page, ".duo-stage");
  await duoScreensLoaded(page, "light");
  return page;
}

for (const [stage, source] of [
  ["compile", "broken"],
  // The vertex shader hands over a vec3 under this name.
  ["link", "precision mediump float; varying vec2 vNorm; void main() { gl_FragColor = vec4(vNorm, 0.0, 1.0); }"],
]) {
  test(`the iPhone Duo picture stays when the 3D viewer's shaders fail to ${stage}`, async (t) => {
    const page = await openPage(t, output, "/", {
      init: `{
        const { shaderSource } = WebGLRenderingContext.prototype;
        WebGLRenderingContext.prototype.shaderSource = function (shader, source) {
          shaderSource.call(this, shader, source.includes("gl_FragColor") ? ${JSON.stringify(source)} : source);
        };
      }`,
    });
    assert.ok(await page.locator(".duo3d-fallback").isVisible());
    assert.ok(await page.locator(".duo3d-canvas").isHidden());
  });
}

test("the iPhone Duo viewer gives way to its picture when WebGL is lost and draws again when it returns", async (t) => {
  const page = await openDuo(t);
  const drawn = await duoPicture(page);
  const fallback = page.locator(".duo3d-fallback");
  assert.ok(await fallback.isHidden());
  await page.evaluate(() => {
    window.contextLoss = document.querySelector(".duo3d-canvas").getContext("webgl").getExtension("WEBGL_lose_context");
    window.contextLoss.loseContext();
  });
  await fallback.waitFor();
  await page.evaluate(() => window.contextLoss.restoreContext());
  await fallback.waitFor({ state: "hidden" });
  await duoScreensLoaded(page, "light");
  assert.ok(await duoPicture(page) === drawn, "The viewer draws the same phone again");
});

test("a late screen from the previous theme does not replace the iPhone Duo viewer's current one", async (t) => {
  const page = await openDuo(t);
  const light = await duoPicture(page);
  let release;
  const held = new Promise((resolve) => { release = resolve; });
  await page.route(/\/duo-(?:split|page)-dark/u, async (route) => {
    await held;
    await route.fallback();
  });
  const dark = Promise.all(["split", "page"].map((name) => page.waitForRequest(`**/shots/duo-${name}-dark.webp`)));
  await page.emulateMedia({ colorScheme: "dark" });
  await dark;
  // The page hears of a theme change after emulateMedia() returns. This listener runs after the viewer's.
  await page.evaluate(() => {
    window.lightAgain = new Promise((resolve) => {
      matchMedia("(prefers-color-scheme: dark)").addEventListener("change", resolve, { once: true });
    }).then(() => true);
  });
  await page.emulateMedia({ colorScheme: "light" });
  await page.evaluate(() => window.lightAgain);
  await duoScreensLoaded(page, "light");
  const late = duoScreensLoaded(page, "dark");
  release();
  await late;
  assert.ok(await duoPicture(page) === light, "The light screens stay");
});

// The hero and lazy fallback share the viewer's URLs. Observe the actual script-created
// images even when the browser has already fetched either file for the HTML.
function trackViewerScreens() {
  const images = [];
  window.Image = new Proxy(Image, {
    construct(target, args) {
      const image = new target(...args);
      images.push(image);
      return image;
    },
  });
  window.viewerScreens = async () => {
    const screens = images.filter(image => image.src.startsWith(location.origin + "/shots/duo-"));
    await Promise.all(screens.map(image => image.decode()));
    return screens.map(image => new URL(image.src).pathname).sort();
  };
}

test("the iPhone Duo viewer fetches its screens only as it comes near", async (t) => {
  const page = await openPage(t, output, "/", { init: trackViewerScreens, colorScheme: "light" });
  await observersReport(page, ".duo-stage");
  assert.deepEqual(await page.evaluate(() => window.viewerScreens()), []);
  await scrollInto(page, ".duo-stage");
  assert.deepEqual(await page.evaluate(() => window.viewerScreens()), [
    "/shots/duo-page-light.webp", "/shots/duo-split-light.webp",
  ]);
});

// Runs the error page game one frame at a time with fixed randomness, and records what its last frame drew.
function gameDriver() {
  const frames = new Map();
  let id = 0;
  let now = 1000;
  window.requestAnimationFrame = (callback) => { frames.set(++id, callback); return id; };
  window.cancelAnimationFrame = (handle) => frames.delete(handle);
  Math.random = () => 0.9;
  const game = { targets: [], bolts: 0, sparks: [], pending: () => frames.size };
  const { clearRect, fillText, stroke, arc } = CanvasRenderingContext2D.prototype;
  Object.assign(CanvasRenderingContext2D.prototype, {
    clearRect(...args) {
      Object.assign(game, { targets: [], bolts: 0, sparks: [] });
      return clearRect.apply(this, args);
    },
    fillText(text, ...args) {
      const { e, f } = this.getTransform();
      if (/^(?:COOKIE WALL|TRACKER\.JS|AD PIXEL|POPUP|BEACON|TIMEOUT|OVERHEAT|[45]0\d)$/u.test(text)) game.targets.push({ x: e, y: f });
      return fillText.call(this, text, ...args);
    },
    stroke(...args) {
      if (this.lineWidth === 3) game.bolts++;
      return stroke.apply(this, args);
    },
    arc(x, y, radius, ...args) {
      if (Math.abs(radius - 3.66) < 0.001) game.sparks.push(x);
      return arc.call(this, x, y, radius, ...args);
    },
  });
  game.run = (seconds, rate = 60) => {
    for (let frame = Math.round(seconds * rate); frame > 0; frame--) {
      now += 1000 / rate;
      const due = [...frames.values()];
      frames.clear();
      due.forEach((callback) => callback(now));
    }
  };
  game.pointer = (type, { x, y }) => {
    const canvas = document.querySelector(".error-canvas");
    const { left, top } = canvas.getBoundingClientRect();
    canvas.dispatchEvent(new PointerEvent(type, { bubbles: true, clientX: left + x, clientY: top + y }));
  };
  game.tap = (point) => { game.pointer("pointerdown", point); game.pointer("pointerup", point); };
  window.game = game;
}
async function openGame(t, path, options) {
  const page = await openPage(t, output, path, { init: gameDriver, ...options });
  await scrollInto(page, ".error-canvas");
  return page;
}

test("a bobbing target is hit where the error page game draws it", async (t) => {
  const page = await openGame(t, "/404");
  assert.equal(await page.evaluate(() => {
    game.run(1); // The top of the bob, 11 px from the target's path.
    const [{ x, y }] = game.targets;
    game.tap({ x, y: y + 25 });
    return document.querySelector("[data-game-primary]").textContent;
  }), "1");
});

test("an interrupted touch stops the error page game firing", async (t) => {
  const page = await openGame(t, "/404");
  const [held, cancelled] = await page.evaluate(() => {
    game.pointer("pointerdown", { x: 5, y: 5 });
    game.run(0.5);
    const held = game.bolts;
    game.pointer("pointercancel", { x: 5, y: 5 });
    game.run(1.5);
    return [held, game.bolts];
  });
  assert.ok(held > 0, "Holding fires");
  assert.equal(cancelled, 0);
});

test("sparks in the error page game spread equally at 60 and 120 frames a second", async (t) => {
  const page = await openGame(t, "/404");
  const [slow, fast] = await page.evaluate(() => [60, 120].map((rate) => {
    game.run(1);
    game.tap(game.targets[0]);
    game.run(0.25, rate);
    return Math.max(...game.sparks) - Math.min(...game.sparks);
  }));
  assert.ok(slow > 20, `${slow}`);
  assert.ok(Math.abs(fast / slow - 1) < 0.05, `${slow} at 60, ${fast} at 120`);
});

test("the error page game stops drawing while it is out of view", async (t) => {
  const page = await openGame(t, "/404", { viewport: { width: 900, height: 400 } });
  const pending = () => page.evaluate(() => game.pending());
  assert.equal(await pending(), 1);
  await page.evaluate(() => scrollTo(0, document.documentElement.scrollHeight));
  await observersReport(page, ".error-canvas");
  assert.equal(await pending(), 0);
  await scrollInto(page, ".error-canvas");
  assert.equal(await pending(), 1);
});

test("under Reduce Motion the error page game is a still picture until someone plays", async (t) => {
  const page = await openGame(t, "/404", { reducedMotion: "reduce" });
  const picture = () => page.evaluate(() => [game.targets.length, game.pending()]);
  assert.deepEqual(await picture(), [4, 0]);
  // A narrow canvas has room for three targets, so the picture is laid out again.
  await page.setViewportSize({ width: 382, height: 580 });
  await page.evaluate(() => new Promise((resolve) =>
    new ResizeObserver(() => resolve()).observe(document.querySelector(".error-canvas"))));
  assert.deepEqual(await picture(), [3, 0]);
  assert.equal(await page.evaluate(() => {
    game.tap(game.targets[0]);
    return game.pending();
  }), 1);
});

test("the error page game announces the cooled core, not every hit", async (t) => {
  const page = await openGame(t, "/500");
  assert.equal(await page.locator(".error-stats").getAttribute("aria-live"), null);
  const announced = await page.evaluate(() => {
    const status = document.querySelector("[data-error-game] [role=status]");
    const heard = [status.textContent];
    for (let second = 0; second < 60 && document.querySelector("[data-game-primary]").textContent !== "200 OK"; second++) {
      game.run(1);
      if (game.targets.length) game.tap(game.targets[0]);
      if (status.textContent !== heard.at(-1)) heard.push(status.textContent);
    }
    return heard;
  });
  assert.deepEqual(announced, ["", "Core cooled to 200 OK"]);
});

test("before launch no tag is advertised as the latest App Store release", () => {
  assert.ok(pages.includes("changelog.html"));
  assert.ok(pages.includes("changelog/0.2.0/index.html"));
  assert.ok(pages.includes("changelog/0.1.0/index.html"));
  assert.ok(!pages.includes("changelog/latest/index.html"));

  const manifest = JSON.parse(read("changelog/index.json"));
  assert.equal(manifest.latest, null);
  assert.deepEqual(
    manifest.releases.map((r) => r.url),
    ["/changelog/0.2.0", "/changelog/0.1.0"]
  );
  const archive = read("changelog.html");
  assert.equal((archive.match(/class="cl-entry"/gu) ?? []).length, manifest.releases.length);
  assert.doesNotMatch(archive, /class="cl-list"/u);
  for (const release of manifest.releases) {
    assert.ok(archive.includes(`href="${release.url}"`), release.version);
  }
  assert.doesNotMatch(read("changelog/0.2.0/index.html"), /<details class="cl-group"/u);
  assert.match(read("changelog/0.2.0/index.html"), /Xenon 0\.2\.0/u);
});

function recordedRelease(version, builds) {
  return { tag_name: "v" + version, published_at: "2026-01-01T00:00:00Z", ...publication(builds) };
}

function publicRelease(version, notes) {
  return recordedRelease(version, [{ number: "1", sha: "a".repeat(40), notes, publicAt: "2026-01-02T00:00:00Z" }]);
}

test("private releases leave no routes, notes or hidden history in the public build", t => {
  const dir = mkdtempSync(join(tmpdir(), "xenon-private-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const marker = "PrivateCanary860";
  const pending = { number: "2", sha: "b".repeat(40), notes: "- " + marker, delta: "- " + marker };
  const releases = [
    { tag_name: "v8.6.0", prerelease: false, body: pending.notes + "\n<!-- testflight-build:2 " + pending.sha + " -->" },
    recordedRelease("8.6.1", [pending]),
    recordedRelease("8.6.2", [{ ...pending, active: true, externalBuildState: "APPROVED" }]),
    recordedRelease("8.6.3", [{ ...pending, publicAt: "invalid", storeAt: "9999-01-01T00:00:00Z" }]),
    recordedRelease("8.6.4", [{ ...pending, tag: "v1.0.0", publicAt: "2026-01-02T00:00:00Z" }]),
  ];
  const manifest = () => JSON.parse(readFrom(dir, "changelog/index.json")).releases;
  build(dir, { releases });
  assert.deepEqual(manifest().map(r => r.version), []);
  assert.match(readFrom(dir, "changelog.html"), /No releases published yet/u);
  assert.equal(wantsBuild({ changed: false, releases, published: [] }), false);
  assert.equal(wantsBuild({ changed: false, releases, published: [{ version: "8.6.1", status: "pre" }] }), true);

  const legacy = { number: "1", sha: "a".repeat(40), notes: "- Save tabs.", publicAt: "2026-01-02T00:00:00Z" };
  releases.push(recordedRelease("1.0.0", [legacy, pending]));
  build(dir, { releases });
  assert.deepEqual(manifest().map(r => [r.version, r.build, r.status]), [["1.0.0", "1", "historical"]]);
  assert.match(readFrom(dir, "changelog/1.0.0/index.html"), /Save tabs/u);
  for (const entry of readdirSync(dir, { recursive: true, withFileTypes: true })) {
    const path = join(entry.parentPath, entry.name);
    assert.ok(!relative(dir, path).includes("8.6."), path);
    if (!entry.isFile()) continue;
    const data = readFileSync(path);
    for (const token of [marker, "8.6.", "xenon-builds:", "testflight-build:"]) {
      assert.ok(!data.includes(token), token + " in " + path);
    }
  }
});

test("public comparison links require both tags to have shipped", t => {
  const dir = mkdtempSync(join(tmpdir(), "xenon-compare-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const comparison = (from, to) => publicRelease(to,
    "- Save tabs.\n\n**Full Changelog**: https://github.com/xenonbrowser/browser/compare/v" + from + "...v" + to);
  build(dir, { releases: [
    { tag_name: "v1.0.0", body: "- Pending." },
    comparison("1.0.0", "1.1.0"), comparison("1.1.0", "1.2.0"),
  ] });
  assert.ok(readFrom(dir, "changelog/1.2.0/index.html").includes("/compare/v1.1.0...v1.2.0"));
  assert.equal(readFrom(dir, "changelog/1.1.0/index.html").includes("/compare/v1.0.0...v1.1.0"), false);
});

test("a stale distribution snapshot keeps beta history without an invitation", t => {
  const dir = mkdtempSync(join(tmpdir(), "xenon-stale-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const beta = { number: "1", sha: "a".repeat(40), notes: "- Save tabs.", publicAt: "2026-01-02T00:00:00Z",
    active: true, observation: "0".repeat(64) };
  build(dir, { releases: [recordedRelease("1.0.0", [beta])] });
  const page = readFrom(dir, "changelog/1.0.0/index.html");
  assert.match(page, /Save tabs/u);
  assert.equal(page.includes("Join TestFlight beta"), false);
  assert.match(page, /TestFlight only/u);
});

test("store history and beta invitations follow the distributed build, including status-only changes", (t) => {
  const dir = mkdtempSync(join(tmpdir(), "xenon-history-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const file = name => readFileSync(join(dir, "changelog", name), "utf8");
  const first = { number: "1", sha: "a".repeat(40), delta: "- Save tabs.", notes: "- Save tabs." };
  const beta = { ...first, publicAt: "2026-02-01T00:00:00Z", active: true };
  const next = { number: "2", sha: "b".repeat(40), delta: "- New window.", notes: "- Save tabs.\n- New window." };
  const releases = [
    recordedRelease("1.4.0", [{ ...first, storeAt: "2026-01-04T00:00:00Z" }]),
    recordedRelease("1.4.1", [beta, next]),
  ];
  build(dir, { releases });
  assert.equal(JSON.parse(file("index.json")).latest, "1.4.0");
  assert.match(file("1.4.1/index.html"), /Join TestFlight beta/u);
  assert.doesNotMatch(file("1.4.1/index.html"), /New window/u);
  const published = JSON.parse(file("index.json")).releases;
  releases[1] = recordedRelease("1.4.1", [{ ...beta, active: false }, next]);
  assert.ok(wantsBuild({ changed: false, releases, published }));
  releases.push(recordedRelease("1.5.0", [beta, { ...next, storeAt: "2026-03-02T00:00:00Z" }]));
  build(dir, { releases });
  const promoted = JSON.parse(file("index.json")).releases.find(r => r.version === "1.5.0");
  assert.deepEqual([promoted.status, promoted.build, promoted.publicBeta], ["store", "2", true]);
  assert.match(file("1.4.1/index.html"), /TestFlight only/u);
  assert.doesNotMatch(file("1.4.1/index.html"), /testflight.apple.com|New window/u);
  assert.doesNotMatch(file("1.4.0/index.html"), /Latest|Pre-release/u);
  assert.equal(file("latest/index.html"), file("1.5.0/index.html"));
  assert.match(file("latest/index.html"), /March 2, 2026/u);
  assert.equal(file("latest/index.html").match(/Save tabs\./gu)?.length, 1);
  assert.equal(file("latest/index.html").match(/New window\./gu)?.length, 1);
});

test("long release sections are readable without expanding them and have direct jump links", (t) => {
  const dir = mkdtempSync(join(tmpdir(), "xenon-long-release-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const fixes = Array.from({ length: 12 }, (_, i) => `- Fix ${i + 1}.`).join("\n");
  build(dir, { releases: [recordedRelease("2.0.0", [{ number: "1", sha: "c".repeat(40), storeAt: "2026-03-01T00:00:00Z", notes: `### New\n- A new tab.\n### Fixed\n${fixes}` }])] });
  for (const version of ["2.0.0", "latest"]) {
    const page = readFileSync(join(dir, "changelog", version, "index.html"), "utf8");
    assert.doesNotMatch(page, /<details class="cl-group"/u);
    assert.match(page, /href="#notes-2">Fixed <span>12<\/span>/u);
    assert.match(page, /<section class="cl-group" [^>]*id="notes-2">\s*<h2>Fixed<\/h2>/u);
    assert.match(page, /Fix 12\./u);
  }
});

test("parseReleaseBody keeps only user-facing app changes, supports both PR formats, and escapes HTML", () => {
  const parsed = parseReleaseBody([
    "## What's Changed",
    "* feat: add <script>safe</script> changelog (XEN-99) by @kiliantyler in https://github.com/kiliantyler/xenon-browser/pull/42",
    "* feat(site): update marketing copy (#99)",
    "* fix: stop photo inversion in `Dark Page` ([#39](https://github.com/kiliantyler/xenon-browser/pull/39))",
    "* ci: run routed checks by @kiliantyler in https://github.com/kiliantyler/xenon-browser/pull/2",
    "* build: add Xenon Dev target (#11)",
    "## New Contributors",
    "* @kiliantyler made their first contribution",
    "**Full Changelog**: https://github.com/kiliantyler/xenon-browser/compare/v0.1.0...v0.2.0",
  ].join("\n"));

  assert.deepEqual(
    parsed.sections.map((s) => s.title),
    ["What's new", "Fixes"]
  );
  assert.equal(parsed.sections[0].items.length, 1);
  assert.equal(parsed.sections[0].items[0].text, "Add <script>safe</script> changelog");
  assert.equal(parsed.sections[0].items[0].pr, 42);
  assert.equal(parsed.sections[1].items[0].pr, 39);
  assert.equal(parsed.sections[0].items[0].prUrl, "https://github.com/xenonbrowser/browser/pull/42");
  assert.equal(parsed.sections[1].items[0].prUrl, "https://github.com/xenonbrowser/browser/pull/39");
  assert.equal(parsed.compareUrl, "https://github.com/xenonbrowser/browser/compare/v0.1.0...v0.2.0");

  const temp = mkdtempSync(join(tmpdir(), "xenon-site-xss-"));
  try {
    build(temp, {
      releases: [publicRelease("9.9.9", "* feat: escape <img src=x onerror=alert(1)> safely")],
    });
    const html = readFileSync(join(temp, "changelog/9.9.9/index.html"), "utf8");
    assert.doesNotMatch(html, /<img src=x/u);
    assert.match(html, /&lt;img src=x onerror=alert\(1\)&gt;/u);
  } finally {
    rmSync(temp, { recursive: true, force: true });
  }
});

test("each note links only to its explicit or unique originating pull request", (t) => {
  const dir = mkdtempSync(join(tmpdir(), "xenon-note-links-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const body = [
    "### Fixed",
    "- bbc.com uses the right size\\.",
    "- Ambiguous note.",
    "- No source.",
    "- ([#72](https://github.com/xenonbrowser/browser/pull/72))",
    "- Explicit note. ([#71](https://github.com/kiliantyler/xenon-browser/pull/71))",
  ].join("\n");
  const sources = [
    { pr: 20, entries: [{ summary: "bbc.com uses the right size." }, { summary: "Ambiguous note." }] },
    { pr: 21, entries: [{ summary: "Explicit note." }, { summary: "Ambiguous note." }] },
  ];
  build(dir, { releases: [publicRelease("2.0.0", body)], sources });
  const page = readFileSync(join(dir, "changelog/2.0.0/index.html"), "utf8");
  const linked = [...page.matchAll(/<a class="cl-pr" [^>]*href="https:\/\/github\.com\/xenonbrowser\/browser\/pull\/(\d+)"[^>]*>/gu)];
  assert.deepEqual(linked.map(match => match[1]), ["20", "72", "71"]);
  for (const [tag, number] of linked) {
    assert.ok(tag.includes(`aria-label="Open pull request #${number} on GitHub"`));
    assert.ok(tag.includes(`title="Open pull request #${number} on GitHub"`));
  }
});

// Vercel's root directory is site/, but a design update changes the repository's pnpm-lock.yaml beside it, and the
// install command runs a script from scripts/.
test("Vercel's ignored build step builds a lockfile-only or pnpm installer commit and skips an app-only one", (t) => {
  const { dir, commit } = makeTempRepo(t);
  commit("Pin a design", { "site/package.json": "{}" });
  commit("Update the design", { "pnpm-lock.yaml": "design: 2" });
  assert.equal(siteChanged(join(dir, "site")), true);
  commit("Change the pnpm installer", { "scripts/install-pnpm.mjs": "" });
  assert.equal(siteChanged(join(dir, "site")), true);
  commit("Change the app", { "XenonApp/App.swift": "app" });
  assert.equal(siteChanged(join(dir, "site")), false);
});

// The ignored build step builds when either read throws. An error page read as a list would skip a build the site needs.
test("release reads fail on an error answer or after fifteen seconds", async (t) => {
  let status = 200;
  let timedOut = false;
  const limits = [];
  t.mock.method(AbortSignal, "timeout", (ms) => {
    limits.push(ms);
    return timedOut ? AbortSignal.abort(new DOMException("The operation timed out", "TimeoutError")) : new AbortController().signal;
  });
  t.mock.method(globalThis, "fetch", async (url, { signal } = {}) => {
    signal?.throwIfAborted();
    return Response.json(new URL(url).hostname === "api.github.com" ? [] : { releases: [] }, { status });
  });
  for (const read of [fetchReleases, publishedReleases]) {
    [status, timedOut] = [200, false];
    assert.deepEqual(await read(), []);
    status = 503;
    await assert.rejects(read(), /returned 503/u);
    [status, timedOut] = [200, true];
    await assert.rejects(read(), { name: "TimeoutError" });
  }
  assert.deepEqual(limits, Array(6).fill(15_000));
});

test("a page template splits at its marker with either line ending and names the file when the marker is missing", () => {
  for (const newline of ["\n", "\r\n"]) {
    assert.deepEqual(splitPage(["<h1>Hi</h1>", "<!--main-->", "<p>Body</p>", ""].join(newline), "faq.html"), ["<h1>Hi</h1>", "<p>Body</p>"]);
  }
  assert.throws(() => splitPage("<h1>Hi</h1>\n<p>Body</p>\n", "faq.html"), /faq\.html.*<!--main-->/u);
});

test("the deployed changelog stays current when another build revises an existing version", t => {
  const dir = mkdtempSync(join(tmpdir(), "xenon-release-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const releases = [publicRelease("1.0.0", "### New\n- Save tabs."), { ...publicRelease("1.1.0", "- Draft."), draft: true }];
  build(dir, { releases });
  const published = JSON.parse(readFileSync(join(dir, "changelog/index.json"), "utf8")).releases;
  assert.equal(wantsBuild({ changed: false, releases, published }), false);
  assert.equal(wantsBuild({ changed: false, releases, published: [] }), true);
  assert.equal(wantsBuild({ changed: true, releases: [], published: [] }), true);
  releases[0] = publicRelease("1.0.0", "### New\n- Save tabs.\n\n### Fixed\n- Restore tabs.");
  assert.equal(wantsBuild({ changed: false, releases, published }), true);
  build(dir, { releases });
  const page = readFileSync(join(dir, "changelog/1.0.0/index.html"), "utf8");
  assert.match(page, /Restore tabs\./);
  assert.doesNotMatch(page, /testflight-build/);
});

test("release notes preserve word boundaries and punctuation in search and on the page", t => {
  const dir = mkdtempSync(join(tmpdir(), "xenon-site-notes-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const body = [
    "### New",
    "- Settings · heart · Support Xenon — You can leave a **one-time tip**.",
    "- Settings \\> About shows the licence, keeping `a\\>b`.",
  ].join("\n");
  build(dir, { releases: [publicRelease("9.9.9", body)] });
  const page = readFileSync(join(dir, "changelog/9.9.9/index.html"), "utf8");
  const archive = readFileSync(join(dir, "changelog.html"), "utf8");
  assert.match(archive, /data-notes="Settings → ♡ Support Xenon You can leave a one-time tip\.\nSettings &gt; About shows the licence, keeping a\\&gt;b\."/u);
  assert.match(archive, /class="cl-highlight">You can leave a <strong>one-time tip<\/strong>\./u);
  assert.match(page, /Support Xenon<\/span> You can leave a <strong>one-time tip<\/strong>\./u);
  assert.match(page, /Settings &gt; About shows the licence, keeping <code>a\\&gt;b<\/code>\./u);
});

test("the changelog keeps a highlight's formatting on load and brings it back when the search is cleared", async (t) => {
  const dir = mkdtempSync(join(tmpdir(), "xenon-highlight-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  build(dir, { releases: [publicRelease("9.9.9", "### New\n- Leave a **one-time tip** with `xe`.\n- Restore tabs.")] });
  const page = await openPage(t, dir, "/changelog");
  const highlight = page.locator(".cl-highlight");
  const formatted = "Leave a <strong>one-time tip</strong> with <code>xe</code>.";
  assert.equal(await page.locator(".cl-total").textContent(), "1 release", "The filter has run");
  assert.equal(await highlight.innerHTML(), formatted);

  await page.getByRole("button", { name: "Filter releases" }).click();
  await page.getByLabel("Search releases").fill("restore");
  assert.equal(await highlight.innerHTML(), "Restore tabs.");
  await page.getByLabel("Search releases").press("Enter");
  await page.getByRole("button", { name: "Clear filter" }).click();
  assert.equal(await highlight.innerHTML(), formatted);
});

test("parseReleaseBody orders new features first, then changed, then fixed", () => {
  for (const [body, expected] of [
    [
      "### Fixed\n\n- Fix a bug.\n\n### Changed\n\n- Change a control.\n\n### New\n\n- Add a feature.\n\n### Security\n\n- Harden parsing.\n",
      ["New", "Changed", "Fixed", "Security"],
    ],
    [
      "## Fixed\n* Fix a bug.\n\n## Changed\n* Change a control.\n\n## What's New\n* Add a feature.\n",
      ["What's new", "Changed", "Fixed"],
    ],
  ]) {
    assert.deepEqual(
      parseReleaseBody(body).sections.map((section) => section.title),
      expected
    );
  }
});

test("buildAppBundle caps at 4 releases, prepends the current release, copies the design package, and rewrites site links", () => {
  const dir = mkdtempSync(join(tmpdir(), "xenon-app-bundle-"));
  after(() => rmSync(dir, { recursive: true, force: true }));
  writeFileSync(join(dir, "README.md"), "placeholder\n");
  writeFileSync(join(dir, "stale.html"), "old");

  const prior = [
    { tag_name: "v1.3.0", published_at: "2026-12-09T00:00:00Z", body: "### New\n\n- Release 1.3.0.\n" },
    { tag_name: "v1.2.0", published_at: "2026-12-08T00:00:00Z", body: "### New\n\n- Release 1.2.0.\n" },
    { tag_name: "v1.1.0", published_at: "2026-12-07T00:00:00Z", body: "### New\n\n- Release 1.1.0.\n" },
    { tag_name: "v1.0.0", published_at: "2026-12-06T00:00:00Z", body: "### New\n\n- Release 1.0.0.\n" },
  ];

  buildAppBundle(dir, {
    releases: prior,
    current: {
      version: "1.4.0",
      tag: "v1.4.0-rc.1",
      prerelease: true,
      publishedAt: "2026-12-10T00:00:00Z",
      body: "### New\n\n- Read What's New offline.\n### Fixed\n- Restore tab position.\n",
    },
    sources: [{ pr: 91, entries: [{ summary: "Read What's New offline." }] }],
    limit: 4,
  });

  const entries = readdirSync(dir).sort();
  assert.deepEqual(entries, [
    "1.1.0.html",
    "1.2.0.html",
    "1.3.0.html",
    "1.4.0.html",
    "README.md",
    "icon.png",
    "index.html",
    "site.js",
    "style.css",
    "vendor",
  ]);

  const css = readFileSync(join(dir, "style.css"), "utf8");
  assert.doesNotMatch(css, /data:.*;base64,/u);

  const currentHtml = readFileSync(join(dir, "1.4.0.html"), "utf8");
  assert.doesNotMatch(currentHtml, /\/contribute|buy\.stripe\.com|\{\{\w+\}\}/u);
  assert.match(currentHtml, /Xenon 1\.4\.0/u);
  assert.doesNotMatch(currentHtml, /Pre-release|Latest|testflight.apple.com/u);
  assert.match(currentHtml, /Installed build/u);
  assert.match(currentHtml, /Read What's New offline\./u);
  assert.ok(currentHtml.includes('href="https://github.com/xenonbrowser/browser/pull/91"'));
  assert.doesNotMatch(currentHtml, /<details class="cl-group"/u);
  assert.match(currentHtml, /href="#notes-2"/u);
  assert.match(currentHtml, /id="notes-2"[\s\S]*Restore tab position\./u);
  assert.match(currentHtml, /href="https:\/\/github\.com\/xenonbrowser\/browser\/releases\/tag\/v1\.4\.0-rc\.1"/u);
  assert.match(currentHtml, /<link rel="stylesheet" href="\/style\.css">/u);
  assert.match(currentHtml, /<img src="\/icon\.png"/u);
  assert.doesNotMatch(currentHtml, /<link rel="(?:icon|apple-touch-icon)"/u);
  assert.doesNotMatch(currentHtml, /<link rel="preload"/u);
  assert.match(currentHtml, /<script src="\/site\.js" defer>/u);
  assert.match(currentHtml, /class="cl-back" href="\/changelog"/u);
  assert.match(currentHtml, /href="\/changelog\/1\.3\.0"/u);
  assert.match(currentHtml, /href="https:\/\/xenonbrowser\.com\/privacy"/u);
  assert.match(currentHtml, /href="https:\/\/xenonbrowser\.com\/faq"/u);

  // The oldest bundled page keeps a link to the 5th (unbundled) release on xenonbrowser.com.
  const oldestBundledHtml = readFileSync(join(dir, "1.1.0.html"), "utf8");
  assert.match(oldestBundledHtml, /href="https:\/\/xenonbrowser\.com\/changelog\/1\.0\.0"/u);

  // The index lists the 4 bundled releases and links to older releases online.
  const indexHtml = readFileSync(join(dir, "index.html"), "utf8");
  assert.match(indexHtml, /popovertarget="cl-filter"/u);
  assert.match(indexHtml, /data-notes="Read What's New offline\.\nRestore tab position\."/u);
  assert.match(indexHtml, /<script src="\/site\.js" defer>/u);
  assert.match(indexHtml, /href="\/changelog" aria-current="page">Changelog/u);
  assert.match(indexHtml, /id="v1\.4\.0" href="\/changelog\/1\.4\.0"/u);
  assert.match(indexHtml, /id="v1\.1\.0"/u);
  assert.doesNotMatch(indexHtml, /id="v1\.0\.0"/u);
  assert.match(indexHtml, /href="https:\/\/xenonbrowser\.com\/changelog">Older releases on xenonbrowser\.com/u);
});

test("support page injects HTTPS intake origin and privacy policy documents feedback intake", () => {
  assert.equal(normalizeIntakeOrigin("https://intake.convex.site/path"), "https://intake.convex.site");
  assert.equal(normalizeIntakeOrigin("http://insecure.example.com"), "");
  assert.equal(normalizeIntakeOrigin(""), "");

  const dir = mkdtempSync(join(tmpdir(), "xenon-site-intake-"));
  after(() => rmSync(dir, { recursive: true, force: true }));
  // Browsers drop a report to an origin the deployed policy leaves out, so such a build must never ship.
  for (const origin of ["https://other.convex.site", "https://intake.xenonbrowser.com", "https://demo.convex.site.example.com", "https://demo.convex.site:8443"]) {
    assert.throws(() => build(dir, { env: { XENON_INTAKE_ORIGIN: origin } }), /connect-src/u, origin);
  }
  build(dir, { env: { XENON_INTAKE_ORIGIN: intakeOrigin } });

  const supportHtml = readFileSync(join(dir, "support.html"), "utf8");
  assert.ok(supportHtml.includes(`data-intake="${intakeOrigin}"`));
  assert.match(supportHtml, /<script type="module" src="\/support\.js"><\/script>/u);
  assert.match(supportHtml, /https:\/\/github\.com\/xenonbrowser\/browser\/issues/u);

  const privacyHtml = readFileSync(join(dir, "privacy.html"), "utf8");
  assert.match(privacyHtml, /Apple App Attest/u);
  assert.match(privacyHtml, /removes location and camera details/u);
  assert.match(privacyHtml, /crash or hang summaries/u);
  for (const notice of [
    supportHtml.match(/<p id="report-sharing">(.+?)<\/p>/su)?.[1],
    privacyHtml.match(/<section aria-labelledby="feedback">(.+?)<\/section>/su)?.[1],
  ]) {
    assert.match(notice, /third-party AI/iu);
    assert.doesNotMatch(notice, /Anthropic|OpenAI|Google/iu);
  }
  assert.match(supportHtml, /<button [^>]*aria-label="Send report" aria-describedby="report-sharing"/u);
  assert.match(supportHtml, /By sending, you agree/u);
  assert.doesNotMatch(supportHtml, /name="aiConsent"/u);
  assert.match(supportHtml, /<details class="report-opt-out">\s*<summary>Opt out of AI triage<\/summary>/u);
  assert.doesNotMatch(supportHtml + privacyHtml, /@xenonbrowser\.com|mailto:/iu);
  assert.match(privacyHtml, /href="\/support#report-sharing"/u);
  for (const policy of [privacyHtml, launchPage("privacy.html")]) {
    assert.match(policy, /session storage/u);
    assert.match(policy, /Sync Stats with iCloud, sync is on by default for your original profile/u);
    assert.match(policy, /Neither Apple nor Xenon can read the synced stats/u);
    assert.match(policy, /Sync Feedback with iCloud[\s\S]*off by default[\s\S]*iCloud Keychain/u);
    assert.match(policy, /Forget Everywhere[\s\S]*deletion marker/u);
    assert.match(policy, /<time datetime="2026-12-31">Updated 31 December 2026<\/time>/u);
  }
  assert.match(privacyHtml, /request deletion/iu);
});

test("support.js posts to /v1/apps/xenon/feedback and handles honeypot, validation, rate limits, and errors", async () => {
  const storageMap = new Map();
  const storage = {
    getItem: (k) => storageMap.get(k) ?? null,
    setItem: (k, v) => storageMap.set(k, v),
  };
  let uuidCounter = 0;
  const randomUUID = () => {
    uuidCounter += 1;
    return `11111111-1111-4111-8111-${String(uuidCounter).padStart(12, "0")}`;
  };

  // Honeypot trap succeeds silently without calling fetch.
  let called = false;
  const trap = await sendSupportReport(
    { kind: "bug", title: "Spam", message: "Spam", website: "https://spam.invalid" },
    {
      origin: "https://demo-intake.convex.site",
      fetch: async () => {
        called = true;
        throw new Error("should not be called");
      },
      storage,
      randomUUID,
    }
  );
  assert.deepEqual(trap, { status: "sent" });
  assert.equal(called, false);

  // Incomplete fields or unconfigured origin refuse locally.
  assert.deepEqual(
    await sendSupportReport({ kind: "bug", title: " ", message: "details" }, { origin: "https://demo-intake.convex.site", fetch: async () => { throw new Error(); }, storage, randomUUID }),
    { status: "incomplete" }
  );
  assert.deepEqual(
    await sendSupportReport({ kind: "bug", title: "Crash", message: "details" }, { origin: "", fetch: async () => { throw new Error(); }, storage, randomUUID }),
    { status: "unconfigured" }
  );

  // Broken-site submission posts to /v1/apps/xenon/feedback and returns 8-char reference.
  let postedUrl = "";
  let postedBody = null;
  const fields = { kind: "broken-site", site: "example.com", title: "Video blank", message: "Player stays black." };
  const intake = {
    origin: "https://demo-intake.convex.site",
    fetch: async (url, init) => {
      postedUrl = String(url);
      postedBody = JSON.parse(init.body);
      return new Response(JSON.stringify({ reportId: "abcdef1234567890" }), { status: 202 });
    },
    storage,
    randomUUID,
  };
  assert.deepEqual(await sendSupportReport(fields, intake), { status: "permission-required" });
  assert.deepEqual(await sendSupportReport({ ...fields, aiConsent: "off" }, intake), { status: "permission-required" });
  assert.equal(postedBody, null);
  assert.equal(storageMap.size, 0);
  const sent = await sendSupportReport({ ...fields, aiConsent: "on" }, intake);
  assert.equal(postedBody.installId, storageMap.get("xenon.installId"));
  assert.equal(postedUrl, "https://demo-intake.convex.site/v1/apps/xenon/feedback");
  assert.equal(postedBody.kind, "bug");
  assert.equal(postedBody.client.platform, "web");
  assert.equal(postedBody.body, "Category: Broken site\nAffected site: example.com\n\nPlayer stays black.");
  assert.deepEqual(sent, { status: "sent", reference: "abcdef12" });
  assert.equal(supportMessage(sent), "Report sent. Reference abcdef12.");

  // Rate limit parses Retry-After cleanly.
  const limited = await sendSupportReport(
    { aiConsent: "on", kind: "feature", title: "Idea", message: "Add gesture" },
    {
      origin: "https://demo-intake.convex.site",
      fetch: async () => new Response(null, { status: 429, headers: { "retry-after": "120" } }),
      storage,
      randomUUID,
    }
  );
  assert.deepEqual(limited, { status: "rate-limited", retryAfter: 120 });
  assert.equal(supportMessage(limited), "Too many reports from this connection. Try again in 2 minutes.");
});

// The address stays out of the HTML source (see the intake test above) but has to reach every reader who needs it.
const supportLink = (scope) => scope.getByRole("link", { name: "support@xenonbrowser.com", exact: true });
const optOutOf = (page) => page.locator(".report-opt-out");

function buildSupport(t, intakeOrigin) {
  const dir = mkdtempSync(join(tmpdir(), "xenon-support-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  build(dir, { env: { XENON_INTAKE_ORIGIN: intakeOrigin } });
  return dir;
}

test("without JavaScript the support page gives the email address and GitHub Issues instead of a form that can't send", async (t) => {
  const page = await openPage(t, buildSupport(t, intakeOrigin), "/support", { javaScriptEnabled: false });
  // Playwright's text locators skip everything inside <noscript>.
  const notice = page.locator("noscript p");
  assert.ok(await notice.isVisible());
  assert.match(await notice.textContent(), /This form needs JavaScript\./u);
  assert.equal(await supportLink(notice).getAttribute("href"), "mailto:support@xenonbrowser.com");
  assert.equal(await notice.getByRole("link", { name: "GitHub Issues" }).getAttribute("href"), "https://github.com/xenonbrowser/browser/issues");
  assert.ok(await page.getByLabel("Title").isDisabled());
  await optOutOf(page).locator("summary").click();
  assert.equal(await supportLink(optOutOf(page)).getAttribute("href"), "mailto:support@xenonbrowser.com");
});

test("without an intake origin the support form is closed from the start and says so above its fields", async (t) => {
  const page = await openPage(t, buildSupport(t, ""), "/support");
  const notice = page.getByText("Web reports are not enabled yet.");
  await notice.waitFor();
  const title = page.getByLabel("Title");
  assert.ok((await notice.boundingBox()).y < (await title.boundingBox()).y);
  assert.ok(await title.isDisabled());
  assert.ok(await page.getByRole("button", { name: "Send report" }).isDisabled());
  await optOutOf(page).locator("summary").click();
  assert.ok(await supportLink(optOutOf(page)).isVisible());
  await optOutOf(page).locator("summary").click();
  assert.ok(await title.isDisabled(), "Closing the opt-out must not open the form");
});

for (const [how, submit, blocked] of [
  ["the Send button", (page) => page.getByRole("button", { name: "Send report" }).click(), false],
  ["requestSubmit() with storage blocked", (page) => page.evaluate(() => document.querySelector(".report-form").requestSubmit()), true],
]) {
  test(`a report sent with ${how} keeps its ID for retries in this tab only`, async (t) => {
    const reports = [];
    const legacyId = "11111111-1111-4111-8111-111111111111";
    const page = await openPage(t, buildSupport(t, intakeOrigin), "/support", {
      init: blocked ? () => {
        for (const key of ["localStorage", "sessionStorage"]) {
          Object.defineProperty(window, key, { get() { throw new DOMException("Blocked"); } });
        }
      } : `localStorage.setItem("xenon.installId", "${legacyId}")`,
      external: (route) => {
        if (route.request().url() !== `${intakeOrigin}/v1/apps/xenon/feedback`) return route.abort();
        reports.push(route.request().postDataJSON());
        return route.fulfill({ status: reports.length === 1 ? 503 : 202, headers: { "access-control-allow-origin": "*" }, json: { reportId: "abcdef1234567890" } });
      },
    });
    await page.getByLabel("Title").fill("Video blank");
    await page.getByLabel("Details").fill("Player stays black.");
    await submit(page);
    await page.getByText(/Reports are unavailable/u).waitFor();
    await submit(page);
    await page.getByText("Report sent. Reference abcdef12.").waitFor();
    assert.deepEqual(reports.map(report => report.title), ["Video blank", "Video blank"]);
    const [first, retry] = reports;
    assert.match(first.installId, /^[0-9a-f-]{36}$/u);
    assert.notEqual(first.installId, legacyId);
    assert.equal(retry.installId, first.installId);
    assert.notEqual(retry.requestId, first.requestId);
    if (!blocked) {
      assert.equal(await page.evaluate(() => localStorage.getItem("xenon.installId")), null);
      assert.equal(await page.evaluate(() => sessionStorage.getItem("xenon.installId")), first.installId);
    }
  });
}

// Signs `body` as App Store Connect does and delivers it. `github` answers the dispatch, and `calls` collects it.
async function appleWebhook(t, github = () => new Response(null, { status: 204 })) {
  const { createHmac } = await import("node:crypto");
  const { default: webhook } = await import("./api/apple.mjs");
  t.mock.method(Date, "now", () => eventTime);
  const env = process.env;
  process.env = { ...env, XENON_PUBLIC_FEED: "", APPLE_WEBHOOK_SECRET: "synthetic-test-secret", CHANGELOG_DISPATCH_TOKEN: "synthetic-dispatch" };
  t.after(() => { process.env = env; });
  const calls = [];
  t.mock.method(globalThis, "fetch", async (url, options) => {
    calls.push([url, JSON.parse(options.body), options.headers]);
    return github(options);
  });
  const deliver = (body, { sent = body, digest = (hex) => hex, headers = {} } = {}) => {
    const signature = createHmac("sha256", process.env.APPLE_WEBHOOK_SECRET).update(body).digest("hex");
    return webhook.fetch(new Request("https://example.com/api/apple", {
      method: "POST", headers: { "x-apple-signature": "hmacsha256=" + digest(signature), ...headers }, body: sent, duplex: "half",
    }));
  };
  return { calls, deliver, webhook };
}
const eventTime = Date.parse("2026-12-01T12:00:00.000Z");
const appleEvent = (type, instance, timestamp = new Date(eventTime).toISOString()) =>
  JSON.stringify({ data: { type, attributes: { timestamp }, relationships: { instance: { data: { id: "17", type: instance } } } } }, null, 2);
const STORE_EVENT = appleEvent("appStoreVersionAppVersionStateUpdated", "appStoreVersions");

test("signed Apple events outside the five-minute window never dispatch", async t => {
  const { calls, deliver } = await appleWebhook(t);
  const at = offset => new Date(eventTime + offset).toISOString();
  for (const timestamp of [at(-300_001), at(300_001), null, "invalid", [at(0)]]) {
    const response = await deliver(appleEvent("appStoreVersionAppVersionStateUpdated", "appStoreVersions", timestamp));
    assert.equal(response.status, 400, String(timestamp));
  }
  assert.equal(calls.length, 0);
  assert.equal((await deliver(appleEvent("buildBetaDetailExternalBuildStateUpdated", "buildBetaDetails", at(-300_000)))).status, 202);
});

test("Apple webhook responses forbid caching and advertise POST on method errors", async t => {
  const { deliver, webhook } = await appleWebhook(t);
  const methodError = await webhook.fetch(new Request("https://example.com/api/apple"));
  assert.equal(methodError.status, 405);
  assert.equal(methodError.headers.get("Allow"), "POST");
  for (const response of [methodError, await deliver(STORE_EVENT), await deliver("{")]) {
    assert.equal(response.headers.get("Cache-Control"), "no-store");
  }
});

test("only authentic Apple distribution notifications request reconciliation on main", async t => {
  const { calls, deliver } = await appleWebhook(t);
  assert.equal((await deliver(STORE_EVENT, { sent: STORE_EVENT + " " })).status, 401);
  assert.equal((await deliver(appleEvent("other", "appStoreVersions"))).status, 204);
  assert.equal(calls.length, 0);
  const beta = appleEvent("buildBetaDetailExternalBuildStateUpdated", "buildBetaDetails");
  for (const [body, digest] of [[STORE_EVENT], [beta], [STORE_EVENT, (hex) => hex.toUpperCase()]]) {
    assert.equal((await deliver(body, { digest })).status, 202);
    const [url, dispatch, headers] = calls.pop();
    assert.equal(url, "https://api.github.com/repos/xenonbrowser/browser/actions/workflows/distribution.yml/dispatches");
    assert.deepEqual(dispatch, { ref: "main", inputs: { dry_run: false } });
    // GitHub refuses a request without a User-Agent.
    assert.equal(headers["User-Agent"], "xenonbrowser-site-webhook");
    assert.equal(headers["X-GitHub-Api-Version"], "2022-11-28");
    assert.equal(headers.Accept, "application/vnd.github+json");
  }
});

test("an Apple notification over 64 KB is refused before its signature is checked", async t => {
  const { calls, deliver } = await appleWebhook(t);
  const limit = 64 * 1024;
  assert.equal((await deliver(STORE_EVENT.padEnd(limit))).status, 202);
  assert.equal(calls.length, 1);
  assert.equal((await deliver(STORE_EVENT.padEnd(limit + 1))).status, 413);
  assert.equal((await deliver(STORE_EVENT, { headers: { "content-length": String(limit + 1) } })).status, 413);

  // A sender that never ends its body and declares no length is cut off at the limit.
  let pulled = 0;
  const endless = new ReadableStream({ pull(controller) { pulled += 1024; controller.enqueue(new Uint8Array(1024)); } });
  assert.equal((await deliver(STORE_EVENT, { sent: endless })).status, 413);
  assert.ok(pulled < 2 * limit, `${pulled} bytes read`);
  assert.equal(calls.length, 1);
});

test("a GitHub dispatch that does not answer within ten seconds reports a failed delivery", async t => {
  const limits = [];
  t.mock.method(AbortSignal, "timeout", (ms) => {
    limits.push(ms);
    return AbortSignal.abort(new DOMException("The operation timed out", "TimeoutError"));
  });
  const { deliver } = await appleWebhook(t, ({ signal }) => {
    signal?.throwIfAborted();
    return new Response(null, { status: 204 });
  });
  assert.equal((await deliver(STORE_EVENT)).status, 502);
  assert.deepEqual(limits, [10_000]);
});

test("entry anchors survive channel regrouping in hosted and offline pages without changing legacy links", t => {
  const dir = mkdtempSync(join(tmpdir(), "xenon-anchors-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const a = "note-" + "a".repeat(32);
  const b = "note-" + "b".repeat(32);
  const delta = "### Fixed\n- Save tabs. <!-- " + b + " -->";
  const notes = "### New\n- Save tabs. <!-- " + a + " -->\n" + delta;
  const current = { version: "2.0.0", number: "2", sha: "b".repeat(40), body: notes, notes, delta };
  const releases = [recordedRelease(current.version, [{ ...current, storeAt: "2026-01-01T00:00:00Z" }])];
  const sources = [a, b].map((anchor, i) => ({ pr: i + 1, entries: [{ anchor, summary: "Save tabs." }] }));
  build(dir, { releases, sources });
  buildAppBundle(join(dir, "offline"), { current, releases, sources });
  const readPage = file => readFileSync(join(dir, file), "utf8");
  for (const file of ["changelog/2.0.0/index.html", "changelog/latest/index.html", "offline/2.0.0.html"]) {
    const page = readPage(file);
    assert.ok(page.includes('<li id="' + a + '">Save tabs.'));
    assert.ok(page.includes('<li id="' + b + '">Save tabs.'));
    assert.deepEqual([...page.matchAll(/class="cl-pr" href="[^"]+\/pull\/(\d+)"/gu)].map(m => m[1]), ["1", "2"]);
    assert.match(page, /href="#notes-2"/u);
    assert.doesNotMatch(page, /&lt;!-- note-/u);
  }
  const beta = readPage("offline/testflight/2.0.0.html");
  assert.ok(beta.includes('<li id="' + b + '">Save tabs.'));
  assert.ok(!beta.includes(a));
  assert.match(beta, /data-installed="testflight:2.0.0:2"/u);
  assert.match(readPage("offline/2.0.0.html"), /data-installed="store:2.0.0:2"/u);
  assert.doesNotMatch(readPage("changelog/2.0.0/index.html"), /data-installed=/u);
});

test("only production asks GitHub for releases when a push leaves the site alone", async t => {
  const refused = async () => { throw new Error("returned 403"); };
  assert.equal(await buildWanted({ changed: false, env: { VERCEL_ENV: "preview" }, read: refused }), false);
  assert.equal(await buildWanted({ changed: true, env: { VERCEL_ENV: "preview" }, read: refused }), true);
  await assert.rejects(buildWanted({ changed: false, env: { VERCEL_ENV: "production" }, read: refused }), /403/);
  assert.equal(await buildWanted({ changed: false, env: { VERCEL_ENV: "production" }, read: async () => ({ releases: [], published: [] }) }), false);

  let reads = 0;
  const preview = await releasesFor({ VERCEL_ENV: "preview" }, () => { reads++; return refused(); });
  assert.equal(reads, 1);
  const dir = mkdtempSync(join(tmpdir(), "xenon-preview-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  build(dir, { releases: preview });
  assert.ok(existsSync(join(dir, "changelog/0.2.0/index.html")));
  await assert.rejects(releasesFor({ VERCEL_ENV: "production" }, refused), /403/);
  assert.deepEqual(await releasesFor({ VERCEL_ENV: "production" }, async () => [{ tag_name: "v1.0.0" }]), [{ tag_name: "v1.0.0" }]);
});

test("Pipeline mode retires signed Apple dispatches and never falls back to GitHub on outage", async t => {
  const { calls, deliver } = await appleWebhook(t);
  const env = process.env;
  env.XENON_PUBLIC_FEED = "https://public.example/changelog/v1/xenon";
  assert.equal((await deliver(STORE_EVENT)).status, 410);
  assert.equal((await deliver(STORE_EVENT)).status, 410);
  assert.equal(calls.length, 0);
  t.mock.method(globalThis, "fetch", async (url, options) => {
    assert.equal(url, env.XENON_PUBLIC_FEED);
    assert.equal(options.redirect, "error");
    assert.equal(new Headers(options.headers).has("authorization"), false);
    return new Response(null, { status: 503 });
  });
  await assert.rejects(releasesFor(env, async () => [publicRelease("1.0.0", "- Private.")]), /503/u);
});

test("Pipeline publishes the selected beta while keeping private builds out and older release links working", async t => {
  const env = { XENON_PUBLIC_FEED: "https://public.example/changelog/v1/xenon" };
  const beta = { channel: "beta", number: "3", releasedAt: "2026-01-03T00:00:00Z" };
  const row = { ...beta, version: "2.0.0", active: true, history: [beta],
    notes: [{ anchor: "b".repeat(32), text: "Restore closed tabs." }] };
  t.mock.method(globalThis, "fetch", async () => Response.json({ schema: 1, versions: [row] }));
  const store = { number: "1", sha: "a".repeat(40), notes: "- Old change.", storeAt: "2026-01-01T00:00:00Z", storeActive: true };
  const prior = { number: "2", sha: "b".repeat(40), notes: "- Earlier beta.", publicAt: "2026-01-02T00:00:00Z", active: true };
  store.observation = prior.observation = observation([store, prior]);
  const read = async () => [recordedRelease("1.0.0", [store]),
    recordedRelease("2.0.0", [prior, { number: "4", sha: "c".repeat(40), notes: "- Internal only." }])];
  const dir = mkdtempSync(join(tmpdir(), "pipeline-feed-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  build(dir, { releases: await releasesFor(env, read), env: {} });
  const html = readFileSync(join(dir, "changelog/2.0.0/index.html"), "utf8");
  assert.match(html, /Restore closed tabs\./u);
  assert.match(html, /Join TestFlight beta/u);
  assert.doesNotMatch(html, /Internal only/u);
  assert.ok(existsSync(join(dir, "changelog/1.0.0/index.html")));
  row.history = [{ ...beta, channel: "internal" }];
  await assert.rejects(releasesFor(env, read), /Invalid public release/u);
});
