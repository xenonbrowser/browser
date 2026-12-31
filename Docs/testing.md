# Testing and CI

## Native test workflow

Run the tests for what you are changing with **`pnpm test:focus`**, from the repository root. The
[merge queue](#merge-queue) runs the whole affected selection before a PR lands, so don't repeat it locally. Preview it with `pnpm test --dry-run`.
The shared agent wrapper leases named simulators through Simlock. Keep one worker and one destination
at a time per checkout. Independent checkouts can use separate leases concurrently.
The defaults are iPad Pro 11-inch (M5), iPhone 18 Pro and, for [tests that need one](#iphone-duo-tests), iPhone Duo.
Only set `XENON_IPAD`, `XENON_IPHONE` or `XENON_DUO` to pin a device already leased to this job.

| Need | Command |
| --- | --- |
| One package behavior | `xcrun swift test --filter BrowserMenusTests/settingsSearchFinds` |
| Ad filter converter (Rust) | `cargo test --locked --manifest-path Core/AdblockFFI/Cargo.toml` |
| Responsiveness checks and package tests | `pnpm test:fast` |
| Preview affected tests and their estimated duration | `pnpm test --dry-run` |
| One hosted method | `pnpm test:focus XenonTests/BrowserSessionTests/testLaunchDoesNotReadTheLibraryOnMain` |
| One UI method | `pnpm test:focus XenonUITests/SettingsUITests/testSettingsSurface` |
| All hosted tests or all UI tests on iPad | `pnpm test:integration` or `pnpm test:ui` |
| iPhone responsiveness selection | `pnpm test:phone` |
| Interrupted iPhone selection | `pnpm test:phone XenonUITests/XenonUITests/testReturnOpensTheCompletedLocalService` |
| Explicit complete local regression | `pnpm test:full` |
| Inspect outcomes, skips, failures and slowest cases without launching anything | `pnpm test:health path/to/tests.xcresult` |
| Rerun failed methods on the original simulator model and runtime | `pnpm test:failed path/to/tests.xcresult` |

Local builds copy an identical AdblockFFI framework from `~/.cache/xenon-adblock/<hash>/` across worktrees.
Changes to the crate, headers, lockfile, build script, targets or toolchain start a fresh build. CI bypasses
this local cache. Ordinary UI tests disable Christmas snowfall at launch. The hosted start page check sets
the preview date and both holiday switches in its isolated defaults.

Choose methods that prove each changed contract. After a conflict-only rebase, inspect the resolution
and the new preview. Keep results only for verified equivalent inputs, devices and coverage. Run the
changed or unverified methods instead of repeating a hundred tests because the commit changed.

Before building, the local runner names the owner of each suite or target and estimates the test work
across all selected devices. It counts method declarations, so a parameterized test counts once.
The estimate uses measured GetMac times for named UI methods, class averages and the hosted iPad average. It excludes the
build and queue waits. The preview includes tests whose previous results might be reusable.

`pnpm test` (also `pnpm test:affected`) and `pnpm test:focus` stop before the build for any whole UI
class, the UI target or more than 15 UI methods across devices. A dry run always shows the plan.
Local affected runs can narrow an app owner's UI suite when recorded coverage proves which methods
missed the edit. Direct fixture changes keep their suite. For a shared fixture or a high-risk change
that needs the wider run, give the reason explicitly, for example
`pnpm test:focus XenonUITests/EdgeToolbarUITests --allow-broad "shared toolbar setup changed"`.
The guard leaves CI, failed-test retries and explicit phone, integration, UI and full runs unchanged.

`test:focus` takes one or more Xcode identifiers. Quote Swift Testing signatures containing parentheses.
It runs shared tests once on iPad, even when they can fold a Duo. The compact rail runs in a hosted phone-landscape
window. The runner sends keyboard tests to iPhone and Duo-only tests to Duo, including those in a named suite. Mixed selections build once.
Put `--phone` or `--duo` before the selectors to run them on that device alone. For example, to exercise a fold, run
`pnpm test:focus --duo XenonUITests/EdgeToolbarUITests/testReturningToLoadedProfileShowsTheDocumentEvenAfterReload`.

For a pending feature, [regenerate owned sources](building.md#add-an-implementation) after edits.
Pass the generated test flags explicitly, as CI and `pnpm test:fast` do.
For example, `xcrun swift test $(node scripts/lib/features.mjs swift-flags) --filter SyncModelTests` runs the
simulated account tests. Without those flags the package proves ordinary builds leave Sync out.

For a package failure use `xcrun swift test --filter` with the failed test name. Verify it actually ran.
Keep the first failure and the focused rerun as separate evidence. If the runner failed before identifying a
test, diagnose the build, simulator or crash log first. The rerun command refuses an empty selection.

For an interrupted run, read the original selection in `run.json` and the completed cases in
the result bundle. Pass only the missing selectors to `pnpm test:focus` for iPad or
`pnpm test:phone` for iPhone. Without selectors the phone command runs the entire phone selection.

The default command compares the merge base with `origin/main` to this checkout, including staged,
unstaged and untracked work. It uses the CI paths and the feature owners in `scripts/test-ownership.json`.
All native plans run the responsiveness checks, whose rules name Swift declarations, so code can move
between files. Rename or remove one and `scripts/check-responsiveness.mjs` asks for a review of its rule. Local and merge queue Swift package tests run for changes to
`Core/`, `Package.swift` or `Package.resolved`. The queue also runs them if it cannot compare the base.
Changes to the responsiveness checker and third-party bundle test run their Node checks without
adding simulator targets. The merge queue always builds the app and the simulator tests for an iOS PR.

- A change to an XCTest method selects that method. A class helper selects the methods that call it,
  including through other helpers. Changes to class setup or unsupported declarations keep suite
  coverage. Swift Testing suites retain their package or app-hosted coverage.
- Session edits follow skip conditions through helper calls on each device. A skip in an unrelated
  method does not widen the selection. The standard simulators satisfy iOS 26 availability guards.
  When a selected method might skip, XCTest runs its owning class so a skipped method is never
  the only proof requested. A tab, launch or navigation fixture edit otherwise selects the methods
  in that extension. Changes to the shared session base keep all six suites on iPad and viewport
  coverage on iPhone. Full iPhone regression includes all six suites.
- A change to a helper in `BrowserUITests.swift` also finds callers in unchanged suites. Up to eight
  callers run directly. Larger sets sample two distinct classes in file order and keep matching
  iPhone journeys. Direct test edits always add their own coverage. Name matching can include extra callers.
- Shared UI launch setup selects critical UI journeys. The app-hosted browser fixture selects hosted
  checks. Common app code, shared page origins and unmapped native inputs use targeted smoke tests
  for launch, held storage, privacy, navigation, tabs, typing and Return on iPad.
  Unmapped paths appear in the preview. The preview keeps the tests selected by other changes.
  The generated `Xenon.xcodeproj/project.pbxproj` requests a build without adding smoke tests.
  Changes to `project.yml` still select smoke and bundle checks.

`pnpm test` and the merge queue use the same device rules. The compact layout and viewport owners in
`phoneOwners` select the hosted rail on iPad and the keyboard tests on iPhone. Direct edits to the
keyboard and hosted viewport tests also keep their iPhone coverage. Shared profile, feedback, help and highlight journeys
stay on iPad. Affected releases keep the broader iPhone owner, smoke and journey lists. Full regression
uses its own fixed iPhone selection.

### Starting a UI scenario

On a Debug simulator, the first eligible method launches Xenon. Later ones ask that process to
retire its stores, clear website data and downloads, replace its launch defaults and connect a
fresh browser. The runner waits for a unique acknowledgement. A failed reset fails the test.
The next method starts cold after a failure, a process exit or an incompatible launch.

Keep cold-start requirements in `BrowserUITests.warmCandidate`. Restoration checks, first runs,
process-wide settings and relaunch journeys need a new process. A single fixture page used
only to set up another interaction can load in a fresh store in the same process. The runner also
forces cold launches for coverage and failed-method retries. For a new journey that measures
motion, configure `["-xenon.fastMotion": "NO"]` before opening the app. This keeps the normal
window and spring speeds. Leave Reduce Motion unchanged.

Turn the device only by setting the test's `orientation`. Set it before the first access to `app` to launch
that way, or later to turn an open Xenon. The default is landscape. XCTest waits up to a minute after a turn for
the animations of every app in front, including the Xenon an earlier test left, so the shared class ends that one
before a cold launch. A test that reuses the running Xenon keeps it open, so its turn can still wait.
Turning an open Xenon returns once its window rests in the new shape, so the next line can read any frame.
`test-rules.json` rejects a direct turn.

In `SettingsUITests`, use `launchSettings("profiles")` with a `SettingsPage` raw value
when reaching the page is setup. Call `launchWithWorkProfile()` first if a second profile is needed.
Its Work profile starts with every filter list off, so opening it compiles nothing while its page loads.
For a followed report, `launchWithFollowedReport("myReports")` uses the local preview intake and the
normal verified feed. The report is sent once Report Notifications is on and iOS allows it, so its alert
never arrives before the test is ready. Pass `tabs: false` to either launch when an empty tab overview is
only setup; the report then also waits for Settings to close. Launch routes apply once. Keep the menu,
search and notification journeys on their real entry points. The feedback form and its confirmation belong
to `FeedbackHostedTests`.

### Which UI journeys run

The local preview and merge queue use the same `queue` rules in `scripts/test-ownership.json`.
The selector reads both sides of Swift edits with the [responsiveness checker](responsiveness.md)'s
declaration parser. A qualified member such as `BrowserChrome.pageZoomButton()` selects its own
contract even if moved into an extension in another file. The map covers BrowserStore, BrowserTab,
BrowserRootView, BrowserChrome, the feedback sheet and BrowserLayout. Mixed or unfamiliar edits
keep file ownership. Add a member under `declarations` when it has a distinct contract. An overload
shares the name's tests.

- App-hosted contracts, smoke checks, explicit regressions, privacy and session boundaries, direct
  test edits, phone-only and folding tests keep their assigned coverage.
- Each key in `representatives` names a complete group of journeys. When a file owns that group,
  its listed representatives run. The other permutations run when a declaration or test edit selects
  them, a different owner needs them or the recording shows a feature-specific hit. A second feature
  that owns just one of those journeys keeps its own selection. There is no test-count limit.
- A hit on a line reached by at least 95% of recorded iPad journeys is weak evidence, common at launch.
  By itself it cannot promote a permutation. The five-Mac regression on `main` still runs every class.
  Affected releases use the full file lists and their separate device rules.

For other listed iPad journeys, `main`'s [recording](#hosted-regression) must show a miss on every
edited line and another test must account for each edit. Insertions use the neighbouring lines.
The comparison ignores blank lines, comments, imports, brace indentation, standalone attributes
and plain stored properties without an initializer. Moving a closing brace across code can change
which statements run, so that edit stays unclaimed. Calls, initializers and computed properties still count.
Missing or changed recorded lines, new or deleted files and unavailable maps cannot prove a miss.

`pnpm test --dry-run` and Changes print comparison counts. `pruned` means a proven miss, `hit` includes
shared startup hits, `unclaimed` means an edit lacks usable line evidence and `no-record` means there
was no comparable test recording. Counts are per file and test, so they can exceed the number of
distinct tests. The final device lists include mandatory checks and reflect representative choices.
The selector downloads the newest available shard maps in parallel with `gh`, keeping saved copies
in `~/Library/Caches/xenon-ui-coverage` if a download fails. The replay fixtures in
`scripts/queue-replay.json` preserve changed paths and direct UI selectors from #454, #457 and #460.
Run `node --test --test-name-pattern='queue replay retains' scripts/xenon-tests.test.mjs` to compare
the file lists with queue selection without relying on live maps or Git history.

### iPhone Duo tests

`scripts/test-selection.mjs` finds the UI tests that need an iPhone Duo in their code, helpers included, so there is no list
to keep (XEN-528):

- A test that reaches a skip reason starting with `"Requires the Duo`, such as `requireDuoCover()` in
  `BrowserUITests.swift`, runs only on the Duo.
- A shared test that reaches `simulatorHinge()` keeps its ordinary run. On a Duo it fails if the hinge can't move.
  Move the hinge with `fold(to:)`. A fold leaves system animations standing still, and the helper stops XCTest from
  waiting a minute for them before each later touch. It returns once XCTest reads the window at the new display's
  size. Until then every frame reads a third of its size.

For `pnpm test` and the merge queue, only a direct test or helper edit or a matching entry in
`duoOwners` selects a Duo run. Each entry names the journeys for that layout, hinge or cover change.
A profile change in the same batch still gets only its iPad run. Full regression and releases run all
selected Duo cases, including indirect folding journeys. A skip on the Duo is a failure, on a retry as well.
CI uses the Xcode 27.3 pin in `.github/actions/setup-ios` and the matching iOS runtime for every device.
Each Mac builds once. Its selected destinations run in order with the same `.xctestrun` and separate result bundles.

Aim for ordinary PR validation under ten minutes. Check the preview against the actual change.
Add a focused reproduction and an owner mapping for any missing behavior. For high-risk changes
such as privacy boundaries or session restoration, explicitly exercise the affected failure modes
on the relevant devices. Keep all required device approvals. Main retains full regression.

A checkout serializes native commands and retains one incremental DerivedData tree. Local simulator
commands share a generic arm64 build across `test:focus`, `test:phone`, `test:failed` and `pnpm test`.
The runner compares tracked and untracked native file contents, build settings and Xcode version
with `.build/local-build-manifest.json`. It also verifies the run specification and both app bundles,
including their test plug-ins. Matching products work even in a dirty checkout. Missing or damaged
products or a changed input trigger `build-for-testing`. If inputs change during compilation, the
runner stops before XCTest and leaves no reusable manifest. Delete the manifest to force a rebuild.

The build slot is released before `test-without-building` requests a lease for each selected destination.
Another checkout can compile while tests run. Explicit selections always execute, even on a build hit.
CI uses its own build products. The rules for reusing passing results are separate, as described below.

Local Swift and Xcode builds request half the available cores (up to eight) when the pool is idle.
They request up to three jobs under memory pressure, alongside another build or when pool status is
unavailable. Set `XENON_BUILD_JOBS` to a positive integer to override the request. The host's
`test-pool` can impose a lower limit.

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

Local runs print a timing line and save the same measurements in `run.json`. The checkout lock
wait (`lockWaitSeconds`), product verification or compilation (`buildSeconds`, `buildReused`) and
reused selectors (`reusedCount`) belong to the command and are shared across its destinations.
Count them once. Each simulator attempt records its own `selectedCount`, `expandedMethodCount`
and `simulatorSeconds`, including time waiting for the wrapper to lease a device. The record
includes `simlockLeaseId` when exposed and `broadReason` when supplied. A fully reused selection
writes a single `reuse` record with zero newly selected methods and no new result bundle.
Its `reusedPasses` map pairs each device and selector with the original commit, validation key
and result bundle from the validation receipt.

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

## CI

Opening, reopening, pushing to or marking a pull request ready for review starts CI. Supersede cancels only
older unfinished runs for that PR, including a draft run on the same commit.

CI (`.github/workflows/ci.yml`) is a thin router and gate that runs on every pull request, in the merge queue, on every push to `main` and on manual dispatch, calling each suite's reusable workflow (`ios-verify.yml`, `tooling-verify.yml`, `rust-verify.yml`, `site-verify.yml`). It routes each change through `.github/ci-suites.json`, following the shared [CI contract](https://github.com/MaudeCode/.github/blob/main/CI.md): documentation-only PRs run no suite, UI test sources run both `ios` and `tooling`, the UI test allowlist runs only `tooling`, app changes run the `ios` suite (a simulator build, the affected tests and Swift package tests for package changes in the [merge queue](#merge-queue), full verification on `main`), the ad filter converter in `Core/AdblockFFI/`, `rust-toolchain.toml` and `rust-verify.yml` run the `rust` suite (`cargo test`, on pull requests too), `site/` and `site-verify.yml` run the `site` suite, non-build runner, selection, health, responsiveness and size scripts, `tooling-verify.yml`, the suites file, release workflows and the Git hook run the `tooling` suite on Linux (including `scripts/check-responsiveness.mjs`), `.github/workflows/ci.yml` runs all Linux suites (`tooling`, `rust`, `site`), test rule and duration configs run `tooling` and `site`, build-coupled scripts (`pinned-releases.cjs`, `release-notes.mjs`, `lib/cli.mjs`, `app-icons.cjs`) and the iOS verify workflow and its setup run the `ios` suite, and shared setup, `run-node-tests`, `package.json`, lockfiles and `.node-version` run every suite. A change to the suites file is also routed by the file on `main` and runs the suites either version selects, so it cannot skip a suite by editing a rule. Every tracked path must match a rule: a path no rule names fails the routing test. A manual run on main runs every suite. `CI Gate` reports whether the selected suites passed and is the check `main` requires.

## Merge queue

PR runs check the tooling, the site and the release note. They never build the app. GitHub's merge queue builds the
app on GetMac for iOS changes and runs the [selected tests](#incremental-merge-queue-selection) on the combined commit.
It then squashes the PR into `main`. The selection decides which jobs run side by side on separate Macs.

Ruleset `29112483` builds at most two queue entries at once and merges one or two under `HEADGREEN`.
The queue and release fallback share **six GetMac slots**. The number in each job name identifies
its repository-wide concurrency group. Each group admits one job and queues collisions with
`queue: max`, so even simultaneous scheduling decisions cannot start a seventh Mac or replace a
waiting shard. Hosted runs on `main` and manual regression use independent groups.

- Shard 0 builds the app and checks responsiveness, icons and size. It runs selected Swift package
  and bundle checks and all selected iPad app-hosted tests.
- When both iPad and iPhone tests are selected, the second Mac runs iPhone and [Duo](#iphone-duo-tests)
  tests and takes a share of the iPad UI methods. Otherwise shard 0 owns the selected phone destinations.
- Changes reads pending, queued and in-progress workflows once per run ID. It counts each unfinished
  GetMac job from the latest attempt, even before runner assignment or while cancellation is pending.
  It reserves three slots while a peer plans or a release may need full fallback. Required jobs prefer
  free groups and wait if necessary. Each waiting job reduces the budget for an optional iPad shard,
  even when several jobs share a group. Incomplete capacity data disables that shard. With a slot left,
  Changes tries it when the longest assignment exceeds 480 seconds excluding the common build and
  keeps it only if it saves at least 120 seconds.

When GitHub rebuilds the main queue, **Supersede discarded queue runs** runs on Linux independently of
the Macs. It uses the cleanup script from `main`. Before cancelling an older CI merge group, it rechecks
the attempt and confirms the commit is absent from both the complete queue and its branch refs.
Incomplete, inconsistent or changing snapshots stop cleanup. The job log records each cancelled run
ID, commit and reason. Changes still counts those jobs until they finish.

Changes expands whole iPad UI classes into methods for partitioning, keeping unfamiliar declarations
together. It assigns the longest methods first to the least loaded Mac, counting checks, hosted tests
and phone work before distributing iPad tests. Each expanded method needs a result. A device skip
needs an executed sibling on that shard, and directly requested methods still have to run.

`scripts/getmac-seconds.json` records rounded mean first-attempt iPad durations per method from
GetMac runs 51928399078, 51953468292, 51970382371, 52020897536 and 52026244562. To refresh it,
group the first timed XCTest pass or failure per run by class and method, excluding skips and retries.
New methods use their class mean and unknown classes use 35 seconds.

`CI Gate` needs every job that started to pass. Merge-queue jobs use `fail-fast`, so a failure in one shard cancels the
remaining GetMac runners immediately instead of burning minutes on an entry that will not land.
Building and testing after every push would spend GetMac minutes on commits that a later push replaces.

The queue warms simulators during the build. Local and CI test builds skip Xcode indexing. Every CI build
shrinks the icons, but only the first Mac checks the compiled catalog. The queue restores the ad blocker from
`main`. Both the queue and `main` save icon catalog and SwiftPM cache misses to GitHub. SwiftPM uses
`.build/swiftpm` so a restore cannot replace the ad blocker, icon catalog or test results. The disposable
bundle, icon and [feature isolation](building.md#temporary-features) tests run for changes to
`XenonApp/Resources/`, `Core/Sources/Features/`, the project or package spec, build configurations, feature declarations or their scripts. On `main`,
shard 2 always runs them and the package tests.

A change that selects no simulator test is only built. The first job also compares the built app with its [recorded
size](../AGENTS.md#app-size), as the first Mac on `main` does after its tests. Failed tests get the same focused
retries as [hosted regression](#hosted-regression). For the results, download `xenon-regression-0-*` or
`xenon-regression-handset-*` for the separate iPhone job. Duo results are in the artifact of the Mac that ran them.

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

### Xcode compilation cache

On pushes to `main` and in the merge queue, each Mac that builds the simulator app clones the checkout
to `/private/tmp/xenon-ci/src` and uses `/private/tmp/xenon-ci/DerivedData`. Xcode resolves symlinks in
compiler inputs, so the build needs a physical directory on each disposable Mac. The test runner and
artifact uploads stay in the original workspace. The coverage reader strips the build's source root.
Main instruments only Xenon and XenonCore, the modules the UI map reads. Dependencies and extensions
therefore compile with the same flags on both hosts. A fixed Swift batch count keeps the groups of
source files independent of the Mac's core count.

Both hosts use GitHub's cache endpoint. Only shard 1 on a push to `main` saves a miss. The key covers the
architecture, Xcode version and build, `Package.resolved` and `project.yml`. A prefix match can reuse
other compilations from that toolchain. Xcode checks each task's inputs. Only `.build/compilation-cache`
travels between runners. The upload is skipped if that directory exceeds 1 GiB, repository usage is
unavailable or the projected total exceeds 9 GiB. Manual runs, release verification and the queue's
package-only job skip this cache.

To compare a warm queue job with a cold one, add the restore, checkout clone and simulator build step
durations. Check the matched key, Xcode's `CompilationCacheMetrics` and the compiler's per-target cache
remarks for package and extension hits. A GitHub cache match alone does not prove Xcode reused work.

### Incremental merge-queue selection

Each queue head includes all the PRs ahead of it. Changes imports
the pinned shared router directly from its checkout, without installing the app dependencies. The router's
`landingBase` is the merge base with `origin/main`. App size, provenance and the Linux suites always use
that cumulative comparison. Changes freezes one JSON manifest with iPad, iPhone and Duo selectors,
package and bundle decisions, coverage counts and any shadow plan. The Xcode 27.3 iPad runs all its
tests together, so `pad273` and `skipPad` are empty. Up to 64 KiB travels inline. For larger selections
Changes uploads `queue.json` once and sends its name, the job matrix and shadow check flags. Each Mac
uses that same manifest for checks, warm-up and execution, including Duo on the shared build.
An unavailable manifest fails the affected job. Only Changes reads coverage maps. An unreadable
landing base still routes to full regression.

The repository variable `XENON_QUEUE_MODE` controls selection.

- **`shadow` (default)** runs the cumulative selection. The Changes log compares it with a hypothetical
  incremental run and lists omitted tests by device. Check the Mac jobs for warnings that incremental
  selection would have missed a failure, including a failure that passed on retry.
- **`incremental`** requires the effective merge queue rule on `main` to come from ruleset `29112483`
  with `ALLGREEN`. Missing, ambiguous or unreadable proof leaves the run in shadow mode.
- **`off`** runs cumulative checks without the comparison. Use this to roll back before changing the queue rule.

Under `HEADGREEN` a passing successor can carry a failed predecessor, as in #462 → #466. Under
`ALLGREEN` every predecessor must pass, so a flake can force the queue to rebuild the entries behind it.
Before switching the ruleset, review completed shadow runs on stacked entries for missed failures.
Keep shadow mode until that review finds none and the owner approves the ruleset change. Change the
rule first, then enable incremental selection. A failed or cancelled run with incomplete results
cannot establish that a comparison was clean.

The shared router verifies the event head, checkout and first-parent chain before returning the immediate
predecessor as `entryBase`. A single entry, a rebuild on main or uncertain ancestry uses `landingBase`.
If there is no usable base, run full regression. For a verified stack the selector compares both diffs.

- A non-overlapping entry with no iOS paths skips GetMac. Check the actual paths when replaying
  #460 → #463 → #465. The last entry edited `ios-verify.yml`, which itself selects iOS. An equivalent
  edit to the tooling workflow can skip the Macs.
- Disjoint iOS features run their own affected tests on the combined build. Tests owned by both sides
  survive coverage pruning, and shared launch, navigation, storage and privacy journeys run as guards.
- Overlapping paths, ambiguous routing, shared infrastructure, project or dependency changes, global
  fixtures and unresolved iOS ownership keep the cumulative selection. A smoke fallback alone never
  proves a change is independent.

## Hosted regression

Ordinary PRs use focused local tests and the [merge queue](#merge-queue). Never dispatch a full branch regression
as a PR check. Manual dispatch outside main requires an explicit request for that diagnostic
and `branch_regression=true`. Scheduled and manual runs on main need no extra input.

Every push to `main` runs full simulator regression on five GitHub-hosted Macs, even for notes-only
commits that might be selected for release. One push run tests at a time and always finishes. Pushes that arrive
meanwhile wait, and only the newest of them runs next (XEN-503). The suite router
compares against the last successful run so changes from skipped runs carry forward. Manual dispatches,
including the daily full CI run through Pipeline, and manual reruns have independent concurrency groups.
When GitHub drops a shard without ever giving it a runner and nothing else failed, the CI runner retry
workflow reruns only the missing shards on the same commit, up to six attempts in all, even if `main` has moved on
(XEN-509). It does the same for a [release](releasing.md#a-release-that-never-got-a-mac). A job that ran and failed is
never retried. The next push waits for the missing shards before it asks for Macs, for up to five hours, so the two
never compete.
The merge queue runs one to three [GetMac jobs](#merge-queue) per PR, by what the PR and those ahead of it select.
Simulator builds target arm64 on Apple silicon. No simulator job gets signing credentials.

On GitHub, four Macs split the iPad UI classes by test count. The Favorites menu test stays with
`StartPageUITests` on iPad. A change to the Xcode setup action also selects it in the queue because
earlier simulator runtimes stalled on each long press. The fifth Mac runs the iPhone selection followed by the [Duo tests](#iphone-duo-tests).
On GetMac, three Macs split iPad classes by estimated runtime. The runner multiplies each class's current
test count by its measured average seconds per test. New classes use 35 seconds per method. The third Mac
also runs the iPhone and Duo selections.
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

Each GitHub Mac first removes the watchOS, tvOS and visionOS runtimes. Its image registers one tvOS version twice, and
macOS unmounting the copy can crash the simulator's launch service during the tests.

A stock iOS simulator's first boot starts about 280 processes, enough to keep a 3-core hosted Mac fully
busy for a whole shard (XEN-320). Before booting, each shard turns off the services the tests don't use
with the pinned [simslim](https://github.com/mobai-app/simslim) and `scripts/simslim.json`. It then loads
loopback pages in Safari, one after another, until one commits in under 1 s or five in a row each commit in
under 2.5 s. It starts no new page after 3 minutes, and the tests run either way. A test that needs a service
the profile turns off adds it to the profile's `except` (a category) or `keep` (a launchd label).

A failed simulator test gets at most two more attempts on the same device and build. Each attempt
selects only the methods that just failed. A warning identifies the retries and the original failure
remains in the results. A retried method that now skips its device check ends its retries: the first
attempt failed before reaching the check. If XCTest crashes or times out while preparing to run tests,
or the simulator's launch service dies while starting the test runner (`Mach error -308` or
`Channel disconnected`), and that system failure is the sole result (whether or not a crash report includes a symbolicated
`handleStalledWait:` frame), CI relaunches once on the same simulator. No completed test repeats.
Missing results, missing selectors, other infrastructure errors and exhausted retries fail the job.

XCTest ends a CI test that hangs after 2 minutes (a 90 s allowance, rounded up to whole minutes) and records it as
failed. No test may ask for more than 3 minutes. If `xcodebuild` itself prints nothing for 180 s, the runner kills it,
restarts the simulator and runs the same tests again. That uses one of the two retries, and a warning names the
attempt. The killed attempt leaves no readable result bundle, so any test it had already failed shows only in the job log.
Local runs use the Simlock recovery above instead.

SpringBoard can also hang in an animation that never ends. Every later test on that simulator then waits a minute or more
and most fail, on each retry as well. When XCTest gives up on SpringBoard's animations for the second time in a run, the
runner interrupts `xcodebuild`, restarts the simulator and runs only the tests that have not passed. That also uses one of
the two retries, and the tests that failed before the restart keep both results in the health report. Waits on Xenon's own
animations never do this, because the app may be at fault.

A hosted Mac can lose DNS for minutes. When an artifact upload fails, the job waits up to 10 minutes for GitHub to
answer and uploads once more. Only a failed second try fails the job. When a filter list cannot be downloaded, a
test build uses the copy main last saved to GitHub's cache.

The phone selection and other Macs still report their own results after an iPad failure.

The release preflight reuses a successful `ios / native regression` check on the exact release commit on `main`
and then runs no tests. Otherwise the release tests what changed since the newest earlier commit on `main` with
that check (XEN-502): one GetMac job runs the tests `pnpm test` would list for those changes, without leaving any out,
and any test that failed for good on `main` since then, including Duo tests.
`node scripts/release-tests.mjs <sha>` prints that commit and those tests, and
the preflight's summary names them. The full suite runs in three GetMac jobs only when `main` has no earlier full pass
or its failures cannot be read. A break the selection does not cover can reach a release, and main's next full run
reports it. Internal-only TestFlight builds
keep their separate policy. A rebuild can [skip the regression](releasing.md#releasing) when the owner asks for it.

## Test health and repair

Each simulator shard writes a job summary and a small `xenon-health-*` artifact alongside the full
results. Its `test-health.json` lists the tested commit, model, runtime, method and ordered outcomes
and durations for failures and cases exceeding the repository budget. A pass after failure is reported
as flaky. A skipped retry cannot count as recovery.

The budget measures a UI test's own stages. XCTest's launch of the app (ending the previous instance,
attaching and waiting for idle) takes about 10 s on a hosted iPad. A warm local launch of the system
Settings app takes as long as Xenon's (XEN-337). A slow attempt records that time as `launch` and the
summary shows it beside the duration. Each relaunch adds another launch, so restart only to prove a
lifecycle transition.

XCTest also gives up after 60 s on an app whose animations never report their end. A slow attempt records
those seconds as `idle`, outside any launch. They stay in the budget, because the app may be at fault: read
the activity log to see whether the wait came before the test opened Xenon. If the recording shows Xenon at rest
while the wait runs, call `skipAnimationWait()` before the action that starts it and wait for each result yourself.

Forge watches failed `ci.yml` runs on `main` and starts a repair session. A separate daily T3
review checks the compact artifacts from completed runs, including green runs. It searches Kanvil before
filing a recovered failure or a repeatedly slow test, appends new evidence to existing coverage and skips
cancelled runs. GitHub runners need no tracker credentials. See [Main CI repair](../AGENTS.md#main-ci-repair).

For copy changes verify screenshots on affected layouts for wrapping, clipping and obscured controls.
Include the selected tests and evidence in the PR. Required CI still applies to the final head.

## Hosting a screen in XenonTests

Put app-only XCTest suites in `HostedTests/` with the class name as the filename. Xcode tracks the
folder automatically and Swift Package Manager skips it. Run `pnpm test:focus XenonTests/HostedViewSmokeTests`.
An edit to one suite selects that suite or its affected methods. Both shared harness files select hosted smoke.

Subclass `HostedView` for the same display waits, accessibility lookup and automatic window cleanup.

```swift
let host = try await HostedBrowser(in: self)
let window = try host.mount(.settings(), variant: .init(size: HostedSize.duoInner, style: .dark))
let row = try await awaitElement("Browser Theme", in: window)
XCTAssertTrue(HostedAccessibility.activate(row))
try await awaitElement("Default", in: window)
```

Use `hostWindow(view, variant:)` for a standalone view. For a screen that reads the browser, mount
the smallest matching `HostedBrowser.Screen`. Seed its fixture in the initializer's trailing closure.
Pass `feedbackPreview: FeedbackPreview()` to use the in-process inbox. For site panels, call
`try await host.load(page)` with a `LocalPageFixture` before mounting. The fixture owns its defaults,
profile, scene and test files. Dismantle a window before a second layout with `hostedScene.dismantleWindows()`.

Wait for an action's observable result with `awaitElement` or `awaitCondition`. Use
`requireElementScrolling` for a lazy list and `windowPixels` for point samples from one committed frame.
Pass `atRest: true` to `requireElementScrolling` when the row must stop moving first. It scrolls again if the
list drops the row. `reader(for:in:)` returns the scroll view around some text once that view has its size.
If a selection can appear before the underlying color changes, pass a `matching` predicate to
`windowPixels`. It checks each new sample against the same deadline.
For end-state checks, `variant: .fastPadPortrait` speeds up Core Animation on the disposable
window only. Use the default speed when sampling pixels, measuring movement or checking a gesture
during a transition.
Synthetic windows use a local keyboard by default. Set `usesLocalKeyboard: false` only for a keyboard
check. Keep real gestures, system UI, hinge changes and cold relaunches in XCUITest.

## Adding a test

Find the test that would catch the regression and extend it first. Choose the first tier that can prove it.

1. Default to `XenonCoreTests` with `swift test` for logic, persistence, networking and presentation policy.
2. Use `HostedTests/` in `XenonTests` for SwiftUI, UIKit and WebKit layout and wiring. Mount the view with
   `HostedView` for sizes, Dynamic Type, accessibility, hit testing and pixels. See [Hosting a screen](#hosting-a-screen-in-xenontests).
3. Extend an existing concrete suite in `UITests/` only when the test must cross one of these boundaries.

| Boundary | What the test needs |
| --- | --- |
| `cold-relaunch` | Terminate the app and verify what survives a fresh launch. |
| `system-ui` | Interact with iOS outside the app, such as SpringBoard notifications, the keyboard viewport, a share sheet or a system picker. |
| `webkit-gesture` | Deliver real scroll, drag, back-swipe or hardware keyboard input to a web view. |
| `duo-hinge` | Fold a live window or check the Duo cover display and its status band. |
| `e2e-smoke` | Exercise one or two canonical journeys per major surface through the running app. |

Register each UI method under `tests` in [the allowlist](../.github/ui-tests.json) as
`SuiteName/testMethodName`. Supply a `boundary` from the table and a `reason` explaining what neither
cheaper tier can observe. Keep the ten concrete suite files. `BrowserUITests.swift` holds shared actions only.

Only the five boundaries above are accepted. When moving a test to a cheaper tier, remove its UI method
and allowlist entry together and update its ownership selectors. Run `node scripts/check-ui-tests.mjs`
to compare the allowlist with the Swift declarations. Pre-push and Linux tooling CI run the same check.

### Fixtures and selection

- For logic, add a Swift Testing case or argument to the existing suite in `Core/Tests/XenonCoreTests`.
  See `BrowserMenusTests` for a query matrix.
- For app state, use `BrowserFixture` with `defer { fixture.remove() }`. The `SessionLaunchTests`,
  `SessionNavigationTests` and `SessionTabTests` extensions share the `BrowserSessionTests` selector.
  `SessionAppearanceTests`, `SessionCookieRulesTests`, `SessionDarkPageTests`, `SessionSystemCopiesTests`
  and `SessionViewportTests` each have their own selector, such as `XenonTests/SessionViewportTests`.
  Keep shared helpers on `BrowserSessionTestCase` and tests on its concrete subclasses so XCTest
  discovers each method once. See `SessionLaunchTests` for storage gates and controlled deadlines.
  For WebKit, use `LocalPageFixture` and register for the event before the action that produces it.
- For defaults or a folder alone, call `makeIsolatedDefaults()` or `makeTemporaryDirectory()`, or keep a `TestStorage`
  property in a Swift Testing suite. Cleanup is automatic. Read picture colours with `pixels(width:height:drawing:)`.
- For a boundary in the table, extend the matching `UITests/*UITests.swift`
  class. Use `BrowserUITests` actions, and `attachScreenshot(named:)` to keep a picture. Call
  `configure(["-xenon.tabs.layout": "Tiles"])` or `seedLibrary` before first touching `app`. The first access starts the scenario. Only use `relaunch` or `relaunchUsingSavedValue`
  when persistence across a restart is the behavior under test. A launch argument hides edits to its value, so
  edit a saved choice on a launch without it. Give a preference other tests read a launch argument in
  `BrowserUITests`, and let the test that edits it opt out with `usingSavedValuesFor`, so nothing needs
  restoring. Open a Settings page whose list route the test does not check through Settings search, and pass
  `reading: true` to `revealSettingsControl` for a row the test only reads. Wait for the field or rendered element the next
  action uses. Use `appears()` to check immediately and wait under the shared ceiling only when needed.
  Wrap an action that loads a fixture page in `awaitFixtureResponse(for:)`, then check the rendered page,
  so the request and the drawing each get the ceiling and a failure names the stage that stalled.
  Tap a page's own controls with `tapInPage()`, swipe up on a page with `swipeUp(onceDrawn:)` and answer an alert
  with `answerAlert()`. The first two wait for Xenon's `Page.drawn` mark: WebKit drops touches while the page being
  left is still on screen. CI rejects a plain `tap()` or `swipeUp()` there. After one of iOS's own prompts, act on a
  still page with a key, not a tap.
  Use `disappears()` for transitions away and `settles` for any other state. XCTest's own waits look again only after a
  whole second. Avoid sleeps and retries.
- Xcode picks up Swift additions, moves and deletions within `XenonApp/`, `HostedTests/` or `UITests/` automatically.
  Run `pnpm xcodegen generate` after changing `project.yml` (including target settings, shared sources
  or resource phases) or adding, moving or deleting files in ordinary groups such as `Core/Tests/XenonCoreTests/`.
  Keep the UI class and filename identical for focused selection. Update the feature mapping in
  `scripts/test-ownership.json` when a new view has a narrow owner.
  Check the harness with `node --test scripts/xenon-tests.test.mjs` and
  `pnpm exec maudecode-ci rules --config .github/test-rules.json`.
