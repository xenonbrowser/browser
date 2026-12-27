import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { hash } from "node:crypto";
import { cpSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { inflateRawSync } from "node:zlib";
import { reportProduct, reserveBuild, verifyReservation, workflowBuild } from "./lib/pipeline-build.mjs";
import { checkObservations, highlightSetting, inspect, releaseFeatures, withHighlights } from "./lib/features.mjs";
import * as archiveTools from "./archive-notes.mjs";
import { deployIfChanged, fixEvidence, reconcile, storeBase, publish } from "./distribution.mjs";
import { history, observation, publication, unpack } from "../site/distribution.mjs";
import { build } from "../site/build.mjs";
import { buildNotes } from "./release-notes.mjs";
import { selectInternalBuild } from "./testflight-internal.mjs";
import { makeTempRepo, gitEnv, standInEnv } from "./test-helpers.mjs";

const { decodeReceipt, encodeReceipt, packageNotes, prepareNotes, previousRelease, publicationRecord, restoreNotes, verifyPackage } = archiveTools;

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
        return { data: (state.trains?.[searchParams.get("filter[preReleaseVersion.version]")] ??
          ["1", "2", "3", "4", "5", "6"]).map(number => row(buildId(number),
          { version: number, processingState: "VALID", expired: number === "1" && state.expired })) };
      case `/v1/builds/${buildId(state.betaNumber)}/buildBetaDetail`:
        return { data: row("d", { externalBuildState: state.beta }) };
      case "/v1/builds/build-2/buildBetaDetail":
      case "/v1/builds/build-3/buildBetaDetail":
      case "/v1/builds/build-4/buildBetaDetail":
        return { data: row("d", { externalBuildState: "EXPIRED" }) };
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
  const repo = makeTempRepo(t);
  process.chdir(repo.dir);
  t.after(() => process.chdir(cwd));
  const commit = (id, summary, note = { entries: [{ category: "Added", summary }] }) =>
    repo.commit(summary + " (#" + id + ")", { ["changelog.d/XEN-" + id + ".json"]: JSON.stringify(note) });
  repo.commit("Empty release registry", { "Config/Features.json": "[]", "Config/FeatureReleases.json": "[]" });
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
      const draft = { id: 17 + releases.length, ...JSON.parse(body) };
      assert.equal(draft.draft, true);
      releases.push(draft);
      return Response.json(draft, { status: 201 });
    }
    const draft = releases.find(row => pathname.endsWith("/releases/" + row.id + "/assets"));
    if (draft) {
      if (method === "GET") return Response.json(assets.filter(a => a.draft === draft.id).map(a => a.meta));
      const name = searchParams.get("name");
      assert.ok(!assets.some(a => a.meta.name === name));
      const meta = { id: assets.length + 1, name, state: "uploaded", digest: "sha256:" + hash("sha256", body) };
      assets.push({ draft: draft.id, meta, body });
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
    const record = input.variant ? null : publicationRecord(archive);
    const current = record && !record.pending ? record : unpack([structuredClone(archive.current)])[0];
    return { ...archive, record, current, page: readFileSync(join(installed, input.version + ".html"), "utf8") };
  };
  function promote() {
    context.state.store = true;
    releases.push({ tag_name: first.tag, ...publication([{ ...first, sha: base, storeAt: "2026-01-10T00:00:00Z" }]) });
  }
  const gates = (features, decisions, extra) => repo.commit("Review gates", {
    "Config/Features.json": JSON.stringify(features), "Config/FeatureReleases.json": JSON.stringify(decisions), ...extra,
  });
  return { prepare, promote, assets, releases, commit, sha, base, git: repo.git, gates, context };
}

function gatedUpload(t, review = "1.6.0") {
  const fixture = uploadFixture(t);
  const importer = { id: "IMPORT", kind: "inseparable-multi-pr", owner: "XEN-11", activation: "XEN-12",
    reason: "Reader unfinished", prerequisites: ["XEN-13"], files: ["Template.txt"],
    proof: [{ path: "Xenon", contains: "open-document" }] };
  const index = { ...importer, id: "INDEX", owner: "XEN-21", activation: "XEN-22", prerequisites: ["XEN-23"],
    reason: "Index unfinished", files: [], proof: [{ path: "Xenon", contains: "index-document" }] };
  const exclude = id => ({ id, decision: "exclude", review, completed: [] });
  const change = fixture.gates;
  const pending = change([importer, index], [exclude("IMPORT"), exclude("INDEX")]);
  const active = { ...importer, resolution: { outcome: "activated", approval: "Owner on XEN-12", evidence: "Opened PDF" } };
  const include = { ...exclude("IMPORT"), decision: "include", completed: ["XEN-13"], approval: active.resolution.approval };
  const later = { ...exclude("INDEX"), review: "1.7.0", deferral: {
    activation: "XEN-22", approval: "Owner on XEN-22", reason: "Index still incomplete", review: "1.7.0", completed: [],
  } };
  const graduate = () => change([active, index], [include, later], {
    "changelog.d/XEN-12.json": JSON.stringify({ entries: [{ category: "Added", summary: "Import documents." }] }),
    "Config/Info.plist": "<dict/>",
    "Config/DevFeatures.xcconfig": "// Generated by pnpm xcodegen generate from Config/Features.json\nXENON_PENDING_CONDITIONS = XENON_FEATURE_INDEX\nXENON_EXCLUDED_FILES =\nSWIFT_ACTIVE_COMPILATION_CONDITIONS = $(inherited) $(XENON_PENDING_CONDITIONS)\n",
    "XenonApp/main.swift": "#if XENON_FEATURE_INDEX\nindex()\n#endif",
  });
  const build = (sha, options) => fixture.prepare({ sha, delta: "### New\n\n- Save tabs.\n- Restore windows.\n- Import documents.\n",
    whatsNew: "New\n- Restore windows.\n- Import documents.", ...options });
  return { ...fixture, build, pending, graduate, active, index, include, later, change, exclude, importer };
}

test("TestFlight refuses an enrolled build without its frozen reservation before saving notes", async t => {
  const { pending, prepare, assets } = gatedUpload(t);
  await assert.rejects(prepare({ sha: pending, enrolled: true }), /Missing Pipeline reservation/u);
  assert.equal(assets.length, 0);
});

test("TestFlight selects only the frozen audience and refuses a stale or wider flag set", t => {
  const { importer, index, pending, change, exclude } = gatedUpload(t);
  const features = [importer, index];
  const complete = change(features, features.map(f => ({ ...exclude(f.id), completed: f.prerequisites })));
  const resolve = (variant, included, overrides, sha = pending) => releaseFeatures(sha, { sha, version: "1.6.0", variant }, undefined, {
    revision: 3, declared: ["import", "index"], included, flags: [
      { id: "import", availability: "distribution", included: true, hold: null },
      { id: "index", availability: "internal", included: Boolean(variant), hold: null },
    ], ...overrides,
  }).map(row => row.decision.decision);
  // The flag decides, whether its tickets are open or done.
  const dev = { flags: ["import", "index"].map(id => ({ id, availability: "dev", included: false, hold: null })) };
  for (const sha of [pending, complete]) {
    assert.deepEqual(resolve("", ["import"], {}, sha), ["include", "exclude"]);
    assert.deepEqual(resolve("", [], dev, sha), ["exclude", "exclude"]);
  }
  assert.deepEqual(resolve("internal", ["import", "index"]), ["include", "include"]);
  assert.throws(() => resolve("", ["import", "index"]), /INDEX.*audience/u);
  assert.throws(() => resolve("internal", ["import"]), /INDEX.*audience/u);
  assert.throws(() => resolve("", ["import"], { declared: ["import"] }), /declarations/u);
});

