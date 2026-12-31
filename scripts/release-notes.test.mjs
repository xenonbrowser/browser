import { execFileSync } from "node:child_process";
import { mkdirSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { test } from "node:test";
import assert from "node:assert/strict";

import { formatReleaseNotes, generateReleaseNotes, parseCommitSubject } from "./release-notes.mjs";
import { featureNotes } from "./lib/pipeline-notes.mjs";
import { makeTempRepo } from "./test-helpers.mjs";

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

test("a release candidate includes surviving changes since the actual store build across skipped tags", async t => {
  const repo = makeTempRepo(t), { git } = repo;
  const root = process.cwd();
  t.after(() => process.chdir(root));
  process.chdir(repo.dir);
  const commit = () => repo.commit("feat(app): release fixture");
  mkdirSync("changelog.d");
  const add = (n, summary) => writeFileSync("changelog.d/XEN-" + n + ".json",
    JSON.stringify({ entries: [{ category: "Added", summary }] }));
  add(1, "Already shipped.");
  git("tag", "v1.4.0", commit());
  add(2, "Shipped by rebuild.");
  const store = commit();
  add(3, "Save tabs.");
  add(4, "Removed before launch.");
  const beta = commit();
  git("tag", "v1.4.1", beta);
  rmSync("changelog.d/XEN-4.json");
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
});

test("later copy keeps signed note identities and puts the downgrade warning ahead of the TestFlight cutoff", async t => {
  const { buildNotes } = await import("./release-notes.mjs");
  const { dir, commit } = makeTempRepo(t);
  const cwd = process.cwd();
  t.after(() => process.chdir(cwd));
  process.chdir(dir);
  const entries = ["Old wording for restoring tabs after the browser starts again.", "Dev only.", "Old downgrade warning."].map(summary => ({ category: "Fixed", summary }));
  const sha = commit("fix(app): restore tabs (#12)", { "changelog.d/XEN-12.json": JSON.stringify({ entries }) });
  const input = { tag: "v1.1.0", releases: [], edition: { tester: [], installed: [], store: [] }, textLimit: 82 };
  const original = buildNotes({ ...input, sha });
  const [fix, dev, warning] = original.delta.match(/note-[a-f0-9]{32}/gu);
  const next = commit("Review copy", { "changelog.d/copy.tsv": [
    [fix, "Fixed", "Tabs reopen in the same order after a restart."],
    [dev, "skip", "Development builds only."],
    [warning, "Notice", "Older versions cannot read your library."],
  ].map(row => row.join("\t")).join("\n") });
  const updated = buildNotes({ ...input, sha: next });
  assert.ok(updated.text.startsWith("Older versions cannot read your library."), updated.text);
  assert.ok(updated.text.length <= input.textLimit);
  assert.equal(updated.notes, updated.delta);
  assert.ok(updated.delta.includes("after a restart. <!-- " + fix + " -->"));
  assert.ok(updated.delta.includes("your library. <!-- " + warning + " -->"));
  assert.doesNotMatch(updated.delta, /Dev only|Old wording/u);
  const rebuild = buildNotes({ ...input, sha: next, base: sha });
  assert.equal(rebuild.text, "Older versions cannot read your library.");
  assert.equal(rebuild.delta, updated.delta);
  assert.deepEqual(buildNotes({ ...input, sha }), original);
});

test("Dev builds combine unreleased main with the session, including its pending fragments", t => {
  const repo = makeTempRepo(t), { dir, git } = repo;
  const add = (id, summary) => writeFileSync(join(dir, "changelog.d", `XEN-${id}.json`),
    JSON.stringify({ entries: [{ category: "Fixed", summary }] }));
  const commit = () => repo.commit("fix(app): restore tabs");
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
  mkdirSync(join(dir, ".github"));
  mkdirSync(join(dir, "Config"));
  writeFileSync(join(dir, "Config/Features.json"), '[{"id":"READER"}]');
  writeFileSync(join(dir, ".github/feature-notes.json"), JSON.stringify([
    { sourceId: "read", featureId: "reader", testing: "Try Reader.", approved: false },
  ]));
  const notes = execFileSync(process.execPath, [join(import.meta.dirname, "release-notes.mjs"), "--dev"],
    { cwd: dir, encoding: "utf8" });
  assert.deepEqual([...notes.matchAll(/^- (.+?) <!-- note-[a-f0-9]{32} -->$/gmu)].map(match => match[1]),
    ["Try Reader.", "Shared improvement.", "Recent main fix.", "Current fix.", "Local follow-up."]);
});

test("notes written from commits leave out changes to the package's tests", t => {
  const { dir, git, commit } = makeTempRepo(t);
  for (const [folder, subject] of [["Core/Sources", "fix: restore tabs"], ["Core/AdblockFFI", "fix: block more ads"],
    ["Core/Tests", "fix: steady the tab tests"]]) {
    commit(subject, { [folder + "/file"]: subject });
  }
  const notes = execFileSync(process.execPath, [join(import.meta.dirname, "release-notes.mjs"), "--tag", "v1.0.0",
    "--sha", git("rev-parse", "HEAD")], { cwd: dir, encoding: "utf8" });
  assert.deepEqual(notes.match(/^\* .+$/gmu), ["* Block more ads", "* Restore tabs"]);
});

test("feature note validation rejects ambiguous or unreviewed publication inputs", t => {
  const cwd = process.cwd();
  const { dir, commit } = makeTempRepo(t);
  t.after(() => process.chdir(cwd));
  process.chdir(dir);
  const launch = { sourceId: "reader.launch", featureId: "reader", summary: "Read offline.", approved: true };
  commit("catalog", { "Config/Features.json": '[{"id":"READER"}]', ".github/feature-notes.json": "[]" });
  for (const invalid of [{ ...launch, featureId: "unknown" }, { ...launch, sourceId: "again" },
    { ...launch, testing: "one\ntwo", sourceId: "more", summary: undefined, approved: false },
    { featureId: "reader", sourceId: "test", testing: "Try Reader.", approved: true },
    { featureId: "reader", sourceId: launch.sourceId, testing: "Try Reader.", approved: false }]) {
    writeFileSync(".github/feature-notes.json", JSON.stringify([launch, invalid]));
    assert.throws(() => featureNotes(), /feature note|feature-notes/u);
  }
});

test("retired launches remain readable on their pinned builds and leave future editions", t => {
  const cwd = process.cwd();
  const { dir, commit } = makeTempRepo(t);
  t.after(() => process.chdir(cwd));
  process.chdir(dir);
  const launch = { sourceId: "reader.launch", featureId: "reader", summary: "Read offline.", approved: true };
  const other = { sourceId: "index.test", featureId: "index", testing: "Try indexing.", approved: false };
  const flags = [{ id: "READER" }, { id: "INDEX" }];
  const pinned = commit("Ship reader", { "Config/Features.json": JSON.stringify(flags),
    ".github/feature-notes.json": JSON.stringify([launch, other]) });
  flags[0].resolution = { outcome: "activated", retirement: { revision: 3 } };
  const next = commit("Retire reader", { "Config/Features.json": JSON.stringify(flags) });
  assert.deepEqual(featureNotes(pinned), [launch, other]);
  assert.deepEqual(featureNotes(next), [other]);
});
