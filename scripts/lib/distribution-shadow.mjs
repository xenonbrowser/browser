// Private operator report. Neither side of this comparison has a write client.
import { hash } from "node:crypto";
import { isDeepStrictEqual as equal } from "node:util";
import release from "@maudecode/ci/lib/release.js";
import { REPO } from "../../site/repository.mjs";
import { consistentDistribution, distribution, history, plainNotes, publication, unpack } from "../../site/distribution.mjs";
import { parseReleaseBody } from "../../site/changelog.mjs";
import { checkProducts, publicationRecord, verifyInputs } from "../archive-notes.mjs";
import { bundleId, byVersion, fixEvidence } from "../distribution.mjs";
import { receiptHistory } from "../upload-receipts.mjs";
import { git } from "./cli.mjs";
import { planAt, withHighlights } from "./features.mjs";
import { feedAnchor, projectEdition } from "./pipeline-notes.mjs";

const digest = value => hash("sha256", JSON.stringify(value));
const key = row => row.version + "/" + row.number;
const date = value => new Date(value).toISOString();

export async function readShadow({ PIPELINE_ORIGIN: origin, PIPELINE_TOKEN: token, PIPELINE_CHANGELOG: feed, GITHUB_TOKEN }) {
  if (!token || !GITHUB_TOKEN || !origin?.startsWith("https://") || new URL(origin).origin !== origin ||
      !/^[a-z][a-z0-9-]{0,62}$/u.test(feed ?? "")) throw new Error("Configure the read-only Pipeline and GitHub comparison inputs");
  const get = async (path, query = "") => {
    const publicRead = path.startsWith("/changelog/");
    const url = publicRead ? path : "/api/" + path + "?repository=" + encodeURIComponent(REPO) + query;
    const response = await fetch(origin + url, { redirect: "error", cache: "no-store", signal: AbortSignal.timeout(30000),
      headers: publicRead ? {} : { authorization: "Bearer " + token } });
    if (!response.ok) throw new Error("Read " + path + " failed: HTTP " + response.status);
    return response.json();
  };
  const archives = [];
  const { builds } = await get("releases/builds");
  for (const row of builds.filter(b => b.variant && b.variant !== "dev" && b.verified)) {
    const { detail } = await get("releases/builds", "&build=" + encodeURIComponent(row.key));
    if (detail.key !== row.key || !detail.archive) throw new Error("Refresh Pipeline archive " + row.key);
    archives.push(detail.archive);
  }
  return { origin, slug: feed, archives, flags: await get("feature-flags"), notes: await get("release-notes/history"),
    feed: await get("/changelog/v1/" + feed), distribution: await get("distribution") };
}

function checkFlags(head, flags, differences) {
  const plan = planAt(head);
  const hold = plan.get("SYNC")?.decision.hold;
  if (hold?.activation !== "XEN-767") differences.push("Restore the reviewed Sync owner hold");
  if (flags.repository !== REPO || flags.status !== "current" || flags.head !== head ||
      !Number.isSafeInteger(flags.revision) || flags.revision < 1 || !equal(flags.builds?.internalOnly, []) ||
      !equal(flags.builds?.distribution, [])) differences.push("Reconcile Pipeline declarations and both excluded audiences at " + head);
  const current = flags.flags.filter(row => !row.retired);
  const pending = [...plan.values()].filter(row => !row.feature.resolution);
  if (current.length !== pending.length) differences.push("Unexpected active Pipeline declarations");
  for (const { feature, decision } of pending) {
    const id = feature.id.toLowerCase();
    const row = current.find(item => item.id === id);
    if (!row || row.activationTicket !== feature.activation || row.availability !== "dev" ||
        row.hold !== (decision.hold?.reason ?? decision.deferral?.reason ?? null)) {
      differences.push(id + ": reconcile declaration, decision and owner hold");
    }
  }
  if (hold && !current.find(row => row.id === "sync")?.hold) {
    return { repository: REPO, featureId: "sync", action: "hold", reason: hold.reason,
      expectedRevision: flags.revision, requestId: "xenon-sync-hold-" + flags.revision };
  }
}

