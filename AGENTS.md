# Agent instructions

Before editing anything, open and apply the
[agent instructions and working agreement](https://github.com/MaudeCode/.github/blob/main/REPOSITORIES.md#agent-instructions).
This file adds only what is local to this repository. A change to a shared rule goes to that page, not here.

**Tracker.** Kanvil project `XEN`. Scopes:

- `app`: the iOS and iPadOS app: `XenonApp/`, `Core/`, `Extensions/`, `UITests/`, `Config/`, `project.yml`,
  `Package.swift` and `Xenon.xcodeproj/`
- `site`: the xenonbrowser.com website in `site/`
- `tooling`: CI (`.github/`, `.githooks/`, `scripts/`, `package.json`), release and agent documentation, including this
  file

**Before any native UI work**, open and apply [XenonApp/AGENTS.md](XenonApp/AGENTS.md). This includes
app-facing features in `Core/`, `Extensions/`, `Config/` and `UITests/` as well as `XenonApp/`. Review the feature against the
same rules before handoff, even if the request never mentioned styling or motion.

## Large features in Xenon Dev

Reserve a development-only gate for a large feature that needs several PRs **and** cannot ship safely in
parts. Keep fixes, refactors, small features and independently shippable changes on the normal path.

Before the first partial merge, record why the feature needs isolation on its Kanvil ticket. Create a final
ticket titled `Activate <feature> for TestFlight`, link its prerequisites as blockers and record the exclusion
in the release plan. Keep the activation ticket open until the feature is enabled in the
distribution configuration on `main`.

- [Scaffold the feature](Docs/building.md#temporary-features) with `pnpm feature create`. Put its implementation
  in the owned directories and use plain `#if XENON_FEATURE_<ID>` at shared connections. Run
  `pnpm xcodegen generate` after changing the tree. Never edit generated package sources.
- Compile unfinished work only into [Xenon Dev](Docs/building.md#xenon-dev) and explicitly configured development simulators.
  DevApps also uses Release. A hidden control or runtime channel check cannot isolate unfinished code.
- Verify the feature works in development and stays out of distribution builds, including feature-only
  resources, migrations, background work and network requests. Use skip reasons for hidden changes.
- Respect any owner hold after the last prerequisite lands. To ship the feature, obtain fresh owner approval
  and merge the activation PR **before selecting the TestFlight commit**. Remove the temporary gate,
  prove the feature works in the distribution configuration and add its release note. Verify activation
  on `main` before closing the feature.

**Before every TestFlight build**, including internal builds and same-version rebuilds, check the release
plan, all open activation tickets and those completed since the previous build of that channel. Verify
each expected feature against the selected commit and its distribution build settings. Record what's
included and why each unfinished feature is still excluded.

Stop if an expected feature is missing, unfinished work is included or the decision is unclear.
Unfinished work and explicit owner holds stay excluded across versions and rebuilds without renewal.
When all prerequisites are complete and no hold exists, stop for explicit activation or withholding.
Never enable work automatically or silently switch the selected commit.

Update `completed` in `Config/FeatureReleases.json` in each prerequisite PR. Follow
[TestFlight feature checks](Docs/releasing.md#testflight-feature-checks) for approval and recovery.
Run `node scripts/lib/features.mjs check origin/main` and, with the original main dispatch SHA, selected
full SHA, numeric version and channel (`internal` or `release`), run
`node scripts/lib/features.mjs release "$DISPATCH" "$SHA" "$VERSION" "$CHANNEL"`.
Inspect a mismatch with `node scripts/lib/features.mjs inspect "$ARCHIVE/Products/Applications/Xenon.app"`.
Correct the reviewed inputs or the build before retrying. Recover missing upload evidence from the original
run only. Never overwrite the private receipt or backfill it from a new archive.

## What’s New and DevApps

Check the Kanvil ticket for `whats-new` and prior decisions when starting app work and again before a
DevApps build. Follow any decision the owner already made. Apply the label only at the owner's request.
Keep the usual release note for every shipped change. A highlight is optional.

At DevApps delivery, send the verified install link (the receipt's exact `versionUrl`) and include
any What’s New question in that same message. Never hold the build for an answer.

- **With the label**, build a working [What’s New page](Docs/releasing.md#whats-new-highlights) in the feature PR
  by default, even if the change falls outside the examples below. Include it in the Xenon Dev build.
  Verify the page is visible, include the replay path (Settings → About → What’s New)
  and ask **“Should this page stay in What’s New?”** The label requests a preview. Only a yes keeps it.
- **Without the label**, ask **“Should I add this to What’s New?”** only if the change is important
  enough to interrupt returning users. Say what they might miss in one sentence. Add a page in the
  same PR only if the owner says yes.

For an unlabeled change, ask when the page would teach a useful action or explain a consequential choice.
These changes can qualify.

- A new setting or toggle that changes everyday browsing, such as cleaning tracking links.
- A new capability, such as restoring a closed tab group.
- A gesture or shortcut people are unlikely to discover, such as holding the toolbar handle to edit buttons.
- A changed default affecting privacy or navigation, especially when users can change it back.
- A redesign that moves a familiar action or changes how to complete a common task.

Without the label, skip routine fixes, performance work, cosmetic options, copy edits, internal changes
and previously shipped features. A new toggle alone is insufficient. When in doubt, stay quiet.

Ask while the feature PR is open. Record the question and any answer on the ticket so rebuilds and
other agents do not ask again. Give the owner a chance to try the preview. If they decline or the
feature reaches merge without an answer, omit the proposed page and its page-specific changes.
Preserve the feature and release note. Respect any separate owner hold. Never delay a release for
this process or require a minimum number of pages.

Periodic audits may suggest overlooked candidates using the same criteria. Check existing pages, open
PRs and prior decisions first. Audits never change labels, code or release status.

## Local rules

- Follow the [haptics rules](XenonApp/AGENTS.md#haptics) for every new or changed interaction.
- Animate changes to Xenon’s controls and pages by default. Use the shared `browserAnimation` and control styles,
  follow the finger during drags, and tie haptics to the action they acknowledge. Respect Reduce Motion.
  Keep startup, typing, web content and privacy changes immediate.
- Xcode tracks Swift files in `XenonApp/` and `UITests/` automatically. Adding, moving or deleting them within
  the same synchronized folder needs no regeneration. Define target settings, shared sources and resource
  phases in `project.yml`. Run `pnpm xcodegen generate` after changing that spec or adding, moving or deleting
  files in ordinary groups such as the hosted tests. Commit the regenerated `Xenon.xcodeproj` in the same change.
- App icons are Icon Composer `.icon` bundles in `XenonApp/Resources/` listed by category in
  `XenonApp/Resources/AppIcons.json` (Settings reads that manifest directly, so adding an icon or category needs no
  Swift edits). Scaffold a new alternate icon with
  `pnpm app-icons --new <IconId> --title "<Title>" [--subtitle "<Subtitle>"] --category <id> [--category-title "<Title>"]`,
  by default keep the shared sculpted Liquid Glass X (`AppIcon.icon/Assets/Symbol.svg`) over a full-bleed `fill-specializations`
  (Default + Dark) and a non-blank atmospheric `Field.svg` (no Safari-style compass dials or wireframe dev grids), then
  run `pnpm app-icons` to validate, regenerate Light/Dark Settings previews via `ictool`, export the small bitmaps
  that [Release builds ship for iOS 18](Docs/building.md#alternate-app-icons), and update `Xenon.xcodeproj`.
  Preview Default, Dark, Clear, and Tinted renders with `ictool` before committing icon changes, and get approval before
  changing the primary `AppIcon.icon`. Preserve approved alternate silhouettes, including Xe.
- A change to the shipped app (the `paths` of the release note check in `.github/workflows/ci.yml`, such as
  `XenonApp/`, `Core/Sources/` and `scripts/third-party.json`) adds its release note,
  `changelog.d/XEN-<number>.json`, written as
  [Release notes](https://github.com/MaudeCode/.github/blob/main/RELEASES.md#release-notes) says: one line per change
  in the words of someone using the browser, or a `skip` reason when nobody using it can see the change. CI refuses
  the pull request without one, and the release prints the notes in TestFlight and the GitHub release.
- xenonbrowser.com takes its brand tokens, the Unbounded font and the X, stars and warp artwork from
  [`@xenonbrowser/design`](https://github.com/xenonbrowser/design), pinned to a release's full commit in
  `site/package.json`. Change shared styles or artwork there, then update the pin with `pnpm design-update` (see
  [Design updates](site/README.md#design-updates)); keep only site-specific composition in `site/src/`. Use the
  package's `--xn-*` tokens instead of brand hex values, and never copy its font or artwork into `site/src/`:
  `site/build.test.mjs` runs the package's shared audit on the built site and offline changelog. See
  [site/README.md](site/README.md#shared-design).
- The browser engine is WebKit. Read [ENGINE.md](ENGINE.md) before proposing another engine.
- Never add the default-browser entitlement to a signing profile Apple has not approved; see
  [Default-browser entitlement](Docs/signing.md#default-browser-entitlement).
- `README.md` is the landing page for people who might use Xenon. Developer reference goes in `Docs/`, one file per
  topic, listed in the README's [Documentation](README.md#documentation) table. The `docs/testing.md` the shared
  agreement names is [Docs/testing.md](Docs/testing.md) here.
- CI routes each change to its suites through `.github/ci-suites.json`; `CI Gate` is the required check. Every
  tracked path needs a rule there: `scripts/ci-routing.test.cjs` fails CI for a path no rule names, so a change that
  adds a file a rule does not cover adds or extends a rule in the same change. The merge queue
  builds the app and runs the affected tests once per PR, on GetMac. PR runs never build the app.
- After focused proof and local review, push and open an app PR as a draft immediately. Start any
  required DevApps delivery in parallel with review. Mark it ready after the review round and corrections. Require
  green PR checks, focused local results and any required device approval before merge.
- Merge by adding the PR to the [merge queue](Docs/testing.md#merge-queue) with the command there, not `gh pr merge`. The
  queue builds the app, runs the affected tests and merges the PR. The command returns first, so keep watching the PR
  and confirm the merge on `main` before closing the ticket. If the queue drops the PR, read the failed `merge_group`
  run and fix it.
  Never push to a queued PR: that takes it out of the queue.

**Choose the cheapest test that can prove the behavior.** Extend an existing case first.

1. Default to `XenonCoreTests` (`swift test`) for logic, policy, persistence and presentation state.
2. For SwiftUI, UIKit or WebKit layout and wiring, use `HostedView` in `HostedTests/` (`XenonTests`).
3. Extend a concrete `UITests/` suite only for `cold-relaunch`, `system-ui`, `webkit-gesture`, `duo-hinge` or
   `e2e-smoke`. Register `SuiteName/testMethodName` in [the allowlist](.github/ui-tests.json) and explain why
   neither cheaper tier can prove it. Never add a suite or another boundary. Remove migrated methods
   and their entries together. See [Adding a test](Docs/testing.md#adding-a-test).

**Validation.** Read the [native test workflow](Docs/testing.md#native-test-workflow) before adding or changing tests.
Every agent, including Forge workers, runs `pnpm test:focus` for the behavior it changes. The affected
selection runs in the merge queue and is the app PR gate. Don't repeat it locally. Preview it with
`pnpm test --dry-run`. Name the methods that prove each changed contract. A conflict-only rebase
doesn't justify repeating a hundred tests. Check the resolution and the new preview, verify which
inputs stayed equivalent and run the methods whose proof changed or is missing.
Local `pnpm test` and `pnpm test:focus` require `--allow-broad "<reason>"` for a whole UI class,
the UI target or more than 15 UI methods across devices. Reserve this for shared fixtures or
high-risk changes that need the wider proof. Never split a sweep into batches to evade the guard.
The selector checks responsiveness for native work and runs Swift package tests
for changes to package inputs. It selects hosted tests, UI journeys and devices from the diff.
Add `pnpm test:focus` for any changed behavior the selection misses and update its owner mapping. Preserve UI evidence for changed interactions
and inspect revised wording on affected layouts. Use the Xenon scheme and the shared Simlock queue.
Keep local runs serial per checkout. Never dispatch or wait for a separate full regression for an
ordinary PR. If a local run is interrupted, keep the completed cases and pass only unrun selectors to
`pnpm test:focus` on iPad or `pnpm test:phone` on iPhone. Report the original tested commit for any
reused local results. Always require CI on the current PR head and in the merge queue.
Use the changed methods and smoke tests in the preview. Unmapped native inputs get smoke coverage.
Add focused tests for uncovered risks, especially privacy and session restoration. Never substitute
a smoke pass for direct proof of the fix. [Hosted regression](Docs/testing.md#hosted-regression) runs on
five parallel GitHub-hosted Macs for main and manual CI. Releases reuse a complete pass on the selected
commit or run the tests selected by the changes since main's last complete pass on one GetMac runner. A rebuild may skip it with `skip-regression` only when the
owner asks for that build.
Record the selection and results in the PR.
Inspect existing results with `pnpm test:health <bundle.xcresult>`.
Rerun only failures with `pnpm test:failed <bundle.xcresult>` and report the original result separately.

- `xcrun swift test` runs `XenonCoreTests` (`Core/Tests/XenonCoreTests`) for `Core/`.
- `cargo test --locked --manifest-path Core/AdblockFFI/Cargo.toml` tests the ad filter converter's C interface.
- `pnpm test:focus` runs selected `XenonTests` and `XenonUITests` (`UITests/`) on iPad.
- `pnpm app-icons --check` verifies `AppIcons.json`, `.icon` bundles, Settings preview imagesets and small icon sets match.
- `node --test scripts/ci-routing.test.cjs` runs the routing test for CI changes.
- `node --test site/build.test.mjs` builds and tests the website for `site/` changes.

**Responsiveness is a release requirement on iPhone and iPad.** Tabs, Close, the address field, Return and Report a
Problem must work with storage or WebKit held. Never join a worker from the main actor, wait for a snapshot to
present controls, rely on a page timer for first paint, or run Keychain, image preparation, file access, library
decoding or ranking in a view update. Keep defaults notifications on main and preserve private isolation across
late replies. Use the [responsiveness budgets and release checklist](Docs/responsiveness.md) on every app PR.
The affected selection runs the applicable checks above. A change to
these owners must extend the applicable deterministic checks. A timing sample alone cannot prove independence.

## App size

The merge queue measures every app it builds with `scripts/app-size.mjs` and fails a PR whose files differ by more than
3%, or whose Debug code grows by more than 3%, from `.github/app-size.json`. Past 1.5% it warns, because changes that
each pass add up until one of them fails for all. Debug code decreases over 3% warn with the lower number instead of
failing the merge queue. `main` holds its own build to the files number after each merge. TestFlight and App Store archives are
held to it before the upload, unless their commit is older than the script. The numbers are megabytes on a 3x iPhone,
before Apple's compression.

When you add artwork:

- **Backgrounds** are HEIC at quality 90, exported from a lossless original and never from a JPEG:
  `sips -s format heic -s formatOptions 90 <in>.png --out <out>.heic`. Attach the original, or the program that drew
  it, to the ticket.
- **SVGs in an asset catalog** ship as bitmaps at 1x, 2x and 3x of their declared `width` and `height`. Set those to
  the size the app draws, not the 1024 canvas. Copy icon artwork into another catalog at that size, never symlink it.
- **App icons** are added only with `pnpm app-icons`, which makes the small copies iOS 18 needs.
- **Unused images** are deleted in the PR that stops using them.

Measure a change that adds artwork, bundled files or a dependency before you queue it:

```sh
xcodebuild build -project Xenon.xcodeproj -scheme Xenon -destination 'generic/platform=iOS Simulator' \
  ARCHS=arm64 CODE_SIGNING_ALLOWED=NO SHRINK_APP_ICONS=YES -derivedDataPath .build/app-size
node scripts/app-size.mjs .build/app-size/Build/Products/Debug-iphonesimulator/Xenon.app --base origin/main
```

When the check fails:

1. Find the cause in the printed list and fix it first. Never remove an icon, theme or feature, or lower approved
   quality, to pass.
2. If the growth is real, or the app got smaller, commit the JSON the check prints. Put the size before and after and
   the reason in the PR.
3. If the output says it needs approval, ask the owner with a structured question that gives the size before and after
   and what users get for it. A recorded number that rises more than 10% and a higher ceiling both need this. Fill in
   `approved` with the ticket and what the owner agreed to only after an explicit yes. An older value does not count.

## Main CI repair

Keep main and manual regression on five GitHub-hosted Macs. Never switch these jobs to GetMac or
suggest doing so, even for a retry or rollback. GetMac is reserved for the merge queue and release fallback.

When Forge assigns a failed `ci.yml` run, verify the repository, main branch, event and commit before
acting. Ignore cancelled runs and PR checks. Read the failed job logs and `xenon-health-*` artifacts first.
Use the matching `xenon-regression-*` bundles for navigation, startup and rendering evidence. Distinguish
runner failures from failed tests. Treat a green retry as evidence of intermittency and investigate the cause.

Merge verified fixes through the normal PR process. For every failure left on main, update the
existing Kanvil ticket or open one if none covers it. If a fix needs an owner decision, record the
blocker and next action on the ticket and finish the repair job without prompting the owner.
Never widen timeouts to get a pass or bypass a check. Account for every failed job in the completed
Forge report. Link downstream gate failures to their underlying cause and include the IDs of
all tickets covering unrepaired jobs in `createdTaskIds`.

Search Kanvil by test identifier and shared fixture before opening a ticket. Attach run and job links,
commit, device, runtime, original result and each focused retry. Group cases only when they share an
owner and failure mode. Keep app diagnostics and private data out of public reports. Follow the test
failure rules above and the test-audit defect loop. Keep release verification off personal Macs.
A repair or health report never authorizes a release.
