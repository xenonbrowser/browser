import Foundation

/// What the page menu can offer. Settings always shows; the rest can be turned off. The stored setting is the
/// hidden items' names, so a name never changes.
public enum PageMenuItem: String, CaseIterable, Identifiable, Sendable {
    case reader, listen, printPage, exportPDF, fullPageScreenshot, markup, share, favorite, bookmark, readingList, bookmarks, find, zoom, translate, kagiTranslate,
         kagiSummary, darkPage,
         contentBlockers, connection, shields, report, tabActions, desktopSite, hideToolbar, favorites, history,
         readingListOpen, downloads, moveAside

    public static let key = "xenon.menu.hidden"

    public var id: Self { self }

    public static func hidden(_ raw: String) -> Set<PageMenuItem> {
        Set(raw.split(separator: ",").compactMap { PageMenuItem(rawValue: String($0)) })
    }

    public static func store(hidden: Set<PageMenuItem>) -> String {
        hidden.map(\.rawValue).sorted().joined(separator: ",")
    }

    /// A part of the menu: the items it shows at the top level, and under them one submenu for the rest.
    public struct Section: Hashable, Sendable {
        public let title: String
        /// The submenu's title and symbol; nil where the section has no submenu.
        public let moreTitle: String?
        public var moreSymbol: String { moreTitle == "Library" ? "books.vertical" : "ellipsis.circle" }
        public let items: [PageMenuItem]
        public let more: [PageMenuItem]
        /// Whether the section's items stand side by side in one row, with Settings beside them.
        public var inOneRow = false

        /// The items of the section a person has left on, at the top level and in its submenu.
        public func shown(hiding hidden: Set<PageMenuItem>) -> (items: [PageMenuItem], more: [PageMenuItem]) {
            (items.filter { !hidden.contains($0) }, more.filter { !hidden.contains($0) })
        }
    }

    /// What can be done with the page. Connection's Page Tools offers the same items.
    public static let pageTools = Section(
        title: "Page Tools", moreTitle: "More Page Tools", items: [.reader, .find, .zoom, .translate, .share],
        more: [.darkPage, .desktopSite, .contentBlockers, .connection, .shields, .kagiTranslate,
               .kagiSummary, .listen, .printPage, .exportPDF, .fullPageScreenshot, .markup, .report])

    /// The menu's sections, top to bottom: everyday page tools, the library, tabs, then the browser's own
    /// utilities with Settings last. The less frequent items of a section wait in its submenu, so the top level
    /// fits a phone's screen without scrolling.
    public static let sections: [Section] = [
        pageTools,
        Section(title: "Library", moreTitle: "Library", items: [.bookmark],
                more: [.favorite, .readingList, .bookmarks, .favorites, .history, .readingListOpen, .downloads]),
        Section(title: "Tabs", moreTitle: nil, items: [.tabActions], more: []),
        Section(title: "Browser", moreTitle: nil, items: [.moveAside, .hideToolbar], more: [], inOneRow: true)
    ]
}

/// A notification's delivery choice is independent of the operation it describes.
public enum NoticeKind: String, CaseIterable, Identifiable, Sendable {
    case undoClose, popUps, addressRefused, loadCutShort, reader, appLinkFailure, unexpectedClose
    case bookmarkSaved, bookmarkRemoved, favoriteAdded, favoriteRemoved, readingAdded, readingRemoved, changesSaved, visitRemoved
    case translating, translated, translationFailed
    case downloading, downloadComplete, downloadFailed, systemDownload

    public var id: Self { self }
    public var key: String { self == .popUps ? "xenon.website.popUpBanners" : "xenon.notifications." + rawValue }
    public var durationKey: String { key + ".seconds" }
    public static let durationKey = "xenon.notifications.seconds"
    public static let defaultSeconds = 5
    public static let durations = [3, 5, 8, 10, 15, 30]
    public static let durationTitle = "Banner Duration"

