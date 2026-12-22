# Agent instructions

Before editing anything, open and apply the
[agent instructions and working agreement](https://github.com/MaudeCode/.github/blob/main/REPOSITORIES.md#agent-instructions).
This file adds only what is local to this repository. A change to a shared rule goes to that page, not here.

**Tracker.** Kanvil project `XEN`. Scopes:

- `app`: the iOS and iPadOS app: `XenonApp/`, `Core/`, `UITests/`, `Config/`, `project.yml`, `Package.swift`
  and `Xenon.xcodeproj/`
- `site`: the xenonbrowser.com website in `site/`
- `tooling`: CI (`.github/`, `.githooks/`, `scripts/`, `package.json`), release and agent documentation, including this
  file

**Before any native UI work**, open and apply [XenonApp/AGENTS.md](XenonApp/AGENTS.md). This includes
app-facing features in `Core/`, `Config/` and `UITests/` as well as `XenonApp/`. Review the feature against the
same rules before handoff, even if the request never mentioned styling or motion.

## What’s New and DevApps

Check the Kanvil ticket for `whats-new` and prior decisions when starting app work and again before a
DevApps build. Follow any decision the owner already made. Apply the label only at the owner's request.
Keep the usual release note for every shipped change. A highlight is optional.

At DevApps delivery, send the verified install link (the receipt's exact `versionUrl`) and include
any What’s New question in that same message. Never hold the build for an answer.

- **With the label**, build a working [What’s New page](README.md#whats-new-highlights) in the feature PR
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
- `project.yml` is the source of the Xcode project. After changing it, run `pnpm xcodegen generate` (the pinned
  XcodeGen) and commit the regenerated `Xenon.xcodeproj` in the same change.
- App icons are Icon Composer `.icon` bundles in `XenonApp/Resources/` listed by category in
  `XenonApp/Resources/AppIcons.json` (Settings reads that manifest directly, so adding an icon or category needs no
  Swift edits). Scaffold a new alternate icon with
  `pnpm app-icons --new <IconId> --title "<Title>" [--subtitle "<Subtitle>"] --category <id> [--category-title "<Title>"]`,
  by default keep the shared sculpted Liquid Glass X (`AppIcon.icon/Assets/Symbol.svg`) over a full-bleed `fill-specializations`
  (Default + Dark) and a non-blank atmospheric `Field.svg` (no Safari-style compass dials or wireframe dev grids), then
  run `pnpm app-icons` to validate, regenerate Light/Dark Settings previews via `ictool`, export the small bitmaps
  that [Release builds ship for iOS 18](README.md#alternate-app-icons), and update `Xenon.xcodeproj`.
  Preview Default, Dark, Clear, and Tinted renders with `ictool` before committing icon changes, and get approval before
  changing the primary `AppIcon.icon`. Preserve approved alternate silhouettes, including Xe.
- A change to the shipped app (`XenonApp/`, `Core/Sources/`, `Config/`, `project.yml`) adds its release note,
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
- Never add the default-browser entitlement to a signing profile Apple has not approved; see the README's
  default-browser section.
- There is no `docs/testing.md`. The test commands live in the README's [Build](README.md#build) section, and `Docs/`
  holds design evidence only.
- CI routes each change to its suites through `.github/ci-suites.json`; `CI Gate` is the required check. Every
  tracked path needs a rule there: `scripts/ci-routing.test.cjs` fails CI for a path no rule names, so a change that
  adds a file a rule does not cover adds or extends a rule in the same change. The merge queue
  builds the app and runs the affected tests once per PR, on GetMac. PR runs never build the app.
- After focused proof and local review, push and open an app PR as a draft immediately. Start any
  required DevApps delivery in parallel with review. Mark it ready after the review round and corrections. Require
  green PR checks, focused local results and any required device approval before merge.
- Merge by adding the PR to the [merge queue](README.md#merge-queue) with the command there, not `gh pr merge`. The
  queue builds the app, runs the affected tests and merges the PR. The command returns first, so keep watching the PR
  and confirm the merge on `main` before closing the ticket. If the queue drops the PR, read the failed `merge_group`
  run and fix it.
  Never push to a queued PR: that takes it out of the queue.

**Validation.** Read the [native test workflow](README.md#native-test-workflow) before adding or changing tests.
Every agent, including Factory workers, runs `pnpm test:focus` for the behavior it changes. The affected
selection runs in the merge queue and is the app PR gate. Don't repeat it locally. Preview it with
`pnpm test --dry-run`. The selector checks responsiveness for native work and runs Swift package tests
for changes to package inputs. It selects hosted tests, UI journeys and devices from the diff.
Add `pnpm test:focus` for any changed behavior the selection misses and update its owner mapping. Preserve UI evidence for changed interactions
and inspect revised wording on affected layouts. Use the Xenon scheme and the shared Simlock queue.
Keep local runs serial per checkout. Never dispatch or wait for a separate full regression for an
ordinary PR. If a local run is interrupted, keep the completed cases and pass only unrun selectors to
`pnpm test:focus` on iPad or `pnpm test:phone` on iPhone. Report the original tested commit for any
reused local results. Always require CI on the current PR head and in the merge queue.
Use the changed methods and smoke tests in the preview. Unmapped native inputs get smoke coverage.
Add focused tests for uncovered risks, especially privacy and session restoration. Never substitute
a smoke pass for direct proof of the fix. [Hosted regression](README.md#hosted-regression) runs on
five parallel GitHub-hosted Macs for main and manual CI. Releases reuse a complete pass on the selected
commit or run the tests selected by the changes since main's last complete pass on one GetMac runner. A rebuild may skip it with `skip-regression` only when the
owner asks for that build.
Record the selection and results in the PR.
Inspect existing results with `pnpm test:health <bundle.xcresult>`.
Rerun only failures with `pnpm test:failed <bundle.xcresult>` and report the original result separately.

- `xcrun swift test` runs `XenonCoreTests` (`Core/Tests/XenonCoreTests`) for `Core/`.
- `pnpm test:focus` runs selected `XenonTests` and `XenonUITests` (`UITests/`) on iPad.
- `pnpm app-icons --check` verifies `AppIcons.json`, `.icon` bundles, Settings preview imagesets and small icon sets match.
- `node --test scripts/ci-routing.test.cjs` runs the routing test for CI changes.
- `node --test site/build.test.mjs` builds and tests the website for `site/` changes.

**Responsiveness is a release requirement on iPhone and iPad.** Tabs, Close, the address field, Return and Report a
Problem must work with storage or WebKit held. Never join a worker from the main actor, wait for a snapshot to
present controls, rely on a page timer for first paint, or run Keychain, image preparation, file access, library
decoding or ranking in a view update. Keep defaults notifications on main and preserve private isolation across
late replies. Use the [responsiveness budgets and release checklist](README.md#responsiveness) on every app PR.
The affected selection runs the applicable checks above. A change to
these owners must extend the applicable deterministic checks. A timing sample alone cannot prove independence.

## Main CI repair

Keep main and manual regression on five GitHub-hosted Macs. Never switch these jobs to GetMac or
suggest doing so, even for a retry or rollback. GetMac is reserved for the merge queue and release fallback.

When Factory assigns a failed `ci.yml` run, verify the repository, main branch, event and commit before
acting. Ignore cancelled runs and PR checks. Read the failed job logs and `xenon-health-*` artifacts first.
Use the matching `xenon-regression-*` bundles for navigation, startup and rendering evidence. Distinguish
runner failures from failed tests. Treat a green retry as evidence of intermittency and investigate the cause.

Merge verified fixes through the normal PR process. For every failure left on main, update the
existing Kanvil ticket or open one if none covers it. If a fix needs an owner decision, record the
blocker and next action on the ticket and finish the repair job without prompting the owner.
Never widen timeouts to get a pass or bypass a check. Account for every failed job in the completed
Factory report. Link downstream gate failures to their underlying cause and include the IDs of
all tickets covering unrepaired jobs in `createdTaskIds`.

Search Kanvil by test identifier and shared fixture before opening a ticket. Attach run and job links,
commit, device, runtime, original result and each focused retry. Group cases only when they share an
owner and failure mode. Keep app diagnostics and private data out of public reports. Follow the test
failure rules above and the test-audit defect loop. Keep release verification off personal Macs.
A repair or health report never authorizes a release.
