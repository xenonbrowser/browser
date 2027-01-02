# Feedback notifications

Release builds follow reports on TestFlight and the App Store alike. Every status, alert and version line covers only
the device's own channel. A fix that has only reached the other channel reads “Fixed, coming in a future update”, as it
does while the channel is unknown. Once the device's channel has a build with the fix, the report alerts and names
the first public version that had it, even after newer ones replace it.
A device that already has the fix is asked “Still happening?” instead of told to update. The installed version and
build decide that, so a background refresh can word the alert before the bundled notes load.
A merged fix that no update carries yet is a My Reports status.
An issue resolved without an app update alerts once under the Fix Available choice, and its report moves to Archived
once opened. It has no Still Happening, because there is no version to compare. The evidence snapshot lists those
tickets in `finished`: done, without the `app` scope, and with no changelog fragment ever.
A fix that shipped without a release note alerts and archives like any other. It has no View fix, no marker on the
release notes page and no in-app notice.
A report closed without a fix alerts once with its reason. When two or more reports have news in one refresh, a single
alert counts them and opens My Reports. Muted reports never count.
Once the installed build has a report's fix and the person has opened that update, the report moves to the Archived
page, which My Reports opens from a single row.
Mark All as Read in My Reports counts as opening every update on the list. One that arrives later is marked again.
It returns to the main list if a later milestone reopens it. Settings counts only the main list.
The first time Xenon opens with that build, one in-app notice covers every fix known then. View fix opens the first
reported change on the release notes page. Showing the notice or opening any of the fixes settles them all.

While the installed build has a report's fix, its page in My Reports offers **Still Happening**, also in Archived. The
“Still happening?” alert opens that page. The button fills Send Feedback with the original message and site as a new
report, with its own request ID and nothing that names the earlier one. A report still being written, or one that may
already have arrived, is shown first and left as it is. Nothing is sent until Send.
Reports with diagnostics name the version with its build, such as `1.8.0 (3)`. A Still Happening report does so with
diagnostics off too, and the form shows that text as Xenon Version. It adds no other device details.

`project.yml` sets the Release values; Debug builds and Xenon Dev leave following and push off.
For a disposable Xenon Dev preview, compile with `XENON_PREVIEW_FEEDBACK` alongside `XENON_DEV`. Send a sample report and
follow it. Enable Report Notifications on the confirmation, then open My Reports. The in-process
publisher authenticates sample history for that report. The preview never registers for remote notifications.
Send “Sample fix” to follow the session’s first change, then “Sample fix 2” for a second entry when available.
Send both before opening My Reports to see one notice cover them.
Send “Sample fix without a note” for a fix that shipped without a release note.
With Contributor in this explicit Xenon Dev preview, the in-process publisher signs a sample
award for an available fix. Its verification pin and memory-only storage last for the current
process. It never installs a real grant. Choose the theme and icon independently before quitting.
Send “Sample fix for the App Store” for a fix that only the other channel has.
Send “Sample resolved” for an issue that needed no app update.
Send “Sample merged” for a fix no update carries yet, or “Sample closed” for a report closed as not reproducible.
Send two sample reports before opening My Reports to see them share one alert.
Open My Reports to refresh. Open the “Sample fix” report, then go back and tap Archived to find it.
View fix opens the bundled changelog at that change. Opening Release Notes from
Settings marks all matching changes on the installed page. Public links never include those markers.
In Settings → Notifications → Report Notifications, choose milestones independently of download alerts. Alerts name the milestone
without showing the report text, address or reference. Forgetting a report clears its pending and delivered alerts.

Regular foreground use, My Reports and opportunistic background refresh read the feed's depth, then only
the followed receipts' [buckets](https://github.com/MaudeCode/feedback-intake/blob/407bdfc80f2210537c2381c9e02e07746dff4bba/docs/feedback-feed.md#bucket-prefix),
revalidating unchanged ones by ETag. The app checks ownership on this device.
Every feedback request, App Attest and attachments included, sends the fixed User-Agent `Xenon` and
`Accept-Language: en`, never the build, system version or device languages. iOS can defer or skip background work, especially after a
force quit. Reopen Xenon to catch up. Delivery is best effort.

