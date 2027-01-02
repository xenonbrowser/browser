import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { hash } from "node:crypto";
import { mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { test } from "node:test";
import { standInEnv } from "./test-helpers.mjs";

const ads = { id: "ads", name: "Ads", group: "Ads", address: "https://example.org/ads.txt", defaultOn: true, minRules: 1 };
const extra = { id: "extra", name: "Extra", group: "Trackers", address: "https://example.org/extra.txt", defaultOn: false };
const sources = [ads, extra];
const adultSites = { id: "oisd-nsfw-small", name: "OISD NSFW Small", address: "https://example.org/adult.txt", minRules: 1 };

const adBlock = "[Adblock Plus 2.0]\n||example.org^\n", adult = "# Title: oisd nsfw_small\nexample.xxx\n";
const cachedAds = "[Adblock Plus 2.0]\n! A comment\n||cached.example^\n##.ad\n";

// A bundled list as the app's downloads.json records it. Each list in these tests has one rule unless it says otherwise.
const recorded = ({ name, address }, list, rules = 1) =>
  ({ name, address, bytes: Buffer.byteLength(list), rules, sha256: hash("sha256", list) });

// A checkout with one package, whose list names its rule files, and an app folder that holds only what Xcode copies.
function checkout(t, { filters = sources, adult: adultSource = adultSites, rules = { "b.json": '{\n    "b": {\n\t"text": " two  words"\n    }\n}\n', "a.json": '{"a":{}}' } } = {}) {
  const cwd = mkdtempSync(join(tmpdir(), "xenon-bundle-"));
  t.after(() => rmSync(cwd, { recursive: true, force: true }));
  const write = (path, value) => {
    mkdirSync(dirname(join(cwd, path)), { recursive: true });
    writeFileSync(join(cwd, path), typeof value === "string" ? value : JSON.stringify(value));
  };
  write("scripts/third-party.json", { packages: [{ package: "sample", destination: ".", files: ["LICENSE"], rules: "list.json" }], filters, adultSites: adultSource });
  write("package.json", { devDependencies: { sample: "1.0.0" } });
  write("node_modules/sample/package.json", { version: "1.0.0" });
  const host = "https://raw.githubusercontent.com/example/sample/refs/";
  write("node_modules/sample/list.json", { references: Object.keys(rules).map(file => host + file) });
  for (const [file, rule] of Object.entries(rules)) write("node_modules/sample/" + file, rule);
  write("node_modules/sample/LICENSE", "sample");
  for (const path of ["LICENSE", "Xenon.app/LICENSE"]) write(path, "sample");
  for (const dir of ["XenonApp/Resources", "Xenon.app"]) {
    write(`${dir}/Acknowledgements.json`, []);
    write(`${dir}/AdultSiteAdditions.txt`, "# local additions\n");
  }
  return { cwd, write, run: (mode, env) => spawnSync(join(import.meta.dirname, "third-party.sh"), [mode, "Xenon.app"],
    { cwd, encoding: "utf8", env: { ...standInEnv(cwd), ...env } }) };
}

function check(t, catalog, filters = sources, list = adBlock, adultList = adult, rules = '[{"b": {"text": " two  words"}},{"a":{}}]\n', adultSource = adultSites) {
  const { write, run } = checkout(t, { filters, adult: adultSource });
  write("Xenon.app/Rules.json", rules);
  write("Xenon.app/FilterLists/ads.txt", list);
  write("Xenon.app/FilterLists/downloads.json", [recorded(ads, list), recorded(adultSites, adultList ?? adult)]);
  if (adultList != null) write("Xenon.app/AdultSites.txt", adultList);
  const path = "Xenon.app/FilterLists/catalog.json";
  if (catalog !== undefined) write(path, catalog);
  return run("--check");
}

// Copies into the app folder as a build does. `online` answers curl from the two lists; without it every download fails.
function copy(t, { online = true, configuration = "Debug", cached = false, filters, rules } = {}) {
  const { cwd, write, run } = checkout(t, { filters, rules });
  mkdirSync(join(cwd, "temp"));
  writeFileSync(join(cwd, "curl"), `#!/bin/sh
    echo "$*" >> "${cwd}/requests"
    while [ "$#" -gt 1 ]; do [ "$1" = -o ] && file=$2; shift; done
    ${online ? `case "$1" in */ads.txt) cat "${cwd}/ads" ;; *) cat "${cwd}/adult" ;; esac > "$file"` : 'echo partial > "$file"; exit 22'}`, { mode: 0o755 });
  write("ads", adBlock);
  write("adult", adult);
  if (cached) {
    write(".build/FilterLists/ads.txt", cachedAds);
    write(".build/AdultSites/oisd-nsfw-small.txt", adult);
  }
  write("Xenon.app/Rules.json", "[]");
  const result = run("--copy", { TEMP_DIR: join(cwd, "temp"), CONFIGURATION: configuration });
  const read = path => readFileSync(join(cwd, path), "utf8");
  return { ...result, read, write, check: () => run("--check"), left: readdirSync(join(cwd, "temp")), requests: () => read("requests").trim().split("\n") };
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