    public var title: String {
        switch self {
        case .undoClose: "Undo Close"
        case .popUps: SettingsPage.Control.popUpBanner
        case .addressRefused: "Address Not Opened"
        case .loadCutShort: "Page Didn’t Finish Loading"
        case .reader: "Reader Unavailable"
        case .appLinkFailure: "App Link Failed"
        case .unexpectedClose: "Unexpected Close"
        case .bookmarkSaved: "Bookmark saved"
        case .bookmarkRemoved: "Bookmark removed"
        case .favoriteAdded: "Added to Favorites"
        case .favoriteRemoved: "Favorite removed"
        case .readingAdded: "Added to Reading List"
        case .readingRemoved: "Removed from Reading List"
        case .changesSaved: "Changes saved"
        case .visitRemoved: "Visit removed"
        case .translating: "Translating Page"
        case .translated: "Page Translated"
        case .translationFailed: "Translation Failed"
        case .downloading: "Download Progress"
        case .downloadComplete: "Download Complete"
        case .downloadFailed: "Download Failed"
        case .systemDownload: "Download Complete on iOS"
        }
    }

    /// Zero inherits the common duration. A negative value keeps the notice until its event ends.
    public var initialDuration: Int {
        switch self {
        case .undoClose, .popUps, .downloadComplete, .appLinkFailure, .bookmarkSaved, .bookmarkRemoved,
             .favoriteAdded, .favoriteRemoved, .readingAdded, .readingRemoved, .changesSaved, .visitRemoved: 0
        default: -1
        }
    }

    // Older installations could only grant system alerts through Downloads.
    // A first grant for reports must not silently opt downloads in too.
    public static let reportAlertsFirstKey = "xenon.feedback.requestedAlertsFirst"
    public static let reportAlertsKey = "xenon.feedback.reportAlerts"

    public func enabled(in defaults: UserDefaults, device: UserDefaults = .standard) -> Bool {
        if let choice = defaults.object(forKey: key) as? Bool { return choice }
        return self != .systemDownload || !device.bool(forKey: Self.reportAlertsFirstKey)
    }
}

/// A page of Settings, and the controls on it, as Settings lists them and as its search finds them.
public enum SettingsPage: String, CaseIterable, Identifiable, Sendable {
    // Search uses declaration order for equally named controls. Offer general site choices before private overrides.
    #if XENON_FEATURE_SYNC
    case sync
    #endif
    case profiles, search, privacy, websiteSettings, privateBrowsing, bookmarks, readingList, history, downloads, tabGroups, importExport,
         browserTheme, appIcon, startPage, toolbars, haptics, notifications, openLinks, features, feedback,
         reportNotifications, support, about

    public var id: Self { self }

    public var title: String {
        switch self {
        #if XENON_FEATURE_SYNC
        case .sync: "Xenon Sync"
        #endif
        case .search: "Search"
        case .privacy: "Privacy & Security"
        case .profiles: "Profiles"
        case .privateBrowsing: "Private Browsing"
        case .bookmarks: "Bookmarks"
        case .readingList: "Reading List"
        case .history: "History"
        case .downloads: "Downloads"
        case .tabGroups: "Tab Groups"
        case .importExport: "Import & Export"
        case .browserTheme: "Browser Theme"
        case .appIcon: "App Icon"
        case .startPage: "Start Page"
        case .toolbars: "Toolbars"
        case .haptics: "Haptics"
        case .notifications: "Notifications"
        case .websiteSettings: "Website Settings"
        case .openLinks: "Open Links in Apps"
        case .features: "Features"
        case .support: "Support Xenon"
        case .feedback: "Feedback"
        case .reportNotifications: "Notifications"
        case .about: "About"
        }
    }

    public var symbol: String {
        switch self {
        #if XENON_FEATURE_SYNC
        case .sync: "arrow.triangle.2.circlepath"
        #endif
        case .search: "magnifyingglass"
        case .privacy: "hand.raised"
        case .profiles: "person.2"
        case .privateBrowsing: "hand.raised.fill"
        case .bookmarks: "book"
        case .readingList: "eyeglasses"
        case .history: "clock"
        case .downloads: "arrow.down.circle"
        case .tabGroups: "square.on.square"
        case .importExport: "arrow.up.arrow.down"
        case .browserTheme: "paintpalette"
        case .appIcon: "app"
        case .startPage: "house"
        case .toolbars: "dock.rectangle"
        case .haptics: "waveform"
        case .notifications: "bell"
        case .websiteSettings: "globe"
        case .openLinks: "arrow.up.forward.app"
        case .features: "sparkles"
        case .support: "heart"
        case .feedback: "bubble.left.and.bubble.right"
        case .reportNotifications: "bell.badge"
        case .about: "info.circle"
        }
    }

