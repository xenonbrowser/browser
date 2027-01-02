# Native UI rules for every agent

Read the [repository instructions](../AGENTS.md) first.

Apply these rules to **every** new screen, feature, control and edit, even when the ticket says nothing about design.
Start by finding its closest existing surface and reading the shared components below. Extend the existing component
when the same interaction appears twice. A feature is unfinished until its normal, empty, loading, error and
restricted states that can occur in use all fit the design. The current Xenon app is the visual reference.

### Use the shared components

| Building | Start here | Keep consistent |
| --- | --- | --- |
| New pane, sheet or cover | `BrowserRootView`, `browserPalette(_:)`, `XenonTheme` | Carry the originating tab's regular or private palette through presentation and navigation, including standalone entry points. Give a sheet `sheetDetents(_:)`, never `presentationDetents`, and use `nestedSheet(_:)` or `nestedCover()` for one that opens over Settings, the Library or a page, so it keeps off the fold of a half-open Duo and a fold keeps its draft. |
| Settings, an editor or a picker | `SettingsView`, `settingsPage(_:)`, `SettingsSurface`, `SettingsFormStyle` | Use a `Form` with native sections. Apply `settingsPage` to each destination inside its navigation stack. It supplies the compact canvas, panels, separators and navigation title. Name each control in `SettingsPage.Control` and list it in `SettingsPage.controls` so Settings search finds it by the name on its row. Keep the large `skySheet` header for top-level destinations. Push a page only its parent links to with `SettingsLink`, and give it its own state: folding a Duo, or pulling the sheet to the top of a wide window, moves the stack to another presentation. Add `holdsFold(_:)` while a page has a draft, a filter or a selection of its own, as `listFilter` and `websiteSearch` do. |
| Library and site rows | `LibraryView`, `LibraryRow`, `IconTile`, `FavoriteIcon` | Give the whole row a tap target. Use a prominent rounded site icon, semibold title and quieter, legible host or detail. Preserve custom favorite artwork. |
| Picking several rows | `SelectionMark`, `SelectionBar` in `BrowserControls.swift` | Start with a mark on each row. Float the count, Select All and the actions under the list. Ask before deleting more than one item. End the selection once a move or deletion succeeds. |
| Start page and suggestions | `NewTabView`, `StartHeading`, `StartTile`, `StartCard`, `AddressSuggestionsPage` | Share the landscape and gutters. Keep suggestions on the start page, with inline site tiles, a clear Switch to Tab action, search suggestions and saved results. Over a website preserve the material background. |
| Empty collection | `EmptyScene` in `BrowserControls.swift`, inside `ContentUnavailableView` | Use one themed illustration, a short title and only useful recovery actions. Keep art decorative. Distinguish an empty collection from no filter matches, loading, errors and a private lock. |
| Tabs and tab search | `TabOverview`, `TabRows`, `TabSearch`, `TabDialogs` | Keep the Tabs overview actions and shortcuts together in the anchored TabOptions popover. Let it dismiss before presenting search, settings or a dialog. Keep Stack and Tiles previews at rest. Use rows for search. In a short window keep the field, controls and first result usable above the keyboard. Preserve the current group, selection and private boundary. |
| Temporary feedback and Undo | `BrowserNotices`, `NoticePill`, `LibraryNotice` | Add the state and actions to the shared presenter. Let the pill supply the current pane’s palette, badge, typography, motion and hit targets. Center page notices on their pane. Use `PagePromptLayout` to avoid the rail only when it would overlap. Tie expiry to the event identity. Give `noticeLifetime` what VoiceOver reads out and the button’s name, without anything a page supplied. Preserve tab ownership and keep private activity out of regular panes. Use `PagePromptCard` for a decision. |
| Native pages under floating controls | `PageControls`, `PageErrorView` | Use the resolved placement for that pane. Keep the scroll viewport, text, actions and expanded details clear of both the rail and horizontal rows. Let decorative backgrounds fill the pane. |
| Toolbar, menu or prompt | `BrowserControl`, `BrowserIconButtonStyle`, `browserMenu`, `browserShortcuts`, `PagePromptCard`, `PagePromptLayout` | Use SF Symbols, accessible names, help and 44 pt minimum tap targets. Use text for choices whose meaning depends on it. Put page questions opposite the address field, clear of the movable toolbar. Keep Undo separate. |
| Card, row or backdrop | `xenonPanel`, `DisclosureChevron`, `AdaptiveStack` in `BrowserControls.swift`, `StartBackdrop` in `XenonTheme.swift` | Put grouped controls on the panel. End a row that opens a page with the arrow, unless its list already draws one. Let a row that doesn't fit become a column. Draw the start page's landscape once for every page that stands on it. |
| Compact popout | `BrowserPopover` | Present it in a native popover for ordinary menus. Use its in-place anchor when a drag must cross between the popout and a control outside it. Keep fixed controls in the header and scrolling content below. |

