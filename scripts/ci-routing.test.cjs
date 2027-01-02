const { test } = require("node:test");
const assert = require("node:assert/strict");
const { execFileSync } = require("node:child_process");
const { join } = require("node:path");
const { readFileSync, rmSync, symlinkSync, writeFileSync } = require("node:fs");
const { matchesGlob } = require("node:path").posix;
const { select } = require("@maudecode/ci/lib/suites.js");
const config = require("../.github/ci-suites.json");

const everySuite = Object.keys(config.suites);
// Ignore local Cargo and Blaze outputs under Core just as Git does.
const filesUnder = (dir) =>
  execFileSync("git", ["ls-files", "-z", "--cached", "--others", "--exclude-standard", "--", dir], { encoding: "utf8" })
    .split("\0").filter(Boolean);

const pageScripts = [...filesUnder("XenonApp/Resources/PageScripts"), ...filesUnder("Core/Sources/XenonCore/Resources/PageScripts")];

test("a documentation or release-note change runs no suite", () => {
  for (const path of ["changelog.d/XEN-1.json", "README.md", "AGENTS.md", "ENGINE.md", "NOTICE.md", "TRADEMARKS.md", "LICENSE", "site/README.md", ".github/pull_request_template.md", ".coderabbit.yaml", ".gitignore", ...filesUnder("Docs")]) {
    assert.deepEqual(select(config, [path]).selected, [], path);
  }
});

test("an app, package or project change runs only the iOS suite", () => {
  for (const path of [...filesUnder("XenonApp"), ...filesUnder("Core").filter((path) => !path.startsWith("Core/AdblockFFI/")), "HostedTests/ExampleTests.swift", ...filesUnder("Extensions"), ...filesUnder("Config"), "project.yml", "Package.swift", ...filesUnder("patches"), "Xenon.xcodeproj/project.pbxproj", "scripts/xcodegen.cjs", "scripts/third-party.sh", "scripts/third-party.json", "scripts/check-filter-catalog.mjs", "scripts/third-party.test.mjs", "scripts/actool", "scripts/app-icon-bitmaps.m", "scripts/app-icon-bitmaps.test.mjs", "scripts/feature-products.test.mjs"].filter((path) => !pageScripts.includes(path))) {
    assert.deepEqual(select(config, [path]).selected, ["ios"], path);
  }
});

test("UI sources keep iOS coverage and run the Linux boundary check, while its manifest runs only tooling", () => {
  for (const path of [...filesUnder("UITests"), "UITests/NewUITests.swift"]) {
    assert.deepEqual(select(config, [path]).selected, ["ios", "tooling"], path);
  }
  assert.deepEqual(select(config, [".github/ui-tests.json"]).selected, ["tooling"]);
});

test("the ad filter converter and its toolchain need both their Rust tests and the iOS job", () => {
  for (const path of [...filesUnder("Core/AdblockFFI"), "rust-toolchain.toml"]) {
    assert.deepEqual(select(config, [path]).selected, ["ios", "rust"], path);
  }
});

test("the scripts Xenon runs in pages, the XcodeGen installer, the icon script and the notes each build bundles need both their tooling tests and the iOS job", () => {
  for (const path of [...pageScripts, "scripts/pinned-releases.cjs", "scripts/release-notes.mjs", "scripts/lib/cli.mjs", "scripts/lib/features.mjs", "scripts/lib/filter-lists.mjs", "scripts/lib/retire.mjs", "scripts/app-icons.cjs"]) {
    assert.deepEqual(select(config, [path]).selected, ["ios", "tooling"], path);
  }
});

test("non-build CI, selection, health, responsiveness and size scripts run only the tooling suite", () => {
  for (const path of ["scripts/ci-routing.test.cjs", "scripts/xenon-tests.mjs", "scripts/test-selection.mjs", "scripts/test-ownership.json", "scripts/sim-runner.mjs", "scripts/xcresult-health.mjs", "scripts/check-responsiveness.mjs", "scripts/simslim.json", "scripts/app-size.mjs", "scripts/ui-test-coverage.mjs"]) {
    assert.deepEqual(select(config, [path]).selected, ["tooling"], path);
  }
});

