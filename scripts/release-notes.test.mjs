import { execFileSync } from "node:child_process";
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { tmpdir } from "node:os";
import { test } from "node:test";
import assert from "node:assert/strict";

import { formatReleaseNotes, generateReleaseNotes, parseCommitSubject } from "./release-notes.mjs";

test("parseCommitSubject keeps app feat/fix/perf commits and drops non-app or internal commits", () => {
  assert.deepEqual(
    parseCommitSubject("feat: shrink the page into its card (XEN-20) (#10)"),
    {
      heading: "What's New",
      summary: "Shrink the page into its card",
      pr: 10,
      prUrl: "https://github.com/xenonbrowser/browser/pull/10",
    }
  );

  assert.deepEqual(
    parseCommitSubject("fix: stop photo inversion on dark pages (XEN-52) (#39)"),
    {
      heading: "Fixes",
      summary: "Stop photo inversion on dark pages",
      pr: 39,
      prUrl: "https://github.com/xenonbrowser/browser/pull/39",
    }
  );

  assert.equal(parseCommitSubject("feat(site): update xenonbrowser.com copy (#40)"), null);
  assert.equal(parseCommitSubject("ci: add TestFlight Public workflow (XEN-22) (#13)"), null);
  assert.equal(parseCommitSubject("build: add Xenon Dev target (XEN-21) (#11)"), null);
  assert.equal(parseCommitSubject("docs: update AGENTS.md (#1)"), null);
  assert.equal(parseCommitSubject("chore: tidy license link (#29)"), null);
});

test("formatReleaseNotes groups user-facing app changes and links full changelog", () => {
  const md = formatReleaseNotes(
    [
      "feat: add sculpted X app icon (#12)",
      "build: add Xenon Dev (#11)",
      "fix: keep zoomed pages still (XEN-17) (#8)",
      "ci: update release workflow (#13)",
    ],
    { tag: "v0.2.0", prevTag: "v0.1.0" }
  );

  assert.equal(
    md,
    [
      "## What's New",
      "* Add sculpted X app icon ([#12](https://github.com/xenonbrowser/browser/pull/12))",
      "",
      "## Fixes",
      "* Keep zoomed pages still ([#8](https://github.com/xenonbrowser/browser/pull/8))",
      "",
      "**Full Changelog**: https://github.com/xenonbrowser/browser/compare/v0.1.0...v0.2.0",
      "",
    ].join("\n")
  );
});

test("a release candidate includes surviving changes since the actual store build across skipped tags", async () => {
  const dir = mkdtempSync(join(tmpdir(), "xenon-range-"));
  const root = process.cwd();
  try {
    process.chdir(dir);
    const git = (...args) => execFileSync("git", args, { cwd: dir, encoding: "utf8" }).trim();
    git("init", "-q");
    mkdirSync(join(dir, "changelog.d"));
    const add = (n, summary) => writeFileSync(join(dir, "changelog.d", "XEN-" + n + ".json"),
      JSON.stringify({ entries: [{ category: "Added", summary }] }));
    const commit = () => {
      git("add", ".");
      git("-c", "user.name=Fixture", "-c", "user.email=fixture@example.com", "-c", "commit.gpgSign=false",
        "commit", "-qm", "feat(app): release fixture");
      return git("rev-parse", "HEAD");
    };
    add(1, "Already shipped.");
    git("tag", "v1.4.0", commit());
    add(2, "Shipped by rebuild.");
    const store = commit();
    add(3, "Save tabs.");
    add(4, "Removed before launch.");
    const beta = commit();
    git("tag", "v1.4.1", beta);
    rmSync(join(dir, "changelog.d/XEN-4.json"));
    add(5, "Save tabs.");
    writeFileSync("changelog.d/XEN-6.json", JSON.stringify({ entries: [
      { category: "Fixed", summary: "Restore windows." }, { category: "Added", summary: "Save tabs." },
    ] }));
    writeFileSync("changelog.d/XEN-7.json", JSON.stringify({ skip: "Internal." }));
    const sha = commit();
    const notes = generateReleaseNotes({ tag: "v1.5.0", sha, store });
    assert.equal(notes.trim(), "### New\n\n- Save tabs.\n- Save tabs.\n- Save tabs.\n\n### Fixed\n\n- Restore windows.");
    const delta = "### New\n\n- Save tabs.\n- Save tabs.\n\n### Fixed\n\n- Restore windows.";
    const { buildNotes } = await import("./release-notes.mjs");
    const marked = buildNotes({ tag: "v1.5.0", sha, store, delta, releases: [] });
    const ids = text => text.match(/note-[a-f0-9]{32}/gu);
    const all = ids(marked.notes);
    assert.equal(new Set(all).size, 4);
    assert.deepEqual(ids(marked.delta), all.slice(1));
  } finally {
    process.chdir(root);
    rmSync(dir, { recursive: true, force: true });
  }
});

test("Dev builds combine unreleased main with the session, including its pending fragments", t => {
  const dir = mkdtempSync(join(tmpdir(), "xenon-dev-notes-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const git = (...args) => execFileSync("git", args, { cwd: dir, encoding: "utf8" }).trim();
  const add = (id, summary) => writeFileSync(join(dir, "changelog.d", `XEN-${id}.json`),
    JSON.stringify({ entries: [{ category: "Fixed", summary }] }));
  function commit() {
    git("add", ".");
    git("-c", "user.name=Fixture", "-c", "user.email=fixture@example.com", "-c", "commit.gpgSign=false",
      "commit", "-qm", "fix(app): restore tabs");
  }
  git("init", "-q", "-b", "main");
  mkdirSync(join(dir, "changelog.d"));
  add(1, "Already shipped.");
  commit();
  git("tag", "v1.0.0");
  add(2, "Shared improvement.");
  commit();
  git("branch", "session");
  add(3, "Recent main fix.");
  commit();
  git("update-ref", "refs/remotes/origin/main", "HEAD");
  git("switch", "-q", "session");
  add(4, "Current fix.");
  commit();
  add(5, "Local follow-up.");
  const notes = execFileSync(process.execPath, [join(import.meta.dirname, "release-notes.mjs"), "--dev"],
    { cwd: dir, encoding: "utf8" });
  assert.deepEqual([...notes.matchAll(/^- (.+?) <!-- note-[a-f0-9]{32} -->$/gmu)].map(match => match[1]),
    ["Shared improvement.", "Recent main fix.", "Current fix.", "Local follow-up."]);
});

test("notes written from commits leave out changes to the package's tests", t => {
  const dir = mkdtempSync(join(tmpdir(), "xenon-commit-notes-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const git = (...args) => execFileSync("git", args, { cwd: dir, encoding: "utf8" }).trim();
  git("init", "-q");
  for (const [folder, subject] of [["Core/Sources", "fix: restore tabs"], ["Core/AdblockFFI", "fix: block more ads"],
    ["Core/Tests", "fix: steady the tab tests"]]) {
    mkdirSync(join(dir, folder), { recursive: true });
    writeFileSync(join(dir, folder, "file"), subject);
    git("add", ".");
    git("-c", "user.name=Fixture", "-c", "user.email=fixture@example.com", "-c", "commit.gpgSign=false",
      "commit", "-qm", subject);
  }
  const notes = execFileSync(process.execPath, [join(import.meta.dirname, "release-notes.mjs"), "--tag", "v1.0.0",
    "--sha", git("rev-parse", "HEAD")], { cwd: dir, encoding: "utf8" });
  assert.deepEqual(notes.match(/^\* .+$/gmu), ["* Block more ads", "* Restore tabs"]);
});
