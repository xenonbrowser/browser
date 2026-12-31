#!/usr/bin/env node
// `pnpm app-icons`: validates XenonApp/Resources/AppIcons.json against XenonApp/Resources/*.icon,
// renders Light/Dark Settings preview imagesets (HEIC) with Xcode's Icon Composer `ictool`, exports the
// Home Screen bitmaps iOS 18 draws for each alternate (<IconId>Small.appiconset), removes stale sets,
// and regenerates Xenon.xcodeproj.
//
// `pnpm app-icons --check`: validates the manifest, .icon bundles, AppIconDev, preview imagesets and small sets without
// writing, and names any set that is out of date or belongs to no icon.
//
// `pnpm app-icons --new <IconId> [--title <Title>] [--subtitle <Subtitle>] [--category <id>] [--category-title <Title>]`:
//   scaffolds a new .icon bundle reusing AppIcon's shared Symbol.svg, adds it (and its category, if new)
//   to AppIcons.json, renders previews, and regenerates Xenon.xcodeproj.

const { execFileSync } = require("node:child_process");
const { createHash } = require("node:crypto");
const {
  cpSync, existsSync, globSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, statSync, writeFileSync,
} = require("node:fs");
const { tmpdir } = require("node:os");
const { basename, dirname, join, resolve } = require("node:path");

const root = join(__dirname, "..");
const resourcesDir = join(root, "XenonApp/Resources");
const manifestPath = join(resourcesDir, "AppIcons.json");
const assetsDir = join(resourcesDir, "Assets.xcassets");
const projectYmlPath = join(root, "project.yml");
const devIconId = "AppIconDev";
const previewSize = 180;

function fail(message) {
  console.error(`app-icons: ${message}`);
  process.exit(1);
}

function findIctool() {
  const devDir = process.env.DEVELOPER_DIR || execFileSync("xcode-select", ["-p"], { encoding: "utf8" }).trim();
  const xcodeContents = dirname(devDir);
  const candidate = join(xcodeContents, "Applications/Icon Composer.app/Contents/Executables/ictool");
  if (existsSync(candidate)) return candidate;
  fail(`could not find Icon Composer ictool at ${candidate}`);
}

// Keep each pending alternate, its manifest and its generated sets in the
// same feature tree. The base catalog is shared by every build.
const featureIcons = new Map();
const groups = new Map();
const sourceFor = id => featureIcons.get(id)?.dir ?? resourcesDir;
const assetsFor = id => featureIcons.get(id)?.assets ?? assetsDir;

function readManifest(path = manifestPath) {
  if (!existsSync(path)) fail(`missing manifest at ${path}`);
  try {
    return JSON.parse(readFileSync(path, "utf8"));
  } catch (error) {
    fail(`invalid JSON in ${path}: ${error.message}`);
  }
}

function combinedManifest() {
  const manifest = readManifest();
  for (const path of globSync("Core/Sources/Features/*/Resources/*AppIcons.json", { cwd: root }).sort()) {
    const dir = dirname(join(root, path));
    const feature = basename(dirname(dir));
    const assets = join(dir, basename(path, "AppIcons.json") + ".xcassets");
    const { categories } = readManifest(join(root, path));
    const icons = categories.flatMap(category => category.icons);
    const setting = "XENON_" + feature + "_ICONS";
    const config = readFileSync(join(root, "Config", feature + ".xcconfig"), "utf8");
    if (!config.split("\n").includes(setting + " = " + expectedAlternateSetting(icons))) {
      fail("Set " + setting + " to the alternates in " + path);
    }
    groups.set(setting, { dir, assets });
    for (const icon of icons) {
      if (icon.primary) fail("A pending feature cannot own the primary icon");
      featureIcons.set(icon.id, { dir, assets });
    }
    manifest.categories.push(...categories);
  }
  return manifest;
}

function writeManifest(manifest) {
  writeFileSync(manifestPath, `${JSON.stringify(manifest, null, 2)}\n`);
}

