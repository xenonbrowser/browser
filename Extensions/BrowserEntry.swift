import Foundation

/// Only the receiving app can redeem a link. A URL handler sees a random receipt, never the address.
enum BrowserEntry {
    static var scheme: String { Bundle.main.infoDictionary?["XenonScheme"] as? String ?? "xenon" }
    static var group: String { "group.dev.kil." + scheme }
    static func link(_ path: String) -> URL { URL(string: "\(scheme)://\(path)")! }

    /// The extensions build without XenonCore, so this repeats `URL.isWebAddress` and refuses a sign-in in the address.
    static func web(_ url: URL) -> Bool {
        ["http", "https"].contains(url.scheme?.lowercased() ?? "") &&
            url.host?.isEmpty == false && url.user == nil && url.password == nil
    }

    private static let linkDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    /// The first web link in shared text.
    static func web(in text: String) -> URL? {
        return linkDetector?.matches(in: text, range: NSRange(text.startIndex..., in: text))
            .lazy.compactMap(\.url).first(where: web)
    }

    /// Every address of Xenon's own scheme. Anything else about the link, such as a sign-in or a query, refuses it.
    enum Route: Equatable, Sendable {
        case new, `private`, search
        case bookmarks, favorites, readingList, downloads
        case favorite(UUID), bookmark(UUID), reading(UUID)
        case open(UUID)
        case report, reportItem(UUID), reportDetails(UUID)

        init?(url: URL) {
            guard url.scheme == BrowserEntry.scheme, url.user == nil, url.password == nil,
                  url.port == nil, url.query == nil, url.fragment == nil, let host = url.host else { return nil }
            let id = UUID(uuidString: url.lastPathComponent)
            let path = (host + url.path).dropLast(id == nil ? 0 : url.lastPathComponent.count + 1)
            switch (path, id) {
            case ("new", nil): self = .new
            case ("private", nil): self = .private
            case ("search", nil): self = .search
            case ("bookmarks", nil): self = .bookmarks
            case ("favorites", nil): self = .favorites
            case ("reading-list", nil): self = .readingList
            case ("downloads", nil): self = .downloads
            case ("favorite", let id?): self = .favorite(id)
            case ("bookmark", let id?): self = .bookmark(id)
            case ("reading", let id?): self = .reading(id)
            case ("open", let id?): self = .open(id)
            case ("report", nil): self = .report
            case ("report", let id?): self = .reportItem(id)
            case ("report/details", let id?): self = .reportDetails(id)
            default: return nil
            }
        }
    }

    enum Collection: String, CaseIterable, Sendable {
        case favorite, bookmark, reading

        var library: String {
            switch self {
            case .favorite: "favorites"
            case .bookmark: "bookmarks"
            case .reading: "reading-list"
            }
        }
    }

    /// The widget can display deliberately saved titles and reopen their IDs. It never needs
    /// raw addresses, a copy of history, or access to the browser's profile.
    struct Page: Codable, Identifiable, Sendable {
        let id: UUID
        let title: String
        var read: Bool?
    }

    struct ReadingChange: Codable, Sendable {
        let id: UUID
        let read: Bool
        var date = Date.now

        func save(in directory: URL) throws {
            let file = directory.appending(path: UUID().uuidString + ".reading-state")
            try JSONEncoder().encode(self).write(to: file, options: [.atomic, .completeFileProtection])
        }

        private static func files(in directory: URL) throws -> [URL] {
            try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [])
                .filter { $0.pathExtension == "reading-state" }
        }

        /// Throws when the file cannot be read. Nil when it does not decode, so it is never applied.
        private static func decode(_ file: URL) throws -> Self? {
            let data = try Data(contentsOf: file)
            return try? JSONDecoder().decode(Self.self, from: data)
        }

        static func pending(in directory: URL) throws -> [(URL, Self)] {
            try files(in: directory).compactMap { file -> (URL, Self)? in
                guard let change = try? decode(file) else { return nil }
                return (file, change)
            }.sorted { $0.1.date < $1.1.date }
        }

        /// Deletes the changes made from `start` until `end`. False when one could not be read or deleted.
        static func discardStale(in directory: URL, since start: Date, before end: Date) -> Bool {
            guard let files = try? files(in: directory) else { return false }
            var discarded = true
            for file in files {
                do {
                    guard let change = try decode(file), change.date >= start, change.date < end else { continue }
                    try FileManager.default.removeItem(at: file)
                } catch { discarded = false }
            }
            return discarded
        }
    }

    static func widgetFile(in directory: URL) -> URL {
        directory.deletingLastPathComponent().appending(path: "WidgetPages.json")
    }

    /// What the app shares with the widget: saved titles and the regular theme. It never holds the private theme or a purchase.
    struct WidgetSnapshot: Codable, Sendable {
        struct Appearance: Codable, Equatable, Sendable {
            var theme: String
            /// Whether the winter theme takes over during Christmas week. The widget follows the calendar by itself.
            var christmas: Bool
        }

        var pages: [String: [Page]]
        var appearance: Appearance?

        init(pages: [String: [Page]], appearance: Appearance?) {
            self.pages = pages
            self.appearance = appearance
        }

        /// Files from before themes hold only the lists. An appearance this version cannot read costs no pages.
        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            pages = try values.decodeIfPresent([String: [Page]].self, forKey: .pages) ?? [String: [Page]](from: decoder)
            appearance = try? values.decodeIfPresent(Appearance.self, forKey: .appearance)
        }
    }

    static func widgetSnapshot(in directory: URL) throws -> WidgetSnapshot {
        try JSONDecoder().decode(WidgetSnapshot.self, from: Data(contentsOf: widgetFile(in: directory)))
    }

    /// The snapshot's pages, with the reading changes the app has yet to apply.
    static func widgetPages(in directory: URL) throws -> [String: [Page]] {
        var library = try widgetSnapshot(in: directory).pages
        guard let pages = library["reading"] else { return library }
        let changes = Dictionary(try ReadingChange.pending(in: directory).map { ($0.1.id, $0.1.read) },
                                 uniquingKeysWith: { _, latest in latest })
        library["reading"] = pages.map { page in
            var result = page
            result.read = changes[page.id] ?? page.read
            return result
        }
        return library
    }

    enum Action: String, Codable, Sendable { case open, bookmark, reading }
    struct Receipt: Codable, Sendable {
        let action: Action
        let page: URL
        var date = Date.now
    }

    static func directory() throws -> URL {
        guard let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)
        else { throw CocoaError(.fileNoSuchFile) }
        let folder = container.appending(path: "Incoming", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    static func submit(_ page: URL, action: Action, in directory: URL) throws -> URL {
        guard web(page) else { throw URLError(.badURL) }
        let file = directory.appending(path: UUID().uuidString).appendingPathExtension(action.rawValue)
        let data = try JSONEncoder().encode(Receipt(action: action, page: page))
        try data.write(to: file, options: [.atomic, .completeFileProtection])
        return file
    }

    static func read(_ file: URL) throws -> Receipt {
        let item = try JSONDecoder().decode(Receipt.self, from: Data(contentsOf: file))
        guard item.action.rawValue == file.pathExtension, web(item.page) else { throw URLError(.badURL) }
        return item
    }
}
