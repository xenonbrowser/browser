import { execFileSync } from "node:child_process";
import assert from "node:assert/strict";
import { hash } from "node:crypto";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { checkProducts, restoreNotes } from "./archive-notes.mjs";
import { buildFeatures, checkReportSigning, mirrors } from "./lib/features.mjs";
import { archivedLists } from "./lib/filter-lists.mjs";

const cloudContainer = "iCloud.dev.kil.xenon";
const cloudKeys = {
  environment: "com.apple.developer.icloud-container-environment",
  identifiers: "com.apple.developer.icloud-container-identifiers",
  services: "com.apple.developer.icloud-services",
};
const browserKey = "com.apple.developer.web-browser";

// A signed archive shaped like v1.11.0. `files` holds the entitlements files it was signed with, build variables included.
function signedArchive(included = ["report_sync"]) {
  const cloud = container => included.length ? { [cloudKeys.identifiers]: [container],
    [cloudKeys.environment]: "Production", [cloudKeys.services]: ["CloudKit"] } : {};
  const group = suffix => ({ "com.apple.security.application-groups": ["group.dev.kil.xenon" + suffix] });
  const app = { "aps-environment": "production", "com.apple.developer.user-fonts": ["app-usage"],
    "com.apple.developer.devicecheck.appattest-environment": "production", [browserKey]: true };
  const signing = id => ({ "application-identifier": "TEAM." + id, "com.apple.developer.team-identifier": "TEAM",
    "beta-reports-active": true, "get-task-allow": false });
  return {
    container: included.length ? cloudContainer : "",
    files: { app: { ...app, ...group("$(APP_IDENTIFIER_SUFFIX)"), ...cloud("$(XENON_REPORT_SYNC_CONTAINER)") },
      extension: group("$(APP_IDENTIFIER_SUFFIX)") },
    signed: { ...app, ...group(""), ...cloud(cloudContainer), ...signing("dev.kil.xenon") },
    extensions: ["OpenLink", "Widgets"].map(name =>
      ({ name: name + ".appex", signed: { ...group(""), ...signing("dev.kil.xenon." + name) } })),
    profile: { [browserKey]: true, [cloudKeys.identifiers]: [cloudContainer], [cloudKeys.services]: "*",
      [cloudKeys.environment]: ["Production", "Development"] },
  };
}

function signingError(change, included = ["report_sync"]) {
  const archive = signedArchive(included);
  change(archive);
  try {
    checkReportSigning({ included }, archive);
  } catch (error) {
    return error.message;
  }
}

test("a signed archive carries only its entitlements files and the keys that signing adds", () => {
  for (const included of [["report_sync"], ["stats_sync"], ["report_sync", "stats_sync"], []]) {
    checkReportSigning({ included }, signedArchive(included));
  }
  for (const [key, change] of [
    ["aps-environment", a => { a.signed["aps-environment"] = "development"; }],
    [browserKey, a => { delete a.signed[browserKey]; }],
    ["get-task-allow", a => { a.signed["get-task-allow"] = true; }],
    ["com.apple.developer.associated-domains", a => { a.signed["com.apple.developer.associated-domains"] = []; }],
    [cloudKeys.environment, a => { a.signed[cloudKeys.environment] = "Development"; }],
    [cloudKeys.services, a => { delete a.signed[cloudKeys.services]; }],
  ]) assert.equal(signingError(change), "Xenon.app is signed with the wrong entitlement: " + key);
  for (const [key, value] of [[browserKey, true], ["get-task-allow", true], [cloudKeys.services, ["CloudKit"]],
    ["com.apple.security.application-groups", ["group.dev.kil.xenon.dev"]]]) {
    assert.equal(signingError(a => { a.extensions[1].signed[key] = value; }),
      "Widgets.appex is signed with the wrong entitlement: " + key);
  }
});

test("entitlements files cannot approve the wrong capabilities for distribution", () => {
  const both = (key, value) => a => { a.files.app[key] = a.signed[key] = value; };
  const everywhere = (key, value) => a => { a.files.extension[key] = value; for (const e of a.extensions) e.signed[key] = value; };
  assert.match(signingError(both("aps-environment", "development")), /aps-environment/u);
  assert.match(signingError(both(browserKey, false)), /web-browser/u);
  assert.match(signingError(everywhere(browserKey, true)), /extension entitlement: com\.apple\.developer\.web-browser/u);
  assert.match(signingError(everywhere(cloudKeys.services, ["CloudKit"])), /extension entitlement: .*icloud-services/u);
  assert.match(signingError(both(cloudKeys.environment, "Development")), /Wrong CloudKit app signing/u);
  assert.match(signingError(both(cloudKeys.services, ["CloudKit"]), []), /Unexpected CloudKit app/u);
  assert.match(signingError(a => { a.container = cloudContainer; }, []), /Unexpected CloudKit app/u);
  assert.match(signingError(a => { a.container += ".dev"; }), /Wrong CloudKit app signing/u);
  assert.match(signingError(a => { a.profile[cloudKeys.identifiers] = [cloudContainer + ".dev"]; }), /profile/u);
});