function pipelineFixture(t, variant = "", completed = [], files = {}, page) {
  const fixture = gatedUpload(t);
  const { importer, index, change, exclude } = fixture;
  if (page) {
    importer.highlights = [page];
    importer.proof.push({ path: "Xenon", contains: "Save a page", highlight: page.id });
  }
  const features = [importer, index];
  const manifest = { version: 1, features: features.map(({ id, reason, owner, activation, prerequisites }) => ({
    id: id.toLowerCase(), name: id === "IMPORT" ? "Import" : "Index", rationale: reason, owner,
    activationTicket: activation, prerequisites,
  })) };
  const decisions = features.map(f => ({ ...exclude(f.id), completed: f.prerequisites.filter(key => completed.includes(key)) }));
  const sha = change(features, decisions, { ...files, ".github/feature-flags.json": JSON.stringify(manifest) });
  const identity = { sha, bundleId: "dev.kil.xenon", platform: "IOS", version: "1.6.0", tag: "v1.6.0", number: "7", variant };
  const origin = "https://pipeline.example";
  const env = { GITHUB_SHA: sha, GITHUB_RUN_ID: "9", GITHUB_REPOSITORY_ID: "33", GITHUB_REF: "refs/heads/main",
    GITHUB_REPOSITORY: "xenonbrowser/browser", PIPELINE_BUILDS: JSON.stringify({ origin, audience: "builds", appId: "42" }),
    ACTIONS_ID_TOKEN_REQUEST_URL: "https://actions.example/token?api-version=1", ACTIONS_ID_TOKEN_REQUEST_TOKEN: "job" };
  const build = { repository: env.GITHUB_REPOSITORY, appId: "42", bundleId: identity.bundleId, platform: "IOS",
    dispatchSha: sha, sha, revision: 3, variant: variant ? "internalOnly" : "distribution",
    declared: ["import", "index"], included: [] };
  const state = { calls: [], build, flags: build.declared.map(id => ({ id, availability: "dev", hold: null,
    state: "development", included: false, reason: "In development" })) };
  const request = async (url, { method, headers, body, redirect, signal }) => {
    assert.equal(redirect, "error");
    assert.ok(signal instanceof AbortSignal);
    if (String(url) === "https://actions.example/token?api-version=1&audience=builds" && headers.authorization === "Bearer job") {
      return Response.json({ value: "workflow" });
    }
    if (headers.authorization !== "Bearer workflow") return new Response(null, { status: 401 });
    const path = url.slice((origin + "/api/builds/v1/").length);
    state.calls.push(path);
    if (state.status) return new Response(null, { status: state.status });
    if (method === "GET" && path === "snapshot") return state.saved ? Response.json(state.saved) : new Response(null, { status: 404 });
    if (method === "GET" && path === "notes") return new Response(null, { status: 404 });
    if (method === "GET" && path === "preview?sha=" + sha) return Response.json({ build: { ...build, flags: state.flags, blocked: [] } });
    const input = JSON.parse(body);
    if (method === "POST" && path === "reserve") {
      if (input.number === state.abandoned) {
        return Response.json({ error: "Use a new, higher build number for this app and version" }, { status: 409 });
      }
      assert.deepEqual(input, { ...build, version: identity.version, number: "7", approvedNotes: hash("sha256", JSON.stringify([sha, sha, "v1.6.0", variant, ""])) });
      const snapshot = { ...input, runId: "9", repositoryId: "33", id: "saved", flags: state.flags,
        workflow: variant ? "testflight-internal.yml" : "release.yml", reservedAt: "2026-01-01T00:00:00Z" };
      state.saved = { snapshot, receipt: null };
    } else if (method === "POST" && path === "receipt" && input.snapshotId === state.saved.snapshot.id) {
      if (state.saved.receipt && state.saved.receipt.archiveSha256 !== input.archiveSha256) return new Response(null, { status: 409 });
      state.saved.receipt = { ...input, verifiedAt: "2026-01-01T00:01:00Z" };
    } else throw new Error("Unexpected Pipeline request " + path);
    return Response.json(state.saved);
  };
  return { ...fixture, identity, env, state, client: () => workflowBuild(env, request) };
}

test("Pipeline dispatch binds reviewed intent and rejects stale source, missing proof and unauthorized builds", async t => {
  const { env, state, client, identity, pending } = pipelineFixture(t);
  const reserve = overrides => reserveBuild(client(), { ...identity, ...overrides });
  assert.equal(selectInternalBuild().sha, identity.sha);
  assert.equal(await client().api("notes"), null, "an app without an Apple observer has no edition");
  env.BUILD_INTENT = JSON.stringify({ ...state.build, version: identity.version });
  await assert.rejects(reserve({ sha: pending }), /stale Pipeline declarations/u);
  await assert.rejects(reserveBuild(client(), identity, { uploaded: true }), /original Pipeline run/u);
  for (const status of [403, 503]) {
    state.status = status;
    await assert.rejects(reserve(), new RegExp("HTTP " + status));
  }
  delete state.status;
  const frozen = await reserve();
  assert.equal(frozen.snapshot.number, "7");
  assert.ok(!state.calls.some(path => path.startsWith("preview")));
  env.BUILD_INTENT = JSON.stringify({ ...state.build, revision: 4, version: identity.version });
  await assert.rejects(reserve(), /dispatch mismatch: revision/u);
  delete env.PIPELINE_BUILDS;
  assert.throws(client, /Incomplete Pipeline enrollment/u);
});

test("a new Pipeline run advances past an abandoned number and keeps its own number on retry", async t => {
  const { client, state, identity } = pipelineFixture(t);
  state.abandoned = "6";
  const reserve = () => reserveBuild(client(), { ...identity, number: "6" });
  const result = await reserve();
  assert.equal(result.snapshot.number, "7");
  assert.deepEqual(await reserve(), result);
});

test("internal builds compare the last proven set, freeze a material change and never refresh a retry", async t => {
  const { client, state, identity } = pipelineFixture(t, "internal");
  const reserve = (included, readiness = { ready: true, state: "VALID" }) =>
    reserveBuild(client(), identity, { previous: async () => ({ included, readiness }) });
  for (const state of ["PROCESSING", "MISSING", "EXPIRED"]) {
    await assert.rejects(reserve([], { ready: false, state }), new RegExp("Recover.*" + state));
  }
  assert.equal(await reserve([]), null);
  state.build.included = ["index"];
  Object.assign(state.flags[1], { availability: "internal", included: true });
  const frozen = await reserve([]);
  assert.equal(frozen.snapshot.variant, "internalOnly");
  assert.deepEqual(frozen.snapshot.included, ["index"]);
  state.build.revision++;
  state.build.included = [];
  state.calls.length = 0;
  assert.deepEqual(await reserveBuild(client(), identity), frozen);
  assert.deepEqual(state.calls, ["snapshot"]);
  await assert.rejects(reserveBuild(client(), identity, { base: "b".repeat(40) }), /approvedNotes/u);
  await assert.rejects(reserveBuild(client(), { ...identity, number: "8" }), /number changed/u);
  state.saved.snapshot.number = "9";
  await assert.rejects(verifyReservation(client(), frozen.snapshot), /reservation mismatch/u);
});

test("retirement preserves the confirmed highlight even after its flag leaves the snapshot", t => {
  const { importer, index, change, exclude, active, include } = gatedUpload(t);
  const page = { id: "offline", approval: "Owner approved the offline page" };
  const feature = { ...importer, highlights: [page],
    proof: [...importer.proof, { path: "Xenon", contains: "Save a page", highlight: page.id }] };
  change([feature, index], [exclude("IMPORT"), exclude("INDEX")]);
  const retired = { ...feature, resolution: active.resolution,
    highlights: [{ ...page, distribution: { version: "1.6.0", number: "7" } }] };
  const sha = change([retired, index], [include, exclude("INDEX")]);
  const snapshot = { version: "1.7.0", number: "1", variant: "distribution", included: [], declared: ["index"],
    flags: [{ id: "index", availability: "dev", included: false }] };
  const rows = releaseFeatures(sha, { sha, version: snapshot.version, variant: "" }, undefined, snapshot);
  assert.equal(highlightSetting(withHighlights(rows, snapshot)), "distribution:import:offline:1.6.0:7");
});

