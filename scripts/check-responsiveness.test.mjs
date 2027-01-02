import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { cpSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { check } from "./check-responsiveness.mjs";

const root = join(import.meta.dirname, "..");

// The app's own Swift, with one type cut out of its file into XenonApp/Moved.swift.
function moved(t, name, { owner, indent, rename = name }) {
  const cwd = mkdtempSync(join(tmpdir(), "xenon-responsiveness-"));
  t.after(() => rmSync(cwd, { recursive: true }));
  for (const folder of ["XenonApp", "Core/Sources"]) {
    cpSync(join(root, folder), join(cwd, folder), { recursive: true, filter: path => !/\.\w+$/.test(path) || path.endsWith(".swift") });
  }
  const type = new RegExp(`^( *)(?:@?\\w+ )*(?:class|struct) ${name}\\b[^]*?^\\1\\}\\n`, "m");
  const file = readdirSync(join(cwd, "XenonApp"), { recursive: true }).filter(path => path.endsWith(".swift"))
    .map(path => join(cwd, "XenonApp", path)).find(path => type.test(readFileSync(path, "utf8")));
  const source = readFileSync(file, "utf8");
  const [block] = type.exec(source);
  writeFileSync(file, source.replace(block, () => ""));
  const lines = block.replace(name, rename).split("\n").map(line => line.replace(/^(?: {4})+/, spaces => indent.repeat(spaces.length / 4)));
  return (...members) => {
    const body = [lines[0], ...members, ...lines.slice(1)].join("\n");
    writeFileSync(join(cwd, "XenonApp/Moved.swift"), owner ? `extension ${owner} {\n${body}}\n` : body);
    const { status, stderr } = spawnSync(process.execPath, [join(root, "scripts/check-responsiveness.mjs")], { cwd, encoding: "utf8" });
    return { status, stderr };
  };
}

const literals = [
  String.raw`// } image.jpegData(1), URLSession, Data(contentsOf: file)`,
  String.raw`/* { /* nested } */ queue.sync { */`,
  String.raw`let words = "} fetch(\(Set(["}"]).count)) " + #"" Data(contentsOf: file) {"#`,
  String.raw`let pattern = /"\} fetch(1)/`,
];

for (const [name, layout, violation, message] of [
  ["PageHost", { owner: "BrowserWebView", indent: "  " }, "func whenDrawn() { page.takeSnapshot(with: nil) { _, _ in } }",
    "Keep a fold independent of WebKit except for the asynchronous layout probe."],
  ["Profile", { owner: "BrowserStore", indent: "\t" }, "func late() { image.jpegData(1) }", "Defer image work and library decoding until controls are usable."],
  ["Profile", { indent: "  " }, "func late() { queue.sync { } }", "Never join storage from a scene or clear action."],
  ["SiteIcons", { indent: "\t" }, "func warm(late: Int) { fetch(late) }", "Warm icons from the device alone."],
  ["ImportExportSettings", { indent: "  " }, "func late() { Data(contentsOf: file) }", "Use asynchronous, on-demand bookmark transfers."],
  ["ImportExportSettings", { indent: "  " }, "let late = BangResolver(shortcuts: [])",
    "Share the one bang table. Building or reading another costs thousands of entries."],
]) {
  test(`${name} moved to its own file ${layout.owner ? "in an extension" : "at the top level"} passes, and ${violation} in it fails`, t => {
    const run = moved(t, name, layout);
    assert.deepEqual(run(...literals), { status: 0, stderr: "" });
    assert.deepEqual(run(...literals, violation),
      { status: 1, stderr: `XenonApp/Moved.swift:${literals.length + (layout.owner ? 3 : 2)} ${message}\n` });
  });
}

test("defaults observers must deliver changes on the main thread", () => {
  const file = "XenonApp/Browser/BrowserHaptics.swift";
  const findings = sink => check({ [file]: `NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification, object: defaults)
    .${sink} { update() }` })
    .filter(finding => finding.startsWith(file));
  assert.deepEqual(findings("sink"), [`${file}:1 Deliver defaults notifications on main.`]);
  assert.deepEqual(findings("receive(on: DispatchQueue.main).sink"), []);
  assert.deepEqual(findings("sinkOnMain"), []);
});

test("a window that reads its saved tabs or prepares its picture before controls are usable fails", () => {
  const file = "XenonApp/Browser/TabManager.swift";
  const source = readFileSync(join(root, file), "utf8");
  const findings = late => check({ [file]: source.replace("func begin() {\n", start => start + late + "\n") })
    .filter(finding => finding.startsWith(file)).map(finding => finding.replace(/^\S+ /, ""));
  const message = "Defer image work and library decoding until controls are usable.";
  assert.deepEqual(findings(""), []);
  assert.deepEqual(findings("_ = BrowserStore.read(profile.defaults, [SavedTab].self, key: key)"), [message]);
  assert.deepEqual(findings("_ = UIImage(contentsOfFile: path)"), [message]);
});

test("navigation cannot materialize or scan the ordered history", () => {
  const file = "XenonApp/Browser/LibraryStore.swift";
  const findings = body => check({ [file]: `final class LibraryStore {
    func recordNavigation() { ${body} }
  }` })
    .filter(finding => finding.startsWith(file)).map(finding => finding.replace(/^\S+ /, ""));
  assert.deepEqual(findings("profile.recordVisit(entry)"), []);
  assert.deepEqual(findings("let saved = profile.history"), ["Use the history index during navigation."]);
  const core = "Core/Sources/XenonCore/LibraryModels.swift";
  const record = body => check({ [core]: `struct HistoryIndex {
    mutating func record(_ visit: HistoryEntry) { ${body} }
  }` }).filter(finding => finding.startsWith(core)).map(finding => finding.replace(/^\S+ /, ""));
  assert.deepEqual(record("let id = byPage[visit.historyKey]"), []);
  assert.deepEqual(record("for row in links.values { use(row) }"), ["Keep history promotion and eviction constant time."]);
});

test("a loop over the bang table fails", () => {
  const file = "Core/Sources/XenonCore/BangTable.swift";
  const source = readFileSync(join(root, file), "utf8");
  const findings = late => check({ [file]: source.replace(/^\}\n*$/m, `    func late() { ${late} }\n}\n`) })
    .filter(finding => finding.startsWith(file)).map(finding => finding.replace(/^\S+ /, ""));
  assert.deepEqual(findings("_ = entries[key]"), []);
  assert.deepEqual(findings("for bang in entries.values { }"), ["Look a bang up by its key, never by going through the table."]);
});

test("building and filtering the bang index require the concurrent executor", () => {
  const file = "Core/Sources/XenonCore/BangIndex.swift";
  for (const method of ["build", "matches"]) {
    const findings = attribute => check({ [file]: `struct BangIndex {
      ${attribute} static func ${method}() async { }
    }` }).filter(finding => finding.startsWith(file));
    assert.deepEqual(findings("@concurrent"), []);
    assert.match(findings("@MainActor").join(), /Keep bang indexing and filtering off the main actor/);
  }
});

test("a type the rules name that is gone asks for a review of them", t => {
  const run = moved(t, "ImportExportSettings", { rename: "Renamed", indent: "    " });
  assert.deepEqual(run(), { status: 1, stderr: "Review the responsiveness rules for ImportExportSettings\n" });
});
