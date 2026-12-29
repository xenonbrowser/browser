import CoreSpotlight
import CryptoKit
import Foundation
import WidgetKit
import XenonCore

/// Spotlight's saved-pages domain. Tests substitute an index that can fail.
protocol SavedPagesIndex {
    func observeRecovery(_ delegate: any CSSearchableIndexDelegate & Sendable)
    func deleteSearchableItems(withDomainIdentifiers domainIdentifiers: [String]) async throws
    func deleteSearchableItems(withIdentifiers identifiers: [String]) async throws
    func indexSearchableItems(_ items: [CSSearchableItem]) async throws
}

extension CSSearchableIndex: SavedPagesIndex {
    func observeRecovery(_ delegate: any CSSearchableIndexDelegate & Sendable) { indexDelegate = delegate }
}

/// Serialize the app group's one-shot handoffs and the projection of the saved library.
actor SystemLibrary {
    struct Library: Sendable {
        var bookmarks: [Bookmark] = []
        var reading: [Bookmark] = []
        var favorites: [QuickLink] = []
    }

    /// Whether the widget and Spotlight copies caught up with the library, or with the lock that hides it. They stay
    /// `exporting` or `withdrawing` until both succeed. Storage refuses the widget's while the device is locked.
    enum Copies: Sendable { case exporting, exported, withdrawing, withdrawn }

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
    /// and reading changes the widget made from a stale list are discarded. It outlives an unlock
    /// until every change from after it has been deleted.
    private lazy var withdrawnSince: Date? = try? JSONDecoder().decode(Date.self, from: Data(contentsOf: marker))
    private var confirmed = false
    /// False while the cutoff exists only in memory. A withdrawal is unconfirmed until it is saved.
    private var markerSaved = true
    private var revision = 0
    /// When the unlock ended the stale window, while its cleanup is still unfinished. Changes after it are the user's.
    private var staleUntil: Date?
    /// Whether the latest request withdrew the copies. Until the first one after launch, the saved cutoff decides.
    private var hidden: Bool?

    var copies: Copies {
        guard hidden ?? (withdrawnSince != nil) else { return confirmed ? .exported : .exporting }
        return confirmed ? .withdrawn : .withdrawing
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

    /// A change made after the lock came from a widget still showing the withdrawn list.
    func readingChanges() -> [(URL, BrowserEntry.ReadingChange)] {
        if hidden == false { finishUnlock() }
        let changes = (try? BrowserEntry.ReadingChange.pending(in: incoming())) ?? []
        guard withdrawnSince != nil else { return changes }
        remove(changes.filter { stale($0.1) }.map(\.0))
        return changes.filter { !stale($0.1) }
    }

    private func stale(_ change: BrowserEntry.ReadingChange) -> Bool {
        guard let withdrawnSince else { return false }
        return change.date >= withdrawnSince && change.date < staleUntil ?? .distantFuture
    }

    /// Clear the cutoff once every stale change is gone. Until then it keeps filtering them.
    private func finishUnlock() {
        guard let start = withdrawnSince else { return }
        if staleUntil == nil { rebuildSpotlight = true }
        let end = staleUntil ?? .now
        staleUntil = end
        guard let directory = try? incoming(),
              BrowserEntry.ReadingChange.discardStale(in: directory, since: start, before: end) else { return }
        withdrawnSince = nil
        staleUntil = nil
        markerSaved = true
        try? FileManager.default.removeItem(at: marker)
    }

    /// A widget drawn while the device was locked could not read its list, and keeps saying so after the unlock.
    func redrawWidget() { reload() }

    func remove(_ files: [URL]) {
        for file in files { try? FileManager.default.removeItem(at: file) }
    }

    nonisolated static func writeWidget(_ data: Data, to file: URL) throws {
        try data.write(to: file, options: [.atomic, .completeFileProtection])
    }

    nonisolated static func publishWidget(in directory: URL, bookmarks: [Bookmark], reading: [Bookmark],
                                         favorites: [QuickLink],
                                         appearance: BrowserEntry.WidgetSnapshot.Appearance? = nil,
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
        // Until the app knows its theme, the widget keeps the one it has.
        let appearance = appearance ?? (try? BrowserEntry.widgetSnapshot(in: directory))?.appearance
        return try save(.init(pages: pages, appearance: appearance), in: directory, write: write)
    }

    /// False when the widget already has this snapshot.
    nonisolated private static func save(_ snapshot: BrowserEntry.WidgetSnapshot, in directory: URL,
                                         write: (Data, URL) throws -> Void) throws -> Bool {
        let file = BrowserEntry.widgetFile(in: directory)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(snapshot)
        guard (try? Data(contentsOf: file)) != data else { return false }
        try write(data, file)
        return true
    }

    private var appearance: BrowserEntry.WidgetSnapshot.Appearance?

    /// Repaint the widget without touching its pages or Spotlight. Storage can refuse while the device is locked, so
    /// activation asks again, and the next library export carries the theme as well.
    func paintWidget(_ appearance: BrowserEntry.WidgetSnapshot.Appearance) {
        self.appearance = appearance
        guard let directory = try? incoming(), var snapshot = try? BrowserEntry.widgetSnapshot(in: directory) else { return }
        snapshot.appearance = appearance
        if (try? Self.save(snapshot, in: directory, write: writeWidget)) == true { reload() }
    }

    private var latest = Library()
    private var pending = false
    private var draining: Task<Void, Never>?

    #if DEBUG && targetEnvironment(simulator)
    /// A newer indexing task can replace its predecessor while this actor still writes its copies.
    func finishPublishing() async { await draining?.value }
    #endif

    /// Project the library, or withdraw it with `nil`. Requests carry the main actor's revision,
    /// so one issued before a lock change can never undo it, and every caller waits for its own.
    @discardableResult
    func publish(_ library: Library?, revision: Int) async -> Copies {
        guard revision > self.revision else { return copies }
        self.revision = revision
        hidden = library == nil
        if library == nil {
            staleUntil = nil
            if withdrawnSince == nil {
                withdrawnSince = .now
                markerSaved = false
            }
            if !markerSaved, let withdrawnSince { saveMarker(withdrawnSince) }
        } else {
            // An authorized unlock: widget changes made while locked never reach the reading list.
            finishUnlock()
        }
        confirmed = false
        latest = library ?? Library()
        await flush()
        return copies
    }

    private func flush() async {
        pending = true
        if draining == nil {
            draining = Task { await drain() }
        }
        await draining?.value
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
        while pending {
            pending = false
            let library = latest
            var saved = true
            do {
                if try Self.publishWidget(in: incoming(), bookmarks: library.bookmarks, reading: library.reading,
                                          favorites: library.favorites, appearance: appearance, write: writeWidget) {
                    reload()
                }
            } catch {
                // Protected data can be unavailable until the next unlock.
                saved = false
            }
            do {
                try await updateSpotlight(library, withdrawing: hidden == true)
                spotlightCurrent = true
            } catch {
                // The next library change, activation or launch reconciles the entire domain.
                spotlightCurrent = false
                rebuildSpotlight = true
                saved = false
            }
            if !pending { confirmed = saved && (hidden != true || markerSaved) }
        }
    }

    // Core Spotlight holds a weak delegate. Funnel both callbacks through the same revision-ordered drain.
    private final class IndexRecovery: NSObject, CSSearchableIndexDelegate, Sendable {
        let recover: @Sendable ([String]?) async -> Bool

        init(recover: @escaping @Sendable ([String]?) async -> Bool) { self.recover = recover }

        func searchableIndex(_ index: CSSearchableIndex,
                             reindexAllSearchableItemsWithAcknowledgementHandler acknowledge: @escaping () -> Void) {
            request(nil, acknowledge)
        }

        func searchableIndex(_ index: CSSearchableIndex, reindexSearchableItemsWithIdentifiers identifiers: [String],
                             acknowledgementHandler acknowledge: @escaping () -> Void) {
            request(identifiers, acknowledge)
        }

        private func request(_ identifiers: [String]?, _ acknowledge: @escaping () -> Void) {
            // Core Spotlight transfers this one-shot Objective-C block to the delegate.
            nonisolated(unsafe) let completion = acknowledge
            Task {
                if await recover(identifiers) { completion() }
            }
        }
    }

    private var recovery: IndexRecovery?
    private var rebuildSpotlight = false
    private var requestedIDs: Set<String> = []
    private var spotlightCurrent = false

    private func reindex(_ identifiers: [String]?) async -> Bool {
        if let identifiers {
            requestedIDs.formUnion(identifiers.filter { $0.hasPrefix("bookmark/") || $0.hasPrefix("reading/") })
        } else {
            rebuildSpotlight = true
        }
        confirmed = false
        await flush()
        return spotlightCurrent
    }

    /// Spotlight's default index has no client state. Keep only the fields needed to compare projections.
    private struct SpotlightRecord: Codable {
        let version: String
        var fingerprints: [String: Data] = [:]
    }

    private var record: URL { marker.deletingLastPathComponent().appending(path: "SavedPages.json") }

    private func discardRecord() throws {
        do { try FileManager.default.removeItem(at: record) }
        catch CocoaError.fileNoSuchFile {}
        catch {
            // A read-only directory can still contain a writable file. Invalidate it in place
            // across relaunch, but leave withdrawal unconfirmed until removal succeeds.
            try? Data().write(to: record)
            throw error
        }
    }

    private func updateSpotlight(_ library: Library, withdrawing: Bool) async throws {
        let domain = "SavedPages"
        let requested = requestedIDs
        requestedIDs.removeAll()
        let rebuild = rebuildSpotlight
        rebuildSpotlight = false
        if withdrawing {
            // A storage refusal must never prevent an attempt to hide the pages.
            let removal = Result { try discardRecord() }
            if let index = searchIndex() {
                try await index.deleteSearchableItems(withDomainIdentifiers: [domain])
            } else if recovery != nil {
                throw CocoaError(.featureUnsupported)
            }
            try removal.get()
            return
        }

        var next = SpotlightRecord(version: await BrowserStore.version)
        let previous = try? JSONDecoder().decode(SpotlightRecord.self, from: Data(contentsOf: record))
        let known = !rebuild && previous?.version == next.version ? previous?.fingerprints : nil
        var items: [CSSearchableItem] = []
        for (kind, pages) in [("bookmark", library.bookmarks), ("reading", library.reading)] {
            for page in pages where BrowserEntry.web(page.url) {
                let id = "\(kind)/\(page.id)"
                let host = page.url.host
                let digest = Data(SHA256.hash(data: Data((page.title + "\0" + (host ?? "")).utf8)))
                next.fingerprints[id] = digest
                guard known?[id] != digest || requested.contains(id) else { continue }

                let attributes = CSSearchableItemAttributeSet(contentType: .url)
                attributes.title = page.title
                attributes.contentDescription = host
                let item = CSSearchableItem(uniqueIdentifier: id, domainIdentifier: domain, attributeSet: attributes)
                item.expirationDate = .distantFuture
                items.append(item)
            }
        }

        var removed = Set(known?.keys.filter { next.fingerprints[$0] == nil } ?? [])
        if known != nil { removed.formUnion(requested.filter { next.fingerprints[$0] == nil }) }
        let changed = known == nil || !items.isEmpty || !removed.isEmpty
        guard changed || recovery == nil else { return }
        guard let index = searchIndex() else {
            // Devices without indexing never had a copy. An unavailable existing index needs a retry.
            if recovery != nil || previous != nil { throw CocoaError(.featureUnsupported) }
            return
        }
        if recovery == nil {
            let delegate = IndexRecovery { [weak self] in await self?.reindex($0) ?? false }
            recovery = delegate
            index.observeRecovery(delegate)
        }
        guard changed else { return }

        // Invalidate before the first mutation so even an interrupted update forces a full retry.
        try discardRecord()
        if known == nil { try await index.deleteSearchableItems(withDomainIdentifiers: [domain]) }
        if !items.isEmpty { try await index.indexSearchableItems(items) }
        if !removed.isEmpty { try await index.deleteSearchableItems(withIdentifiers: Array(removed)) }

        var file = record
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(next).write(to: file, options: [.atomic, .completeFileProtection])
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        do { try file.setResourceValues(values) }
        catch {
            try discardRecord()
            throw error
        }
    }
}
