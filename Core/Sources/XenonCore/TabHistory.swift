import Foundation

/// A tab's Back and Forward list as WebKit hands it over. Only WebKit can read `state`, so Xenon keeps all of it or none.
public struct TabHistory: Codable, Equatable, Sendable {
    /// A longer state is not kept for a closed tab or for the next launch.
    public static let maxSize = 1_000_000

    /// How long Xenon keeps a list, from the shortest.
    public enum Keep: Int, Comparable, Sendable {
        /// A list with a sent form. In another web view, Back to that form's answer sends the form again.
        case whileOpen
        /// Kept for a closed tab too, but never written.
        case untilQuit
        case forNextLaunch

        public static func < (one: Keep, other: Keep) -> Bool { one.rawValue < other.rawValue }
    }

    public let state: Data
    /// Every address in the list, the page on screen first.
    public let pages: [URL]
    /// How far down the page on screen was scrolled. WebKit writes that only once the page is left.
    public let top: Double
    public var keep: Keep

    private enum CodingKeys: CodingKey { case state, pages, top }

    public init(state: Data, pages: [URL], top: Double = 0, keep: Keep = .forNextLaunch) {
        self.state = state
        self.pages = pages
        self.top = top
        self.keep = keep
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(state: try values.decode(Data.self, forKey: .state), pages: try values.decode([URL].self, forKey: .pages),
                  top: try values.decode(Double.self, forKey: .top))
    }

    /// Whether any entry carries a sign-in reply or a Kagi token. An address also hides inside the state, as a page's
    /// referrer or a frame's own address. WebKit writes it with one or two bytes for each character, and without the
    /// empty bytes both read the same.
    var carriesSignIn: Bool {
        if pages.contains(where: { PrivacySettings.hasAuthorizationResult($0) || Kagi.withoutToken($0) != $0 }) { return true }
        let text = Data(state.filter { $0 != 0 })
        let hasKagi = text.range(of: Data("kagi.com".utf8)) != nil
        var rest = text[...]
        while let mark = rest.firstIndex(where: { $0 == UInt8(ascii: "?") || $0 == UInt8(ascii: "&") || $0 == UInt8(ascii: "#") }) {
            rest = rest[(mark + 1)...]
            // Room for the longest of these names with every character percent-encoded.
            let field = rest.prefix(37)
            guard let end = field.firstIndex(of: UInt8(ascii: "=")) else { continue }
            let written = String(decoding: field[..<end], as: UTF8.self)
            let name = written.removingPercentEncoding ?? written
            if PrivacySettings.isAuthorizationParameter(name, includingState: false) { return true }
            if hasKagi, name.lowercased() == "token" { return true }
        }
        return false
    }
}

/// The saved Back and Forward lists, one file for each tab. Its work reads and writes files, so it never runs on the
/// main actor. `BrowserSnapshots.editTabHistories` keeps saves and removals in order.
public struct TabHistoryFiles: Sendable {
    /// Lists are kept for the tabs used most recently.
    static let limit = 50

    public let directory: URL

    public init(supportDirectory: URL) {
        directory = supportDirectory.appending(path: "Tabs", directoryHint: .isDirectory)
    }

    func file(for tab: UUID) -> URL { directory.appending(path: tab.uuidString + ".plist") }

    private var files: [URL] {
        (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
    }

    /// A list that must not be kept leaves no file, not even an earlier one.
    public func save(_ history: TabHistory, for tab: UUID) {
        guard history.keep == .forNextLaunch, history.state.count <= TabHistory.maxSize, !history.carriesSignIn,
              let data = try? PropertyListEncoder.binary.encode(history),
              (try? data.writeOutsideBackups(to: file(for: tab))) != nil else { return remove([tab]) }
        let files = files
        guard files.count > Self.limit else { return }
        // A tab's file is written again each time it is used.
        let written = files.map { file in
            (file, (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast)
        }
        for (file, _) in written.sorted(by: { $0.1 < $1.1 }).prefix(files.count - Self.limit) {
            try? FileManager.default.removeItem(at: file)
        }
    }

    public func load(_ tab: UUID) -> TabHistory? { read(file(for: tab)) }

    private func read(_ file: URL) -> TabHistory? {
        (try? Data(contentsOf: file)).flatMap { try? PropertyListDecoder().decode(TabHistory.self, from: $0) }
    }

    public func remove(_ tabs: some Sequence<UUID>) {
        for tab in tabs { try? FileManager.default.removeItem(at: file(for: tab)) }
    }

    /// Removes the lists whose pages match, and those that no longer say which pages they hold. No rule removes them all.
    public func remove(where matches: (([URL]) -> Bool)?) {
        guard let matches else {
            try? FileManager.default.removeItem(at: directory)
            return
        }
        for file in files where read(file).map({ matches($0.pages) }) != false {
            try? FileManager.default.removeItem(at: file)
        }
    }
}

private extension PropertyListEncoder {
    static var binary: PropertyListEncoder {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return encoder
    }
}

extension Data {
    /// Replaces a file that backups leave out and that opens after the first unlock.
    func writeOutsideBackups(to file: URL) throws {
        var directory = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
        try write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
