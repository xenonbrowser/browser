# Xenon Browser

Xenon Browser is a SwiftUI and WebKit browser for iPhone and iPad. Its iOS bundle identifier is `dev.kil.xenon`.

Before changing a native interface, follow the [shared Xenon UI rules](XenonApp/AGENTS.md).

## What works

- Scrollable horizontal tabs on wide windows and a full-screen overview with in-memory page previews for switching, closing, or splitting tabs
- A bottom address bar on both Duo displays, movable to the top per layout, with the buttons in a pill on either side or in a bar along the bottom
- An editable address bar that shrinks in place while reading, with suggestions from open tabs, bookmarks, history, past searches and the search engine
- Light and dark appearances, saved shortcuts, and native settings for the toolbars, the page menu and each layout
- Multiple persistent tabs and non-persistent private tabs
- Two live pages on an unfolded Duo or wide iPad, with panes arranged around an active fold
- Address/search field with HTTPS-first navigation and common local `!bangs`
- DuckDuckGo on a new install, with Kagi recommended: Kagi's suggestions and bangs, a Session Link kept in the keychain that signs private tabs in, and Summarize and Translate with Kagi in the page menu
- Configurable WebKit filters for ads, trackers, badware and annoyances. Xenon compiles selected lists on the device
  and checks for updates about once a day.
- Website Settings for each site (content blockers, dark page, zoom, desktop site), standard/aggressive modes, script blocking, and fingerprint hardening
- Bookmarks with HTML import and export, favorites, a reading list, local history, tab groups, downloads, search-engine choice, share sheet, and find/reload/back/forward basics
- Private tabs that can lock behind Face ID, Touch ID or the passcode
- A site's own bars kept below the camera on the outer display
- Open Links in Apps: a tapped link stays in Xenon unless you let it leave. Xenon asks once per site (Open Once, Always
  Open, Never) for an app it offers, remembers the answer per site and per link scheme, and lists them in Settings.
  A link from another app follows the answer remembered for its site.
  `scripts/link-apps.cjs` builds the list of apps on offer from `scripts/link-apps.txt`
- No analytics, accounts, first-party ads, or Google service dependency
- Privacy manifest, core tests, and routed GitHub Actions CI

## Engine choice

The worldwide build uses `WKWebView`. Apple App Review Guideline 2.5.6 requires WebKit for ordinary browser apps. Apple allows alternative engines only through special regional entitlements (currently the EU and, with different limits, Japan), and Chromium documents iOS Blink as experimental/analysis-only.

For that reason, Blink is **not** hidden behind a fake setting in this project. A real Blink edition would require a separate BrowserEngineKit host plus rendering, networking, and content extensions; Apple approval; an engine security program; and region-specific distribution. See [ENGINE.md](ENGINE.md) for the practical path.

## Build

Requirements: macOS with Xcode 27.2 (the version `.github/actions/setup-ios` pins for CI), the Node version in
`.node-version` and pnpm. The project builds in Swift 6 language mode and requires iOS or iPadOS 18.3 or later.

Main and manual tests use GitHub's `xcode-27` image. The merge queue and release fallback use GetMac's
`getmac-tahoe-rc` image, which requires the organization's `Default` runner group to allow public repositories.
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

