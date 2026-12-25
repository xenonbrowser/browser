import { test } from "node:test";
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { chmodSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { standInEnv } from "./test-helpers.mjs";

const script = fileURLToPath(new URL("design-update.mjs", import.meta.url));
const [A, B, C] = ["a", "b", "c"].map((digit) => digit.repeat(40));
const tokens = (commit) => `:root { --xn-commit: "${commit}"; }\n`;
const lockfile = (commit) => `lockfileVersion: '9.0'

importers:

  site:
    dependencies:
      '@xenonbrowser/design':
        specifier: github:xenonbrowser/design#${commit}
        version: https://codeload.github.com/xenonbrowser/design/tar.gz/${commit}

packages:

  '@xenonbrowser/design@https://codeload.github.com/xenonbrowser/design/tar.gz/${commit}':
    resolution: {gitHosted: true, integrity: sha512-${commit}, tarball: https://codeload.github.com/xenonbrowser/design/tar.gz/${commit}}
    version: 0.1.0
`;
// Stands in for `pnpm install` at the process boundary: resolves site/package.json's pin into the lockfile and the
// installed tokens.css, as pnpm would. XENON_FAKE_PNPM=stale leaves the lockfile behind, as a failed resolution would.
const fakePnpm = `#!/usr/bin/env node
const fs = require("node:fs");
const commit = JSON.parse(fs.readFileSync("site/package.json", "utf8")).dependencies["@xenonbrowser/design"].split("#")[1];
if (process.env.XENON_FAKE_PNPM !== "stale") fs.writeFileSync("pnpm-lock.yaml", (${lockfile})(commit));
fs.writeFileSync("node_modules/@xenonbrowser/design/src/styles/tokens.css", (${tokens})(commit));
`;
const release = (version, commit, extra = {}) => ({ tag: `v${version}`, version, commit, ...extra });
const released = (version, commit, extra = {}) =>
  release(version, commit, { files: { "src/styles/tokens.css": createHash("sha256").update(tokens(commit)).digest("hex") }, ...extra });

/** A repository root pinned to A (v1.0.0), the given release list, and the fake pnpm first on PATH. */
function checkout(t, releases) {
  const root = mkdtempSync(join(tmpdir(), "xenon-design-update-"));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  for (const dir of ["site", "bin", "node_modules/@xenonbrowser/design/src/styles"]) mkdirSync(join(root, dir), { recursive: true });
  writeFileSync(join(root, "site/package.json"), JSON.stringify({ dependencies: { "@xenonbrowser/design": `github:xenonbrowser/design#${A}` } }));
  writeFileSync(join(root, "pnpm-lock.yaml"), lockfile(A));
  writeFileSync(join(root, "node_modules/@xenonbrowser/design/src/styles/tokens.css"), tokens(A));
  writeFileSync(join(root, "bin/pnpm"), fakePnpm);
  chmodSync(join(root, "bin/pnpm"), 0o755);
  writeFileSync(join(root, "releases.json"), JSON.stringify({ releases }));
  const read = (file) => readFileSync(join(root, file), "utf8");
  const run = (args = [], env = {}) => spawnSync(process.execPath, [script, "--releases", "releases.json", ...args], {
    cwd: root, encoding: "utf8", env: { ...standInEnv(join(root, "bin")), ...env },
  });
  return { read, run, untouched: () => [read("site/package.json").includes(A), read("pnpm-lock.yaml"), read("node_modules/@xenonbrowser/design/src/styles/tokens.css")] };
}
const unchanged = [true, lockfile(A), tokens(A)];

test("a newer stable release becomes one patch: its full commit pinned, the lockfile resolved to it", (t) => {
  const repo = checkout(t, [released("1.0.0", A), released("1.1.0", B)]);
  const check = repo.run();
  assert.equal(check.status, 1, check.stderr);
  assert.match(check.stdout, /v1\.0\.0 -> v1\.1\.0/u);
  assert.deepEqual(repo.untouched(), unchanged);

  const proposal = repo.run(["--write"]);
  assert.equal(proposal.status, 0, proposal.stderr);
  assert.equal(JSON.parse(repo.read("site/package.json")).dependencies["@xenonbrowser/design"], `github:xenonbrowser/design#${B}`);
  assert.equal(repo.read("pnpm-lock.yaml"), lockfile(B));
  assert.match(proposal.stdout, new RegExp(`\\| To \\| \\[v1\\.1\\.0\\]\\(https://github\\.com/xenonbrowser/design/releases/tag/v1\\.1\\.0\\) \\| \`${B}\``, "u"));
  assert.match(proposal.stdout, /^- `\/vendor\/xenon-design\/styles\/tokens\.css`$/mu);

  assert.equal(repo.run().status, 0, "a second run finds nothing left to propose");
});

for (const [name, releases] of [
  ["the pinned release is the newest", [released("1.0.0", A)]],
  ["the only newer release is a prerelease", [released("1.0.0", A), released("1.1.0-beta.1", B), released("1.2.0", C, { prerelease: true })]],
  ["the only newer release is a draft", [released("1.0.0", A), release("1.1.0", B, { draft: true })]],
]) {
  test(`nothing is proposed when ${name}`, (t) => {
    const repo = checkout(t, releases);
    const result = repo.run(["--write"]);
    assert.equal(result.status, 0, result.stderr);
    assert.match(result.stdout, /^current {2}@xenonbrowser\/design v1\.0\.0 /u);
    assert.deepEqual(repo.untouched(), unchanged);
  });
}

for (const [name, releases, error] of [
  ["a tag is listed twice", [released("1.0.0", A), released("1.1.0", B), released("1.1.0", B)], /duplicate-release-mapping/u],
  ["one tag maps to two commits", [released("1.0.0", A), released("1.1.0", B), released("1.1.0", C)], /conflicting-release-mapping/u],
  ["the pinned release's tag moved", [released("1.0.0", C), released("1.1.0", B)], new RegExp(`pinned commit ${A} is no published xenonbrowser/design release: its tag moved`, "u")],
  ["two tags share the pinned commit", [released("1.0.0", A), released("1.0.1", A), released("1.1.0", B)], /belongs to several releases \(v1\.0\.0, v1\.0\.1\)/u],
  ["a manifest names another commit", [released("1.0.0", A), release("1.1.0", B, { manifest: { name: "@xenonbrowser/design", version: "1.1.0", commit: C } })], /release-commit-mismatch/u],
]) {
  test(`the update stops with the reason when ${name}`, (t) => {
    const repo = checkout(t, releases);
    const result = repo.run(["--write"]);
    assert.equal(result.status, 2, result.stdout);
    assert.match(result.stderr, error);
    assert.deepEqual(repo.untouched(), unchanged);
  });
}

test("a lockfile that does not resolve the new pin fails the check and puts both files back", (t) => {
  const repo = checkout(t, [released("1.0.0", A), released("1.1.0", B)]);
  const result = repo.run(["--write"], { XENON_FAKE_PNPM: "stale" });
  assert.equal(result.status, 2, result.stdout);
  assert.match(result.stderr, /failed the shared update-proposal check:\n {2}lockfile-mismatch/u);
  assert.equal(repo.read("site/package.json").includes(A), true);
  assert.equal(repo.read("pnpm-lock.yaml"), lockfile(A));
});
