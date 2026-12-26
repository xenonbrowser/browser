// Which app code each UI test runs, from the profile every launch keeps in BrowserUITests.swift (XEN-491).
import { execFile, execFileSync } from "node:child_process";
import { mkdirSync, mkdtempSync, readFileSync, readdirSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { homedir, tmpdir } from "node:os";
import { join } from "node:path";
import { promisify } from "node:util";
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

// Each base line an edit replaces, or the two neighbours of code it only inserts. Comments and blank lines run nothing.
function edits(diff, before, after) {
  const code = (lines, first, count) => Array.from({ length: count }, (_, i) => first + i)
    .filter(line => !/^\s*(?:\/\/.*)?$/.test(lines[line - 1] ?? ""));
  return hunks(diff).flatMap(([from, removed, to, added]) => {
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

// Whether the maps prove that a test ran none of the code edited in a file since `base`. An edit that no recorded test
// ran proves nothing, because LLVM may not count the line, such as a stored property.
export function unaffectedBy(maps, git, base) {
  const files = new Map();
  function runs(path) {
    const [before, after] = [git(["show", base + ":" + path]), readFileSync(path, "utf8")].map(text => text.split("\n"));
    const edited = edits(git(["diff", "-U0", "--no-renames", base, "--", path]), before, after);
    return maps.flatMap(({ commit, devices }) => {
      const moved = hunks(git(["diff", "-U0", "--no-renames", base, commit, "--", path]));
      const recorded = edited.map(lines => lines.map(line => recordedLine(line, moved)));
      return devices.flatMap(({ modelName, tests }) => Object.entries(tests).map(([test, covered]) => ({
        test, phone: modelName.startsWith("iPhone"),
        ran: recorded.map(lines => lines.map(line => line && (covered[path] ?? []).some(([first, last]) => first <= line && line <= last))),
      })));
    });
  }
  return (path, test, phone = false) => {
    if (!files.has(path)) {
      try {
        files.set(path, runs(path));
      } catch {
        files.set(path, []); // A new or deleted file
      }
    }
    const recorded = files.get(path), own = recorded.find(run => run.test === test && run.phone === phone);
    // The iPad's record also stands for tests that only it recorded, so code that only an iPhone ran keeps them.
    return !!own && own.ran.every((lines, i) => lines.every(ran => ran === false) &&
      recorded.some(run => (phone || !run.phone) && run.ran[i].includes(true)));
  };
}
