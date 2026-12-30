import Foundation

public struct Bookmark: Codable, Hashable, Identifiable, Sendable {
    public let id: UUID
    public var title: String
    public var url: URL
    public let createdAt: Date
    public var readAt: Date?
    public var offlineCopy: UUID?

    /// Sibling folders may have identical names in a Netscape file.
    public struct Folder: Codable, Hashable, Sendable {
        public let name: String
        public let occurrence: Int
        public init(_ name: String, occurrence: Int = 1) {
            self.name = name
            self.occurrence = occurrence
        }
        public var label: String { occurrence == 1 ? name : "\(name) (\(occurrence))" }
    }

    public typealias Path = [Folder]
    private var folder: Path?
    public var path: Path {
        get { folder ?? [] }
        set { folder = newValue.isEmpty ? nil : newValue }
    }

    public init(
        id: UUID = UUID(),
        title: String,
        url: URL,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.url = url
        self.createdAt = createdAt
    }
}

/// A favorite: a page under a name, shown on the start page with its site's icon or one chosen for it.
public struct QuickLink: Codable, Hashable, Identifiable, Sendable {
    public let id: UUID
    public var title: String
    public var address: String
    /// What stands in for the site's own icon; the site's own while there is none.
    public var icon: Icon?

    public enum Icon: Codable, Hashable, Sendable {
        /// An emoji or a letter or two on one of the favorite colours, named by its place among them.
        case mark(String, colour: Int)
        /// A picture, cut down to the size of a tile.
        case picture(Data)
    }

    public init(id: UUID = UUID(), title: String, address: String, icon: Icon? = nil) {
        self.id = id
        self.title = title
        self.address = address
        self.icon = icon
    }
}

public struct HistoryEntry: Codable, Hashable, Identifiable, Sendable {
    public let id: UUID
    public var title: String
    public var url: URL { didSet { historyKey = Self.key(url) } }
    public private(set) var historyKey: String
    public var lastVisitedAt: Date
    public var visitCount: Int
    // Legacy counts belong to the last known day. Keep one timestamp and count per older day.
    private var previousDays: [Date: Int]?

    // Fragments identify a position within the same page. Never trust a persisted derived key.
    public static func key(_ url: URL) -> String {
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.fragment = nil
        return components?.string ?? url.absoluteString
    }

    private enum CodingKeys: CodingKey {
        case id, title, url, lastVisitedAt, visitCount, previousDays
    }

    public init(from decoder: any Decoder) throws {
        let data = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(id: data.decode(UUID.self, forKey: .id), title: data.decode(String.self, forKey: .title),
                      url: data.decode(URL.self, forKey: .url), lastVisitedAt: data.decode(Date.self, forKey: .lastVisitedAt),
                      visitCount: data.decode(Int.self, forKey: .visitCount))
        previousDays = try data.decodeIfPresent([Date: Int].self, forKey: .previousDays)
    }

    public var days: [Date: Int] {
        var visits = previousDays ?? [:]
        // A clock change can put the current timestamp back in the saved buckets.
        visits.removeValue(forKey: lastVisitedAt)
        visits[lastVisitedAt] = max(1, visitCount - visits.values.reduce(0, +))
        return visits
    }

    public func excluding(_ range: Range<Date>) -> HistoryEntry? {
        var remaining = days.filter { !range.contains($0.key) }
        guard let latest = remaining.keys.max() else { return nil }
        var entry = self
        entry.visitCount = remaining.values.reduce(0, +)
        entry.lastVisitedAt = latest
        remaining.removeValue(forKey: latest)
        entry.previousDays = remaining.isEmpty ? nil : remaining
        return entry
    }

    public init(
        id: UUID = UUID(),
        title: String,
        url: URL,
        lastVisitedAt: Date = Date(),
        visitCount: Int = 1
    ) {
        self.id = id
        self.title = title
        self.url = url
        historyKey = Self.key(url)
        self.lastVisitedAt = lastVisitedAt
        self.visitCount = max(1, visitCount)
    }

    /// What is left once the latest visit is taken back. Nil when it was the only one.
    fileprivate func withoutLatestVisit() -> HistoryEntry? {
        guard days[lastVisitedAt] != 1 else { return excluding(lastVisitedAt..<lastVisitedAt.addingTimeInterval(1)) }
        // ponytail: earlier visits that day share one time, so the entry keeps the time of the one taken back.
        var entry = self
        entry.visitCount -= 1
        return entry
    }

