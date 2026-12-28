import Combine
import CryptoKit
import WebKit
import XenonCore

/// One selected set per profile. A filter shared by two sources must survive either one being switched off.
@MainActor
final class FilterLists: ObservableObject {
    struct Source: Decodable, Identifiable, Sendable {
        enum Group: String, Decodable, CaseIterable, Sendable {
            case ads = "Ads", trackers = "Trackers", security = "Security", annoyances = "Annoyances"
            /// Parameters to remove from links. WebKit has no such rule, and Clean Tracking Links is its only switch.
            case links = "Links"

            static let allCases: [Self] = [.ads, .trackers, .security, .annoyances]

            func allowed(by settings: PrivacySettings) -> Bool {
                switch self {
                case .ads: settings.blockAds
                case .trackers: settings.blockTrackers
                case .links: settings.stripTrackingParameters
                case .security, .annoyances: true
                }
            }
        }

        let id: String
        let name: String
        let group: Group
        let address: URL
        let defaultOn: Bool
    }

    struct Edition: Codable, Sendable {
        let version: String
        let updated: Date
        let digest: String
    }

    private struct Snapshot: Codable, Sendable {
        var editions: [String: Edition] = [:]
        var selection: [String] = []
        var missing = Set<String>()
        // A failed update can still have a complete, working fallback.
        var rejected: Set<String>?
        var failures: Set<String> { missing.union(rejected ?? []) }
        var identifier = ""
        var owners: [[String]] = []
        var count: Int { owners.count }
    }

    typealias Part = (sources: [String], list: WKContentRuleList)
    typealias Compiler = @MainActor (WKContentRuleListStore, String, String) async throws -> WKContentRuleList?
    private static let choicesKey = "xenon.filters.choices"
    private static let checkedKey = "xenon.filters.checked"
    private static let linkRulesCheckedKey = "xenon.filters.linkRulesChecked"
    private static let shieldsKey = "xenon.filters.shields"
    // Raise this when the converter's output changes, or cached editions keep the rules they had.
    private nonisolated static let identifierPrefix = "dev.kil.xenon.filters.v7."
    private static let snapshotKey = "xenon.filters.snapshot"
    private let defaults: UserDefaults
    private let directory: URL
    private let bundled: [String: URL]?
    private let store: WKContentRuleListStore?
    private let now: () -> Date
    private let fetch: (URL) async throws -> Data
    private let saveDownloads: @MainActor ([String: Data], URL) async throws -> Void
    private let lookup: @MainActor (WKContentRuleListStore, String) async throws -> WKContentRuleList?
    private let removeList: @MainActor (WKContentRuleListStore, String) async throws -> Void
    private let compiler: Compiler
    @Published private(set) var sources: [Source] = []
    /// Nil until the list has been read, which no link waits for.
    private(set) var linkRules: LinkCleaningRules?
    private var linkSource: Source?
    private(set) var linkRulesTask: Task<Void, Never>?
    @Published private(set) var pending = Set<String>()
    @Published private(set) var failed = Set<String>()
    @Published private var snapshot = Snapshot()
    private var restoredSnapshot = false
    @Published private var choices: [String: Bool]
    var didCommit: (([Part]) -> Void)?
    // A saved snapshot alone is no proof of coverage after a cold cache miss.
    private var liveOwners = Set<String>()
    private var revision = 0
    private var disposed = false
    private var operation: Task<[Part]?, Never>?
    private var refreshing = Set<String>()
    private var shieldsRevision = 0
    private var shieldTasks: [String: Task<WKContentRuleList, Error>] = [:]
    private var shieldCleanup: Task<Void, Never>?

