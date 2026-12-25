import { execFileSync } from "node:child_process";
import assert from "node:assert/strict";
import { hash } from "node:crypto";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { inflateRawSync } from "node:zlib";
import { decodeReceipt, encodeReceipt, packageNotes, prepareNotes, previousRelease, publicationRecord, restoreNotes, verifyPackage } from "./archive-notes.mjs";
import { deployIfChanged, fixEvidence, reconcile, storeBase, publish } from "./distribution.mjs";
import { history, publication } from "../site/distribution.mjs";
import { build } from "../site/build.mjs";
import { buildNotes } from "./release-notes.mjs";

const first = { tag: "v1.5.0", version: "1.5.0", sha: "a".repeat(40), number: "1",
  notes: "### New\n- Save tabs.\n- Restore windows.", delta: "### New\n- Restore windows." };
const second = { ...first, number: "2", sha: "b".repeat(40),
  notes: first.notes + "\n- Pin tabs.", delta: first.delta + "\n- Pin tabs." };

function scratch(t) {
  const dir = mkdtempSync(join(tmpdir(), "xenon-builds-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  return dir;
}

test("installed copies keep version notes for TestFlight and cumulative notes for the App Store", t => {
  const one = scratch(t);
  const two = scratch(t);
  const releases = [{ tag_name: first.tag, ...publication([first]) }];
  const receipt = packageNotes(one, { current: first, releases });
  packageNotes(two, { current: second, releases });
  const page = dir => readFileSync(join(dir, "1.5.0.html"), "utf8");
  assert.match(page(one), /Installed build 1[\s\S]*Save tabs\.[\s\S]*Restore windows\./u);
  assert.doesNotMatch(page(one), /Pin tabs/u);
  assert.match(page(two), /Installed build 2[\s\S]*Pin tabs/u);
  assert.ok(receipt.hashes["testflight/1.5.0.html"], "missing signed TestFlight version page");
  const beta = join(one, "testflight");
  for (const html of [page(beta), readFileSync(join(beta, "index.html"), "utf8")]) {
    assert.match(html, /Restore windows\./u);
    assert.doesNotMatch(html, /Save tabs\./u);
  }
  const rebuilt = page(join(two, "testflight"));
  assert.match(rebuilt, /Installed build 2[\s\S]*Restore windows\.[\s\S]*Pin tabs\./u);
  assert.doesNotMatch(rebuilt, /Save tabs\./u);
  verifyPackage(one, receipt, first);
  assert.throws(() => verifyPackage(one, receipt, second), /mismatch/u);
  writeFileSync(join(one, "1.5.0.html"), page(two));
  assert.throws(() => verifyPackage(one, receipt, first), /1\.5\.0\.html/u);
  assert.throws(() => packageNotes(two, { current: { ...second, notes: "" }, releases }), /Missing current/u);
});

test("highlight replay uses the preceding stable release even on a same-version rebuild", () => {
  const releases = ["v1.10.0", "v1.9.0", "v1.10.1-rc.1", "v1.11.0", "v2.0.0"].map(tag_name => ({ tag_name }));
  const previous = version => previousRelease({ releases, current: { version } });
  assert.equal(previous("1.11.0"), "1.10.0");
  assert.equal(previous("1.11.1"), "1.11.0");
  assert.equal(previous("1.9.0"), "");
});

function appleFixture(version = "1.5.0", versions = [version]) {
  const buildId = number => "build-" + number;
  const state = { storeNumber: "1", betaNumber: "1", beta: "WAITING_FOR_BETA_REVIEW", store: false, expired: false, group: true };
  const row = (id, attributes) => ({ id, attributes });
  const api = async (method, path) => {
    assert.equal(method, "GET");
    const { pathname, searchParams } = new URL(path, "https://example.com");
    switch (pathname) {
      case "/v1/apps/42/buildUploads":
        return { data: [row("u", { state: { state: "COMPLETE" }, cfBundleVersion: "1" })] };
      case "/v1/buildUploads/u/buildUploadFiles": return { data: [row("file", { fileName: state.file })] };
      case "/v1/apps": return { data: [row("42", { bundleId: "dev.kil.xenon" })] };
      case "/v1/betaGroups": return { data: [row("g", { name: "Public", isInternalGroup: false,
        publicLinkEnabled: true, publicLink: "https://testflight.apple.com/join/JKPsp9T6" })] };
      case "/v1/betaGroups/g/relationships/builds": return { data: state.group ? [{ id: buildId(state.betaNumber) }] : [] };
      case "/v1/builds":
        assert.equal(searchParams.get("filter[app]"), "42");
        assert.equal(searchParams.get("filter[preReleaseVersion.platform]"), "IOS");
        assert.ok(versions.includes(searchParams.get("filter[preReleaseVersion.version]")));
        return { data: ["1", "2", "3", "4", "5", "6"].map(number => row(buildId(number),
          { version: number, processingState: "VALID", expired: number === "1" && state.expired })) };
      case `/v1/builds/${buildId(state.betaNumber)}/buildBetaDetail`:
        return { data: row("d", { externalBuildState: state.beta }) };
      case "/v1/apps/42/appStoreVersions": return { data: state.store ? [row("s", {
        platform: "IOS", versionString: version, appVersionState: "READY_FOR_DISTRIBUTION",
      })] : [] };
      case "/v1/appStoreVersions/s/build": return { data: row(buildId(state.storeNumber), { version: state.storeNumber }) };
      default: throw new Error(path);
    }
  };
  const lookup = async () => ({ results: [{ trackId: 42, bundleId: "dev.kil.xenon", version,
    currentVersionReleaseDate: "2026-01-10T00:00:00Z" }] });
  return { api, lookup, state };
}

function uploadFixture(t) {
  const cwd = process.cwd();
  const repo = scratch(t);
  process.chdir(repo);
  t.after(() => process.chdir(cwd));
  const git = (...args) => execFileSync("git", args, { encoding: "utf8" }).trim();
  git("init", "-q");
  mkdirSync("changelog.d");
  function commit(id, summary, note = { entries: [{ category: "Added", summary }] }) {
    writeFileSync("changelog.d/XEN-" + id + ".json", JSON.stringify(note));
    git("add", ".");
    git("-c", "user.name=Fixture", "-c", "user.email=fixture@example.com", "-c", "commit.gpgSign=false",
      "commit", "-qm", summary + " (#" + id + ")");
    return git("rev-parse", "HEAD");
  }
  const base = commit(1, "Save tabs.");
  const sha = commit(2, "Restore windows.");
  const identity = { bundleId: "dev.kil.xenon", platform: "IOS", variant: "", tag: "v1.6.0", version: "1.6.0",
    number: "1", sha, delta: first.delta, whatsNew: "Restore windows.", uploaded: false };
  const releases = [];
  const assets = [];
  const request = async (url, { method, body, signal }) => {
    assert.ok(signal instanceof AbortSignal, "A stalled request would hold the release: " + method + " " + url);
    const { pathname, searchParams } = new URL(url);
    if (method === "POST" && pathname.endsWith("/releases")) {
      const draft = { id: 17, ...JSON.parse(body) };
      assert.equal(draft.draft, true);
      releases.push(draft);
      return Response.json(draft, { status: 201 });
    }
    if (pathname.endsWith("/releases/17/assets")) {
      if (method === "GET") return Response.json(assets.map(a => a.meta));
      const name = searchParams.get("name");
      assert.ok(!assets.some(a => a.meta.name === name));
      const meta = { id: assets.length + 1, name, state: "uploaded", digest: "sha256:" + hash("sha256", body) };
      assets.push({ meta, body });
      return Response.json(meta, { status: 201 });
    }
    assert.equal(method, "GET");
    assert.match(pathname, /\/releases\/assets\/\d+$/u);
    return new Response(assets[Number(pathname.split("/").at(-1)) - 1].body);
  };
  const context = { ...appleFixture(), releases, request, token: "fixture" };
  const prepare = async (options = {}) => {
    const directory = scratch(t);
    const input = { ...identity, ...options };
    const archive = await prepareNotes(directory, input, context);
    const selected = { ...input, number: archive.current.number };
    const installed = scratch(t);
    assert.ok(assets.length > 0, "Receipt must be durable before the read-only build starts");
    restoreNotes(installed, decodeReceipt(encodeReceipt(archive), selected), selected);
    verifyPackage(installed, archive.proof, selected);
    return { ...archive, current: publicationRecord(archive), page: readFileSync(join(installed, "1.6.0.html"), "utf8") };
  };
  function promote() {
    context.state.store = true;
    releases.push({ tag_name: first.tag, ...publication([{ ...first, sha: base, storeAt: "2026-01-10T00:00:00Z" }]) });
  }
  return { prepare, promote, assets, releases, commit, sha, base, git };
}

test("publication retries after a store promotion keep the uploaded page and notes", async t => {
  const { prepare, promote, sha, assets } = uploadFixture(t);
  const original = await prepare({ delta: "### New\n\n- Save tabs.\n- Restore windows." });
  assert.match(original.page, /Save tabs\.[\s\S]*Restore windows\./u);
  let offline = true;
  let release;
  const github = async (method, path, body) => {
    if (path === "/git/ref/tags/v1.6.0") return { status: 200, data: { object: { type: "commit", sha } } };
    if (method === "GET") return { status: release ? 200 : 404, data: release };
    if (offline) return { status: 503 };
    release = { id: 20, ...body };
    return { status: 201, data: release };
  };
  await assert.rejects(publish(github, original.current), /HTTP 503/u);
  promote();
  offline = false;
  for (let attempt = 0; attempt < 2; attempt++) {
    const retry = await prepare({ uploaded: true, delta: "New delta", whatsNew: "New text" });
    await publish(github, retry.current);
    assert.deepEqual(history(release), [original.current]);
    // A pre-anchor publisher compares the immutable receipt and v1 fields verbatim.
    const receipt = JSON.parse(assets[0].body);
    const marker = release.body.match(/<!-- xenon-builds:v1 (\S+) -->/u);
    const [legacy] = JSON.parse(inflateRawSync(Buffer.from(marker[1], "base64")));
    assert.equal(receipt.current.notes, legacy.notes);
    assert.equal(receipt.current.delta, legacy.delta);
    assert.equal(retry.page, original.page);
    assert.deepEqual(retry.proof, original.proof);
    assert.equal(retry.whatsNew, "Restore windows.");
  }
});

test("a receipt saved before an interrupted upload cannot bypass the first upload store check", async t => {
  const { prepare, promote, assets, base } = uploadFixture(t);
  const saved = await prepare();
  const original = assets[0].body;
  assert.deepEqual((await prepare()).proof, saved.proof);
  promote();
  const fresh = await prepare();
  assert.equal(fresh.current.sha, saved.current.sha);
  assert.equal(fresh.current.store, base);
  assert.equal(fresh.current.number, "2");
  assert.doesNotMatch(fresh.page, /Save tabs\./u);
  assert.deepEqual((await prepare()).proof, fresh.proof);
  assert.deepEqual((await prepare({ number: "2", uploaded: true })).proof, fresh.proof);
  assert.equal(assets.length, 2);
  assert.equal(assets[0].body, original);
});

test("internal receipts stay separate from formal uploads and same-version rebuilds", async t => {
  const { prepare, assets, promote, commit, base } = uploadFixture(t);
  await prepare({ variant: "internal", delta: "Internal only" });
  await assert.rejects(prepare({ uploaded: true }), /Missing archive receipt/u);
  const formal = await prepare();
  promote();
  const sha = commit(3, "Pin tabs.");
  const rebuild = await prepare({ sha, number: "2", delta: second.delta });
  assert.equal(rebuild.current.store, base);
  assert.doesNotMatch(rebuild.page, /Save tabs\./u);
  assert.match(rebuild.page, /Pin tabs\./u);
  assert.deepEqual((await prepare({ uploaded: true, sha, number: "2" })).current, rebuild.current);
  assert.deepEqual((await prepare({ uploaded: true })).current, formal.current);
  assert.equal((await prepare({ uploaded: true, variant: "internal" })).current.delta, "Internal only");
  assert.equal(assets.length, 3);
});

test("a reused upload refuses ambiguous or conflicting evidence before publication", async t => {
  const { prepare, assets, releases } = uploadFixture(t);
  await prepare();
  const retry = () => prepare({ uploaded: true });
  releases.push({ ...releases[0], id: 18 });
  await assert.rejects(retry(), /one private receipt draft/u);
  releases.pop();
  const [asset] = assets;
  assets.push(asset);
  await assert.rejects(retry(), /Ambiguous archive receipt/u);
  assets.pop();
  const receipt = JSON.parse(asset.body);
  const originalHash = receipt.proof.hashes["1.6.0.html"];
  receipt.proof.hashes["1.6.0.html"] = "0".repeat(64);
  asset.body = JSON.stringify(receipt);
  await assert.rejects(retry(), /Cannot verify archive receipt/u);
  asset.meta.digest = "sha256:" + hash("sha256", asset.body);
  await assert.rejects(retry(), /1\.6\.0\.html/u);
  receipt.proof.hashes["1.6.0.html"] = originalHash;
  receipt.current.store = first.sha;
  asset.body = JSON.stringify(receipt);
  asset.meta.digest = "sha256:" + hash("sha256", asset.body);
  await assert.rejects(retry(), /Conflicting archive receipt/u);
  receipt.current.store = null;
  receipt.identity.variant = "internal";
  asset.body = JSON.stringify(receipt);
  asset.meta.digest = "sha256:" + hash("sha256", asset.body);
  await assert.rejects(retry(), /Conflicting archive receipt/u);
});

test("only verified distribution selects a build and delayed or repeated events preserve store history", async () => {
  const { api, lookup, state } = appleFixture();
  const release = { id: 7, tag_name: first.tag, ...publication([first, second]) };
  const writes = [];
  const github = async (method, path, data) => {
    assert.equal(method, "PATCH");
    assert.equal(path, "/releases/7");
    writes.push(data);
    return { status: 200, data };
  };
  const run = options => reconcile({ api, lookup, github, releases: [release], ...options });
  await run();
  assert.equal(writes.length, 0);
  state.beta = "IN_BETA_TESTING";
  state.group = false;
  await run();
  assert.equal(writes.length, 0);
  state.group = true;
  await run({ dryRun: true });
  assert.equal(writes.length, 0);
  await run();
  assert.equal(release.prerelease, true);
  assert.ok(release.body.startsWith(first.delta));
  assert.equal(await storeBase([release], api, lookup), null);
  state.store = true;
  await assert.rejects(storeBase([release], api, lookup), /Reconcile/u);
  await assert.rejects(run({ lookup: async () => ({ results: [] }) }), /Waiting for storefront/u);
  assert.equal(writes.length, 1);
  await run();
  assert.equal(release.prerelease, false);
  assert.equal(await storeBase([release], api, lookup), first.sha);
  assert.equal(history(release)[0].storeActive, true);
  assert.ok(release.body.startsWith(first.notes));
  assert.ok(release.body.endsWith("<!-- testflight-build:2 " + second.sha + " -->"));
  state.store = false;
  state.expired = true;
  await run();
  assert.equal(history(release)[0].storeActive, false);
  assert.equal(history(release)[0].storeAt, "2026-01-10T00:00:00Z");
  assert.equal(release.prerelease, false);
  assert.ok(release.body.startsWith(first.notes));
  assert.deepEqual((await run()).changes, []);
  assert.equal(writes.length, 3);
});

test("a missed deployment retries once and verifies the served release before declaring success", async t => {
  const dir = scratch(t);
  const releases = [{ tag_name: first.tag, ...publication([first]) }];
  build(dir, { releases });
  const manifest = JSON.parse(readFileSync(join(dir, "changelog/index.json")));
  let live = { latest: null, releases: [] };
  let deployments = 0;
  const run = () => deployIfChanged(releases, async () => live, async () => { deployments++; }, async () => { live = manifest; });
  assert.equal(await run(), true);
  assert.equal(await run(), false);
  assert.equal(deployments, 1);
});

test("a normal tag starts as a prerelease and rebuilding advances only its TestFlight cursor", async () => {
  let release;
  const writes = [];
  const github = async (method, path, body) => {
    if (method === "GET") {
      if (path === "/git/ref/tags/v1.5.0") return { status: 200, data: { object: { type: "commit", sha: first.sha } } };
      if (path === "/compare/" + first.sha + "..." + second.sha) return { status: 200, data: { status: "ahead" } };
      assert.equal(path, "/releases/tags/v1.5.0");
      return { status: release ? 200 : 404, data: release };
    }
    writes.push([method, path]);
    release = { id: 8, ...release, ...body };
    return { status: method === "POST" ? 201 : 200, data: release };
  };
  await publish(github, first);
  assert.equal(release.prerelease, true);
  assert.equal(release.tag_name, first.tag);
  Object.assign(release, publication([{ ...first, publicAt: "2026-01-01T00:00:00Z", active: true }]));
  await publish(github, second, first.sha);
  await publish(github, second, first.sha);
  await assert.rejects(publish(github, { ...second, notes: first.notes }, first.sha), /Conflicting published archive/u);
  assert.deepEqual(writes, [["POST", "/releases"], ["PATCH", "/releases/8"]]);
  assert.ok(release.body.startsWith(first.delta));
  assert.deepEqual(history(release).map(b => b.sha), [first.sha, second.sha]);
});

test("backfill previews verified legacy uploads, flags ambiguous ones and applies only once", async t => {
  const dir = scratch(t);
  const cwd = process.cwd();
  t.after(() => process.chdir(cwd));
  process.chdir(dir);
  const git = (...args) => execFileSync("git", args, { encoding: "utf8" }).trim();
  git("init", "-q");
  git("-c", "user.name=Fixture", "-c", "user.email=fixture@example.com", "-c", "commit.gpgSign=false",
    "commit", "--allow-empty", "-qm", "Release");
  const sha = git("rev-parse", "HEAD");
  const release = { tag_name: first.tag, id: 9, body: first.delta, prerelease: false };
  const { api, state, lookup } = appleFixture();
  const writes = [];
  const github = async (method, path, body) => {
    if (path === "/git/ref/tags/v1.5.0") return { status: 200, data: { object: { type: "commit", sha } } };
    if (method === "GET") return { status: 200, data: release };
    writes.push(body);
    return { status: 200, data: body };
  };
  const run = dryRun => reconcile({ releases: [release], api, lookup, github, dryRun, evidence: [] });
  state.file = sha + "-internal.ipa";
  assert.equal((await run(false)).uncertain.length, 1);
  state.file = sha + ".ipa";
  const plan = await run(true);
  assert.equal(plan.changes[0].builds[0].sha, sha);
  assert.equal(writes.length, 0);
  await run(false);
  assert.equal(release.prerelease, true);
  assert.ok(release.body.startsWith(first.delta));
  await run(false);
  assert.equal(writes.length, 1);
});

async function observeAll(releases, state, now = "2026-01-01T00:00:00Z") {
  const versions = releases.map(r => r.tag_name.slice(1));
  const apple = appleFixture(versions[0], versions);
  Object.assign(apple.state, state);
  const github = async (method, path, data) => ({ status: 200, data });
  const result = await reconcile({ ...apple, github, releases, now });
  assert.deepEqual(result.uncertain, []);
}

async function observe(builds, state) {
  const release = { id: 17, tag_name: builds[0].tag, ...publication(builds) };
  await observeAll([release], state);
  return release;
}

test("a fix stays available as its first public build until the live build lacks it", async t => {
  const { commit, base, sha: fix, git } = uploadFixture(t);
  const quiet = commit(6, "Refresh caches.", { skip: "Nobody can see it." });
  const pins = commit(3, "Pin tabs.");
  const mutes = commit(4, "Mute tabs.");
  const groups = commit(5, "Group tabs.");
  git("update-ref", "refs/remotes/origin/main", groups);
  // Newest first, as GitHub lists them.
  const releases = [];
  const ship = async (version, date, builds) => {
    const tag = "v" + version;
    git("tag", tag, builds[0][1]);
    const records = builds.map(([number, sha, ...lines]) => ({ tag, version, number, sha, store: null,
      ...buildNotes({ sha, tag, store: null, delta: "### New\n\n- " + lines.join("\n- "), releases }) }));
    releases.unshift({ id: releases.length + 1, tag_name: tag, ...publication(records) });
    await observeAll(releases, { beta: "IN_BETA_TESTING", betaNumber: records.at(-1).number }, date);
  };
  const change = commit => fixEvidence(releases).changes.find(c => c.commit === commit);
  const available = commit => change(commit).builds.filter(b => b.available)
    .map(b => [b.channel, b.version, b.number, b.publishedAt, b.anchors.length, b.hostedAnchors.length]);

  // This version predates note anchors, so its text does not match a marked range.
  await ship("1.5.0", "2026-01-01T00:00:00Z", [["1", base, "Save your tabs."]]);
  assert.deepEqual(available(quiet), [], "no public build has the change yet");
  // One reviewed import can date several versions alike. The older one still shipped first.
  await ship("1.6.0", "2026-01-01T00:00:00Z", [["2", fix, "Restore windows."],
    ["3", pins, "Restore windows.", "Pin tabs."], ["4", mutes, "Restore windows.", "Pin tabs.", "Mute tabs."]]);
  const legacy = [["testflight", "1.5.0", "1", "2026-01-01T00:00:00Z", 0, 0]];
  const shipped = [["testflight", "1.6.0", "4", "2026-01-01T00:00:00Z", 1, 1]];
  const unnoted = [["testflight", "1.6.0", "4", "2026-01-01T00:00:00Z", 0, 0]];
  assert.deepEqual(available(fix), shipped);
  assert.deepEqual(available(quiet), unnoted, "a change that skipped its note ships like any other");
  assert.deepEqual([change(fix), change(quiet)].map(c => [c.fragment, c.state]),
    [["XEN-2.json", "present"], ["XEN-6.json", "skipped"]]);
  assert.deepEqual(available(groups), []);

  await ship("1.7.0", "2026-01-03T00:00:00Z", [["5", groups, "Group tabs."]]);
  assert.deepEqual(available(fix), shipped, "a newer version keeps the build that first shipped the fix");
  assert.deepEqual(available(quiet), unnoted);
  assert.deepEqual(available(groups), [["testflight", "1.7.0", "5", "2026-01-03T00:00:00Z", 1, 1]]);
  assert.deepEqual(available(base), legacy);

  await ship("1.8.0", "2026-01-04T00:00:00Z", [["6", base, "Save your tabs."]]);
  assert.deepEqual(available(fix), [], "the live build was rolled back past the fix");
  assert.deepEqual(available(quiet), []);
  assert.deepEqual(available(base), legacy);

  git("rm", "-q", "changelog.d/XEN-6.json");
  git("update-ref", "refs/remotes/origin/main", commit(7, "Hide tabs."));
  assert.equal(change(quiet).state, "removed", "a withdrawn change proves nothing, noted or not");
});

test("a rebuilt archive binds the same fix to each verified channel and withdraws reverted evidence", async t => {
  const { prepare, commit, base, sha, git } = uploadFixture(t);
  git("tag", "v1.5.0", base);
  const delta = "### New\n\n- Restore windows.";
  const original = await prepare({ delta });
  const anchor = original.page.match(/<li id="(note-[a-f0-9]{32})">Restore windows\./u)?.[1];
  assert.ok(anchor, "installed fix lacks a stable anchor");
  const next = commit(3, "Pin tabs.");
  const rebuild = await prepare({ number: "2", sha: next, delta: delta + "\n- Pin tabs." });
  assert.ok(rebuild.page.includes(anchor));
  const release = builds => ({ tag_name: original.current.tag, ...publication(builds) });
  const [active] = history(await observe([original.current], { beta: "IN_BETA_TESTING" }));
  const evidence = builds => fixEvidence([release(builds)]).changes.find(c => c.commit === sha);
  git("update-ref", "refs/remotes/origin/main", next);
  const pending = evidence([original.current]);
  assert.equal(pending.pr, 2);
  assert.equal(pending.state, "present");
  assert.deepEqual(pending.anchors, [anchor]);
  assert.equal(pending.builds.some(b => b.available), false);
  const beta = evidence([active, rebuild.current]);
  assert.deepEqual(fixEvidence([release([active])]).changes.find(c => c.commit === base).builds
    .map(b => [b.channel, b.available, b.anchors.length]), [["testflight", true, 0], ["store", false, 1]],
  "a build holds an earlier change its own notes leave out");
  assert.deepEqual(evidence([{ ...active, sha: base }]).builds, [], "a copied note cannot precede its fix");
  assert.deepEqual(evidence([{ ...active, delta }]).builds.filter(b => b.available).map(b => b.anchors), [[]],
    "unmarked notes prove no anchor");
  assert.deepEqual(beta.builds.filter(b => b.available), [
    { channel: "testflight", version: "1.6.0", number: "1", sha, publishedAt: active.publicAt,
      available: true, anchors: pending.anchors, hostedAnchors: pending.anchors },
  ]);
  const promoted = history(await observe([active, rebuild.current], { store: true, storeNumber: "2" }));
  const shipped = evidence(promoted);
  assert.deepEqual(shipped.builds.filter(b => b.available), [
    { channel: "store", version: "1.6.0", number: "2", sha: next, publishedAt: promoted[1].storeAt,
      available: true, anchors: pending.anchors, hostedAnchors: pending.anchors },
  ]);
  assert.ok(shipped.builds.some(b => b.number === "1" && b.channel === "testflight" && !b.available));
  assert.deepEqual(fixEvidence([{ ...release(promoted), draft: true }]).changes.find(c => c.commit === sha).builds, []);
  git("rm", "-q", "changelog.d/XEN-2.json");
  git("update-ref", "refs/remotes/origin/main", commit(4, "Restore windows."));
  const removed = evidence(promoted);
  assert.equal(removed.state, "removed");
  assert.ok(!removed.builds.some(b => b.available));
});

test("long cumulative notes round-trip across rebuilds within the release body limit", () => {
  const builds = [];
  const lines = ["### Fixed"];
  for (let i = 0; i < 320; i++) {
    const id = hash("sha256", String(i)).slice(0, 32);
    lines.push("- A fix for saving bookmarks and restoring tabs after closing the browser on a phone. <!-- note-" + id + " -->");
    if (i >= 300) builds.push({ ...first, number: String(i), notes: lines.join("\n"), delta: lines.at(-1) });
  }
  const release = publication(builds);
  assert.deepEqual(history(release), builds);
  assert.ok(release.body.startsWith("- A fix for saving bookmarks and restoring tabs after closing the browser on a phone.\n"));
});

test("reviewed backfill only annotates exact historical channel notes and never guesses from equal text", async t => {
  const { sha, base, git } = uploadFixture(t);
  git("tag", "v1.4.0", base);
  const { api, lookup, state } = appleFixture();
  state.beta = "IN_BETA_TESTING";
  const legacy = { ...first, sha, store: null, delta: "### New\n\n- Restore windows.",
    notes: "### New\n\n- Restore windows.\n- Save tabs." };
  const release = { tag_name: first.tag, id: 9, ...publication([legacy]) };
  const github = async (method, path, data) => ({ status: 200, data });
  const run = () => reconcile({ api, lookup, github, releases: [release], evidence: [] });
  await run();
  const [record] = history(release);
  assert.match(record.delta, /Restore windows\. <!-- note-[a-f0-9]{32} -->/u);
  assert.equal(record.notes, legacy.notes, "a reordered manual list is not provenance");
  assert.deepEqual((await run()).changes, []);
  await publish(async () => ({ status: 200, data: release }), legacy);
});

test("CRLF at the final annotated bullet survives publication", async t => {
  const { prepare } = uploadFixture(t);
  const { current } = await prepare({ delta: "### New\n\n- Save tabs.\n- Restore windows.\r\n" });
  assert.match(current.delta, / -->\r\n$/u);
  assert.deepEqual(history(publication([current])), [current]);
});

test("superseded malformed fragments remain ambiguous without blocking a corrected archive", async t => {
  const { prepare, git, commit } = uploadFixture(t);
  writeFileSync("changelog.d/XEN-3.json", "{");
  const invalid = commit(4, "Add windows.");
  await assert.rejects(prepare({ sha: invalid }), /XEN-3.json/u);
  const sha = commit(3, "Correct windows.");
  git("update-ref", "refs/remotes/origin/main", sha);
  assert.match((await prepare({ sha })).page, /Correct windows\./u);
  const changes = fixEvidence([]).changes.filter(c => c.commit === invalid);
  assert.deepEqual(changes.map(c => c.state).sort(), ["ambiguous", "present"]);
  assert.deepEqual(changes.find(c => c.state === "ambiguous").anchors, []);
});

test("a newer public beta can be available without a target on the Store-first page", async t => {
  const { prepare, commit, git } = uploadFixture(t);
  const delta = "### New\n\n- Save tabs.\n- Restore windows.";
  const original = await prepare({ delta });
  const sha = commit(3, "Pin tabs.");
  const rebuild = await prepare({ number: "2", sha, delta: delta + "\n- Pin tabs." });
  git("update-ref", "refs/remotes/origin/main", sha);
  const release = await observe([original.current, rebuild.current], { store: true, beta: "IN_BETA_TESTING", betaNumber: "2" });
  const fix = fixEvidence([release]).changes.find(c => c.commit === sha);
  const available = fix.builds.filter(b => b.available);
  assert.deepEqual(available.map(b => b.channel), ["testflight"]);
  assert.deepEqual(available[0].hostedAnchors, []);
});

test("a partial Store transition with two live selections suppresses availability", async t => {
  const { prepare, sha, git } = uploadFixture(t);
  git("update-ref", "refs/remotes/origin/main", sha);
  const { current } = await prepare();
  const older = await observe([current], { store: true });
  const newer = await observe([{ ...current, tag: "v1.7.0", version: "1.7.0" }], { store: true });
  const available = releases => fixEvidence(releases).changes.find(c => c.commit === sha).builds.filter(b => b.available);
  assert.equal(available([older]).length, 1);
  assert.deepEqual(available([newer, older]), []);
  // An older reconciler records a new Store date but cannot retire the prior live flag.
  const rolledBack = { ...newer, ...publication([{ ...current, tag: "v1.7.0", version: "1.7.0",
    storeAt: "2026-02-01T00:00:00Z" }]) };
  assert.equal(fixEvidence([rolledBack, older]).consistent, false);
  assert.deepEqual(available([rolledBack, older]), []);
});
