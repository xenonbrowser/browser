// Pipeline owns introduction history. Xenon owns the copy and validates every
// projected line against the selected commit before the shared formatter sees it.
import shared from "@maudecode/ci/lib/notes.js";
import { hash } from "node:crypto";
import { appendFileSync, existsSync, readFileSync } from "node:fs";
import { isDeepStrictEqual } from "node:util";
import { fileURLToPath } from "node:url";
import { git } from "./cli.mjs";
import { firstHighlights } from "./features.mjs";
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
  // Retain the pinned source catalog for old builds. Pipeline rejects new
  // editions referencing an ID that is no longer declared.
  return entries.filter(entry => !flags.get(entry.featureId).resolution?.retirement);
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

// The feature flags decide what ships. A note that is missing or not approved
// only leaves its line out, and the run summary names the feature.
export async function frozenNotes(identity, snapshot, installed, context) {
  const none = { tester: [], installed: [], store: [] };
  const entries = featureNotes(identity.sha);
  if (!context.verified && !entries.length && !snapshot.included.length) return none;
  const unnoted = snapshot.included.filter(id => !entries.some(e => e.featureId === id &&
    (e.approved || (identity.variant && e.testing))));
  if (unnoted.length && context.summary) {
    appendFileSync(context.summary, "### Included without a release note\n\n" + unnoted.map(id => "- " + id + "\n").join("") +
      "\nAdd an approved summary to `" + catalog + "` before the next build.\n");
  }
  for (const { anchor: sourceId, summary } of installed) {
    if (!sourceId) throw new Error("Missing ordinary note identity");
    entries.push({ sourceId, summary, approved: true });
  }
  if (entries.length > 200) throw new Error("Pipeline edition exceeds 200 notes");
  // Never read today's edition on retry.
  let preview = await uploadReceipt(identity, context, undefined, "edition");
  if (!preview) {
    preview = await saveEdition(snapshot, entries, context.builds);
    if (!preview) return none;
    projectEdition(snapshot, entries, preview);
    await uploadReceipt(identity, context, preview, "edition");
  }
  return projectEdition(snapshot, entries, preview);
}

// The workflow saves the notes of the build it reserved, with the same GitHub
// identity. Null means Pipeline does not watch Apple for this app, so it cannot
// tell who has seen a note.
async function saveEdition(snapshot, entries, { api }) {
  const { id: snapshotId, number } = snapshot;
  let preview = await api("notes");
  if (!preview) return null;
  if (!preview.edit) {
    const saved = await api("notes", { snapshotId, entries, expectedRevision: preview.revision,
      requestId: "xenon-notes-" + snapshotId, reason: "Reviewed Xenon notes for build " + number });
    preview = await api("notes");
    if (saved.revision !== preview?.edit?.revision || !isDeepStrictEqual(saved.audit, preview.edit)) {
      throw new Error("Pipeline edition changed while saving");
    }
  }
  if (entries.some(row => row.highlights?.length && snapshot.included.includes(row.featureId))) {
    const history = await api("notes/history");
    if (history?.revision !== preview.revision || !Array.isArray(history.publications)) {
      throw new Error("Pipeline history changed while saving");
    }
    preview.firstHighlights = firstHighlights(snapshot, entries, history.publications);
  }
  return preview;
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  if (process.argv[2] !== "check") throw new Error("Expected check");
  featureNotes();
}
