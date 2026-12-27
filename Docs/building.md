# Building Xenon

Xenon Browser is a SwiftUI and WebKit browser for iPhone and iPad. Its iOS bundle identifier is `dev.kil.xenon`.

Before changing a native interface, follow the [shared Xenon UI rules](../XenonApp/AGENTS.md).

## Build

Requirements: macOS with Xcode 27.3 (the version `.github/actions/setup-ios` pins for CI), the Node version in
`.node-version` and pnpm. The project builds in Swift 6 language mode and requires iOS or iPadOS 18.3 or later.

Main and manual tests and TestFlight Internal builds use GitHub's free `xcode-27` Mac. Releases build on the
[paid `xcode-27-xlarge`](releasing.md#the-paid-mac). The merge queue and release fallback use GetMac's
`getmac-golden-gate-rc` image for all devices. GetMac
requires the organization's `Default` runner group to allow public repositories.
Only GetMac jobs remove the `registry.npmjs.org` override from `/etc/hosts` and flush DNS before checkout
because GetMac's cache sends Brotli that pnpm can't decode.

`Xenon.xcodeproj` is generated from `project.yml` by [XcodeGen](https://github.com/yonaskolb/XcodeGen). Its version is
pinned in `scripts/pinned-releases.cjs`, which downloads and checks that release on first use, so a Homebrew XcodeGen is not
needed:

```sh
pnpm install --frozen-lockfile
pnpm xcodegen generate
open Xenon.xcodeproj
```

The project uses the repository's own `Package.swift` as a local package. That file is the only place that lists `XenonCore`'s
dependencies and pins their revisions. App code and hosted tests can import any of them, such as `FeedbackIntakeClient`,
without another entry in `project.yml`.

Build on Apple silicon with [rustup](https://rustup.rs/) on PATH. Before Xcode resolves dependencies,
`pnpm xcodegen generate` runs `scripts/third-party.sh --build`. Cargo uses `rust-toolchain.toml` and the
locked dependencies in `Core/AdblockFFI/Cargo.lock` to build `.build/AdblockFFI.xcframework` for iOS,
the simulator and macOS package tests. Run the same script after changing the bridge or deleting
`.build` before using Xcode or SwiftPM directly. The local test runner and pre-push hook run it automatically.

Run the frozen install before Xcode builds and Swift package tests, including after a dependency change.
New T3 Code worktrees run `pnpm install --frozen-lockfile` automatically. They don't build the app or the Rust bridge.
Xcode bundles the Public Suffix List, Dark Reader, Consent-O-Matic, its offline rules and license texts from the
frozen install. To update the Public Suffix List or Consent-O-Matic, change its Git commit in `package.json`, then
run `pnpm install` and `pnpm xcodegen generate`. The app gets every rule in the extension's own `rules-list.json`,
so that list decides which rules ship. Some rules only accept, and `CookieAnswers.swift` refuses to press those
buttons. `testNoBundledRuleAcceptsOptionalCookies` tries every bundled rule. Xenon uses the extension's source modules
directly, so `pnpm-workspace.yaml` excludes its build tools. The hoisted layout keeps package files at the paths
declared to Xcode's script sandbox.

To credit a component in Settings › About › Acknowledgements, add it to `XenonApp/Resources/Acknowledgements.json`
and list the files to copy from its package in `scripts/third-party.json`. Run `pnpm xcodegen generate` to update
the build phase's inputs and outputs. Keep third-party sources and license texts out of Git.
For a Dev-only dependency, isolate its credits and license in the same gate as the dependency. For example,
Sync lists `SyncAcknowledgements.json` and the pinned package's `ISC.json` as separate project resources.
A fix a package needs before its next release is a small `pnpm patch` in `patches/`, which the install applies.
`patches/darkreader.patch` lets components that share a stylesheet share its dark copy. Delete a patch, and its line in
`pnpm-workspace.yaml`, once a release has the fix.
Bangs come from Kagi's open list, pinned as `kagi-bangs`. `scripts/third-party-bangs.js` rewrites it into
`KagiBangs/Bangs.json` during the build and stops when a bang Kagi keeps for itself appears in it. To update the list,
change the pinned commit in `package.json`, then run `pnpm install` and `pnpm xcodegen generate`.
The same build step downloads the default filters into the app and caches valid copies in `.build/FilterLists/`.
The first build needs network access. Later development builds can use the cache offline. A Release build stops when a
list cannot be downloaded, because nothing says how old the cached copy is. The manifest also supplies the catalog for
Settings → Privacy & Security → Filter Lists. Optional lists download only when enabled.
The `Links` list supplies the parameters Clean Tracking Links removes. It refreshes with the others and has no row there.
To verify a built app, run `scripts/third-party.sh --check /path/to/Xenon.app`.

Commit the regenerated project with every `project.yml` change; CI regenerates it and fails when the two differ.

Choose the `Xenon` scheme and an iPhone or iPad simulator. Set your development team before installing on a physical device.

If command-line tools are selected instead of Xcode:

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
  xcodebuild -project Xenon.xcodeproj -scheme Xenon \
  -destination 'generic/platform=iOS Simulator' ARCHS=arm64 CODE_SIGNING_ALLOWED=NO build
```

Run the platform-independent tests with:

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun swift test
```

For app development follow the [native test workflow](testing.md#native-test-workflow).
It routes changes to the package, hosted app tests and UI automation using the Xenon scheme.

Turn on the pre-push hook once per clone, after `pnpm install --frozen-lockfile`:

```sh
git config core.hooksPath .githooks
```

For iOS changes the hook checks test rules and responsiveness without compiling Swift. The [merge queue](testing.md#merge-queue) builds the simulator targets and runs Swift package tests when package inputs change. Never push with `--no-verify`; fix what it reports and push again.

## Xenon Dev

Development builds for a phone use the side-by-side Xenon Dev identity in `Config/Dev.xcconfig`: bundle ID
`dev.kil.xenon.dev`, display name `Xenon Dev` and the DEV-banner icon `XenonApp/Resources/AppIconDev.icon`. Xenon Dev
keeps its own tabs, history, settings and sign-ins, so it installs beside the App Store or TestFlight app and never
replaces it. Add the xcconfig to an archive to build it. Without `MARKETING_VERSION` it falls back to
`project.yml`'s placeholder 0.1.0; `next-version` prints the patch after the newest release tag, as TestFlight Internal
builds use:

```sh
version="$(node scripts/testflight-internal.mjs next-version)" &&
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
  xcodebuild -project Xenon.xcodeproj -scheme Xenon -configuration Release \
  -destination 'generic/platform=iOS' -archivePath build/XenonDev.xcarchive \
  -xcconfig Config/Dev.xcconfig MARKETING_VERSION="$version" CURRENT_PROJECT_VERSION=<build-number> archive
```

The Xenon scheme prepares **Settings → About → Release Notes** for every Xenon Dev build. Before archiving,
it refreshes `origin/main` and the release tags. It combines the surviving notes added on main since the last
tag with this session’s changes in `changelog.d`, including pending edits and new files. The site renderer
bundles that page for offline use. Run `node scripts/release-notes.mjs --dev` to inspect the text with the local
remote-tracking branch. Use a full checkout with the frozen install and Node on the build command’s PATH.

A build without the xcconfig is Xenon Browser, `dev.kil.xenon`. The release workflow uses that identity.
`AppIconDev.icon` carries copies of `AppIcon.icon`'s layers under the
banner, because an Icon Composer icon cannot reference another's files. The Xenon Library widget's
`Extensions/WidgetArt.xcassets/Field.imageset/Field.svg` is a copy of `AppIcon.icon`'s `Field.svg`
with `width` and `height` set to 370 to [keep the download small](../AGENTS.md#app-size).
Change all three together.

The widget has no copies of the theme marks or the accent color. It draws them from the app's own catalog, at the size
it shows, because WidgetKit refuses a large image and then leaves every Xenon widget blank.

In Xenon Dev, **Settings → About → Dev Diagnostics** has two switches to test paid choices without a purchase.
**Preview Xenon Supporter** unlocks subscription features. **Preview Tip Rewards** unlocks the Opal, Alloy, Gold
and Diamond themes and app icons. Each works alone, starts off and remembers its setting across launches and
profiles. Turn both off to test the locked gallery. The previews are compiled only with `XENON_DEV` and require the
Xenon Dev bundle ID.

### Temporary features

Use a gate only when a large feature needs several PRs and a partial release would be unsafe. Explain why on the
feature ticket, create **Activate <feature> for TestFlight**, and link the remaining work as blockers
before merging the first slice. Leave fixes, independent slices, diagnostics and permanent previews alone.

Scaffold one feature from the repository root. First preview the declaration.

```sh
pnpm feature create IMPORT "Import documents" --dry-run \
  --reason "Imported documents would be unreadable until the reader lands." \
  --owner XEN-1001 --activation XEN-1002 --prerequisite XEN-1003 \
  --extension OpenLink --proof Xenon=document-import-v1 \
  --proof PlugIns/OpenLink.appex/OpenLink=open-import-document
```

Use an uppercase ID starting with a letter, then letters, digits or underscores. Give the feature a name,
the reason it needs isolation and distinct tickets for ownership, activation and each remaining prerequisite.
Repeat `--prerequisite`, `--extension` and `--proof` as needed. Each proof pairs a bundle-relative path with
bytes the real product needs. Include the app executable, each extension executable and any distinctive
dependency load names, registration strings, request paths and plist values. Choose files present in both builds.
For each image, color or data set include `--proof Assets.car=AssetName`. Never ship probe-only markers.

Repeat without `--dry-run` to write the declaration, an `exclude` decision in `Config/FeatureReleases.json` with no completed prerequisites,
a Dev settings file, a guarded package test file and the owned directories. It runs the existing XcodeGen
command. Neither command contacts Pipeline or changes release availability. Keep the ID, owner and activation
ticket stable. Unfinished work stays excluded across releases. Once all prerequisites are complete, a build
needs an explicit owner hold, activation or cancellation. Follow [TestFlight feature checks](releasing.md#testflight-feature-checks).

At a known merge commit, `node scripts/lib/features.mjs catalog` emits the import descriptor on stdout.
Schema version 1 has `schemaVersion` and `features`. Each row contains `id`, `name`, `reason`, `owner`, `activation`
and `prerequisites`, plus `resolution` for historical entries. Bind it to the source commit outside the descriptor.
New IDs start Dev only. The catalog carries no permission to enable a feature.

#### Add an implementation

Place files under `Core/Sources/Features/IMPORT/`. The directory sits outside automatic target membership.

| Directory | Build input |
| --- | --- |
| `App/` | Swift sources for Xenon |
| `Core/` | Swift sources for XenonCore, including imports, migrations and work such as network requests |
| `Resources/` | Separate asset catalogs and ordinary copied files such as JSON, text and images |
| `Extensions/OpenLink/` | Swift sources for the declared extension |

Use plain `#if XENON_FEATURE_IMPORT` **only at shared connections**, including imports, startup and task
registration, requests, UI and extension hooks. Before opening a PR, connect the shared entry point and add the first behavior test in
`Core/Tests/XenonCoreTests/IMPORTTests.swift`. Keep implementation files in the owned trees unguarded.
After edits run `pnpm xcodegen generate`. It walks nested directories, refreshes the resource inventory
in `Config/Features.json` and adds explicit project inputs and exclusions. It also refreshes ignored, guarded
copies of package sources under `Core/Sources/XenonCore/GeneratedFeatures/`. SwiftPM does not inherit the
project's file exclusion list. Edit only the originals. A new file outside target membership stays out until generation.

Use unique basenames for project inputs. A copied folder, symlink, package resource, embedded binary, plist
or entitlement in the owned directories fails generation. Use an isolated catalog rather than adding an asset
to a shared one. For a shared plist string, substitute a value such as `$(XENON_IMPORT_CAMERA_USE)` and
set it only in `Config/IMPORT.xcconfig`. The empty substitution must be safe. A new required key, signing
capability or unconditional package link needs separate isolation before it can be used. Keep framework imports
inside owned sources. The older Sync gate uses explicit guards, resource basenames and its reviewed
[Dev-only linker settings](accounts.md#check-a-release-candidate).

Distribution defaults contain no pending features. Dev uses `-xcconfig Config/Dev.xcconfig` even in Release.
The simulator runner uses `Config/DevFeatures.xcconfig` to retain the test identity. For a local combination,
write a separate override and use it instead of either Dev override. IDs are exact, order-independent and
checked against pending declarations. An empty `select` selects none. With no arguments `swift-flags` retains
the full Dev test selection.

```sh
pnpm xcodegen generate
node scripts/lib/features.mjs check origin/main
node scripts/lib/features.mjs select IMPORT > .build/Selection.xcconfig
# Pass -xcconfig .build/Selection.xcconfig to xcodebuild, then verify that product.
node scripts/lib/features.mjs inspect "$APP" selected IMPORT
xcrun swift test $(node scripts/lib/features.mjs swift-flags IMPORT) --filter IMPORTTests
node --test scripts/feature-products.test.mjs
pnpm test --dry-run
```

PR CI checks registration, intent, history and the generated conditions without building the app. The merge
queue checks the regenerated project. Changes under the feature root select both Swift package tests and the
disposable product suite, which runs the app and extension and inspects signed fixture products. Commit the
regenerated settings, project and resource inventory with the declaration.

For the actual feature, compare `xcodebuild -showBuildSettings` and both products from the same commit. Run
`node scripts/lib/features.mjs inspect "$APP"` on each built `.app` (for an existing archive use
`$ARCHIVE/Products/Applications/Xenon.app`). It reports observed bytes, SHA-256 digests of the probed binaries
and matching resource paths for each ID, independent of release intent. Every probe must agree with the expected
presence. A mixture, missing executable or missing feature is a failure. Check signed entitlements with
`codesign -d --entitlements -` on each signed product and inspect compiled assets separately. Record the
commit, evidence and focused behavior tests in the PR. This check does not authorize an archive or upload.

**Graduate a feature outside Pipeline** only after all prerequisites and explicit owner approval. In the activation PR remove every temporary
guard for that ID, move its owned inputs out of the temporary tree into the normal targets and keep its declaration and probes.
Add `"resolution":{"outcome":"activated","approval":"<owner decision reference>","evidence":"<production behavior proof>"}`
to the declaration, set its release decision to `include` and add a visible entry in
`changelog.d/<activation ticket>.json`. Regenerate, repeat the checks above and prove production behavior with
the override absent. Close the activation ticket only after verification on main.

**Cancel** by removing the implementation, guards and all dedicated inputs, keeping the exclusion decision and
recording a resolution with outcome `cancelled`, the decision reference and removal evidence. Regenerate and
prove absence in both builds. In either case generation removes just that gate. Keep the resolved record as
history, including the original file names and probes. Never reuse its ID.

#### Retire a shipped flag

For a Pipeline-managed feature, keep the guard until its build is in public TestFlight or
on the App Store. Start a
separate cleanup PR from fresh `origin/main` only after the owner reviews the Pipeline cleanup
ticket. This procedure is for a scaffold created above. A legacy layout needs a manual migration.
Leave held features, including Sync, alone.

Run from a clean checkout with dependencies and the pinned XcodeGen installed. Outside Actions,
supply `PIPELINE_ORIGIN` and a repository-scoped `PIPELINE_TOKEN` with release access through the
operator’s secret manager. The command only reads Pipeline. Never paste its private responses into Git.

```sh
pnpm feature retire IMPORT --dry-run
pnpm feature retire IMPORT --apply <digest-from-preview>
```

The preview shows the full patch. Stop there to cancel. Check the cleanup ticket, Distribution
decision, public build number and selected source against Pipeline. The CLI checks the Apple build,
frozen snapshot and verified archive receipt, regenerates in a disposable directory, and reads the
decision again before applying the reviewed patch. A changed base, revision, hold, local edit or
different patch invalidates the preview. If a source is ambiguous, simplify the reported guard to
a standalone `#if XENON_FEATURE_IMPORT` in a separate reviewed change, then preview again.

Review the enabled branches, package imports, extension membership, resources and promoted
substitutions. Check that only the selected temporary condition and its obsolete fallbacks disappear.
Keep the historical declaration, probes, approved page IDs, page guards, first introductions and
note sources. The resolved ID stays reserved. Confirm new editions omit its launch and use the
original dispatch and selected SHAs with their original snapshots to verify older builds.

Compare the selected product before cleanup with a clean build without the flag after cleanup.
Run the same behavior tests and product inspection above, compare copied files and linked dependencies,
and verify independent flags both ways. Include the evidence in the PR. Commit the complete generated
patch, including the cleanup ticket’s skip fragment. Do not mix in unrelated edits.

Immediately before enqueueing the reviewed PR, fetch main and run these commands on the clean PR head.

```sh
git fetch origin main
pnpm feature retire IMPORT --verify origin/main
```

Require a match with the exact reviewed head and current Pipeline revision. Repeat after any change.
Keep this check outside Actions. Never auto-merge a cleanup. Until merge, the owner can roll back
availability or place a hold in Pipeline. Stop, dequeue any pending cleanup and discard the proposal.
Only resume with a fresh preview and review after the owner restores Distribution.

After the merge, verify the commit on main. The authorized operator imports the **merged default
branch** manifest in Pipeline against the fresh revision. Confirm the flag is retired, cleanup is
archived and historical receipts remain readable. A failed import or racing rollback needs
reconciliation before another build. Never reuse the ID or rewrite old approvals or publications.

## Alternate app icons

For each `.icon`, `actool` adds three 1024 px bitmaps that only iOS versions before 26 draw, at 180 px or less. They
would make up about half of the download. Release builds replace them with small ones and keep the icon stack that
iOS 26 and later draw:

- `pnpm app-icons` exports `<IconId>Small.appiconset` for each alternate, in light, dark and tinted at 120, 152, 167
  and 180 px, from the full squares `actool` draws. Each set records the hash of its `.icon`, as
  each Settings preview does. `pnpm app-icons --check` fails when a set is missing, out of date or belongs to no icon,
  and when `AppIconDev.icon` no longer matches `AppIcon.icon`. Only outdated small sets are exported again.
- `project.yml` points `ASSETCATALOG_EXEC` at `scripts/actool`. It runs the real `actool`, then
  `scripts/app-icon-bitmaps.m` compiles the small sets twice, with the 120 and 180 px sizes for iPhone and the 152 and
  167 px sizes for iPad, and puts those bitmaps under the alternates' names. `actool` would give every device all four
  sizes. The primary icon keeps its 1024 px bitmaps, which the App Store needs.
- The **Check alternate app icons** build phase stops the build before signing when an alternate has no icon stack,
  lacks a bitmap for a device or has one that device never shows.

The step edits the catalog with CoreUI, a private framework of macOS. It runs only on the Mac that builds, and nothing
from it ships. If a new Xcode changes the format, the build fails with an `error: app icons:` message.

Debug builds skip the step. Pass `SHRINK_APP_ICONS=YES` to `xcodebuild` to include it, for example to measure a simulator
build. To inspect a built app, run `scripts/actool check /path/to/Xenon.app`. Changes to the step are tested by
`node --test scripts/app-icon-bitmaps.test.mjs`.

`pnpm app-icons` also draws the Light and Dark previews in Settings, `<IconId>Preview.imageset`, as quality 90 HEIC.
`--check` refuses a PNG preview.

### Retire the small icons with iOS 18

Everything in this section except the previews exists for iOS 18. Keep it until `deploymentTarget` in `project.yml` is
iOS 26.0 or later, then remove it in the PR that raises the target:

1. Compile the catalog with the new target and without `scripts/actool`. Look for 1024 px bitmaps of an alternate with
   `xcrun assetutil -I <Xenon.app>/Assets.car`. With Xcode 27.3 they are still there at a target of 26.0. While they are,
   keep `scripts/actool` and have it only remove them, or the download roughly doubles.
2. Delete the `<IconId>Small.appiconset` sets (5.2 MB in Git), and `syncSmallSets` and `smallSetProblem` in
   `scripts/app-icons.cjs`.
3. Once `actool` leaves the bitmaps out, delete `scripts/actool`, `scripts/app-icon-bitmaps.m` and
   `scripts/app-icon-bitmaps.test.mjs`. In `project.yml`, delete the `SHRINK_APP_ICONS` and `ASSETCATALOG_EXEC` settings and
   the **Check alternate app icons** phase.
4. Search the repository for those names and remove what is left in CI, the test selection, `AGENTS.md` and this page.
5. Measure the [app size](../AGENTS.md#app-size) and look at every alternate on the Home Screen of the oldest iOS the
   app still supports.
