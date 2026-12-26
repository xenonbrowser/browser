import Combine
import Foundation
import LocalAuthentication
import UIKit
import XenonCore
import WebKit

@MainActor
final class BrowserStore: ObservableObject {
    @Published private(set) var tabs: [BrowserTab] = [] { didSet { invalidateSuggestions() } }
    /// Only foreground tabs opened by a user action trigger motion and feedback in this window.
    @Published private(set) var tabOpenEvents = 0
    /// One event per manual close, even when a single action closes a whole group.
    @Published private(set) var tabCloseEvents = 0
    let haptics: BrowserHaptics
    /// The tab in front. None when the last tab of the page that was up has been closed: the overview is up then.
    @Published var selectedTabID: UUID? {
        didSet {
            if selectedTabID == nil { splitTabID = nil }
            if let oldValue, oldValue != selectedTabID {
                let left = tabs.first { $0.id == oldValue }
                left?.discardUnusedWebView()
                left?.cancelHiddenPanel()
            }
            if selectedTabID != oldValue, !isBackgrounded, let tab = selectedTab, !isLocked(tab) {
                tab.resumeAfterForeground()
            }
        }
    }
    @Published var splitTabID: UUID? {
        didSet {
            if let oldValue, oldValue != splitTabID { tabs.first { $0.id == oldValue }?.cancelHiddenPanel() }
            if splitTabID != oldValue, !isBackgrounded, let tab = splitTab, !isLocked(tab) {
                tab.resumeAfterForeground()
            }
        }
    }

    /// A version change belongs to the installation. Selecting a different
    /// data store must neither offer the same update nor acknowledge it.
    @MainActor
    final class UpdateNotices: ObservableObject {
        let needsWalkthrough: Bool
        private let defaults: UserDefaults
        let replayHighlights: [ReleaseNotes.Highlight]
        @Published private(set) var highlights: [ReleaseNotes.Highlight]
        @Published var highlightWindow: ObjectIdentifier?
        private var highlightHistory: ReleaseNotes.HighlightHistory

        private func saveHighlights() {
            defaults.set(Array(highlightHistory.seen), forKey: Keys.seenHighlights)
            defaults.set(Array(highlightHistory.pending), forKey: Keys.pendingHighlights)
        }

        func acknowledgeHighlights() {
            highlightHistory.dismiss()
            saveHighlights()
            highlights = []
            highlightWindow = nil
        }

        @Published var owesNotes: Bool { didSet { defaults.set(owesNotes, forKey: Keys.owesNotes) } }

        init(defaults: UserDefaults) {
            self.defaults = defaults
            let last = defaults.string(forKey: Keys.version)
            let legacyInstall = last == nil && defaults.persistentDomain(forName: Bundle.main.bundleIdentifier ?? "")?.isEmpty == false
            // An upgrade has already used Xenon, even if it predates version tracking.
            if defaults.object(forKey: Keys.walkthroughSeen) == nil {
                defaults.set(last != nil || legacyInstall, forKey: Keys.walkthroughSeen)
            }
            let running = BrowserStore.version
            var history = ReleaseNotes.HighlightHistory(
                seen: defaults.stringArray(forKey: Keys.seenHighlights) ?? [],
                pending: defaults.stringArray(forKey: Keys.pendingHighlights) ?? []
            )
            let catalog = ReleaseNotes.highlights.filter {
                $0.preview != .feedback || FeedbackConfiguration.shared.reports?.canEnroll == true
            }
            let pending = history.update(catalog, running: running, last: last, usedBefore: legacyInstall)
            highlightHistory = history
            replayHighlights = ReleaseNotes.replayHighlights(running: running, catalog: catalog)
            #if XENON_DEV && XENON_PREVIEW_HIGHLIGHTS
            // Preview the actual sheet on each cold launch without resetting history or user choices.
            needsWalkthrough = false
            highlights = replayHighlights
            #else
            needsWalkthrough = !defaults.bool(forKey: Keys.walkthroughSeen)
            highlights = pending
            #endif
            if !pending.isEmpty {
                defaults.set(false, forKey: Keys.owesNotes)
            } else if ReleaseNotes.owed(running: running, last: last, usedBefore: legacyInstall) {
                defaults.set(true, forKey: Keys.owesNotes)
            }
            defaults.set(BrowserStore.version, forKey: Keys.version)
            owesNotes = pending.isEmpty && defaults.bool(forKey: Keys.owesNotes)
            saveHighlights()
        }
    }

    /// Library and settings have one writer per profile. A window never copies another
    /// window's tabs or waits for a defaults notification to see an edit.
    /// Observe only the fields each window reads. Synthesizing a Combine publisher
    /// would reflect over the entire profile on the first connection.
    @MainActor @Observable
    final class Profile {
        // Preferences stored directly in UserDefaults still need to notify the other windows.
        let defaultsChanged = ObservableObjectPublisher()
        let windows = NSHashTable<BrowserStore>.weakObjects()
        let folderRenamed = PassthroughSubject<(Bookmark.Path) -> Bookmark.Path, Never>()
        let snapshots: BrowserSnapshots
        let defaultBrowser: DefaultBrowser
        let id: UUID?
        let downloads: DownloadStore
        /// Windows share the downloads, so they also share what has been read out about them.
        let announcer = NoticeAnnouncer()
        let sync: ProfileSync
        fileprivate let articles: OfflineArticles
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
            guard let systemLibrary, hydrateLibrary == nil || hidesSystemActivity else { return }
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
        private var themeChanges: AnyCancellable?

        /// Send the widget a changed theme. `again` retries one that locked storage may have refused.
        func paintWidget(again: Bool = false) {
            guard let systemLibrary, let appearance = widgetAppearance, again || appearance != paintedAppearance else { return }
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
        var purgedAdultSites = false
        var removedDates: [Range<Date>] = []
        var libraryRevision = 0
        let defaults: UserDefaults
        let cachesDirectory: URL
        var started = false
        let needsWalkthrough: Bool
        private var sceneIDs: Set<String>
        var isTestFlight = false
        private(set) var feedbackTipSeen: Bool

        // The marker belongs to the process, even on iPad. Replace it before offering
        // review, so dismissal, submission and another crash all consume the old ID.
        private let activeWindows = NSHashTable<BrowserStore>.weakObjects()
        private var checkedForInterruption = false

        func becameActive(_ window: BrowserStore) {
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
            #if XENON_DEV && XENON_PREVIEW_CRASH
            if let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
               defaults.string(forKey: "xenon.feedback.crashPreviewBuild") != build {
                defaults.set(build, forKey: "xenon.feedback.crashPreviewBuild")
                window.interruptedSession = UUID()
            }
            #endif
        }

        func resignedActive(_ window: BrowserStore) {
            guard activeWindows.contains(window) else { return }
            activeWindows.remove(window)
            if activeWindows.allObjects.isEmpty { endForegroundSession() }
        }

        func endForegroundSession() {
            defaults.removeObject(forKey: Keys.activeSession)
        }

        func acknowledgeFeedbackTip() {
            guard isTestFlight, !feedbackTipSeen else { return }
            feedbackTipSeen = true
            defaults.set(true, forKey: Keys.feedbackTipSeen)
        }

        var preferences: BrowserPreferences {
            didSet {
                snapshots.save(preferences, key: Keys.preferences)
                if preferences.privacy != oldValue.privacy { updatePrivacy() }
                if filtersReady, preferences.privacy.blockAds != oldValue.privacy.blockAds ||
                    preferences.privacy.blockTrackers != oldValue.privacy.blockTrackers {
                    applyFilters()
                    filterLists.rebuild(preferences.privacy)
                }
            }
        }
        var folders: [Bookmark.Path] { didSet { libraryRevision += 1 } }
        var bookmarks: [Bookmark] { didSet { libraryRevision += 1; invalidateSuggestions() } }
        var shortcuts: [QuickLink] { didSet { invalidateSuggestions() } }
        var history: [HistoryEntry] { didSet { invalidateSuggestions() } }
        var readingList: [Bookmark]
        var unrecordedSites: Set<String> { didSet { invalidateSuggestions() } }
        var shieldExceptions: Set<String>
        var pastSearches: [String]
        var siteSettings: [String: SiteSettings]
        var kagiToken: String?
        var linkRules: LinkRules {
            didSet {
                snapshots.save(linkRules, key: Keys.links)
                for window in windows.allObjects {
                    for tab in window.tabs {
                        if let prompt = tab.linkPrompt, !linkRules.canAnswer(prompt) { tab.linkPrompt = nil }
                    }
                }
            }
        }
        let updates: UpdateNotices
        var replayHighlights: [ReleaseNotes.Highlight] { updates.replayHighlights }
        var highlights: [ReleaseNotes.Highlight] { updates.highlights }
        var savingArticles: Set<UUID> = []
        /// Saves whose parser has read the article. A slow machine can take seconds to launch its page process.
        var parsedArticles: Set<UUID> = []
        var failedArticles: Set<UUID> = []

        let supportsMultipleScenes: Bool
        let kagiSession: KagiSession
        let clock: any Clock<Duration>
        let websiteDataStore: WKWebsiteDataStore
        let siteIcons: SiteIcons
        let support: SupportStore
        let filterLists: FilterLists
        var initialFiltersTask: Task<Void, Never>?
        var filtersReady = false
        var filters: [FilterLists.Part] = []
        private(set) var activeFilters: [WKContentRuleList] = []
        let handLink: @MainActor (URL, LinkApp?) async -> Bool
        let redirect: @MainActor (URL) async -> URL?
        /// What the app that took the last link from outside Xenon was given.
        var handedLink: (address: URL, date: Date)?
        let authenticateProfile: @MainActor (String) async -> Bool
        let authenticateOwner: @MainActor (String) async -> Bool

        init(
            id: UUID? = nil,
            updates: UpdateNotices? = nil,
            defaults: UserDefaults = .standard,
            cachesDirectory: URL = .cachesDirectory,
            supportsMultipleScenes: Bool,
            kagiSession: KagiSession = .device,
            clock: any Clock<Duration> = ContinuousClock(),
            websiteDataStore: WKWebsiteDataStore = .default(),
            siteIcons: SiteIcons = .shared,
            support: SupportStore = .shared,
            filterLists: FilterLists? = nil,
            systemLibrary: SystemLibrary? = nil,
            downloads: DownloadStore = DownloadStore(),
            readingDirectory: URL = URL.applicationSupportDirectory.appending(path: "Reading"),
            handLink: @escaping @MainActor (URL, LinkApp?) async -> Bool = LinkApp.hand,
            redirect: @escaping @MainActor (URL) async -> URL? = LinkApp.redirect,
            authenticateOwner: (@MainActor (String) async -> Bool)? = nil
        ) {
            self.id = id
            self.systemLibrary = id == nil ? systemLibrary : nil
            self.downloads = downloads
            articles = OfflineArticles(directory: readingDirectory)
            self.supportsMultipleScenes = supportsMultipleScenes
            self.kagiSession = kagiSession
            self.clock = clock
            self.websiteDataStore = websiteDataStore
            downloads.websiteDataStore = websiteDataStore
            self.siteIcons = siteIcons
            self.support = support
            self.filterLists = filterLists ?? FilterLists(defaults: defaults)
            self.handLink = handLink
            self.redirect = redirect
            self.authenticateOwner = authenticateOwner ?? { await BrowserStore.authenticate($0, ifUnavailable: true) }
            self.authenticateProfile = authenticateOwner ?? { await BrowserStore.authenticate($0, ifUnavailable: false) }
            self.defaults = defaults
            AdultSiteList.preload()
            // The blocker and each tab read the same fallback without overwriting a saved opt-out.
            defaults.register(defaults: [BrowserTab.cookiePopupsKey: BrowserTab.cookiePopupsDefault])
            self.cachesDirectory = cachesDirectory
            sceneIDs = Set(defaults.stringArray(forKey: Keys.scenes) ?? [])
            snapshots = BrowserSnapshots(defaults: defaults)
            sync = ProfileSync(defaults: defaults, snapshots: snapshots)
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
            preferences = BrowserStore.read(defaults, BrowserPreferences.self, key: Keys.preferences) ?? BrowserPreferences()
            folders = []
            bookmarks = []
            readingList = []
            shortcuts = []
            history = []
            let exclusions = Set(BrowserStore.read(defaults, [String].self, key: Keys.unrecordedSites) ?? [])
            unrecordedSites = exclusions
            removedHosts = exclusions
            shieldExceptions = Set(BrowserStore.read(defaults, [String].self, key: Keys.shieldExceptions) ?? [])
            pastSearches = BrowserStore.read(defaults, [String].self, key: Keys.searches) ?? []
            siteSettings = BrowserStore.read(defaults, [String: SiteSettings].self, key: Keys.sites) ?? [:]
            linkRules = BrowserStore.read(defaults, LinkRules.self, key: Keys.links) ?? LinkRules()
            // Nothing is kept before the first launch ends, so anything kept at all means Xenon ran before.
            let notices = updates ?? UpdateNotices(defaults: defaults)
            self.updates = notices
            needsWalkthrough = id == nil && notices.needsWalkthrough
            feedbackTipSeen = defaults.bool(forKey: Keys.feedbackTipSeen)
            Task { [weak self] in
                await AdultSiteList.loading.value
                guard let self, !self.disposed else { return }
                self.reconcileAdultSiteExclusion()
            }
            if self.systemLibrary != nil {
                themeChanges = NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification, object: defaults)
                    .receive(on: DispatchQueue.main)
                    .sink { [weak self] _ in self?.paintWidget() }
                followThemeAccess()
            }
            self.filterLists.didCommit = { [weak self] parts in
                self?.filters = parts
                self?.applyFilters()
            }
        }

        private func session(for id: String) -> Session {
            Session(id: id, original: defaults.string(forKey: Keys.originalScene), directory: cachesDirectory)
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
                if !sameScene { current.relock() }
                return current
            }
            if sceneIDs.insert(id).inserted { defaults.set(Array(sceneIDs), forKey: Keys.scenes) }
            retireOwner(of: session)
            return BrowserStore(session: session, profile: self)
        }

        func detach(sceneID: String) -> BrowserStore? {
            let current = session(for: storageID(sceneID))
            guard let window = windows.allObjects.first(where: { $0.session.tabs == current.tabs }) else { return nil }
            window.persistSession()
            window.parked = true
            window.suspendWorkspace()
            return window
        }

        func dispose() async {
            disposed = true
            for window in windows.allObjects { retireOwner(of: window.session) }
            sync.dispose()
            siteIcons.clear()
            initialFiltersTask?.cancel()
            importing?.cancel()
            await downloads.dispose()
            await articles.dispose()
            await filterLists.dispose()
            await snapshots.finish()
        }

        private func retireOwner(of session: Session) {
            for window in windows.allObjects where window.session.tabs == session.tabs {
                window.discarded = true
                window.suspendWorkspace()
                windows.remove(window)
            }
        }

