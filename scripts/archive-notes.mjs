// Only the main workflow revision reserves receipts. The read-only app job
// restores the pages and checks the signed archive against the same proof.
import { execFileSync } from "node:child_process";
import { hash } from "node:crypto";
import { mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { isDeepStrictEqual } from "node:util";
import { deflateRawSync, inflateRawSync } from "node:zlib";
import ios from "@maudecode/ci/lib/ios.js";
import git from "@maudecode/ci/lib/release.js";
import { DESIGN_PIN_RE, SEMVER_RE, SHA_RE, git as sourceGit } from "./lib/cli.mjs";
import { buildFeatures, checkObservations, highlightSetting, inspect, releaseFeatures, withHighlights } from "./lib/features.mjs";
import { reportProduct, reserveBuild, verifyReservation, workflowBuild } from "./lib/pipeline-build.mjs";
import { frozenNotes } from "./lib/pipeline-notes.mjs";
import { uploadReceipt } from "./upload-receipts.mjs";
import { buildAppBundle, designFile, designRoot, fetchReleases } from "../site/build.mjs";
import { appleClient, bundleId as xenonBundleId, storeBase, releaseHistory, xenonApp } from "./distribution.mjs";
import { distribution, history, pack, unpack } from "../site/distribution.mjs";
import { buildNotes, buildSources, versionEntries } from "./release-notes.mjs";

function files(directory) {
  const result = {};
  for (const path of readdirSync(directory, { recursive: true, withFileTypes: true })) {
    if (!path.isFile() || path.name === "README.md") continue;
    const file = join(path.parentPath, path.name);
    result[file.slice(directory.length + 1)] = hash("sha256", readFileSync(file));
  }
  return result;
}

// A rebuild can already have its own tag. Use the frozen release list from the receipt.
export function previousRelease({ releases, current }) {
  const tags = releases.map(r => r.tag_name).filter(tag =>
    git.parseVersion(tag)?.prerelease.length === 0 && ios.compareNumbers(tag.slice(1), current.version) < 0);
  return git.latestVersion(tags)?.slice(1) ?? "";
}

export function packageNotes(directory, { releases, current, sources }) {
  const { version, sha, number, notes } = current;
  validateBuild(current);
  // A processed replacement is only a cursor until Apple confirms distribution.
  const previous = releases.filter(r => {
    const builds = history(r);
    return !builds.some(b => b.pending) || distribution(builds, r.tag_name);
  });
  buildAppBundle(directory, { releases: previous, current: { ...current, body: notes }, sources });
  for (const folder of [directory, join(directory, "testflight")]) {
    const installed = readFileSync(join(folder, version + ".html"), "utf8");
    if (!installed.includes("Installed build " + number + "<") || !installed.includes("Xenon " + version + "</h1>")) {
      throw new Error("Current archive page does not match the selected build");
    }
  }
  const identity = { version, number, sha };
  writeFileSync(join(directory, "build.json"), JSON.stringify(identity));
  const hashes = files(directory);
  for (const name of ["index.html", "testflight/index.html", "style.css", "site.js", "icon.png"]) {
    if (!hashes[name]) throw new Error("Missing " + name);
  }
  return { ...identity, hashes };
}

export function verifyPackage(directory, receipt, { version, number, sha }) {
  const packaged = JSON.parse(readFileSync(join(directory, "build.json"), "utf8"));
  for (const [key, value] of Object.entries({ version, number, sha })) {
    if (!value || receipt[key] !== value || packaged[key] !== value) throw new Error("Archive mismatch: " + key);
  }
  const actual = files(directory);
  for (const name of new Set([...Object.keys(actual), ...Object.keys(receipt.hashes)])) {
    if (actual[name] !== receipt.hashes[name]) throw new Error("Stale or missing archive resource: " + name);
  }
}

function validateBuild({ version, number, sha, tag }) {
  if (!SEMVER_RE.test(version) || !/^\d+(?:\.\d+)*$/u.test(number) ||
      !SHA_RE.test(sha) || tag.split("-")[0] !== "v" + version) throw new Error("Invalid archive identity");
}

function uploadIdentity({ bundleId, platform, variant, version, number, sha, tag }) {
  validateBuild({ version, number, sha, tag });
  if (bundleId !== xenonBundleId || platform !== "IOS" || !["", "internal"].includes(variant)) {
    throw new Error("Invalid upload identity");
  }
  return { bundleId, platform, variant, version, number, sha, tag };
}

function inputDigest({ proof, ...inputs }) {
  // The same HTML can come from different store bases, deltas or tester text.
  return hash("sha256", JSON.stringify(inputs));
}

export function verifyInputs(archive, identity = uploadIdentity(archive.identity)) {
  const { current, releases, sources, publishedAt, whatsNew, proof } = archive;
  if (!SHA_RE.test(archive.renderer) || !archive.pages ||
      !isDeepStrictEqual(archive.identity, identity) || !Array.isArray(releases) || !Array.isArray(sources) ||
      !Number.isFinite(Date.parse(publishedAt)) || typeof whatsNew !== "string" ||
      !current.delta?.trim() || !current.notes?.trim() ||
      !["tag", "version", "number", "sha"].every(k => current[k] === identity[k]) ||
      (current.store !== null && !SHA_RE.test(current.store)) || proof?.inputs !== inputDigest(archive)) {
    throw new Error("Conflicting archive receipt inputs");
  }
}

// A receipt predates signing. Its immutable input digest binds the observations
// to the selected SHA, variant, number, notes, dispatch and reviewed probes.
export function checkProducts(archive, products) {
  const { features, proof } = archive;
  if (products?.inputs !== proof.inputs || products.observed?.length !== features.length) {
    throw new Error("Missing or conflicting signed feature evidence. Recover the original upload proof.");
  }
  checkObservations(features, products.observed);
  if (archive.snapshot) {
    const { id, appId, bundleId, platform, sha, version, number, variant, included } = archive.snapshot;
    const receipt = products.receipt;
    const expected = { snapshotId: id, appId, bundleId, platform, sha, version, number, variant, included,
      exportMethod: variant === "internalOnly" ? "app-store-connect-internal" : "app-store-connect" };
    if (!receipt?.verifiedAt || !/^[a-f0-9]{64}$/u.test(receipt.archiveSha256) ||
        Object.entries(expected).some(([key, value]) => !isDeepStrictEqual(receipt[key], value))) {
      throw new Error("Conflicting Pipeline product evidence");
    }
  }
  return products;
}

export async function saveProducts(archive, products, context) {
  const saved = await uploadReceipt(archive.identity, context, checkProducts(archive, products), "products");
  if (!isDeepStrictEqual(saved, products)) throw new Error("Conflicting signed feature evidence");
}

function checkPlan(archive, features) {
  if (!isDeepStrictEqual(archive.features ?? [], withHighlights(features, archive.snapshot, archive.edition))) {
    throw new Error("Feature intent changed. Check the original receipt and selected commit.");
  }
  if (archive.proof.products) checkProducts(archive, archive.proof.products);
}

export async function prepareNotes(directory, input, context) {
  const identity = uploadIdentity(input);
  const dispatch = sourceGit(["rev-parse", "HEAD"]);
  const { snapshot, receipt } = input.reservation ?? {};
  if (input.enrolled && !snapshot) throw new Error("Missing Pipeline reservation");
  if (snapshot && (snapshot.dispatchSha !== dispatch || snapshot.sha !== identity.sha ||
      snapshot.number !== identity.number || snapshot.version !== identity.tag.slice(1) ||
      snapshot.variant !== (identity.variant ? "internalOnly" : "distribution") ||
      snapshot.bundleId !== identity.bundleId || snapshot.platform !== identity.platform)) {
    throw new Error("Pipeline reservation differs from the archive identity");
  }
  const features = releaseFeatures(dispatch, identity, context.summary, snapshot);
  const published = context.verified?.releases ?? context.releases.filter(r => !r.draft);
  const store = input.uploaded ? undefined : await storeBase(published, context.api, context.lookup, context.verified);
  let saved;
  for (;;) {
    saved = await uploadReceipt(identity, context);
    if (!saved) {
      if (input.uploaded) throw new Error("Missing archive receipt for existing upload");
      break;
    }
    verifyInputs(saved, identity);
    if (!isDeepStrictEqual(saved.snapshot, snapshot)) throw new Error("Conflicting Pipeline reservation");
    checkPlan(saved, features);
    if (input.uploaded && (features.length || snapshot)) {
      saved.proof.products = checkProducts(saved, await uploadReceipt(identity, context, undefined, "products"));
    }
    if (input.uploaded && snapshot && !isDeepStrictEqual(saved.proof.products.receipt, receipt)) {
      throw new Error("Original upload differs from the Pipeline receipt");
    }
    if (input.uploaded || saved.current.store === store) break;
    if (snapshot) throw new Error("Store base changed after Pipeline reservation. Start a new build.");
    // Apple allocated above every known build and upload. An interrupted
    // attempt reserved this number locally. Preserve it and skip forward.
    identity.number = identity.number.replace(/\d+$/u, part => String(BigInt(part) + 1n));
  }
  if (!saved) {
    const { tag, version, number, sha } = identity;
    const { delta, base } = input;
    let { whatsNew } = input;
    const releases = published.map(({ tag_name, body, published_at, html_url }) => ({ tag_name, body, published_at, html_url }));
    const sources = buildSources(sha);
    const installed = versionEntries({ tag, sha, releases, base, features }, sources);
    const edition = snapshot && await frozenNotes(identity, snapshot, installed, context);
    const { formatInternalWhatsNew, WHATS_NEW_LIMIT } = await import("./testflight-internal.mjs");
    const textLimit = identity.variant ? WHATS_NEW_LIMIT - formatInternalWhatsNew({ sha }).length - 2 : undefined;
    const { text, ...notes } = buildNotes({ sha, tag, store, delta, releases, features, whatsNew,
      variant: identity.variant, edition, base, textLimit }, sources, installed);
    if (edition) whatsNew = identity.variant ? formatInternalWhatsNew({ sha, notesText: text }) : text;
    const current = { tag, version, number, sha, store, ...notes };
    const publishedAt = new Date().toISOString();
    // Keep the complete cursor list for range calculations. Only public
    // versions belong in the earlier pages of a newly signed archive.
    const earlier = context.verified ? releases.filter(r => distribution(history(r), r.tag_name)) : releases;
    const proof = packageNotes(directory, { releases: earlier, current: { ...current, publishedAt }, sources });
    // Preserve generated bytes. Large static files already have durable blobs in
    // the dispatch commit. Never execute an older renderer to recover them.
    const renderer = sourceGit(["rev-parse", "HEAD"], { cwd: import.meta.dirname });
    const pages = {};
    for (const name of Object.keys(proof.hashes)) {
      if (name.endsWith(".html") || name === "build.json") pages[name] = readFileSync(join(directory, name), "utf8");
    }
    // Old publishers compare the receipt's Markdown directly to the v1 record.
    // Persist the same plain strings and offset table in both. Restore only
    // the publication input, leaving the saved receipt and page bytes intact.
    const archive = { identity, current: pack([current])[0], releases, sources, publishedAt, whatsNew, renderer, pages };
    if (features.length || snapshot) Object.assign(archive, { dispatch, features: withHighlights(features, snapshot, edition) });
    if (snapshot) archive.snapshot = snapshot;
    if (edition) archive.edition = edition;
    archive.proof = { ...proof, inputs: inputDigest(archive) };
    verifyInputs(archive, identity);
    verifyPackage(directory, archive.proof, identity);
    return uploadReceipt(identity, context, archive);
  }
  return restoreNotes(directory, saved, identity);
}

export function publicationRecord(archive) {
  if (archive.identity.variant) throw new Error("Internal notes cannot be published");
  if (!archive.edition) return unpack([structuredClone(archive.current)])[0];
  const { tag, sha, number, version, store } = archive.current;
  const notes = "Awaiting public distribution.";
  return { tag, sha, number, version, store, pending: true, notes, delta: notes };
}

// The evidence runner can read the private draft directly. A full encoded
// receipt can exceed Linux's limit for a single environment variable.
export async function readSavedReceipt(input, context) {
  const identity = uploadIdentity(input);
  const archive = await uploadReceipt(identity, context);
  if (!archive) throw new Error("Missing archive receipt for existing upload");
  verifyInputs(archive, identity);
  return archive;
}

// Resolve only an Apple-confirmed cursor. No fresh rendering and no private
// edition fields, product evidence or editorial IDs in the public history.
export async function confirmedNotes(build, context) {
  const { tag, sha, number, version, store } = build;
  const identity = uploadIdentity({ tag, sha, number, version, bundleId: xenonBundleId, platform: "IOS", variant: "" });
  const archive = await readSavedReceipt(identity, context);
  if (!archive.edition || !archive.snapshot || archive.snapshot.variant !== "distribution" ||
      archive.current.store !== store) throw new Error("Missing or conflicting private distribution edition");
  checkProducts(archive, await uploadReceipt(identity, context, undefined, "products"));
  const [{ notes, delta }] = unpack([archive.current]);
  return { notes, delta };
}

export function encodeReceipt(archive) {
  return deflateRawSync(JSON.stringify(archive)).toString("base64");
}

export function decodeReceipt(encoded, identity) {
  const archive = JSON.parse(inflateRawSync(Buffer.from(encoded, "base64"), { maxOutputLength: 16 * 1024 * 1024 }));
  verifyInputs(archive, uploadIdentity(identity));
  return archive;
}

// The design package is not in Git. Restore the release the renderer pinned, by npm version or, since XEN-92, by its
// commit: the release tools may have a newer one. A Git pin keeps the design repository's committed version, so the
// installed package is the renderer's when this checkout, which installed it, pins the same. Otherwise the release is
// unpacked into `temp`, which the caller removes once it has read the files.
function designAt(renderer, temp) {
  const site = JSON.parse(sourceGit(["show", renderer + ":site/package.json"], { cwd: import.meta.dirname }));
  const pin = site.dependencies["@xenonbrowser/design"];
  const commit = pin.match(DESIGN_PIN_RE)?.[1];
  if (!commit && !SEMVER_RE.test(pin)) throw new Error("Invalid design pin: " + pin);
  const root = designRoot();
  const installed = JSON.parse(readFileSync(fileURLToPath(new URL("../site/package.json", import.meta.url)), "utf8"));
  if (installed.dependencies["@xenonbrowser/design"] === pin) return root;
  // Only unpack: this job holds release credentials, and npm would run a Git dependency's prepare script. The commit's
  // source archive holds the served files at the same paths as the package.
  if (commit) {
    execFileSync("curl", ["-fsSL", "--proto", "=https", "--max-time", "30", "--retry", "3", "-o", join(temp, "design.tgz"),
      "https://codeload.github.com/xenonbrowser/design/tar.gz/" + commit]);
    execFileSync("tar", ["-xzf", join(temp, "design.tgz"), "-C", temp]);
    return join(temp, "design-" + commit);
  }
  const [{ filename }] = JSON.parse(execFileSync("npm", ["pack", "--ignore-scripts", "--json", "--pack-destination", temp,
    "@xenonbrowser/design@" + pin], { cwd: temp, encoding: "utf8" }));
  execFileSync("tar", ["-xzf", join(temp, filename), "-C", temp]);
  return join(temp, "package");
}

export function restoreNotes(directory, archive, identity) {
  let design;
  mkdirSync(directory, { recursive: true });
  for (const entry of readdirSync(directory)) {
    if (entry !== "README.md") rmSync(join(directory, entry), { recursive: true, force: true });
  }
  const temp = mkdtempSync(join(tmpdir(), "xenon-design-"));
  try {
    for (const name of Object.keys(archive.proof.hashes)) {
      if (!name.split("/").every(part => /^[a-zA-Z0-9_-][a-zA-Z0-9_.-]*$/u.test(part))) {
        throw new Error("Invalid archive resource path");
      }
      // verifyPackage checks the design bytes against the receipt like every other resource.
      const shared = designFile(name, () => design ??= designAt(archive.renderer, temp));
      const bytes = archive.pages[name] ?? (shared ? readFileSync(shared) : sourceGit(
        ["show", archive.renderer + ":site/src/" + name], { cwd: import.meta.dirname, encoding: "buffer" }));
      const path = join(directory, name);
      mkdirSync(dirname(path), { recursive: true });
      writeFileSync(path, bytes);
    }
  } finally {
    rmSync(temp, { recursive: true, force: true });
  }
  verifyPackage(directory, archive.proof, identity);
  return archive;
}

// A failed-job rerun may reuse a successful reservation from an earlier
// concurrency window. Never upload into a number since taken by another build.
async function recheckReservation({ identity, current, features, proof, snapshot }) {
  const { bundleId, version, number, sha, variant } = identity;
  const api = appleClient();
  const next = await ios.buildNumber(api, { bundleId, version, commit: sha, variant: uploadVariant(variant, snapshot) });
  if (features && next.uploaded !== Boolean(proof.products)) {
    throw new Error("Dispatch again to verify the original signed feature evidence.");
  }
  const valid = next.uploaded ? next.number === number : ios.compareNumbers(next.number, number) <= 0;
  if (valid && !next.uploaded) {
    const { releases, verified } = await releaseHistory();
    if (await storeBase(releases, api, undefined, verified) !== current.store) throw new Error("Store base changed. Dispatch again.");
  }
  if (!valid) throw new Error("Build reservation changed. Dispatch again to reserve the current build.");
}

function uploadVariant(variant, snapshot) {
  return variant && snapshot ? "internal-" + snapshot.runId : variant;
}

// An internal run can select a new number for the same source. Find the last
// actual upload, not a cancelled reservation or an arbitrary API page's first row.
async function priorInternal(identity, context) {
  const { version, sha } = identity;
  const uploads = await ios.list(context.api, "/v1/apps/" + await xenonApp(context.api) + "/buildUploads", {
    "filter[cfBundleShortVersionString]": version, "filter[platform]": "IOS",
  });
  for (const upload of uploads.sort((a, b) => ios.compareNumbers(b.attributes.cfBundleVersion, a.attributes.cfBundleVersion))) {
    if (upload.attributes.state?.state === "FAILED") continue;
    const files = await ios.list(context.api, "/v1/buildUploads/" + upload.id + "/buildUploadFiles");
    const file = files.find(f => f.attributes.fileName.startsWith(sha + "-internal"));
    if (!file) continue;
    const key = { ...identity, number: upload.attributes.cfBundleVersion };
    const archive = await uploadReceipt(key, context);
    if (!archive?.snapshot || files.length !== 1 || upload.attributes.state?.state !== "COMPLETE" ||
        file.attributes.fileName !== ios.uploadFileName(sha, uploadVariant(key.variant, archive.snapshot))) {
      throw new Error("Recover the original internal upload and its Pipeline proof");
    }
    verifyInputs(archive, key);
    const { receipt } = checkProducts(archive, await uploadReceipt(key, context, undefined, "products"));
    // Only the dispatch checkout has the internal selector and its CI routing table.
    const { checkCompletedBuild } = await import("./testflight-internal.mjs");
    const readiness = await checkCompletedBuild({ version, buildNumber: key.number }, context.api);
    return { included: receipt.included, readiness };
  }
}

// A completed upload has immutable product bytes. Only finish processing and
// tester text on retry. Never supply another IPA or create another upload.
async function resumeUploaded(archive) {
  const { bundleId, version, number, sha, variant } = archive.identity;
  const api = appleClient();
  const resume = (method, path, ...args) => {
    if (path.includes("buildUpload")) throw new Error("Wait for the original Apple build to appear before retrying");
    return api(method, path, ...args);
  };
  await ios.uploadToTestFlight(resume, ios.system, { bundleId, version, buildNumber: number, commit: sha,
    variant: uploadVariant(variant, archive.snapshot), whatsNew: archive.whatsNew });
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const { VERSION: version, BUILD: number, SHA: sha, TAG: tag, NOTES: delta, RUNNER_TEMP: temp,
    BUNDLE_ID: bundleId, VARIANT: variant, UPLOADED: uploaded, WHATS_NEW: whatsNew,
    ARCHIVE_RECEIPT: encoded, GITHUB_OUTPUT: output, GITHUB_RUN_ATTEMPT: attempt } = process.env;
  const input = { bundleId, platform: "IOS", variant, version, number, sha, tag };
  const operation = process.argv[2];
  const client = workflowBuild(process.env);
  const reservationFile = join(temp, "pipeline-reservation.json");
  if (process.env.XENON_PUBLIC_FEED && !client) throw new Error("Enroll frozen builds before distribution cutover");
  if (operation === "reserve" || operation === "prepare") {
    if (sourceGit(["rev-parse", "HEAD"]) !== process.env.GITHUB_SHA) throw new Error("Wrong dispatch commit");
    if (!["true", "false"].includes(uploaded)) throw new Error("Missing Apple upload status");
    const existing = uploaded === "true";
    if (operation === "reserve") {
      if (!client) process.exit(0);
      const identity = uploadIdentity(input);
      if (await xenonApp(appleClient()) !== client.appId) throw new Error("Pipeline app ID differs from Apple");
      const reservation = await reserveBuild(client, identity, { uploaded: existing, base: process.env.PREVIOUS,
        previous: variant && !existing ? async () => priorInternal(identity, { api: appleClient(), releases: await fetchReleases() }) : undefined });
      if (!reservation) {
        console.log("Skipping a verified internal build with the same source and feature set.");
        ios.record(output, { skip: true });
        process.exit(0);
      }
      writeFileSync(reservationFile, JSON.stringify(reservation), { flag: "wx", mode: 0o600 });
      ios.record(output, { replay: existing });
      process.exit(0);
    }
    const { formatInternalWhatsNew } = await import("./testflight-internal.mjs");
    const reservation = client && JSON.parse(readFileSync(reservationFile, "utf8"));
    const archive = await prepareNotes(join(temp, "Changelog"), { ...input, number: reservation?.snapshot.number ?? number,
      enrolled: Boolean(client), reservation, uploaded: existing, delta, base: process.env.PREVIOUS,
      whatsNew: variant ? formatInternalWhatsNew({ sha, notesText: whatsNew }) : whatsNew },
      { ...await releaseHistory(), summary: process.env.GITHUB_STEP_SUMMARY, builds: client });
    if (client && existing) await resumeUploaded(archive);
    const record = variant ? "" : Buffer.from(JSON.stringify(publicationRecord(archive))).toString("base64");
    ios.record(output, { receipt: encodeReceipt(archive), record, "build-number": archive.identity.number, version, attempt,
      "upload-variant": uploadVariant(variant, archive.snapshot),
      "record-products": Boolean(archive.features && uploaded === "false") });
  } else {
    const context = operation === "record" ? { releases: await fetchReleases() } : null;
    const archive = context ? await readSavedReceipt(input, context) : decodeReceipt(encoded, input);
    if (Boolean(client) !== Boolean(archive.snapshot)) throw new Error("Pipeline enrollment differs from the receipt");
    checkPlan(archive, releaseFeatures(process.env.GITHUB_SHA, input, undefined, archive.snapshot));
    const expected = operation === "record" ? process.env.GITHUB_SHA : sha;
    if (sourceGit(["rev-parse", "HEAD"]) !== expected) throw new Error("Wrong source commit");
    if (operation === "record") {
      if (process.env.PUBLISHED !== "true") {
        const next = await ios.buildNumber(appleClient(), { bundleId, version, commit: sha, variant: uploadVariant(variant, archive.snapshot) });
        if (!next.uploaded || next.number !== number) process.exit(0);
      }
      const products = JSON.parse(Buffer.from(process.env.PRODUCTS, "base64"));
      await saveProducts(archive, products, context);
    } else if (operation === "restore") {
      if (client) await verifyReservation(client, archive.snapshot);
      if (sourceGit(["ls-tree", "--name-only", sha, "--", "Config/Features.json"])) {
        const { config } = buildFeatures({ snapshot: archive.snapshot, edition: archive.edition });
        if (client) writeFileSync(join(temp, "Frozen.xcconfig"), config);
      }
      restoreNotes("XenonApp/Resources/Changelog", archive, input);
      ios.record(output, { previous: previousRelease(archive) });
      if (process.env.RESERVED_ATTEMPT !== attempt) await recheckReservation(archive);
    } else if (operation === "verify") {
      const app = join(temp, "Xenon.xcarchive/Products/Applications/Xenon.app");
      const read = key => execFileSync("plutil", ["-extract", key, "raw", join(app, "Info.plist")], { encoding: "utf8" }).trim();
      if (read("CFBundleIdentifier") !== bundleId || read("CFBundleShortVersionString") !== version ||
          read("CFBundleVersion") !== number) throw new Error("Signed app does not match the selected build");
      // The selected app revision may predate version-specific replay.
      if (readFileSync("Config/Info.plist", "utf8").includes("<key>XenonPreviousRelease</key>") &&
          read("XenonPreviousRelease") !== previousRelease(archive)) throw new Error("Wrong highlight release in signed app");
      const pages = highlightSetting(archive.features);
      if ((pages || readFileSync("Config/Info.plist", "utf8").includes("<key>XenonHighlights</key>")) &&
          read("XenonHighlights") !== pages) throw new Error("Wrong highlight introductions in signed app");
      verifyPackage(join(app, "Changelog"), archive.proof, input);
      if (archive.features) {
        const observed = inspect(app, archive.features.map(row => row.feature));
        const receipt = client && await reportProduct(client, archive, observed,
          ios.parsePlist(readFileSync(process.env.EXPORT_OPTIONS, "utf8")), join(temp, "Xenon.xcarchive"));
        const products = checkProducts(archive, { inputs: archive.proof.inputs, observed, ...(receipt && { receipt }) });
        ios.record(output, { products: Buffer.from(JSON.stringify(products)).toString("base64") });
      }
      // JSON keeps the text on the one line that an output has. testflight-archive.yml reads it with fromJSON.
      ios.record(output, { verified: true, "whats-new": JSON.stringify(archive.whatsNew) });
    } else throw new Error("Unknown archive operation");
  }
}
