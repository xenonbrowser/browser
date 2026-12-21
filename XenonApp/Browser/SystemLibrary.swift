import CoreSpotlight
import Foundation
import WidgetKit
import XenonCore

/// Spotlight's saved-pages domain. Tests substitute an index that can fail.
protocol SavedPagesIndex {
    func deleteSearchableItems(withDomainIdentifiers domainIdentifiers: [String]) async throws
    func indexSearchableItems(_ items: [CSSearchableItem]) async throws
}

extension CSSearchableIndex: SavedPagesIndex {}

/// Serialize the app group's one-shot handoffs and the projection of the saved library.
actor SystemLibrary {
    struct Library: Sendable {
        var bookmarks: [Bookmark] = []
        var reading: [Bookmark] = []
        var favorites: [QuickLink] = []
    }

    /// Locking the original profile hides it in Xenon at once. Its widget and Spotlight copies
    /// are only `withdrawn` once both removals succeed; until then they stay `withdrawing`.
    enum Copies: Sendable { case exported, withdrawing, withdrawn }

    private let incoming: @Sendable () throws -> URL
    private let reload: @Sendable () -> Void
    private let searchIndex: @Sendable () -> (any SavedPagesIndex)?
    private let writeWidget: @Sendable (Data, URL) throws -> Void
    private let marker: URL

    init(incoming: @escaping @Sendable () throws -> URL = { try BrowserEntry.directory() },
         reload: @escaping @Sendable () -> Void = { WidgetCenter.shared.reloadTimelines(ofKind: "Xenon.Search") },
         searchIndex: @escaping @Sendable () -> (any SavedPagesIndex)? = {
             CSSearchableIndex.isIndexingAvailable() ? CSSearchableIndex.default() : nil
         },
         writeWidget: @escaping @Sendable (Data, URL) throws -> Void = SystemLibrary.writeWidget,
         marker: URL = .applicationSupportDirectory.appending(path: "SystemLibraryWithdrawal.json")) {
        self.incoming = incoming
        self.reload = reload
        self.searchIndex = searchIndex
        self.writeWidget = writeWidget
        self.marker = marker
    }

    /// When the lock asked for the copies to go. It survives relaunch, so a failed removal is retried
    /// and reading changes the widget made from a stale list are discarded, until an unlock republishes.
    private lazy var withdrawnSince: Date? = try? JSONDecoder().decode(Date.self, from: Data(contentsOf: marker))
    private var confirmed = false
    /// False while the cutoff exists only in memory. A withdrawal is unconfirmed until it is saved.
    private var markerSaved = true
    private var revision = 0

    var copies: Copies { withdrawnSince == nil ? .exported : confirmed ? .withdrawn : .withdrawing }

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

    /// A change made after the lock came from a widget still showing the withdrawn list.
    func readingChanges() -> [(URL, BrowserEntry.ReadingChange)] {
        let changes = (try? BrowserEntry.ReadingChange.pending(in: incoming())) ?? []
        guard let withdrawnSince else { return changes }
        remove(changes.filter { $0.1.date >= withdrawnSince }.map(\.0))
        return changes.filter { $0.1.date < withdrawnSince }
    }

    func remove(_ files: [URL]) {
        for file in files { try? FileManager.default.removeItem(at: file) }
    }

    nonisolated static func writeWidget(_ data: Data, to file: URL) throws {
        try data.write(to: file, options: [.atomic, .completeFileProtection])
    }

    nonisolated static func publishWidget(in directory: URL, bookmarks: [Bookmark], reading: [Bookmark],
                                         favorites: [QuickLink],
                                         write: (Data, URL) throws -> Void = writeWidget) throws -> Bool {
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

    private var pending: Library?
    private var draining: Task<Void, Never>?

    /// Project the library, or withdraw it with `nil`. Requests carry the main actor's revision,
    /// so one issued before a lock change can never undo it, and every caller waits for its own.
    @discardableResult
    func publish(_ library: Library?, revision: Int) async -> Copies {
        guard revision > self.revision else { return copies }
        self.revision = revision
        if library == nil {
            if withdrawnSince == nil {
                withdrawnSince = .now
                markerSaved = false
            }
            if !markerSaved, let withdrawnSince { saveMarker(withdrawnSince) }
        } else if withdrawnSince != nil {
            // An authorized unlock: widget changes made while locked never reach the reading list.
            _ = readingChanges()
            withdrawnSince = nil
            markerSaved = true
            try? FileManager.default.removeItem(at: marker)
        }
        confirmed = false
        pending = library ?? Library()
        if draining == nil {
            draining = Task { await drain() }
        }
        await draining?.value
        return copies
    }

    /// Keep the original cutoff, so a retry after storage recovers never moves it past a stale change.
    private func saveMarker(_ date: Date) {
        do {
            try FileManager.default.createDirectory(at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(date).write(to: marker, options: .atomic)
            markerSaved = true
        } catch {
            markerSaved = false
        }
    }

    private func drain() async {
        defer { draining = nil }
        while let library = pending {
            pending = nil
            var removed = true
            do {
                if try Self.publishWidget(in: incoming(), bookmarks: library.bookmarks, reading: library.reading,
                                          favorites: library.favorites, write: writeWidget) {
                    reload()
                }
            } catch {
                // Protected data can be unavailable until the next unlock.
                removed = false
            }
            if let index = searchIndex() {
                let domain = "SavedPages"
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
                do {
                    try await index.deleteSearchableItems(withDomainIdentifiers: [domain])
                    if !items.isEmpty { try await index.indexSearchableItems(items) }
                } catch {
                    // The next library change, activation or launch reconciles the entire domain.
                    removed = false
                }
            }
            if pending == nil, withdrawnSince != nil { confirmed = removed && markerSaved }
        }
    }
}