    /// The names of the controls on the pages. Settings and its search both read them here, so they always agree.
    /// A control named for its page uses the page's title.
    public enum Control {
        #if XENON_FEATURE_SYNC
        public static let setUpSync = "Set Up Xenon Sync"
        public static let haveAccount = "I Already Have an Account"
        public static let useYourOwnServer = "Use Your Own Server"
        public static let devices = "Devices"
        public static let recoveryKit = "Recovery Kit"
        public static let signInAndData = "Sign-In & Data"
        public static let exportAccountData = "Export Account Data"
        public static let eraseAccountData = "Erase Account Data"
        public static let deleteAccount = "Delete Account"
        public static let disconnect = "Disconnect"
        #endif
        public static let searchEngine = "Search Engine"
        public static let searchSuggestions = "Search Suggestions"
        public static let pastSearches = "Past Searches"
        public static let openTabs = "Open Tabs"
        public static let fillInAddresses = "Fill In Addresses"
        public static let showStartPageWhenTapped = "Show Start Page When Tapped"
        public static let standardKeyboard = "Standard Keyboard"
        public static let addressSignIn = "Allow Sign-In Details in Addresses"
        public static let blockAdsAndTrackers = "Block Ads and Trackers"
        public static let cleanTrackingLinks = "Clean Tracking Links"
        public static let globalPrivacyControl = "Global Privacy Control"
        public static let answerCookiePopups = "Answer Cookie Popups"
        public static let filterLists = "Filter Lists"
        public static let unrecordedSites = "Unrecorded Sites"
        public static let excludeAdultSites = "Automatically Exclude Adult Sites"
        public static let lockHistory = "Lock History"
        public static let browsingTotals = "Local Browsing Stats"
        public static let websiteData = "Website Data"
        public static let clearHistoryAndWebsiteData = "Clear History and Website Data"
        public static let privateTheme = "Private Theme"
        public static let alwaysOpenPrivateTabs = "Always Open Private Tabs"
        public static let showFavoritesInPrivateSearch = "Show Favorites in Private Search"
        public static let darkPages = "Dark Pages"
        public static let privateDarkPages = "Dark Pages in Private Tabs"
        public static let lockPrivateTabs = "Lock Private Tabs"
        public static let importBookmarks = "Import Bookmarks"
        public static let exportBookmarks = "Export Bookmarks"
        public static let automaticHolidayThemes = "Automatic Holiday Themes"
        public static let christmas = "Christmas"
        public static let snowfall = "Snowfall"
        public static let background = "Background"
        public static let artwork = "Artwork"
        public static let smallHeader = "Small Header"
        public static let toolbarButtons = "Toolbar Buttons"
        public static let moreToolbarButtons = "More Toolbar Buttons"
        public static let contextualButtons = "Contextual Buttons"
        public static let toolbarPosition = "Toolbar Position"
        public static let pageMenu = "Page Menu"
        public static let address = "Address"
        public static let hideToolbars = "Hide Toolbars"
        public static let hiddenToolbars = "Hidden Toolbars"
        public static let edgeTabWidth = "Edge Tab Width"
        public static let edgeTabHeight = "Edge Tab Height"
        public static let moveButtonsClearOfCamera = "Move Buttons Clear of Camera"
        public static let showTabsOpens = "Show Tabs Opens"
        public static let tabLayout = "Tab Layout"
        public static let hapticStrength = "Haptic Strength"
        public static let tryHaptics = "Try Haptics"
        public static let pageZoom = "Page Zoom"
        public static let scrollBounce = "Scroll Bounce"
        public static let popUpBanner = "Pop-up Blocked Banner"
        public static let websites = "Websites"
        public static let linkPreviews = "Link Previews"
        public static let tabPreviews = "Tab Previews"
        public static let openStartPageAfter = "Open Start Page After"
        public static let translatePagesInto = "Translate Pages Into"
        public static let listenVoices = "Listen to Page Voices"
        public static let sendFeedback = "Send Feedback"
        public static let myReports = "My Reports"
        public static let alwaysFollowReports = "Always Follow Reports"
        public static let reportNotifications = "Report Notifications"
        public static let whatsNew = "What’s New"
        public static let releaseNotes = "Release Notes"
        public static let replayWalkthrough = "Replay Walkthrough"
        public static let license = "License"
        public static let acknowledgements = "Acknowledgements"
    }