Build on Apple silicon with [rustup](https://rustup.rs/) on PATH. Before Xcode resolves dependencies,
`pnpm xcodegen generate` runs `scripts/third-party.sh --build`. Cargo uses `rust-toolchain.toml` and the
locked dependencies in `Core/AdblockFFI/Cargo.lock` to build `.build/AdblockFFI.xcframework` for iOS,
the simulator and macOS package tests. Run the same script after changing the bridge or deleting
`.build` before using Xcode or SwiftPM directly. The local test runner and pre-push hook run it automatically.

Run the frozen install before Xcode builds and Swift package tests, including after a dependency change.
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
The same build step downloads the default filters into the app and caches valid copies in `.build/FilterLists/`.
The first build needs network access. Later builds can use the cache offline. The manifest also supplies the
catalog for Settings → Privacy & Security → Filter Lists. Optional lists download only when enabled.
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

For app development follow the [native test workflow](#native-test-workflow).
It routes changes to the package, hosted app tests and UI automation using the Xenon scheme.

Turn on the pre-push hook once per clone, after `pnpm install --frozen-lockfile`:

```sh
git config core.hooksPath .githooks
```

For iOS changes the hook checks test rules and responsiveness without compiling Swift. The [merge queue](#merge-queue) builds the simulator targets and runs Swift package tests when package inputs change. Never push with `--no-verify`; fix what it reports and push again.

CI (`.github/workflows/ci.yml`) runs on every pull request, in the merge queue, on every push to `main` and on manual dispatch. It routes each change through `.github/ci-suites.json`, following the shared [CI contract](https://github.com/MaudeCode/.github/blob/main/CI.md): documentation-only PRs run no suite, app changes run the `ios` suite (a simulator build, the affected tests and Swift package tests for package changes in the [merge queue](#merge-queue), full verification on `main`), routing scripts, the suites file, release workflows and the Git hook run the `tooling` suite, the iOS verify workflow and its setup run the `ios` suite, and the CI workflow, shared setup, test configuration and toolchain run every suite. A change to the suites file is also routed by the file on `main` and runs the suites either version selects, so it cannot skip a suite by editing a rule. Every tracked path must match a rule: a path no rule names fails the routing test. A manual run on main runs every suite. `CI Gate` reports whether the selected suites passed and is the check `main` requires.

### Native test workflow

Run the tests for what you are changing with **`pnpm test:focus`**, from the repository root. The
[merge queue](#merge-queue) runs the whole affected selection before a PR lands, so don't repeat it locally. Preview it with `pnpm test --dry-run`.
The shared agent wrapper leases named simulators through Simlock. Keep one worker and one destination
at a time per checkout. Independent checkouts can use separate leases concurrently.
The defaults are iPad Pro 11-inch (M5) and iPhone 18 Pro. Only set `XENON_IPAD` or
`XENON_IPHONE` to pin a device already leased to this job.

| Need | Command |
| --- | --- |
| One package behavior | `xcrun swift test --filter BrowserMenusTests/settingsSearchFinds` |
| Responsiveness checks and package tests | `pnpm test:fast` |
| The affected selection the merge queue runs | `pnpm test` (also `pnpm test:affected`) |
| One hosted method | `pnpm test:focus XenonTests/BrowserSessionTests/testLaunchDoesNotReadTheLibraryOnMain` |
| One UI feature | `pnpm test:focus XenonUITests/EdgeToolbarUITests` |
| All hosted tests or all UI tests on iPad | `pnpm test:integration` or `pnpm test:ui` |
| iPhone responsiveness selection | `pnpm test:phone` |
| Interrupted iPhone selection | `pnpm test:phone XenonUITests/XenonUITests/testReturnOpensTheCompletedLocalService` |
| Explicit complete local regression | `pnpm test:full` |
| Inspect outcomes, skips, failures and slowest cases without launching anything | `pnpm test:health path/to/tests.xcresult` |
| Rebuild and rerun failed methods on the original simulator model and runtime | `pnpm test:failed path/to/tests.xcresult` |

`test:focus` takes one or more Xcode identifiers. Quote Swift Testing signatures containing parentheses.
For a package failure use `xcrun swift test --filter` with the failed test name. Verify it actually ran.
Keep the first failure and the focused rerun as separate evidence. If the runner failed before identifying a
test, diagnose the build, simulator or crash log first. The rerun command refuses an empty selection.

For an interrupted run, read the original selection in `run.json` and the completed cases in
the result bundle. Pass only the missing selectors to `pnpm test:focus` for iPad or
`pnpm test:phone` for iPhone. Without selectors the phone command runs the entire phone selection.

The default command compares the merge base with `origin/main` to this checkout, including staged,
unstaged and untracked work. It uses the CI paths and the feature owners in `scripts/xenon-tests.mjs`.
All native plans run the responsiveness checks. Local and merge queue Swift package tests run for changes to
`Core/`, `Package.swift` or `Package.resolved`. The queue also runs them if it cannot compare the base.
Changes to the responsiveness checker and third-party bundle test run their Node checks without
adding simulator targets. The merge queue always builds the app and the simulator tests for an iOS PR.

- A change to an XCTest method selects that method. A class helper selects the methods that call it,
  including through other helpers. Changes to class setup or unsupported declarations keep suite
  coverage. Swift Testing suites retain their package or app-hosted coverage.
- A change to a helper in `BrowserUITests.swift` also finds callers in unchanged suites. Up to eight
  callers run directly. Larger sets sample two distinct classes in file order and keep matching
  iPhone journeys. Direct test edits always add their own coverage. Name matching can include extra callers.
- Shared UI launch setup selects critical UI journeys. The app-hosted browser fixture selects hosted
  checks. Common app code, shared page origins and unmapped native inputs use targeted smoke tests
  for launch, held storage, privacy, navigation, tabs, typing and Return across the relevant devices.
  Unmapped paths appear in the preview. The preview keeps the tests selected by other changes.

A UI test is then left out if `main`'s [recording](#hosted-regression) shows that it ran none of the changed code
(XEN-500). This applies only to tests listed for a changed Swift file in `XenonApp/` or `Core/Sources/`. The preview
names the tests it left out and the recorded commits. A file keeps its whole list when the recording can't answer:

- The file is new or deleted.
- No recorded test ran one of the changed lines, or either line around added code. A stored property is one example.
- A changed line is different in the recorded commit, or that commit can't be fetched.

A test missing from the recording always runs. So do app-hosted tests, tests the PR edits and the smoke tests for
unmapped inputs. `pnpm test` downloads each shard's newest recording from `main` with `gh` and keeps it in
`~/Library/Caches/xenon-ui-coverage`. Without GitHub it uses the saved copies, and without those it runs every listed
test. The merge queue applies the same rule. Releases don't, because nothing tests the app after them.

Aim for ordinary PR validation under ten minutes. Check the preview against the actual change.
Add a focused reproduction and an owner mapping for any missing behavior. For high-risk changes
such as privacy boundaries or session restoration, explicitly exercise the affected failure modes
on the relevant devices. Keep all required device approvals. Main retains full regression.

A checkout serializes native commands and retains one incremental DerivedData tree. Local simulator
runs build once for a generic arm64 simulator with `build-for-testing`. The build slot is released
before `test-without-building` requests a lease for each selected destination. Another checkout can
compile while tests run. Explicit focus, failed-only and full commands always execute.

The local test queue prefers iOS 27.3 when installed for the requested model. Explicit runtime
requests and retries keep their original runtime. Simulator runners start one at a time and can
execute concurrently once ready. Use `test-pool timings` to check startup delays, `appStalls` and
`springboardStalls`.

Two idle timeouts for Xenon or two for SpringBoard in the same local UI test interrupt that run.
One timeout from each process does not trigger recovery. The queue releases
the device and Xenon retries just that method once on a fresh matching lease using the same build.
The original bundle and its adjacent `.springboard.json` file identify the interruption. Record both
attempts. When other tests were selected, the runner checks the original bundle for failures
before continuing unrun cases. An unreadable partial batch, another stall or a failed retry
requires investigation. Hosted CI and release runs use their own retry policy.

Each simulator run prints a fresh directory under `.build/xenon-results/` containing the Xcode result bundle,
`run.json` (build commit, working tree state, destination and selection) and `results.json` (devices and cases).
`xctestrun` identifies the build shared by the selected destinations and `checkout` records
the source state at each invocation. Use a clean, stable checkout for evidence tied to a commit.
Failed UI tests attach browser state, orientation and whether a local fixture was active. The runner includes
failure messages from individual Swift Testing argument cases. Use the bundle's activity log to distinguish launch, input, fixture response and rendering failures. A reported
fixture timeout with zero requests means the server never recorded a complete request. Check the app and
navigation before changing the fixture. Pass multiple single-device bundles to `test:health` to see
repeated cases with failures or skips grouped by model and runtime. They may span different commits, so
check the run metadata before drawing conclusions. Keep result bundles local.

`pnpm test` reuses passing methods from a clean checkout while their result bundles exist.
An edit to another ordinary XCTest method can keep an unchanged method's result on the same
destination. Editing app code, a fixture or a helper invalidates the shared evidence. Suite selectors
require identical inputs. Dirty checkouts, forced remote runs, missing results and toolchain or runtime
changes require fresh evidence. Failed and skipped methods never count as cached passes. Root docs,
`Docs/`, release fragments and site changes alone do not invalidate tests. Record the original commit
printed for reused results. CI must pass on the current commit.

#### Merge queue

PR runs check the tooling, the site and the release note. They never build the app. GitHub's merge queue builds the
app once on GetMac, on the commit that will land, and runs the tests `pnpm test` selects for the PR, on iPad and
iPhone, in the same job (`ios / build and affected tests`, XEN-501 and XEN-503). It then squashes the PR into `main`.
Building and testing after every push would spend GetMac minutes on commits that a later push replaces.

To keep the job short, it boots the simulators the selected tests need while the app builds, and it restores the
compiled ad blocker and icon catalog from caches that `main` writes. The icon and bundle script tests run only when a
PR touches `XenonApp/Resources/`, `project.yml` or those scripts. `main` always runs them (XEN-508).

A change that selects no simulator test is only built. The job also compares the built app with its
[recorded size](AGENTS.md#app-size). Failed tests get the same focused retries as
[hosted regression](#hosted-regression). Download `xenon-regression-0-*` for the results.

Add a PR to the queue once its own checks pass, with the head commit you checked. GitHub refuses if the PR has moved
on. `gh pr merge` can't queue it: it asks for auto-merge, which this repository has turned off (XEN-506). Never use
`--admin`, which skips the queue.

```sh
gh api graphql -f pr="$(gh pr view <number> --json id -q .id)" -f head=<sha> -f query='
  mutation($pr: ID!, $head: GitObjectID!) {
    enqueuePullRequest(input: {pullRequestId: $pr, expectedHeadOid: $head}) { mergeQueueEntry { state position } }
  }'
```

A PR whose build or tests fail leaves the queue without merging. Fix it,
rerun the failed tests locally, push and queue it again. A job that never got a runner can be queued again as it is.
A change to a workflow file cannot merge while a release runs, even if it was queued first.

#### Hosted regression

Ordinary PRs use focused local tests and the [merge queue](#merge-queue). Never dispatch a full branch regression
as a PR check. Manual dispatch outside main requires an explicit request for that diagnostic
and `branch_regression=true`. Scheduled and manual runs on main need no extra input.

Every push to `main` runs full simulator regression on five GitHub-hosted Macs, even for notes-only
commits that might be selected for release. One push run tests at a time and always finishes. Pushes that arrive
meanwhile wait, and only the newest of them runs next (XEN-503). The suite router
compares against the last successful run so changes from skipped runs carry forward. Manual dispatches,
including the daily full CI run through GitHub Scheduler, and manual reruns have independent concurrency groups.
When GitHub drops a shard without ever giving it a runner and nothing else failed, the CI runner retry
workflow reruns only the missing shards on the same commit, up to six attempts in all, even if `main` has moved on
(XEN-509). A job that ran and failed is never retried. The next push waits for the missing shards before it asks for
Macs, for up to five hours, so the two never compete.
The merge queue runs one GetMac job per PR. Simulator builds target arm64
on Apple silicon. No simulator job gets signing credentials.

On GitHub, four Macs split the iPad UI classes by test count and a fifth runs the iPhone selection
independently. On GetMac, three Macs split iPad classes by estimated runtime. The runner multiplies
each class's current test count by its measured average seconds per test. New classes use the overall
average. The third Mac also runs the iPhone selection.
Both plans reserve room for app-hosted iPad tests before the address journeys on the first Mac and
for Swift package and static checks on the second Mac. An unfamiliar
class layout sends the entire UI target to the second Mac so a new test cannot disappear from coverage.
Each job keeps its own build products. See the `xenon-regression-*` artifacts for the selected tests,
results and result bundles from each attempt.

The five GitHub Macs also build with coverage and record which app code each UI test runs. Every launch in
`BrowserUITests.swift` keeps its own LLVM profile, and the shard turns them into a small `xenon-coverage-*`
artifact, kept for 30 days: `ui-coverage.json` lists the commit, device and, for each UI test, the line ranges of
`XenonApp/` and `Core/Sources/` it ran across all its launches and retries. App-hosted tests share one process, so
they are not in it, and neither is a test that never passed. A profile that cannot be read leaves a warning and never
fails the shard. PR CI, releases and local runs build without coverage. `pnpm test` and the merge queue use the map to
[leave out tests](#native-test-workflow). Download one with
`gh run download <run> --repo xenonbrowser/browser --pattern 'xenon-coverage-*'`.

A stock iOS simulator's first boot starts about 280 processes, enough to keep a 3-core hosted Mac fully
busy for a whole shard (XEN-320). Before booting, each shard turns off the services the tests don't use
with the pinned [simslim](https://github.com/mobai-app/simslim) and `scripts/simslim.json`, then loads
one loopback page in Safari. A test that needs a service the profile turns off adds it to the profile's
`except` (a category) or `keep` (a launchd label).

A failed simulator test gets at most two more attempts on the same device and build. Each attempt
selects only the methods that just failed. A warning identifies the retries and the original failure
remains in the results. A retried method that now skips its device check ends its retries: the first
attempt failed before reaching the check. If XCTest crashes or times out while preparing to run tests,
or the simulator's launch service dies while starting the test runner (`Mach error -308`), and that
system failure is the sole result (whether or not a crash report includes a symbolicated
`handleStalledWait:` frame), CI relaunches once on the same simulator. No completed test repeats.
Missing results, missing selectors, other infrastructure errors and exhausted retries fail the job.
The phone selection and other Macs still report their own results after an iPad failure.

The release preflight reuses a successful `ios / native regression` check on the exact release commit on `main`
and then runs no tests. Otherwise the release tests what changed since the newest earlier commit on `main` with
that check (XEN-502): one GetMac job runs the tests `pnpm test` would list for those changes, without leaving any out,
and any test that failed for good on `main` since then. `node scripts/release-tests.mjs <sha>` prints that commit and those tests, and
the preflight's summary names them. The full suite runs in three GetMac jobs only when `main` has no earlier full pass
or its failures cannot be read. A break the selection does not cover can reach a release, and main's next full run
reports it. Internal-only TestFlight builds
keep their separate policy. A rebuild can [skip the regression](#release) when the owner asks for it.

#### Test health and repair

Each simulator shard writes a job summary and a small `xenon-health-*` artifact alongside the full
results. Its `test-health.json` lists the tested commit, model, runtime, method and ordered outcomes
and durations for failures and cases exceeding the repository budget. A pass after failure is reported
as flaky. A skipped retry cannot count as recovery.

The budget measures a UI test's own stages. XCTest's launch of the app (ending the previous instance,
attaching and waiting for idle) takes about 10 s on a hosted iPad. A warm local launch of the system
Settings app takes as long as Xenon's (XEN-337). A slow attempt records that time as `launch` and the
summary shows it beside the duration. Each relaunch adds another launch, so restart only to prove a
lifecycle transition.

T3 Factory watches failed `ci.yml` runs on `main` and starts a repair session. A separate daily T3
review checks the compact artifacts from completed runs, including green runs. It searches Kanvil before
filing a recovered failure or a repeatedly slow test, appends new evidence to existing coverage and skips
cancelled runs. GitHub runners need no tracker credentials. See [Main CI repair](AGENTS.md#main-ci-repair).

For copy changes verify screenshots on affected layouts for wrapping, clipping and obscured controls.
Include the selected tests and evidence in the PR. Required CI still applies to the final head.

#### Adding a test

Find the test that would catch the regression and extend it first. Give each additional layer a distinct risk.

- For logic, add a Swift Testing case or argument to the existing suite in `Core/Tests/XenonCoreTests`.
  See `BrowserMenusTests` for a query matrix.
- For app state, use `BrowserFixture` with `defer { fixture.remove() }`. The `Session*Tests.swift` extensions
  share the `BrowserSessionTests` selector. See `SessionLaunchTests` for storage gates and controlled deadlines.
  For WebKit, use `LocalPageFixture` and register for the event before the action that produces it.
- For a gesture, real keyboard or accessibility interaction, extend the matching `UITests/*UITests.swift`
  class. Use `BrowserUITests` actions. Call `configure(["-xenon.tabs.layout": "Tiles"])` or `seedLibrary`
  before first touching `app`. The first access launches once. Only use `relaunch` or `relaunchUsingSavedValue`
  when persistence across a restart is the behavior under test. A launch argument hides edits to its value, so
  edit a saved choice on a launch without it. Give a preference other tests read a launch argument in
  `BrowserUITests`, and let the test that edits it opt out with `usingSavedValuesFor`, so nothing needs
  restoring. Open a Settings page whose list route the test does not check through Settings search, and pass
  `reading: true` to `revealSettingsControl` for a row the test only reads. Wait for the field or rendered element the next
  action uses. Use `appears()` to check immediately and wait under the shared ceiling only when needed.
  Wrap an action that loads a fixture page in `awaitFixtureResponse(for:)`, then check the rendered page,
  so the request and the drawing each get the ceiling and a failure names the stage that stalled.
  Use the native disappearance wait for transitions away. Avoid sleeps and retries.
- When adding a file run `pnpm xcodegen generate`. Keep the UI class and filename identical for focused
  selection. Update the feature mapping in `scripts/xenon-tests.mjs` when a new view has a narrow owner.
  Check the harness with `node --test scripts/xenon-tests.test.mjs` and
  `pnpm exec maudecode-ci rules --config .github/test-rules.json`.

## Alternate app icons

For each `.icon`, `actool` adds three 1024 px bitmaps that only iOS versions before 26 draw, at 180 px or less. They
would make up about half of the download. Release builds replace them with small ones and keep the icon stack that
iOS 26 and later draw:

- `pnpm app-icons` exports `<IconId>Small.appiconset` for each alternate, in light, dark and tinted at 120, 152, 167
  and 180 px, from the full squares `actool` draws. Each set records the hash of its `.icon`, and
  `pnpm app-icons --check` fails when a set is missing or out of date. Only outdated sets are exported again.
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
`Config/Integrations/WidgetArt.xcassets/Field.imageset/Field.svg` is a copy of `AppIcon.icon`'s `Field.svg`
with `width` and `height` set to 370 to [keep the download small](AGENTS.md#app-size).
Change all three together.

The widget's X mark, `XenonAction.png` in `Config/Integrations/WidgetArt.xcassets/XenonMark.imageset`, is a 438 px copy
of the share action's icon in `Config/Integrations/OpenLink.xcassets`. WidgetKit refuses the 1024 px original in the
small widget on iPad, which leaves every Xenon widget there blank. Change both together:

```sh
sips -Z 438 Config/Integrations/OpenLink.xcassets/XenonAction.appiconset/XenonAction.png \
  --out Config/Integrations/WidgetArt.xcassets/XenonMark.imageset/XenonAction.png
```

In Xenon Dev, turn on **Settings → About → Dev Diagnostics → Preview Xenon Supporter** to test
subscription features without a purchase. The switch starts off and remembers its setting across
launches and profiles. Turn it off to test the locked gallery. Tip rewards still require a qualifying
tip. The preview is compiled only with `XENON_DEV` and requires the Xenon Dev bundle ID.

### Browser extensions and signing

Before distribution, register the four extension identifiers under each app ID. Append `.OpenLink`,
`.SaveBookmark`, `.SaveReading` and `.Widgets` to `dev.kil.xenon` for production or `dev.kil.xenon.dev`
for Dev. Grant the app and its own four extensions access to the App Group named by prefixing the app ID
with `group.`. Refresh the five profiles for each variant. Only the app uses App Attest, and only the
production Release app uses the approved default-browser entitlement. The archive job maps each target
to its own profile. No extension needs a browser entitlement.

The three native actions take one web link and ignore text or a preview shared beside it. From text
alone, which Messages shares for a selected link, they take the first link. Saving
writes a protected receipt that the shared library imports when Xenon becomes active. Open in Xenon
immediately asks the extension's window scene to open
a single-use receipt. It never opens a queued page on a later manual launch. The
[scene method](https://developer.apple.com/documentation/uikit/uiscene/open(_:options:completionhandler:))
is public, but [Apple does not guarantee this launch from an Action extension](https://developer.apple.com/forums/thread/773342).
Recheck cold and warm handoff from Safari and a second app on each supported OS before distribution.
If the system refuses the launch, the action reports the failure and removes the receipt.

An explicit download link can continue in the background when it requests a public HTTPS file without
cookies, credentials, a query or a form submission. WebKit keeps other downloads, including private
downloads and files identified only after receiving a response. Leave Xenon open for those transfers.
The app posts a completion notice for a background download only when notifications are already authorized.

## Tool updates

From a clean checkout, run `pnpm install --frozen-lockfile && pnpm tool-updates`. Use the Node version in
`.node-version`. The checker reads public registries and GitHub. It accepts the existing `GITHUB_TOKEN` or
`GH_TOKEN` for GitHub API limits. Each row gives the state, ID, current pin, candidate, source and any hold
or error. Exit 0 means no actionable updates, 1 means updates are available and 2 means incomplete evidence.
Use `pnpm tool-updates --verify` for the offline consistency and asset checks in tooling CI.
An unavailable source does not hide other results. A dash means the source has no machine-selected candidate.

**Check dependencies** (`.github/workflows/tool-updates.yml`) runs this check on manual dispatch on main.
It writes a read-only job summary and fails on errors. The owner can register that dispatch in GitHub Scheduler.
There is no repository cron, bot installation or write token.

### Propose one candidate

1. Copy an ID from an `update` row. On a Mac with the [build prerequisites](#build), run
   `pnpm tool-updates --write darkreader` to regenerate and validate a local patch. Review `git diff`.
   The command restores the input pins on a failed check. Reinstall with `pnpm install --frozen-lockfile`
   to restore the local packages after a failure.
2. To open a draft directly, start instead at a clean origin/main with authenticated Git and GitHub CLI.
   Run `pnpm tool-updates --pr darkreader --ticket XEN-N`, replacing N with the update ticket number.
   This runs the same regeneration, switches to a dedicated branch, commits only the selected files and
   opens a draft against main with source, diff summary, checks and rollback. An existing proposal for
   the same ticket, dependency and candidate, including a closed one, is reused. Reopen it to resume.
   If publication stops after pushing, inspect that branch and open its draft by hand.
3. Review release compatibility, local patches, attribution and generated diffs. Add any required app
   release note and run the normal PR checks before marking ready. Only merge through review and CI.
   Close a proposal to hold it. To pause a source across releases, put its ID and reason in `holds`
   in `scripts/update-policy.json`. Remove that entry to resume. Revert a merged update by reverting
   its merge commit through a PR.

### Sources and checks

- All package.json dependency blocks and the pnpm version use the workspace lock. Pin exact npm
  versions or GitHub commits. Stable npm latest and GitHub release commits are candidates. Repositories
  without releases use their default branch. Older or divergent revisions are held. Actions update
  only matching target and commit pairs, including repeated uses. Keep full commit hashes.
- The site design pin delegates to [design-update](site/README.md#design-updates) for release mapping,
  proposals and visual review. Run that updater separately.
- For a bundled package, list its files and licence in `scripts/third-party.json`, update
  `XenonApp/Resources/Acknowledgements.json` and `NOTICE.md` as needed and run `pnpm xcodegen generate`.
  The updater checks for project drift, builds for the simulator and runs `scripts/third-party.sh --check`
  on the app. Dark Reader also runs the WebKit dark page cases in PageToolsTests. Never check in the
  package script or licence. Filter subscriptions keep their existing runtime refresh path.
- Pin Swift revisions in both Package.swift and project.yml. Regenerate the project and resolve SwiftPM.
  The checker cross-checks both outputs. Cargo uses the locked version for each direct crate and
  checks the new lock checksum. The adblock update also moves its two source attributions.
  Cargo build scripts execute local code, including in the mandatory push hook. Generate the patch
  with `--write` first. Inspect the lock diff and the fetched crate sources, including transitive
  changes, in an isolated environment. Only after review, run the usual `--pr` command on a clean
  checkout with `--reviewed-patch SHA256` using the digest printed by `--write`. A different resolution
  stops before any build. The approved patch runs locked Cargo tests and the shared AdblockFFI build.
- Add binary releases to `scripts/pinned-releases.cjs` with release tag, asset, SHA-256 and binary path.
  Proposals require an unambiguous upstream asset digest and run the verified installer. XcodeGen also
  regenerates the project. Keep project.yml's xcodeVersion at 16.0 pending project settings review.
  Node, Rust and Xcode toolchain changes require manual runner checks. Verify Xcode on signing and CI images.
- Hand-selected trademark artwork has no release pin. Record its origin, licence and reviewed file SHA-256
  in `scripts/update-policy.json`. Check the original artwork and attribution before changing a digest.
  For a new manifest format add discovery and validation in `scripts/tool-updates-inventory.cjs`, release
  selection in `scripts/tool-updates.cjs` and regeneration in `scripts/tool-updates-proposal.cjs`.
  Exercise it offline with `node --test scripts/tool-updates.test.cjs`.

## Responsiveness

A stalled page must always have an exit. On iPhone and iPad, keep Tabs (tap and pinch), switching, closing,
address editing, Return and Report a Problem independent of a renderer, a snapshot and the storage worker.
Show a cached preview or a placeholder immediately. The first cover has a three-second native deadline, including
when the page never calls back. Show recovery for an interrupted first navigation. Never bypass privacy rules,
replay a form or add a history visit to recover a renderer.

| Boundary | Budget | How to verify |
| --- | --- | --- |
| Launch | Zero library, launch-picture or Keychain waits before the controls are usable. Restore at most 16 tabs between yields. Only the start page's content waits, for the saved tabs, the library and the icons kept on the device, and never for a site. | Hold the library read, edit the address and switch a split pane before releasing it. The start page shows its canvas alone until then. |
| App switching and clearing history | Zero synchronous worker joins. One app probe per yield. | Repeat leave, background and return. Check the newest session and the cleared library after the writer drains. |
| Tabs and reporting | Zero snapshot replies required to present. | Withhold the renderer, open Tabs and close the stalled page. Check a private report shows the URL switch, omits the URL when turned off and never captures the page. |
| Typing and Return | Zero synchronous full-library rankings. Share one ranking per tab, edit and library revision. | Type into a large imported library and submit while ranking. A stale result must never replace a newer edit. |
| Main-thread work | Keep synchronous input, scene-change and store construction work under 16 ms each. Investigate any stall of 100 ms or more. | Measure app work separately from XCTest launch, keyboard and accessibility waits. |

Keep file access, image work, Keychain, bulk parsing, merging and ranking off the UI actor. Launch reads of saved
state wait on a dispatch thread, so a stalled read never takes a Swift concurrency thread another window needs.
Keep defaults observer delivery on main. Never make a scene callback wait for a queue or let a late reply restore a
cleared preview.
Use immutable inputs, reject stale results and preserve edits made during restore or import.

Follow the [native test workflow](#native-test-workflow) and record the selected checks.
The iOS job in CI Gate and the release verification job run the responsiveness script and package tests
and compile the simulator tests without booting a simulator. Locally the full command also exercises both
iPad targets, plus `BrowserSessionTests` and the stalled renderer, typing and Return interactions on iPhone.

### App PR and release checklist

Apply each item to the affected behaviors on a PR and to the complete range before release.

- [ ] Record the tested commit, simulator models, runtime, fixture sizes, CI Gate and local suite results.
- [ ] Compare the same synthetic library and session on both builds. Use 10,000 bookmarks and 200 tabs for store
  work. Record launch to editable field, background to active controls, Tabs to visible cards, input to results and
  synchronous main-thread stalls separately. Use the same launch arguments for both UI samples.
- [ ] Prove progress while the operation is still held. Check cancellation, replacement, privacy, split panes and
  stale callbacks. Drive deadline tests with a controlled clock. Attach the relevant screenshots and recordings.
- [ ] Before release, verify the app PRs in the release range carry the evidence and the chosen commit passed the
  iOS checks. Recheck affected scenarios after a change. Treat a missed budget or a blocked control as a release blocker.

## Release

Releases follow the shared tag-last contract ([RELEASES.md](https://github.com/MaudeCode/.github/blob/main/RELEASES.md)
and [IOS.md](https://github.com/MaudeCode/.github/blob/main/IOS.md)). Dispatch `.github/workflows/release.yml` on
`main` with a version and, optionally, the full SHA of a commit on `main` since the last release:

```sh
gh workflow run release.yml --repo xenonbrowser/browser --ref main -f tag=v0.1.0
```

The workflow reuses [hosted regression](#hosted-regression) when CI passed it on that commit. Otherwise it tests what changed since main's last full pass. It then archives
`dev.kil.xenon` at that commit with the release's version and the next App Store Connect build number, uploads it to
TestFlight from the `testflight` environment and waits for Apple to process it. Only then does it create the `vX.Y.Z`
tag and the GitHub release. A failed release leaves no tag. Release the same version again after fixing the cause;
re-running or re-dispatching the same version from the same commit reuses the upload instead of sending a second
build. While a release runs, the `release-freeze` status holds pull requests that change a workflow file; the last job
lifts it however the release ended.

A release's notes come from `changelog.d/`. Each change to the shipped app adds a fragment there, one line per change
in the words of someone using the browser
([Release notes](https://github.com/MaudeCode/.github/blob/main/RELEASES.md#release-notes)), and CI refuses an app
change without one. A new version starts after the preceding version’s last processed TestFlight build.
A rebuild keeps the original tag, so the release and internal preview workflows read the build marker on
the GitHub release. The changelog includes all changes for the current version, including its rebuilds.
On a rebuild, “What to Test” covers just the changes since the preceding build of that version.
Each tagged version starts as a GitHub prerelease. The [distribution workflow](site/README.md#distribution-rollout)
checks which build people can install and promotes the existing release when that build reaches the App Store.

To correct the latest stable version while Apple still accepts builds for it, choose **Publish new build** in
Scheduler or dispatch `release.yml` on `main` with the existing tag, the full current head SHA and `rebuild=true`.
The commit must be newer than the last published build. The workflow verifies and publishes that commit with the
next Apple build number. It leaves the version tag at the original commit. Testers get the changes since the
previous build in TestFlight’s “What to Test”. In Xenon, Release Notes shows all changes for the installed
version on TestFlight and all changes since the preceding App Store release on the App Store. Each archive
contains both offline pages and their indexes so the same build can be promoted without re-signing.
The release job builds these pages from the website source at dispatch, including its stylesheet, assets
and search script. In the app, Changelog searches the installed version and up to three previous releases.
Older releases opens the complete history online. Reload stays on the chosen copy.
The release and website keep showing the public build while its replacement is internal.
A build-only update keeps the current version's What's New dismissal. Preserve the trailing TestFlight build
comment and preceding compressed build history on the GitHub release. The last comment identifies the processed commit for the next rebuild and for public distribution.
If a job fails after upload, rerun the failed jobs before starting another build.

When the owner asks to publish a rebuild without waiting for the full regression, add `skip-regression=true`:

```sh
gh workflow run release.yml --repo xenonbrowser/browser --ref main \
  -f tag=v1.2.3 -f sha=<full head SHA> -f rebuild=true -f skip-regression=true
```

The run warns that the commit has not passed it. Main CI still tests the commit, so check that result before
sending the build to public testers. A new version ignores the input.

Before signing, a job running only the main workflow revision reserves the receipt, note inputs and tester text as a
create-only asset on the unpublished `xenon-archive-receipts-<version>` draft. Keep these drafts private.
Never publish, edit or delete them. The app build has read-only repository access. It receives the receipt as
a workflow secret and verifies the signed archive against it before upload. Internal and release builds
use separate assets. A retry restores the original HTML and reads static resources from the original
workflow commit even if the site or App Store history has changed. If the job stopped before Apple
received the upload and the store base changed, the workflow keeps the old receipt and advances to a
fresh build number for the same commit. Receipt tooling comes from the main dispatch revision, so the
selected app commit can predate the tooling. Missing or conflicting evidence stops the retry.
For uploads made before receipts existed, use the original run if its inputs can still be verified.
Never reconstruct a missing receipt from current notes.

A released build reaches internal testers automatically. Sending a shipped version to public testers is a separate
dispatch: run the TestFlight Public workflow with its tag, or press "Make public" for that version on GitHub Scheduler's
Releases page. It adds the build to the external `Public` TestFlight group and submits it for Beta App Review; public
testers get it once Apple approves. Dispatching it again for the same version sends nothing twice.

```sh
gh workflow run testflight-public.yml --repo xenonbrowser/browser --ref main -f tag=v0.1.0
```

`Config/Info.plist` declares `ITSAppUsesNonExemptEncryption` as `false`: the app's only encryption is the HTTPS that
WebKit and the system provide. Review that value before adding any other cryptography.

### What’s New highlights

Follow [What’s New and DevApps](AGENTS.md#whats-new-and-devapps) to decide when to preview a page and
ask the owner. Implement it in the feature PR by adding an entry to `ReleaseNotes.highlights` in
[ReleaseHighlights.swift](Core/Sources/XenonCore/ReleaseHighlights.swift). Give it a permanent ID, a heading,
a benefit, a native preview and, optionally, a live control. Array order is page order. Keep earlier entries for
people who skip releases. Written notes still use `changelog.d/` and open separately in Settings → About → Release Notes.

Set `after` to the last shipped tag without the feature, without the v. Keep that boundary fixed for each batch.
Check the tag again before merging if a release shipped during review. The first newer version containing the
catalog entry introduces it. The automatic popup includes missed releases. The installation shares pending IDs across profiles
until dismissal and remembers acknowledgements across rollbacks. Switching profiles never triggers a presentation.

Settings → About → What’s New replays only the installed version’s batch, even after dismissal. During archiving,
the reserved release history supplies `XenonPreviousRelease`, the highest stable tag below the marketing version.
Only entries whose `after` matches that version replay. Rebuilding the same version keeps the same batch.
A version with no highlights omits the row and search result. Release Notes stays available. The simulator’s
placeholder version previews the last batch in the catalog. When starting a new batch, check the first page
in `testAboutReplaysThisReleasesHighlights` against it.

For example, a future improvement to the hidden toolbar choices after 1.6.2 could reuse both views.

```swift
Highlight(id: "toolbar-size", after: "1.6.2", title: "Resize the edge tab",
          detail: "Choose a larger size.", preview: .hiddenToolbars, control: .hiddenToolbars)
```

Preview and control references are Swift enum cases. The compiler checks each reference and the exhaustive
renderers in [BrowserWalkthrough.swift](XenonApp/UI/BrowserWalkthrough.swift). Add a preview to `preview(_:active:)`
or a Settings control to the highlight branch of `lesson`. Draw decorative previews locally with the shared theme,
without loading sites or reading tabs. Invalid version intervals, empty copy and duplicate IDs are filtered before
presentation. The first supported entry wins.

Run `xcrun swift test --filter ReleaseNotesTests` for the release matrix. In the Xenon simulator scheme,
launch with `-xenon.version 0.0.0 -xenon.walkthrough.seen YES` on a disposable install to cross the preview
boundary, or use Settings → About → What’s New for replay. Exercise the live picker with
`pnpm test:focus XenonUITests/SettingsUITests/testHighlightEditPersistsInToolbarSettings`.
Leave the hidden toolbar style out of the launch arguments when testing edits.
For a dedicated Xenon Dev preview, add `OTHER_SWIFT_FLAGS=$(inherited) -D XENON_PREVIEW_HIGHLIGHTS`
as an xcconfig setting alongside the Dev configuration and use a version above the highlight boundary.
The preview shows the eligible pages on each cold launch in a regular tab, even on a new install.

## Feedback notifications

Release builds follow reports on TestFlight and the App Store alike. A fix alerts only once the device's own
channel has a build with it, and names that version. A merged fix that no update carries yet is a My Reports status.
A report closed without a fix alerts once with its reason. When two or more reports have news in one refresh, a single
alert counts them and opens My Reports. Muted reports never count.
Once the installed build has a report's fix and the person has opened that update, the report moves to the Archived
page, which My Reports opens from a single row.
It returns to the main list if a later milestone reopens it. Settings counts only the main list.
`project.yml` sets the Release values; Debug builds and Xenon Dev leave following and push off.
For a disposable Xenon Dev preview, compile with `XENON_PREVIEW_REPORTS` and `XENON_PREVIEW_FEEDBACK` alongside `XENON_DEV`. Send a sample report and
follow it. Enable Report Notifications on the confirmation, then open My Reports. The in-process
publisher authenticates sample history for that report. The preview never registers for remote notifications.
Send “Sample fix” to follow the session’s first change, then “Sample fix 2” for a second entry when available.
Send “Sample merged” for a fix no update carries yet, or “Sample closed” for a report closed as not reproducible.
Send two sample reports before opening My Reports to see them share one alert.
Open My Reports to refresh. Open the “Sample fix” report, then go back and tap Archived to find it.
View fix opens the bundled changelog at that change. Opening Release Notes from
Settings marks all matching changes on the installed page. Public links never include those markers.
In Settings → Feedback, choose milestones independently of download alerts. Alerts name the milestone
without showing the report text, address or reference. Forgetting a report clears its pending and delivered alerts.

Regular foreground use, My Reports and opportunistic background refresh read the feed's depth, then only
the followed receipts' [buckets](https://github.com/MaudeCode/feedback-intake/blob/ce87c2fef8bad214bc9f68e528f6983329af74f1/docs/feedback-feed.md#bucket-prefix),
revalidating unchanged ones by ETag. The app checks ownership on this device. Feed and relay requests send the
fixed User-Agent `Xenon` and `Accept-Language: en`, never the build, system version or device languages. iOS can defer or skip background work, especially after a
force quit. Reopen Xenon to catch up. Delivery is best effort.

`Application Support/XenonFeedback/Reports` holds two files. `history.json` has what a refresh needs and is readable from the
first unlock after a restart, so a wake can alert on a locked device. `text.json` has each report's message and title,
which can name a site, and is readable only while the device is unlocked. A locked refresh leaves it untouched, and My
Reports reads it again after unlock. Before the first unlock neither opens, and the archive counts as unavailable, never
as empty. The simulator doesn't enforce file protection, so confirm locked delivery on a phone with a signed build.

The App Store profile carries Push Notifications with `aps-environment` `production`. Leave extensions alone.
Verify the **exported** app’s `aps-environment` and bundle identifier against the profile and the isolated relay
provider. Keep Background Modes → Background fetch and Remote notifications and the app-specific refresh ID.
`XenonFeedbackPublishers` pins the publisher's public P-256 key (uncompressed X9.63) under its key ID. Without a
pin, or with following off, nothing enrolls or registers for push. Keep the relay values then, so an earlier
registration is still removed. Release builds set these Info.plist values together through build
settings; leave them empty for unsigned builds and profiles without push.

- `XenonFeedbackRelay` — dedicated HTTPS origin separate from intake, with no path, query or credentials.
- `XenonFeedbackPushEntitlement` — the verified exported entitlement, `development` or `production`.
- `XenonFeedbackPushEnvironment` — `sandbox` for development, `production` for distribution.

Background Push turns on with Report Notifications and keeps its own switch. The [relay protocol](https://github.com/MaudeCode/feedback-intake/blob/ce87c2fef8bad214bc9f68e528f6983329af74f1/docs/background-updates.md)
uses only the bundle ID, environment, APNs token, the followed buckets and a separate device-only capability.
While Xenon is open, every bucket change goes out at once: a follow with the empty prefix until a feed read
learns its bucket, then the real one. A change read during a background wake goes out on the next activation;
the prefix already registered still covers it. With nothing followed, the app unsubscribes. Apple and the relay can observe
network timing. The wake carries no report information. Renew on activation, retry
unsubscribe when next active and let the relay expire abandoned registrations after 30 days.
Validate live delivery separately before rollout.

## Default-browser entitlement

Apple approved `com.apple.developer.web-browser` for `dev.kil.xenon`. Only the Xenon app target requests it,
using `Config/Xenon.entitlements` in Release builds. The distribution workflow selects the approved App Store
profile manually. Sign these builds only with a profile that includes the entitlement.

The production Release build also requests the production App Attest environment. Debug builds use
`Config/Development.entitlements`, which selects the development App Attest environment and the matching App Group.
`Config/Dev.xcconfig` selects that same file even for Release archives of Xenon Dev (`dev.kil.xenon.dev`),
whose App ID lacks default-browser approval. When Xcode exports a Xenon Dev archive for ad hoc distribution
(`release-testing`), it re-signs the app with the production App Attest environment. The exported app still
uses the Dev App ID and has no default-browser entitlement.

Keep these browser requirements intact when changing Xenon.

| Apple requires | How Xenon meets it |
|---|---|
| The `http` and `https` schemes in `Info.plist` | `CFBundleURLTypes` in `Config/Info.plist` declares both |
| No `UIWebView` | Every page is a `WKWebView` |
| A URL field, search tools or curated bookmarks on launch | The address field is on screen at launch, over the start page or the restored tab |
| No Universal Links claimed for specific domains | The app has no associated-domains entitlement |
| None of the restricted usage keys (photo library, always-on location, HomeKit, always-on Bluetooth, Health) | `Config/Info.plist` requests Face ID, camera, microphone and location while in use |
| A link opens its destination directly and renders what the site sent | `BrowserRootView` hands an incoming link to `BrowserStore.open`, which loads that URL unchanged in a tab. Only a site the user saved a choice for in Open Links in Apps differs: Ask shows the question over the loaded page, and Always hands the link to the chosen app, or loads it when no app takes it. The rule that rewrote every `http://` request to HTTPS is off unless the user turns it on. Reader and zoom are off by default. Answer Cookie Popups is on by default for supported sites. Xenon keeps it off if the user disabled it in the welcome walkthrough or in Settings → Privacy & Security. Dark Pages defaults to Match System: a bright page turns dark only while Xenon is in Dark Mode, and Website Settings turns it off for every site and the Shields panel for one |

## Privacy model

Block rules are compiled on-device by `WKContentRuleListStore`. Private tabs use `WKWebsiteDataStore.nonPersistent()`. Settings and the selected filter lists live on-device. Browsing history is never written for private tabs.

This is a useful privacy baseline, not a claim of feature parity with Brave's native engine-level Shields or the upstream Helium desktop blocker. Filters WebKit's rules cannot express (scriptlets, redirects, procedural selectors) are skipped.

## License and upstream

Xenon Browser is a GPL-3.0-only fork of [the unofficial Helium iOS port](https://github.com/exlon360/helium-ios). See [the notices](NOTICE.md) for attribution.

## Support Xenon

Before launch, create these in-app purchases for Xenon Browser in App Store Connect. Both plans belong to the same level in the Xenon Supporter subscription group. Prices are US storefront prices. Settings uses the prices StoreKit returns.

| Product ID | Type | US price |
| --- | --- | --- |
| dev.kil.xenon.supporter.monthly | Auto-renewing monthly | $2.99 |
| dev.kil.xenon.supporter.annual | Auto-renewing yearly | $29.99 |
| dev.kil.xenon.tip.199 | Consumable | $1.99 |
| dev.kil.xenon.tip.499 | Consumable | $4.99 |
| dev.kil.xenon.tip.999 | Consumable | $9.99 |
| dev.kil.xenon.tip.2499 | Consumable | $24.99 |
| dev.kil.xenon.tip.4999 | Consumable | $49.99 |

The Xenon scheme uses `Config/Support.storekit` for local runs. The hosted SupportStoreTests suite uses the same catalog. Tips are repeatable. A verified, unrefunded tip unlocks the corresponding app icon, theme and start page background, plus each lower set. Opal starts at $4.99, Alloy at $9.99, Gold at $24.99 and Diamond at $49.99. The product ID identifies the tier across storefronts. Smaller tips do not add up. Subscription access covers the supporter icons, themes, backgrounds and badge. The four tip sets require a qualifying tip, even for subscribers.

Xenon uses `SKIncludeConsumableInAppPurchaseHistory` to read finished tips on restore. It checks for a qualifying transaction without awarding credits or replaying purchases. After a refund the highest remaining verified tip determines which tip sets stay available, independently of a subscription. Browsing, existing customization, accounts and Sync stay free.
