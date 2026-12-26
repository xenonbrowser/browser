// Which app code each UI test runs, from the profile every launch keeps in BrowserUITests.swift (XEN-491).
import { execFile, execFileSync } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { homedir, tmpdir } from "node:os";
import { join } from "node:path";
import { promisify } from "node:util";
import { declarations } from "./check-responsiveness.mjs";
import { REPO } from "../site/repository.mjs";

const execute = promisify(execFile);

// Join only neighbouring lines that ran. A line LLVM does not count, such as a stored property, stays unclaimed.
function coveredLines(lcov, root) {
  const files = {};
  let ranges;
  for (const line of lcov.split("\n")) {
    if (line.startsWith("SF:")) {
      const path = line.slice(3).replace(root + "/", "");
      ranges = /^(?:XenonApp|Core\/Sources)\//.test(path) ? files[path] = [] : undefined;
    } else if (ranges && line.startsWith("DA:")) {
      const [number, count] = line.slice(3).split(",").map(Number);
      if (!count) continue;
      if (ranges.at(-1)?.[1] === number - 1) ranges.at(-1)[1] = number;
      else ranges.push([number, number]);
    }
  }
  return Object.fromEntries(Object.entries(files).filter(([, lines]) => lines.length));
}

// A relaunch and a retry each leave more profiles under the same test name, so a test's lines are all it ever ran.
export function testCoverage(profiles, app) {
  const tests = {};
  const launches = Map.groupBy(readdirSync(profiles).filter(file => file.endsWith(".profraw")).sort(),
    file => file.split(".").slice(0, 2).join("/"));
  const scratch = mkdtempSync(join(tmpdir(), "xenon-coverage-"));
  const llvm = args => execFileSync("xcrun", args, { encoding: "utf8", maxBuffer: 256 * 1024 * 1024, stdio: ["ignore", "pipe", "pipe"] });
  try {
    for (const [test, files] of launches) {
      const id = "XenonUITests/" + test, merged = join(scratch, "merged.profdata");
      try {
        llvm(["llvm-profdata", "merge", "-sparse", ...files.map(file => join(profiles, file)), "-o", merged]);
        tests[id] = coveredLines(llvm(["llvm-cov", "export", "-format=lcov", "-instr-profile=" + merged, join(app, "Xenon.debug.dylib")]),
          process.env.XENON_BUILD_ROOT || process.cwd());
      } catch (error) {
        console.warn("::warning::No coverage for " + id + ": " + error.message.split("\n")[0]);
      }
    }
  } finally {
    rmSync(scratch, { recursive: true, force: true });
  }
  return tests;
}