    /// Where a search result says the control is. A sub page names the page that leads to it.
    public var location: String {
        self == .reportNotifications ? SettingsPage.feedback.title + " › " + title : title
    }

    /// The controls the page holds, by the names they show, and words people search for them by.
    public var controls: [(title: String, terms: [String])] {
        switch self {
        case .search: [(Control.searchEngine, SearchEngine.builtIn.map(\.displayName) + ["custom", "add"]), (Control.searchSuggestions, []),
                       (Control.pastSearches, ["address"]), (Control.openTabs, ["address"]),
                       (Control.fillInAddresses, ["autocomplete"]), (Control.showStartPageWhenTapped, []),
                       (Control.addressSignIn, ["credentials", "password", "user name", "HTTP authentication"]),
                       (Control.standardKeyboard, [])]
        case .privacy: [(Control.blockAdsAndTrackers, ["content blockers", "shields"]),
                        (Control.cleanTrackingLinks, ["utm", "tracking parameters"]),
                        (Control.globalPrivacyControl, []), (Control.answerCookiePopups, ["cookies"]),
                        (Control.filterLists, ["protection", "fingerprint", "https", "scripts", "do not track"]),
                        (Control.unrecordedSites, ["don’t record", "history", "recently closed", "adult"]),
                        (Control.excludeAdultSites, ["adult", "nsfw", "unrecorded", "history"]),
                        (Control.lockHistory, ["history", "face id", "touch id", "passcode"]),
                        (Control.browsingTotals, ["history", "statistics", "usage", "totals"]),
                        (Control.websiteData, ["cookies", "storage"]), (Control.clearHistoryAndWebsiteData, [])]
        #if XENON_FEATURE_SYNC
        case .sync: [(Control.setUpSync, ["create account", "sign up", "bookmarks", "encryption"]),
                     (Control.haveAccount, ["log in", "sign in", "passkey", "apple", "google", "github", "email"]),
                     (Control.useYourOwnServer, ["self-hosted"]), (Control.devices, ["account", "approve", "pair", "qr code"]),
                     (Control.recoveryKit, ["account", "backup"]), (Control.signInAndData, ["account", "passkey", "email", "sign-in methods"]),
                     (Control.exportAccountData, ["download"]), (Control.eraseAccountData, ["reset"]), (Control.deleteAccount, ["close"]),
                     (Control.disconnect, ["account", "sign out"])]
        #endif
        case .profiles: [(title, ["account", "switch", "lock", "add profile"])]
        case .privateBrowsing: [(Control.privateTheme, ["appearance", "private colors"]),
                                (Control.alwaysOpenPrivateTabs, ["private", "links", "widgets", "bookmarks"]),
                                (Control.showFavoritesInPrivateSearch, ["private", "favorites", "start page", "search"]),
                                (Control.blockAdsAndTrackers, ["private"]), (Control.privateDarkPages, ["private"]),
                                (Control.lockPrivateTabs, ["private", "face id", "touch id", "passcode"])]
        case .bookmarks: [(title, ["folders"])]
        case .readingList: [(title, ["offline", "read later"])]
        case .history: [(title, ["clear"])]
        case .downloads: [(title, ["files"])]
        case .tabGroups: [(title, ["rename", "reorder"])]
        case .importExport: [(Control.importBookmarks, []), (Control.exportBookmarks, [])]
        case .browserTheme: [(title, ["appearance", "colors", "colours"])]
        case .appIcon: [(title, [])]
        case .startPage: [(title, ["sections", "favorites", "recently closed"]), (Control.background, ["wallpaper"]),
                          (Control.artwork, ["glow"]), (Control.smallHeader, ["compact"])]
        case .toolbars: [(Control.toolbarButtons, ["pill", "toolbar"]), (Control.moreToolbarButtons, ["overflow"]),
                         (Control.contextualButtons, ["show contextual buttons", "temporary", "smart", "listen", "playback",
                                                        "pause", "stop", "reader appearance", "hide reader", "move aside", "put back",
                                                        "translate", "show original"]),
                         (Control.toolbarPosition, ["toolbar", "left", "right"]),
                         (Control.pageMenu, ["toolbar"]), (Control.address, ["toolbar", "top", "bottom", "status bar", "clock", "battery"]),
                         (Control.hideToolbars, ["toolbar", "scrolling"]), (Control.hiddenToolbars, ["edge tab", "address pill"]),
                         (Control.edgeTabWidth, ["toolbar"]), (Control.edgeTabHeight, ["toolbar"]),
                         (Control.moveButtonsClearOfCamera, ["toolbar"]),
                         (Control.showTabsOpens, ["toolbar"]), (Control.tabLayout, ["stack", "tiles", "overview"])]
        case .haptics: [(Control.hapticStrength, ["vibration"]), (Control.tryHaptics, [])]
        case .notifications: [(NoticeKind.durationTitle, ["timeout", "seconds", "alerts"])]
            + NoticeKind.allCases.map { ($0.title, $0 == .popUps ? ["popups", "pop ups"] : []) }
        case .websiteSettings: [(Control.darkPages, []), (Control.pageZoom, ["zoom", "text size"]), (Control.scrollBounce, []),
                                (Control.popUpBanner, ["popups", "pop ups", "blocked pop-ups", "notifications"]),
                                (Control.websites, ["site"])]
        case .openLinks: [(title, ["app links"])]
        case .features: [(Control.linkPreviews, []), (Control.tabPreviews, []), (Control.openStartPageAfter, []),
                         (Control.translatePagesInto, ["translate", "language"]),
                         (Control.listenVoices, ["speech", "reader", "premium", "enhanced", "download", "reading voice", "siri"])]
        case .support: [(title, ["supporter", "tip", "subscription", "restore purchases"])]
        case .feedback: [(Control.sendFeedback, ["report a problem", "bug", "idea"]), (Control.myReports, ["status"]),
                         (Control.alwaysFollowReports, [])]
        case .reportNotifications: [(Control.reportNotifications, ["alerts", "background push", "feedback"])] +
            ReportNotice.choices.map { ($0.title, ["report notifications", "feedback"]) }
        case .about: [(Control.whatsNew, ["highlights"]), (Control.releaseNotes, ["version", "changelog"]), (Control.replayWalkthrough, ["tour", "onboarding"]), (Control.license, []),
                      (Control.acknowledgements, ["credits", "open source", "third-party", "licenses"])]
        }
    }

