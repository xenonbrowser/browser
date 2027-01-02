// Read the repository's exact pin formats. Unknown forms stay visible in the report.
const { execFileSync } = require("node:child_process");
const { createHash } = require("node:crypto");
const { readFileSync, existsSync } = require("node:fs");
const { dirname } = require("node:path");
const { SHA_RE: sha, SEMVER_RE: version } = require("./lib/cli.mjs");
const { packages } = require("./third-party.json");
const policy = require("./update-policy.json");

const read = file => readFileSync(file, "utf8");
const json = file => JSON.parse(read(file));
const digest = /^[a-f0-9]{64}$/;
const project = "Xenon.xcodeproj/project.pbxproj";
const cargo = "Core/AdblockFFI/Cargo.toml";
const lock = "pnpm-lock.yaml";

// pnpm writes separate tool and workspace documents. Check the matching importer's
// specifier, resolved version and package integrity, even when several versions coexist.
function lockError(file, name, spec, resolved) {
  const docs = read(lock).split(/^---$/m);
  const doc = name === "pnpm" ? docs.find(s => s.includes("packageManagerDependencies:")) : docs.at(-1);
  const key = s => s.trim().replace(/:$/, "").replace(/^['"]|['"]$/g, "");
  const blocks = (s, indent) => (s ?? "").split(new RegExp("^ {" + indent + "}(?=\\S)", "m"));
  const importer = blocks(doc?.split(/^packages:/m)[0], 2).find(b => key(b.split("\n")[0]) === dirname(file));
  const dep = blocks(importer, 6).find(b => key(b.split("\n")[0]) === name);
  // pnpm adds the hash of a package's local patch to its version.
  const value = k => dep?.match(new RegExp("^        " + k + ": (.+?)(?:\\(patch_hash=\\w+\\))?$", "m"))?.[1];
  if (value("specifier") !== spec || value("version") !== resolved) return "inconsistent pnpm lockfile";
  const [entries, snapshots] = (doc?.split(/^packages:/m)[1] ?? "").split(/^snapshots:/m);
  // pnpm itself is a native program in one package per platform, which its snapshot lists.
  const platforms = name === "pnpm" ? [...new Set(snapshots?.match(/@pnpm\/exe\.[\w-]+/g))] : [];
  if (name === "pnpm" && !platforms.length) return "missing pnpm platform packages";
  for (const id of [name, ...platforms]) {
    const entry = blocks(entries, 2).find(b => key(b.split("\n")[0]) === id + "@" + resolved);
    if (!/integrity: sha512-[A-Za-z0-9+/]{86}==/.test(entry ?? "")) return "missing pnpm integrity for " + id;
  }
}

function npmPins(file, add) {
  const manifest = json(file);
  for (const field of ["devDependencies", "dependencies", "optionalDependencies", "peerDependencies", "packageManager"]) {
    const entries = field === "packageManager" && manifest.packageManager
      ? { pnpm: manifest.packageManager.replace(/^pnpm@/, "") } : manifest[field];
    for (const [name, spec] of Object.entries(entries ?? {})) {
      const git = /^github:([\w.-]+\/[\w.-]+)#([a-f0-9]{40})$/.exec(spec);
      const current = git?.[2] ?? spec;
      const source = git ? "https://github.com/" + git[1] : "https://registry.npmjs.org/" + encodeURIComponent(name);
      const resolved = git ? "https://codeload.github.com/" + git[1] + "/tar.gz/" + current : spec;
      const bundled = packages.filter(p => p.package === name);
      add({ id: file === "package.json" ? name : dirname(file) + ":" + name, name, field, spec,
        kind: "npm", file, source, repo: git?.[1], current, bundled, files: [file, lock],
        error: !git && !version.test(spec) ? "unsupported package pin" : lockError(file, name, spec, resolved) });
    }
  }
}

function swiftPins(add) {
  const resolved = json("Package.resolved").pins;
  const urls = new Set();
  for (const [, args] of read("Package.swift").matchAll(/\.package\s*\(([^)]*)\)/g)) {
    const url = args.match(/url:\s*"([^"]+)"/)?.[1];
    const repo = url?.replace(/^https:\/\/github.com\//, "").replace(/\.git$/, "");
    const current = args.match(/revision:\s*"([^"]+)"/)?.[1];
    const matches = resolved.filter(p => p.location === url);
    const error = !sha.test(current) || !/^[\w.-]+\/[\w.-]+$/.test(repo) ? "unsupported Swift package " + args.trim()
      : matches.length !== 1 || urls.has(url) || matches[0].state.revision !== current ? "inconsistent Swift revisions" : undefined;
    urls.add(url);
    add({ id: "swift:" + repo, kind: "swift", source: url, repo, current, error,
      files: ["Package.swift", "Package.resolved"] });
  }
  // The project gets its packages through Package.swift.
  for (const [, url] of read("project.yml").matchAll(/^\s+url: (https:\/\/\S+)$/gm)) {
    add({ id: url, error: "unsupported project.yml dependency" });
  }
}