    /// How much the page counts when suggestions are ranked: its visits, worth less the longer ago the last
    /// one was. A visit a week old counts half.
    public func weight(at now: Date = Date()) -> Double {
        Double(visitCount) / (1 + max(0, now.timeIntervalSince(lastVisitedAt)) / 604_800)
    }

    /// Visits made while the library was loading must retain the earlier daily counts.
    public mutating func includeVisits(from newer: HistoryEntry) {
        var combined = days
        for (date, count) in newer.days { combined[date, default: 0] += count }
        title = newer.title
        lastVisitedAt = max(lastVisitedAt, newer.lastVisitedAt)
        visitCount += newer.visitCount
        combined.removeValue(forKey: lastVisitedAt)
        previousDays = combined.isEmpty ? nil : combined
    }

    public mutating func recordVisit(at date: Date = Date(), title: String? = nil) {
        if !Calendar.current.isDate(date, inSameDayAs: lastVisitedAt) {
            previousDays = days
        }
        visitCount += 1
        lastVisitedAt = date
        if let title, !title.isEmpty {
            self.title = title
        }
    }
}

/// Recency links keep promotion and eviction independent of the number of visits.
/// Only readers and the debounced writer need an ordered array.
public struct HistoryIndex: Sendable, Encodable {
    private struct Link: Sendable {
        var entry: HistoryEntry
        var newer: UUID?
        var older: UUID?
    }

    private static let limit = 1_000
    private var byPage: [String: UUID] = [:]
    private var links: [UUID: Link] = [:]
    private var newest: UUID?
    private var oldest: UUID?

    public init(_ entries: [HistoryEntry] = []) {
        for entry in entries.prefix(Self.limit).reversed() {
            prepend(entry)
        }
    }

    public var entries: [HistoryEntry] {
        var result: [HistoryEntry] = []
        result.reserveCapacity(links.count)
        var next = newest
        while let id = next, let link = links[id] {
            result.append(link.entry)
            next = link.older
        }
        return result
    }

    public func encode(to encoder: any Encoder) throws {
        try entries.encode(to: encoder)
    }

    public mutating func record(_ visit: HistoryEntry) {
        if let id = byPage[visit.historyKey], var entry = unlink(id) {
            // A page still without a title is named after its host, which is worse than the name it had.
            entry.recordVisit(at: visit.lastVisitedAt, title: visit.title == visit.url.host ? nil : visit.title)
            prepend(entry, id: id)
        } else {
            prepend(visit)
            if links.count > Self.limit, let oldest { _ = unlink(oldest) }
        }
    }

    public func title(of page: URL) -> String? {
        byPage[HistoryEntry.key(page)].flatMap { links[$0]?.entry.title }
    }

    /// Renames a page without another visit or a new place in the list.
    public mutating func retitle(_ page: URL, _ title: String) {
        guard let id = byPage[HistoryEntry.key(page)] else { return }
        links[id]?.entry.title = title
    }

    /// Takes back the latest visit to a page. Earlier ones go back to their place in the list. False when history has
    /// been cleared of every visit since `date`.
    public mutating func withdrawVisit(to page: URL, since date: Date) -> Bool {
        guard let id = byPage[HistoryEntry.key(page)], let latest = links[id]?.entry.lastVisitedAt, latest >= date,
              let entry = unlink(id) else { return false }
        if let earlier = entry.withoutLatestVisit() {
            self = HistoryIndex((entries + [earlier]).sorted { $0.lastVisitedAt > $1.lastVisitedAt })
        }
        return true
    }

    private mutating func prepend(_ entry: HistoryEntry, id existing: UUID? = nil) {
        // Legacy lists can repeat an ID. Keep both rows and match the first as before.
        let id = existing ?? (links[entry.id] == nil ? entry.id : UUID())
        if let newest { links[newest]?.newer = id } else { oldest = id }
        links[id] = Link(entry: entry, newer: nil, older: newest)
        byPage[entry.historyKey] = id
        newest = id
    }

    private mutating func unlink(_ id: UUID) -> HistoryEntry? {
        guard let link = links.removeValue(forKey: id) else { return nil }
        if let newer = link.newer { links[newer]?.older = link.older } else { newest = link.older }
        if let older = link.older { links[older]?.newer = link.newer } else { oldest = link.newer }
        if byPage[link.entry.historyKey] == id { byPage[link.entry.historyKey] = nil }
        return link.entry
    }
}

/// Bookmarks as the HTML file every browser imports and exports.
public enum BookmarkFile {
    public static func importMessage(added: Int, total: Int) -> String {
        let summary = message("Added \(added) of ^[\(total) bookmarks](inflect: true).")
        let skipped = total - added
        guard skipped > 0 else { return summary }
        return summary + " " + message("^[\(skipped) were](inflect: true) already saved.")
    }

