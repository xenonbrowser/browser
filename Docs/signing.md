# Signing and entitlements

## Browser extensions and signing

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
A site can still ask for a sign-in that WebKit holds, such as HTTP authentication, after a background transfer
starts. WebKit then downloads the file instead. If Xenon is in the background, or WebKit has no sign-in either, the
transfer fails and waits for Retry. Until Xenon quits, later downloads from that site start in WebKit. Xenon never gives
a website's credentials to the background session.
The app posts a completion notice for a background download only when notifications are already authorized.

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
| No Universal Links claimed for specific domains | Only Xenon Dev needs [account credentials](#associated-domains). There is no `applinks` entry |
| None of the restricted usage keys (photo library, always-on location, HomeKit, always-on Bluetooth, Health) | `Config/Info.plist` requests Face ID, camera, microphone, speech recognition and location while in use |
| A link opens its destination directly and renders what the site sent | `BrowserRootView` hands an incoming link to `BrowserStore.open`, which loads that URL unchanged in a tab. Only a site the user saved a choice for in Open Links in Apps differs: Ask shows the question over the loaded page, and Always hands the link to the chosen app, or loads it when no app takes it. The rule that rewrote every `http://` request to HTTPS is off unless the user turns it on. Reader and zoom are off by default. Answer Cookie Popups is on by default for supported sites. Xenon keeps it off if the user disabled it in the welcome walkthrough or in Settings → Site Protections. Dark Pages starts off for new installations. The walkthrough and Website Settings offer Match Appearance and Always On. Existing profiles keep their choices, including the former Match System default. The page menu overrides it for one site |

## Associated domains

`com.apple.developer.associated-domains` lets the app use passkeys of a [Xenon Account](accounts.md) and return from a
provider's sign-in page. Only `Config/Development.entitlements` names `webcredentials:account.xenonbrowser.com`
and `webcredentials:account-staging.xenonbrowser.com`. Distribution omits both while Sync is pending.
At activation review the production domain only. Never add `applinks`, which
Apple refuses to a default browser.

The App ID needs the Associated Domains capability, and its profile has to be made again after the capability is turned
on. Without both, a signed archive fails. The site at each domain has to serve `/.well-known/apple-app-site-association`
with the app's identifier under `webcredentials`.

## My Reports private CloudKit validation

My Reports uses `REPORT_SYNC` and Browsing Stats uses `STATS_SYNC`. Either selection includes the shared
encrypted transport. A normal Dev build compiles both without a CloudKit entitlement. Distribution
selects neither by default. My Reports never opts in at startup. Only confirmation in
Settings → Feedback can enroll this installation. Retry, foreground, unlock and archive or account changes
can resume an existing transfer. Submission, feed refresh and notification delivery do not wait for iCloud.
An account change pauses transfer. Return to the original account to resume.
A retained copy cannot be enrolled under another account.

### Signing and schema

1. Run `pnpm xcodegen generate`. It derives separate entitlements from `Config/Development.entitlements`.
   Compare the Xenon target's Release `xcodebuild -showBuildSettings` with no override, with
   `-xcconfig Config/Dev.xcconfig`, and with `-xcconfig Config/ReportCloud.xcconfig`.
   Only the last selects `node_modules/.cache/ReportCloud.entitlements` and sets
   `XENON_REPORT_SYNC_CONTAINER` to `iCloud.dev.kil.xenon.dev`. Extensions keep their own entitlements.
2. For a My Reports rehearsal, use `node scripts/lib/features.mjs select REPORT_SYNC` to generate
   the selection. In a temporary override include `Config/ReportCloud.xcconfig` first, then the
   generated selection. Check that the only pending condition is `XENON_FEATURE_REPORT_SYNC`.
   Verify the exported app with `node scripts/lib/features.mjs inspect "$APP" selected REPORT_SYNC`.
   For a separate Browsing Stats rehearsal, substitute `STATS_SYNC` in both commands.
3. Only after separate owner authorization, associate that dedicated development container with
   `dev.kil.xenon.dev`, enable CloudKit and refresh the Dev app's development profile. Use the
   temporary override for the two-device build. Check the embedded profile, the expanded container in Info.plist
   and `codesign -d --entitlements -` on the signed app. Require the Development environment and
   the matching private container. Check the ordinary Dev, distribution and extension products for
   absence of CloudKit entitlements when neither feature is selected. Never reuse the Dev container for distribution.
4. In the private database use a custom zone per account, endpoint and collection. The only record
   type is `SealedValue`, with a single Bytes field `payload`. No query index, share, subscription or
   push payload is needed. Check the Development schema with disposable data. Record names are scoped
   digests. The envelope holds an opaque writer key ID and CryptoKit AES-GCM ciphertext with nonce and
   tag. Authentication binds the format, zone, name and key ID. Report text, references, revisions
   and deletion state are inside the ciphertext. Never log payloads, account IDs, credentials or errors
   containing records.

### Internal TestFlight

Use the [frozen build](releasing.md#frozen-builds) for the selected commit. For the combined My Reports
and Contributor check, confirm that the internal preview, reservation and signed product include
exactly `report_sync` and `contributor`. Keep Accounts, Xenon Sync and Browsing Stats sync out.
Keep the internal-only export and the distribution publisher pin. Never copy the Dev publisher,
override or test receipts into TestFlight.

Start with report sync off on the second device. Check that an earned Contributor award
restores silently without importing reports. Then opt in and restore the reports. Check that the
thank-you does not repeat and that Forget Everywhere removes the report while the award remains.
Use a separately authorized signed grant for this check.

The distribution app uses `iCloud.dev.kil.xenon`. Each collection has its own private zone, keys and
change token. Only the app profile needs CloudKit. Check the profile for the exact container and the
approved browser entitlement. The archive step restores the guarded package sources even when
XcodeGen is skipped. When the reservation includes My Reports or Browsing Stats sync it adds
Production CloudKit to the app's Release entitlements in the disposable checkout. Before upload it
checks the app's CloudKit entitlements, profile and expanded container alongside the feature probes.

Every archive, with or without iCloud, must carry exactly the entitlements in `Config/Xenon.entitlements` as that
checkout signed it, and each extension those in `Config/Extensions.entitlements`. Only the keys signing adds
may differ, and `get-task-allow` must be false. The check also requires production push and the default-browser
entitlement on the app, and refuses a browser or CloudKit entitlement on an extension. An error names the entitlement.

Compare the container's Development and Production schemas before any deployment. Validate the
`SealedValue` addition above in Development first. Obtain separate approval for Production and
verify the deployed schema before the upload. Check the exact processed build and internal group
in App Store Connect. Use dedicated devices and synthetic reports only. Confirm the report stays
in place during sync and that Report status still explains a real feed failure during recovery.
To stop including My Reports or Browsing Stats sync in future builds, return that flag to Dev with
owner approval and verify the next archive omits the container and CloudKit entitlements once neither
feature is selected. Keep the zone, keys, receipts and deletion markers intact.

### Recovery and signed two-device checks

- Use two clean installations with a dedicated test account and iCloud Keychain. For live publisher proof
  use one isolated test intake and pinned publisher shared by both builds. Override the Dev defaults
  with the isolated \`XENON_FEEDBACK_ORIGIN\`, its matching \`XenonFeedbackPublishers\` pin and
  \`XENON_FEEDBACK_FOLLOWING=YES\`. Verify those values in the signed product. The single-process feedback
  preview cannot publish a new event across devices. Follow synthetic reports, archive one and leave one
  active. Cancel the iCloud prompt on each and check for no transfer. Then enable both before Keychain converges.
  Check both histories, a new publisher update and local alert preferences. Inspect the private zone
  for opaque records only. Check a new follow after opt-in, offline relaunch and a delayed reader. Check
  the newly restored receipt receives a later authenticated event exactly once without another submission.
  Verify the channel, installed fix and mute choices independently. The synchronizable Keychain service holds separate unlocked-only reader,
  revocation and per-writer encryption items. Keep local reader accessibility unchanged.
- Interrupt a save, lock and unlock, delay individual secrets, exhaust quota, go offline and relaunch.
  Confirm local follow and alerts still work. Retry after recovery. The archive is the durable outbox.
  An atomic, fully protected file in the backup-excluded archive stores encrypted entries, change tags,
  the writer ID and zone token. A token reset fetches all pages. A version conflict requires a fresh
  pull before retry. Never clear missing keys or replace unreadable data. Explicit rotation re-encrypts
  under a fresh writer key and retains previous keys for delayed devices.
- Sign out and switch accounts during transfer. Verify no import or upload under the new account.
  Detach one device and verify local removal leaves the other subscription intact. With both enabled,
  forget offline and reconnect in reverse order. The encrypted deletion survives stale writes.
  Remove the reader on deletion and the revocation secret after service acknowledgement. Retain
  markers indefinitely. Treat physical zone or record removal as recovery work, never as a normal Forget.
- Record signed results separately before activation. Stop on any mismatch. Roll back by using the
  ordinary Dev override and keeping the feature in Dev. Preserve the archive, zone and keys.
  Production provisioning, schema deployment, Pipeline availability and release each need authorization.

### Browsing Stats on two signed devices

This is a separate signed check. The ordinary Xenon Dev build exercises the controls and shows that iCloud
is unavailable. Only the separately provisioned build above can transfer records. Use two disposable installs
with a dedicated test Apple Account and iCloud Keychain. Leave My Reports off.

1. In Settings → Privacy & Security → History & Website Data, check both stats switches start on. Disable
   just sync on one device. Open different pages on both, then re-enable sync. Background and reopen each
   device. Compare the counts in Settings → About → Xenon Pass. Repeat after restoring the same backup twice.
2. Check the original profiles combine. Give two other profiles identical names and check they remain
   separate. Create a link code in one and enter it in the other. Check only those two profiles combine.
3. Take one offline. Remove a visit, clear a date range, add an Unrecorded Site and enable adult exclusion
   on the other. Reconnect in reverse order. Inspect disposable test data locally to verify matching names
   disappear while counts remain. Verify the private database contains only opaque names and sealed payloads.
4. Sign out, switch accounts, exhaust quota and interrupt an upload. Local recording continues. Check no
   old data appears in the new account. Return to the first account. With sync off, try keeping and removing
   the iCloud copy. Both keep local counts. Turning off Browsing Stats erases local counts and queues removal
   of this recorder’s encrypted months. Verify removal on the second device after reconnecting.

Keep the signed result separate from synthetic adapter tests. Record the commit, build, devices, OS versions
and observations without account data, site names, link codes or record identifiers.
