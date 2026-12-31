// Only the protected publishing jobs can update existing GitHub releases.
// Apple is read-only. Every event requests the same fresh reconciliation.
import { fileURLToPath } from "node:url";
import { setTimeout as delay } from "node:timers/promises";
import ios from "@maudecode/ci/lib/ios.js";
import git from "@maudecode/ci/lib/release.js";
import { fetchReleases, parseReleaseBody, wantsBuild } from "../site/build.mjs";
import { publicFeed } from "../site/changelog.mjs";
import { REPO, TESTFLIGHT_URL } from "../site/repository.mjs";
import { consistentDistribution, distribution, history, observation, plainNotes, publication } from "../site/distribution.mjs";
import { SHA_RE, git as sourceGit } from "./lib/cli.mjs";
import { planAt } from "./lib/features.mjs";
import { annotateNotes, buildNotes, buildSources, generateReleaseNotes } from "./release-notes.mjs";
import { checkProducts, confirmedNotes, receiptHistory, verifyInputs, xenonBundleId as bundleId } from "./upload-receipts.mjs";

export { bundleId };
const { list } = ios;

async function writeRelease(api, release, changes) {
  const { status, data } = release.id
    ? await api("PATCH", "/releases/" + release.id, changes)
    : await api("POST", "/releases", { tag_name: release.tag_name, ...changes });
  if (![200, 201].includes(status) || data.body !== changes.body || data.prerelease !== changes.prerelease) {
    throw new Error("Failed to record " + release.tag_name + ": HTTP " + status);
  }
  Object.assign(release, data);
}

async function confirmedCopy(build, context) {
  return confirmedNotes(build, context ?? { releases: await fetchReleases() });
}

export async function publish(api, record, previous, context) {
  const { tag, sha, number } = record;
  if (!git.parseVersion(tag) || !record.notes?.trim() || !record.delta?.trim() ||
      !SHA_RE.test(sha) || !/^\d+(?:\.\d+)*$/u.test(number)) throw new Error("Invalid processed build");
  const existing = await api("GET", "/releases/tags/" + tag);
  if (existing.status !== 200 && existing.status !== 404) throw new Error("Cannot read " + tag);
  const release = existing.status === 200 ? existing.data : { tag_name: tag };
  const builds = history(release);
  const known = builds.find(b => b.number === number);
  if (known?.sha === sha) {
    // On a retry after promotion, compare against the exact public copy from
    // the original private receipt, never the pre-publication placeholder.
    const copy = record.pending && (known.publicAt || known.storeAt) ? await confirmedCopy(record, context) : record;
    // A reviewed backfill may have added anchors to a pre-anchor receipt.
    if (["tag", "version", "store"].some(k => known[k] !== record[k]) ||
        ["notes", "delta"].some(k => known[k] !== copy[k] && plainNotes(known[k]) !== copy[k])) {
      throw new Error("Conflicting published archive for " + tag);
    }
    return;
  }
  if (known || (previous ? previous !== builds.at(-1)?.sha : release.id)) {
    throw new Error("Build history changed or needs verified backfill for " + tag);
  }
  if (previous) {
    // Preserve the shared action's tag, ancestry and previous-build guards.
    const cursor = await git.releaseBuild(api, { tag, candidate: sha });
    if (cursor.sha !== previous) throw new Error("TestFlight cursor changed for " + tag);
  } else if (await git.taggedCommit(api, tag) !== sha) throw new Error("Release tag moved");
  await writeRelease(api, release, publication([...builds, record]));
}

export async function xenonApp(api) {
  const apps = (await list(api, "/v1/apps", { "filter[bundleId]": bundleId })).filter(a => a.attributes.bundleId === bundleId);
  if (apps.length !== 1) throw new Error("Cannot identify Xenon");
  return apps[0].id;
}

export function appleClient() {
  return ios.appStoreConnect({ keyId: process.env.APP_STORE_CONNECT_KEY_ID,
    issuerId: process.env.APP_STORE_CONNECT_ISSUER_ID, privateKey: process.env.APP_STORE_CONNECT_PRIVATE_KEY });
}

const storefront = app => json("https://itunes.apple.com/lookup?id=" + app + "&country=us");

