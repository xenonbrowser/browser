import Foundation

/// A page of Settings, and the controls on it, as Settings lists them and as its search finds them.
public enum SettingsPage: String, CaseIterable, Identifiable, Sendable {
    #if XENON_FEATURE_SYNC
    case sync
    #endif
    case profiles, search, searchEngine, bangs, privacy, websiteSettings, savedWebsites, privateBrowsing, bookmarks, readingList, history, downloads, tabGroups, importExport,
         browserTheme, appIcon, startPage, toolbars, haptics, notifications, openLinks, tabs, reading, feedback,
         reportNotifications, troubleshooting, support, about, appearance, defaultBrowser, library, historyData,
         filterLists, unrecordedSites, websiteData

    public var id: Self { self }

    public typealias Item = (title: String, terms: [String])

    public struct Entry: Sendable {
        public let page: SettingsPage
        let title: String
        let symbol: String
        let items: [Item]
        let aliases: [String]
        public let parent: SettingsPage?

        init(_ page: SettingsPage, _ title: String, _ symbol: String, parent: SettingsPage? = nil,
             aliases: [String] = [], controls: [Item] = []) {
            self.page = page
            self.title = title
            self.symbol = symbol
            self.parent = parent
            self.aliases = aliases
            self.items = controls.isEmpty ? [(title, [])] : controls
        }
    }

    public struct Group: Sendable {
        public let title: String
        public let entries: [Entry]

        public var pages: [SettingsPage] {
            entries.filter { $0.parent == nil }.map(\.page)
        }
    }

    /// Section files own order, parentage and search. Shortcuts have no separate registration.
    public static let groups: [Group] = [personalization, browsing, privacySecurity, profilesData, xenon]
    static let ordered = groups.flatMap(\.entries)
    private static let catalog = Dictionary(uniqueKeysWithValues: ordered.map { ($0.page, $0) })

    private var entry: Entry {
        guard let entry = Self.catalog[self] else { preconditionFailure("Unregistered settings page: \(rawValue)") }
        return entry
    }
    public var title: String { entry.title }
    public var symbol: String { entry.symbol }
    public var controls: [Item] { entry.items }
    public var children: [Self] { Self.ordered.filter { $0.parent == self }.map(\.page) }

    /// The page of the list that this one is under.
    public var topLevel: Self { entry.parent?.topLevel ?? self }

    private var path: [String] { (entry.parent?.path ?? []) + [title] }
    public var location: String { path.joined(separator: " › ") }
    public var directions: String { (["Settings"] + path).joined(separator: " → ") }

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
        public static let bangs = "Bangs"
        public static let searchEngine = "Search Engine"
        public static let searchSuggestions = "Search Suggestions"
        public static let pastSearches = "Past Searches"
        public static let openTabs = "Open Tabs"
        public static let fillInAddresses = "Fill In Addresses"
        public static let showBangButton = "Show ! Button"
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
        #if XENON_FEATURE_STATS_SYNC
        public static let browsingTotals = "Browsing Stats"
        public static let syncStats = "Sync Stats with iCloud"
        public static let linkThisProfile = "Link This Profile"
        public static let profileLinkCode = "Profile Link Code"
        #else
        public static let browsingTotals = "Local Browsing Stats"
        #endif
        public static let websiteData = "Website Data"
        public static let clearHistoryAndWebsiteData = "Clear History and Website Data"
        public static let privateTheme = "Private Theme"
        public static let alwaysOpenPrivateTabs = "Always Open Private Tabs"
        public static let showFavoritesInPrivateSearch = "Show Favorites in Private Search"
        public static let darkPages = "Dark Pages"
        public static let privateDarkPages = darkPages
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
        public static let desktopWhenWide = "Desktop Websites When Wide"
        /// The row names the layout as the rest of Settings does on a device that folds.
        public static func desktopWhenWide(folds: Bool) -> String {
            folds ? "Desktop Websites When Unfolded" : desktopWhenWide
        }
        public static let scrollBounce = "Scroll Bounce"
        public static let popUpBanner = "Pop-up Blocked Banner"
        public static let websites = "Saved Website Settings"
        public static let linkPreviews = "Link Previews"
        public static let tabPreviews = "Tab Previews"
        public static let openStartPageAfter = "Open Start Page After"
        public static let translatePagesInto = "Translate Pages Into"
        public static let listenVoices = "Listen to Page Voices"
        public static let sendFeedback = "Send Feedback"
        public static let reportProblem = "Report a Problem"
        public static let myReports = "My Reports"
        public static let alwaysFollowReports = "Always Follow Reports"
        #if XENON_FEATURE_REPORT_SYNC
        public static let syncFeedback = "Sync Feedback with iCloud"
        #endif
        public static let reportNotifications = "Report Notifications"
        public static let whatsNew = "What’s New"
        public static let releaseNotes = "Release Notes"
        public static let replayWalkthrough = "Replay Walkthrough"
        public static let pass = "Xenon Pass"
        public static let sourceCode = "Xenon Browser source code"
        public static let license = "License"
        public static let acknowledgements = "Acknowledgements"
        public static let resetStartPage = "Reset Start Page"
        public static let hideStatusBar = "Hide Status Bar"
        public static let addressBeside = "Address Beside Buttons"
        public static let readingVoice = "Reading Voice"
        public static let previewVoice = "Preview Voice"
        public static let backgroundPush = "Background Push"
        public static let profileIcon = "Show Profile Icon in Address Bar"
        public static let lockProfile = "Lock Profile"
        public static let savedSites = "Saved Sites"
        public static let savedSchemes = "Saved URL Schemes"
        public static let readerAppearance = "Reader Appearance"
        public static let yourApps = "Your Apps"
        public static let resetLinks = "Reset All App Link Settings"
        public static let level = "Protection level"
        public static let ads = "Block ads"
        public static let trackers = "Block trackers"
        public static let thirdParty = "Block third-party cookies"
        public static let fingerprint = "Fingerprint protection"
        public static let https = "Upgrade connections to HTTPS"
        public static let scripts = "Block all scripts"
        public static let doNotTrack = "Do Not Track"
    }
}
