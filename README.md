<p align="center">
  <a href="https://xenonbrowser.com"><img src="Docs/Images/hero.webp" width="100%" alt="Xenon. A cleaner web on iPhone, iPad, and Duo. The browser on an iPad, an iPhone Duo and an iPhone, flying through a field of blue warp streaks."></a>
</p>

<p align="center">
  <a href="https://testflight.apple.com/join/JKPsp9T6"><img src="https://img.shields.io/badge/Join_the_TestFlight-0A84FF?style=for-the-badge&logo=apple&logoColor=white" alt="Join the TestFlight beta"></a>
  <a href="https://xenonbrowser.com/changelog"><img src="https://img.shields.io/github/v/release/xenonbrowser/browser?include_prereleases&style=for-the-badge&label=latest&labelColor=101F5C&color=2D62C4" alt="Latest version"></a>
  <img src="https://img.shields.io/badge/iOS_%26_iPadOS-18.3+-2D62C4?style=for-the-badge&labelColor=101F5C" alt="Runs on iOS and iPadOS 18.3 or later">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-GPL--3.0-2D62C4?style=for-the-badge&labelColor=101F5C" alt="GPL-3.0 license"></a>
</p>

<p align="center">
  A free, open-source browser for iPhone and iPad that blocks ads and trackers.
</p>

<p align="center">
  <a href="https://xenonbrowser.com">Website</a> ·
  <a href="https://xenonbrowser.com/faq">FAQ</a> ·
  <a href="https://xenonbrowser.com/changelog">Changelog</a> ·
  <a href="#build">Build</a> ·
  <a href="#documentation">Documentation</a>
</p>

The [GPLv3 license](LICENSE) covers the software. See the [Xenon brand policy](TRADEMARKS.md) for names, logos, app icons and merchandise.

## Browsing

<p align="center">
  <picture>
    <source srcset="Docs/Images/reading-still.webp" media="(prefers-reduced-motion: reduce)">
    <img src="Docs/Images/reading.webp" width="29%" align="middle" alt="The address bar and toolbar shrink away while a page scrolls, then come back on the way up.">
  </picture>
  <img src="Docs/Images/search.webp" width="37%" align="middle" alt="Typing one letter finds an open tab, bookmarks and history, with a Switch to Tab button.">
  <picture>
    <source srcset="Docs/Images/tabs-still.webp" media="(prefers-reduced-motion: reduce)">
    <img src="Docs/Images/tabs.webp" width="29%" align="middle" alt="A tab card flicked up to close it, then brought back with Undo Close.">
  </picture>
</p>

The controls shrink to the site's name as you scroll. The address bar searches your open tabs, bookmarks and history. Undo Close reopens a tab you just closed.

The address bar can sit at the top or the bottom, with the buttons on either side. You choose which buttons it shows.

## Split view

<p align="center">
  <img src="Docs/Images/split.webp" width="86%" alt="Visit Utah and Yosemite Mariposa County open side by side on an unfolded iPhone Duo, one page on each side of the crease.">
</p>

Open two pages side by side on an iPad or an unfolded iPhone Duo. On the Duo, the divider lines up with the fold, and the folded and unfolded screens keep separate toolbar layouts.

## Blocking and site settings

<p align="center">
  <img src="Docs/Images/control.webp" width="100%" alt="Website Settings for one site, next to the same article with Dark Page off and on. The photo keeps its colors in both.">
</p>

- Blocks ads, trackers and annoyances on your device.
- Declines optional cookies on supported sites.
- Removes tracking parameters from links.
- Darkens bright pages without changing photos.
- Lets you change blocking, zoom, dark mode and desktop mode for each site.

<details>
<summary><b>More features</b></summary>
<br>

| | |
| --- | --- |
| **Search** | DuckDuckGo, Kagi, Brave, Google, Bing, Ecosia, Qwant or Startpage, or any engine you add by its address, with `!bangs`. Kagi members also get Summarize, Translate and sign-in for private tabs. |
| **Private tabs** | Not saved to history, cleared when you close the last one, with an optional Face ID lock. |
| **Reading** | Reader Mode, and a reading list that saves articles for offline reading. |
| **Tabs** | Tab groups, tab search, and a separate profile for each window. |
| **Pages** | Full-page screenshots, PDF export, Markup, printing and find on page. |
| **Links** | Choose whether a link opens in its app: once, always or never. |
| **Bookmarks** | Import and export as HTML. |
| **Home Screen** | Widgets, plus share sheet actions to open or save a link from another app. |

</details>

## Privacy

Xenon has no analytics or ads of its own, and it doesn't need an account. Pages load directly from the site, and searches go directly to the search engine you choose.

Regular tabs send what you type to your search engine for suggestions. You can turn that off in Settings → Search & Address Bar. Private tabs don't request suggestions. The [privacy policy](https://xenonbrowser.com/privacy) lists everything that leaves your device.

## Build

You need a Mac with Apple silicon, Xcode 27.3 or later, [rustup](https://rustup.rs/), pnpm and the Node version in [`.node-version`](.node-version).

```sh
git clone https://github.com/xenonbrowser/browser.git && cd browser
pnpm install --frozen-lockfile
pnpm xcodegen generate
open Xenon.xcodeproj
```

Pick the `Xenon` scheme, choose a simulator and press Run. The first build downloads the filter lists and compiles the ad blocker, so it needs a network connection.

## Documentation

Xenon is built with SwiftUI and WebKit. It uses Brave's [adblock-rust](https://github.com/brave/adblock-rust) to turn filter lists into WebKit rules.

| Guide | Covers |
| --- | --- |
| [Building](Docs/building.md) | Project setup, Xenon Dev and app icons |
| [Testing and CI](Docs/testing.md) | Running and writing tests, and the merge queue |
| [Responsiveness](Docs/responsiveness.md) | Speed budgets for app changes |
| [Releasing](Docs/releasing.md) | Shipping a version and writing What's New pages |
| [Signing](Docs/signing.md) | Extensions, profiles, the default-browser entitlement and associated domains |
| [Tool updates](Docs/tool-updates.md) | Updating pinned packages, tools and filter sources |
| [Xenon Accounts](Docs/accounts.md) | Connecting a profile, its keys and the simulated service |
| [Feedback notifications](Docs/feedback-notifications.md) | How report alerts work |
| [In-app purchases](Docs/purchases.md) | Products and what they unlock |
| [Engine](ENGINE.md) | Why Xenon uses WebKit |
| [Website](site/README.md) | Working on xenonbrowser.com |

To report a broken site or a bug, use **More Page Tools → Report a Problem with This Page** in Xenon or the [support page](https://xenonbrowser.com/support).