`Application Support/XenonFeedback/Reports` holds two files. `history.json` has what a refresh needs and is readable from the
first unlock after a restart, so a wake can alert on a locked device. `text.json` has each report's message and title,
which can name a site, and is readable only while the device is unlocked. A locked refresh leaves it untouched, and My
Reports reads it again after unlock. Before the first unlock neither opens, and the archive counts as unavailable, never
as empty. The simulator doesn't enforce file protection, so confirm locked delivery on a phone with a signed build.

### Optional recovery through iCloud

In builds that include `REPORT_SYNC`, Settings → Feedback → **Sync Feedback with iCloud** starts off on each
installation. Sending, Always Follow, alerts, earned rewards, Browsing Stats and Xenon Sync are independent.
Without this setting or before opting in, new follows stay on the device. Losing the only copy loses access.
Confirming transfers existing and future active and archived follows. Private browsing, drafts, unconfirmed
submissions, page URLs collected by the app, diagnostics and attachments never enter this archive. A message
can of course contain a link someone typed.

Xenon encrypts each reference, message, shared site name, dates and publisher history before writing to
private CloudKit. Separate iCloud Keychain items carry the encryption keys and the read and revoke secrets.
On another device, use the same iCloud account with Keychain, unlock it and opt in. A report can appear
before its receipt arrives. Xenon checks again automatically while the regular browser is active.
Tap the cloud in the Feedback or My Reports toolbar for progress and recovery options.
No report is resubmitted. Imported events
do not generate alerts. Each installation checks new events against its publisher pins and uses its own
build, channel, read state, mute and notification choices. Recovery does not extend the service's retention.
If all copies of the keys are lost, support cannot restore the archive.

Turning off sync keeps the local copy and leaves iCloud and other devices alone. Removing a detached copy
hides that report on this installation even if it rejoins. Forgetting a never-shared follow revokes it.
With sync on, **Forget Everywhere** removes the report locally, retries revocation and propagates an encrypted
deletion marker. Keep sync on until it finishes. The marker persists indefinitely so an offline copy cannot
restore it. Detached devices keep their copies until they rejoin or remove them. Neither action deletes the
original submission held by support or takes away earned rewards.

