import Combine
import Foundation
import UIKit
import XenonCore
import WebKit

@MainActor @Observable
final class BrowserStore {
    let haptics: BrowserHaptics

    /// Library and settings have one writer per profile. A window never copies another
    /// window's tabs or waits for a defaults notification to see an edit.
    /// Observe only the fields each window reads. Synthesizing a Combine publisher
    /// would reflect over the entire profile on the first connection.
    @MainActor @Observable
    final class Profile {
        /// Counts writes made through `setFlag`.
        private var defaultsRevision = 0
        let windows = NSHashTable<BrowserStore>.weakObjects()
        /// Where each path leads after a folder is renamed, moved, or deleted in favor of its parent.
        let folderMoved = PassthroughSubject<(Bookmark.Path) -> Bookmark.Path, Never>()
        let snapshots: BrowserSnapshots
        let defaultBrowser: DefaultBrowser
        let id: UUID?
        let downloads: DownloadStore
        private(set) var privateDownloads: DownloadStore?
        var privateSiteSettings: [String: SiteSettings] = [:]
        private var desktopSites = DesktopSites()
        var privateShieldExceptions: [Substring: Bool] = [:]

        func isShieldException(_ host: String?, isPrivate: Bool) -> Bool {
            guard !shieldHosts.isEmpty || (isPrivate && !privateShieldExceptions.isEmpty),
                  let host = DomainName.normalize(host) else { return false }
            return DomainName.suffixes(of: host).contains { name in
                if isPrivate, let local = privateShieldExceptions[name] { return local }
                return shieldHosts.contains(name)
            }
        }

        func downloads(for tab: BrowserTab) -> DownloadStore {
            guard tab.isPrivate else { return downloads }
            if let privateDownloads { return privateDownloads }
            let store = DownloadStore(privateSession: UUID())
            privateDownloads = store
            return store
        }

        @ObservationIgnored private var memoryWarnings: AnyCancellable?
        @ObservationIgnored private var networkReturns: AnyCancellable?
        @ObservationIgnored private var trimGeneration = 0

        /// The profile owns every window, including workspaces parked by a profile switch
        /// and scenes retained for reconnection. Only a mounted pane needs its view.
        func trimBackgroundTabs(memoryWarning: Bool = false) {
            trimGeneration += 1
            if memoryWarning { TabSnapshotController.removeAllPreviews() }
            var candidates: [BrowserTab] = []
            for window in windows.allObjects {
                let manager = window.tabManager
                let mounted = !window.retired && !BrowserScene.disconnected.values.contains { $0 === window }
                for tab in manager.tabs where tab.loadedWebView != nil {
                    if memoryWarning { tab.snapshots.clearPagePreview() }
                    if mounted && (tab.id == manager.selectedTabID || tab.id == manager.splitTabID) { continue }
                    if memoryWarning || tab.canEvictPage { candidates.append(tab) }
                }
            }
            if memoryWarning {
                for tab in candidates { tab.evictPage() }
                return
            }
            let limit = 8
            guard candidates.count > limit else { return }

            // Detached audio elements never send events through the document. Ask
            // WebKit only on overflow. Each reply can free a view independently,
            // so one stalled process neither blocks the controls nor pins the rest.
            let idle = NSHashTable<BrowserTab>.weakObjects()
            for tab in candidates {
                guard let view = tab.loadedWebView else { continue }
                requestPlaybackState(view) { [weak self, weak tab, weak view, trimGeneration] state in
                    guard let self, self.trimGeneration == trimGeneration, state != .playing,
                          let tab, let view, tab.loadedWebView === view, tab.canEvictPage else { return }
                    idle.add(tab)
                    let eligible = idle.allObjects.filter {
                        $0.canEvictPage && (!$0.isDisplayedInWindow() || $0.isSceneBackgrounded())
                    }
                    guard eligible.count > limit, let oldest = eligible.min(by: { $0.lastSelectedAt < $1.lastSelectedAt })
                    else { return }
                    idle.remove(oldest)
                    oldest.evictPage()
                }
            }
        }

        /// Parked windows still own their tabs. Discarded windows no longer count.
        func hasPrivateTabs(excluding closed: BrowserTab? = nil) -> Bool {
            windows.allObjects.contains { window in
                window.tabManager.tabs.contains { $0.isPrivate && $0 !== closed }
            }
        }

        @discardableResult
        func endPrivateSessionIfNeeded() -> Task<Void, Never>? {
            guard !hasPrivateTabs() else { return nil }
            privateSiteSettings.removeAll()
            privateShieldExceptions.removeAll()
            replayOnSavedSettings { $0.privateSites.removeAll() }
            guard let store = privateDownloads else { return nil }
            privateDownloads = nil
            PageDocument.sweepAbandonedExports()
            return store.retire()
        }

        /// Windows share the downloads, so they also share what has been read out about them.
        let announcer = NoticeAnnouncer()
        let articles: OfflineArticleStore
        @ObservationIgnored private let totals: BrowsingTotals
        static let totalsKey = "xenon.browsingTotals"
        var countsTotals: Bool { flag(Self.totalsKey, unset: true) }

        /// The only way into the totals. Callers leave out private tabs and Unrecorded Sites, as `BrowserStore.count` does.
        func count(_ event: BrowsingTotals.Event) {
            guard !disposed, countsTotals else { return }
            totals.add(event)
        }

        func setCountsTotals(_ enabled: Bool) {
            setFlag(enabled, Self.totalsKey)
            if !enabled {
                totalsRevision += 1
                totals.eraseAll()
            }
            #if XENON_FEATURE_STATS_SYNC
            refreshTotals()
            #endif
        }

        /// Clearing history takes the names of the sites with it and leaves the counts.
        func forgetTotals(in range: Range<Date>? = nil, matching sites: BrowsingTotals.Sites = .all) {
            guard countsTotals else { return }
            totalsRevision += 1
            totals.eraseSites(in: range, matching: sites)
            #if XENON_FEATURE_STATS_SYNC
            refreshTotals()
            #endif
        }

        func saveTotals() async {
            await totals.finish()
            #if XENON_FEATURE_STATS_SYNC
            refreshTotals()
            #endif
        }

        #if XENON_FEATURE_STATS_SYNC
        private static let cloudKey = "xenon.browsingTotals.cloud"
        private static let linkKey = "xenon.browsingTotals.link"
        @ObservationIgnored private var cloudChanges: AnyCancellable?
        @ObservationIgnored private var transferTask: Task<Void, Never>?
        @ObservationIgnored private var transferRequested = false
        private(set) var statsPaused = false
        var syncsStats: Bool { flag(Self.cloudKey, unset: true) }
        var statsLink: UUID? {
            _ = defaultsRevision
            return defaults.string(forKey: Self.linkKey).flatMap(UUID.init(uuidString:))
        }

        func linkStats(_ code: UUID) {
            guard id != nil, statsLink == nil, countsTotals, syncsStats else { return }
            defaults.set(code.uuidString, forKey: Self.linkKey)
            defaultsRevision += 1
            refreshTotals()
        }

        func setSyncsStats(_ enabled: Bool, remove: Bool = false) {
            setFlag(enabled, Self.cloudKey)
            refreshTotals(remove: remove)
        }

        /// One pass per profile, even if two windows become active together. A clear or
        /// opt-out invalidates the suspended pass and requests a fresh reconciliation.
        func refreshTotals(remove: Bool = false) {
            guard !disposed, id == nil || statsLink != nil else { return }
            totals.setCloudEnabled(countsTotals && syncsStats, remove: remove)
            guard BrowsingTotals.cloudAvailable else { return }
            transferRequested = true
            guard transferTask == nil else { return }
            transferTask = Task { [weak self] in
                guard let self else { return }
                defer { transferTask = nil }
                while transferRequested, !disposed {
                    transferRequested = false
                    do {
                        try await totals.synchronize(profile: statsLink)
                        statsPaused = false
                    } catch { statsPaused = true }
                    totalsRevision += 1
                }
            }
        }
        #endif

        private(set) var totalsRevision = 0

        private func readTotals<Value: Sendable>(_ read: (BrowsingTotals) async -> Value) async -> Value? {
            guard !disposed, countsTotals else { return nil }
            let revision = totalsRevision
            let result = await read(totals)
            guard !disposed, countsTotals, revision == totalsRevision, !Task.isCancelled else { return nil }
            return result
        }

        func browsingSummary() async -> BrowsingTotals.Summary? {
            await readTotals { await $0.summary() }
        }

        func browsingFindings() async -> [BrowsingTotals.Finding]? {
            await readTotals { await $0.findings(version: BrowserStore.version) }
        }

        @ObservationIgnored private var timing: Task<Void, Never>?
        private static let timingStep = 10

        // ponytail: samples what is in front, so a visit can be off by one step. Follow every tab and scene change if
        // seconds ever matter.
        private func startTiming() {
            guard timing == nil else { return }
            count(.version(BrowserStore.version))
            timing = Task { [weak self] in
                #if XENON_FEATURE_STATS_SYNC
                var sinceRefresh = 0
                #endif
                while true {
                    try? await Task.sleep(for: .seconds(Self.timingStep))
                    guard let self, !Task.isCancelled, windows.allObjects.contains(where: { !$0.isBackgrounded && !$0.retired })
                    else { break }
                    countTime()
                    #if XENON_FEATURE_STATS_SYNC
                    sinceRefresh += Self.timingStep
                    if sinceRefresh >= 60 {
                        sinceRefresh = 0
                        refreshTotals()
                    }
                    #endif
                }
                self?.timing = nil
            }
        }

        /// Two windows side by side are one person browsing.
        func countTime() {
            if windows.allObjects.contains(where: \.showsCountedPage) { count(.time(seconds: Self.timingStep)) }
        }

        @ObservationIgnored private var folded = false

        /// Every window hears the same hinge, so the profile keeps whether it was closed.
        func noteFold(_ angle: Double) {
            if angle <= 30 { folded = true }
            guard folded, angle >= 150 else { return }
            folded = false
            count(.tally(.unfolds))
        }

        private(set) var disposed = false
        var hidesSystemActivity = false
        var ownsSystemActivity: Bool { id == nil && !disposed }
        let systemLibrary: SystemLibrary?
        var indexing: Task<Void, Never>?
        var importing: Task<Void, Never>?
        /// The lock hides the profile in Xenon at once; this reports whether the widget and Spotlight caught up.
        private(set) var systemCopies = SystemLibrary.Copies.exported
        private var systemRevision = 0

        /// A withdrawal needs no library, so a lock never waits for the library to load.
        func refreshSystemLibrary() {
            guard !disposed, let systemLibrary, hydrateLibrary == nil || hidesSystemActivity else { return }
            indexing?.cancel()
            indexing = Task {
                await Task.yield()
                guard !Task.isCancelled else { return }
                systemRevision += 1
                let revision = systemRevision
                let library = hidesSystemActivity ? nil
                    : SystemLibrary.Library(bookmarks: bookmarks, reading: readingList, favorites: shortcuts)
                let copies = await systemLibrary.publish(library, revision: revision)
                if revision == systemRevision { systemCopies = copies }
            }
        }

        /// Retry copies that failed to save or withdraw, for example while protected data was unavailable.
        func retrySystemCopies() {
            if systemCopies != (hidesSystemActivity ? .withdrawn : .exported) { refreshSystemLibrary() }
        }

        /// The regular theme the widget should show, nil until its access is known.
        private var widgetAppearance: BrowserEntry.WidgetSnapshot.Appearance? {
            support.confirmed(.saved(in: defaults)).map {
                .init(theme: $0.rawValue, christmas: XenonTheme.Collection.keepsChristmas(in: defaults))
            }
        }
        private var paintedAppearance: BrowserEntry.WidgetSnapshot.Appearance?
        private(set) var painting: Task<Void, Never>?
        @ObservationIgnored private var defaultsChanges: AnyCancellable?
        @ObservationIgnored private var tabPreferences: BrowserTab.Preferences

        private func defaultsChanged() {
            guard !disposed else { return }
            paintWidget()
            let previous = tabPreferences
            let current = BrowserTab.Preferences(defaults)
            guard current != previous else { return }
            tabPreferences = current
            for window in windows.allObjects {
                for tab in window.tabManager.tabs where tab.loadedWebView != nil {
                    tab.preferencesChanged(from: previous, to: current)
                }
            }
        }

        /// Send the widget a changed theme. `again` retries one that locked storage may have refused.
        func paintWidget(again: Bool = false) {
            guard !disposed, let systemLibrary, let appearance = widgetAppearance, again || appearance != paintedAppearance else { return }
            paintedAppearance = appearance
            let earlier = painting
            painting = Task {
                await earlier?.value
                await systemLibrary.paintWidget(appearance)
            }
        }