// Copies as a build does, with the list in a package's data folder and Kagi's own bangs beside it.
function copyBangs(t, bangs, kagi) {
  const { cwd, write, run } = checkout(t, { filters: [] });
  write("scripts/third-party.json", { packages: [{ package: "sample", destination: "Sample", files: ["LICENSE"], bangs: "data" }], filters: [] });
  write("node_modules/sample/data/bangs.json", bangs);
  write("node_modules/sample/data/kagi_bangs.json", kagi);
  const { status, stderr } = run("--copy", { TEMP_DIR: cwd });
  return { status, stderr, read: () => JSON.parse(readFileSync(join(cwd, "Xenon.app/Sample/Bangs.json"), "utf8")) };
}

test("a build writes the bang list in the app's shape", t => {
  const site = { s: "Ü Site", d: "search.example.org", t: "site", u: "https://search.example.org/find?q={{{s}}}&again={{{s}}}" };
  const result = copyBangs(t, [
    { ...site, ts: ["ü"], c: "Tech", sc: "Blogs" },
    { ...site, t: "base", fmt: ["open_base_path", "url_encode_placeholder"], d: "example.org" },
    { ...site, t: "snap", fmt: ["open_snap_domain", "url_encode_space_to_plus"], ad: "example.org/start" },
    { ...site, t: "user", d: "{{{s}}}.example.org", u: "https://{{{s}}}.example.org/" },
    // A search on Kagi, and a query split by a pattern, stay with the search engine.
    { ...site, t: "relative", d: "kagi.com", u: "/search?q={{{s}}}+site:example.org" },
    { ...site, t: "pattern", u: "https://example.org/$1/$2", x: "(\\w+)\\s+(.*)" },
  ], [{ t: "i", ts: ["images"] }]);
  assert.equal(result.status, 0, result.stderr);
  const u = "https://search.example.org/find?q={query}&again={query}", n = "Ü Site";
  assert.deepEqual(result.read(), [
    { k: "site", a: ["ü"], n, c: "Tech", u, h: "https://search.example.org" },
    { k: "base", n, u, h: "https://search.example.org/", f: ["url_encode_placeholder"] },
    { k: "snap", n, u, h: "https://example.org/start", f: ["url_encode_space_to_plus"] },
    { k: "user", n, u: "https://{query}.example.org/", h: "https://example.org" },
  ]);
});