    private static let holidayControls: [(title: String, terms: [String])] = [
        (Control.automaticHolidayThemes, ["seasonal", "holidays"]),
        (Control.christmas, ["december"]),
        (Control.snowfall, ["snow", "let snow settle", "move snow with device", "flakes", "accumulation",
                            "occasional sleigh rides", "santa", "reindeer"])
    ]

    /// A control found by a search, and the page it is on.
    public struct Match: Hashable, Identifiable, Sendable {
        public let page: SettingsPage
        public let control: String
        public var id: String { page.rawValue + "/" + control }

        public init(page: SettingsPage, control: String) {
            self.page = page
            self.control = control
        }
    }

    /// Direct actions and links to settings pages use the same word matching.
    public static func matcher(for query: String) -> (String) -> Bool {
        let words = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        return { text in words.allSatisfy(text.lowercased().contains) }
    }

    /// The controls `query` names, by their own name first, then by their page's name or a word they are
    /// known by. An empty query finds nothing.
    public static func search(_ query: String, hasHighlights: Bool = true, christmasWeek: Bool = false, following: Bool = false) -> [Match] {
        guard query.contains(where: { !$0.isWhitespace }) else { return [] }
        let finds = matcher(for: query)
        var named: [Match] = [], related: [Match] = []
        // Every build can send feedback. Following reports, and its alerts, need report following.
        for page in allCases where page != .reportNotifications || following {
            var controls = page.controls
            if !following && page == .feedback { controls = controls.filter { $0.title == Control.sendFeedback } }
            if christmasWeek && page == .browserTheme { controls += holidayControls }
            for control in controls {
                if !hasHighlights && page == .about && control.title == Control.whatsNew { continue }
                let match = Match(page: page, control: control.title)
                if finds(control.title) {
                    named.append(match)
                } else if finds(([page.title] + control.terms).joined(separator: " ")) {
                    related.append(match)
                }
            }
        }
        return named + related
    }
}

