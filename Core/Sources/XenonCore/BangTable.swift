import Foundation
import os

/// Every bang Xenon opens itself, by each key it answers to. The list holds thousands, so it is read once, off the
/// main actor, and every resolver shares the one table.
public final class BangTable: Decodable, Sendable {
    private let entries: [String: BangShortcut]
    let keys: [String]
    public let categories: [String]

    /// How many tables this process has built.
    static let builds = OSAllocatedUnfairLock(initialState: 0)

    /// The first bang keeps a key that two of them claim.
    private init(next: () throws -> BangShortcut?) rethrows {
        var entries: [String: BangShortcut] = [:]
        var keys = [String]()
        var categories = Set<String>()
        while let bang = try next() {
            if entries[bang.key] == nil {
                keys.append(bang.key)
                if let category = bang.category { categories.insert(category) }
            }
            for key in [bang.key] + (bang.aliases ?? []) where entries[key.lowercased()] == nil {
                entries[key.lowercased()] = bang
            }
        }
        self.keys = keys
        self.categories = categories.sorted()
        self.entries = entries
        Self.builds.withLock { $0 += 1 }
    }

    convenience init(_ shortcuts: [BangShortcut]) {
        var rest = shortcuts.makeIterator()
        self.init { rest.next() }
    }

    public convenience init(from decoder: any Decoder) throws {
        var list = try decoder.unkeyedContainer()
        try self.init { list.isAtEnd ? nil : try list.decode(BangShortcut.self) }
    }

    /// `key` is lowercase, without its `!`.
    public subscript(key: String) -> BangShortcut? { entries[key] }

    /// Serves until the bundled list is read, and always for saved links.
    static let builtIn = BangTable(BangShortcut.defaults)
    static let bundled = Source()
    static let loading = bundled.load {
        Bundle.main.url(forResource: "Bangs", withExtension: "json", subdirectory: "KagiBangs")
    }

    /// Reads the bundled list, the first time only. Nothing waits for it.
    public static func preload() { _ = loading }

    /// The table every address uses: the bundled list once it is read, the built-in bangs before that.
    public static var shared: BangTable { bundled.current ?? builtIn }

    typealias Source = AsyncResource<BangTable>
}

extension AsyncResource where Value == BangTable {
    func load(resource: @escaping @Sendable () async -> URL?) -> Task<Void, Never> {
        loadDetached {
            guard let url = await resource(), let data = try? Data(contentsOf: url) else { return nil }
            return try? JSONDecoder().decode(BangTable.self, from: data)
        }
    }
}
