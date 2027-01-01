import AppIntents
import Combine
import Foundation
import XenonCore
import WebKit

/// One live owner per local identity. No catalog entry means the original installation:
/// its defaults, session slots, WebKit store and Keychain item never move during upgrade.
@MainActor
final class BrowserProfiles: ObservableObject {
    typealias Identity = ProfileIdentity
    typealias WebsiteRule = WebsiteProfileRule
    private typealias Catalog = ProfileCatalog

    nonisolated static func routingID(_ id: UUID?) -> String { Identity.routingID(id) }

    private nonisolated static let websiteKey = "browser.websiteProfiles.v1"
    private static let focusKey = "browser.focusProfile.v1"
    @Published private(set) var websites: [String: WebsiteRule] {
        didSet {
            if routingTask == nil, let data = try? JSONEncoder().encode(websites) {
                original.defaults.set(data, forKey: Self.websiteKey)
            }
        }
    }
    @Published private var focusID: String?
    private var focusRevision = 0
    var focus: Identity? { focusID.flatMap(resolve) }

    func resolve(_ key: String) -> Identity? { catalog.resolve(key) }

    func setFocus(_ key: String?) {
        focusRevision += 1
        let valid = key.flatMap(resolve)?.routingID
        guard focusID != valid else { return }
        focusID = valid
        original.defaults.set(valid, forKey: Self.focusKey)
    }

    func refreshFocus() async {
        await routingTask?.value
        let revision = focusRevision
        let filter = try? await BrowsingFocusFilter.current
        guard revision == focusRevision else { return }
        setFocus(filter?.profile?.id)
    }

    static func host(_ url: URL?) -> String? {
        guard let url, BrowserEntry.web(url) else { return nil }
        return DomainName.normalize(url.host, stripWWW: false)
    }

    func setWebsite(_ host: String, profile: String?, subdomains: Bool = false) {
        guard let profile else { websites[host] = nil; return }
        guard resolve(profile) != nil else { return }
        websites[host] = WebsiteRule(profile: profile, subdomains: subdomains)
    }

    func matchingWebsite(_ host: String, excludingExact: Bool = false) -> String? {
        catalog.matchingWebsite(host, in: websites, excludingExact: excludingExact)
    }

    func preferred(for host: String?, in scene: String, excludingExact: Bool = false) -> Identity {
        catalog.preferred(for: host, in: slot(scene), websites: websites, focus: focusID, excludingExact: excludingExact)
    }

    private nonisolated static let key = "browser.profiles.v1"
    let original: BrowserStore.Profile
    private let support: URL
    private var loaded: [UUID: BrowserStore.Profile] = [:]
    private var parked: [String: [UUID?: BrowserStore]] = [:]
    private var singleScene: String?
    private var requests: [String: UUID] = [:]
    @Published private var unlocked: Set<String> = []
    @Published private var catalog: Catalog {
        didSet {
            sortedChoices = nil
            guard routingTask == nil else { return }
            var routing = catalog
            routing.identities = catalog.identities?.map { item in
                var saved = item
                // Keep a legacy picture until the atomic file write succeeds.
                if saved.pictureFile != nil { saved.picture = nil }
                return saved
            }
            if let data = try? JSONEncoder().encode(routing) {
                original.defaults.set(data, forKey: Self.key)
            }
        }
    }

    /// A removed profile is inaccessible at once. `incomplete` means some of its
    /// local data remains until a retry erases it.
    enum Removal { case refused, erased, incomplete }
    enum Cleanup { case erasing, failed }
    var cleanup: Cleanup? { catalog.removing.isEmpty ? nil : erasing == nil ? .failed : .erasing }
    @Published private var erasing: Task<Bool, Never>?
    private var retryRequested = false
    // Disposed sessions stay routable so late background events still complete.
    private var retiring: [UUID: DownloadStore] = [:]
    #if XENON_FEATURE_SYNC
    /// The accounts that served those profiles, so nothing they still wait for can store keys again.
    private var leaving: [UUID: SyncAccount] = [:]
    #endif
    private let credentials: (UUID) -> KagiSession

    private(set) var routingTask: Task<Void, Never>?