/// A browser action a menu and a hardware keyboard share, so both run the same code.
public enum BrowserCommand: String, CaseIterable, Identifiable, Sendable {
    case focusAddress, find, reload, reopenClosedTab, nextTab, previousTab, back, forward

    public var id: Self { self }

    public var title: String {
        switch self {
        case .focusAddress: "Open Location"
        case .find: "Find on Page"
        case .reload: "Reload Page"
        case .reopenClosedTab: "Reopen Closed Tab"
        case .nextTab: "Show Next Tab"
        case .previousTab: "Show Previous Tab"
        case .back: "Back"
        case .forward: "Forward"
        }
    }

    /// The key pressed with Command, and whether Shift goes with it.
    public var shortcut: (key: Character, shift: Bool) {
        switch self {
        case .focusAddress: ("l", false)
        case .find: ("f", false)
        case .reload: ("r", false)
        case .reopenClosedTab: ("t", true)
        case .nextTab: ("]", true)
        case .previousTab: ("[", true)
        case .back: ("[", false)
        case .forward: ("]", false)
        }
    }

    /// The tab next to `index` among `count`, going round from the last to the first and back.
    public static func adjacent(to index: Int, of count: Int, forward: Bool) -> Int? {
        guard count > 1, (0..<count).contains(index) else { return nil }
        return (index + (forward ? 1 : count - 1)) % count
    }
}

extension ContextualButton.Context {
    public var title: String {
        switch self {
        case .reader: PageMenuItem.reader.title
        case .listening: PageMenuItem.listen.title
        case .moveAside: PageMenuItem.moveAside.title
        case .translated: PageMenuItem.translate.title
        }
    }

    public var symbol: String {
        switch self {
        case .reader: PageMenuItem.reader.symbol
        case .listening: PageMenuItem.listen.symbol
        case .moveAside: PageMenuItem.moveAside.symbol
        case .translated: PageMenuItem.translate.symbol
        }
    }
}

extension ContextualButton {
    public var title: String {
        switch self {
        case .hideReader: "Hide Reader"
        case .readerAppearance: "Reader Appearance"
        case .pauseResume: "Pause and Resume"
        case .stopListening: "Stop Listening"
        case .putBack: "Put Back"
        case .showOriginal: "Show Original"
        }
    }

    public var symbol: String {
        switch self {
        case .hideReader: PageMenuItem.reader.symbol
        case .readerAppearance: "textformat.size"
        case .pauseResume: "pause"
        case .stopListening: "stop"
        case .putBack: "arrow.uturn.backward"
        case .showOriginal: PageMenuItem.translate.symbol
        }
    }
}

extension PageMenuItem {
    /// The toolbar button for the same action, whose action the menu runs.
    public var toolbarButton: ToolbarButton? { ToolbarButton.allCases.first { $0.menuItem == self } }

    public var title: String {
        switch self {
        case .reader: "Reader"
        case .listen: "Listen to Page"
        case .printPage: "Print"
        case .exportPDF: "Export PDF"
        case .fullPageScreenshot: "Full Page Screenshot"
        case .markup: "Markup"
        case .share: "Share"
        case .favorite: "Add to Favorites"
        case .bookmark: "Add Bookmark"
        case .readingList: "Add to Reading List"
        case .bookmarks: "Bookmarks"
        case .find: "Find on Page"
        case .zoom: "Page Zoom"
        case .translate: "Translate"
        case .kagiTranslate: "Translate with Kagi"
        case .kagiSummary: "Summarize with Kagi"
        case .darkPage: "Dark Page"
        case .contentBlockers: "Content Blockers"
        case .connection: "Connection"
        case .shields: "Website Settings"
        case .report: "Report a Problem with This Page"
        case .favorites: "Favorites"
        case .downloads: "Downloads"
        case .tabActions: "Tab Actions"
        case .desktopSite: "Request Desktop Website"
        case .hideToolbar: "Hide Toolbar"
        case .history: "History"
        case .readingListOpen: "Reading List"
        case .moveAside: "Move Aside"
        }
    }

