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
On a rebuild, “What to Test” covers just the changes since the preceding build of that version.
Each tagged version starts as a GitHub prerelease. The [distribution workflow](../site/README.md#distribution-rollout)
checks which build people can install and promotes the existing release when that build reaches the App Store.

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
Never publish, edit or delete them. The app build has read-only repository access. It receives the receipt as
a workflow secret and verifies the signed archive against it before upload. Internal and release builds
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

`Config/Info.plist` declares `ITSAppUsesNonExemptEncryption` as `false`: the app's only encryption is the HTTPS that
WebKit and the system provide. Review that value before adding any other cryptography.

## TestFlight feature checks

Both release workflows reserve the build in `ios-publish.yml` before rendering notes. This also runs when
CI was reused or a rebuild skipped regression. Until enrollment, follow the Git procedure below. For an
enrolled build also follow [Frozen builds](#frozen-builds).

Before the first partial merge follow [Temporary features](building.md#temporary-features). The build declaration
identifies the owner, activation ticket, prerequisites and product probes. A separate reviewed row in
`Config/FeatureReleases.json` covers **both** internal and release builds, including rebuilds. Keep both arrays
empty when there are no gates. Never add a dummy feature for an ordinary build.

**In an enrolled build the flag in Pipeline decides.** Dev leaves the feature out, Internal puts it in
internal-only builds, and Public puts it in promotable builds too.
Pending tickets are listed in the workflow summary and stop nothing, and a feature left on Dev needs no decision
here. A hold in this file still keeps its feature out. The rules below apply to a build outside Pipeline.

- Start with `{"id":"IMPORT","decision":"exclude","completed":[]}`. Keep the declared prerequisites stable.
  Add each finished ticket to `completed` in the PR that finishes it. For external work, land the reviewed
  update before the next build. Reconcile the list with the activation ticket before dispatch. The workflow
  reads Git and has no tracker access.
- Unfinished work stays excluded at every version. Preflight and the workflow summary list pending tickets
  and owner decisions. When the last prerequisite lands without a decision, preflight blocks reservation.
  To keep the feature out, record the owner's decision on the activation ticket and add a hold, for example

  ```json
  {
    "id": "IMPORT", "decision": "exclude", "completed": ["XEN-1003"],
    "hold": {
      "activation": "XEN-1002", "approval": "Owner decision 2 on XEN-1002",
      "reason": "Wait for the document migration review."
    }
  }
  ```

  A hold can start before completion. Keep it unchanged as work advances. No version, rebuild or completed
  prerequisite renews or lifts it. Historical exclusion `review` values are informational. A legacy `deferral`
  preserves the original owner decision and completion snapshot. Never rewrite historical receipts.
  The [Sync hold](accounts.md#availability) also sets `excludeNextAfter` to `1.9.1`. Its activation must
  follow the next shipped stable tag reachable from the activation base and target a strictly later version.
- For graduation, list every completed prerequisite, remove the hold or legacy deferral, set `decision` to
  `include`, set `review` to the first approved marketing version and copy the fresh activation
  `resolution.approval` into `approval`. Include the activation ticket's visible fragment in that PR.
  For cancellation use `exclude`, remove the hold or deferral and copy the fresh cancellation approval.
  Keep the resolved records and probes.
  An exclusion cannot advertise an activation. An activation must appear in its version notes and in
  What to Test for the build that introduces it. If truncated, shorten the notes before release.

With full history, set `DISPATCH` to the run's original main SHA, `SHA` to the full selected commit and
`VERSION` to the numeric Apple version. Run the matching command before signing.

```sh
node scripts/lib/features.mjs release "$DISPATCH" "$SHA" "$VERSION" internal
node scripts/lib/features.mjs release "$DISPATCH" "$SHA" "$VERSION" release
```

Both paths use the dispatch revision's receipt tools even when regression is skipped or reused. The workflow
checks intent before reservation and checks the selected checkout again before signing. An older selection
missing the approved activation fails. Correct the reviewed inputs or obtain approval for a different commit
and dispatch again. Never move the SHA or add a build override to get past a failure.

Before upload the verifier checks every executable probe and resource against the signed app. To investigate,
from the selected checkout run `node scripts/lib/features.mjs inspect "$ARCHIVE/Products/Applications/Xenon.app"`.
A missing product, partial inclusion or leaked resource stops publication. Fix the build and repeat both
configuration checks. Run the offline regression cases with
`node --test scripts/distribution.test.mjs scripts/feature-products.test.mjs` on a Mac with the pinned XcodeGen.

The read-only Mac returns observations and binary digests bound to the original receipt. The dispatch job
stores them in a separate create-only `.products.json` asset on the same private draft for a new gated upload.
If evidence storage fails, rerun the failed evidence job with the original outputs. For an unenrolled build that Apple received
after reservation, re-dispatch with the same inputs to verify its saved evidence. Stop if that evidence
is unavailable or conflicts. A new archive cannot prove an earlier upload. Historical receipts with no
registered features keep their original format and make no feature claim.

### Comparing distribution before cutover

Xenon is the default writer. The comparison and selector produce private JSON on stdout.
Neither starts a publisher, registers an observer, applies an import, edits a release, redeploys the
site or sends notifications. The site, feedback publisher and scheduled observer stay on the
existing path until [operator cutover](#switching-distribution-consumers).

After provisioning, configure Pipeline for the same numeric Apple app as `dev.kil.xenon`, platform
`IOS`, storefront `us`, the external **Public** group ID and Xenon's exact invitation link. Enable
a dedicated changelog slug. Leave editorial writes and cleanup ticket creation off in shadow.
Use a full checkout of the approved main revision with Node and the pinned dependencies.
Supply `GITHUB_TOKEN` with read access to **drafts and their assets**, the reconciliation job's
read-only `APP_STORE_CONNECT_KEY_ID`, `APP_STORE_CONNECT_ISSUER_ID` and
`APP_STORE_CONNECT_PRIVATE_KEY`, and a repository-scoped release reader in `PIPELINE_TOKEN`.
Set `PIPELINE_ORIGIN` to the HTTPS origin without a trailing slash and `PIPELINE_CHANGELOG` to
the slug. The feed request is anonymous. Keep reports outside the checkout and public artifacts.

```sh
umask 077
work="$(mktemp -d)"
git fetch origin main
pnpm install --frozen-lockfile
node scripts/distribution.mjs compare > "$work/report.json"
jq '{head, verifiedAt, nextReadAt, differences, hold, writer, digest}' "$work/report.json"
```

Exit 1 keeps Xenon selected. Resolve each difference and repeat. The first pass can find missing
mappings or an unimported hold. In a **separately authorized** provisioning step, use the reviewed
declarations from [Frozen builds](#frozen-builds). A proposed `hold` is the body for Pipeline's
operator-only or flag-owner `POST /api/feature-flags/decision`. It carries the saved XEN-767
reason and expected revision. It never expires. Check the activation ticket and that both
TestFlight audiences exclude Sync. Never replace a conflicting decision automatically.

Review the exact Apple ID, version, number, SHA, tag, dates and provenance in `records` against
the original uploads. To check the proposed mapping batches without importing them, run

```sh
jq -c '. as $r | range(0; .records | length; 500) as $i |
  {appId, platform, records: $r.records[$i:$i+500]}' "$work/report.json" |
while IFS= read -r batch; do
  printf '%s' "$batch" | curl --fail-with-body --silent --show-error \
    -H "Authorization: Bearer $PIPELINE_TOKEN" -H 'Content-Type: application/json' \
    --data-binary @- "$PIPELINE_ORIGIN/api/distribution/compare?repository=xenonbrowser%2Fbrowser" || exit 1
done
```

Only a separately authorized operator can apply reviewed conflict-free batches at the corresponding
`/import` endpoint. Preserve existing mappings and private assets. Investigate conflicts using the
original evidence. Imported milestone dates stay separate from Apple's observations in `builds`.
An old build with `flags: null` makes no feature claim. `visible` identifies the Store-first selection
and its original anchors. Retain entries marked `legacy` from the verified historical snapshot when
no Pipeline edition exists. Never substitute the raw GitHub body or a private edition.

Check the selected public notes for each version. A beta shows that version's notes. A Store
promotion must include the cumulative Store copy, including introductions from earlier betas.
History still shows each publication's delta. If the feed returns only version notes for Store,
use the version, build and opaque note anchor in `differences` to locate the omission. Keep Xenon
selected until the public feed matches. Never create a publication to fill a gap.

In `links`, keep the original `anchors` as feedback identities. For feed versions, each
`destinations` pair maps an ordinary `anchor` to the unique `feedAnchor` on the selected page.
A match in history alone cannot establish a destination. Resolve missing, ambiguous or changed
targets, missing receipts and stale observations before switching.

For a staged handoff, serialize selection with publication under the existing release lock.
Require a clean comparison and explicit owner approval of its exact digest. Supply that approved
value through protected configuration, independently of the report. Never derive approval in a job.

```sh
XENON_ROLLOUT="$approved_digest" node scripts/distribution.mjs select "$work/report.json" > "$work/selection.json"
jq -e '.writer == "pipeline" and .differences == []' "$work/selection.json"
```

The selector repeats the reads and binds approval to the main commit, observer window, release
history, receipts, flag decisions, editions and feed. A change or expiry requires a fresh comparison.
Use only the selected writer, once, under the lock. On error, missing output or mismatch keep Xenon
running. Do not schedule a second writer. The selection is a handoff for the consumer migration,
not a change to live configuration. For rollback remove the rollout input and select the original
writer under the same lock, even when Pipeline is unavailable.

```sh
unset XENON_ROLLOUT XENON_DISTRIBUTION
node scripts/distribution.mjs select > "$work/selection.json"
jq -e '.writer == "xenon"' "$work/selection.json"
```

Keep the existing observer, credentials, last verified site snapshot and private receipts through
verification. Never replay an upload, notification or deployment to restore ownership.

### Switching distribution consumers

Merging these tools leaves Xenon selected. **Provisioning, cutover, retirement and rollback each need
operator authorization.** Keep the XEN-767 hold in place. Never release a build to test the migration.

Pipeline's anonymous `/changelog/v1/<slug>` supplies approved public notes. It has no installability
guarantee, original Git fragment IDs or pre-edition releases. The protected reconciler compares it with
the signed editions, joins the exact Apple selections from authenticated history, restores the original
links and projects one public JSON object (`xenon-public-v1`). Only the immutable history pinned at
handoff can supply legacy copy. The public object is the site's only release input. No public client
needs the comparison report, a release token or an Apple key.

1. Prepare the frozen build and editorial workflow first. Keep the existing webhook, schedule, secrets
   and site configuration available. Check the comparison above, including older beta introductions
   in cumulative Store notes. A Pipeline version that serves only version notes on promotion cannot
   take over when the copies differ. Resolve the discrepancy upstream and compare again.
2. Prepare one cache-revalidated HTTPS object with anonymous GET and authenticated atomic PUT,
   immediate read-after-write and no redirects. Use an empty object path that initially returns 404.
   Set `XENON_PUBLIC_FEED` to its public URL in the protected testflight environment, with
   `PUBLIC_FEED_WRITE_TOKEN` scoped to replacing only that object. Keep `VERCEL_DEPLOY_HOOK_URL`
   there. Set `PIPELINE_ORIGIN`, `PIPELINE_CHANGELOG` and the read-only `PIPELINE_RELEASE_READER`
   secret for the protected jobs. Outside Actions the latter is `PIPELINE_TOKEN`. Restrict those
   readers to this repository's build, distribution, flag and note history. Keep private drafts
   readable to the evidence publisher. Do not give it release write permission.
3. Stage a replacement Pipeline schedule for `distribution.yml` on main with `pipeline_refresh=true`,
   `dry_run=false` and empty backfill. Keep it paused. Its periodic run repairs missed events,
   invitation expiry, interrupted writes and missed deployments. On a trusted worker, prepare
   `node --experimental-eventsource scripts/distribution.mjs listen` under restart supervision
   with only the origin, slug, `PIPELINE_SCHEDULE` (that schedule ID) and `PIPELINE_TRIGGER_TOKEN`
   scoped to triggering it. A public refresh or reconnect revalidates the feed with its ETag.
   Event data cannot name a build or select a workflow. Neither the listener nor the site dispatches
   GitHub workflows directly.
4. During a release pause drain queued writers and serialize the handoff with the release lock.
   Repeat the approved `select` command above with `XENON_FEED_OUTPUT="$work/public.json"`
   set to a new file. Inspect that file and seed the empty public object with its exact bytes.
   Never upload the report or selection. Require unexpired, unchanged inputs and extract
   `jq -ec 'select(.writer == "pipeline" and .differences == []) | .handoff' "$work/selection.json"`.
   Set the protected `XENON_ROLLOUT` to the independently approved digest. Supply that exact handoff
   JSON as `XENON_DISTRIBUTION` only after the check passes. Use the same pair for the feedback
   publisher. The switch persists across later observations. A new observer identity, altered
   legacy history or rollback followed by reenrollment requires a new comparison. Never set these
   variables from a failed or stale report.
5. Run the new job with `dry_run=true` and verify the seeded snapshot on a site preview without
   Apple or GitHub credentials. The release lock still covers every
   GitHub update and site deployment. The old schedule's input now skips reconciliation. A processed
   release only advances its upload cursor. For each new build verify its source mapping
   (`github/<tag>/<number>`), original archive and edition in Pipeline. Resolve missing mappings via
   the reviewed import above. No automatic backfill runs after cutover.
6. Set only the public object URL as `XENON_PUBLIC_FEED` on the site and redeploy. Verify its
   manifest, run the new job with `dry_run=false`, then enable the replacement schedule and listener. Repeating the job with identical
   inputs should issue no release patch, object PUT or deploy hook. A failed feed read leaves the
   last verified deployment available. Repair the cause and rerun the same refresh.

#### Post-deployment verification and removal

- Compare the served manifest, version and Latest pages, search, section links, PRs and feedback
  anchors with the approved history. Check a Store promotion, a later unpublished replacement
  and an expired beta. Verify both the historical badge and the absence of an expired invitation.
- Compare `distribution.mjs fixes` and the publisher's evidence with the selected builds. Check the
  archived Store base and original pages on the next separately approved release. Verify a disabled
  prerequisite has no availability. Confirm the public object and site contain no internal markers,
  draft assets, product receipts or private history comments.
- Verify a reconnect and a scheduled recovery with the listener paused. Confirm the old webhook
  returns 410 and old dispatches perform no observation or write. Check that only Pipeline reads
  Apple distribution status. Keep Apple signing, build allocation, upload and Public submission
  permissions. Preserve the interim signed trigger wherever already configured.
- After verification and separate removal approval, disable and remove the old website notification
  in App Store Connect, retire the old schedule, remove `APPLE_WEBHOOK_SECRET` and
  `CHANGELOG_DISPATCH_TOKEN` from the site, revoke the dedicated dispatch credential and redeploy.
  Verify again without those secrets. Skip already absent resources. Keep Pipeline's webhook,
  schedule, source mappings, GitHub history, private drafts and signing secrets intact.

For rollback, stop the listener and replacement schedule, drain pending release work and restore the
former site deployment and receiver configuration under the same lock. Restore any removed dedicated
credentials and notifications before reenabling delivery. Clear the handoff and rollout inputs for
all consumers, select Xenon as above and run the legacy reconciliation in preview, then apply.
Resume only the old schedule and check the served manifest. Never run both writers to repair a gap.

### Frozen builds

Enrollment is a coordinated migration. Until then, leave both the manifest and the repository variable
absent. A partial setup or a dispatch with Pipeline intent on an unenrolled tree stops the build.
There is no runtime service in the app. Local Dev continues to use all pending features offline.

1. Generate the reviewed declaration with `pnpm --silent feature pipeline > .github/feature-flags.json`.
   Commit it on main at cutover. After that, `pnpm xcodegen generate` maintains it from the registry.
   Pipeline IDs are lowercase. Import that exact blob in Pipeline and reconcile prerequisites and holds.
   Keep Sync and Accounts on hold, including internal builds. Every other flag ships where Pipeline has it.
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
Compare the returned receipt with the private product evidence. When Apple already has the upload, rerun
the original reservation to resume processing without compiling it again. Recover missing private evidence
from that run's outputs only. If verification succeeded but the upload never began, preserve that snapshot
and start a new numbered build. Stop on service errors, changed identities, missing evidence or a conflicting
number. Never fall back to current decisions, overwrite a receipt or move the tag.

For rollback, pause dispatches, reconcile outstanding runs and retain their receipts. Restore the reviewed
Git-only release plan and remove enrollment on both sides together before starting new runs. Keep the
original workflow and trust available for any unfinished enrolled run until it is reconciled.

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

**At cutover**, configure the scoped editorial publisher before enabling feature notes. GitHub workflow
identity can reserve and verify a build. Pipeline grants editorial writes separately. When the trusted
receipt job writes its create-only `.request.json` asset, the publisher runs the following command
outside Actions with the exact tag, number, channel (`internal` or `release`) and selected SHA printed
by that job. Use the reviewed dispatch tools, `GITHUB_TOKEN` with access to the private drafts,
`PIPELINE_ORIGIN` and a repository-scoped `PIPELINE_TOKEN` with `flagOwner` permission. Never install
that token in the workflow.

```sh
node scripts/lib/pipeline-notes.mjs stage "$TAG" "$BUILD" "$CHANNEL" "$SHA"
```

The publisher matches the run and snapshot, submits the complete edition with optimistic concurrency
and reads back the saved revision. It writes the preview once as a private `.edition.json` asset.
The workflow checks every feature line against the pinned catalog and compiled selection. A missing or
conflicting edition stops signing. Recover a missing response by staging the same request and retrying
the original workflow. Never overwrite assets or edit the edition after staging. Start a new build
for changes. During migration a build with no catalog and no included flags needs no editorial handoff.

Pipeline supplies the audience's tester delta, installed version history and cumulative Store history.
Only confirmed publications consume introductions. A promotable archive always uses public copy.
Ordinary entries retain the Git ranges above. A pending enrolled release carries only a placeholder
and its build cursor, including in compressed history. On confirmed availability, reconciliation checks
the private receipt and signed product before restoring public Markdown. Neither internal copy nor
editorial records are published. Keep the publisher and private drafts available through rollback.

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
