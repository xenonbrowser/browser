const { test } = require("node:test");
const assert = require("node:assert/strict");
const { execFileSync, spawnSync } = require("node:child_process");
const { chmodSync, cpSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } = require("node:fs");
const { join } = require("node:path");
const { tmpdir } = require("node:os");

const fixtureEnv = { ...process.env, GIT_CONFIG_GLOBAL: "/dev/null", GIT_CONFIG_NOSYSTEM: "1",
  GIT_AUTHOR_NAME: "Fixture", GIT_AUTHOR_EMAIL: "fixture@example.com",
  GIT_COMMITTER_NAME: "Fixture", GIT_COMMITTER_EMAIL: "fixture@example.com" };
for (const key of ["GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR", "GH_TOKEN", "GITHUB_TOKEN"]) delete fixtureEnv[key];

const A = "a".repeat(40), B = "b".repeat(40);
function fixture(t, packages = {}) {
  const cwd = mkdtempSync(join(tmpdir(), "tool-updates-"));
  t.after(() => rmSync(cwd, { recursive: true, force: true }));
  const read = file => readFileSync(join(cwd, file), "utf8");
  const write = (file, data) => writeFileSync(join(cwd, file), data);
  const bin = (name, data) => {
    write(name, "#!/usr/bin/env node\n" + data);
    chmodSync(join(cwd, name), 0o755);
  };
  for (const dir of ["scripts", "site", ".github"]) mkdirSync(join(cwd, dir));
  for (const file of ["scripts/lib/cli.mjs", "site/repository.mjs"]) cpSync(join(__dirname, "..", file), join(cwd, file));
  for (const file of require("node:fs").readdirSync(__dirname).filter(f => /^tool-updates.*\.cjs$/.test(f))) {
    cpSync(join(__dirname, file), join(cwd, "scripts", file));
  }
  write("scripts/pinned-releases.cjs", "exports.releases = {};");
  write("scripts/third-party.json", '{"packages":[]}');
  write("scripts/update-policy.json", '{"holds":{},"assets":[]}');
  write("site/package.json", "{}");
  write("package.json", JSON.stringify({ dependencies: packages }, null, 2));
  write("pnpm-lock.yaml", "importers:\n  .:\n    dependencies:\n" +
    Object.entries(packages).map(([name, pin]) => `      ${name}:\n        specifier: ${pin}\n        version: ${pin}\n`).join("") +
    "packages:\n" + Object.entries(packages).map(([name, pin]) =>
      `  ${name}@${pin}:\n    resolution: {integrity: sha512-${Buffer.alloc(64).toString("base64")}}\n`).join(""));
  execFileSync("git", ["init", "-q"], { cwd, env: fixtureEnv });
  write("registry.cjs", `global.fetch = async url => {
    const data = JSON.parse(process.env.RESPONSES);
    if (!(url in data)) throw Error("unavailable " + url);
    return Response.json(data[url]);
  };`);
  const run = (responses, ...args) => spawnSync(process.execPath, ["--require", "./registry.cjs",
    "scripts/tool-updates.cjs", ...args], { cwd, encoding: "utf8",
    env: { ...fixtureEnv, PATH: cwd + ":" + process.env.PATH, RESPONSES: JSON.stringify(responses) } });
  return { cwd, read, write, bin, run };
}

test("reports a newly added registry pin alongside Dark Reader", t => {
  const { run } = fixture(t, { darkreader: "4.9.134", future: "1.0.0" });
  const result = run({
    "https://registry.npmjs.org/darkreader/latest": { version: "4.9.135" },
    "https://registry.npmjs.org/future/latest": { version: "1.0.0" },
  });
  assert.match(result.stdout, /update\s+.*darkreader.*4\.9\.134.*4\.9\.135/);
  assert.match(result.stdout, /current\s+.*future.*1\.0\.0/);
  assert.equal(result.status, 1, result.stderr);
});

test("one unavailable source or unsupported spec does not hide prereleases or holds", t => {
  const f = fixture(t, { missing: "1.0.0", preview: "1.0.0", paused: "1.0.0", range: "^3" });
  f.write("scripts/update-policy.json", '{"holds":{"paused":"local patch"},"assets":[]}');
  const result = f.run({
    "https://registry.npmjs.org/preview/latest": { version: "2.0.0-beta.1" },
    "https://registry.npmjs.org/paused/latest": { version: "2.0.0" },
  });
  assert.equal(result.status, 2);
  assert.match(result.stdout, /error missing .*unavailable/);
  assert.match(result.stdout, /hold preview .*prerelease/);
  assert.match(result.stdout, /hold paused .*local patch/);
  assert.match(result.stdout, /error range .*unsupported/);
});