function validateManifest(manifest) {
  if (!manifest || !Array.isArray(manifest.categories) || manifest.categories.length === 0) {
    fail("AppIcons.json must declare a non-empty categories array");
  }
  const categoryIds = new Set();
  const iconIds = new Set();
  const icons = [];
  let primaryCount = 0;

  for (const category of manifest.categories) {
    if (!category.id || !category.title || !Array.isArray(category.icons)) {
      fail("each category must have id, title, and an icons array");
    }
    if (categoryIds.has(category.id)) fail(`duplicate category id "${category.id}"`);
    categoryIds.add(category.id);

    for (const icon of category.icons) {
      if (!icon.id || !icon.title) fail(`each icon in category "${category.id}" must have id and title`);
      if (!/^[A-Za-z][A-Za-z0-9_-]*$/.test(icon.id)) {
        fail(`icon id "${icon.id}" must be a valid bundle identifier segment`);
      }
      if (iconIds.has(icon.id)) fail(`duplicate icon id "${icon.id}"`);
      iconIds.add(icon.id);
      if (icon.primary === true) primaryCount += 1;
      icons.push(icon);

      const bundlePath = join(sourceFor(icon.id), `${icon.id}.icon`);
      if (!existsSync(join(bundlePath, "icon.json"))) {
        fail(`missing Icon Composer bundle for "${icon.id}" at ${bundlePath}`);
      }
    }
  }

  if (primaryCount !== 1) fail(`expected exactly 1 primary icon, found ${primaryCount}`);

  const diskIcons = [resourcesDir, ...Array.from(groups.values(), g => g.dir)].flatMap(dir => readdirSync(dir)
    .filter((entry) => entry.endsWith(".icon") && statSync(join(dir, entry)).isDirectory()))
    .map((entry) => entry.slice(0, -".icon".length))
    .filter((id) => id !== devIconId);
  const unlisted = diskIcons.filter((id) => !iconIds.has(id));
  if (unlisted.length > 0) {
    fail(`.icon bundle(s) in XenonApp/Resources not listed in AppIcons.json: ${unlisted.join(", ")}`);
  }

  return icons;
}

// A bundle's files and their contents, in a stable order.
function bundleFiles(iconId) {
  const bundle = join(sourceFor(iconId), `${iconId}.icon`);
  return new Map(readdirSync(bundle, { recursive: true }).sort()
    .filter((file) => basename(file) !== ".DS_Store" && statSync(join(bundle, file)).isFile())
    .map((file) => [file, readFileSync(join(bundle, file))]));
}

const devBannerFile = "Assets/DevBanner.svg";

// AppIconDev is the primary icon under its own banner. Returns what it should hold.
function devIconFiles(icons, devBanner) {
  const files = bundleFiles(icons.find((icon) => icon.primary === true).id);
  const primaryDoc = JSON.parse(files.get("icon.json"));
  const devBannerGroup = {
    layers: [{ name: "DevBanner", "image-name": "DevBanner.svg", glass: false }],
    specular: false,
    shadow: { kind: "neutral", opacity: 0.5 },
    translucency: { enabled: false, value: 0 },
  };
  const devDoc = {
    ...primaryDoc,
    groups: [devBannerGroup, ...(primaryDoc.groups || [])],
  };
  return files.set(devBannerFile, devBanner).set("icon.json", Buffer.from(`${JSON.stringify(devDoc, null, 2)}\n`));
}

function syncDevIcon(icons) {
  const devDir = join(resourcesDir, `${devIconId}.icon`);
  if (!existsSync(join(devDir, devBannerFile))) return;

  const files = devIconFiles(icons, readFileSync(join(devDir, devBannerFile)));
  rmSync(devDir, { recursive: true, force: true });
  for (const [file, contents] of files) {
    mkdirSync(dirname(join(devDir, file)), { recursive: true });
    writeFileSync(join(devDir, file), contents);
  }
}

function checkDevIcon(icons) {
  const devDir = join(resourcesDir, `${devIconId}.icon`);
  if (!existsSync(join(devDir, devBannerFile))) fail(`missing ${join(devDir, devBannerFile)}`);
  const actual = bundleFiles(devIconId);
  const expected = devIconFiles(icons, actual.get(devBannerFile));
  for (const file of new Set([...expected.keys(), ...actual.keys()])) {
    if (actual.has(file) && expected.get(file)?.equals(actual.get(file))) continue;
    fail(`${join(devDir, file)} does not match the primary icon — run \`pnpm app-icons\``);
  }
}

function expectedAlternateSetting(icons) {
  return icons
    .filter((icon) => icon.primary !== true)
    .map((icon) => icon.id)
    .join(" ");
}

function syncProjectAlternates(icons, checkOnly) {
  const expected = [expectedAlternateSetting(icons.filter(icon => !featureIcons.has(icon.id))),
    ...Array.from(groups.keys(), key => "$(" + key + ")")].join(" ");
  const yml = readFileSync(projectYmlPath, "utf8");
  const lineRe = /^([ \t]*ASSETCATALOG_COMPILER_ALTERNATE_APPICON_NAMES:).*$/m;
  const match = yml.match(lineRe);
  if (!match) fail("project.yml is missing ASSETCATALOG_COMPILER_ALTERNATE_APPICON_NAMES");
  const desiredLine = expected ? `${match[1]} ${expected}` : `${match[1]} ""`;
  if (match[0] === desiredLine) return;
  if (checkOnly) {
    fail(`project.yml ASSETCATALOG_COMPILER_ALTERNATE_APPICON_NAMES is out of sync — run \`pnpm app-icons\``);
  }
  writeFileSync(projectYmlPath, yml.replace(lineRe, desiredLine));
}