// Main's newest map of each shard whose commit git can compare with. Shards count on their own because a shard that
// never got a Mac or failed leaves no map. Without GitHub the saved copies still answer. Each names the artifact it came
// from, because a file's date also depends on this machine's clock.
export async function recordedMaps(git, cache = process.env.XENON_COVERAGE_CACHE || join(homedir(), "Library/Caches/xenon-ui-coverage")) {
  const artifacts = `repos/${REPO}/actions/artifacts`;
  const get = async path => (await execute("gh", ["api", path], { encoding: "buffer", timeout: 20_000, maxBuffer: 1 << 28 })).stdout;
  const warn = error => console.warn("Could not refresh the UI test map: " + error.message.split("\n")[0]);
  const shards = [1, 2, 3, 4, 5], newest = new Map();
  const file = shard => join(cache, shard + ".json");
  const saved = shard => {
    try {
      return JSON.parse(readFileSync(file(shard), "utf8"));
    } catch {} // Not saved yet, or damaged
  };
  try {
    mkdirSync(cache, { recursive: true });
    // GitHub lists the newest first and keeps a map for 30 days (ios-verify.yml).
    const oldest = Date.now() - 30 * 24 * 60 * 60 * 1000;
    for (let page = 1, more = true; more && newest.size < shards.length; page++) {
      const listed = JSON.parse(await get(`${artifacts}?per_page=100&page=${page}`)).artifacts;
      more = listed.length === 100 && Date.parse(listed.at(-1).created_at) > oldest;
      for (const { id, name, expired, workflow_run: run } of listed) {
        const shard = Number(/^xenon-coverage-(\d)-/.exec(name)?.[1]);
        // A fork can name its branch main, so match the repository too.
        if (!shards.includes(shard) || expired || run.head_branch !== "main" || run.head_repository_id !== run.repository_id) continue;
        if (!newest.has(shard)) newest.set(shard, id);
      }
    }
    await Promise.all([...newest].map(async ([shard, id]) => {
      if (saved(shard)?.artifact === id) return;
      let scratch;
      try {
        scratch = mkdtempSync(join(cache, "download-"));
        const zip = join(scratch, "map.zip"), map = join(scratch, "map.json");
        writeFileSync(zip, await get(`${artifacts}/${id}/zip`));
        const recorded = JSON.parse(execFileSync("unzip", ["-p", zip, "ui-coverage.json"], { maxBuffer: 64 * 1024 * 1024 }));
        writeFileSync(map, JSON.stringify({ ...recorded, artifact: id }));
        renameSync(map, file(shard));
      } catch (error) {
        warn(error);
      } finally {
        if (scratch) rmSync(scratch, { recursive: true, force: true });
      }
    }));
  } catch (error) {
    warn(error);
  }
  return shards.flatMap(shard => {
    try {
      const map = saved(shard);
      try {
        git(["cat-file", "-e", map.commit + "^{commit}"]);
      } catch {
        // The merge queue's checkout holds two commits. Cutting the history of a full clone would damage it.
        const shallow = git(["rev-parse", "--is-shallow-repository"]).trim() === "true";
        git(["fetch", "--quiet", "--no-tags", ...shallow ? ["--depth=1"] : [], "origin", map.commit]);
      }
      return [map];
    } catch {
      return [];
    }
  });
}

const hunks = diff => [...diff.matchAll(/^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@/gm)]
  .map(([, from, removed = 1, to, added = 1]) => [from, removed, to, added].map(Number));

// The same qualified member names apply in the original type and in extensions in split files.
// Inspect both sides so deleting, renaming or moving a declaration never loses its old owner.
export function changedContracts(path, git, base, contracts) {
  const after = existsSync(path) ? readFileSync(path, "utf8") : "";
  const before = git(["ls-tree", base, "--", path]) ? git(["show", base + ":" + path]) : "";
  const changes = before ? hunks(git(["diff", "-U0", "--no-renames", base, "--", path]))
    : [[0, 0, 1, after.split("\n").length]];
  const ids = new Set(), features = new Set();
  let unknown = false;
  for (const [side, source] of [[0, before], [2, after]]) {
    const { code, found } = declarations(source, path, { propertyBodies: true });
    const lines = code.split("\n");
    const owners = new Map();
    for (const { name, start, end } of found) {
      if (!contracts.has(name)) continue;
      const first = code.slice(0, start).split("\n").length;
      const last = first + code.slice(start, end).split("\n").length - 1;
      for (let i = first; i <= last; i++) {
        if (!owners.has(i)) owners.set(i, []);
        owners.get(i).push(contracts.get(name));
      }
    }
    for (const change of changes) {
      for (let i = change[side]; i < change[side] + change[side + 1]; i++) {
        const line = lines[i - 1].trim();
        if (!line || /^import |^extension [\w.]+\s*\{$/.test(line)) continue;
        if (!owners.has(i) && line !== "}") unknown = true;
        for (const owner of owners.get(i) ?? []) {
          features.add(owner.feature);
          for (const id of owner.ids) ids.add(id);
        }
      }
    }
  }
  return { ids: [...ids], features, unknown };
}

// Ignore only declarations with no initializer, accessor, observer or other inline expression.
const boilerplate = /^\s*(?:(?:@\w+(?:\([^()]*\))?|import\s+[\w.]+|\}+|(?:(?:public|private|internal|fileprivate|static|weak|final)\s+)*(?:var|let)\s+\w+\s*:\s*[\w.?!<>[\],: ]+)\s*)?(?:\/\/.*)?$/;