    nonisolated static func routing(in defaults: UserDefaults) -> (ProfileCatalog, [String: WebsiteRule]) {
        (BrowserStore.read(defaults, ProfileCatalog.self, key: key) ?? .init(),
         BrowserStore.read(defaults, [String: WebsiteRule].self, key: websiteKey) ?? [:])
    }

    convenience init(original: BrowserStore.Profile, in support: URL = .applicationSupportDirectory) {
        let saved = original.defaults.object(forKey: Self.key) != nil || original.defaults.object(forKey: Self.websiteKey) != nil
        self.init(original: original, support: support, routing: saved ? nil : (Catalog(), [:]))
    }

    init(original: BrowserStore.Profile, support: URL, routing: (ProfileCatalog, [String: WebsiteRule])?,
         credentials: @escaping (UUID) -> KagiSession = KagiSession.device(for:)) {
        self.original = original
        self.support = support
        self.credentials = credentials
        focusID = original.defaults.string(forKey: Self.focusKey)
        websites = routing?.1 ?? [:]
        catalog = routing?.0 ?? Catalog()
        if routing == nil {
            // Never expose the default workspace while resolving an assigned or locked identity.
            original.hidesSystemActivity = true
            let source = BrowserStore.SnapshotReader(defaults: original.defaults)
            routingTask = Task {
                (catalog, websites) = await source.offPool { Self.routing(in: $0.defaults) }
                routingTask = nil
                start()
            }
        } else {
            start()
        }
    }

    private func start() {
        original.hidesSystemActivity = identity(nil).locked
        restorePictures()
        #if XENON_FEATURE_SYNC
        guardAccount(of: original)
        #endif
        if !catalog.removing.isEmpty { retryRemovals() }
        #if DEBUG && targetEnvironment(simulator)
        seedPreferences()
        #endif
    }

    #if DEBUG && targetEnvironment(simulator)
    /// UI tests give each profile its own preferences, keyed by profile ID or `original`. A launch argument would
    /// reach every profile's store, so each value is written to its profile alone and the next launch removes it.
    private func seedPreferences() {
        let defaults = original.defaults, seededKey = "xenon.seededProfilePreferences"
        for (id, keys) in defaults.dictionary(forKey: seededKey) as? [String: [String]] ?? [:] {
            let store = preferences(for: UUID(uuidString: id))
            keys.forEach(store.removeObject)
        }
        let seeds = defaults.dictionary(forKey: "xenon.profilePreferences") as? [String: [String: Any]] ?? [:]
        for (id, values) in seeds {
            let store = preferences(for: UUID(uuidString: id))
            for (key, value) in values { store.set(value, forKey: key) }
        }
        // A seeded session belongs to the first window of this scenario. A previous Duo
        // display can have claimed the unsuffixed key under a different scene identifier.
        if defaults.volatileDomain(forName: UserDefaults.argumentDomain)[BrowserStore.Keys.session] is Data {
            defaults.removeObject(forKey: BrowserStore.Keys.originalScene)
        }
        defaults.set(seeds.isEmpty ? nil : seeds.mapValues { Array($0.keys) }, forKey: seededKey)
    }
    #endif

    private func pictureDirectory(_ id: UUID?) -> URL {
        (id.map { directory(support, $0) } ?? support).appending(path: "Avatars", directoryHint: .isDirectory)
    }

    private nonisolated static func writePicture(_ bytes: Data, to file: URL) async -> Bool {
        await Task.detached {
            do {
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try bytes.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                return true
            } catch { return false }
        }.value
    }

    private func restorePictures() {
        for item in catalog.identities ?? [] where item.picture != nil || item.pictureFile != nil {
            let id = item.pictureFile ?? UUID()
            let file = pictureDirectory(item.id).appending(path: id.uuidString)
            original.snapshots.updatePicture { [weak self] in
                let bytes: Data
                if let legacy = item.picture {
                    guard await Self.writePicture(legacy, to: file) else { return }
                    bytes = legacy
                } else {
                    guard let data = try? Data(contentsOf: file) else { return }
                    bytes = data
                }
                await self?.finishPicture(bytes, file: id, replacing: item)
            }
        }
    }