function cargoPins(add) {
  const locked = read(cargo.replace("toml", "lock")).split("[[package]]");
  let dependencies = false;
  for (const line of read(cargo).split("\n")) {
    if (line.startsWith("[")) dependencies = /dependencies\]$/.test(line);
    if (!dependencies || !line.trim() || line.startsWith("[") || /^\s*#/.test(line)) continue;
    const [, name, spec] = line.match(/^([\w-]+)\s*=\s*(?:\{\s*version\s*=\s*)?"([^"]+)"/) ?? [];
    const matches = locked.filter(s => s.includes('name = "' + name + '"'));
    const current = matches[0]?.match(/version = "([^"]+)"/)?.[1];
    const error = !name || !/^(?:=\d+\.\d+\.\d+|\d+)$/.test(spec) ? "unsupported Cargo pin " + line
      : matches.length !== 1 || !(spec === "=" + current || current?.startsWith(spec + ".")) ? "inconsistent Cargo lockfile"
      : !digest.test(matches[0].match(/checksum = "(\w+)"/)?.[1]) ? "missing Cargo checksum" : undefined;
    const files = [cargo, cargo.replace("toml", "lock")];
    if (name === "adblock") files.push("NOTICE.md", "XenonApp/Resources/Acknowledgements.json");
    add({ id: "cargo:" + name, name, kind: "cargo", source: "https://crates.io/api/v1/crates/" + name,
      current, spec, line, files, error: error || (name === "adblock" && files.slice(2).some(file =>
        !read(file).includes("https://github.com/brave/adblock-rust/tree/v" + current)) ? "stale adblock attribution" : undefined) });
  }
}

function inventory() {
  const { releases } = require("./pinned-releases.cjs");
  const pins = [];
  function add(pin) {
    if (pins.some(p => p.id === pin.id)) pin.error = "ambiguous dependency " + pin.id;
    pins.push({ hold: policy.holds[pin.id], ...pin });
  }
  const paths = execFileSync("git", ["ls-files", "-z", "--cached", "--others", "--exclude-standard"],
    { encoding: "utf8" }).split("\0").filter(f => f && existsSync(f));
  const actions = new Map(), xcode = new Set();
  for (const file of paths) {
    if (/(^|\/)package\.json$/.test(file)) npmPins(file, add);
    if (file === "Package.swift") swiftPins(add);
    else if (file === cargo) cargoPins(add);
    else if (/(^|\/)(Cargo.toml|Package.swift|go.mod|Gemfile|requirements.txt|pyproject.toml|\.gitmodules)$/.test(file)) {
      add({ id: file, error: "unsupported manifest" });
    }
    if (!/^\.github\/.*\.ya?ml$/.test(file)) continue;
    const contents = read(file);
    for (const [, pin] of contents.matchAll(/^\s*(?:-\s*)?uses:\s*['"]?([^\s'"]+)/gm)) {
      if (pin.startsWith("./")) continue;
      const [target, current, extra] = pin.split("@");
      const repo = target.split("/").slice(0, 2).join("/");
      // A repository's actions share its code, so they move together.
      const key = repo + "@" + current;
      if (!actions.has(key)) actions.set(key, { kind: "action", repo, current, files: [], source: "https://github.com/" + repo });
      const action = actions.get(key);
      if (extra !== undefined || !sha.test(current) || !/^[\w.-]+\/[\w.-]+(?:\/[\w./-]+)?$/.test(target)) action.error ??= "unsupported action pin " + pin;
      if (!action.files.includes(file)) action.files.push(file);
    }
    for (const [, value] of contents.matchAll(/^\s*xcode-version:\s*['"]?([\d.]+)/gm)) xcode.add(value);
  }
  for (const action of actions.values()) {
    const split = [...actions.values()].filter(a => a.repo === action.repo).length > 1;
    add({ ...action, id: "action:" + action.repo + (split ? "@" + action.current : "") });
  }
  if (xcode.size) add({ id: "xcode", source: "https://developer.apple.com/xcode/", current: [...xcode].join(","),
    error: xcode.size > 1 ? "inconsistent Xcode pins" : undefined });
  if (paths.includes(".node-version")) {
    const current = read(".node-version").trim();
    add({ id: "node", current, source: "https://nodejs.org",
      error: version.test(current) ? undefined : "unsupported Node version " + current });
  }
  if (paths.includes("rust-toolchain.toml")) add({ id: "rust", current: read("rust-toolchain.toml").match(/channel = "(.*?)"/)?.[1],
    source: "https://static.rust-lang.org" });
  for (const [id, tool] of Object.entries(releases)) {
    add({ id, kind: "binary", ...tool, current: tool.tag, source: "https://github.com/" + tool.repo,
      files: ["scripts/pinned-releases.cjs"], error: digest.test(tool.sha256) ? undefined : "missing binary checksum" });
  }
  for (const { source, files, license } of policy.assets) {
    for (const [file, current] of Object.entries(files)) {
      const path = "XenonApp/Resources/Assets.xcassets/" + file;
      add({ id: file, source, current, hold: license + " artwork, review manually against NOTICE.md",
        error: !existsSync(path) || createHash("sha256").update(readFileSync(path)).digest("hex") !== current
          ? "vendored asset checksum drift" : undefined });
    }
  }
  for (const name of new Set(packages.map(p => p.package))) {
    if (!pins.some(p => p.id === name)) add({ id: name, error: "missing third-party package pin" });
  }
  return pins;
}
module.exports = { inventory, project };
