import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { test } from "node:test";

const ads = { id: "ads", name: "Ads", group: "Ads", address: "https://example.org/ads.txt", defaultOn: true };
const extra = { id: "extra", name: "Extra", group: "Trackers", address: "https://example.org/extra.txt", defaultOn: false };
const sources = [ads, extra];
const adultSites = { id: "oisd-nsfw-small", name: "OISD NSFW Small", address: "https://example.org/adult.txt" };

const adBlock = "[Adblock Plus 2.0]\n||example.org^\n", adult = "# Title: oisd nsfw_small\nexample.xxx\n";

// A checkout with one package, whose list names its rule files, and an app folder with nothing copied yet.
function checkout(t, { filters = sources, rules = { "b.json": '{\n    "b": {\n\t"text": " two  words"\n    }\n}\n', "a.json": '{"a":{}}' } } = {}) {
  const cwd = mkdtempSync(join(tmpdir(), "xenon-bundle-"));
  t.after(() => rmSync(cwd, { recursive: true, force: true }));
  const write = (path, value) => {
    mkdirSync(dirname(join(cwd, path)), { recursive: true });
    writeFileSync(join(cwd, path), typeof value === "string" ? value : JSON.stringify(value));
  };
  write("scripts/third-party.json", { packages: [{ package: "sample", destination: ".", files: ["LICENSE"], rules: "list.json" }], filters, adultSites });
  write("package.json", { devDependencies: { sample: "1.0.0" } });
  write("node_modules/sample/package.json", { version: "1.0.0" });
  const host = "https://raw.githubusercontent.com/example/sample/refs/";
  write("node_modules/sample/list.json", { references: Object.keys(rules).map(file => host + file) });
  for (const [file, rule] of Object.entries(rules)) write("node_modules/sample/" + file, rule);
  write("node_modules/sample/LICENSE", "sample");
  mkdirSync(join(cwd, "Xenon.app"));
  return { cwd, write, run: (mode, env) => spawnSync(join(import.meta.dirname, "third-party.sh"), [mode, "Xenon.app"],
    { cwd, encoding: "utf8", env: { ...process.env, ...env } }) };
}

function check(t, catalog, filters = sources, list = adBlock, adultList = adult, rules = '[{"b": {"text": " two  words"}},{"a":{}}]\n') {
  const { write, run } = checkout(t, { filters });
  write("Xenon.app/Rules.json", rules);
  for (const path of ["LICENSE", "Xenon.app/LICENSE"]) write(path, "sample");
  for (const dir of ["XenonApp/Resources", "Xenon.app"]) {
    write(`${dir}/Acknowledgements.json`, []);
    write(`${dir}/AdultSiteAdditions.txt`, "# local additions\n");
  }
  write("Xenon.app/FilterLists/ads.txt", list);
  if (adultList != null) write("Xenon.app/AdultSites.txt", adultList);
  const path = "Xenon.app/FilterLists/catalog.json";
  if (catalog !== undefined) write(path, catalog);
  return run("--check");
}

// Copies into the app folder as a build does. `online` answers curl from the two lists; without it every download fails.
function copy(t, { online = true, configuration = "Debug", cached = false, rules } = {}) {
  const { cwd, write, run } = checkout(t, { rules });
  mkdirSync(join(cwd, "temp"));
  writeFileSync(join(cwd, "curl"), `#!/bin/sh
    echo "$*" >> "${cwd}/requests"
    while [ "$#" -gt 1 ]; do [ "$1" = -o ] && file=$2; shift; done
    ${online ? `case "$1" in */ads.txt) cat "${cwd}/ads" ;; *) cat "${cwd}/adult" ;; esac > "$file"` : 'echo partial > "$file"; exit 22'}`, { mode: 0o755 });
  write("ads", adBlock);
  write("adult", adult);
  if (cached) {
    write(".build/FilterLists/ads.txt", adBlock.replace("example.org", "cached.example"));
    write(".build/AdultSites/oisd-nsfw-small.txt", adult);
  }
  write("Xenon.app/Rules.json", "[]");
  const result = run("--copy", { PATH: cwd + ":" + process.env.PATH, TEMP_DIR: join(cwd, "temp"), CONFIGURATION: configuration });
  const read = path => readFileSync(join(cwd, path), "utf8");
  return { ...result, read, left: readdirSync(join(cwd, "temp")), requests: () => read("requests").trim().split("\n") };
}

test("a build copies the downloaded lists and every rule file by its exact path", t => {
  // Spaces and a wildcard are ordinary characters in a path the package's list names.
  const result = copy(t, { rules: { "Rules/two words.json": '{"a":1}', "Rules/*.json": '{"b":2}' } });
  assert.equal(result.status, 0, result.stderr);
  assert.deepEqual(JSON.parse(result.read("Xenon.app/Rules.json")), [{ a: 1 }, { b: 2 }]);
  assert.equal(result.read("Xenon.app/FilterLists/ads.txt"), adBlock);
  assert.equal(result.read("Xenon.app/AdultSites.txt"), adult);
  assert.deepEqual(result.left, []);
  assert.equal(result.requests().length, 2);
  for (const request of result.requests()) assert.match(request, /--retry 3 --retry-all-errors/);
});

test("a rule file that is not JSON stops the build and keeps the rules already in the app", t => {
  const result = copy(t, { rules: { "a.json": '{"a":1}', "b.json": '{"b":' } });
  assert.equal(result.status, 1, result.stderr);
  assert.match(result.stderr, /error: .*sample\/list\.json/);
  assert.equal(result.read("Xenon.app/Rules.json"), "[]");
  assert.deepEqual(result.left, []);
});

test("only a development build may ship a saved list when the download fails", t => {
  const debug = copy(t, { online: false, cached: true });
  assert.equal(debug.status, 0, debug.stderr);
  assert.match(debug.stderr, /warning: Using cached Ads/);
  assert.match(debug.read("Xenon.app/FilterLists/ads.txt"), /cached\.example/);
  assert.deepEqual(debug.left, []);
  const release = copy(t, { online: false, cached: true, configuration: "Release" });
  assert.equal(release.status, 1, release.stderr);
  assert.match(release.stderr, /error: .*Ads/);
  assert.deepEqual(release.left, []);
});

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
    const result = check(t, sources, sources, adBlock, broken);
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