    private func finishPicture(_ bytes: Data, file: UUID, replacing prior: Identity) {
        guard let index = catalog.identities?.firstIndex(where: { $0.id == prior.id }),
              var item = catalog.identities?[index], item.pictureFile == prior.pictureFile,
              item.picture == prior.picture else { return }
        item.picture = bytes
        item.pictureFile = file
        catalog.identities?[index] = item
    }

    func identity(_ id: UUID?) -> Identity { catalog.identity(id) }
    var hasAlternatives: Bool { !catalog.ids.isEmpty }
    private var sortedChoices: [Identity]?
    var choices: [Identity] {
        if let sortedChoices { return sortedChoices }
        let result = catalog.choices
        sortedChoices = result
        return result
    }

    func available(_ name: String, excluding current: Identity? = nil) -> Bool {
        catalog.available(name, excluding: current)
    }

    var showsIcon: Bool {
        get { catalog.showsIcon ?? false }
        set { catalog.showsIcon = newValue }
    }

    var suggestedName: String { catalog.suggestedName }

    @discardableResult
    func create(name: String? = nil, symbol: String = "person.crop.circle", locked: Bool = false) -> UUID {
        let id = UUID()
        let item = Identity(id: id, name: name ?? suggestedName, symbol: symbol, locked: locked)
        insert(item, id: id)
        return id
    }

    private func insert(_ item: Identity, id: UUID) {
        var next = catalog
        DarkPageMode.prepare(preferences(for: id), existing: false)
        // A new profile keeps the choice made for the original one.
        if !original.countsTotals { preferences(for: id).set(false, forKey: BrowserStore.Profile.totalsKey) }
        next.ids.insert(id)
        next.identities = (next.identities ?? []) + [item]
        catalog = next
    }

    /// Commit the identity and its protection together. A declined prompt
    /// must never leave an unprotected profile or change this window.
    func save(_ draft: Identity, replacing previous: Identity?, in scene: String,
              theme: XenonTheme.Collection? = nil) async -> Bool {
        let key = slot(scene)
        guard !isLocked(scene) else { return false }
        var draft = draft
        let id = previous == nil ? UUID() : draft.id
        let directory = pictureDirectory(id)
        var staged: URL?
        defer {
            if let staged { Task.detached { try? FileManager.default.removeItem(at: staged) } }
        }
        if draft.picture != previous?.picture {
            draft.pictureFile = nil
            if let bytes = draft.picture {
                let name = UUID()
                let file = directory.appending(path: name.uuidString)
                guard await Self.writePicture(bytes, to: file) else { return false }
                staged = file
                draft.pictureFile = name
            }
        } else {
            draft.pictureFile = previous?.pictureFile
        }
        let changingLock = draft.locked != (previous?.locked ?? false)
        let protectedEdit = previous?.locked == true && draft.id != catalog.assignments[key]
        if changingLock || protectedEdit {
            let reason = changingLock ? (draft.locked ? "Lock this profile" : "Turn off the profile lock") : "Edit this profile"
            guard await confirm(scene, reason) else { return false }
        }
        guard !Task.isCancelled, !isLocked(scene), available(draft.name, excluding: previous) else { return false }
        if let theme, !original.support.availableThemes.contains(theme) { return false }
        guard let previous else {
            guard let id else { return false }
            var created = Identity(id: id, name: draft.name, symbol: draft.symbol, picture: draft.picture, locked: draft.locked)
            created.pictureFile = draft.pictureFile
            insert(created, id: id)
            staged = nil
            theme?.apply(in: preferences(for: id))
            return true
        }
        guard draft.id == previous.id, choices.contains(previous) else { return false }
        if changingLock {
            requests.removeAll()
            unlocked = unlocked.filter { catalog.assignments[$0] != draft.id }
            if draft.locked && catalog.assignments[key] == draft.id { unlocked.insert(key) }
            if draft.id == nil {
                original.hidesSystemActivity = draft.locked
                original.refreshSystemLibrary()
            }
        }
        catalog.identities = (catalog.identities ?? []).filter { $0.id != draft.id } + [draft]
        if changingLock, draft.locked { SpokenArticle.shared.stopIfLocked() }
        staged = nil
        if let old = previous.pictureFile, old != draft.pictureFile {
            let file = directory.appending(path: old.uuidString)
            original.snapshots.updatePicture { try? FileManager.default.removeItem(at: file) }
        }
        if changingLock, !draft.locked {
            // The active scene's entry and foreground observers can run before
            // its parent appears. Uncover only live windows of this profile now.
            let profile: BrowserStore.Profile? = if let id = draft.id { loaded[id] } else { original }
            for window in profile?.windows.allObjects ?? [] where window.covered && !window.retired {
                window.uncoverProfile()
            }
        }
        theme?.apply(in: preferences(for: draft.id))
        return true
    }

