// Keep the shared TestFlight marker last. Its SHA is the rebuild cursor, which
// may be newer than the build people can actually install.
import { hash } from "node:crypto";
import { deflateRawSync, inflateRawSync } from "node:zlib";

// Keep Markdown readable by existing v1 consumers. Store all anchor data
// together so repeated IDs across large rebuilds stay inside DEFLATE's window.
// Each offset is an explicit insertion into the exact string stored beside it.
const markerPattern = / <!-- (note-[a-f0-9]{32}) -->$/gmu;
export function plainNotes(markdown) {
  return markdown.replace(markerPattern, "");
}

export function pack(builds) {
  const marks = [];
  const records = builds.map(build => {
    function strip(text, field) {
      let removed = 0;
      return text?.replace(markerPattern, (marker, id, offset) => {
        marks.push([build.number, field, offset - removed, id]);
        removed += marker.length;
        return "";
      });
    }
    return { ...build, notes: strip(build.notes, "notes"), delta: strip(build.delta, "delta") };
  });
  if (marks.length) records[0].marks = marks;
  return records;
}

export function history(release) {
  const body = release.body ?? "";
  const marker = body.match(/<!-- xenon-builds:v1 ([A-Za-z0-9+/=]+) -->/u);
  if (!marker) {
    if (body.includes("<!-- xenon-builds:")) throw new Error("Unknown build history format");
    return [];
  }
  const builds = JSON.parse(inflateRawSync(Buffer.from(marker[1], "base64"), { maxOutputLength: 4194304 }));
  if (!builds.length || new Set(builds.map(b => b.number)).size !== builds.length ||
      builds.some(b => !/^\d+(?:\.\d+)*$/u.test(b.number) || !/^[0-9a-f]{40}$/u.test(b.sha) || !b.notes?.trim())) {
    throw new Error("Invalid build history for " + release.tag_name);
  }
  return unpack(builds);
}

export function unpack(builds) {
  const { marks = [] } = builds[0];
  delete builds[0].marks;
  const byNumber = new Map(builds.map(b => [b.number, b]));
  for (const [number, field, offset, id] of marks.reverse()) {
    const build = byNumber.get(number);
    if (!build || !["notes", "delta"].includes(field) || !/^note-[a-f0-9]{32}$/u.test(id) ||
        !Number.isSafeInteger(offset) || offset < 0 || offset > build[field].length ||
        !["\r", "\n", "\u2028", "\u2029", undefined].includes(build[field][offset])) throw new Error("Invalid note anchor");
    build[field] = build[field].slice(0, offset) + " <!-- " + id + " -->" + build[field].slice(offset);
  }
  return builds;
}

// GitHub applies one release at a time. Bind the live flags to the entire
// observed distribution, independent of API order and unshipped rebuilds.
export function observation(builds) {
  const rows = builds.filter(b => b.publicAt || b.storeAt).map(b =>
    JSON.stringify([b.tag, b.number, b.sha, b.publicAt, b.active, b.storeAt, b.storeActive]));
  return hash("sha256", JSON.stringify(rows.sort()));
}

export function consistentDistribution(builds, { allowLegacy = false } = {}) {
  const live = builds.filter(b => b.active || b.storeActive);
  if (live.filter(b => b.active).length > 1 || live.filter(b => b.storeActive).length > 1) return false;
  // The website also reads older releases written before snapshot IDs.
  if (allowLegacy && live.every(b => b.observation === undefined)) return true;
  const snapshot = observation(builds);
  return live.every(b => b.observation === snapshot);
}

// A GitHub release and its rebuild cursor only prove an upload. A public
// milestone must belong to this release and have already happened.
function milestone(date) {
  if (typeof date !== "string" || !/^\d{4}-\d{2}-\d{2}(?:T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:?\d{2}))?$/u.test(date)) return false;
  // Date.parse alone normalizes impossible dates such as February 30.
  const day = date.slice(0, 10);
  return Date.parse(date) <= Date.now() && new Date(day).toISOString().startsWith(day);
}

export function distribution(builds, tag) {
  // Early receipts predate the identity fields. Never accept a conflicting identity.
  if (tag) builds = builds.filter(b => (b.tag === undefined || b.tag === tag) &&
    (b.version === undefined || b.version === tag.slice(1).split("-")[0]));
  const store = builds.find(b => milestone(b.storeAt));
  const betas = builds.filter(b => milestone(b.publicAt));
  const beta = betas.findLast(b => b.active === true) ?? betas.at(-1);
  const selected = store ?? beta;
  if (!selected) return null;
  return {
    status: store ? "store" : beta.active === true ? "testflight" : "historical",
    publicBeta: Boolean(beta),
    storeAt: store?.storeAt ?? null,
    publicAt: beta?.publicAt,
    number: selected.number,
    body: store?.notes ?? selected.delta ?? selected.notes,
  };
}

// Receipts and offline archives also need the newest unpublished build.
export function receiptDistribution(builds, rawBody) {
  const last = builds.at(-1);
  return distribution(builds) ?? {
    status: "pre", publicBeta: false, storeAt: null, number: last?.number ?? null,
    body: last?.delta ?? last?.notes ?? rawBody,
  };
}

export function publication(builds) {
  const selected = receiptDistribution(builds);
  const encoded = deflateRawSync(JSON.stringify(pack(builds))).toString("base64");
  const last = builds.at(-1);
  const body = [
    plainNotes(selected.body).trimEnd(),
    `<!-- xenon-builds:v1 ${encoded} -->`,
    `<!-- testflight-build:${last.number} ${last.sha} -->`,
  ].join("\n\n");
  if (body.length > 125000) throw new Error("Release history exceeds GitHub body limit");
  return { body, prerelease: !selected.storeAt };
}