    public static func exportMessage(count: Int) -> String {
        message("Exported ^[\(count) bookmarks](inflect: true).")
    }

    private static func message(_ value: String.LocalizationValue) -> String {
        String(AttributedString(localized: value, locale: Locale(identifier: "en")).characters)
    }

    /// Merge immutable snapshots off the caller's actor. Preserve the first exact URL, including
    /// fragments, and every distinct path (including empty folders).
    public static func merging(_ imported: [Bookmark], folders importedFolders: [Bookmark.Path],
                               into existing: [Bookmark], folders: [Bookmark.Path]) async
        -> (pages: [Bookmark], folders: [Bookmark.Path]) {
        var paths = Set(folders)
        var additions = importedFolders.filter { paths.insert($0).inserted }
        var known = Set(existing.map { $0.url.absoluteString })
        let new = imported.filter { known.insert($0.url.absoluteString).inserted }
        for page in new {
            for length in page.path.indices {
                let path = Array(page.path.prefix(length + 1))
                if paths.insert(path).inserted { additions.append(path) }
            }
        }
        return (existing + new, folders + additions)
    }

    public static func load(_ file: URL) async throws -> (pages: [Bookmark], folders: [Bookmark.Path]) {
        let scoped = file.startAccessingSecurityScopedResource()
        defer { if scoped { file.stopAccessingSecurityScopedResource() } }
        let html = try String(contentsOf: file, encoding: .utf8)
        try Task.checkCancellation()
        return read(html)
    }

    public static func export(_ pages: [Bookmark], folders: [Bookmark.Path]) async -> Data {
        Data(html(for: pages, folders: folders).utf8)
    }

    public static func html(for bookmarks: [Bookmark], folders: [Bookmark.Path] = []) -> String {
        var rows = ["<!DOCTYPE NETSCAPE-Bookmark-file-1>",
                    "<META HTTP-EQUIV=\"Content-Type\" CONTENT=\"text/html; charset=UTF-8\">",
                    "<TITLE>Bookmarks</TITLE>", "<H1>Bookmarks</H1>"]
        // The first page under a folder determines where it stands among its siblings.
        // Group subsequent pages there even when edits have moved them apart.
        var children: [Bookmark.Path: [Bookmark.Path]] = [:]
        var known = Set<Bookmark.Path>()
        func include(_ path: Bookmark.Path) {
            var parent = Bookmark.Path()
            for part in path {
                let child = parent + [part]
                if known.insert(child).inserted { children[parent, default: []].append(child) }
                parent = child
            }
        }
        var first: [Bookmark.Path: Int] = [:]
        for (index, page) in bookmarks.enumerated() {
            include(page.path)
            var path = page.path
            while !path.isEmpty, first[path] == nil {
                first[path] = index
                path.removeLast()
            }
        }
        folders.forEach(include)
        let pages = Dictionary(grouping: bookmarks.enumerated(), by: { $0.element.path })
        func write(_ path: Bookmark.Path) {
            rows.append("<DL><p>")
            var pending = children[path, default: []][...]
            func writeFolders(before index: Int) {
                while let child = pending.first, (first[child] ?? Int.max) <= index {
                    pending.removeFirst()
                    if let folder = child.last { rows.append("<DT><H3>\(escape(folder.name))</H3>") }
                    write(child)
                }
            }
            for (index, page) in pages[path, default: []] {
                writeFolders(before: index)
                rows.append("<DT><A HREF=\"\(escape(page.url.absoluteString))\">\(escape(page.title))</A>")
            }
            writeFolders(before: .max)
            rows.append("</DL><p>")
        }
        write([])
        return rows.joined(separator: "\n") + "\n"
    }