test("an enabled feature cannot carry an unapproved preview in its signed product", t => {
  const directory = scratch(t);
  const feature = { id: "READER", files: ["Example.txt"], highlights: [{ id: "offline", files: ["Example.txt"] }], proof: [
    { path: "Xenon", contains: "read-document" },
    { path: "Xenon", contains: "Practice saving offline", highlight: "offline" },
  ] };
  const verify = () => checkObservations([{ feature, decision: { decision: "include" } }], inspect(directory, [feature]));
  const binary = join(directory, "Xenon");
  writeFileSync(binary, "read-document Practice saving offline");
  assert.throws(verify, /Practice saving offline/u);
  writeFileSync(binary, "read-document");
  verify();
  writeFileSync(join(directory, "Example.txt"), "unapproved artwork");
  assert.throws(verify, /Example.txt/u);
});

test("internal product evidence requires the internal-only export and every selected dependency", async t => {
  const { client, state, identity, importer } = pipelineFixture(t, "internal", ["XEN-13"]);
  const snapshot = { ...state.build, version: identity.version, number: identity.number, id: "saved", included: ["import"],
    flags: state.flags.map(row => row.id === "import" ? { ...row, availability: "internal", included: true } : row) };
  state.saved = { snapshot, receipt: null };
  const features = releaseFeatures(identity.sha, identity, undefined, snapshot);
  features[0].feature.proof.push({ path: "Xenon", contains: "libImporter" });
  const directory = scratch(t);
  writeFileSync(join(directory, importer.files[0]), "document");
  writeFileSync(join(directory, "Xenon"), importer.proof[0].contains);
  const report = internal => reportProduct(client(), { snapshot, features, identity },
    inspect(directory, features.map(row => row.feature)), { method: "app-store-connect", destination: "export",
      manageAppVersionAndBuildNumber: false, testFlightInternalTestingOnly: internal }, directory);
  await assert.rejects(report(true), /libImporter/u);
  writeFileSync(join(directory, "Xenon"), "open-document libImporter");
  await assert.rejects(report(false), /export options/u);
  const product = await report(true);
  assert.equal(product.exportMethod, "app-store-connect-internal");
  assert.deepEqual(product.included, ["import"]);
});

test("Pipeline binds the inspected archive and export to the original private upload proof", async t => {
  const { state, client, identity, prepare, context, assets } = pipelineFixture(t);
  const reservation = await reserveBuild(client(), identity);
  const input = { ...identity, enrolled: true, reservation };
  await prepare(input);
  const archive = JSON.parse(assets[0].body);
  const directory = scratch(t);
  writeFileSync(join(directory, "Xenon"), "browse");
  const options = { method: "app-store-connect", destination: "export", manageAppVersionAndBuildNumber: false };
  const observe = () => inspect(directory, archive.features.map(row => row.feature));
  const report = extra => reportProduct(client(), archive, observe(), { ...options, ...extra }, directory);
  await assert.rejects(report({ testFlightInternalTestingOnly: true }), /export options/u);
  writeFileSync(join(directory, "Template.txt"), "leaked");
  await assert.rejects(report(), /Template.txt/u);
  rmSync(join(directory, "Template.txt"));
  const receipt = await report();
  assert.deepEqual(receipt.included, []);
  assert.equal(receipt.exportMethod, "app-store-connect");
  assert.match(receipt.archiveSha256, /^[0-9a-f]{64}$/u);
  await archiveTools.saveProducts(archive, { inputs: archive.proof.inputs, observed: observe(), receipt }, context);
  const retry = await reserveBuild(client(), identity, { uploaded: true });
  assert.equal((await prepare({ ...input, reservation: retry, uploaded: true })).proof.products.receipt.snapshotId, "saved");
  writeFileSync(join(directory, "Xenon"), "other bytes");
  await assert.rejects(report(), /HTTP 409/u);
  state.saved.receipt = null;
  await assert.rejects(reserveBuild(client(), identity, { uploaded: true }), /Missing original Pipeline product/u);
});

test("TestFlight refuses stale activation before reserving a build", async t => {
  const { pending, graduate, build, assets, index, include, later, change } = gatedUpload(t);
  const sha = graduate();
  await assert.rejects(build(pending), /IMPORT.*XEN-12.*selected/u);
  await assert.rejects(build(sha, { delta: first.delta }), /XEN-12.*notes/u);
  await assert.rejects(build(sha, { whatsNew: "Maintenance" }), /XEN-12.*What to Test/u);
  const missing = change([index], [include, later]);
  await assert.rejects(build(missing), /IMPORT/u);
  assert.equal(assets.length, 0);
});

function checkTestFlightPaths(sha, verify) {
  for (const version of ["1.9.2", "1.10.0", "2.0.0"]) {
    for (const variant of ["internal", ""]) verify(releaseFeatures(sha, { sha, version, variant }));
  }
}

test("TestFlight keeps unfinished work excluded across versions on both paths", t => {
  const { pending } = gatedUpload(t, "1.10.0");
  checkTestFlightPaths(pending, rows => assert.deepEqual(rows.map(row => row.decision.decision), ["exclude", "exclude"]));
});

test("TestFlight blocks completed work until the owner decides and reports the decision", async t => {
  const { importer, index, change, build, exclude, assets, context } = gatedUpload(t, "1.10.0");
  const done = { ...exclude("IMPORT"), completed: importer.prerequisites };
  const sha = change([importer, index], [done, exclude("INDEX")]);
  context.summary = join(scratch(t), "summary");
  await assert.rejects(build(sha), /IMPORT.*XEN-12.*owner decision/u);
  assert.equal(assets.length, 0);
  assert.match(readFileSync(context.summary, "utf8"), /BLOCKED.*IMPORT.*owner decision/u);
  const hold = { activation: importer.activation, approval: "Owner on XEN-12", reason: "Wait for migration" };
  const held = change([importer, index], [{ ...done, hold }, exclude("INDEX")]);
  await build(held, { variant: "internal", delta: first.delta, whatsNew: "Maintenance" });
  const report = readFileSync(context.summary, "utf8");
  assert.match(report, /IMPORT.*exclude.*Owner on XEN-12.*Wait for migration/u);
  assert.match(report, /INDEX.*pending.*XEN-23/u);
});

function syncHistory(t, fixture = uploadFixture(t)) {
  const { gates, git } = fixture;
  const old = { id: "SYNC", kind: "inseparable-multi-pr", owner: "XEN-770", activation: "XEN-767",
    reason: "Accounts need Sync", prerequisites: ["XEN-89", "XEN-765"], files: [],
    proof: [{ path: "Xenon", contains: "sync-account" }] };
  const legacy = { id: old.id, decision: "exclude", review: "1.10.0", completed: ["XEN-765"] };
  const commit = (feature, decision, files) => gates([feature], [decision], files);
  const original = commit(old, legacy);
  const sync = { ...old, prerequisites: [...old.prerequisites, "XEN-781"] };
  const held = { id: old.id, decision: "exclude", completed: legacy.completed,
    hold: { activation: old.activation, approval: "Owner on XEN-767", reason: "Keep Accounts out", excludeNextAfter: "1.9.1" } };
  return { commit, original, sync, held, git };
}

test("Sync hold survives prerequisite completion and every version on both TestFlight paths", t => {
  const { commit, original, sync, held } = syncHistory(t);
  const migrated = commit(sync, held);
  const done = { ...held, completed: sync.prerequisites };
  const complete = commit(sync, done);
  for (const [sha, expected] of [[migrated, held], [complete, done]]) {
    checkTestFlightPaths(sha, ([row]) => assert.deepEqual(row.decision, expected));
  }
  for (const variant of ["internal", ""]) {
    assert.throws(() => releaseFeatures(complete, { sha: complete, version: "2.0.0", variant }, undefined, {
      declared: ["sync"], included: ["sync"], flags: [{ id: "sync", availability: "distribution", included: true }],
    }), /SYNC.*owner hold/u);
  }
  assert.throws(() => releaseFeatures(complete, { sha: original, version: "2.0.0", variant: "" }), /SYNC.*selected/u);
});

