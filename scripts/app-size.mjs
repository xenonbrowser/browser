// Measures a built app and compares it with the size recorded in .github/app-size.json. The rules for changing the
// recorded size are in AGENTS.md, "App size".
//
//   node scripts/app-size.mjs <Xenon.app> [--base <commit>] [--files-only]
//
// --base also compares the recorded size with the one in that commit. --files-only skips the code rule, because the
// recorded code size is for a Debug build.
import { execFileSync } from "node:child_process";
import { closeSync, mkdtempSync, openSync, readFileSync, readSync, readdirSync, rmSync, statSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, relative } from "node:path";
import { fileURLToPath } from "node:url";
import { parseArgs } from "node:util";

const record = ".github/app-size.json";
const machO = new Set(["cffaedfe", "cefaedfe", "cafebabe", "cafebabf"]);
const mb = bytes => bytes / 1e6;
const round = value => Math.round(value * 10) / 10;
const rounding = 1e-9; // far less than one byte of the app, so a size exactly at a limit passes

function validate(size, source) {
  for (const key of ["filesMB", "codeMB", "filesCeilingMB"]) {
    if (!(Number.isFinite(size[key]) && size[key] > 0)) throw new Error(`${source}: ${key} must be a positive number`);
  }
  const variant = size.withResource;
  if (variant !== undefined && (!/^[\w-]+\.json$/u.test(variant?.name) ||
      !Number.isFinite(variant.filesMB) || variant.filesMB <= 0)) {
    throw new Error(source + ": invalid resource size");
  }
  if (size.approved != null && !/^XEN-\d+\b.*\S/u.test(size.approved)) {
    throw new Error(`${source}: approved must name the ticket and what the owner agreed to, as in "XEN-1: ..."`);
  }
}

// Compare the actual bundle with the matching measurement. Both builds
// keep the same drift, growth approval and ceiling rules.
function fileRecord(size, measured) {
  return size.withResource && measured.resources?.includes(size.withResource.name) ? size.withResource : size;
}

// `base` is the size recorded in the commit the change starts from, or null when that commit records none.
export function check(measured, recorded, base, { filesOnly = false } = {}) {
  validate(recorded, record);
  if (base) validate(base, `${record} in the base commit`);
  const problems = [], warnings = [];
  const next = structuredClone(recorded);
  const keys = filesOnly ? ["filesMB"] : ["filesMB", "codeMB"];
  for (const key of keys) {
    const expected = (key === "filesMB" ? fileRecord(recorded, measured) : recorded)[key];
    const change = measured[key] / expected - 1;
    const difference = `${key} is ${measured[key].toFixed(1)}, ${(Math.abs(change) * 100).toFixed(1)}% ` +
      `${change > 0 ? "above" : "below"} the recorded ${expected}.`;
    if (Math.abs(change) <= 0.03 + rounding) {
      // Changes that each pass add up, and the one that crosses the limit takes the blame for all of them.
      if (Math.abs(change) > 0.015 + rounding && !(key === "codeMB" && change < 0)) {
        warnings.push(`${difference} A pull request that takes it past 3% fails.`);
      }
      continue;
    }
    (key === "filesMB" ? fileRecord(next, measured) : next)[key] = round(measured[key]);
    if (key === "codeMB" && change < 0) {
      warnings.push(`${difference} Record ${next[key]} in ${record} when convenient to lock in the saving.`);
      continue;
    }
    problems.push(`${difference} ` + (change > 0 ? "Fix the cause. Record the growth only if it is needed."
      : "Record the lower number to keep the saving."));
  }
  const largest = size => Math.max(size.filesMB, size.withResource?.filesMB ?? 0);
  if (largest(recorded) > recorded.filesCeilingMB) {
    problems.push(`The recorded filesMB ${largest(recorded)} is above the ceiling of ${recorded.filesCeilingMB}.`);
  }
  if (largest(next) > next.filesCeilingMB) next.filesCeilingMB = Math.ceil(largest(next) * 1.25);

  const approved = Boolean(base && recorded.approved && recorded.approved !== base.approved);
  const priorVariant = base?.withResource?.name === recorded.withResource?.name
    ? base?.withResource?.filesMB ?? base?.filesMB : base?.filesMB;
  const raises = size => [
    ...(priorVariant && size.withResource && size.withResource.filesMB / priorVariant - 1 > 0.1 + rounding
      ? [`filesMB rises more than 10%, from ${priorVariant} to ${size.withResource.filesMB} with ${size.withResource.name}`] : []),
    ...keys.filter(key => base && size[key] / base[key] - 1 > 0.1 + rounding)
      .map(key => `${key} rises more than 10%, from ${base[key]} to ${size[key]}`),
    ...(size.filesCeilingMB > (base ?? recorded).filesCeilingMB
      ? [`filesCeilingMB rises from ${(base ?? recorded).filesCeilingMB} to ${size.filesCeilingMB}`] : []),
  ];
  if (!approved) {
    problems.push(...raises(recorded).map(raise => `${raise}, and this change adds no new approved value.`));
    if (raises(next).length) next.approved = "XEN-<number>: <what the owner agreed to>";
  }
  return { problems, warnings, next, needsApproval: approved ? [] : raises(next) };
}