    init(
        defaults: UserDefaults = .standard,
        directory: URL = URL.applicationSupportDirectory.appending(path: "FilterLists"),
        bundled: [String: URL]? = nil,
        store: WKContentRuleListStore? = .default(),
        now: @escaping () -> Date = { .now },
        fetch: @escaping (URL) async throws -> Data = FilterLists.download,
        saveDownloads: @escaping @MainActor ([String: Data], URL) async throws -> Void = {
            try await FilterLists.save($0, in: $1)
        },
        lookup: @escaping @MainActor (WKContentRuleListStore, String) async throws -> WKContentRuleList? = {
            try await $0.contentRuleList(forIdentifier: $1)
        },
        removeList: @escaping @MainActor (WKContentRuleListStore, String) async throws -> Void = {
            try await $0.removeContentRuleList(forIdentifier: $1)
        },
        compiler: @escaping Compiler = { store, id, json in
            try await store.compileContentRuleList(forIdentifier: id, encodedContentRuleList: json)
        }
    ) {
        self.defaults = defaults
        self.directory = directory
        self.bundled = bundled
        self.store = store
        self.now = now
        self.fetch = fetch
        self.saveDownloads = saveDownloads
        self.lookup = lookup
        self.removeList = removeList
        self.compiler = compiler
        choices = defaults.dictionary(forKey: Self.choicesKey) as? [String: Bool] ?? [:]
    }

    func dispose() async {
        disposed = true
        revision += 1
        operation?.cancel()
        _ = await operation?.value
        didCommit = nil
    }

    func isEnabled(_ source: Source) -> Bool { choices[source.id] ?? source.defaultOn }
    func edition(for source: Source) -> Edition? { snapshot.editions[source.id] }

    func compiledVersions() -> [String: String] {
        snapshot.editions.filter { snapshot.selection.contains($0.key) && !snapshot.missing.contains($0.key) }.mapValues(\.version)
    }

    private func selected(_ settings: PrivacySettings) -> [Source] {
        sources.filter { isEnabled($0) && $0.group.allowed(by: settings) }
    }

    private func matchesSelection(_ settings: PrivacySettings) -> Bool {
        snapshot.selection == selected(settings).map(\.id)
    }

    /// False while rules from an older converter stand in for the ones a rebuild has yet to compile.
    func isCurrent(_ settings: PrivacySettings) -> Bool {
        snapshot.identifier.hasPrefix(Self.identifierPrefix) && matchesSelection(settings)
    }

    /// Restore the last complete selection before navigation, even from an older converter. Missing and outdated lists
    /// compile while pages load.
    @discardableResult
    func load(compiling: Bool = true, settings: PrivacySettings = .init()) async -> [Part] {
        guard let store else { return [] }
        let request = revision
        if !restoredSnapshot {
            let key = Self.snapshotKey
            let saved = await BrowserStore.SnapshotReader(defaults: defaults).offPool {
                BrowserStore.read($0.defaults, Snapshot.self, key: key)
            }
            guard request == revision, !disposed else { return [] }
            if !restoredSnapshot {
                snapshot = saved ?? Snapshot()
                restoredSnapshot = true
            }
        }
        if sources.isEmpty {
            let catalog = await Task.detached(priority: .userInitiated) {
                Bundle.main.decodeJSON([Source].self, resource: "catalog", subdirectory: "FilterLists", fallback: [])
            }.value
            sources = catalog.filter { $0.group != .links }
            linkSource = catalog.first { $0.group == .links }
            loadLinkRules()
        }
        guard request == revision else { return [] }
        let saved = snapshot
        if matchesSelection(settings), saved.count > 0 {
            var cached: [Part] = []
            for part in 0..<saved.count {
                guard let list = try? await lookup(store, "\(saved.identifier).\(part)") else { break }
                guard request == revision else { return [] }
                cached.append((saved.owners[part], list))
            }
            if cached.count == saved.count {
                failed = saved.failures
                activate(cached)
                guard compiling, !isCurrent(settings) else { return cached }
                return await rebuild(settings).value ?? cached
            }
        }
        guard compiling, request == revision else { return [] }
        return await rebuild(settings).value ?? []
    }

    // Another window can activate before the first finishes. Only completed checks belong on disk.
    private func beginRefresh(_ key: String) -> Bool {
        guard !disposed, !Task.isCancelled, now().timeIntervalSince1970 - defaults.double(forKey: key) > 86_400
        else { return false }
        return refreshing.insert(key).inserted
    }

    @discardableResult
    func refresh(settings: PrivacySettings = .init()) async -> [Part]? {
        var parts: [Part]?
        if store != nil, beginRefresh(Self.checkedKey) {
            defer { refreshing.remove(Self.checkedKey) }
            let ids = Set(selected(settings).map(\.id))
            let task = rebuild(settings, downloading: ids)
            let request = revision
            parts = await task.value
            // Every selected source was requested. A valid unchanged edition also counts as a success.
            if request == revision, !task.isCancelled, !Task.isCancelled, ids.isEmpty || !ids.isSubset(of: failed) {
                defaults.set(now().timeIntervalSince1970, forKey: Self.checkedKey)
            }
        }
        await refreshLinkRules(settings)
        return parts
    }

