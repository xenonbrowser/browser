import assert from "node:assert/strict";
import { execFileSync, spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { chmodSync, copyFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";

const VERSION = "1.2.3";
// The packages for both C libraries, so the fixture also fits a Linux host without glibc.
const packages = [`${process.platform}-${process.arch}`, `${process.platform}-${process.arch}-musl`].map(name => `@pnpm/exe.${name}`);

/** A checkout with the script, a lockfile and a registry that serves one pnpm, which records that it ran. */
function fixture(t) {
  const dir = mkdtempSync(join(tmpdir(), "xenon-pnpm-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  for (const folder of ["scripts", "site", "package"]) mkdirSync(join(dir, folder));
  copyFileSync(new URL("install-pnpm.mjs", import.meta.url), join(dir, "scripts/install-pnpm.mjs"));
  writeFileSync(join(dir, "package/pnpm"), `#!${process.execPath}
require("node:fs").writeFileSync("ran", JSON.stringify(process.argv.slice(2)));
process.exitCode = 3;
`);
  chmodSync(join(dir, "package/pnpm"), 0o755);
  const tarball = join(dir, "pnpm.tgz"), lock = join(dir, "pnpm-lock.yaml");
  execFileSync("tar", ["-czf", tarball, "-C", dir, "package/pnpm"]);
  const integrity = "sha512-" + createHash("sha512").update(readFileSync(tarball)).digest("base64");
  writeFileSync(lock, `---
importers:

  .:
    packageManagerDependencies:
      pnpm:
        specifier: ${VERSION}
        version: ${VERSION}

packages:
${packages.map(name => `
  '${name}@${VERSION}':
    resolution: {integrity: ${integrity}}
    cpu: [${process.arch}]
`).join("")}
---
importers: {}
`);
  // Answers for the npm registry, and only for these packages, so the script never reaches the network.
  const urls = packages.map(name => `https://registry.npmjs.org/${name}/-/${name.split("/")[1]}-${VERSION}.tgz`);
  const registry = join(dir, "registry.cjs");
  writeFileSync(registry, `global.fetch = async url => {
  if (!${JSON.stringify(urls)}.includes(String(url))) throw Error("unexpected request " + url);
  return new Response(require("node:fs").readFileSync(${JSON.stringify(tarball)}));
};
`);
  const ran = join(dir, "site/ran");
  const run = () => spawnSync(process.execPath, ["--require", registry, "../scripts/install-pnpm.mjs", "install", "--frozen-lockfile"],
    { cwd: join(dir, "site"), encoding: "utf8" });
  return { tarball, lock, registry, ran, run };
}

test("the pnpm that matches the lockfile runs with the given arguments, and its exit code is kept", t => {
  const { ran, run } = fixture(t);
  const result = run();
  assert.equal(result.status, 3, result.stderr);
  assert.deepEqual(JSON.parse(readFileSync(ran, "utf8")), ["install", "--frozen-lockfile"]);
  assert.match(result.stdout, /pnpm 1\.2\.3 .*matches pnpm-lock\.yaml/);
});

for (const [name, change, reason] of [
  // Byte 4 is in gzip's timestamp. The archive still unpacks, so only the comparison can refuse it.
  ["a tarball with one changed byte", ({ tarball }) => {
    const bytes = readFileSync(tarball);
    bytes[4] ^= 1;
    writeFileSync(tarball, bytes);
  }, /does not match pnpm-lock\.yaml/],
  ["a package without an integrity in the lockfile", ({ lock }) =>
    writeFileSync(lock, readFileSync(lock, "utf8").replace(/^    resolution: .*\n/gmu, "")), /has no integrity for @pnpm\/exe\./],
  ["a platform pnpm has no package for", ({ registry }) =>
    writeFileSync(registry, readFileSync(registry, "utf8") + 'Object.defineProperty(process, "platform", { value: "sunos" });\n'),
  /has no integrity for @pnpm\/exe\.sunos-/],
]) {
  test(`${name} is refused before anything from the download runs`, t => {
    const f = fixture(t);
    change(f);
    const result = f.run();
    assert.equal(result.status, 1);
    assert.match(result.stderr, reason);
    assert.equal(existsSync(f.ran), false);
  });
}
