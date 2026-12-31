const { test } = require("node:test");
const assert = require("node:assert/strict");
const { spawnSync } = require("node:child_process");
const { createHash } = require("node:crypto");
const { cpSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } = require("node:fs");
const { tmpdir } = require("node:os");
const { dirname, join } = require("node:path");

// A primary icon, its Dev copy and one alternate, with every generated set current.
function fixture(t) {
  const cwd = mkdtempSync(join(tmpdir(), "app-icons-"));
  t.after(() => rmSync(cwd, { recursive: true, force: true }));
  const write = (path, value) => {
    mkdirSync(dirname(join(cwd, path)), { recursive: true });
    writeFileSync(join(cwd, path), typeof value === "string" ? value : JSON.stringify(value));
  };
  mkdirSync(join(cwd, "scripts"));
  cpSync(join(__dirname, "app-icons.cjs"), join(cwd, "scripts/app-icons.cjs"));
  write("project.yml", "        ASSETCATALOG_COMPILER_ALTERNATE_APPICON_NAMES: GoldIcon\n");
  write("XenonApp/Resources/AppIcons.json", { categories: [{ id: "all", title: "All",
    icons: [{ id: "AppIcon", title: "Xenon", primary: true }, { id: "GoldIcon", title: "Gold" }] }] });
  const icon = { fill: "blue", groups: [{ layers: [{ name: "Symbol" }] }] };
  write("XenonApp/Resources/AppIcon.icon/icon.json", icon);
  write("XenonApp/Resources/GoldIcon.icon/icon.json", icon);
  write("XenonApp/Resources/AppIconDev.icon/Assets/DevBanner.svg", "<svg/>");
  write("XenonApp/Resources/AppIconDev.icon/icon.json", JSON.stringify({ ...icon, groups: [{
    layers: [{ name: "DevBanner", "image-name": "DevBanner.svg", glass: false }], specular: false,
    shadow: { kind: "neutral", opacity: 0.5 }, translucency: { enabled: false, value: 0 },
  }, ...icon.groups] }, null, 2) + "\n");
  const source = createHash("sha256").update("icon.json\0").update(JSON.stringify(icon)).digest("hex");
  const set = (name, ...files) => {
    write(`${assets}/${name}/Contents.json`, { images: files.map(filename => ({ filename })), info: { source } });
    for (const file of files) write(`${assets}/${name}/${file}`, "picture");
  };
  for (const id of ["AppIcon", "GoldIcon"]) set(`${id}Preview.imageset`, `${id}Preview-light.heic`, `${id}Preview-dark.heic`);
  set("GoldIconSmall.appiconset", "GoldIcon-120.png");
  return { write, set, icon, remove: path => rmSync(join(cwd, path)),
    check: () => spawnSync(process.execPath, ["scripts/app-icons.cjs", "--check"], { cwd, encoding: "utf8" }) };
}

const assets = "XenonApp/Resources/Assets.xcassets", dev = "XenonApp/Resources/AppIconDev.icon";

test("--check accepts sets made from the current artwork", t => {
  const result = fixture(t).check();
  assert.equal(result.status, 0, result.stderr);
});

for (const [problem, change, message] of [
  ["a preview of older artwork", f => f.write("XenonApp/Resources/GoldIcon.icon/icon.json", { ...f.icon, fill: "red" }),
    /GoldIconPreview\.imageset is out of date/],
  ["a preview without its picture", f => f.remove(`${assets}/GoldIconPreview.imageset/GoldIconPreview-dark.heic`),
    /missing .*GoldIconPreview-dark\.heic/],
  ["a preview in the larger PNG format", f => f.set("GoldIconPreview.imageset", "GoldIconPreview-light.png", "GoldIconPreview-dark.png"),
    /GoldIconPreview\.imageset is out of date/],
  ["a preview of a removed icon", f => f.write(`${assets}/OldIconPreview.imageset/Contents.json`, {}), /OldIconPreview\.imageset/],
  ["small bitmaps of a removed icon", f => f.write(`${assets}/OldIconSmall.appiconset/Contents.json`, {}), /OldIconSmall\.appiconset/],
  ["a Dev icon with other artwork", f => f.write(`${dev}/icon.json`, f.icon), /AppIconDev\.icon\/icon\.json/],
  ["a Dev icon with a file the primary lacks", f => f.write(`${dev}/Assets/Old.svg`, "<svg/>"), /AppIconDev\.icon\/Assets\/Old\.svg/],
  ["a Dev icon without its banner", f => f.remove(`${dev}/Assets/DevBanner.svg`), /AppIconDev\.icon\/Assets\/DevBanner\.svg/],
  ["a cut-off preview list", f => f.write(`${assets}/GoldIconPreview.imageset/Contents.json`, '{"images": ['),
    /malformed .*GoldIconPreview\.imageset\/Contents\.json/],
  ["a small set with no image list", f => f.write(`${assets}/GoldIconSmall.appiconset/Contents.json`, {}),
    /malformed .*GoldIconSmall\.appiconset\/Contents\.json/],
]) {
  test(`--check names ${problem}`, t => {
    const f = fixture(t);
    change(f);
    const result = f.check();
    assert.equal(result.status, 1, result.stdout + result.stderr);
    assert.match(result.stderr, /^app-icons: .*\n$/, "one line, not a stack trace");
    assert.match(result.stderr, message);
  });
}

test("--check requires generated previews for feature-owned alternates", t => {
  const f = fixture(t);
  const folder = "Core/Sources/Features/READER/Resources";
  f.write(folder + "/ReaderAppIcons.json", { categories: [{ id: "reader", title: "Reader",
    icons: [{ id: "BookIcon", title: "Book" }] }] });
  f.write(folder + "/BookIcon.icon/icon.json", f.icon);
  f.write(folder + "/Reader.xcassets/Contents.json", {});
  f.write("Config/READER.xcconfig", "XENON_READER_ICONS = BookIcon\n");
  f.write("project.yml", "        ASSETCATALOG_COMPILER_ALTERNATE_APPICON_NAMES: GoldIcon $(XENON_READER_ICONS)\n");
  assert.match(f.check().stderr, /missing .*Reader\.xcassets\/BookIconPreview\.imageset/);
});
