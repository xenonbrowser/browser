// Pipeline owns introduction history. Xenon owns the copy and validates every
// projected line against the selected commit before the shared formatter sees it.
import shared from "@maudecode/ci/lib/notes.js";
import { hash } from "node:crypto";
import { existsSync, readFileSync } from "node:fs";
import { setTimeout as delay } from "node:timers/promises";
import { isDeepStrictEqual } from "node:util";
import { fileURLToPath } from "node:url";
import { git, SEMVER_RE, SHA_RE } from "./cli.mjs";
import { uploadReceipt } from "../upload-receipts.mjs";
import { REPO } from "../../site/repository.mjs";

export const catalog = ".github/feature-notes.json";

export function featureNotes(sha) {
  const read = path => JSON.parse(sha ? git(["show", sha + ":" + path]) : readFileSync(path, "utf8"));
  if (!(sha ? git(["ls-tree", "--name-only", sha, "--", catalog]) : existsSync(catalog))) return [];
  const flags = new Map(read("Config/Features.json").map(f => [f.id.toLowerCase(), f]));
  const entries = read(catalog);
  if (!Array.isArray(entries) || entries.length > 200) throw new Error("Invalid feature notes catalog");
  const ids = new Set(), launches = new Set();
  for (const entry of entries) {
    const { sourceId, featureId, testing, summary, approved } = entry;
    if (typeof sourceId !== "string" || !/^[\w.:-]{1,160}$/u.test(sourceId) || ids.has(sourceId) || sourceId.startsWith("note-") ||
        !flags.has(featureId) || !/^[a-z][a-z0-9_.-]{0,99}$/u.test(featureId) || typeof approved !== "boolean" || (!testing && !summary) ||
        (approved && !summary) || (summary && launches.has(featureId)) ||
        Object.keys(entry).some(k => !["sourceId", "featureId", "testing", "summary", "approved"].includes(k))) {
      throw new Error("Invalid or duplicate feature note in " + catalog);
    }
    // A reviewed summary alone never opts a page in. The registry owns
    // explicit page approvals, including for older selected revisions.
    const pages = (flags.get(featureId).highlights ?? []).filter(page => page.approval).map(page => page.id);
    if (approved && pages.length) entry.highlights = pages;
    ids.add(sourceId);
    if (summary) launches.add(featureId);
    for (const text of [testing, summary]) {
      if (text === undefined) continue;
      if (/[\u2028\u2029]|\bXEN-\d/u.test(text)) throw new Error("Invalid feature note text in " + catalog);
      shared.parseFragment(catalog, JSON.stringify({ entries: [{ category: "Added", summary: text }] }));
    }
  }
  return entries;
}

export function feedAnchor(appId, sourceId) {
  return hash("sha256", JSON.stringify([appId, sourceId])).slice(0, 32);
}

function line(entry, text, appId = catalog) {
  // Match the opaque anchor in Pipeline's public feed. Local previews have no Apple identity.
  const anchor = "note-" + feedAnchor(appId, entry.sourceId);
  return { category: entry.summary ? "Added" : "Changed", summary: text, anchor };
}

export function devNotes() {
  return featureNotes().map(entry => line(entry, entry.testing ?? entry.summary));
}

// Only a confirmed publication consumes an introduction. Project the private
// history down to build identities for the exact approved pages in this edition.
function firstHighlights(snapshot, entries, publications) {
  const internal = snapshot.variant === "internalOnly";
  const first = [];
  for (const { featureId, sourceId, highlights = [] } of entries) {
    if (!snapshot.included.includes(featureId)) continue;
    for (const id of highlights) {
      const rows = publications.filter(p => (internal ? p.channel === "internal" : ["beta", "store"].includes(p.channel)) &&
        p.delta.some(n => n.featureId === featureId && n.sourceId === sourceId && n.highlights?.includes(id)));
      if (rows.length) {
        const [{ version, number }] = rows.sort((a, b) =>
          a.version.localeCompare(b.version, "en", { numeric: true }) || Number(a.number) - Number(b.number));
        first.push({ featureId, id, version, number });
      }
    }
  }
  return first;
}

