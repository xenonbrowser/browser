// Retirement is an owner-reviewed, read-only Pipeline operation. Never expose
// the operator's token to a build, a git hook, or pull request CI.
import { execFileSync } from "node:child_process";
import { hash } from "node:crypto";
import { existsSync, globSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, renameSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { isDeepStrictEqual, parseArgs } from "node:util";
import { git, SEMVER_RE, SHA_RE } from "./cli.mjs";
import { buildFeatures, decisionsPath, firstHighlights, flag, json, manifest, mirrors, pipelineManifest, planAt, registry } from "./features.mjs";

const repository = "xenonbrowser/browser";
const digest = value => hash("sha256", JSON.stringify(value));
const at = (base, path) => JSON.parse(git(["show", base + ":" + path]));

function check(ok, message) {
  if (!ok) throw new Error(message);
}

function pipeline() {
  const { PIPELINE_TOKEN: token, PIPELINE_ORIGIN: origin } = process.env;
  delete process.env.PIPELINE_TOKEN;
  check(!process.env.GITHUB_ACTIONS && token && origin?.startsWith("https://") && new URL(origin).origin === origin,
    "Run outside Actions with PIPELINE_ORIGIN and a repository-scoped PIPELINE_TOKEN");
  return async (path, query) => {
    const response = await fetch(origin + "/api/" + path + "?" + new URLSearchParams({ repository, ...query }), {
      redirect: "error", cache: "no-store", signal: AbortSignal.timeout(30_000), headers: { authorization: "Bearer " + token },
    });
    check(response.ok, "Pipeline " + path + " refused retirement (HTTP " + response.status + ")");
    return response.json();
  };
}

async function decision(api, declaration, base) {
  const featureId = declaration.id;
  const current = await api("feature-flags", { featureId });
  const { flag, revision, cleanup } = current;
  check(current.repository === repository && current.status === "current" && Number.isSafeInteger(revision) && revision > 0 &&
    flag?.availability === "distribution" && flag.hold === null && flag.retired === false &&
    Object.entries(declaration).every(([key, value]) => isDeepStrictEqual(value, flag[key])),
    "Expected current, unheld Distribution decision for " + featureId);
  check(current.head === base, "Default branch changed. Refresh main and review a new preview.");
  const e = cleanup?.evidence;
  check(cleanup?.state === "outstanding" && !cleanup.problem && /^XEN-[1-9]\d*$/u.test(cleanup.ticket?.key) &&
    e?.repository === repository && e.featureId === featureId && e.platform === "IOS" && e.bundleId === "dev.kil.xenon" &&
    [e.appId, e.repositoryId, e.runId, e.number].every(n => typeof n === "string" && /^[1-9]\d*$/u.test(n)) &&
    Number.isSafeInteger(e.revision) && e.revision > 0 && e.revision <= revision && SEMVER_RE.test(e.version) &&
    SHA_RE.test(e.sha) && e.snapshotId && e.appleBuildId && /^[a-f0-9]{64}$/u.test(e.archiveSha256) &&
    Number.isFinite(Date.parse(e.observedAt)) && ["testflight", "store"].includes(e.channel) &&
    Date.parse(e.observedAt) >= Date.parse(e.availableAt), "Missing verified public cleanup and ticket for " + featureId);
  return { revision, cleanup: cleanup.ticket.key, evidence: e };
}

async function shipment(api, e) {
  const { detail } = await api("releases/builds", { build: "apple-" + e.appleBuildId });
  const { apple, archive } = detail ?? {};
  const { snapshot, receipt } = archive ?? {};
  const matches = (row, fields) => fields.every(key => row?.[key] === e[key]);
  const product = ["appId", "platform", "bundleId", "version", "number", "sha"];
  check(detail?.verified === true && apple?.id === e.appleBuildId && apple[e.channel === "store" ? "storeAt" : "publicAt"] === e.availableAt &&
    matches(apple, ["version", "number"]) && snapshot?.variant === "distribution" && snapshot.id === e.snapshotId &&
    matches(snapshot, [...product, "repository", "repositoryId", "runId", "revision"]) &&
    Array.isArray(snapshot.included) && snapshot.included.includes(e.featureId) && snapshot.flags.some(f => f.id === e.featureId && f.included === true &&
      f.availability === "distribution" && !f.hold), "Public shipment does not match the enabled build");
  check(receipt?.variant === "distribution" && matches(receipt, [...product, "snapshotId", "archiveSha256"]) &&
    isDeepStrictEqual(receipt.included, snapshot.included), "Verified product receipt differs from the public build");
}

async function retireDeclaration(api, feature, decision, proof, base) {
  const { revision, cleanup, evidence } = proof;
  const { id, highlights = [] } = feature;
  if (highlights.some(page => page.approval)) {
    const { publications } = await api("release-notes/history");
    const entries = at(base, ".github/feature-notes.json").filter(row => row.featureId === evidence.featureId && row.approved);
    check(entries.length === 1 && Array.isArray(publications), "Missing approved launch or publication history");
    entries[0].highlights = highlights.filter(page => page.approval).map(page => page.id);
    for (const audience of ["internal", "distribution"]) {
      const snapshot = { variant: audience === "internal" ? "internalOnly" : "distribution", included: [evidence.featureId] };
      for (const first of firstHighlights(snapshot, entries, publications)) {
        highlights.find(page => page.id === first.id)[audience] = { version: first.version, number: first.number };
      }
    }
  }
  const approval = "Pipeline Distribution " + id + " revision " + revision + " (" + cleanup + ")";
  feature.resolution = { outcome: "activated", approval, evidence: (evidence.channel === "store" ? "App Store " : "Public TestFlight ") + evidence.version + " (" + evidence.number + ")",
    retirement: { revision, cleanup, digest: digest(evidence) } };
  Object.assign(decision, { decision: "include", approval, review: evidence.version });
}

// Recognize only the scaffold's line-oriented guards. Reject ambiguous lexical
// contexts instead of interpreting a directive embedded in a string or comment.
function unwrap(path, condition) {
  const source = readFileSync(path, "utf8");
  const token = new RegExp("\\b" + condition + "\\b");
  if (!token.test(source)) return;
  const manual = line => path + ": simplify " + line.trim() + " manually before retirement";
  check(!/\/\*|"""|#\//u.test(source), manual("multiline literals or block comments"));
  const stack = [], output = [];
  let keep = true;
  for (const line of source.split(/(?<=\n)/u)) {
    const code = line.split("//", 1)[0].trim();
    const directive = /^#(if|elseif|else|endif)\b/u.exec(code)?.[1];
    const selected = directive === "if" && code.split(/\s+/u).slice(1).join(" ") === condition;
    check(!token.test(line) || selected, manual(line));
    if (directive === "if") {
      stack.push({ keep, selected });
      if (selected) continue;
    } else if (directive) {
      const frame = stack.at(-1);
      check(frame && (!frame.closed || directive === "endif") &&
        (directive === "elseif" || code === "#" + directive), manual(line));
      if (directive === "endif") {
        stack.pop();
        keep = frame.keep;
      } else {
        frame.closed = directive === "else";
        if (frame.selected) keep = false;
      }
      if (frame.selected) continue;
    }
    if (keep) output.push(line);
  }
  check(!stack.length, manual("unbalanced conditional"));
  writeFileSync(path, output.join(""));
}

function promote({ root, id, extensions = [] }) {
  const groups = [["App", "XenonApp"], ["Resources", "XenonApp/Resources"], ["Core", "Core/Sources/XenonCore"],
    ...extensions.map(target => ["Extensions/" + target, "Extensions/" + target])];
  for (const [from, to] of groups) {
    const source = join(root, from), destination = join(to, id);
    check(!existsSync(destination), "Resolve conflicting destination manually: " + destination);
    rmSync(join(source, ".gitkeep"), { force: true });
    if (!readdirSync(source).length) continue;
    mkdirSync(to, { recursive: true });
    renameSync(source, destination);
  }
  rmSync(root, { recursive: true });
}

// Generate in an exported tree with a private index. The checkout receives
// exactly one reviewed git patch, only after every transformation succeeded.
function preview(base, rows, feature, cleanup) {
  const cwd = process.cwd();
  const temp = mkdtempSync(join(tmpdir(), "xenon-retire-"));
  try {
    const tree = join(temp, "tree");
    mkdirSync(tree);
    const env = { ...process.env, GIT_DIR: git(["rev-parse", "--absolute-git-dir"]), GIT_WORK_TREE: tree,
      GIT_INDEX_FILE: join(temp, "index") };
    const stage = (...args) => git(args, { cwd: tree, env, encoding: "buffer" });
    stage("read-tree", base);
    check(!/^120000 /mu.test(stage("ls-files", "--stage").toString()), "Review symbolic links manually before retirement");
    stage("checkout-index", "-a");
    const modules = join(tree, "node_modules");
    mkdirSync(join(modules, ".cache"), { recursive: true });
    for (const name of readdirSync("node_modules")) {
      if (name !== ".cache") symlinkSync(resolve("node_modules", name), join(modules, name));
    }
    symlinkSync(resolve("node_modules/.cache/xcodegen"), join(modules, ".cache/xcodegen"));
    process.chdir(tree);
    try {
      buildFeatures();
    } catch (error) {
      throw new Error(error.message + ". Correct the build inputs manually before retirement.");
    }
    for (const path of globSync(["XenonApp/**/*.swift", "Extensions/**/*.swift", "Core/**/*.swift",
      "HostedTests/**/*.swift", "UITests/**/*.swift"])) {
      if (!path.startsWith(mirrors + "/")) unwrap(path, flag(feature.id));
    }
    promote(feature);
    writeFileSync(registry, json([...rows.values()].map(row => row.feature)));
    writeFileSync(decisionsPath, json([...rows.values()].map(row => row.decision)));
    mkdirSync("changelog.d", { recursive: true });
    writeFileSync("changelog.d/" + cleanup + ".json", json({ skip: "Removed a build condition after publication." }), { flag: "wx" });
    execFileSync(process.execPath, ["scripts/xcodegen.cjs", "generate"], { stdio: "pipe" });
    execFileSync(process.execPath, ["scripts/lib/features.mjs", "check", base], { env, stdio: "pipe" });
    stage("add", "-A");
    const inputs = stage("ls-files", "-z", "--", "XenonApp", "Extensions", "Core", "Config", "HostedTests", "UITests",
      "Package.swift", "project.yml", "Xenon.xcodeproj").toString().split("\0").filter(Boolean);
    const token = new RegExp("\\b" + flag(feature.id) + "\\b");
    for (const file of inputs) {
      if (token.test(readFileSync(file, "utf8"))) throw new Error(file + ": remove stale " + flag(feature.id) + " manually");
    }
    return stage("diff", "--cached", "--binary", "--no-renames", "--no-ext-diff", "--no-textconv", base);
  } finally {
    process.chdir(cwd);
    rmSync(temp, { recursive: true, force: true });
  }
}

export async function retire(args) {
  const { positionals, values } = parseArgs({ args, allowPositionals: true, options: {
    "dry-run": { type: "boolean" }, apply: { type: "string" }, verify: { type: "string" },
  } });
  check(positionals.length === 1 && Object.keys(values).length === 1 && (values["dry-run"] || values.apply || values.verify),
    "Use retire ID --dry-run, --apply DIGEST or --verify BASE");
  const [id] = positionals;
  const api = pipeline();
  const head = git(["rev-parse", "HEAD"]);
  const clean = () => check(git(["rev-parse", "HEAD"]) === head && !git(["status", "--porcelain", "--untracked-files=all"]),
    "Retirement requires a clean, unchanged checkout");
  clean();
  const base = values.verify ? git(["rev-parse", "--verify", "--end-of-options", values.verify + "^{commit}"]) : head;
  git(["merge-base", "--is-ancestor", base, head]);
  const rows = planAt(base);
  const row = rows.get(id);
  check(row && !row.feature.resolution, "Unknown or retired feature " + id);
  const { feature, decision: local } = row;
  check(feature.root && !local.hold && !local.deferral && local.completed.length === feature.prerequisites.length,
    "Expected a complete, unheld scaffold. Review legacy inputs manually.");
  const catalog = manifest(rows.values());
  check(isDeepStrictEqual(at(base, pipelineManifest), catalog), "Stale Pipeline declarations");
  const declaration = catalog.features.find(item => item.id === id.toLowerCase());
  const proof = await decision(api, declaration, base);
  git(["merge-base", "--is-ancestor", proof.evidence.sha, base]);
  check(isDeepStrictEqual(planAt(proof.evidence.sha).get(id)?.feature, feature),
    "The feature declaration differs from the shipped build. Reconcile manually.");
  await shipment(api, proof.evidence);
  await retireDeclaration(api, feature, local, proof, base);
  const patch = preview(base, rows, feature, proof.cleanup);
  const token = hash("sha256", Buffer.concat([Buffer.from(base), patch]));
  if (values["dry-run"]) {
    process.stdout.write(patch);
    console.log("\nReview the patch, then run pnpm feature retire " + id + " --apply " + token);
    return;
  }
  if (values.verify) {
    const actual = git(["diff", "--binary", "--no-renames", "--no-ext-diff", "--no-textconv", base, head], { encoding: "buffer" });
    check(actual.equals(patch), "Retirement changed since review. Check the Pipeline revision and patch.");
  } else check(values.apply === token, "Retirement preview changed. Review a fresh dry run.");
  check(isDeepStrictEqual(proof, await decision(api, declaration, base)), "Pipeline decision changed during retirement");
  clean();
  if (!values.verify) {
    git(["apply", "--whitespace=nowarn"], { input: patch });
    buildFeatures({ generate: true });
  }
  console.log(id + " " + proof.cleanup + " verified at revision " + proof.revision + " for " + head);
}