function previewContentsJson(setName, source) {
  return `${JSON.stringify(
    {
      images: [
        { filename: `${setName}-light.heic`, idiom: "universal", scale: "3x" },
        {
          appearances: [{ appearance: "luminosity", value: "dark" }],
          filename: `${setName}-dark.heic`,
          idiom: "universal",
          scale: "3x",
        },
      ],
      info: { author: "xcode", version: 1, source },
    },
    null,
    2,
  )}\n`;
}

function syncPreviews(icons) {
  const ictool = findIctool();
  const work = mkdtempSync(join(tmpdir(), "app-icon-previews-"));

  try {
    for (const icon of icons) {
      const setName = `${icon.id}Preview`;
      const dir = join(assetsFor(icon.id), `${setName}.imageset`);
      rmSync(dir, { recursive: true, force: true });
      mkdirSync(dir, { recursive: true });

      for (const [rendition, suffix] of [
        ["Default", "light"],
        ["Dark", "dark"],
      ]) {
        const render = join(work, `${setName}-${suffix}.png`);
        execFileSync(
          ictool,
          [
            join(sourceFor(icon.id), `${icon.id}.icon`),
            "--export-image",
            "--output-file",
            render,
            "--platform",
            "iOS",
            "--rendition",
            rendition,
            "--width",
            String(previewSize),
            "--height",
            String(previewSize),
            "--scale",
            "1",
          ],
          { stdio: "pipe" },
        );
        // The format and quality AGENTS.md sets for artwork. A PNG preview is about seven times as large.
        execFileSync("sips", ["-s", "format", "heic", "-s", "formatOptions", "90", render,
          "--out", join(dir, `${setName}-${suffix}.heic`)], { stdio: "pipe" });
      }
      writeFileSync(join(dir, "Contents.json"), previewContentsJson(setName, artworkHash(icon.id)));
    }
  } finally {
    rmSync(work, { recursive: true, force: true });
  }
}

// Generated sets whose icon is no longer in the manifest, or that a primary icon never has.
function staleSets(icons) {
  const expected = new Set(icons.flatMap(({ id, primary }) =>
    [join(assetsFor(id), id + "Preview.imageset"), ...(!primary ? [join(assetsFor(id), id + "Small.appiconset")] : [])]));
  return [assetsDir, ...Array.from(groups.values(), g => g.assets)].flatMap(dir => readdirSync(dir)
    .filter(entry => /(?:Preview\.imageset|Small\.appiconset)$/.test(entry) && !expected.has(join(dir, entry)))
    .map(entry => join(dir, entry)));
}

function removeStaleSets(icons) {
  for (const entry of staleSets(icons)) {
    rmSync(entry, { recursive: true, force: true });
    console.log(`Removed stale ${entry}`);
  }
}

// Identifies the artwork a generated set was made from. The set's Contents.json records it as info.source.
function artworkHash(iconId) {
  const hash = createHash("sha256");
  for (const [file, contents] of bundleFiles(iconId)) hash.update(`${file}\0`).update(contents);
  return hash.digest("hex");
}

// Why an icon's generated set cannot be used, or undefined when it is complete and current.
function setProblem(iconId, set, format) {
  const dir = join(assetsFor(iconId), set);
  const contents = join(dir, "Contents.json");
  if (!existsSync(contents)) return `missing ${dir}`;
  let missing, source, converted;
  try {
    const { images, info } = JSON.parse(readFileSync(contents, "utf8"));
    missing = images.find(({ filename }) => !existsSync(join(dir, filename)));
    source = info.source;
    converted = images.every(({ filename }) => filename.endsWith(format));
  } catch (error) {
    return `malformed ${contents}: ${error.message}`;
  }
  if (missing) return `missing ${join(dir, missing.filename)}`;
  if (source !== artworkHash(iconId) || !converted) return `${dir} is out of date`;
}

const previewProblem = (iconId) => setProblem(iconId, `${iconId}Preview.imageset`, ".heic");
const smallSetProblem = (iconId) => setProblem(iconId, `${iconId}Small.appiconset`, ".png");