// Compare only saved evidence. Never render an old build from today's checkout.
function checkReceipt(saved, build, remote, appId, differences) {
  const label = build.tag + " build " + build.number + ": ";
  if (!saved) {
    if (remote || build.pending) differences.push(label + "recover the original private receipt");
    return null;
  }
  const { archive, products, preview } = saved;
  const { identity, features, snapshot, edition } = archive;
  verifyInputs(archive);
  const published = build.publicAt || build.storeAt;
  if (identity.sha !== build.sha || identity.tag !== build.tag || identity.variant && published) {
    differences.push(label + "conflicting private identity or audience");
  }
  if (!identity.variant) {
    const expected = published ? unpack([structuredClone(archive.current)])[0] : publicationRecord(archive);
    if (expected.store !== build.store || !!expected.pending !== !!build.pending ||
        ["notes", "delta"].some(k => build[k] !== expected[k] && plainNotes(build[k]) !== expected[k])) {
      differences.push(label + "private notes, Store base or anchors differ");
    }
  }
  if (features || snapshot) checkProducts(archive, products);
  if (!snapshot) {
    if (remote) differences.push(label + "unexpected Pipeline archive");
    return features?.map(({ feature, decision }) => ({ id: feature.id, decision: decision.decision })) ?? null;
  }
  if (edition?.revision && (!preview || !equal(edition, projectEdition(snapshot, preview.edit.entries, preview)))) {
    differences.push(label + "restore original edition and highlight evidence");
  }
  const included = features.filter(row => !row.feature.resolution && row.decision.decision === "include")
    .map(row => row.feature.id.toLowerCase()).sort();
  const plain = features.map(({ highlights, ...row }) => row);
  if (snapshot.version !== identity.tag.slice(1) || snapshot.number !== identity.number ||
      snapshot.bundleId !== bundleId || snapshot.platform !== "IOS" ||
      snapshot.appId !== appId || snapshot.repository !== REPO || snapshot.sha !== identity.sha ||
      snapshot.variant !== (identity.variant ? "internalOnly" : "distribution") ||
      !equal(snapshot.included, included) || !equal(features, withHighlights(plain, snapshot, edition)) ||
      !equal(remote, { snapshot, receipt: products.receipt })) differences.push(label + "frozen flags, highlights or product receipt differ");
  return snapshot.flags.map(({ id, included }) => ({ id, included }));
}

function noteItems(markdown) {
  return parseReleaseBody(markdown).sections.flatMap(s => s.items);
}