// Fail before signing if a store promotion was missed. The current archive
// cannot be corrected later by editing GitHub, unlike the public site.
export async function storeBase(releases, api, lookup = storefront, verified) {
  if (verified) return verified.store;
  api ??= appleClient();
  const app = await xenonApp(api);
  const stores = await storeVersions(api, app, lookup);
  const confirmed = releases.flatMap(history).filter(b => b.storeAt);
  for (const [version, selection] of stores) {
    if (!confirmed.some(b => b.version === version && b.number === selection.number)) {
      throw new Error("Reconcile the selected App Store build before signing " + version);
    }
  }
  return confirmed.sort((a, b) => Date.parse(b.storeAt) - Date.parse(a.storeAt))[0]?.sha ?? null;
}

async function appleSnapshot(api, lookup) {
  const app = await xenonApp(api);
  const groups = (await list(api, "/v1/betaGroups", { "filter[app]": app, "filter[name]": "Public" }))
    .filter(g => g.attributes.name === "Public" && g.attributes.isInternalGroup === false);
  if (groups.length !== 1) throw new Error("Cannot identify the external Public group");
  const group = groups[0];
  const members = new Set((await list(api, "/v1/betaGroups/" + group.id + "/relationships/builds")).map(b => b.id));
  const stores = await storeVersions(api, app, lookup);
  return { app, groupId: group.id, members, stores, enabled: group.attributes.publicLinkEnabled === true &&
    group.attributes.publicLink === TESTFLIGHT_URL };
}

async function storeVersions(api, app, lookup) {
  const versions = await list(api, "/v1/apps/" + app + "/appStoreVersions", { "filter[platform]": "IOS" });
  const stores = new Map();
  for (const row of versions) {
    const { platform, versionString, appVersionState, appStoreState } = row.attributes;
    if (platform !== "IOS") continue;
    const replaced = (appVersionState ?? appStoreState) === "REPLACED_WITH_NEW_VERSION";
    if (!replaced && (appVersionState ? appVersionState !== "READY_FOR_DISTRIBUTION" : appStoreState !== "READY_FOR_SALE")) continue;
    const build = (await api("GET", "/v1/appStoreVersions/" + row.id + "/build")).data;
    if (replaced) {
      if (!build) throw new Error("Missing historical selection for " + versionString);
      stores.set(versionString, { id: build.id, number: build.attributes.version, replaced });
      continue;
    }
    const result = await lookup(app);
    const live = result.results.find(r => String(r.trackId) === app && r.bundleId === bundleId && r.version === versionString);
    if (!build || !live || !Number.isFinite(Date.parse(live.currentVersionReleaseDate)) ||
        Date.parse(live.currentVersionReleaseDate) > Date.now()) throw new Error("Waiting for storefront: " + versionString);
    stores.set(versionString, { id: build.id, number: build.attributes.version, date: live.currentVersionReleaseDate });
  }
  return stores;
}

// Historical records have no release-time number. Match Apple's upload file
// convention to the immutable git tag and the optional shared rebuild cursor.
// Never infer external testing or store dates from upload or review timestamps.
async function backfill(api, github, release, app, version, evidence, releases) {
  const tag = release.tag_name;
  const original = await git.taggedCommit(github, tag);
  const marker = await git.releaseBuild(github, { tag });
  const uploads = await list(api, "/v1/apps/" + app + "/buildUploads", {
    "filter[cfBundleShortVersionString]": version, "filter[platform]": "IOS",
  });
  const builds = [];
  for (const upload of uploads) {
    if (upload.attributes.state?.state !== "COMPLETE") continue;
    const files = await list(api, "/v1/buildUploads/" + upload.id + "/buildUploadFiles");
    const number = upload.attributes.cfBundleVersion;
    const source = files.map(f => f.attributes.fileName.match(/^([a-f0-9]{40})\.ipa$/u)?.[1]).filter(Boolean);
    if (!source.length) continue;
    const sha = source[0];
    const proof = evidence.find(e => e.tag === tag && e.sha === sha && e.number === number);
    if (source.length !== 1 || (!proof && sha !== original && sha !== marker.sha)) throw new Error("Unverified upload " + number);
    if (proof?.store && !SHA_RE.test(proof.store)) throw new Error("Invalid previous store commit");
    for (const date of [proof?.publicAt, proof?.storeAt]) {
      if (date && !(Date.parse(date) <= Date.now())) throw new Error("Invalid publication date");
    }
    const store = proof?.store ?? null;
    const delta = sha === marker.sha ? release.body.replace(/<!-- testflight-build:.*? -->\s*$/u, "").trim()
      : generateReleaseNotes({ sha, tag });
    if (!delta) throw new Error("Missing release notes");
    builds.push({ tag, version, number, sha, store, ...buildNotes({ sha, tag, store, delta, releases }),
      ...(proof?.publicAt && { publicAt: proof.publicAt }), ...(proof?.storeAt && { storeAt: proof.storeAt }) });
  }
  builds.sort((a, b) => ios.compareNumbers(a.number, b.number));
  if (!original || builds[0]?.sha !== original || builds.at(-1)?.sha !== marker.sha ||
      (marker.number && builds.at(-1).number !== marker.number)) throw new Error("Ambiguous tag or rebuild mapping");
  return builds;
}