    public var symbol: String {
        switch self {
        case .reader: "doc.plaintext"
        case .listen: "speaker.wave.2"
        case .printPage: "printer"
        case .exportPDF: "doc"
        case .fullPageScreenshot: "camera.viewfinder"
        case .markup: "pencil.tip"
        case .share: "square.and.arrow.up"
        case .favorite: "star"
        case .bookmark: "bookmark"
        case .readingList, .readingListOpen: "eyeglasses"
        case .bookmarks: "book"
        case .find: "doc.text.magnifyingglass"
        case .zoom: "plus.magnifyingglass"
        case .translate: "translate"
        case .kagiTranslate: "character.bubble"
        case .kagiSummary: "text.badge.checkmark"
        case .darkPage: "moon"
        case .contentBlockers: "shield.slash"
        case .connection: "lock"
        case .shields: "globe"
        case .report: "exclamationmark.bubble"
        case .favorites: "star"
        case .downloads: "arrow.down.circle"
        case .tabActions: "arrow.up.right.square"
        case .desktopSite: "desktopcomputer"
        case .hideToolbar: "arrow.down.right.and.arrow.up.left"
        case .history: "clock"
        case .moveAside: "arrow.left.arrow.right"
        }
    }
}

extension ToolbarButton {
    private enum Definition { case menu(PageMenuItem), own(title: String, symbol: String) }

    /// An action the page menu also offers takes its name and symbol from there.
    private var definition: Definition {
        switch self {
        case .backForward: .own(title: "Back and Forward", symbol: "chevron.left.forwardslash.chevron.right")
        case .handle: .own(title: "Handle", symbol: "minus")
        case .share: .menu(.share)
        case .tabs: .own(title: "Show Tabs", symbol: "square.on.square")
        case .profiles: .own(title: "Switch Profile", symbol: SettingsPage.profiles.symbol)
        case .search: .own(title: "Search", symbol: "magnifyingglass")
        case .bookmarks: .menu(.bookmarks)
        case .newTab: .own(title: "New Tab", symbol: "plus")
        case .reload: .own(title: "Reload", symbol: "arrow.clockwise")
        case .history: .menu(.history)
        case .reader: .menu(.reader)
        case .find: .menu(.find)
        case .addBookmark: .menu(.bookmark)
        case .addReadingList: .menu(.readingList)
        case .newPrivateTab: .own(title: "New Private Tab", symbol: "hand.raised")
        case .closeTab: .own(title: "Close Tab", symbol: "xmark")
        case .copyLink: .own(title: "Copy Link", symbol: "link")
        case .translate: .menu(.translate)
        case .darkPage: .menu(.darkPage)
        case .desktopSite: .menu(.desktopSite)
        case .contentBlockers: .menu(.contentBlockers)
        case .hideToolbars: .menu(.hideToolbar)
        case .settings: .own(title: "Settings", symbol: "gearshape")
        case .pageMenu: .own(title: "Page Menu", symbol: "slider.horizontal.3")
        case .favorites: .menu(.favorites)
        case .downloads: .menu(.downloads)
        case .siteSettings: .menu(.shields)
        case .moveAside: .menu(.moveAside)
        case .feedback: .own(title: "Send Feedback", symbol: "exclamationmark.bubble")
        case .pageZoom: .menu(.zoom)
        case .fullPageScreenshot: .menu(.fullPageScreenshot)
        case .printPage: .menu(.printPage)
        case .exportPDF: .menu(.exportPDF)
        case .markup: .menu(.markup)
        case .listen: .menu(.listen)
        }
    }

    public var menuItem: PageMenuItem? {
        if case .menu(let item) = definition { item } else { nil }
    }

    public var title: String {
        switch definition {
        case .menu(let item): item.title
        case .own(let title, _): title
        }
    }

    public var symbol: String {
        switch definition {
        case .menu(let item): item.symbol
        case .own(_, let symbol): symbol
        }
    }

    /// What the button does, where its name leaves that open.
    public var detail: String? {
        switch self {
        case .backForward: "Back and Forward take two toolbar spaces. Forward appears only when there’s a page ahead."
        case .handle: "Tap to hide the toolbars. Drag to move the buttons. Hold to customize the toolbar."
        case .moveAside: "Moves the toolbars to their other edges until the next page, or until tapped again."
        default: nil
        }
    }

    /// Buttons that act on a loaded page and wait for one.
    public var needsPage: Bool {
        [.share, .reload, .reader, .find, .addBookmark, .addReadingList, .copyLink, .translate, .darkPage,
         .desktopSite, .contentBlockers, .siteSettings, .pageZoom].contains(self)
    }
}