    /// A saved item or share receipt has exactly one owner. Never retarget its identifier.
    func destination(for url: URL, in scene: String) -> Identity? {
        let current = identity(catalog.assignments[slot(scene)])
        if BrowserEntry.web(url) { return preferred(for: Self.host(url), in: scene) }
        switch BrowserEntry.Route(url: url) {
        case .private, .downloads: return current
        case .search, .new: return preferred(for: nil, in: scene)
        case .favorites, .readingList, .bookmarks, .favorite, .bookmark, .reading, .open,
             .report, .reportItem, .reportDetails: return identity(nil)
        case nil: return nil
        }
    }

    func isLocked(_ scene: String) -> Bool {
        let key = slot(scene)
        return identity(catalog.assignments[key]).locked && !unlocked.contains(key)
    }

    func background(_ scene: String) {
        if !original.supportsMultipleScenes, let singleScene, singleScene != scene { return }
        let key = slot(scene)
        requests[key] = nil
        if unlocked.contains(key) {
            unlocked.remove(key)
            SpokenArticle.shared.stopIfLocked()
        }
    }

    /// Authentication is a one-window grant. A newer action, backgrounding or a
    /// policy change while the system prompt is up invalidates its result.
    private func confirm(_ scene: String, _ reason: String) async -> Bool {
        let key = slot(scene)
        let request = UUID()
        requests[key] = request
        let accepted = await original.authenticateProfile(reason)
        guard requests[key] == request else { return false }
        requests[key] = nil
        return accepted
    }

    func select(_ id: UUID?, in scene: String, suggested: Bool = false,
                leavingLockedProfile: () -> Void = {}) async -> BrowserStore? {
        let key = slot(scene)
        requests[key] = nil
        let previous = identity(catalog.assignments[key])
        let temporary = suggested && focus != nil
        if identity(id).locked && (catalog.assignments[key] != id || isLocked(scene)) {
            guard await confirm(scene, "Open this profile") else { return nil }
        }
        guard !Task.isCancelled else { return nil }
        // A link may arrive during authentication. Read it before assign suspends the old window.
        if previous.id != id, isLocked(scene) { leavingLockedProfile() }
        guard let store = assign(id, to: scene) else { return nil }
        // A temporary Focus switch must not replace this window's usual default.
        if temporary {
            if catalog.beforeFocus?[key] == nil {
                var saved = catalog.beforeFocus ?? [:]
                saved[key] = previous.routingID
                catalog.beforeFocus = saved
            }
        } else if previous.id != id, catalog.beforeFocus?[key] != nil {
            catalog.beforeFocus?[key] = nil
        }
        if identity(id).locked { unlocked.insert(key) }
        // A switch can happen entirely within an already active scene. Start
        // the same shields as launch before handing the tab its first address.
        store.privacy.startContentRules()
        return store
    }

    func delete(_ id: UUID, from scene: String) async -> Removal {
        guard catalog.ids.contains(id), !catalog.assignments.values.contains(id), !isLocked(scene) else { return .refused }
        if identity(id).locked {
            guard await confirm(scene, "Remove this profile from this device") else { return .refused }
        }
        guard catalog.ids.contains(id), !catalog.assignments.values.contains(id) else { return .refused }
        return await remove(id)
    }

    private func suite(_ id: UUID) -> String {
        (Bundle.main.bundleIdentifier ?? "Xenon") + ".profile." + id.uuidString
    }

    // Editing an inactive profile should not launch its web or download stores.
    private func preferences(for id: UUID?) -> UserDefaults {
        guard let id else { return original.defaults }
        if let defaults = loaded[id]?.defaults ?? UserDefaults(suiteName: suite(id)) { return defaults }
        assertionFailure("Could not open profile preferences")
        return UnavailablePreferences()
    }

