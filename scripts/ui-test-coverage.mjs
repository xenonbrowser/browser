// Which app code each UI test runs, from the profile every launch keeps in BrowserUITests.swift (XEN-491).
import { execFileSync } from "node:child_process";
import { mkdtempSync, readdirSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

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
        tests[id] = coveredLines(llvm(["llvm-cov", "export", "-format=lcov", "-instr-profile=" + merged,
          join(app, "Xenon.debug.dylib"), "-object", join(app, "Frameworks/XenonCore.framework/XenonCore")]), process.cwd());
      } catch (error) {
        console.warn("::warning::No coverage for " + id + ": " + error.message.split("\n")[0]);
      }
    }
  } finally {
    rmSync(scratch, { recursive: true, force: true });
  }
  return tests;
}
