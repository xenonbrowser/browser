// The only Pipeline client. It runs in trusted workflow steps, never in the app.
import { createHash, hash } from "node:crypto";
import { createReadStream, readdirSync, readlinkSync } from "node:fs";
import { join, relative } from "node:path";
import { isDeepStrictEqual } from "node:util";
import { git, SHA_RE } from "./cli.mjs";
import { buildDeclarations, checkObservations, pipelineManifest, releaseFeatures } from "./features.mjs";

const numberTaken = Symbol("number already reserved");

function match(actual, expected, label) {
  for (const [key, value] of Object.entries(expected)) {
    if (value === undefined || !isDeepStrictEqual(actual?.[key], value)) throw new Error(label + " mismatch: " + key);
  }
}

export function workflowBuild(env, request = fetch) {
  const { GITHUB_SHA: dispatchSha, GITHUB_RUN_ID: runId, GITHUB_REPOSITORY_ID: repositoryId,
    GITHUB_REPOSITORY: repository, PIPELINE_BUILDS: config, BUILD_INTENT: intent } = env;
  if (!SHA_RE.test(dispatchSha)) throw new Error("Missing dispatch commit");
  const enrolled = git(["ls-tree", "--name-only", dispatchSha, "--", pipelineManifest]);
  if (!enrolled && !config && !intent) return null;
  if (!enrolled || !config) throw new Error("Incomplete Pipeline enrollment");
  const { origin, audience, appId } = JSON.parse(config);
  if (!origin || new URL(origin).origin !== origin || !origin.startsWith("https://") ||
      typeof audience !== "string" || !audience.trim() || !/^[1-9]\d*$/u.test(appId) || typeof appId !== "string" ||
      ![runId, repositoryId].every(id => /^[1-9]\d*$/u.test(id)) || repository !== "xenonbrowser/browser" ||
      env.GITHUB_REF !== "refs/heads/main") throw new Error("Invalid Pipeline workflow identity");
  const send = (url, token, body) => {
    if (!token) throw new Error("Missing workflow identity token");
    return request(url, { method: body ? "POST" : "GET", redirect: "error", signal: AbortSignal.timeout(30_000),
      headers: { authorization: "Bearer " + token, "content-type": "application/json" }, body: JSON.stringify(body) });
  };
  async function api(path, body) {
    const tokenURL = new URL(env.ACTIONS_ID_TOKEN_REQUEST_URL);
    tokenURL.searchParams.set("audience", audience);
    const token = await send(tokenURL, env.ACTIONS_ID_TOKEN_REQUEST_TOKEN);
    if (!token.ok) throw new Error("Workflow identity denied");
    const response = await send(origin + "/api/builds/v1/" + path, (await token.json()).value, body);
    if (response.status === 404 && path === "snapshot") return null;
    if (response.status === 409 && path === "reserve" &&
        (await response.json()).error === "Use a new, higher build number for this app and version") return numberTaken;
    if (!response.ok) throw new Error("Pipeline " + path + " failed (HTTP " + response.status + "). Check trust, revision and build number.");
    return response.json();
  }
  const reviewed = intent ? JSON.parse(intent) : undefined;
  if (intent && (!reviewed || typeof reviewed !== "object" || Array.isArray(reviewed))) throw new Error("Invalid Pipeline dispatch intent");
  return { api, dispatchSha, repository, repositoryId, appId, runId, intent: reviewed };
}

function candidate(input, expected) {
  match(input, expected, "Pipeline build");
  if (!Number.isSafeInteger(input.revision) || input.revision < 1 || !Array.isArray(input.included) ||
      new Set(input.included).size !== input.included.length || input.included.some(id => !expected.declared.includes(id))) {
    throw new Error("Invalid Pipeline revision or selection");
  }
  return { ...expected, revision: input.revision, included: [...input.included].sort() };
}