    public static func read(_ html: String) -> (pages: [Bookmark], folders: [Bookmark.Path]) {
        let token = /(?i)<H3\b[^>]*>(.*?)<\/H3>|<DL\b[^>]*>|<\/DL\s*>|<A\s[^>]*?\bHREF\s*=\s*("[^"]*"|'[^']*')[^>]*>(.*?)<\/A>/.dotMatchesNewlines()
        var folders: [Bookmark.Path] = []
        var pages: [Bookmark] = []
        var counts: [Bookmark.Path: Int] = [:]
        var stack = [Bookmark.Path()]
        var pending: String?
        for match in html.matches(of: token) {
            let path = stack.last ?? []
            if let name = match.1 {
                pending = unescape(String(name)).trimmingCharacters(in: .whitespacesAndNewlines)
            } else if let quoted = match.2, let text = match.3 {
                let href = quoted.dropFirst().dropLast()
                guard let url = URL(string: unescape(String(href))), url.isWebAddress else { continue }
                let title = unescape(String(text)).trimmingCharacters(in: .whitespacesAndNewlines)
                var page = Bookmark(title: title.isEmpty ? url.host ?? url.absoluteString : title, url: url)
                page.path = path
                pages.append(page)
            } else if match.0.hasPrefix("</") {
                if stack.count > 1 { stack.removeLast() }
                pending = nil
            } else {
                var child = path
                if let name = pending, !name.isEmpty, path.count < 64 {
                    let key = path + [Bookmark.Folder(name)]
                    counts[key, default: 0] += 1
                    child.append(Bookmark.Folder(name, occurrence: counts[key, default: 1]))
                    folders.append(child)
                }
                stack.append(child)
                pending = nil
            }
        }
        return (pages, folders)
    }

    private static let entities: [Unicode.Scalar: String] = ["&": "&amp;", "<": "&lt;", ">": "&gt;", "\"": "&quot;"]

    private static func escape(_ text: String) -> String {
        var result = ""
        result.reserveCapacity(text.utf8.count)
        for scalar in text.unicodeScalars {
            if let replacement = entities[scalar] { result += replacement }
            else { result.unicodeScalars.append(scalar) }
        }
        return result
    }

    private static func unescape(_ text: String) -> String {
        guard text.contains("&") else { return text }
        // Match the original input only, so &amp;#39; stays literal.
        return text.replacing(/&(?:[a-z]+|#([0-9]+)|#[xX]([0-9a-fA-F]+));/) { match in
            if let digits = match.1 ?? match.2,
               let value = UInt32(digits, radix: match.1 == nil ? 16 : 10),
               let scalar = Unicode.Scalar(value) {
                return String(scalar)
            }
            if match.0 == "&apos;" { return "'" }
            return entities.first { $0.value == match.0 }.map { String($0.key) } ?? String(match.0)
        }
    }
}

/// Only the main actor touches pending values or notifies defaults observers. Workers receive
/// immutable inputs. Defaults discard obsolete encodings. Library files replace each other in order.
@MainActor
public final class BrowserSnapshots {
    private let defaults: UserDefaults
    private var pending: [String: @Sendable () -> Data?] = [:]
    // A reconnect can read the newest immutable inputs while their encoding is in flight.
    private var uncommitted: [String: any Sendable] = [:]
    private var writer: Task<Void, Never>?
    private var picture: Task<Void, Never>?

    public nonisolated let libraryDirectory: URL
    public nonisolated let tabHistories: TabHistoryFiles
    private var libraryWriter: Task<Void, Never>?
    private var legacyKeys: Set<String> = []

    public init(defaults: UserDefaults, supportDirectory: URL = .applicationSupportDirectory) {
        self.defaults = defaults
        libraryDirectory = supportDirectory.appending(path: "Library", directoryHint: .isDirectory)
        tabHistories = TabHistoryFiles(supportDirectory: supportDirectory)
    }

    public nonisolated func libraryFile(_ key: String) -> URL {
        libraryDirectory.appending(path: key + ".json")
    }

    // Serialize migrations, edits and erasure, independently of session and picture I/O.
    private func enqueue(_ work: @escaping @Sendable () async -> Void) {
        libraryWriter = Task.detached(priority: .utility) { [previous = libraryWriter] in
            await previous?.value
            await work()
        }
    }

    private nonisolated func writeLibrary(_ data: Data, key: String, verify: Bool) throws {
        let file = libraryFile(key)
        try data.writeOutsideBackups(to: file)
        if verify, try Data(contentsOf: file) != data { throw CocoaError(.fileWriteUnknown) }
    }

    /// Saves and removals of Back and Forward lists run off the main actor, in the order they were asked for.
    public func editTabHistories(_ edit: @escaping @Sendable (TabHistoryFiles) async -> Void) {
        enqueue { [tabHistories] in await edit(tabHistories) }
    }

    /// Reads a list and removes its file, after every edit asked for before.
    public func takeTabHistory(of tab: UUID) -> Task<TabHistory?, Never> {
        let taken = Task.detached(priority: .utility) { [previous = libraryWriter, tabHistories] in
            await previous?.value
            let history = tabHistories.load(tab)
            tabHistories.remove([tab])
            return history
        }
        enqueue { _ = await taken.value }
        return taken
    }

