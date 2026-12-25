const { test } = require("node:test");
const assert = require("node:assert/strict");
const { spawnSync } = require("node:child_process");
const { cpSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } = require("node:fs");
const { tmpdir } = require("node:os");
const { join } = require("node:path");

test("a store reply that is not JSON writes no list and is asked again on the next run", t => {
  const cwd = mkdtempSync(join(tmpdir(), "link-apps-"));
  t.after(() => rmSync(cwd, { recursive: true, force: true }));
  for (const dir of ["scripts", "XenonApp/Resources"]) mkdirSync(join(cwd, dir), { recursive: true });
  cpSync(join(__dirname, "link-apps.cjs"), join(cwd, "scripts/link-apps.cjs"));
  // An app with its own bundle identifier asks only the App Store.
  writeFileSync(join(cwd, "scripts/link-apps.txt"), "Example | example.com | example | | com.example.app\n");
  // The App Store's pause between lookups is not under test.
  writeFileSync(join(cwd, "store.cjs"), `const { appendFileSync } = require("node:fs");
    global.setTimeout = done => setImmediate(done);
    global.fetch = async url => { appendFileSync("requests", url + "\\n"); return new Response(process.env.REPLY); };`);
  const run = reply => spawnSync(process.execPath, ["--require", "./store.cjs", "scripts/link-apps.cjs"],
    { cwd, encoding: "utf8", env: { ...process.env, REPLY: reply, LINK_APPS_CACHE: join(cwd, "new/cache") } });
  const list = join(cwd, "XenonApp/Resources/LinkApps.json");
  const broken = run("<html>Too many requests</html>");
  assert.equal(broken.status, 1, broken.stderr);
  assert.match(broken.stderr, /^link-apps: .*https:\/\/itunes\.apple\.com\/lookup\?bundleId=com\.example\.app&country=us.*\n$/);
  assert.equal(existsSync(list), false);
  const result = run(JSON.stringify({ results: [{ bundleId: "com.example.app", trackName: "Example", artworkUrl100: "https://example.com/icon.png" }] }));
  assert.equal(result.status, 0, result.stderr);
  assert.equal(JSON.parse(readFileSync(list, "utf8"))[0].icon, "https://example.com/icon.png");
  // The saved reply answers a third run without the network.
  const requests = readFileSync(join(cwd, "requests"), "utf8");
  assert.equal(run("offline").status, 0);
  assert.equal(readFileSync(join(cwd, "requests"), "utf8"), requests);
});
