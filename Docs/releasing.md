# Releasing

Releases follow the shared tag-last contract ([RELEASES.md](https://github.com/MaudeCode/.github/blob/main/RELEASES.md)
and [IOS.md](https://github.com/MaudeCode/.github/blob/main/IOS.md)). Dispatch `.github/workflows/release.yml` on
`main` with a version and, optionally, the full SHA of a commit on `main` since the last release:

```sh
gh workflow run release.yml --repo xenonbrowser/browser --ref main -f tag=v0.1.0
```

The workflow reuses [hosted regression](testing.md#hosted-regression) when CI passed it on that commit. Otherwise it tests what changed since main's last full pass. It then archives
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
On a rebuild, “What to Test” keeps the version’s notices and lists changes since the preceding build.
Each tagged version starts as a GitHub prerelease. The [distribution workflow](../site/README.md#distribution-rollout)
checks which build people can install and promotes the existing release when that build reaches the App Store.

Review the final wording in the PR that adds the fragment. Check it against the change and read it alongside
related unreleased notes. Keep the action, useful conditions and any privacy or data loss warning.

If a later PR corrects **unreleased** copy, verify the fragment has never shipped, including in a rebuild.
Keep the original file and the same fixes. In that same commit, record each reviewed edit on one line of
`changelog.d/edits.tsv`, with three tab-separated fields in this order:

1. The repository-relative fragment path.
2. The full first-parent commit that added it on main.
3. The exact edited blob ID from `git hash-object <path>`.

The release history reader checks all three before keeping the original PR and fix attribution. An ordinary
edit remains ambiguous. Never use this for a different fix, a replacement ticket or a published note.

Once an internal build has used a fragment, keep its bytes and fix links intact. For a correction
before public distribution, add a row to `changelog.d/copy.tsv` with the original note anchor,
category and revised sentence separated by tabs. Use `skip` with a reason for a development-only
line. Use `Notice` for a warning that must lead What to Test on every build of that version.
The full notes show it under Changed. Only builds selected from commits containing the row use
the correction. Existing receipts and earlier commits keep their original text.

To correct the latest stable version while Apple still accepts builds for it, choose **Publish new build** in
Pipeline or dispatch `release.yml` on `main` with the existing tag, the full current head SHA and `rebuild=true`.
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
Never publish, edit or delete them. The app build has read-only repository access. The reservation job
verifies the full receipt and passes the signing inputs as a compressed workflow secret. Only the
release tags, version and Store base are needed from the rendering history. The frozen pages, tester
text, feature selection and original proof travel intact. The app job checks the transfer digest and
build identity, then verifies the signed archive against the proof before upload. Internal and release builds
use separate assets. A retry restores the original HTML and reads static resources from the original
workflow commit even if the site or App Store history has changed. On an unenrolled build, if the job stopped before Apple
received the upload and the store base changed, the workflow keeps the old receipt and advances to a
fresh build number for the same commit. Receipt tooling comes from the main dispatch revision, so the
selected app commit can predate the tooling. Missing or conflicting evidence stops the retry.
For uploads made before receipts existed, use the original run if its inputs can still be verified.
Never reconstruct a missing receipt from current notes.

A released build reaches internal testers automatically. Sending a shipped version to public testers is a separate
dispatch: run the TestFlight Public workflow with its tag, or press "Make public" for that version on Pipeline's
Releases page. It adds the build to the external `Public` TestFlight group and submits it for Beta App Review; public
testers get it once Apple approves. Dispatching it again for the same version sends nothing twice.

```sh
gh workflow run testflight-public.yml --repo xenonbrowser/browser --ref main -f tag=v0.1.0
```

## Encryption declaration

`Config/Info.plist` declares `ITSAppUsesNonExemptEncryption` as `false`. The owner reviewed
[Apple's guidance](https://developer.apple.com/documentation/security/complying-with-encryption-export-regulations)
and kept that value on 2 January 2027 (XEN-824). Shipped builds use cryptography for:

- HTTPS, through WebKit and URLSession.
- Followed reports and browsing stats, encrypted with AES-GCM and 256-bit keys before they are saved to iCloud
  (`EncryptedCloudStore`, CryptoKit).
- Updates to followed reports, decrypted on the device with HPKE (P-256 and AES-GCM) by the pinned feedback client,
  through CryptoKit.
- Signature checks on Contributor proof, random secrets and SHA-256 hashes, through CryptoKit.
- Certificate details in the Connection panel (`CertificateSummary`). Swift Crypto's `CryptoExtras` links BoringSSL
  into the app, and Xenon uses it only to read public keys.

Xenon Sync's encryption (`SyncCrypto`, libsodium) is left out of shipped builds while the `sync` flag is in Dev.

Review the value again with the owner before the `sync` flag leaves Dev (XEN-767), and before any other new
cryptography ships. Update this list and the review date in the same change.

## TestFlight feature checks

Pipeline stores each flag’s availability. The repository declares its sources, build settings,
resources and product checks in `Config/Features.json`. Run `pnpm xcodegen generate` after edits.
Confirm the generated files with `node scripts/lib/features.mjs check origin/main`.

A Dev flag stays out of all TestFlight builds. Internal features require an internal-only export.
Public features ship in the same build tested for App Store promotion. A hold keeps the flag
in Dev until the owner changes it. There is no version deadline or ticket check.

Use the build preview in Pipeline to inspect the choice for the selected commit. Both workflows
reserve that choice before rendering notes and check the archive before upload. If the product
differs, inspect it with `node scripts/lib/features.mjs inspect "$ARCHIVE/Products/Applications/Xenon.app"`.
Fix the inputs or build. Retry the original run to reuse its proof.

### Switching distribution consumers

The public Pipeline feed at `/changelog/v1/xenon` is the only new input. Confirm it serves
Xenon’s public builds before configuring its HTTPS URL as `XENON_PUBLIC_FEED` in the protected
workflow environment and on the website. Use the same URL for feedback evidence. Leave it unset
to keep the existing Apple observer. Run Reconcile distribution in preview before changing writers.
Keep the existing schedule. No extra listener, storage service, private Pipeline token or history
import is needed.

Pipeline selects public build numbers. The existing workflow matches each to its original archive
and publishes that build’s notes and links on GitHub. The website reads the feed and retains
verified older releases. An outage leaves the last good deployment in place. To roll back, unset
the URL on the consumers together. The scheduled Reconcile distribution run then reads Apple itself.
Keep old receipts unchanged.

After changing distribution, [rehearse a followed fix](feedback-notifications.md#rehearse-a-followed-fix)
before the next release. Start with a pending build and finish on an isolated iPhone.

### Frozen builds

The app makes no runtime calls to Pipeline. Local Dev builds work offline.

To check the configured origin and OIDC audience, run TestFlight Internal on `main` with
`preview_only=true`. The preview checks the dispatch commit and app identity using the same
Pipeline client as an upload. It ignores `sha` and `force`. Both Prepare Internal Build and
Publish Internal TestFlight Build must be skipped. No build number is reserved.

1. Commit the generated `.github/feature-flags.json` with its declaration. Pipeline discovers
   changes on the trusted default branch. New IDs default to Dev and existing decisions persist.

2. Configure Pipeline's frozen builds v1 trust for this repository's name and numeric ID, main, the
   Apple app ID, `dev.kil.xenon` and `IOS`. Bind `release.yml` to `distribution` and
   `testflight-internal.yml` to `internalOnly`. Set the repository variable `PIPELINE_BUILDS` to JSON
   with `origin` (HTTPS origin without trailing slash), `audience` (the installation's OIDC audience)
   and `appId` (decimal string). The workflow requests short-lived GitHub identity tokens.
   Do not add a token secret. Protect the workflow and the testflight environment.
3. Keep the shared preflight, release freeze, CI, signing, version, ancestry and tag rules. Both selected
   and dispatch commits must carry the reviewed manifest. Cuts and automatic patches pass
   `build_intent`. Direct dispatch and scheduled internal runs preview the selected SHA. Check the
   feature summary and the private receipt's snapshot, including the pinned notes revision. An
   internal-only export can include Distribution and internal features. A promotable build can include
   Distribution features only. Public promotion reuses the same processed build.
4. Internal uploads use a run-specific variant. A new run compares the last verified internal upload
   for that version and source with the proposed set. An unchanged set skips the Mac only when Apple
   reports a valid, unexpired build. Otherwise recover the original run. A changed set
   requires a new Apple number, even at the same SHA. Use an explicit SHA when no app file changed
   since the tag. Formal rebuilds still require a newer main commit under shared release preflight.

Retry the original run to reuse its snapshot and number. The notes revision binds the dispatch renderer,
selected source, tag, channel and previous build boundary. The private receipt freezes the rendered bytes.
The verifier checks the actual signing export options and every probe and hashes the archive tree
(relative names, symlink targets and file digests) before reporting the product to Pipeline and uploading.
It also compares the bundled filter lists with the app's `FilterLists/downloads.json` and saves each list's address,
rule count and SHA-256 in the private product evidence. Commits and evidence older than that record have none.
Compare the returned receipt with the private product evidence. When Apple already has the upload, rerun
the original reservation to resume processing without compiling it again. Recover missing private evidence
from that run's outputs only. If verification succeeded but the upload never began, preserve that snapshot
and start a new numbered build. Stop on service errors, changed identities, missing evidence or a conflicting
number. Never fall back to current decisions, overwrite a receipt or move the tag.

To roll back a feature, change its flag in Pipeline for the next build. Already uploaded builds
retain their original selection. Never replace their receipts.

### Feature release notes

Keep each ordinary change in its existing `changelog.d/XEN-<number>.json` fragment. Even in a PR
that adds internal tests for a feature, the ordinary fix stands on its own. For example,

```json
{"entries":[{"category":"Fixed","summary":"Closing a tab returns to the tab you used last."}]}
```

If the whole change is private, use a skip reason. Keep all copy tied to a temporary feature in
`.github/feature-notes.json`, outside the ordinary fragment directory. For example, for a registered
`READER` flag, two separate changes could be written as follows.

```json
[
  {"sourceId":"reader.launch","featureId":"reader","summary":"Read saved pages offline.","approved":true},
  {"sourceId":"reader.retry","featureId":"reader","testing":"Try opening a saved page again after a download fails.","approved":false}
]
```

Use a permanent, unique source ID per change and the lowercase Pipeline flag ID. Reserve `note-` for
ordinary anchors. Keep the introduction in the catalog across versions, even without fresh commits.
Set `approved` only after separate owner review of the summary. A withheld summary has
`approved: false`. A testing-only entry can never be approved. Keep previously published entries
stable so a rebuild can match its history. The file is public source, so keep secrets out of it.
Use `node scripts/lib/pipeline-notes.mjs check` for CI validation and `node scripts/release-notes.mjs --dev`
for local preview. Dev reads the working tree and makes no publication.

The feature flag alone decides whether a feature ships. A feature without an approved summary ships without a
line, and the run summary names it. An internal build also takes the `testing` text. Unapproved copy appears in
no public page, tester text or release body.

The receipt job saves the edition in Pipeline with the GitHub identity that reserved the build, reads the saved
revision back and stores it once as a private `.edition.json` asset. No person or API token takes part. The
workflow then checks every feature line against the pinned catalog and compiled selection. A conflicting edition
stops signing. Rerun the original workflow after a lost response. Never overwrite assets or edit the edition
afterwards. Start a new build for changes. A build with no catalog and no included flags saves no edition.
Until Pipeline tracks the app in App Store Connect (**Settings → Connections**), builds ship without feature lines.

Pipeline supplies the audience's tester delta, installed version history and cumulative Store history.
Only confirmed publications consume introductions. A promotable archive always uses public copy.
Ordinary entries retain the Git ranges above. A pending enrolled release carries only a placeholder
and its build cursor, including in compressed history. On confirmed availability, reconciliation checks
the private receipt and signed product before restoring public Markdown. Neither internal copy nor
editorial records are published. Keep the private drafts available through rollback.

## A release that never got a Mac

When GitHub drops a release's job without ever giving it a runner and nothing else failed, the CI runner retry workflow
reruns the failed jobs of that release by itself, up to six attempts in all. Jobs that passed are not run again, and it
sets the `release-freeze` status again, which the rerun's last job lifts. The same holds for a rebuild. Leave the run
alone while attempts remain.

Step in when:

- the sixth attempt found no Mac either. Dispatch the same version again from the same commit once Macs are free.
- a job started and then failed, or was cancelled on its runner. That is never retried. Fix the cause first.
- someone cancelled the release. It stays cancelled until you dispatch it again.

## The paid Mac

Releases and rebuilds archive on `xcode-27-xlarge`, GitHub's paid larger Mac, so they do not wait behind main's CI
for a free one. No other job uses a paid GitHub runner. TestFlight Internal builds stay on the free `xcode-27`.

- The `xenonbrowser` organization needs the GitHub Team plan and a payment method on file.
- GitHub bills [$0.102 a minute](https://docs.github.com/en/billing/reference/actions-runner-pricing), each job
  rounded up to a whole minute, even though the repository is public. Waiting for the Mac is not billed.
- The organization's Actions budget stops usage at its limit. Once it runs out, GitHub blocks the Publish to
  TestFlight job until the owner raises the budget or the next billing month starts. A job blocked before it
  starts uploads nothing, and the release creates no tag. Dispatch the release again instead of rerunning its failed
  jobs by hand: the first run has already lifted the `release-freeze` status, and a rerun by hand does not set it again.

Read the budget and whether it stops usage (`[60, true]` is $60 a month with a hard stop):

```sh
gh api organizations/xenonbrowser/settings/billing/budgets \
  --jq '.budgets[] | select(.budget_product_sku == "actions") | [.budget_amount, .prevent_further_usage]'
```

## What’s New highlights

Follow [What’s New and DevApps](../AGENTS.md#whats-new-and-devapps) to decide when to preview a page and
ask the owner. Implement it in the feature PR by adding an entry to `ReleaseNotes.highlights` in
[ReleaseHighlights.swift](../Core/Sources/XenonCore/ReleaseHighlights.swift). Give it a permanent ID, a heading,
a benefit, a native preview and, optionally, a live control. Array order is page order. Keep earlier entries for
people who skip releases. Written notes still use `changelog.d/` and open separately in Settings → About → Release Notes.

For ordinary pages, set `after` to the last shipped tag without the feature, without the v. Keep that boundary fixed for each batch.
Check the tag again before merging if a release shipped during review. The first newer version containing the
catalog entry introduces it. The automatic popup includes missed releases. The installation shares pending IDs across profiles
until dismissal and remembers acknowledgements across rollbacks. Switching profiles never triggers a presentation.

Settings → About → What’s New replays only the installed version’s batch, even after dismissal. During archiving,
the reserved release history supplies `XenonPreviousRelease`, the highest stable tag below the marketing version.
Only entries whose `after` matches that version replay. Rebuilding the same version keeps the same batch.
A version with no highlights omits the row and search result. Release Notes stays available. The simulator’s
placeholder version previews the last batch in the catalog. When starting a new batch, check the first page
in `testAboutReplaysThisReleasesHighlights` against it. Tests of earlier pages open theirs with
`-xenon.highlights.pending`, so a new batch leaves them alone.

For example, a future improvement to the hidden toolbar choices after 1.6.2 could reuse both views.

```swift
Highlight(id: "toolbar-size", after: "1.6.2", title: "Resize the edge tab",
          detail: "Choose a larger size.", preview: .hiddenToolbars, control: .hiddenToolbars)
```

Preview and control references are Swift enum cases. The compiler checks each reference and the exhaustive
renderers in [WhatsNewSheet.swift](../XenonApp/UI/WhatsNewSheet.swift). Add a preview to `preview(_:active:)`
or a Settings control to `lesson`. Draw decorative previews locally with the shared theme,
without loading sites or reading tabs. Invalid version intervals, empty copy and duplicate IDs are filtered before
presentation. The first supported entry wins.

### Feature highlights

Use the existing catalog and sheet for a delayed introduction. Give the entry the lowercase Pipeline
`featureID` alongside its permanent page `id`. A signed introduction replaces the `after` boundary
for feature pages. Never recycle the ID.

Register the page in its feature’s `highlights` in `Config/Features.json`. A Dev preview starts
with only an ID and any page-only resource basenames. Follow the owner preview and approval
steps above. Remove a declined preview before merge. Record the explicit decision in `approval`
only when the owner keeps the page. Feature activation and a ticket label cannot approve a page.

For example, a hypothetical `READER` feature could include the following declaration.

```json
{
  "highlights": [{
    "id": "offline", "files": ["Offline.xcassets"],
    "approval": "Owner approved the offline page on the feature ticket"
  }]
}
```

Keep the approved launch summary in [feature release notes](#feature-release-notes). The publisher
includes only separately approved page IDs with that summary. It reads Pipeline’s confirmed
publication history under the same editorial revision and saves the first matching build for each
page in the private edition. If there is no prior introduction, only a matching highlight in the
audience’s current delta can introduce it. A failed attempt consumes nothing. Never enter a
predicted version or build on an active feature.

Internal-only builds use internal history. Distribution uses beta and Store history together,
including when the same binary is promoted. When retiring a flag, retain the page and proof.
Copy its confirmed first introductions into the activated declaration, for example
`"internal": {"version": "2.0.0", "number": "7"}` and
`"distribution": {"version": "2.0.0", "number": "9"}`. Omit an audience without evidence.
Keep the permanent ID and the page guard. Never add a second unflagged copy.

Wrap the catalog append, preview and control cases, sheet branches, strings and page-only helpers
in the same plain `#if XENON_HIGHLIGHT_OFFLINE`. The suffix is the page ID in uppercase with
hyphens replaced by underscores. Put page resources in their own files or catalog in the feature’s
resources. List them in the page’s `files` and include `"highlight": "offline"` on each page-only
product probe in the feature’s `proof`. Probe the executable for distinctive copy and control code,
and `Assets.car` for each page asset. Retain separate proof for the feature itself.
Run `pnpm xcodegen generate` and check both Dev and distribution products.

The archive restores conditions, file exclusions and `XenonHighlights` from the frozen inputs.
Verification checks the signed plist and product probes before upload. Use the original receipt for
retries. The app needs no Pipeline connection. An upgrade can offer earlier missed pages. About
and Settings search use only eligible pages introduced in the installed marketing version. A
rebuild keeps replay and an acknowledgement. Internal and Dev acknowledgements stay separate.

### Checking highlights

Run `xcrun swift test --filter ReleaseNotesTests` for the release matrix. In the Xenon simulator scheme,
launch with `-xenon.version 0.0.0 -xenon.walkthrough.seen YES` on a disposable install to cross the preview
boundary, or use Settings → About → What’s New for replay. Exercise the live picker with
`pnpm test:focus XenonTests/WalkthroughHostedTests/testHighlightEditPersistsInToolbarSettings`.
Leave the hidden toolbar style out of the launch arguments when testing edits.
For a dedicated Xenon Dev preview, add `OTHER_SWIFT_FLAGS=$(inherited) -D XENON_PREVIEW_HIGHLIGHTS`
as an xcconfig setting alongside the Dev configuration and use a version above the highlight boundary.
The preview shows the eligible pages on each cold launch in a regular tab, even on a new install.