test("a listed bang that Kagi keeps for itself stops the build", t => {
  const result = copyBangs(t, [{ s: "Site", d: "example.org", t: "site", ts: ["images"], u: "https://example.org/{{{s}}}" }],
    [{ t: "i", ts: ["images"] }]);
  assert.equal(result.status, 1, result.stderr);
  assert.match(result.stderr, /!images/);
  assert.throws(result.read, { code: "ENOENT" });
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

test("a download below its list's minimum stops a release, and a development build uses its saved list", t => {
  const filters = [{ ...ads, minRules: 2 }, extra];
  const release = copy(t, { filters, cached: true, configuration: "Release" });
  assert.equal(release.status, 1, release.stderr);
  assert.match(release.stderr, /error: Ads has a download with 1 rules, below its minimum of 2/);
  const debug = copy(t, { filters, cached: true });
  assert.equal(debug.status, 0, debug.stderr);
  assert.match(debug.stderr, /warning: Using cached Ads/);
  assert.equal(debug.read("Xenon.app/FilterLists/ads.txt"), cachedAds);
  assert.equal(JSON.parse(debug.read("Xenon.app/FilterLists/downloads.json"))[0].sha256, hash("sha256", cachedAds));
  assert.equal(copy(t, { filters }).status, 1);
});

test("a build logs and records each list it bundles, and the check refuses one altered afterwards", t => {
  const built = copy(t, { configuration: "Release" });
  assert.equal(built.status, 0, built.stderr);
  const expected = [recorded(ads, adBlock), recorded(adultSites, adult)];
  const records = JSON.parse(built.read("Xenon.app/FilterLists/downloads.json"));
  assert.deepEqual(records.map(({ name, address, bytes, rules, sha256 }) => ({ name, address, bytes, rules, sha256 })), expected);
  for (const { name, address, bytes, rules, sha256 } of expected) {
    assert.ok(built.stdout.includes(`${name}: ${address}, ${bytes} bytes, ${rules} rules, sha256 ${sha256}\n`), built.stdout);
  }
  const untouched = built.check();
  assert.equal(untouched.status, 0, untouched.stdout + untouched.stderr);
  for (const [file, list, name] of [["FilterLists/ads.txt", adBlock, "Ads"], ["AdultSites.txt", adult, "OISD NSFW Small"]]) {
    built.write("Xenon.app/" + file, list.replace("example", "changed"));
    const altered = built.check();
    assert.equal(altered.status, 1, altered.stderr);
    assert.match(altered.stderr, new RegExp(`Invalid bundled ${name}: .*differs`));
    built.write("Xenon.app/" + file, list);
  }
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
    ["default list without a minimum", { defaultOn: true }],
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

test("rejects an adult-site list without a minimum", (t) => {
  const result = check(t, sources, sources, adBlock, adult, undefined, { ...adultSites, minRules: undefined });
  assert.equal(result.status, 1, result.stderr);
  assert.match(result.stderr, /oisd-nsfw-small needs minRules/);
});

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

test("local worktrees reuse the same AdblockFFI build until a build input changes", t => {
  const { cwd, write } = checkout(t);
  const script = join(import.meta.dirname, "third-party.sh");
  const stub = (name, body) => writeFileSync(join(cwd, name), "#!/bin/sh\n" + body, { mode: 0o755 });
  stub("cargo", '[ "$1" != -Vv ] || { cat "$HOME/cargo-version"; exit 0; }; echo "$*" >> "$HOME/builds"');
  write("cargo-version", "first");
  stub("rustc", "echo rustc");
  stub("xcodebuild", `[ "$1" != -version ] || exit 0
    while [ "$1" != -output ]; do shift; done
    mkdir -p "$2" && cp Core/AdblockFFI/src/lib.rs "$2/Info.plist"`);
  const build = (tree, source, CI = "false") => {
    for (const file of ["rust-toolchain.toml", "Core/AdblockFFI/Cargo.toml", "Core/AdblockFFI/Cargo.lock"]) write(tree + "/" + file, file);
    write(tree + "/Core/AdblockFFI/src/lib.rs", source);
    const result = spawnSync(script, ["--build"], { cwd: join(cwd, tree), encoding: "utf8",
      env: { ...standInEnv(cwd), HOME: cwd, CI, RUSTC: join(cwd, "rustc"), ADBLOCK_RESTORED: "" } });
    assert.equal(result.status, 0, result.stderr);
    assert.equal(readFileSync(join(cwd, tree, ".build/AdblockFFI.xcframework/Info.plist"), "utf8"), source);
    return readFileSync(join(cwd, "builds"), "utf8").trim().split("\n").length;
  };
  assert.equal(build("one", "first"), 3);
  write("one/.build/AdblockFFI.xcframework/Info.plist", "edited");
  assert.equal(build("two", "first"), 3);
  assert.equal(build("two", "changed"), 6);
  assert.equal(build("three", "first", "true"), 9);
  write("cargo-version", "next");
  assert.equal(build("four", "first"), 12);
});