export const byVersion = (a, b) => ios.compareNumbers(a.version, b.version) || ios.compareNumbers(a.number, b.number);

// Pipeline publishes only confirmed audiences. Use the exact numbered receipt
// for Xenon formatting and links, leaving earlier public releases intact.
async function fromFeed(feed, releases, context) {
  const candidates = releases.filter(r => !r.draft && git.parseVersion(r.tag_name))
    .map(release => ({ release, builds: history(release) })).filter(c => c.builds.length);
  const versions = new Map(candidates.map(c => [c.release.tag_name.slice(1), c.builds]));
  for (const version of feed.versions) {
    const builds = versions.get(version.version);
    for (const event of version.history) {
      const build = builds?.find(b => b.number === event.number && b.version === version.version && b.tag === "v" + b.version);
      if (!build) throw new Error("Missing release receipt for " + version.version + " build " + event.number);
      const store = event.channel === "store";
      if (store && builds.some(b => b !== build && b.storeAt)) throw new Error("Conflicting Store selection");
      if (build.pending) {
        Object.assign(build, await confirmedCopy(build, { releases, ...context }));
        delete build.pending;
      }
      if (store) build.storeAt ??= event.releasedAt;
      else build.publicAt ??= event.releasedAt;
    }
    for (const build of builds) {
      build.active = version.channel === "beta" && version.active && build.number === version.number;
    }
  }
  const stores = candidates.flatMap(c => c.builds).filter(b => b.storeAt).sort(byVersion);
  for (const build of stores) build.storeActive = build === stores.at(-1);
  return candidates;
}

