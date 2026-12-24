import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { REPO } from "../site/repository.mjs";
import { evidenceLinks, snapshot } from "./feedback-evidence.mjs";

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

test("a snapshot lists tickets finished without an app change, never one that merges while it is built", async t => {
  const dir = mkdtempSync(join(tmpdir(), "xenon-evidence-"));
  const cwd = process.cwd();
  t.after(() => {
    process.chdir(cwd);
    rmSync(dir, { recursive: true, force: true });
  });
  const origin = join(dir, "origin");
  mkdirSync(join(origin, "changelog.d"), { recursive: true });
  const git = (...args) => execFileSync("git", args, { cwd: origin, encoding: "utf8" });
  git("init", "-q", "-b", "main");
  const merge = (n, files) => {
    for (const [name, note] of Object.entries(files)) writeFileSync(join(origin, "changelog.d", name), JSON.stringify(note));
    git("add", ".");
    git("-c", "user.name=Fixture", "-c", "user.email=fixture@example.com", "-c", "commit.gpgSign=false",
      "commit", "-qm", `Change (#${n})`);
  };
  const note = { entries: [{ category: "Fixed", summary: "Save tabs." }] };
  merge(1, { "XEN-2.json": note, "XEN-3.json": { skip: "Nobody can see it." }, "XEN-4.json": note });
  rmSync(join(origin, "changelog.d/XEN-4.json"));
  merge(2, {});
  execFileSync("git", ["clone", "-q", origin, join(dir, "checkout")]);
  process.chdir(join(dir, "checkout"));
  // The snapshot compares its main with the public repository's.
  execFileSync("git", ["config", `url.${origin}.insteadOf`, `https://github.com/${REPO}.git`]);

  const ticket = (n, status, scopes) => ({ key: "XEN-" + n, id: "target-" + n, status, scopes });
  const tickets = [
    ticket(1, "done", ["site"]),
    ticket(2, "done", ["site"]),
    ticket(3, "done", ["site"]),
    ticket(4, "done", ["site"]),
    ticket(5, "done", ["site", "app"]),
    ticket(6, "in_review", ["site"]),
    ticket(7, "cancelled", ["site"]),
    ticket(8, "done", ["tooling"]),
    // Enough to need a second page.
    ...Array.from({ length: 100 }, (_, i) => ticket(100 + i, "todo", ["app"])),
    ticket(300, "done", []),
  ];
  t.mock.method(globalThis, "fetch", async url => {
    const { hostname, searchParams } = new URL(url);
    if (hostname === "api.github.com") return Response.json([]);
    const offset = Number(searchParams.get("offset"));
    // XEN-8 merges and closes just as its ticket is read.
    if (!offset) merge(8, { "XEN-8.json": note });
    return Response.json({ items: tickets.slice(offset, offset + 100) });
  });
  const { finished, links } = await snapshot({ KANVIL_URL: "https://tracker.example", KANVIL_TOKEN: "test" });
  assert.deepEqual(finished, ["target-1", "target-300"]);
  assert.deepEqual(links.map(l => l.targetId).sort(), ["target-2", "target-3", "target-8"]);
});