A compact page should need only the standard surface. For example, inside a navigation stack use
`Form { Section { … } }.settingsPage("Page title")`. If a new entry point looks different, fix the presentation
or shared style at its owner. Do not paste a theme into every row. Keep native system pickers, keyboards, permission
prompts and purchase dialogs under system control.

### Adding a setting

Use `pnpm settings find "tab previews"` or `pnpm settings list` after project setup. The command reads the
same Swift entries as the app. A draft such as `pnpm settings add tabs profile showTabTitles "Show Tab Titles"`
prints the proposed declaration and binding without editing files. Check the matches first.

1. Name the task and its scope (profile, device, private, site, layout or record). Use the nearest existing page.
   Personalization owns how controls look and feel. Browsing owns tabs, search and page behavior.
   Privacy & Security owns protection, retention and private overrides. Profiles & Data owns profiles,
   library shortcuts and transfers. Xenon owns app notifications, feedback, support and About.
   A banner belongs to Notifications even if a website triggered it. A site override stays in the site panel.
2. Start in [the catalog](../Core/Sources/XenonCore/Settings/SettingsPage.swift) and the matching folder under
   [Settings](UI/Settings). Give each preference one primary location. Use a link to that location from other
   pages. Distinct overrides keep distinct IDs. Add aliases for former names. Keep private values out of search.
   Extend an existing family first. For example, a banner belongs in `NoticeKind` with its group and defaults.
3. Add the label to `SettingsPage.Control` and use it in the section entry and SwiftUI binding. Preserve storage
   ownership. Use the same visibility conditions in the view and search. Only a new page needs a route, an entry
   in its section and a case in [SettingsDestination](UI/Settings/SettingsDestination.swift). Give a child its
   parent in the entry. A shortcut does not need a second entry. Keep response work out of view updates.
4. Keep the parent page useful when a list grows. Show the current selection or count and put the list
   on a child page, as in Search Engine and Saved Website Settings. When people need to compare exceptions
   with defaults, keep the defaults visible and let the exceptions expand below them, as in Open Links in Apps.
   Keep previews inside the section they illustrate so they scroll away with its controls.
   For expanding search, reuse [settingsSearchRow](UI/Settings/Shared/SettingsSurface.swift) and keep the
   search and keyboard focus state on the page. A pushed page with a full search header keeps that row in
   the destination, as in `websiteSearch`, so it moves with the page during a back swipe. Compare opening and
   closing against the released animation. Check first-tap focus and both completed and cancelled back swipes
   with search open and closed.