    private func loadLinkRules() {
        guard linkRulesTask == nil, let id = linkSource?.id else { return }
        let files = [directory.appending(path: id + ".txt"), Self.fallback(id, in: bundled)]
        linkRulesTask = Task { linkRules = await Self.linkRules(from: files) }
    }

    /// The current rules stay until a download proves usable.
    private func refreshLinkRules(_ settings: PrivacySettings) async {
        guard let source = linkSource, source.group.allowed(by: settings), beginRefresh(Self.linkRulesCheckedKey)
        else { return }
        defer { refreshing.remove(Self.linkRulesCheckedKey) }
        await linkRulesTask?.value
        guard !disposed, !Task.isCancelled, let data = try? await fetch(source.address),
              let rules = await Self.linkRules(from: data), !disposed, !Task.isCancelled else { return }
        linkRules = rules
        guard (try? await saveDownloads([source.id: data], directory)) != nil, !disposed, !Task.isCancelled else { return }
        defaults.set(now().timeIntervalSince1970, forKey: Self.linkRulesCheckedKey)
    }

    @concurrent private static func linkRules(from files: [URL?]) async -> LinkCleaningRules? {
        for file in files {
            if let file, let data = try? Data(contentsOf: file), let rules = await linkRules(from: data) { return rules }
        }
        return nil
    }

    @concurrent private static func linkRules(from data: Data) async -> LinkCleaningRules? {
        validText(data).flatMap(LinkCleaningRules.init)
    }

    private nonisolated static func fallback(_ id: String, in bundled: [String: URL]?) -> URL? {
        bundled == nil ? Bundle.main.url(forResource: id, withExtension: "txt", subdirectory: "FilterLists") : bundled?[id]
    }

    func activeRules(_ parts: [Part], settings: PrivacySettings) -> [WKContentRuleList] {
        let enabled = Set(selected(settings).map(\.id))
        return parts.compactMap { enabled.isDisjoint(with: $0.sources) ? nil : $0.list }
    }

    func setEnabled(_ enabled: Bool, for source: Source) {
        guard !disposed else { return }
        choices[source.id] = enabled
        defaults.set(choices, forKey: Self.choicesKey)
        failed.remove(source.id)
        pending.insert(source.id)
    }

    /// Invalidate old work in the same actor turn as the edit. Only the worker waits for prior WebKit writes.
    @discardableResult
    func rebuild(_ settings: PrivacySettings, downloading: Set<String> = []) -> Task<[Part]?, Never> {
        guard !disposed else { return Task { nil } }
        revision += 1
        let request = revision
        let previous = operation
        previous?.cancel()
        let selection = selected(settings)
        let requested = downloading.union(pending)
        let task = Task<[Part]?, Never> {
            _ = await previous?.value
            let result = await update(selection, downloading: requested)
            guard request == revision else { return nil }
            operation = nil
            pending.removeAll()
            return result
        }
        operation = task
        return task
    }