function isCode(path) {
  const file = openSync(path, "r");
  try {
    const magic = Buffer.alloc(4);
    readSync(file, magic);
    return machO.has(magic.toString("hex"));
  } finally {
    closeSync(file);
  }
}

// Counts what an iPhone with a 3x screen downloads. A build for testing also holds the test bundle, which never ships.
export function measure(app) {
  const work = mkdtempSync(join(tmpdir(), "xenon-app-size-"));
  const images = [], others = [];
  let files = 0, code = 0;
  try {
    for (const entry of readdirSync(app, { recursive: true, withFileTypes: true })) {
      const path = join(entry.parentPath, entry.name);
      const name = relative(app, path);
      if (!entry.isFile() || /(^|\/)[^/]+\.xctest\//u.test(name)) continue;
      if (entry.name === "Assets.car") {
        const thinned = join(work, "Assets.car");
        execFileSync("xcrun", ["assetutil", "-i", "phone", "-s", "3", "-o", thinned, path], { stdio: "pipe" });
        files += statSync(thinned).size;
        const rows = JSON.parse(execFileSync("xcrun", ["assetutil", "-I", thinned], { maxBuffer: 1 << 28, stdio: "pipe" }));
        for (const row of rows.filter(row => row.PixelWidth)) {
          images.push({ bytes: row.SizeOnDisk, label: [`${row.Name} (${name})`, row.Appearance,
            `${row.PixelWidth}x${row.PixelHeight}`, row.Compression ?? row.Encoding].filter(Boolean).join(", ") });
        }
        rmSync(thinned);
        continue;
      }
      const bytes = statSync(path).size;
      const compiled = isCode(path);
      if (compiled) code += bytes; else files += bytes;
      others.push({ bytes, label: compiled ? `${name} (code)` : name });
    }
  } finally {
    rmSync(work, { recursive: true, force: true });
  }
  const largest = list => list.sort((a, b) => b.bytes - a.bytes).slice(0, 15);
  return { filesMB: mb(files), codeMB: mb(code), resources: readdirSync(app), images: largest(images), others: largest(others) };
}

function recordedIn(commit) {
  if (!execFileSync("git", ["ls-tree", "--name-only", commit, "--", record], { encoding: "utf8" })) return null;
  return JSON.parse(execFileSync("git", ["show", `${commit}:${record}`], { encoding: "utf8" }));
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const { values, positionals: [app] } = parseArgs({
    allowPositionals: true, options: { base: { type: "string" }, "files-only": { type: "boolean" } },
  });
  if (!app) throw new Error("usage: node scripts/app-size.mjs <Xenon.app> [--base <commit>] [--files-only]");
  const recorded = JSON.parse(readFileSync(record, "utf8"));
  const base = values.base ? recordedIn(values.base) : null;
  const size = measure(app);
  for (const [title, list] of [["Largest images on a 3x iPhone", size.images], ["Largest other files", size.others]]) {
    console.log(`\n${title}:`);
    for (const { bytes, label } of list) console.log(`${mb(bytes).toFixed(2).padStart(8)} MB  ${label}`);
  }
  console.log(`\nFiles: ${size.filesMB.toFixed(1)} MB (recorded ${fileRecord(recorded, size).filesMB}, ceiling ${recorded.filesCeilingMB})`);
  console.log(`Code:  ${size.codeMB.toFixed(1)} MB (recorded ${recorded.codeMB} for a Debug build)`);
  const { problems, warnings, next, needsApproval } = check(size, recorded, base, { filesOnly: values["files-only"] });
  for (const warning of warnings) console.log(`::warning::App size: ${warning}`);
  if (problems.length) {
    console.log("");
    for (const problem of problems) console.log(`::error::App size: ${problem}`);
    console.log(`\nIf the change is intended, commit this as ${record}:\n${JSON.stringify(next, null, 2)}`);
    if (needsApproval.length) console.log(`It needs the owner's approval first: ${needsApproval.join("; ")}.`);
    console.log('See "App size" in AGENTS.md.');
    process.exitCode = 1;
  }
}
