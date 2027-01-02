import Foundation
import LocalAuthentication
import WebKit
import XenonCore

/// Content blocking, site settings, unrecorded sites and the locks of one window.
@MainActor @Observable
final class PrivacyController {
    @ObservationIgnored private unowned let browser: BrowserStore
    private let profile: BrowserStore.Profile
    private typealias Keys = BrowserStore.Keys

    init(browser: BrowserStore) {
        self.browser = browser
        profile = browser.profile
    }

    private(set) var privacyError: String?
    /// Whether a locked private side has been opened since the app last left the screen.
    private(set) var privateUnlocked = false {
        didSet {
            // A window can relock while its open tabs are being ranked for an address or favorite.
            browser.library.invalidateSuggestions()
            // Disabling the shared lock also makes other windows' private tabs available.
            if !privateIsLocked {
                if privacyUpdateTask == nil, !privacyUpdateNeeded {
                    applyPendingSettingsReloads()
                }
                browser.tabManager.resumeDisplayedTabs()
            }
            browser.endBlend?()
        }
    }

    private(set) var unrecordedSitesUnlocked = false
    private(set) var historyUnlocked = false { didSet { browser.library.invalidateSuggestions() } }
    private(set) var unlockedPrivateTabIDs: Set<UUID> = []
    @ObservationIgnored private var lockGeneration = 0

    static let unrecordedSitesLockKey = "xenon.unrecordedSites.lock"
    nonisolated static let excludeAdultSitesKey = "xenon.privacy.excludeAdultSites"
    static let historyLockKey = "xenon.privacy.lockHistory"
    static let privateLockKey = "xenon.private.lock"
    static let privateBlockingKey = "xenon.private.block"
    static let alwaysOpenPrivateKey = "xenon.private.alwaysOpen"
    static let showFavoritesInPrivateKey = "xenon.private.showFavorites"
    @ObservationIgnored private var privacyUpdateTask: Task<Void, Never>?
    @ObservationIgnored private var privacyUpdateNeeded = false
    @ObservationIgnored private var pendingSettingsReloads: [UUID: BrowserTab.SettingsReload] = [:]
    @ObservationIgnored private(set) var rulesReady = false