    func theme(for id: UUID?) -> XenonTheme.Collection {
        XenonTheme.Collection.saved(in: preferences(for: id))
    }

    private func directory(_ root: URL, _ id: UUID) -> URL {
        root.appending(path: "Profiles/\(id.uuidString)", directoryHint: .isDirectory)
    }

    private func owner(_ id: UUID?) -> BrowserStore.Profile {
        guard let id else { return original }
        if let profile = loaded[id] { return profile }
        let root = directory(support, id)
        let cache = directory(original.cachesDirectory, id)
        // Never fall back to the installation's defaults for an identified profile.
        let defaults = preferences(for: id)
        let profile = BrowserStore.Profile(
            id: id, updates: original.updates, defaults: defaults, cachesDirectory: cache, supportsMultipleScenes: original.supportsMultipleScenes,
            kagiSession: credentials(id), network: original.network, websiteDataStore: WKWebsiteDataStore(forIdentifier: id),
            siteIcons: SiteIcons(directory: cache.appending(path: "SiteIcons")), support: original.support,
            filterLists: original.filterLists.separate(
                defaults: defaults, directory: root.appending(path: "FilterLists"),
                store: WKContentRuleListStore(url: root.appending(path: "Rules"))),
            downloads: DownloadStore(directory: root.appending(path: "Downloads"), profileID: id, journal: defaults),
            supportDirectory: root
        )
        #if XENON_FEATURE_SYNC
        profile.reachAccounts(on: original.sync.hosted, by: original.sync.connect)
        guardAccount(of: profile)
        #endif
        loaded[id] = profile
        profile.isTestFlight = original.isTestFlight
        profile.downloads.reconnect()
        return profile
    }

    #if XENON_FEATURE_SYNC
    /// An account connects to one profile here. Two would write the same bookmarks twice.
    private func guardAccount(of profile: BrowserStore.Profile) {
        profile.sync.otherOwner = { [weak self, id = profile.id] mark in
            guard let self else { return nil }
            return choices.first { item in
                item.id != id && (model(item.id)?.has(mark) ?? (SyncModel.mark(in: preferences(for: item.id)) == mark))
            }?.routingID
        }
    }

    /// The account of a profile that is open. Another one's mark is in its preferences.
    private func model(_ id: UUID?) -> SyncModel? {
        guard let id else { return original.sync }
        return loaded[id]?.sync
    }

    #if DEBUG || XENON_DEV
    /// Whether no profile has an account, so nothing of one service can meet another.
    var canChooseSyncService: Bool {
        catalog.removing.isEmpty && choices.allSatisfy { item in
            model(item.id).map { !$0.usesService } ?? (SyncModel.mark(in: preferences(for: item.id)) == nil)
        }
    }

    func chooseSyncService(_ service: SyncService.Hosted) {
        guard canChooseSyncService else { return }
        service.save(in: original.defaults)
        for profile in [original] + loaded.values { profile.sync.use(service) }
        objectWillChange.send()
    }
    #endif

    /// The keys go now. The service hears of it when it can be reached, and otherwise still lists this device.
    private func eraseAccount(of id: UUID) async -> Bool {
        guard let tell = try? await (leaving[id] ?? original.sync.connect(original.sync.hosted, id.uuidString)).leave()
        else { return false }
        Task { await tell() }
        return true
    }
    #endif

    private func slot(_ scene: String) -> String { original.supportsMultipleScenes ? scene : "single" }

    func connect(_ scene: String) -> BrowserStore {
        if !original.supportsMultipleScenes, singleScene != scene {
            if let singleScene { background(singleScene) }
            singleScene = scene
        }
        if original.supportsMultipleScenes { openLastProfile(in: scene) }
        let window = owner(catalog.assignments[slot(scene)]).connect(scene)
        window.profiles = self
        window.profileScene = scene
        return window
    }

    /// The profile of the last window that closed. The next window opens in it, with the tabs it held.
    private static let lastClosed = "last"

    private func openLastProfile(in scene: String) {
        guard let id = catalog.assignments[Self.lastClosed] else { return }
        var next = catalog
        next.assignments[Self.lastClosed] = nil
        next.assignments[scene] = next.assignments[scene] ?? id
        if let previous = next.beforeFocus?.removeValue(forKey: Self.lastClosed) { next.beforeFocus?[scene] = previous }
        catalog = next
    }