5. Record the task and path in the PR. Explain why an existing page cannot fit a new root row.
   Use `SettingsPage.directions` for in-app Settings paths. Update affected help and walkthrough paths,
   `scripts/test-ownership.json` and the owner proof for menu, search and any conditions.
   Follow [the focused workflow](../Docs/testing.md#native-test-workflow).
   The catalog command rejects missing or duplicate pages, parent cycles and duplicate control labels.

### Settings explanations

- Add ⓘ only when the name and current value leave a consequence, privacy choice or tradeoff unclear.
  Global Privacy Control needs an explanation. Tab Previews and Page Zoom stand on their own.
- Use `settingToggle` or `settingHelp` in [SettingsSurface.swift](UI/Settings/Shared/SettingsSurface.swift). Place ⓘ immediately
  after the name, **before** the switch or picker. Keep switches aligned at the trailing edge as names wrap.
  Tapping the same ⓘ again closes help. Tapping a different ⓘ switches explanations in one tap.
  Opening or closing help must leave the value unchanged.
- Let the shared help presenter anchor the pointer to the ⓘ. Prefer above, then below, and use the
  side only for crowded controls with room for a full-width popover. Never position help per page.
- Put the explanation in the popover. Do not add explanatory subtitles to rows or paragraphs below sections.
  When one explanation covers a group, use one `SettingHelpLabel` in its header, as in Open Links in Apps.
  Keep current values, errors, warnings and required disclosures visible.
- Review the whole section on a narrow phone at standard and large text sizes. Check which rows need help,
  that the text appears only on demand and that VoiceOver exposes help separately from the control.
  `SettingsHostedTests.testPrivacyHelpLeavesTheSwitchUnchanged` checks placement and independent activation.

### Theme, appearance and artwork

- Read `@Environment(\.browserTheme)` in the view. Use the palette's `ink`, `paper`, `mist`, `panel`, `tint`,
  `primary`, `secondary` and `tertiary` roles. Use semantic system colors for destructive actions, warnings and
  success. Avoid fixed screen colors, new per-view palettes, forced appearances and one-off copies of shared controls.
- Resolve changes through `XenonTheme.Collection`, `SupportStore` and `BrowserSceneRoot`. Default is purple in
  private browsing. Selecting a regular theme explicitly uses `apply(in:)` to restore matching artwork. Honor a
  separately chosen background, the Artwork switch and the private override thereafter. Changes blend across visible
  controls, menus and the page together. Never carry the previous screen across a privacy or scene boundary.
- Use `startCanvas`, `horizon` and `headerMark` for coordinated artwork. Supply day and night assets and verify the
  thumbnail, full header, wide layouts and tab preview. Anchor rings and decorations to the mark. Preserve its aspect
  ratio, keep the entire silhouette visible and extend the background through safe areas and overscroll.
- Before adding or replacing artwork, follow the format and size rules in [App size](../AGENTS.md#app-size).
- Keep visual choices and access rules together. Use `AppearanceChoice` and the icon manifest. Paid choices stay
  visible and open Support Xenon while locked. Discoveries stay hidden until unlocked. Respect independent subscription
  and tip access, refunds, restoration and fallback. Use StoreKit's localized prices. Keep previews out of production.

### Interaction and verification

- Use `@Environment(\.browserAnimation)` for transitions, including changes of mode, selection, toolbar preview,
  filters and moving between sections. Animate the changed value at its owner. Keep text entry, live results, startup,
  WebKit paints and private locking immediate. Respect Reduce Motion with a static or immediate equivalent.
- Keep glass, buttons, badges and hit areas moving together. Use `geometryGroup()` before moving a composite control.
  Drags follow the finger. A cancelled gesture returns smoothly. A committed dismissal continues offscreen before
  its preview is removed. Preserve the page's position across tab transitions. Use one medium pulse for a swipe or
  bulk close and keep ordinary taps light. Never block an action for a snapshot or animation.
- Use `BrowserLayout`, actual pane geometry, keyboard insets and reserved regions. Do not guess the device from
  a fixed screen size. Keep a resting gutter while the rail hides for editing. Keep primary library actions at
  the bottom of the available Duo rail. Preserve live fields across rotation, focus on entry and make Close work.
- Use Dynamic Type, legible contrast, accessible labels, selected traits and stable action identities. Decorative art
  must not steal touches or VoiceOver focus. Keep sensitive content out of previews. Use existing suggestion ranking
  and icon caches. Typing an unvisited address must not trigger a site-icon lookup over the network. Never leak
  regular activity into private suggestions.
- Before handoff, exercise the changed feature from each route. Check light and dark, Default and a contrasting
  theme, private mode, large text and Reduce Motion. Check phone, Duo cover and unfolded, and iPad, including both
  orientations, keyboard, split panes and toolbar positions where relevant. Inspect real screenshots and frame-by-frame
  recordings for motion. Report the states tested and any gaps. Attach evidence to the PR, never to the app bundle.

### Haptics

Use `BrowserControl` for ordinary actions. Its button and UIKit tap share one completed activation.
For toolbar and menu equivalents, reuse `toolbarAction`. Leave tuning, preferences and playback in
`BrowserHaptics`. A guarded, destructive, asynchronous or shared action owns its confirmation at
the point it succeeds. A custom gesture reports a semantic event at commitment. Never observe
press state or model changes to infer a tap. Keep animation independent.

```swift
BrowserControl(title: "Add favorite", symbol: "plus") { adding = true }
BrowserControl(title: "Close tab", symbol: "xmark", feedback: .actionOwned) { browser.close(tab) }
BrowserControl(title: "Reload", symbol: "arrow.clockwise", feedback: .silent, action: tab.reloadOrStop)
```

Use `BrowserControl(confirming: "Clear history") { clearing = true }` to open a confirmation.
Its successful action owns the feedback. Opening or cancelling the dialog stays quiet.
Use `BrowserControl(dismissing: "Cancel") { dismiss() }` when simply leaving a sheet, cancelling,
clearing a field or dismissing a notice. Keep typing, scrolling, page navigation, automatic changes,
imports and system feedback silent.
Check each new or changed interaction for one confirmation on success, none on cancellation or failure,
and none with Haptic Strength off. Explain any nonstandard omission in the PR.

### Keep the walkthrough current

Keep each What’s New page to a short heading, one brief benefit and a visual or interactive example. Leave detailed instructions and Settings paths out of the showcase.

When a change touches any item below, review the corresponding step in
[OnboardingWalkthrough.swift](UI/OnboardingWalkthrough.swift), or a highlight in
[WhatsNewSheet.swift](UI/WhatsNewSheet.swift), against the running app, even when the change lives in
Core, configuration, a shared control or artwork. Update the tour, its tests and this map in the same PR when a
gesture, label, icon, location, default, eligibility rule or behavior changes.

| Step or route | Check against the current feature |
| --- | --- |
| Welcome | Start page mark and artwork, address field, page menu and reload symbols, search and swipe across the address bar to switch tabs |
| TestFlight only | Highlight Send Feedback once per installation, in the first walkthrough or, for an existing install, over the regular start page or website in front. An interrupted tour skips a lesson already seen. Settings replay includes it every time, highlighting the chosen slot even after reordering. Drag Send Feedback within the rail or reorder it in Toolbar Buttons. Tapping it in either editor explains why it cannot be removed. The side toolbar opens a short sheet that expands into a page report or general feedback, including This Page for the start page. |
| Hide the toolbars | Handle or edge swipe, bottom bar swipe, scrolling, the selected edge tab or address pill that restores the toolbars and the current display’s Hide Toolbars choice |
| Your tabs | Tab count, overview, swipe to close and private browsing history |
| The page menu | Reader, Find on Page, Translate, Share, Add to Reading List and Website Settings titles and symbols |
| Search | Search providers, default engine, Kagi account requirements, suggestion defaults, data sent while typing and private tab behavior |
| Privacy | Ad and tracker blocking, site exceptions in the page menu and Answer Cookie Popups (on unless turned off in the walkthrough or Settings). Explain declining optional cookies in the introduction above the switches. |
| Dark Pages | Live page sample and the Website Settings picker for Off, Match Appearance and Always On. Skip leaves a new install off and replay preserves the current choice. |
| You’re set | Eligibility for Default Browser and the system settings shortcut, Finish and optional Explore power features |
| Move the buttons | Drag the local practice handle to either edge or hold it to customize Toolbar and More without changing saved buttons, Move Aside and the bottom bar alternative |
| Bangs | Tap or type ! before or after a search, fill a favorite or recent shortcut, check the destination, Kagi’s own bangs and Settings → Search & Address Bar → Bangs |
| Tab groups and Search Tabs | Settings → Tabs → Tab Groups, group pages, finding tabs by title or address in the Tabs menu |
| Tab layout | Settings → Tabs → Tab Layout, Stack and Tiles |
| Website Settings | Per-site page menu controls, the pop-up banner setting, Page Tools and blocked pop-ups in Connection and Settings → Site Protections |
| Lock private tabs | Private Browsing lock, device authentication method and owner confirmation |
| Open Links in Apps | Per-site permission and the Open Links in Apps settings page |
| Make it yours | Toolbars & Menus, including More Toolbar Buttons and Contextual Buttons (on by default) with Reader, Listen to Page, Move Aside and Translate choices, Browser Theme, App Icon, Import & Export Bookmarks and Finish |
| Notifications highlight | Banner Duration and Undo Close edit the same preferences as Settings → Notifications. Check that the default stays at five seconds and that the per-site pop-up override still wins. |
| Profiles highlight | Practice switching between Personal and Work with the same checked rows as Settings → Profiles. Use only the sample identities. Leave real windows, tabs and profile choices untouched. Check the Switch Profile popover from the side toolbar and the optional address-bar icon, including its Settings shortcut. |
| Bangs and Bangs in One Tap highlights | Reuse the walkthrough examples. `!w` and `!imdb` must open Wikipedia and IMDb in the bundled list, with the shortcut first and last respectively. |
| Follow your feedback highlight | Show the sample My Reports milestones and View fix only when following is available. Check the sheet after Send with Follow Report on and Always Follow off, ⓘ help, turning off Follow This Report for one submission when Always Follow is saved, and a successful submission with alerts declined. Keep the sample independent of real reports. |
| What’s New | Keep Close, Back and Next anchored. Fit bottom sheets to each page and keep floating forms the same size across pages. Hold the sample handle and drag buttons without changing the saved toolbar. Preview Hidden Toolbars, edit the shared style and Edge Tab size, choose a Reader page color and check it in Reader Appearance. Choose shortcuts for More and toggle contextual buttons. Try Don’t Record on the sample website without changing the real list. Check the Full Page Screenshot path through More Page Tools. Check the side toolbar. Settings → About replays only this version’s pages. Omit What’s New from About and search when there are none. |
| Entry and replay | First window of a new install, upgrades and incoming links, Skip, Back, Next, side taps, swipes, dots, Finish, Settings → About → Replay Walkthrough and Settings search |

Use the real Settings bindings. Verify replay preserves choices, a change survives dismissal, and an ordinary relaunch
leaves the browser available. Run `testSkippedWalkthroughStaysClosedAfterRelaunch`,
`testWalkthroughReplaysFromAboutAndEditsLiveSettings`, `testWalkthroughEssentialsKeepPracticeGesturesOnTheirPage`,
`testWalkthroughPowerFeaturesPageOnFromYoureSet`, the `WalkthroughModelTests` package suite and the affected
feature tests.
Record the steps checked and any needed corrections in the PR. Keep this list in sync when adding or removing steps.
