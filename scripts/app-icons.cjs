#!/usr/bin/env node
// `pnpm app-icons`: validates XenonApp/Resources/AppIcons.json against XenonApp/Resources/*.icon,
// renders Light/Dark Settings preview imagesets with Xcode's Icon Composer `ictool`, exports the
// Home Screen bitmaps iOS 18 draws for each alternate (<IconId>Small.appiconset), removes stale sets,
// and regenerates Xenon.xcodeproj.
//
// `pnpm app-icons --check`: validates the manifest, .icon bundles, preview imagesets and small sets without writing.
//
// `pnpm app-icons --new <IconId> [--title <Title>] [--subtitle <Subtitle>] [--category <id>] [--category-title <Title>]`:
//   scaffolds a new .icon bundle reusing AppIcon's shared Symbol.svg, adds it (and its category, if new)
//   to AppIcons.json, renders previews, and regenerates Xenon.xcodeproj.

const { execFileSync } = require("node:child_process");
const { createHash } = require("node:crypto");
const {
  cpSync, existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, statSync, writeFileSync,
} = require("node:fs");
const { tmpdir } = require("node:os");
const { dirname, join, resolve } = require("node:path");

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

function readManifest() {
  if (!existsSync(manifestPath)) fail(`missing manifest at ${manifestPath}`);
  try {
    return JSON.parse(readFileSync(manifestPath, "utf8"));
  } catch (error) {
    fail(`invalid JSON in AppIcons.json: ${error.message}`);
  }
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

      const bundlePath = join(resourcesDir, `${icon.id}.icon`);
      if (!existsSync(join(bundlePath, "icon.json"))) {
        fail(`missing Icon Composer bundle for "${icon.id}" at ${bundlePath}`);
      }
    }
  }

  if (primaryCount !== 1) fail(`expected exactly 1 primary icon, found ${primaryCount}`);

  const diskIcons = readdirSync(resourcesDir)
    .filter((entry) => entry.endsWith(".icon") && statSync(join(resourcesDir, entry)).isDirectory())
    .map((entry) => entry.slice(0, -".icon".length))
    .filter((id) => id !== devIconId);
  const unlisted = diskIcons.filter((id) => !iconIds.has(id));
  if (unlisted.length > 0) {
    fail(`.icon bundle(s) in XenonApp/Resources not listed in AppIcons.json: ${unlisted.join(", ")}`);
  }

  return icons;
}

function syncDevIcon(icons) {
  const devDir = join(resourcesDir, `${devIconId}.icon`);
  const devBannerPath = join(devDir, "Assets/DevBanner.svg");
  if (!existsSync(devBannerPath)) return;

  const primary = icons.find((i) => i.primary === true);
  const primaryDir = join(resourcesDir, `${primary.id}.icon`);
  const primaryDoc = JSON.parse(readFileSync(join(primaryDir, "icon.json"), "utf8"));
  const devBanner = readFileSync(devBannerPath, "utf8");

  rmSync(devDir, { recursive: true, force: true });
  cpSync(primaryDir, devDir, { recursive: true });
  writeFileSync(join(devDir, "Assets/DevBanner.svg"), devBanner);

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
  writeFileSync(join(devDir, "icon.json"), `${JSON.stringify(devDoc, null, 2)}\n`);
}

function expectedAlternateSetting(icons) {
  return icons
    .filter((icon) => icon.primary !== true)
    .map((icon) => icon.id)
    .join(" ");
}