    /// Keep the live document attached to its original owner. A suspended
    /// workspace rejects late writes until this scene selects it again.
    func assign(_ id: UUID?, to scene: String) -> BrowserStore? {
        if let id, !catalog.ids.contains(id) { return nil }
        let key = slot(scene)
        let previous = catalog.assignments[key]
        if previous != id {
            background(scene)
            parked[key, default: [:]][previous] = owner(previous).detach(sceneID: scene)
            catalog.assignments[key] = id
        }
        // Even a live document needs to transfer the single-scene storage
        // slot to UIKit's replacement before a delayed discard can arrive.
        let window = connect(scene)
        if parked[key]?.removeValue(forKey: id) === window { window.resumeWorkspace() }
        if previous != id { window.deferHighlights() }
        return window
    }

    func discard(_ scene: String) {
        if !original.supportsMultipleScenes, let singleScene, singleScene != scene { return }
        background(scene)
        // Parked tabs stay alive until their profile has taken what it keeps of them.
        defer { parked[slot(scene)] = nil }
        // The same UIKit session can have a saved workspace in several profiles.
        original.discard(sceneID: scene)
        let multiple = original.supportsMultipleScenes
        if multiple {
            var next = catalog
            let id = next.assignments.removeValue(forKey: scene)
            let previous = next.beforeFocus?.removeValue(forKey: scene)
            if let id, next.assignments.isEmpty, original.sceneIDs.isEmpty {
                next.assignments[Self.lastClosed] = id
                next.beforeFocus?[Self.lastClosed] = previous
            }
            catalog = next
        }
        let closedAt = Date.now
        // The next window opens in this profile, perhaps before the worker below would have moved its tabs.
        let opensNext = catalog.assignments[multiple ? Self.lastClosed : "single"]
        for id in catalog.ids {
            if let profile = id == opensNext ? owner(id) : loaded[id] {
                profile.discard(sceneID: scene)
                continue
            }
            let suite = suite(id)
            let cache = directory(original.cachesDirectory, id)
            let support = directory(support, id)
            original.snapshots.updatePicture { [weak self] in
                guard let defaults = UserDefaults(suiteName: suite),
                      multiple || defaults.string(forKey: BrowserStore.Keys.singleScene) == scene else { return }
                let key = multiple ? scene : "single"
                let session = TabManager.Session(id: key, original: defaults.string(forKey: BrowserStore.Keys.originalScene),
                                                 directory: cache)
                let known = defaults.stringArray(forKey: BrowserStore.Keys.scenes) ?? []
                let scenes = known.filter { $0 != key }
                let isLast = !multiple || scenes.isEmpty
                var lists: [String: Data] = [:]
                var gone = Set<UUID>()
                if known.contains(key) {
                    var reader = BrowserStore.SnapshotReader(defaults: defaults)
                    var window = reader.window(session)
                    gone = window.tabIDs
                    let manual = Set(reader.read([String].self, key: BrowserStore.Keys.unrecordedSites) ?? [])
                    let excludeAdult = defaults.bool(forKey: PrivacyController.excludeAdultSitesKey)
                    if excludeAdult { await self?.holdAdultSites() }
                    window.forget { PrivacyController.isUnrecorded($0, manual: manual, excludeAdultSites: excludeAdult) }
                    if excludeAdult { await self?.releaseAdultSites() }
                    let kept = window.saved(isLast: isLast, entries: window.entries(closedAt: closedAt),
                                            waiting: reader.keptEntries(), in: cache)
                    if isLast { gone.subtract(window.tabIDs) }
                    lists = kept.compactMapValues { try? JSONEncoder().encode($0) }
                }
                guard await self?.stillDormant(id, discarding: scene) == true else { return }
                for (key, data) in lists { defaults.set(data, forKey: key) }
                if known.contains(key) {
                    defaults.set(scenes, forKey: BrowserStore.Keys.scenes)
                    if isLast { defaults.removeObject(forKey: BrowserStore.Keys.originalScene) }
                }
                for key in session.keys where lists[key] == nil { defaults.removeObject(forKey: key) }
                try? FileManager.default.removeItem(at: session.file)
                TabHistoryFiles(supportDirectory: support).remove(gone)
            }
        }
    }

