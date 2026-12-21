// Keep the shared TestFlight marker last. Its SHA is the rebuild cursor, which
// may be newer than the build people can actually install.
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

export function distribution(builds) {
  const store = builds.find(b => b.storeAt);
  const beta = builds.findLast(b => b.publicAt && b.active) ?? builds.findLast(b => b.publicAt);
  const selected = store ?? beta ?? builds.at(-1);
  return {
    status: store ? "store" : beta?.active ? "testflight" : beta ? "historical" : "pre",
    publicBeta: Boolean(beta),
    storeAt: store?.storeAt ?? null,
    number: selected?.number ?? null,
    body: store?.notes ?? selected?.delta ?? selected?.notes,
  };
}

export function publication(builds) {
  const selected = distribution(builds);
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