export async function reconcile({ api, github, releases, lookup, dryRun, evidence, request, token, feed,
  now = new Date().toISOString() }) {
  if (feed) {
    if (evidence) throw new Error("Backfill requires the legacy observer");
    return finishDistribution(await fromFeed(feed, releases, { request, token }), [], github, dryRun);
  }
  const apple = await appleSnapshot(api, lookup);
  const { app, members, stores, enabled } = apple;
  const buildsFor = version => list(api, "/v1/builds", {
    "filter[app]": app, "filter[preReleaseVersion.platform]": "IOS", "filter[preReleaseVersion.version]": version,
  });
  const mapped = new Set();
  const candidates = [];
  const uncertain = [];
  for (const release of releases) {
    if (release.draft || !git.parseVersion(release.tag_name)) continue;
    const version = release.tag_name.slice(1).split("-")[0];
    let builds = history(release);
    const importing = builds.length === 0;
    if (importing) {
      if (!evidence) continue;
      try {
        builds = await backfill(api, github, release, app, version, evidence, releases);
      } catch (error) {
        uncertain.push(release.tag_name + ": " + error.message);
        continue;
      }
    }
    if (evidence && !importing) {
      for (const build of builds) {
        try {
          const marked = buildNotes({ ...build, releases });
          build.notes = annotateNotes(build.notes, marked.notes);
          build.delta = marked.delta;
        } catch (error) {
          uncertain.push(release.tag_name + " build " + build.number + ": " + error.message);
        }
      }
    }
    const rows = await buildsFor(version);
    for (const build of builds) {
      const matches = rows.filter(r => r.attributes.version === build.number && r.attributes.processingState === "VALID");
      if (matches.length !== 1 || build.version !== version || build.tag !== release.tag_name) {
        uncertain.push(release.tag_name + " build " + build.number);
        continue;
      }
      const row = matches[0];
      const store = stores.get(version);
      if (importing && build.storeAt && (!store?.replaced || store.id !== row.id)) {
        uncertain.push("Unverified historical selection for " + version);
      }
      if (store?.id === row.id) {
        mapped.add(version);
        if (store.replaced && !build.storeAt) uncertain.push("Missing publication date for " + version);
        if (builds.some(b => b !== build && b.storeAt)) throw new Error("Conflicting store builds for " + version);
        if (!store.replaced) build.storeAt ??= store.date;
      }
      if (build.storeAt) build.storeActive = store?.id === row.id && !store.replaced;
      let active = false;
      if (members.has(row.id) && !row.attributes.expired && enabled) {
        const detail = await api("GET", "/v1/builds/" + row.id + "/buildBetaDetail");
        active = detail.data.attributes.externalBuildState === "IN_BETA_TESTING";
      }
      if (active) build.publicAt ??= now;
      if (build.publicAt) build.active = active;
      if (build.pending && (build.publicAt || build.storeAt)) {
        if (!active && !(store?.id === row.id && !store.replaced)) throw new Error("Unconfirmed pending distribution");
        Object.assign(build, await confirmedCopy(build, { releases, request, token }));
        delete build.pending;
      }
    }
    candidates.push({ release, builds });
  }
  for (const version of stores.keys()) {
    if (!mapped.has(version)) uncertain.push("Unmapped store version " + version);
  }
  if (evidence) {
    for (const proof of evidence) {
      const candidate = candidates.find(c => c.release.tag_name === proof.tag);
      if (!candidate?.builds.some(b => b.sha === proof.sha && b.number === proof.number)) {
        uncertain.push("Unknown historical build for " + proof.tag);
      }
    }
  }
  return finishDistribution(candidates, uncertain, github, dryRun);
}

async function finishDistribution(candidates, uncertain, github, dryRun) {
  // A still-valid older build can remain in the group after the invitation
  // has moved on. Its public milestone survives, its install link does not.
  const distributed = candidates.flatMap(c => c.builds).filter(b => b.publicAt || b.storeAt);
  const newest = distributed.sort(byVersion).at(-1);
  for (const build of distributed) {
    if (build.active && build !== newest) build.active = false;
  }
  const snapshot = observation(distributed);
  for (const build of distributed) {
    if (build.active || build.storeActive) build.observation = snapshot;
    else delete build.observation;
  }
  const changes = candidates.map(({ release, builds }) => ({ release, next: publication(builds) }));
  const projected = changes.map(({ release, next }) => ({ ...release, ...next }));
  const pending = changes.filter(({ release, next }) => release.body !== next.body || release.prerelease !== next.prerelease);
  if (!dryRun && !uncertain.length) {
    for (const change of pending) await writeRelease(github, change.release, change.next);
  }
  return {
    releases: projected,
    store: distributed.filter(b => b.storeAt).sort((a, b) => Date.parse(b.storeAt) - Date.parse(a.storeAt))[0]?.sha ?? null,
    changes: pending.map(({ release, next }) => ({
      tag: release.tag_name,
      prerelease: next.prerelease,
      builds: history(next).map(({ number, sha, store, publicAt, active, storeAt, storeActive }) =>
        ({ number, sha, store, publicAt, active, storeAt, storeActive })),
    })),
    uncertain,
  };
}

// A build holds a change merged by its commit and not yet removed there.
const contains = (build, change) => change.at <= build.at && build.at < change.end &&
  (!change.gates || change.gates.every(id => build.included?.has(id)));

// People can install a change once the channel's live build holds it. Name the
// first public build that did, so later versions never move the answer.
function firstAvailable(builds, change) {
  const held = builds.filter(b => b.publishedAt && contains(b, change));
  if (!held.some(b => b.live)) return undefined;
  return held.sort((a, b) => Date.parse(a.publishedAt) - Date.parse(b.publishedAt) || byVersion(a, b))[0];
}