test("missing or ambiguous release assets cannot replace a verified binary", t => {
  const f = fixture(t);
  f.write("scripts/pinned-releases.cjs", "exports.releases = " + JSON.stringify({
    Tool: { repo: "org/tool", tag: "1.0.0", asset: "tool.zip", sha256: "1".repeat(64) },
  }));
  const asset = { name: "tool.zip" };
  for (const [assets, reason] of [[[asset], /missing release asset checksum/], [[asset, asset], /ambiguous asset/]]) {
    const result = f.run({ "https://api.github.com/repos/org/tool/releases/latest": { tag_name: "1.0.1", assets } }, "--write", "Tool");
    assert.equal(result.status, 2);
    assert.match(result.stdout, reason);
  }
});

test("a Dark Reader patch requires the exact new lock resolution and restores pins after failure", t => {
  const f = fixture(t, { darkreader: "4.9.134" });
  f.write("pnpm-lock.yaml", f.read("pnpm-lock.yaml").replace("version: 4.9.134", "version: 4.9.134(patch_hash=0a1b)"));
  const before = f.read("package.json"), lock = f.read("pnpm-lock.yaml");
  const bump = () => f.run({ "https://registry.npmjs.org/darkreader/latest": { version: "4.9.135" } }, "--write", "darkreader");
  f.bin("pnpm", "process.exit(0)");
  const stale = bump();
  assert.equal(stale.status, 2);
  assert.match(stale.stderr, /inconsistent pnpm lockfile/);
  assert.equal(f.read("package.json"), before);
  assert.equal(f.read("pnpm-lock.yaml"), lock);
  f.bin("pnpm", `const fs = require("node:fs");
    fs.writeFileSync("pnpm-lock.yaml", fs.readFileSync("pnpm-lock.yaml","utf8").replaceAll("4.9.134", require("./package.json").dependencies.darkreader));`);
  f.write("scripts/ci-routing.test.cjs", "");
  const result = bump();
  assert.equal(result.status, 0, result.stderr);
  assert.equal(JSON.parse(f.read("package.json")).dependencies.darkreader, "4.9.135");
  assert.match(f.read("pnpm-lock.yaml"), /specifier: 4\.9\.135\s+version: 4\.9\.135/);
});

test("a bundled package may add its own rule files to the generated project and nothing else", t => {
  const f = fixture(t, { rules: "1.0.0" });
  const pbx = "Xenon.xcodeproj/project.pbxproj";
  for (const dir of ["Xenon.xcodeproj", ".build"]) mkdirSync(join(f.cwd, dir));
  f.write("scripts/third-party.json", JSON.stringify({ packages: [{ package: "rules", destination: "Rules", files: ["LICENSE"] }] }));
  f.write("scripts/ci-routing.test.cjs", "");
  const before = '"$(SRCROOT)/node_modules/rules/LICENSE",\n"$(SRCROOT)/node_modules/other/LICENSE",\n';
  const rule = '"$(SRCROOT)/node_modules/rules/Rules/new.json",\n';
  f.write(pbx, before);
  for (const name of ["xcodebuild", "scripts/third-party.sh"]) f.bin(name, "");
  // Installs the version package.json names, or writes the next project in .build/generated.
  f.bin("pnpm", `const fs = require("node:fs");
    if (process.argv[2] === "install") {
      const lock = fs.readFileSync("pnpm-lock.yaml", "utf8");
      fs.writeFileSync("pnpm-lock.yaml", lock.replaceAll("1.0.0", require("./package.json").dependencies.rules));
    } else {
      const [next, ...later] = JSON.parse(fs.readFileSync(".build/generated", "utf8"));
      fs.writeFileSync("${pbx}", next);
      if (later.length) fs.writeFileSync(".build/generated", JSON.stringify(later));
    }`);
  const bump = (...generated) => {
    f.write(".build/generated", JSON.stringify(generated));
    return f.run({ "https://registry.npmjs.org/rules/latest": { version: "1.0.1" } }, "--write", "rules");
  };
  for (const [reason, ...generated] of [
    ["another package's input", before + rule.replace("rules", "other")],
    ["a setting", before + rule + "SWIFT_VERSION = 5.0;\n"],
    ["a project the generator does not repeat", before + rule, before],
  ]) {
    const result = bump(...generated);
    assert.equal(result.status, 2, reason);
    assert.match(result.stderr, /generated project drift/, reason);
    assert.equal(f.read(pbx), before, reason);
    assert.equal(JSON.parse(f.read("package.json")).dependencies.rules, "1.0.0", reason);
  }
  const result = bump(before + rule);
  assert.equal(result.status, 0, result.stderr);
  assert.equal(f.read(pbx), before + rule);
});