// The feed uses opaque anchors even for ordinary Git fragments. Keep the old
// anchor as the fix target and verify the translation against the private edition.
function checkFeed(shadow, rows, differences) {
  const { notes, feed, distribution: { appId } } = shadow;
  const project = ({ sourceId, text, highlights }) => ({
    anchor: feedAnchor(appId, sourceId), text, highlights: highlights ?? [],
  });
  const transitions = new Map();
  const seen = new Set();
  for (const p of notes.publications) {
    const row = rows.get(key(p));
    const archive = row?.saved?.archive;
    const channel = p.channel;
    const at = row?.apple?.[channel === "beta" ? "publicAt" : channel + "At"];
    const label = key(p) + " " + channel;
    const edit = notes.edits.find(e => e.snapshotId === p.snapshotId && e.revision === p.revision);
    if (seen.has(label) || !["internal", "beta", "store"].includes(channel) || !at || date(at) !== date(p.releasedAt) ||
        !archive?.snapshot || archive.snapshot.id !== p.snapshotId || row.apple.id !== p.appleBuildId ||
        !edit || edit.revision !== archive.edition?.revision || !equal(edit.included, archive.snapshot.included)) {
      differences.push(label + ": verify publication, audience and frozen edition");
      continue;
    }
    seen.add(label);
    const preview = row.saved.preview;
    const internal = channel === "internal";
    if (!equal(edit, preview?.edit)) differences.push(label + ": private editorial revision changed");
    const staged = internal ? preview?.internal : preview?.[channel];
    for (const field of ["delta", "versionNotes", ...(channel === "store" ? ["storeNotes"] : [])]) {
      // Ordinary fragments have independent Git ranges. Feature copy and page
      // approvals, including omissions, must match the exact frozen audience.
      const launches = entries => entries?.filter(n => n.featureId);
      // Store promotion does not repeat an introduction already shown in this beta.
      const promoted = channel === "store" && field === "delta" &&
        notes.publications.some(other => other.snapshotId === p.snapshotId && other.channel === "beta");
      if (!equal(launches(p[field]), promoted ? [] : launches(staged?.[field]))) {
        differences.push(label + ": " + field + " feature notes or highlights differ");
      }
    }
    if (p.delta.some(n => !p.versionNotes.some(other => equal(n, other)))) differences.push(label + ": unexpected delta copy");
    if (internal) continue;
    if (archive.identity.variant || !(channel === "beta" ? row.build.publicAt : row.build.storeAt)) {
      differences.push(label + ": private build in public history");
    }
    if (channel === "store" && !Array.isArray(p.storeNotes)) {
      differences.push(label + ": missing cumulative Store publication notes");
      continue;
    }
    for (const [field, entries] of [["delta", p.versionNotes], ...(channel === "store" ? [["notes", p.storeNotes]] : [])]) {
      const lines = noteItems(row.build[field]);
      const expected = entries.map(note => ({
        anchor: note.featureId ? "note-" + feedAnchor(appId, note.sourceId) : note.sourceId, text: note.text,
      }));
      const sort = (a, b) => a.anchor.localeCompare(b.anchor);
      if (lines.some(n => !n.anchor) || !equal(lines.map(({ anchor, text }) => ({ anchor, text })).sort(sort), expected.sort(sort))) {
        differences.push(label + ": " + field + " copy or fix anchors differ");
      }
    }
    for (const note of [...p.delta, ...p.versionNotes, ...p.storeNotes ?? []]) {
      const pages = note.featureId && archive.features.find(f => f.feature.id.toLowerCase() === note.featureId)?.highlights;
      if (note.featureId && !archive.snapshot.included.includes(note.featureId) ||
          note.highlights?.some(id => !pages?.some(page => page.id === id))) differences.push(label + ": unapproved feature or highlight");
    }
    const list = transitions.get(p.version) ?? [];
    list.push({ number: p.number, channel, releasedAt: p.releasedAt, delta: p.delta.map(project),
      entries: channel === "store" ? p.storeNotes : p.versionNotes });
    transitions.set(p.version, list);
  }
  for (const [id, { saved, apple }] of rows) {
    if (!saved?.archive.edition?.revision) continue;
    if (!equal(notes.edits.findLast(edit => edit.snapshotId === saved.archive.snapshot.id), saved.preview?.edit)) {
      differences.push(id + ": current editorial revision differs from the private receipt");
    }
    for (const [channel, at] of [["beta", apple.publicAt], ["store", apple.storeAt], ["internal", apple.internalAt]]) {
      if (at && !seen.has(id + " " + channel)) differences.push(id + ": missing " + channel + " publication");
    }
  }
  const versions = [];
  const destinations = new Map();
  for (const [version, list] of transitions) {
    list.sort((a, b) => Number(a.number) - Number(b.number));
    const { number, channel, releasedAt, entries } = list.findLast(row => row.channel === "store") ?? list.at(-1);
    const selected = feed.versions.find(v => v.version === version);
    const actual = Map.groupBy(Array.isArray(selected?.notes) ? selected.notes : [], n => n?.anchor);
    const label = version + "/" + number + " " + channel;
    const targets = new Map();
    const notes = entries.map(entry => {
      const note = project(entry);
      const matches = actual.get(note.anchor) ?? [];
      if (matches.length !== 1 || !equal(matches[0], note)) {
        const reason = !matches.length ? "missing" : matches.length > 1 ? "ambiguous" : "changed";
        const copy = channel === "store" ? "cumulative Store" : "version";
        differences.push(label + ": " + reason + " " + copy + " note " + note.anchor);
      } else if (!entry.featureId) {
        targets.set(entry.sourceId, note.anchor);
      }
      return note;
    });
    destinations.set(version, targets);
    versions.push({ version, number, channel, releasedAt, notes, history: list.map(({ entries, ...row }) => row) });
  }
  versions.sort((a, b) => b.version.localeCompare(a.version, "en", { numeric: true }));
  if (!equal(feed, { schema: 1, versions })) differences.push("Check public feed selection, history, approved notes, anchors and private fields");
  return destinations;
}

