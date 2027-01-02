import CoreGraphics
import Testing
import XenonCore

@Suite("Browser menus")
struct BrowserMenusTests {
    @Test func movingOnlyFeedbackKeepsAutomaticButtonsAndResetPreservesMore() {
        var store = ToolbarOrderStore(stored: nil, overflow: "history", feedbackIndex: nil,
                                      multipleProfiles: true, bottom: false, testFlight: true)
        #expect(store.order.pinned.suffix(3) == [.profiles, .tabs, .feedback])
        let moved = ToolbarButton.move([.feedback], to: 0, in: store.order.pinned)
        store.order = store.order.replacingToolbar(moved)
        #expect(store.feedbackIndex == 0 && store.stored == nil)
        store.order = store.order.replacingToolbar("feedback,tabs,handle")
        #expect(store.stored == "tabs,handle")
        store.resetToolbar()
        #expect(store.stored == nil && store.feedbackIndex == nil)
        #expect(store.order.more == [.history])
        #expect(store.order.pinned.last == .feedback)
    }

    @Test func toolbarUsesPageMenuLabelsAndDedicatedContextualActions() {
        #expect(ToolbarButton.find.title == "Find on Page")
        #expect(ToolbarButton.find.symbol == "doc.text.magnifyingglass")
        #expect(PageMenuItem.find.toolbarButton == .find)
        #expect(ContextualButton.putBack.title == "Put Back")
        #expect(ContextualButton.putBack.symbol == "arrow.uturn.backward")
    }

    /// The rows the top level of the menu shows: each item, each non-empty submenu, and the row Settings shares
    /// with the browser's own items.
    private func topLevelRows(hiding hidden: Set<PageMenuItem>) -> Int {
        PageMenuItem.sections.reduce(0) { rows, section in
            if section.inOneRow { return rows + 1 }
            let shown = section.shown(hiding: hidden)
            return rows + shown.items.count + (shown.more.isEmpty ? 0 : 1)
        }
    }

    /// A 6.3-inch phone at the default text size shows ten rows and their section gaps above the address
    /// without scrolling the menu, so its everyday actions and Settings stay in those ten.
    @Test func pageMenuTopLevelFitsAPhoneWithEveryItemStillOffered() {
        #expect(topLevelRows(hiding: []) <= 10)
        let offered = PageMenuItem.sections.flatMap { $0.items + $0.more }
        #expect(offered.count == PageMenuItem.allCases.count)
        #expect(Set(offered) == Set(PageMenuItem.allCases))
    }

    @Test func hiddenPageMenuItemsKeepTheirStoredNames() {
        let stored = "darkPage,history,readingListOpen,unknown"
        let hidden = PageMenuItem.hidden(stored)
        #expect(hidden == [.darkPage, .history, .readingListOpen])
        #expect(PageMenuItem.store(hidden: hidden) == "darkPage,history,readingListOpen")
        // A submenu whose items are all hidden takes no row.
        let library = PageMenuItem.sections[1]
        #expect(library.shown(hiding: Set(library.more)).more.isEmpty)
        #expect(topLevelRows(hiding: Set(library.more)) == topLevelRows(hiding: []) - 1)
    }