test("a site change runs only the site suite, and its modules also run the tests of the scripts that import them", () => {
  for (const path of filesUnder("site").filter((path) => path !== "site/README.md")) {
    assert.deepEqual(select(config, [path]).selected, matchesGlob(path, "site/*.mjs") ? ["tooling", "site"] : ["site"], path);
  }
  // The site's tests import this one from the scripts.
  assert.deepEqual(select(config, ["scripts/test-helpers.mjs"]).selected, ["tooling", "site"]);
});

test("the iOS setup or the recorded app size runs only the iOS suite", () => {
  for (const path of [".github/app-size.json", ...filesUnder(".github/actions/setup-ios")]) {
    assert.deepEqual(select(config, [path]).selected, ["ios"], path);
  }
});

test("each suite's verify workflow runs only its own suite (plus tooling for ios-verify)", () => {
  assert.deepEqual(select(config, [".github/workflows/ios-verify.yml"]).selected, ["ios", "tooling"]);
  assert.deepEqual(select(config, [".github/workflows/tooling-verify.yml"]).selected, ["tooling"]);
  assert.deepEqual(select(config, [".github/workflows/rust-verify.yml"]).selected, ["rust"]);
  assert.deepEqual(select(config, [".github/workflows/site-verify.yml"]).selected, ["site"]);
});

test("the suites file, a release workflow, lint config or hook change runs only the tooling suite", () => {
  const release = [".github/workflows/release.yml", ".github/workflows/distribution.yml", ".github/workflows/ios-publish.yml", ".github/workflows/testflight-internal.yml", ".github/workflows/testflight-public.yml", ".github/workflows/release-freeze.yml"];
  for (const path of [".github/ci-suites.json", ".github/workflows/tooling-verify.yml", ".github/workflows/tool-updates.yml", ".github/workflows/ci-runner-retry.yml", ...release, ...filesUnder(".github/actions/resolve-release-notes"), ".github/actionlint.yaml", ...filesUnder(".githooks")]) {
    assert.deepEqual(select(config, [path]).selected, ["tooling"], path);
  }
});

test("the CI workflow, test rules and duration budgets skip GetMac iOS runs on merge_group, while shared setup and toolchain run every suite", () => {
  assert.deepEqual(select(config, [".github/workflows/ci.yml"]).selected, ["tooling", "rust", "site"]);
  for (const path of [".github/test-rules.json", ".github/test-rules-baseline.json", ".github/test-durations.json"]) {
    assert.deepEqual(select(config, [path]).selected, ["tooling", "site"], path);
  }
  const shared = [...filesUnder(".github/actions/setup-ci"), ...filesUnder(".github/actions/run-node-tests"), "package.json", "pnpm-lock.yaml", "pnpm-workspace.yaml", ".node-version"];
  for (const path of shared) {
    assert.deepEqual(select(config, [path]).selected, everySuite, path);
  }
});

// The router runs every suite for a path no rule names, so this test runs on that change and fails it.
test("every tracked path is routed by a rule", () => {
  const tracked = execFileSync("git", ["ls-files", "-z"], { encoding: "utf8" }).split("\0").filter(Boolean);
  const unrouted = select(config, tracked).paths.filter((path) => path.rule === null).map((path) => path.path);
  assert.deepEqual(unrouted, [], "Add a rule for each path to .github/ci-suites.json");
});