test("Sync migration preserves the hold, prerequisite history and later activation boundary", t => {
  const { commit, original, sync, held, git } = syncHistory(t);
  const check = (sha, version = "2.0.0") => releaseFeatures(sha, { sha, version, variant: "internal" });
  for (const prerequisites of [["XEN-765", "XEN-781"], [...sync.prerequisites, "XEN-999"]]) {
    git("switch", "--detach", original);
    assert.throws(() => check(commit({ ...sync, prerequisites }, held)), /history/u);
  }
  git("switch", "--detach", original);
  const migrated = commit(sync, held);
  const active = { ...sync, resolution: { outcome: "activated", approval: "Fresh owner approval", evidence: "Sync verified" } };
  const include = { id: sync.id, decision: "include", completed: sync.prerequisites, review: "2.0.0",
    approval: active.resolution.approval };
  const attempt = (feature, decision) => {
    git("switch", "--detach", migrated);
    return commit(feature, decision);
  };
  assert.throws(() => check(attempt(sync, { ...held, hold: undefined })), /hold/u);
  git("tag", "v1.10.0-rc.1", migrated);
  assert.throws(() => check(attempt(active, include)), /excluded release/u);
  git("tag", "v1.10.0", migrated);
  assert.throws(() => check(attempt(active, { ...include, completed: ["XEN-89", "XEN-765"] })), /completed prerequisites/u);
  assert.throws(() => check(attempt(active, { ...include, review: "1.10.0" })), /excluded release/u);
  const approval = held.hold.approval;
  assert.throws(() => check(attempt({ ...active, resolution: { ...active.resolution, approval } },
    { ...include, approval })), /separate resolution approval/u);
  const approved = attempt(active, include);
  assert.throws(() => check(approved, "1.10.0"), /approved from 2.0.0/u);
  assert.deepEqual(check(approved)[0].decision, include);
});

test("an app Pipeline decides for can drop its Git hold, and then only the flag keeps the feature out", t => {
  const { sync, held, git, commit } = syncHistory(t);
  commit(sync, held);
  const enrolled = commit(sync, held, { ".github/feature-flags.json": JSON.stringify({ version: 1, features: [] }) });
  const open = { ...held, hold: undefined };
  const released = commit(sync, open);
  const build = (sha, availability, hold = null) => releaseFeatures(sha, { sha, version: "2.0.0", variant: "" }, undefined, {
    declared: ["sync"], included: availability === "distribution" && !hold ? ["sync"] : [],
    flags: [{ id: "sync", availability, hold, included: availability === "distribution" && !hold }],
  })[0].decision.decision;
  assert.equal(build(released, "distribution"), "include");
  assert.equal(build(released, "distribution", "Wait"), "exclude");
  assert.equal(build(released, "dev"), "exclude");
  assert.throws(() => build(enrolled, "distribution"), /SYNC.*owner hold/u);
  git("switch", "--detach", enrolled);
  const edited = commit(sync, { ...held, hold: { ...held.hold, reason: "Edited" } });
  assert.throws(() => build(edited, "dev"), /cannot drop or edit/u);
});

test("a legacy deferral remains readable when work finishes after its review version", t => {
  const { graduate, change, active, include, index, later } = gatedUpload(t);
  const original = graduate();
  const done = change([active, index], [include, { ...later, completed: index.prerequisites }]);
  for (const sha of [original, done]) {
    const rows = releaseFeatures(sha, { sha, version: "2.0.0", variant: "" });
    assert.deepEqual(rows[1].decision.deferral, later.deferral);
  }
  const moved = change([active, index], [include, { ...later, review: "2.1.0", completed: index.prerequisites, deferral: undefined }]);
  assert.throws(() => releaseFeatures(moved, { sha: moved, version: "2.0.0", variant: "" }), /XEN-22.*fresh owner deferral/u);
});

test("internal selection follows graduation and rebuild tester text covers only new activations", async t => {
  const { graduate, build, releases, change, active, index, include, later, git } = gatedUpload(t);
  git("tag", "v1.5.9");
  const sha = graduate();
  assert.equal(selectInternalBuild().sha, sha);
  const initial = await build(sha, { delta: "### New\n\n- Import documents.\n" });
  releases.push({ tag_name: "v1.6.0", ...publication([initial.current]) });
  const rebuild = change([active, index], [include, later], { "XenonApp/Fix.swift": "// fix" });
  const next = await build(rebuild, { number: "2", delta: "### New\n\n- Import documents.\n", whatsNew: "New build of v1.6.0." });
  assert.match(next.page, /Import documents/u);
  assert.doesNotMatch(next.whatsNew, /Import documents/u);
});

// Run the workflow's receipt commands in order. Only record calls to Xcode
// and the upload action. No signing identity, credentials or network.
function archiveWorkflow(t, receipt) {
  const dir = scratch(t);
  const app = join(dir, "Xenon.xcarchive/Products/Applications/Xenon.app");
  const output = join(dir, "outputs");
  mkdirSync(app, { recursive: true });
  writeFileSync(join(dir, "plutil"), `#!/bin/sh
case "$2" in
  CFBundleIdentifier) echo dev.kil.xenon ;;
  CFBundleShortVersionString) echo 1.6.0 ;;
  CFBundleVersion) echo 1 ;;
  *) exit 1 ;;
esac
`, { mode: 0o755 });
  const workflow = readFileSync(join(import.meta.dirname, "../.github/workflows/testflight-archive.yml"), "utf8");
  const steps = workflow.split(/^      - /mu).slice(1);
  const run = (bytes, dispatch = receipt.identity.sha) => {
    const calls = [];
    let outputs;
    for (const step of steps) {
      if (step.includes("xcodebuild archive")) {
        calls.push("build");
        cpSync("XenonApp/Resources/Changelog", join(app, "Changelog"), { recursive: true });
        writeFileSync(join(app, "Xenon"), bytes);
      }
      const operation = step.match(/node \.release-tools\/scripts\/archive-notes\.mjs (\w+)/u)?.[1];
      if (operation) {
        writeFileSync(output, "");
        const result = spawnSync(process.execPath, [join(import.meta.dirname, "archive-notes.mjs"), operation], {
          encoding: "utf8", env: { ...standInEnv(dir, gitEnv), RUNNER_TEMP: dir, GITHUB_OUTPUT: output, SHA: receipt.identity.sha,
            GITHUB_SHA: dispatch, VERSION: "1.6.0", TAG: "v1.6.0", BUILD: "1", VARIANT: "", BUNDLE_ID: "dev.kil.xenon",
            GITHUB_RUN_ATTEMPT: "1", RESERVED_ATTEMPT: "1", ARCHIVE_RECEIPT: encodeReceipt(receipt) },
        });
        outputs = readFileSync(output, "utf8");
        if (result.status !== 0) return { calls, outputs, error: result.stderr };
      }
      if (step.includes("uses: MaudeCode/.github/actions/ios-publish@")) calls.push("publish");
    }
    return { calls, outputs };
  };
  return { app, run };
}

test("TestFlight checks the signed products before authorizing publication", async t => {
  const { graduate, build, assets, context } = gatedUpload(t);
  const sha = graduate();
  await build(sha);
  const receipt = JSON.parse(assets[0].body);
  const { app, run } = archiveWorkflow(t, receipt);
  const refuse = (bytes, problem) => {
    const { calls, outputs, error } = run(bytes);
    assert.deepEqual(calls, ["build"]);
    assert.doesNotMatch(outputs, /^verified=true$/mu);
    assert.match(error, problem);
  };
  writeFileSync(join(app, "Template.txt"), "resource");
  refuse("browse", /IMPORT.*Xenon/u);
  refuse("open-document index-document", /INDEX.*Xenon/u);
  rmSync(join(app, "Template.txt"));
  refuse("open-document", /IMPORT.*Template.txt/u);
  writeFileSync(join(app, "Template.txt"), "resource");
  const { outputs, calls, error } = run("open-document");
  assert.deepEqual(calls, ["build", "publish"], error);
  assert.match(outputs, /^verified=true$/mu);
  const products = JSON.parse(Buffer.from(outputs.match(/^products=(.+)$/mu)[1], "base64"));
  assert.equal(products.observed[0].observations[0].sha256, hash("sha256", "open-document"));
  const retry = () => build(sha, { uploaded: true });
  await assert.rejects(retry(), /signed feature evidence/u);
  await archiveTools.saveProducts(receipt, products, context);
  assert.deepEqual((await retry()).proof.products, products);
  assert.equal(assets.length, 2);
  products.observed[1].observations[0].present = true;
  assets[1].body = JSON.stringify(products);
  assets[1].meta.digest = "sha256:" + hash("sha256", assets[1].body);
  await assert.rejects(retry(), /INDEX.*Xenon/u);
});