The [signed two-device matrix](signing.md#my-reports-private-cloudkit-validation) gates activation.
Ordinary Dev previews have no container. Never enable a production container or change Pipeline for a preview.
The [privacy manifest](../XenonApp/Resources/PrivacyInfo.xcprivacy) already declares customer support, other
user content and browsing history for app functionality without tracking or linkage. The encrypted archive
adds no readable data for the developer, analytics provider or intake service and sends no account identifier
to support. Under Apple's [collection definition](https://developer.apple.com/app-store/app-privacy-details/),
this adds no new developer collection category. Recheck those declarations, the actual signed build and the
published privacy policy before rollout. Keep App Store Connect publication separate.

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

Background Push turns on with Report Notifications and keeps its own switch. The [relay protocol](https://github.com/MaudeCode/feedback-intake/blob/407bdfc80f2210537c2381c9e02e07746dff4bba/docs/background-updates.md)
uses only the bundle ID, environment, APNs token, the followed buckets and a separate device-only capability.
While Xenon is open, every bucket change goes out at once: a follow with the empty prefix until a feed read
learns its bucket, then the real one. A change read during a background wake goes out on the next activation;
the prefix already registered still covers it. With nothing followed, the app unsubscribes. Apple and the relay can observe
network timing. A followed report's bucket stays registered until 90 days after its last final status on the installed
channel, as long as the service keeps its receipt. A fix that is only on the other channel isn't final, and neither is
any fix while the channel is unknown. The wake carries no report information. Renew on
activation, retry unsubscribe when next active and let the relay expire abandoned registrations after 30 days.
Validate live delivery separately before rollout.

## Private fix evidence

`node scripts/distribution.mjs fixes` and the feedback snapshot include an optional `changes[].landedAt`
in UTC, for example `2026-01-02T03:04:05.000Z`. Every fragment from the same first-parent merge or
squash on `main` shares that commit’s committer time, including skipped notes. A revert keeps the
original time and marks the change removed. Older snapshots and commits without a usable time
can omit the field. Public notes and build availability do not depend on it.

For contributor credit, the publisher needs a verified submission strictly before the fix landed
and a verified public build containing the fix. Missing or conflicting times, a publication before
landing, a reverted fix or inconsistent distribution evidence cannot establish credit. Never
substitute the author, ticket, observation or publication time for `landedAt`.

## Contributor access in Xenon Dev

The separate CONTRIBUTOR feature accepts a [signed grant](https://github.com/MaudeCode/feedback-intake/blob/407bdfc80f2210537c2381c9e02e07746dff4bba/docs/feedback-feed.md#xenon-contributor-grants)
only while opening a live receipt on an eligible distribution channel. An upgrade can authenticate
the current revision again without replaying its timeline. Preview reports never participate.
The first earned grant adds Kintsugi to Browser Theme, Start Page backgrounds and App Icon.
The first award opens a thank-you sheet in regular browsing. Use Theme and Use Icon apply each
choice separately without closing the sheet. Undo Theme restores the prior theme and start page
background. Undo Icon restores the previous app icon. Closing the sheet keeps the current choices.
View fix opens the first unacknowledged marked change.
An earlier eligible report gets the same sheet even if its fix was already read or had no note.
The award sends no push and never selects either item. Keychain restores access silently.

The device keeps verified proof separately from My Reports, even after Forget or expiry.
Only the signed proof goes into the synchronizable Keychain item. A delayed copy is verified
again when the app returns to the foreground, even with no reports. The device never republishes
a restored copy. An interrupted upload can retry only with a matching device-local identity
binding. If no identity token is available, the live grant gets one Keychain submission and
the local proof remains usable. No report sync setting or Xenon account controls this path.

Before activation in XEN-992, provision dedicated public verification keys as raw 32-byte Data
values by key ID in the signed app’s XenonContributorPins dictionary. Missing keys disable import.
Retain prior pins through rotation. Never include signing material in the app. Obtain approval
before enabling signing or changing Pipeline. With signed devices, check both channels, delayed
delivery, lock and unlock, account change and return, and offline recovery after Forget. Confirm
that a second device restores with My Reports sync off and that preview and late reports earn
nothing. Verify one reveal across multiple awards. Disable issuance first for rollback.

### App Review disclosure and reproduction

Disclose the earned theme and alternate icon in Review Notes before enabling Contributor.
They are a cosmetic thank-you for an eligible followed report submitted before the fix landed.
There is no purchase, subscription, account, redeem code or public unlock URL. The signed grant
covers the channel on which the fix is available. Notifications contain no reward or report details.

Provide Review with the approved channel, a controlled reproducible issue and the two builds
that straddle its fix. In the first build, use Send Feedback with Follow Report on, then confirm
the submission in My Reports. Publish the fix through the normal verified feed. Install the
qualifying update on that device and refresh My Reports. Return to a regular tab. In the thank-you,
try Use Theme and Use Icon, then undo each separately. Keep one choice, close the sheet and
check a private start page. Reopen the app and verify there is no second reveal.
On a clean device without the proof, neither choice should appear. Supply a recording of this
sequence if the older build is unavailable. Never supply a grant, receipt, or test switch.

## Rehearse a followed fix

Use this checklist after changing the [distribution path](releasing.md#switching-distribution-consumers).
Record each result as **observed**, **simulated**, **failed** or **untested** on the verification ticket.
Keep production read-only. A pass gives no permission to ship.

### Before sending anything

1. Record the deployed revisions of Relay, Pipeline, the distribution workflow, site, evidence reader and
   publisher. Check the running images and the reader's loaded scripts. A fetch of main can update the
   history the reader examines while its process still runs older code. Record the active TestFlight build
   from Apple, its Public group membership, the public feed ETag, release history, served manifest and page
   hashes, publisher health and both relays' delivery counters.
2. Run the disposable Relay rehearsal from K8S-239 at the deployed revisions. Use synthetic signing keys,
   observer responses, repository, dispatch receiver and release assets. Check every webhook destination,
   including the workflow completion hook. Route website refreshes to a local server. Give the publisher
   its own intake, receipts, key pair, feed storage, signal secret and empty notification relay database.
   Check the outbound destinations and reject unknown ones. Start with a recording APNs substitute.
3. Keep the physical route disconnected until the owner approves signing, the dedicated follower iPhone
   and the non-following control. Verify the exported bundle ID, profile, push entitlement, environment,
   APNs topic, test origins, publisher pin and recipient allowlist. Use only synthetic report text and a
   disposable regular website. Record the installed version, build, channel and any simulated selection.
   Stock Xenon Dev has following off and the in-process preview disables remote delivery.

**Stop on uncertain isolation or any unexpected effect.** A silent wake can produce a local alert or
change what appears on a later launch. A shared bucket cannot isolate recipients. Disconnect the test
sender, preserve redacted counts and restore only test-owned state. Never mute production, publish
synthetic records to it, change flags, submit a build or send a public announcement for this check.

### From the event to the note

1. Seed an older active beta, a pending build with a frozen fix and a newer private rebuild. Save the
   exact version, build number, commit and installed note ID. Follow one synthetic report linked to that
   fix. Check **Fixed** with no wake. Keep the control unfollowed. Restore the regular website on both.
2. Deliver a signed synthetic Apple event to the test gateway with the candidate approved but unavailable.
   Confirm the observer actually read that state. Neither approval nor the private rebuild may expose the
   fix or signal a device. Then return an unexpired build in the enabled external Public group with
   `IN_BETA_TESTING`. Send a new signed event without advancing to the fallback schedule.
3. Check the gateway receipt, observer read, verified cache and one new automatic dispatch of
   `distribution.yml` on main with `dry_run=false` **inside the fixture only**. Record its ID or the
   captured request if GitHub is simulated. Start a fresh `node scripts/distribution.mjs reconcile`
   process with the captured feed and fake GitHub and deploy transports, as in
   [the distribution test](../scripts/distribution.test.mjs). Require no uncertainty, the older build
   inactive with its original date, the candidate public and the rebuild still pending.
4. Serve the test site from those records. Fetch `/changelog/index.json` and the version page.
   Match the TestFlight build and the exact HTML ID in the installed notes, served page and consistent
   feedback evidence. Check the publisher's configured input, including reconciled release history when
   it reads GitHub directly. Deliver the signed workflow completion event to the disposable publisher.
   Open the encrypted update with the follower's receipt. Require **Fix available** for that channel,
   build and note, one targeted wake and no match for the control. Check the delivery log independently.

### On the approved devices

1. Repeat with fresh receipts and the isolated device route. Enable Report Notifications, Fix Available
   and Background Push on the follower. Background Xenon with the regular site open. Require one local
   alert. Tap it and verify the correct report. Check for one in-app notice over the restored site and
   use **View fix** to highlight the exact installed entry. Verify **Archived** after reading with the fix
   installed. Use a fresh pass to check unread state in My Reports before opening if the tap marks it read.
2. Replay the same event and restart. Require unchanged history and feed, no new dispatch, update, wake,
   alert or notice. In a separate fresh pass withhold the test wake, then foreground Xenon and verify
   catch-up. APNs acceptance alone cannot prove any of these observations.
3. At background delivery, foreground refresh and relaunch, check the control for zero banners, sounds,
   badge changes, Notification Center entries, in-app notices and report changes. Confirm the control
   never received the follower's route. Compare the public records and service health with the baseline.
4. Stop the test sender, remove test registrations, clear synthetic reports and tear down disposable
   servers, databases, keys and builds. Verify cleanup and normal delivery health. Attach redacted
   evidence, workflow IDs, device roles, results and gaps. Leave out tokens, receipt secrets, device
   identifiers and user data. Mark readiness **failed** if any required step lacks proof, including a
   missing signed-device observation.
