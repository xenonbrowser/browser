import assert from "node:assert/strict";
import { execFileSync, spawnSync } from "node:child_process";
import { cpSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { after, before, test } from "node:test";

const tool = join(import.meta.dirname, "actool");
let root;

function icon(name, color) {
  const dir = join(root, `${name}.icon`);
  mkdirSync(join(dir, "Assets"), { recursive: true });
  writeFileSync(join(dir, "Assets/Mark.svg"),
    '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1024 1024"><circle cx="512" cy="512" r="300" fill="#fff"/></svg>');
  writeFileSync(join(dir, "icon.json"), JSON.stringify({
    fill: { solid: `srgb:${color},1` },
    groups: [{ layers: [{ name: "Mark", "image-name": "Mark.svg" }] }],
    "supported-platforms": { squares: "shared" },
  }));
  return dir;
}

function compile(executable, output, inputs) {
  mkdirSync(output);
  return spawnSync(executable, [
    ...inputs, "--compile", output, "--output-partial-info-plist", join(output, "partial.plist"),
    "--platform", "iphoneos", "--minimum-deployment-target", "18.3", "--target-device", "iphone",
    "--target-device", "ipad", "--app-icon", "Main", "--alternate-app-icon", "Alt",
  ], { encoding: "utf8" });
}

const renditions = (output) =>
  JSON.parse(execFileSync("xcrun", ["assetutil", "-I", join(output, "Assets.car")], { encoding: "utf8" })).slice(1);
const bitmaps = (rows, name) => rows.filter((row) => row.Name === name && row.AssetType === "Icon Image")
  .map((row) => `${row.Appearance ?? "Any"} ${row.Idiom} ${row.PixelWidth}`);

before(() => {
  root = mkdtempSync(join(tmpdir(), "xenon-icons-"));
  const large = join(root, "large");
  const built = compile("actool", large, [icon("Main", "0,0,1"), icon("Alt", "1,0,0")]);
  assert.equal(built.status, 0, built.stderr);
  mkdirSync(join(root, "Small.xcassets"));
  writeFileSync(join(root, "Small.xcassets/Contents.json"), '{"info":{"author":"xcode","version":1}}');
  execFileSync(tool, ["export", join(large, "Assets.car"), join(root, "Small.xcassets"), "Alt"]);
});
after(() => rmSync(root, { recursive: true, force: true }));

test("an alternate keeps its icon stack and gets Home Screen bitmaps under its own name", () => {
  const output = join(root, "shrunk");
  const result = compile(tool, output, ["Main.icon", "Alt.icon", "Small.xcassets"].map((name) => join(root, name)));
  assert.equal(result.status, 0, result.stderr);

  const large = renditions(join(root, "large"));
  const shrunk = renditions(output);
  const expected = ["Any", "UIAppearanceDark", "ISAppearanceTintable"].flatMap((appearance) =>
    ["phone 120", "phone 180", "pad 152", "pad 167"].map((size) => `${appearance} ${size}`));
  assert.deepEqual([...new Set(bitmaps(shrunk, "Alt"))].sort(), expected.sort());
  assert.equal(shrunk.filter((row) => row.Name === "Alt" && row.AssetType === "IconImageStack").length, 3);
  assert.equal(bitmaps(large, "Main").length, 6);
  assert.deepEqual(bitmaps(shrunk, "Main").sort(), bitmaps(large, "Main").sort());

  const plist = JSON.parse(execFileSync("plutil", ["-convert", "json", "-o", "-", join(output, "partial.plist")]));
  for (const key of ["CFBundleIcons", "CFBundleIcons~ipad"]) {
    assert.deepEqual(Object.keys(plist[key].CFBundleAlternateIcons), ["Alt"]);
  }

  // An exported app is checked outside the build that selected its alternates.
  cpSync(join(output, "partial.plist"), join(output, "Info.plist"));
  const manifest = icons => JSON.stringify({ categories: [{ icons }] });
  writeFileSync(join(output, "AppIcons.json"), manifest([{ id: "Main", primary: true }]));
  writeFileSync(join(output, "ExtraAppIcons.json"), manifest([{ id: "Alt" }]));
  const checked = spawnSync(tool, ["check", output], { encoding: "utf8" });
  assert.equal(checked.status, 0, checked.stderr);
});

// Compiles one icon as Xcode does in a CI checkout, whose cache folder exists, and returns what Xcode reads afterwards.
function compileCached(checkout) {
  for (const name of ["actool", "app-icon-bitmaps.m"]) {
    cpSync(join(import.meta.dirname, name), join(checkout, "scripts", name));
  }
  cpSync(join(root, "Main.icon"), join(checkout, "Main.icon"), { recursive: true });
  mkdirSync(join(checkout, ".build/icon-catalog"), { recursive: true });
  const output = `${checkout}-build/assetcatalog_output/thinned`, dependencies = `${checkout}-build/dependencies`;
  mkdirSync(output, { recursive: true });
  const result = spawnSync(join(checkout, "scripts/actool"), [
    join(checkout, "Main.icon"), "--compile", output, "--output-partial-info-plist", `${checkout}-build/partial.plist`,
    "--export-dependency-info", dependencies, "--platform", "iphonesimulator", "--minimum-deployment-target", "18.3",
    "--target-device", "iphone", "--app-icon", "Main",
  ], { encoding: "utf8" });
  assert.equal(result.status, 0, result.stderr);
  return { files: readdirSync(output), log: result.stdout, dependencies: readFileSync(dependencies, "latin1") };
}

test("a build replaces the cached catalog that an interrupted one left behind", () => {
  const checkout = join(root, "interrupted"), cache = join(checkout, ".build/icon-catalog");
  const { files } = compileCached(checkout);
  rmSync(join(cache, "dependencies")); // Written last, so a stopped build leaves the rest without it.
  compileCached(checkout);
  assert.deepEqual(readdirSync(join(cache, "output")), files);
});

test("a catalog cached on one Mac names the paths of the Mac that restores it", () => {
  const saved = join(root, "saved"), restored = join(root, "restored");
  const first = compileCached(saved);
  cpSync(join(saved, ".build/icon-catalog"), join(restored, ".build/icon-catalog"), { recursive: true });
  const second = compileCached(restored);
  assert.equal(second.log, "", "the second Mac compiled the catalog again");
  assert.deepEqual(second.files, first.files);
  // Each record is one byte for its kind, then a path. actool leaves /private out of some of them.
  const paths = second.dependencies.replaceAll("/private/", "/").split("\0").map((record) => record.slice(1));
  for (const path of ["restored/Main.icon", "restored-build/partial.plist", "restored-build/assetcatalog_output/thinned/Assets.car"]) {
    assert.ok(paths.includes(join(root, path)), path);
  }
  assert.doesNotMatch(second.dependencies, /\/saved/);
});

test("the committed small sets match their icons, and a missing or outdated one is refused", () => {
  const repository = join(import.meta.dirname, "..");
  const copy = join(root, "repository");
  for (const path of ["scripts/app-icons.cjs", "project.yml", "XenonApp/Resources", "Core/Sources/Features", "Config"]) {
    cpSync(join(repository, path), join(copy, path), { recursive: true });
  }
  const check = () => spawnSync("node", [join(copy, "scripts/app-icons.cjs"), "--check"], { encoding: "utf8" });
  assert.equal(check().status, 0, check().stderr);

  const artwork = join(copy, "XenonApp/Resources/GoldIcon.icon/icon.json");
  const original = readFileSync(artwork, "utf8");
  writeFileSync(artwork, `${original}\n`);
  assert.match(check().stderr, /GoldIconSmall\.appiconset is out of date/);

  writeFileSync(artwork, original);
  rmSync(join(copy, "XenonApp/Resources/Assets.xcassets/GoldIconSmall.appiconset/GoldIconSmall-tinted-167.png"));
  assert.match(check().stderr, /missing .*GoldIconSmall-tinted-167\.png/);
});

for (const [reason, inputs, message] of [
  ["small set", ["Main.icon", "Alt.icon"], /Alt has no light 120 px phone bitmap/],
  ["small bitmap", ["Main.icon", "Alt.icon", "Partial.xcassets"], /Alt has no dark 152 px pad bitmap/],
  ["icon stack", ["Main.icon", "Small.xcassets", "Flat.xcassets"], /Alt has no light icon stack/],
]) {
  test(`the build stops and names the alternate without its ${reason}`, () => {
    if (reason === "small bitmap") {
      cpSync(join(root, "Small.xcassets"), join(root, "Partial.xcassets"), { recursive: true });
      rmSync(join(root, "Partial.xcassets/AltSmall.appiconset/AltSmall-dark-152.png"));
    }
    if (reason === "icon stack") {
      const set = join(root, "Flat.xcassets/Alt.appiconset");
      cpSync(join(root, "Small.xcassets/AltSmall.appiconset"), set, { recursive: true });
      writeFileSync(join(root, "Flat.xcassets/Contents.json"), readFileSync(join(root, "Small.xcassets/Contents.json")));
    }
    const result = compile(tool, join(root, reason), inputs.map((name) => join(root, name)));
    assert.equal(result.status, 1, result.stderr);
    assert.match(result.stderr, message);
  });
}
