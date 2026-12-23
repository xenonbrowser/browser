import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";

const ads = { id: "ads", name: "Ads", group: "Ads", address: "https://example.org/ads.txt", defaultOn: true };
const extra = { id: "extra", name: "Extra", group: "Trackers", address: "https://example.org/extra.txt", defaultOn: false };
const sources = [ads, extra];
const adultSites = { id: "oisd-nsfw-small", name: "OISD NSFW Small", address: "https://example.org/adult.txt" };

function check(t, catalog, filters = sources, list = "[Adblock Plus 2.0]\n||example.org^\n",
               adultList = "# Title: oisd nsfw_small\nexample.xxx\n", rules = '[{"b": {"text": " two  words"}},{"a":{}}]\n') {
  const cwd = mkdtempSync(join(tmpdir(), "xenon-bundle-"));
  t.after(() => rmSync(cwd, { recursive: true, force: true }));
  for (const dir of ["scripts", "node_modules/sample", "XenonApp/Resources", "Xenon.app/FilterLists"]) {
    mkdirSync(join(cwd, dir), { recursive: true });
  }
  const write = (path, value) => writeFileSync(join(cwd, path), typeof value === "string" ? value : JSON.stringify(value));
  write("scripts/third-party.json", { packages: [{ package: "sample", destination: ".", files: ["LICENSE"], rules: "list.json" }], filters, adultSites });
  write("package.json", { devDependencies: { sample: "1.0.0" } });
  write("node_modules/sample/package.json", { version: "1.0.0" });
  const host = "https://raw.githubusercontent.com/example/sample/refs/";
  write("node_modules/sample/list.json", { references: ["b.json", "a.json"].map(file => host + file) });
  write("node_modules/sample/a.json", { a: {} });
  write("node_modules/sample/b.json", '{\n    "b": {\n\t"text": " two  words"\n    }\n}\n');
  write("Xenon.app/Rules.json", rules);
  for (const path of ["LICENSE", "node_modules/sample/LICENSE", "Xenon.app/LICENSE"]) write(path, "sample");
  for (const dir of ["XenonApp/Resources", "Xenon.app"]) {
    write(`${dir}/Acknowledgements.json`, []);
    write(`${dir}/AdultSiteAdditions.txt`, "# local additions\n");
  }
  write("Xenon.app/FilterLists/ads.txt", list);
  if (adultList != null) write("Xenon.app/AdultSites.txt", adultList);
  const path = "Xenon.app/FilterLists/catalog.json";
  if (catalog !== undefined) write(path, catalog);
  return spawnSync(join(import.meta.dirname, "third-party.sh"), ["--check", "Xenon.app"], { cwd, encoding: "utf8" });
}

test("accepts AdGuard's commented Adblock header", (t) => {
  const result = check(t, sources, sources, "![Adblock Plus 2.0]\n$removeparam=clid\n");
  assert.equal(result.status, 0, result.stderr);
});

test("accepts an equivalent catalog with just the default list bundled", (t) => {
  const result = check(t, JSON.stringify(sources, null, 2));
  assert.equal(result.status, 0, result.stderr);
});

for (const [reason, catalog, manifest] of [
  ["missing", undefined],
  ["malformed", "{"],
  ["incomplete", [ads]],
  ["stale address", [ads, { ...extra, address: "https://example.org/old.txt" }]],
  ["changed default", [{ ...ads, defaultOn: false }, extra]],
  // Matching the manifest alone cannot guarantee that FilterLists.Source can decode the catalog.
  ...[
    ["duplicate ID", { id: ads.id }],
    ["unknown group", { group: "Other" }],
    ["non-boolean default", { defaultOn: "false" }],
    ["insecure URL", { address: "http://example.org/extra.txt" }],
    ["missing host", { address: "https://" }],
  ].map(([reason, fields]) => {
    const invalid = [ads, { ...extra, ...fields }];
    return [reason, invalid, invalid];
  }),
]) {
  test(`rejects a broken catalog (${reason}) even with valid list text`, (t) => {
    const result = check(t, catalog, manifest);
    assert.equal(result.status, 1, result.stderr);
    assert.match(result.stderr, /FilterLists\/catalog\.json/);
  });
}

test("rejects a bundled default without any rules", (t) => {
  const result = check(t, sources, sources, "[Adblock Plus 2.0]\n");
  assert.equal(result.status, 1);
  assert.match(result.stderr, /Invalid bundled Ads/);
});

test("rejects a missing or malformed bundled adult-site list", (t) => {
  for (const broken of [null, "# comments only\n", "<html>error</html>\n"]) {
    const result = check(t, sources, sources, "[Adblock Plus 2.0]\n||example.org^\n", broken);
    assert.equal(result.status, 1, result.stderr);
    assert.match(result.stderr, /Invalid bundled OISD NSFW Small/);
  }
});

test("rejects bundled rules that differ from the package's own list", (t) => {
  // Another file, a missing rule and another order, as a later rule replaces an earlier one with the same name.
  for (const broken of ['{"b":{},"a":{}}\n', '[{"b": {"text": " two  words"}}]\n', '[{"a":{}},{"b": {"text": " two  words"}}]\n']) {
    const result = check(t, sources, sources, undefined, undefined, broken);
    assert.equal(result.status, 1, result.stdout + result.stderr);
    assert.match(result.stdout + result.stderr, /Rules\.json/);
  }
});
