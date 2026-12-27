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
import { buildFeatures, inspect, releaseFeatures } from "./lib/features.mjs";
import { uploadReceipt } from "./upload-receipts.mjs";
import { buildAppBundle, designFile, designRoot, fetchReleases } from "../site/build.mjs";
import { appleClient, bundleId as xenonBundleId, storeBase } from "./distribution.mjs";
import { pack, unpack } from "../site/distribution.mjs";
import { buildNotes, buildSources } from "./release-notes.mjs";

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
  buildAppBundle(directory, { releases, current: { ...current, body: notes }, sources });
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

function verifyInputs(archive, identity) {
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
function checkProducts(archive, products) {
  const { features, proof } = archive;
  if (products?.inputs !== proof.inputs || products.observed?.length !== features.length) {
    throw new Error("Missing or conflicting signed feature evidence. Recover the original upload proof.");
  }
  for (const [index, { feature, decision }] of features.entries()) {
    const row = products.observed[index];
    const expected = decision.decision === "include";
    const probes = [...feature.proof, ...feature.files.map(file => ({ file }))];
    const label = feature.id + " " + feature.activation + " expected " + decision.decision;
    if (row.id !== feature.id || row.observations.length !== probes.length) throw new Error(label + ": missing probes");
    for (const [i, probe] of probes.entries()) {
      const seen = row.observations[i];
      const valid = probe.file
        ? seen.file === probe.file && Array.isArray(seen.matches) && seen.matches.length === Number(expected) &&
          seen.matches.every(path => path.split("/").at(-1) === probe.file)
        : seen.path === probe.path && seen.contains === probe.contains && /^[a-f0-9]{64}$/u.test(seen.sha256);
      if (!valid || seen.present !== expected) {
        throw new Error(label + " in " + (probe.path ?? probe.file) + ". Correct the distribution build before upload.");
      }
    }
  }
  return products;
}

export async function saveProducts(archive, products, context) {
  const saved = await uploadReceipt(archive.identity, context, checkProducts(archive, products), "products");
  if (!isDeepStrictEqual(saved, products)) throw new Error("Conflicting signed feature evidence");
}

function checkPlan(archive, features) {
  if (!isDeepStrictEqual(archive.features ?? [], features)) {
    throw new Error("Feature intent changed. Check the original receipt and selected commit.");
  }
  if (archive.proof.products) checkProducts(archive, archive.proof.products);
}

export async function prepareNotes(directory, input, context) {
  const identity = uploadIdentity(input);
  const dispatch = sourceGit(["rev-parse", "HEAD"]);
  const features = releaseFeatures(dispatch, identity);
  const published = context.releases.filter(r => !r.draft);
  const store = input.uploaded ? undefined : await storeBase(published, context.api, context.lookup);
  let saved;
  for (;;) {
    saved = await uploadReceipt(identity, context);
    if (!saved) {
      if (input.uploaded) throw new Error("Missing archive receipt for existing upload");
      break;
    }
    verifyInputs(saved, identity);
    checkPlan(saved, features);
    if (input.uploaded && features.length) {
      saved.proof.products = checkProducts(saved, await uploadReceipt(identity, context, undefined, "products"));
    }
    if (input.uploaded || saved.current.store === store) break;
    // Apple allocated above every known build and upload. An interrupted
    // attempt reserved this number locally. Preserve it and skip forward.
    identity.number = identity.number.replace(/\d+$/u, part => String(BigInt(part) + 1n));
  }
  if (!saved) {
    const { tag, version, number, sha } = identity;
    const { delta, whatsNew } = input;
    const releases = published.map(({ tag_name, body, published_at, html_url }) => ({ tag_name, body, published_at, html_url }));
    const sources = buildSources(sha);
    const notes = buildNotes({ sha, tag, store, delta, releases, features, whatsNew, variant: identity.variant }, sources);
    const current = { tag, version, number, sha, store, ...notes };
    const publishedAt = new Date().toISOString();
    const proof = packageNotes(directory, { releases, current: { ...current, publishedAt }, sources });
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
    if (features.length) Object.assign(archive, { dispatch, features });
    archive.proof = { ...proof, inputs: inputDigest(archive) };
    verifyInputs(archive, identity);
    verifyPackage(directory, archive.proof, identity);
    return uploadReceipt(identity, context, archive);
  }
  return restoreNotes(directory, saved, identity);
}

export function publicationRecord(archive) {
  return unpack([structuredClone(archive.current)])[0];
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
async function recheckReservation({ identity, current, features, proof }) {
  const { bundleId, version, number, sha, variant } = identity;
  const api = appleClient();
  const next = await ios.buildNumber(api, { bundleId, version, commit: sha, variant });
  if (features && next.uploaded !== Boolean(proof.products)) {
    throw new Error("Dispatch again to verify the original signed feature evidence.");
  }
  const valid = next.uploaded ? next.number === number :
    ios.compareNumbers(next.number, number) <= 0 && await storeBase(await fetchReleases(), api) === current.store;
  if (!valid) throw new Error("Build reservation changed. Dispatch again to reserve the current build.");
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const { VERSION: version, BUILD: number, SHA: sha, TAG: tag, NOTES: delta, RUNNER_TEMP: temp,
    BUNDLE_ID: bundleId, VARIANT: variant, UPLOADED: uploaded, WHATS_NEW: whatsNew,
    ARCHIVE_RECEIPT: encoded, GITHUB_OUTPUT: output, GITHUB_RUN_ATTEMPT: attempt } = process.env;
  const input = { bundleId, platform: "IOS", variant, version, number, sha, tag };
  const operation = process.argv[2];
  if (operation === "prepare") {
    if (sourceGit(["rev-parse", "HEAD"]) !== process.env.GITHUB_SHA) throw new Error("Wrong dispatch commit");
    if (!["true", "false"].includes(uploaded)) throw new Error("Missing Apple upload status");
    const archive = await prepareNotes(join(temp, "Changelog"), { ...input, uploaded: uploaded === "true", delta, whatsNew },
      { releases: await fetchReleases() });
    const record = variant ? "" : Buffer.from(JSON.stringify(publicationRecord(archive))).toString("base64");
    ios.record(output, { receipt: encodeReceipt(archive), record, "build-number": archive.identity.number, version, attempt,
      "record-products": Boolean(archive.features && uploaded === "false") });
  } else {
    const archive = decodeReceipt(encoded, input);
    checkPlan(archive, releaseFeatures(process.env.GITHUB_SHA, input));
    const expected = operation === "record" ? process.env.GITHUB_SHA : sha;
    if (sourceGit(["rev-parse", "HEAD"]) !== expected) throw new Error("Wrong source commit");
    if (operation === "record") {
      if (process.env.PUBLISHED !== "true") {
        const next = await ios.buildNumber(appleClient(), { bundleId, version, commit: sha, variant });
        if (!next.uploaded || next.number !== number) process.exit(0);
      }
      const products = JSON.parse(Buffer.from(process.env.PRODUCTS, "base64"));
      await saveProducts(archive, products, { releases: await fetchReleases() });
    } else if (operation === "restore") {
      if (sourceGit(["ls-tree", "--name-only", sha, "--", "Config/Features.json"])) buildFeatures();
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
      verifyPackage(join(app, "Changelog"), archive.proof, input);
      if (archive.features) {
        const observed = inspect(app, archive.features.map(row => row.feature));
        const products = checkProducts(archive, { inputs: archive.proof.inputs, observed });
        ios.record(output, { products: Buffer.from(JSON.stringify(products)).toString("base64") });
      }
      // JSON keeps the text on the one line that an output has. testflight-archive.yml reads it with fromJSON.
      ios.record(output, { verified: true, "whats-new": JSON.stringify(archive.whatsNew) });
    } else throw new Error("Unknown archive operation");
  }
}
