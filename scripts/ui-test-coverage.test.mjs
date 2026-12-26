import { execFileSync } from "node:child_process";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, utimesSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import assert from "node:assert/strict";
import { test } from "node:test";
import { recordedMaps } from "./ui-test-coverage.mjs";

const inDays = days => new Date(Date.now() + days * 24 * 60 * 60 * 1000);

// A stand-in for GitHub's artifact list and downloads. Every request is written to `requests`.
function github(t) {
  const cwd = mkdtempSync(join(tmpdir(), "xenon-maps-")), path = process.env.PATH;
  t.after(() => {
    process.env.PATH = path;
    rmSync(cwd, { recursive: true, force: true });
  });
  writeFileSync(join(cwd, "gh"), `#!/bin/sh
    echo "$2" >> "${cwd}/requests"
    case "$2" in *"&page="*) cat "${cwd}/page\${2##*=}" ;; *) id=\${2%/zip}; cat "${cwd}/\${id##*/}.zip" ;; esac`, { mode: 0o755 });
  process.env.PATH = cwd + ":" + path;
  const cache = join(cwd, "cache");
  mkdirSync(cache);
  return {
    cache,
    artifact(id, shard, days = 0) {
      if (shard) {
        writeFileSync(join(cwd, "ui-coverage.json"), JSON.stringify({ commit: "commit" + id, shard, devices: [] }));
        execFileSync("zip", ["-q", id + ".zip", "ui-coverage.json"], { cwd });
      }
      return { id, name: shard ? `xenon-coverage-${shard}-attempt-1` : "xenon-health", expired: false,
        created_at: inDays(days).toISOString(),
        workflow_run: { head_branch: "main", head_repository_id: 1, repository_id: 1 } };
    },
    pages: (...pages) => pages.forEach((artifacts, i) => writeFileSync(join(cwd, "page" + (i + 1)), JSON.stringify({ artifacts }))),
    // The maps' commits, and what was asked of GitHub to get them. Git has every commit.
    async read() {
      rmSync(join(cwd, "requests"), { force: true });
      const commits = (await recordedMaps(() => "", cache)).map(map => map.commit);
      return { commits, requests: readFileSync(join(cwd, "requests"), "utf8").trim().split("\n").map(line => line.split("/actions/artifacts")[1]).sort() };
    },
  };
}

test("a saved map is replaced when main has a newer artifact, whatever the file's date says", async t => {
  const { cache, artifact, pages, read } = github(t);
  pages([1, 2, 3, 4, 5].map(shard => artifact(shard, shard)));
  assert.deepEqual((await read()).commits, ["commit1", "commit2", "commit3", "commit4", "commit5"]);
  // A clock that runs ahead, a copy or a touch dates the saved file after the next recording.
  utimesSync(join(cache, "1.json"), inDays(1), inDays(1));
  // An old date alone is no reason to download the same map again.
  utimesSync(join(cache, "2.json"), new Date(0), new Date(0));
  pages([artifact(11, 1), ...[2, 3, 4, 5].map(shard => artifact(shard, shard))]);
  assert.deepEqual(await read(), { commits: ["commit11", "commit2", "commit3", "commit4", "commit5"], requests: ["/11/zip", "?per_page=100&page=1"] });
});

test("the search for each shard's map passes busy pages and ends with the list or the maps' 30 days", async t => {
  const { artifact, pages, read } = github(t);
  const others = days => Array.from({ length: 100 }, (_, i) => artifact(1000 + i, undefined, days));
  pages(others(0), others(-1), others(-2), [artifact(1, 1, -3), artifact(2, 2, -3)]);
  assert.deepEqual(await read(), { commits: ["commit1", "commit2"],
    requests: ["/1/zip", "/2/zip", "?per_page=100&page=1", "?per_page=100&page=2", "?per_page=100&page=3", "?per_page=100&page=4"] });
  pages(others(0), others(-31), [artifact(3, 3, -32)]);
  assert.deepEqual((await read()).requests, ["?per_page=100&page=1", "?per_page=100&page=2"]);
});

test("a missing download keeps its saved map without blocking the other shards", async t => {
  const { artifact, pages, read } = github(t);
  pages([artifact(1, 1)]);
  assert.deepEqual((await read()).commits, ["commit1"]);
  pages([{ ...artifact(2, 1), id: 404 }, artifact(3, 2)]);
  assert.deepEqual((await read()).commits, ["commit1", "commit3"]);
});