test("TestFlight stops before building if a reused reservation predates activation", async t => {
  const { graduate, build, assets, change, git, active, index, include, later } = gatedUpload(t);
  const sha = graduate();
  await build(sha);
  const { run } = archiveWorkflow(t, JSON.parse(assets[0].body));
  const approval = "Approved indexing";
  const dispatch = change([active, { ...index, resolution: { outcome: "activated", approval, evidence: "Index works" } }],
    [include, { id: index.id, decision: "include", review: "1.6.0", completed: index.prerequisites, approval }]);
  git("switch", "--detach", sha);
  const result = run("open-document", dispatch);
  assert.deepEqual(result.calls, []);
  assert.match(result.error, /INDEX.*activation/u);
});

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
  const releases = [{ tag_name: first.tag, ...publication([{ ...first, publicAt: "2026-01-02T00:00:00Z" }]) }];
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
  const { dir, commit } = makeTempRepo(t);
  const cwd = process.cwd();
  t.after(() => process.chdir(cwd));
  process.chdir(dir);
  const sha = commit("Release");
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

const launch = { sourceId: "import.launch", featureId: "import", summary: "Open documents.", approved: true };
const testing = { sourceId: "import.retry", featureId: "import", testing: "Try the private retry switch.", approved: false };

function notesFixture(t, entries = [launch, testing], page) {
  const fixture = pipelineFixture(t, "", ["XEN-13"], {
    ".github/feature-notes.json": JSON.stringify(entries),
    "changelog.d/XEN-13.json": JSON.stringify({ entries: [{ category: "Fixed", summary: "Close tabs." }] }),
  }, page);
  const { identity, state, prepare, git, sha, context } = fixture;
  git("tag", "v1.5.0", sha);
  async function build(number, { internal = false, enabled = true, delta = [], versionNotes = delta,
    storeNotes = versionNotes, version = identity.version, retry = false, publications = [], unobserved = false } = {}) {
    const input = { ...identity, version, tag: "v" + version, variant: internal ? "internal" : "", number };
    const included = enabled ? ["import"] : [];
    const variant = internal ? "internalOnly" : "distribution";
    const snapshot = { ...state.build, version, number, id: "snapshot-" + number, runId: number, included, variant,
      flags: state.flags.map(row => enabled && row.id === "import"
        ? { ...row, availability: internal ? "internal" : "distribution", included: true }
        : { ...row, hold: "withheld" }) };
    const note = ({ sourceId, featureId, summary, testing, highlights = [] }) =>
      ({ sourceId, featureId, text: testing ?? summary, highlights });
    const view = { delta: delta.map(note), versionNotes: versionNotes.map(note) };
    const preview = { snapshotId: snapshot.id, revision: 4, verified: false,
      edit: { snapshotId: snapshot.id, revision: 4, runId: number, version, number, variant, included,
        entries, launches: enabled ? [launch] : [] },
      internal: view, beta: internal ? null : view, store: internal ? null : { ...view, storeNotes: storeNotes.map(note) } };
    let edited = false;
    context.builds = { api: async (path, body) => {
      assert.ok(!retry, "A retry must not ask for a new edition");
      if (unobserved) return null;
      if (path === "notes/history") return { revision: 4, publications };
      assert.equal(path, "notes");
      if (!body) return edited ? preview : { ...preview, edit: null, revision: 3 };
      assert.equal(body.expectedRevision, 3);
      assert.equal(body.snapshotId, snapshot.id);
      assert.deepEqual(body.entries.filter(row => row.featureId).map(({ highlights, ...row }) => row), entries);
      if (version === "1.6.0") assert.ok(body.entries.some(row => !row.featureId && row.summary === "Close tabs."));
      preview.edit.entries = body.entries;
      edited = true;
      return { revision: 4, audit: preview.edit };
    } };
    return prepare({ ...input, enrolled: true, reservation: { snapshot }, base: identity.sha,
      delta: "Private subject (#99)", whatsNew: "Private subject (#99)" });
  }
  return { ...fixture, build };
}

test("eligible highlight introductions come from the frozen audience delta and confirmed history", async t => {
  const page = { id: "offline", approval: "Owner approved the offline page" };
  const { build } = notesFixture(t, [launch], page);
  const approved = { ...launch, highlights: [page.id] };
  const delta = [approved];
  const internal = await build("1", { internal: true, delta });
  assert.equal(highlightSetting(internal.features), "internal:import:offline:1.6.0:1");
  const publication = { version: "1.6.0", number: "1", channel: "internal",
    delta: [{ sourceId: launch.sourceId, featureId: launch.featureId, text: launch.summary, highlights: [page.id] }] };
  const publications = [publication];
  const shipped = await build("2", { delta, publications });
  const expected = "distribution:import:offline:1.6.0:2";
  assert.equal(highlightSetting(shipped.features), expected);
  publications.push({ ...publication, channel: "beta", number: "2" });
  const rebuilt = await build("3", { versionNotes: delta, publications });
  assert.equal(highlightSetting(rebuilt.features), expected);
  const later = await build("4", { version: "1.7.0", publications });
  assert.equal(highlightSetting(later.features), expected);
  const retry = await build("4", { version: "1.7.0", retry: true });
  assert.deepEqual(retry.proof, later.proof);
  assert.equal(highlightSetting((await build("5", { enabled: false, publications })).features), "");
});

test("an edited Pipeline delta cannot grant page approval", async t => {
  const { build } = notesFixture(t, [launch], { id: "offline" });
  const result = await build("1", { delta: [{ ...launch, highlights: ["offline"] }] });
  assert.match(result.whatsNew, /Open documents/u);
  assert.equal(highlightSetting(result.features), "");
});

test("Pipeline editions isolate same-version internal and public archives and freeze retries", async t => {
  const { build } = notesFixture(t);
  const internal = await build("1", { internal: true, delta: [testing, launch] });
  assert.match(internal.whatsNew, /Try the private retry switch/u);
  const publicBuild = await build("2", { delta: [launch] });
  assert.match(publicBuild.whatsNew, /Open documents/u);
  assert.match(publicBuild.page, /Close tabs/u);
  assert.doesNotMatch(JSON.stringify([publicBuild.pages, publicBuild.current, publicBuild.whatsNew]),
    /private retry|Private subject|import[.]retry|pull\/99/iu);
  const retry = await build("2", { retry: true });
  assert.deepEqual(retry.proof, publicBuild.proof);
  assert.deepEqual(retry.pages, publicBuild.pages);
});

for (const [why, entries, options = {}] of [
  ["not approved", [{ ...launch, summary: "Private draft.", approved: false }]], ["missing", []], ["unobservable", [launch], { unobserved: true }],
]) {
  test("an enabled feature ships without a line while its note is " + why, async t => {
    const { build, context } = notesFixture(t, entries);
    context.summary = join(scratch(t), "summary.md");
    const archive = await build("1", options);
    assert.deepEqual(archive.snapshot.included, ["import"]);
    assert.match(archive.page, /Close tabs/u);
    assert.doesNotMatch(JSON.stringify([archive.pages, archive.current, archive.whatsNew]), /Private|Open documents|import[.]/u);
    assert.equal(/Included without a release note\n\n- import\n/u.test(readFileSync(context.summary, "utf8")), !options.unobserved);
  });
}