// They share one library, so actions from different commits can disagree about the same release (XEN-684).
test("every shared CI action is pinned to the same commit", () => {
  const pins = filesUnder(".github").filter((path) => /\.ya?ml$/u.test(path)).flatMap((path) =>
    [...readFileSync(path, "utf8").matchAll(/^\s*(?:-\s*)?uses:\s*['"]?MaudeCode\/\.github\/[^\s@]+@([^\s'"]+)/gmu)].map(([, commit]) => commit));
  assert.match(pins[0], /^[0-9a-f]{40}$/u);
  const ci = readFileSync(".github/workflows/ci.yml", "utf8");
  pins.push(ci.match(/repository: MaudeCode\/\.github\n +ref: (\w+)/u)?.[1]);
  pins.push(require("../package.json").devDependencies["@maudecode/ci"].split("#")[1]);
  assert.deepEqual([...new Set(pins)], [pins[0]]);
});

// One entry per key at this indentation, with the lines under it. Comments go first so they can't stand in for a setting.
const entries = (text, indent) => text.replace(/^\s*#.*\n/gmu, "").split(new RegExp(`^ {${indent}}(?=[\\w-])`, "mu")).slice(1)
  .map((body) => [body.match(/^[\w-]+/u)[0], body]);
const entry = (text, indent, key) => entries(text, indent).find(([name]) => name === key)?.[1] ?? "";
const jobsIn = (text) => entries(entry(text, 0, "jobs"), 2);
const stepsIn = (text) => text.replace(/^\s*#.*\n/gmu, "").split(/^ +- (?=[\w-]+:)/mu).slice(1)
  .map((step) => ({ step, uses: step.match(/^\s*uses:\s*['"]?([^\s'"]+)/mu)?.[1] ?? "" }));
const workflows = filesUnder(".github/workflows").map((path) => [path, readFileSync(path, "utf8")]);

// pnpm checks a package when it downloads it, not when a cache hands it back, so a poisoned cache would run beside the
// signing certificate (XEN-811).
test("a job that can read release secrets restores no cache", () => {
  const signing = workflows.flatMap(([path, text]) => jobsIn(text)
    .filter(([, job]) => entry(job, 4, "environment").includes("testflight")).map(([name, job]) => [`${path} ${name}`, job]));
  assert.ok(signing.some(([, job]) => job.includes("/setup-ci")), "no signing job was found");
  const check = (name, text) => {
    for (const { step, uses } of stepsIn(text)) {
      assert.doesNotMatch(uses, /^actions\/cache(?:\/|@)/u, `${name} uses a cache`);
      if (uses.endsWith("/.github/actions/setup-ci")) {
        assert.match(step, /\bcache:\s*(?:''|"")\s*(?:\}|$)/mu, `${name}: pass setup-ci an empty cache`);
      } else if (uses.startsWith("./")) {
        check(name, readFileSync(`${uses.replace("./.release-tools/", "")}/action.yml`, "utf8"));
      }
    }
  };
  for (const [name, job] of signing) check(name, job);
  const node = stepsIn(readFileSync(".github/actions/setup-ci/action.yml", "utf8")).find(({ uses }) => uses.startsWith("actions/setup-node@"));
  assert.match(node.step, /^\s+cache: \$\{\{ inputs\.cache \}\}$/mu, "setup-ci ignores its cache input");
});

// GitHub hands a called workflow an empty string, not an error, for a secret nobody passed it (XEN-811).
test("every called workflow gets exactly the secrets it reads, by name", () => {
  const called = new Map();
  for (const [path, text] of workflows) {
    assert.doesNotMatch(text, /^\s*secrets:\s*['"]?inherit\b/mu, `${path}: pass each secret by name`);
    const call = entry(entry(text, 0, "on"), 2, "workflow_call");
    if (!call) continue;
    const declared = entries(entry(call, 4, "secrets"), 6);
    const required = declared.filter(([, body]) => /\brequired:\s*true\b/u.test(body)).map(([name]) => name);
    const read = [...text.matchAll(/\$\{\{.*?\}\}/gsu)].flatMap(([expression]) =>
      [...expression.matchAll(/\bsecrets\b(?:\.(\w+))?/gu)].map(([context, name]) => name ?? context));
    assert.deepEqual([...new Set(read)].filter((name) => name !== "GITHUB_TOKEN" && !required.includes(name)), [],
      `${path}: declare each secret it reads as required`);
    called.set(`./${path}`, declared.map(([name]) => name).sort());
  }
  for (const [path, text] of workflows) {
    for (const [job, body] of jobsIn(text)) {
      const target = entry(body, 4, "uses").match(/^uses:\s*(\.\/\S+)/u)?.[1];
      if (!target) continue;
      const passed = entries(entry(body, 4, "secrets"), 6);
      assert.deepEqual(passed.map(([name]) => name).sort(), called.get(target), `${path} ${job}: pass each declared secret by name`);
      for (const [name, value] of passed) {
        assert.match(value, new RegExp(`^${name}: \\$\\{\\{ (?:secrets\\.${name}|needs\\..+) \\}\\}\\s*$`, "u"), `${path} ${job}`);
      }
    }
  }
});

test("Supersede cancels only discarded main queue runs after confirming the live stack", async t => {
  const { standInShell } = await import("./test-helpers.mjs");
  const { dir, run } = standInShell(t, []);
  symlinkSync(process.execPath, join(dir, "node"));
  const workflow = readFileSync(".github/workflows/ci.yml", "utf8");
  const github = { event_name: "merge_group", run_attempt: 1, event: { merge_group: { base_ref: "refs/heads/main" } } };
  const jobs = workflow.split(/^  (?=supersede[\w-]*:$)/mu).slice(1).map(job => job.split(/^  \w/mu)[0]);
  const steps = jobs.filter(job => new Function("github", "return " + job.match(/^    if: (.*)$/mu)[1])(github))
    .flatMap(job => [...job.matchAll(/^        run: (.*)$/gmu)].map(match => match[1]));
  const sha = n => String(n).padStart(40, "0");
  const group = (id, pr, base) => ({ id, event: "merge_group", workflow_id: 42, status: "in_progress",
    head_sha: sha(id), head_branch: "gh-readonly-queue/main/pr-" + pr + "-" + sha(base), run_attempt: 1 });
  const first = group(1, 612, 0), second = group(2, 609, 1);
  const live = [group(8, 612, 7), group(9, 609, 8), group(10, 614, 9)];
  const runs = [first, second, { ...first, id: 3, event: "pull_request" }, { ...first, id: 4, workflow_id: 99 },
    { ...first, id: 5, event: "push" }, { ...first, id: 6, event: "workflow_dispatch" },
    { ...first, id: 7, head_branch: "gh-readonly-queue/other/pr-1-" + sha(0) }, ...live, group(11, 617, 10)];
  const connection = nodes => ({ nodes, totalCount: nodes.length, pageInfo: { hasNextPage: false } });
  const snapshot = groups => ({ data: { repository: {
    refs: connection(groups.map(r => ({ name: r.head_branch.split("/").pop(), target: { oid: r.head_sha } }))),
    mergeQueue: { entries: connection([...groups.map((r, i) => ({ position: i + 1, state: "AWAITING_CHECKS",
      pullRequest: { number: Number(r.head_branch.split("-").at(-2)) }, headCommit: { oid: r.head_sha } })),
      { position: groups.length + 1, state: "QUEUED", pullRequest: { number: 620 }, headCommit: null }]) }
  } } });
  const current = snapshot(live);
  const cancelled = join(dir, "cancelled");
  writeFileSync(cancelled, "");
  const cleanup = async (next = current, initial = current) => {
    writeFileSync(join(dir, "gh"), `#!/bin/sh
case "$*" in
  "api graphql "*)
    if [ -e "$FIXTURE/read" ]; then echo '${JSON.stringify(next)}'; else
      : > "$FIXTURE/read"; echo '${JSON.stringify(initial)}'
    fi ;;
  "api repos/fixture/browser/actions/runs?status=in_progress&per_page=100")
    echo '${JSON.stringify({ total_count: runs.length, workflow_runs: runs })}' ;;
  "api repos/fixture/browser/actions/runs?status="*) echo '{"total_count":0,"workflow_runs":[]}' ;;
  ${runs.map(r => `"api repos/fixture/browser/actions/runs/${r.id}") echo '${JSON.stringify(r)}' ;;`).join("\n  ")}
  "api -X POST repos/fixture/browser/actions/runs/"*"/cancel") echo "$4" >> "$FIXTURE/cancelled" ;;
  *) exit 1 ;;
esac
`, { mode: 0o755 });
    rmSync(join(dir, "read"), { force: true });
    for (const script of steps) await run(script, { env: { FIXTURE: dir, GITHUB_RUN_ID: "10",
      GITHUB_REPOSITORY: "fixture/browser", GITHUB_SHA: sha(10), GH_TOKEN: "fixture" } });
    return readFileSync(cancelled, "utf8").trim().split("\n").filter(Boolean);
  };
  const targets = ["repos/fixture/browser/actions/runs/1/cancel", "repos/fixture/browser/actions/runs/2/cancel"];
  assert.deepEqual(await cleanup(), targets);
  const log = readFileSync(join(dir, "log"), "utf8");
  for (const r of [first, second]) {
    assert.ok(log.includes("run " + r.id + " (" + r.head_sha + ")"));
    r.status = "completed";
  }
  assert.deepEqual(await cleanup(), targets);
  for (const r of [first, second]) r.status = "in_progress";
  const truncated = snapshot(live), missing = snapshot(live), inconsistent = snapshot(live);
  truncated.data.repository.refs.pageInfo.hasNextPage = true;
  missing.data.repository.mergeQueue.entries.nodes.pop();
  inconsistent.data.repository.refs.nodes[0].target.oid = sha(77);
  assert.deepEqual(await cleanup(snapshot([first, second, live[2]])), targets);
  for (const invalid of [truncated, missing, inconsistent, null, { errors: [{}], ...current }]) {
    assert.deepEqual(await cleanup(invalid, invalid), targets);
    assert.deepEqual(await cleanup(invalid), targets);
  }
});

// Replay the #462 → #466 failure boundary. A successful successor under HEADGREEN
// can carry a failed predecessor, so even an explicit opt-in cannot narrow the run.
test("only an effective ALLGREEN rule lets Changes opt into entry routing", async t => {
  const { standInShell } = await import("./test-helpers.mjs");
  const { dir, run } = standInShell(t, ["jq"]);
  const workflow = readFileSync(".github/workflows/ci.yml", "utf8");
  const policy = workflow.split("      - id: policy\n")[1].split("      - id: suites\n")[0];
  const script = policy.split("        run: |\n")[1];
  const incremental = new Function("steps", "return " + workflow.match(/^          incremental: \$\{\{ (.*) \}\}$/mu)[1]);
  writeFileSync(join(dir, "gh"), '#!/bin/sh\n[ "$*" = "api repos/example/browser/rules/branches/main" ] || exit 1\necho "$RULES"\n', { mode: 0o755 });
  const rule = (strategy, id = 29112483) => ({ type: "merge_queue", ruleset_id: id, parameters: { grouping_strategy: strategy } });
  const all = rule("ALLGREEN");
  for (const [requested, rules, expected] of [
    ["incremental", [all], "incremental"], ["incremental", [rule("HEADGREEN")], "shadow"],
    ["incremental", [rule("ALLGREEN", 123)], "shadow"], ["incremental", [all, all], "shadow"],
    ["incremental", [], "shadow"], ["incremental", null, "shadow"], ["shadow", [all], "shadow"], ["off", [all], "off"],
  ]) {
    const output = join(dir, "output");
    writeFileSync(output, "");
    await run(script, { cwd: dir, env: { GITHUB_REPOSITORY: "example/browser", GITHUB_OUTPUT: output,
      REQUESTED: requested, RULES: JSON.stringify(rules) } });
    const mode = readFileSync(output, "utf8").trim().split("=")[1];
    assert.equal(mode, expected, JSON.stringify({ requested, rules }));
    assert.equal(incremental({ policy: { outputs: { mode } } }), expected === "incremental");
  }
});

test("queue dispatch sees both bases and only the queue measures app size against the landing base", () => {
  const [ci, verify] = ["ci", "ios-verify"].map((name) => readFileSync(`.github/workflows/${name}.yml`, "utf8"));
  const run = (file, pattern, context) => new Function(...Object.keys(context), `return ${file.match(pattern)[1]}`)(...Object.values(context));
  const steps = { suites: { outputs: { landingBase: "landed", entryBase: "ahead" } } };
  const changes = { outputs: { base: run(ci, /^    outputs:\n(?: {6}.*\n)*? {6}base: \$\{\{ (.*) \}\}$/mu, { steps }) } };
  assert.equal(run(ci, /^ {10}ENTRY_BASE: \$\{\{ (.*) \}\}$/mu, { steps }), "ahead");
  assert.equal(run(ci, /^ {10}BASE: \$\{\{ (.*) \}\}\n {8}run: .* selects-devices "\$BASE"$/mu, { steps }), "landed");
  for (const [event_name, released, base, depth, sized] of [
    ["merge_group", undefined, "landed", "0", true], ["push", undefined, "", "1", false], ["workflow_dispatch", "older", "older", "0", false],
  ]) {
    const github = { event_name };
    const inputs = { ref: released ? "selected" : "", base: released ?? run(ci, /^ {4}uses: \.\/\.github\/workflows\/ios-verify\.yml\n(?: {4}.*\n)*? {6}base: \$\{\{ (.*) \}\}$/mu, { github, needs: { changes } }) };
    assert.equal(inputs.base, base, event_name);
    if (sized) assert.equal(run(verify, /BASE: \$\{\{ (.*) \}\}\n +run: >-\n +node scripts\/app-size\.mjs .*\n +--base "\$BASE"/u, { inputs }), "landed");
    assert.equal(run(verify, /^ {10}fetch-depth: \$\{\{ (.*) \}\}$/mu, { inputs }), depth, event_name);
    assert.equal(run(verify, /^ {6}fail-fast: \$\{\{ (.*) \}\}$/mu, { github }), event_name === "merge_group", event_name);
    assert.equal(run(verify, /^ {6}- name: Compare the app's size with the recorded one\n {8}if: (.*)$/mu, { github, inputs, matrix: { shard: 0 } }), sized, event_name);
  }
});

test("only main shard 1 fills the compilation cache and only simulator builds restore it", () => {
  const steps = readFileSync(".github/workflows/ios-verify.yml", "utf8").split(/^      - /mu);
  const enabled = (action, context) => {
    const step = steps.find(s => s.includes(`uses: actions/cache/${action}@`) && s.includes("path: ${{ env.COMPILATION_CACHE_DIR }}"));
    const condition = step?.match(/^        if: (.*)$/mu)?.[1] ?? (step ? "true" : "false");
    return new Function(...Object.keys(context), `return ${condition}`)(...Object.values(context));
  };
  for (const [event_name, shard, restore, save] of [
    ["push", 1, true, true], ["push", 2, true, false], ["merge_group", 0, true, false],
    ["merge_group", "handset", true, false], ["merge_group", "overflow", true, false],
    ["workflow_dispatch", 1, false, false],
  ]) {
    const context = { github: { event_name, ref: event_name === "push" ? "refs/heads/main" : "other" },
      inputs: { background: event_name === "push" }, matrix: { shard },
      steps: { compilation: { outputs: { "cache-hit": "false" } }, budget: { outputs: { save: "true" } } } };
    assert.equal(enabled("restore", context), restore, `restore ${event_name} ${shard}`);
    assert.equal(enabled("save", context), save, `save ${event_name} ${shard}`);
    if (save) {
      context.steps.budget.outputs.save = "false";
      assert.equal(enabled("save", context), false, "over budget");
      context.steps.budget.outputs.save = "true";
      context.steps.compilation.outputs["cache-hit"] = "true";
      assert.equal(enabled("save", context), false, "immutable hit");
    }
  }
  const swiftStep = steps.find(s => s.includes("name: Run the Swift package tests on macOS"));
  assert.match(swiftStep, /cd "\$XENON_BUILD_ROOT" && swift test --scratch-path \.build\/swiftpm/u);
  const swiftRestore = steps.find(s => s.includes("name: Restore Swift package products"));
  assert.match(swiftRestore, /key: swiftpm-v2-/u);
  assert.match(swiftRestore, /env\.XENON_BUILD_ROOT != ''/u);
  const swiftSave = steps.find(s => s.includes("name: Save Swift package products"));
  assert.match(swiftSave, /env\.XENON_BUILD_ROOT != ''/u);
});

test("a draft becoming ready starts CI alongside the usual pull request events", () => {
  const ci = readFileSync(".github/workflows/ci.yml", "utf8");
  const events = ci.match(/^  pull_request:\n    types: \[(.*)\]$/mu)?.[1].split(/,\s*/u) ?? [];
  assert.deepEqual(events, ["opened", "synchronize", "reopened", "ready_for_review"]);
});

// CI Gate needs the whole matrix, so a shard counts only if it is in the list (XEN-726).
test("GetMac matrix gates pooled jobs and shares six concurrency groups with release fallback", () => {
  const [ci, verify] = ["ci", "ios-verify"].map((name) => readFileSync(`.github/workflows/${name}.yml`, "utf8"));
  const format = (text, ...values) => text.replace(/\{(\d)\}/gu, (_, index) => values[index]);
  const run = (expression, context) => new Function("fromJSON", "format", ...Object.keys(context), `return ${expression}`)(JSON.parse, format, ...Object.values(context));
  const folded = (key) => verify.match(new RegExp(`^ +${key}: >-\\n +\\$\\{\\{ ([^]*?) \\}\\}$`, "mu"))[1];
  const include = [{ shard: 0, slot: 4 }, { shard: "handset", slot: 5 }, { shard: "overflow", slot: 6 }];
  const outputs = { queue: JSON.stringify({ matrix: { include } }) };
  const queue = run(ci.match(/^      queue: \$\{\{ (needs\..*) \}\}$/mu)[1], { needs: { changes: { outputs } } });
  const inputs = { background: false, regression: false, queue };
  const matrix = verify.includes("matrix: >-") ? run(folded("matrix"), { inputs }) : run(folded("shard"), { inputs });
  assert.deepEqual(matrix, { include });
  const group = verify.match(/^      group: \$\{\{ (.*) \}\}$/mu)[1];
  const checks = verify.match(/Check which inputs the changes touch\n +if: (.*)/u)[1];
  const slots = new Set();
  const shardId = verify.match(/^      XENON_SHARD: \$\{\{ (.*) \}\}$/mu)[1];
  for (const job of include) {
    const context = { inputs, matrix: job };
    assert.equal(run(checks, context), job.shard === 0);
    assert.equal(run(shardId, context), job.shard);
    assert.ok(run(folded("name"), context).endsWith(`(GetMac ${job.slot})`));
    slots.add(run(group, context));
  }
  const jobs = inputs => run(folded("matrix"), { inputs }).shard;
  for (const [background, count, runner] of [[true, 5, "xcode-27"], [false, 3, "getmac-golden-gate-rc"]]) {
    const inputs = { background, regression: true, legacyDuo: true };
    assert.deepEqual(jobs(inputs), Array.from({ length: count }, (_, i) => i + 1));
    for (const shard of jobs(inputs)) {
      const context = { inputs, matrix: { shard }, github: { run_id: 7, run_attempt: 1 } };
      assert.equal(run(verify.match(/^    runs-on: \$\{\{ (.*) \}\}$/mu)[1], context), runner);
      if (background) assert.equal(run(folded("name"), context), `simulator ${shard} of 5`);
      else slots.add(run(group, context));
    }
  }
  assert.deepEqual([...slots].sort(), [1, 2, 3, 4, 5, 6].map(n => "getmac-" + n));
  assert.deepEqual(jobs({ ref: "release" }), [0]);
  assert.ok(slots.has(run(group, { inputs: { ref: "release" }, matrix: { shard: 0 } })));
  assert.match(verify, /queue: max/u);
  assert.match(ci, /gate:\n    name: CI Gate\n    needs: \[changes, ios,/u);
});

// The iOS suite also covers tests, tools and generated files, which nobody using the app can see change.
const unshipped = ["Core/Sources/Features/**/.gitkeep", "Core/Tests/**", "UITests/**", "HostedTests/**", "Package.resolved", "Xenon.xcodeproj/**", "scripts/xcodegen.cjs", "scripts/check-filter-catalog.mjs", "scripts/*.test.mjs", "scripts/actool", "scripts/app-icon-bitmaps.m"];

test("a change to anything the app ships needs a release note", () => {
  const workflow = readFileSync(".github/workflows/ci.yml", "utf8");
  const shipped = workflow.match(/^ {10}paths: \|\n((?: {12}\S+\n)+)/mu)[1].trim().split(/\s+/u);
  const app = select(config, filesUnder(".")).paths
    .filter(({ path, suites }) => ["ios", "ios,rust"].includes(suites.join()) && !path.startsWith(".github/")).map(({ path }) => path);
  const matching = (globs) => app.filter((path) => globs.some((glob) => matchesGlob(path, glob)));
  const noted = matching(shipped);
  assert.deepEqual(app.filter((path) => !noted.includes(path)), matching(unshipped),
    "List each path the iOS suite covers under the release note check in ci.yml, or here when it does not ship");
  assert.deepEqual(shipped.filter((glob) => !matching([glob]).length), [], "Remove a path that matches no app file");
});
