import Foundation

public struct BangFilter: Equatable, Sendable {
    public enum Source: String, CaseIterable, Sendable {
        case all = "All", yours = "Yours", builtIn = "Built-in", removed = "Removed"
    }

    public var query = ""
    public var source = Source.all
    public var category: String?
    public init() {}
}

/// Only the bundled index is shared. Search text and edited destinations stay with their page.
struct BangIndex: Sendable {
    struct Entry: Sendable {
        let bang: BangShortcut
        let aliases: [String]
        let text: String

        init(_ bang: BangShortcut, aliases: [String]) {
            self.bang = bang
            self.aliases = aliases
            text = fold(([bang.key, bang.name, bang.host] + aliases).joined(separator: " "))
        }
    }

    private static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }

    let table: BangTable
    let entries: [Entry]

    @concurrent static func build(_ table: BangTable) async -> Self {
        Self(table: table, entries: table.keys.compactMap { key in
            table[key].map { Entry($0, aliases: $0.aliases ?? []) }
        })
    }

    @MainActor private static var cached: (table: BangTable, task: Task<Self, Never>)?

    @MainActor static func load(_ table: BangTable) -> Task<Self, Never> {
        if let cached, cached.table === table { return cached.task }
        let task = Task { await build(table) }
        cached = (table, task)
        return task
    }

    @concurrent func matches(_ filter: BangFilter, bangs: BangPreferences, previous: [String: Entry]) async
        -> (keys: [String], custom: [String: Entry]) {
        let input = filter.query.trimmingCharacters(in: .whitespacesAndNewlines)
        let query = Self.fold(input.hasPrefix("!") ? String(input.dropFirst()) : input)
        func accepts(_ entry: Entry) -> Bool {
            (filter.category == nil || filter.category == entry.bang.category) &&
                (query.isEmpty || entry.text.contains(query))
        }
        var keys = [String]()
        var custom = [String: Entry]()
        for bang in bangs.custom {
            // An override inherits the listed aliases except those with their own destination.
            let listed = table[bang.key]
            let aliases = listed?.key == bang.key ? (listed?.aliases ?? []).filter {
                bangs.byKey[$0.lowercased()] == nil && table[$0.lowercased()]?.key == bang.key
            } : []
            let entry = previous[bang.key].flatMap { $0.bang == bang && $0.aliases == aliases ? $0 : nil }
                ?? Entry(bang, aliases: aliases)
            custom[bang.key] = entry
            if (filter.source == .all || filter.source == .yours) && accepts(entry) { keys.append(bang.key) }
        }
        if filter.source != .yours {
            for entry in entries {
                if Task.isCancelled { break }
                let key = entry.bang.key
                if bangs.removed.contains(key) == (filter.source == .removed),
                   (filter.source == .removed || custom[key] == nil), accepts(entry) {
                    keys.append(key)
                }
            }
        }
        // A short alias like !w should come before the thousands of hosts containing “www”.
        if !query.isEmpty {
            let exact = filter.source == .removed ? table[query] : BangResolver(table: table, bangs: bangs)[query]
            if let exact, let offset = keys.firstIndex(of: exact.key), offset != 0 {
                keys.insert(keys.remove(at: offset), at: 0)
            }
        }
        return (keys, custom)
    }
}

/// One owner per open page. Replacing a request cancels its scan, even if the user types the same text again.
@MainActor public final class BangSearch {
    private var request: Task<Void, Never>?
    private var custom = [String: BangIndex.Entry]()
    private let index: Task<BangIndex, Never>
    public let table: BangTable

    public convenience init(table: BangTable) {
        self.init(table: table, index: BangIndex.load(table))
    }

    init(table: BangTable, index: Task<BangIndex, Never>) {
        self.table = table
        self.index = index
    }

    /// The initial list doesn't need folded text. Only skip keys hidden by profile edits.
    @concurrent public func initialKeys(_ bangs: BangPreferences) async -> [String] {
        if bangs.custom.isEmpty && bangs.removed.isEmpty { return table.keys }
        return bangs.custom.map(\.key) + table.keys.filter { bangs.byKey[$0] == nil && !bangs.removed.contains($0) }
    }

    @discardableResult
    public func update(_ filter: BangFilter, bangs: BangPreferences, apply: @escaping ([String]) -> Void) -> Task<Void, Never> {
        request?.cancel()
        let task = Task { [weak self, index, custom] in
            let built = await index.value
            guard !Task.isCancelled else { return }
            let result = await built.matches(filter, bangs: bangs, previous: custom)
            guard !Task.isCancelled, let self else { return }
            self.custom = result.custom
            apply(result.keys)
        }
        request = task
        return task
    }

    public func cancel() { request?.cancel() }
}