// A publisher reads public data only. Never infer availability from a tag,
// a receipt, the rebuild cursor, or the release selected for display.
export function fixEvidence(releases, verifiedArchives) {
  // Retired flags disappear from the snapshot. Their permanent code still
  // has a verified include decision in the archive that shipped it.
  const inclusions = verifiedArchives && new Map(verifiedArchives.map(({ snapshot, features }) => {
    const included = new Set(snapshot.included);
    for (const { feature, decision } of features) {
      if (feature.resolution?.outcome === "activated" && decision.decision === "include") included.add(feature.id.toLowerCase());
    }
    return [snapshot.version + "/" + snapshot.number + "/" + snapshot.sha, included];
  }));
  const main = sourceGit(["rev-parse", "--verify", "refs/remotes/origin/main"]);
  const sources = buildSources(main);
  const commits = new Map();
  const landings = new Map();
  const reverted = new Map();
  const log = sourceGit(["log", "--first-parent", "--reverse", "--format=%H%x00%ct%x00%B%x00", main]).split("\0");
  const now = Date.now();
  for (let i = 0; i + 2 < log.length; i += 3) {
    const sha = log[i].trim();
    commits.set(sha, i);
    // Only the first-parent committer can date a fix. Keep build membership based on ancestry.
    const time = Number(log[i + 1]) * 1000;
    if (time > 0 && time <= now) landings.set(sha, new Date(time).toISOString());
    for (const match of log[i + 2].matchAll(/^This reverts commit ([0-9a-f]{40})\b/gmu)) {
      if (!reverted.has(match[1])) reverted.set(match[1], i);
    }
  }
  const gates = new Map();
  if (inclusions) {
    for (const { feature } of planAt(main).values()) {
      for (const ticket of [feature.owner, feature.activation, ...feature.prerequisites]) {
        const path = "changelog.d/" + ticket + ".json";
        gates.set(path, [...gates.get(path) ?? [], feature.id.toLowerCase()]);
      }
    }
  }
  const changes = sources.map(({ commit, path, pr, entries, edited, invalid, until }) => {
    const end = Math.min(commits.get(until) ?? Infinity, reverted.get(commit) ?? Infinity);
    const state = edited || invalid ? "ambiguous" : end < Infinity ? "removed" : !entries.length ? "skipped" : !pr ? "ambiguous" : "present";
    return { gates: gates.get(path), commit, pr, landedAt: landings.get(commit), fragment: path.slice("changelog.d/".length),
      state, anchors: entries.map(e => e.anchor), builds: [], at: commits.get(commit), end };
  });
  const records = releases.filter(r => !r.draft && git.parseVersion(r.tag_name))
    .map(release => ({ release, builds: history(release) }));
  const all = records.flatMap(r => r.builds);
  const consistent = consistentDistribution(all);
  const noted = markdown => new Set(parseReleaseBody(markdown).sections
    .flatMap(section => section.items.map(item => item.anchor)));
  const channels = { testflight: [], store: [] };
  for (const { release, builds } of records) {
    const hosted = noted(distribution(builds, release.tag_name)?.body);
    for (const build of builds) {
      const { sha, version, number, tag } = build;
      if (tag !== release.tag_name || version !== tag.slice(1).split("-")[0] || !commits.has(sha)) continue;
      const add = (channel, date, active, notes) => {
        const publishedAt = Date.parse(date) <= Date.now() ? date : null;
        channels[channel].push({ channel, version, number, sha, publishedAt, at: commits.get(sha),
          included: inclusions?.get(version + "/" + number + "/" + sha), live: consistent && active === true && publishedAt !== null, notes: noted(notes), hosted });
      };
      add("testflight", build.publicAt, build.active, build.delta);
      add("store", build.storeAt, build.storeActive, build.notes);
    }
  }
  for (const change of changes) {
    for (const builds of Object.values(channels)) {
      const first = ["present", "skipped"].includes(change.state) && firstAvailable(builds, change);
      for (const build of builds) {
        const anchors = contains(build, change) ? change.anchors.filter(anchor => build.notes.has(anchor)) : [];
        if (!anchors.length && build !== first) continue;
        const { channel, version, number, sha, publishedAt, hosted } = build;
        change.builds.push({ channel, version, number, sha, publishedAt, available: build === first,
          anchors, hostedAnchors: anchors.filter(anchor => hosted.has(anchor)) });
      }
    }
  }
  return { main, consistent, changes: changes.map(({ at, end, gates, ...change }) => change) };
}

