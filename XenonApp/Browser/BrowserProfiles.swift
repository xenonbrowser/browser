import Foundation
import XenonCore
import WebKit

/// One live owner per local identity. No catalog entry means the original installation:
/// its defaults, session slots, WebKit store and Keychain item never move during upgrade.
@MainActor
final class BrowserProfiles {
    private struct Catalog: Codable {
        var ids: Set<UUID> = []
        var assignments: [String: UUID] = [:]
        var removing: Set<UUID> = []
    }

    private static let key = "browser.profiles.v1"
    let original: BrowserStore.Profile
    private let support: URL
    private var loaded: [UUID: BrowserStore.Profile] = [:]
    private var catalog: Catalog {
        didSet {
            if let data = try? JSONEncoder().encode(catalog) {
                original.defaults.set(data, forKey: Self.key)
            }
        }
    }

    init(original: BrowserStore.Profile, support: URL = .applicationSupportDirectory) {
        self.original = original
        self.support = support
        catalog = original.defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode(Catalog.self, from: $0) }
            ?? Catalog()
        for id in catalog.removing { Task { await erase(id) } }
    }

    func create() -> UUID {
        let id = UUID()
        catalog.ids.insert(id)
        return id
    }

    private func suite(_ id: UUID) -> String {
        (Bundle.main.bundleIdentifier ?? "Xenon") + ".profile." + id.uuidString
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
        let defaults = UserDefaults(suiteName: suite(id))!
        let profile = BrowserStore.Profile(
            id: id, defaults: defaults, cachesDirectory: cache, supportsMultipleScenes: original.supportsMultipleScenes,
            kagiSession: .device(for: id), websiteDataStore: WKWebsiteDataStore(forIdentifier: id),
            siteIcons: SiteIcons(directory: cache.appending(path: "SiteIcons")), support: original.support,
            filterLists: FilterLists(defaults: defaults, directory: root.appending(path: "FilterLists"),
                                     store: WKContentRuleListStore(url: root.appending(path: "Rules"))),
            downloads: DownloadStore(directory: root.appending(path: "Downloads"), profileID: id, journal: defaults),
            readingDirectory: root.appending(path: "Reading")
        )
        loaded[id] = profile
        profile.isTestFlight = original.isTestFlight
        profile.downloads.reconnect()
        return profile
    }

    private func slot(_ scene: String) -> String { original.supportsMultipleScenes ? scene : "single" }

    func connect(_ scene: String) -> BrowserStore {
        owner(catalog.assignments[slot(scene)]).connect(scene)
    }

    /// Retire the old window without discarding its saved workspace. A delayed callback
    /// retains the retired window, never a reference rebound to the new profile.
    func assign(_ id: UUID?, to scene: String) -> BrowserStore? {
        if let id, !catalog.ids.contains(id) { return nil }
        let key = slot(scene)
        let previous = catalog.assignments[key]
        if previous != id {
            owner(previous).detach(sceneID: scene)
            catalog.assignments[key] = id
        }
        return connect(scene)
    }

    func discard(_ scene: String) {
        // The same UIKit session can have a saved workspace in several profiles.
        for profile in [original] + catalog.ids.map({ owner($0) }) { profile.discard(sceneID: scene) }
        if original.supportsMultipleScenes { catalog.assignments.removeValue(forKey: scene) }
    }

    func downloads(for identifier: String) -> DownloadStore? {
        if original.downloads.sessionID == identifier { return original.downloads }
        guard let id = catalog.ids.first(where: { DownloadStore.identifier(for: $0) == identifier }) else { return nil }
        return owner(id).downloads
    }

    func endForegroundSession() {
        original.endForegroundSession()
        for profile in loaded.values { profile.endForegroundSession() }
    }

    func markTestFlight() {
        original.isTestFlight = true
        for profile in loaded.values { profile.isTestFlight = true }
    }

    func remove(_ id: UUID) async {
        guard catalog.ids.contains(id) else { return }
        var next = catalog
        next.ids.remove(id)
        next.assignments = next.assignments.filter { $0.value != id }
        next.removing.insert(id)
        catalog = next
        await loaded.removeValue(forKey: id)?.dispose()
        await erase(id)
    }

    private func erase(_ id: UUID) async {
        let paths = [directory(support, id), directory(original.cachesDirectory, id)]
        original.defaults.removePersistentDomain(forName: suite(id))
        let cleared = await KagiSession.device(for: id).erase()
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
        do {
            try await WKWebsiteDataStore.remove(forIdentifier: id)
            if deleted && cleared { catalog.removing.remove(id) }
        } catch { return }
    }
}

/// Account binding and durable work belong to the profile, never to a scene.
/// No transport is installed at launch. Only an explicitly opted-in service can drain work.
@MainActor
final class ProfileSync {
    enum Collection: String, Codable { case favorites, readingList }
    struct Request {
        let account: UUID
        let endpoint: URL
        let collection: Collection
        let operation: UUID
        let checkpoint: String?
    }

    private struct Binding: Codable {
        let account: UUID
        let endpoint: URL
        var pending: [Collection: UUID] = [:]
        var checkpoint: String?
    }

    private static let key = "browser.sync.v1"
    private let snapshots: BrowserSnapshots
    private var binding: Binding? {
        didSet {
            if let binding { snapshots.save(binding, key: Self.key) }
            else { snapshots.remove(Self.key) }
        }
    }
    private var sending = false
    private var disposed = false
    var checkpoint: String? { binding?.checkpoint }

    init(defaults: UserDefaults, snapshots: BrowserSnapshots) {
        self.snapshots = snapshots
        binding = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode(Binding.self, from: $0) }
    }

    func bind(account: UUID, endpoint: URL) {
        guard !disposed, endpoint.scheme == "https", endpoint.host != nil,
              endpoint.user == nil, endpoint.password == nil, endpoint.query == nil, endpoint.fragment == nil,
              binding?.account != account || binding?.endpoint != endpoint else { return }
        binding = Binding(account: account, endpoint: endpoint)
    }

    func unbind() { binding = nil }

    func dispose() {
        disposed = true
        unbind()
    }

    func changed(_ collection: Collection) {
        guard binding != nil else { return }
        binding?.pending[collection] = UUID()
    }

    func flush(using send: (Request) async throws -> String) async {
        guard !sending else { return }
        sending = true
        defer { sending = false }
        while let current = binding, let (collection, operation) = current.pending.first {
            let request = Request(account: current.account, endpoint: current.endpoint, collection: collection,
                                  operation: operation, checkpoint: current.checkpoint)
            guard let reply = try? await send(request), !Task.isCancelled,
                  binding?.pending[collection] == operation else { return }
            var next = current
            next.pending = binding?.pending ?? [:]
            next.pending.removeValue(forKey: collection)
            next.checkpoint = reply
            binding = next
        }
    }
}
