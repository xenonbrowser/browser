// An unpublished draft per version keeps assets private across runs without creating a
// version tag. Assets are create-only. Never replace one on a failed retry.
import { hash } from "node:crypto";
import { isDeepStrictEqual } from "node:util";
import git from "@maudecode/ci/lib/release.js";
import { REPO } from "../site/repository.mjs";
import { unpack } from "../site/distribution.mjs";
import { SEMVER_RE, SHA_RE } from "./lib/cli.mjs";
import { checkObservations } from "./lib/features.mjs";
import { checkLists } from "./lib/filter-lists.mjs";

export const xenonBundleId = "dev.kil.xenon";
const digest = body => "sha256:" + hash("sha256", body);

function receiptName({ bundleId, platform, version, number, sha, variant }, kind = "notes") {
  return hash("sha256", JSON.stringify([bundleId, platform, version, number, sha, variant])) +
    (kind === "notes" ? ".json" : "." + kind + ".json");
}

function client({ request = fetch, token = process.env.GITHUB_TOKEN }) {
  // Every request, including the GitHub client's, ends on its own instead of holding the release.
  const bounded = (url, options) => request(url, { ...options, signal: AbortSignal.timeout(30_000) });
  const github = git.github({ repository: REPO, token, fetch: bounded });
  return { github, bounded, authorization: "Bearer " + token };
}

async function listAssets(github, draft) {
  const assets = [];
  for (let path = "/releases/" + draft.id + "/assets?per_page=100"; path;) {
    const page = await github("GET", path);
    if (page.status !== 200) throw new Error("Cannot list archive receipts");
    assets.push(...page.data);
    path = page.next;
  }
  return assets;
}

async function download({ bounded, authorization }, asset) {
  if (asset.state !== "uploaded") throw new Error("Incomplete archive receipt");
  const response = await bounded(`https://api.github.com/repos/${REPO}/releases/assets/${asset.id}`, {
    method: "GET", headers: { authorization, accept: "application/octet-stream" },
  });
  const bytes = Buffer.from(await response.arrayBuffer());
  if (!response.ok || asset.digest !== digest(bytes)) throw new Error("Cannot verify archive receipt");
  return JSON.parse(bytes);
}

// Include internal builds, which have no public GitHub release. Read each draft
// once and keep the original asset bytes and digest authoritative.
export async function receiptHistory(context) {
  const reader = client(context);
  const receipts = [];
  for (const draft of context.releases.filter(r => r.tag_name.startsWith("xenon-archive-receipts-"))) {
    if (!draft.draft) throw new Error("Public archive receipt draft");
    const assets = await listAssets(reader.github, draft);
    const byName = new Map(assets.map(asset => [asset.name, asset]));
    if (byName.size !== assets.length) throw new Error("Ambiguous archive receipt");
    for (const asset of assets.filter(a => /^[a-f0-9]{64}\.json$/u.test(a.name))) {
      const archive = await download(reader, asset);
      if (receiptName(archive.identity) !== asset.name || draft.tag_name !== "xenon-archive-receipts-" + archive.identity.version) {
        throw new Error("Misplaced archive receipt");
      }
      const proof = byName.get(receiptName(archive.identity, "products"));
      const edition = byName.get(receiptName(archive.identity, "edition"));
      receipts.push({ archive, products: proof ? await download(reader, proof) : null,
        preview: edition ? await download(reader, edition) : null });
    }
  }
  return receipts;
}

export async function uploadReceipt(identity, context, save, kind = "notes") {
  const { releases } = context;
  const storageTag = "xenon-archive-receipts-" + identity.version;
  const name = receiptName(identity, kind);
  const reader = client(context);
  const { github, bounded, authorization } = reader;
  const matches = releases.filter(r => r.tag_name === storageTag);
  if (matches.length > 1 || matches.some(r => !r.draft)) throw new Error("Expected one private receipt draft");
  let [draft] = matches;
  if (!draft) {
    if (!save) return null;
    const created = await github("POST", "/releases", {
      tag_name: storageTag, name: "Private archive receipts for " + identity.version + " (never publish or delete)", draft: true,
    });
    draft = created.data;
    if (created.status !== 201 || !draft?.draft || draft.tag_name !== storageTag) {
      throw new Error("Cannot create private receipt draft");
    }
    if (!releases.some(r => r.id === draft.id)) releases.push(draft);
  }

  const assets = (await listAssets(github, draft)).filter(asset => asset.name === name);
  if (assets.length > 1) throw new Error("Ambiguous archive receipt");
  const body = save && JSON.stringify(save);
  let [asset] = assets;
  if (!asset) {
    if (!save) return null;
    const response = await bounded(`https://uploads.github.com/repos/${REPO}/releases/${draft.id}/assets?name=${name}`, {
      method: "POST", headers: { authorization, "content-type": "application/json" }, body, redirect: "error",
    });
    if (response.status !== 201) throw new Error("Cannot persist archive receipt: HTTP " + response.status);
    asset = await response.json();
  }
  if (asset.name !== name || asset.state !== "uploaded" || (save && asset.digest !== digest(body))) {
    throw new Error("Conflicting archive receipt");
  }
  return download(reader, asset);
}

export function validateBuild({ version, number, sha, tag }) {
  if (!SEMVER_RE.test(version) || !/^\d+(?:\.\d+)*$/u.test(number) ||
      !SHA_RE.test(sha) || tag.split("-")[0] !== "v" + version) throw new Error("Invalid archive identity");
}

export function uploadIdentity({ bundleId, platform, variant, version, number, sha, tag }) {
  validateBuild({ version, number, sha, tag });
  if (bundleId !== xenonBundleId || platform !== "IOS" || !["", "internal"].includes(variant)) {
    throw new Error("Invalid upload identity");
  }
  return { bundleId, platform, variant, version, number, sha, tag };
}

export function inputDigest({ proof, ...inputs }) {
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
  checkLists(products.lists);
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
