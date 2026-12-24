import assert from "node:assert/strict";
import { test } from "node:test";
import { evidenceLinks } from "./feedback-evidence.mjs";

const commit = n => String(n).repeat(40);
const anchor = n => "note-" + String(n).repeat(32);
const ids = new Map([1, 2, 3, 4].map(n => ["XEN-" + n, "target-" + n]));

function change(n, fragment, state = "present") {
  return { commit: commit(n), pr: n, fragment, state, anchors: state === "skipped" ? [] : [anchor(n)], builds: [] };
}

test("links each ticket to its one live fragment, noted or skipped", () => {
  assert.deepEqual(evidenceLinks([
    change(1, "XEN-1.json"),
    change(2, "XEN-2.json"),
    change(3, "XEN-2.json", "skipped"),
    change(4, "XEN-9.json"),
    change(5, "notes.json"),
    change(6, "XEN-1.json", "removed"),
    change(7, "XEN-3.json", "skipped"),
    change(8, "XEN-4.json", "removed"),
  ], ids), [
    { targetId: "target-1", pr: 1, commit: commit(1), fragment: "XEN-1.json", anchor: anchor(1) },
    { targetId: "target-3", pr: 7, commit: commit(7), fragment: "XEN-3.json", anchor: null },
  ]);
});
