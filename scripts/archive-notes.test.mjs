import { execFileSync } from "node:child_process";
import assert from "node:assert/strict";
import { hash } from "node:crypto";
import { mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { restoreNotes } from "./archive-notes.mjs";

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