export async function compareDistribution({ apple, api, buildsFor, releases, request, token, shadow, rollout }) {
  const { distribution: observer, flags, archives } = shadow;
  const head = git(["rev-parse", "--verify", "refs/remotes/origin/main"]);
  const differences = [];
  const identity = { repository: REPO, appId: apple.app, bundleId, platform: "IOS", storefront: "us",
    groupId: apple.groupId, groupEnabled: apple.enabled };
  for (const [name, expected] of Object.entries(identity)) {
    if (observer[name] !== expected) differences.push("Check observer " + name);
  }
  const hold = checkFlags(head, flags, differences);
  const privateRows = await receiptHistory({ releases, request, token });
  const saved = new Map(privateRows.map(row => [key(row.archive.identity), row]));
  const remote = new Map(archives.map(row => [key(row.snapshot), row]));
  const observed = new Map(observer.builds.map(row => [key(row), row]));
  if (saved.size !== privateRows.length || remote.size !== archives.length || observed.size !== observer.builds.length ||
      new Set(observer.builds.map(b => b.id)).size !== observer.builds.length) differences.push("Resolve conflicting build identities");

  const tags = releases.filter(r => !r.draft && release.parseVersion(r.tag_name)).map(r => {
    const builds = history(r);
    if (!builds.length) differences.push(r.tag_name + ": review missing historical build mapping");
    return { tag: r.tag_name, builds };
  });
  const all = tags.flatMap(row => row.builds);
  const fixes = fixEvidence(releases);
  if (!all.length || !consistentDistribution(all, { allowLegacy: true })) differences.push("Reconcile the GitHub distribution snapshot");
  const newest = all.filter(b => b.publicAt || b.storeAt).sort(byVersion).at(-1);
  const candidates = new Map(all.map(b => [key(b), b]));
  if (candidates.size !== all.length) differences.push("Conflicting GitHub build mappings");
  for (const [id, { archive }] of saved) {
    // An abandoned reservation is not an upload. A matching Apple build is required.
    if (!observed.get(id)?.valid) continue;
    if (archive.identity.variant) {
      if (candidates.has(id)) differences.push(id + ": internal build also in GitHub history");
      else candidates.set(id, archive.identity);
    } else if (!candidates.has(id)) differences.push(id + ": missing public release cursor");
  }
  for (const b of observer.builds) {
    if ((b.valid || b.mapping || b.publicAt || b.storeAt || b.internalAt) && !candidates.has(key(b))) {
      differences.push(key(b) + ": no Xenon mapping for Apple build " + b.id);
    }
  }
  for (const id of remote.keys()) if (!candidates.has(id)) differences.push(id + ": unpaired Pipeline archive");
  const records = [], builds = [], visible = [];
  const rows = new Map(), trains = new Map();
  for (const [id, build] of candidates) {
    const { version, number, sha, tag, publicAt, storeAt } = build;
    const label = tag + " build " + number + ": ";
    const problem = field => differences.push(label + "check " + field);
    const b = observed.get(id);
    if (!trains.has(version)) {
      const train = await buildsFor(version);
      for (const row of train) {
        if (row.attributes.processingState === "VALID" && !observed.has(version + "/" + row.attributes.version)) {
          differences.push(version + "/" + row.attributes.version + ": Apple build missing from observer");
        }
      }
      trains.set(version, train);
    }
    const matches = trains.get(version).filter(r => r.attributes.version === number && r.attributes.processingState === "VALID");
    if (!b?.valid || !b.present || matches.length !== 1 || b.id !== matches[0].id) {
      problem("Apple ID, version, number and valid build mapping");
      continue;
    }
    const source = build.variant ? "receipt/" + tag + "/" + number : "github/" + tag + "/" + number;
    const record = { id: b.id, version, number, sha, source, tag };
    for (const [field, value] of [["publicAt", publicAt], ["storeAt", storeAt]]) {
      if (value && Date.parse(value) <= Date.now()) record[field] = value.includes("T") ? value : date(value);
      else if (value) problem(field);
      if (b[field] && (!value || field === "storeAt" && Date.parse(b[field]) !== Date.parse(value))) problem(field);
    }
    records.push(record);
    if (!b.mapping) problem("missing mapping");
    else for (const field of new Set([...Object.keys(record), ...Object.keys(b.mapping)])) {
      if (record[field] !== b.mapping[field]) problem("mapping " + field);
    }

    const attributes = matches[0].attributes;
    const active = attributes.expired === false && (!attributes.expirationDate || Date.parse(attributes.expirationDate) > Date.now());
    const detail = active && (await api("GET", "/v1/builds/" + b.id + "/buildBetaDetail")).data?.attributes;
    const store = apple.stores.get(version);
    const inGroup = apple.enabled && apple.members.has(b.id);
    const channels = { inGroup, internalActive: active && detail?.internalBuildState === "IN_BETA_TESTING",
      publicActive: active && inGroup && detail?.externalBuildState === "IN_BETA_TESTING",
      storeActive: store?.id === b.id && !store.replaced };
    for (const [field, expected] of Object.entries(channels)) if (b[field] !== expected) problem(field);
    if (channels.storeActive !== !!build.storeActive || store?.id === b.id && !storeAt ||
        storeAt && store && store.id !== b.id) problem("Store selection");
    if (channels.publicActive && !publicAt || !!build.active !== (channels.publicActive && build === newest)) problem("public availability");
    if (channels.storeActive && Date.parse(store.date) !== Date.parse(storeAt)) problem("Store release date");
    if (channels.storeActive && !observer.selections.some(s => s.live && s.id === b.id && s.version === version && s.number === number)) {
      problem("Store build selection");
    }
    if (channels.internalActive && !b.internalAt) problem("internal confirmation");
    const proof = saved.get(id);
    let decisions;
    try {
      decisions = checkReceipt(proof, build, remote.get(id), apple.app, differences);
    } catch (error) {
      problem("original private evidence: " + error.message);
    }
    rows.set(id, { saved: proof, apple: b, build });
    builds.push({ id: b.id, version, number, ...channels, internalAt: b.internalAt, publicAt: b.publicAt, storeAt: b.storeAt,
      flags: decisions, receipt: proof?.archive.proof.inputs ?? null, notes: digest([build.notes, build.delta]) });
  }
  for (const [version, store] of apple.stores) {
    if (!records.some(r => r.version === version && r.id === store.id && r.storeAt)) differences.push(version + ": unmapped Store selection");
  }
  if (observer.selections.some(s => s.uncertainty || s.live && !builds.some(b => b.id === s.id && b.storeActive))) {
    differences.push("Resolve uncertain Store selection");
  }
  for (const { tag, builds } of tags) {
    if (builds.some(b => b.tag !== tag || b.version !== tag.slice(1).split("-")[0])) differences.push(tag + ": conflicting release tag");
    const selected = distribution(builds, tag);
    if (selected) {
      const { body, ...info } = selected;
      const feedVersion = shadow.feed.versions.find(v => v.version === tag.slice(1));
      if (feedVersion && (feedVersion.number !== info.number || feedVersion.channel !== (info.storeAt ? "store" : "beta"))) {
        differences.push(tag + ": public feed would change the visible build");
      }
      visible.push({ tag, ...info, source: feedVersion ? "feed" : "legacy", notes: digest(body),
        anchors: noteItems(body).map(n => n.anchor).filter(Boolean) });
    }
  }
  const destinations = checkFeed(shadow, rows, differences);
  // Keep original byte-for-byte notes and anchors for pre-edition history.
  // Only substitute the mapped identities and dates, then ask the real fix consumer.
  const projected = tags.filter(row => row.builds.length).map(({ tag, builds }) => ({
    tag_name: tag, ...publication(builds.map(b => {
      const mapping = observed.get(key(b))?.mapping;
      if (!mapping) return b;
      const restored = field => Date.parse(mapping[field]) === Date.parse(b[field]) ? b[field] : mapping[field];
      return { ...b, sha: mapping.sha, publicAt: restored("publicAt"), storeAt: restored("storeAt") };
    })),
  }));
  if (!equal(fixes, fixEvidence(projected))) differences.push("Check mapped fix links, milestones and live availability");
  const links = fixes.changes.flatMap(change => change.builds.filter(b => b.available).map(b => {
    const link = { pr: change.pr, channel: b.channel, version: b.version, number: b.number, anchors: b.hostedAnchors };
    // The first available build can differ from the one displayed at its version URL.
    const targets = destinations.get(b.version);
    if (targets) {
      link.destinations = [];
      for (const anchor of b.hostedAnchors) {
        const target = targets.get(anchor);
        if (target) link.destinations.push({ anchor, feedAnchor: target });
        else differences.push(b.version + ": verify selected fix destination for PR #" + change.pr + " " + anchor);
      }
    }
    return link;
  }));
  if (!observer.fresh || observer.reading || observer.problem || !(Date.parse(observer.verifiedAt) <= Date.now()) ||
      !(Date.now() < Date.parse(observer.nextReadAt))) differences.push("Refresh stale Pipeline observation");
  const report = { schema: 1, head, ...identity, verifiedAt: observer.verifiedAt, nextReadAt: observer.nextReadAt,
    records, builds, visible, links, hold, differences };
  report.digest = digest([report, tags, shadow, privateRows.map(({ archive, products, preview }) => [archive.proof.inputs, products, preview])]);
  if (rollout && (digest(rollout.report ?? null) !== digest({ ...report, writer: "xenon" }) ||
      rollout.authorization !== report.digest)) differences.push("Approve a fresh clean comparison for these exact inputs");
  return { ...report, writer: rollout && !differences.length ? "pipeline" : "xenon" };
}
