import { test } from "node:test";
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";

import {
  WHATS_NEW_LIMIT,
  evaluateBuildReadiness,
  formatInternalWhatsNew,
  nextPatchVersion,
  selectInternalBuild,
} from "./testflight-internal.mjs";

function withTempRepo(fn) {
  const dir = mkdtempSync(join(tmpdir(), "xenon-internal-tf-"));
  const git = (args) =>
    execFileSync("git", args, {
      cwd: dir,
      encoding: "utf8",
      env: {
        ...process.env,
        GIT_AUTHOR_NAME: "Test",
        GIT_AUTHOR_EMAIL: "test@example.com",
        GIT_COMMITTER_NAME: "Test",
        GIT_COMMITTER_EMAIL: "test@example.com",
      },
    }).trim();

  const commit = (relativePath, content, message) => {
    const target = join(dir, relativePath);
    mkdirSync(dirname(target), { recursive: true });
    writeFileSync(target, content);
    git(["add", relativePath]);
    git(["commit", "-m", message, "--no-gpg-sign"]);
    return git(["rev-parse", "HEAD"]);
  };

  try {
    git(["init", "-b", "main"]);
    return fn({ dir, git, commit });
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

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

test("selectInternalBuild skips non-app changes after a release tag and picks new app commits", () => {
  withTempRepo(({ dir, git, commit }) => {
    const releaseSha = commit("XenonApp/App.swift", "v1", "feat: initial release");
    git(["tag", "v1.0.0", releaseSha]);

    const siteSha = commit("site/src/index.html", "copy", "fix(site): tweak landing copy");
    const skipped = selectInternalBuild({ cwd: dir });
    assert.equal(skipped.hasChanges, false);
    assert.equal(skipped.sha, releaseSha);
    assert.equal(skipped.version, "1.0.1");

    const forced = selectInternalBuild({ cwd: dir, force: true });
    assert.equal(forced.hasChanges, true);
    assert.equal(forced.sha, siteSha);

    const appSha = commit("XenonApp/App.swift", "v2", "fix: keep tabs aligned");
    commit("Docs/notes.md", "doc", "docs: add note");

    const selected = selectInternalBuild({ cwd: dir });
    assert.equal(selected.hasChanges, true);
    assert.equal(selected.sha, appSha);
    assert.equal(selected.version, "1.0.1");
    assert.equal(selected.tag, "v1.0.1");
    assert.equal(selected.subject, "fix: keep tabs aligned");

    const explicit = selectInternalBuild({ cwd: dir, shaInput: siteSha.slice(0, 7) });
    assert.equal(explicit.hasChanges, true);
    assert.equal(explicit.sha, siteSha);

    git(["switch", "-q", "-c", "unmerged"]);
    const unmerged = commit("XenonApp/App.swift", "v3", "feat: unmerged change");
    git(["switch", "-q", "main"]);
    assert.throws(() => selectInternalBuild({ cwd: dir, shaInput: unmerged }), /not on main/u);
  });
});

// Each of these changes what the archive contains, or never reaches it (XEN-680).
test("selectInternalBuild uploads for every input of the archive, and not for its tests", () => {
  withTempRepo(({ dir, git, commit }) => {
    let last = commit("XenonApp/App.swift", "v1", "feat: initial release");
    git(["tag", "v1.0.0"]);
    for (const path of ["UITests/TabsUITests.swift", "Core/Tests/XenonCoreTests/TabTests.swift", "scripts/third-party.test.mjs"]) {
      commit(path, "change", "test: cover " + path);
      assert.equal(selectInternalBuild({ cwd: dir }).hasChanges, false, path);
    }
    for (const path of ["Core/AdblockFFI/src/lib.rs", "rust-toolchain.toml", "patches/darkreader.patch", "scripts/third-party.json",
      "scripts/third-party.sh", "LICENSE", "changelog.d/XEN-1.json", ".github/app-size.json"]) {
      git(["tag", "-f", "v1.0.0", last]);
      last = commit(path, "change", "build: change " + path);
      const { hasChanges, sha } = selectInternalBuild({ cwd: dir });
      assert.deepEqual({ hasChanges, sha }, { hasChanges: true, sha: last }, path);
    }
  });
});

test("formatInternalWhatsNew prefixes short SHA and falls back to commit subject", () => {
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
    "Internal build (6aa886b): fix: align controls"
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