        /// A disconnect is temporary. Only UIKit discarding a session retires its state.
        func discard(sceneID: String) {
            // A delayed discard of an older fallback scene must not clear its successor.
            if !supportsMultipleScenes, defaults.string(forKey: Keys.singleScene) != sceneID { return }
            let id = storageID(sceneID)
            let session = session(for: id)
            retireOwner(of: session)
            if sceneIDs.remove(id) != nil { defaults.set(Array(sceneIDs), forKey: Keys.scenes) }
            for key in [session.tabs, session.groups, session.closed] { snapshots.remove(key) }
            forgetPicture(for: session)
        }

        // A rule can reach disk before a window's cleanup. Enforce it at restore too.
        func closedTabs(for key: String) -> [ClosedTab] {
            let saved: [ClosedTab] = snapshots.pendingValue(forKey: key)
                ?? BrowserStore.read(defaults, [ClosedTab].self, key: key) ?? []
            let excludeAdult = defaults.bool(forKey: BrowserStore.excludeAdultSitesKey)
            guard !unrecordedSites.isEmpty || excludeAdult else { return saved }
            let kept = saved.filter {
                !BrowserStore.isUnrecorded($0.url?.host, manual: unrecordedSites, excludeAdultSites: excludeAdult)
            }
            if kept.count != saved.count { snapshots.save(kept, key: key) }
            return kept
        }

        // Include scenes UIKit hasn't reconnected yet, even if a rule is about to be removed.
        func purgeClosedTabs() {
            var keys = Set(sceneIDs.map { session(for: $0).closed })
            for window in windows.allObjects {
                let key = window.session.closed
                keys.remove(key)
                let kept = window.recentlyClosed.filter { !window.isUnrecorded($0.url) }
                if kept.count != window.recentlyClosed.count {
                    window.recentlyClosed = kept
                    snapshots.save(kept, key: key)
                }
            }
            for key in keys { _ = closedTabs(for: key) }
        }

        func reconcileAdultSiteExclusion() {
            guard defaults.bool(forKey: BrowserStore.excludeAdultSitesKey) else { return }
            if hydrateLibrary == nil {
                let before = history.count
                history.removeAll { AdultSiteList.matchesBundled($0.url.host) }
                if history.count != before {
                    snapshots.save(history, key: Keys.history)
                }
                for window in windows.allObjects { window.invalidateUndo(for: Keys.history) }
            }
            purgeClosedTabs()
            invalidateSuggestions()
        }