    /// Open the first page with cached rules and built-in shields. Compile missing lists as it loads.
    func startContentRules() {
        guard !browser.retired else { return }
        if profile.initialFiltersTask == nil {
            profile.initialFiltersTask = Task { [profile] in
                await profile.restoreSettings?.value
                guard !profile.disposed else { return }
                await profile.filterLists.load(compiling: false, settings: profile.preferences.privacy)
                guard !profile.disposed else { return }
                profile.filtersReady = true
                profile.updatePrivacy()
                // Let built-in shields unlock waiting restored pages before compiling missing filter lists.
                for window in profile.windows.allObjects { await window.privacy.privacyUpdateTask?.value }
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
        guard !browser.retired else { return }
        startContentRules()
        await profile.initialFiltersTask?.value
        await privacyUpdateTask?.value
    }

    /// A daily refresh never holds a page that can already open with the local edition.
    func refreshFilters() async {
        let browser = browser
        await prepareContentRules()
        guard !browser.retired else { return }
        await profile.filterLists.refresh(settings: profile.preferences.privacy)
    }

    func setFilter(_ source: FilterLists.Source, enabled: Bool) async {
        guard !browser.retired else { return }
        profile.filterLists.setEnabled(enabled, for: source)
        profile.applyFilters()
        _ = await profile.filterLists.rebuild(profile.preferences.privacy).value
    }

    deinit {
        privacyUpdateTask?.cancel()
    }

    var alwaysOpenPrivateTabs: Bool {
        profile.flag(Self.alwaysOpenPrivateKey)
    }

    func setAlwaysOpenPrivateTabs(_ enabled: Bool) {
        guard !browser.retired else { return }
        profile.setFlag(enabled, Self.alwaysOpenPrivateKey)
    }

    var showsFavoritesInPrivate: Bool {
        profile.flag(Self.showFavoritesInPrivateKey, unset: true)
    }

    func showsFavorites(in tab: BrowserTab) -> Bool {
        !tab.isPrivate || showsFavoritesInPrivate
    }

    func setShowsFavoritesInPrivate(_ enabled: Bool) {
        guard !browser.retired else { return }
        profile.setFlag(enabled, Self.showFavoritesInPrivateKey)
        profile.invalidateSuggestions()
    }

    func site(for url: URL?, in tab: BrowserTab? = nil) -> SiteSettings {
        guard let host = DomainName.normalize(url?.host) else { return SiteSettings() }
        let saved = profile.siteSettings[host] ?? SiteSettings()
        guard tab?.isPrivate == true else { return saved }
        if let settings = profile.privateSiteSettings[host] { return settings }
        return Self.inherited(from: saved)
    }

    /// Location belongs to WebKit in private browsing. Dark Page resolves the saved choice
    /// together with the private appearance preference, underneath an explicit override.
    private static func inherited(from saved: SiteSettings?) -> SiteSettings {
        var inherited = saved ?? SiteSettings()
        inherited.location = nil
        inherited.darkPage = nil
        return inherited
    }

    /// The first private edit copies the site's choices. Even an empty copy can mask a saved value.
    func updateSite(for url: URL?, in source: BrowserTab? = nil, _ change: @escaping (inout SiteSettings) -> Void) {
        guard !browser.retired, let host = DomainName.normalize(url?.host) else { return }
        if let source, !browser.holds(source) { return }
        let before = site(for: url, in: source)
        var settings = before
        change(&settings)
        let isPrivate = source?.isPrivate == true
        profile.replayOnSavedSettings { saved in
            if isPrivate {
                var settings = saved.privateSites[host] ?? Self.inherited(from: saved.sites[host])
                change(&settings)
                saved.privateSites[host] = settings
            } else {
                var settings = saved.sites[host] ?? SiteSettings()
                change(&settings)
                saved.sites[host] = settings == SiteSettings() ? nil : settings
            }
        }
        if isPrivate {
            profile.privateSiteSettings[host] = settings
        } else {
            profile.siteSettings[host] = settings == SiteSettings() ? nil : settings
            browser.persist(profile.siteSettings, key: Keys.sites)
        }
        for window in profile.windows.allObjects {
            for tab in window.tabManager.tabs where !isPrivate || tab.isPrivate {
                var old = before, new = settings
                if tab.isPrivate, !isPrivate, let overrides = profile.privateSiteSettings[host] {
                    // Saved Dark Page changes still reach a private site following its inherited mode.
                    guard overrides.darkPage == nil, before.darkPage != settings.darkPage else { continue }
                    old = SiteSettings(darkPage: before.darkPage)
                    new = SiteSettings(darkPage: settings.darkPage)
                }
                tab.siteSettingsChanged(for: host, from: old, to: new) {
                    window.privacy.reloadForSettings(tab, request: $0)
                }
            }
        }
    }

    /// Every site's layout while the window is wide. Choosing either way answers the question for good.
    func setDesktopWhenWide(_ enabled: Bool) {
        guard !browser.retired else { return }
        profile.setFlag(enabled, DesktopSites.allSitesKey)
        profile.setFlag(true, DesktopSites.retiredKey)
    }

    func offersDesktop(in tab: BrowserTab, folds: Bool) -> Bool {
        // Other devices stop here, before the toolbar depends on the site's settings.
        guard folds, browser.layout == .wide, !browser.retired, tab.url != nil, tab.pageError == nil,
              let page = tab.websiteShown else { return false }
        return profile.offersDesktop(for: page, choice: tab.layoutChoice(for: page), folds: folds, layout: browser.layout,
                                     isPrivate: tab.isPrivate)
    }

    enum DesktopAnswer { case thisSite, allSites, notNow }

    func answerDesktopOffer(_ answer: DesktopAnswer, in tab: BrowserTab) {
        guard !browser.retired, browser.holds(tab), !tab.isPrivate, let page = tab.websiteShown else { return }
        switch answer {
        case .thisSite: updateSite(for: page, in: tab) { $0.desktopUnfolded = true }
        case .allSites:
            setDesktopWhenWide(true)
            if let navigation = tab.currentNavigation {
                reloadForSettings(tab, request: .page(navigation: navigation, url: tab.url))
            }
        case .notNow: profile.declineDesktop(for: page)
        }
    }

    func forgetSite(_ host: String) {
        updateSite(for: URL(string: "https://\(host)/")) { $0 = SiteSettings() }
    }

    /// Ask for the device owner before showing private tabs. Only a device without a passcode can skip the prompt.
    /// Private tabs stay behind the lock until the device's owner is confirmed.
    var privateIsLocked: Bool {
        !privateUnlocked && profile.flag(Self.privateLockKey)
    }

    /// Whether `tab` is a private tab whose page and title stay out of sight until the owner is confirmed.
    /// Newly created private search tabs stay unlocked until backgrounding while existing private tabs stay locked.
    func isLocked(_ tab: BrowserTab) -> Bool {
        tab.isPrivate && privateIsLocked && !unlockedPrivateTabIDs.contains(tab.id)
    }

    /// Leaves one new private tab in sight while the tabs already open stay behind the lock.
    func unlock(_ tab: BrowserTab, inheritingFrom source: BrowserTab? = nil) {
        guard tab.isPrivate, privateIsLocked else { return }
        if let source, !unlockedPrivateTabIDs.contains(source.id) { return }
        unlockedPrivateTabIDs.insert(tab.id)
    }

    func removeTabs(_ ids: Set<UUID>, transferringTo destination: PrivacyController?) {
        unlockedPrivateTabIDs.subtract(ids)
        for id in ids {
            guard let request = pendingSettingsReloads.removeValue(forKey: id), let destination else { continue }
            destination.pendingSettingsReloads[id] = request
            // The receiving window may already have finished its update. Run after the tab is bound there.
            if destination.privacyUpdateTask == nil { destination.schedulePrivacyUpdate() }
        }
    }

    func unlockPrivate() async {
        let browser = browser
        if await confirmOwner("Show your private tabs") {
            privateUnlocked = true
            unlockedPrivateTabIDs.removeAll()
        }
        withExtendedLifetime(browser) {}
    }

    func relock() {
        lockGeneration += 1
        unrecordedSitesUnlocked = false
        historyUnlocked = false
        relockPrivate()
    }

    private func relockPrivate() {
        privateUnlocked = false
        unlockedPrivateTabIDs.removeAll()
        if privateIsLocked {
            SpokenArticle.shared.stopIfLocked()
            for tab in browser.tabManager.tabs where tab.isPrivate {
                tab.endPageInteraction()
                tab.snapshots.clearPagePreview()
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
        !historyUnlocked && profile.flag(Self.historyLockKey)
    }

    func unlockHistory() async {
        let browser = browser
        if await confirmOwner("Show your browsing history") { historyUnlocked = true }
        withExtendedLifetime(browser) {}
    }

    func setHistoryLock(_ enabled: Bool) async {
        await setLock(enabled, key: Self.historyLockKey, reason: "Turn off the History lock") { window in
            window.historyUnlocked = window === self
            window.browser.library.invalidateSuggestions()
        }
    }

    private func setLock(_ enabled: Bool, key: String, reason: String, update: (PrivacyController) -> Void) async {
        let browser = browser
        if !enabled {
            guard await confirmOwner(reason) else { return }
        }
        guard !browser.retired else { return }
        profile.setFlag(enabled, key)
        for window in profile.windows.allObjects {
            window.privacy.lockGeneration += 1
            update(window.privacy)
        }
    }

    private func confirmOwner(_ reason: String) async -> Bool {
        let generation = lockGeneration
        return await profile.authenticateOwner(reason) && generation == lockGeneration
    }

    var unrecordedSitesLocked: Bool {
        !unrecordedSitesUnlocked && profile.flag(Self.unrecordedSitesLockKey)
    }

    func unlockUnrecordedSites() async {
        if await confirmOwner("Show your Unrecorded Sites") { unrecordedSitesUnlocked = true }
    }

    var excludeAdultSites: Bool {
        profile.flag(Self.excludeAdultSitesKey)
    }

    func setExcludeAdultSites(_ enabled: Bool) {
        guard !browser.retired else { return }
        profile.setFlag(enabled, Self.excludeAdultSitesKey)
        profile.updateAdultSites()
        profile.invalidateSuggestions()
        guard enabled else { return }
        profile.purgeAdultVisits(replay: false)
        for window in profile.windows.allObjects { window.library.invalidateUndo(for: Keys.history) }
        profile.purgeClosedTabs()
    }

    func isUnrecorded(_ url: URL?) -> Bool {
        Self.isUnrecorded(url?.host, manual: profile.unrecordedSites, excludeAdultSites: excludeAdultSites)
    }

    func isManuallyUnrecorded(_ url: URL?) -> Bool {
        Self.matches(url?.host, in: profile.unrecordedSites)
    }

    func isAutomaticallyUnrecorded(_ url: URL?) -> Bool {
        excludeAdultSites && AdultSiteList.matchesBundled(url?.host)
    }

    nonisolated static func isUnrecorded(_ host: String?, manual: Set<String>, excludeAdultSites: Bool) -> Bool {
        matches(host, in: manual) || (excludeAdultSites && AdultSiteList.matchesBundled(host))
    }

    // The cache key includes the port. Match the host with the rule snapshot that requested the purge,
    // even if the user switches off automatic exclusion before the file worker runs.
    nonisolated static func excludesIcon(_ site: String, manual: Set<String>, adult: AdultSiteList?,
                                         excludeAdult: Bool) -> Bool {
        let host = URL(string: "https://\(site)")?.host
        return matches(host, in: manual) || (excludeAdult && (adult?.contains(host) ?? AdultSiteList.hasAdultTLD(host)))
    }

    func addUnrecordedSite(_ host: String) {
        guard !browser.retired else { return }
        guard let host = PrivacySettings.newUnrecordedHost(host, existing: profile.unrecordedSites) else { return }
        profile.unrecordedSites.insert(host)
        browser.persist(Array(profile.unrecordedSites).sorted(), key: Keys.unrecordedSites)
        // A launch read may finish even after the user removes the new rule.
        if profile.hydrateLibrary != nil { profile.removedHosts.insert(host) }
        profile.forgetTotals(matching: .domains([host]))
        profile.purgeUnrecordedBangs()
        profile.history.removeAll { Self.matches($0.url.host, in: [host]) }
        browser.persist(profile.history, key: Keys.history)
        for window in profile.windows.allObjects { window.library.invalidateUndo(for: Keys.history) }
        profile.purgeClosedTabs()
        profile.purgeUnrecordedIcons()
        browser.haptics.play(.libraryChange)
    }

    func resumeRecording(for host: String) async {
        guard let host = DomainName.normalize(host) else { return }
        await removeUnrecordedSites(profile.unrecordedSites.filter { host.isHost(within: $0) })
    }

    func removeUnrecordedSite(_ host: String) async {
        await removeUnrecordedSites([host])
    }

    private func removeUnrecordedSites(_ sites: Set<String>) async {
        let browser = browser
        guard !browser.retired else { return }
        guard !sites.isEmpty else { return }
        if unrecordedSitesLocked {
            guard await confirmOwner("Remove a website from Unrecorded Sites") else { return }
        }
        // Keep the persisted rule until both activity stores are clean. A restart
        // before then replays the purge, even for a removal during launch.
        let generation = lockGeneration
        await profile.restoreSettings?.value
        // Pages of a window that has closed are checked against the rule only as they are saved.
        await profile.closedWindowMove?.value
        for window in profile.windows.allObjects { await window.tabManager.restoreMetadata?.value }
        profile.purgeClosedTabs()
        await profile.hydrateLibrary?.value
        await profile.siteIcons.finishPurging()
        await profile.snapshots.finish(includingPictures: false)
        guard generation == lockGeneration, !sites.isDisjoint(with: profile.unrecordedSites) else { return }
        profile.unrecordedSites.subtract(sites)
        browser.persist(Array(profile.unrecordedSites).sorted(), key: Keys.unrecordedSites)
        browser.haptics.play(.libraryChange)
    }

    /// Existing private-tab preferences allow devices without a passcode. A profile always requires proof.
    static func authenticate(_ reason: String, using context: LAContext, ifUnavailable fallback: Bool) async -> Bool {
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            return fallback && (error as? LAError)?.code == .passcodeNotSet
        }
        return (try? await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)) == true
    }

    func setAutomaticReader(_ enabled: Bool, for tab: BrowserTab) {
        updateSite(for: tab.url, in: tab) { $0.reader = enabled ? true : nil }
    }

    func setPopUpBanners(_ value: Bool?, for tab: BrowserTab) {
        updateSite(for: tab.url, in: tab) { $0.popUpBanners = value }
    }

    /// The site controls speak for the page they are used on last, over the zoom its tab was given from the page menu.
    func setZoom(_ value: Double?, for tab: BrowserTab) {
        updateSite(for: tab.url, in: tab) { $0.zoom = value }
        tab.zoom = nil
    }

    /// Whether a site has a setting of its own, its content blockers included.
    func siteHasOwnSettings(_ url: URL?, in tab: BrowserTab? = nil) -> Bool {
        guard let host = DomainName.normalize(url?.host) else { return false }
        return site(for: url, in: tab) != SiteSettings() || hasException(host, isPrivate: tab?.isPrivate == true)
    }

    /// Put the tab's site back on the settings every site gets, leaving every other site as it is.
    func resetSite(for tab: BrowserTab) {
        guard let host = DomainName.normalize(tab.url?.host) else { return }
        updateSite(for: tab.url, in: tab) { $0 = SiteSettings() }
        tab.zoom = nil
        if hasException(host, isPrivate: tab.isPrivate) {
            toggleShields(for: tab, feedback: .silent)
        } else if profile.restoreSettings != nil, !browser.retired, browser.holds(tab) {
            // The saved exception may not have been read yet.
            setException(false, for: host, isPrivate: tab.isPrivate)
        }
    }

    func shieldsAreEnabled(for url: URL?, isPrivate: Bool = false) -> Bool {
        guard profile.preferences.privacy.shieldLevel != .off else { return false }
        guard let host = url?.host else { return true }
        return !isExcepted(host, isPrivate: isPrivate)
    }

    private func hasException(_ host: String, isPrivate: Bool) -> Bool {
        if isPrivate, let override = profile.privateShieldExceptions[host[...]] { return override }
        return profile.shieldExceptions.contains(host)
    }

    private func setException(_ excepted: Bool, for host: String, isPrivate: Bool) {
        guard !isPrivate else { return profile.privateShieldExceptions[host[...]] = excepted }
        profile.replayOnSavedSettings { saved in
            saved.exceptions.removeAll { $0 == host }
            if excepted { saved.exceptions.append(host) }
        }
        if excepted { profile.shieldExceptions.insert(host) } else { profile.shieldExceptions.remove(host) }
        browser.persist(profile.shieldExceptions.sorted(), key: Keys.shieldExceptions)
    }

    func toggleShields(for tab: BrowserTab, feedback: BrowserHaptics.Feedback = .actionOwned) {
        guard !browser.retired, browser.holds(tab), let host = DomainName.normalize(tab.url?.host) else { return }
        let wasEnabled = shieldsAreEnabled(for: tab.url, isPrivate: tab.isPrivate)
        setException(!hasException(host, isPrivate: tab.isPrivate), for: host, isPrivate: tab.isPrivate)
        tab.loadedWebView?.stopLoading()
        profile.updatePrivacy(reload: tab)
        // A parent domain's exception can still cover this site.
        if feedback == .actionOwned,
           wasEnabled != shieldsAreEnabled(for: tab.url, isPrivate: tab.isPrivate) {
            browser.haptics.play(.tap)
        }
    }

    func refreshPrivacy() {
        profile.updatePrivacy(reload: browser.tabManager.selectedTab)
    }

    func schedulePrivacyUpdate(reload tabToReload: BrowserTab? = nil) {
        if let tabToReload, tabToReload.loadedWebView != nil { pendingSettingsReloads[tabToReload.id] = .privacy }
        privacyUpdateNeeded = true
        guard !browser.retired, profile.filtersReady, privacyUpdateTask == nil else { return }
        privacyUpdateTask = Task { [weak browser] in
            guard let browser else { return }
            await browser.privacy.applyPendingPrivacyUpdates()
        }
    }

    func cancelUpdate() { privacyUpdateTask?.cancel() }

    private func applyPendingPrivacyUpdates() async {
        let browser = browser
        defer { privacyUpdateTask = nil }
        while privacyUpdateNeeded, !browser.retired, !Task.isCancelled {
            privacyUpdateNeeded = false
            do {
                try await profile.prepareBuiltInRules()
                if privacyError != nil { privacyError = nil }
            } catch {
                if !Task.isCancelled { privacyError = error.localizedDescription }
            }
            guard !browser.retired, !Task.isCancelled else { return }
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
        for tab in browser.tabManager.tabs {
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

    func applyPrivacyToTabs() {
        guard !browser.retired else { return }
        for tab in browser.tabManager.tabs { configure(tab) }
    }

    /// Leaves the address whole until the saved settings are read. `BrowserTab.cleanHeldLoad` then cleans what waited.
    func cleanLink(_ url: URL, isPrivate: Bool) -> URL {
        guard url.query != nil, profile.restoreSettings == nil, shieldsAreEnabled(for: url, isPrivate: isPrivate) else { return url }
        return profile.preferences.privacy.cleanedLink(url, rules: profile.filterLists.linkRules)
    }

    func configure(_ tab: BrowserTab) {
        let privacy = profile.preferences.privacy
        let shields = privacy.shieldLevel != .off
        // The private switch covers ads and trackers, which only the filter lists block. The built-in rules
        // (cookies, scripts, fingerprinting) follow their own switches.
        let blocksAds = shields && (!tab.isPrivate || profile.flag(Self.privateBlockingKey, unset: true))
        tab.configurePrivacy(
            ruleList: shields ? (tab.isPrivate ? profile.privateRuleList : profile.currentRuleList) : nil,
            filters: blocksAds ? profile.activeFilters : [],
            settings: privacy
        )
    }

    func isExcepted(_ host: String, isPrivate: Bool = false) -> Bool {
        profile.isShieldException(host, isPrivate: isPrivate)
    }

    nonisolated static func matches(_ host: String?, in sites: Set<String>) -> Bool {
        guard !sites.isEmpty, let host = DomainName.normalize(host) else { return false }
        return DomainName.matches(host, in: sites)
    }
}
