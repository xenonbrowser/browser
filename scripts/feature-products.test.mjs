// Exercise the real project generator, Dev override and Xcode's local Swift package build.
// Use macOS so both entry points can run without a simulator, signing identity or live service.
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { cpSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { after, before, test } from "node:test";
import { makeTempRepo, gitEnv } from "./test-helpers.mjs";

const alpha = {
  id: "ALPHA", kind: "inseparable-multi-pr", reason: "The reader cannot open documents until the importer lands.",
  owner: "XEN-11", activation: "XEN-12", prerequisites: ["XEN-13"],
  files: ["Alpha.txt"], proof: [
    { path: "Contents/MacOS/Xenon", contains: "alpha-import-started" },
    { path: "Contents/MacOS/Xenon", contains: "libsqlite3" },
    { path: "Contents/PlugIns/Share.appex/Contents/MacOS/Share", contains: "alpha-share-started" },
  ],
};
const beta = {
  ...alpha, id: "BETA", owner: "XEN-21", activation: "XEN-22", prerequisites: ["XEN-23"],
  files: ["Beta.txt"], proof: [{ path: "Contents/MacOS/Xenon", contains: "beta-index-started" }],
};

// Every build shares Xcode's SDK and module caches. Products and intermediates stay in each fixture.
const derived = mkdtempSync(join(tmpdir(), "xenon-derived-"));
let distribution, removeDistribution;
// The first build on a new Mac also loads Xcode's build tools, which can take as long as the build itself.
// Make it the setup step, so no test's budget depends on running after another one.
before(() => {
  distribution = fixture({ after: remove => removeDistribution = remove });
  distribution.built = distribution.build();
});
after(() => {
  removeDistribution?.();
  rmSync(derived, { recursive: true, force: true });
});

function fixture(t) {
  const { dir, commit, git } = makeTempRepo(t);
  const { XCODE_XCCONFIG_FILE, SDKROOT, ...env } = gitEnv;
  const run = (cmd, ...args) => execFileSync(cmd, args, {
    cwd: dir, env, stdio: "pipe", encoding: "utf8", maxBuffer: 8 << 20,
  }).trim();
  const cache = join(dir, "node_modules/.cache");
  mkdirSync(cache, { recursive: true });
  const pinned = join(process.cwd(), "node_modules/.cache/xcodegen");
  assert.ok(existsSync(pinned), "Run pnpm xcodegen generate to provision XcodeGen first");
  symlinkSync(pinned, join(cache, "xcodegen"));
  mkdirSync(join(dir, "Config"));
  for (const path of ["scripts/xcodegen.cjs", "scripts/pinned-releases.cjs", "scripts/lib", "Config/Dev.xcconfig"]) {
    cpSync(path, join(dir, path), { recursive: true });
  }
  // No third-party resources or native bridge in this fixture.
  writeFileSync(join(dir, "scripts/third-party.sh"), "#!/bin/sh\nexit 0\n", { mode: 0o755 });
  const target = (type, sources) => ({
    type, platform: "macOS", sources: [sources],
    // Drive the extension's Swift main directly instead of asking macOS to launch an XPC service.
    settings: {
      base: {
        LD_ENTRY_POINT: "_main", GENERATE_INFOPLIST_FILE: "YES", PRODUCT_BUNDLE_IDENTIFIER: "example." + sources,
        // The product records the settings it was built with. Asking xcodebuild for them starts Xcode a second time.
        INFOPLIST_KEY_NSHumanReadableCopyright: "$(SWIFT_ACTIVE_COMPILATION_CONDITIONS)|$(EXCLUDED_SOURCE_FILE_NAMES)|$(XENON_READER_PERMISSION)|$(XENON_HIGHLIGHTS)",
      },
      configs: { Release: { EXCLUDED_SOURCE_FILE_NAMES: "$(inherited) Other.swift" } },
    },
  });
  commit("Disposable app", {
    ".gitignore": "node_modules/\nbuild/\nXenon.xcodeproj/\n",
    "scripts/third-party.json": '{"filters":[],"packages":[]}',
    "project.yml": JSON.stringify({
      name: "Xenon", include: [{ path: "node_modules/.cache/third-party.json", relativePaths: false }],
      packages: { XenonCore: { path: "." } },
      targets: {
        Xenon: { ...target("application", "XenonApp"), dependencies: [{ target: "Share" }, { package: "XenonCore" }] },
        Share: target("app-extension", "Extensions"),
      },
      schemes: { Xenon: { build: { targets: { Xenon: "all" } } } },
    }),
    "Package.swift": `// swift-tools-version: 6.0
import PackageDescription
let package = Package(name: "XenonCore", products: [.library(name: "XenonCore", targets: ["XenonCore"])],
  targets: [.target(name: "XenonCore", path: "Core/Sources/XenonCore")])`,
    "Core/Sources/XenonCore/Import.swift": `#if XENON_FEATURE_ALPHA
import SQLite3
public func startImport() { print("alpha-import-started", sqlite3_libversion_number() > 0) }
#endif`,
    "Extensions/main.swift": `print("share")
#if XENON_FEATURE_ALPHA
print("alpha-share-started")
#endif`,
    "XenonApp/main.swift": `import XenonCore
print("browse")
#if XENON_FEATURE_ALPHA
startImport()
#endif
#if XENON_FEATURE_BETA
print("beta-index-started")
#endif`,
    "XenonApp/Alpha.txt": "import data", "XenonApp/Beta.txt": "index data",
    "Config/Features.json": JSON.stringify([alpha, beta]),
    "Config/FeatureReleases.json": JSON.stringify([alpha, beta].map(({ id }) => ({ id, decision: "exclude", completed: [], review: "2.0.0" }))),
  });
  const generate = () => run(process.execPath, "scripts/xcodegen.cjs", "generate");
  generate();
  function build(...args) {
    run("xcodebuild", "-quiet", "-project", "Xenon.xcodeproj", "-scheme", "Xenon", "-configuration", "Release",
      "-derivedDataPath", derived, "-destination", "platform=macOS", "CODE_SIGNING_ALLOWED=NO",
      `SYMROOT=${join(dir, "build")}`, `OBJROOT=${join(dir, "build/objects")}`, ...args, "build");
    const app = join(dir, "build/Release/Xenon.app");
    const [flags, excluded] = run("plutil", "-extract", "NSHumanReadableCopyright", "raw", join(app, "Contents/Info.plist"))
      .split("|").map(values => values.trim().split(/\s+/u));
    return {
      app,
      // Swift conditions are a set. An xcconfig can inherit a flag and also specify it explicitly.
      flags: [...new Set(flags.filter(value => value.startsWith("XENON_")))],
      excluded: excluded.sort(),
    };
  }
  const observed = app => JSON.parse(run(process.execPath, "scripts/lib/features.mjs", "inspect", app))
    .map(feature => feature.observations.map(probe => probe.present));
  const feature = (...args) => run(process.execPath, "scripts/lib/features.mjs", ...args);
  return { dir, run, commit, build, observed, generate, feature, git };
}

const create = ["create", "READER", "Document reader", "--reason", "The importer needs a reader",
  "--owner", "XEN-31", "--activation", "XEN-32", "--prerequisite", "XEN-33",
  "--extension", "Share", "--proof", "Contents/MacOS/Xenon=api/reader/v1/documents",
  "--proof", "Contents/MacOS/Xenon=libz.1", "--proof", "Contents/PlugIns/Share.appex/Contents/MacOS/Share=reader-share-registered",
  "--proof", "Contents/Resources/Assets.car=ReaderTint", "--proof", "Contents/Info.plist=reader-permission"];
const root = "Core/Sources/Features/READER";

test("create previews the import descriptor without writing and registers only a pending feature", t => {
  const { dir, git, feature } = fixture(t);
  const before = git("status", "--porcelain");
  const preview = JSON.parse(feature(...create, "--dry-run"));
  assert.equal(git("status", "--porcelain"), before);
  assert.equal(existsSync(join(dir, root)), false);
  assert.throws(() => feature("create", "../ESCAPE", ...create.slice(2)), /Invalid feature id/);
  assert.throws(() => feature(...create, "--extension", "Widgets"), /extension proof/);
  feature(...create);
  const catalog = JSON.parse(feature("catalog"));
  assert.equal(catalog.schemaVersion, 1);
  assert.deepEqual(catalog.features.find(row => row.id === "READER"), preview);
  assert.equal(preview.name, "Document reader");
  assert.deepEqual(preview.prerequisites, ["XEN-33"]);
  assert.deepEqual(JSON.parse(readFileSync(join(dir, "Config/FeatureReleases.json"))).at(-1),
    { id: "READER", decision: "exclude", completed: [] });
  assert.ok(existsSync(join(dir, "Core/Tests/XenonCoreTests/READERTests.swift")));
  assert.throws(() => feature(...create), /duplicate/);
  assert.throws(() => feature("check", "HEAD"), /orphan condition.*READER/);
  assert.throws(() => feature("select", "UNKNOWN"), /UNKNOWN/);
  assert.equal(feature("select", "READER", "BETA"), feature("select", "BETA", "READER"));
  assert.equal(feature("swift-flags", "READER"), "-Xswiftc -DXENON_FEATURE_READER");
});

test("generation refuses an overlapping feature tree instead of accepting ambiguous ownership", t => {
  const { dir, generate } = fixture(t);
  const path = join(dir, "Config/Features.json");
  writeFileSync(path, JSON.stringify([{ ...alpha, name: "Importer", root: "Core/Sources/Features/ALPHA" },
    { ...beta, name: "Index", root: "Core/Sources/Features/ALPHA/Index" }]));
  assert.throws(generate, /root|overlap/);
});

test("owned inputs reject unsupported copying, shared basenames and build setting overrides", t => {
  const { dir, feature, generate } = fixture(t);
  feature(...create);
  for (const [file, reason] of [
    ["Resources/Info.plist", /Unsupported feature resource/],
    ["Resources/Beta.txt", /Duplicate feature input/],
    ["Core/Dependency.a", /Unsupported feature source/],
    ["Resources/Missing.xcassets", /missing compiled catalog proof/],
  ]) {
    const path = join(dir, root, file);
    if (file.endsWith(".xcassets")) mkdirSync(path);
    else writeFileSync(path, "");
    assert.throws(generate, reason);
    rmSync(path, { recursive: true });
  }
  writeFileSync(join(dir, "Config/READER.xcconfig"), "EXCLUDED_SOURCE_FILE_NAMES =\n");
  assert.throws(generate, /unsupported Dev override/);
});

function reader(t) {
  const repo = fixture(t);
  const { dir, feature, commit, generate } = repo;
  feature(...create);
  const info = { version: 1, author: "xcode" };
  const contents = JSON.stringify({ info });
  const color = JSON.stringify({ info, colors: [{ idiom: "universal",
    color: { "color-space": "srgb", components: { red: "0.1", green: "0.2", blue: "0.3", alpha: "1" } } }] });
  const hook = (path, call) => readFileSync(join(dir, path), "utf8") + "\n#if XENON_FEATURE_READER\n" + call + "\n#endif\n";
  commit("Connect the reader and add inputs after creation", {
    "XenonApp/main.swift": hook("XenonApp/main.swift", "registerReader()"),
    "Extensions/main.swift": hook("Extensions/main.swift", "shareReader()"),
    "XenonApp/BaseArt.xcassets/Contents.json": contents,
    "XenonApp/BaseArt.xcassets/BaseTint.colorset/Contents.json": color,
    "Config/READER.xcconfig": "XENON_READER_PERMISSION = reader-permission\n",
    [root + "/App/Nested/ReaderTasks.swift"]: "import XenonCore\nfunc registerReader() { migrateReader() }",
    [root + "/Core/ReaderStore.swift"]: 'import zlib\npublic func migrateReader() { print("api/reader/v1/documents", zlibVersion() != nil) }',
    [root + "/Extensions/Share/ReaderShare.swift"]: 'func shareReader() { print("reader-share-registered") }',
    [root + "/Resources/Templates/Reader.txt"]: "reader data",
    [root + "/Resources/Reader.xcassets/Contents.json"]: contents,
    [root + "/Resources/Reader.xcassets/ReaderTint.colorset/Contents.json"]: color,
  });
  generate();
  return repo;
}

for (const selected of ["READER", "BETA", "distribution"]) {
  test("only " + selected + " reaches the executable, registration, extension and signed-product probes", t => {
    const { dir, feature, run, build, observed } = reader(t);
    const config = join(dir, "Selection.xcconfig");
    const ordinary = selected === "distribution";
    if (!ordinary) writeFileSync(config, feature("select", selected) + "\n");
    const { app } = ordinary ? build() : build("-xcconfig", config);
    // Ad hoc signatures on disposable Mac products need no key, team or provisioning profile.
    run("codesign", "--force", "--deep", "--sign", "-", "--timestamp=none", app);
    run("codesign", "--verify", "--deep", "--strict", app);
    const enabled = selected === "READER";
    const indexing = selected === "BETA";
    const output = enabled ? "browse\napi/reader/v1/documents true" : indexing ? "browse\nbeta-index-started" : "browse";
    assert.equal(run(join(app, "Contents/MacOS/Xenon")), output);
    assert.equal(run(join(app, alpha.proof[2].path)), enabled ? "share\nreader-share-registered" : "share");
    assert.deepEqual(observed(app), [[false, false, false, false], [indexing, indexing], Array(6).fill(enabled)]);
    feature("inspect", app, ...(ordinary ? ["distribution"] : ["selected", selected]));
  });
}

for (const [variant, number, expected] of [
  ["internalOnly", "7", "internal:alpha:offline:2.0.0:7"],
  ["distribution", "8", ""],
  ["distribution", "10", "distribution:alpha:offline:2.0.0:9"],
  ["dev", "1", "dev:alpha:offline:0:0 dev:alpha:practice:0:0"],
]) {
  test("highlight code, controls and resources in " + variant + " build " + number, t => {
    const { dir, run, commit, generate, build } = fixture(t);
    const page = { id: "offline", approval: "Owner approved offline", files: ["Offline.txt"] };
    const feature = { ...alpha, files: [...alpha.files, "Offline.txt"], highlights: [page, { id: "practice" }],
      proof: [...alpha.proof, ...["offline", "practice"].map(highlight => ({
        path: "Contents/MacOS/Xenon", contains: "highlight-preview-" + highlight, highlight,
      }))] };
    const append = (path, extra) => readFileSync(join(dir, path), "utf8") + "\n" + extra;
    const main = "XenonApp/main.swift";
    const core = "Core/Sources/XenonCore/Import.swift";
    commit("Add an approved page and a preview", {
      "Config/Features.json": JSON.stringify([feature, beta]),
      "XenonApp/Offline.txt": "sample art",
      [core]: append(core, '#if XENON_HIGHLIGHT_OFFLINE\npublic func showPage() { print("highlight-preview-offline") }\n#endif'),
      [main]: append(main, '#if XENON_HIGHLIGHT_OFFLINE\nshowPage()\nprint("highlight-interactive-offline")\n#endif\n' +
        '#if XENON_HIGHLIGHT_PRACTICE\nprint("highlight-preview-practice")\n#endif'),
    });
    generate();
    const config = join(dir, "Frozen.xcconfig");
    const snapshot = { version: "2.0.0", number, variant, included: ["alpha"] };
    const edition = { highlights: [{ id: "offline", featureId: "alpha", version: "2.0.0",
      number: variant === "internalOnly" ? "7" : "9" }] };
    if (variant !== "dev") writeFileSync(config, run(process.execPath, "-e",
      'console.log(require("./scripts/lib/features.mjs").buildFeatures(JSON.parse(process.argv[1])).config)',
      JSON.stringify({ snapshot, edition })) + "\n");
    const { app } = build("-xcconfig", variant === "dev" ? "Config/Dev.xcconfig" : config);
    const binary = join(app, "Contents/MacOS/Xenon");
    const output = run(binary);
    assert.match(output, /alpha-import-started/u);
    const plist = run("plutil", "-extract", "NSHumanReadableCopyright", "raw", join(app, "Contents/Info.plist"));
    assert.equal(plist.split("|").at(-1), expected);
    for (const marker of ["highlight-preview-offline", "highlight-interactive-offline", "highlight-preview-practice"]) {
      const present = marker === "highlight-preview-practice" ? variant === "dev" : Boolean(expected);
      assert.equal(output.includes(marker), present, marker);
      assert.equal(readFileSync(binary).includes(marker), present, marker);
    }
    assert.equal(existsSync(join(app, "Contents/Resources/Offline.txt")), Boolean(expected));
  });
}

test("product verification rejects a leaked request path and incomplete Dev code", t => {
  const { dir, run } = fixture(t);
  const app = join(dir, "Xenon.app");
  mkdirSync(app);
  const sync = { ...alpha, id: "SYNC", files: [], proof: [
    { path: "Xenon", contains: "Set Up Xenon Sync" },
    { path: "Xenon", contains: "api/xenon/v1/accounts/" },
  ] };
  writeFileSync(join(dir, "Config/Features.json"), JSON.stringify([sync]));
  writeFileSync(join(dir, "Config/FeatureReleases.json"), JSON.stringify([{ id: "SYNC", decision: "exclude", completed: [], review: "1.10.0" }]));
  const verify = variant => run(process.execPath, "scripts/lib/features.mjs", "inspect", app, variant);
  const binary = join(app, "Xenon");
  writeFileSync(binary, "Browse");
  verify("distribution");
  writeFileSync(binary, "Browse api/xenon/v1/accounts/");
  assert.throws(() => verify("distribution"), /SYNC.*api\/xenon/);
  assert.throws(() => verify("dev"), /SYNC.*Set Up Xenon Sync/);
  writeFileSync(binary, "Browse api/xenon/v1/accounts/ Set Up Xenon Sync");
  verify("dev");
});

test("Dev Release starts the guarded package and extension and includes their resources", t => {
  const { build, run, observed } = fixture(t);
  const { app, flags, excluded } = build("-xcconfig", "Config/Dev.xcconfig");
  assert.equal(run(join(app, "Contents/MacOS/Xenon")), "browse\nalpha-import-started true\nbeta-index-started");
  assert.equal(run(join(app, alpha.proof[2].path)), "share\nalpha-share-started");
  assert.deepEqual(flags.sort(), ["XENON_DEV", "XENON_FEATURE_ALPHA", "XENON_FEATURE_BETA"]);
  assert.deepEqual(excluded, ["Other.swift"]);
  assert.equal(readFileSync(join(app, "Contents/Resources/Alpha.txt"), "utf8"), "import data");
  assert.deepEqual(observed(app), [[true, true, true, true], [true, true]]);
});

test("distribution omits feature resources, linked dependency, work and extension hook", () => {
  const { run, observed, built: { app, flags, excluded } } = distribution;
  assert.equal(run(join(app, "Contents/MacOS/Xenon")), "browse");
  assert.equal(run(join(app, alpha.proof[2].path)), "share");
  assert.equal(existsSync(join(app, "Contents/Resources/Alpha.txt")), false);
  assert.deepEqual(flags, []);
  assert.deepEqual(excluded, ["Alpha.txt", "Beta.txt", "Other.swift"]);
  assert.deepEqual(observed(app), [[false, false, false, false], [false, false]]);
  writeFileSync(join(app, "Contents/Resources/Beta.txt"), "leak");
  assert.deepEqual(observed(app)[1], [false, true]);
});

test("graduating one feature enables the full entry point alone in distribution", t => {
  const { dir, run, commit, build, observed, generate } = fixture(t);
  const sources = ["Core/Sources/XenonCore/Import.swift", "Extensions/main.swift", "XenonApp/main.swift"];
  commit("Activate import", {
    ...Object.fromEntries(sources.map(path => [path, readFileSync(join(dir, path), "utf8")
      .replace(/#if XENON_FEATURE_ALPHA\n([\s\S]*?)#endif/u, "$1")])),
    "Config/Features.json": JSON.stringify([{ ...alpha, resolution: {
      outcome: "activated", approval: "Owner decision on XEN-12", evidence: "Import and Share ran on Release"
    } }, beta]),
    "Config/FeatureReleases.json": JSON.stringify([{ id: "ALPHA", decision: "include", completed: ["XEN-13"], approval: "Owner decision on XEN-12", review: "2.0.0" },
      { id: "BETA", decision: "exclude", completed: [], review: "2.0.0" }]),
    "changelog.d/XEN-12.json": JSON.stringify({ entries: [{ category: "Added", summary: "Import documents." }] }),
  });
  generate();
  const { app, flags, excluded } = build();
  assert.equal(run(join(app, "Contents/MacOS/Xenon")), "browse\nalpha-import-started true");
  assert.equal(run(join(app, alpha.proof[2].path)), "share\nalpha-share-started");
  assert.equal(existsSync(join(app, "Contents/Resources/Beta.txt")), false);
  assert.deepEqual(flags, []);
  assert.deepEqual(excluded, ["Beta.txt", "Other.swift"]);
  assert.deepEqual(observed(app), [[true, true, true, true], [false, false]]);
  const check = () => run(process.execPath, "scripts/lib/features.mjs", "check", "HEAD^");
  check();
  writeFileSync(join(dir, "changelog.d/XEN-12.json"), '{"skip":"private"}');
  assert.throws(check, /release note/);
});

test("project generation refuses undeclared or orphaned gates and incomplete ownership", t => {
  const { dir, generate } = fixture(t);
  for (const [change, problem] of [
    [{ owner: "" }, /owner/], [{ activation: alpha.owner }, /activation/], [{ prerequisites: [] }, /prerequisites/],
    [{ reason: " " }, /reason/], [{ kind: "fix" }, /inseparable/], [{ id: beta.id }, /duplicate/],
    [{ proof: [] }, /proof/], [{ files: ["Ghost.txt"] }, /Ghost.txt/],
    [{ resolution: { outcome: "activated" } }, /approval/],
  ]) {
    writeFileSync(join(dir, "Config/Features.json"), JSON.stringify([{ ...alpha, ...change }, beta]));
    assert.throws(generate, problem);
  }
  writeFileSync(join(dir, "Config/Features.json"), JSON.stringify([alpha, beta]));
  const path = join(dir, "XenonApp/main.swift");
  const original = readFileSync(path, "utf8");
  writeFileSync(path, original.replaceAll("XENON_FEATURE_BETA", "XENON_FEATURE_UNKNOWN"));
  assert.throws(generate, /UNKNOWN/);
  writeFileSync(path, original + "\n#if XENON_UNLISTED\nprint(1)\n#endif");
  assert.throws(generate, /UNLISTED/);
  writeFileSync(path, original);
  const override = join(dir, "Config/Unregistered.xcconfig");
  writeFileSync(override, "OTHER_SWIFT_FLAGS = -DXENON_FEATURE_BETA");
  assert.throws(generate, /misplaced/);
  writeFileSync(override, "");
  writeFileSync(path, original.replace(/#if XENON_FEATURE_BETA[\s\S]+/u, ""));
  assert.throws(generate, /orphan.*BETA/);
  writeFileSync(path, original);
  writeFileSync(join(dir, "Config/FeatureReleases.json"), "[]");
  assert.throws(generate, /release decision/);
});

test("cancelling a feature cannot put its resources back into distribution or erase its history", t => {
  const { dir, run, commit, generate } = fixture(t);
  const path = "XenonApp/main.swift";
  commit("Cancel indexing", {
    [path]: readFileSync(join(dir, path), "utf8").replace(/#if XENON_FEATURE_BETA[\s\S]+/u, ""),
    "Config/FeatureReleases.json": JSON.stringify([{ id: "ALPHA", decision: "exclude", completed: [], review: "2.0.0" },
      { id: "BETA", decision: "exclude", completed: [], approval: "Owner decision on XEN-22", review: "2.0.0" }]),
    "Config/Features.json": JSON.stringify([alpha, { ...beta, resolution: {
      outcome: "cancelled", approval: "Owner decision on XEN-22", evidence: "Removed indexing"
    } }]),
  });
  assert.throws(generate, /Beta.txt/);
  run("git", "rm", "-q", "XenonApp/Beta.txt");
  generate();
  run(process.execPath, "scripts/lib/features.mjs", "check", "HEAD^");
  writeFileSync(join(dir, "Config/Features.json"), JSON.stringify([alpha]));
  writeFileSync(join(dir, "Config/FeatureReleases.json"), JSON.stringify([{ id: "ALPHA", decision: "exclude", completed: [], review: "2.0.0" }]));
  assert.throws(() => run(process.execPath, "scripts/lib/features.mjs", "check", "HEAD"), /history/);
});

function shippedReader(t) {
  const repo = reader(t);
  const { dir, run, feature, commit, generate } = repo;
  const load = path => JSON.parse(readFileSync(join(dir, path), "utf8"));
  const decisions = load("Config/FeatureReleases.json");
  decisions.at(-1).completed = ["XEN-33"];
  const features = load("Config/Features.json");
  features.at(-1).highlights = [{ id: "offline", approval: "Owner approved the reader page" }];
  features.at(-1).proof.push({ highlight: "offline", path: "Contents/MacOS/Xenon", contains: "offline-control" });
  const main = "XenonApp/main.swift";
  const source = readFileSync(join(dir, main), "utf8").replace("registerReader()", `#if os(macOS)
registerReader()
#if XENON_HIGHLIGHT_OFFLINE
print("offline-control")
#endif
#endif
#else
print("fallback")`);
  commit("Connect the reader page", {
    [main]: source, "Config/FeatureReleases.json": JSON.stringify(decisions), "Config/Features.json": JSON.stringify(features),
    ".github/feature-flags.json": feature("pipeline"),
    ".github/feature-notes.json": JSON.stringify([{ featureId: "reader", sourceId: "reader.launch", approved: true, summary: "Read offline." }]),
    ".gitignore": "node_modules/\nbuild/\n/Core/Sources/XenonCore/GeneratedFeatures/\n",
  });
  generate();
  const sha = commit("Ship the reviewed declaration");
  const repository = "xenonbrowser/browser", featureId = "reader", appleBuildId = "apple-reader";
  const product = { appId: "42", bundleId: "dev.kil.xenon", platform: "IOS", version: "2.0.0", number: "9", sha };
  const publicAt = "2026-05-01T00:00:00Z", archiveSha256 = "a".repeat(64), snapshotId = "snapshot-9";
  const build = { ...product, variant: "distribution", included: [featureId] };
  const origin = { repository, repositoryId: "123", runId: "99", revision: 5 };
  const evidence = { ...origin, ...product, featureId, appleBuildId, snapshotId, archiveSha256, channel: "testflight", availableAt: publicAt, observedAt: publicAt };
  const flag = { ...load(".github/feature-flags.json").features.at(-1), availability: "distribution", hold: null, retired: false };
  const cleanup = { state: "outstanding", evidence, ticket: { key: "XEN-34" }, problem: null };
  const current = { repository, status: "current", revision: 6, head: sha, sha, flag, cleanup };
  const archive = {
    snapshot: { ...origin, ...build, id: snapshotId, flags: [{ id: featureId, included: true, availability: "distribution", hold: null }] },
    receipt: { ...build, snapshotId, archiveSha256, verifiedAt: publicAt },
  };
  const detail = { verified: true, apple: { id: appleBuildId, ...product, publicAt }, archive };
  const delta = [{ featureId, sourceId: "reader.launch", highlights: ["offline"] }];
  const publications = ["internal", "beta", "store"].map((channel, i) => ({ channel, version: product.version, number: String(7 + i), delta }));
  const replies = { current, detail, publications };
  // Only the CLI gets the synthetic transport. Neither XcodeGen nor a child build can contact Pipeline.
  mkdirSync(join(dir, "build"), { recursive: true });
  writeFileSync(join(dir, "build/transport.mjs"), `
    import { readFileSync } from "node:fs";
    const { current, detail, publications, next } = JSON.parse(readFileSync("build/replies.json"));
    delete process.env.GITHUB_ACTIONS;
    Object.assign(process.env, { PIPELINE_ORIGIN: "https://pipeline.invalid", PIPELINE_TOKEN: "fixture" });
    let reads = 0;
    globalThis.fetch = async (url, options) => {
      const { origin, pathname, searchParams } = new URL(url);
      if (origin !== process.env.PIPELINE_ORIGIN || searchParams.get("repository") !== current.repository ||
          options.headers.authorization !== "Bearer fixture" || (options.method ?? "GET") !== "GET") throw Error("unexpected request");
      if (pathname === "/api/feature-flags" && searchParams.get("featureId") === "reader")
        return Response.json(reads++ && next ? next : current);
      if (pathname === "/api/releases/builds" && searchParams.get("build") === "apple-apple-reader") return Response.json({ detail });
      if (pathname === "/api/release-notes/history") return Response.json({ publications });
      throw Error("unexpected route");
    };
  `);
  const retire = (...args) => {
    writeFileSync(join(dir, "build/replies.json"), JSON.stringify(replies));
    return run(process.execPath, "--import", "./build/transport.mjs", "scripts/lib/features.mjs", "retire", "READER", ...args);
  };
  return { ...repo, sha, retire, replies, load, main, source };
}

test("retire preserves the enabled product and leaves other flags selectable", t => {
  const { dir, retire, git, feature, run, build, observed, commit, sha, load, replies } = shippedReader(t);
  let preview;
  assert.doesNotThrow(() => { preview = retire("--dry-run"); }, "verified public cleanup must return a reviewable diff");
  assert.match(preview, /-#if XENON_FEATURE_READER\n/u);
  assert.match(preview, /-print\("fallback"\)/u);
  assert.equal(git("status", "--porcelain"), "");
  const token = preview.match(/--apply ([a-f0-9]{64})/u)[1];
  const product = (...options) => {
    const { app, flags } = build(...options);
    return { flags, output: run(join(app, "Contents/MacOS/Xenon")), share: run(join(app, alpha.proof[2].path)),
      text: readFileSync(join(app, "Contents/Resources/Reader.txt"), "utf8"), probes: observed(app) };
  };
  writeFileSync(join(dir, "build/Reader.xcconfig"), feature("select", "READER") + "\n");
  const before = product("-xcconfig", "build/Reader.xcconfig");
  assert.deepEqual(before.flags, ["XENON_FEATURE_READER"]);
  assert.deepEqual(before.probes.at(-1), [true, true, true, true, true, false, true]);
  retire("--apply", token);
  const head = commit("Retire the shipped reader");
  feature("check", sha);
  retire("--verify", sha);
  assert.deepEqual(product(), { ...before, flags: [] });
  assert.equal(feature("swift-flags", "BETA"), "-Xswiftc -DXENON_FEATURE_BETA");
  assert.deepEqual(load("Config/Features.json").at(-1).highlights, [{ id: "offline", approval: "Owner approved the reader page",
    internal: { version: "2.0.0", number: "7" }, distribution: { version: "2.0.0", number: "8" } }]);
  assert.throws(() => feature(...create), /duplicate/);
  assert.throws(() => retire("--dry-run"), /resolved|retired/);
  const pinned = { declared: ["alpha", "beta", "reader"], included: ["reader"], revision: 5,
    flags: [{ id: "alpha", availability: "dev", included: false }, { id: "beta", availability: "dev", included: false },
      ...replies.detail.archive.snapshot.flags] };
  assert.match(run(process.execPath, "-e",
    'require("./scripts/lib/features.mjs").releaseFeatures(process.argv[1], { sha: process.argv[1], version: "2.0.0", variant: "" }, undefined, JSON.parse(process.argv[2]))',
    sha, JSON.stringify(pinned)), /READER .*include/u);
  replies.current.flag.hold = "rollback before merge";
  assert.throws(() => retire("--verify", sha), /Distribution/);
  replies.current.flag.hold = null;
  replies.current.revision++;
  assert.throws(() => retire("--verify", sha), /changed|revision/);
  assert.equal(git("rev-parse", "HEAD"), head);
});

test("retire refuses ambiguous Swift, local edits and a rollback during generation without writing", t => {
  const { dir, git, retire, replies, main, source, commit } = shippedReader(t);
  let preview;
  assert.doesNotThrow(() => { preview = retire("--dry-run"); }, "verified public cleanup must return a reviewable diff");
  const token = preview.match(/--apply ([a-f0-9]{64})/u)[1];
  const { current, detail } = replies;
  for (const override of [{ availability: "internal" }, { hold: "wait" }, { availability: "dev" }]) {
    replies.current = { ...current, flag: { ...current.flag, ...override } };
    assert.throws(() => retire("--apply", token), /Distribution/);
  }
  replies.current = current;
  replies.current.cleanup.state = "quarantined";
  assert.throws(() => retire("--apply", token), /public cleanup/);
  replies.current.cleanup.state = "outstanding";
  detail.archive.receipt.included = [];
  assert.throws(() => retire("--apply", token), /receipt/);
  detail.archive.receipt.included = ["reader"];
  // Internal testers alone, or a date Apple gave for the other channel, prove nothing.
  detail.apple.storeAt = detail.apple.publicAt;
  detail.apple.publicAt = null;
  assert.throws(() => retire("--apply", token), /Public shipment/);
  detail.apple.publicAt = detail.apple.storeAt;
  replies.next = { ...current, revision: 7, flag: { ...current.flag, availability: "dev" } };
  assert.throws(() => retire("--apply", token), /Distribution|changed/);
  delete replies.next;
  assert.throws(() => retire("--apply", "0".repeat(64)), /changed/);
  assert.equal(git("status", "--porcelain"), "");
  assert.throws(() => retire(), /--dry-run/);
  assert.throws(() => retire("--dry-run", "--apply", token), /--dry-run/);
  assert.equal(git("status", "--porcelain"), "");
  const ambiguous = source.replace("#if XENON_FEATURE_READER", "#if XENON_FEATURE_READER && os(macOS)");
  writeFileSync(join(dir, main), ambiguous);
  assert.throws(() => retire("--apply", token), /clean/);
  assert.equal(readFileSync(join(dir, main), "utf8"), ambiguous);
  replies.current.head = commit("Require manual handling");
  assert.throws(() => retire("--dry-run"), /main.swift.*manual/);
  assert.equal(git("status", "--porcelain"), "");
});