async function json(url) {
  const response = await fetch(url, { cache: "no-store", signal: AbortSignal.timeout(15000) });
  if (!response.ok) throw new Error("Lookup failed: HTTP " + response.status);
  return response.json();
}

export async function deployIfChanged(releases, served, trigger, wait = delay) {
  const current = async () => {
    const manifest = await served();
    return manifest.latest === (manifest.releases.find(r => r.storeAt)?.version ?? null) &&
      !wantsBuild({ changed: false, releases, published: manifest.releases });
  };
  if (await current()) return false;
  await trigger();
  for (let attempt = 0; attempt < 20; attempt++) {
    await wait(15000);
    if (await current()) return true;
  }
  throw new Error("Deployed changelog did not converge");
}

// Keep drafts available to the receipt reader, never to public consumers.
export async function releaseHistory(env = process.env) {
  const releases = await fetchReleases();
  const verified = env.XENON_PUBLIC_FEED && await reconcile({ releases, dryRun: true, feed: await publicFeed(env.XENON_PUBLIC_FEED) });
  return { releases, verified: verified || undefined };
}

export async function currentFixes(env) {
  const { releases, verified } = await releaseHistory(env);
  if (!verified) return fixEvidence(releases);
  const archives = [];
  for (const { archive, products } of await receiptHistory({ releases })) {
    if (archive.snapshot?.variant !== "distribution" || !products) continue;
    verifyInputs(archive);
    checkProducts(archive, products);
    archives.push(archive);
  }
  return fixEvidence(verified.releases, archives);
}

function checkMain(head) {
  const remote = sourceGit(["ls-remote", "https://github.com/" + REPO + ".git", "refs/heads/main"]);
  if (remote.split("\t")[0] !== head) throw new Error("Fetch the current origin/main before publishing evidence");
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const env = process.env;
  const [, , mode] = process.argv;
  if (mode === "fixes") {
    const evidence = await currentFixes(env);
    checkMain(evidence.main);
    console.log(JSON.stringify(evidence));
  } else if (["publish", "reconcile"].includes(mode)) await distribute(env);
  else throw new Error("Expected publish, reconcile, or fixes");
}

async function distribute(env) {
  const github = git.github({ token: env.GITHUB_TOKEN, repository: REPO });
  let publicReleases;
  if (process.argv[2] === "publish") {
    await publish(github, JSON.parse(Buffer.from(env.RECORD, "base64")), env.PREVIOUS);
    // A processed upload advances only the rebuild cursor. Pipeline's next
    // confirmed observation owns promotion and any site refresh.
    if (env.XENON_PUBLIC_FEED) return;
  } else {
    const feed = env.XENON_PUBLIC_FEED && await publicFeed(env.XENON_PUBLIC_FEED);
    const api = feed ? undefined : appleClient();
    const dryRun = env.DRY_RUN !== "false";
    for (let attempt = 0; ; attempt++) {
      try {
        const result = await reconcile({ api, github, feed, releases: await fetchReleases(), dryRun,
          evidence: env.BACKFILL ? JSON.parse(env.BACKFILL) : undefined,
          lookup: storefront });
        console.log(JSON.stringify({ changes: result.changes, uncertain: result.uncertain }));
        if (dryRun) return;
        if (feed) publicReleases = result.releases;
        if (result.uncertain.length) throw new Error("Review uncertain history before applying");
        break;
      } catch (error) {
        if (attempt >= 3 || !error.message.startsWith("Waiting for storefront")) throw error;
        await delay(30000);
      }
    }
  }
  await deployIfChanged(publicReleases ?? await fetchReleases(), () => json("https://xenonbrowser.com/changelog/index.json"), async () => {
    if (!env.VERCEL_DEPLOY_HOOK_URL) throw new Error("Missing changelog deploy hook");
    const response = await fetch(env.VERCEL_DEPLOY_HOOK_URL, { method: "POST", signal: AbortSignal.timeout(30_000) });
    if (!response.ok) throw new Error("Deploy hook failed: HTTP " + response.status);
  });
}