export function projectEdition(snapshot, entries, preview) {
  const { id, runId, version, number, variant, included, repository } = snapshot;
  const internal = variant === "internalOnly";
  const edit = preview?.edit;
  const expected = { snapshotId: id, runId, version, number, variant, included };
  if (repository !== REPO || preview?.snapshotId !== id || !Number.isSafeInteger(edit?.revision) || edit.revision < 1 ||
      !Number.isSafeInteger(preview.revision) || edit.revision > preview.revision || preview.verified !== false ||
      !Object.entries(expected).every(([key, value]) => isDeepStrictEqual(edit[key], value)) ||
      !isDeepStrictEqual(edit.entries.map(row => ({ highlights: [], ...row })),
        entries.map(row => ({ highlights: [], ...row })))) {
    throw new Error("Pipeline edition differs from the frozen build or reviewed sources");
  }
  const catalogById = new Map(entries.map(row => [row.sourceId, row]));
  function select(rows) {
    const seen = new Set();
    // Ordinary entries retain Git range semantics, grouping and existing fix anchors.
    return rows.filter(row => row.featureId !== undefined).map(({ sourceId, featureId, text }) => {
      const source = catalogById.get(sourceId);
      const approved = source?.approved && source.summary;
      const copy = internal ? source?.testing ?? approved : approved;
      if (!copy || copy !== text || source.featureId !== featureId || !included.includes(featureId) || seen.has(sourceId)) {
        throw new Error("Ineligible or unapproved Pipeline release note");
      }
      seen.add(sourceId);
      return line(source, copy, snapshot.appId);
    });
  }
  const view = internal ? preview.internal : preview.beta;
  const tester = select(view.delta);
  const installed = select(view.versionNotes);
  const store = internal ? installed : select(preview.store.storeNotes);
  if (tester.some(row => !installed.some(n => n.anchor === row.anchor) || !store.some(n => n.anchor === row.anchor))) {
    throw new Error("Incomplete Pipeline edition");
  }
  const highlights = [];
  for (const { featureId, sourceId, highlights: ids = [] } of entries) {
    if (!included.includes(featureId)) continue;
    for (const page of ids) {
      const prior = preview.firstHighlights?.find(row => row.featureId === featureId && row.id === page);
      const launch = view.delta.find(row => row.sourceId === sourceId && row.featureId === featureId);
      if (prior) highlights.push(prior);
      else if (launch?.highlights?.includes(page)) highlights.push({ featureId, id: page, version, number });
    }
  }
  return { revision: edit.revision, tester, installed, store, highlights };
}

export async function frozenNotes(identity, snapshot, installed, context) {
  const entries = featureNotes(identity.sha);
  if (!entries.length && !snapshot.included.length) return { tester: [], installed: [], store: [] };
  if (snapshot.included.some(id => !entries.some(e => e.featureId === id &&
      (e.approved || (identity.variant && e.testing))))) throw new Error("Missing approved feature notes");
  for (const { anchor: sourceId, summary } of installed) {
    if (!sourceId) throw new Error("Missing ordinary note identity");
    entries.push({ sourceId, summary, approved: true });
  }
  if (entries.length > 200) throw new Error("Pipeline edition exceeds 200 notes");
  const read = () => uploadReceipt(identity, context, undefined, "edition");
  let preview = await read();
  if (!preview) {
    // Only the trusted editorial publisher can supply the preview. Never put a
    // flagOwner credential in the workflow or read today's edition on retry.
    await uploadReceipt(identity, context, { identity, snapshot, entries }, "request");
    console.log("Waiting for the editorial publisher:", identity.tag, identity.number, identity.variant || "release", identity.sha);
    const wait = context.wait ?? delay;
    for (let attempt = 0; !preview && attempt < 20; attempt++) {
      await wait(10_000);
      preview = await read();
    }
    if (!preview) throw new Error("Missing Pipeline edition. Stage the private request and retry the original run.");
  }
  return projectEdition(snapshot, entries, preview);
}