    private func update(_ selection: [Source], downloading: Set<String>) async -> [Part]? {
        guard !Task.isCancelled, let store else { return nil }
        var downloads: [String: Data] = [:]
        for source in selection where downloading.contains(source.id) {
            guard !Task.isCancelled else { return nil }
            downloads[source.id] = try? await fetch(source.address)
        }
        guard !Task.isCancelled else { return nil }
        let old = snapshot
        let hasLiveCoverage = !liveOwners.isEmpty && liveOwners == Set(old.selection).subtracting(old.missing)
        let date = now()
        var rejected: [String: Set<String>] = [:]
        while !Task.isCancelled {
            let prepared = await Self.prepare(selection, downloaded: downloads, bundled: bundled,
                                              directory: directory, previous: old, date: date,
                                              downloading: downloading, excluding: rejected, hasLiveCoverage: hasLiveCoverage)
            guard !Task.isCancelled else { return nil }
            let next = prepared.snapshot
            // Missing contains only selected sources that exhausted every fallback.
            // Keep the live set if even one of those sources still has working rules.
            // activeRules already excludes opted-out owners.
            if !liveOwners.isDisjoint(with: next.missing) {
                failed = next.failures
                return nil
            }
            if prepared.unchanged {
                // The working rules are unchanged, but a failed update or recovery changes Settings.
                publish(next)
                return nil
            }
            var invalid = prepared.unsupported
            var lists: [Part] = []
            if invalid.isEmpty {
                lists = await Self.compile(prepared, store: store, compiler: compiler)
                if lists.count < next.count {
                    if old.identifier != next.identifier { await remove(next, from: store) }
                    guard !Task.isCancelled else { return nil }
                    let owners = Set(next.owners[lists.count])
                    // Roll back new downloads before displacing a previously working co-owner. When no owner
                    // has one, the rejected rule can be an exception that another source's download added.
                    let changed = [owners, Set(prepared.exceptionSources[lists.count])]
                        .map { $0.intersection(prepared.accepted.keys) }
                    invalid = changed.first { !$0.isEmpty } ?? owners
                }
            }
            if !invalid.isEmpty {
                // Every retry excludes at least one edition. Regroup from text so shared rules
                // and their exceptions reflect exactly the owners that remain.
                for id in invalid {
                    rejected[id, default: []].insert(next.editions[id]!.digest)
                }
                continue
            }
            do {
                try Task.checkCancellation()
                if !prepared.accepted.isEmpty {
                    try await saveDownloads(prepared.accepted, directory)
                    try Task.checkCancellation()
                }
            } catch {
                if old.identifier != next.identifier { await remove(next, from: store) }
                if !Task.isCancelled { failed = next.failures.union(prepared.accepted.keys) }
                return nil
            }
            publish(next)
            activate(lists)
            if old.identifier != next.identifier { await remove(old, from: store) }
            return lists
        }
        return nil
    }

    // Update coverage and the profile together, before old-part cleanup can suspend.
    private func activate(_ parts: [Part]) {
        liveOwners = Set(parts.flatMap(\.sources))
        didCommit?(parts)
    }

    private func publish(_ next: Snapshot) {
        failed = next.failures
        snapshot = next
        defaults.set(try? JSONEncoder().encode(next), forKey: Self.snapshotKey)
    }

    // The prefix length identifies the first rejected part. Never install a prefix.
    @concurrent private static func compile(
        _ prepared: Prepared, store: WKContentRuleListStore, compiler: @escaping Compiler
    ) async -> [Part] {
        var lists: [Part] = []
        for (part, json) in prepared.rules.enumerated() {
            guard !Task.isCancelled,
                  let list = try? await compiler(store, "\(prepared.snapshot.identifier).\(part)", json)
            else { break }
            lists.append((prepared.snapshot.owners[part], list))
        }
        return lists
    }

    private struct Prepared: Sendable {
        var snapshot: Snapshot
        var unchanged = false
        var unsupported = Set<String>()
        var accepted: [String: Data] = [:]
        var rules: [String] = []
        /// The sources whose exceptions each part applies.
        var exceptionSources: [[String]] = []
    }