    /// A dormant profile's rules need the full list, which only a loaded profile keeps in memory.
    private func holdAdultSites() async {
        AdultSiteList.setEnabled(true, for: self)
        await AdultSiteList.loading?.value
    }

    private func releaseAdultSites() { AdultSiteList.setEnabled(false, for: self) }

    private func stillDormant(_ id: UUID, discarding scene: String) -> Bool {
        guard catalog.ids.contains(id) else { return false }
        if let profile = loaded[id] {
            profile.discard(sceneID: scene)
            return false
        }
        return true
    }

    func downloads(for identifier: String) -> DownloadStore? {
        if original.downloads.sessionID == identifier { return original.downloads }
        if let store = retiring.values.first(where: { $0.sessionID == identifier }) { return store }
        // A removed profile owns its session until cleanup cancels the transfers.
        guard let id = catalog.ids.union(catalog.removing).first(where: { DownloadStore.identifier(for: $0) == identifier })
        else { return nil }
        return owner(id).downloads
    }

    #if DEBUG && targetEnvironment(simulator)
    /// Dispose parked profiles too. A late session save must finish before the next domain is installed.
    func disposeForTesting(downloadsFolder: URL = DownloadStore.folder) async throws {
        requests.removeAll()
        focusRevision += 1
        _ = await erasing?.value
        let profiles = [original] + Array(loaded.values)
        var folders = [downloadsFolder, original.snapshots.libraryDirectory, support.appending(path: "Reading"),
                       support.appending(path: "Totals"), TabHistoryFiles(supportDirectory: support).directory, pictureDirectory(nil)]
        for profile in profiles {
            profile.indexing?.cancel()
            profile.painting?.cancel()
            profile.hydrateLibrary?.cancel()
            profile.loadToken?.cancel()
            await profile.dispose()
            // A publish already handed to the system can outlive cancellation.
            await profile.indexing?.value
            await profile.painting?.value
            await profile.systemLibrary?.finishPublishing()
            // A store in memory goes with its profile. Clearing it waits for WebKit's processes, which can be suspended
            // once no page is on screen.
            if profile.websiteDataStore.isPersistent {
                await profile.websiteDataStore.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
            }
        }
        // Profile.windows holds weak references. Retain every parked store through retirement.
        parked.removeAll()
        for id in catalog.ids {
            original.defaults.removePersistentDomain(forName: suite(id))
            folders += [directory(support, id), directory(original.cachesDirectory, id)]
        }
        try await Task.detached { [folders] in
            for folder in folders where FileManager.default.fileExists(atPath: folder.path) {
                try FileManager.default.removeItem(at: folder)
            }
        }.value
    }
    #endif

    func endForegroundSession() {
        original.endForegroundSession()
        for profile in loaded.values { profile.endForegroundSession() }
    }

    func markTestFlight() {
        original.isTestFlight = true
        for profile in loaded.values { profile.isTestFlight = true }
    }

    @discardableResult
    func remove(_ id: UUID) async -> Removal {
        guard catalog.ids.contains(id) else { return .refused }
        var next = catalog
        requests.removeAll()
        for key in Array(parked.keys) { parked[key]?[id] = nil }
        next.identities?.removeAll { $0.id == id }
        next.ids.remove(id)
        next.beforeFocus = next.beforeFocus?.filter { $0.value != id.uuidString }
        websites = websites.filter { $0.value.profile != id.uuidString }
        if focusID == id.uuidString { setFocus(nil) }
        next.assignments = next.assignments.filter { $0.value != id }
        next.removing.insert(id)
        catalog = next
        _ = await retryRemovals().value
        return catalog.removing.contains(id) ? .incomplete : .erased
    }

    /// Finish every interrupted or failed removal. A retry joins the attempt in
    /// flight, and erasing an already clean store succeeds again.
    @discardableResult
    func retryRemovals() -> Task<Bool, Never> {
        if let erasing {
            retryRequested = true
            return erasing
        }
        let task = Task {
            repeat {
                var attempted: Set<UUID> = []
                while let id = catalog.removing.subtracting(attempted).first {
                    attempted.insert(id)
                    await finishRemoval(id)
                }
                guard retryRequested else { break }
                retryRequested = false
            } while !catalog.removing.isEmpty
            erasing = nil
            return catalog.removing.isEmpty
        }
        erasing = task
        return task
    }