// Each base line an edit replaces, or the two neighbours of code it only inserts.
function edits(diff, before, after) {
  const code = (lines, first, count) => Array.from({ length: count }, (_, i) => first + i)
    .filter(line => !boilerplate.test(lines[line - 1] ?? ""));
  const closings = (lines, first, count) => lines.slice(first - 1, first - 1 + count)
    .reduce((total, line) => total + (/^\s*(}+)\s*(?:\/\/.*)?$/.exec(line)?.[1].length ?? 0), 0);
  return hunks(diff).flatMap(([from, removed, to, added]) => {
    // Reindentation keeps the same closing braces in this hunk. Moving one across unchanged
    // code changes its scope. No base line proves a miss for that edit, so leave it unclaimed.
    if (closings(before, from, removed) !== closings(after, to, added)) return [[]];
    const replaced = code(before, from, removed).map(line => [line]);
    if (replaced.length || !code(after, to, added).length) return replaced;
    return [removed ? [from - 1, from + removed] : [from, from + 1]];
  });
}

// Where an unchanged base line sits in the recorded commit. A line that differs there has no answer.
function recordedLine(line, moved) {
  let shift = 0;
  for (const [from, removed, to, added] of moved) {
    const start = removed ? from : from + 1;
    if (line < start) break;
    if (line < start + removed) return;
    shift = to + (added || 1) - start - removed;
  }
  return line + shift;
}

// An unclaimed edit or missing recording is never proof of a miss. Track universal launch hits
// separately so they cannot promote every permutation of an already represented journey.
export function coverage(maps, git, base) {
  const pruning = { pruned: 0, hit: 0, unclaimed: 0, "no-record": 0 };
  const files = new Map();
  function runs(path) {
    const [before, after] = [git(["show", base + ":" + path]), readFileSync(path, "utf8")].map(text => text.split("\n"));
    const edited = edits(git(["diff", "-U0", "--no-renames", base, "--", path]), before, after);
    return maps.flatMap(({ commit, devices }) => {
      const moved = hunks(git(["diff", "-U0", "--no-renames", base, commit, "--", path]));
      const recorded = edited.map(lines => lines.map(line => recordedLine(line, moved)));
      // Device-only tests are mandatory. A phone hit cannot explain an iPad miss.
      return devices.filter(device => device.modelName.startsWith("iPad")).flatMap(({ tests }) =>
        Object.entries(tests).map(([test, covered]) => ({
          test,
          ran: recorded.map(lines => lines.map(line => line > 0
            ? (covered[path] ?? []).some(([first, last]) => first <= line && line <= last) : undefined)),
        })));
    });
  }
  function compare(path, test) {
    if (!files.has(path)) {
      try {
        files.set(path, maps.length ? runs(path) : []);
      } catch {
        files.set(path, []); // A new or deleted file
      }
    }
    const recorded = files.get(path), own = recorded.find(run => run.test === test);
    if (!own) return "no-record";
    let startup = false, uncertain = false;
    for (const [i, lines] of own.ran.entries()) {
      for (const [j, ran] of lines.entries()) {
        if (!ran) continue;
        if (recorded.filter(run => run.ran[i][j]).length < 0.95 * recorded.length) return "hit";
        startup = true;
      }
      if (lines.includes(undefined) || !recorded.some(run => run.ran[i].includes(true))) uncertain = true;
    }
    return uncertain ? "unclaimed" : startup ? "startup" : "pruned";
  }
  return {
    pruning,
    compare(path, test) {
      const result = compare(path, test);
      pruning[result === "startup" ? "hit" : result]++;
      return result;
    },
    summary() {
      return "UI coverage: " + Object.entries(pruning).map(([key, count]) => key + "=" + count).join(" ");
    },
  };
}