        /// Repaint when StoreKit grants or withdraws a theme, whichever screen is open.
        private func followThemeAccess() {
            withObservationTracking {
                for theme in XenonTheme.Collection.permanent { _ = support.confirmed(theme) }
            } onChange: { [weak self] in
                Task { @MainActor in self?.followThemeAccess() }
            }
            paintWidget()
        }
        var hydrateLibrary: Task<Void, Never>?
        var loadToken: Task<Void, Never>?
        var pendingLibraryWrites = Set<String>()
        var clearedHistory = false
        var removedHosts = Set<String>()
        // Non-nil after opting out while an earlier purge still owns the list.
        // Keep new visits and shortcut uses even if older activity has not loaded yet.
        private var pendingAdultPurge: (visits: [UUID: Int], laterBangs: Set<String>)?
        var needsAdultPurge: Bool { pendingAdultPurge != nil || flag(PrivacyController.excludeAdultSitesKey) }
        var removedDates: [Range<Date>] = []
        var libraryRevision = 0
        let defaults: UserDefaults
        let cachesDirectory: URL
        var started = false
        let needsWalkthrough: Bool
        private(set) var sceneIDs: Set<String>
        var isTestFlight = false
        private(set) var feedbackTipSeen: Bool

        // The marker belongs to the process, even on iPad. Replace it before offering
        // review, so dismissal, submission and another crash all consume the old ID.
        private let activeWindows = NSHashTable<BrowserStore>.weakObjects()
        private var checkedForInterruption = false

        func becameActive(_ window: BrowserStore) {
            startTiming()
            #if XENON_FEATURE_STATS_SYNC
            refreshTotals()
            #endif
            guard !activeWindows.contains(window) else { return }
            let previous = defaults.string(forKey: Keys.activeSession)
            guard previous != "disabled" else { return }
            if activeWindows.allObjects.isEmpty {
                defaults.set(UUID().uuidString, forKey: Keys.activeSession)
            }
            activeWindows.add(window)
            guard !checkedForInterruption else { return }
            checkedForInterruption = true
            guard NoticeKind.unexpectedClose.enabled(in: defaults) else { return }
            window.interruptedSession = previous.flatMap(UUID.init(uuidString:))
        }

        func resignedActive(_ window: BrowserStore) {
            guard activeWindows.contains(window) else { return }
            activeWindows.remove(window)
            if activeWindows.allObjects.isEmpty { endForegroundSession() }
        }

        func endForegroundSession() {
            snapshots.flushLibrary()
            defaults.removeObject(forKey: Keys.activeSession)
        }

        func acknowledgeFeedbackTip() {
            guard WalkthroughFlow.acknowledgeFeedbackTip(testFlight: isTestFlight, seen: &feedbackTipSeen) else { return }
            defaults.set(true, forKey: Keys.feedbackTipSeen)
        }

        var preferences: BrowserPreferences {
            didSet {
                if !applyingSettings {
                    replayOnSavedSettings { [preferences] in $0.preferences.applyEdit(from: oldValue, to: preferences) }
                    save(preferences, key: Keys.preferences)
                }
                if preferences.privacy != oldValue.privacy { updatePrivacy() }
                if filtersReady, preferences.privacy.blockAds != oldValue.privacy.blockAds ||
                    preferences.privacy.blockTrackers != oldValue.privacy.blockTrackers {
                    applyFilters()
                    filterLists.rebuild(preferences.privacy)
                }
            }
        }
        var rootRows: [BrowserSheet: LibraryRows] = [:]
        @ObservationIgnored var preparingRows: [BrowserSheet: Task<Void, Never>] = [:]
        var folders: [Bookmark.Path] {
            didSet {
                libraryRevision += 1
                prepareRoot(.bookmarks)
            }
        }
        var bookmarks: [Bookmark] {
            didSet {
                libraryRevision += 1
                bookmarkAddresses = nil
                bookmarkIDs = nil
                prepareRoot(.bookmarks)
                invalidateSuggestions()
            }
        }

        @ObservationIgnored var bookmarkAddresses: Set<String>?

        // Built on demand for bookmark editing. Duplicate imported URLs must still block a save
        // when one of the copies is the bookmark being edited.
        private var bookmarkIDs: [URL: Set<UUID>]?

        @concurrent private static func index(_ pages: [Bookmark]) async -> [URL: Set<UUID>] {
            var ids = [URL: Set<UUID>]()
            for page in pages {
                guard !Task.isCancelled else { return [:] }
                ids[page.url, default: []].insert(page.id)
            }
            return ids
        }

        func prepareBookmarkIndex() async {
            guard bookmarkIDs == nil else { return }
            let revision = libraryRevision
            let ids = await Self.index(bookmarks)
            guard revision == libraryRevision, !Task.isCancelled else { return }
            bookmarkIDs = ids
        }

        func canUse(_ url: URL, forBookmark id: UUID) -> Bool {
            guard let bookmarkIDs else { return false }
            guard let existing = bookmarkIDs[url] else { return true }
            return existing.count == 1 && existing.contains(id)
        }

        var favorites = Favorites([]) { didSet { invalidateSuggestions() } }
        var shortcuts: [QuickLink] {
            get { favorites.links }
            set { favorites = Favorites(newValue) }
        }

        private(set) var historyIndex = HistoryIndex() {
            didSet {
                cachedHistory = nil
                invalidateSuggestions()
                prepareRoot(.history)
            }
        }
        @ObservationIgnored private var cachedHistory: [HistoryEntry]?
        var history: [HistoryEntry] {
            get {
                // Register the observation even when the ordered projection is already cached.
                let index = historyIndex
                if let cachedHistory { return cachedHistory }
                let entries = index.entries
                cachedHistory = entries
                return entries
            }
            set { historyIndex = HistoryIndex(newValue) }
        }

        func recordVisit(_ entry: HistoryEntry) {
            historyIndex.record(entry)
            save(historyIndex, key: Keys.history)
        }

        /// Nothing is written for a page that history no longer has, or has under this title.
        func retitleVisit(to page: URL, _ title: String) {
            guard let known = historyIndex.title(of: page), known != title else { return }
            historyIndex.retitle(page, title)
            save(historyIndex, key: Keys.history)
        }

        func withdrawVisit(to page: URL, since date: Date) -> Bool {
            guard historyIndex.withdrawVisit(to: page, since: date) else { return false }
            save(historyIndex, key: Keys.history)
            return true
        }

        var readingList: [Bookmark] { didSet { readingAddresses = nil } }
        @ObservationIgnored var readingAddresses: Set<String>?
        var unrecordedSites: Set<String> { didSet { invalidateSuggestions() } }
        var shieldExceptions: Set<String> {
            didSet { shieldHosts = Set(shieldExceptions.map { $0[...] }) }
        }
        private var shieldHosts = Set<Substring>()
        var searchHistory: [PastSearch] = []
        var pastSearches: [String] { searchHistory.compactMap(\.query) }

        func recordSearch(_ search: PastSearch) {
            if let key = search.bang { pendingAdultPurge?.laterBangs.insert(key) }
            searchHistory = PastSearch.recent([search] + searchHistory)
            save(searchHistory, key: Keys.searches)
        }

        var siteSettings: [String: SiteSettings]
        var kagiToken: String?
        @ObservationIgnored private var tokenRevision = 0
        @ObservationIgnored private var tokenWrite: Task<Bool, Never>?

        /// Order requests before the first suspension, even while the initial Keychain read is pending.
        func replaceKagiToken(with token: String?) async -> Bool {
            tokenRevision += 1
            let revision = tokenRevision
            let write = Task { [previous = tokenWrite] in
                _ = await previous?.value
                await loadToken?.value
                guard !disposed else { return false }
                let stored = await kagiSession.replace(with: token)
                guard !disposed else { return false }
                if revision == tokenRevision, kagiToken != stored { kagiToken = stored }
                return stored == token
            }
            tokenWrite = write
            let saved = await write.value
            if revision == tokenRevision { tokenWrite = nil }
            return saved
        }

        var linkRules: LinkRules {
            didSet {
                if !applyingSettings {
                    replayOnSavedSettings { [linkRules] in $0.links.applyEdit(from: oldValue, to: linkRules) }
                    save(linkRules, key: Keys.links)
                }
                for window in windows.allObjects {
                    for tab in window.tabManager.tabs {
                        if let prompt = tab.linkPrompt, !linkRules.canAnswer(prompt) { tab.linkPrompt = nil }
                    }
                }
            }
        }
        let updates: UpdateNotices

        let supportsMultipleScenes: Bool
        let kagiSession: KagiSession
        let clock: any Clock<Duration>
        let network: NetworkPath
        let websiteDataStore: WKWebsiteDataStore
        let siteIcons: SiteIcons
        let support: SupportStore
        let filterLists: FilterLists
        var initialFiltersTask: Task<Void, Never>?
        var filtersReady = false
        var filters: [FilterLists.Part] = []
        private(set) var activeFilters: [WKContentRuleList] = []
        @ObservationIgnored private var shieldUpdate: (settings: PrivacySettings, exceptions: Set<String>, task: Task<Void, Error>)?
        @ObservationIgnored private var currentRuleJSON: String?
        @ObservationIgnored private(set) var currentRuleList: WKContentRuleList?
        @ObservationIgnored private(set) var privateRuleList: WKContentRuleList?
        typealias PlaybackRequest = @MainActor (WKWebView, @escaping @MainActor (WKMediaPlaybackState) -> Void) -> Void
        static let webKitPlaybackState: PlaybackRequest = { view, reply in
            view.requestMediaPlaybackState { reply($0) }
        }
        private let requestPlaybackState: PlaybackRequest
        let scanApps: @MainActor () async -> Set<String>
        let handLink: @MainActor (URL, LinkApp?) async -> Bool
        let redirect: @MainActor (URL) async -> URL?
        @ObservationIgnored private var handedLinks: [URL: Date] = [:]

        /// An app can give a link back to any window. Keep each returned address in Xenon once.
        func handIncoming(_ page: URL, to app: LinkApp?) async -> Bool {
            let address = app?.address(for: page) ?? page
            let now = Date.now
            handedLinks = handedLinks.filter { now.timeIntervalSince($0.value) < 10 }
            if handedLinks.removeValue(forKey: address) != nil { return false }
            if handedLinks.count >= 32, let oldest = handedLinks.min(by: { $0.value < $1.value }) {
                handedLinks[oldest.key] = nil
            }
            handedLinks[address] = now
            if await handLink(page, app) { return true }
            // A later attempt may already own this address.
            if handedLinks[address] == now { handedLinks[address] = nil }
            return false
        }

        let authenticateProfile: @MainActor (String) async -> Bool
        let authenticateOwner: @MainActor (String) async -> Bool
        #if XENON_FEATURE_SYNC
        /// The profile's Xenon Account, or none. It reads and sends nothing until its page is opened.
        @ObservationIgnored private(set) lazy var sync = account(on: .saved(in: defaults), by: SyncModel.keychainAccount)

        private func account(on service: SyncService.Hosted,
                             by connect: @escaping @Sendable (SyncService.Hosted, String) -> SyncAccount) -> SyncModel {
            let sync = SyncModel(owner: BrowserProfiles.routingID(id), defaults: defaults, hosted: service, connect: connect)
            sync.authorize = authenticateOwner
            return sync
        }

        /// Reaches accounts another way than a profile does by itself. Only before anything reads `sync`.
        func reachAccounts(on service: SyncService.Hosted? = nil,
                           by connect: @escaping @Sendable (SyncService.Hosted, String) -> SyncAccount) {
            sync = account(on: service ?? .saved(in: defaults), by: connect)
        }
        #endif

