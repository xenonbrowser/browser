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
    case bookmarkSaved, bookmarkRemoved, folderRemoved, favoriteAdded, favoriteRemoved
    case readingAdded, readingRemoved, changesSaved, visitRemoved
    case translating, translated, translationFailed
    case downloading, downloadComplete, downloadFailed, systemDownload

    public var id: Self { self }
    public var key: String { self == .popUps ? "xenon.website.popUpBanners" : "xenon.notifications." + rawValue }
    public enum Group: String, CaseIterable, Sendable {
        case browsing = "Browsing", library = "Library", translation = "Translation", downloads = "Downloads"
    }

    public var bannerGroup: Group? {
        switch self {
        case .undoClose, .popUps, .addressRefused, .loadCutShort, .reader, .appLinkFailure, .unexpectedClose: .browsing
        case .bookmarkSaved, .bookmarkRemoved, .folderRemoved, .favoriteAdded, .favoriteRemoved,
             .readingAdded, .readingRemoved, .changesSaved, .visitRemoved: .library
        case .translating, .translated, .translationFailed: .translation
        case .downloading, .downloadComplete, .downloadFailed: .downloads
        case .systemDownload: nil
        }
    }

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
        case .folderRemoved: "Folder deleted"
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
        case .undoClose, .popUps, .downloadComplete, .appLinkFailure, .bookmarkSaved, .bookmarkRemoved, .folderRemoved,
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

/// A browser action a menu and a hardware keyboard share, so both run the same code.
public enum BrowserCommand: String, CaseIterable, Identifiable, Sendable {
    case newTab, newPrivateTab, closeTab, settings
    case focusAddress, find, reload, stop, reopenClosedTab, nextTab, previousTab, back, forward

    public var id: Self { self }

    public var title: String {
        switch self {
        case .newTab: ToolbarButton.newTab.title
        case .newPrivateTab: ToolbarButton.newPrivateTab.title
        case .closeTab: ToolbarButton.closeTab.title
        case .settings: ToolbarButton.settings.title
        case .focusAddress: "Open Location"
        case .find: "Find on Page"
        case .reload: "Reload Page"
        case .stop: "Stop Loading"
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
        case .newTab: ("t", false)
        case .newPrivateTab: ("n", true)
        case .closeTab: ("w", false)
        case .settings: (",", false)
        case .focusAddress: ("l", false)
        case .find: ("f", false)
        case .reload: ("r", false)
        case .stop: (".", false)
        case .reopenClosedTab: ("t", true)
        case .nextTab: ("]", true)
        case .previousTab: ("[", true)
        case .back: ("[", false)
        case .forward: ("]", false)
        }
    }

    /// Whether the command acts on the tab in front. The others also work from the tab overview.
    public var needsTab: Bool {
        switch self {
        case .newTab, .newPrivateTab, .settings: false
        default: true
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
