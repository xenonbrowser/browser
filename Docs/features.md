# Features and privacy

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
- Website Settings for each site (content blockers, dark page, zoom, desktop site, location), standard/aggressive modes, script blocking, and fingerprint hardening
- Bookmarks with HTML import and export, favorites, a reading list, local history, tab groups, downloads, search-engine choice, share sheet, and find/reload/back/forward basics
- Private tabs that can lock behind Face ID, Touch ID or the passcode
- A site's own bars kept below the camera on the outer display
- Open Links in Apps: a tapped link stays in Xenon unless you let it leave. Xenon asks once per site (Open Once, Always
  Open, Never) for an app it offers, remembers the answer per site and per link scheme, and lists them in Settings.
  A link from another app follows the answer remembered for its site.
  `scripts/link-apps.cjs` builds the list of apps on offer from `scripts/link-apps.txt`
- No analytics, accounts, first-party ads, or Google service dependency
- Privacy manifest, core tests, and routed GitHub Actions CI

## Privacy model

Block rules are compiled on-device by `WKContentRuleListStore`. Private tabs use `WKWebsiteDataStore.nonPersistent()`. Settings and the selected filter lists live on-device. Browsing history is never written for private tabs.

This is a useful privacy baseline, not a claim of feature parity with Brave's native engine-level Shields or the upstream Helium desktop blocker. Filters WebKit's rules cannot express (scriptlets, redirects, procedural selectors) are skipped.
