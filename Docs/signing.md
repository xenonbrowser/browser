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