function syncProjectAlternates(icons, checkOnly) {
  const expected = expectedAlternateSetting(icons);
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

function previewContentsJson(setName) {
  return `${JSON.stringify(
    {
      images: [
        { filename: `${setName}-light.png`, idiom: "universal", scale: "3x" },
        {
          appearances: [{ appearance: "luminosity", value: "dark" }],
          filename: `${setName}-dark.png`,
          idiom: "universal",
          scale: "3x",
        },
      ],
      info: { author: "xcode", version: 1 },
    },
    null,
    2,
  )}\n`;
}

function checkPreviews(icons) {
  for (const icon of icons) {
    const setName = `${icon.id}Preview`;
    const dir = join(assetsDir, `${setName}.imageset`);
    for (const file of ["Contents.json", `${setName}-light.png`, `${setName}-dark.png`]) {
      if (!existsSync(join(dir, file))) {
        fail(`missing preview asset ${join(dir, file)} — run \`pnpm app-icons\``);
      }
    }
  }
}

function syncPreviews(icons) {
  const ictool = findIctool();
  const expectedSets = new Set();

  for (const icon of icons) {
    const setName = `${icon.id}Preview`;
    expectedSets.add(`${setName}.imageset`);
    const bundlePath = join(resourcesDir, `${icon.id}.icon`);
    const dir = join(assetsDir, `${setName}.imageset`);
    mkdirSync(dir, { recursive: true });

    for (const [rendition, suffix] of [
      ["Default", "light"],
      ["Dark", "dark"],
    ]) {
      execFileSync(
        ictool,
        [
          bundlePath,
          "--export-image",
          "--output-file",
          join(dir, `${setName}-${suffix}.png`),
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
    }
    writeFileSync(join(dir, "Contents.json"), previewContentsJson(setName));
  }
  removeStaleSets("Preview.imageset", expectedSets);
}

function removeStaleSets(suffix, expectedSets) {
  for (const entry of readdirSync(assetsDir)) {
    if (entry.endsWith(suffix) && !expectedSets.has(entry)) {
      rmSync(join(assetsDir, entry), { recursive: true, force: true });
      console.log(`Removed stale ${entry}`);
    }
  }
}

// Identifies the artwork a small set was made from. The set's Contents.json records it as info.source.
function artworkHash(iconId) {
  const bundle = join(resourcesDir, `${iconId}.icon`);
  const hash = createHash("sha256");
  for (const file of readdirSync(bundle, { recursive: true }).sort()) {
    const path = join(bundle, file);
    if (statSync(path).isFile() && !file.endsWith(".DS_Store")) hash.update(`${file}\0`).update(readFileSync(path));
  }
  return hash.digest("hex");
}

// Why an alternate's small set cannot be used, or undefined when it is complete and current.
function smallSetProblem(iconId) {
  const dir = join(assetsDir, `${iconId}Small.appiconset`);
  const contents = join(dir, "Contents.json");
  if (!existsSync(contents)) return `missing ${dir}`;
  const { images, info } = JSON.parse(readFileSync(contents, "utf8"));
  const missing = images.find(({ filename }) => !existsSync(join(dir, filename)));
  if (missing) return `missing ${join(dir, missing.filename)}`;
  if (info.source !== artworkHash(iconId)) return `${dir} is out of date`;
}

function syncSmallSets(icons) {
  const alternates = icons.filter((icon) => icon.primary !== true).map((icon) => icon.id);
  const stale = alternates.filter(smallSetProblem);
  if (stale.length > 0) {
    const primary = icons.find((icon) => icon.primary === true).id;
    const work = mkdtempSync(join(tmpdir(), "app-icons-"));
    try {
      // actool draws the only full squares: ictool exports have rounded, transparent corners.
      execFileSync("xcrun", [
        "actool", ...[primary, ...stale].map((id) => join(resourcesDir, `${id}.icon`)),
        "--compile", work, "--platform", "iphoneos", "--minimum-deployment-target", "18.3",
        "--target-device", "iphone", "--target-device", "ipad",
        "--app-icon", primary, ...stale.flatMap((id) => ["--alternate-app-icon", id]),
        "--output-partial-info-plist", join(work, "Info.plist"),
      ], { stdio: "pipe" });
      for (const id of stale) {
        execFileSync(join(__dirname, "actool"), ["export", join(work, "Assets.car"), assetsDir, id], { stdio: "inherit" });
        const path = join(assetsDir, `${id}Small.appiconset/Contents.json`);
        const contents = JSON.parse(readFileSync(path, "utf8"));
        contents.info.source = artworkHash(id);
        writeFileSync(path, `${JSON.stringify(contents, null, 2)}\n`);
      }
    } finally {
      rmSync(work, { recursive: true, force: true });
    }
  }
  removeStaleSets("Small.appiconset", new Set(alternates.map((id) => `${id}Small.appiconset`)));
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

  const manifest = readManifest();
  const icons = validateManifest(manifest);

  if (flags.check) {
    syncProjectAlternates(icons, true);
    checkPreviews(icons);
    for (const icon of icons.filter((icon) => icon.primary !== true)) {
      const problem = smallSetProblem(icon.id);
      if (problem) fail(`${problem} — run \`pnpm app-icons\``);
    }
    console.log(`app-icons: ${icons.length} icons across ${manifest.categories.length} categories OK`);
    return;
  }

  syncDevIcon(icons);
  syncProjectAlternates(icons, false);
  syncPreviews(icons);
  syncSmallSets(icons);
  runXcodeGen();
  console.log(`app-icons: synced ${icons.length} icons across ${manifest.categories.length} categories`);
}

main();
