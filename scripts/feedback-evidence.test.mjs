import assert from "node:assert/strict";
import { test } from "node:test";
import { evidenceLinks } from "./feedback-evidence.mjs";

const commit = n => String(n).repeat(40);
const anchor = n => "note-" + String(n).repeat(32);
const ids = new Map([["XEN-1", "target-1"], ["XEN-2", "target-2"]]);

function source(n, path) {
  return { commit: commit(n), path, entries: [{ anchor: anchor(n) }] };
}
function change(n, state = "present") {
  return { commit: commit(n), pr: n, state, anchors: [anchor(n)], builds: [] };
}

test("links only a present fragment commit whose key resolves to exactly one source", () => {
  const sources = [
    source(1, "changelog.d/XEN-1.json"),
    source(2, "changelog.d/XEN-2.json"),
    source(3, "changelog.d/XEN-2.json"),
    source(4, "changelog.d/XEN-9.json"),
    source(5, "changelog.d/notes.json"),
    source(6, "changelog.d/XEN-1.json"),
  ];
  const changes = [change(1), change(2), change(3), change(4), change(5), change(6, "removed")];
  assert.deepEqual(evidenceLinks(changes, sources, ids), [
    { targetId: "target-1", pr: 1, commit: commit(1), anchor: anchor(1) },
  ]);
});

test("refuses a change list that does not line up with its sources", () => {
  assert.throws(() => evidenceLinks([change(2)], [source(1, "changelog.d/XEN-1.json")], ids),
    /do not match/u);
});
