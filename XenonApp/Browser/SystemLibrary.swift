import CoreSpotlight
import Foundation
import WidgetKit
import XenonCore

/// Serialize the app group's one-shot handoffs and the projection of the saved library.
actor SystemLibrary {
    private let incoming: @Sendable () throws -> URL
    private let reload: @Sendable () -> Void
    private let searchIndex: @Sendable () -> CSSearchableIndex?

    init(incoming: @escaping @Sendable () throws -> URL = { try BrowserEntry.directory() },
         reload: @escaping @Sendable () -> Void = { WidgetCenter.shared.reloadTimelines(ofKind: "Xenon.Search") },
         searchIndex: @escaping @Sendable () -> CSSearchableIndex? = {
             CSSearchableIndex.isIndexingAvailable() ? .default() : nil
         }) {
        self.incoming = incoming
        self.reload = reload
        self.searchIndex = searchIndex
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

    func readingChanges() -> [(URL, BrowserEntry.ReadingChange)] {
        (try? BrowserEntry.ReadingChange.pending(in: incoming())) ?? []
    }

    func remove(_ files: [URL]) {
        for file in files { try? FileManager.default.removeItem(at: file) }
    }

    nonisolated static func publishWidget(in directory: URL, bookmarks: [Bookmark], reading: [Bookmark],
                                         favorites: [QuickLink]) throws -> Bool {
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
        try data.write(to: file, options: [.atomic, .completeFileProtection])
        return true
    }

    private var publishing = false
    private var pending: ([Bookmark], [Bookmark], [QuickLink])?

    func publish(bookmarks: [Bookmark], reading: [Bookmark], favorites: [QuickLink]) async {
        pending = (bookmarks, reading, favorites)
        guard !publishing else { return }
        publishing = true
        defer { publishing = false }
        while let (bookmarks, reading, favorites) = pending {
            pending = nil
            if let directory = try? incoming() {
                do {
                    if try Self.publishWidget(in: directory, bookmarks: bookmarks, reading: reading, favorites: favorites) {
                        reload()
                    }
                } catch {
                    // Protected data can be unavailable until the next unlock.
                }
            }
            guard let index = searchIndex() else { continue }
            let domain = "SavedPages"
            var items: [CSSearchableItem] = []
            for (kind, pages) in [("bookmark", bookmarks), ("reading", reading)] {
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
            do {
                try await index.deleteSearchableItems(withDomainIdentifiers: [domain])
                if !items.isEmpty { try await index.indexSearchableItems(items) }
            } catch {
                // The next library change or launch reconciles the entire domain.
            }
        }
    }
}
