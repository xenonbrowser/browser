import { readFileSync } from "node:fs";
import { join } from "node:path";
import { isDeepStrictEqual } from "node:util";
import { bundledLists } from "./lib/filter-lists.mjs";

const app = process.argv[2];
const path = join(app, "FilterLists/catalog.json");
const { filters, adultSites } = JSON.parse(readFileSync("scripts/third-party.json", "utf8"));

function fail(reason) {
  console.error(`error: ${path}: ${reason}`);
  process.exit(1);
}

// A default list without a minimum could shrink to one rule and still ship.
function checkMinimum(id, minRules) {
  if (!Number.isSafeInteger(minRules) || minRules < 1) fail(`${id} needs minRules, a minimum rule count`);
}

let catalog;
try {
  catalog = JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(readFileSync(path)));
} catch (error) {
  fail(error.message);
}
if (!Array.isArray(filters) || !filters.length) fail("scripts/third-party.json needs a non-empty filters array");
if (!Array.isArray(catalog) || catalog.length !== filters.length) {
  fail(`expected an array of ${filters.length} sources from scripts/third-party.json`);
}

// Match FilterLists.Source even when the manifest itself contains a bad record.
const groups = ["Ads", "Trackers", "Security", "Annoyances", "Links"];
const ids = new Set();
for (const [index, source] of catalog.entries()) {
  if (!isDeepStrictEqual(source, filters[index])) {
    fail(`source at index ${index} differs from scripts/third-party.json`);
  }
  const { id, name, group, address, defaultOn, minRules } = source ?? {};
  if (typeof id !== "string" || !/^[a-z0-9][a-z0-9._-]*$/i.test(id) || ids.has(id)) {
    fail(`invalid or duplicate source ID at index ${index}`);
  }
  ids.add(id);
  if (typeof name !== "string" || !name.trim()) fail(`${id} needs a name`);
  if (!groups.includes(group)) fail(`${id} has an unknown group`);
  if (typeof defaultOn !== "boolean") fail(`${id} needs a boolean defaultOn`);
  if (defaultOn) checkMinimum(id, minRules);
  if (typeof address !== "string" || !/^https:\/\/[^/?#]/i.test(address) || /[\s\\]/.test(address) || !URL.canParse(address)) {
    fail(`${id} needs an HTTPS address`);
  }
}
if (adultSites) checkMinimum(adultSites.id, adultSites.minRules);

try {
  bundledLists(app);
} catch (error) {
  console.error(`error: ${error.message}`);
  process.exit(1);
}
