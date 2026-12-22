// The GitHub release binaries the scripts run, each pinned to a tag and the SHA-256 of its asset. A binary downloads
// and is checked on first use into node_modules/.cache, so none is vendored or taken from Homebrew.
// scripts/tool-updates.cjs compares every tag with upstream's latest release.
const { execFileSync } = require("node:child_process");
const { createHash } = require("node:crypto");
const { existsSync, mkdirSync, readFileSync, rmSync } = require("node:fs");
const { join } = require("node:path");

const releases = {
  XcodeGen: {
    repo: "yonaskolb/XcodeGen", tag: "2.49.0", asset: "xcodegen.zip", binary: "xcodegen/bin/xcodegen",
    sha256: "ae5598b33a19ad1e23e775d6648f97375c3529c970905f489358a21055b65e53",
  },
  // Turns off the simulator services Xenon's tests don't use before a hosted shard boots its simulator.
  simslim: {
    repo: "mobai-app/simslim", tag: "v0.18.0", asset: "simslim-v0.18.0-macos-arm64.tar.gz", binary: "simslim",
    sha256: "d161ce938945239bbaaea767969c56235cff4ed7605c0d60324a2646263c0020",
  },
};

/** The path of a pinned release's binary, downloaded and checked the first time. */
function install(name) {
  const { repo, tag, asset, binary, sha256 } = releases[name];
  const dir = join(__dirname, "..", "node_modules", ".cache", name.toLowerCase(), tag);
  const path = join(dir, binary);
  if (existsSync(path)) return path;
  rmSync(dir, { recursive: true, force: true });
  mkdirSync(dir, { recursive: true });
  const archive = join(dir, asset);
  try {
    execFileSync("curl", ["-fsSL", "--connect-timeout", "10", "--retry", "5", "--retry-all-errors",
      `https://github.com/${repo}/releases/download/${tag}/${asset}`, "-o", archive], { stdio: "inherit" });
    const actual = createHash("sha256").update(readFileSync(archive)).digest("hex");
    if (actual !== sha256) throw new Error(`${asset} ${tag} has SHA-256 ${actual}, expected ${sha256}`);
    // macOS tar reads both zip and gzip archives.
    execFileSync("tar", ["-xf", archive, "-C", dir], { stdio: "inherit" });
  } catch (error) {
    rmSync(dir, { recursive: true, force: true }); // a partial download or extraction never counts as installed
    throw error;
  }
  return path;
}

module.exports = { releases, install };