    @Test(arguments: [("zoom", SettingsPage.websiteSettings, "Page Zoom", "Website Defaults"),
                      ("credentials", .search, "Allow Sign-In Details in Addresses", "Search & Address Bar"),
                      ("popups", .notifications, "Pop-up Blocked Banner", "Notifications"),
                      ("clean links", .privacy, "Clean Tracking Links", "Site Protections"),
                      ("adult", .unrecordedSites, "Automatically Exclude Adult Sites", "Unrecorded Sites"),
                      ("lock history", .historyData, "Lock History", "History & Website Data"),
                      ("private", .privateBrowsing, "Lock Private Tabs", "Private Browsing"),
                      ("start page sections", .startPage, "Start Page", "Start Page"),
                      ("small header", .startPage, "Small Header", "Start Page"),
                      ("snow", .browserTheme, "Snowfall", "Browser Theme"),
                      ("holidays", .browserTheme, "Automatic Holiday Themes", "Browser Theme"),
                      ("always open private", .privateBrowsing, "Always Open Private Tabs", "Private Browsing"),
                      ("favorites in private", .privateBrowsing, "Show Favorites in Private Search", "Private Browsing"),
                      ("haptics", .haptics, "Haptic Strength", "Haptics"),
                      ("vibration", .haptics, "Haptic Strength", "Haptics"),
                      ("toolbar", .toolbars, "Toolbar Buttons", "Toolbars & Menus"),
                      ("overflow", .toolbars, "More Toolbar Buttons", "Toolbars & Menus"),
                      ("put back", .toolbars, "Contextual Buttons", "Toolbars & Menus"),
                      ("features", .tabs, "Tab Previews", "Tabs"),
                      ("duckduckgo", .searchEngine, "Search Engine", "Search Engine"),
                      ("exclamation mark", .search, "Show ! Button", "Search & Address Bar"),
                      ("edit website", .savedWebsites, "Saved Website Settings", "Saved Website Settings"),
                      ("installed fonts", .reading, "Reader Appearance", "Reading & Translation"),
                      ("share stats", .about, "Xenon Pass", "About"),
                      ("enhanced", .reading, "Listen to Page Voices", "Reading & Translation"),
                      ("translate", .reading, "Translate Pages Into", "Reading & Translation")])
    func settingsSearchFindsTheControlByItsNameOrWhatItDoes(query: String, page: SettingsPage, control: String,
                                                           title: String) {
        #expect(page.title == title)
        let found = SettingsPage.search(query, christmasWeek: true)
        #expect(found.contains(SettingsPage.Match(page: page, control: control)))
        // A control named by the query comes before one found through its page or the words it is known by.
        if let named = found.firstIndex(where: { $0.control.lowercased().contains(query) }),
           let related = found.firstIndex(where: { !$0.control.lowercased().contains(query) }) {
            #expect(named < related)
        }
    }

    @Test func bangShortcutsAreUnderSearchAndAddressBar() {
        let match = SettingsPage.search("bangs").first
        #expect(match?.control == "Bangs")
        #expect(match?.page.location == "Search & Address Bar › Bangs")
    }

    @Test func settingsSearchOffersAccountSetupOnlyWithSync() {
        let results = SettingsPage.search("Set Up Xenon Sync", christmasWeek: false)
        #if XENON_FEATURE_SYNC
        #expect(results.contains(.init(page: .sync, control: "Set Up Xenon Sync")))
        #else
        #expect(results.isEmpty)
        #endif
    }

    /// A search result is identified by its page and control name, so a name listed twice breaks the list.
    @Test(arguments: SettingsPage.allCases)
    func aSettingsPageListsEachControlOnce(page: SettingsPage) {
        let entries = SettingsPage.groups.flatMap(\.entries)
        let routes = entries.filter { $0.page == page }
        #expect(routes.count == 1, "Every page must have exactly one home")
        var ancestors: Set<SettingsPage> = [page]
        var parent = routes.first?.parent
        while let next = parent {
            guard ancestors.insert(next).inserted else {
                Issue.record("Cycle in the path to \(page)")
                return
            }
            parent = entries.first { $0.page == next }?.parent
        }
        let names = page.controls.map(\.title)
        #expect(Set(names).count == names.count, "\(page.title) lists a control twice: \(names)")
    }

    @Test func seasonalControlsDisappearFromThemeAndKeywordSearchAfterChristmas() {
        let yearRound = SettingsPage.search("Browser Theme", christmasWeek: false)
        #expect(yearRound == [SettingsPage.Match(page: .browserTheme, control: "Browser Theme")])
        #expect(SettingsPage.search("sleigh", christmasWeek: false).isEmpty)
        #expect(SettingsPage.search("sleigh", christmasWeek: true).first?.control == "Snowfall")
    }

    @Test func aboutSearchOnlyOffersReplayWhenTheReleaseHasHighlights() {
        let replay = SettingsPage.Match(page: .about, control: "What’s New")
        #expect(SettingsPage.search("highlights", hasHighlights: true).contains(replay))
        let results = SettingsPage.search("about", hasHighlights: false)
        #expect(!results.contains(replay))
        #expect(results.contains(SettingsPage.Match(page: .about, control: "Release Notes")))
    }

