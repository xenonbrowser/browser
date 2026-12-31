#!/usr/bin/env node
// Runs the pinned XcodeGen (scripts/pinned-releases.cjs). Contributors run `pnpm xcodegen generate` and CI runs it in
// .github/actions/setup-ios.
const { execFileSync } = require("node:child_process");
const { existsSync, readFileSync, writeFileSync } = require("node:fs");
const { join } = require("node:path");
const { install } = require("./pinned-releases.cjs");

if (require.main === module) {
  try {
    const root = join(__dirname, "..");
    process.chdir(root);
    const { settings, targets, configFiles } = require("./lib/features.mjs").buildFeatures({ generate: true });
    const binary = install("XcodeGen");
    execFileSync("scripts/third-party.sh", ["--build"], { stdio: "inherit", cwd: root });
    // Derive the separately provisioned CloudKit Dev profile from the ordinary
    // development entitlements. Neither distribution nor normal Dev selects it.
    if (existsSync("Config/Development.entitlements")) {
      const base = JSON.parse(execFileSync("plutil", ["-convert", "json", "-o", "-", "Config/Development.entitlements"]));
      execFileSync("plutil", ["-convert", "xml1", "-o", "node_modules/.cache/ReportCloud.entitlements", "-"], {
        input: JSON.stringify({
          ...base,
          "com.apple.developer.icloud-container-identifiers": ["$(XENON_REPORT_SYNC_CONTAINER)"],
          "com.apple.developer.icloud-container-environment": "Development",
          "com.apple.developer.icloud-services": ["CloudKit"],
        }),
      });
    }
    // Xcode's script sandbox grants individual files. Derive those paths from the copy manifest.
    const inputs = new Set(["scripts/third-party.sh", "scripts/third-party-bangs.js", "scripts/third-party.json", "package.json"]);
    const { packages, filters, adultSites } = require("./third-party.json");
    const bundle = "$(TARGET_BUILD_DIR)/$(UNLOCALIZED_RESOURCES_FOLDER_PATH)";
    const outputs = ["$(SRCROOT)/.build/FilterLists", `${bundle}/FilterLists/catalog.json`];
    for (const { id, defaultOn } of filters) {
      if (defaultOn) outputs.push(`$(SRCROOT)/.build/FilterLists/${id}.txt`, `${bundle}/FilterLists/${id}.txt`);
    }
    if (adultSites) {
      outputs.push("$(SRCROOT)/.build/AdultSites", `$(SRCROOT)/.build/AdultSites/${adultSites.id}.txt`, `${bundle}/AdultSites.txt`);
    }
    for (const { package: name, files, destination, rules, bangs } of packages) {
      inputs.add(`node_modules/${name}/package.json`);
      for (const file of files) {
        inputs.add(`node_modules/${name}/${file}`);
        outputs.push(`${bundle}/${join(destination, file.split("/").pop())}`);
      }
      if (rules) {
        inputs.add(`node_modules/${name}/${rules}`);
        // third-party.sh reads the same paths and stops at a reference to another host.
        for (const url of require(`${name}/${rules}`).references) {
          inputs.add(`node_modules/${name}/${new URL(url).pathname.split("/").slice(4).join("/")}`);
        }
        outputs.push(`${bundle}/${destination}/Rules.json`);
      }
      if (bangs) {
        for (const list of ["bangs.json", "kagi_bangs.json"]) inputs.add(`node_modules/${name}/${bangs}/${list}`);
        outputs.push(`${bundle}/${destination}/Bangs.json`);
      }
    }
    writeFileSync(join(root, "node_modules/.cache/third-party.json"), JSON.stringify({
      configFiles,
      settings: { base: settings },
      targets: { ...targets, Xenon: { ...targets.Xenon, preBuildScripts: [{
        name: "Bundle third-party resources",
        script: 'scripts/third-party.sh --copy "$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH"',
        basedOnDependencyAnalysis: false,
        inputFiles: [...inputs].map(path => `$(SRCROOT)/${path}`),
        outputFiles: outputs,
      }] } },
    }));
    execFileSync(binary, process.argv.slice(2), { stdio: "inherit", cwd: root });
    // XcodeGen also lists the local package as a file named after this checkout's folder, so each checkout would
    // generate a different project. Xcode finds the package without that entry.
    const project = join(root, "Xenon.xcodeproj/project.pbxproj");
    let contents = readFileSync(project, "utf8");
    const [, folder] = contents.match(/^\t+(\w{24}) .*isa = PBXFileReference;.* path = \.; sourceTree = SOURCE_ROOT; \};$/m) ?? [];
    if (folder) contents = contents.split("\n").filter(line => !line.includes(folder)).join("\n");
    // XcodeGen expands excluded folders to their current files. Xcode treats each explicit folder as
    // one item, including changelog pages generated after this step. Only the resource phase copies it.
    contents = contents.replace(/membershipExceptions = \(\n([\s\S]*?)\n\t+\);/g, (block, entries) => {
      const paths = entries.split("\n").map(line =>
        line.replace(/^(\s*)"?(Resources\/(?:Changelog|PageScripts))\/.*,$/, "$1$2,"));
      return block.replace(entries, [...new Set(paths)].join("\n"));
    });
    writeFileSync(project, contents);
    // XcodeGen sorts argument keys. Keep each test default beside its value until
    // the scheme is generated, then give UserDefaults two separate arguments.
    const scheme = join(root, "Xenon.xcodeproj/xcshareddata/xcschemes/Xenon.xcscheme");
    const xml = readFileSync(scheme, "utf8");
    writeFileSync(scheme, xml.replace(
      /(\n +<CommandLineArgument\s+argument = ")(-xenon\.filters\.\w+) (\d+)("\s+isEnabled = "YES">\s+<\/CommandLineArgument>)/g,
      "$1$2$4$1$3$4"));
  } catch (error) {
    if (error.status == null) console.error(error.message);
    process.exit(error.status ?? 1);
  }
}