        init(
            id: UUID? = nil,
            updates: UpdateNotices? = nil,
            defaults: UserDefaults = .standard,
            cachesDirectory: URL = .cachesDirectory,
            supportsMultipleScenes: Bool,
            kagiSession: KagiSession = .device,
            clock: any Clock<Duration> = ContinuousClock(),
            network: NetworkPath = .shared,
            websiteDataStore: WKWebsiteDataStore = .default(),
            siteIcons: SiteIcons = .shared,
            support: SupportStore = .shared,
            filterLists: FilterLists? = nil,
            systemLibrary: SystemLibrary? = nil,
            downloads: DownloadStore = DownloadStore(),
            supportDirectory: URL = .applicationSupportDirectory,
            requestPlaybackState: @escaping PlaybackRequest = Profile.webKitPlaybackState,
            scanApps: @escaping @MainActor () async -> Set<String> = LinkApp.installed,
            handLink: @escaping @MainActor (URL, LinkApp?) async -> Bool = LinkApp.hand,
            redirect: @escaping @MainActor (URL) async -> URL? = LinkApp.redirect,
            authenticateOwner: (@MainActor (String) async -> Bool)? = nil
        ) {
            self.id = id
            self.systemLibrary = id == nil ? systemLibrary : nil
            self.downloads = downloads
            articles = OfflineArticleStore(directory: supportDirectory.appending(path: "Reading"))
            totals = BrowsingTotals(directory: supportDirectory.appending(path: "Totals"))
            self.supportsMultipleScenes = supportsMultipleScenes
            self.kagiSession = kagiSession
            self.clock = clock
            self.network = network
            self.websiteDataStore = websiteDataStore
            downloads.websiteDataStore = websiteDataStore
            self.siteIcons = siteIcons
            self.support = support
            self.filterLists = filterLists ?? FilterLists(defaults: defaults)
            self.requestPlaybackState = requestPlaybackState
            self.scanApps = scanApps
            self.handLink = handLink
            self.redirect = redirect
            self.authenticateOwner = authenticateOwner ?? { await PrivacyController.authenticate($0, using: .init(), ifUnavailable: true) }
            self.authenticateProfile = authenticateOwner ?? { await PrivacyController.authenticate($0, using: .init(), ifUnavailable: false) }
            self.defaults = defaults
            // The blocker and each tab read the same fallback without overwriting a saved opt-out.
            PrivacySettings.registerDefaults(in: defaults)
            self.cachesDirectory = cachesDirectory
            sceneIDs = Set(defaults.stringArray(forKey: Keys.scenes) ?? [])
            snapshots = BrowserSnapshots(defaults: defaults, supportDirectory: supportDirectory)
            #if XENON_DEV
            let eligible = false
            #else
            let eligible = Bundle.main.object(forInfoDictionaryKey: "XenonBrowserEntitlements") as? String
                == "Config/Xenon.entitlements" && Bundle.main.bundleIdentifier == "dev.kil.xenon"
            #endif
            defaultBrowser = DefaultBrowser(eligible: eligible, defaults: defaults) {
                let app = UIApplication.shared
                do {
                    return try await Task.detached { try app.isDefault(.webBrowser) }.value
                } catch let error as UIApplication.CategoryDefaultError where error.code == .rateLimited {
                    let key = UIApplication.CategoryDefaultError.retryAvailableDateErrorKey
                    throw DefaultBrowser.RateLimit(retry: (error as NSError).userInfo[key] as? Date)
                }
            }
            preferences = BrowserPreferences()
            folders = []
            bookmarks = []
            readingList = []
            unrecordedSites = []
            shieldExceptions = []
            siteSettings = [:]
            linkRules = LinkRules()
            // Nothing is kept before the first launch ends, so anything kept at all means Xenon ran before.
            let notices = updates ?? UpdateNotices(defaults: defaults)
            // New secondary profiles are initialized at creation, even if first opened after a restart.
            DarkPageMode.prepare(defaults, existing: id != nil || notices.previouslyInstalled)
            tabPreferences = BrowserTab.Preferences(defaults)
            self.updates = notices
            #if XENON_FEATURE_CONTRIBUTOR
            if let reports = notices.reports { support.contributorReports = reports }
            #endif
            needsWalkthrough = id == nil && notices.needsWalkthrough
            feedbackTipSeen = defaults.bool(forKey: Keys.feedbackTipSeen)
            // Only regular tabs download site icons. All windows of this profile use this data store.
            siteIcons.websiteDataStore = websiteDataStore
            siteIcons.shieldsEnabled = { [weak self] page in
                guard let self else { return true }
                return preferences.privacy.shieldLevel != .off && !isShieldException(page.host, isPrivate: false)
            }
            siteIcons.allowsDownload = { [weak self] site in
                guard let self, !disposed, restoreSettings == nil else { return false }
                let adult = flag(PrivacyController.excludeAdultSitesKey)
                guard adult || !unrecordedSites.isEmpty else { return true }
                let list = AdultSiteList.bundled.current
                guard !adult || list != nil else { return false }
                return !PrivacyController.excludesIcon(site, manual: unrecordedSites, adult: list, excludeAdult: adult)
            }
            #if XENON_FEATURE_STATS_SYNC
            if BrowsingTotals.cloudAvailable {
                cloudChanges = NotificationCenter.default.publisher(for: BrowsingTotals.accountChanged)
                    .merge(with: NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification))
                    .receive(on: DispatchQueue.main)
                    .sink { [weak self] change in
                        if change.name == BrowsingTotals.accountChanged { self?.totals.accountDidChange() }
                        self?.refreshTotals()
                    }
            }
            #endif
            memoryWarnings = NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)
                .sink { [weak self] _ in self?.trimBackgroundTabs(memoryWarning: true) }
            networkReturns = network.returned.sink { [weak self] in
                for window in self?.windows.allObjects ?? [] { window.connectionMayHaveReturned() }
            }
            updateAdultSites()
            downloads.finished = { [weak self] source in
                guard let self, !PrivacyController.isUnrecorded(source?.host, manual: unrecordedSites,
                                                               excludeAdultSites: flag(PrivacyController.excludeAdultSitesKey))
                else { return }
                count(.tally(.downloads))
            }
            defaultsChanges = NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification, object: defaults)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.defaultsChanged() }
            if self.systemLibrary != nil { followThemeAccess() }
            restoreSettings = Task { [weak self] in
                let (saved, reader) = await SnapshotReader(defaults: defaults).readLists { $0.settings() }
                guard let self, !disposed else { return }
                reader.reportDamage(excluding: clearedHistory || !removedDates.isEmpty ? Keys.searches : nil)
                apply(saved)
                restoreSettings = nil
                for window in windows.allObjects { window.resumeHeldAddresses() }
            }
            self.filterLists.didCommit = { [weak self] parts in
                self?.filters = parts
                self?.applyFilters()
            }
        }

        private(set) var restoreSettings: Task<Void, Never>?
        @ObservationIgnored private var settingsEdits: [(inout SnapshotReader.Settings) -> Void] = []

        /// Repeats an edit on the saved settings if they are still being read, so it changes nothing else in them.
        func replayOnSavedSettings(_ edit: @escaping (inout SnapshotReader.Settings) -> Void) {
            if restoreSettings != nil { settingsEdits.append(edit) }
        }

        func resetLinkRules() {
            linkRules = LinkRules()
            replayOnSavedSettings { $0.links = LinkRules() }
        }

        @ObservationIgnored private var applyingSettings = false
        var pendingSettings = Set<String>()

        // No writer can replace an unread value. Keep edits made from the first
        // frame and commit the merged snapshot only after the read completes.
        private func apply(_ saved: SnapshotReader.Settings) {
            applyingSettings = true
            defer { applyingSettings = false }
            var saved = saved
            for edit in settingsEdits { edit(&saved) }
            settingsEdits.removeAll()
            preferences = saved.preferences
            linkRules = saved.links
            unrecordedSites.formUnion(saved.exclusions)
            removedHosts.formUnion(unrecordedSites)
            // A page can finish before its rule has been read.
            if !unrecordedSites.isEmpty { forgetTotals(matching: .replay { [unrecordedSites] in PrivacyController.matches($0, in: unrecordedSites) }) }
            shieldExceptions = Set(saved.exceptions)
            siteSettings = saved.sites
            privateSiteSettings = saved.privateSites
            if !clearedHistory {
                let prior = saved.searches.filter { search in
                    !removedDates.contains { range in search.searchedAt.map(range.contains) == true }
                }
                searchHistory = PastSearch.recent(searchHistory + prior)
                if !unrecordedSites.isEmpty || needsAdultPurge { purgeUnrecordedBangs() }
            }
            for key in pendingSettings {
                switch key {
                case Keys.preferences: snapshots.save(preferences, key: key)
                case Keys.links: snapshots.save(linkRules, key: key)
                case Keys.sites: snapshots.save(siteSettings, key: key)
                case Keys.unrecordedSites: snapshots.save(unrecordedSites.sorted(), key: key)
                case Keys.shieldExceptions: snapshots.save(shieldExceptions.sorted(), key: key)
                case Keys.searches: snapshots.save(searchHistory, key: key)
                default: break
                }
            }
            pendingSettings.removeAll()
        }

        private func session(for id: String) -> TabManager.Session {
            TabManager.Session(id: id, original: defaults.string(forKey: Keys.originalScene), directory: cachesDirectory)
        }

        private func storageID(_ sceneID: String) -> String {
            supportsMultipleScenes ? sceneID : "single"
        }

        func knowsScene(_ sceneID: String) -> Bool { sceneIDs.contains(storageID(sceneID)) }

        func connect(_ sceneID: String) -> BrowserStore {
            let id = storageID(sceneID)
            if defaults.string(forKey: Keys.originalScene) == nil { defaults.set(id, forKey: Keys.originalScene) }
            let session = session(for: id)
            let sameScene = supportsMultipleScenes || defaults.string(forKey: Keys.singleScene) == sceneID
            if !supportsMultipleScenes { defaults.set(sceneID, forKey: Keys.singleScene) }
            if let current = windows.allObjects.first(where: { $0.session.tabs == session.tabs }),
               sameScene || current.needsLiveHandoff {
                if !sameScene { current.privacy.relock() }
                return current
            }
            if sceneIDs.insert(id).inserted { defaults.set(Array(sceneIDs), forKey: Keys.scenes) }
            retireOwner(of: session)
            takeKeptEntries(into: session)
            return BrowserStore(session: session, profile: self)
        }

        /// The next window to open lists what windows left behind while the profile had none open.
        private func takeKeptEntries(into session: TabManager.Session) {
            let key = TabManager.Session.keptClosed
            guard isSaved(key) else { return }
            move { profile in
                let (saved, waiting) = await profile.storedLists(of: session)
                let entries = profile.unerased(waiting, key: key)
                guard !profile.disposed else { return }
                if !entries.isEmpty { profile.snapshots.save(TabManager.newestFirst(entries + saved.closed), key: session.closed) }
                profile.snapshots.remove(key)
            }
        }

        private func isSaved(_ key: String) -> Bool {
            let pending: [TabManager.ClosedTab]? = snapshots.pendingValue(forKey: key)
            return pending != nil || defaults.object(forKey: key) != nil
        }

        /// Moves what closed windows held, one window at a time. A window that opens meanwhile restores after it.
        @ObservationIgnored private(set) var closedWindowMove: Task<Void, Never>?
        @ObservationIgnored private var moves = 0
        /// Recently Closed was cleared while entries were on the move. No range means all of it.
        @ObservationIgnored private var erasures: [(range: Range<Date>?, at: Date)] = []

        private func move(_ work: @escaping @MainActor (Profile) async -> Void) {
            moves += 1
            closedWindowMove = Task { [previous = closedWindowMove] in
                await previous?.value
                if !disposed { await work(self) }
                moves -= 1
                guard moves == 0 else { return }
                erasures.removeAll()
                closedWindowMove = nil
            }
        }

        private func unerased(_ entries: [TabManager.ClosedTab], key: String? = nil) -> [TabManager.ClosedTab] {
            let ranges = key.flatMap { closedRanges.removeValue(forKey: $0)?.dates } ?? []
            return entries.filter { entry in
                !entry.closed(in: ranges) && !erasures.contains { erased in
                    guard let closedAt = entry.closedAt else { return erased.range == nil }
                    return erased.range?.contains(closedAt) ?? (closedAt <= erased.at)
                }
            }
        }

        /// Storage can stall, so a closed window's lists are never read or decoded on the main actor.
        private func storedLists(of session: TabManager.Session) async -> (TabManager.ClosedWindow, [TabManager.ClosedTab]) {
            let tabs: [TabManager.SavedTab]? = snapshots.pendingValue(forKey: session.tabs)
            let groups: [TabGroup]? = snapshots.pendingValue(forKey: session.groups)
            let closed: [TabManager.ClosedTab]? = snapshots.pendingValue(forKey: session.closed)
            let waiting: [TabManager.ClosedTab]? = snapshots.pendingValue(forKey: TabManager.Session.keptClosed)
            return await SnapshotReader(defaults: defaults).readLists { reader in
                var window = reader.window(session)
                window.tabs = tabs ?? window.tabs
                window.groups = groups ?? window.groups
                window.closed = closed ?? window.closed
                return (window, waiting ?? reader.keptEntries())
            }.0
        }

        func detach(sceneID: String) -> BrowserStore? {
            let current = session(for: storageID(sceneID))
            guard let window = windows.allObjects.first(where: { $0.session.tabs == current.tabs }) else { return nil }
            window.tabManager.persistSession()
            window.parked = true
            window.suspendWorkspace()
            trimBackgroundTabs()
            return window
        }

        func dispose() async {
            disposed = true
            #if XENON_FEATURE_STATS_SYNC
            transferTask?.cancel()
            cloudChanges = nil
            await transferTask?.value
            #endif
            for work in preparingRows.values { work.cancel() }
            updateAdultSites()
            #if XENON_FEATURE_SYNC
            sync.close()
            #endif
            for window in windows.allObjects { retireOwner(of: window.session) }
            _ = await tokenWrite?.value
            await endPrivateSessionIfNeeded()?.value
            siteIcons.clear()
            initialFiltersTask?.cancel()
            shieldUpdate?.task.cancel()
            importing?.cancel()
            await downloads.dispose()
            await articles.dispose()
            await closedWindowMove?.value
            await filterLists.dispose()
            timing?.cancel()
            await totals.finish()
            await snapshots.finish()
        }

        private func retireOwner(of session: TabManager.Session) {
            for window in windows.allObjects where window.session.tabs == session.tabs {
                window.discarded = true
                window.suspendWorkspace()
                windows.remove(window)
            }
            if !disposed { endPrivateSessionIfNeeded() }
        }

        /// A disconnect is temporary. Only UIKit discarding a session retires its state.
        func discard(sceneID: String) {
            // A delayed discard of an older fallback scene must not clear its successor.
            if !supportsMultipleScenes, defaults.string(forKey: Keys.singleScene) != sceneID { return }
            let id = storageID(sceneID)
            let session = session(for: id)
            let window = windows.allObjects.first { $0.session.tabs == session.tabs }
            // iOS can report one closed window twice.
            let known = sceneIDs.remove(id) != nil
            let isLast = !supportsMultipleScenes || sceneIDs.isEmpty
            if known {
                defaults.set(Array(sceneIDs), forKey: Keys.scenes)
                if isLast { defaults.removeObject(forKey: Keys.originalScene) }
            }
            let live = window?.tabManager.closingContents()
            // The last window's tabs come back with the next one, so their files stay.
            let histories = isLast ? [:] : window?.tabManager.handOverHistories() ?? [:]
            movingHistories.merge(histories) { $1 }
            let ranges = closedRanges.removeValue(forKey: session.closed)?.dates ?? []
            let closedAt = Date.now
            retireOwner(of: session)
            move { profile in
                var kept: Set<String> = []
                defer { for tab in histories.keys { profile.movingHistories[tab] = nil } }
                if known {
                    await profile.loadRules()
                    var (closing, waiting) = await profile.storedLists(of: session)
                    guard !profile.disposed else { return }
                    closing.closed.removeAll { $0.closed(in: ranges) }
                    if let live { closing = live(closing) }
                    kept = profile.keep(closing, closedAt: closedAt, isLast: isLast, waiting: waiting)
                }
                for key in session.keys where !kept.contains(key) { profile.snapshots.remove(key) }
                profile.snapshots.updatePicture { try? FileManager.default.removeItem(at: session.file) }
            }
            // iOS can suspend Xenon as soon as this returns.
            (window ?? windows.allObjects.first)?.tabManager.protectChanges()
        }

        /// iOS reports windows closed while Xenon was not running before these have been read.
        private func loadRules() async {
            await restoreSettings?.value
            guard !disposed, flag(PrivacyController.excludeAdultSitesKey) else { return }
            AdultSiteList.setEnabled(true, for: self)
            await AdultSiteList.loading?.value
        }

        /// Returns the keys it saved to, which can be the closed window's own.
        private func keep(_ window: TabManager.ClosedWindow, closedAt: Date, isLast: Bool,
                          waiting: [TabManager.ClosedTab]) -> Set<String> {
            var closing = window
            let excludeAdult = flag(PrivacyController.excludeAdultSitesKey)
            closing.forget { PrivacyController.isUnrecorded($0, manual: unrecordedSites, excludeAdultSites: excludeAdult) }
            closing.closed = unerased(closing.closed)
            let entries = unerased(closing.entries(closedAt: closedAt))
            let gone = window.tabIDs.subtracting(isLast ? closing.tabIDs : [])
            snapshots.editTabHistories { $0.remove(gone) }
            if !isLast, let heir = windows.allObjects.max(by: { $0.recency < $1.recency }) {
                heir.tabManager.receive(entries, closedAt: closedAt, histories: movingHistories)
                return []
            }
            let lists = closing.saved(isLast: isLast, entries: entries,
                                      waiting: isLast ? [] : unerased(waiting, key: TabManager.Session.keptClosed),
                                      in: cachesDirectory)
            for (key, list) in lists {
                closedRanges[key] = nil
                snapshots.save(list, key: key)
            }
            return Set(lists.keys)
        }

        // A damaged list cannot be filtered reliably when the user asks to forget activity.
        func forgetBackup(for key: String) {
            let backup = SnapshotReader.backupKey(key)
            if Keys.library.contains(key) { snapshots.removeLibrary(backup) }
            else if defaults.object(forKey: backup) != nil { defaults.removeObject(forKey: backup) }
        }

        // A rule can reach disk before a window's cleanup. Enforce it at restore too.
        func closedTabs(for key: String, restoring saved: [TabManager.ClosedTab]) -> [TabManager.ClosedTab] {
            let excludeAdult = flag(PrivacyController.excludeAdultSitesKey)
            guard !unrecordedSites.isEmpty || excludeAdult else { return saved }
            forgetBackup(for: key)
            let kept = saved.filter {
                !PrivacyController.isUnrecorded($0.url?.host, manual: unrecordedSites, excludeAdultSites: excludeAdult)
            }
            if kept.count != saved.count { snapshots.save(kept, key: key) }
            return kept
        }

        // Include scenes UIKit hasn't reconnected yet, even if a rule is about to be removed.
        private func editClosedTabs(_ edit: (TabManager) -> Void, disconnected: (String) -> Void) {
            var keys = Set(sceneIDs.map { session(for: $0).closed })
            // Lists that closed windows left for the next one count too.
            let waiting = [TabManager.Session.keptClosed] + (sceneIDs.isEmpty ? [TabManager.Session.original(in: cachesDirectory).closed] : [])
            keys.formUnion(waiting.filter(isSaved))
            for window in windows.allObjects {
                keys.remove(window.session.closed)
                forgetBackup(for: window.session.closed)
                edit(window.tabManager)
            }
            for key in keys {
                forgetBackup(for: key)
                disconnected(key)
            }
        }

        // A full clear or reconnection ends this batch. Even the same dates requested
        // again must start from the new snapshot, never from an earlier read in flight.
        @ObservationIgnored var closedRanges: [String: (id: UUID, dates: [Range<Date>])] = [:]
        @ObservationIgnored private(set) var closedCleanup: Task<Void, Never>?

        func clearClosedTabs(in range: Range<Date>?) -> Bool {
            if moves > 0 { erasures.append((range, .now)) }
            var changed = false
            editClosedTabs { manager in
                if manager.eraseClosed(in: range) { changed = true }
            } disconnected: { key in
                guard let range else {
                    closedRanges[key] = nil
                    snapshots.remove(key)
                    return
                }
                closedRanges[key, default: (UUID(), [])].dates.append(range)
            }
            // A reconnect takes its ranges in begin() and filters its own restore instead.
            if !closedRanges.isEmpty, closedCleanup == nil {
                closedCleanup = Task {
                    defer { closedCleanup = nil }
                    while let (key, batch) = closedRanges.first {
                        let pending: [TabManager.ClosedTab]? = snapshots.pendingValue(forKey: key)
                        let (saved, _) = await SnapshotReader(defaults: defaults).readLists { reader in
                            pending ?? reader.read([TabManager.ClosedTab].self, key: key) ?? []
                        }
                        guard closedRanges[key]?.id == batch.id,
                              let ranges = closedRanges.removeValue(forKey: key)?.dates, !disposed else { continue }
                        let kept = saved.filter { !$0.closed(in: ranges) }
                        if kept.count != saved.count { snapshots.save(kept, key: key) }
                    }
                }
            }
            return changed
        }

        /// Back and Forward of the tabs in windows iOS has closed, until another window lists their pages.
        @ObservationIgnored private var movingHistories: [UUID: BrowserTab.HeldHistory] = [:]

        /// Removes every Back and Forward list with a matching page: of this profile's windows, open or not, and of the
        /// tabs they closed. With no rule all of them go.
        func forgetTabHistories(where matches: (@Sendable ([URL]) -> Bool)? = nil) {
            let forgotten = matches ?? { _ in true }
            for window in windows.allObjects { window.tabManager.forgetHistories(where: forgotten) }
            movingHistories = movingHistories.compactMapValues { $0.unless(forgotten) }
            snapshots.editTabHistories { $0.remove(where: matches) }
        }

        func forgetTabHistories(of records: [WKWebsiteDataRecord]) {
            let sites = records.map(\.displayName)
            forgetTabHistories { pages in
                pages.contains { page in sites.contains { page.host?.isHost(within: $0) == true } }
            }
        }

        /// Whether any page is on an Unrecorded Site, by the rules at the time this is read.
        var holdsUnrecorded: @Sendable ([URL]) -> Bool {
            let (manual, excludeAdult) = (unrecordedSites, flag(PrivacyController.excludeAdultSitesKey))
            return { pages in
                pages.contains { PrivacyController.isUnrecorded($0.host, manual: manual, excludeAdultSites: excludeAdult) }
            }
        }

        func purgeClosedTabs() {
            forgetTabHistories(where: holdsUnrecorded)
            forgetBackup(for: Keys.history)
            editClosedTabs { manager in
                manager.forgetUnrecorded()
            } disconnected: { key in
                let saved = snapshots.pendingValue(forKey: key)
                    ?? BrowserStore.read(defaults, [TabManager.ClosedTab].self, key: key) ?? []
                // Consume a concurrent date edit before the rule can be removed.
                let ranges = closedRanges.removeValue(forKey: key)?.dates ?? []
                let prior = saved.filter { !$0.closed(in: ranges) }
                let kept = closedTabs(for: key, restoring: prior)
                if prior.count != saved.count { snapshots.save(kept, key: key) }
            }
        }

        @ObservationIgnored private(set) var adultSiteUpdate: Task<Void, Never>?

        func updateAdultSites() {
            let enabled = !disposed && flag(PrivacyController.excludeAdultSitesKey)
            if !disposed, !enabled, adultSiteUpdate != nil, hydrateLibrary != nil || AdultSiteList.bundled.current == nil {
                // Opt-out stops filtering new visits immediately. The original read
                // must still finish before we can erase earlier matching visits.
                if pendingAdultPurge == nil {
                    let visits = Dictionary(history.map { ($0.id, $0.visitCount) }, uniquingKeysWith: max)
                    pendingAdultPurge = (visits, [])
                }
                return
            }
            pendingAdultPurge = nil
            adultSiteUpdate?.cancel()
            adultSiteUpdate = nil
            AdultSiteList.setEnabled(enabled, for: self)
            guard enabled, let load = AdultSiteList.loading else { return }
            adultSiteUpdate = Task { [weak self] in
                await load.value
                guard !Task.isCancelled, let self, !disposed else { return }
                reconcileAdultSiteExclusion()
            }
        }

        func purgeUnrecordedIcons() {
            // Until hydration finishes we don't know which files belong to saved pages.
            guard hydrateLibrary == nil else { return }
            siteIcons.purge(manual: unrecordedSites, adult: AdultSiteList.bundled.current,
                            excludeAdult: needsAdultPurge, bookmarks: bookmarks, favorites: shortcuts)
        }

        /// Only keys survive submission. Check both the search site and the no-query home
        /// when a site's recording policy changes, without retaining the submitted URL.
        func purgeUnrecordedBangs() {
            let resolver = BangResolver(bangs: preferences.bangs)
            let purgeAdult = needsAdultPurge
            let later = pendingAdultPurge?.laterBangs
            let count = searchHistory.count
            searchHistory.removeAll { row in
                guard let key = row.bang, let shortcut = resolver[key] else { return false }
                let excludeAdult = purgeAdult && later?.contains(key) != true
                return [shortcut.host, shortcut.homepage.host].contains {
                    PrivacyController.isUnrecorded($0, manual: unrecordedSites, excludeAdultSites: excludeAdult)
                }
            }
            if searchHistory.count != count {
                forgetBackup(for: Keys.searches)
                save(searchHistory, key: Keys.searches)
            }
        }

        func purgeAdultVisits(replay: Bool = true) {
            purgeUnrecordedBangs()
            let list = AdultSiteList.bundled.current
            forgetTotals(matching: replay ? .replay { list?.contains($0) ?? AdultSiteList.hasAdultTLD($0) } : .adult)
            let kept = history.compactMap { afterAdultPurge($0) }
            guard kept != history else { return }
            history = kept
            save(history, key: Keys.history)
        }

        private func afterAdultPurge(_ entry: HistoryEntry) -> HistoryEntry? {
            guard AdultSiteList.matchesBundled(entry.url.host) else { return entry }
            guard let pendingAdultPurge else { return nil }
            guard let earlier = pendingAdultPurge.visits[entry.id] else { return entry }
            guard entry.visitCount > earlier else { return nil }
            return HistoryEntry(id: entry.id, title: entry.title, url: entry.url,
                                lastVisitedAt: entry.lastVisitedAt, visitCount: entry.visitCount - earlier)
        }

        func finishAdultPurge() {
            guard pendingAdultPurge != nil else { return }
            pendingAdultPurge = nil
            adultSiteUpdate = nil
            AdultSiteList.setEnabled(false, for: self)
        }

        private func reconcileAdultSiteExclusion() {
            guard needsAdultPurge else { return }
            if hydrateLibrary == nil {
                purgeAdultVisits()
                purgeUnrecordedIcons()
                for window in windows.allObjects { window.library.invalidateUndo(for: Keys.history) }
            }
            purgeClosedTabs()
            invalidateSuggestions()
            if hydrateLibrary == nil { finishAdultPurge() }
        }

        func invalidateHistory() {
            forgetBackup(for: Keys.history)
            for window in windows.allObjects {
                window.tabManager.cancelLaunchPicture()
                for tab in window.tabManager.tabs {
                    tab.snapshots.clearLaunchPicture()
                    tab.dropWaitingVisit()
                }
                window.library.invalidateUndo(for: Keys.history)
            }
            // The system can reconnect a window that hasn't opened since the previous launch.
            for id in sceneIDs { snapshots.remove(session(for: id).picture) }
            // Include files left by an interrupted discard, after any queued captures.
            snapshots.updatePicture { [cachesDirectory] in
                let files = (try? FileManager.default.contentsOfDirectory(at: cachesDirectory,
                                                                          includingPropertiesForKeys: nil)) ?? []
                for file in files where file.lastPathComponent.hasPrefix("LaunchPicture.") && file.pathExtension == "jpg" {
                    try? FileManager.default.removeItem(at: file)
                }
            }
        }

        func forgetPicture(for session: TabManager.Session) {
            snapshots.remove(session.picture)
            snapshots.updatePicture { try? FileManager.default.removeItem(at: session.file) }
        }

        func updatePrivacy(reload tab: BrowserTab? = nil) {
            for window in windows.allObjects {
                window.privacy.schedulePrivacyUpdate(reload: window.tabManager.tabs.contains(where: { $0 === tab }) ? tab : nil)
            }
        }

        /// Windows join the same generation and keep its result even after WebKit evicts the disk cache.
        func prepareBuiltInRules() async throws {
            let settings = preferences.privacy
            let exceptions = shieldExceptions
            if let update = shieldUpdate, update.settings == settings, update.exceptions == exceptions {
                return try await update.task.value
            }
            shieldUpdate?.task.cancel()
            let task = Task {
                // WebKit persists compiled rules. Only saved exceptions may enter the compiler.
                let (json, base) = try await Task.detached(priority: .userInitiated) {
                    let json = try ContentBlockerRuleGenerator.makeJSON(settings: settings, exceptions: Array(exceptions))
                    let base = exceptions.isEmpty ? json : try ContentBlockerRuleGenerator.makeJSON(settings: settings)
                    return (json, base)
                }.value
                try Task.checkCancellation()
                guard currentRuleJSON != json else { return }
                let regular: WKContentRuleList? = if let json { try await filterLists.builtInRules(json) } else { nil }
                try Task.checkCancellation()
                let privateList: WKContentRuleList?
                if json == base {
                    privateList = regular
                } else if let base {
                    privateList = try await filterLists.builtInRules(base, baseOnly: true)
                } else {
                    privateList = nil
                }
                try Task.checkCancellation()
                guard !disposed, settings == preferences.privacy, exceptions == shieldExceptions else { throw CancellationError() }
                currentRuleList = regular
                privateRuleList = privateList
                currentRuleJSON = json
            }
            shieldUpdate = (settings, exceptions, task)
            do {
                try await task.value
            } catch {
                if shieldUpdate?.task == task { shieldUpdate = nil }
                throw error
            }
        }

        // Drop disabled sources immediately, even while a replacement is being compiled or after a failed update.
        func applyFilters() {
            activeFilters = filterLists.activeRules(filters, settings: preferences.privacy)
            for window in windows.allObjects where window.privacy.rulesReady {
                window.privacy.applyPrivacyToTabs()
            }
        }

        /// A switch kept directly in defaults. Views observe the revision, since they cannot observe defaults.
        func flag(_ key: String, unset: Bool = false) -> Bool {
            _ = defaultsRevision
            return defaults.object(forKey: key) == nil ? unset : defaults.bool(forKey: key)
        }

        func setFlag(_ enabled: Bool, _ key: String) {
            defaults.set(enabled, forKey: key)
            defaultsRevision += 1
        }

        func offersDesktop(for page: URL?, choice: Bool?, folds: Bool, layout: ToolbarLayout, isPrivate: Bool) -> Bool {
            desktopSites.offers(for: page, choice: choice, folds: folds, layout: layout, isPrivate: isPrivate,
                                retired: flag(DesktopSites.retiredKey))
        }

        func declineDesktop(for page: URL?) {
            desktopSites.decline(page, in: defaults)
            defaultsRevision += 1
        }

        func invalidateSuggestions() {
            for window in windows.allObjects { window.library.invalidateSuggestions() }
        }
    }

    // Each owner lives as long as its window and refers back to it unowned. Hold the window in a constant before
    // calling an owner. Work that suspends does so itself, so closing the window cannot free it under a task.
    @ObservationIgnored private(set) lazy var tabManager = TabManager(browser: self)
    @ObservationIgnored private(set) lazy var library = LibraryStore(browser: self)
    @ObservationIgnored private(set) lazy var privacy = PrivacyController(browser: self)

    /// Takes a fading picture of the previous theme off the window in the same turn, before a page it must not
    /// cover can be drawn.
    @ObservationIgnored var endBlend: (() -> Void)?
    private var deferredHighlights = false

    var canOfferHighlights: Bool {
        !profile.updates.highlights.isEmpty && profile.updates.highlightWindow == nil && !deferredHighlights &&
            !profile.needsWalkthrough && !showsWalkthrough && !isBackgrounded && !retired &&
            pendingEntry == nil && tabManager.startPageReady &&
            tabManager.selectedTab?.isPrivate == false && tabManager.splitTab?.isPrivate != true
    }

    // Reserve on the main actor. Another root may have observed eligibility in the same render.
    func beginHighlights() -> Bool {
        guard canOfferHighlights else { return false }
        profile.updates.highlightWindow = ObjectIdentifier(self)
        return true
    }

    func deferHighlights() {
        deferredHighlights = true
        if profile.updates.highlightWindow == ObjectIdentifier(self) { profile.updates.highlightWindow = nil }
    }

    func dismissHighlights() {
        guard profile.updates.highlightWindow == ObjectIdentifier(self) else { return }
        profile.updates.acknowledgeHighlights()
    }

    var showsWalkthrough = false {
        didSet {
            if oldValue && !showsWalkthrough { defaults.set(true, forKey: Keys.walkthroughSeen) }
        }
    }

    let profile: Profile
    /// The layout the whole window uses, for tabs without a pane too. The root view keeps it current.
    var layout = ToolbarLayout.compact {
        didSet { if layout != oldValue { tabManager.displayedTabs.forEach { $0.followWindowLayout() } } }
    }
    var hasPendingUpdate: Bool { profile.updates.owesNotes || !profile.updates.highlights.isEmpty }
    static let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    /// The catalog apps iOS reports installed.
    private var scannedApps: Set<String>?
    var installedApps: Set<String> { scannedApps ?? [] }
    /// Apps that iOS was not asked about and that did not take a link. Forgotten when Xenon comes back to the front.
    @ObservationIgnored private var missingApps: Set<String> = []
    private let defaults: UserDefaults
    let session: TabManager.Session
    private(set) var discarded = false
    private var parked = false
    /// Discarded for good, or parked while its scene shows another profile. Neither may change what is saved.
    var retired: Bool { discarded || parked }

    private func suspendWorkspace() {
        noteBackgrounding()
        // A switch can resume this same worker before rule lookup returns.
        // Only permanent retirement can cancel its pending update.
        if discarded { privacy.cancelUpdate() }
        appScan?.cancel()
        deferHighlights()
        for tab in tabManager.tabs {
            tab.downloads = nil
            tab.endPageInteraction()
            // A parked tab still owns its navigation. Cancelling here can
            // strand the first document or cause WebKit to request it twice.
            if discarded { tab.loadedWebView?.stopLoading() }
        }
        library.revokeUndo()
        tabManager.cancelLaunchPicture()
        pendingEntry = nil
        deferredEntry = nil
        handoffTab = nil
        haptics.connect(to: nil)
    }

    private(set) var covered = false

    func coverProfile() {
        covered = true
        tabManager.cancelLaunchPicture()
        profile.forgetPicture(for: session)
        noteBackgrounding()
        library.invalidateSuggestions()
        for tab in tabManager.tabs {
            tab.endPageInteraction()
            tab.snapshots.clearPagePreview()
            tab.snapshots.clearLaunchPicture()
        }
    }

    func uncoverProfile() { covered = false }

    func resumeWorkspace() {
        guard !discarded else { return }
        parked = false
        leftAt = nil
        for tab in tabManager.tabs { tab.downloads = profile.downloads(for: tab) }
        // Closing the last tab leaves the overview open until we leave this
        // profile. Resume on a start page before the window takes the store.
        if tabManager.tabs.isEmpty { tabManager.insertTab().wantsAddressFocus = false }
        privacy.schedulePrivacyUpdate()
    }

    @ObservationIgnored private var leftAt: Date?
    @ObservationIgnored private var lastActiveAt = Date.distantPast
    private(set) var isBackgrounded = false
    /// Orders windows by use: one on screen, then one in the background, then one showing another profile.
    fileprivate var recency: (Int, Date) { (parked ? 0 : isBackgrounded ? 1 : 2, lastActiveAt) }
    /// A different system ID can take over the single window. A disk snapshot cannot
    /// carry an active document, an unfinished restore, an edit or a private pane.
    private var needsLiveHandoff: Bool {
        tabManager.restoreSession != nil || tabManager.splitTabID != nil || leftAt != nil ||
            tabManager.tabs.contains { $0.loadedWebView != nil || $0.isPrivate || $0.editingAddress || $0.wantsAddressFocus }
    }

    @ObservationIgnored private var appScan: Task<Void, Never>?
    @ObservationIgnored private var activation: Task<Void, Never>?

    fileprivate init(session: TabManager.Session, profile: Profile) {
        self.profile = profile
        self.session = session
        let defaults = profile.defaults
        self.defaults = defaults
        haptics = BrowserHaptics(defaults: defaults)
        profile.windows.add(self)
        tabManager.begin()
        guard !profile.started else { return }
        profile.started = true
        showsWalkthrough = profile.needsWalkthrough
        profile.readLibrary()
        let kagiSession = profile.kagiSession
        profile.loadToken = Task {
            let token = await kagiSession.read()
            guard !profile.disposed else { return }
            profile.kagiToken = token
            profile.loadToken = nil
            for window in profile.windows.allObjects {
                for tab in window.tabManager.tabs where tab.isPrivate { tab.resumePendingLoad() }
            }
        }
    }

    func prepareDefaultBrowserOffer(in tab: BrowserTab, isVisible: () -> Bool) async {
        // The temporary start tab may be replaced by a restored website.
        await tabManager.restoreSession?.value
        guard !Task.isCancelled, !hasPendingUpdate, tabManager.selectedTab === tab || tabManager.splitTab === tab else { return }
        await profile.defaultBrowser.prepareOffer(isPrivate: tab.isPrivate, owesNotes: profile.updates.owesNotes, isVisible: isVisible())
    }

    func openDefaultApps() {
        Task {
            await profile.defaultBrowser.openSettings {
                guard let url = URL(string: UIApplication.openDefaultApplicationsSettingsURLString) else { return false }
                return await UIApplication.shared.open(url)
            }
        }
    }

    var interruptedSession: UUID?

    func navigate(_ input: String, in tab: BrowserTab) {
        openInput(input, in: tab)
    }

    func search(_ input: String, in tab: BrowserTab) {
        openInput(input, in: tab, searchOnly: true)
    }

    func openSavedLink(_ input: String, in tab: BrowserTab) {
        openInput(input, in: tab, savedLink: true)
    }

    /// A direct address can open immediately. A profile can override even a built-in bang,
    /// so defer search destinations until the profile is known, without blocking Return.
    private func openInput(_ input: String, in tab: BrowserTab, savedLink: Bool = false, searchOnly: Bool = false) {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        tab.pendingProviderSearch = nil
        if !searchOnly, !savedLink, defaults.bool(forKey: ToolbarOptions.addressSignInKey),
           let login = BrowserAddressResolver.signInAddress(text) {
            let credential = URLCredential(user: login.user, password: login.password, persistence: .none)
            submit(login.url, input: nil, query: nil, in: tab, prefersBundled: false, signIn: credential)
            return
        }
        let resolved = searchOnly ? nil : BrowserAddressResolver(savedLink: savedLink, bangs: profile.preferences.bangs)
            .resolveDetailed(text, allowSearch: false)
        if profile.restoreSettings != nil, resolved == nil || (!savedLink && resolved?.kind != .direct) {
            tab.pendingProviderSearch = (input, savedLink, searchOnly)
            return
        }
        let destination = resolved?.url
        var bang: String?
        if case .bang(let key, _) = resolved?.kind {
            count(.bang(key), in: tab, at: destination)
            if !savedLink { bang = key }
        }
        let query = destination == nil ? text : nil
        let address = searchOnly ? text : input
        guard let url = destination ?? searchURL(for: text, in: tab, typed: !searchOnly && !savedLink) else { return }
        submit(url, input: address, query: query, in: tab, prefersBundled: !searchOnly, savedLink: savedLink, bang: bang)
    }

    /// No provider receives an address with sign-in details, so its tab says why nothing opened.
    /// Only an address `typed` to be opened can follow the setting.
    private func searchURL(for text: String, in tab: BrowserTab, typed: Bool) -> URL? {
        let url = profile.preferences.searchEngine.searchURL(for: text)
        if url == nil { tab.refusedAddress = (UUID(), typed && BrowserAddressResolver.signInAddress(text) != nil) }
        return url
    }

    /// The saved settings now say how to open what the tabs only showed or kept until then.
    private func resumeHeldAddresses() {
        for tab in tabManager.tabs {
            let search = tab.pendingProviderSearch
            tab.pendingProviderSearch = nil
            tab.cleanHeldLoad()
            guard !retired, !covered, !privacy.isLocked(tab) else {
                tab.incomingLink = nil
                continue
            }
            if let search {
                openInput(search.input, in: tab, savedLink: search.savedLink, searchOnly: search.searchOnly)
            } else if let link = tab.incomingLink {
                resumeIncoming(link, in: tab)
            }
        }
    }

    private func submit(_ url: URL, input: String?, query: String?, in tab: BrowserTab,
                        prefersBundled: Bool, savedLink: Bool = false, routed: Bool = false,
                        signIn: URLCredential? = nil, bang: String? = nil) {
        if !routed, requestProfile(for: url, from: tab, input: input, query: query, prefersBundled: prefersBundled,
                                   signIn: signIn, bang: bang) {
            return
        }
        let tab = savedLink ? resolveTargetTab(preferring: tab, routed: url) : tab
        if let bang, !privacy.isUnrecorded(url), holds(tab) {
            library.rememberSearch(bang, in: tab, isBang: true)
        }
        if let query {
            library.rememberSearch(query, in: tab)
            let engine = profile.preferences.searchEngine
            count(.search(engine: engine.isBuiltIn ? engine.id : "custom"), in: tab, at: url)
        }
        tab.load(url, prefersBundled: prefersBundled, addressInput: input, searchQuery: query, routed: true)
        // Loading may have removed tracking parameters, so match the address the tab is opening.
        if let signIn, let destination = tab.url { tab.dialogs.addressSignIn = (destination, signIn) }
    }

    /// Opens what changed in the running version offline-first from the bundled changelog when present,
    /// settling the offer: in `tab` when taken up on that tab's start page, which in a split view need not be
    /// the tab in front. Kept separate from `open(_:)` so incoming system links always load directly from the site.
    func showReleaseNotes(in tab: BrowserTab? = nil, focusing note: String? = nil) {
        self[editing: \.updates.owesNotes] = false
        let page = ReleaseNotes.page(Self.version)
        let target: BrowserTab
        let source: String
        if let tab {
            target = tab
            source = "explicitTab"
        } else if let selected = tabManager.selectedTab, selected.url == nil, !selected.isPrivate {
            target = selected
            source = "reusedStartTab"
        } else {
            target = tabManager.insertTab()
            source = "newTab"
        }
        let shields = profile.preferences.privacy
        let darkChoice = defaults.string(forKey: BrowserTab.darkPagesKey) ?? DarkPageMode.off.rawValue
        let clearCameraFolded = defaults.object(forKey: ToolbarOptions.clearCameraKey) as? Bool
            ?? ToolbarOptions.clearCameraFoldedDefault
        let clearCameraOpen = defaults.object(forKey: ToolbarOptions.clearCameraOpenKey) as? Bool
            ?? ToolbarOptions.clearCameraOpenDefault
        DiagnosticLog.record("showReleaseNotes source=\(source) tab[\(target.shortID)] tabs=\(tabManager.tabs.count) split=\(tabManager.splitTabID != nil) shields=\(shields.shieldLevel.rawValue) blockScripts=\(shields.blockScripts) darkPages=\(darkChoice) clearCamera=\(clearCameraFolded)/\(clearCameraOpen) excepted=\(privacy.isExcepted("xenonbrowser.com")) siteSettings=\(privacy.site(for: page))")
        target.wantsAddressFocus = false
        target.load(page, prefersBundled: true, routed: note != nil)
        target.focusedReportNote = note
    }

    var handoffTab: UUID?
    /// A keyboard command for the screen in front: Settings, or a new tab on the page the tab overview shows.
    var screenCommand: BrowserCommand?
    var requestedReportFix: UUID?
    /// A followed report whose fix didn’t work, waiting for the window to open a new one like it.
    var stillHappeningReport: FollowedReport?
    /// An address waiting for the window to open it.
    struct Entry: Equatable {
        // Two consecutive requests for the same address are distinct SwiftUI changes.
        let id = UUID()
        let url: URL
        /// Whether a link outside Xenon led here, so Open Links in Apps decides where it goes.
        var incoming = false

        static func canRequestProfile(for url: URL) -> Bool {
            BrowserEntry.web(url) || url == BrowserEntry.link("new") || url == BrowserEntry.link("search")
        }
    }

    var pendingEntry: Entry?
    @ObservationIgnored private var deferredEntry: Entry?

    /// Always Open Private Tabs skips profile routing. Only a web link can follow a switch,
    /// never a saved item's identifier or a share receipt.
    var linkForProfileSwitch: Entry? {
        let incoming = pendingEntry?.incoming == true ? pendingEntry : nil
        guard let entry = deferredEntry ?? incoming, BrowserEntry.web(entry.url) else { return nil }
        return Entry(url: Kagi.withoutToken(entry.url), incoming: entry.incoming)
    }

    @ObservationIgnored weak var profiles: BrowserProfiles?
    @ObservationIgnored var profileScene = ""
    struct ProfilePrompt: Identifiable {
        let id = UUID()
        let target: BrowserProfiles.Identity
        let url: URL
        let explicit: Bool
        let sourceID: UUID?
        let newWindow: Bool
        let input: String?
        let query: String?
        let prefersBundled: Bool
        /// Asked by Open in New Tab or a drop on Tabs: keeping it here adds a tab, never reusing the start page.
        let newTab: Bool
        let incoming: Bool
        /// Sign-in details typed with the address. Only this profile may use them, so `entry` leaves them out.
        let signIn: URLCredential?
        let bang: String?
        var entry: Entry { Entry(url: url, incoming: incoming) }
    }

    var profilePrompt: ProfilePrompt?

    /// Decide before touching a tab, the history, or a WebKit request. An accepted
    /// switch hands the destination a URL alone, never the source request.
    @discardableResult
    func requestProfile(for url: URL, from tab: BrowserTab? = nil,
                        explicit: BrowserProfiles.Identity? = nil, newWindow: Bool = false,
                        input: String? = nil, query: String? = nil, prefersBundled: Bool = false,
                        newTab: Bool = false, incoming: Bool = false, signIn: URLCredential? = nil, bang: String? = nil) -> Bool {
        guard !retired, let profiles, profiles.hasAlternatives,
              tab?.isPrivate != true, !privacy.alwaysOpenPrivateTabs,
              Entry.canRequestProfile(for: url)
        else { return false }
        // A covered window has not consented to any route. A fresh external
        // address waits for the lock. Late page callbacks cannot queue a switch.
        if covered || isBackgrounded || profiles.isLocked(profileScene) {
            if tab == nil { deferredEntry = Entry(url: url, incoming: incoming) }
            return true
        }
        if let tab, !tabManager.tabs.contains(where: { $0 === tab }) { return false }
        if profilePrompt != nil { profilePrompt = nil }
        guard let target = explicit ?? profiles.destination(for: url, in: profileScene),
              target.id != profile.id else { return false }
        profilePrompt = ProfilePrompt(target: target, url: Kagi.withoutToken(url), explicit: explicit != nil,
                                      sourceID: tab?.id, newWindow: newWindow, input: input, query: query,
                                      prefersBundled: prefersBundled, newTab: newTab, incoming: incoming,
                                      signIn: signIn, bang: bang)
        return true
    }

    func openHere(_ prompt: ProfilePrompt) {
        guard !covered, !retired, profiles?.isLocked(profileScene) == false else { return }
        if prompt.newTab {
            tabManager.newTab(isPrivate: privacy.alwaysOpenPrivateTabs, url: prompt.url, routed: true)
            return
        }
        guard let id = prompt.sourceID, !prompt.newWindow else {
            pendingEntry = prompt.entry
            return
        }
        guard let source = tabManager.tabs.first(where: { $0.id == id }), !source.isPrivate, !privacy.isLocked(source) else { return }
        submit(prompt.url, input: prompt.input, query: prompt.query, in: source,
               prefersBundled: prompt.prefersBundled, routed: true, signIn: prompt.signIn, bang: prompt.bang)
    }

    var libraryDestination: BrowserSheet?

    private func showLibrary(_ destination: BrowserSheet) {
        if tabManager.selectedTab == nil || (!privacy.alwaysOpenPrivateTabs && tabManager.selectedTab?.isPrivate == true) {
            tabManager.insertTab(isPrivate: privacy.alwaysOpenPrivateTabs)
        }
        libraryDestination = destination
    }

    /// The launch placeholder retires as the restored tabs arrive. Present against the surviving tab.
    private func showRestoredLibrary(_ destination: BrowserSheet) {
        guard let restoreSession = tabManager.restoreSession else { return showLibrary(destination) }
        Task {
            await restoreSession.value
            if !retired { showLibrary(destination) }
        }
    }

    /// Single chokepoint for external links, widgets, Shortcuts, action extensions, and saved library pages.
    @discardableResult
    func openLink(_ url: URL, in tab: BrowserTab? = nil, prefersBundled: Bool = false, routed: Bool = false) -> BrowserTab {
        if !routed, requestProfile(for: url, from: tab, prefersBundled: prefersBundled) {
            return tab ?? tabManager.selectedTab ?? tabManager.insertTab()
        }
        let target = resolveTargetTab(preferring: tab, routed: url)
        target.load(url, prefersBundled: prefersBundled, routed: true)
        return target
    }

    /// The tab a link opens in: `tab` while it can take one, else the empty start tab in front, else a new tab.
    /// Always Open Private Tabs rules out regular and locked tabs. `url` has already passed `requestProfile`. A
    /// new tab starts on it, so its page process waits until the tab is displayed.
    private func resolveTargetTab(preferring tab: BrowserTab?, routed url: URL) -> BrowserTab {
        let isPrivate = privacy.alwaysOpenPrivateTabs
        func takesLink(_ tab: BrowserTab) -> Bool { !isPrivate || (tab.isPrivate && !privacy.isLocked(tab)) }
        let target: BrowserTab
        if let tab, takesLink(tab), tabManager.tabs.contains(where: { $0 === tab }) {
            target = tab
        } else if let selected = tabManager.selectedTab, selected.url == nil, selected.isPrivate == isPrivate, takesLink(selected) {
            target = selected
        } else {
            return tabManager.insertTab(isPrivate: isPrivate, url: url, unlockIfLocked: true)
        }
        // Reusing a tab makes no selection change. Reveal its pane even when the split no longer fits.
        tabManager.activatePane(target)
        target.wantsAddressFocus = false
        return target
    }

    /// Adds to the browsing totals, unless the tab is private or the page, by default the tab's own, is unrecorded.
    func count(_ event: BrowsingTotals.Event, in tab: BrowserTab, at page: URL? = nil) {
        guard !retired, !tab.isPrivate, !privacy.isUnrecorded(page ?? tab.url) else { return }
        profile.count(event)
    }

    /// Whether time now is time spent on a page that may be counted.
    var showsCountedPage: Bool {
        guard !retired, !covered, !isBackgrounded else { return false }
        return [tabManager.selectedTab, tabManager.splitTab].contains { tab in
            guard let tab, !tab.isPrivate, let url = tab.url else { return false }
            return url.isHTTPOrHTTPS && !privacy.isUnrecorded(url)
        }
    }

    func handoffURL(for tab: BrowserTab) -> URL? {
        guard !retired, profile.ownsSystemActivity, !profile.hidesSystemActivity, tabManager.tabs.contains(where: { $0 === tab }) else { return nil }
        return tab.continuationURL
    }

    private func openSaved(_ id: UUID, in collection: BrowserEntry.Collection) {
        if let hydration = profile.hydrateLibrary {
            Task { [weak self] in
                await hydration.value
                self?.openSaved(id, in: collection)
            }
            return
        }
        guard !retired else { return }
        let page: URL? = switch collection {
        case .favorite:
            profile.shortcuts.first { $0.id == id }.flatMap { BrowserAddressResolver.resolveSaved($0.address, preferences: profile.preferences) }
        case .bookmark: profile.bookmarks.first { $0.id == id }?.url
        case .reading: profile.readingList.first { $0.id == id }?.url
        }
        if let page, BrowserEntry.web(page) { open(page) }
    }

    /// Opens what the window was waiting to show. A link from outside Xenon first follows the choice saved for its
    /// site in Open Links in Apps. Without a saved choice it loads, since the person already chose this browser.
    @discardableResult
    func open(_ entry: Entry) -> Task<Void, Never>? {
        if entry.incoming, !retired, !covered, profile.restoreSettings != nil, BrowserEntry.web(entry.url) {
            // Only a window in front may open another app. Coming back opens the entry again.
            guard !isBackgrounded else {
                deferredEntry = entry
                return nil
            }
            leftAt = nil
            openLink(entry.url, routed: true).incomingLink = entry.url
            return nil
        }
        let url = privacy.cleanLink(entry.url, isPrivate: privacy.alwaysOpenPrivateTabs)
        guard entry.incoming, !retired, !covered, BrowserEntry.web(url),
              let choice = profile.linkRules.policy(for: url).rule?.choice, choice != .deny else {
            open(entry.url, routed: true)
            return nil
        }
        if choice == .ask {
            leftAt = nil
            return ask(about: url, in: openLink(entry.url, routed: true))
        }
        return Task {
            // iOS opens another app only from a window in front, which can change during the wait.
            let taken = await handIncoming(url) { !isBackgrounded }
            guard !retired, taken != true else { return }
            if taken == nil { deferredEntry = entry } else { pendingEntry = Entry(url: entry.url) }
        }
    }

    private func ask(about url: URL, in tab: BrowserTab) -> Task<Void, Never> {
        findInstalledApps()
        return Task {
            await appScan?.value
            guard !retired, holds(tab), case .ask(let prompt) = linkVerdict(for: url), prompt.concerns(tab.url) else { return }
            tab.linkPrompt = prompt
        }
    }

    /// Whether the app chosen for an incoming link's site took it. Nil when nobody `wanted` that any more.
    private func handIncoming(_ url: URL, while wanted: () -> Bool) async -> Bool? {
        if scannedApps == nil { findInstalledApps() }
        // The scan loads the catalog off the main actor before probing installed apps.
        await appScan?.value
        guard !retired else { return nil }
        let verdict = linkVerdict(for: url)
        var page: URL?
        if case .open(let app) = verdict { page = await self.page(for: url, in: app) }
        guard !retired, wanted() else { return nil }
        // Another window can change the choice during the wait.
        guard let page, case .open(let app) = verdict, linkVerdict(for: url) == verdict else { return false }
        return await profile.handIncoming(page, to: app)
    }

    /// `tab` has shown the link's address without loading it. The choice saved for its site can now be followed.
    private func resumeIncoming(_ link: URL, in tab: BrowserTab) {
        let url = privacy.cleanLink(link, isPrivate: tab.isPrivate)
        let choice = profile.linkRules.policy(for: url).rule?.choice
        guard choice == .allow else {
            tab.keepIncomingLink()
            if choice == .ask { _ = ask(about: url, in: tab) } else { count(.tally(.linksReceived), in: tab, at: url) }
            return
        }
        let address = tab.url
        Task {
            let taken = await handIncoming(url) {
                tab.incomingLink != nil && isDisplayed(tab) && !privacy.isLocked(tab)
            }
            if taken == true { return await withdraw(tab, from: address) }
            guard tab.incomingLink != nil else { return }
            tab.keepIncomingLink()
            count(.tally(.linksReceived), in: tab, at: url)
        }
    }

    /// An app took the link that `tab` was showing, so the window goes back to the page it was saved on.
    /// The tab stays if the person used it while iOS opened the app.
    private func withdraw(_ tab: BrowserTab, from address: URL?) async {
        guard tab.url == address, !tab.editingAddress, tab.dropHeldLoad() else { return }
        await tabManager.restoreSession?.value
        guard !retired, holds(tab), tab.url == address, !tab.holdsLoad else { return }
        if tabManager.tabs.count == 1 {
            tabManager.insertTab(isPrivate: tab.isPrivate).wantsAddressFocus = false
        } else if tabManager.selectedTab === tab, let front = tabManager.restoredFront {
            tabManager.select(front)
        }
        tabManager.close([tab.id], includingPinned: true, scripted: true)
    }

    /// The page to give `app` for `url`. A person waits for it, so one that takes long to look up counts as none.
    private func page(for url: URL, in app: LinkApp?) async -> URL? {
        guard let app else { return url }
        let redirect = profile.redirect, clock = profile.clock
        let lookup = Task { await app.page(for: url, redirect: redirect) }
        let deadline = Task {
            try await clock.sleep(for: .seconds(3))
            lookup.cancel()
        }
        defer { deadline.cancel() }
        return await lookup.value
    }

    /// Hands a link to `app`, or the page behind one it cannot read. False when there is none, no app took it, or
    /// nobody `wanted` it any more once its page was found.
    private func hand(_ url: URL, to app: LinkApp?, while wanted: @MainActor () -> Bool) async -> Bool {
        guard let page = await page(for: url, in: app), !retired, wanted() else { return false }
        let opened = await profile.handLink(page, app)
        if let app, app.isTried {
            if opened { missingApps.remove(app.name) } else { missingApps.insert(app.name) }
        }
        return opened
    }

    private func linkVerdict(for url: URL) -> LinkVerdict {
        profile.linkRules.verdict(for: url, catalog: LinkApp.prepared ?? [], installed: installedApps,
                                  missing: missingApps)
    }

    /// A web link handed to Xenon by the system opens in a regular tab, in place of an empty start page.
    func open(_ url: URL, routed: Bool = false) {
        guard !retired, !covered else { return }
        if !routed, requestProfile(for: url) { return }
        if let route = BrowserEntry.Route(url: url) {
            leftAt = nil
            switch route {
            case .new, .private, .search:
                let tab = tabManager.insertTab(isPrivate: route == .private || privacy.alwaysOpenPrivateTabs)
                tab.wantsAddressFocus = route == .search
            case .downloads: showRestoredLibrary(.downloads)
            // Saved items and receipts belong to the original profile.
            case _ where !profile.ownsSystemActivity: return
            case .bookmarks: showRestoredLibrary(.bookmarks)
            case .favorites: showRestoredLibrary(.favorites)
            case .readingList: showRestoredLibrary(.reading)
            case .favorite(let id): openSaved(id, in: .favorite)
            case .bookmark(let id): openSaved(id, in: .bookmark)
            case .reading(let id): openSaved(id, in: .reading)
            case .open(let id):
                guard let systemLibrary = profile.systemLibrary else { return }
                Task {
                    if let page = await systemLibrary.redeem(id) { open(page) }
                }
            case .report, .reportItem, .reportDetails: return // BrowserRootView shows a report over the page.
            }
            return
        }
        guard BrowserEntry.web(url) else { return }
        leftAt = nil
        count(.tally(.linksReceived), in: openLink(url, routed: true), at: url)
    }

    /// Keeps the token of a pasted Session Link; `false` when the paste holds none. `nil` forgets it.
    @discardableResult
    func setKagiSession(_ pasted: String?) async -> Bool {
        let token = pasted.flatMap(Kagi.token(from:))
        guard !retired, pasted == nil || token != nil else { return false }
        let saved = await profile.replaceKagiToken(with: token)
        return saved && !retired
    }

    /// Apps come and go while Xenon is away.
    func findInstalledApps() {
        guard appScan == nil else { return }
        appScan = Task {
            _ = await LinkApp.loadedCatalog()
            let found = await profile.scanApps()
            if scannedApps != found { scannedApps = found }
            appScan = nil
        }
    }

    func activate() {
        profile.retrySystemCopies()
        profile.paintWidget(again: true)
        library.importSharedPages()
        findInstalledApps()
        guard activation == nil else { return }
        activation = Task {
            await privacy.refreshFilters()
            await tabManager.readSavedState()
            activation = nil
        }
    }

    /// Opens the link a tab asked about, and with `always` every later link like it. False when
    /// no app took it, or when it is no longer `asked` once the link's page is found.
    func open(_ prompt: LinkPrompt, in app: LinkApp?, always: Bool,
              while asked: @escaping @MainActor () -> Bool = { true }) async -> Bool {
        let before = profile.linkRules
        guard !retired, before.canAnswer(prompt), await hand(prompt.url, to: app, while: asked) else { return false }
        if always, !retired, before.policy(for: prompt.url) == profile.linkRules.policy(for: prompt.url),
           before.sites[prompt.key] == profile.linkRules.sites[prompt.key],
           before.schemes[prompt.key] == profile.linkRules.schemes[prompt.key] {
            profile.linkRules.remember(opens: true, in: app, for: prompt)
        }
        return true
    }

    func noteBackgrounding() {
        profilePrompt = nil
        profile.resignedActive(self)
        if !isBackgrounded, lastActiveAt != .distantPast { lastActiveAt = .now }
        isBackgrounded = true
        deferredHighlights = false
        if leftAt == nil { leftAt = .now }
        privacy.relock()
        for tab in tabManager.tabs { tab.noteBackgrounding() }
    }

    func returnToForeground(at now: Date = .now) {
        guard !retired, !covered else { return }
        profile.becameActive(self)
        lastActiveAt = .now
        let wasBackgrounded = isBackgrounded
        isBackgrounded = false
        if let entry = deferredEntry {
            deferredEntry = nil
            if !requestProfile(for: entry.url, incoming: entry.incoming) { pendingEntry = entry }
        }
        if let leftAt {
            self.leftAt = nil
            let minutes = defaults.integer(forKey: BrowserRootView.startPageAfterKey)
            if deferredEntry == nil, pendingEntry == nil, profilePrompt == nil,
               minutes > 0, now.timeIntervalSince(leftAt) >= Double(minutes) * 60, tabManager.selectedTab?.url != nil {
                tabManager.insertTab()
            }
        }
        if wasBackgrounded {
            missingApps = []
            for tab in tabManager.tabs where tab !== tabManager.selectedTab && tab !== tabManager.splitTab {
                tab.clearBackgroundSuspension()
            }
            tabManager.resumeDisplayedTabs()
            connectionMayHaveReturned()
        }
    }

    func connectionMayHaveReturned() {
        for tab in tabManager.tabs { tab.connectionMayHaveReturned() }
    }

    /// Where the hinge of an iPhone Duo last counted as moved, in degrees.
    @ObservationIgnored private var hingeAngle: Double?
    /// Where it last was.
    @ObservationIgnored private(set) var hinge: Double?

    /// The scene stays active while the device opens or closes. A hinge at rest reports small changes too.
    func noteHinge(from old: Double?, to new: Double?) {
        hinge = new
        if let new {
            profile.noteFold(new)
            leadFold(from: old, to: new)
        }
        guard let new, let last = hingeAngle ?? old else { return hingeAngle = new }
        guard abs(new - last) >= 10 else { return hingeAngle = last }
        hingeAngle = new
        DiagnosticLog.record("hinge \(Int(last)) -> \(Int(new))")
        for tab in tabManager.displayedTabs { tab.noteFolding() }
    }

    /// What a page's pane last was on each display of an iPhone Duo.
    @ObservationIgnored var pageRooms: [BrowserWebView.Room.Key: BrowserWebView.Room] = [:]
    /// Where the page is, and the way up its window had after the last fold from each side.
    @ObservationIgnored var pageSide: BrowserWebView.Room.Side?
    @ObservationIgnored var foldedSides: [BrowserWebView.Room.Side: BrowserWebView.Room.Side] = [:]
    @ObservationIgnored private var foldLead = FoldLead()
    @ObservationIgnored private weak var leadingTab: BrowserTab?
    @ObservationIgnored private var foldRest: Task<Void, Never>?

    /// The page in front starts on its layout for the other display as soon as the hinge moves toward it, well before
    /// the window changes size.
    private func leadFold(from old: Double?, to new: Double) {
        guard let tab = tabManager.selectedTab, let host = tab.pageHost, let window = host.window else { return }
        let closed = ToolbarLayout(window: window.bounds.size) == .compact
        switch foldLead.move(from: old, to: new, closed: closed) {
        case .start:
            guard tabManager.splitTab == nil, host.lead(tab) else { return foldLead.rest() }
            leadingTab = tab
            awaitHingeRest()
        case .moving: awaitHingeRest()
        case .undo: undoLead()
        case nil: break
        }
    }

    private func awaitHingeRest() {
        foldRest?.cancel()
        foldRest = Task { [weak self, clock = profile.clock] in
            do { try await clock.sleep(for: .milliseconds(500)) } catch { return }
            guard !Task.isCancelled, let self else { return }
            foldLead.rest()
            undoLead()
        }
    }

    private func undoLead() {
        foldRest?.cancel()
        guard let tab = leadingTab else { return }
        leadingTab = nil
        guard tab.pageHost?.undoLead() == true else { return }
        // What the pane was told meanwhile waits for an update.
        tab.objectWillChange.send()
    }

    func makeTab(
        id: UUID? = nil,
        url: URL? = nil,
        title: String = BrowserTab.startTitle,
        isPrivate: Bool = false,
        group: UUID? = nil,
        pinned: Bool = false,
        prefersBundled: Bool = false,
        restoring: Bool = false,
        history: BrowserTab.HeldHistory? = nil
    ) -> BrowserTab {
        let destination = restoring ? url : url.map { privacy.cleanLink($0, isPrivate: isPrivate) }
        let tab = BrowserTab(id: id ?? UUID(), url: destination, title: title, isPrivate: isPrivate, group: group,
                             prefersBundled: prefersBundled, restoring: restoring, history: history, defaults: defaults,
                             clock: profile.clock, websiteDataStore: profile.websiteDataStore)
        tab.isPinned = pinned && !isPrivate
        bind(tab)
        if let url, destination != url { tab.count(.tally(.linksCleaned)) }
        return tab
    }

    func bind(_ tab: BrowserTab) {
        tab.host = self
        tab.onEvictionEligibilityChange = { [weak profile] in profile?.trimBackgroundTabs() }
        tab.updates = profile.updates
        tab.downloads = profile.downloads(for: tab)
        tab.siteIcons = profile.siteIcons
        if privacy.rulesReady { privacy.configure(tab) }
    }

    @discardableResult
    func persist<T: Encodable & Sendable>(_ value: T, key: String) -> Bool {
        guard !retired else { return false }
        // Early group and recent-tab edits are merged by restoreMetadata. Saving
        // them first could replace the very snapshot that worker is reading.
        if key == session.groups || key == session.closed, tabManager.restoreMetadata != nil { return true }
        profile.save(value, key: key)
        return true
    }

    /// A window that has retired still reads its profile but no longer changes it.
    subscript<Value>(editing setting: ReferenceWritableKeyPath<Profile, Value>) -> Value {
        get { profile[keyPath: setting] }
        set { if !retired { profile[keyPath: setting] = newValue } }
    }

    nonisolated static func read<T: Decodable>(_ defaults: UserDefaults, _ type: T.Type, key: String) -> T? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    /// A bad row must not discard its neighbors. Scalar settings still decode atomically.
    static func read<Element: Decodable>(_ defaults: UserDefaults, _ type: [Element].Type, key: String) -> [Element]? {
        var reader = SnapshotReader(defaults: defaults)
        let values = reader.read(type, key: key)
        reader.reportDamage()
        return values
    }

    private struct SavedList<Element: Decodable>: Decodable {
        var values: [Element] = []
        var skipped = 0

        init(from decoder: any Decoder) throws {
            var rows = try decoder.unkeyedContainer()
            if let count = rows.count { values.reserveCapacity(count) }
            while !rows.isAtEnd {
                let index = rows.currentIndex
                do {
                    values.append(try rows.decode(Element.self))
                } catch {
                    // JSONDecoder leaves a failed value at the cursor. Advance past the entire value.
                    if rows.currentIndex == index { _ = try rows.superDecoder() }
                    skipped += 1
                }
            }
        }
    }

    struct PastSearch: Codable, Sendable {
        let query: String?
        let bang: String?
        let searchedAt: Date?

        init(_ value: String, isBang: Bool) {
            query = isBang ? nil : value
            bang = isBang ? value : nil
            searchedAt = .now
        }

        /// Both kinds share clearing and storage but never evict or surface as each other.
        static func recent(_ rows: [Self]) -> [Self] {
            var queries = Set<String>(), keys = Set<String>()
            return rows.filter { row in
                if let key = row.bang { return keys.count < 8 && keys.insert(key).inserted }
                guard let query = row.query, queries.count < 30 else { return false }
                return queries.insert(query.lowercased()).inserted
            }
        }

        init(from decoder: Decoder) throws {
            // Old lists were plain strings. A range must never guess their dates.
            if let legacy = try? decoder.singleValueContainer().decode(String.self) {
                query = legacy
                bang = nil
                searchedAt = nil
            } else {
                let row = try decoder.container(keyedBy: CodingKeys.self)
                bang = try row.decodeIfPresent(String.self, forKey: .bang)
                query = bang == nil ? try row.decode(String.self, forKey: .query) : nil
                searchedAt = try row.decodeIfPresent(Date.self, forKey: .searchedAt)
            }
        }
    }

    /// One read batch. Workers return damage alongside decoded values so defaults observers run
    /// on main before restoration can save over an unreadable list.
    struct SnapshotReader: @unchecked Sendable {
        let defaults: UserDefaults
        var migrations: [String: Data] = [:]
        private var damage: [(key: String, skipped: Int, unreadable: Data?)] = []

        init(defaults: UserDefaults) { self.defaults = defaults }

        mutating func read<Element: Decodable>(_ type: [Element].Type, key: String) -> [Element]? {
            guard let data = defaults.data(forKey: key) else { return nil }
            return decode(type, from: data, key: key)
        }

        mutating func decode<Element: Decodable>(_ type: [Element].Type, from data: Data, key: String) -> [Element]? {
            let list = try? JSONDecoder().decode(SavedList<Element>.self, from: data)
            if let list, list.skipped == 0 { return list.values }
            let recovered = list.flatMap { $0.values.isEmpty ? nil : $0.values }
            damage.append((key, list?.skipped ?? 0, recovered == nil ? data : nil))
            return recovered
        }

        func hasDamage(for key: String) -> Bool { damage.contains { $0.key == key } }

        static func backupKey(_ key: String) -> String { key + ".unreadable" }

        @MainActor func reportDamage(excluding excludedKey: String? = nil, snapshots: BrowserSnapshots? = nil) {
            for issue in damage {
                if issue.skipped > 0 {
                    DiagnosticLog.record("Skipped \(issue.skipped) unreadable entries in a saved list")
                } else {
                    DiagnosticLog.record("Could not decode a saved list")
                }
                guard let data = issue.unreadable, issue.key != excludedKey else { continue }
                let backup = Self.backupKey(issue.key)
                if let snapshots, Keys.library.contains(issue.key) {
                    snapshots.preserveLibraryCopy(data, key: backup)
                } else if defaults.object(forKey: backup) == nil {
                    defaults.set(data, forKey: backup)
                }
            }
        }

        struct Settings: Sendable {
            var preferences: BrowserPreferences
            var exclusions: [String]
            var exceptions: [String]
            var searches: [PastSearch]
            var sites: [String: SiteSettings]
            var links: LinkRules
            /// Never read from storage or written to it. Early edits in private tabs build on the saved choices here.
            var privateSites: [String: SiteSettings] = [:]
        }

        mutating func settings() -> Settings {
            Settings(
                preferences: BrowserStore.read(defaults, BrowserPreferences.self, key: Keys.preferences) ?? .init(),
                exclusions: read([String].self, key: Keys.unrecordedSites) ?? [],
                exceptions: read([String].self, key: Keys.shieldExceptions) ?? [],
                searches: read([PastSearch].self, key: Keys.searches) ?? [],
                sites: BrowserStore.read(defaults, [String: SiteSettings].self, key: Keys.sites) ?? [:],
                links: BrowserStore.read(defaults, LinkRules.self, key: Keys.links) ?? .init()
            )
        }

        func readLists<T: Sendable>(_ work: @escaping @Sendable (inout Self) -> T) async -> (T, Self) {
            await offPool { source in
                var reader = source
                let value = work(&reader)
                return (value, reader)
            }
        }

        /// Storage can stall. A read waits on a dispatch thread, never on one Swift concurrency's
        /// fixed pool needs, so a held read cannot keep another window from restoring.
        func offPool<T: Sendable>(_ work: @escaping @Sendable (Self) -> T) async -> T {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async { continuation.resume(returning: work(self)) }
            }
        }
    }

    enum Keys {
        static let singleScene = "browser.singleScene.v1"
        static let scenes = "browser.scenes.v1"
        static let originalScene = "browser.originalScene.v1"
        static let preferences = "browser.preferences.v1"
        static let folders = "browser.bookmarkFolders.v1"
        static let bookmarks = "browser.bookmarks.v1"
        static let history = "browser.history.v1"
        static let unrecordedSites = "browser.unrecordedSites.v1"
        static let shieldExceptions = "browser.shieldExceptions.v1"
        static let shortcuts = "browser.shortcuts.v1"
        static let session = "browser.session.v1"
        static let launchPicture = "browser.launchPicture.v1"
        static let readingList = "browser.readingList.v1"
        static let library: Set<String> = [bookmarks, history, readingList, shortcuts]
        static let recentlyClosed = "browser.recentlyClosed.v1"
        static let groups = "browser.groups.v1"
        static let searches = "browser.searches.v1"
        static let sites = "browser.sites.v1"
        static let links = "browser.links.v1"
        static let version = "xenon.version"
        static let activeSession = "xenon.feedback.activeSession"
        static let feedbackTipSeen = "xenon.feedback.tipSeen"
        static let walkthroughSeen = "xenon.walkthrough.seen"
        static let seenHighlights = "xenon.highlights.seen"
        static let pendingHighlights = "xenon.highlights.pending"
        static let owesNotes = "xenon.notes.owed"
    }
}

