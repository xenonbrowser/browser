// Private operator report. Neither side of this comparison has a write client.
import { hash } from "node:crypto";
import { isDeepStrictEqual as equal } from "node:util";
import release from "@maudecode/ci/lib/release.js";
import { REPO } from "../../site/repository.mjs";
import { consistentDistribution, distribution, history, plainNotes, publication, unpack } from "../../site/distribution.mjs";
import { normalizeReleases, parseReleaseBody, sourceLinks } from "../../site/changelog.mjs";
import { checkProducts, publicationRecord, verifyInputs } from "../archive-notes.mjs";
import { bundleId, byVersion, fixEvidence } from "../distribution.mjs";
import { buildSources } from "../release-notes.mjs";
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
  const { builds, observer, repository } = await get("releases/builds");
  for (const row of builds.filter(b => b.variant && b.variant !== "dev" && b.verified)) {
    const { detail } = await get("releases/builds", "&build=" + encodeURIComponent(row.key));
    if (detail.key !== row.key || !detail.archive) throw new Error("Refresh Pipeline archive " + row.key);
    if (detail.apple && (detail.apple.id !== row.appleId || detail.apple.mapping?.sha !== detail.archive.snapshot.sha)) {
      throw new Error("Conflicting Pipeline Apple identity");
    }
    archives.push(detail.archive);
  }
  const distribution = await get("distribution");
  if (repository !== REPO || !observer || observer.verifiedAt !== distribution.verifiedAt ||
      observer.appId !== distribution.appId || !observer.fresh) throw new Error("Refresh Pipeline build history");
  return { origin, slug: feed, archives, flags: await get("feature-flags"), notes: await get("release-notes/history"),
    feed: await get("/changelog/v1/" + feed), distribution };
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
function checkFeed(shadow, rows, differences, publicOnly = false) {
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
    for (const [channel, at] of [["beta", apple.publicAt], ["store", apple.storeAt], ["internal", !publicOnly && apple.internalAt]]) {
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
  if (!fresh(observer)) differences.push("Refresh stale Pipeline observation");
  const report = { schema: 1, head, ...identity, verifiedAt: observer.verifiedAt, nextReadAt: observer.nextReadAt,
    records, builds, visible, links, hold, differences };
  report.digest = digest([report, tags, shadow, privateRows.map(({ archive, products, preview }) => [archive.proof.inputs, products, preview])]);
  if (rollout && (digest(rollout.report ?? null) !== digest({ ...report, writer: "xenon" }) ||
      rollout.authorization !== report.digest)) differences.push("Approve a fresh clean comparison for these exact inputs");
  if (!rollout || differences.length) return { ...report, writer: "xenon" };
  // Only the successful second comparison can produce the persistent switch.
  // Pin the immutable part of pre-edition history. Availability can still change.
  const handoff = { writer: "pipeline", digest: report.digest, origin: shadow.origin, slug: shadow.slug,
    appId: apple.app, groupId: apple.groupId, legacy: legacyDigest(rows) };
  return { ...report, writer: "pipeline", handoff };
}

function fresh(observer) {
  return observer.fresh === true && !observer.reading && !observer.problem &&
    Date.parse(observer.verifiedAt) <= Date.now() && Date.now() < Date.parse(observer.nextReadAt);
}

function legacyDigest(rows) {
  return digest([...rows.values()].filter(r => !r.saved?.archive.identity.variant && !r.saved?.archive.edition?.revision)
    .map(({ build: b, apple }) => JSON.stringify([b.tag, b.number, b.sha, b.store, b.notes, b.delta,
      apple.id, apple.mapping.source, apple.mapping.publicAt, apple.mapping.storeAt])).sort());
}

export async function pipelineInput(env) {
  if (!env.XENON_DISTRIBUTION) return undefined;
  const handoff = JSON.parse(env.XENON_DISTRIBUTION);
  if (handoff.writer !== "pipeline" || handoff.digest !== env.XENON_ROLLOUT || !/^[a-f0-9]{64}$/u.test(handoff.digest) ||
      handoff.origin !== env.PIPELINE_ORIGIN || handoff.slug !== env.PIPELINE_CHANGELOG) {
    throw new Error("Expected the protected, approved Pipeline handoff");
  }
  return { selected: { handoff }, shadow: await readShadow(env) };
}

// Use the same private receipt and public edition checks as the comparison.
// Never call the Apple client or synthesize an upload from a tag on this path.
export async function pipelineHistory({ selected, shadow }, context) {
  const { handoff } = selected;
  const { distribution: observer, archives, notes } = shadow;
  if (!fresh(observer)) throw new Error("Refresh stale Pipeline observation");
  if (handoff?.writer !== "pipeline" || handoff.origin !== shadow.origin || handoff.slug !== shadow.slug ||
      observer.repository !== REPO || observer.bundleId !== bundleId || observer.platform !== "IOS" ||
      observer.storefront !== "us" || observer.appId !== handoff.appId || observer.groupId !== handoff.groupId ||
      observer.selections.some(s => s.uncertainty)) throw new Error("Unverified Pipeline handoff or Store selection");
  const unique = (list, identify) => {
    const map = new Map(list.map(r => [identify(r), r]));
    if (map.size !== list.length) throw new Error("Ambiguous Pipeline distribution history");
    return map;
  };
  const observed = unique(observer.builds, key);
  unique(observer.builds, b => b.id);
  const saved = unique(await receiptHistory(context), r => key(r.archive.identity));
  const remote = unique(archives, r => key(r.snapshot));
  const rows = new Map(), inclusions = new Map(), differences = [];
  const candidates = context.releases.filter(r => !r.draft && release.parseVersion(r.tag_name)).map(r => {
    const builds = history(r);
    if (!builds.length) throw new Error("Missing build history for " + r.tag_name);
    for (const build of builds) {
      const id = key(build);
      const apple = observed.get(id);
      const mapping = apple?.mapping;
      const proof = saved.get(id);
      if (rows.has(id) || !mapping || mapping.id !== apple.id || key(mapping) !== id ||
          mapping.source !== "github/" + build.tag + "/" + build.number ||
          mapping.sha !== build.sha || mapping.tag !== r.tag_name || build.tag !== r.tag_name ||
          build.version !== r.tag_name.slice(1).split("-")[0] || proof?.archive.identity.variant ||
          remote.get(id)?.snapshot.variant === "internalOnly") throw new Error("Unverified distribution mapping " + id);
      for (const field of ["publicAt", "storeAt"]) {
        const at = mapping[field] ?? apple[field];
        if ((build[field] && Date.parse(build[field]) !== Date.parse(at)) || (at && !(Date.parse(at) <= Date.now())) ||
            (field === "storeAt" && mapping[field] && apple[field] && Date.parse(mapping[field]) !== Date.parse(apple[field]))) {
          throw new Error("Conflicting " + field + " for " + id);
        }
        if (at) build[field] ??= at;
      }
      const live = apple.storeActive || apple.publicActive;
      if (live && (!apple.present || !apple.valid) ||
          apple.publicActive && (!observer.groupEnabled || !apple.inGroup || !build.publicAt) ||
          apple.storeActive && (!build.storeAt || !observer.selections.some(s => s.live && s.id === apple.id && key(s) === id))) {
        throw new Error("Unconfirmed availability for " + id);
      }
      if (proof?.archive.edition?.revision && (build.publicAt && !apple.publicAt || build.storeAt && !apple.storeAt)) {
        throw new Error("Missing confirmed publication " + id);
      }
      if (build.publicAt) build.active = apple.publicActive === true;
      if (build.storeAt) build.storeActive = apple.storeActive === true;
      if (build.pending && (build.publicAt || build.storeAt)) {
        if (!proof?.archive.edition?.revision) throw new Error("Missing public edition " + id);
        const [{ notes, delta }] = unpack([structuredClone(proof.archive.current)]);
        Object.assign(build, { notes, delta });
        delete build.pending;
      }
      checkReceipt(proof, build, remote.get(id), observer.appId, differences);
      const included = new Set();
      for (const { feature, decision } of proof?.archive.features ?? []) {
        if (decision.decision === "include") included.add(feature.id.toLowerCase());
      }
      inclusions.set(id, included);
      rows.set(id, { build, saved: proof, apple });
    }
    if (builds.filter(b => b.storeAt).length > 1) throw new Error("Conflicting Store builds for " + r.tag_name);
    return { release: r, builds };
  });
  if (legacyDigest(rows) !== handoff.legacy) throw new Error("Recompare changed legacy history");
  if (observer.builds.some(b => (b.storeActive || b.publicActive || b.publicAt || b.storeAt ||
      b.mapping?.publicAt || b.mapping?.storeAt) && !rows.has(key(b))) ||
      observer.selections.some(s => s.live && (!rows.get(key(s))?.apple.storeActive || rows.get(key(s)).apple.id !== s.id)) ||
      observer.builds.filter(b => b.storeActive).length > 1) throw new Error("Missing or ambiguous public build");
  // Internal editions have no public release cursor and never enter this projection.
  const publications = notes.publications.filter(p => p.channel !== "internal");
  const destinations = checkFeed({ ...shadow, notes: { ...notes, publications } }, rows, differences, true);
  if (differences.length) throw new Error(differences.join("\n"));
  if (!fresh(observer)) throw new Error("Refresh stale Pipeline observation");
  return { candidates, inclusions, project: releases => projectFeed(releases, shadow.feed, destinations) };
}

// Copy public text from the verified feed, preserving the old fragment IDs,
// PR links and section grouping. Only digest-pinned legacy versions lack an edition.
function projectFeed(releases, feed, destinations) {
  const links = sourceLinks(buildSources(git(["rev-parse", "HEAD"])));
  const versions = normalizeReleases(releases, links).map(row => {
    const { version, number, status, publicBeta, publishedAt, intro, compareUrl } = row;
    const channel = row.storeAt ? "store" : "beta";
    const edition = feed.versions.find(v => v.version === version);
    if (edition && (number !== edition.number || channel !== edition.channel)) throw new Error("Conflicting public edition " + version);
    const sections = row.sections.map(({ title, items }) => ({ title, items: items.map(({ text, anchor, pr }) => {
      if (edition) {
        const target = destinations.get(version).get(anchor) ?? anchor.slice(5);
        const note = edition.notes.find(n => n.anchor === target);
        if (!note || note.text !== text) throw new Error("Missing public note " + version);
        text = note.text;
      }
      return { text, anchor, pr };
    }) }));
    return { version, number, channel, publicBeta, active: status === "testflight", releasedAt: publishedAt,
      sections, intro: edition ? [] : intro, compareUrl };
  });
  return { schema: "xenon-public-v1", versions };
}