        func invalidateHistory() {
            for window in windows.allObjects {
                window.launchPictureRequest = UUID()
                for tab in window.tabs { tab.clearLaunchPicture() }
                window.invalidateUndo(for: Keys.history)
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

        fileprivate func forgetPicture(for session: Session) {
            snapshots.remove(session.picture)
            snapshots.updatePicture { try? FileManager.default.removeItem(at: session.file) }
        }

        func updatePrivacy(reload tab: BrowserTab? = nil) {
            for window in windows.allObjects {
                window.schedulePrivacyUpdate(reload: window.tabs.contains(where: { $0 === tab }) ? tab : nil)
            }
        }

        // Drop disabled sources immediately, even while a replacement is being compiled or after a failed update.
        func applyFilters() {
            activeFilters = filterLists.activeRules(filters, settings: preferences.privacy)
            for window in windows.allObjects where window.rulesReady {
                window.applyPrivacyToTabs()
            }
        }

        func invalidateSuggestions() {
            for window in windows.allObjects { window.invalidateSuggestions() }
        }
    }

    @Published private var deferredHighlights = false

    var canOfferHighlights: Bool {
        !profile.highlights.isEmpty && profile.updates.highlightWindow == nil && !deferredHighlights &&
            !profile.needsWalkthrough && !showsWalkthrough && !isBackgrounded && !retired &&
            pendingEntry == nil && startPageReady && selectedTab?.isPrivate == false && splitTab?.isPrivate != true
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

    @Published var showsWalkthrough = false {
        didSet {
            if oldValue && !showsWalkthrough { defaults.set(true, forKey: Keys.walkthroughSeen) }
        }
    }
    let profile: Profile
    private var profileChanges: AnyCancellable?
    private var snapshots: BrowserSnapshots { profile.snapshots }
    var defaultBrowser: DefaultBrowser { profile.defaultBrowser }
    var downloads: DownloadStore { profile.downloads }
    var preferences: BrowserPreferences {
        get { profile.preferences }
        set { if !retired { profile.preferences = newValue } }
    }
    private(set) var folders: [Bookmark.Path] {
        get { profile.folders }
        set { profile.folders = newValue }
    }
    private(set) var bookmarks: [Bookmark] {
        get { profile.bookmarks }
        set { profile.bookmarks = newValue }
    }
    private(set) var shortcuts: [QuickLink] {
        get { profile.shortcuts }
        set { profile.shortcuts = newValue }
    }
    private(set) var history: [HistoryEntry] {
        get { profile.history }
        set { profile.history = newValue }
    }
    private(set) var readingList: [Bookmark] {
        get { profile.readingList }
        set { profile.readingList = newValue }
    }
    private(set) var shieldExceptions: Set<String> {
        get { profile.shieldExceptions }
        set { profile.shieldExceptions = newValue }
    }
    private(set) var pastSearches: [String] {
        get { profile.pastSearches }
        set { profile.pastSearches = newValue }
    }
    private(set) var siteSettings: [String: SiteSettings] {
        get { profile.siteSettings }
        set { profile.siteSettings = newValue }
    }
    private(set) var kagiToken: String? {
        get { profile.kagiToken }
        set { profile.kagiToken = newValue }
    }
    var linkRules: LinkRules {
        get { profile.linkRules }
        set { if !retired { profile.linkRules = newValue } }
    }
    var owesNotes: Bool {
        get { profile.updates.owesNotes }
        set { if !retired { profile.updates.owesNotes = newValue } }
    }
    var hasPendingUpdate: Bool { owesNotes || !profile.highlights.isEmpty }
    private(set) var savingArticles: Set<UUID> {
        get { profile.savingArticles }
        set { profile.savingArticles = newValue }
    }
    private(set) var parsedArticles: Set<UUID> {
        get { profile.parsedArticles }
        set { profile.parsedArticles = newValue }
    }
    private(set) var failedArticles: Set<UUID> {
        get { profile.failedArticles }
        set { profile.failedArticles = newValue }
    }

    /// Older snapshots contain bookmarks. Their id, title and URL decode without a position.
    struct ClosedTab: Identifiable, Codable, Sendable {
        let id: UUID
        let title: String
        let url: URL?
        var group: UUID?
        var position: Int?
        var pinned: Bool?
        var selected: Bool?
    }

    /// Whether the start page can draw its final layout: this window's saved tabs are back, the library is read
    /// and the icons its tiles and cards show are in memory. Until then it draws its canvas alone, so a launch
    /// never shows it half-built or ahead of the website that was in front.
    @Published private(set) var startPageReady = false
    private var startPageReveal: Task<Void, Never>?
    @Published private(set) var recentlyClosed: [ClosedTab]
    /// One operation, including blank start pages. Only visited pages enter the persistent list.
    @Published private(set) var undoTabs: [ClosedTab] = []
    @Published private(set) var groups: [TabGroup]
    /// The tab group the overview and new regular tabs use; `nil` is the ungrouped set.
    @Published private(set) var currentGroup: UUID?
    @Published private(set) var privacyError: String?
    /// Whether a locked private side has been opened since the app last left the screen.
    @Published private(set) var privateUnlocked = false {
        didSet {
            // Disabling the shared lock also makes other windows' private tabs available.
            if !privateIsLocked {
                if privacyUpdateTask == nil, !privacyUpdateNeeded {
                    applyPendingSettingsReloads()
                }
                resumeDisplayedTabs()
            }
        }
    }
    @Published private(set) var unrecordedSitesUnlocked = false
    @Published private(set) var historyUnlocked = false { didSet { invalidateSuggestions() } }
    @Published private(set) var unlockedPrivateTabIDs: Set<UUID> = []
    private var lockGeneration = 0
    /// The login token of the saved Kagi Session Link. Private tabs sign in to Kagi with it.
    private var kagiSession: KagiSession { profile.kagiSession }
    static let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    /// The catalog apps iOS reports installed.
    @Published private(set) var installedApps: Set<String> = []
    private var articles: OfflineArticles { profile.articles }
    private let defaults: UserDefaults
    private let session: Session
    private var discarded = false
    private var parked = false
    private var retired: Bool { discarded || parked }

    private func suspendWorkspace() {
        noteBackgrounding()
        // A switch can resume this same worker before rule lookup returns.
        // Only permanent retirement can cancel its pending update.
        if discarded { privacyUpdateTask?.cancel() }
        appScan?.cancel()
        deferHighlights()
        for tab in tabs {
            tab.downloads = nil
            tab.endPageInteraction()
            // A parked tab still owns its navigation. Cancelling here can
            // strand the first document or cause WebKit to request it twice.
            if discarded { tab.loadedWebView?.stopLoading() }
        }
        undo = nil
        launchPictureRequest = UUID()
        pendingEntry = nil
        deferredEntry = nil
        handoffTab = nil
        haptics.connect(to: nil)
    }

    private var covered = false

    func coverProfile() {
        covered = true
        launchPictureRequest = UUID()
        profile.forgetPicture(for: session)
        noteBackgrounding()
        invalidateSuggestions()
        for tab in tabs {
            tab.endPageInteraction()
            tab.clearPagePreview()
            tab.clearLaunchPicture()
        }
    }

    func uncoverProfile() { covered = false }

    func resumeWorkspace() {
        guard !discarded else { return }
        parked = false
        leftAt = nil
        for tab in tabs { tab.downloads = downloads }
        // Closing the last tab leaves the overview open until we leave this
        // profile. Resume on a start page before the window takes the store.
        if tabs.isEmpty { insertTab().wantsAddressFocus = false }
        schedulePrivacyUpdate()
    }

    private var restoreSession: Task<Void, Never>?
    private var leftAt: Date?
    private(set) var isBackgrounded = false
    /// A different system ID can take over the single window. A disk snapshot cannot
    /// carry an active document, an unfinished restore, an edit or a private pane.
    private var needsLiveHandoff: Bool {
        restoreSession != nil || splitTabID != nil || leftAt != nil ||
            tabs.contains { $0.loadedWebView != nil || $0.isPrivate || $0.editingAddress || $0.wantsAddressFocus }
    }
    private var appScan: Task<Void, Never>?
    private var activation: Task<Void, Never>?
    private var lastSavedTabs: [SavedTab]?
    private var launchPictureRequest = UUID()
    private var websiteDataStore: WKWebsiteDataStore { profile.websiteDataStore }
    private var siteIcons: SiteIcons { profile.siteIcons }
    private var authenticateOwner: @MainActor (String) async -> Bool { profile.authenticateOwner }

    static let unrecordedSitesLockKey = "xenon.unrecordedSites.lock"
    static let excludeAdultSitesKey = "xenon.privacy.excludeAdultSites"
    static let historyLockKey = "xenon.privacy.lockHistory"
    static let privateLockKey = "xenon.private.lock"
    static let privateBlockingKey = "xenon.private.block"
    static let alwaysOpenPrivateKey = "xenon.private.alwaysOpen"
    static let showFavoritesInPrivateKey = "xenon.private.showFavorites"

    var filterLists: FilterLists { profile.filterLists }
    private var privacyUpdateTask: Task<Void, Never>?
    private var privacyUpdateNeeded = false
    private var pendingSettingsReloads: [UUID: BrowserTab.SettingsReload] = [:]
    private var currentRuleList: WKContentRuleList?
    private var currentRuleJSON: String?
    private var rulesReady = false

    var selectedTab: BrowserTab? {
        guard let selectedTabID else { return nil }
        return tabs.first { $0.id == selectedTabID } ?? tabs.first
    }

    var splitTab: BrowserTab? {
        guard let splitTabID else { return nil }
        return tabs.first { $0.id == splitTabID }
    }

    private init(session: Session, profile: Profile) {
        self.profile = profile
        self.session = session
        let defaults = profile.defaults
        self.defaults = defaults
        haptics = BrowserHaptics(defaults: defaults)
        recentlyClosed = profile.closedTabs(for: session.closed)
        groups = profile.snapshots.pendingValue(forKey: session.groups)
            ?? Self.read(defaults, [TabGroup].self, key: session.groups) ?? []
        profile.windows.add(self)
        profileChanges = profile.defaultsChanged.merge(with: profile.updates.objectWillChange).sink { [weak self] in self?.objectWillChange.send() }

        let start = makeTab()
        tabs = [start]
        selectedTabID = start.id
        let source = SnapshotReader(defaults: defaults)
        let pending: [SavedTab]? = profile.snapshots.pendingValue(forKey: session.tabs)
        let request = launchPictureRequest
        let generation = start.previewGeneration
        let previews = start.previewsEnabled
        restoreSession = Task {
            let (picture, saved) = await source.offPool { reader in
                (previews ? reader.picture(for: session) : nil, pending ?? reader.tabs(key: session.tabs))
            }
            await restore(saved, replacing: start, picture: picture, request: request, generation: generation)
        }
        startPageReveal = Task { await revealStartPage() }
        guard !profile.started else { return }
        profile.started = true
        showsWalkthrough = profile.needsWalkthrough
        profile.hydrateLibrary = Task {
            let library = await source.offPool { $0.library() }
            await hydrate(library)
        }
        profile.loadToken = Task {
            let token = await kagiSession.read()
            guard !profile.disposed else { return }
            profile.kagiToken = token
            profile.loadToken = nil
            for window in profile.windows.allObjects {
                for tab in window.tabs where tab.isPrivate { tab.resumePendingLoad() }
            }
        }
    }

    /// UserDefaults supports concurrent reads. Only immutable values leave this reader.
    private struct SnapshotReader: @unchecked Sendable {
        let defaults: UserDefaults

        /// Storage can stall. A read waits on a dispatch thread, never on one Swift concurrency's
        /// fixed pool needs, so a held read cannot keep another window from restoring.
        func offPool<T: Sendable>(_ work: @escaping @Sendable (Self) -> T) async -> T {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async { continuation.resume(returning: work(self)) }
            }
        }

        func tabs(key: String) -> [SavedTab] { read(defaults, [SavedTab].self, key: key) ?? [] }

        func picture(for session: Session) -> (metadata: LaunchPicture, image: UIImage?)? {
            guard let metadata = read(defaults, LaunchPicture.self, key: session.picture) else { return nil }
            return (metadata, UIImage(contentsOfFile: session.file.path)?.preparingForDisplay())
        }

        func library() -> Library {
            let shortcuts = defaults.object(forKey: Keys.shortcuts) == nil
                ? [QuickLink(title: "Xenon", address: "https://xenonbrowser.com",
                             icon: UIImage(named: "AppIconPreview")?.pngData().map(QuickLink.Icon.picture))]
                : read(defaults, [QuickLink].self, key: Keys.shortcuts) ?? []
            return Library(bookmarks: read(defaults, [Bookmark].self, key: Keys.bookmarks) ?? [],
                           folders: read(defaults, [Bookmark.Path].self, key: Keys.folders) ?? [],
                           reading: read(defaults, [Bookmark].self, key: Keys.readingList) ?? [],
                           history: read(defaults, [HistoryEntry].self, key: Keys.history) ?? [],
                           shortcuts: shortcuts)
        }
    }

    private struct Library: Sendable {
        let bookmarks: [Bookmark]
        let folders: [Bookmark.Path]
        let reading: [Bookmark]
        let history: [HistoryEntry]
        let shortcuts: [QuickLink]
    }

    private func restore(_ saved: [SavedTab], replacing start: BrowserTab,
                         picture: (metadata: LaunchPicture, image: UIImage?)?, request: UUID, generation: Int) async {
        guard !discarded else { return }
        var restored: [BrowserTab] = []
        for entry in saved {
            restored.append(makeTab(url: entry.url, title: entry.title, isPrivate: false,
                                    group: entry.group, pinned: entry.pinned == true,
                                    prefersBundled: true, restoring: true))
            if restored.count.isMultiple(of: 16) { await Task.yield() }
        }
        guard !discarded else { return }
        let groupIDs = Set(groups.map(\.id))
        for tab in restored where tab.group.map(groupIDs.contains) == false { tab.group = nil }
        let untouched = tabs.count == 1 && selectedTab === start && start.url == nil
            && !start.editingAddress && !start.wantsAddressFocus && start.group == nil && !start.isPinned
        restoreSession = nil
        if let front = zip(saved, restored).first(where: { $0.0.selected == true })?.1 ?? restored.first, untouched {
            // Only the placeholder can receive preview invalidations before the restored tabs are published.
            if let picture, launchPictureRequest == request, start.previewGeneration == generation,
               front.url == picture.metadata.url, !front.isPrivate, front.previewsEnabled {
                if let image = picture.image {
                    front.showAtLaunch(image, scrolledTo: picture.metadata.top)
                } else {
                    front.restoreScroll(picture.metadata.top)
                }
            }
            tabs = restored
            selectedTabID = front.id
            currentGroup = front.group
        } else if !untouched {
            tabs = orderedByPin(restored + tabs)
            persistSession()
        }
    }

    private func hydrate(_ saved: Library) async {
        // Apply changes made on the start page before publishing the saved library. Recheck the
        // revision after each suspension so a concurrent edit can never be replaced.
        let merged = bookmarks.isEmpty && folders.isEmpty
            ? (pages: saved.bookmarks, folders: saved.folders)
            : await preparedBookmarks(saved.bookmarks, folders: saved.folders)
        guard !profile.disposed else { return }
        bookmarks = merged.pages
        folders = merged.folders
        if readingList.isEmpty {
            readingList = saved.reading
        } else {
            let kept = Set(readingList.map(\.url))
            readingList += saved.reading.filter { !kept.contains($0.url) }
        }
        if shortcuts.isEmpty {
            shortcuts = saved.shortcuts
        } else {
            let favorites = Set(shortcuts.map(\.address))
            shortcuts = saved.shortcuts.filter { !favorites.contains($0.address) } + shortcuts
        }
        if excludeAdultSites || profile.purgedAdultSites {
            await AdultSiteList.loading.value
        }
        guard !profile.disposed else { return }
        let purgeAdult = excludeAdultSites || profile.purgedAdultSites
        if !profile.clearedHistory {
            var previous = saved.history
            if !profile.removedHosts.isEmpty || purgeAdult {
                previous.removeAll {
                    Self.isUnrecorded($0.url.host, manual: profile.removedHosts, excludeAdultSites: purgeAdult)
                }
                if previous.count != saved.history.count { profile.pendingLibraryWrites.insert(Keys.history) }
            }
            for range in profile.removedDates { previous = previous.compactMap { $0.excluding(range) } }
            if !profile.removedDates.isEmpty { previous.sort { $0.lastVisitedAt > $1.lastVisitedAt } }
            let liveHistory = (!profile.removedHosts.isEmpty || purgeAdult)
                ? history.filter { !Self.isUnrecorded($0.url.host, manual: profile.removedHosts, excludeAdultSites: purgeAdult) }
                : history
            if liveHistory.count != history.count { profile.pendingLibraryWrites.insert(Keys.history) }
            if !liveHistory.isEmpty {
                var byPage = Dictionary(previous.map { (historyKey($0.url), $0) }, uniquingKeysWith: { first, _ in first })
                let new = liveHistory.map { entry in
                    guard var existing = byPage.removeValue(forKey: historyKey(entry.url)) else { return entry }
                    existing.includeVisits(from: entry)
                    return existing
                }
                previous = new + previous.filter { byPage[historyKey($0.url)] != nil }
            }
            history = Array(previous.prefix(1_000))
        } else if purgeAdult {
            let before = history.count
            history.removeAll { AdultSiteList.matchesBundled($0.url.host) }
            if history.count != before { profile.pendingLibraryWrites.insert(Keys.history) }
        }
        if purgeAdult {
            profile.purgeClosedTabs()
            profile.invalidateSuggestions()
        }
        profile.hydrateLibrary = nil
        profile.refreshSystemLibrary()
        profile.removedDates.removeAll()
        profile.removedHosts.removeAll()
        profile.purgedAdultSites = false
        for key in profile.pendingLibraryWrites {
            switch key {
            case Keys.bookmarks: saveSharedState(bookmarks, key: key)
            case Keys.folders: saveSharedState(folders, key: key)
            case Keys.readingList: saveSharedState(readingList, key: key)
            case Keys.shortcuts: saveSharedState(shortcuts, key: key)
            case Keys.history: saveSharedState(history, key: key)
            default: break
            }
        }
        profile.pendingLibraryWrites.removeAll()
    }

    /// Controls never wait for this. Only the start page's content does, and only on the device: a site that
    /// keeps no icon here is asked for one after the page is drawn.
    private func revealStartPage() async {
        await restoreSession?.value
        await profile.hydrateLibrary?.value
        let cards = BrowserLayout.mostStartCards
        // Every favorite, and each section's cards up to the most a window holds.
        await warmIcons(for: pages(in: .favorites) + history.prefix(cards).map(\.url)
            + recentlyClosed.prefix(cards).map(\.url) + readingList.prefix(cards).map(\.url)
            + bookmarks.prefix(cards).map(\.url))
        startPageReady = true
        BangTable.preload()
        // The library's lists open onto their first rows, which then show kept icons on their first frame.
        for list in [BrowserSheet.history, .bookmarks, .reading, .recentlyClosed] {
            await warmIcons(for: Array(pages(in: list).prefix(SiteIcons.batch)))
        }
    }

    /// A library list's pages, first row to last. A favorite with an icon of its own shows no site's.
    private func pages(in list: BrowserSheet) -> [URL?] {
        switch list {
        case .favorites: shortcuts.map { $0.icon == nil ? BrowserAddressResolver.resolveSaved($0.address) : nil }
        case .history: history.map(\.url)
        case .reading: readingList.map(\.url)
        case .recentlyClosed: recentlyClosed.map(\.url)
        // The list opens on the bookmarks outside any folder.
        case .bookmarks: (bookmarks.filter { $0.path.isEmpty } + bookmarks.filter { !$0.path.isEmpty }).map(\.url)
        default: []
        }
    }

    /// Brings into memory what rows and tiles for `pages` show: their sites' kept icons and the favorites'
    /// chosen pictures. Nothing here asks a site.
    private func warmIcons(for pages: [URL?]) async {
        async let pictures: Void = siteIcons.prepare(shortcuts.compactMap {
            if case .picture(let source) = $0.icon { source } else { nil }
        })
        await siteIcons.warm(pages.compactMap { $0.flatMap(AddressSuggestions.site(of:)) })
        await pictures
    }

    /// A library list on screen brings in the icons of all its rows, a batch at a time, until it closes.
    func warmIcons(in list: BrowserSheet) async {
        await warmIcons(for: pages(in: list))
    }

    func prepareDefaultBrowserOffer(in tab: BrowserTab, isVisible: () -> Bool) async {
        // The temporary start tab may be replaced by a restored website.
        await restoreSession?.value
        guard !Task.isCancelled, !hasPendingUpdate, selectedTab === tab || splitTab === tab else { return }
        await defaultBrowser.prepareOffer(isPrivate: tab.isPrivate, owesNotes: owesNotes, isVisible: isVisible())
    }

    func openDefaultApps() {
        Task {
            await defaultBrowser.openSettings {
                guard let url = URL(string: UIApplication.openDefaultApplicationsSettingsURLString) else { return false }
                return await UIApplication.shared.open(url)
            }
        }
    }

    func finishRestoration() async {
        await readSavedState()
        await AdultSiteList.loading.value
        await startPageReveal?.value
    }

    /// The saved tabs, the library and the sync token, without the icons the start page then waits for.
    private func readSavedState() async {
        await restoreSession?.value
        await profile.hydrateLibrary?.value
        await profile.loadToken?.value
    }

    /// Open the first page with cached rules and built-in shields. Compile missing lists as it loads.
    func startContentRules() {
        guard !retired else { return }
        if profile.initialFiltersTask == nil {
            profile.initialFiltersTask = Task { [profile] in
                await profile.filterLists.load(compiling: false, settings: profile.preferences.privacy)
                guard !profile.disposed else { return }
                profile.filtersReady = true
                profile.updatePrivacy()
                // Let built-in shields unlock waiting restored pages before compiling missing filter lists.
                for window in profile.windows.allObjects { await window.privacyUpdateTask?.value }
                // Category changes during lookup could not schedule their own rebuild. Rules from an older converter need one.
                if profile.filters.isEmpty || !profile.filterLists.isCurrent(profile.preferences.privacy) {
                    _ = await profile.filterLists.rebuild(profile.preferences.privacy).value
                }
            }
        } else if profile.filtersReady, !rulesReady, privacyUpdateTask == nil {
            // A window joining after the cache read can start while missing lists compile.
            schedulePrivacyUpdate()
        }
    }

    func prepareContentRules() async {
        guard !retired else { return }
        startContentRules()
        await profile.initialFiltersTask?.value
        await privacyUpdateTask?.value
    }

    /// A daily refresh never holds a page that can already open with the local edition.
    func refreshFilters() async {
        await prepareContentRules()
        guard !retired else { return }
        await filterLists.refresh(settings: preferences.privacy)
    }

    func setFilter(_ source: FilterLists.Source, enabled: Bool) async {
        guard !retired else { return }
        filterLists.setEnabled(enabled, for: source)
        profile.applyFilters()
        _ = await filterLists.rebuild(preferences.privacy).value
    }

    deinit {
        privacyUpdateTask?.cancel()
    }

    @discardableResult
    func newTab(isPrivate: Bool = false, select: Bool = true, url: URL? = nil, routed: Bool = false) -> BrowserTab {
        if select, !isPrivate, !routed, requestProfile(for: url ?? BrowserEntry.link("new"), newTab: url != nil) {
            return selectedTab ?? insertTab()
        }
        let tab = insertTab(isPrivate: isPrivate, select: select, url: url)
        if select && !isLocked(tab) {
            tabOpenEvents += 1
            haptics.play(.open)
        }
        return tab
    }

    /// Automatic pages, once selected, behave like any other tab but do not announce a user action.
    @discardableResult
    private func insertTab(isPrivate: Bool = false, select: Bool = true, url: URL? = nil,
                           prefersBundled: Bool = false, unlockIfLocked: Bool = false) -> BrowserTab {
        if select, !undoTabs.isEmpty { dismissUndo() }
        let tab = makeTab(url: url, isPrivate: isPrivate, group: currentGroup, prefersBundled: prefersBundled)
        if isPrivate, select, privateIsLocked, url == nil || unlockIfLocked {
            unlockedPrivateTabIDs.insert(tab.id)
        }
        tabs.append(tab)
        if select {
            selectedTabID = tab.id
            tab.wantsAddressFocus = url == nil
            // Let WebKit start its content process alongside the keyboard, before the first
            // address is submitted. A restored tab still waits until its page is displayed.
            if url == nil, !isLocked(tab) { tab.prewarm() }
        }
        persistSession()
        return tab
    }

    /// A new tab on `set`'s page of the tab overview, whichever page the selected tab is on.
    @discardableResult
    func newTab(in set: TabSet) -> BrowserTab {
        if !set.isPrivate { currentGroup = set.group }
        return newTab(isPrivate: set.isPrivate)
    }

    func select(_ tab: BrowserTab) {
        guard tabs.contains(where: { $0.id == tab.id }) else { return }
        if splitTabID == tab.id { splitTabID = selectedTabID }
        selectedTabID = tab.id
        if !tab.isPrivate {
            currentGroup = tab.group
            persistSession()
        }
    }

    /// The tabs `tab` shares its overview page and swipe order with, itself included.
    func siblings(of tab: BrowserTab) -> [BrowserTab] { tabs.filter { $0.set == tab.set } }

    /// The live tab a tapped link opened `tab` from, while `tab` has no page of its own to go back to.
    /// A pinned, locked or regrouped tab, or a source that has closed or locked, has none.
    func linkSource(of tab: BrowserTab) -> BrowserTab? {
        guard !retired, !tab.canGoBack, !tab.isPinned, let id = tab.linkSourceID, !isLocked(tab),
              tabs.contains(where: { $0 === tab }) else { return nil }
        return tabs.first { $0.id == id && $0.set == tab.set && !isLocked($0) }
    }

    /// Whether the toolbar's Back has somewhere to go: the page's history, then the tab its link came from.
    func canGoBack(_ tab: BrowserTab) -> Bool { tab.canGoBack || linkSource(of: tab) != nil }

    /// The toolbar's Back. With no page to go back to, a tab a link opened closes and its source takes its place.
    func goBack(from tab: BrowserTab) {
        if tab.canGoBack { return perform(.back, in: tab) }
        guard let source = linkSource(of: tab) else { return }
        close([tab.id], includingPinned: false, returningTo: source.id)
    }

    /// Run a command the page menu and a hardware keyboard share, on `tab`.
    func perform(_ command: BrowserCommand, in tab: BrowserTab) {
        guard tabs.contains(where: { $0 === tab }) else { return }
        switch command {
        case .focusAddress: tab.wantsAddressFocus = true
        case .find: if tab.url != nil { tab.findOnPage() }
        case .reload: if tab.url != nil { tab.reloadOrStop() }
        case .back: if tab.canGoBack { tab.goBack() }
        case .forward: if tab.canGoForward { tab.goForward() }
        case .reopenClosedTab:
            // The tabs just closed come back first, then the page closed most recently.
            guard !tab.isPrivate else { return }
            if !undoTabs.isEmpty { undoClose() } else if let last = recentlyClosed.first { reopen(last) }
        case .nextTab, .previousTab:
            // Each pane goes round on its own, passing over the tab the other pane shows.
            let inSplit = tab.id == splitTabID
            let other = inSplit ? selectedTabID : splitTabID
            let peers = siblings(of: tab).filter { $0.id != other }
            guard let index = peers.firstIndex(where: { $0.id == tab.id }),
                  let next = BrowserCommand.adjacent(to: index, of: peers.count, forward: command == .nextTab)
            else { return }
            if inSplit { splitTabID = peers[next].id } else { select(peers[next]) }
        }
    }

    func tabs(inGroup group: UUID?) -> [BrowserTab] { tabs.filter { !$0.isPrivate && $0.group == group } }

    /// The tabs a tab view lists: one side at a time, and none of the private side while it is locked, so
    /// their titles reach neither the screen nor VoiceOver.
    func listedTabs(private showsPrivate: Bool) -> [BrowserTab] {
        listedTabs(in: TabSet(isPrivate: showsPrivate, group: currentGroup))
    }

    func listedTabs(in set: TabSet, matching text: String = "") -> [BrowserTab] {
        if set.isPrivate && privateIsLocked { return [] }
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if query.isEmpty { return tabs.filter { $0.set == set } }
        let names = Dictionary(uniqueKeysWithValues: groups.map { ($0.id, $0.name) })
        return tabs.filter { tab in
            tab.isPrivate == set.isPrivate && set.includes(tab.set, query: query, title: tab.title,
                                                        host: tab.url?.host, groupName: tab.group.flatMap { names[$0] })
        }
    }

    private func orderedByPin(_ items: [BrowserTab]) -> [BrowserTab] {
        items.filter(\.isPinned) + items.filter { !$0.isPinned }
    }

    func togglePin(_ tab: BrowserTab) {
        guard !retired, !tab.isPrivate, tabs.contains(where: { $0.id == tab.id }) else { return }
        tab.isPinned.toggle()
        tabs = orderedByPin(tabs)
        persistSession()
        haptics.play(.pin)
    }

    /// A drop and an accessibility move both target another tab, never a filtered offset.
    @discardableResult
    func reorder(_ id: UUID, onto target: UUID) -> Bool {
        if !tabs.contains(where: { $0.id == id }) {
            guard !retired, let anchor = tabs.first(where: { $0.id == target }), !isLocked(anchor),
                  let source = profile.windows.allObjects.first(where: { $0.tabs.contains { $0.id == id } }),
                  let tab = source.tabs.first(where: { $0.id == id }), !source.isLocked(tab),
                  tab.isPrivate == anchor.isPrivate, !source.retired else { return false }
            source.close([id], includingPinned: true, transferring: true)
            tab.group = anchor.group
            bind(tab)
            tabs = orderedByPin(tabs + [tab])
            select(tab)
            // The tab it was dropped on can be the only one open in a window whose private side is locked.
            if isLocked(tab) { tab.endPageInteraction() }
            persistSession()
            return true
        }
        guard id != target, let from = tabs.firstIndex(where: { $0.id == id }),
              let to = tabs.firstIndex(where: { $0.id == target }),
              tabs[from].set == tabs[to].set, tabs[from].isPinned == tabs[to].isPinned,
              !isLocked(tabs[from]) else { return false }
        var reordered = tabs
        reordered.insert(reordered.remove(at: from), at: to)
        tabs = reordered
        persistSession()
        return true
    }

    func newGroup(named name: String) {
        let group = TabGroup(name: name.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !group.name.isEmpty else { return }
        groups.append(group)
        persist(groups, key: session.groups)
        // A new group starts with a start page.
        currentGroup = group.id
        insertTab().wantsAddressFocus = false
    }

    /// Switch the overview to a group. One with no tabs has none in front.
    func show(group: UUID?) {
        currentGroup = group
        if let tab = tabs(inGroup: group).first { select(tab) } else { selectedTabID = nil }
    }

    func renameGroup(_ id: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let index = groups.firstIndex(where: { $0.id == id }) else { return }
        groups[index].name = trimmed
        persist(groups, key: session.groups)
    }

    func moveGroup(_ id: UUID, by offset: Int) {
        guard let index = groups.firstIndex(where: { $0.id == id }),
              groups.indices.contains(index + offset) else { return }
        var ordered = groups
        ordered.insert(ordered.remove(at: index), at: index + offset)
        groups = ordered
        persist(groups, key: session.groups)
    }

    func deleteGroup(_ id: UUID, closingTabs: Bool = false) {
        guard groups.contains(where: { $0.id == id }) else { return }
        let members = tabs(inGroup: id)
        groups.removeAll { $0.id == id }
        persist(groups, key: session.groups)
        if currentGroup == id { currentGroup = nil }
        // Move first so both the successor and any recovered pages belong to the main set.
        transfer(members, to: nil)
        if closingTabs { close(Set(members.map(\.id))) }
        if selectedTabID == nil && currentGroup == nil { show(group: nil) }
        persistSession()
    }

    private func transfer(_ members: [BrowserTab], to group: UUID?) {
        let ids = Set(members.map(\.id))
        for tab in members { tab.group = group }
        tabs = orderedByPin(tabs.filter { !ids.contains($0.id) } + members)
    }

    func move(_ ids: Set<UUID>, toGroup group: UUID?) {
        guard group == nil || groups.contains(where: { $0.id == group }) else { return }
        let moving = tabs.filter { ids.contains($0.id) && !$0.isPrivate && $0.group != group }
        guard !moving.isEmpty else { return }
        let departed = Set(moving.map(\.id))
        let next = selectedTabID.flatMap { departed.contains($0) ? nextTab(closing: $0, excluding: departed) : selectedTab }
        transfer(moving, to: group)
        if selectedTabID != next?.id { selectedTabID = next?.id }
        if splitTabID == selectedTabID || splitTabID.map(departed.contains) == true { splitTabID = nil }
        persistSession()
    }

    func close(_ ids: Set<UUID>) {
        close(ids, includingPinned: false)
    }

    /// `openerID` takes the closed tab's place in its pane. Only a page closing its own window is `scripted`:
    /// that close is neither remembered nor announced.
    private func close(_ requested: Set<UUID>, includingPinned: Bool, swiped: Bool = false,
                       returningTo openerID: UUID? = nil, scripted: Bool = false, transferring: Bool = false) {
        let ids = includingPinned ? requested : requested.subtracting(tabs.filter(\.isPinned).map(\.id))
        guard let closing = tabs.first(where: { ids.contains($0.id) }) else { return }
        let remaining = tabs.filter { !ids.contains($0.id) }
        if !transferring, !scripted {
            rememberClosedTabs(ids)
            haptics.play(swiped || tabs.count - remaining.count > 1 ? .swipeOrBulkClose : .close)
            tabCloseEvents += 1
        }
        let opener = remaining.first { $0.id == openerID && $0.set == closing.set }
        let successor = selectedTabID.flatMap { selected in
            ids.contains(selected) ? opener ?? nextTab(closing: selected, excluding: ids) : selectedTab
        }
        let nextSplit = splitTabID.flatMap { id -> UUID? in
            let companion = ids.contains(id) ? opener?.id : id
            return successor == nil || companion == successor?.id ? nil : companion
        }

        for tab in tabs where ids.contains(tab.id) {
            pendingSettingsReloads.removeValue(forKey: tab.id)
            if transferring { tab.cancelPanel() } else { tab.endPageInteraction() }
            tab.clearPagePreview()
        }
        unlockedPrivateTabIDs.subtract(ids)
        tabs = remaining
        if let successor, !successor.isPrivate, currentGroup != successor.group { currentGroup = successor.group }
        if selectedTabID != successor?.id { selectedTabID = successor?.id }
        if splitTabID != nextSplit { splitTabID = nextSplit }
        persistSession()
    }

    private func rememberClosedTabs(_ ids: Set<UUID>) {
        var positions: [TabSet: Int] = [:]
        undoTabs = tabs.compactMap { tab in
            guard !tab.isPrivate else { return nil }
            let position = positions[tab.set, default: 0]
            positions[tab.set] = position + 1
            guard ids.contains(tab.id), tab.canKeepPage else { return nil }
            return ClosedTab(id: tab.id, title: tab.title, url: tab.url.map(Kagi.withoutToken),
                             group: tab.group, position: position, pinned: tab.isPinned,
                             selected: tab.id == selectedTabID)
        }
        let recents = undoTabs.reversed().filter { $0.url != nil && !isUnrecorded($0.url) }
        if !recents.isEmpty {
            recentlyClosed = Array((recents + recentlyClosed).prefix(10))
            persist(recentlyClosed, key: session.closed)
        }
    }

    func close(_ tab: BrowserTab, swiped: Bool = false) {
        close([tab.id], includingPinned: true, swiped: swiped)
    }

    /// Keep the next tab on this overview page in front, or the previous one if it's the last.
    private func nextTab(closing selected: UUID, excluding closed: Set<UUID>) -> BrowserTab? {
        guard let index = tabs.firstIndex(where: { $0.id == selected }) else { return nil }
        let survives = { (index: Int) in !closed.contains(self.tabs[index].id) }
        if let next = TabSet.successor(closing: index, in: tabs.map(\.set), survives: survives) {
            return tabs[next]
        }
        guard tabs[index].isPrivate, let lastPrivate = tabs.lastIndex(where: \.isPrivate) else { return nil }
        // The closing private side hands back to the nearest surviving regular tab.
        let next = tabs.indices.dropFirst(lastPrivate + 1).first(where: survives)
            ?? tabs.indices.prefix(lastPrivate).last(where: survives)
        return next.map { tabs[$0] }
    }

    func removeClosed(_ ids: Set<UUID>) {
        undoTabs.removeAll { ids.contains($0.id) }
        recentlyClosed.removeAll { ids.contains($0.id) }
        persist(recentlyClosed, key: session.closed)
    }

    func clearClosed() {
        let changed = !recentlyClosed.isEmpty || !undoTabs.isEmpty
        undoTabs.removeAll()
        removeClosed(Set(recentlyClosed.map(\.id)))
        if changed { haptics.play(.discard) }
    }

    func reopen(_ closed: ClosedTab, in tab: BrowserTab? = nil) {
        guard tab?.isPrivate != true, let saved = recentlyClosed.first(where: { $0.id == closed.id }) else { return }
        reopen([saved])
    }

    func undoClose() { reopen(undoTabs) }

    func dismissUndo() { undoTabs.removeAll() }

    private func reopen(_ entries: [ClosedTab]) {
        guard !entries.isEmpty else { return }
        var restored = tabs
        var front: BrowserTab?
        for entry in entries {
            let group = groups.first { $0.id == entry.group }?.id
            let tab = makeTab(url: entry.url, title: entry.title, group: group,
                              pinned: entry.pinned == true, prefersBundled: true)
            let members = restored.indices.filter { restored[$0].set == tab.set }
            let position = entry.position ?? members.count
            restored.insert(tab, at: members.indices.contains(position) ? members[position] : restored.endIndex)
            if front == nil || entry.selected == true { front = tab }
        }
        tabs = orderedByPin(restored)
        removeClosed(Set(entries.map(\.id)))
        if let front { select(front) }
        persistSession()
        haptics.play(.reopen)
    }

    struct Notice: Identifiable {
        let id: UUID
        let section: StartSection
        let kind: NoticeKind
        let action: String
        let perform: (BrowserStore) -> Void
    }

    @Published var notice: Notice?
    @Published var interruptedSession: UUID?
    private var undo: (key: String, id: UUID)?

    private func invalidateUndo(for key: String) {
        guard undo?.key == key else { return }
        undo = nil
        notice = nil
    }

    /// Dismissing the visible notice alone cannot revoke an already captured action.
    private func offerUndo(for key: String, kind: NoticeKind, action: String,
                           perform: @escaping (BrowserStore) -> Void) {
        guard kind.enabled(in: defaults) else {
            undo = nil
            notice = nil
            return
        }
        let id = UUID()
        undo = (key, id)
        let section: StartSection = switch key {
        case Keys.shortcuts: .favorites
        case Keys.readingList: .readingList
        case Keys.history: .recent
        default: .bookmarks
        }
        notice = Notice(id: id, section: section, kind: kind, action: action) { store in
            guard store.undo?.id == id else { return }
            store.undo = nil
            perform(store)
        }
    }

    /// Keep just the changed item. Undo must not roll back an unrelated visit or reorder.
    private func keep<Item: Identifiable & Equatable & Encodable & Sendable>(
        _ item: Item, in list: ReferenceWritableKeyPath<BrowserStore, [Item]>, key: String,
        first: Bool = true, kind: NoticeKind, action: String, imported: Bool = false
    ) {
        guard !retired else { return }
        let old = self[keyPath: list].first { $0.id == item.id }
        if let index = self[keyPath: list].firstIndex(where: { $0.id == item.id }) {
            self[keyPath: list][index] = item
        } else {
            self[keyPath: list].insert(item, at: first ? 0 : self[keyPath: list].count)
        }
        persist(self[keyPath: list], key: key)
        if !imported, old != item { haptics.play(.libraryChange) }
        offerUndo(for: key, kind: old == nil ? kind : .changesSaved, action: action) { store in
            guard let index = store[keyPath: list].firstIndex(of: item) else { return }
            if let old {
                guard !store.hasNewerCopy(of: old, in: store[keyPath: list]) else { return }
                store[keyPath: list][index] = old
            } else { store[keyPath: list].remove(at: index) }
            store.persist(store[keyPath: list], key: key)
            store.haptics.play(.libraryChange)
        }
    }

    private func remove<Item: Identifiable & Encodable & Sendable>(
        _ id: Item.ID, from list: ReferenceWritableKeyPath<BrowserStore, [Item]>, key: String, kind: NoticeKind
    ) {
        guard !retired, let index = self[keyPath: list].firstIndex(where: { $0.id == id }) else { return }
        let item = self[keyPath: list].remove(at: index)
        persist(self[keyPath: list], key: key)
        haptics.play(.libraryChange)
        offerUndo(for: key, kind: kind, action: "Undo removal") { store in
            guard !store[keyPath: list].contains(where: { $0.id == id }),
                  !store.hasNewerCopy(of: item, in: store[keyPath: list]) else { return }
            store[keyPath: list].insert(item, at: min(index, store[keyPath: list].count))
            store.persist(store[keyPath: list], key: key)
            store.haptics.play(.libraryChange)
        }
    }

    /// A different window can save the same destination under a new identity.
    private func hasNewerCopy<Item>(of item: Item, in list: [Item]) -> Bool {
        if let page = item as? Bookmark, let pages = list as? [Bookmark] {
            return pages.contains { $0.id != page.id && savedDestination($0.url) == savedDestination(page.url) }
        }
        if let link = item as? QuickLink, let url = BrowserAddressResolver.resolveSaved(link.address),
           let saved = favorite(at: url) { return saved.id != link.id }
        return false
    }

    func moveFavorite(_ id: UUID, to index: Int) {
        guard !retired else { return }
        guard shortcuts.indices.contains(index), let source = shortcuts.firstIndex(where: { $0.id == id }),
              source != index else { return }
        let item = shortcuts.remove(at: source)
        shortcuts.insert(item, at: index)
        persist(shortcuts, key: Keys.shortcuts)
    }

    private func favorite(at url: URL) -> QuickLink? {
        shortcuts.first { BrowserAddressResolver.resolveSaved($0.address).map(savedDestination) == savedDestination(url) }
    }

    func isFavorite(_ url: URL) -> Bool { favorite(at: url) != nil }

    /// Saves or removes the page `tab` shows, by its title and address. The start page has neither to save.
    private func togglePage(of tab: BrowserTab, _ toggle: (String, URL) -> Void) {
        if let url = tab.url { toggle(tab.title, url) }
    }

    func toggleFavorite(for tab: BrowserTab) { togglePage(of: tab, toggleFavorite(_:_:)) }

    func toggleFavorite(_ title: String, _ url: URL) {
        if let favorite = favorite(at: url) { removeShortcut(favorite) }
        else { addShortcut(name: title, address: url.absoluteString) }
    }

    /// Keeps a favorite: where it stands, or last when it is new.
    func keepShortcut(_ shortcut: QuickLink) {
        keep(shortcut, in: \.shortcuts, key: Keys.shortcuts, first: false,
             kind: .favoriteAdded, action: "Undo favorite")
    }

    /// Pages a new favorite can be filled in from, under the heading each comes from: what is open, the sites
    /// visited most, then bookmarks. A page is offered once, leaving out pages already in Favorites.
    func favoriteOffers(in tab: BrowserTab) -> [FavoriteOffers] {
        var taken = Set(shortcuts.compactMap { BrowserAddressResolver.resolveSaved($0.address).map(savedDestination) })
        func fresh(_ title: String, _ pages: [Bookmark]) -> FavoriteOffers {
            FavoriteOffers(title: title, pages: pages.filter { taken.insert(savedDestination($0.url)).inserted })
        }
        let open = suggestedTabs(in: tab).compactMap { tab in tab.url.map { Bookmark(title: tab.title, url: $0) } }
        let most = AddressSuggestions.mostVisited(suggestedActivity(in: tab).visits, limit: 8)
            .map { Bookmark(title: $0.name, url: $0.url) }
        let offers = [fresh("Open Tabs", open), fresh("Visited Most", most),
                      fresh("Bookmarks", Array(bookmarks.prefix(20)))]
        return offers.filter { !$0.pages.isEmpty }
    }

    func removeShortcut(_ shortcut: QuickLink) {
        remove(shortcut.id, from: \.shortcuts, key: Keys.shortcuts, kind: .favoriteRemoved)
    }

    func isInReadingList(_ url: URL) -> Bool {
        readingList.contains { savedDestination($0.url) == savedDestination(url) }
    }

    func toggleReadingList(for tab: BrowserTab) { togglePage(of: tab, toggleReadingList(_:_:)) }

    func toggleReadingList(_ title: String, _ url: URL) {
        if let page = readingList.first(where: { savedDestination($0.url) == savedDestination(url) }) {
            removeReading(page)
        } else {
            keepReading(Bookmark(title: title, url: url))
        }
    }

    private func keepReading(_ page: Bookmark, imported: Bool = false) {
        keep(page, in: \.readingList, key: Keys.readingList,
             kind: .readingAdded, action: "Undo reading list save", imported: imported)
    }

    func removeReading(_ page: Bookmark) {
        removeCopy(page)
        remove(page.id, from: \.readingList, key: Keys.readingList, kind: .readingRemoved)
    }

    func applyReadingChanges(_ changes: [BrowserEntry.ReadingChange]) {
        for change in changes {
            guard let page = readingList.first(where: { $0.id == change.id }),
                  (page.readAt != nil) != change.read else { continue }
            markRead(page, read: change.read)
        }
    }

    func markRead(_ page: Bookmark, read: Bool) {
        guard !retired else { return }
        guard let index = readingList.firstIndex(where: { $0.id == page.id }) else { return }
        readingList[index].readAt = read ? Date() : nil
        persist(readingList, key: Keys.readingList)
    }

    func saveOffline(_ page: Bookmark) async {
        guard readingList.contains(where: { $0.id == page.id && $0.offlineCopy == nil }),
              savingArticles.insert(page.id).inserted else { return }
        failedArticles.remove(page.id)
        defer {
            savingArticles.remove(page.id)
            parsedArticles.remove(page.id)
        }
        do {
            let html = try await articles.fetch(page.url)
            // A detached template never loads the page's images or executes its scripts.
            // Only plain article text goes to disk and to the offline viewer.
            let config = WKWebViewConfiguration()
            config.websiteDataStore = .nonPersistent()
            let parser = WKWebView(frame: .zero, configuration: config)
            let result = try await parser.callAsyncJavaScript(#"""
                const template = document.createElement("template");
                template.innerHTML = html;
                const root = template.content;
                root.querySelectorAll("script,style,nav,footer,form,noscript,iframe,template").forEach(el => el.remove());
                const article = root.querySelector("article") || root.querySelector("main") || root;
                const blocks = [...article.querySelectorAll("h1,h2,h3,h4,p,pre,li,blockquote")];
                return blocks.length ? blocks.filter(b => !b.querySelector("p,li"))
                    .map(b => b.textContent.trim()).filter(Boolean).join("\n\n") : article.textContent.trim();
                """#, arguments: ["html": html], in: nil, contentWorld: .defaultClient)
            guard let text = result as? String, !text.isEmpty else { throw URLError(.cannotDecodeContentData) }
            // The parser's page process launches cold, and it is still starting up after a first trivial call
            // answers, so the extraction carries that cost. UI tests time it apart from the write and row update.
            parsedArticles.insert(page.id)
            let copy = try await articles.write(text)
            guard !retired, let index = readingList.firstIndex(where: { $0.id == page.id }) else {
                await articles.remove(copy)
                return
            }
            readingList[index].offlineCopy = copy
            persist(readingList, key: Keys.readingList)
        } catch {
            if readingList.contains(where: { $0.id == page.id }) { failedArticles.insert(page.id) }
        }
    }

    func offlineText(_ page: Bookmark) async -> String? {
        guard let copy = page.offlineCopy else { return nil }
        if let text = try? await articles.text(copy) { return text }
        if readingList.contains(where: { $0.id == page.id && $0.offlineCopy == copy }) {
            removeCopy(page)
            failedArticles.insert(page.id)
        }
        return nil
    }

    func removeCopy(_ page: Bookmark) {
        guard !retired else { return }
        failedArticles.remove(page.id)
        guard let index = readingList.firstIndex(where: { $0.id == page.id }),
              let copy = readingList[index].offlineCopy else { return }
        readingList[index].offlineCopy = nil
        persist(readingList, key: Keys.readingList)
        Task { await articles.remove(copy) }
    }

    func addShortcut(name: String, address: String) {
        keepShortcut(QuickLink(title: name, address: address))
    }

    private var localResults: [UUID: (typed: String, work: Task<AddressSuggestions.LocalResults, Never>)] = [:]
    private(set) var suggestionRevision = 0

    private func invalidateSuggestions() {
        for result in localResults.values { result.work.cancel() }
        localResults.removeAll()
        suggestionRevision += 1
    }

    func suggestions(for typed: String, in tab: BrowserTab) -> Task<AddressSuggestions.LocalResults, Never> {
        if let cached = localResults[tab.id], cached.typed == typed { return cached.work }
        endSuggestions(in: tab)
        let sites = unrecordedSites
        let excludeAdult = excludeAdultSites
        let favorites = showsFavorites(in: tab) ? shortcuts : []
        let work = AddressSuggestions.LocalResults.rank(typed, visited: suggestedActivity(in: tab).visits,
                                                        bookmarks: bookmarks, favorites: favorites) {
            Self.isUnrecorded($0.host, manual: sites, excludeAdultSites: excludeAdult)
        }
        localResults[tab.id] = (typed, work)
        return work
    }

    func endSuggestions(in tab: BrowserTab) { localResults.removeValue(forKey: tab.id)?.work.cancel() }

    /// Regular activity is never suggested to a private tab. Bookmarks and favorites are explicitly saved.
    /// Locked History stays out of suggestions, Start Page Recent, past searches, and favorite offers until unlocked.
    func suggestedActivity(in tab: BrowserTab) -> (visits: [HistoryEntry], closed: [ClosedTab], searches: [String]) {
        tab.isPrivate ? ([], [], []) : (historyLocked ? [] : history, recentlyClosed, historyLocked ? [] : pastSearches)
    }

    func suggestedTabs(in tab: BrowserTab) -> [BrowserTab] {
        tabs.filter {
            $0.id != tab.id && $0.isPrivate == tab.isPrivate && $0.url != nil && !isLocked($0) && !isUnrecorded($0.url)
        }
    }

    func navigate(_ input: String, in tab: BrowserTab, savedLink: Bool = false) {
        guard let (url, query) = resolve(input, savedLink: savedLink) else { return }
        submit(url, input: input, query: query, in: tab, prefersBundled: true)
    }

    /// The address `input` leads to, and what it searches for when it is not an address itself.
    private func resolve(_ input: String, savedLink: Bool) -> (url: URL, query: String?)? {
        let resolver = BrowserAddressResolver(searchEngine: preferences.searchEngine, savedLink: savedLink)
        guard let resolved = resolver.resolveDetailed(input) else { return nil }
        let query: String? = if case .search(let query, _) = resolved.kind { query } else { nil }
        return (resolved.url, query)
    }

    func search(_ input: String, in tab: BrowserTab) {
        let query = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, let url = preferences.searchEngine.searchURL(for: query) else { return }
        submit(url, input: query, query: query, in: tab, prefersBundled: false)
    }

    private func submit(_ url: URL, input: String?, query: String?, in tab: BrowserTab,
                        prefersBundled: Bool, routed: Bool = false) {
        if !routed, requestProfile(for: url, from: tab, input: input, query: query, prefersBundled: prefersBundled) {
            return
        }
        if let query { rememberSearch(query, in: tab) }
        tab.load(url, prefersBundled: prefersBundled, addressInput: input, searchQuery: query, routed: true)
    }

    private func rememberSearch(_ query: String, in tab: BrowserTab) {
        guard !retired else { return }
        guard !tab.isPrivate else { return }
        pastSearches.removeAll { $0.caseInsensitiveCompare(query) == .orderedSame }
        pastSearches = Array(([query] + pastSearches).prefix(30))
        persist(pastSearches, key: Keys.searches)
    }

    func removePastSearch(_ query: String) {
        guard !retired else { return }
        pastSearches.removeAll { $0.caseInsensitiveCompare(query) == .orderedSame }
        persist(pastSearches, key: Keys.searches)
    }

    /// Opens what changed in the running version offline-first from the bundled changelog when present,
    /// settling the offer: in `tab` when taken up on that tab's start page, which in a split view need not be
    /// the tab in front. Kept separate from `open(_:)` so incoming system links always load directly from the site.
    func showReleaseNotes(in tab: BrowserTab? = nil, focusing note: String? = nil) {
        owesNotes = false
        let page = ReleaseNotes.page(Self.version)
        let target: BrowserTab
        let source: String
        if let tab {
            target = tab
            source = "explicitTab"
        } else if let selected = selectedTab, selected.url == nil, !selected.isPrivate {
            target = selected
            source = "reusedStartTab"
        } else {
            target = insertTab()
            source = "newTab"
        }
        let privacy = preferences.privacy
        let darkChoice = defaults.string(forKey: BrowserTab.darkPagesKey) ?? BrowserTab.darkPagesDefault
        let clearCameraFolded = defaults.object(forKey: ToolbarOptions.clearCameraKey) as? Bool
            ?? ToolbarOptions.clearCameraFoldedDefault
        let clearCameraOpen = defaults.object(forKey: ToolbarOptions.clearCameraOpenKey) as? Bool
            ?? ToolbarOptions.clearCameraOpenDefault
        DiagnosticLog.record("showReleaseNotes source=\(source) tab[\(target.shortID)] tabs=\(tabs.count) split=\(splitTabID != nil) shields=\(privacy.shieldLevel.rawValue) blockScripts=\(privacy.blockScripts) darkPages=\(darkChoice) clearCamera=\(clearCameraFolded)/\(clearCameraOpen) excepted=\(isExcepted("xenonbrowser.com")) siteSettings=\(site(for: page))")
        target.wantsAddressFocus = false
        target.load(page, prefersBundled: true, routed: note != nil)
        target.focusedReportNote = note
    }

    @Published var handoffTab: UUID?
    @Published var requestedReportFix: UUID?
    /// A followed report whose fix didn’t work, waiting for the window to open a new one like it.
    @Published var stillHappeningReport: FollowedReport?
    /// An address waiting for the window to open it.
    struct Entry: Equatable {
        let url: URL
        /// Whether a link outside Xenon led here, so Open Links in Apps decides where it goes.
        var incoming = false
    }
    @Published var pendingEntry: Entry?
    private var deferredEntry: Entry?
    weak var profiles: BrowserProfiles?
    var profileScene = ""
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
        var entry: Entry { Entry(url: url, incoming: incoming) }
    }
    @Published var profilePrompt: ProfilePrompt?

    /// Decide before touching a tab, the history, or a WebKit request. An accepted
    /// switch hands the destination a URL alone, never the source request.
    @discardableResult
    func requestProfile(for url: URL, from tab: BrowserTab? = nil,
                        explicit: BrowserProfiles.Identity? = nil, newWindow: Bool = false,
                        input: String? = nil, query: String? = nil, prefersBundled: Bool = false,
                        newTab: Bool = false, incoming: Bool = false) -> Bool {
        guard !retired, let profiles, profiles.hasAlternatives,
              tab?.isPrivate != true, !alwaysOpenPrivateTabs,
              BrowserEntry.web(url) || url == BrowserEntry.link("new") || url == BrowserEntry.link("search")
        else { return false }
        // A covered window has not consented to any route. A fresh external
        // address waits for the lock. Late page callbacks cannot queue a switch.
        if covered || isBackgrounded || profiles.isLocked(profileScene) {
            if tab == nil { deferredEntry = Entry(url: url, incoming: incoming) }
            return true
        }
        if let tab, !tabs.contains(where: { $0 === tab }) { return false }
        if profilePrompt != nil { profilePrompt = nil }
        guard let target = explicit ?? profiles.destination(for: url, in: profileScene),
              target.id != profile.id else { return false }
        profilePrompt = ProfilePrompt(target: target, url: Kagi.withoutToken(url), explicit: explicit != nil,
                                      sourceID: tab?.id, newWindow: newWindow, input: input, query: query,
                                      prefersBundled: prefersBundled, newTab: newTab, incoming: incoming)
        return true
    }

    func openHere(_ prompt: ProfilePrompt) {
        guard !covered, !retired, profiles?.isLocked(profileScene) == false else { return }
        if prompt.newTab {
            newTab(isPrivate: alwaysOpenPrivateTabs, url: prompt.url, routed: true)
            return
        }
        guard let id = prompt.sourceID, !prompt.newWindow else {
            pendingEntry = prompt.entry
            return
        }
        guard let source = tabs.first(where: { $0.id == id }), !source.isPrivate, !isLocked(source) else { return }
        submit(prompt.url, input: prompt.input, query: prompt.query, in: source,
               prefersBundled: prompt.prefersBundled, routed: true)
    }

    @Published var libraryDestination: BrowserSheet?

    var alwaysOpenPrivateTabs: Bool {
        defaults.bool(forKey: Self.alwaysOpenPrivateKey)
    }

    func setAlwaysOpenPrivateTabs(_ enabled: Bool) {
        guard !retired else { return }
        defaults.set(enabled, forKey: Self.alwaysOpenPrivateKey)
        profile.defaultsChanged.send()
    }

    var showsFavoritesInPrivate: Bool {
        defaults.object(forKey: Self.showFavoritesInPrivateKey) as? Bool ?? true
    }

    func showsFavorites(in tab: BrowserTab) -> Bool {
        !tab.isPrivate || showsFavoritesInPrivate
    }

    func setShowsFavoritesInPrivate(_ enabled: Bool) {
        guard !retired else { return }
        defaults.set(enabled, forKey: Self.showFavoritesInPrivateKey)
        profile.defaultsChanged.send()
        profile.invalidateSuggestions()
    }

    private func showLibrary(_ destination: BrowserSheet) {
        if selectedTab == nil || (!alwaysOpenPrivateTabs && selectedTab?.isPrivate == true) {
            insertTab(isPrivate: alwaysOpenPrivateTabs)
        }
        libraryDestination = destination
    }

    /// The launch placeholder retires as the restored tabs arrive. Present against the surviving tab.
    private func showRestoredLibrary(_ destination: BrowserSheet) {
        guard let restoreSession else { return showLibrary(destination) }
        Task {
            await restoreSession.value
            if !retired { showLibrary(destination) }
        }
    }

    /// Single chokepoint for external links, widgets, Shortcuts, action extensions, and saved library pages.
    @discardableResult
    func openLink(_ url: URL, in tab: BrowserTab? = nil, prefersBundled: Bool = false, routed: Bool = false) -> BrowserTab {
        if !routed, requestProfile(for: url, from: tab, prefersBundled: prefersBundled) {
            return tab ?? selectedTab ?? insertTab()
        }
        let target = resolveTargetTab(preferring: tab, routed: url)
        target.load(url, prefersBundled: prefersBundled, routed: true)
        return target
    }

    func openSavedLink(_ input: String, in tab: BrowserTab? = nil) {
        guard let (url, query) = resolve(input, savedLink: true),
              !requestProfile(for: url, from: tab, input: input, query: query, prefersBundled: true) else { return }
        submit(url, input: input, query: query, in: resolveTargetTab(preferring: tab, routed: url),
               prefersBundled: true, routed: true)
    }

    /// The tab a link opens in: `tab` while it can take one, else the empty start tab in front, else a new tab.
    /// Always Open Private Tabs rules out regular and locked tabs. `url` has already passed `requestProfile`. A
    /// new tab starts on it, so its page process waits until the tab is displayed.
    private func resolveTargetTab(preferring tab: BrowserTab?, routed url: URL) -> BrowserTab {
        let isPrivate = alwaysOpenPrivateTabs
        func takesLink(_ tab: BrowserTab) -> Bool { !isPrivate || (tab.isPrivate && !isLocked(tab)) }
        if let tab, takesLink(tab), tabs.contains(where: { $0 === tab }) {
            tab.wantsAddressFocus = false
            return tab
        }
        if let selected = selectedTab, selected.url == nil, selected.isPrivate == isPrivate, takesLink(selected) {
            selected.wantsAddressFocus = false
            return selected
        }
        return insertTab(isPrivate: isPrivate, url: url, unlockIfLocked: true)
    }

    func handoffURL(for tab: BrowserTab) -> URL? {
        guard !retired, profile.ownsSystemActivity, !profile.hidesSystemActivity, tabs.contains(where: { $0 === tab }) else { return nil }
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
            shortcuts.first { $0.id == id }.flatMap { BrowserAddressResolver.resolveSaved($0.address, preferences: preferences) }
        case .bookmark: bookmarks.first { $0.id == id }?.url
        case .reading: readingList.first { $0.id == id }?.url
        }
        if let page, BrowserEntry.web(page) { open(page) }
    }

    private func importSharedPages() {
        guard !retired, let systemLibrary = profile.systemLibrary, profile.importing == nil else { return }
        profile.importing = Task {
            defer { profile.importing = nil }
            await profile.hydrateLibrary?.value
            let items = await systemLibrary.savedPages()
            let changes = await systemLibrary.readingChanges()
            guard !retired else { return }
            for (_, item) in items {
                let url = Kagi.withoutToken(item.page)
                let title = url.host ?? url.absoluteString
                switch item.action {
                case .bookmark where !isBookmarked(url): keepBookmark(Bookmark(title: title, url: url), imported: true)
                case .reading where !isInReadingList(url): keepReading(Bookmark(title: title, url: url), imported: true)
                default: break
                }
            }
            applyReadingChanges(changes.map(\.1))
            await snapshots.finish()
            await profile.indexing?.value
            await systemLibrary.remove(items.map(\.0) + changes.map(\.0))
            await systemLibrary.redrawWidget()
        }
    }

    /// Opens what the window was waiting to show. A link from outside Xenon first follows the choice saved for its
    /// site in Open Links in Apps. Without a saved choice it loads, since the person already chose this browser.
    @discardableResult
    func open(_ entry: Entry) -> Task<Void, Never>? {
        let url = cleanLink(entry.url, isPrivate: alwaysOpenPrivateTabs)
        guard entry.incoming, !retired, !covered, BrowserEntry.web(url),
              let choice = linkRules.policy(for: url).rule?.choice, choice != .deny else {
            open(entry.url, routed: true)
            return nil
        }
        if choice == .ask {
            leftAt = nil
            let tab = openLink(entry.url, routed: true)
            findInstalledApps()
            return Task {
                await appScan?.value
                guard !retired, tabs.contains(where: { $0 === tab }), case .ask(let prompt) = linkVerdict(for: url),
                      prompt.concerns(tab.url) else { return }
                tab.linkPrompt = prompt
            }
        }
        // An app that cannot show a link may send it to the browser, which would pass it back forever.
        if let returned = profile.handedLink, Date.now.timeIntervalSince(returned.date) < 10,
           case .open(let app) = linkVerdict(for: url), returned.address == app?.address(for: url) ?? url {
            profile.handedLink = nil
            open(entry.url, routed: true)
            return nil
        }
        return Task {
            _ = await LinkApp.loadedCatalog()
            var page: URL?
            if case .open(let app) = linkVerdict(for: url) { page = await self.page(for: url, in: app) }
            guard !retired else { return }
            // iOS opens another app only from a window in front, which can change during the wait above.
            guard !isBackgrounded else {
                deferredEntry = entry
                return
            }
            // Another window can change the choice during the wait.
            if let page, case .open(let app) = linkVerdict(for: url) {
                profile.handedLink = (app?.address(for: page) ?? page, .now)
                if await profile.handLink(page, app) { return }
                profile.handedLink = nil
            }
            if !retired { pendingEntry = Entry(url: entry.url) }
        }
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
        return await profile.handLink(page, app)
    }

    private func linkVerdict(for url: URL) -> LinkVerdict {
        linkRules.verdict(for: url, catalog: LinkApp.catalog, installed: installedApps)
    }

    /// A web link handed to Xenon by the system opens in a regular tab, in place of an empty start page.
    func open(_ url: URL, routed: Bool = false) {
        guard !retired, !covered else { return }
        if !routed, requestProfile(for: url) { return }
        if let route = BrowserEntry.Route(url: url) {
            leftAt = nil
            switch route {
            case .new, .private, .search:
                let tab = insertTab(isPrivate: route == .private || alwaysOpenPrivateTabs)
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
        openLink(url, routed: true)
    }

    func site(for url: URL?) -> SiteSettings {
        normalizedHost(url?.host).flatMap { siteSettings[$0] } ?? SiteSettings()
    }

    /// Change a site's settings and bring its open tabs in line. A site back on the defaults is forgotten.
    func updateSite(for url: URL?, _ change: (inout SiteSettings) -> Void) {
        guard !retired else { return }
        guard let host = normalizedHost(url?.host) else { return }
        var settings = siteSettings[host] ?? SiteSettings()
        let before = settings
        change(&settings)
        siteSettings[host] = settings == SiteSettings() ? nil : settings
        persist(siteSettings, key: Keys.sites)
        for window in profile.windows.allObjects {
            for tab in window.tabs where normalizedHost(tab.url?.host) == host {
                tab.siteSettingsChanged(from: before) { window.reloadForSettings(tab, request: $0) }
            }
        }
    }

    /// Keeps the token of a pasted Session Link; `false` when the paste holds none. `nil` forgets it.
    @discardableResult
    func setKagiSession(_ pasted: String?) async -> Bool {
        let token = pasted.flatMap(Kagi.token(from:))
        guard pasted == nil || token != nil else { return false }
        await profile.loadToken?.value
        guard !retired else { return false }
        let stored = await kagiSession.replace(with: token)
        guard !retired else { return false }
        kagiToken = stored
        return kagiToken == token
    }

    /// Apps come and go while Xenon is away.
    func findInstalledApps() {
        guard appScan == nil else { return }
        appScan = Task {
            let found = await LinkApp.installed()
            if installedApps != found { installedApps = found }
            appScan = nil
        }
    }

    func activate() {
        profile.retrySystemCopies()
        profile.paintWidget(again: true)
        importSharedPages()
        findInstalledApps()
        guard activation == nil else { return }
        activation = Task {
            await refreshFilters()
            await readSavedState()
            activation = nil
        }
    }

    /// Opens the link a tab asked about, and with `always` every later link like it. False when
    /// no app took it, or when it is no longer `asked` once the link's page is found.
    func open(_ prompt: LinkPrompt, in app: LinkApp?, always: Bool,
              while asked: @escaping @MainActor () -> Bool = { true }) async -> Bool {
        let before = linkRules
        guard !retired, before.canAnswer(prompt), await hand(prompt.url, to: app, while: asked) else { return false }
        if always, !retired, before.policy(for: prompt.url) == linkRules.policy(for: prompt.url),
           before.sites[prompt.key] == linkRules.sites[prompt.key],
           before.schemes[prompt.key] == linkRules.schemes[prompt.key] {
            linkRules.remember(opens: true, in: app, for: prompt)
        }
        return true
    }

    func forgetSite(_ host: String) {
        updateSite(for: URL(string: "https://\(host)/")) { $0 = SiteSettings() }
    }

    func saveFolder(_ name: String, under parent: Bookmark.Path, replacing old: Bookmark.Path?) {
        guard !retired else { return }
        let path = parent + [Bookmark.Folder(name)]
        guard parent.isEmpty || folders.contains(parent), !folders.contains(path), path.count <= 64 else { return }
        if let old {
            guard folders.contains(old), old.dropLast().elementsEqual(parent) else { return }
            func renamed(_ current: Bookmark.Path) -> Bookmark.Path {
                current.starts(with: old) ? path + current.dropFirst(old.count) : current
            }
            folders = folders.map(renamed)
            bookmarks = bookmarks.map { page in
                var copy = page
                copy.path = renamed(page.path)
                return copy
            }
            for window in profile.windows.allObjects { window.invalidateUndo(for: Keys.bookmarks) }
            profile.folderRenamed.send(renamed)
            persist(bookmarks, key: Keys.bookmarks)
        } else {
            folders.append(path)
        }
        persist(folders, key: Keys.folders)
        haptics.play(.libraryChange)
    }

    private func preparedBookmarks(_ pages: [Bookmark], folders paths: [Bookmark.Path]) async
        -> (pages: [Bookmark], folders: [Bookmark.Path]) {
        while true {
            let revision = profile.libraryRevision
            let merged = await BookmarkFile.merging(pages, folders: paths, into: bookmarks, folders: folders)
            if profile.libraryRevision == revision || Task.isCancelled { return merged }
        }
    }

    @discardableResult
    func importBookmarks(_ imported: [Bookmark], folders importedFolders: [Bookmark.Path] = []) async throws -> Int {
        await profile.hydrateLibrary?.value
        try Task.checkCancellation()
        let merged = await preparedBookmarks(imported, folders: importedFolders)
        try Task.checkCancellation()
        guard !retired else { throw CancellationError() }
        let count = merged.pages.count - bookmarks.count
        folders = merged.folders
        bookmarks = merged.pages
        persist(folders, key: Keys.folders)
        persist(bookmarks, key: Keys.bookmarks)
        return count
    }

    func exportBookmarks() async -> (data: Data, count: Int) {
        await profile.hydrateLibrary?.value
        let pages = bookmarks
        return (await BookmarkFile.export(pages, folders: folders), pages.count)
    }

    /// Ask for the device owner before showing private tabs. A device with no way to ask opens them.
    /// Private tabs stay behind the lock until the device's owner is confirmed. The setting's switch
    /// publishes `privateUnlocked`, so views reading this follow it.
    var privateIsLocked: Bool {
        !privateUnlocked && defaults.bool(forKey: Self.privateLockKey)
    }

    /// Whether `tab` is a private tab whose page and title stay out of sight until the owner is confirmed.
    /// Newly created private search tabs stay unlocked until backgrounding while existing private tabs stay locked.
    func isLocked(_ tab: BrowserTab) -> Bool {
        tab.isPrivate && privateIsLocked && !unlockedPrivateTabIDs.contains(tab.id)
    }

    func unlockPrivate() async {
        if await confirmOwner("Show your private tabs") {
            privateUnlocked = true
            unlockedPrivateTabIDs.removeAll()
        }
    }

    func noteBackgrounding() {
        profilePrompt = nil
        profile.resignedActive(self)
        isBackgrounded = true
        deferredHighlights = false
        if leftAt == nil { leftAt = .now }
        relock()
        for tab in tabs { tab.noteBackgrounding() }
    }

    func returnToForeground(at now: Date = .now) {
        guard !retired, !covered else { return }
        profile.becameActive(self)
        let wasBackgrounded = isBackgrounded
        isBackgrounded = false
        if let entry = deferredEntry {
            deferredEntry = nil
            if !requestProfile(for: entry.url, incoming: entry.incoming) { pendingEntry = entry }
        }
        if let leftAt {
            self.leftAt = nil
            let minutes = defaults.integer(forKey: BrowserRootView.startPageAfterKey)
            if minutes > 0, now.timeIntervalSince(leftAt) >= Double(minutes) * 60, selectedTab?.url != nil {
                insertTab()
            }
        }
        if wasBackgrounded {
            for tab in tabs where tab !== selectedTab && tab !== splitTab {
                tab.clearBackgroundSuspension()
            }
            resumeDisplayedTabs()
        }
    }

    /// Where the hinge of an iPhone Duo last counted as moved, in degrees.
    private var hingeAngle: Double?

    /// The scene stays active while the device opens or closes. A hinge at rest reports small changes too.
    func noteHinge(from old: Double?, to new: Double?) {
        guard let new, let last = hingeAngle ?? old else { return hingeAngle = new }
        guard abs(new - last) >= 10 else { return hingeAngle = last }
        hingeAngle = new
        DiagnosticLog.record("hinge \(Int(last)) -> \(Int(new))")
        for tab in [selectedTab, splitTab].compactMap({ $0 }) { tab.noteFolding() }
    }

    private func resumeDisplayedTabs() {
        guard !isBackgrounded else { return }
        for tab in [selectedTab, splitTab].compactMap({ $0 }) where !isLocked(tab) {
            tab.resumeAfterForeground()
        }
    }

    private func relock() {
        lockGeneration += 1
        unrecordedSitesUnlocked = false
        historyUnlocked = false
        relockPrivate()
    }

    private func relockPrivate() {
        privateUnlocked = false
        unlockedPrivateTabIDs.removeAll()
        if privateIsLocked {
            for tab in tabs where tab.isPrivate {
                tab.endPageInteraction()
                tab.clearPagePreview()
            }
        }
    }

    func setPrivateLock(_ enabled: Bool) async {
        await setLock(enabled, key: Self.privateLockKey, reason: "Turn off the private browsing lock") { window in
            if window === self {
                window.privateUnlocked = true
                window.unlockedPrivateTabIDs.removeAll()
            } else {
                window.relockPrivate()
            }
        }
    }

    func setUnrecordedSitesLock(_ enabled: Bool) async {
        await setLock(enabled, key: Self.unrecordedSitesLockKey, reason: "Turn off the Unrecorded Sites lock") { window in
            window.unrecordedSitesUnlocked = window === self
        }
    }

    var historyLocked: Bool {
        !historyUnlocked && defaults.bool(forKey: Self.historyLockKey)
    }

    func unlockHistory() async {
        if await confirmOwner("Show your browsing history") { historyUnlocked = true }
    }

    func setHistoryLock(_ enabled: Bool) async {
        await setLock(enabled, key: Self.historyLockKey, reason: "Turn off the History lock") { window in
            window.historyUnlocked = window === self
            window.invalidateSuggestions()
        }
    }

    private func setLock(_ enabled: Bool, key: String, reason: String, update: (BrowserStore) -> Void) async {
        if !enabled {
            guard await confirmOwner(reason) else { return }
        }
        guard !retired else { return }
        defaults.set(enabled, forKey: key)
        for window in profile.windows.allObjects {
            window.lockGeneration += 1
            update(window)
        }
    }

    private func confirmOwner(_ reason: String) async -> Bool {
        let generation = lockGeneration
        return await authenticateOwner(reason) && generation == lockGeneration
    }

    var unrecordedSitesLocked: Bool {
        !unrecordedSitesUnlocked && defaults.bool(forKey: Self.unrecordedSitesLockKey)
    }

    func unlockUnrecordedSites() async {
        if await confirmOwner("Show your Unrecorded Sites") { unrecordedSitesUnlocked = true }
    }

    var unrecordedSites: Set<String> { profile.unrecordedSites }

    var excludeAdultSites: Bool {
        defaults.bool(forKey: Self.excludeAdultSitesKey)
    }

    func setExcludeAdultSites(_ enabled: Bool) {
        guard !retired else { return }
        defaults.set(enabled, forKey: Self.excludeAdultSitesKey)
        profile.defaultsChanged.send()
        profile.invalidateSuggestions()
        guard enabled else { return }
        if profile.hydrateLibrary != nil { profile.purgedAdultSites = true }
        let before = history.count
        history.removeAll { AdultSiteList.matchesBundled($0.url.host) }
        if history.count != before {
            persist(history, key: Keys.history)
        }
        for window in profile.windows.allObjects { window.invalidateUndo(for: Keys.history) }
        profile.purgeClosedTabs()
        if AdultSiteList.bundled.current == nil {
            Task { [weak self] in
                await AdultSiteList.loading.value
                self?.profile.reconcileAdultSiteExclusion()
            }
        }
    }

    func isUnrecorded(_ url: URL?) -> Bool {
        Self.isUnrecorded(url?.host, manual: unrecordedSites, excludeAdultSites: excludeAdultSites)
    }

    func isManuallyUnrecorded(_ url: URL?) -> Bool {
        Self.matches(url?.host, in: unrecordedSites)
    }

    func isAutomaticallyUnrecorded(_ url: URL?) -> Bool {
        excludeAdultSites && AdultSiteList.matchesBundled(url?.host)
    }

    nonisolated static func isUnrecorded(_ host: String?, manual: Set<String>, excludeAdultSites: Bool) -> Bool {
        matches(host, in: manual) || (excludeAdultSites && AdultSiteList.matchesBundled(host))
    }

    func addUnrecordedSite(_ host: String) {
        guard !retired else { return }
        guard !Self.matches(host, in: unrecordedSites), let host = normalizedHost(host) else { return }
        profile.unrecordedSites.insert(host)
        persist(Array(unrecordedSites).sorted(), key: Keys.unrecordedSites)
        // A launch read may finish even after the user removes the new rule.
        if profile.hydrateLibrary != nil { profile.removedHosts.insert(host) }
        history.removeAll { Self.matches($0.url.host, in: [host]) }
        persist(history, key: Keys.history)
        for window in profile.windows.allObjects { window.invalidateUndo(for: Keys.history) }
        profile.purgeClosedTabs()
        haptics.play(.libraryChange)
    }

    func resumeRecording(for host: String) async {
        guard let host = normalizedHost(host) else { return }
        await removeUnrecordedSites(unrecordedSites.filter { host.isHost(within: $0) })
    }

    func removeUnrecordedSite(_ host: String) async {
        await removeUnrecordedSites([host])
    }

    private func removeUnrecordedSites(_ sites: Set<String>) async {
        guard !retired else { return }
        guard !sites.isEmpty else { return }
        if unrecordedSitesLocked {
            guard await confirmOwner("Remove a website from Unrecorded Sites") else { return }
        }
        // Keep the persisted rule until both activity stores are clean. A restart
        // before then replays the purge, even for a removal during launch.
        let generation = lockGeneration
        profile.purgeClosedTabs()
        await profile.hydrateLibrary?.value
        await snapshots.finish(includingPictures: false)
        guard generation == lockGeneration, !sites.isDisjoint(with: unrecordedSites) else { return }
        profile.unrecordedSites.subtract(sites)
        persist(Array(unrecordedSites).sorted(), key: Keys.unrecordedSites)
        haptics.play(.libraryChange)
    }

    /// Existing private-tab preferences allow devices without a passcode. A profile always requires proof.
    private static func authenticate(_ reason: String, ifUnavailable fallback: Bool) async -> Bool {
        let context = LAContext()
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else { return fallback }
        return (try? await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)) == true
    }

    func toggleSplitView() {
        if splitTabID != nil {
            splitTabID = nil
            return
        }
        if let alternative = tabs.first(where: { $0.id != selectedTabID }) {
            splitTabID = alternative.id
        } else {
            splitTabID = newTab(select: false).id
        }
    }

    func openInSplitView(_ tab: BrowserTab) {
        guard selectedTab != nil else { return select(tab) }
        if tab.id == selectedTabID {
            splitTabID = newTab(select: false).id
        } else {
            splitTabID = tab.id
        }
    }

    /// Whether a site has a setting of its own, its content blockers included.
    func setAutomaticReader(_ enabled: Bool, for tab: BrowserTab) {
        if tab.isPrivate {
            tab.setPrivateReader(enabled)
        } else {
            updateSite(for: tab.url) { $0.reader = enabled ? true : nil }
        }
    }

    func setPopUpBanners(_ value: Bool?, for tab: BrowserTab) {
        if tab.isPrivate {
            tab.setPrivatePopUpBanners(value)
        } else {
            updateSite(for: tab.url) { $0.popUpBanners = value }
        }
    }

    /// The site controls speak for the page they are used on last, over the zoom its tab was given from the page menu.
    func setZoom(_ value: Double?, for tab: BrowserTab) {
        updateSite(for: tab.url) { $0.zoom = value }
        tab.zoom = nil
    }

    func siteHasOwnSettings(_ url: URL?, in tab: BrowserTab? = nil) -> Bool {
        guard let host = normalizedHost(url?.host) else { return false }
        var settings = siteSettings[host] ?? SiteSettings()
        if let tab, tab.isPrivate {
            settings.reader = tab.usesAutomaticReader ? true : nil
            settings.popUpBanners = tab.popUpBannerOverride
            settings.location = nil
        }
        return settings != SiteSettings() || shieldExceptions.contains(host)
    }

    /// Put the tab's site back on the settings every site gets, leaving every other site as it is.
    func resetSite(for tab: BrowserTab) {
        guard let host = normalizedHost(tab.url?.host) else { return }
        if tab.isPrivate {
            tab.setPrivateReader(false)
            tab.setPrivatePopUpBanners(nil)
            updateSite(for: tab.url) { $0 = SiteSettings(reader: $0.reader, popUpBanners: $0.popUpBanners, location: $0.location) }
        } else {
            forgetSite(host)
        }
        tab.zoom = nil
        if shieldExceptions.contains(host) { toggleShields(for: tab, feedback: .silent) }
    }

    func shieldsAreEnabled(for url: URL?) -> Bool {
        guard preferences.privacy.shieldLevel != .off else { return false }
        guard let host = url?.host else { return true }
        return !isExcepted(host)
    }

    func toggleShields(for tab: BrowserTab, feedback: BrowserHaptics.Feedback = .actionOwned) {
        guard !retired else { return }
        guard let host = normalizedHost(tab.url?.host) else { return }
        let wasEnabled = shieldsAreEnabled(for: tab.url)
        if shieldExceptions.contains(host) {
            shieldExceptions.remove(host)
        } else {
            shieldExceptions.insert(host)
        }
        persist(Array(shieldExceptions).sorted(), key: Keys.shieldExceptions)
        tab.loadedWebView?.stopLoading()
        profile.updatePrivacy(reload: tab)
        // A parent domain's exception can still cover this site.
        if feedback == .actionOwned, allowsBlocking(isPrivate: tab.isPrivate), wasEnabled != shieldsAreEnabled(for: tab.url) {
            haptics.play(.tap)
        }
    }

    func refreshPrivacy() {
        profile.updatePrivacy(reload: selectedTab)
    }

    func isBookmarked(_ url: URL) -> Bool {
        bookmarks.contains { savedDestination($0.url) == savedDestination(url) }
    }

    func toggleBookmark(for tab: BrowserTab) { togglePage(of: tab, toggleBookmark(_:_:)) }

    func toggleBookmark(_ title: String, _ url: URL) {
        if let page = bookmarks.first(where: { savedDestination($0.url) == savedDestination(url) }) {
            removeBookmark(page)
        } else {
            keepBookmark(Bookmark(title: title, url: url))
        }
    }

    func keepBookmark(_ page: Bookmark, imported: Bool = false) {
        guard page.path.isEmpty || folders.contains(page.path) else { return }
        keep(page, in: \.bookmarks, key: Keys.bookmarks, kind: .bookmarkSaved, action: "Undo bookmark", imported: imported)
    }

    func removeBookmark(_ page: Bookmark) {
        remove(page.id, from: \.bookmarks, key: Keys.bookmarks, kind: .bookmarkRemoved)
    }

    /// Keep, for the next cold start, which tab is in front and a picture of its page to show until that page
    /// has loaded again. A private tab leaves none, and neither does a tab with Tab Previews off.
    @discardableResult
    func noteLeaving() -> Task<Void, Never> {
        guard !retired else { return Task {} }
        profile.resignedActive(self)
        persistSession()
        launchPictureRequest = UUID()
        profile.forgetPicture(for: session)
        let save = protectChanges()
        guard !covered, let tab = selectedTab, !tab.isPrivate, tab.canKeepPage,
              let url = tab.url, let webView = tab.loadedWebView else { return save }
        let scroll = webView.scrollView
        let picture = LaunchPicture(url: url, top: scroll.contentOffset.y + scroll.contentInset.top)
        let request = launchPictureRequest
        let generation = tab.previewGeneration
        tab.capturePagePreview { [weak self, weak tab] image in
            guard let self, let tab, let image, launchPictureRequest == request,
                  selectedTab === tab, tab.url == url, tab.canKeepPage else { return }
            let file = session.file
            snapshots.updatePicture { [weak self, weak tab] in
                try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                guard let data = image.jpegData(compressionQuality: 0.8),
                      (try? data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])) != nil
                else { return }
                await MainActor.run { [weak self, weak tab] in
                    guard let self, let tab, launchPictureRequest == request, selectedTab === tab,
                          tab.url == url, tab.canKeepPage, tab.previewsEnabled,
                          tab.previewGeneration == generation else { return }
                    persist(picture, key: session.picture)
                }
            }
            protectChanges()
        }
        return save
    }

    /// Keep the process eligible to finish work after the scene resigns. Never wait for WebKit.
    @discardableResult
    private func protectChanges() -> Task<Void, Never> {
        let application = UIApplication.shared
        var identifier = UIBackgroundTaskIdentifier.invalid
        let finish: @MainActor @Sendable () -> Void = {
            if identifier != .invalid {
                application.endBackgroundTask(identifier)
                identifier = .invalid
            }
        }
        identifier = application.beginBackgroundTask(withName: "Save browsing session", expirationHandler: finish)
        return Task {
            await restoreSession?.value
            await profile.hydrateLibrary?.value
            await snapshots.finish()
            finish()
        }
    }

    private struct LaunchPicture: Codable, Sendable {
        let url: URL
        let top: Double
    }

    func clearHistory(in range: Range<Date>, only id: UUID? = nil) {
        guard !retired else { return }
        profile.invalidateHistory()
        if profile.hydrateLibrary != nil, id == nil { profile.removedDates.append(range) }
        let old = history.first { $0.id == id }
        var removedVisits = false
        history = history.compactMap { entry in
            if let id, entry.id != id { return entry }
            let remaining = entry.excluding(range)
            if remaining?.visitCount != entry.visitCount { removedVisits = true }
            return remaining
        }.sorted { $0.lastVisitedAt > $1.lastVisitedAt }
        notice = nil
        if let old {
            let remaining = old.excluding(range)
            offerUndo(for: Keys.history, kind: .visitRemoved, action: "Undo removal") { store in
                guard store.history.first(where: { $0.id == old.id }) == remaining,
                      !store.history.contains(where: { $0.id != old.id && store.historyKey($0.url) == store.historyKey(old.url) })
                else { return }
                store.history.removeAll { $0.id == old.id }
                store.history.append(old)
                store.history.sort { $0.lastVisitedAt > $1.lastVisitedAt }
                store.persist(store.history, key: Keys.history)
                store.haptics.play(.libraryChange)
            }
        }
        persist(history, key: Keys.history)
        protectChanges()
        if removedVisits { haptics.play(.discard) }
    }

    func clearHistory() {
        guard !retired else { return }
        if removeHistory() { haptics.play(.discard) }
    }

    func clearHistoryAndWebsiteData() async {
        var changed = removeHistory()
        // WebKit doesn't report a removal count. Only check for records if history was empty.
        if !changed { changed = !(await websiteData()).isEmpty }
        await clearWebsiteData()
        if changed { haptics.play(.discard) }
    }

    private func removeHistory() -> Bool {
        guard !retired else { return false }
        let changed = !history.isEmpty || !pastSearches.isEmpty
        notice = nil
        profile.invalidateHistory()
        if profile.hydrateLibrary != nil { profile.clearedHistory = true }
        history.removeAll()
        persist(history, key: Keys.history)
        pastSearches.removeAll()
        persist(pastSearches, key: Keys.searches)
        siteIcons.clear()
        protectChanges()
        return changed
    }

    func websiteData() async -> [WKWebsiteDataRecord] {
        await websiteDataStore.records()
    }

    func clearWebsiteData(for records: [WKWebsiteDataRecord]? = nil) async {
        guard !retired else { return }
        if let records {
            await websiteDataStore.remove(records)
        } else {
            await websiteDataStore.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
        }
    }

    private func makeTab(
        url: URL? = nil,
        title: String = BrowserTab.startTitle,
        isPrivate: Bool = false,
        group: UUID? = nil,
        pinned: Bool = false,
        prefersBundled: Bool = false,
        restoring: Bool = false
    ) -> BrowserTab {
        let destination = restoring ? url : url.map { cleanLink($0, isPrivate: isPrivate) }
        let tab = BrowserTab(url: destination, title: title, isPrivate: isPrivate, group: group,
                             prefersBundled: prefersBundled, restoring: restoring, defaults: defaults,
                             clock: profile.clock, websiteDataStore: websiteDataStore)
        tab.isPinned = pinned && !isPrivate
        bind(tab)
        return tab
    }

    private func bind(_ tab: BrowserTab) {
        let isPrivate = tab.isPrivate
        tab.requestProfile = { [weak self, weak tab] url, newWindow in
            guard let self, let tab else { return false }
            return requestProfile(for: url, from: tab, newWindow: newWindow)
        }
        tab.onBackgroundLink = { [weak self, weak tab] url in
            guard let self, !retired, !covered, let tab, tabs.contains(where: { $0 === tab }), !isLocked(tab) else { return }
            let child = makeTab(url: url, isPrivate: tab.isPrivate, group: tab.group)
            child.linkSourceID = tab.id
            tabs.append(child)
            persistSession()
        }
        tab.onNavigation = { [weak self] tab, url, title, countsAsVisit in
            self?.recordNavigation(tab: tab, url: url, title: title, countsAsVisit: countsAsVisit)
        }
        tab.handLink = { [weak self, weak tab] url, app in
            guard let self, let departure = tab?.departures else { return false }
            return await hand(url, to: app) { [weak self, weak tab] in
                guard let self, let tab, tabs.contains(where: { $0 === tab }), !isLocked(tab) else { return false }
                return tab.departures == departure
            }
        }
        tab.onOpenWindow = { [weak self, weak tab] configuration, url, prompt in
            guard let self, !retired, !covered, let tab, tabs.contains(where: { $0 === tab }) else { return nil }
            let child = makeTab(isPrivate: tab.isPrivate, group: tab.group)
            if tab.isPrivate, !isLocked(tab), privateIsLocked { unlockedPrivateTabIDs.insert(child.id) }
            let view = child.openWindow(configuration, from: tab.id, url: url, prompt: prompt)
            tabs.append(child)
            if splitTabID == tab.id { splitTabID = child.id }
            else if selectedTabID == tab.id { select(child) }
            persistSession()
            return view
        }
        tab.onCloseWindow = { [weak self] child, openerID in
            guard let self, tabs.contains(where: { $0 === child }) else { return }
            close([child.id], includingPinned: true, returningTo: openerID, scripted: true)
        }
        tab.cleanLink = { [weak self] url in
            self?.cleanLink(url, isPrivate: isPrivate) ?? url
        }
        tab.linkVerdict = { [weak self] url in
            guard let self, !retired else { return .stay }
            return linkVerdict(for: url)
        }
        tab.onAppFound = { [weak self, weak tab] url in
            // With other links allowed, a site whose app took a link is listed so it can be turned off.
            // UIKit may answer after another window changed the rule or this tab closed.
            guard let self, let tab, !isPrivate, tabs.contains(where: { $0 === tab }),
                  url.isHTTPOrHTTPS, let host = normalizedHost(url.host),
                  linkRules.sites[host] == nil, tab.linkVerdict(url) == .open(nil)
            else { return }
            linkRules.sites[host] = LinkRule(opens: true)
        }
        tab.siteSettings = { [weak self] url in self?.site(for: url) ?? SiteSettings() }
        tab.rememberDarkPage = { [weak self] url, choice in self?.updateSite(for: url) { $0.darkPage = choice } }
        tab.rememberLocation = { [weak self] url, allowed in self?.updateSite(for: url) { $0.location = allowed } }
        tab.downloads = downloads
        tab.siteIcons = siteIcons
        tab.waitingForToken = { [weak self] in self?.profile.loadToken != nil }
        tab.kagiToken = { [weak self] in self?.kagiToken }
        tab.canShowReports = { [weak self] in self?.canShowReports == true }
        tab.isSceneBackgrounded = { [weak self] in self?.isBackgrounded == true }
        tab.isDisplayedInWindow = { [weak self, weak tab] in
            guard let self, !covered, !retired, let tab else { return false }
            return selectedTab === tab || splitTab === tab
        }
        tab.pageAccess = { [weak self, weak tab] in
            guard let self, let tab, !discarded, !covered, !isLocked(tab) else { return .locked }
            return parked ? .parked : .available
        }
        tab.isExcepted = { [weak self] url in
            guard let self, let host = url.host else { return false }
            return isExcepted(host)
        }
        if rulesReady { configure(tab) }
    }

    private func recordNavigation(tab: BrowserTab, url: URL, title: String, countsAsVisit: Bool) {
        guard !retired, !tab.isPrivate, tabs.contains(where: { $0.id == tab.id }) else { return }
        persistSession()
        let url = Kagi.withoutToken(url)
        guard tab.canKeepPage, countsAsVisit, url.isHTTPOrHTTPS else { return }

        if profile.support.unlockAppearance(for: url) {
            tab.offeredTheme = .t3
        }

        guard !isUnrecorded(url) else { return }
        let key = historyKey(url)
        if let index = history.firstIndex(where: { historyKey($0.url) == key }) {
            history[index].recordVisit(title: title)
            let entry = history.remove(at: index)
            history.insert(entry, at: 0)
        } else {
            history.insert(HistoryEntry(title: title, url: url), at: 0)
            if history.count > 1_000 { history.removeLast(history.count - 1_000) }
        }
        persist(history, key: Keys.history)
    }

    private func schedulePrivacyUpdate(reload tabToReload: BrowserTab? = nil) {
        if let tabToReload, tabToReload.loadedWebView != nil { pendingSettingsReloads[tabToReload.id] = .privacy }
        privacyUpdateNeeded = true
        guard !retired, profile.filtersReady, privacyUpdateTask == nil else { return }
        privacyUpdateTask = Task { [weak self] in
            await self?.applyPendingPrivacyUpdates()
        }
    }

    private func applyPendingPrivacyUpdates() async {
        defer { privacyUpdateTask = nil }
        while privacyUpdateNeeded, !retired, !Task.isCancelled {
            privacyUpdateNeeded = false
            let settings = preferences.privacy
            let exceptions = Array(shieldExceptions)
            do {
                let json = try await Task.detached(priority: .userInitiated) {
                    try ContentBlockerRuleGenerator.makeJSON(settings: settings, exceptions: exceptions)
                }.value
                if currentRuleJSON != json {
                    currentRuleList = try await filterLists.builtInRules(json)
                    currentRuleJSON = json
                }
                if privacyError != nil { privacyError = nil }
            } catch {
                if !Task.isCancelled { privacyError = error.localizedDescription }
            }
            guard !retired, !Task.isCancelled else { return }
            guard !privacyUpdateNeeded else { continue }
            rulesReady = true
            applyPrivacyToTabs()
            applyPendingSettingsReloads()
        }
    }

    private func applyPendingSettingsReloads() {
        guard !pendingSettingsReloads.isEmpty else { return }
        let reload = pendingSettingsReloads
        pendingSettingsReloads.removeAll()
        for tab in tabs {
            if let request = reload[tab.id] { reloadForSettings(tab, request: request) }
        }
    }

    private func reloadForSettings(_ tab: BrowserTab, request: BrowserTab.SettingsReload) {
        guard tab.loadedWebView != nil else { return }
        // A pending privacy refresh already covers a desktop change, even if the page moves on.
        if case .privacy = pendingSettingsReloads[tab.id] { return }
        // A privacy change can finish after the window has locked again.
        if isLocked(tab) {
            pendingSettingsReloads[tab.id] = request
        } else {
            tab.applySettingsReload(request)
        }
    }

    private func applyPrivacyToTabs() {
        guard !retired else { return }
        for tab in tabs { configure(tab) }
    }

    func cleanLink(_ url: URL, isPrivate: Bool) -> URL {
        guard url.query != nil, shieldsAreEnabled(for: url), allowsBlocking(isPrivate: isPrivate) else { return url }
        return preferences.privacy.cleanedLink(url, rules: filterLists.linkRules)
    }

    private func allowsBlocking(isPrivate: Bool) -> Bool {
        !isPrivate || (defaults.object(forKey: Self.privateBlockingKey) as? Bool ?? true)
    }

    private func configure(_ tab: BrowserTab) {
        let blocks = allowsBlocking(isPrivate: tab.isPrivate)
        let privacy = preferences.privacy
        tab.configurePrivacy(
            ruleList: blocks ? currentRuleList : nil,
            filters: !blocks || privacy.shieldLevel == .off ? [] : profile.activeFilters,
            settings: privacy
        )
    }

    private func persistSession() {
        guard restoreSession == nil else { return }
        let saved = tabs.compactMap { tab -> SavedTab? in
            guard !tab.isPrivate, tab.canKeepPage else { return nil }
            return SavedTab(title: tab.title, url: tab.url, group: tab.group, pinned: tab.isPinned ? true : nil,
                            selected: tab.id == selectedTabID ? true : nil)
        }
        guard saved != lastSavedTabs else { return }
        lastSavedTabs = saved
        persist(saved, key: session.tabs)
    }

    private func savedDestination(_ url: URL) -> String { url.absoluteString }

    private func historyKey(_ url: URL) -> String {
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.fragment = nil
        return components?.string ?? url.absoluteString
    }

    private func normalizedHost(_ host: String?) -> String? { Self.siteHost(host) }

    /// The name a site's settings are kept under.
    nonisolated static func siteHost(_ host: String?) -> String? {
        DomainName.normalize(host)
    }

    private func isExcepted(_ host: String) -> Bool {
        Self.matches(host, in: shieldExceptions)
    }

    nonisolated private static func matches(_ host: String?, in sites: Set<String>) -> Bool {
        guard !sites.isEmpty, let host = siteHost(host) else { return false }
        return DomainName.matches(host, in: sites)
    }

    private func persist<T: Encodable & Sendable>(_ value: T, key: String) {
        guard !retired else { return }
        saveSharedState(value, key: key)
    }

    // Hydration belongs to the profile even when the window that started it has retired.
    private func saveSharedState<T: Encodable & Sendable>(_ value: T, key: String) {
        if profile.hydrateLibrary != nil, [Keys.bookmarks, Keys.folders, Keys.readingList, Keys.shortcuts, Keys.history].contains(key),
           !(key == Keys.history && profile.clearedHistory) {
            profile.pendingLibraryWrites.insert(key)
            return
        }
        snapshots.save(value, key: key)
        if key == Keys.shortcuts { profile.sync.changed(.favorites) }
        if key == Keys.readingList { profile.sync.changed(.readingList) }
        if [Keys.bookmarks, Keys.readingList, Keys.shortcuts].contains(key) { profile.refreshSystemLibrary() }
    }

    nonisolated private static func read<T: Decodable>(_ defaults: UserDefaults, _ type: T.Type, key: String) -> T? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    private struct SavedTab: Codable, Equatable, Sendable {
        let title: String
        let url: URL?
        var group: UUID?
        var pinned: Bool?
        /// Set on the tab in front, which a cold start opens on.
        var selected: Bool?
    }

    /// Bind the old keys atomically on the main actor before either scene starts its
    /// asynchronous restore. Keeping the original slot avoids copying a large session.
    fileprivate struct Session: Sendable {
        let tabs: String
        let groups: String
        let closed: String
        let picture: String
        let file: URL

        init(id: String, original: String?, directory: URL) {
            let suffix = original == id ? "" : "." + id
            tabs = Keys.session + suffix
            groups = Keys.groups + suffix
            closed = Keys.recentlyClosed + suffix
            picture = Keys.launchPicture + suffix
            file = directory.appending(component: "LaunchPicture\(suffix).jpg")
        }
    }

    private enum Keys {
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

/// Pages offered as favorites, under the heading they come from.
struct FavoriteOffers: Identifiable {
    let title: String
    let pages: [Bookmark]
    var id: String { title }
}

extension BrowserTab {
    var set: TabSet { TabSet(isPrivate: isPrivate, group: group) }
}

/// Downloaded articles are private app data, separate from the Files-visible Downloads directory.
fileprivate actor OfflineArticles {
    let directory: URL
    private var disposed = false
    init(directory: URL) { self.directory = directory }
    func dispose() { disposed = true }

    func fetch(_ url: URL) async throws -> String {
        guard url.isHTTPOrHTTPS else { throw URLError(.unsupportedURL) }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (data, _) = try await session.boundedData(for: URLRequest(url: url), maxBytes: 8 * 1024 * 1024) {
            ["text/html", "application/xhtml+xml", "text/plain"].contains($0.mimeType ?? "")
        }
        guard let html = String(data: data, encoding: .utf8) else { throw URLError(.cannotDecodeContentData) }
        return html
    }

    func write(_ text: String) throws -> UUID {
        guard !disposed else { throw CancellationError() }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let id = UUID()
        try Data(text.utf8).write(to: directory.appending(path: id.uuidString), options: [.atomic, .completeFileProtection])
        return id
    }

    func text(_ id: UUID) throws -> String {
        try String(contentsOf: directory.appending(path: id.uuidString), encoding: .utf8)
    }

    func remove(_ id: UUID) { try? FileManager.default.removeItem(at: directory.appending(path: id.uuidString)) }
}

extension WKWebsiteDataStore {
    /// Every kind of data each site has stored, as Website Data and the Connection panel list it.
    func records() async -> [WKWebsiteDataRecord] {
        await dataRecords(ofTypes: Self.allWebsiteDataTypes())
    }

    /// Removes all of these sites' data, the one path Website Data and the Connection panel share.
    func remove(_ records: [WKWebsiteDataRecord]) async {
        await removeData(ofTypes: Self.allWebsiteDataTypes(), for: records)
    }
}
