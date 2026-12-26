import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { globSync, readFileSync } from "node:fs";
import { basename } from "node:path";
import { test } from "node:test";

for (const [bundle, folder] of Object.entries({ app: "XenonApp/Resources/PageScripts", core: "Core/Sources/XenonCore/Resources/PageScripts" })) {
  const files = globSync(folder + "/*.js").sort();

  // PageScripts.call puts parentheses around a script, so a statement or a closing semicolon breaks it too.
  for (const file of files) test(file + " is one valid expression", () => {
    const { status, stderr } = spawnSync(process.execPath, ["--check", "-"], { input: `(${readFileSync(file, "utf8")})`, encoding: "utf8" });
    assert.equal(status, 0, file + ": " + stderr);
  });

  // The app stops at a call for a script its bundle does not have.
  test("Swift calls each script in " + folder + " and no other", () => {
    const swift = globSync(["XenonApp/**/*.swift", "Core/Sources/**/*.swift"]).map(file => readFileSync(file, "utf8")).join("\n");
    const called = [...swift.matchAll(new RegExp(`\\bPageScripts\\.${bundle}\\.call\\(\\s*"(\\w+)"`, "g"))].map(([, name]) => name);
    assert.deepEqual([...new Set(called)].sort(), files.map(file => basename(file, ".js")));
  });
}
