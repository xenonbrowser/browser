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
        let name: Substring
        let shortcuts: Substring

        init(_ bang: BangShortcut, aliases: [String]) {
            self.bang = bang
            self.aliases = aliases
            // Keep one folded string and slices for the fields that outrank a host match.
            let keys = ([bang.key] + aliases).joined(separator: " ")
            text = fold([bang.name, keys, bang.host].joined(separator: "\n"))
            let fields = text.split(separator: "\n", maxSplits: 2, omittingEmptySubsequences: false)
            name = fields[0]
            shortcuts = fields[1]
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
        let marked = input.hasPrefix("!")
        let words = Self.fold(marked ? String(input.dropFirst()) : input).split(whereSeparator: \.isWhitespace)
        let query = words.joined(separator: " ")
        let resolver = BangResolver(table: table, bangs: bangs)
        let exact = filter.source == .removed ? table[query] : resolver[query]

        // Keep catalog order within a rank, with favorites first among equally relevant results.
        enum Match: CaseIterable { case exact, name, prefix, words, host }
        var starred = [Match: [String]]()
        var others = [Match: [String]]()
        func offer(_ entry: Entry) {
            guard filter.category == nil || filter.category == entry.bang.category,
                  words.allSatisfy({ entry.text.contains($0) }) else { return }
            let key = entry.bang.key
            let rank: Match
            if query.isEmpty || exact?.key == key { rank = .exact }
            else if entry.name == query { rank = .name }
            else if entry.name.hasPrefix(query) || entry.shortcuts.split(separator: " ").contains(where: { $0.hasPrefix(query) }) {
                rank = .prefix
            } else if words.allSatisfy({ entry.name.contains($0) || entry.shortcuts.contains($0) }) {
                rank = .words
            } else { rank = .host }
            if bangs.favorites.contains(key) { starred[rank, default: []].append(key) }
            else { others[rank, default: []].append(key) }
        }
        var custom = [String: Entry]()
        for bang in bangs.custom {
            let aliases = resolver.aliases(for: bang)
            let entry = previous[bang.key].flatMap { $0.bang == bang && $0.aliases == aliases ? $0 : nil }
                ?? Entry(bang, aliases: aliases)
            custom[bang.key] = entry
            if filter.source == .all || filter.source == .yours { offer(entry) }
        }
        if filter.source != .yours {
            for entry in entries {
                if Task.isCancelled { break }
                let key = entry.bang.key
                if bangs.removed.contains(key) == (filter.source == .removed),
                   filter.source == .removed || custom[key] == nil {
                    offer(entry)
                }
            }
        }
        let keys = Match.allCases.flatMap { (starred[$0] ?? []) + (others[$0] ?? []) }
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

    /// Browsing the catalog can start before the text index finishes.
    @concurrent public func initialKeys(_ bangs: BangPreferences) async -> [String] {
        if bangs.custom.isEmpty && bangs.removed.isEmpty { return table.keys }
        return table.keys.filter { bangs.byKey[$0] == nil && !bangs.removed.contains($0) }
    }

    @discardableResult
    public func update(_ filter: BangFilter, bangs: BangPreferences, apply: @escaping ([String]) -> Void) -> Task<Void, Never> {
        request?.cancel()
        let task = Task { [weak self, index, custom] in
            if filter.source == .builtIn && filter.query.isEmpty && filter.category == nil {
                guard let self else { return }
                let keys = await initialKeys(bangs)
                if !Task.isCancelled { apply(keys) }
                return
            }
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
