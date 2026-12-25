#!/usr/bin/env node
// pnpm tool-updates. Keep the GitHub client shared with design-update.mjs.
const { spawnSync } = require("node:child_process");
const { parseArgs } = require("node:util");
const { REPO } = require("../site/repository.mjs");
const { SHA_RE: sha, SEMVER_RE: version } = require("./lib/cli.mjs");
const { inventory } = require("./tool-updates-inventory.cjs");

const token = process.env.GITHUB_TOKEN || process.env.GH_TOKEN;
const cache = new Map();
async function get(url, headers = {}, optional = false) {
  const response = await fetch(url, { headers, signal: AbortSignal.timeout(30000) });
  if (optional && response.status === 404) return null;
  if (!response.ok) throw Error("GET " + url + ": " + response.status);
  return response.json();
}
function api(path) {
  if (!cache.has(path)) cache.set(path, get("https://api.github.com/" + path, {
    accept: "application/vnd.github+json", ...(token && { authorization: "Bearer " + token }),
  }, true));
  return cache.get(path);
}

async function upstream(pin) {
  const { current, source, repo, kind, id } = pin;
  if (pin.name === "@xenonbrowser/design") {
    const result = spawnSync(process.execPath, ["scripts/design-update.mjs"], { encoding: "utf8" });
    if (![0, 1].includes(result.status)) throw Error(result.stderr || "design-update failed");
    const next = result.stdout.match(/-> .*?\(([a-f0-9]{40})\)/)?.[1];
    if (result.status && !next) throw Error("unknown design-update result");
    return { candidate: next ?? current, hold: "managed by pnpm design-update" };
  }
  if (repo) {
    const path = "repos/" + repo;
    const release = await api(path + "/releases/latest");
    if (release?.prerelease || release?.draft) return { hold: "no stable release" };
    if (kind === "binary") {
      const candidate = release?.tag_name;
      if (!version.test(candidate?.replace(/^v/, ""))) throw Error("unsupported release tag");
      const asset = pin.asset.replace(current, candidate);
      const assets = (release?.assets ?? []).filter(a => a.name === asset);
      if (assets.length !== 1) throw Error("missing or ambiguous asset " + asset);
      const checksum = assets[0].digest?.match(/^sha256:([a-f0-9]{64})$/)?.[1];
      if (!checksum) throw Error("missing release asset checksum");
      if (candidate === current && checksum !== pin.sha256) throw Error("release checksum changed");
      return { candidate, oldAsset: pin.asset, asset, checksum, link: release.html_url };
    }
    const ref = release?.tag_name ?? (await api(path))?.default_branch;
    if (!ref) throw Error("no release or default branch");
    const candidate = (await api(path + "/commits/" + encodeURIComponent(ref)))?.sha;
    if (!sha.test(candidate)) throw Error("unresolved commit " + ref);
    const link = release?.html_url ?? "https://github.com/" + repo + "/commit/" + candidate;
    if (current !== candidate) {
      const comparison = await api(path + "/compare/" + current + "..." + candidate);
      if (!comparison) throw Error("cannot compare revisions");
      if (comparison.status !== "ahead") return { candidate, link, hold: "upstream is " + comparison.status };
    }
    return { candidate, link, ref };
  }
  if (kind === "npm") {
    const candidate = (await get(source + "/latest")).version;
    return { candidate, link: "https://www.npmjs.com/package/" + pin.name + "/v/" + candidate };
  }
  if (kind === "cargo") {
    const info = await get(source, { "User-Agent": REPO + " dependency check" });
    const candidate = info.crate.max_stable_version;
    const hold = !pin.spec.startsWith("=") && !candidate.startsWith(pin.spec + ".") ? "outside Cargo requirement" : undefined;
    return { candidate, hold, link: "https://crates.io/crates/" + pin.name + "/" + candidate };
  }
  if (id === "node") {
    const lts = (await get(source + "/dist/index.json")).find(release => release.lts);
    return { candidate: lts.version.slice(1).split(".")[0] };
  }
  if (id === "rust") {
    const response = await fetch(source + "/dist/channel-rust-stable.toml", { signal: AbortSignal.timeout(30000) });
    if (!response.ok) throw Error("Rust channel unavailable");
    const candidate = (await response.text()).match(/\[pkg\.rust\]\s*version = "(\d+\.\d+\.\d+)/)?.[1];
    if (!candidate) throw Error("unknown Rust channel");
    return { candidate };
  }
  if (!pin.hold) throw Error("unsupported source");
  return {};
}

async function check(pin) {
  try {
    if (pin.error) throw Error(pin.error);
    const next = await upstream(pin);
    const { candidate } = next;
    let hold = pin.hold || next.hold;
    if (!hold && !pin.repo) {
      if (/^\d+\.\d+\.\d+-/.test(candidate)) hold = "prerelease";
      else if (!version.test(candidate)) throw Error("invalid stable version");
    }
    if (!hold && !sha.test(candidate) &&
        candidate.localeCompare(pin.current, "en", { numeric: true }) < 0) hold = "older upstream version";
    const state = candidate === pin.current ? "current" : hold ? "hold" : "update";
    return { ...pin, ...next, state, hold };
  } catch (error) {
    return { ...pin, state: "error", error: error.message };
  }
}

async function main() {
  const { values } = parseArgs({ options: {
    write: { type: "string" }, pr: { type: "string" }, ticket: { type: "string" },
    "reviewed-patch": { type: "string" }, verify: { type: "boolean" },
  } });
  if (values.write && values.pr) throw Error("select either --write or --pr");
  const id = values.write ?? values.pr;
  const pins = inventory().filter(pin => id === undefined || pin.id === id);
  if (id !== undefined && pins.length !== 1) throw Error("unknown or ambiguous dependency: " + id);
  if (values.verify) {
    if (id !== undefined) throw Error("--verify cannot write proposals");
    const errors = pins.filter(pin => pin.error);
    for (const pin of errors) console.error(pin.id, pin.error);
    if (errors.length) return 2;
    console.log("Verified local pins and asset checksums:", pins.length);
    return 0;
  }
  const results = [];
  for (const pin of pins) {
    const row = await check(pin);
    results.push(row);
    console.log(row.state, row.id, row.current ?? "-", "->", row.candidate ?? "-", row.source ?? "-",
      row.ref ?? "", row.error || row.hold || "");
  }
  if (results.some(r => r.state === "error")) return 2;
  if (id !== undefined) {
    const row = results[0];
    if (row.state === "hold") throw Error(row.hold);
    if (row.state === "update") await require("./tool-updates-proposal.cjs").propose(row, Boolean(values.pr), values.ticket, values["reviewed-patch"]);
    return 0;
  }
  return results.some(r => r.state === "update") ? 1 : 0;
}

module.exports = { api };
if (require.main === module) main().then(code => { process.exitCode = code; }, error => {
  console.error(error.message);
  process.exitCode = 2;
});