test("frozen private CloudKit builds restore package sources and select the distribution container independently", t => {
  const cwd = process.cwd();
  const root = mkdtempSync(join(tmpdir(), "xenon-frozen-"));
  t.after(() => {
    process.chdir(cwd);
    rmSync(root, { recursive: true, force: true });
  });
  process.chdir(root);
  const report = { id: "REPORT_SYNC", name: "Reports", kind: "inseparable-multi-pr", reason: "Requires consent",
    owner: "XEN-1", activation: "XEN-2", prerequisites: ["XEN-3"], root: "Core/Sources/Features/REPORT_SYNC",
    files: [], proof: [{ path: "Xenon", contains: "restoreReports" }] };
  const stats = { id: "STATS_SYNC", name: "Stats", kind: "inseparable-multi-pr", reason: "Requires signed erasure",
    owner: "XEN-4", activation: "XEN-5", prerequisites: ["XEN-6"], root: "Core/Sources/Features/STATS_SYNC",
    files: [], proof: [{ path: "Xenon", contains: "syncStats" }] };
  mkdirSync("Config");
  mkdirSync(".github");
  writeFileSync("Config/Features.json", JSON.stringify([report, stats]));
  writeFileSync(".github/feature-flags.json", "{}");
  for (const feature of [report, stats]) {
    for (const dir of ["App", "Core", "Resources"]) mkdirSync(join(feature.root, dir), { recursive: true });
  }
  writeFileSync(report.root + "/Core/Transfer.swift", "func restoreReports() {}");
  writeFileSync(stats.root + "/Core/TotalsCloud.swift", "func syncStats() {}");
  buildFeatures({ generate: true });
  for (const [included, conditions] of [
    [["report_sync"], "XENON_FEATURE_REPORT_SYNC"],
    [["stats_sync"], "XENON_FEATURE_STATS_SYNC"],
    [["report_sync", "stats_sync"], "XENON_FEATURE_REPORT_SYNC XENON_FEATURE_STATS_SYNC"],
  ]) {
    // Internal archives start from a clean checkout and skip XcodeGen.
    rmSync(mirrors, { recursive: true });
    const snapshot = { variant: "internalOnly", included };
    const frozen = buildFeatures({ snapshot });
    assert.deepEqual({
      reportSource: existsSync(join(mirrors, "REPORT_SYNC_Transfer.swift")),
      statsSource: existsSync(join(mirrors, "STATS_SYNC_TotalsCloud.swift")),
      conditions: frozen.config.match(/^XENON_PENDING_CONDITIONS = (.+)$/mu)?.[1],
      container: frozen.config.match(/^XENON_REPORT_SYNC_CONTAINER = (.+)$/mu)?.[1],
    }, { reportSource: true, statsSource: true, conditions, container: "iCloud.dev.kil.xenon" });
  }
  const empty = { variant: "internalOnly", included: [] };
  for (const options of [{ ids: ["REPORT_SYNC"] }, { ids: ["STATS_SYNC"] }, { snapshot: empty }]) {
    assert.doesNotMatch(buildFeatures(options).config, /XENON_REPORT_SYNC_CONTAINER/u);
  }
});

