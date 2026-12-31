import { execFileSync } from "node:child_process";
import assert from "node:assert/strict";
import { hash } from "node:crypto";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { restoreNotes } from "./archive-notes.mjs";
import { buildFeatures, checkReportSigning, mirrors } from "./lib/features.mjs";

test("the profile may allow both environments but only the selected app may sign for Production CloudKit", () => {
  const container = "iCloud.dev.kil.xenon";
  const environment = "com.apple.developer.icloud-container-environment";
  const identifiers = "com.apple.developer.icloud-container-identifiers";
  const services = "com.apple.developer.icloud-services";
  const base = { "com.apple.developer.web-browser": true };
  const signed = { ...base, [identifiers]: [container], [environment]: "Production", [services]: ["CloudKit"] };
  const profile = { ...signed, [environment]: ["Production", "Development"], [services]: "*" };
  const verify = (changes, included = ["report_sync"]) =>
    checkReportSigning({ included }, { signed, container, profile, extensions: [{}], ...changes });
  for (const included of [["report_sync"], ["stats_sync"], ["report_sync", "stats_sync"]]) {
    verify({}, included);
    assert.throws(() => verify({ signed: base, container: "" }, included), /app signing/u);
    assert.throws(() => verify({ extensions: [signed] }, included), /extension/u);
    assert.throws(() => verify({ container: container + ".dev" }, included), /app signing/u);
    assert.throws(() => verify({ signed: { ...signed, [environment]: "Development" } }, included), /app signing/u);
    assert.throws(() => verify({ profile: { ...profile, [identifiers]: [container + ".dev"] } }, included), /profile/u);
  }
  verify({ signed: base, container: "" }, []);
  assert.throws(() => verify({}, []), /Unexpected CloudKit app/u);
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
