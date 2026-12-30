#!/usr/bin/env node
// `node scripts/link-apps.cjs`: builds XenonApp/Resources/LinkApps.json, the apps "Open Links in Apps" can offer, from
// scripts/link-apps.txt.
//
// For each app's first site it reads the site's association file from Apple's CDN, which names the apps allowed to open
// the site's links, then looks those apps up in the App Store for an icon. An app whose site names none is dropped
// unless it is opened by its own scheme. Prints which App Store app each name got, to check by eye, and what it
// dropped. LINK_APPS_CACHE names a folder that keeps the answers between runs.
const { createHash } = require("node:crypto");
const { existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } = require("node:fs");
const { join } = require("node:path");

const root = join(__dirname, "..");
// What iOS 27 answers for. It ignores the schemes after these.
const askable = 25;
const stores = ["us", "gb", "de", "fr", "se", "jp", "kr", "cn"];
const sleep = (seconds) => new Promise((done) => setTimeout(done, seconds * 1000));

/** The text at a URL, whether it came from the network and the file that keeps it; empty when the server has none. */
async function get(url) {
  const cache = process.env.LINK_APPS_CACHE;
  if (cache) mkdirSync(cache, { recursive: true });
  const kept = cache && join(cache, createHash("sha1").update(url).digest("hex"));
  if (kept && existsSync(kept)) return { text: readFileSync(kept, "utf8"), asked: false, kept };
  for (let attempt = 0; attempt < 4; attempt++) {
    try {
      const response = await fetch(url, { headers: { "user-agent": "link-apps" }, signal: AbortSignal.timeout(20000) });
      if (response.ok) {
        const text = await response.text();
        if (kept) writeFileSync(kept, text);
        return { text, asked: true, kept };
      }
      if (![403, 429, 500, 502, 503].includes(response.status)) break;
      await sleep(20 * (attempt + 1));
    } catch {
      await sleep(2);
    }
  }
  return { text: "", asked: true };
}

/** The bundle identifiers a site lets open its links. */
async function claimants(host) {
  for (const name of [host, `www.${host}`]) {
    // Some files are signed and some are not quite JSON, so the app identifiers are read as text: a ten-character
    // team, a dot and the bundle identifier, after the "applinks" key.
    const { text } = await get(`https://app-site-association.cdn-apple.com/a/v1/${name}`);
    let links = text.includes('"applinks"') ? text.slice(text.indexOf('"applinks"')) : "";
    for (const other of ['"webcredentials"', '"activitycontinuation"', '"appclips"']) links = links.split(other)[0];
    const found = [...links.matchAll(/"[A-Z0-9]{10}\.([A-Za-z0-9.-]+)"/g)].map((match) => match[1]);
    if (found.length) return [...new Set(found)];
  }
  return [];
}

/** The App Store's results for a lookup. A reply that is not JSON would silently drop its apps from the list. */
async function lookup(url) {
  const { text, asked, kept } = await get(url);
  try {
    return { results: JSON.parse(text || "{}").results ?? [], asked };
  } catch (error) {
    if (kept) rmSync(kept, { force: true });
    throw new Error(`${url} did not answer with JSON (${error.message}). Run this again later.`);
  }
}

/** App Store records by bundle identifier. A later store is asked only about apps no earlier one had. */
async function store(claims) {
  const records = new Map();
  for (const country of stores) {
    const missing = [...new Set(claims.filter((claim) => !claim.some((bundle) => records.has(bundle))).flat())];
    for (let start = 0; start < missing.length; start += 40) {
      const query = encodeURIComponent(missing.slice(start, start + 40).join(","));
      const answer = await lookup(`https://itunes.apple.com/lookup?bundleId=${query}&country=${country}&entity=software`);
      for (const result of answer.results) {
        if (!records.has(result.bundleId)) records.set(result.bundleId, result);
      }
      // The App Store answers about twenty lookups a minute.
      if (answer.asked) await sleep(3.5);
    }
  }
  return records;
}

function listed() {
  const list = (text) => text.split(",").map((part) => part.trim()).filter(Boolean);
  const apps = [];
  for (const line of readFileSync(join(root, "scripts/link-apps.txt"), "utf8").split("\n")) {
    if (!line.trim() || line.startsWith("#")) continue;
    const [name, sites = "", schemes = "", rewrite = "", bundle = "", follow = ""] = line.split("|").map((part) => part.trim());
    const app = { name, sites: list(sites), schemes: list(schemes).map((scheme) => scheme.replace(/!+$/, "")) };
    if (list(schemes).some((scheme) => scheme.endsWith("!"))) app.detect = true;
    if (rewrite) app.rewrite = rewrite;
    if (follow) app.follow = list(follow);
    if (bundle.startsWith("com.apple.") && app.sites.length && !rewrite) app.direct = true;
    apps.push({ app, bundle });
  }
  return apps;
}

async function main() {
  const apps = listed();
  const marked = apps.filter(({ app }) => app.detect).length;
  if (marked > askable) throw new Error(`${marked} apps are marked with "!", and iOS answers for ${askable} schemes.`);
  const claims = [];
  for (let start = 0; start < apps.length; start += 8) {
    const batch = apps.slice(start, start + 8).map(({ app, bundle }) => {
      if (bundle || app.rewrite || !app.sites.length) return bundle ? [bundle] : [];
      return claimants(app.sites[0].split("/")[0]).then((found) => found.slice(0, 12));
    });
    claims.push(...(await Promise.all(batch)));
  }
  const records = await store(claims);

  const kept = [];
  const dropped = [];
  apps.forEach(({ app, bundle }, index) => {
    const found = claims[index].filter((claim) => records.has(claim)).map((claim) => records.get(claim));
    const words = app.name.toLowerCase().replaceAll("+", "").split(/\s+/).filter(Boolean);
    const named = bundle ? [] : found.filter((record) => words.every((word) => record.trackName.toLowerCase().includes(word)));
    const record = named[0] ?? found[0];
    if (record) {
      app.icon = record.artworkUrl100;
      console.error(`${app.name} = ${record.trackName} (${record.bundleId})`);
    } else if (app.sites.length && !app.rewrite && !bundle) {
      dropped.push(`${app.name} (${claims[index].length ? "not in the App Store" : "no app claims the site"})`);
      return;
    }
    kept.push(app);
  });

  const detect = kept.filter((app) => app.detect).map((app) => app.schemes[0]).sort();
  const key = (app) => app.name.toLowerCase();
  kept.sort((a, b) => (key(a) < key(b) ? -1 : key(a) > key(b) ? 1 : 0));
  writeFileSync(join(root, "XenonApp/Resources/LinkApps.json"), `${JSON.stringify(kept, null, 1)}\n`);
  console.log(`${kept.length} apps written, ${detect.length} asked about by scheme (iOS allows ${askable}), for LSApplicationQueriesSchemes in Config/Info.plist:`);
  console.log(detect.map((scheme) => `\t\t<string>${scheme}</string>`).join("\n"));
  console.error(["dropped:", ...dropped].join("\n  "));
}

main().catch((error) => {
  console.error(`link-apps: ${error.message}`);
  process.exit(1);
});