test("only confirmed introductions leave the tester delta while version and Store history survive", async t => {
  const { build } = notesFixture(t);
  const failed = await build("1", { delta: [launch] });
  const next = await build("2", { delta: [launch] });
  assert.match(next.whatsNew, /Open documents/u);
  assert.equal(next.whatsNew, failed.whatsNew);
  const again = await build("3", { versionNotes: [launch] });
  assert.doesNotMatch(again.whatsNew, /Open documents|Private subject/u);
  const anchor = next.current.delta.match(/Open documents[.] <!-- (note-\w+)/u)[1];
  assert.equal(anchor, "note-" + hash("sha256", JSON.stringify(["42", launch.sourceId])).slice(0, 32));
  assert.ok(again.current.delta.includes(anchor));
  const skipped = await build("4", { version: "1.7.0", storeNotes: [launch] });
  assert.ok(skipped.current.notes.includes(anchor));
  assert.ok(!skipped.current.delta.includes(anchor));
  const off = await build("5", { enabled: false });
  assert.doesNotMatch(JSON.stringify([off.current, off.pages, off.whatsNew]), /Open documents|private retry|Private subject/iu);
  await assert.rejects(build("6", { delta: [testing] }), /eligible|approved/u);
  await assert.rejects(build("7", { enabled: false, delta: [launch] }), /eligible|excluded/u);
});

test("an excluded feature cannot turn a filtered range into a subject or a link", async t => {
  const { build } = notesFixture(t);
  const off = await build("1", { enabled: false });
  assert.doesNotMatch(off.whatsNew, /Private subject/u);
  assert.match(off.current.delta, /Close tabs/u);
  assert.doesNotMatch(JSON.stringify([off.current, off.pages]), /Open documents|private retry|Private subject|pull\/99/iu);
});

test("a pending distribution build keeps even compressed GitHub history private until Apple confirms it", async t => {
  const fixture = notesFixture(t);
  const archive = await fixture.build("1", { delta: [launch] });
  const { record, snapshot } = archive;
  const release = { tag_name: record.tag, id: 22, ...publication([record]) };
  assert.doesNotMatch(JSON.stringify([history(release), release.body]), /Open documents|import[.]launch|private retry/iu);
  const apple = appleFixture(record.version);
  const releases = [...fixture.releases, release];
  const site = scratch(t);
  build(site, { releases });
  assert.doesNotMatch(readFileSync(join(site, "changelog/index.json"), "utf8"), /1\.6\.0/u);
  apple.state.beta = "IN_BETA_TESTING";
  const github = async (method, path, data) => ({ status: 200, data });
  const observe = () => reconcile({ ...apple, github, releases, request: fixture.context.request, token: "fixture" });
  await assert.rejects(observe(), /signed feature evidence/u);
  const dir = scratch(t);
  writeFileSync(join(dir, "Xenon"), "open-document");
  writeFileSync(join(dir, "Template.txt"), "file");
  const observed = inspect(dir, archive.features.map(row => row.feature));
  const receipt = { ...snapshot, snapshotId: snapshot.id, archiveSha256: "a".repeat(64),
    verifiedAt: "2026-01-01T00:00:00Z", exportMethod: "app-store-connect" };
  await archiveTools.saveProducts(archive, { inputs: archive.proof.inputs, receipt, observed }, fixture.context);
  await observe();
  assert.match(history(release)[0].delta, /Open documents/u);
  const retry = data => publish(async method => {
    assert.equal(method, "GET");
    return { status: 200, data };
  }, record, "", fixture.context);
  await retry(release);
  await assert.rejects(retry({ ...release, ...publication([{ ...history(release)[0], delta: "Changed." }]) }), /Conflicting published/u);
  build(site, { releases });
  const html = readFileSync(join(site, "changelog/1.6.0/index.html"), "utf8");
  assert.match(html, /Open documents/u);
  assert.doesNotMatch(JSON.stringify([html, history(release)]), /import[.]|private retry|Private subject/iu);
});

function shadowFixture(t, fixture, editions) {
  const { commit, sync, held, git, original } = syncHistory(t, fixture);
  const head = commit(sync, held);
  git("update-ref", "refs/remotes/origin/main", head);
  const now = Date.parse("2026-01-10T00:00:00Z");
  t.mock.timers.enable({ apis: ["Date"], now });
  const date = offset => new Date(now + offset).toISOString();
  const [beta, promoted] = editions?.map(a => a.current) ?? [
    { ...first, tag: "v1.4.0", version: "1.4.0", number: "3", sha: original }, { ...first, sha: original },
  ];
  const prior = { ...beta, publicAt: date(-3000), active: false };
  const live = { ...promoted, publicAt: date(-2000), active: false, storeAt: date(0), storeActive: true };
  const current = editions ? [live] : [live, { ...second, sha: head, delta: "Private replacement." }];
  const records = [prior, ...current];
  const apple = appleFixture(live.version, [prior.version, live.version]);
  Object.assign(apple.state, { store: true, storeNumber: live.number, group: false,
    trains: { [prior.version]: [prior.number], [live.version]: current.map(b => b.number) } });
  live.observation = observation(records);
  const releases = [{ id: 1, tag_name: prior.tag, ...publication([prior]) },
    { id: 2, tag_name: live.tag, ...publication(current) }, ...(fixture?.releases ?? [])];
  const builds = records.map(({ version, number, sha, tag, publicAt, storeAt, storeActive }) => {
    const id = "build-" + number;
    return { id, version, number, valid: true, present: true, processing: "VALID", inGroup: false,
      internalActive: false, publicActive: false, storeActive: !!storeActive,
      publicAt: editions ? publicAt : null, storeAt: storeAt ?? null, internalAt: null,
      mapping: { id, version, number, sha, source: "github/" + tag + "/" + number, tag, publicAt, storeAt } };
  });
  const repository = "xenonbrowser/browser";
  const distribution = { repository, appId: "42", bundleId: "dev.kil.xenon", platform: "IOS", storefront: "us",
    groupId: "g", groupEnabled: true, verifiedAt: date(0), nextReadAt: date(60000), fresh: true, reading: false, problem: null,
    builds, selections: [{ version: live.version, number: live.number, id: "build-" + live.number, live: true, uncertainty: null }] };
  const flags = { repository, head, status: "current", revision: 2, builds: { internalOnly: [], distribution: [] },
    flags: [{ id: "sync", activationTicket: sync.activation, availability: "dev", hold: held.hold.reason }] };
  const shadow = { distribution, flags, notes: { revision: 0, edits: [], publications: [] },
    feed: { schema: 1, versions: [] }, archives: [] };
  const writes = [];
  const github = async (method, path, data) => {
    writes.push([method, path]);
    return { status: 200, data };
  };
  const compare = rollout => reconcile({ ...fixture?.context, ...apple, github, releases, shadow, rollout });
  return { compare, shadow, writes, releases, apple, head, live, context: fixture?.context };
}

test("distribution shadow reports a pending Store reconciliation without publishing it", async t => {
  const { compare, writes, releases, live } = shadowFixture(t);
  Object.assign(releases[1], publication([{ ...live, storeAt: undefined, storeActive: undefined }]));
  const before = structuredClone(releases);
  const result = await compare();
  assert.deepEqual(writes, [], "shadow comparison must never patch a GitHub release");
  assert.deepEqual(releases, before);
  assert.equal(result.writer, "xenon");
  assert.match(result.differences.join("\n"), /v1\.5\.0.*[Ss]tore/u);
});

test("distribution shadow preserves the selected Store build and binds a reversible writer to the reviewed inputs", async t => {
  const { compare, shadow, writes } = shadowFixture(t);
  const report = await compare();
  assert.deepEqual(report.differences, []);
  assert.deepEqual(report.visible.map(row => [row.tag, row.number, row.status]),
    [["v1.4.0", "3", "historical"], ["v1.5.0", "1", "store"]]);
  assert.equal(report.records[1].sha, shadow.distribution.builds[1].mapping.sha);
  assert.equal(report.builds[1].flags, null);
  assert.doesNotMatch(JSON.stringify(report), /Private replacement/u);
  assert.equal(report.writer, "xenon");
  assert.equal((await compare({ report })).writer, "xenon");
  const rollout = { report, authorization: report.digest };
  assert.equal((await compare(rollout)).writer, "pipeline");
  assert.deepEqual(await compare(), report, "rollback requires no replay of a promotion");
  assert.equal((await compare(rollout)).writer, "pipeline");
  shadow.flags.revision++;
  assert.equal((await compare(rollout)).writer, "xenon");
  assert.deepEqual(writes, []);
});

