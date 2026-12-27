// An unpublished draft per version keeps assets private across runs without creating a
// version tag. Assets are create-only. Never replace one on a failed retry.
import { hash } from "node:crypto";
import git from "@maudecode/ci/lib/release.js";
import { REPO } from "../site/repository.mjs";

const digest = body => "sha256:" + hash("sha256", body);

export async function uploadReceipt({ bundleId, platform, version, number, sha, variant },
  { releases, request = fetch, token = process.env.GITHUB_TOKEN }, save, kind = "notes") {
  const storageTag = "xenon-archive-receipts-" + version;
  const name = hash("sha256", JSON.stringify([bundleId, platform, version, number, sha, variant])) + (kind === "notes" ? ".json" : "." + kind + ".json");
  // Every request, including the GitHub client's, ends on its own instead of holding the release.
  const bounded = (url, options) => request(url, { ...options, signal: AbortSignal.timeout(30_000) });
  const github = git.github({ repository: REPO, token, fetch: bounded });
  const matches = releases.filter(r => r.tag_name === storageTag);
  if (matches.length > 1 || matches.some(r => !r.draft)) throw new Error("Expected one private receipt draft");
  let [draft] = matches;
  if (!draft) {
    if (!save) return null;
    const created = await github("POST", "/releases", {
      tag_name: storageTag, name: "Private archive receipts for " + version + " (never publish or delete)", draft: true,
    });
    draft = created.data;
    if (created.status !== 201 || !draft?.draft || draft.tag_name !== storageTag) {
      throw new Error("Cannot create private receipt draft");
    }
    if (!releases.some(r => r.id === draft.id)) releases.push(draft);
  }

  const assets = [];
  for (let path = "/releases/" + draft.id + "/assets?per_page=100"; path;) {
    const page = await github("GET", path);
    if (page.status !== 200) throw new Error("Cannot list archive receipts");
    assets.push(...page.data.filter(a => a.name === name));
    path = page.next;
  }
  if (assets.length > 1) throw new Error("Ambiguous archive receipt");
  const authorization = "Bearer " + token;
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
  const response = await bounded(`https://api.github.com/repos/${REPO}/releases/assets/${asset.id}`, {
    method: "GET", headers: { authorization, accept: "application/octet-stream" },
  });
  const bytes = Buffer.from(await response.arrayBuffer());
  if (!response.ok || asset.digest !== digest(bytes)) throw new Error("Cannot verify archive receipt");
  return JSON.parse(bytes);
}