extension BrowserTab {
    var set: TabSet { TabSet(isPrivate: isPrivate, group: group) }
}

extension BrowserStore: BrowserTabHost {
    func openInProfile(_ url: URL, from tab: BrowserTab, newWindow: Bool) -> Bool {
        requestProfile(for: url, from: tab, newWindow: newWindow)
    }

    func openInBackground(_ url: URL, from tab: BrowserTab) { tabManager.openInBackground(url, from: tab) }

    func recordNavigation(of tab: BrowserTab, to url: URL, title: String, countsAsVisit: Bool) -> Bool {
        library.recordNavigation(tab: tab, url: url, title: title, countsAsVisit: countsAsVisit)
    }

    func retitleVisit(to url: URL, title: String) { library.retitleVisit(url: url, title: title) }

    func saveHistory(of tab: BrowserTab) { tabManager.saveHistory(of: tab) }

    func withdrawVisit(of tab: BrowserTab, to url: URL, since date: Date) -> Bool {
        library.withdrawVisit(tab: tab, url: url, since: date)
    }

    func openWindow(_ configuration: WKWebViewConfiguration, url: URL, prompt: LinkPrompt?, from tab: BrowserTab) -> WKWebView? {
        tabManager.openWindow(configuration, url: url, prompt: prompt, from: tab)
    }

