import { readFileSync } from "node:fs";
import { isDeepStrictEqual } from "node:util";

const path = process.argv[2];
const { filters } = JSON.parse(readFileSync("scripts/third-party.json", "utf8"));

function fail(reason) {
  console.error(`error: ${path}: ${reason}`);
  process.exit(1);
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
  const { id, name, group, address, defaultOn } = source ?? {};
  if (typeof id !== "string" || !/^[a-z0-9][a-z0-9._-]*$/i.test(id) || ids.has(id)) {
    fail(`invalid or duplicate source ID at index ${index}`);
  }
  ids.add(id);
  if (typeof name !== "string" || !name.trim()) fail(`${id} needs a name`);
  if (!groups.includes(group)) fail(`${id} has an unknown group`);
  if (typeof defaultOn !== "boolean") fail(`${id} needs a boolean defaultOn`);
  if (typeof address !== "string" || !/^https:\/\/[^/?#]/i.test(address) || /[\s\\]/.test(address) || !URL.canParse(address)) {
    fail(`${id} needs an HTTPS address`);
  }
}
