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
For a disposable Xenon Dev preview, compile with `XENON_PREVIEW_REPORTS` and `XENON_PREVIEW_FEEDBACK` alongside `XENON_DEV`. Send a sample report and
follow it. Enable Report Notifications on the confirmation, then open My Reports. The in-process
publisher authenticates sample history for that report. The preview never registers for remote notifications.
Send “Sample fix” to follow the session’s first change, then “Sample fix 2” for a second entry when available.
Send both before opening My Reports to see one notice cover them.
Send “Sample fix without a note” for a fix that shipped without a release note.
Send “Sample fix for the App Store” for a fix that only the other channel has.
Send “Sample resolved” for an issue that needed no app update.
Send “Sample merged” for a fix no update carries yet, or “Sample closed” for a report closed as not reproducible.
Send two sample reports before opening My Reports to see them share one alert.
Open My Reports to refresh. Open the “Sample fix” report, then go back and tap Archived to find it.
View fix opens the bundled changelog at that change. Opening Release Notes from
Settings marks all matching changes on the installed page. Public links never include those markers.
In Settings → Feedback, choose milestones independently of download alerts. Alerts name the milestone
without showing the report text, address or reference. Forgetting a report clears its pending and delivered alerts.

Regular foreground use, My Reports and opportunistic background refresh read the feed's depth, then only
the followed receipts' [buckets](https://github.com/MaudeCode/feedback-intake/blob/c6663ab87fec911d77d0e75885fff6dfcbc7286c/docs/feedback-feed.md#bucket-prefix),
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

Background Push turns on with Report Notifications and keeps its own switch. The [relay protocol](https://github.com/MaudeCode/feedback-intake/blob/c6663ab87fec911d77d0e75885fff6dfcbc7286c/docs/background-updates.md)
uses only the bundle ID, environment, APNs token, the followed buckets and a separate device-only capability.
While Xenon is open, every bucket change goes out at once: a follow with the empty prefix until a feed read
learns its bucket, then the real one. A change read during a background wake goes out on the next activation;
the prefix already registered still covers it. With nothing followed, the app unsubscribes. Apple and the relay can observe
network timing. A followed report's bucket stays registered until 90 days after its last final status on the installed
channel, as long as the service keeps its receipt. A fix that is only on the other channel isn't final, and neither is
any fix while the channel is unknown. The wake carries no report information. Renew on
activation, retry unsubscribe when next active and let the relay expire abandoned registrations after 30 days.
Validate live delivery separately before rollout.
