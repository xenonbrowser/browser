// scripts/third-party.sh downloads the filter lists while the app builds and records what it took in the app.
// Both the build check and the release check compare the bundled lists with that record.
import { hash } from "node:crypto";
import { existsSync, readFileSync } from "node:fs";
import { join } from "node:path";

const record = "downloads.json";

function read(path) {
  try {
    return readFileSync(path);
  } catch (error) {
    if (error.code !== "ENOENT") throw error;
  }
}

/** The recorded name, address, bytes, rules and SHA-256 of each list this checkout bundles, once every list in `app`
 * matches its record. */
export function bundledLists(app) {
  const { filters, adultSites } = JSON.parse(readFileSync("scripts/third-party.json", "utf8"));
  const sources = filters.filter(source => source.defaultOn).map(source => [source, `FilterLists/${source.id}.txt`]);
  if (adultSites) sources.push([adultSites, "AdultSites.txt"]);
  const file = read(join(app, "FilterLists", record));
  if (!file) throw new Error(`Missing FilterLists/${record}`);
  const records = JSON.parse(file);
  if (!Array.isArray(records) || records.length !== sources.length) {
    throw new Error(`FilterLists/${record} does not name every bundled list`);
  }
  return sources.map(([{ name, address, minRules }, path], index) => {
    const { bytes, rules, sha256 } = records[index];
    const body = read(join(app, path));
    if (!body) throw new Error(`Invalid bundled ${name}: ${path} is missing`);
    if (records[index].name !== name || records[index].address !== address || !(rules >= minRules) ||
        bytes !== body.length || sha256 !== hash("sha256", body)) {
      throw new Error(`Invalid bundled ${name}: ${path} differs from FilterLists/${record}`);
    }
    return { name, address, bytes, rules, sha256 };
  });
}

/** The lists of a signed app, or undefined when the selected commit predates the record. */
export function archivedLists(app) {
  const script = "scripts/third-party.sh";
  if (existsSync(script) && readFileSync(script, "utf8").includes(record)) return bundledLists(app);
}

/** Checks the lists in saved product evidence. Evidence saved before the record has none. */
export function checkLists(lists) {
  if (lists === undefined) return;
  const count = value => Number.isSafeInteger(value) && value > 0;
  if (!Array.isArray(lists) || !lists.length || !lists.every(({ name, address, bytes, rules, sha256 }) =>
    name && address?.startsWith("https://") && count(bytes) && count(rules) && /^[a-f0-9]{64}$/u.test(sha256))) {
    throw new Error("Conflicting filter list evidence");
  }
}