    func closeWindow(of tab: BrowserTab, returningTo openerID: UUID, forDownload: Bool) {
        guard holds(tab) else { return }
        if forDownload, tab.isPrivate, !profile.hasPrivateTabs(excluding: tab) {
            // The opener closed while the request was pending. Keep a private start page so
            // removing the download window cannot end the session and erase all its files.
            let replacement = tabManager.insertTab(isPrivate: true, select: false)
            privacy.unlock(replacement, inheritingFrom: tab)
        }
        tabManager.close([tab.id], includingPinned: true, returningTo: openerID, scripted: true)
    }

    func handLink(_ url: URL, to app: LinkApp?, from tab: BrowserTab) async -> Bool {
        let departure = tab.departures
        return await hand(url, to: app) { [weak self, weak tab] in
            guard let self, let tab, holds(tab), !privacy.isLocked(tab) else { return false }
            return tab.departures == departure
        }
    }

    func cleanLink(_ url: URL, in tab: BrowserTab) -> URL { privacy.cleanLink(url, isPrivate: tab.isPrivate) }

    func linkVerdict(for url: URL, in tab: BrowserTab) -> LinkVerdict {
        retired ? .stay : linkVerdict(for: url)
    }

    func noteAppFound(for url: URL, from tab: BrowserTab) {
        // With other links allowed, a site whose app took a link is listed so it can be turned off.
        // UIKit may answer after another window changed the rule or this tab closed.
        guard !tab.isPrivate, holds(tab), url.isHTTPOrHTTPS, let host = DomainName.normalize(url.host),
              profile.linkRules.sites[host] == nil, tab.linkVerdict(url) == .open(nil)
        else { return }
        self[editing: \.linkRules].sites[host] = LinkRule(opens: true)
    }