    @concurrent private static func prepare(
        _ selection: [Source], downloaded: [String: Data], bundled: [String: URL]?,
        directory: URL, previous: Snapshot, date: Date,
        downloading: Set<String>, excluding rejected: [String: Set<String>], hasLiveCoverage: Bool
    ) async -> Prepared {
        var result = Prepared(snapshot: Snapshot(editions: previous.editions, selection: selection.map(\.id)))
        var failures = (previous.rejected ?? []).intersection(result.snapshot.selection).subtracting(downloading)
        failures.formUnion(rejected.keys)
        var texts: [String] = []
        var identities: [String] = []
        for source in selection {
            let id = source.id
            let local = directory.appending(path: id + ".txt")
            let fallback = Self.fallback(id, in: bundled)
            func candidate(_ data: Data?) -> (String, String)? {
                guard let data, let text = validText(data) else { return nil }
                let hash = SHA256.hash(data: data).hexString
                return rejected[id]?.contains(hash) == true ? nil : (text, hash)
            }
            let download = candidate(downloaded[id])
            if downloading.contains(id), download == nil { failures.insert(id) }
            guard let (text, hash) = download ?? candidate(try? Data(contentsOf: local))
                ?? fallback.flatMap({ candidate(try? Data(contentsOf: $0)) })
            else { result.snapshot.missing.insert(id); continue }
            if previous.editions[id]?.digest != hash {
                let version = FilterListConverter.version(of: text) ?? String(hash.prefix(10))
                result.snapshot.editions[id] = Edition(version: version, updated: date, digest: hash)
                if download != nil { result.accepted[id] = downloaded[id] }
            }
            identities.append(id + ":" + hash)
            texts.append(text)
        }
        result.snapshot.identifier = identifierPrefix + SHA256.hash(data: Data(identities.joined(separator: ",").utf8)).hexString
        result.snapshot.rejected = failures
        if hasLiveCoverage, !downloading.isEmpty, result.snapshot.identifier == previous.identifier,
           result.snapshot.selection == previous.selection {
            result.unchanged = true
            result.snapshot.owners = previous.owners
            return result
        }
        let owners = selection.filter { !result.snapshot.missing.contains($0.id) }
        var working = Set<String>()
        for converted in FilterListConverter.ruleLists(from: texts) {
            let ids = converted.owners.map { owners[$0].id }
            result.rules.append(contentsOf: converted.lists)
            result.snapshot.owners.append(contentsOf: repeatElement(ids, count: converted.lists.count))
            let exceptionSources = converted.exceptionSources.map { owners[$0].id }
            result.exceptionSources.append(contentsOf: repeatElement(exceptionSources, count: converted.lists.count))
            // A source can consist of exceptions for the others, and they can leave another without any rule.
            if !converted.lists.isEmpty || !exceptionSources.isEmpty { working.formUnion(ids + exceptionSources) }
        }
        result.unsupported = Set(owners.map(\.id)).subtracting(working)
        return result
    }

    private nonisolated static func validText(_ data: Data) -> String? {
        guard let text = String(data: data, encoding: .utf8),
              text.hasPrefix("[Adblock") || text.hasPrefix("![Adblock") || text.hasPrefix("! Title: ") || text.hasPrefix("! Checksum: "),
              text.split(whereSeparator: \.isNewline).contains(where: {
                  guard let first = $0.first(where: { !$0.isWhitespace }) else { return false }
                  return first != "!" && first != "["
              })
        else { return nil }
        return text
    }

    @concurrent private static func save(_ downloads: [String: Data], in directory: URL) async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for (id, data) in downloads {
            try data.write(to: directory.appending(path: id + ".txt"), options: .atomic)
        }
    }

    private func remove(_ snapshot: Snapshot, from store: WKContentRuleListStore) async {
        for part in 0..<snapshot.count {
            try? await removeList(store, "\(snapshot.identifier).\(part)")
        }
    }

    func builtInRules(_ json: String, baseOnly: Bool = false) async throws -> WKContentRuleList {
        guard !disposed, let store else { throw CocoaError(.fileWriteUnknown) }
        // The finite set of host-free variants must never replace or retire a profile's saved list.
        let prefix = baseOnly ? "dev.kil.xenon.shields.base." : "dev.kil.xenon.shields."
        let id = prefix + SHA256.hash(data: Data(json.utf8)).hexString
        if !baseOnly { shieldsRevision += 1 }
        let request = shieldsRevision
        // A window switching back must not reuse a list while WebKit is deleting it.
        await shieldCleanup?.value
        guard !disposed else { throw CancellationError() }
        let task = shieldTasks[id] ?? Task {
            if let cached = try? await lookup(store, id) { return cached }
            guard let list = try await compiler(store, id, json) else { throw CocoaError(.fileWriteUnknown) }
            return list
        }
        shieldTasks[id] = task
        defer { if shieldTasks[id] == task { shieldTasks[id] = nil } }
        let list = try await task.value
        guard !disposed else { throw CancellationError() }
        guard !baseOnly, request == shieldsRevision else { return list }
        let previous = defaults.string(forKey: Self.shieldsKey) ?? "dev.kil.xenon.shields"
        guard previous != id else { return list }
        defaults.set(id, forKey: Self.shieldsKey)
        shieldTasks[previous] = nil
        shieldCleanup = Task {
            defer { shieldCleanup = nil }
            try? await removeList(store, previous)
        }
        await shieldCleanup?.value
        return list
    }

    private nonisolated static func download(_ url: URL) async throws -> Data {
        let (data, response) = try await URLSession.shared.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return data
    }
}