test("distribution shadow refuses stale, conflicting, unmapped or private evidence", async t => {
  const { compare, shadow, head } = shadowFixture(t);
  const clean = structuredClone(shadow);
  const report = await compare();
  for (const [change, expected] of [
    [s => { s.distribution.fresh = false; }, /stale/u],
    [s => { s.distribution.builds[1].mapping.sha = head; }, /v1\.5\.0.*1.*sha/u],
    [s => { s.distribution.builds[0].mapping = null; }, /v1\.4\.0.*mapping/u],
    [s => { s.distribution.builds[1].inGroup = true; }, /inGroup/u],
    [s => { s.feed.versions.push({ version: first.version, number: second.number }); }, /public feed/u],
    [s => { s.flags.flags[0].activationTicket = "XEN-1"; }, /sync.*declaration/u],
  ]) {
    Object.assign(shadow, structuredClone(clean));
    change(shadow);
    const result = await compare({ report, authorization: report.digest });
    assert.equal(result.writer, "xenon");
    assert.match(result.differences.join("\n"), expected);
  }
});

async function promotedShadow(t) {
  const fixture = notesFixture(t, [launch], { id: "offline", approval: "Owner approved" });
  const introduction = { ...launch, highlights: ["offline"] };
  const prior = await fixture.build("3", { delta: [introduction] });
  fixture.git("tag", prior.identity.tag, prior.identity.sha);
  const sha = fixture.commit(14, "Pin tabs.");
  fixture.identity.sha = sha;
  Object.assign(fixture.state.build, { sha, dispatchSha: sha });
  const current = await fixture.build("4", { version: "1.7.0", storeNotes: [introduction],
    publications: [{ version: prior.identity.version, number: "3", channel: "beta", delta: [introduction] }] });
  const dir = scratch(t);
  writeFileSync(join(dir, "Xenon"), "open-document Save a page");
  writeFileSync(join(dir, "Template.txt"), "file");
  const editions = [prior, current];
  const result = shadowFixture(t, fixture, editions);
  const { shadow } = result;
  const project = rows => rows.map(({ sourceId, text, highlights }) => ({
    anchor: hash("sha256", JSON.stringify(["42", sourceId])).slice(0, 32), text, highlights,
  }));
  for (const archive of editions) {
    const { snapshot, identity, features } = archive;
    const observed = inspect(dir, features.map(row => row.feature));
    const receipt = { ...snapshot, snapshotId: snapshot.id, archiveSha256: "a".repeat(64),
      verifiedAt: "2026-01-01T00:00:00Z", exportMethod: "app-store-connect" };
    await archiveTools.saveProducts(archive, { inputs: archive.proof.inputs, receipt, observed }, fixture.context);
    shadow.archives.push({ snapshot, receipt });
    const { version, number } = identity;
    const { id, publicAt, storeAt } = shadow.distribution.builds.find(b => b.version === version);
    const { edit } = fixture.assets.filter(a => a.meta.name.endsWith(".edition.json"))
      .map(a => JSON.parse(a.body)).find(p => p.snapshotId === snapshot.id);
    shadow.notes.edits.push(edit);
    shadow.notes.revision = edit.revision;
    const delta = edit.entries.filter(e => !storeAt || !e.featureId)
      .map(({ sourceId, featureId, summary, highlights = [] }) => ({ sourceId, featureId, text: summary, highlights }));
    const beta = { number, channel: "beta", releasedAt: publicAt };
    const transition = { version, ...beta, revision: edit.revision, appleBuildId: id, snapshotId: snapshot.id,
      delta, versionNotes: delta };
    shadow.notes.publications.push(transition);
    const row = { version, ...beta, notes: project(delta), history: [{ ...beta, delta: project(delta) }] };
    shadow.feed.versions.unshift(row);
    if (storeAt) {
      const store = { number, channel: "store", releasedAt: storeAt };
      const storeNotes = [shadow.notes.publications[0].delta[0], ...archive.sources.flatMap(s =>
        s.entries.map(({ anchor, summary }) => ({ sourceId: anchor, text: summary, highlights: [] })))];
      shadow.notes.publications.push({ ...transition, ...store, delta: [], storeNotes });
      Object.assign(row, store);
      row.history.push({ ...store, delta: [] });
      // Start with Pipeline's version-only response, even after promotion.
      return { ...result, row, cumulative: project(storeNotes), source: delta[0].sourceId };
    }
  }
}