    public func migrateLibrary(_ values: [String: Data]) async {
        guard !values.isEmpty else { return }
        legacyKeys.formUnion(values.keys)
        for (key, data) in values {
            enqueue { [self] in
                do {
                    try writeLibrary(data, key: key, verify: true)
                    await retireLegacy(key)
                } catch {
                    // The original is still authoritative. Retry on the next load or edit.
                }
            }
        }
        await libraryWriter?.value
    }

    private func retireLegacy(_ key: String) {
        if legacyKeys.remove(key) != nil { defaults.removeObject(forKey: key) }
    }

    public func preserveLibraryCopy(_ data: Data, key: String) {
        enqueue { [self] in
            guard !FileManager.default.fileExists(atPath: libraryFile(key).path) else { return }
            try? writeLibrary(data, key: key, verify: false)
        }
    }

    public func removeLibrary(_ key: String) {
        libraryPending[key] = nil
        legacyKeys.remove(key)
        if defaults.object(forKey: key) != nil { defaults.removeObject(forKey: key) }
        let file = libraryFile(key)
        enqueue { try? FileManager.default.removeItem(at: file) }
    }

    // Take immutable inputs only when the burst ends. Retaining an index on every visit
    // would force the next mutation to copy its dictionaries.
    private var libraryPending: [String: @MainActor () -> any Encodable & Sendable] = [:]
    private var debounce: Task<Void, Never>?

    public func saveLibrary<T: Encodable & Sendable>(key: String, value: @escaping @MainActor () -> T) {
        libraryPending[key] = value
        debounce?.cancel()
        debounce = Task {
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            guard !Task.isCancelled else { return }
            flushLibrary()
        }
    }

    public func flushLibrary() {
        debounce?.cancel()
        debounce = nil
        let pending = libraryPending
        libraryPending.removeAll()
        for (key, current) in pending {
            let value = current()
            let verify = legacyKeys.contains(key)
            enqueue { [self] in
                do {
                    let data = try JSONEncoder().encode(value)
                    try writeLibrary(data, key: key, verify: verify)
                    if verify { await retireLegacy(key) }
                } catch {
                    // Keep the previous atomic file or original defaults on failure.
                }
            }
        }
    }

    public func pendingValue<T>(forKey key: String) -> T? { uncommitted[key] as? T }

    public func save(_ value: some Encodable & Sendable, key: String) {
        uncommitted[key] = value
        pending[key] = { try? JSONEncoder().encode(value) }
        guard writer == nil else { return }
        writer = Task {
            while !pending.isEmpty {
                let batch = pending
                pending.removeAll(keepingCapacity: true)
                let encoded = await Task.detached(priority: .utility) { batch.compactMapValues { $0() } }.value
                for key in batch.keys where pending[key] == nil {
                    uncommitted.removeValue(forKey: key)
                    if let data = encoded[key] { defaults.set(data, forKey: key) }
                }
            }
            writer = nil
        }
    }

    public func remove(_ key: String) {
        // A tombstone supersedes even an encoding already taken by the worker.
        uncommitted.removeValue(forKey: key)
        if writer != nil { pending[key] = { nil } }
        defaults.removeObject(forKey: key)
    }

    /// File replacement and deletion stay ordered, independently of the session writer.
    public func updatePicture(_ action: @escaping @Sendable () async -> Void) {
        picture = Task.detached(priority: .utility) { [previous = picture] in
            await previous?.value
            await action()
        }
    }

    public func finish(includingPictures: Bool = true) async {
        while true {
            flushLibrary()
            let lastLibrary = libraryWriter
            let lastPicture = includingPictures ? picture : nil
            await lastLibrary?.value
            await lastPicture?.value
            await writer?.value
            // Pictures can queue new pictures and metadata during either wait.
            // A drained writer clears itself, while the last picture stays as the chain's tail.
            if writer == nil, libraryPending.isEmpty, libraryWriter == lastLibrary,
               !includingPictures || picture == lastPicture { return }
        }
    }
}

public enum HistoryDateRange {
    /// Both dates are included. The upper bound is the next local midnight, even on a DST change.
    public static func days(from start: Date, through end: Date, calendar: Calendar = .current) -> Range<Date>? {
        let lower = calendar.startOfDay(for: start)
        guard let upper = calendar.dateInterval(of: .day, for: end)?.end, lower < upper else { return nil }
        return lower..<upper
    }

    public static func grouped(_ entries: [HistoryEntry], calendar: Calendar = .current) -> [Date: [HistoryEntry]] {
        let visits = entries.flatMap { visit in
            visit.days.keys.map { date in
                var row = visit
                row.lastVisitedAt = date
                return row
            }
        }
        return Dictionary(grouping: visits) { calendar.startOfDay(for: $0.lastVisitedAt) }
    }
}