    func siteSettings(for page: URL?, in tab: BrowserTab?) -> SiteSettings { privacy.site(for: page, in: tab) }
    var folds: Bool { profile.flag(BrowserWindow.foldsKey) }
    var usesDesktopWhenWide: Bool { profile.flag(DesktopSites.allSitesKey) }

    func rememberDarkPage(_ choice: Bool?, for page: URL?, in tab: BrowserTab) {
        privacy.updateSite(for: page, in: tab) { $0.darkPage = choice }
    }

    func rememberLocation(_ allowed: Bool, for page: URL?, in tab: BrowserTab) {
        guard !tab.isPrivate else { return }
        privacy.updateSite(for: page, in: tab) { $0.location = allowed }
    }

    var isWaitingForToken: Bool { profile.loadToken != nil }
    var kagiToken: String? { profile.kagiToken }

    func isDisplayed(_ tab: BrowserTab) -> Bool {
        !covered && !retired && (tabManager.selectedTab === tab || tabManager.splitTab === tab)
    }

    func pageAccess(for tab: BrowserTab) -> BrowserTab.PageAccess {
        guard !discarded, !covered, !privacy.isLocked(tab) else { return .locked }
        // A parked tab still belongs to the previous profile, not the scene's new assignment.
        if parked { return .parked }
        return profiles?.isLocked(profileScene) == true ? .locked : .available
    }

    func isExcepted(_ page: URL, in tab: BrowserTab) -> Bool {
        page.host.map { privacy.isExcepted($0, isPrivate: tab.isPrivate) } == true
    }

    func allowsStylesheet(_ address: String, in frame: WKFrameInfo?, of view: WKWebView) async throws -> Bool {
        try await DarkPages.allowsStylesheet(address, in: frame, of: view)
    }

    func holds(_ tab: BrowserTab) -> Bool { tabManager.tabs.contains { $0 === tab } }
}