test("distribution comparison requires cumulative Store copy after a prior beta", async t => {
  const { compare, shadow, writes, row, cumulative, source } = await promotedShadow(t);
  const incomplete = await compare();
  assert.equal((await compare({ report: incomplete, authorization: incomplete.digest })).writer, "xenon");
  assert.match(incomplete.differences.join("\n"), /1[.]7[.]0.*4.*cumulative Store/u);
  assert.ok(incomplete.differences.some(d => d.includes(cumulative[0].anchor)), "identify the omitted beta introduction");
  assert.match(incomplete.differences.join("\n"), /fix destination for PR #1 /u);
  row.notes = cumulative;
  const report = await compare();
  assert.deepEqual(report.differences, []);
  assert.ok(report.visible.at(-1).anchors.includes(source));
  assert.ok(report.visible.at(-1).anchors.includes("note-" + cumulative[0].anchor));
  const rollout = { report, authorization: report.digest };
  assert.equal((await compare(rollout)).writer, "pipeline");
  assert.deepEqual(await compare(), report);
  assert.deepEqual(writes, []);
  assert.doesNotMatch(JSON.stringify(report), /import[.]launch|Private subject|Open documents/u);
  row.history[1].delta = cumulative;
  assert.match((await compare()).differences.join("\n"), /history/u);
  row.history[1].delta = [];
  shadow.notes.publications[0].delta[0].highlights = [];
  shadow.feed.versions[1].notes[0].highlights = [];
  assert.match((await compare()).differences.join("\n"), /highlight/u);
});

test("distribution comparison binds available fixes to unique selected feed anchors", async t => {
  const { compare, row, cumulative, source } = await promotedShadow(t);
  const [fix] = row.notes;
  assert.notEqual(source, fix.anchor);
  row.notes = cumulative;
  const report = await compare();
  const link = report.links.find(l => l.pr === 14 && l.channel === "store");
  assert.deepEqual(link.anchors, [source]);
  assert.deepEqual(link.destinations, [{ anchor: source, feedAnchor: fix.anchor }]);
  assert.deepEqual(report.differences, []);
  const rest = cumulative.filter(n => n.anchor !== fix.anchor);
  for (const replacement of [[], [{ ...fix, anchor: source }], [fix, fix], [{ ...fix, text: "Wrong fix." }]]) {
    row.notes = [...rest, ...replacement];
    const bad = await compare();
    assert.equal((await compare({ report: bad, authorization: bad.digest })).writer, "xenon");
    assert.match(bad.differences.join("\n"), /1[.]7[.]0.*fix destination/u);
  }
});

test("Pipeline handoff reconciles a missed Store transition once without a second Apple observer", async t => {
  const { compare, shadow, releases, live, apple, writes } = shadowFixture(t);
  const report = await compare();
  const selected = await compare({ report, authorization: report.digest });
  const [published, replacement] = history(releases[1]);
  delete published.storeActive;
  delete published.storeAt;
  releases[1].body = publication([published, replacement]).body;
  releases[1].prerelease = true;
  apple.state.store = false;
  const github = async (method, path, data) => {
    writes.push([method, path]);
    return { status: 200, data };
  };
  const run = () => reconcile({ ...apple, github, releases, pipeline: { selected, shadow } });
  await run();
  assert.equal(history(releases[1])[0].storeAt, live.storeAt);
  const repeated = await run();
  assert.deepEqual(writes, [["PATCH", "/releases/2"]]);
  assert.deepEqual(repeated.changes, []);
  assert.doesNotMatch(JSON.stringify(repeated.feed), /Private replacement|xenon-builds|testflight-build/u);
  assert.equal(await storeBase(repeated.releases, apple.api, apple.lookup, repeated), live.sha);
  shadow.distribution.fresh = false;
  await assert.rejects(run(), /stale/u);
  assert.equal(writes.length, 1);
});

test("Pipeline feed keeps source links and frozen feature availability across consumers", async t => {
  const { compare, shadow, row, cumulative, releases, apple, source, context } = await promotedShadow(t);
  row.notes = cumulative;
  const report = await compare();
  const selected = await compare({ report, authorization: report.digest });
  shadow.notes.publications.push({ channel: "internal", version: "9.8.7", number: "9", delta: [{ text: testing.testing }] });
  const result = await reconcile({ ...context, ...apple, releases, dryRun: true, pipeline: { selected, shadow } });
  const evidence = fixEvidence(result.releases ?? releases, result.inclusions);
  assert.deepEqual(evidence.changes.find(c => c.pr === 14).builds.find(b => b.available).hostedAnchors, [source]);
  const dir = scratch(t);
  build(dir, { releases: result.feed ?? [] });
  const page = readFileSync(join(dir, "changelog.html"), "utf8");
  assert.match(page, /1\.7\.0/u);
  const latest = readFileSync(join(dir, "changelog/latest/index.html"), "utf8");
  assert.ok(latest.includes('id="' + source + '"'));
  assert.match(latest, /Pin tabs[.]/u);
  assert.ok(latest.includes(launch.summary), "keep the cumulative Store introduction");
  assert.match(latest, /browser\/pull\/14/u);
  assert.doesNotMatch(latest, /Private subject|snapshot-|import[.]launch/u);
  for (const path of readdirSync(dir, { recursive: true, withFileTypes: true })) {
    if (path.isFile()) assert.ok(!readFileSync(join(path.parentPath, path.name)).includes(testing.testing), path.name);
  }
  row.notes.pop();
  await assert.rejects(reconcile({ ...context, releases, dryRun: true, pipeline: { selected, shadow } }), /Store/u);
});

test("Pipeline fixes require exact product inclusion for a gated prerequisite even on a live commit", t => {
  const fixture = uploadFixture(t);
  fixture.commit(765, "Account setup.", { skip: "Waiting for Sync." });
  const { shadow, live, releases } = shadowFixture(t, fixture);
  const inclusions = new Map([[live.version + "/" + live.number, new Set()]]);
  const available = () => fixEvidence(releases, inclusions).changes.find(c => c.pr === 765).builds.filter(b => b.available);
  assert.deepEqual(available(), []);
  assert.equal(shadow.distribution.builds[1].storeActive, true);
  inclusions.get(live.version + "/" + live.number).add("sync");
  assert.deepEqual(available().map(b => [b.number, b.channel]), [[live.number, "store"]]);
});

test("a Pipeline refresh reads a protected history but gives the website only the last public snapshot", async t => {
  const { compare, shadow, releases } = shadowFixture(t);
  const origin = "https://pipeline.example";
  Object.assign(shadow, { origin, slug: "books" });
  const report = await compare();
  const { handoff } = await compare({ report, authorization: report.digest });
  const env = { XENON_DISTRIBUTION: JSON.stringify(handoff), XENON_ROLLOUT: report.digest,
    PIPELINE_TOKEN: "reader", PIPELINE_ORIGIN: origin, PIPELINE_CHANGELOG: "books", GITHUB_TOKEN: "fixture",
    PUBLIC_FEED_WRITE_TOKEN: "publisher", XENON_PUBLIC_FEED: "https://public.example/changelog" };
  let stored, puts = 0;
  const { builds, ...observer } = shadow.distribution;
  const api = new Map([["/api/releases/builds", { repository: observer.repository, observer, builds }],
    ["/api/distribution", shadow.distribution], ["/api/feature-flags", shadow.flags], ["/api/release-notes/history", shadow.notes]]);
  t.mock.method(globalThis, "fetch", async (url, options) => {
    const { pathname, searchParams, hostname } = new URL(url);
    if (hostname === "api.github.com") return Response.json(releases);
    assert.equal(options.redirect, "error");
    const auth = new Headers(options.headers).get("authorization");
    if (url === env.XENON_PUBLIC_FEED && options.method === "PUT") {
      assert.equal(auth, "Bearer publisher");
      stored = JSON.parse(options.body);
      puts++;
      return new Response(null, { status: 204 });
    }
    if (api.has(pathname)) {
      assert.equal(auth, "Bearer reader");
      assert.equal(searchParams.get("repository"), observer.repository);
      return Response.json(api.get(pathname));
    }
    assert.equal(auth, null);
    if (url === origin + "/changelog/v1/books") return Response.json(shadow.feed);
    assert.equal(url, env.XENON_PUBLIC_FEED);
    return stored ? Response.json(stored) : new Response(null, { status: 404 });
  });
  const { releasesFor, wantsBuild } = await import("../site/build.mjs");
  await assert.rejects(releasesFor({ XENON_PUBLIC_FEED: env.XENON_PUBLIC_FEED }), /404/u,
    "a missing first snapshot must not publish raw GitHub history");
  const { releaseHistory } = await import("./distribution.mjs");
  const { publishFeed } = await import("./lib/distribution-feed.mjs");
  await assert.rejects(releaseHistory({ ...env, XENON_ROLLOUT: "" }), /approved/u);
  const { verified } = await releaseHistory(env);
  await publishFeed(env, verified.feed);
  await publishFeed(env, verified.feed);
  assert.equal(puts, 1);
  assert.doesNotMatch(JSON.stringify(stored), /Private replacement|xenon-builds|testflight-build|reader|publisher/u);
  const dir = scratch(t);
  build(dir, { releases: await releasesFor({ XENON_PUBLIC_FEED: env.XENON_PUBLIC_FEED }), env: {} });
  const manifest = JSON.parse(readFileSync(join(dir, "changelog/index.json")));
  assert.equal(manifest.latest, "1.5.0");
  assert.equal(wantsBuild({ releases: verified.feed, published: manifest.releases }), false);
  shadow.feed.versions.push({ channel: "internal" });
  await assert.rejects(releaseHistory(env), /public feed/u);
  assert.equal(puts, 1);
});

test("Pipeline archives use the confirmed Store base and exclude never-published versions from installed pages", async t => {
  const { base, prepare, context } = uploadFixture(t);
  const visible = { ...first, sha: base, storeAt: "2026-01-01T00:00:00Z" };
  const hidden = { ...first, sha: base, version: "1.4.0", tag: "v1.4.0", notes: "- Hidden archival marker." };
  const releases = [visible, hidden].map(build => ({ tag_name: build.tag, ...publication([build]) }));
  context.releases.push({ tag_name: hidden.tag, ...publication([hidden]) });
  context.verified = { store: base, releases };
  const archive = await prepare();
  assert.equal(archive.current.store, base);
  assert.ok(archive.pages["1.5.0.html"].includes("Restore windows."));
  assert.equal(archive.pages["1.4.0.html"], undefined);
  assert.doesNotMatch(JSON.stringify(archive.pages), /Hidden archival marker/u);
});

test("Pipeline drains a queued refresh after an interrupted feed read", async t => {
  const { listen } = await import("./lib/distribution-feed.mjs");
  const original = Object.getOwnPropertyDescriptor(globalThis, "EventSource");
  t.after(() => {
    if (original) Object.defineProperty(globalThis, "EventSource", original);
    else delete globalThis.EventSource;
  });
  let refresh;
  globalThis.EventSource = class {
    addEventListener(event, listener) {
      if (event === "refresh") refresh = listener;
    }
  };
  const origin = "https://pipeline.example";
  const first = Promise.withResolvers();
  const triggers = [];
  let reads = 0;
  t.mock.method(globalThis, "fetch", async (url, options) => {
    if (url === origin + "/changelog/v1/books") {
      if (++reads === 1) return first.promise;
      return Response.json({ schema: 1, versions: [] });
    }
    triggers.push([url, options.method]);
    return new Response(null, { status: 201 });
  });
  await listen({ PIPELINE_ORIGIN: origin, PIPELINE_CHANGELOG: "books", PIPELINE_SCHEDULE: "16", PIPELINE_TRIGGER_TOKEN: "fixture" });
  const drain = refresh();
  const queued = refresh();
  first.resolve(new Response(null, { status: 503 }));
  await Promise.all([drain, queued]);
  assert.deepEqual(triggers, [[origin + "/api/schedules/16/trigger", "POST"]]);
});
