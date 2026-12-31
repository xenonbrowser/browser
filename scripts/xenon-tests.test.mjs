import { execFileSync, spawnSync } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import assert from "node:assert/strict";
import { test } from "node:test";
import replays from "./queue-replay.json" with { type: "json" };
import { runDestinations } from "./sim-runner.mjs";
import { changedMethods, estimate, plan, testSuite, queueShards, regressionShards, withDuo } from "./test-selection.mjs";
import { cases, failedSelection, recurring, stageSeconds, verify } from "./xcresult-health.mjs";
import { gitEnv, makeTempRepo, standInEnv, standInShell } from "./test-helpers.mjs";

// No test reads this machine's saved recordings.
process.env.XENON_COVERAGE_CACHE = ".coverage-cache";

const affected = paths => plan(paths).pad;
const shortRail = "XenonTests/EdgeToolbarHostedTests/testShortEditingRailScrollsToTheLastButton";
const phoneKeyboard = "XenonUITests/ViewportUITests/testLowWebFieldBottomShown";

test("the generated Xcode project builds without adding smoke tests to the selection", () => {
  const project = "Xenon.xcodeproj/project.pbxproj";
  for (const release of [false, true]) {
    const select = paths => plan(paths, new Map(), { release });
    assert.deepEqual(select([project]), { native: true, pad: [], handset: [], duo: [] });
    const unknown = select([project, "Future/Widget.swift"]);
    assert.equal(unknown.fallback, "Future/Widget.swift");
    assert.ok(unknown.pad.length > 0);
    assert.equal(unknown.pad.includes(shortRail), release);
    if (release) assert.ok(unknown.handset.length > 0);
  }
});

test("PR smoke preserves direct edits without expanding shared or unknown inputs to whole targets", () => {
  const path = "UITests/LibraryUITests.swift";
  const direct = "XenonUITests/LibraryUITests/testLibraryFilterClosesWithoutDiscardingTheQuery";
  for (const shared of ["UITests/BrowserUITests.swift", "Core/Tests/XenonCoreTests/LocalPageFixture.swift",
    "XenonApp/Browser/BrowserStore.swift", "XenonApp/Unknown.swift", "Future/Widget.swift", "project.yml"]) {
    const selected = plan([shared, path], new Map([[path, [direct]]]));
    assert.ok(selected.pad.includes(direct), shared);
    assert.ok(selected.pad.some(id => id.endsWith("/testTabsCanCloseAPageWhileItsRendererIsWaiting")), shared);
    assert.deepEqual(selected.handset, [], shared);
    assert.ok(selected.pad.every(id => id.split("/").length === 3), shared);
    assert.ok(selected.pad.length <= 12, shared);
  }
  assert.equal(plan(["Future/Widget.swift"]).fallback, "Future/Widget.swift");
  assert.deepEqual(affected(["README.md", path]), ["XenonUITests/LibraryUITests"]);
  assert.deepEqual(affected(["README.md", "site/index.html"]), []);
});

test("asset catalog changes run the artwork check alongside browser smoke tests", () => {
  const pad = affected(["XenonApp/Resources/Assets.xcassets/StartSymbol.imageset/StartSymbol.svg"]);
  assert.ok(pad.includes("XenonTests/SupportStoreTests/testEachThemeBundlesDayAndNightArtwork"));
  assert.ok(pad.some(id => id.endsWith("/testTabsCanCloseAPageWhileItsRendererIsWaiting")));
});

test("hosted XCTest follows private helpers and isolates added methods, with a class fallback for fixtures", () => {
  const path = "Core/Tests/XenonCoreTests/BrowserPrivacyTests.swift";
  const suite = "XenonTests/BrowserPrivacyTests";
  const before = `final class BrowserPrivacyTests: XCTestCase {
    private func prepare() { install() }
    private func nested() { prepare() }
    func testFirst() async throws { nested() }
    func testSecond() { prepare() }
    func testOther() { open() }
}`;
  function select(after) {
    const ids = changedMethods("BrowserPrivacyTests", before, after);
    return plan([path], new Map([[path, ids]])).pad;
  }
  assert.deepEqual(select(before.replace("    func testOther", "    func testShare() throws { share() }\n    func testOther")),
    [suite + "/testShare"]);
  assert.deepEqual(select(before.replace("install()", "load()")), [suite + "/testFirst", suite + "/testSecond"]);
  assert.deepEqual(select(before.replace("open()", "close()")), [suite + "/testOther"]);
  assert.deepEqual(select(before.replace("    private", "    let flag = true\n    private")), [suite]);
  assert.deepEqual(affected([path]), [suite]);
});

test("a closure as a parameter's default value leaves its helper an ordinary member", () => {
  const suite = "XenonUITests/FormsUITests";
  const source = `final class FormsUITests: BrowserUITests {
    private func hide(
        matching frame: @escaping (CGRect) -> Bool = { abs($0.width - 44) <= 1 && [1].contains { $0 > 0 } }, after wait: Double = max(1, 2)
    ) throws -> XCUIElement {
        old()
    }
    func testHidden() throws { try hide() }
    func testOther() { open() }
}`;
  assert.deepEqual(changedMethods("FormsUITests", source, source.replace("old()", "new()")), [suite + "/testHidden"]);
  assert.deepEqual(changedMethods("FormsUITests", source, source.replace("open()", "close()")), [suite + "/testOther"]);
});

test("computed helper properties and multi-line attributed helpers stay isolated to their callers", () => {
  const suite = "XenonUITests/FormsUITests";
  const before = `final class FormsUITests: BrowserUITests {
    private var springboard: XCUIApplication { XCUIApplication(bundleIdentifier: "com.apple.springboard") }

    @MainActor
    private func openBanner() {
        _ = springboard.firstMatch
    }

    @MainActor
    func testBanner() {
        openBanner()
    }

    func testOther() {
        open()
    }
}`;
  // Adding a multi-line computed property used by one helper selects only that helper's test, not the whole class.
  const addedProp = before.replace(
    `    @MainActor\n    private func openBanner() {\n        _ = springboard.firstMatch`,
    `    private var reportBanner: XCUIElement {\n        springboard.descendants(matching: .any).firstMatch\n    }\n\n    @MainActor\n    private func openBanner() {\n        _ = reportBanner`
  );
  assert.deepEqual(changedMethods("FormsUITests", before, addedProp), [suite + "/testBanner"]);
  assert.deepEqual(changedMethods("FormsUITests", addedProp, addedProp.replace(".any", ".other")), [suite + "/testBanner"]);
  // A stored property or a computed property referenced from setUp still expands the whole class.
  assert.equal(changedMethods("FormsUITests", before, before.replace("    private var", "    private var flag = false\n    private var")), undefined);
  const usedInSetUp = addedProp.replace("    private var springboard", "    override func setUp() { _ = reportBanner }\n    private var springboard");
  assert.equal(changedMethods("FormsUITests", usedInSetUp, usedInSetUp.replace(".any", ".other")), undefined);
});

test("hosted screen edits select their own suite or changed method", () => {
  const path = "HostedTests/ScreenTests.swift";
  const source = `final class ScreenTests: XCTestCase {
    func testOpen() { open() }
    func testSave() { save() }
}`;
  assert.deepEqual(affected([path]), ["XenonTests/ScreenTests"]);
  const ids = changedMethods(testSuite(path), source, source.replace("open()", "show()"));
  assert.deepEqual(plan([path], new Map([[path, ids]])),
    { native: true, pad: ["XenonTests/ScreenTests/testOpen"], handset: [], duo: [] });
});

test("hosted screen helpers keep hosted smoke without UI or package tests", () => {
  const pad = affected(["Core/Tests/XenonCoreTests/BrowserFixture.swift"]);
  for (const path of ["HostedTests/HostedView.swift", "HostedTests/HostedBrowser.swift"]) {
    assert.deepEqual(plan([path]), { native: true, pad, handset: [], duo: [] }, path);
  }
});

test("hosted fixtures and session edits stay out of unrelated UI journeys", () => {
  const path = "Core/Tests/XenonCoreTests/SessionLaunchTests.swift";
  const id = "XenonTests/BrowserSessionTests/testAWindowsStartPageWaitsForItsOwnSavedTabs";
  const selected = plan([path, "Core/Tests/XenonCoreTests/BrowserFixture.swift"], new Map([[path, [id]]]));
  assert.ok(selected.pad.includes(id));
  assert.ok(selected.pad.every(test => test.startsWith("XenonTests/") && test.split("/").length === 3));
  assert.deepEqual(selected.handset, []);
  assert.deepEqual(plan([path], new Map([[path, [id]]]), { release: true }).handset, [id]);
  assert.ok(selected.swift);
  assert.equal(plan(["UITests/LibraryUITests.swift"]).swift, undefined);
  assert.equal(plan(["XenonApp/UI/OnboardingWalkthrough.swift"]).swift, undefined);
  assert.ok(plan(["Package.resolved"]).swift);
});

const sessionSuites = ["BrowserSessionTests", "SessionAppearanceTests", "SessionCookieRulesTests",
  "SessionDarkPageTests", "SessionSystemCopiesTests", "SessionViewportTests"].map(name => "XenonTests/" + name);

test("session setup covers every suite while a core method edit stays focused", () => {
  const path = "Core/Tests/XenonCoreTests/BrowserSessionTests.swift";
  const suite = "XenonTests/BrowserSessionTests";
  const source = `class BrowserSessionTestCase: XCTestCase {
    func shared() { wait() }
}
final class BrowserSessionTests: BrowserSessionTestCase {
    func testRestore() { restore() }
}`;
  const edited = after => plan([path], new Map([[path, changedMethods("BrowserSessionTests", source, after)]])).pad;
  assert.deepEqual(edited(source.replace("restore()", "launch()")), [suite + "/testRestore"]);
  assert.deepEqual(edited(source.replace("wait()", "prepare()")), sessionSuites);
  assert.deepEqual(edited(source.replace("    func", "    override func setUp() { seed() }\n    func")), sessionSuites);
});

test("a hosted runtime gate in a helper keeps runnable siblings without broadening unrelated edits", () => {
  const source = `final class SessionViewportTests: BrowserSessionTestCase {
    private func page() throws { throw XCTSkip("requires an older runtime") }
    private func load() throws { try page() }
    func testLegacy() throws { try load() }
    func testCurrent() { check() }
}`;
  const select = after => changedMethods("SessionViewportTests", source, after);
  assert.equal(select(source.replace("try load()", "try self.load()")), undefined);
  assert.deepEqual(select(source.replace("check()", "validate()")), ["XenonTests/SessionViewportTests/testCurrent"]);
});