    private func finishRemoval(_ id: UUID) async {
        if retiring[id] == nil {
            // Reconnect even after a cold launch so dispose cancels system-owned downloads.
            let profile = owner(id)
            retiring[id] = profile.downloads
            #if XENON_FEATURE_SYNC
            leaving[id] = profile.sync.account
            #endif
            loaded[id] = nil
            await profile.dispose()
        }
        guard await erase(id) else { return }
        catalog.removing.remove(id)
        retiring[id] = nil
        #if XENON_FEATURE_SYNC
        leaving[id] = nil
        #endif
    }

    private func erase(_ id: UUID) async -> Bool {
        let paths = [directory(support, id), directory(original.cachesDirectory, id)]
        original.defaults.removePersistentDomain(forName: suite(id))
        var cleared = await credentials(id).erase()
        #if XENON_FEATURE_SYNC
        if await !eraseAccount(of: id) { cleared = false }
        #endif
        let deleted = await Task.detached {
            do {
                for path in paths where FileManager.default.fileExists(atPath: path.path) {
                    try FileManager.default.removeItem(at: path)
                }
                return true
            } catch { return false }
        }.value
        // WebKit can still have a live view when the scene is removed. Retry on
        // launch, retaining the tombstone and never reassigning this identifier.
        let released = (try? await WKWebsiteDataStore.remove(forIdentifier: id)) != nil
        return cleared && deleted && released
    }
}

/// A plain UserDefaults() would read and write the installation's private data.
/// Refuse reads and writes for this profile until its suite can be opened again.
private final class UnavailablePreferences: UserDefaults {
    override func object(forKey key: String) -> Any? { nil }
    override func data(forKey key: String) -> Data? { nil }
    override func string(forKey key: String) -> String? { nil }
    override func stringArray(forKey key: String) -> [String]? { nil }
    override func array(forKey key: String) -> [Any]? { nil }
    override func dictionary(forKey key: String) -> [String: Any]? { nil }
    override func url(forKey key: String) -> URL? { nil }
    override func bool(forKey key: String) -> Bool { false }
    override func integer(forKey key: String) -> Int { 0 }
    override func float(forKey key: String) -> Float { 0 }
    override func double(forKey key: String) -> Double { 0 }
    override func dictionaryRepresentation() -> [String: Any] { [:] }
    override func set(_ value: Any?, forKey key: String) {}
    override func set(_ value: URL?, forKey key: String) {}
    override func set(_ value: Bool, forKey key: String) {}
    override func set(_ value: Int, forKey key: String) {}
    override func set(_ value: Float, forKey key: String) {}
    override func set(_ value: Double, forKey key: String) {}
    override func removeObject(forKey key: String) {}
}

/// Focus stores only a stable identifier and a display name. Never donate pictures,
/// tabs, website assignments or a profile's authentication grant.
struct FocusProfile: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Browser Profile"
    static let defaultQuery = Query()
    let id: String
    let name: String
    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)") }

    struct Query: EntityQuery {
        func entities(for identifiers: [String]) async throws -> [FocusProfile] {
            try await suggestedEntities().filter { identifiers.contains($0.id) }
        }

        @MainActor func suggestedEntities() async throws -> [FocusProfile] {
            await BrowserApplication.profiles.routingTask?.value
            return BrowserApplication.profiles.choices.map { FocusProfile(id: $0.routingID, name: $0.name) }
        }
    }
}

struct BrowsingFocusFilter: SetFocusFilterIntent {
    static let title: LocalizedStringResource = "Set Browsing Profile"
    static let description = IntentDescription("Choose a profile for new browsing while this Focus is on.")

    @Parameter(title: "Profile") var profile: FocusProfile?

    var displayRepresentation: DisplayRepresentation {
        if let profile { return DisplayRepresentation(title: "Browse with \(profile.name)") }
        return DisplayRepresentation(title: "Use Window Profile")
    }

    @MainActor func perform() async throws -> some IntentResult {
        await BrowserApplication.profiles.routingTask?.value
        BrowserApplication.profiles.setFocus(profile?.id)
        return .result()
    }
}