const remote = "https://api.github.com/repos/org/library";
const release = {
  [remote + "/releases/latest"]: { tag_name: "v2.0.0" },
  [remote + "/commits/v2.0.0"]: { sha: B },
  [remote + "/compare/" + A + "..." + B]: { status: "ahead" },
};

test("Swift updates require matching manifest, lock and generated project revisions", t => {
  const f = fixture(t);
  const url = "https://github.com/org/library.git";
  const pbx = "Xenon.xcodeproj/project.pbxproj";
  mkdirSync(join(f.cwd, "Xenon.xcodeproj"));
  f.write("Package.swift", `.package(url: "${url}", revision: "${A}")`);
  f.write("project.yml", `packages:\n  Library:\n    url: ${url}\n    revision: ${A}\n`);
  f.write("Package.resolved", JSON.stringify({ pins: [{ location: url, state: { revision: A } }] }));
  f.write(pbx, `repositoryURL = "${url}";\nrequirement = { kind = revision; revision = ${B}; };`);
  f.write("scripts/ci-routing.test.cjs", "");
  const bump = () => f.run(release, "--write", "swift:org/library");
  assert.match(bump().stdout, /error .*inconsistent Swift revisions/);
  f.write(pbx, f.read(pbx).replace(B, A));
  const generate = (input, output) => `const fs = require("node:fs");
    const revision = fs.readFileSync("${input}", "utf8").match(/[0-9a-f]{40}/)[0];
    fs.writeFileSync("${output}", fs.readFileSync("${output}", "utf8").replace(/[0-9a-f]{40}/, revision));`;
  f.bin("pnpm", generate("project.yml", pbx));
  f.bin("xcrun", generate("Package.swift", "Package.resolved"));
  const result = bump();
  assert.equal(result.status, 0, result.stderr);
  for (const file of ["Package.swift", "Package.resolved", "project.yml", pbx]) assert.ok(f.read(file).includes(B), file);
});

function publicationRemote(f) {
  const git = (...args) => execFileSync("git", args, { cwd: f.cwd, env: fixtureEnv, encoding: "utf8" }).trim();
  f.bin("gh", `const fs = require("node:fs");
    const [, , , op, ...args] = process.argv;
    const branch = args[args.indexOf("--head")+1];
    const file = ".git/" + branch.replaceAll("/", "-");
    if (op === "list") console.log(fs.existsSync(file) ? '[{"url":"existing"}]' : '[]');
    else if (op === "create") fs.writeFileSync(file, JSON.stringify(args), {flag:"wx"});
    else process.exit(2);`);
  git("init", "-q", "--bare", ".git/remote");
  git("remote", "add", "origin", join(f.cwd, ".git/remote"));
  git("add", ".");
  git("commit", "-qm", "fixture");
  git("push", "-q", "origin", "HEAD:main");
  return git;
}

test("publish one scoped draft that moves every action of a repository, even when the same candidate is requested twice", t => {
  const f = fixture(t);
  f.write(".github/workflow.yml", `- uses: org/library/read@${A}\n- uses: org/library/write@${A}\n- uses: org/other@${A}\n`);
  f.write("scripts/ci-routing.test.cjs", "");
  const git = publicationRemote(f);
  const propose = () => f.run(release, "--pr", "action:org/library", "--ticket", "XEN-1");
  const first = propose();
  assert.equal(first.status, 0, first.stderr);
  const branch = git("branch", "--show-current");
  assert.equal(git("show", "origin/" + branch + ":.github/workflow.yml"), `- uses: org/library/read@${B}\n- uses: org/library/write@${B}\n- uses: org/other@${A}`);
  assert.equal(git("diff", "--name-only", "origin/main", "HEAD"), ".github/workflow.yml");
  const args = JSON.parse(f.read(".git/" + branch.replaceAll("/", "-")));
  assert.ok(args.includes("--draft"));
  assert.match(args[args.indexOf("--body") + 1], /org\/library[\s\S]+workflow.yml[\s\S]+ci-routing[\s\S]+revert/);
  git("switch", "-q", "--detach", "origin/main");
  assert.match(propose().stdout, /Already proposed: existing/);
});

