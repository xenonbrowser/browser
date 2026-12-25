// Trusted evidence for the private feedback publisher (MaudeCode/feedback-intake,
// docs/feedback-feed.md). A fix claim needs an exact identity: the squash commit
// on main that adds changelog.d/XEN-<n>.json, its pull request, and the Kanvil
// ticket that key names. Titles and note text are never read. A status only ever
// says that a ticket with no app change is finished.
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { fixEvidence } from "./distribution.mjs";
import { git as sourceGit } from "./lib/cli.mjs";
import { fetchReleases } from "../site/build.mjs";
import { REPO } from "../site/repository.mjs";

const ticketKey = fragment => fragment.match(/^(XEN-[1-9]\d*)\.json$/u)?.[1];

// `ids` maps a ticket key to its Kanvil UUID. A fragment that skipped its note
// links without an anchor. A key with more than one live fragment is ambiguous
// and gets no link.
export function evidenceLinks(changes, ids) {
  const byKey = new Map();
  for (const { commit, pr, fragment, state, anchors } of changes) {
    const key = ticketKey(fragment);
    if (!key || !pr || !["present", "skipped"].includes(state)) continue;
    byKey.set(key, byKey.has(key) ? null : { pr, commit, fragment, anchor: anchors[0] ?? null });
  }
  return [...byKey].flatMap(([key, link]) => (link && ids.has(key) ? [{ targetId: ids.get(key), ...link }] : []));
}

// The IDs of tickets that were done without an app change. An app ticket with no
// fragment is left out, because its fix came with another ticket.
function finishedTickets(changes, tickets) {
  const noted = new Set(changes.map(c => ticketKey(c.fragment)));
  return tickets.filter(t => t.status === "done" && !t.scopes.includes("app") && !noted.has(t.key)).map(t => t.id);
}

// Number order keeps a ticket that changes meanwhile from slipping between pages.
// An archived ticket still owns its fix.
async function readTickets(origin, token) {
  const tickets = [];
  for (let offset = 0; ; offset += 100) {
    const url = `${origin}/api/v1/projects/XEN/tickets?view=summary&archived=include&sort=number&order=asc&limit=100&offset=${offset}`;
    const response = await fetch(url, { headers: { Authorization: `Bearer ${token}` }, signal: AbortSignal.timeout(15000) });
    if (!response.ok) throw new Error("Kanvil lookup failed: HTTP " + response.status);
    const { items } = await response.json();
    tickets.push(...items);
    if (items.length < 100) return tickets;
  }
}

// One fresh snapshot: read the tickets, fetch main, read releases and resolve each fragment's ticket.
export async function snapshot({ KANVIL_URL, KANVIL_TOKEN, FEEDBACK_APP = "xenon" } = process.env) {
  if (!KANVIL_URL || !KANVIL_TOKEN) throw new Error("Set KANVIL_URL and KANVIL_TOKEN");
  // Never later than the data it describes.
  const observedAt = Date.now();
  // Before main, so a ticket whose change merges meanwhile never looks finished without one.
  const tickets = await readTickets(KANVIL_URL, KANVIL_TOKEN);
  sourceGit(["fetch", "--quiet", "origin", "+refs/heads/main:refs/remotes/origin/main"]);
  const evidence = fixEvidence(await fetchReleases());
  const remote = sourceGit(["ls-remote", "https://github.com/" + REPO + ".git", "refs/heads/main"]);
  if (remote.split("\t")[0] !== evidence.main) throw new Error("origin/main moved while building evidence");
  const links = evidenceLinks(evidence.changes, new Map(tickets.map(t => [t.key, t.id])));
  return { appSlug: FEEDBACK_APP, observedAt, ...evidence, links, finished: finishedTickets(evidence.changes, tickets) };
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  if (process.argv[2] !== "serve") console.log(JSON.stringify(await snapshot()));
  else {
    // The publisher's sidecar: loopback only, one build per POST, no request data read.
    const { createServer } = await import("node:http");
    createServer(async (req, res) => {
      if (req.method !== "POST" || req.url !== "/evidence") return res.writeHead(404).end();
      try {
        // A rotated GitHub App token: reread it for every build.
        if (process.env.GITHUB_TOKEN_FILE) process.env.GITHUB_TOKEN = readFileSync(process.env.GITHUB_TOKEN_FILE, "utf8").trim();
        const body = JSON.stringify(await snapshot());
        res.writeHead(200, { "content-type": "application/json" }).end(body);
      } catch {
        console.error("Evidence build failed");
        res.writeHead(503).end();
      }
    }).listen(Number(process.env.PORT ?? 8787), "127.0.0.1");
  }
}
