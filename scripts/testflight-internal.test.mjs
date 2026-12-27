import { test } from "node:test";
import assert from "node:assert/strict";

import {
  WHATS_NEW_LIMIT,
  evaluateBuildReadiness,
  formatInternalWhatsNew,
  nextPatchVersion,
  selectInternalBuild,
} from "./testflight-internal.mjs";
import { makeTempRepo } from "./test-helpers.mjs";

test("nextPatchVersion picks the highest numeric stable tag and ignores prereleases", () => {
  assert.deepEqual(
    nextPatchVersion(["v0.2.0", "v1.2.0", "v1.10.0", "v1.11.0-rc.1", "nightly"]),
    { latestTag: "v1.10.0", version: "1.10.1", tag: "v1.10.1" }
  );
  assert.deepEqual(nextPatchVersion([]), {
    latestTag: null,
    version: "0.1.0",
    tag: "v0.1.0",
  });
});

test("selectInternalBuild skips non-app changes after a release tag and picks new app commits", t => {
  const { dir, git, commit } = makeTempRepo(t);
  const releaseSha = commit("feat: initial release", { "XenonApp/App.swift": "v1" });
  git("tag", "v1.0.0", releaseSha);

  const siteSha = commit("fix(site): tweak landing copy", { "site/src/index.html": "copy" });
  const skipped = selectInternalBuild({ cwd: dir });
  assert.equal(skipped.hasChanges, false);
  assert.equal(skipped.sha, releaseSha);
  assert.equal(skipped.version, "1.0.1");

  const forced = selectInternalBuild({ cwd: dir, force: true });
  assert.equal(forced.hasChanges, true);
  assert.equal(forced.sha, siteSha);

  const appSha = commit("fix: keep tabs aligned", { "XenonApp/App.swift": "v2" });
  commit("docs: add note", { "Docs/notes.md": "doc" });

  const selected = selectInternalBuild({ cwd: dir });
  assert.equal(selected.hasChanges, true);
  assert.equal(selected.sha, appSha);
  assert.equal(selected.version, "1.0.1");
  assert.equal(selected.tag, "v1.0.1");
  assert.ok(!Object.hasOwn(selected, "subject"));

  const explicit = selectInternalBuild({ cwd: dir, shaInput: siteSha.slice(0, 7) });
  assert.equal(explicit.hasChanges, true);
  assert.equal(explicit.sha, siteSha);

  git("switch", "-q", "-c", "unmerged");
  const unmerged = commit("feat: unmerged change", { "XenonApp/App.swift": "v3" });
  git("switch", "-q", "main");
  assert.throws(() => selectInternalBuild({ cwd: dir, shaInput: unmerged }), /not on main/u);
});

// Each of these changes what the archive contains, or never reaches it (XEN-680).
test("selectInternalBuild uploads for every input of the archive, and not for its tests", t => {
  const { dir, git, commit } = makeTempRepo(t);
  let last = commit("feat: initial release", { "XenonApp/App.swift": "v1" });
  git("tag", "v1.0.0");
  for (const path of ["UITests/TabsUITests.swift", "HostedTests/TabsTests.swift", "Core/Tests/XenonCoreTests/TabTests.swift", "scripts/third-party.test.mjs"]) {
    commit("test: cover " + path, { [path]: "change" });
    assert.equal(selectInternalBuild({ cwd: dir }).hasChanges, false, path);
  }
  for (const path of ["Core/AdblockFFI/src/lib.rs", "rust-toolchain.toml", "patches/darkreader.patch", "scripts/third-party.json",
    "scripts/third-party.sh", "LICENSE", "changelog.d/XEN-1.json", ".github/app-size.json", ".github/feature-notes.json"]) {
    git("tag", "-f", "v1.0.0", last);
    last = commit("build: change " + path, { [path]: "change" });
    const { hasChanges, sha } = selectInternalBuild({ cwd: dir });
    assert.deepEqual({ hasChanges, sha }, { hasChanges: true, sha: last }, path);
  }
});

test("formatInternalWhatsNew prefixes short SHA without exposing a filtered commit subject", () => {
  assert.equal(
    formatInternalWhatsNew({
      sha: "6aa886b82ba381ff108eb4a645150c84164b8a27",
      subject: "fix: align controls",
      notesText: "- Fixed controls.",
    }),
    "Internal build (6aa886b)\n\n- Fixed controls."
  );

  assert.equal(
    formatInternalWhatsNew({
      sha: "6aa886b82ba381ff108eb4a645150c84164b8a27",
      subject: "fix: align controls",
      notesText: "   ",
    }),
    "Internal build (6aa886b)"
  );

  const nearLimitNotes = Array.from({ length: 20 }, (_, i) => `- Change ${i + 1}: ${"x".repeat(186)}`).join("\n");
  assert.ok(nearLimitNotes.length <= WHATS_NEW_LIMIT);
  const capped = formatInternalWhatsNew({
    sha: "6aa886b82ba381ff108eb4a645150c84164b8a27",
    subject: "fix: align controls",
    notesText: nearLimitNotes,
  });
  assert.ok(capped.startsWith("Internal build (6aa886b)\n\n"));
  assert.ok(capped.endsWith("..."));
  assert.ok(capped.length <= WHATS_NEW_LIMIT, `expected <= ${WHATS_NEW_LIMIT}, got ${capped.length}`);
});

test("evaluateBuildReadiness skips only non-expired VALID builds and lets incomplete uploads recover", () => {
  assert.deepEqual(evaluateBuildReadiness([]), { ready: false, state: "MISSING" });
  assert.deepEqual(
    evaluateBuildReadiness([{ attributes: { processingState: "PROCESSING", expired: false } }]),
    { ready: false, state: "PROCESSING" }
  );
  assert.deepEqual(
    evaluateBuildReadiness([{ attributes: { processingState: "VALID", expired: true } }]),
    { ready: false, state: "EXPIRED" }
  );
  assert.deepEqual(
    evaluateBuildReadiness([{ attributes: { processingState: "VALID", expired: false } }]),
    { ready: true, state: "VALID" }
  );
});
