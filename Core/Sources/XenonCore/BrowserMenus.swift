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

    /// The rows the top level of the menu shows: each item, each non-empty submenu, and the row Settings shares
    /// with the browser's own items.
    public static func topLevelRows(hiding hidden: Set<PageMenuItem>) -> Int {
        sections.reduce(0) { rows, section in
            if section.inOneRow { return rows + 1 }
            let shown = section.shown(hiding: hidden)
            return rows + shown.items.count + (shown.more.isEmpty ? 0 : 1)
        }
    }
}

/// A notification's delivery choice is independent of the operation it describes.
public enum NoticeKind: String, CaseIterable, Identifiable, Sendable {
    case undoClose, popUps, loadCutShort, reader, appLinkFailure, unexpectedClose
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
        case .popUps: SettingsPage.popUpBannerTitle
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
    public static let popUpBannerTitle = "Pop-up Blocked Banner"
    case profiles, search, privacy, privateBrowsing, bookmarks, readingList, history, downloads, tabGroups, importExport,
         browserTheme, appIcon, startPage, toolbars, haptics, notifications, websiteSettings, openLinks, features, feedback,
         reportNotifications, support, about

    public var id: Self { self }

    public var title: String {
        switch self {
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

    public static let whatsNew = "What’s New"
    public static let sendFeedback = "Send Feedback"

    /// Where a search result says the control is. A sub page names the page that leads to it.
    public var location: String {
        self == .reportNotifications ? SettingsPage.feedback.title + " › " + title : title
    }

    /// The controls the page holds, by the names they show, and words people search for them by.
    public var controls: [(title: String, terms: [String])] {
        switch self {
        case .search: [("Search Engine", SearchEngine.builtIn.map(\.displayName) + ["custom", "add"]), ("Search Suggestions", []),
                       ("Past Searches", ["address"]), ("Open Tabs", ["address"]),
                       ("Fill In Addresses", ["autocomplete"]), ("Show Start Page When Tapped", []),
                       ("Standard Keyboard", [])]
        case .privacy: [("Block Ads and Trackers", ["content blockers", "shields"]),
                        ("Clean Tracking Links", ["utm", "tracking parameters"]),
                        ("Global Privacy Control", []), ("Answer Cookie Popups", ["cookies"]),
                        ("Filter Lists", ["protection", "fingerprint", "https", "scripts", "do not track"]),
                        ("Unrecorded Sites", ["don’t record", "history", "recently closed", "adult"]),
                        ("Automatically Exclude Adult Sites", ["adult", "nsfw", "unrecorded", "history"]),
                        ("Lock History", ["history", "face id", "touch id", "passcode"]),
                        ("Website Data", ["cookies", "storage"]), ("Clear History and Website Data", [])]
        case .profiles: [("Profiles", ["account", "switch", "lock", "add profile"])]
        case .privateBrowsing: [("Private Theme", ["appearance", "private colors"]),
                                ("Always Open Private Tabs", ["private", "links", "widgets", "bookmarks"]),
                                ("Show Favorites in Private Search", ["private", "favorites", "start page", "search"]),
                                ("Block Ads and Trackers", ["private"]), ("Dark Pages", ["private"]),
                                ("Lock Private Tabs", ["private", "face id", "touch id", "passcode"])]
        case .bookmarks: [("Bookmarks", ["folders"])]
        case .readingList: [("Reading List", ["offline", "read later"])]
        case .history: [("History", ["clear"])]
        case .downloads: [("Downloads", ["files"])]
        case .tabGroups: [("Tab Groups", ["rename", "reorder"])]
        case .importExport: [("Import Bookmarks", []), ("Export Bookmarks", [])]
        case .browserTheme: [("Browser Theme", ["appearance", "colors", "colours"])]
        case .appIcon: [("App Icon", [])]
        case .startPage: [("Start Page Sections", ["favorites", "recently closed"]), ("Background", ["wallpaper"]), ("Artwork", ["glow"])]
        case .toolbars: [("Toolbar Buttons", ["pill", "toolbar"]), ("More Toolbar Buttons", ["overflow"]),
                         ("Contextual Buttons", ["show contextual buttons", "temporary", "smart", "listen", "playback",
                                                 "pause", "stop", "reader appearance", "hide reader", "move aside", "put back",
                                                 "translate", "show original"]),
                         ("Toolbar Position", ["toolbar", "left", "right"]),
                         ("Page Menu", ["toolbar"]), ("Address", ["toolbar", "top", "bottom", "status bar", "clock", "battery"]),
                         ("Hide Toolbars", ["toolbar", "scrolling"]), ("Hidden Toolbars", ["edge tab", "address pill"]),
                         ("Edge Tab Width", ["toolbar"]), ("Edge Tab Height", ["toolbar"]),
                         ("Move Buttons Clear of Camera", ["toolbar"]),
                         ("Show Tabs Opens", ["toolbar"]), ("Tab Layout", ["stack", "tiles", "overview"])]
        case .haptics: [("Haptic Strength", ["vibration"]), ("Try Haptics", [])]
        case .notifications: [(NoticeKind.durationTitle, ["timeout", "seconds", "alerts"])]
            + NoticeKind.allCases.map { ($0.title, $0 == .popUps ? ["popups", "pop ups"] : []) }
        case .websiteSettings: [("Dark Pages", []), ("Page Zoom", ["zoom", "text size"]), ("Scroll Bounce", []),
                                (Self.popUpBannerTitle, ["popups", "pop ups", "blocked pop-ups", "notifications"]),
                                ("Websites", ["site"])]
        case .openLinks: [("Open Links in Apps", ["app links"])]
        case .features: [("Link Previews", []), ("Tab Previews", []), ("Open Start Page After", []),
                         ("Translate Pages Into", ["translate", "language"]),
                         ("Listen to Page Voices", ["speech", "reader", "premium", "enhanced", "download", "reading voice", "siri"])]
        case .support: [("Support Xenon", ["supporter", "tip", "subscription", "restore purchases"])]
        case .feedback: [(Self.sendFeedback, ["report a problem", "bug", "idea"]), ("My Reports", ["status"]),
                         ("Always Follow Reports", [])]
        case .reportNotifications: [("Report Notifications", ["alerts", "background push", "feedback"])] +
            ReportNotice.choices.map { ($0.title, ["report notifications", "feedback"]) }
        case .about: [(Self.whatsNew, ["highlights"]), ("Release Notes", ["version", "changelog"]), ("Replay Walkthrough", ["tour", "onboarding"]), ("License", []),
                      ("Acknowledgements", ["credits", "open source", "third-party", "licenses"])]
        }
    }

    private static let holidayControls: [(title: String, terms: [String])] = [
        ("Automatic Holiday Themes", ["seasonal", "holidays"]),
        ("Christmas", ["december"]),
        ("Snowfall", ["snow", "let snow settle", "move snow with device", "flakes", "accumulation",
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
            if !following && page == .feedback { controls = controls.filter { $0.title == sendFeedback } }
            if christmasWeek && page == .browserTheme { controls += holidayControls }
            for control in controls {
                if !hasHighlights && page == .about && control.title == whatsNew { continue }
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

