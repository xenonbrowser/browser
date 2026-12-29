import { hash } from "node:crypto";
import { execFileSync } from "node:child_process";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

export const REPO = "xenonbrowser/browser";
/** The public TestFlight invitation. */
export const TESTFLIGHT_URL = "https://testflight.apple.com/join/JKPsp9T6";

// Read each fragment as added, even if later releases edit or remove the file.
// Only first-parent merge subjects ending in a PR number establish ownership.
export function releaseSources(online, head = "HEAD", { required = false, parseFragment } = {}) {
  let cwd = required ? process.cwd() : fileURLToPath(new URL(".", import.meta.url));
  let scratch;
  const git = (args, input) => execFileSync("git", args, {
    cwd, input, encoding: "utf8", stdio: ["pipe", "pipe", "pipe"], timeout: 30000, maxBuffer: 16 * 1024 * 1024,
  });
  try {
    if (git(["rev-parse", "--is-shallow-repository"]).trim() === "true") {
      if (required) throw new Error("Complete release history required");
      if (!online) return [];
      // The site and archive jobs may have just one commit. Fetch commit/tree
      // metadata and then the required blobs in one batch, outside the checkout.
      head = git(["rev-parse", head]).trim();
      scratch = mkdtempSync(join(tmpdir(), "xenon-notes-"));
      cwd = scratch;
      git(["init", "--bare", "--quiet"]);
      git(["remote", "add", "origin", `https://github.com/${REPO}.git`]);
      git(["fetch", "--quiet", "--no-tags", "--filter=blob:none", "origin", head]);
    }

    const log = git(["log", "--first-parent", "--reverse", "--no-renames", "--no-abbrev",
      "--raw", "--format=@%H %s", head, "--", ":(top)changelog.d/*.json", ":(top)changelog.d/edits.tsv"]);
    const sources = [];
    const live = new Map();
    for (const block of log.split(/^@/mu).slice(1)) {
      const [subject, ...lines] = block.split("\n");
      const commit = subject.slice(0, 40);
      const pr = Number(subject.match(/\(#(\d+)\)$/u)?.[1]) || null;
      // A copy review must travel with the exact edit. Never infer ownership
      // from a matching ticket, PR title or similar wording.
      const review = block.match(/^:\d+ 100644 [a-f0-9]+ ([a-f0-9]+) [AM]\tchangelog\.d\/edits\.tsv$/mu);
      const edits = review && new Set(git(["cat-file", "blob", review[1]]).split("\n"));
      for (const line of lines) {
        const change = line.match(/^:\d+ (\d+) [a-f0-9]+ ([a-f0-9]+) (.)\t(changelog\.d\/[^/]+\.json)$/u);
        if (!change) continue;
        const [, mode, blob, action, path] = change;
        const old = live.get(path);
        if (action === "M" && mode === "100644" && old?.pr && edits?.has([path, old.commit, blob].join("\t"))) {
          old.blob = blob;
          continue;
        }
        if (old) old.until = commit;
        live.delete(path);
        if (mode !== "100644") continue;
        const source = { commit, path, blob, pr: action === "A" ? pr : null, edited: action !== "A" };
        sources.push(source);
        live.set(path, source);
      }
    }
    if (!sources.length) return [];
    const ids = [...new Set(sources.map(s => s.blob))].join("\n") + "\n";
    if (scratch) git(["fetch", "--quiet", "--no-tags", "--no-write-fetch-head", "--stdin", "origin"], ids);
    // JSON cannot contain an unescaped record separator.
    const records = git(["cat-file", "--batch=\x1e%(objectname)"], ids);
    const contents = new Map(records.split("\x1e").slice(1).map(record => {
      const end = record.indexOf("\n");
      return [record.slice(0, end), record.slice(end + 1)];
    }));
    return sources.map(source => {
      const raw = contents.get(source.blob);
      let entries;
      try {
        entries = parseFragment ? parseFragment(source.path, raw) : JSON.parse(raw).entries ?? [];
        if (!Array.isArray(entries)) throw new Error("Invalid entries in " + source.path);
      } catch (error) {
        if (!source.until || raw === undefined) throw error;
        return { ...source, invalid: true, entries: [] };
      }
      // The index belongs to an immutable source blob, never the rendered list.
      return { ...source, entries: entries.map((entry, index) => ({
        ...entry, anchor: "note-" + hash("sha256", JSON.stringify(
          [source.commit, source.path, source.blob, index])).slice(0, 32),
      })) };
    });
  } catch (error) {
    if (required) throw error;
    console.warn("[site/build] Fragment history unavailable. Keeping explicit release links only.");
    return [];
  } finally {
    if (scratch) rmSync(scratch, { recursive: true, force: true });
  }
}