    /// Send Feedback lives on Feedback on every build. Following, and its alerts on the Notifications sub page,
    /// need report following.
    @Test func feedbackSearchOffersSendFeedbackWithoutFollowing() {
        let send = SettingsPage.Match(page: .feedback, control: "Send Feedback")
        #expect(SettingsPage.search("send feedback", following: false) == [send])
        let troubleshooting = SettingsPage.search("troubleshooting", following: false).first
        #expect(troubleshooting?.page.location == "Feedback › Troubleshooting")
        #expect(SettingsPage.search("feedback", following: false).map(\.control) == ["Send Feedback", "Troubleshooting"])
        #expect(SettingsPage.search("work started", following: false).isEmpty)
        let started = SettingsPage.Match(page: .reportNotifications, control: "Work Started")
        #expect(SettingsPage.search("work started", following: true) == [started])
        #expect(SettingsPage.search("fix available", following: true)
                == [SettingsPage.Match(page: .reportNotifications, control: "Fix Available")])
        #expect(SettingsPage.search("always follow", following: true)
                == [SettingsPage.Match(page: .feedback, control: "Always Follow Reports")])
        #expect(!SettingsPage.search("send feedback", following: true).contains { $0.page == .about })
        #if XENON_FEATURE_REPORT_SYNC
        #expect(SettingsPage.search("restore reports", following: true)
                == [SettingsPage.Match(page: .feedback, control: "Sync Feedback with iCloud")])
        #endif
    }

    @Test func settingsSearchIgnoresEmptyInputAndWordOrder() {
        #expect(SettingsPage.search("  ").isEmpty)
        #expect(SettingsPage.search("pop-up blocked banner").map(\.page) == [.notifications])
        #expect(SettingsPage.search("tab groups").first?.page.location == "Tabs › Tab Groups")
        #expect(SettingsPage.search("hide status bar", canHideStatusBar: false).isEmpty)
        #expect(SettingsPage.search("default browser").isEmpty)
        #expect(SettingsPage.search("default browser", defaultBrowser: true).first?.page == .defaultBrowser)
        #expect(SettingsPage.search("unfolded", folds: true).first?.control == "Desktop Websites When Unfolded")
        #expect(SettingsPage.search("desktop websites", folds: false).first?.control == "Desktop Websites When Wide")
        #expect(SettingsPage.search("dark pages").map(\.page) == [.websiteSettings, .privateBrowsing])
        #expect(SettingsPage.search("Zoom page").contains(SettingsPage.Match(page: .websiteSettings, control: "Page Zoom")))
    }

    /// The iPad Air window that opened Toolbars on Folded while it used the wide layout's settings.
    @Test func toolbarsNameTheLayoutTheWindowUses() {
        let iPadAir = CGSize(width: 820, height: 1180), phone = CGSize(width: 393, height: 852)
        #expect(ToolbarLayout(window: iPadAir) == .wide)
        #expect(ToolbarLayout(window: phone) == .compact)
        #expect(ToolbarLayout(window: phone).title(folds: false) == "Compact")
        #expect(ToolbarLayout(window: iPadAir).title(folds: false) == "Wide")
        #expect(ToolbarLayout(window: iPadAir).title(folds: true) == "Unfolded")
        let cover = CGSize(width: 466, height: 678)
        #expect(ToolbarLayout(window: cover).title(folds: true) == "Folded")
        #expect(ToolbarLayout.compact.sample(folds: true) == cover)
        for layout in ToolbarLayout.allCases {
            for folds in [true, false] { #expect(ToolbarLayout(window: layout.sample(folds: folds)) == layout) }
        }
    }

    @Test func aPreviewShowsWhichChosenButtonsTheRoomLeavesOut() {
        let fit = ToolbarButton.fitting("backForward,handle,share,tabs,find,reload", room: 4)
        #expect(fit.shown == [.backForward, .handle, .share, .tabs])
        #expect(fit.left == [.find, .reload])

        let custom = "tabs,handle,search,feedback,share"
        let beta = ToolbarButton.fitting(custom, room: 2, testFlight: true)
        #expect(beta.shown == [.tabs, .handle, .feedback])
        #expect(beta.left == [.search, .share])
        #expect(ToolbarButton.fitting(custom, room: 3, bar: true, testFlight: true).shown == [.tabs, .handle, .search, .share])
        #expect(ToolbarButton.fitting(custom, room: 3).shown == [.tabs, .handle, .search, .feedback])
        #expect(ToolbarButton.fitting("", room: 1, testFlight: true).shown == [.feedback])
        #expect(ToolbarButton.fitting("", room: 0, testFlight: true).shown.isEmpty)
    }

    @Test func feedbackCanMoveBetweenTheToolbarAndMoreOutsideTestFlight() {
        let initial = ToolbarButton.Order(ToolbarButton.standard)
        let added = initial.replacingToolbar(ToolbarButton.insert(.feedback, at: 0, into: initial.pinned))
        #expect(added.pinned == [.feedback, .backForward, .handle, .share, .tabs])
        let moved = added.replacingToolbar(ToolbarButton.move([.feedback], to: 4, in: added.pinned))
        #expect(moved.pinned == [.backForward, .handle, .share, .tabs, .feedback])
        let short = ToolbarButton.layout(moved.pinnedValue, room: 4, bar: false, testFlight: false, overflow: "")
        #expect(short.left == [.tabs, .feedback])
        let kept = moved.keeping(.feedback, inMore: true)
        #expect(kept.pinned == initial.pinned)
        #expect(kept.more == [.feedback])
        #expect(kept.keeping(.feedback, inMore: false) == initial)
    }

    @Test func switchingBuildsReservesFeedbackWithoutLosingRegularButtons() {
        let full = "feedback,tabs,share,search,find,reader,history,backForward,handle"
        let order = ToolbarButton.Order(full, overflow: "feedback", testFlight: true)
        let beta = ToolbarButton.layout(order.pinnedValue, room: 9, bar: false, testFlight: true, overflow: order.moreValue)
        #expect(beta.shown == [.tabs, .share, .search, .find, .reader, .history, .backForward, .handle, .feedback])
        #expect(!beta.hasMenu)
        let store = ToolbarButton.layout(full, room: 8, bar: false, testFlight: false, overflow: "feedback")
        #expect(store.shown == [.feedback, .tabs, .share, .search, .find, .reader, .history, .handle])
        #expect(store.left == [.backForward])
    }

    @Test func editingInTestFlightPreservesTheOptionalShortcutAcrossBuilds() {
        let standard = ToolbarButton.Order(ToolbarButton.standard)
        let edited = ToolbarButton.Order(standard.toolbarValue, testFlight: true)
            .replacingToolbar("tabs,handle,share").saving(over: standard)
        let store = ToolbarButton.layout(edited.toolbarValue, room: 9, bar: false, testFlight: false, overflow: edited.moreValue)
        #expect(store.shown == [.tabs, .handle, .share])
        #expect(!store.hasMenu)

        let saved = ToolbarButton.Order("tabs,feedback,handle,share")
        let beta = ToolbarButton.Order(saved.toolbarValue, testFlight: true)
        #expect(!beta.canPin(.feedback))
        #expect(beta.keeping(.feedback, inMore: true) == beta)
        let reordered = beta.replacingToolbar("share,handle,tabs").saving(over: saved)
        #expect(reordered.pinned == [.share, .feedback, .handle, .tabs])

        let moved = beta.replacingToolbar("feedback,tabs,handle,share")
        #expect(moved.pinned == [.feedback, .tabs, .handle, .share])
        #expect(moved.saving(over: saved) == saved)
        let loaded = ToolbarButton.Order(saved.toolbarValue, testFlight: true, feedbackIndex: moved.feedbackIndex)
        let short = ToolbarButton.layout(loaded.pinnedValue, room: 2, bar: false, testFlight: true, overflow: "")
        #expect(short.shown == [.feedback, .handle])
        #expect(short.left == [.tabs, .share])
        let seven = moved.replacingToolbar("feedback,tabs,share,search,find,reader,history,handle,settings")
        #expect(seven.used == 7)
        let last = ToolbarButton.insert(.reload, at: 1, into: seven.pinned, canInsert: seven.canPin)
        #expect(seven.replacingToolbar(last).pinned == [.feedback, .reload, .tabs, .share, .search, .find, .reader, .history, .handle, .settings])
        let full = beta.replacingToolbar("tabs,share,search,find,reader,history,backForward,handle,feedback")
        #expect(full.pinned.suffix(3) == [.backForward, .handle, .feedback])
        let restored = full.saving(over: saved)
        #expect(restored.more == [.backForward, .feedback])
        let reopened = ToolbarButton.Order(restored.toolbarValue, overflow: restored.moreValue, testFlight: true)
        #expect(reopened == full)
        #expect(reopened.saving(over: restored) == restored)
    }

    @Test func theFirstPermanentShortcutMovesOnlyTheLastActionToMore() {
        let full = ToolbarButton.Order("tabs,share,search,find,reader,history,backForward,handle")
        let order = full.keeping(.settings, inMore: true)
        #expect(order.pinned == [.tabs, .share, .search, .find, .reader, .history, .handle])
        #expect(order.more == [.backForward, .settings])
        #expect(order.canPin(.bookmarks))
        #expect(!order.canPin(.backForward))
        let reopened = ToolbarButton.Order(order.toolbarValue, overflow: order.moreValue)
        #expect(reopened == order)
        #expect(ToolbarButton.Order(full.toolbarValue, overflow: "settings") == order)
        #expect(reopened.keeping(.settings, inMore: false) == full)

        let twoExtras = reopened.keeping(.downloads, inMore: true)
        let oneExtra = twoExtras.keeping(.settings, inMore: false)
        #expect(oneExtra.more == [.backForward, .downloads])
        #expect(oneExtra.keeping(.downloads, inMore: false) == full)
        let reordered = reopened.replacingMore("settings,backForward")
        #expect(reordered.more == [.settings, .backForward])
        #expect(reordered.replacingMore("backForward") == full)
        let changed = reopened.replacingToolbar("share,tabs,search,find,reader,history,handle")
        #expect(changed.replacingMore("backForward").pinned == [.share, .tabs, .search, .find, .reader, .history, .backForward, .handle])
        let removed = reopened.keeping(.backForward, inMore: false)
        #expect(!removed.keeping(.settings, inMore: false).pinned.contains(.backForward))

        // Moving an already pinned action frees a slot, so the pair stays on the rail.
        let moved = full.keeping(.share, inMore: true)
        #expect(moved.more == [.share])
        #expect(moved.pinned.contains(.backForward))
        #expect(!moved.canPin(.bookmarks))
        #expect(!moved.keeping(.share, inMore: false).pinned.contains(.share))
    }

    @Test func aShortSideToolbarKeepsEveryActionReachableOnce() {
        let saved = "backForward,handle,share,tabs,history"
        let more = "tabs,reader,feedback,handle,find,reader"
        for room in 1...10 {
            let layout = ToolbarButton.layout(saved, room: room, bar: false, testFlight: true,
                                              overflow: more, contextual: [.pauseResume, .stopListening])
            #expect(layout.slots(forward: true) <= room)
            #expect(layout.hasMenu && layout.shown.contains(.handle))
            #expect(layout.inline.count == min(2, max(0, room - 2)))
            #expect(layout.left.suffix(2) == [.reader, .find])
            let actions = layout.shown + layout.left
            #expect(actions.count == Set(actions).count)
            #expect(Set(actions) == Set(ToolbarButton.named(saved) + [.feedback, .reader, .find]))
        }
        let bar = ToolbarButton.layout(saved, room: 4, bar: true, testFlight: true, overflow: more, contextual: [.pauseResume, .stopListening])
        #expect(bar.shown == [.backForward, .handle, .share, .tabs])
        #expect(!bar.hasMenu && bar.inline.isEmpty)
    }

    @Test func contextualButtonsRespectIndependentChoicesAndShareOverflow() {
        let hidden = ContextualButton.stopListening.settingVisibility(false, hidden: "readerAppearance")
        #expect(ContextualButton.stopListening.settingVisibility(true, hidden: hidden) == "readerAppearance")
        let actions = ContextualButton.active(reader: true, listening: true, aside: true, hidden: hidden)
        #expect(actions == [.pauseResume, .putBack, .hideReader])
        #expect(ContextualButton.active(reader: false, listening: false, aside: true, hidden: "putBack").isEmpty)
        let short = ToolbarButton.layout("handle,reader,tabs", room: 2, bar: false, testFlight: false,
                                         overflow: "reader,history,moveAside", contextual: actions)
        #expect(short.shown == [.handle])
        #expect(short.inline == [.pauseResume])
        #expect(short.inMore == [.putBack, .hideReader])
        #expect(short.left == [.tabs, .history])
        let pinned = "handle,reader,tabs,moveAside"
        let aside = ToolbarButton.layout(pinned, room: 5, bar: false, testFlight: false,
                                         overflow: "", contextual: [.putBack])
        #expect(aside.shown == [.handle, .reader, .tabs])
        #expect(aside.inline == [.putBack])
        let idle = ToolbarButton.layout(pinned, room: 5, bar: false, testFlight: false,
                                        overflow: "reader,history")
        #expect(idle.shown == [.handle, .reader, .tabs, .moveAside])
        #expect(idle.left == [.history])
    }

    @Test func showOriginalFollowsPutBackAndTakesTheTranslateSlot() {
        let actions = ContextualButton.active(reader: true, listening: true, aside: true, translated: true,
                                              hidden: "readerAppearance")
        #expect(actions == [.pauseResume, .stopListening, .putBack, .showOriginal, .hideReader])
        #expect(ContextualButton.active(reader: false, listening: false, translated: true, hidden: "showOriginal").isEmpty)
        // A pinned Translate gives its slot to Show Original instead of appearing twice.
        let saved = "handle,translate,tabs"
        let wide = ToolbarButton.layout(saved, room: 6, bar: false, testFlight: false, overflow: "",
                                        contextual: [.showOriginal])
        #expect(wide.shown == [.handle, .tabs])
        #expect(wide.inline == [.showOriginal])
        // A short rail sends it to More with the other contextual buttons, and More drops its Translate too.
        let short = ToolbarButton.layout(saved, room: 3, bar: false, testFlight: false,
                                         overflow: "translate,history", contextual: actions)
        #expect(short.shown == [.handle])
        #expect(short.inline == [.pauseResume, .stopListening])
        #expect(short.inMore == [.putBack, .showOriginal, .hideReader])
        #expect(short.left == [.tabs, .history])
    }

    @Test func eachBrowserCommandHasItsOwnShortcut() {
        let shortcuts = BrowserCommand.allCases.map { "\($0.shortcut.key)\($0.shortcut.shift)" }
        #expect(Set(shortcuts).count == BrowserCommand.allCases.count)
        #expect(BrowserCommand.focusAddress.shortcut == ("l", false))
        #expect(BrowserCommand.stop.shortcut == (".", false))
        #expect(BrowserCommand.reopenClosedTab.shortcut == ("t", true))
    }

    @Test func nextAndPreviousTabGoRoundTheGroup() {
        #expect(BrowserCommand.adjacent(to: 2, of: 3, forward: true) == 0)
        #expect(BrowserCommand.adjacent(to: 0, of: 3, forward: false) == 2)
        #expect(BrowserCommand.adjacent(to: 1, of: 3, forward: true) == 2)
        #expect(BrowserCommand.adjacent(to: 0, of: 1, forward: true) == nil)
    }

    @Test func accessibilityTextTakesAColumnFromCardGrids() {
        #expect(BrowserLayout.cardColumns(2, accessibilityText: false) == 2)
        #expect(BrowserLayout.cardColumns(2, accessibilityText: true) == 1)
        #expect(BrowserLayout.cardColumns(3, accessibilityText: true) == 2)
        #expect(BrowserLayout.cardColumns(1, accessibilityText: true) == 1)
    }
}

extension BrowserMenusTests {
    @Test func statsSyncSearch() {
        #if XENON_FEATURE_STATS_SYNC
        #expect(SettingsPage.search("sync stats").contains(.init(page: .historyData, control: "Sync Stats with iCloud")))
        #expect(SettingsPage.search("local browsing stats").contains(.init(page: .historyData, control: "Browsing Stats")))
        #expect(SettingsPage.search("profile link").isEmpty)
        // The code field is in the linking dialog until a profile is linked.
        let link = SettingsPage.Control.linkThisProfile
        #expect(SettingsPage.search("profile link code", profileLinkControl: link) ==
                [.init(page: .historyData, control: "Link This Profile")])
        #else
        #expect(SettingsPage.search("sync stats").isEmpty)
        #expect(SettingsPage.search("local browsing stats").contains(.init(page: .historyData, control: "Local Browsing Stats")))
        #endif
    }
}
