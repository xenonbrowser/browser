import CoreSpotlight
import Foundation
import WidgetKit
import XenonCore

/// Serialize the app group's one-shot handoffs and the projection of the saved library.
actor SystemLibrary {
    /// What the widget and Spotlight may show. `nil` withdraws every exported copy.
    struct Library: Sendable {
        var bookmarks: [Bookmark]
        var reading: [Bookmark]
        var favorites: [QuickLink]
    }

    private let incoming: @Sendable () throws -> URL
    private let reload: @Sendable () -> Void
    private let writeWidget: @Sendable (Data, URL) throws -> Void
    private let searchIndex: @Sendable () -> CSSearchableIndex?

    init(incoming: @escaping @Sendable () throws -> URL = { try BrowserEntry.directory() },
         reload: @escaping @Sendable () -> Void = { WidgetCenter.shared.reloadTimelines(ofKind: "Xenon.Search") },
         writeWidget: @escaping @Sendable (Data, URL) throws -> Void = SystemLibrary.write,
         searchIndex: @escaping @Sendable () -> CSSearchableIndex? = {
             CSSearchableIndex.isIndexingAvailable() ? .default() : nil
         }) {
        self.incoming = incoming
        self.reload = reload
        self.writeWidget = writeWidget
        self.searchIndex = searchIndex
    }

    nonisolated static func write(_ data: Data, to file: URL) throws {
        try data.write(to: file, options: [.atomic, .completeFileProtection])
    }

    func redeem(_ id: UUID) -> URL? {
        guard let directory = try? incoming() else { return nil }
        let file = directory.appending(path: id.uuidString + ".open")
        guard let item = try? BrowserEntry.read(file), item.action == .open,
              (try? FileManager.default.removeItem(at: file)) != nil,
              Date.now.timeIntervalSince(item.date) < 300 else { return nil }
        return item.page
    }

    func savedPages() -> [(URL, BrowserEntry.Receipt)] {
        guard let directory = try? incoming(),
              let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [])
        else { return [] }
        return files.filter { BrowserEntry.Action(rawValue: $0.pathExtension) != nil }.compactMap { file in
            guard let item = try? BrowserEntry.read(file) else { return nil }
            if item.action != .open { return (file, item) }
            if Date.now.timeIntervalSince(item.date) >= 300 { remove([file]) }
            return nil
        }
    }

    /// The widget marks pages read against the file it last saw. Changes made while the
    /// library was withdrawn, or before it was shown again, target a copy that should not exist.
    func readingChanges() -> [(URL, BrowserEntry.ReadingChange)] {
        let changes = (try? BrowserEntry.ReadingChange.pending(in: incoming())) ?? []
        guard shown == false else { return changes }
        remove(changes.map(\.0))
        return []
    }

    func remove(_ files: [URL]) {
        for file in files { try? FileManager.default.removeItem(at: file) }
    }

    nonisolated static func publishWidget(in directory: URL, bookmarks: [Bookmark], reading: [Bookmark],
                                         favorites: [QuickLink],
                                         write: (Data, URL) throws -> Void = SystemLibrary.write) throws -> Bool {
        // Bound WidgetKit's timeline input independently of the size of imported bookmark files.
        let pages: [String: [BrowserEntry.Page]] = [
            BrowserEntry.Collection.favorite.rawValue: favorites.prefix(24).map {
                BrowserEntry.Page(id: $0.id, title: String($0.title.prefix(90)))
            },
            BrowserEntry.Collection.bookmark.rawValue: bookmarks.lazy.filter { BrowserEntry.web($0.url) }.prefix(24).map {
                BrowserEntry.Page(id: $0.id, title: String($0.title.prefix(90)))
            },
            BrowserEntry.Collection.reading.rawValue: reading.lazy.filter { BrowserEntry.web($0.url) }.prefix(24).map {
                BrowserEntry.Page(id: $0.id, title: String($0.title.prefix(90)), read: $0.readAt != nil)
            }
        ]
        let file = BrowserEntry.widgetFile(in: directory)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(pages)
        guard (try? Data(contentsOf: file)) != data else { return false }
        try write(data, file)
        return true
    }

    private var publishing = false
    private var pending: (generation: Int, library: Library?)?
    private var latest = 0
    // Whether the last finished projection showed the library. `nil` until the first one.
    private var shown: Bool?

    /// Project the newest request. A request older than one already received is dropped,
    /// so a late publish can never restore withdrawn copies. The caller that drains the
    /// queue receives whether the newest request reached both the widget and Spotlight.
    func publish(_ library: Library?, generation: Int) async -> (generation: Int, confirmed: Bool)? {
        guard generation > latest else { return nil }
        latest = generation
        pending = (generation, library)
        guard !publishing else { return nil }
        publishing = true
        defer { publishing = false }
        var outcome: (generation: Int, confirmed: Bool)?
        while let (generation, library) = pending {
            pending = nil
            var confirmed = true
            let empty = Library(bookmarks: [], reading: [], favorites: [])
            let visible = library ?? empty
            do {
                let directory = try incoming()
                if library == nil || shown == false {
                    // Changes made against a withdrawn widget file must never apply.
                    remove(((try? BrowserEntry.ReadingChange.pending(in: directory)) ?? []).map(\.0))
                }
                if try Self.publishWidget(in: directory, bookmarks: visible.bookmarks, reading: visible.reading,
                                          favorites: visible.favorites, write: writeWidget) {
                    reload()
                }
            } catch {
                // Protected data can be unavailable until the next unlock.
                confirmed = false
            }
            shown = library != nil
            if let index = searchIndex() {
                let domain = "SavedPages"
                do {
                    try await index.deleteSearchableItems(withDomainIdentifiers: [domain])
                    let items = Self.searchItems(visible, domain: domain)
                    // A newer request replaces this one before anything is indexed.
                    if pending == nil, !items.isEmpty { try await index.indexSearchableItems(items) }
                } catch {
                    confirmed = false
                }
            }
            outcome = (generation, confirmed)
        }
        return outcome
    }

    private static func searchItems(_ library: Library, domain: String) -> [CSSearchableItem] {
        var items: [CSSearchableItem] = []
        for (kind, pages) in [("bookmark", library.bookmarks), ("reading", library.reading)] {
            for page in pages where BrowserEntry.web(page.url) {
                let attributes = CSSearchableItemAttributeSet(contentType: .url)
                attributes.title = page.title
                attributes.contentDescription = page.url.host
                let item = CSSearchableItem(uniqueIdentifier: "\(kind)/\(page.id)", domainIdentifier: domain,
                                            attributeSet: attributes)
                item.expirationDate = .distantFuture
                items.append(item)
            }
        }
        return items
    }
}
