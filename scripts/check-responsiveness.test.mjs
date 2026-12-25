import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { cpSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";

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
  ["Profile", { owner: "BrowserStore", indent: "\t" }, "func late() { image.jpegData(1) }", "Defer image work and library decoding until controls are usable."],
  ["Profile", { indent: "  " }, "func late() { queue.sync { } }", "Never join storage from a scene or clear action."],
  ["SiteIcons", { indent: "\t" }, "func warm(late: Int) { fetch(late) }", "Warm icons from the device alone."],
  ["ImportExportSettings", { indent: "  " }, "func late() { Data(contentsOf: file) }", "Use asynchronous, on-demand bookmark transfers."],
]) {
  test(`${name} moved to its own file ${layout.owner ? "in an extension" : "at the top level"} passes, and a violation in it fails`, t => {
    const check = moved(t, name, layout);
    assert.deepEqual(check(...literals), { status: 0, stderr: "" });
    assert.deepEqual(check(...literals, violation),
      { status: 1, stderr: `XenonApp/Moved.swift:${literals.length + (layout.owner ? 3 : 2)} ${message}\n` });
  });
}

test("a type the rules name that is gone asks for a review of them", t => {
  const check = moved(t, "Profile", { rename: "Renamed", indent: "    " });
  assert.deepEqual(check(), { status: 1, stderr: "Review the responsiveness rules for Profile\n" });
});