// A rerun has the same run ID. Never ask for today's flags to explain yesterday's upload.
export async function reserveBuild(client, identity, { uploaded, base = "", previous } = {}) {
  const { api, dispatchSha, runId, repositoryId, repository, appId, intent } = client;
  const { sha, tag, number, bundleId, platform, variant } = identity;
  const internal = variant === "internal";
  if (!SHA_RE.test(sha) || !/^[1-9]\d{0,14}$/u.test(number) || typeof number !== "string" ||
      !["", "internal"].includes(variant) || tag.split("-")[0] !== "v" + identity.version) throw new Error("Invalid Pipeline build identity");
  git(["merge-base", "--is-ancestor", sha, dispatchSha]);
  const expected = { repository, dispatchSha, sha, appId, bundleId, platform, version: tag.slice(1),
    variant: internal ? "internalOnly" : "distribution", declared: buildDeclarations(dispatchSha, sha) };
  const run = { runId, repositoryId, workflow: internal ? "testflight-internal.yml" : "release.yml" };
  // Version the pinned note sources, renderer and TestFlight delta boundary.
  const approvedNotes = hash("sha256", JSON.stringify([dispatchSha, sha, tag, variant, base]));
  const saved = await api("snapshot");
  if (saved !== null && !saved?.snapshot) throw new Error("Missing Pipeline reservation");
  if (!saved && uploaded) throw new Error("Existing upload requires the original Pipeline run and receipt");
  if (intent && (internal || intent.blocked !== undefined)) throw new Error("Invalid Pipeline dispatch intent");
  const reviewed = intent && candidate(intent, expected);
  let selected = saved?.snapshot ?? reviewed;
  if (!selected) {
    const { build } = await api("preview?sha=" + sha);
    match(build, { blocked: [] }, "Pipeline preview");
    selected = { version: expected.version, ...build };
  }
  const plan = candidate(selected, expected);
  if (reviewed) match(plan, reviewed, "Pipeline dispatch");
  if (saved) {
    match(saved.snapshot, { ...run, approvedNotes }, "Pipeline retry");
    if (typeof saved.snapshot.number !== "string" || !/^[1-9]\d{0,14}$/u.test(saved.snapshot.number) ||
        (uploaded ? saved.snapshot.number !== number : Number(saved.snapshot.number) < Number(number))) {
      throw new Error("Pipeline build number changed");
    }
    if (uploaded && !saved.receipt) throw new Error("Missing original Pipeline product");
  } else if (internal && previous) {
    const prior = await previous();
    if (isDeepStrictEqual(prior?.included, plan.included)) {
      if (!prior.readiness?.ready) throw new Error("Recover the original internal run. TestFlight state: " + (prior.readiness?.state ?? "UNKNOWN"));
      return null;
    }
  }
  // XEN-861 requires comparison and explicit cutover approval before widening any audience.
  if (plan.included.length) throw new Error("Pipeline audience expansion requires approved cutover");
  const input = { ...plan, number: saved?.snapshot.number ?? number, approvedNotes };
  // Apple cannot see an abandoned Pipeline reservation. Only this explicit
  // conflict lets a fresh run advance. Never replay an ambiguous write.
  let result = saved ?? await api("reserve", input);
  while (result === numberTaken) {
    if (Number(input.number) >= Number(number) + 10 || input.number === "999999999999999") {
      throw new Error("Reconcile the reserved Pipeline numbers before dispatching again");
    }
    input.number = String(Number(input.number) + 1);
    result = await api("reserve", input);
  }
  match(result.snapshot, { ...input, ...run }, "Pipeline reservation");
  if (!result.snapshot.id || typeof result.snapshot.id !== "string" || !Number.isFinite(Date.parse(result.snapshot.reservedAt)) ||
      (!uploaded && result.receipt !== null)) throw new Error("Missing Pipeline snapshot identity or unexpected prior product");
  releaseFeatures(dispatchSha, identity, undefined, result.snapshot);
  return result;
}

export async function verifyReservation(client, snapshot) {
  if (!client || !snapshot) throw new Error("Missing Pipeline reservation");
  const saved = await client.api("snapshot");
  match(saved, { snapshot }, "Pipeline reservation");
  match(snapshot, { runId: client.runId, repositoryId: client.repositoryId, repository: client.repository,
    dispatchSha: client.dispatchSha, appId: client.appId }, "Pipeline run");
  if (saved.receipt !== null) throw new Error("Pipeline already verified this product. Recover the original upload.");
}

// Hash the entire archive tree, including the relative names and symlink targets.
// File content is streamed to avoid holding the app and debug symbols in memory.
async function archiveDigest(directory) {
  const digest = createHash("sha256");
  const files = readdirSync(directory, { recursive: true, withFileTypes: true }).map(entry => ({
    entry, path: join(entry.parentPath, entry.name),
  })).sort((a, b) => a.path < b.path ? -1 : a.path > b.path ? 1 : 0);
  for (const { entry, path } of files) {
    const name = relative(directory, path);
    if (entry.isDirectory()) continue;
    if (entry.isSymbolicLink()) digest.update(JSON.stringify([name, "link", readlinkSync(path)]));
    else {
      if (!entry.isFile()) throw new Error("Unsupported archive entry");
      const file = createHash("sha256");
      for await (const bytes of createReadStream(path)) file.update(bytes);
      digest.update(JSON.stringify([name, "file", file.digest("hex")]));
    }
  }
  return digest.digest("hex");
}

export async function reportProduct(client, archive, observed, options, directory) {
  const { snapshot, features, identity } = archive;
  checkObservations(features, observed);
  const internal = options.testFlightInternalTestingOnly === undefined ? false : options.testFlightInternalTestingOnly;
  if (options.method !== "app-store-connect" || options.destination !== "export" ||
      options.manageAppVersionAndBuildNumber !== false || internal !== (identity.variant === "internal")) {
    throw new Error("Wrong TestFlight export options");
  }
  // checkObservations verifies every probe, including absent optional pages.
  // Count only the feature's own executable proof towards the selected set.
  const included = observed.filter((row, i) => !features[i].feature.resolution &&
    features[i].feature.proof.some((probe, j) => !probe.highlight && row.observations[j].present)).map(row => row.id.toLowerCase()).sort();
  const product = { snapshotId: snapshot.id, appId: client.appId, bundleId: identity.bundleId, platform: identity.platform,
    sha: identity.sha, version: identity.tag.slice(1), number: identity.number, included,
    variant: internal ? "internalOnly" : "distribution" };
  match({ ...snapshot, snapshotId: snapshot.id }, product, "Signed product");
  product.exportMethod = internal ? "app-store-connect-internal" : "app-store-connect";
  product.archiveSha256 = await archiveDigest(directory);
  const result = await client.api("receipt", product);
  match(result, { snapshot }, "Pipeline product");
  match(result.receipt, product, "Pipeline receipt");
  if (!Number.isFinite(Date.parse(result.receipt.verifiedAt))) throw new Error("Missing Pipeline verification");
  return result.receipt;
}