test("offline verification catches vendored drift and a mismatched direct Cargo requirement", t => {
  const f = fixture(t);
  const assets = "XenonApp/Resources/Assets.xcassets";
  mkdirSync(join(f.cwd, assets), { recursive: true });
  mkdirSync(join(f.cwd, "Core/AdblockFFI"), { recursive: true });
  f.write("scripts/update-policy.json", JSON.stringify({ holds: {}, assets: [
    { source: "https://example.org", license: "MIT", files: { "mark.svg": "a".repeat(64) } },
  ] }));
  f.write(assets + "/mark.svg", "changed art");
  f.write("Core/AdblockFFI/Cargo.toml", '[dependencies]\nexample = "=1.2.3"\n');
  f.write("Core/AdblockFFI/Cargo.lock", '[[package]]\nname = "example"\nversion = "1.2.2"\n');
  const result = f.run({}, "--verify");
  assert.equal(result.status, 2);
  assert.match(result.stderr, /mark.svg vendored asset checksum drift/);
  assert.match(result.stderr, /cargo:example inconsistent Cargo lockfile/);
});

test("Cargo proposals resolve the patch without compiling unreviewed crates", t => {
  const f = fixture(t);
  mkdirSync(join(f.cwd, "Core/AdblockFFI"), { recursive: true });
  f.write("Core/AdblockFFI/Cargo.toml", '[dependencies]\nexample = "=1.2.3"\n');
  f.write("Core/AdblockFFI/Cargo.lock", '[[package]]\nname = "example"\nversion = "1.2.3"\nchecksum = "' + A + "a".repeat(24) + '"\n');
  f.write("scripts/ci-routing.test.cjs", "");
  f.bin("cargo", `const fs = require("node:fs");
    if (process.argv[2] !== "update") fs.writeFileSync(".git/compiled", "yes");
    const manifest = process.argv[process.argv.indexOf("--manifest-path") + 1];
    if (!fs.existsSync(manifest)) throw Error("No Cargo manifest at " + manifest);
    const lock = "Core/AdblockFFI/Cargo.lock";
    fs.writeFileSync(lock, fs.readFileSync(lock, "utf8").replace("1.2.3", "1.2.4"));`);
  f.bin("scripts/third-party.sh", 'require("node:fs").writeFileSync(".git/compiled", "yes")');
  publicationRemote(f);
  const metadata = { "https://crates.io/api/v1/crates/example": { crate: { max_stable_version: "1.2.4" } } };
  const before = ["Cargo.toml", "Cargo.lock"].map(name => "Core/AdblockFFI/" + name).map(path => [path, f.read(path)]);
  const result = f.run(metadata, "--write", "cargo:example");
  assert.equal(result.status, 0, result.stderr);
  assert.match(f.read("Core/AdblockFFI/Cargo.lock"), /version = "1\.2\.4"/);
  assert.equal(require("node:fs").existsSync(join(f.cwd, ".git/compiled")), false, "compiled a candidate during patch generation");
  for (const [path, data] of before) f.write(path, data);
  const changed = f.run(metadata, "--pr", "cargo:example", "--ticket", "XEN-1", "--reviewed-patch", "0".repeat(64));
  assert.equal(changed.status, 2);
  assert.match(changed.stderr, /review this Cargo patch/);
  assert.match(f.read("Core/AdblockFFI/Cargo.lock"), /version = "1\.2\.3"/);
  assert.equal(require("node:fs").existsSync(join(f.cwd, ".git/compiled")), false, "compiled a changed resolution");
  const digest = result.stdout.match(/Patch SHA-256: ([a-f0-9]{64})/)[1];
  const approved = f.run(metadata, "--pr", "cargo:example", "--ticket", "XEN-1", "--reviewed-patch", digest);
  assert.equal(approved.status, 0, approved.stderr);
  assert.equal(f.read(".git/compiled"), "yes");
  assert.match(f.read("Core/AdblockFFI/Cargo.lock"), /version = "1\.2\.4"/);
});
