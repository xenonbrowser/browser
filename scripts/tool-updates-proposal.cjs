// One reviewed pin per patch. Never publish from the scheduled check.
const { execFileSync } = require("node:child_process");
const { createHash } = require("node:crypto");
const { readFileSync, writeFileSync } = require("node:fs");
const { inventory, project } = require("./tool-updates-inventory.cjs");
const read = file => readFileSync(file, "utf8");
const git = (...args) => execFileSync("git", args, { encoding: "utf8" }).trim();
const gh = (...args) => execFileSync("gh", ["pr", ...args], { encoding: "utf8" }).trim();
const pins = "scripts/pinned-releases.cjs";

function edit(file, before, after) {
  const contents = read(file);
  if (contents.split(before).length !== 2) throw Error("missing or ambiguous pin in " + file);
  writeFileSync(file, contents.replace(before, () => after));
}

function regenerate(row, run) {
  const { files, candidate, current, kind, id, name } = row;
  if (kind === "npm") {
    const manifest = JSON.parse(read(row.file));
    if (row.field === "packageManager") manifest.packageManager = "pnpm@" + candidate;
    else manifest[row.field][name] = row.spec.replace(current, candidate);
    writeFileSync(row.file, JSON.stringify(manifest, null, 2) + "\n");
    run("pnpm", "install", "--no-frozen-lockfile", "--ignore-scripts");
    run("pnpm", "install", "--frozen-lockfile", "--ignore-scripts");
    if (row.bundled.length) {
      run("pnpm", "xcodegen", "generate");
      const derived = ".build/dependency-check";
      run("xcodebuild", "build-for-testing", "-project", "Xenon.xcodeproj", "-scheme", "Xenon",
        "-destination", "generic/platform=iOS Simulator", "ARCHS=arm64", "CODE_SIGNING_ALLOWED=NO", "-derivedDataPath", derived);
      run("scripts/third-party.sh", "--check", derived + "/Build/Products/Debug-iphonesimulator/Xenon.app");
      if (name === "darkreader") run("xcrun", "swift", "test", "--filter", "PageToolsTests/.*[dD]arkPage");
    }
  } else if (kind === "swift") {
    edit("Package.swift", current, candidate);
    edit("project.yml", current, candidate);
    run("pnpm", "xcodegen", "generate");
    run("xcrun", "swift", "package", "resolve");
  } else if (kind === "cargo") {
    if (row.spec.startsWith("=")) edit(files[0], row.line, row.line.replace(current, candidate));
    if (name === "adblock") {
      for (const file of files.slice(2)) {
        const url = "https://github.com/brave/adblock-rust/tree/v" + current;
        edit(file, url, url.replace(current, candidate));
      }
      edit("NOTICE.md", "adblock-rust v" + current, "adblock-rust v" + candidate);
    }
    run("cargo", "update", "--manifest-path", files[0], "-p", name, "--precise", candidate);
  } else if (kind === "action") {
    for (const file of files) {
      writeFileSync(file, read(file).split("\n").map(line => {
        const [target, pinned] = line.match(/^\s*(?:-\s*)?uses:\s*['"]?([^\s'"]+)/)?.[1].split("@") ?? [];
        if (pinned !== current || !(target + "/").startsWith(row.repo + "/")) return line;
        return line.replace("@" + current, "@" + candidate).replace(/ # v?\d+\.\d+\.\d+$/, "");
      }).join("\n"));
    }
  } else if (kind === "binary") {
    edit(pins, 'tag: "' + current + '"', 'tag: "' + candidate + '"');
    if (row.asset !== row.oldAsset) edit(pins, row.oldAsset, row.asset);
    edit(pins, row.sha256, row.checksum);
    // Load the changed module in a fresh process. install verifies the downloaded archive.
    run("node", "-e", "require('./scripts/pinned-releases.cjs').install(process.argv[1])", id);
    if (id === "XcodeGen") run("pnpm", "xcodegen", "generate");
    delete require.cache[require.resolve("./pinned-releases.cjs")];
  } else throw Error("no updater for " + id);
}

// Whether generating the project changed more than the package's own files among the build phase's inputs. A new version
// can add or remove rule files. A second run must give the same project.
function projectDrifted(name, before, run) {
  const after = read(project);
  if (after === before) return false;
  const rest = text => text.split("\n").filter(line => !line.trim().startsWith('"$(SRCROOT)/node_modules/' + name + "/")).join("\n");
  if (rest(after) !== rest(before)) return true;
  run("pnpm", "xcodegen", "generate");
  return read(project) !== after;
}

function propose(row, publish, ticket, reviewedPatch) {
  const { id, current, candidate, kind } = row;
  const branch = "build/" + ticket + "-dependency-" + createHash("sha256").update(id + "@" + candidate).digest("hex").slice(0, 16);
  const title = "build(" + (row.bundled?.length || ["swift", "cargo"].includes(kind) ? "app" : "tooling") +
    "): update " + id + " to " + candidate + " (" + ticket + ")";
  if (publish) {
    if (!/^XEN-[1-9]\d*$/.test(ticket)) throw Error("--pr requires --ticket XEN-<number>");
    const existing = JSON.parse(gh("list", "--base", "main", "--head", branch, "--state", "all", "--json", "url"));
    if (existing.length) return console.log("Already proposed:", existing[0].url);
    if (git("status", "--porcelain") || git("rev-parse", "HEAD") !== git("ls-remote", "origin", "refs/heads/main").split("\t")[0]) {
      throw Error("start from a clean checkout at origin/main");
    }
  }
  const allowed = new Set(row.files);
  if (row.bundled?.length || id === "XcodeGen") allowed.add(project);
  if (git("diff", "--name-only", "--", ...allowed) || git("diff", "--cached", "--name-only", "--", ...allowed)) {
    throw Error("save existing edits to proposal files first");
  }
  const original = new Map([...allowed].map(file => [file, read(file)]));
  const checks = [];
  const run = (cmd, ...args) => {
    checks.push([cmd, ...args].join(" "));
    const { GH_TOKEN, GITHUB_TOKEN, ...env } = process.env;
    execFileSync(cmd, args, { stdio: "inherit", env });
  };
  try {
    regenerate(row, run);
    const updated = inventory()
      .find(p => p.current === candidate && (kind === "action" ? p.repo === row.repo : p.id === id));
    if (!updated || updated.error) throw Error(updated?.error || "regeneration did not resolve " + candidate);
    if (row.bundled?.length && projectDrifted(row.name, original.get(project), run)) throw Error("generated project drift");
    if (kind === "cargo") {
      // The mandatory iOS pre-push hook builds AdblockFFI too. Stop before
      // either build unless a reviewer accepted this exact manifest and lock.
      const hash = createHash("sha256");
      for (const file of allowed) hash.update(file).update("\0").update(read(file)).update("\0");
      const digest = hash.digest("hex");
      if (!publish) console.log("Review crate sources and the full diff before publication. Patch SHA-256:", digest);
      else {
        if (reviewedPatch !== digest) throw Error("run --write and review this Cargo patch before --pr --reviewed-patch SHA256");
        run("cargo", "test", "--locked", "--manifest-path", row.files[0]);
        run("scripts/third-party.sh", "--build");
      }
    }
    run("node", "--test", "scripts/ci-routing.test.cjs");
    git("diff", "--check", "--", ...allowed);
  } catch (error) {
    for (const [file, data] of original) writeFileSync(file, data);
    throw Error("Update failed, restored pins. Check integration and local patches. " + error.message);
  }
  const diff = git("diff", "--stat", "--", ...allowed);
  const body = [
    "## Change", id + " " + current + " → " + candidate, row.link ?? row.source,
    "## Diff", "```", diff, "```", "## Validation", ...checks.map(c => "- " + c),
    ...(row.bundled?.length ? ["Check upstream license and local integration before merge.",
      ...row.bundled.map(p => p.destination + " ← " + p.files.join(", "))] : []),
    "## Risk and rollback", "Review compatibility and attribution. Close to hold this candidate or revert the merge commit to roll back.",
  ].join("\n");
  console.log(body);
  if (!publish) return;
  const changed = git("diff", "--name-only", "HEAD").split("\n").filter(Boolean);
  if (changed.some(file => !allowed.has(file)) || git("ls-files", "--others", "--exclude-standard")) {
    throw Error("unexpected files changed during regeneration");
  }
  git("switch", "-c", branch);
  git("add", "--", ...allowed);
  git("commit", "-m", title, "--", ...allowed);
  git("push", "origin", "HEAD:refs/heads/" + branch);
  console.log(gh("create", "--draft", "--base", "main", "--head", branch, "--title", title, "--body", body));
}
module.exports = { propose };
