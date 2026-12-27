import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { readFileSync, symlinkSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { test } from "node:test";
import { gitEnv, makeTempRepo } from "./test-helpers.mjs";

const root = join(import.meta.dirname, "..");
const manifest = ".github/ui-tests.json";
const file = "UITests/AddressUITests.swift";
const key = "AddressUITests/testReturn";
const temporary = { boundary: "migrate", reason: "Move the address edit to a hosted field." };
const permanent = { boundary: "system-ui", reason: "Requires the system keyboard." };
const other = "AddressUITests/testEdit";
const baseline = { migrateCap: 1, tests: { [key]: temporary, [other]: permanent } };
const source = "final class AddressUITests: BrowserUITests { @MainActor func testReturn() throws {}; func testEdit() {} }";

function fixture(t) {
  const { dir, git, commit } = makeTempRepo(t);
  const base = commit("Existing UI test", { [file]: source, [manifest]: JSON.stringify(baseline) });
  git("update-ref", "refs/remotes/origin/main", base);
  const run = (command, args, input) => {
    const result = spawnSync(command, args, { cwd: dir, input, env: gitEnv, encoding: "utf8" });
    assert.ifError(result.error);
    return result;
  };
  return { dir, git, commit, run };
}

test("tooling pre-push rejects a replacement migration even at the same cap", t => {
  const { dir, git, commit, run } = fixture(t);
  git("symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/main");
  const head = commit("Swap the migration", {
    [manifest]: JSON.stringify({ migrateCap: 1, tests: { [key]: permanent, [other]: temporary } }),
  });
  for (const name of ["node_modules", "scripts"]) symlinkSync(join(root, name), join(dir, name));
  const routes = ".github/ci-suites.json";
  writeFileSync(join(dir, routes), readFileSync(join(root, routes)));
  writeFileSync(join(dir, ".github/test-rules.json"), JSON.stringify({
    root: "..", baseline: ".github/baseline.json", roots: ["UITests"], filePattern: "[.]swift$", rules: {},
  }));
  writeFileSync(join(dir, ".github/baseline.json"), JSON.stringify({ counts: {}, exceptions: [] }, null, 2) + "\n");
  const result = run(join(root, ".githooks/pre-push"), ["origin"], `refs/heads/topic ${head} refs/heads/topic ${"0".repeat(40)}\n`);
  assert.equal(result.status, 1, result.stdout);
  assert.match(result.stderr, /AddressUITests\/testEdit.*migrate/);
});

test("the allowlist follows Swift declarations and requires a justified boundary for each one", t => {
  const { dir, run } = fixture(t);
  const check = (data, error) => {
    writeFileSync(join(dir, manifest), JSON.stringify(data));
    const result = run(process.execPath, [join(root, "scripts/check-ui-tests.mjs")]);
    assert.equal(result.status, error ? 1 : 0, result.stderr);
    if (error) {
      assert.match(result.stderr, error);
      assert.match(result.stderr, /XenonCoreTests.*HostedTests/);
    }
  };
  const entry = value => ({ migrateCap: 0, tests: { [key]: value, [other]: permanent } });
  check(baseline);
  check({ migrateCap: 0, tests: { [other]: permanent } }, /missing.*AddressUITests\/testReturn/i);
  check(entry({ ...permanent, boundary: "layout" }), /testReturn.*boundary/);
  for (const reason of [undefined, "  ", 4]) check(entry({ ...permanent, reason }), /testReturn.*reason/);
  for (const migrateCap of [0, 2, "1"]) check({ ...baseline, migrateCap }, /migrateCap/);
  check({ migrateCap: 2, tests: { [key]: temporary, [other]: temporary } }, /testEdit.*migrate/);

  writeFileSync(join(dir, file), `final class AddressUITests: BrowserUITests {
    /* func testReturn() {} */
    let example = "func testFake() {}"
    @MainActor func
      testEdit() async throws {}
  }`);
  check(baseline, /stale.*testReturn/i);
  const reduced = { migrateCap: 0, tests: { [other]: permanent } };
  check(reduced);
  writeFileSync(join(dir, "UITests/ExtraUITests.swift"), "final class ExtraUITests: BrowserUITests {}");
  check(reduced, /ExtraUITests.swift/);
});