// Run by the scoped editorial publisher, outside Actions. The create-only
// request contains the checkout's exact edition, including withheld summaries.
export async function stageNotes(identity, context, api) {
  const request = await uploadReceipt(identity, context, undefined, "request");
  if (!isDeepStrictEqual(request?.identity, identity)) throw new Error("Missing or conflicting edition request");
  if (await uploadReceipt(identity, context, undefined, "edition")) return;
  const { snapshot, entries } = request;
  if (snapshot.repository !== REPO || snapshot.sha !== identity.sha || snapshot.number !== identity.number ||
      snapshot.version !== identity.tag.slice(1) || snapshot.variant !== (identity.variant ? "internalOnly" : "distribution") ||
      snapshot.bundleId !== identity.bundleId || snapshot.platform !== identity.platform) {
    throw new Error("Edition request differs from the selected build");
  }
  const { runId, id: snapshotId } = snapshot;
  const path = "?repository=" + encodeURIComponent(REPO) + "&runId=" + encodeURIComponent(runId);
  const read = async () => {
    const result = await api(path);
    if (result.snapshotId !== snapshotId || result.verified !== false) throw new Error("Wrong or already verified Pipeline build");
    return result;
  };
  let preview = await read();
  if (!preview.edit) {
    const saved = await api("", { repository: REPO, runId, snapshotId, entries, expectedRevision: preview.revision,
      requestId: "xenon-notes-" + snapshotId, reason: "Stage reviewed Xenon notes for build " + identity.number });
    preview = await read();
    if (saved.revision !== preview.edit?.revision || !isDeepStrictEqual(saved.audit, preview.edit)) {
      throw new Error("Pipeline edition changed while staging");
    }
  }
  if (entries.some(row => row.highlights?.length && snapshot.included.includes(row.featureId))) {
    const history = await api("/history?repository=" + encodeURIComponent(REPO));
    if (history.revision !== preview.revision || !Array.isArray(history.publications)) {
      throw new Error("Pipeline history changed while staging");
    }
    preview.firstHighlights = firstHighlights(snapshot, entries, history.publications);
  }
  projectEdition(snapshot, entries, preview);
  await uploadReceipt(identity, context, preview, "edition");
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const [, , command, tag, number, variant, sha] = process.argv;
  if (command === "check") {
    featureNotes();
  } else {
    const { PIPELINE_ORIGIN: origin, PIPELINE_TOKEN: token, GITHUB_TOKEN: github, GITHUB_ACTIONS: actions } = process.env;
    const version = tag?.slice(1).split("-")[0];
    if (actions || command !== "stage" || !token || !github || !origin?.startsWith("https://") ||
        new URL(origin).origin !== origin || !SHA_RE.test(sha) || !SEMVER_RE.test(version) ||
        !/^[1-9]\d*$/u.test(number) || !["internal", "release"].includes(variant)) {
      throw new Error("Expected a scoped publisher and stage TAG NUMBER internal|release SHA");
    }
    const { fetchReleases } = await import("../../site/build.mjs");
    await stageNotes({ bundleId: "dev.kil.xenon", platform: "IOS", version, number, sha, tag,
      variant: variant === "internal" ? variant : "" }, { releases: await fetchReleases() }, async (path, body) => {
      const response = await fetch(origin + "/api/release-notes" + path, {
        method: body ? "POST" : "GET", redirect: "error", signal: AbortSignal.timeout(30_000),
        headers: { authorization: "Bearer " + token, "content-type": "application/json" }, body: JSON.stringify(body),
      });
      if (!response.ok) throw new Error("Pipeline edition HTTP " + response.status);
      return response.json();
    });
  }
}