function syncSmallSets(icons) {
  const alternates = icons.filter((icon) => icon.primary !== true).map((icon) => icon.id);
  const stale = alternates.filter(smallSetProblem);
  if (stale.length > 0) {
    const primary = icons.find((icon) => icon.primary === true).id;
    const work = mkdtempSync(join(tmpdir(), "app-icons-"));
    try {
      // actool draws the only full squares: ictool exports have rounded, transparent corners.
      execFileSync("xcrun", [
        "actool", ...[primary, ...stale].map((id) => join(sourceFor(id), `${id}.icon`)),
        "--compile", work, "--platform", "iphoneos", "--minimum-deployment-target", "18.3",
        "--target-device", "iphone", "--target-device", "ipad",
        "--app-icon", primary, ...stale.flatMap((id) => ["--alternate-app-icon", id]),
        "--output-partial-info-plist", join(work, "Info.plist"),
      ], { stdio: "pipe" });
      for (const id of stale) {
        execFileSync(join(__dirname, "actool"), ["export", join(work, "Assets.car"), assetsFor(id), id], { stdio: "inherit" });
        const path = join(assetsFor(id), `${id}Small.appiconset/Contents.json`);
        const contents = JSON.parse(readFileSync(path, "utf8"));
        contents.info.source = artworkHash(id);
        writeFileSync(path, `${JSON.stringify(contents, null, 2)}\n`);
      }
    } finally {
      rmSync(work, { recursive: true, force: true });
    }
  }
}

function parseFlags(args) {
  const flags = {};
  for (let i = 0; i < args.length; i += 1) {
    const arg = args[i];
    if (arg === "--check") {
      flags.check = true;
    } else if (arg.startsWith("--")) {
      const value = args[i + 1];
      if (!value || value.startsWith("--")) fail(`missing value for ${arg}`);
      flags[arg.slice(2)] = value;
      i += 1;
    } else {
      fail(`unexpected argument "${arg}"`);
    }
  }
  return flags;
}

function scaffoldIcon(flags) {
  const iconId = flags.new;
  if (!/^[A-Za-z][A-Za-z0-9_-]*$/.test(iconId)) {
    fail(`icon id "${iconId}" must start with a letter and use only letters, digits, - or _`);
  }
  const dest = join(resourcesDir, `${iconId}.icon`);
  if (existsSync(dest)) fail(`${dest} already exists`);

  const manifest = readManifest();
  const primary = manifest.categories.flatMap((c) => c.icons).find((i) => i.primary) ?? { id: "AppIcon" };
  const templateDir = join(resourcesDir, `${primary.id}.icon`);
  if (!existsSync(templateDir)) fail(`missing primary template bundle at ${templateDir}`);

  cpSync(templateDir, dest, { recursive: true });

  const categoryId = flags.category || "custom";
  const categoryTitle =
    flags["category-title"] || categoryId.charAt(0).toUpperCase() + categoryId.slice(1);
  let category = manifest.categories.find((c) => c.id === categoryId);
  if (!category) {
    category = { id: categoryId, title: categoryTitle, icons: [] };
    manifest.categories.push(category);
  }

  const entry = {
    id: iconId,
    title: flags.title || iconId.replace(/Icon$/, ""),
  };
  if (flags.subtitle) entry.subtitle = flags.subtitle;
  category.icons.push(entry);

  writeManifest(manifest);
  console.log(`Scaffolded ${resolve(dest)} under category "${category.title}"`);
}

function runXcodeGen() {
  execFileSync(process.execPath, [join(root, "scripts/xcodegen.cjs"), "generate"], {
    cwd: root,
    stdio: "inherit",
  });
}

function main() {
  const flags = parseFlags(process.argv.slice(2));
  if (flags.new) scaffoldIcon(flags);

  const manifest = combinedManifest();
  const icons = validateManifest(manifest);

  if (flags.check) {
    syncProjectAlternates(icons, true);
    checkDevIcon(icons);
    const problems = icons.flatMap(({ id, primary }) => [previewProblem(id), primary === true ? undefined : smallSetProblem(id)])
      .filter(Boolean);
    if (problems.length > 0) fail(`${problems.join("; ")} — run \`pnpm app-icons\``);
    const stale = staleSets(icons);
    if (stale.length > 0) fail(`no icon uses ${stale.join(", ")} — run \`pnpm app-icons\``);
    console.log(`app-icons: ${icons.length} icons across ${manifest.categories.length} categories OK`);
    return;
  }

  syncDevIcon(icons);
  syncProjectAlternates(icons, false);
  syncPreviews(icons);
  syncSmallSets(icons);
  removeStaleSets(icons);
  runXcodeGen();
  console.log(`app-icons: synced ${icons.length} icons across ${manifest.categories.length} categories`);
}

main();