test("session replay of #460 keeps a tab fixture edit within its extension, including on release phones", () => {
  const path = "Core/Tests/XenonCoreTests/SessionTabTests.swift";
  const after = readFileSync(path, "utf8");
  // The changed navigation callback is inside the nested LockedHistory fixture.
  const before = after.replace('tab.host?.recordNavigation(of: tab, to: visited, title: "Private Diary", countsAsVisit: true)',
    'tab.onNavigation?(tab, visited, "Private Diary", true)');
  assert.notEqual(before, after);
  const edits = new Map([[path, changedMethods("SessionTabTests", before, after)]]);
  const methods = [...after.matchAll(/^    func (test\w+)\(/gm)].map(([, name]) => "XenonTests/BrowserSessionTests/" + name);
  assert.ok(methods.includes("XenonTests/BrowserSessionTests/testPrivateLockCancelsPendingScreenshotEvenAfterUnlock"));
  const queue = plan([path], edits);
  assert.deepEqual(queue.pad, methods);
  assert.deepEqual(queue.handset, []);
  assert.deepEqual(plan([path], edits, { release: true }).handset, methods);
});

test("session replay of #454 keeps a viewport helper edit on its callers on both devices", () => {
  const path = "Core/Tests/XenonCoreTests/SessionViewportTests.swift";
  const after = readFileSync(path, "utf8");
  const before = after.replace(/(private func assertASitesTabBarEndsWhereTheControlsBegin[\s\S]*?browser\.)privacy\.prepareContentRules/, "$1prepareContentRules");
  assert.notEqual(before, after);
  const ids = changedMethods("SessionViewportTests", before, after);
  const expected = ["KeptBelow", "ThatScrollsUnder"].map(place =>
    "XenonTests/SessionViewportTests/testASitesTabBarEndsWhereTheControlsBeginOnAPage" + place + "TheStatusBand");
  const selected = plan([path], new Map([[path, ids]]));
  assert.deepEqual(selected.pad, expected);
  assert.deepEqual(selected.handset, expected);
});

test("session domain fixtures stay in their suite, including unresolved viewport skips", () => {
  for (const suite of sessionSuites.slice(1)) {
    const name = suite.split("/")[1];
    const selected = plan(["Core/Tests/XenonCoreTests/" + name + ".swift"]);
    assert.deepEqual(selected.pad, [suite]);
    assert.deepEqual(selected.handset, name === "SessionViewportTests" ? [suite] : []);
  }
});

test("session viewport edits to a current pane stay independent of pre-iOS 26 skips", () => {
  const path = "Core/Tests/XenonCoreTests/SessionViewportTests.swift";
  const source = readFileSync(path, "utf8");
  const method = "testUnpinnedPageKeepsTheWholePanesViewportBehindControls";
  const edited = source.replace("func " + method + "() async throws {", "$&\n        check()");
  const ids = changedMethods("SessionViewportTests", source, edited);
  const selected = plan([path], new Map([[path, ids]]));
  assert.deepEqual(selected.pad, ["XenonTests/SessionViewportTests/" + method]);
  assert.deepEqual(selected.handset, selected.pad);
});

test("a rerun selects only failures by bundle and method even when display names collide", () => {
  const tests = cases([{ children: [
    { nodeType: "Test Case", nodeIdentifierURL: "test://com.apple.xcode/Xenon/XenonUITests/Forms/testEdit",
      name: "Edit", result: "Passed" },
    { nodeType: "Test Case", nodeIdentifierURL: "test://com.apple.xcode/Xenon/XenonTests/Forms/edit(value:)",
      name: "Edit", result: "Failed", children: [{ nodeType: "Arguments", result: "Failed", children: [
        { nodeType: "Failure Message", name: "The editor lost focus" },
      ] }] },
    { nodeType: "Test Case", nodeIdentifierURL: "test://com.apple.xcode/Xenon/XenonUITests/Forms/testOpen",
      name: "Open", result: "Failed" },
  ] }]);
  assert.deepEqual(tests[1].failures, ["The editor lost focus"]);
  assert.deepEqual(failedSelection(tests), ["XenonTests/Forms/edit(value:)", "XenonUITests/Forms/testOpen"]);
  assert.throws(() => failedSelection(tests.slice(0, 1)), /No failed/);
});

test("a passing neighbor or a skipped case cannot satisfy a requested test", () => {
  const results = [
    { id: "XenonUITests/Forms/testEdit", result: "Skipped" },
    { id: "XenonUITests/Forms/testEditAgain", result: "Passed" },
  ];
  const suite = ["XenonUITests/Forms"];
  verify(results, suite);
  // A class split into methods must account even for its device skips, but a skip alone proves nothing.
  const expanded = results.map(test => test.id);
  verify(results, expanded, false, suite);
  assert.throws(() => verify(results.slice(1), expanded, false, suite), /No test executed/);
  assert.throws(() => verify(results.slice(0, 1), expanded.slice(0, 1), false, suite), /No test executed/);
  assert.throws(() => verify(results, ["XenonUITests/Forms/testEdit"]), /No test executed/);
  assert.throws(() => verify(results, ["XenonUITests/Forms", "XenonTests"]), /No test executed/);
});

test("a pass preserves an earlier failure while another runtime stays separate", () => {
  const run = (osVersion, result) => ({
    devices: [{ modelName: "iPad", osVersion }],
    tests: [{ id: "XenonTests/Windows/reopen()", result }],
  });
  assert.deepEqual(recurring([run("27.3", "Failed"), run("27.2", "Skipped"), run("27.3", "Passed")]), [
    { test: "iPad 27.3 XenonTests/Windows/reopen()", runs: 2, failures: 1, skips: 0 },
  ]);
});

test("serial validation stops after a failed iPad run", async () => {
  let phoneStarted = false;
  await assert.rejects(runDestinations(
    async () => { throw new Error("iPad failed"); },
    async () => { phoneStarted = true; },
  ), /iPad failed/);
  assert.equal(phoneStarted, false);
});

test("parallel validation starts both destinations and preserves both failures before cleanup", async () => {
  const started = Promise.withResolvers();
  const pad = async () => {
    await started.promise;
    throw new Error("iPad failed");
  };
  const phone = async () => {
    started.resolve();
    throw new Error("iPhone failed");
  };
  await assert.rejects(runDestinations(pad, phone, true), error => {
    assert.deepEqual(error.errors.map(e => e.message), ["iPad failed", "iPhone failed"]);
    return true;
  });
});

// The pool charges "test" for a build slot until XCTest exits. Exercise the
// actual CLI arguments without an Apple toolchain or an allocated simulator.
const focusMethod = "XenonUITests/SettingsUITests/testSettingsSurface";
function simulatorFixture(t, repo) {
  const cwd = repo?.dir ?? mkdtempSync(join(tmpdir(), "xenon-run-"));
  if (!repo) t.after(() => rmSync(cwd, { recursive: true, force: true }));
  for (const folder of ["scripts", "UITests"]) mkdirSync(join(cwd, folder));
  writeFileSync(join(cwd, "scripts/check-responsiveness.mjs"), "");
  const command = (name, body) => writeFileSync(join(cwd, name), "#!/bin/sh\nset -eu\n" + body, { mode: 0o755 });
  command("scripts/third-party.sh", '[ "$1" = --build ]');
  command("gh", "exit 1");
  command("test-pool", 'echo "${POOL:-null}"');
  // Apple's git shim would try to use the synthetic toolchain paths under test.
  if (repo) command("git", 'unset DEVELOPER_DIR SDKROOT; PATH=${PATH#*:}; exec git "$@"');
  else command("git", `case "$1" in
    rev-parse) cat head ;;
    show) cat original ;;
    ls-tree) if [ -f original ]; then printf '100644 blob %s\\tUITests/FormsUITests.swift\\0' "$(cat head)"; fi ;;
    diff)
      if [ -f original ]; then path=UITests/FormsUITests.swift; else path=XenonApp/Browser/BrowserStore.swift; fi
      printf '%s\\0' "\${CHANGE:-$path}" ;;
  esac`);
  writeFileSync(join(cwd, "head"), "built");
  command("xcodebuild", `
    if [ "$1" = -version ]; then echo "\${XCODE:-fixture}"; exit 0; fi
    action=$1
    artifact=implicit
    : > selectors
    while [ "$#" -gt 0 ]; do
      case "$1" in
        -jobs) echo "$2" >> jobs ;;
        -derivedDataPath) output=$2 ;;
        -destination) destination=$2 ;;
        -xctestrun) artifact=$2 ;;
        -resultBundlePath) bundle=$2 ;;
        -test-enumeration-output-path) cp inventory "$2"; exit 0 ;;
        -only-testing:*) echo "$1" >> selectors ;;
        -skip-testing:*) echo "$1" >> exclusions ;;
      esac
      shift
    done
    echo "$action $destination" >> actions
    echo "\${DEVELOPER_DIR:-selected}" >> toolchains
    if [ "$action" = build-for-testing ]; then
      products="$output/Build/Products"
      mkdir -p "$products"
      cd "$products"
      mkdir -p Debug-iphonesimulator/Xenon.app/PlugIns/XenonTests.xctest \
        Debug-iphonesimulator/XenonUITests-Runner.app/PlugIns/XenonUITests.xctest
      echo run > Fresh.xctestrun
      echo app > Debug-iphonesimulator/Xenon.app/Xenon
      echo unit > Debug-iphonesimulator/Xenon.app/PlugIns/XenonTests.xctest/XenonTests
      echo runner > Debug-iphonesimulator/XenonUITests-Runner.app/XenonUITests-Runner
      echo ui > Debug-iphonesimulator/XenonUITests-Runner.app/PlugIns/XenonUITests.xctest/XenonUITests
      cd - >/dev/null
      echo "$products/Fresh.xctestrun" > product
      if [ -f mutate ]; then echo changed >> project.yml; fi
    else
      mkdir "$bundle"
      echo "$artifact" >> consumed
      if [ -f inject ]; then
        paste -sd, selectors >> attempts
        if [ "$TEST_POOL_WATCH_SPRINGBOARD" = 1 ] && { [ ! -f stalled ] || [ "$STALL_TEST" = twice ] || [ "$STALL_TEST" = app ]; }; then
          touch stalled
          source=""
          if [ "$STALL_TEST" = app ]; then
            [ "$TEST_POOL_WATCH_APP" = dev.kil.xenon ] || exit 1
            source='"source":"application",'
          fi
          echo '{'"$source"'"test":"${focusMethod}","device":"12345678-1234-1234-1234-123456789ABC"}' > "$bundle.springboard.json"
          if [ -f partial ]; then
            cp partial completed
          else
            head -n 1 selectors > completed
          fi
          mv completed "$bundle/ran"
          exit 130
        fi
      fi
      cp selectors "$bundle/ran"
      if [ ! -f original ]; then echo newer > head; fi
    fi
  `);
  // Return one synthetic case under each requested selector.
  writeFileSync(join(cwd, "xcrun"), `#!${process.execPath}
    if (process.argv[2] === "swift") require("node:fs").writeFileSync("swift-ran", process.argv.at(-1));
    if (process.argv.at(-1) === "previous.xcresult") {
      console.log(JSON.stringify({ devices: [{ deviceId: "original" }], testNodes: [
        { nodeType: "Test Case", result: "Failed", nodeIdentifierURL: "test://com.apple.xcode/Xenon/${focusMethod}" },
        { nodeType: "Test Case", result: "Passed", nodeIdentifierURL: "test://com.apple.xcode/Xenon/${focusMethod}Other" },
      ] }));
    } else if (process.argv[2] === "xcresulttool") {
      const ids = require("node:fs").readFileSync(process.argv.at(-1) + "/ran", "utf8").trim().split("\\n");
      const testNodes = ids.map(id => ({
        nodeType: "Test Case", result: !id.endsWith(process.env.FAILED_ID || "!") ? "Passed"
          : process.env.RETRY_SKIPS && require("node:fs").readFileSync("actions", "utf8").includes("id=another") ? "Skipped" : "Failed",
        nodeIdentifierURL: id.replace("-only-testing:", "test://com.apple.xcode/Xenon/") +
          (id.includes("/") ? (id.split("/").length === 2 ? "/testCase" : "") : "/Suite/testCase"),
      }));
      const devices = process.env.STALL_TEST ? [{ deviceId: process.env.STALL_TEST === "same-device"
        ? "12345678-1234-1234-1234-123456789ABC" : "another" }] : [];
      console.log(JSON.stringify({ devices, testNodes }));
    }
  `, { mode: 0o755 });
  return cwd;
}

function runRecords(cwd) {
  const root = join(cwd, ".build/xenon-results");
  return readdirSync(root, { recursive: true }).filter(name => name.endsWith("run.json"))
    .map(name => JSON.parse(readFileSync(join(root, name), "utf8")));
}

test("local focus guard checks whole UI selectors and the combined method limit before building", t => {
  const cwd = simulatorFixture(t);
  const run = (...args) => spawnSync(process.execPath, [join(import.meta.dirname, "xenon-tests.mjs"), "focus", ...args],
    { cwd, encoding: "utf8", env: standInEnv(cwd) });
  const methods = Array.from({ length: 15 }, (_, i) => focusMethod + i);
  for (const args of [[...methods, phoneKeyboard], ["--phone", "XenonUITests/SettingsUITests"], ["XenonUITests"],
    ["--allow-broad", "  ", ...methods, phoneKeyboard]]) {
    const result = run(...args);
    assert.notEqual(result.status, 0, args.join(" "));
    assert.match(result.stderr, /--allow-broad/);
    assert.ok(!existsSync(join(cwd, "actions")));
  }
  const atLimit = run(...methods, methods[0]);
  assert.equal(atLimit.status, 0, atLimit.stderr);
  assert.match(atLimit.stdout, /15 expanded methods.*345s/);
  const allowed = run("XenonUITests", "--allow-broad", "shared launch fixture");
  assert.equal(allowed.status, 0, allowed.stderr);
  assert.ok(runRecords(cwd).some(r => r.selection.includes("XenonUITests") && r.broadReason === "shared launch fixture"));
});

test("local hosted preview counts extensions, nested helpers and Swift Testing declarations once", t => {
  const cwd = simulatorFixture(t), folder = join(cwd, "Core/Tests/XenonCoreTests");
  mkdirSync(folder, { recursive: true });
  writeFileSync(join(folder, "HostTests.swift"), `final class HostTests: XCTestCase {
    private final class Device {}
    func testOne() {}
}
struct StorageTests {
    @Test(arguments: [1, 2]) func saved(_ value: Int) {}
    #if SWIFT_PACKAGE
    @Test func packageOnly() {}
    #else
    @Test func hostedOnly() {}
    #endif
}
#if SWIFT_PACKAGE
extension HostTests {
    func testPackageFixture() {}
}
#endif`);
  mkdirSync(join(cwd, "HostedTests"));
  writeFileSync(join(cwd, "HostedTests/Extension.swift"), `extension HostTests {
    func testTwo() {}
}`);
  const output = execFileSync(process.execPath, [join(import.meta.dirname, "xenon-tests.mjs"), "focus",
    "XenonTests/HostTests", "XenonTests/HostTests/testOne", "XenonTests/StorageTests"],
    { cwd, encoding: "utf8", env: standInEnv(cwd) });
  assert.match(output, /XenonTests\/HostTests .*explicit focus/);
  assert.match(output, /4 expanded methods \(0 UI\)/);
  assert.equal(runRecords(cwd)[0].expandedMethodCount, 4);
});

test("local affected preview names the fixture, blocks a whole class and leaves CI unrestricted", t => {
  const cwd = simulatorFixture(t), cli = queueRunner(cwd);
  const path = "UITests/FormsUITests.swift";
  writeFileSync(join(cwd, path), `final class FormsUITests: BrowserUITests {
    func testFirst() {}
    func testSecond() {}
}`);
  const preview = cli(path, "affected", "--dry-run");
  assert.match(preview, /2 expanded methods.*70s/);
  assert.match(preview, /XenonUITests\/FormsUITests .*UITests\/FormsUITests.swift/);
  assert.throws(() => cli(path, "affected"), /pnpm test:focus.*--allow-broad/);
  assert.ok(!existsSync(join(cwd, "actions")));
  const output = cli(path, "ci-affected", "landed", cwd);
  assert.doesNotMatch(output, /expanded methods|Local timing/);
  assert.equal(readFileSync(join(cwd, "selectors"), "utf8").trim(), "-only-testing:XenonUITests/FormsUITests");
  assert.ok(!("buildSeconds" in runRecords(cwd)[0]));
  cli(path, "affected", "--allow-broad", "changed shared setup");
  assert.equal(runRecords(cwd).find(r => !r.shard).broadReason, "changed shared setup");
});

test("local owner narrowing drops only recorded misses from an incidental UI suite", t => {
  const repo = makeTempRepo(t), cwd = simulatorFixture(t, repo);
  const path = "XenonApp/UI/Settings/ProfilesData/Sync/SyncGuide.swift", suite = "XenonUITests/SyncUITests";
  const commit = repo.commit("base", {
    ".gitignore": "/*\n!/XenonApp\n!/UITests\n",
    [path]: "let page = 1\n",
    "UITests/SyncUITests.swift": `final class SyncUITests: BrowserUITests {
    func testGuide() {}
    func testOther() {}
    func testNew() {}
}`,
  });
  repo.git("branch", "origin/main");
  writeFileSync(join(cwd, path), "let page = 2\n");
  mkdirSync(join(cwd, ".coverage-cache"));
  writeFileSync(join(cwd, ".coverage-cache/1.json"), JSON.stringify({ commit, devices: [{ modelName: "iPad", tests: {
    [suite + "/testGuide"]: { [path]: [[1, 1]] }, [suite + "/testOther"]: {},
  } }] }));
  const preview = execFileSync(process.execPath, [join(import.meta.dirname, "xenon-tests.mjs"), "affected", "--dry-run"],
    { cwd, encoding: "utf8", stdio: "pipe", env: { ...standInEnv(cwd, gitEnv), XENON_COVERAGE_CACHE: ".coverage-cache" } });
  const kept = preview.slice(preview.indexOf("Validation"));
  assert.match(kept, /SyncUITests\/testGuide/);
  assert.match(kept, /SyncUITests\/testNew/);
  assert.doesNotMatch(kept, /SyncUITests\/testOther/);
});

test("local run timings survive a failed simulator and distinguish a reused build", t => {
  const cwd = simulatorFixture(t);
  const run = (failed = "") => spawnSync(process.execPath, [join(import.meta.dirname, "xenon-tests.mjs"), "focus", focusMethod],
    { cwd, encoding: "utf8", env: { ...standInEnv(cwd), SIMLOCK_LEASE_ID: "fixture", FAILED_ID: failed } });
  const first = run();
  assert.equal(first.status, 0, first.stderr);
  assert.match(first.stdout, /Local timing.*lock.*build.*simulator/);
  const retry = run(focusMethod);
  assert.match(retry.stderr, /Check .*xcresult/);
  assert.match(retry.stdout, /Local timing/);
  const records = runRecords(cwd);
  assert.deepEqual(records.map(r => r.buildReused).sort(), [false, true]);
  for (const r of records) {
    assert.deepEqual([r.selectedCount, r.expandedMethodCount, r.reusedCount, r.simlockLeaseId], [1, 1, 0, "fixture"]);
    for (const field of ["lockWaitSeconds", "buildSeconds", "simulatorSeconds"]) {
      assert.ok(Number.isFinite(r[field]) && r[field] >= 0, field);
    }
  }
});

for (const outcome of ["once", "twice", "app", "other-failure", "same-device"]) test("local idle recovery " + outcome, t => {
  const cwd = simulatorFixture(t);
  writeFileSync(join(cwd, "inject"), "");
  const ids = [focusMethod + "Before", focusMethod, focusMethod + "After"];
  const run = () => execFileSync(process.execPath, [join(import.meta.dirname, "xenon-tests.mjs"), "focus", ...ids],
    { cwd, stdio: "pipe", env: { ...standInEnv(cwd), STALL_TEST: outcome,
      FAILED_ID: outcome === "other-failure" ? "Before" : "", XENON_IPAD: "", TEST_POOL_HOST: "local" } });
  if (outcome === "once") run();
  else if (outcome === "app") assert.throws(run, /Xenon stalled again/);
  else if (outcome === "same-device") assert.throws(run, /requires a fresh simulator/);
  else assert.throws(run, outcome === "twice" ? /SpringBoard stalled again/ : /Other tests failed/);
  const attempts = readFileSync(join(cwd, "attempts"), "utf8").trim().replaceAll("-only-testing:", "").split("\n");
  const rest = outcome === "once" ? [ids[2]] : [];
  assert.deepEqual(attempts, [ids.join(","), focusMethod, ...rest]);
  const actions = readFileSync(join(cwd, "actions"), "utf8").trim().split("\n");
  assert.equal(actions.filter(action => action.startsWith("build-for-testing")).length, 1);
  assert.match(actions[2], /id=12345678-1234-1234-1234-123456789ABC$/);
});

for (const last of [true, false]) test("SpringBoard recovery excludes exhausted suites, last method " + last, t => {
  const cwd = simulatorFixture(t);
  const settings = "XenonUITests/SettingsUITests";
  const library = "XenonUITests/LibraryUITests";
  const before = [library + "/testDone", focusMethod + "Before"];
  const enabled = [...before, focusMethod, ...last ? [] : [focusMethod + "After"]];
  writeFileSync(join(cwd, "inventory"), JSON.stringify({ errors: [], values: [{
    enabledTests: enabled.map(id => ({ identifier: id + "()" })),
    disabledTests: [{ identifier: library + "/testDisabled()" }],
  }] }));
  writeFileSync(join(cwd, "inject"), "");
  writeFileSync(join(cwd, "partial"), before.map(id => "-only-testing:" + id).join("\n"));
  execFileSync(process.execPath, [join(import.meta.dirname, "xenon-tests.mjs"), "focus", library, settings,
    "--allow-broad", "exercise interrupted suites"],
    { cwd, stdio: "pipe", env: { ...standInEnv(cwd), STALL_TEST: "suite",
      XENON_IPAD: "", TEST_POOL_HOST: "local" } });
  const attempts = readFileSync(join(cwd, "attempts"), "utf8").trim().replaceAll("-only-testing:", "").split("\n");
  assert.deepEqual(attempts, [library + "," + settings, focusMethod, ...last ? [] : [settings]]);
  if (!last) assert.deepEqual(readFileSync(join(cwd, "exclusions"), "utf8").trim().split("\n"),
    ["-skip-testing:" + focusMethod, "-skip-testing:" + focusMethod + "Before"]);
});

for (const [mode, args, devices] of [
  ["affected", [], ["pad"]],
  ["focus", [focusMethod], ["pad"]],
  ["failed", ["previous.xcresult"], ["original"]],
  ["full", [], ["pad", "phone"]],
]) test(`local ${mode} builds once before requesting any simulator`, t => {
  const cwd = simulatorFixture(t);
  execFileSync(process.execPath, [join(import.meta.dirname, "xenon-tests.mjs"), mode, ...args],
    { cwd, env: { ...standInEnv(cwd), XENON_IPAD: "pad", XENON_IPHONE: "phone" } });
  assert.equal(existsSync(join(cwd, "swift-ran")), mode === "full");
  assert.deepEqual(readFileSync(join(cwd, "actions"), "utf8").trim().split("\n"), [
    "build-for-testing generic/platform=iOS Simulator",
    ...devices.map(id => "test-without-building platform=iOS Simulator,id=" + id),
  ]);
  if (args.length) assert.equal(readFileSync(join(cwd, "selectors"), "utf8").trim(), "-only-testing:" + focusMethod);
  const product = readFileSync(join(cwd, "product"), "utf8").trim();
  assert.equal(existsSync(product), true, "The next build must be able to reuse its products");
  assert.deepEqual(readFileSync(join(cwd, "consumed"), "utf8").trim().split("\n"), devices.map(() => product));
  const records = runRecords(cwd);
  assert.deepEqual(records.map(r => r.xctestrun), devices.map(() => product));
  assert.deepEqual(records.map(r => r.commit), devices.map(() => "built"));
  assert.deepEqual(records.map(r => r.checkout.commit).sort(), ["built", "newer"].slice(0, devices.length));
});

function localBuild(t) {
  const repo = makeTempRepo(t);
  const cwd = simulatorFixture(t, repo);
  repo.commit("inputs", { ".gitignore": "/*\n!/UITests/\n!/HostedTests/\n!/project.yml\n", "project.yml": "first" });
  repo.git("branch", "origin/main");
  const env = { ...standInEnv(cwd, gitEnv), XENON_IPAD: "pad", XENON_IPHONE: "phone", XENON_BUILD_JOBS: "",
    TEST_POOL_HOST: "local", POOL: '{"pressure":1,"jobs":[],"external":[]}' };
  const file = path => join(cwd, path);
  const run = (mode = "focus", ...args) => {
    execFileSync(process.execPath, [join(import.meta.dirname, "xenon-tests.mjs"), mode,
      ...mode === "focus" ? [focusMethod] : args], { cwd, env, stdio: "pipe" });
    return readFileSync(file("jobs"), "utf8").trim().split("\n").length;
  };
  return { run, file, env };
}

test("local builds reuse clean and dirty products across commands but execute each selection", t => {
  const { run, file } = localBuild(t);
  assert.equal(run(), 1);
  assert.equal(run("phone", focusMethod), 1);
  writeFileSync(file("project.yml"), "other");
  assert.equal(run("failed", "previous.xcresult"), 2);
  assert.equal(run("affected"), 2);
  mkdirSync(file("HostedTests"));
  let builds = 2;
  for (const root of ["UITests", "HostedTests"]) {
    const extra = file(root + "/New file.swift");
    writeFileSync(extra, "one");
    assert.equal(run(), ++builds, root + " addition");
    writeFileSync(extra, "two");
    assert.equal(run(), ++builds, root + " edit");
    assert.equal(run(), builds, root + " unchanged");
    rmSync(extra);
    assert.equal(run(), ++builds, root + " removal");
  }
  assert.equal(readFileSync(file("consumed"), "utf8").trim().split("\n").length, 12);
});

test("local builds reject stale tools, damaged products and unreadable manifests", t => {
  const { run, file, env } = localBuild(t);
  assert.equal(run(), 1);
  assert.equal(run(), 1);
  let builds = 1;
  for (const key of ["XCODE", "DEVELOPER_DIR", "SDKROOT", "ARCHS"]) {
    env[key] = "changed";
    assert.equal(run(), ++builds, key);
  }
  const products = file("DerivedData/Build/Products");
  writeFileSync(join(products, "Fresh.xctestrun"), "bad");
  assert.equal(run(), ++builds);
  const app = join(products, "Debug-iphonesimulator/Xenon.app");
  writeFileSync(join(app, "Xenon"), "bad\n");
  assert.equal(run(), ++builds);
  rmSync(join(app, "PlugIns/XenonTests.xctest"), { recursive: true });
  assert.equal(run(), ++builds);
  writeFileSync(file(".build/local-build-manifest.json"), "{");
  assert.equal(run(), ++builds);
});

test("local builds reject a dirty edit during compilation before running any tests", t => {
  const { run, file } = localBuild(t);
  writeFileSync(file("project.yml"), "dirty");
  writeFileSync(file("mutate"), "");
  assert.throws(run, /changed during the build/);
  assert.equal(existsSync(file("consumed")), false);
  rmSync(file("mutate"));
  assert.equal(run(), 2);
});

test("local builds size both compilers for the available cores, pool load and override", t => {
  const { run, file, env } = localBuild(t);
  env.NODE_OPTIONS = "--import=data:text/javascript," + encodeURIComponent(
    'import os from "node:os"; import {syncBuiltinESMExports} from "node:module"; os.availableParallelism = () => 14; syncBuiltinESMExports()');
  const jobs = () => {
    writeFileSync(file("project.yml"), env.POOL + env.XENON_BUILD_JOBS);
    run("full");
    return [readFileSync(file("swift-ran"), "utf8"), readFileSync(file("jobs"), "utf8").trim().split("\n").at(-1)];
  };
  assert.deepEqual(jobs(), ["7", "7"]);
  env.POOL = '{"pressure":1,"jobs":[{"state":"running","classes":{"build":1}}],"external":[]}';
  assert.deepEqual(jobs(), ["3", "3"]);
  env.POOL = '{"pressure":2,"jobs":[],"external":[]}';
  assert.deepEqual(jobs(), ["3", "3"]);
  env.XENON_BUILD_JOBS = "5";
  assert.deepEqual(jobs(), ["5", "5"]);
});

test("local focus runs shared folding tests once and routes exclusive methods to their devices", t => {
  const cwd = simulatorFixture(t);
  writeFileSync(join(cwd, "UITests/FormsUITests.swift"), `final class FormsUITests: BrowserUITests {
    func testFold() { simulatorHinge() }
    func testCover() { XCTSkipUnless(open, "Requires the Duo cover") }
}`);
  const fold = "XenonUITests/FormsUITests/testFold", cover = "XenonUITests/FormsUITests/testCover";
  const run = (...args) => {
    rmSync(join(cwd, "actions"), { force: true });
    execFileSync(process.execPath, [join(import.meta.dirname, "xenon-tests.mjs"), "focus", ...args],
      { cwd, stdio: "pipe", env: { ...standInEnv(cwd), XENON_IPAD: "pad", XENON_IPHONE: "phone", XENON_DUO: "duo" } });
    return readFileSync(join(cwd, "actions"), "utf8").match(/(?<=id=)\w+/g);
  };
  assert.deepEqual(run(fold), ["pad"]);
  assert.deepEqual(run(phoneKeyboard), ["phone"]);
  assert.deepEqual(run(cover), ["duo"]);
  assert.deepEqual(run(fold, phoneKeyboard, cover), ["pad", "phone", "duo"]);
  assert.deepEqual(run("XenonUITests/FormsUITests", "--allow-broad", "check suite routing"), ["pad", "duo"]);
  assert.equal(readFileSync(join(cwd, "selectors"), "utf8").trim(), "-only-testing:" + cover);
  assert.deepEqual(run("--phone", fold), ["phone"]);
  assert.deepEqual(run("--duo", fold), ["duo"]);
});

test("a clean review edit reuses only passing methods with intact evidence and matching fixtures", t => {
  const cwd = simulatorFixture(t);
  const file = join(cwd, "UITests/FormsUITests.swift");
  const suite = (first, second, fixture = "open") => `final class FormsUITests: BrowserUITests {
    private func setupForm() { ${fixture}() }
    func testFirst() { setupForm(); ${first}() }
    func testSecond() { setupForm(); ${second}() }
}`;
  writeFileSync(join(cwd, "original"), suite("oldFirst", "oldSecond"));
  const run = (commit, source, failed = "", device = "pad") => {
    writeFileSync(join(cwd, "head"), commit);
    writeFileSync(file, source);
    rmSync(join(cwd, "selectors"), { force: true });
    execFileSync(process.execPath, [join(import.meta.dirname, "xenon-tests.mjs"), "affected"],
      { cwd, stdio: "pipe", env: { ...standInEnv(cwd), TEST_POOL_HOST: "local",
        XENON_IPAD: device, FAILED_ID: failed } });
    const selectors = join(cwd, "selectors");
    return existsSync(selectors) ? readFileSync(selectors, "utf8").trim().split("\n").map(line => line.split("/").at(-1)) : [];
  };
  const both = ["testFirst", "testSecond"];
  assert.deepEqual(run("initial", suite("first", "second")), both);
  assert.deepEqual(run("review", suite("first", "corrected")), ["testSecond"]);
  assert.equal(runRecords(cwd).find(r => r.commit === "review").reusedCount, 1);
  rmSync(join(cwd, ".build/xenon-results"), { recursive: true });
  assert.deepEqual(run("review", suite("first", "corrected")), both);
  const changed = suite("first", "corrected", "load");
  assert.throws(() => run("fixture", changed, "testSecond"), /Check .*xcresult/);
  assert.equal(readFileSync(join(cwd, "selectors"), "utf8").trim().split("\n").length, 2);
  assert.deepEqual(run("fixture", changed), ["testSecond"]);
  assert.deepEqual(run("fixture", changed), []);
  const reused = runRecords(cwd).find(r => r.action === "reuse");
  assert.deepEqual([reused.reusedCount, reused.selectedCount, reused.expandedMethodCount], [2, 0, 0]);
  const receipt = JSON.parse(readFileSync(join(cwd, ".build/xenon-validation.json"), "utf8"));
  assert.deepEqual(reused.reusedPasses, receipt.passes);
  assert.deepEqual(run("fixture", changed, "", "another-pad"), both);
});

// Runs one command as a merge queue job does, for a change to one file.
function queueRunner(cwd, event = "merge_group", env = {}) {
  mkdirSync(join(cwd, "Build/Products"), { recursive: true });
  writeFileSync(join(cwd, "Build/Products/Fixture.xctestrun"), "");
  return (change, ...args) => execFileSync(process.execPath, [join(import.meta.dirname, "xenon-tests.mjs"), ...args],
    { cwd, encoding: "utf8", stdio: "pipe", env: { ...standInEnv(cwd), CHANGE: change,
      STALL_TEST: "none", XENON_IPAD: "", XENON_IPHONE: "", XENON_DUO: "", DEVELOPER_DIR: "", XENON_IOS: "27.3",
      GITHUB_STEP_SUMMARY: "", GITHUB_EVENT_NAME: event, ...env } });
}

test("session viewport helpers select only callers that run on each destination", t => {
  const cwd = simulatorFixture(t);
  const path = "Core/Tests/XenonCoreTests/SessionViewportTests.swift";
  mkdirSync(join(cwd, "Core/Tests/XenonCoreTests"), { recursive: true });
  const source = `final class SessionViewportTests: BrowserSessionTestCase {
    private func check() { old() }
    func testShared() { check() }
    func testTablet() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "Resizes windows")
        check()
    }
    func testUnrelated() { other() }
}`;
  writeFileSync(join(cwd, "original"), source);
  const edited = source.replace("old()", "new()");
  writeFileSync(join(cwd, path), edited);
  const { commit, dispatch } = queueStack(t, { [path]: source });
  commit("prior feature", { "XenonApp/Browser/BrowserHaptics.swift": "edit" });
  commit("viewport helper", { [path]: edited });
  const { selected, shadow, shards } = dispatch("shadow").queue;
  for (const device of ["pad", "handset"]) {
    const env = { XENON_QUEUE: JSON.stringify({ selected, shadow, shards }), XENON_SHARD: device === "pad" ? "0" : "handset" };
    queueRunner(cwd, "merge_group", env)(path, "ci-affected", "landed", cwd);
    const expected = device === "pad" ? ["testShared", "testTablet"] : ["testShared"];
    const suite = "XenonTests/SessionViewportTests/";
    const ids = expected.map(name => suite + name);
    for (const plan of [selected, shadow]) assert.deepEqual(plan[device].filter(id => id.startsWith(suite)), ids);
    const model = device === "pad" ? "iPad" : "iPhone";
    const runs = runRecords(cwd).filter(run => run.device.startsWith("name=" + model));
    assert.deepEqual(runs.flatMap(run => run.selection).filter(id => id.startsWith(suite)), ids);
  }
});

test("the merge queue runs the tests its base commit selects and accepts a change that needs no simulator", t => {
  const cwd = simulatorFixture(t);
  const suite = (first, fold = "fold") => `final class FormsUITests: BrowserUITests {
    func testFirst() { ${first}() }
    func testSecond() { second() }
    func testFold() { simulatorHinge()?.${fold}() }
    func testCover() throws { try XCTSkipUnless(${fold}, "Requires the Duo cover display") }
}`;
  writeFileSync(join(cwd, "original"), suite("old"));
  writeFileSync(join(cwd, "UITests/FormsUITests.swift"), suite("new"));
  // CI's shallow checkout has no origin/main, and its own files are not part of the pull request.
  const git = join(cwd, "git");
  writeFileSync(git, readFileSync(git, "utf8").replace('case "$1" in', `case "$1" in
    merge-base) exit 128 ;;
    ls-files) printf 'XenonApp/Unmapped.swift\\0' ;;
    diff) case "$*" in *landed*) printf '%s\\0' "$CHANGE" ;; *) exit 128 ;; esac ;;`));
  const cli = queueRunner(cwd);
  const edited = "UITests/FormsUITests.swift", method = "XenonUITests/FormsUITests/testFirst";
  // The fixture has no simulators to boot, so the early start leaves the iPad to xcodebuild and never asks for an iPhone.
  cli(edited, "ci-warm", "landed");
  assert.deepEqual(JSON.parse(readFileSync(join(cwd, ".build/warmed-simulators.json"), "utf8")),
    { "name=iPad Pro 11-inch (M5),OS=27.3": null });
  cli(edited, "ci-affected", "landed", cwd);
  assert.equal(readFileSync(join(cwd, "selectors"), "utf8").trim(), "-only-testing:" + method);
  // A release adds the tests main left failing, each on the device it failed on, unless they are gone.
  process.env.FAILED_TESTS = JSON.stringify([{ id: "XenonUITests/FormsUITests/testSecond", phone: true },
    { id: "XenonUITests/FormsUITests/testRenamed", phone: true }, { id: "XenonUITests/Forms [old/testSecond", phone: true }]);
  t.after(() => delete process.env.FAILED_TESTS);
  queueRunner(cwd, "workflow_dispatch")(edited, "ci-affected", "landed", cwd);
  assert.equal(readFileSync(join(cwd, "selectors"), "utf8").trim(), "-only-testing:XenonUITests/FormsUITests/testSecond");
  assert.match(readFileSync(join(cwd, "actions"), "utf8"), /iPad.*\n.*iPhone.*\n$/);
  delete process.env.FAILED_TESTS;
  assert.equal(cli(edited, "selects-devices", "landed"), "handset=false\nduo=false\n");
  rmSync(join(cwd, ".build/xenon-results"), { recursive: true });
  // Without a handset job, the first Mac must also exercise the hinge and cover with the same products.
  for (const file of ["actions", "toolchains", "consumed"]) rmSync(join(cwd, file));
  writeFileSync(join(cwd, "UITests/FormsUITests.swift"), suite("old", "unfold"));
  cli(edited, "ci-affected", "landed", cwd);
  const pad = "name=iPad Pro 11-inch (M5),OS=27.3", duo = "name=iPhone Duo,OS=27.3";
  assert.deepEqual(readFileSync(join(cwd, "actions"), "utf8").trim().split("\n"),
    [pad, duo].map(device => "test-without-building platform=iOS Simulator," + device));
  const spec = join(cwd, "Build/Products/Fixture.xctestrun");
  assert.deepEqual(readFileSync(join(cwd, "consumed"), "utf8").trim().split("\n"), [spec, spec]);
  const results = join(cwd, ".build/xenon-results");
  const bundles = readdirSync(results, { recursive: true }).filter(name => name.endsWith("tests.xcresult"));
  assert.deepEqual(bundles.map(bundle => readFileSync(join(results, bundle, "ran"), "utf8").trim()).sort(), [
    "-only-testing:XenonUITests/FormsUITests/testFold",
    "-only-testing:XenonUITests/FormsUITests/testFold\n-only-testing:XenonUITests/FormsUITests/testCover",
  ]);
  cli(edited, "ci-warm", "landed");
  assert.deepEqual(JSON.parse(readFileSync(join(cwd, ".build/warmed-simulators.json"), "utf8")), { [pad]: null, [duo]: null });
  // On the Duo, a test that fails and then skips its retry has not recovered.
  Object.assign(process.env, { FAILED_ID: "testCover", RETRY_SKIPS: "yes" });
  t.after(() => { for (const key of ["FAILED_ID", "RETRY_SKIPS"]) delete process.env[key]; });
  assert.throws(() => cli(edited, "ci-affected", "landed", cwd), /No test executed for XenonUITests\/FormsUITests\/testCover/);
  assert.match(readFileSync(join(cwd, "toolchains"), "utf8"), /selected\nselected\n$/);
  for (const key of ["FAILED_ID", "RETRY_SKIPS"]) delete process.env[key];
  rmSync(join(cwd, "selectors"));
  cli("Core/Sources/XenonCore/CertificateSummary.swift", "ci-affected", "landed", cwd);
  assert.equal(existsSync(join(cwd, "selectors")), false);
  assert.deepEqual(JSON.parse(readFileSync(join(cwd, ".build/xenon-results/assignment.json"), "utf8")).pad, []);
});

function queueStack(t, files = {}) {
  const { dir, git, commit } = makeTempRepo(t);
  const landing = commit("main", { ...files, "UITests/BrowserUITests.swift": "", ".gitignore": ".build/\n.cache/\n" });
  const scratch = join(dir, ".git");
  writeFileSync(join(scratch, "gh"), "#!/bin/sh\nexit 1\n", { mode: 0o755 });
  git("update-ref", "refs/remotes/origin/main", landing);
  const event = join(scratch, "event.json"), output = join(scratch, "output");
  const dispatch = (mode = "incremental", parent = git("rev-parse", "HEAD^1")) => {
    const head = git("rev-parse", "HEAD");
    writeFileSync(event, JSON.stringify({ merge_group: { head_sha: head, base_sha: parent, base_ref: "refs/heads/main" } }));
    writeFileSync(output, "");
    const log = execFileSync(process.execPath, [join(import.meta.dirname, "xenon-tests.mjs"), "selects-devices", landing],
      { cwd: dir, encoding: "utf8", stdio: "pipe", env: { ...standInEnv(scratch, gitEnv), GITHUB_EVENT_NAME: "merge_group",
        GITHUB_REPOSITORY: "fixture/browser", GITHUB_RUN_ID: "7", RUNNER_TEMP: scratch, GITHUB_SHA: head, GITHUB_EVENT_PATH: event, GITHUB_OUTPUT: output, QUEUE_MODE: mode,
        ENTRY_BASE: mode === "incremental" ? parent : landing, XENON_COVERAGE_CACHE: ".cache" } });
    const values = Object.fromEntries(readFileSync(output, "utf8").trim().split("\n").map(line => line.split(/=(.*)/s)));
    return { log, ...values, queue: JSON.parse(values.queue || "{}") };
  };
  return { dir, commit, git, landing, dispatch };
}

test("GetMac estimates distinguish slow and fast methods in the same class", () => {
  const cost = name => estimate(["XenonUITests/SettingsUITests/test" + name]).seconds;
  assert.equal(cost("LockedProfileKeepsItsThemeAndAppearance"), 10);
  assert.equal(cost("ReportNotificationOpensDetailsOverSettings"), 46);
});

test("GetMac balances a whole Settings class with the phone and reserves concurrent queue and release slots", t => {
  const path = "UITests/SettingsUITests.swift", source = readFileSync(path, "utf8");
  const { dir, commit, dispatch } = queueStack(t);
  commit("whole fixture with compact layout and package work", {
    [path]: source, "Core/Sources/XenonCore/BrowserLayout.swift": "// layout",
  });
  const api = (release, other, pending = []) => {
    const jobs = (slots, status) => {
      const rows = slots.map((slot, id) => ({ id: id + 1, status, runner_id: null, name: "ios / tests (GetMac " + slot + ")" }));
      if (status === "pending") rows.push(rows[0]);
      return JSON.stringify({ total_count: rows.length, jobs: rows });
    };
    writeFileSync(join(dir, ".git/gh"), `#!/bin/sh
case "$*" in
  *actions/runs?status=in_progress*) echo '{"total_count":1,"workflow_runs":[{"id":7,"event":"merge_group","path":".github/workflows/ci.yml"}]}' ;;
  *actions/runs?status=queued*) echo '{"total_count":2,"workflow_runs":[{"id":5,"event":"merge_group","path":".github/workflows/ci.yml"},{"id":4,"event":"workflow_dispatch","path":".github/workflows/release.yml"}]}' ;;
  *actions/runs?status=pending*) echo '{"total_count":2,"workflow_runs":[{"id":5,"event":"merge_group","path":".github/workflows/ci.yml"},{"id":6,"event":"merge_group","path":".github/workflows/ci.yml"}]}' ;;
  *runs/4/jobs?filter=latest*) echo '${jobs(release, "queued")}' ;;
  *runs/5/jobs?filter=latest*) echo '${jobs(other, "pending")}' ;;
  *runs/6/jobs?filter=latest*) echo '${pending.length ? jobs(pending, "in_progress") : JSON.stringify({ total_count: 1,
    jobs: [{ id: 1, status: "completed", name: "ios / tests (GetMac 6)" }] })}' ;;
  *) exit 1 ;;
esac
`);
  };
  api([1, 2, 3], [4]);
  const { selected, shards, matrix } = dispatch("off").queue;
  assert.deepEqual(matrix?.include, [{ shard: 0, slot: 5 }, { shard: "handset", slot: 6 }]);
  const suite = "XenonUITests/SettingsUITests";
  assert.ok(selected.pad.includes(suite) && selected.handset.length && selected.package);
  const methods = [...source.matchAll(/func (test\w+)\(/g)].map(([, name]) => suite + "/" + name);
  const expected = selected.pad.flatMap(id => id === suite ? methods : id).sort();
  assert.deepEqual(shards[0].pad.concat(shards.handset.pad).sort(), expected);
  assert.deepEqual(shards.handset.handset, selected.handset);
  assert.deepEqual(shards.handset.duo, selected.duo);
  assert.deepEqual([...shards[0].duo, ...shards[0].handset], []);
  assert.ok(shards.handset.pad.length && shards.handset.pad.every(id => id.startsWith("XenonUITests/")));
  const work = ids => estimate(ids).seconds;
  const delta = work(shards[0].pad) + 27 - work(shards.handset.pad) - work(selected.handset) - work(selected.duo);
  assert.ok(Math.abs(delta) < 60, "unbalanced loads: " + delta);
  assert.deepEqual(dispatch("off").queue.shards, shards);

  // With two slots left the mandatory pair must fit even when a third job would shorten it.
  const large = Array.from({ length: 60 }, (_, i) => "    func testExample" + i + "() {}").join("\n");
  commit("another class", { "UITests/ExtraUITests.swift": "class ExtraUITests: BrowserUITests {\n" + large + "\n}" });
  assert.deepEqual(dispatch("off").queue.matrix, matrix);
  api([1, 2], [4]);
  const wider = dispatch("off").queue;
  assert.deepEqual(wider.matrix.include, [...matrix.include, { shard: "overflow", slot: 3 }]);
  const extra = Array.from({ length: 60 }, (_, i) => "XenonUITests/ExtraUITests/testExample" + i);
  assert.deepEqual(Object.values(wider.shards).flatMap(job => job.pad).sort(), [...expected, ...extra].sort());
  api([1, 2], [4], [4]);
  assert.deepEqual(dispatch("off").queue.matrix, matrix);
  // Collisions consume the optional budget, but mandatory jobs can still use free groups.
  api([1, 2, 3], [4], [4]);
  assert.deepEqual(dispatch("off").queue.matrix, matrix);
  api([1, 2, 3], [1, 2, 3]);
  assert.deepEqual(dispatch("off").queue.matrix.include.map(job => job.shard), [0, "handset"]);
});

test("GetMac adds overflow only above budget with a free slot and fails closed on unknown capacity", t => {
  const path = "UITests/SettingsUITests.swift";
  const { dir, commit, dispatch } = queueStack(t);
  // A 12-minute suite (720s) is well below the old 30-minute cap and still warrants a free overflow Mac.
  const medium = Array.from({ length: 36 }, (_, i) => "    func testCase" + i + "() {}").join("\n");
  commit("medium iPad fixture", { [path]: "final class SettingsUITests: BrowserUITests {\n" + medium + "\n}" });
  assert.deepEqual(dispatch("off").queue.matrix?.include.map(job => job.shard), [0]);
  writeFileSync(join(dir, ".git/gh"), `#!/bin/sh
case "$*" in *actions/runs?status=*) echo '{"total_count":0,"workflow_runs":[]}' ;; *) exit 1 ;; esac
`);
  const { matrix, shards } = dispatch("off").queue;
  assert.deepEqual(matrix.include.map(job => job.shard), [0, "overflow"]);
  assert.ok(shards.overflow.pad.length && shards[0].pad.length);
  assert.deepEqual(shards[0].pad.concat(shards.overflow.pad).sort(),
    Array.from({ length: 36 }, (_, i) => "XenonUITests/SettingsUITests/testCase" + i).sort());
  commit("small change", { [path]: "final class SettingsUITests: BrowserUITests {\n    func testOne() {}\n}" });
  assert.deepEqual(dispatch().queue.matrix.include.map(job => job.shard), [0]);
});

test("a frozen overflow worker warms and executes only its iPad assignment", t => {
  const cwd = simulatorFixture(t);
  const overflow = { pad: [focusMethod], handset: [], duo: [] };
  const selected = { pad: ["XenonTests", focusMethod], handset: [focusMethod + "Phone"], duo: [] };
  const env = { XENON_QUEUE: JSON.stringify({ selected, shards: { overflow } }), XENON_SHARD: "overflow" };
  const cli = queueRunner(cwd, "merge_group", env);
  cli("", "ci-warm", "landed");
  assert.deepEqual(Object.keys(JSON.parse(readFileSync(join(cwd, ".build/warmed-simulators.json"), "utf8"))),
    ["name=iPad Pro 11-inch (M5),OS=27.3"]);
  cli("", "ci-affected", "landed", cwd);
  assert.deepEqual(runRecords(cwd).map(run => run.selection), [[focusMethod]]);
  assert.throws(() => queueRunner(cwd, "merge_group", { ...env, XENON_SHARD: "handset" })("", "ci-warm", "landed"),
    /Missing frozen/);
});

test("queue manifest survives the output limit and workers refuse a missing selection", t => {
  const path = "UITests/FormsUITests.swift";
  const suite = call => "class FormsUITests: BrowserUITests {\n" + Array.from({ length: 400 }, (_, i) =>
    "    func test" + "Form".repeat(38) + i + "() { " + call + "() }").join("\n") + "\n}";
  const { dir, commit, dispatch } = queueStack(t, { [path]: suite("before") });
  commit("large direct edit", { [path]: suite("after"), "Package.swift": "// package" });
  const { queue } = dispatch();
  assert.ok(queue.artifact, "oversized JSON must travel as an artifact");
  const file = join(dir, ".git/queue.json");
  const { selected, matrix } = JSON.parse(readFileSync(file, "utf8"));
  assert.deepEqual(queue.matrix, matrix);
  assert.equal(selected.pad.filter(id => id.startsWith("XenonUITests/FormsUITests/testForm")).length, 400);
  const check = () => execFileSync(process.execPath, [join(import.meta.dirname, "xenon-tests.mjs"), "changed-inputs", "HEAD"],
    { cwd: dir, encoding: "utf8", stdio: "pipe", env: { ...gitEnv, GITHUB_EVENT_NAME: "merge_group",
      RUNNER_TEMP: join(dir, ".git"), XENON_QUEUE: JSON.stringify(queue) } });
  assert.match(check(), /^package=true$/m);
  rmSync(file);
  assert.throws(check, /queue.json/);
});

test("queue pruning distinguishes boilerplate, executable gaps, startup and feature hits", t => {
  // The sheet also owns attachment journeys, which supply the unrecorded case.
  const path = "XenonApp/UI/Feedback/FeedbackSheet.swift";
  const source = "import SwiftUI\n@MainActor\nstruct Feedback {\n    let title: String\n    func load() {\n        start()\n        send()\n        if ready {\n            save()\n        }\n        publish()\n    }\n}\n";
  const { dir, commit, landing, dispatch } = queueStack(t, { [path]: source });
  const id = "XenonUITests/SettingsUITests/testReportNotificationOpensDetailsFromMyReports";
  const other = "XenonUITests/SettingsUITests/testReportNotificationOpensDetailsOverSettings";
  const tests = Object.fromEntries(Array.from({ length: 20 }, (_, i) =>
    [i === 0 ? id : i === 1 ? other : "test" + i, { [path]: i === 1 ? [] : [[6, i ? 6 : 11]] }]));
  mkdirSync(join(dir, ".cache"));
  writeFileSync(join(dir, ".cache/1.json"), JSON.stringify({ commit: landing, devices: [{ modelName: "iPad", tests }] }));
  commit("launch", { [path]: source.replace("start()", "launch()") });
  const startup = dispatch("off");
  assert.ok(!startup.queue.selected.pad.includes(id), "19 of 20 launches do not imply report coupling");
  assert.deepEqual(startup.queue.selected.pad273, []);
  assert.deepEqual(startup.queue.selected.skipPad, []);
  commit("feature", { [path]: source.replace("send()", "markRead()").replace("SwiftUI", "Foundation")
    .replace("@MainActor", "@Observable").replace("title:", "name:").replace("    }", "  }") });
  const { queue: { selected }, log } = dispatch("off");
  assert.ok(selected.pad.includes(id));
  assert.ok(!selected.pad.includes(other));
  assert.ok(selected.pruning.hit > 0 && selected.pruning.pruned > 0 && selected.pruning["no-record"] > 0);
  assert.match(log, /pruned=\d+ hit=\d+ unclaimed=\d+ no-record=\d+/);
  commit("executable gap", { [path]: source.replace("let title: String", "let title = titleForUser()") });
  const gap = dispatch("off").queue.selected;
  assert.ok(gap.pruning.unclaimed > 0);
  assert.ok(gap.pad.includes(other), "a gap on an executable edit cannot prove the recorded journey missed");
  commit("move publish inside the condition", { [path]: source.replace("        }\n        publish()", "        publish()\n        }") });
  assert.ok(dispatch("off").queue.selected.pad.includes(id), "moving a brace changes whether publish runs");
});

test("queue declaration owners follow a Swift extension across files and widen on unknown code", t => {
  const chrome = "XenonApp/UI/BrowserChrome.swift", split = "XenonApp/UI/Zoom.swift";
  const source = 'extension BrowserChrome {\n    func pageZoomButton() {\n        render("}") // }\n    }\n    func historyButton() { history() }\n}\n';
  const { commit, dispatch } = queueStack(t, { [chrome]: source });
  const zoom = "XenonTests/SessionViewportTests/testToolbarZoomStaysOpenOverThePageAndSavesForTheSite";
  // Hosted contracts always stay selected. Use the live customization journey to detect over-selection.
  const customize = "XenonUITests/EdgeToolbarUITests/testCustomizeToolbarFromTheHandle";
  for (const change of [{ [chrome]: source.replace("render", "draw") },
    { [chrome]: source.replace(/    func pageZoomButton[^]*?    }\n/, ""), [split]: source.replace(/    func historyButton.*\n/, "") }]) {
    commit("zoom", change);
    const { selected } = dispatch("off").queue;
    assert.ok(selected.pad.includes(zoom));
    assert.ok(!selected.pad.includes(customize));
    assert.equal(selected.handset.length, 4);
  }
  // A subsequent edit in the new file has no path entry to supply compact and folding guards.
  const separate = queueStack(t, { [split]: source.replace(/    func historyButton.*\n/, "") });
  separate.commit("zoom in extension", { [split]: source.replace(/    func historyButton.*\n/, "").replace("render", "draw") });
  const moved = separate.dispatch().queue.selected;
  assert.ok(moved.pad.includes(zoom));
  assert.equal(moved.handset.length, 4);
  commit("unclassified", { [chrome]: source.replace("history()", "reload()").replace("historyButton", "unknown") });
  assert.ok(dispatch("off").queue.selected.pad.includes(customize));
});

test("shell members select their own journeys on the affected devices", t => {
  for (const [path, type, member, journey] of [
    ["XenonApp/Browser/BrowserStore", "BrowserStore", "showLibrary", "testHistoryFromEmptyOverviewSettingsShowsTheChosenPage"],
    ["XenonApp/Browser/BrowserTab", "BrowserTab", "toggleDarkPage", "testDarkPageButtonKeepsItsChoiceForTheSite"],
    ["XenonApp/UI/BrowserRootView", "BrowserRootView", "showReports", "testReportNotificationOpensDetailsWithNoOpenTabs"],
    ["XenonApp/UI/Feedback/FeedbackSheet", "FeedbackComposerView", "attachCurrentPage", "testPageReportAttachesAndRemovesTheCurrentScreenshot"],
    ["Core/Sources/XenonCore/BrowserLayout", "BrowserLayout", "pillRest", "testDraggingTheButtonPillMovesItToTheOtherEdge"],
  ]) {
    const source = "struct " + type + " {\n    func " + member + "() { before() }\n}";
    const { commit, dispatch } = queueStack(t, { [path + ".swift"]: source });
    commit(member, { [path + ".swift"]: source.replace("before()", "after()") });
    const { pad } = dispatch().queue.selected;
    assert.ok(pad.some(id => id.endsWith("/" + journey)), member);
    assert.ok(!pad.some(id => id.endsWith("/testCustomizeToolbarFromTheHandle")), member);
  }
  const entry = "final class BrowserStore {\n    struct Entry: Equatable {\n        let url: URL\n    }\n}";
  const { commit, dispatch } = queueStack(t, { "XenonApp/Browser/BrowserStore.swift": entry });
  commit("entry id", { "XenonApp/Browser/BrowserStore.swift": entry.replace("let url: URL", "let id = UUID()\n        let url: URL") });
  const { pad } = dispatch().queue.selected;
  assert.ok(pad.includes("XenonTests/LinkConsentTests/testALinkFromAnotherAppLoadsWhenItsAppCannotTakeIt"), "BrowserStore.Entry");
});

test("recorded failures stay selected by app owners without a test-file edit", t => {
  const { commit, dispatch } = queueStack(t);
  commit("app", { "XenonApp/UI/LibraryView.swift": "preview()", "XenonApp/UI/FavoriteEditor.swift": "favorite()",
    "XenonApp/Browser/BrowserTab.swift": "extension BrowserTab { func goBack() { back() } }" });
  const { pad } = dispatch().queue.selected;
  for (const method of ["testAnOpenedDownloadCoversThePage", "testFavoriteMenuKeepsTheTitleAndRemovalVisible",
    "testBackLoadsAPageWhoseProcessEndedBehindAnErrorOnce", "testBackNeverSendsAFormAgainOnceItsProcessEnded"]) {
    assert.ok(pad.some(id => id.endsWith("/" + method)), method);
  }
});

// git diff --name-only <commit>^ <commit>, replacing UITests paths with changedMethods on those blobs.
// Replay without maps (the hardest case for splits), including real direct edits and historical failures.
for (const [pr, { paths, direct }] of Object.entries(replays)) test("queue replay retains regression detectors #" + pr, t => {
  const suites = Map.groupBy(direct, id => id.split("/")[1]);
  const tests = call => Object.fromEntries([...suites].map(([suite, ids]) => ["UITests/" + suite + ".swift",
    "class " + suite + ": BrowserUITests {\n" + ids.map(id => "    func " + id.split("/")[2] + "() { " + call + "() }").join("\n") + "\n}"]));
  const { commit, dispatch } = queueStack(t, tests("before"));
  commit("#" + pr, { ...Object.fromEntries(paths.map(path => [path, "// split"])), ...tests("after") });
  const { pad } = dispatch("off").queue.selected;
  const detectors = {
    454: ["XenonTests/BrowserSessionTests/testAnOpenedDownloadCoversThePage"], // #456
    457: ["XenonUITests/StartPageUITests/testFavoriteMenuKeepsTheTitleAndRemovalVisible"], // #455
    460: ["XenonTests/BrowserSessionTests/testBackLoadsAPageWhoseProcessEndedBehindAnErrorOnce",
      "XenonTests/BrowserSessionTests/testBackNeverSendsAFormAgainOnceItsProcessEnded"], // #471
  };
  for (const id of [...direct, ...detectors[pr]]) assert.ok(pad.some(parent => id === parent || id.startsWith(parent + "/")), id);
  // Ask the selector to prune every eligible journey. The remaining direct edits,
  // privacy, regression and mandatory checks cannot contribute to the reduction.
  const edits = new Map([...suites].map(([suite, ids]) => ["UITests/" + suite + ".swift", ids]));
  const inputs = [...paths, ...edits.keys()];
  const full = plan(inputs, edits, { folding: new Map() }).pad;
  const fixed = new Set(plan(inputs, edits, { folding: new Map(), unaffected: () => true }).pad);
  for (const id of full) if (fixed.has(id) && id.startsWith("XenonUITests/")) assert.ok(pad.includes(id), id);
  const count = ids => ids.filter(id => id.startsWith("XenonUITests/") && !fixed.has(id)).length;
  const before = count(full);
  t.diagnostic("#" + pr + " optional iPad UI " + before + " -> " + count(pad));
  assert.ok(count(pad) <= before * 0.75, "iPad UI " + before + " -> " + count(pad));
});

test("stacked queue dispatch drops a predecessor's phone job but keeps entry and interaction checks", t => {
  const { commit, dispatch } = queueStack(t);
  commit("compact", { "XenonApp/UI/ToolbarEditor.swift": "edit" });
  commit("haptics", { "XenonApp/Browser/BrowserHaptics.swift": "edit" });
  const current = dispatch();
  assert.match(current.log, /^handset=false$/m);
  assert.ok(current.queue.selected.pad.some(id => id.endsWith("/testHapticStrengthPersistsWhenOpenedFromSearch")));
  assert.ok(current.queue.selected.pad.some(id => id.endsWith("/testTabsCanCloseAPageWhileItsRendererIsWaiting")));
  const shadow = dispatch("shadow");
  assert.match(shadow.log, /^handset=true$/m);
  assert.deepEqual(shadow.queue.shadow, current.queue.selected);
  assert.match(shadow.log, /testShortEditingRailScrollsToTheLastButton/);
});

test("queue replay of #460 → #463 → #465 keeps iOS workflow verification but skips GetMac for a Linux-only successor", t => {
  const { commit, dispatch, git } = queueStack(t);
  // Decisive inputs from the historical diffs. #465 edited ios-verify.yml, which routes to iOS even today.
  commit("#460", { "project.yml": "project", "XenonApp/Browser/BrowserTab.swift": "tab" });
  const previous = commit("#463", { "Core/Sources/XenonCore/BrowserLayout.swift": "layout", "scripts/test-ownership.json": "changed" });
  commit("#465", { ".github/workflows/ios-verify.yml": "uploads", "Docs/testing.md": "guide" });
  assert.match(dispatch().log, /^handset=true$/m);
  git("reset", "--hard", previous);
  commit("Linux-only", { ".github/workflows/tooling-verify.yml": "uploads", "Docs/testing.md": "guide" });
  const active = dispatch();
  assert.match(active.log, /^handset=false$/m);
  assert.deepEqual(JSON.parse(active.suites), ["tooling"]);
  assert.equal(active.ios, "false");
  const shadow = dispatch("shadow");
  assert.equal(shadow.ios, "true");
  assert.equal(shadow.package, "true");
  assert.equal(shadow.queue.shadow.pad.length, 0);
  git("reset", "--hard", previous);
  assert.equal(dispatch().bundle, "true", "the shared project change in #460 still selects bundle checks on #463");
});

test("queue replay of failed #462 → #466 never relies on a failed or rebuilt predecessor", t => {
  const { commit, dispatch, git, landing } = queueStack(t);
  const failed = commit("#462", { "Core/Tests/XenonCoreTests/BrowserFixture.swift": "fixture", "XenonApp/UI/TabOverview.swift": "snapshot" });
  const changes = { "scripts/test-selection.mjs": "helpers", ".github/workflows/ios-verify.yml": "fail-fast" };
  commit("#466", changes);
  assert.match(dispatch("shadow").log, /^handset=true$/m);
  git("reset", "--hard", landing);
  commit("#466 rebuilt", changes);
  const rebuilt = dispatch("shadow", failed);
  assert.equal(rebuilt.ios, "true");
  assert.match(rebuilt.log, /^handset=false$/m);
  assert.equal(rebuilt.queue.shadow, undefined);
});

test("a journey owned by both features survives a recording that would prune it from the entry", t => {
  const path = "XenonApp/UI/TabSearch.swift";
  const { dir, commit, landing, dispatch } = queueStack(t, { [path]: "practice()\nsearch()\n" });
  const shared = "XenonUITests/SettingsUITests/testWalkthroughEssentialsKeepPracticeGesturesOnTheirPage";
  const search = "XenonUITests/TabOverviewUITests/testTabSearchKeepsAMatchReadableAndTappableAboveTheKeyboard";
  mkdirSync(join(dir, ".cache"));
  writeFileSync(join(dir, ".cache/1.json"), JSON.stringify({ commit: landing, devices: [{ modelName: "iPad", tests: {
    [shared]: { [path]: [[1, 1]] }, [search]: { [path]: [[2, 2]] },
  } }] }));
  commit("walkthrough", { "XenonApp/UI/OnboardingWalkthrough.swift": "store()" });
  commit("search", { [path]: "practice()\ncloseSearch()\n" });
  const { selected } = dispatch().queue;
  assert.ok(selected.pad.includes(shared));
  assert.ok(selected.pad.includes(search));
  assert.ok(!selected.pad.some(id => id.endsWith("/testSkippedWalkthroughStaysClosedAfterRelaunch")));
});

test("overlap and shared or unknown iOS inputs keep the cumulative plan on either side of a stack", t => {
  const { commit, dispatch, git, landing } = queueStack(t);
  const editor = "XenonApp/UI/ToolbarEditor.swift";
  const overlap = "XenonApp/Browser/BrowserHaptics.swift";
  for (const path of [overlap, "XenonApp/Browser/BrowserStore.swift", "XenonApp/Unknown.swift", "project.yml", "Package.resolved",
    "UITests/BrowserUITests.swift", "Core/Tests/XenonCoreTests/BrowserFixture.swift", "scripts/test-ownership.json"]) {
    git("reset", "--hard", landing);
    commit("compact", { [editor]: "first", [overlap]: "first" });
    commit("interacting edits", { [path]: "second", "XenonApp/Browser/OfflineArticleStore.swift": "edit" });
    assert.deepEqual(dispatch().queue.selected, dispatch("off").queue.selected, path);
  }
  git("reset", "--hard", landing);
  commit("shared predecessor", { [editor]: "first", "project.yml": "build" });
  commit("feature", { "XenonApp/Browser/BrowserHaptics.swift": "edit" });
  assert.equal(dispatch().queue.selected.handset.length, 4);
});

for (const device of ["pad", "duo"]) test(`a shadow-only failure on ${device} is reported even when a focused retry skips it`, t => {
  const cwd = simulatorFixture(t);
  mkdirSync(join(cwd, "Build/Products"), { recursive: true });
  writeFileSync(join(cwd, "Build/Products/Fixture.xctestrun"), "");
  const shadow = { pad: [], handset: [], duo: [] };
  const selected = { ...shadow, [device]: [focusMethod] };
  const part = device === "duo" ? "handset" : "0";
  const result = spawnSync(process.execPath, [join(import.meta.dirname, "xenon-tests.mjs"), "ci-affected", "landed", cwd],
    { cwd, encoding: "utf8", env: { ...standInEnv(cwd), STALL_TEST: "none", FAILED_ID: focusMethod, RETRY_SKIPS: "true",
      GITHUB_EVENT_NAME: "merge_group", GITHUB_STEP_SUMMARY: "", XENON_SHARD: part, XENON_QUEUE: JSON.stringify({ selected, shadow, shards: { [part]: selected } }) } });
  assert.ok(result.stderr.includes(`::warning::Incremental selection would miss a failure on ${device}: ${focusMethod}`), result.stderr);
  assert.equal(result.status, device === "duo" ? 1 : 0, result.stderr);
});

test("device replay keeps shared journeys on iPad in the queue and preserves release destinations", t => {
  const cwd = simulatorFixture(t);
  writeFileSync(join(cwd, "UITests/EdgeToolbarUITests.swift"), `final class EdgeToolbarUITests: BrowserUITests {
    func testReturningToLoadedProfileShowsTheDocumentEvenAfterReload() { simulatorHinge() }
    func testEachDuoDisplayKeepsItsOwnBrowserLayout() { XCTSkipUnless(open, "Requires the Duo cover") }
}`);
  const devices = (path, event) => queueRunner(cwd, event)(path, "selects-devices", "landed");
  const profile = "XenonApp/Browser/BrowserProfiles.swift";
  assert.equal(devices(profile, "workflow_dispatch"), "handset=true\nduo=true\n");
  for (const path of [profile, "XenonApp/XenonApp.swift", "XenonApp/UI/Feedback/FeedbackSheet.swift",
    "XenonApp/Browser/BrowserStore.swift", "XenonApp/Unknown.swift"]) {
    assert.equal(devices(path), "handset=false\nduo=false\n", path);
  }
  assert.equal(devices("XenonApp/Browser/BrowserWebView.swift"), "handset=true\nduo=false\n");
  assert.equal(devices("Core/Sources/XenonCore/BrowserLayout.swift"), "handset=true\nduo=true\n");
});

test("compact owners select the rail and keyboard cases without promoting other journeys in a batch", () => {
  const profile = "XenonApp/Browser/BrowserProfiles.swift";
  const report = "XenonApp/UI/Feedback/FeedbackSheet.swift";
  const layout = [
    "XenonUITests/EdgeToolbarUITests/testBookDragMovesBothControlsOverOneStartPage",
    "XenonUITests/EdgeToolbarUITests/testEachDuoDisplayKeepsItsOwnBrowserLayout",
  ];
  const resize = [
    "XenonUITests/ViewportUITests/testDuoPageResizesOnceOnHalfTurn",
    "XenonUITests/ViewportUITests/testDuoPageResizesOnceOnAddressKeyboard",
    "XenonUITests/ViewportUITests/testDuoPageResizesOnceOnUnfold",
    "XenonUITests/ViewportUITests/testDuoPageResizesOnceOnSplitView",
  ];
  const flatSettings = "XenonUITests/SettingsUITests/testFirstFlatDuoLaunchNamesBothToolbarLayouts";
  const bookStack = "XenonUITests/TabOverviewUITests/testBookKeepsTheStackAndTabControlsOnTheChosenSide";
  const cover = (...others) => [
    "XenonUITests/EdgeToolbarUITests/testLaptopKeyboardKeepsSplitPagesStacked",
    "XenonUITests/EdgeToolbarUITests/testClosingDuoKeepsTheRightAddressSelection",
    ...layout,
    ...others,
    ...resize,
    "XenonUITests/ViewportUITests/testFixedBarsFollowTheCameraWhenTurningTheDuoCover",
  ];
  assert.deepEqual(plan(["Core/Sources/XenonCore/BrowserLayout.swift"]).duo, cover());
  assert.deepEqual(plan(["XenonApp/UI/Settings/Personalization/ToolbarSettings.swift"]).duo, [flatSettings]);
  assert.deepEqual(plan(["XenonApp/UI/BrowserControls.swift"]).duo, layout);
  assert.deepEqual(plan(["XenonApp/UI/Feedback/ScreenshotMarkup.swift"]).duo, [
    "XenonUITests/EdgeToolbarUITests/testFeedbackColorPickerCoversTheMarkupRailOnTheDuoCover",
    "XenonUITests/EdgeToolbarUITests/testFeedbackMarkupKeepsItsPensOnBothDuoDisplays",
  ]);
  for (const owner of ["UI/BrowserChrome", "UI/BrowserRootView", "UI/AddressField", "UI/ToolbarEditor", "UI/TabOverview", "Browser/BrowserWebView"]) {
    const { pad, handset, duo } = plan(["XenonApp/" + owner + ".swift", profile, report]);
    assert.ok(pad.some(id => id.endsWith("/testFollowedFixOpensItsInstalledEntry")), owner);
    assert.ok(!pad.some(id => id.endsWith("/testFeedbackMarkupKeepsItsPensOnBothDuoDisplays")), owner);
    assert.ok(pad.includes(shortRail) && !handset.includes(shortRail) && handset.includes(phoneKeyboard), owner);
    assert.equal(handset.length, 4, owner);
    const expected = {
      "UI/TabOverview": [bookStack],
      "UI/BrowserChrome": cover(),
      "UI/BrowserRootView": cover(flatSettings, bookStack),
      "Browser/BrowserWebView": resize,
    };
    assert.deepEqual(duo, expected[owner] ?? [], owner);
  }
});

test("the pooled iPhone Mac warms and runs its iPad work, phone and Duo in order", t => {
  const cwd = simulatorFixture(t), cli = queueRunner(cwd);
  writeFileSync(join(cwd, "UITests/EdgeToolbarUITests.swift"), `final class EdgeToolbarUITests: BrowserUITests {
    func testEachDuoDisplayKeepsItsOwnBrowserLayout() { XCTSkipUnless(open, "Requires the Duo cover") }
}`);
  const both = "Core/Sources/XenonCore/BrowserLayout.swift";
  assert.equal(cli(both, "selects-devices", "landed"), "handset=true\nduo=true\n");
  const selected = plan([both], new Map(), { folding: new Map([
    ["XenonUITests/EdgeToolbarUITests/testEachDuoDisplayKeepsItsOwnBrowserLayout", true],
  ]) });
  const { shards } = queueShards(selected, { slots: [4, 5] });
  const worker = queueRunner(cwd, "merge_group", { XENON_QUEUE: JSON.stringify({ selected, shards }), XENON_SHARD: "handset" });
  worker(both, "ci-warm", "landed");
  const warmed = Object.keys(JSON.parse(readFileSync(join(cwd, ".build/warmed-simulators.json"), "utf8")));
  assert.deepEqual(warmed, ["iPad Pro 11-inch (M5)", "iPhone 18 Pro", "iPhone Duo"].map(name => "name=" + name + ",OS=27.3"));
  worker(both, "ci-affected", "landed", cwd);
  assert.deepEqual(readFileSync(join(cwd, "actions"), "utf8").match(/(?<=name=)[^,]+/g),
    ["iPad Pro 11-inch (M5)", "iPhone 18 Pro", "iPhone Duo"]);
  // The first Mac takes the iPhone tests when it has no iPad tests.
  const phoneOnly = "UITests/ViewportUITests.swift";
  const suite = call => `final class ViewportUITests: BrowserUITests {
    func testLowWebFieldBottomShown() { ${call}() }
}`;
  writeFileSync(join(cwd, "original"), suite("old"));
  writeFileSync(join(cwd, phoneOnly), suite("new"));
  assert.equal(cli(phoneOnly, "selects-devices", "landed"), "handset=false\nduo=false\n");
  rmSync(join(cwd, "actions"));
  cli(phoneOnly, "ci-affected", "landed", cwd);
  assert.deepEqual(readFileSync(join(cwd, "actions"), "utf8").match(/(?<=name=)[^,]+/g), ["iPhone 18 Pro"]);
});

test("CI keeps the favorite menu on the standard iPad for direct, suite and release selections", t => {
  const cwd = simulatorFixture(t), cli = queueRunner(cwd), git = join(cwd, "git");
  const favoriteMenu = "XenonUITests/StartPageUITests/testFavoriteMenuKeepsTheTitleAndRemovalVisible";
  assert.deepEqual(affected([".github/actions/setup-ios/action.yml"]), [favoriteMenu]);
  const other = "XenonUITests/StartPageUITests/testOtherJourney";
  const suite = (menuCall, otherCall = "check") => `final class StartPageUITests: BrowserUITests {
    @MainActor func testFavoriteMenuKeepsTheTitleAndRemovalVisible() throws { ${menuCall}() }
    func testOtherJourney() { ${otherCall}() }
}`;
  const path = "UITests/StartPageUITests.swift";
  writeFileSync(join(cwd, "original"), suite("old"));
  writeFileSync(join(cwd, path), suite("new"));
  writeFileSync(git, readFileSync(git, "utf8").replace('case "$1" in', `case "$1" in
    merge-base) exit 128 ;;
    ls-tree) printf '100644 blob %s\\t%s\\0' "$(cat head)" "$CHANGE" ;;
    diff) case "$*" in *landed*) printf '%s\\0' "$CHANGE" ;; *) exit 128 ;; esac ;;`));
  const selectors = () => readFileSync(join(cwd, "selectors"), "utf8").trim().split("\n");
  assert.equal(cli(path, "selects-devices", "landed"), "handset=false\nduo=false\n");
  cli(path, "ci-affected", "landed", cwd);
  assert.deepEqual(selectors(), ["-only-testing:" + favoriteMenu]);
  writeFileSync(join(cwd, path), suite("old") + "\n// layout change\nprivate let extra = 1\n");
  cli(path, "ci-affected", "landed", cwd);
  assert.deepEqual(selectors(), ["-only-testing:XenonUITests/StartPageUITests"]);
  assert.equal(existsSync(join(cwd, "exclusions")), false);
  writeFileSync(join(cwd, path), suite("old", "changed"));
  process.env.FAILED_TESTS = JSON.stringify([{ id: favoriteMenu, phone: false }]);
  t.after(() => delete process.env.FAILED_TESTS);
  queueRunner(cwd, "workflow_dispatch")(path, "ci-affected", "landed", cwd);
  assert.deepEqual(selectors().sort(), [favoriteMenu, other].map(id => "-only-testing:" + id));
  assert.deepEqual(readFileSync(join(cwd, "actions"), "utf8").trim().split("\n"),
    Array(3).fill("test-without-building platform=iOS Simulator,name=iPad Pro 11-inch (M5),OS=27.3"));
});

test("package-only changes avoid simulators and WebKit owners keep their hosted cases", () => {
  assert.deepEqual(plan(["Core/Sources/XenonCore/CertificateSummary.swift"]), { native: true, pad: [], handset: [], duo: [], swift: true });
  const cookie = plan(["XenonApp/Browser/CookieAnswers.swift", "Core/Tests/XenonCoreTests/SessionNavigationTests.swift"]);
  assert.ok(cookie.pad.includes("XenonTests/BrowserSessionTests/testChefCookieKeepsProfilingOff"));
  assert.ok(cookie.pad.includes("XenonTests/SessionCookieRulesTests/testNoBundledRuleAcceptsOptionalCookies"));
  const signIn = "XenonTests/SessionDarkPageTests/testRevealedPasswordInPrivateTab";
  assert.ok(cookie.pad.includes(signIn));
  assert.ok(cookie.pad.every(id => /^XenonTests\/(BrowserSession|SessionCookieRules|SessionDarkPage)Tests\/test/.test(id)));
  assert.deepEqual(cookie.handset, []);
  const [answers, calledBy] = ["Resources/PageScripts/AnswerCookies.js", "Browser/CookieAnswers.swift"].map(file => plan(["XenonApp/" + file]));
  assert.deepEqual(answers, calledBy);
  const store = plan(["XenonApp/Browser/BrowserStore.swift"]);
  assert.ok(store.pad.some(id => id.endsWith("/testLaunchDoesNotReadTheLibraryOnMain")));
  assert.deepEqual(store.handset, []);
  assert.ok(!store.pad.includes("XenonUITests"));
  assert.deepEqual(plan(["XenonApp/Unknown.swift"]).handset, store.handset);
  const path = "UITests/ViewportUITests.swift";
  const keyboard = plan([path], new Map([[path, [phoneKeyboard]]]));
  assert.deepEqual(keyboard.pad, []);
  assert.deepEqual(keyboard.handset, [phoneKeyboard]);
});

test("each extension source runs the hosted tests of what it shares with the app", () => {
  const session = "XenonTests/SessionSystemCopiesTests/";
  const receipts = session + "testShareActionsSaveTheSharedLinkInAReceipt";
  const withdrawal = session + "testWithdrawalSurvivesRelaunchAndDiscardsReadingChangesFromTheStaleWidget";
  for (const [file, ...ids] of [["ActionController", receipts], ["BrowserEntry", receipts, withdrawal],
    ["Controls", session + "testControlCenterButtonsOpenTheirDestinationAndNoOther"], ["Widgets", withdrawal]]) {
    const { pad } = plan(["Extensions/" + file + ".swift"]);
    for (const id of ids) assert.ok(pad.includes(id), file + " " + id);
  }
});

test("profile navigation follows the switcher and settings entry points", () => {
  const paths = ["BrowserChrome", "TabMenus", "Settings/ProfilesData/ProfileSettings", "Settings/SettingsView"].map(name => "XenonApp/UI/" + name + ".swift");
  const gear = "XenonTests/EdgeToolbarHostedTests/testProfileGearOpensProfileSettingsAndRemovalUsesTheForm";
  const manage = "XenonTests/ProfileHostedTests/testManageProfilesFromSettings";
  for (const path of paths) {
    const { pad } = plan([path]);
    assert.ok(pad.includes(gear), path);
    if (!path.endsWith("/BrowserChrome.swift")) assert.ok(pad.includes(manage), path);
  }
  assert.equal(plan(paths).pad.filter(id => id === gear).length, 1);
  const returning = "XenonUITests/EdgeToolbarUITests/testReturningToLoadedProfileShowsTheDocumentEvenAfterReload";
  for (const owner of ["XenonApp", "Browser/BrowserProfiles", "Browser/BrowserWebView"]) {
    const { pad, handset } = plan(["XenonApp/" + owner + ".swift"]);
    assert.ok(pad.includes(returning), owner);
    assert.ok(!handset.includes(returning), owner + " on iPhone");
  }
});

test("mixed package and app tests also run the hosted suite on a test-only change", () => {
  for (const suite of ["AddressResolutionTests", "FeedbackTests", "PageToolsTests", "AcknowledgementsTests"]) {
    assert.deepEqual(plan(["Core/Tests/XenonCoreTests/" + suite + ".swift"]),
      { native: true, pad: ["XenonTests/" + suite], handset: [], duo: [], swift: true }, suite);
  }
  assert.deepEqual(plan(["Core/Tests/XenonCoreTests/CertificateSummaryTests.swift"]),
    { native: true, pad: [], handset: [], duo: [], swift: true });
  const path = "Core/Tests/XenonCoreTests/SiteIconsTests.swift";
  const before = `struct SiteIconsTests {}
final class SiteIconLifecycleTests: XCTestCase {
    func testPhoto() { pick() }
    func testWarm() { warm() }
}`;
  const changed = changedMethods("SiteIconsTests", before, before.replace("pick()", "replace()"));
  assert.deepEqual(plan([path], new Map([[path, changed]])).pad, ["XenonTests/SiteIconLifecycleTests/testPhoto"]);
});

test("the notes each build bundles run the tests that read them, and the coverage reader is only built", () => {
  for (const path of ["scripts/release-notes.mjs", "scripts/lib/cli.mjs"]) {
    assert.deepEqual(plan([path]).pad, [
      "XenonTests/FeedbackTests/testReadingUpdatesArchivesOnlyTheInstalledFixAcrossRestart",
      "XenonTests/FeedbackTests/testInstalledFixMatchesEachDeviceOnceAcrossReceiptsAndOfflineRestart",
      "XenonTests/FeedbackTests/testReportStillInProgressOffersNoInstalledFix",
      "XenonTests/FeedbackTests/testInstalledFixWithoutANoteArchivesItsReportWithNoEntryToOpen",
      "XenonTests/FeedbackTests/testInstalledFixesForSeveralReportsNameEachNote",
      "XenonTests/FeedbackHostedTests/testInstalledFixNoticeOpensTheChangeWithoutAlerts",
    ], path);
  }
  assert.deepEqual(plan(["ui-test-coverage.mjs", "xenon-tests.mjs", "test-selection.mjs", "test-ownership.json", "sim-runner.mjs", "xcresult-health.mjs"]
    .map(name => "scripts/" + name)), { native: false, pad: [], handset: [], duo: [] });
});

test("the responsiveness checker adds no simulator selectors to a storage change", () => {
  const paths = ["Core/Tests/XenonCoreTests/SessionLaunchTests.swift", "XenonApp/Browser/BrowserStore.swift"];
  assert.deepEqual(plan([...paths, "scripts/check-responsiveness.mjs"]), plan(paths));
  const checks = ["scripts/check-responsiveness.mjs", "scripts/third-party.test.mjs"];
  assert.deepEqual(plan(checks), { native: false, pad: [], handset: [], duo: [], checks });
  assert.deepEqual(plan([...paths, ...checks]), { ...plan(paths), checks: ["scripts/third-party.test.mjs"] });
});

test("local affected checks keep changed scripts and drop deleted ones", t => {
  const repo = makeTempRepo(t), cwd = simulatorFixture(t, repo);
  const cli = queueRunner(cwd, "", gitEnv);
  const deleted = "scripts/feature-products.test.mjs";
  const kept = "scripts/third-party.test.mjs";
  repo.commit("base", { [deleted]: "", [kept]: "" });
  repo.git("branch", "origin/main");
  rmSync(join(cwd, deleted));
  writeFileSync(join(cwd, kept), "console.log('bundle checked')");
  const preview = cli("", "affected", "--dry-run");
  assert.doesNotMatch(preview, /feature-products/);
  assert.match(preview, /third-party\.test\.mjs/);
  assert.match(preview, /0 expanded methods/);
});

test("CI skips the package and icon checks only when a readable base shows neither input changed", t => {
  const cwd = simulatorFixture(t);
  const cli = (...args) => execFileSync(process.execPath,
    [join(import.meta.dirname, "xenon-tests.mjs"), "changed-inputs", ...args],
    { cwd, encoding: "utf8", stdio: "pipe", env: { ...standInEnv(cwd) } }).trim();
  assert.equal(cli(), "package=true\nbundle=true");
  assert.equal(cli("base"), "package=false\nbundle=false");
  writeFileSync(join(cwd, "git"), '#!/bin/sh\nexit 128\n');
  assert.equal(cli("missing"), "package=true\nbundle=true");
  writeFileSync(join(cwd, "git"), '#!/bin/sh\nprintf "Package.resolved\\\\0"\n');
  assert.equal(cli("base"), "package=true\nbundle=false");
  writeFileSync(join(cwd, "git"), '#!/bin/sh\nprintf "Core/Sources/Features/READER/Resources/Reader.txt\\\\0"\n');
  assert.equal(cli("base"), "package=true\nbundle=true");
  writeFileSync(join(cwd, "git"), '#!/bin/sh\nprintf "XenonApp/Resources/GoldIcon.icon/icon.json\\0"\n');
  assert.equal(cli("base"), "package=false\nbundle=true");
  for (const path of ["Config/Dev.xcconfig", "Config/Features.json", "scripts/feature-products.test.mjs",
    "scripts/lib/features.mjs", "scripts/lib/retire.mjs", "scripts/lib/cli.mjs", "scripts/pinned-releases.cjs"]) {
    writeFileSync(join(cwd, "git"), `#!/bin/sh\nprintf "${path}\\0"\n`);
    assert.equal(cli("base"), "package=false\nbundle=true", path);
  }
});

test("a widely used UI helper samples two classes without dropping directly edited cases", () => {
  const before = "class BrowserUITests {\n    func menu() { tap() }\n}";
  const files = ["Address", "Library", "Settings", "Viewport"].map(name => [name + "UITests.swift",
    `final class ${name}UITests: BrowserUITests {\n` +
    Array.from({ length: 10 }, (_, i) => `    func testMenu${i}() { menu() }`).join("\n") + "\n}"]);
  const shared = "UITests/BrowserUITests.swift", direct = "UITests/SettingsUITests.swift";
  const sampled = changedMethods("BrowserUITests", before, before.replace("tap()", "press()"), files);
  const selected = plan([shared, direct], new Map([[shared, sampled], [direct, ["XenonUITests/SettingsUITests/testMenu9"]]]));
  assert.equal(selected.pad.length, 3);
  assert.ok(selected.pad.includes("XenonUITests/SettingsUITests/testMenu9"));
  assert.ok(selected.pad.some(id => id.startsWith("XenonUITests/AddressUITests/")));
});

test("test:phone runs only named missing methods on the phone", t => {
  const cwd = simulatorFixture(t);
  const method = "XenonUITests/XenonUITests/testReturnOpensTheCompletedLocalService";
  const run = id => execFileSync(process.execPath, [join(import.meta.dirname, "xenon-tests.mjs"), "phone", id],
    { cwd, stdio: "pipe", env: { ...standInEnv(cwd), XENON_IPHONE: "phone" } });
  assert.throws(() => run("bad"), /Specify XenonTests/);
  run(method);
  assert.match(readFileSync(join(cwd, "actions"), "utf8"), /test-without-building platform=iOS Simulator,id=phone$/m);
  assert.equal(readFileSync(join(cwd, "selectors"), "utf8").trim(), "-only-testing:" + method);
});

test("a method-only edit selects its journey but a shared setup edit expands the class", () => {
  const source = `class FormsUITests: BrowserUITests {
    let name = "Name"
    func testOpen() {
        open()
    }
    func testEdit() {
        edit()
    }
}`;
  const edit = source.replace("edit()", "editTwice()");
  assert.deepEqual(changedMethods("FormsUITests", source, edit), ["XenonUITests/FormsUITests/testEdit"]);
  assert.equal(changedMethods("FormsUITests", source, edit.replace("Name", "Address")), undefined);
});

test("a journey for the Duo cover runs only on the Duo, and one that folds it runs there too, helpers included", () => {
  const source = `class FormsUITests: BrowserUITests {
    func testOpen() {
        fill()
    }
    func testCover() throws {
        try launchOnTheCover()
        fill()
    }
    func testRotate() {
        unfold()
    }
    private func launchOnTheCover() throws {
        open()
        try requireDuoCover()
    }
    private func unfold() {
        simulatorHinge()?.open()
    }
    private func fill() {
        type()
    }
}`;
  // The skip and the hinge live in the shared class, whose tearDown closes every Duo again.
  const shared = `class BrowserUITests: XCTestCase {
    override func tearDown() {
        simulatorHinge()?.close()
    }
    func simulatorHinge() -> NSObject? {
        nil
    }
    func requireDuoCover() throws {
        try XCTSkipUnless(size == [466, 678], "Requires the Duo cover display")
    }
}`;
  const files = [["BrowserUITests.swift", shared], ["FormsUITests.swift", source]];
  const id = name => "XenonUITests/FormsUITests/" + name;
  const run = after => withDuo({ pad: changedMethods("FormsUITests", source, after), handset: [] }, files);
  assert.deepEqual(run(source.replace("type()", "paste()")), { pad: [id("testOpen")], handset: [], duo: [id("testCover")] });
  assert.deepEqual(run(source.replace("open()", "show()")), { pad: [], handset: [], duo: [id("testCover")] });
  assert.deepEqual(run(source.replace("?.open()", "?.close()")), { pad: [id("testRotate")], handset: [], duo: [id("testRotate")] });
  // A whole class still runs on the iPad, where its Duo test skips. Other tests bring no Duo.
  assert.deepEqual(withDuo({ pad: ["XenonUITests/FormsUITests"], handset: [] }, files),
    { pad: ["XenonUITests/FormsUITests"], handset: [], duo: [id("testCover"), id("testRotate")] });
  assert.deepEqual(withDuo({ pad: [id("testOpen"), "XenonTests"], handset: [] }, files).duo, []);
  // A class that folds in its own setUp needs the Duo for every test.
  const always = source.replace("    func testOpen", "    override func setUp() {\n        simulatorHinge()?.open()\n    }\n    func testOpen");
  assert.deepEqual(withDuo({ pad: [id("testOpen")], handset: [] }, [files[0], ["FormsUITests.swift", always]]).duo, [id("testOpen")]);
});

test("a direct caller cannot mask other helper calls inside Swift string interpolation", () => {
  const source = String.raw`class FormsUITests: BrowserUITests {
    private func helper() -> String { "before" }
    func testDirect() { print(helper()) }
    func testRaw() { print(#"\#(helper())"#) }
    func testNested() { print("\("x" + helper())") }
    func testLiteral() { print("helper()") }
}`;
  assert.deepEqual(changedMethods("FormsUITests", source, source.replace("before", "after")), [
    "XenonUITests/FormsUITests/testDirect",
    "XenonUITests/FormsUITests/testRaw",
    "XenonUITests/FormsUITests/testNested",
  ]);
});

test("moving a switch helper selects direct and indirect callers across suites, including unchanged tests", () => {
  const shared = "UITests/BrowserUITests.swift";
  const settings = "UITests/SettingsUITests.swift";
  const base = `extension XCUIElement {
}
class BrowserUITests: XCTestCase {
    override func setUp() {
        launchApp()
    }
}`;
  const added = base.replace("extension XCUIElement {", `extension XCUIElement {
    func flipSwitch(file: StaticString = #filePath,
                    line: UInt = #line) {
        tap()
    }`);
  const settingsSource = action => `final class SettingsUITests: BrowserUITests {
    func testChoice() { ${action} }
    func testUnrelated() { openSettings() }
}`;
  const old = settingsSource("changeChoice()").replace("    func testChoice",
    "    private func changeChoice() { choice.tap() }\n    func testChoice");
  const current = settingsSource("choice.flipSwitch()");
  const other = `final class ViewportUITests: BrowserUITests {
    @MainActor func testLowWebFieldBottomShown() {
        configureField()
    }
    private func configureField() { button.flipSwitch() }
    func testOther() {
        // No flipSwitch() here.
        print("flipSwitch")
        button.flipSwitchLater()
    }
}`;
  const files = [["ViewportUITests.swift", other], ["SettingsUITests.swift", current]];
  const users = changedMethods("BrowserUITests", base, added, files);
  const direct = "XenonUITests/SettingsUITests/testChoice";
  assert.deepEqual(plan([shared, settings], new Map([
    [shared, users], [settings, changedMethods("SettingsUITests", old, current)],
  ])), { native: true, pad: [direct], handset: [phoneKeyboard], duo: [] });
  const edited = added.replace("tap()", "press()");
  assert.deepEqual(plan([shared], new Map([[shared, changedMethods("BrowserUITests", added, edited, files)]])),
    { native: true, pad: [direct], handset: [phoneKeyboard], duo: [] });
  assert.equal(changedMethods("BrowserUITests", base, added.replace("launchApp()", "choice.flipSwitch()"), files), undefined);
  const setup = added.replace("launchApp()", "choice.flipSwitch()");
  assert.equal(changedMethods("BrowserUITests", setup, setup.replace("tap()", "press()"), files), undefined);
});

for (const total of [3, 5]) test(`${total} regression shards partition every iPad class and preserve the phone selection`, () => {
  const files = readdirSync("UITests", { recursive: true }).filter(file => file.endsWith(".swift")).sort()
    .map(file => [file, readFileSync(join("UITests", file), "utf8")]);
  const shards = regressionShards(files, total);
  assert.equal(shards.length, total);
  const batches = shards.map(shard => shard.pad.filter(id => id.startsWith("XenonUITests/")));
  assert.ok(shards.find(s => s.pad.includes("XenonTests")).pad.includes("XenonUITests/AddressUITests"));
  assert.equal(batches.filter(batch => batch.length).length, total === 5 ? 4 : 3);
  if (total === 5) assert.deepEqual(shards.at(-1).pad, [], "The phone runs independently of iPad work");
  const suites = batches.flat().sort();
  assert.deepEqual(suites, files.filter(([file]) => file !== "BrowserUITests.swift")
    .map(([file]) => "XenonUITests/" + file.replace(/\.swift$/, "")).sort());
  assert.equal(shards.flatMap(s => s.pad).filter(id => id === "XenonTests").length, 1);
  // Full regression has a fixed iPhone selection independent of the queue.
  const expectedPhone = [
    ...sessionSuites,
    "XenonUITests/XenonUITests/testTabsCanCloseAPageWhileItsRendererIsWaiting",
    "XenonTests/BrowserFlowHostedTests/testTypingAnAddressSuggestsASiteToOpen",
    "XenonUITests/XenonUITests/testReturnOpensTheCompletedLocalService",
    "XenonUITests/ViewportUITests/testLowWebFieldBottomHidden",
    "XenonUITests/ViewportUITests/testLowWebFieldBottomShown",
    "XenonUITests/ViewportUITests/testFieldInAScrollerThatShrinksForTheKeyboard",
    "XenonUITests/ViewportUITests/testFieldInAScrollerThatMeasuresTheKeyboard",
  ];
  assert.deepEqual(shards.at(-1).handset, expectedPhone);
  assert.deepEqual(shards.flatMap(s => s.handset), expectedPhone);
  // Every test whose own body names the skip, the helper around it or the hinge must be among them.
  const direct = files.filter(([file]) => file !== "BrowserUITests.swift").flatMap(([file, source]) =>
    [...source.matchAll(/^    (?:@MainActor )?func (test\w+)\([\s\S]*?^    \}$/gm)]
      .filter(([body]) => /requireDuoCover|simulatorHinge/.test(body)).map(([, name]) => `XenonUITests/${file.slice(0, -6)}/${name}`));
  assert.ok(direct.length);
  for (const id of direct) assert.ok(shards.at(-1).duo.includes(id), id);
  assert.deepEqual(shards.slice(0, -1).flatMap(s => s.duo), [], "One Mac boots a Duo");
  const fallback = regressionShards([...files, ["Extra.swift", "class Other: XCTestCase {}"]], total);
  assert.deepEqual(fallback.flatMap(s => s.pad).sort(), ["XenonTests", "XenonUITests"]);
  assert.deepEqual(fallback.flatMap(s => s.handset), expectedPhone);
  assert.deepEqual(fallback.at(-1).duo, shards.at(-1).duo);
});

test("the release split reduces the longest first pass from GetMac run 50067331497", () => {
  // Replay that run's class sizes and first attempts, independent of subsequent test additions.
  const measured = {
    Address: [8, 375], EdgeToolbar: [18, 534], Library: [6, 353], PageTools: [8, 261],
    Settings: [23, 1131], StartPage: [7, 515], TabOverview: [13, 306], Viewport: [9, 303], Xenon: [9, 192],
  };
  const files = Object.entries(measured).map(([name, [count]]) => [
    name + "UITests.swift", "class " + name + "UITests: BrowserUITests {" +
      Array.from({ length: count }, (_, i) => "func test" + i + "() {}").join("\n") + "}",
  ]);
  const fixed = [435, 168, 300]; // App-hosted iPad tests, Swift package checks, phone invocation.
  const costs = regressionShards(files, 3).map(({ pad }, i) => pad.reduce((seconds, id) =>
    seconds + (id === "XenonTests" ? 0 : measured[id.split("/")[1].replace(/UITests$/, "")][1]), fixed[i]));
  const previous = 168 + 1131 + 515 + 303; // Package checks, Settings, Start Page and Viewport.
  assert.ok(Math.max(...costs) < previous, costs.join(", "));
});

// Each of these fails once before any test runs, then the shard relaunches and recovers.
const startupOutcomes = ["startup", "unsymbolicated", "timeout", "signal", "initialize", "launcher", "channel"];
test("a wait for animations that never end is named apart from the launch and a slow interaction", () => {
  const step = (startTime, title, ...childActivities) => ({ startTime, title, childActivities });
  const idle = (start, ...missed) => step(start, "Wait for dev.kil.xenon to idle",
    ...missed.map(end => step(end, "App animations complete notification not received, will attempt to continue.")));
  const open = (start, ...missed) => step(start, "Open dev.kil.xenon", step(start, "Launch dev.kil.xenon", idle(start + 1, ...missed)));
  const stages = (...activities) => stageSeconds({ testRuns: [{ activities }] });
  assert.deepEqual(stages(step(0, "Set Up"), open(1), step(10, "Tap Button", idle(11))), { launch: 9, idle: 0 });
  assert.deepEqual(stages(step(0, "Set Up"), open(1), step(10, "Tap Button", idle(11)), step(75, "Find Button")), { launch: 9, idle: 0 });
  // The turn before the launch, as in run 52143084360, and a tap that found the app still moving.
  assert.deepEqual(stages(step(0, "Set Up", step(0, "Setting device orientation to Portrait", idle(1, 61))), open(62), step(70, "Tap Button")),
    { launch: 8, idle: 60 });
  assert.deepEqual(stages(step(0, "Set Up"), open(1), step(10, "Tap Button", idle(11, 71)), step(72, "Find Button")), { launch: 9, idle: 60 });
  // The launch already holds this wait.
  assert.deepEqual(stages(step(0, "Set Up"), open(1, 62), step(70, "Tap Button")), { launch: 69, idle: 0 });
});

for (const outcome of ["recovered", "persistent", "infrastructure", ...startupOutcomes, "stalled", "partial", "unrelated", "skipped", "hung", "silent", "wedged", "still wedged", "wedged and incomplete"]) {
  test("hosted regression retries only failing methods on the same device: " + outcome, t => {
    const cwd = mkdtempSync(join(tmpdir(), "xenon-retry-"));
    t.after(() => rmSync(cwd, { recursive: true, force: true }));
    mkdirSync(join(cwd, "UITests"));
    writeFileSync(join(cwd, "UITests/Extra.swift"), "class Other: XCTestCase {}");
    mkdirSync(join(cwd, "Build/Products"), { recursive: true });
    const product = join(cwd, "Build/Products/Fixture.xctestrun");
    writeFileSync(product, "");
    const command = (name, body) => writeFileSync(join(cwd, name), `#!${process.execPath}\n${body}`, { mode: 0o755 });
    command("git", 'console.log("fixture")');
    command("xcodebuild", `
      const fs = require("node:fs");
      const args = process.argv.slice(2);
      const bundle = args[args.indexOf("-resultBundlePath") + 1];
      fs.appendFileSync("cold", process.env.TEST_RUNNER_XENON_COLD === "1" ? "1" : "0");
      fs.appendFileSync("calls", JSON.stringify(args) + "\\n");
      fs.mkdirSync(bundle);
      const launch = fs.readFileSync("calls", "utf8").trim().split("\\n").length;
      // It prints once more, sees the runner start its wait again, then hangs without ever writing a report.
      if (process.env.OUTCOME === "silent" || process.env.OUTCOME === "hung" && launch === 2) {
        const waits = () => fs.existsSync("waits") ? fs.statSync("waits").size : 0;
        const before = waits();
        console.log("last progress");
        // Once: a second write could outlast this process and end the next attempt's wait.
        const poll = setInterval(() => {
          if (waits() === before) return;
          clearInterval(poll);
          fs.writeFileSync("hung", "");
        }, 20);
        setTimeout(() => process.exit(70), 10_000);
        return;
      }
      const attempt = ${JSON.stringify(startupOutcomes)}.includes(process.env.OUTCOME) ? launch - 1 : launch;
      // SpringBoard stays hung until the simulator restarts, and the tests then fail in it.
      const wedged = process.env.OUTCOME === "still wedged" || process.env.OUTCOME.startsWith("wedged") && !fs.existsSync("restarts");
      const failing = attempt < 3 || process.env.OUTCOME === "persistent" || wedged;
      const methods = attempt === 1 ? ["ok", "slow", "untimed", "one", "two"] : process.env.OUTCOME === "wedged and incomplete" ? ["one"]
        : attempt === 2 || process.env.OUTCOME === "hung" ? ["one", "two"] : ["two"];
      let testNodes = methods.map(name => {
        const failed = name === "two" && failing || name === "one" && attempt === 1;
        return {
          nodeType: "Test Case", result: failed ? "Failed"
            // A method that failed before reaching its device check skips on its retry.
            : name === "two" && process.env.OUTCOME === "skipped" ? "Skipped" : "Passed",
          durationInSeconds: ["ok", "slow", "untimed"].includes(name) ? 45 : 1,
          nodeIdentifierURL: "test://com.apple.xcode/Xenon/XenonUITests/Forms/" + name,
          children: failed ? [{ nodeType: "Failure Message", name: name === "one"
            ? "Application 'dev.kil.xenon' does not have a process ID" : "Xenon did not allow the navigation." }] : [],
        };
      });
      if (!attempt || ["stalled", "partial", "unrelated"].includes(process.env.OUTCOME)) {
        if (process.env.OUTCOME !== "partial") testNodes = [];
        const message = process.env.OUTCOME === "unsymbolicated"
          ? "The test runner crashed while preparing to run tests: XenonUITests-Runner"
          : process.env.OUTCOME === "timeout" ? "The test runner timed out while preparing to run tests."
          : process.env.OUTCOME === "signal" ? "Test crashed with signal abrt while preparing to run tests."
          : process.env.OUTCOME === "initialize"
            ? "The test runner failed to initialize for UI testing. (Underlying Error: Timed out waiting for AX loaded notification)"
          : process.env.OUTCOME === "launcher"
            ? "Failed to install or launch the test runner. (Underlying Error: The operation couldn’t be completed. (Mach error -308 - (ipc/mig) server died))"
          : process.env.OUTCOME === "channel"
            ? "Failed to establish communication with the test runner. (Underlying Error: Channel disconnected)"
          : process.env.OUTCOME === "unrelated" ? "Test crashed with signal abrt."
          : "The test runner crashed while preparing to run tests: XenonUITests-Runner at -[XCTWaiter(StallHandling) handleStalledWait:]";
        const systemFailure = { nodeType: "Test Suite", name: "System Failures", children: [{
          nodeType: "Test Case", result: "Failed", name: "XenonUITests-Runner (123) encountered an error",
          children: [{ nodeType: "Failure Message", name: message }],
        }] };
        testNodes.push(["unsymbolicated", "timeout", "signal", "initialize", "launcher", "channel", "unrelated"].includes(process.env.OUTCOME)
          ? { nodeType: "Test Plan", name: "Xenon", children: [{ nodeType: "UI test bundle", name: "XenonUITests", children: [systemFailure] }] }
          : systemFailure);
      }
      const report = () => fs.writeFileSync(bundle + "/report",
        JSON.stringify({ devices: [{ deviceId: "leased", modelName: "iPad", osVersion: "27.2" }], testNodes }));
      const missed = app => console.log("    t =     9.60s     Wait for " + app + " to idle\\nAn app logs between them\\n"
        + "    t =    69.67s App animations complete notification not received, will attempt to continue.");
      // Xenon's own waits, or a single one on SpringBoard, end no run.
      for (const app of ["com.apple.springboard", "dev.kil.xenon", "dev.kil.xenon"]) missed(app);
      if (wedged) {
        // xcodebuild saves the results so far when it is interrupted, and otherwise runs on to the end.
        const end = status => { report(); process.exit(status); };
        process.on("SIGINT", () => end(75));
        setTimeout(() => end(65), 10_000);
        return missed("com.apple.springboard");
      }
      report();
      process.exitCode = process.env.OUTCOME === "infrastructure" ? 70 : failing && process.env.OUTCOME !== "wedged and incomplete" ? 65 : 0;
    `);
    // XCTest's launch takes 20 s of "ok" and 10 s of "slow", from opening the app to the test's first step. The log of
    // "untimed" has no step times.
    command("xcrun", `
      const args = process.argv.slice(2), fs = require("node:fs");
      if (args[0] === "simctl") {
        // The warm-up finds no simulator to boot.
        if (!fs.existsSync("calls")) process.exit(1);
        if (args[1] !== "list") return fs.appendFileSync("restarts", args.slice(1).join(" ") + "\\n");
        console.log(JSON.stringify({ devices: { "com.apple.CoreSimulator.SimRuntime.iOS-27-2":
          [{ name: "iPad Pro 11-inch (M5)", udid: "leased" }] } }));
      } else if (args.includes("activities")) {
        const launch = args.at(-1) === "Forms/ok()" ? 20 : args.at(-1) === "Forms/untimed()" ? undefined : 10;
        const missed = { title: "Wait for dev.kil.xenon to idle", startTime: 70, childActivities: [
          { title: "App animations complete notification not received, will attempt to continue.", startTime: 100 }] };
        console.log(JSON.stringify({ testRuns: [{ activities: [
          { title: "Set Up", startTime: 70, childActivities: args.at(-1) === "Forms/slow()" ? [missed] : [] },
          { title: "Open dev.kil.xenon", startTime: 100.5 }, { title: "Tap Button", startTime: launch && 100.5 + launch }] }] }));
      } else {
        console.log(fs.readFileSync(args.at(-1) + "/report", "utf8"));
      }
    `);
    // The 180 s of silence end once the stand-in has hung, so real time decides nothing.
    writeFileSync(join(cwd, "clock.cjs"), `
      const fs = require("node:fs"), wait = setTimeout;
      globalThis.setTimeout = (done, ms, ...rest) => {
        if (ms !== 180_000) return wait(done, ms, ...rest);
        fs.appendFileSync("waits", ".");
        const poll = setInterval(() => {
          if (!fs.existsSync("hung")) return;
          clearInterval(poll);
          fs.rmSync("hung");
          done();
        }, 20);
        return poll;
      };
    `);
    const run = () => execFileSync(process.execPath, [join(import.meta.dirname, "xenon-tests.mjs"), "ci-shard", "2", "3", cwd],
      { cwd, stdio: "pipe", env: { ...standInEnv(cwd), XENON_IPAD: "", OUTCOME: outcome,
        TEST_RUNNER_XENON_COLD: undefined, RECORD_COVERAGE: undefined,
        NODE_OPTIONS: "--require " + join(cwd, "clock.cjs"),
        GITHUB_STEP_SUMMARY: join(cwd, "summary") } });
    const recovered = ["recovered", "wedged", ...startupOutcomes].includes(outcome);
    if (recovered || outcome === "skipped") run();
    else if (outcome === "hung") assert.match(run().toString(), /^last progress$/m);
    else if (outcome === "silent") assert.throws(run, /xcodebuild printed nothing for 180 s/);
    else if (outcome === "still wedged") assert.throws(run, /Error: SpringBoard's animations stopped ending on id=leased/);
    else if (outcome === "wedged and incomplete") assert.throws(run, /No test executed for XenonUITests\/Forms\/two/);
    else if (outcome === "stalled" || outcome === "partial") assert.throws(run, /handleStalledWait/);
    else if (outcome === "unrelated") assert.throws(run, /signal abrt\./);
    else assert.throws(run, /Check .*tests\.xcresult/);
    const calls = readFileSync(join(cwd, "calls"), "utf8").trim().split("\n").map(line => JSON.parse(line));
    if (outcome === "recovered") assert.equal(readFileSync(join(cwd, "cold"), "utf8"), "011",
      "Both failed-method batches must run cold");
    const expected = [["XenonUITests"], ["XenonUITests/Forms/one", "XenonUITests/Forms/two"], ["XenonUITests/Forms/two"]];
    if ([...startupOutcomes, "stalled"].includes(outcome)) expected.unshift(expected[0]);
    if (outcome === "stalled") expected.length = 2;
    // A silent attempt spends one of the two retries on the same methods.
    if (outcome === "hung") expected[2] = expected[1];
    if (outcome === "silent" || outcome === "still wedged") expected.fill(expected[0]);
    if (outcome.startsWith("wedged")) expected[1] = expected[0];
    if (outcome === "wedged and incomplete") expected.length = 2;
    if (["infrastructure", "partial", "unrelated"].includes(outcome)) expected.length = 1;
    assert.deepEqual(calls.map(args => args.filter(arg => arg.startsWith("-only-testing:")).map(arg => arg.slice(14))), expected);
    // Only the tests that passed before SpringBoard hung are left out, not the ones it failed.
    const passed = ["ok", "slow", "untimed"], skips = { wedged: [[], passed, []], "wedged and incomplete": [[], passed], "still wedged": [[], passed, [...passed, "one"]] };
    assert.deepEqual(calls.map(args => args.filter(arg => arg.startsWith("-skip-testing:")).map(arg => arg.split("/").at(-1))),
      skips[outcome] ?? expected.map(() => []));
    for (const args of calls) {
      assert.equal(args[args.indexOf("-xctestrun") + 1], product);
      assert.match(args.join(" "),
        /-test-timeouts-enabled YES -default-test-execution-time-allowance 90 -maximum-test-execution-time-allowance 180 /);
      if (args !== calls[0]) assert.equal(args[args.indexOf("-destination") + 1], "platform=iOS Simulator,id=leased");
    }
    const restarts = join(cwd, "restarts");
    assert.equal(existsSync(restarts) ? readFileSync(restarts, "utf8") : "",
      "shutdown leased\nbootstatus leased -b\n".repeat({ hung: 1, silent: 2, wedged: 1, "wedged and incomplete": 1, "still wedged": 2 }[outcome] ?? 0));
    const { complete, findings } = JSON.parse(readFileSync(join(cwd, ".build/test-health.json"), "utf8"));
    // A release trusts only the failure list of a shard that ran everything it was given.
    assert.equal(complete, !["stalled", "partial", "unrelated", "silent", "still wedged"].includes(outcome));
    if (!complete) return;
    const entry = name => findings.find(row => row.id === "XenonUITests/Forms/" + name);
    // The budget measures the test's own stages. XCTest's launch is as long for the system Settings app (XEN-337).
    assert.equal(entry("ok"), undefined);
    assert.equal(entry("slow").slow, true);
    assert.equal(entry("slow").flaky, false);
    assert.equal(entry("slow").attempts[0].launch, 10);
    // Without that wait the test took 5 s. It stays slow, with the wait named.
    assert.equal(entry("slow").attempts[0].idle, 30);
    // An unreadable launch counts the whole duration against the budget.
    assert.equal(entry("untimed").slow, true);
    assert.equal(entry("two").flaky, recovered || outcome === "hung");
    assert.deepEqual(entry("two").attempts.map(a => a.result),
      ["infrastructure", "wedged and incomplete"].includes(outcome) ? ["Failed"] : outcome === "hung" ? ["Failed", "Passed"]
        : ["Failed", "Failed", recovered ? "Passed" : outcome === "skipped" ? "Skipped" : "Failed"]);
    // XCTest's own launch failed before any app or test stage ran (XEN-319). An app failure keeps no stage.
    assert.equal(entry("one").attempts[0].stage, "XCTest launch");
    assert.ok([...entry("one").attempts.slice(1), ...entry("two").attempts].every(a => a.stage === undefined));
    const summary = readFileSync(join(cwd, "summary"), "utf8");
    assert.match(summary, /XenonUITests\/Forms\/two/);
    assert.match(summary, /Forms\/one .*` Failed 1\.0s in XCTest launch/);
    assert.match(summary, /Forms\/slow .*` Passed 45\.0s with 10\.0s XCTest launch with 30\.0s waiting for animations that never ended/);
  });
}

test("a recording shard maps each UI test to the app lines all its launches ran and survives a broken profile", t => {
  const cwd = mkdtempSync(join(tmpdir(), "xenon-coverage-"));
  t.after(() => rmSync(cwd, { recursive: true, force: true }));
  mkdirSync(join(cwd, "UITests"));
  writeFileSync(join(cwd, "UITests/Extra.swift"), "class Other: XCTestCase {}");
  mkdirSync(join(cwd, "Build/Products"), { recursive: true });
  writeFileSync(join(cwd, "Build/Products/Fixture.xctestrun"), "");
  const command = (name, body) => writeFileSync(join(cwd, name), `#!${process.execPath}\n${body}`, { mode: 0o755 });
  command("git", 'console.log("fixture")');
  // testPair launches the app twice. Its second launch reaches a screen the first did not.
  command("xcodebuild", `
    const fs = require("node:fs");
    const profiles = process.env.TEST_RUNNER_XENON_COVERAGE;
    fs.writeFileSync("cold", process.env.TEST_RUNNER_XENON_COLD ?? "");
    fs.mkdirSync(process.argv[process.argv.indexOf("-resultBundlePath") + 1]);
    for (const name of ["testPair.1.app", "testPair.2.app", "testBroken.3.app"]) {
      if (profiles) fs.writeFileSync(profiles + "/FormsUITests." + name + ".profraw", name);
    }
  `);
  command("xcrun", `
    const fs = require("node:fs");
    const args = process.argv.slice(2);
    if (args[0] === "llvm-profdata") {
      if (args.some(arg => arg.includes("testBroken"))) { console.error("malformed profile"); process.exit(1); }
      fs.writeFileSync(args.at(-1), String(args.filter(arg => arg.endsWith(".profraw")).length));
    } else if (args[0] === "llvm-cov") {
      const second = fs.readFileSync(args.find(arg => arg.startsWith("-instr-profile=")).slice(15), "utf8") === "2" ? 1 : 0;
      const file = (path, ...lines) => ["SF:/private/tmp/xenon-ci/src/" + path, ...lines.map(line => "DA:" + line), "end_of_record"];
      console.log([...file("XenonApp/UI/Forms.swift", "3,1", "4,2", "7,1", "8,0", "9,1", "20," + second),
        ...file("Core/Sources/XenonCore/Forms.swift", "1,0", "2,1"), ...file(".build/Package/Library.swift", "1,1")].join("\\n"));
    } else {
      console.log(JSON.stringify({ devices: [{ deviceId: "leased", modelName: "iPad", osVersion: "27.2" }],
        testNodes: ["testPair", "testBroken"].map(name => ({ nodeType: "Test Case", result: "Passed", durationInSeconds: 1,
          nodeIdentifierURL: "test://com.apple.xcode/Xenon/XenonUITests/FormsUITests/" + name })) }));
    }
  `);
  const shard = record => spawnSync(process.execPath, [join(import.meta.dirname, "xenon-tests.mjs"), "ci-shard", "2", "3", cwd],
    { cwd, encoding: "utf8", env: { ...standInEnv(cwd), XENON_IPAD: "",
      GITHUB_STEP_SUMMARY: "", XENON_BUILD_ROOT: "/private/tmp/xenon-ci/src", RECORD_COVERAGE: record } });
  const output = join(cwd, ".build/ui-coverage.json");
  assert.equal(shard("false").status, 0);
  assert.equal(existsSync(output), false);
  const recorded = shard("true");
  assert.equal(recorded.status, 0, recorded.stderr);
  assert.equal(readFileSync(join(cwd, "cold"), "utf8"), "1", "Coverage requires a fresh app per method");
  // LLVM does not count lines 5 and 6, so no test claims them. Line 8 did not run.
  assert.deepEqual(JSON.parse(readFileSync(output, "utf8")), { commit: "fixture", shard: 2, devices: [{ modelName: "iPad",
    osVersion: "27.2", tests: { "XenonUITests/FormsUITests/testPair": { "XenonApp/UI/Forms.swift": [[3, 4], [7, 7], [9, 9], [20, 20]],
      "Core/Sources/XenonCore/Forms.swift": [[2, 2]] } } }] });
  assert.match(recorded.stderr, /::warning::No recorded app code for XenonUITests\/FormsUITests\/testBroken/);
});

test("a UI test is left out only when main's recording proves it ran none of the changed code", t => {
  const repo = makeTempRepo(t), { dir: cwd, git } = repo;
  const path = "XenonApp/UI/TabSearch.swift", uiTest = "UITests/TabOverviewUITests.swift";
  const source = ["func search() {", "    open()", "}", "var stored = 1", "var other = 2", "func practice() {", "    close()", "}", "// end"];
  const body = call => `final class TabOverviewUITests: BrowserUITests {
    func testTabSearchKeepsAMatchReadableAndTappableAboveTheKeyboard() { ${call}() }
}`;
  const commit = (lines, test = "old") => repo.commit("commit", { [path]: lines.join("\n"), [uiTest]: body(test) });
  writeFileSync(join(cwd, ".git/info/exclude"), "/*\n!/XenonApp\n!/UITests\n");
  const recorded = commit(source.with(6, "    shut()"));
  // Main has moved on since the recording: every line sits two lower and the practice call is new.
  const main = ["import SwiftUI", "", ...source];
  commit(main);
  git("update-ref", "refs/remotes/origin/main", "HEAD");
  const search = "XenonUITests/TabOverviewUITests/testTabSearchKeepsAMatchReadableAndTappableAboveTheKeyboard";
  const practice = "XenonUITests/SettingsUITests/testWalkthroughEssentialsKeepPracticeGesturesOnTheirPage";
  const smoke = "XenonUITests/TabOverviewUITests/testStackBrowsesSidewaysAndClosesTheCenteredTabUpward";
  const every = [search, smoke, practice];
  const map = { commit: recorded, shard: 1, devices: [{ modelName: "iPad Pro", tests: { [search]: { [path]: [[1, 3]] }, [practice]: { [path]: [[6, 8]] } } }] };
  const artifact = (id, name, run = {}) => ({ id, name, expired: false, created_at: "2026-12-22T00:00:00Z",
    workflow_run: { head_branch: "main", head_repository_id: 1, repository_id: 1, ...run } });
  // A fork's map and a pull request's are newer, and neither may be used.
  writeFileSync(join(cwd, "list.json"), JSON.stringify({ artifacts: [artifact(1, "xenon-coverage-1-attempt-1", { head_repository_id: 2 }),
    artifact(2, "xenon-coverage-1-attempt-1", { head_branch: "gh-readonly-queue/main/pr-1" }), artifact(3, "xenon-coverage-1-attempt-2")] }));
  writeFileSync(join(cwd, "gh"), `#!/bin/sh
    [ "$ONLINE" = yes ] || exit 1
    case "$2" in */artifacts/3/zip) cat map.zip ;; *artifacts\\?*) cat list.json ;; *) exit 1 ;; esac`, { mode: 0o755 });
  const record = value => {
    writeFileSync(join(cwd, "ui-coverage.json"), JSON.stringify(value));
    execFileSync("zip", ["-q", "map.zip", "ui-coverage.json"], { cwd });
    rmSync(join(cwd, ".coverage-cache"), { recursive: true, force: true });
  };
  let event = "";
  const run = (online, ...args) => execFileSync(process.execPath, [join(import.meta.dirname, "xenon-tests.mjs"), ...args],
    { cwd, encoding: "utf8", stdio: "pipe", env: { ...standInEnv(cwd), ONLINE: online, GITHUB_EVENT_NAME: event } });
  const selected = (lines, online = "yes") => {
    if (lines) writeFileSync(join(cwd, path), lines.join("\n"));
    else rmSync(join(cwd, path));
    const output = run(online, "affected", "--dry-run"), kept = output.slice(output.indexOf("Validation"));
    for (const id of every) assert.notEqual(kept.includes(id), output.slice(0, -kept.length).includes(id), output);
    if (kept.length < output.length) assert.ok(output.includes("main recorded them at " + recorded.slice(0, 8)), output);
    return every.filter(id => kept.includes(id));
  };
  const device = map.devices[0];
  record({ ...map, devices: [{ ...device, tests: { [search]: device.tests[search] } }] });
  assert.deepEqual(selected(main.with(3, "    show()"), "no"), every, "no recording");
  assert.deepEqual(selected(main.with(3, "    show()")), every, "no recording for the practice journey");
  record(map);
  assert.deepEqual(selected(main.with(3, "    show()")), [search, smoke]);
  assert.deepEqual(selected(main.with(3, "    show()"), "no"), [search, smoke], "the saved copy");
  assert.deepEqual(selected(main.toSpliced(8, 0, "    log()")), every, "beside a line that differs in the recorded commit");
  assert.deepEqual(selected(main.toSpliced(5, 0, "func added() {}")), [search, smoke], "beside one line that ran");
  assert.deepEqual(selected(main.toSpliced(6, 0, "var added = 3")), every, "between two lines no test ran");
  assert.deepEqual(selected(main.with(5, "var stored = 3").with(3, "    show()")), every, "a line no test ran");
  assert.deepEqual(selected(main.with(8, "    end()")), every, "a line that differs in the recorded commit");
  assert.deepEqual(selected(main.with(10, "// done")), [smoke], "a comment");
  assert.deepEqual(selected(), every, "a deleted file");
  writeFileSync(join(cwd, uiTest), body("edited"));
  assert.deepEqual(selected(main.with(7, "func practice(_ all: Bool) {")), every, "a test the change edits");
  record({ ...map, commit: "0".repeat(40) });
  assert.deepEqual(selected(main.with(7, "func practice(_ all: Bool) {")), every, "a recorded commit git cannot fetch");
  // The queue leaves out the same tests, for the pull request ahead in the queue too. A release keeps them all.
  record(map);
  const landed = git("rev-parse", "HEAD");
  commit(main.with(3, "    show()"));
  repo.commit("next in the queue", { "UITests/Notes.md": "" });
  writeFileSync(join(cwd, "xcrun"), "#!/bin/sh\nexit 1", { mode: 0o755 });
  event = "workflow_dispatch";
  assert.doesNotMatch(run("yes", "ci-warm", landed), /Left out/);
  event = "merge_group";
  assert.match(run("yes", "ci-warm", landed), /Left out 1 UI tests/);
  // A recording of an unfolded journey cannot prune its iPad run. An indirect edit never requests a Duo.
  for (const call of ["old", "simulatorHinge"]) {
    commit(main, call);
    commit(main.with(7, "func practice(_ all: Bool) {"), call);
    const output = run("yes", "selects-devices", "HEAD^1");
    assert.match(output, /^duo=false$/m);
    assert.equal(output.includes(search), call === "old", output);
  }
  // A fixture edit that cannot be narrowed warns loudly while keeping selects-devices stdout clean.
  writeFileSync(join(cwd, uiTest), body("old").replace("    func ", "    let shared = true\n    func "));
  const expanded = spawnSync(process.execPath, [join(import.meta.dirname, "xenon-tests.mjs"), "affected", "--dry-run"],
    { cwd, encoding: "utf8", env: { ...standInEnv(cwd), ONLINE: "no", GITHUB_ACTIONS: "true" } });
  assert.equal(expanded.status, 0, expanded.stderr);
  assert.match(expanded.stderr, /::warning::UITests\/TabOverviewUITests\.swift could not be narrowed to individual test methods and expanded to XenonUITests\/TabOverviewUITests/);
});

test("default validation reuses a clean success and invalidates it on changed inputs and failure", t => {
  const cwd = simulatorFixture(t);
  writeFileSync(join(cwd, "scripts/check-responsiveness.mjs"),
    'import {appendFileSync} from "node:fs"; appendFileSync("checked", process.env.HEAD_ID + "\\n");');
  const command = (name, source) => writeFileSync(join(cwd, name), "#!/bin/sh\nset -eu\n" + source, { mode: 0o755 });
  command("git", `case "$1" in
    merge-base) echo base ;;
    ls-tree) printf '100644 blob %s\\tPackage.swift\\0' "$INPUT"; printf '100644 blob %s\\tREADME.md\\0' "$HEAD_ID" ;;
    rev-parse) echo "$HEAD_ID" ;;
    diff) printf '%s\\0' "$CHANGE" ;;
    status) printf '%s' "$DIRTY"  ;;
  esac`);
  command("xcodebuild", 'test "$1" = -version; echo "$XCODE"');
  command("xcrun", 'if [ "$1" = --show-sdk-path ]; then echo sdk; else echo "$HEAD_ID" >> calls; test "$FAIL" = no; fi');
  const run = (overrides, mode = "affected") => execFileSync(process.execPath, [join(import.meta.dirname, "xenon-tests.mjs"), mode],
    { cwd, stdio: "pipe", env: { ...standInEnv(cwd),
      HEAD_ID: "first", INPUT: "pkg1", CHANGE: "Core/Sources/XenonCore/CertificateSummary.swift",
      DIRTY: "", XCODE: "one", SDKROOT: "", TEST_POOL_HOST: "local", FAIL: "no", ...overrides } });
  run();
  assert.match(run({ HEAD_ID: "docs" }).toString(), /Reusing verified validation from first for docs/);
  run({ HEAD_ID: "second", INPUT: "pkg2" });
  run({ XCODE: "two" });
  assert.throws(() => run({ HEAD_ID: "second", DIRTY: " M file", FAIL: "yes" }));
  run({ XCODE: "two" });
  run({ HEAD_ID: "checker", CHANGE: "scripts/check-responsiveness.mjs" });
  run({ HEAD_ID: "push" }, "prepush");
  assert.deepEqual(readFileSync(join(cwd, "calls"), "utf8").trim().split("\n"),
    ["first", "second", "first", "second", "first"]);
  assert.match(readFileSync(join(cwd, "checked"), "utf8"), /checker\npush\n$/);
});

// This machine's own tools, as an agent shell has them: on PATH, and put first by the file BASH_ENV names. These only
// write down that they ran.
function machineTools(t) {
  const dir = mkdtempSync(join(tmpdir(), "xenon-machine-")), calls = join(dir, "calls");
  const { PATH, BASH_ENV } = process.env;
  t.after(() => {
    process.env.PATH = PATH;
    if (BASH_ENV === undefined) delete process.env.BASH_ENV;
    else process.env.BASH_ENV = BASH_ENV;
    rmSync(dir, { recursive: true, force: true });
  });
  for (const tool of ["xcrun", "xcodebuild", "sudo", "node", "sleep"]) {
    writeFileSync(join(dir, tool), `#!/bin/sh\necho "${tool} $*" >> "${calls}"\nexit 1\n`, { mode: 0o755 });
  }
  writeFileSync(join(dir, "profile"), `PATH="${dir}:$PATH"\n`);
  process.env.PATH = dir + ":" + PATH;
  process.env.BASH_ENV = join(dir, "profile");
  return () => existsSync(calls) ? readFileSync(calls, "utf8").trim().split("\n") : [];
}

test("a step that fails leaves no job behind, and its job never reaches this machine's tools", async t => {
  const called = machineTools(t);
  let job;
  await t.test("the step", async t => {
    const { dir, run } = standInShell(t, ["nohup"]);
    writeFileSync(join(dir, "xcrun"), "#!/bin/sh\n", { mode: 0o755 });
    await assert.rejects(run(`nohup bash -c 'echo $$ > "$RUNNER_TEMP/job"; while :; do xcrun simctl runtime delete old; done' &
      until [ -s "$RUNNER_TEMP/job" ]; do :; done
      exit 3`, { env: { RUNNER_TEMP: dir } }), /ended with 3/);
    job = Number(readFileSync(join(dir, "job"), "utf8"));
  });
  assert.throws(() => process.kill(job, 0), { code: "ESRCH" });
  assert.deepEqual(called(), []);
});

// Runs the workflow's own simulator steps in order, as Actions would, on stubbed tools. The runtime removal finishes
// only once a later step waits for it, and the warm-up only once the step after the build does.
// GitHub's Macs drop other platforms, including a copy macOS mounts meanwhile, even when the first list fails.
for (const [name, inputs, shard, expected, outcome = "success"] of [
  ["the merge queue", { base: "landed", background: false }, 0,
    ["removed old", "ci-warm landed", "warmed", "ci-affected landed"]],
  ["a release's full regression", { base: "", background: false }, 1, ["removed old", "ci-shard 1 3"]],
  ["a legacy release with affected tests", { base: "landed", background: false, legacyDuo: true }, 0,
    ["removed old", "ci-warm landed", "warmed", "ci-affected landed", "ci-duo landed"]],
  ["a legacy release with full regression", { base: "", background: false, legacyDuo: true }, 3,
    ["removed old", "ci-shard 3 3", "ci-duo"]],
  ["a legacy release after a failed test", { base: "", background: false, legacyDuo: true }, 3,
    ["removed old", "ci-shard 3 3", "ci-duo"], "failure"],
  ["main with an unavailable runtime", { base: "", background: true }, 2,
    ["removed tv", "removed tv-copy", "-downloadPlatform iOS -buildVersion 27.3", "ci-shard 2 5"]],
  ["main with a missing runtime whose first download fails", { base: "", background: true }, 1,
    ["removed tv", "removed tv-copy", "-downloadPlatform iOS -buildVersion 27.3",
      "-downloadPlatform iOS -buildVersion 27.3", "ci-shard 1 5"]],
  ["main with a downloaded runtime CoreSimulator hides", { base: "", background: true }, 3,
    ["removed tv", "removed tv-copy", "-downloadPlatform iOS -buildVersion 27.3",
      "-downloadPlatform iOS -buildVersion 27.3", "ci-shard 3 5"]],
  ["main with a runtime CoreSimulator registers after the download finishes", { base: "", background: true }, 4,
    ["removed tv", "removed tv-copy", "-downloadPlatform iOS -buildVersion 27.3", "ci-shard 4 5"]],
  ["main's last Mac", { base: "", background: true }, 5,
    ["removed tv", "removed tv-copy", "ci-shard 5 5"]],
]) test(`simulator tests wait for the runtime removal and the warm-up in ${name}`, async t => {
  const called = machineTools(t), root = join(import.meta.dirname, "..");
  const { dir: temp, run } = standInShell(t, ["cat", "grep", "jq", "mv", "nohup", "sed", "touch"]);
  const action = ".github/actions/setup-ios";
  mkdirSync(join(temp, action), { recursive: true });
  writeFileSync(join(temp, action, "action.yml"), readFileSync(join(root, action, "action.yml")));
  if (inputs.legacyDuo) {
    mkdirSync(join(temp, ".build/xenon-results"), { recursive: true });
    writeFileSync(join(temp, ".build/test-health.json"), "original");
  }
  const hold = file => `until [ -f "$RUNNER_TEMP/${file}" ]; do /bin/sleep 0.05; done`;
  const stub = (name, body) => writeFileSync(join(temp, name), "#!/bin/bash\n" + body, { mode: 0o755 });
  stub("xcrun", `if [ -z "$KEEP" ] && [[ "$*" == *"runtime list"* ]]; then
    [ -f "$RUNNER_TEMP/listed" ] || { touch "$RUNNER_TEMP/listed"; exit 1; }
    case "$(cat "$RUNNER_TEMP/order" 2>/dev/null)" in *tv-copy*) id=ios os=iphone ;; *tv*) id=tv-copy os=appletv ;; *) id=tv os=appletv ;; esac
    printf '{"kept":{"identifier":"kept","platformIdentifier":"com.apple.platform.iphonesimulator"},"last":{"identifier":"%s","platformIdentifier":"com.apple.platform.%ssimulator"}}' $id $os
    exit
  fi
  case "$*" in
    *"runtime list"*) printf '{"kept":{"identifier":"kept","runtimeIdentifier":"com.apple.CoreSimulator.SimRuntime.iOS-27-3","build":"1"},"old":{"identifier":"old","runtimeIdentifier":"old","build":"1"}}' ;;
    *show-sdk-version) echo 27.3 ;;
    *"list runtimes"*)
      if [ -f "$RUNNER_TEMP/runtime-ready" ]; then
        echo "iOS 27.3 (27.3 - 24C12)"
      else
        case "$SHARD/$TOTAL" in
          1/5|3/5|4/5) ;;
          2/5) if [ "$4" != available ]; then echo "iOS 27.3 (27.3 - 24C12) (unavailable, runtime profile not found)"; fi ;;
          *) echo "iOS 27.3 (27.3 - 24C12)" ;;
        esac
      fi ;;
    *"runtime delete"*) [ -n "$FOREGROUND" ] || ${hold("waiting")}; echo "removed \${@: -1}" >> "$RUNNER_TEMP/order" ;;
  esac`);
  stub("xcodebuild", `echo "$*" >> "$RUNNER_TEMP/order"
    downloads=$(grep -c downloadPlatform "$RUNNER_TEMP/order")
    case "$SHARD/$TOTAL" in
      1/5) [ "$downloads" = 2 ] && touch "$RUNNER_TEMP/runtime-ready" ;;
      3/5) [ "$downloads" -lt 2 ] || touch "$RUNNER_TEMP/runtime-ready" ;;
      4/5) ;;
      *) touch "$RUNNER_TEMP/runtime-ready" ;;
    esac`);
  stub("node", `echo "\${@:2:$#-2}" "\${@:$#}" | sed "s| $RUNNER_TEMP/.*||" >> "$RUNNER_TEMP/order"
    if [ "$2" = ci-warm ]; then ${hold("waiting-for-warm-up")}; echo warmed >> "$RUNNER_TEMP/order"; fi`);
  stub("sleep", `if [ -n "$FOREGROUND" ]; then
      touch "$RUNNER_TEMP/waiting"
      ! grep -q ci-warm "$RUNNER_TEMP/order" || touch "$RUNNER_TEMP/waiting-for-warm-up"
      if [ "$SHARD/$TOTAL" = 4/5 ] && grep -q downloadPlatform "$RUNNER_TEMP/order"; then
        touch "$RUNNER_TEMP/runtime-ready"
      fi
    fi
    /bin/sleep 0.05`);
  const workflow = readFileSync(join(root, ".github/workflows/ios-verify.yml"), "utf8");
  const steps = workflow.split(/^      - /m)
    .filter(step => /runtime delete|runtimes-ready|downloadPlatform|xenon-tests\.mjs ci-/.test(step))
    .filter(step => {
      const condition = step.match(/^        if: (?:\$\{\{ )?(.*?)(?: \}\})?$/m)?.[1] ?? "true";
      // Actions adds success() to a step condition that lacks a status function.
      const afterTests = step.includes("xenon-tests.mjs ci-duo");
      if (afterTests && outcome !== "success" && !/\b(?:always|cancelled|failure|success)\(/.test(condition)) return false;
      const results = { build: { outcome: "success" }, simulators: { outcome } };
      return new Function("inputs", "matrix", "steps", "cancelled", "return " + condition)(
        inputs, { shard }, results, () => outcome === "cancelled");
    });
  for (const [index, step] of steps.entries()) {
    const script = step.match(/^        run: \|\n((?:          .*\n|\n)+)/m)[1].replace(/^ {10}/gm, "");
    // An absolute path would run this machine's tool instead of the stand-in.
    assert.doesNotMatch(script, /\/(?:xcrun|xcodebuild|sudo|node|sleep)\b/);
    await run(script, { cwd: temp, env: { RUNNER_TEMP: temp, GITHUB_ENV: join(temp, "env"), BASE: inputs.base, SHARD: shard,
      TOTAL: inputs.background ? "5" : "3", DEVELOPER_DIR: "",
      FOREGROUND: script.includes("nohup") ? "" : String(index) } }).finally(() => assert.deepEqual(called(), []));
  }
  assert.deepEqual(readFileSync(join(temp, "order"), "utf8").trim().split("\n"), expected);
  if (inputs.background && shard < 5) assert.equal(existsSync(join(temp, "runtime-ready")), true);
  if (inputs.legacyDuo) assert.equal(readFileSync(join(temp, ".build/xenon-results/test-health.json"), "utf8"), "original");
  assert.equal(readFileSync(join(temp, "env"), "utf8"), "XENON_IOS=27.3\n");
});

test("ci-shard creates a missing simulator for an available runtime before running tests", t => {
  const cwd = simulatorFixture(t);
  mkdirSync(join(cwd, "Build/Products"), { recursive: true });
  writeFileSync(join(cwd, "Build/Products/Fixture.xctestrun"), "");
  writeFileSync(join(cwd, "UITests/FormsUITests.swift"), "final class FormsUITests: BrowserUITests { func testOne() {} }\n");
  // Prevent simslim from reaching the network; warm-up still creates the missing simulator before simslim runs.
  writeFileSync(join(cwd, "curl"), "#!/bin/sh\nexit 1\n", { mode: 0o755 });
  const command = (name, body) => writeFileSync(join(cwd, name), `#!${process.execPath}\n${body}\n`, { mode: 0o755 });
  command("xcodebuild", `
    const args = process.argv.slice(2), fs = require("node:fs");
    const bundle = args[args.indexOf("-resultBundlePath") + 1];
    fs.mkdirSync(bundle, { recursive: true });
    if (!fs.existsSync("created.json")) {
      fs.writeFileSync(bundle + "/report", JSON.stringify({ devices: [{ deviceId: "" }], testNodes: [] }));
      process.exit(70);
    }
    const testNodes = args.filter(arg => arg.startsWith("-only-testing:")).map(arg => ({
      nodeType: "Test Case", result: "Passed",
      nodeIdentifierURL: arg.replace("-only-testing:", "test://com.apple.xcode/Xenon/") +
        (arg.includes("/") ? "/testCase" : "/Suite/testCase"),
    }));
    fs.writeFileSync(bundle + "/report", JSON.stringify({
      devices: [{ deviceId: "created-27-3", modelName: "iPad Pro 11-inch (M5)", osVersion: "27.3" }], testNodes,
    }));
  `);
  command("xcrun", `
    const args = process.argv.slice(2), fs = require("node:fs");
    if (args[0] === "simctl" && args[1] === "list" && args[2] === "devices") {
      const devices = { "com.apple.CoreSimulator.SimRuntime.iOS-27-2": [{ name: "iPad Pro 11-inch (M5)", udid: "old-27-2" }] };
      if (fs.existsSync("created.json")) {
        devices["com.apple.CoreSimulator.SimRuntime.iOS-27-3"] = [{ name: "iPad Pro 11-inch (M5)", udid: "created-27-3" }];
      }
      console.log(JSON.stringify({ devices }));
    } else if (args[0] === "simctl" && args[1] === "list" && args[2] === "runtimes") {
      console.log(JSON.stringify({ runtimes: [{
        identifier: "com.apple.CoreSimulator.SimRuntime.iOS-27-3", isAvailable: true,
        supportedDeviceTypes: [
          { name: "iPad Pro 11-inch (M5) (16GB)", identifier: "com.apple.CoreSimulator.SimDeviceType.iPad-Pro-11-inch-M5-16GB" },
          { name: "iPad Pro 11-inch (M5)", identifier: "com.apple.CoreSimulator.SimDeviceType.iPad-Pro-11-inch-M5-12GB" },
        ],
      }] }));
    } else if (args[0] === "simctl" && args[1] === "create") {
      fs.writeFileSync("created.json", JSON.stringify(args.slice(2)));
      console.log("created-27-3");
    } else if (args[0] === "xcresulttool") {
      console.log(fs.readFileSync(args.at(-1) + "/report", "utf8"));
    }
  `);
  execFileSync(process.execPath, [join(import.meta.dirname, "xenon-tests.mjs"), "ci-shard", "1", "5", cwd], {
    cwd, stdio: "pipe", env: { ...standInEnv(cwd), XENON_IPAD: "", XENON_IPHONE: "", XENON_DUO: "", XENON_IOS: "27.3",
      RECORD_COVERAGE: "", GITHUB_STEP_SUMMARY: "" },
  });
  assert.deepEqual(JSON.parse(readFileSync(join(cwd, "created.json"), "utf8")), [
    "iPad Pro 11-inch (M5)",
    "com.apple.CoreSimulator.SimDeviceType.iPad-Pro-11-inch-M5-12GB",
    "com.apple.CoreSimulator.SimRuntime.iOS-27-3",
  ]);
});