test("restoring notes with an older design bounds its download and removes it afterwards", t => {
  const root = mkdtempSync(join(tmpdir(), "xenon-archive-notes-"));
  const { PATH, TMPDIR } = process.env;
  t.after(() => {
    process.env.PATH = PATH;
    if (TMPDIR === undefined) delete process.env.TMPDIR;
    else process.env.TMPDIR = TMPDIR;
    rmSync(root, { recursive: true, force: true });
  });
  const commit = "d".repeat(40);
  const notice = "The older design's notice";
  for (const dir of ["bin", "tmp", "design-" + commit]) mkdirSync(join(root, dir));
  writeFileSync(join(root, "design-" + commit, "NOTICE.md"), notice);
  execFileSync("tar", ["-czf", join(root, "design.tgz"), "-C", root, "design-" + commit]);
  // The renderer pins the older design, and curl downloads it unless it could wait forever or the host is offline.
  const site = JSON.stringify({ dependencies: { "@xenonbrowser/design": "github:xenonbrowser/design#" + commit } });
  writeFileSync(join(root, "bin/git"), `#!/bin/sh\necho '${site}'\n`, { mode: 0o755 });
  writeFileSync(join(root, "bin/curl"), `#!/bin/sh
case "$*" in *"--max-time 30 --retry 3"*) ;; *) echo "unbounded download" >&2; exit 2 ;; esac
[ ! -e '${root}/offline' ] || exit 6
while [ "$1" != -o ]; do shift; done
cp '${root}/design.tgz' "$2"
`, { mode: 0o755 });
  process.env.PATH = join(root, "bin") + ":" + PATH;
  process.env.TMPDIR = join(root, "tmp");

  const identity = { version: "1.5.0", number: "1", sha: "a".repeat(40) };
  const pages = { "build.json": JSON.stringify(identity) };
  const name = "vendor/xenon-design/NOTICE.md";
  const archive = { renderer: "b".repeat(40), pages, proof: { ...identity, hashes: {
    "build.json": hash("sha256", pages["build.json"]), [name]: hash("sha256", notice) } } };
  const restore = () => restoreNotes(join(root, "notes"), archive, identity);
  restore();
  assert.equal(readFileSync(join(root, "notes", name), "utf8"), notice);
  assert.deepEqual(readdirSync(join(root, "tmp")), []);
  writeFileSync(join(root, "offline"), "");
  assert.throws(restore, /curl/u);
  assert.deepEqual(readdirSync(join(root, "tmp")), []);
});

test("signed-product evidence names every bundled filter list, and older commits and evidence stay valid", t => {
  const cwd = process.cwd();
  const root = mkdtempSync(join(tmpdir(), "xenon-archived-lists-"));
  t.after(() => {
    process.chdir(cwd);
    rmSync(root, { recursive: true, force: true });
  });
  process.chdir(root);
  for (const dir of ["scripts", "FilterLists"]) mkdirSync(dir);
  const source = (name, id) => ({ id, name, address: `https://example.org/${id}.txt`, minRules: 1 });
  const ads = source("Ads", "ads"), adult = source("Adult", "adult");
  writeFileSync("scripts/third-party.json", JSON.stringify({
    filters: [{ ...ads, defaultOn: true }, { ...source("Extra", "extra"), defaultOn: false }], adultSites: adult }));
  const bodies = { "FilterLists/ads.txt": "||example.org^\n", "AdultSites.txt": "example.xxx\n" };
  for (const [path, body] of Object.entries(bodies)) writeFileSync(path, body);
  const lists = [ads, adult].map(({ name, address }, index) => {
    const body = Object.values(bodies)[index];
    return { name, address, bytes: body.length, rules: 1, sha256: hash("sha256", body) };
  });

  writeFileSync("scripts/third-party.sh", "# Downloads the lists without a record\n");
  assert.equal(archivedLists("."), undefined);
  writeFileSync("scripts/third-party.sh", "# Writes downloads.json\n");
  assert.throws(() => archivedLists("."), /Missing FilterLists\/downloads\.json/u);
  const record = value => writeFileSync("FilterLists/downloads.json", JSON.stringify(value));
  record(lists);
  assert.deepEqual(archivedLists("."), lists);
  for (const [path, body] of Object.entries(bodies)) {
    writeFileSync(path, body.replace("example", "changed"));
    assert.throws(() => archivedLists("."), /Invalid bundled .* differs/u);
    rmSync(path);
    assert.throws(() => archivedLists("."), /Invalid bundled .* missing/u);
    writeFileSync(path, body);
  }
  record(lists.slice(0, 1));
  assert.throws(() => archivedLists("."), /every bundled list/u);

  const archive = { features: [], proof: { inputs: "inputs" } };
  const products = { inputs: "inputs", observed: [] };
  assert.equal(checkProducts(archive, products), products);
  assert.deepEqual(checkProducts(archive, { ...products, lists }).lists, lists);
  for (const broken of [[], [{ ...lists[0], sha256: "" }], [{ ...lists[0], rules: 0 }], [{ ...lists[0], name: undefined }]]) {
    assert.throws(() => checkProducts(archive, { ...products, lists: broken }), /filter list evidence/u);
  }
});
