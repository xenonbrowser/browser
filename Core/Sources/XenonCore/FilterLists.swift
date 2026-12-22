import AdblockFFI
import Foundation

/// Turns a filter list in Adblock Plus syntax, such as EasyList, into rule lists WebKit compiles.
public enum FilterListConverter {
    /// WebKit parts with the same set of declaring sources.
    public struct RuleLists: Equatable, Sendable {
        public var owners: [Int]
        public var lists: [String]
        /// Filters WebKit has no rule for: scriptlets, redirects, procedural selectors and the like.
        public var skipped: Int
    }

    /// `text` as rule lists of at most `limit` rules, WebKit refusing a longer one.
    ///
    /// An exception only undoes the blocks of its own list, so every list of blocks ends with all of them.
    public static func ruleLists(from text: String, limit: Int = 50_000) -> RuleLists {
        ruleLists(from: [text], limit: limit).first ?? RuleLists(owners: [0], lists: [], skipped: 0)
    }

    /// A shared filter belongs to all the sources that declare it. Compile it once, and keep that
    /// part attached until its last owner is disabled, even if WebKit cannot compile a replacement.
    public static func ruleLists(from sources: [String], limit: Int = 50_000) -> [RuleLists] {
        var owners: [String: [Int]] = [:]
        var filters: [String] = []
        var exceptions = Array(repeating: [String](), count: sources.count)
        for (index, text) in sources.enumerated() {
            for line in text.split(whereSeparator: \.isNewline) {
                let filter = line.trimmingCharacters(in: .whitespaces)
                if filter.isEmpty || filter.hasPrefix("!") || filter.hasPrefix("[") { continue }
                guard owners[filter]?.last != index else { continue }
                if filter.hasPrefix("@@") {
                    exceptions[index].append(filter)
                } else if owners[filter] == nil {
                    filters.append(filter)
                }
                owners[filter, default: []].append(index)
            }
        }
        let groups = Dictionary(grouping: filters) { owners[$0]! }
        return groups.keys.sorted { $0.lexicographicallyPrecedes($1) }.map { indices in
            // Every part needs its own exceptions. A shared block is exempt only when all owners allow it.
            let allowed = exceptions[indices[0]].filter { filter in
                indices.allSatisfy { owners[filter]!.contains($0) }
            }
            return convert(groups[indices]! + allowed, owners: indices, limit: limit)
        }
    }

    private static func convert(_ filters: [String], owners: [Int], limit: Int) -> RuleLists {
        var input = filters.joined(separator: "\n")
        let result = input.withUTF8 { xenon_convert_filters($0.baseAddress, $0.count) }
        defer { xenon_free_rules(result) }
        guard limit > 0, let blocks = result.blocks, let exceptions = result.exceptions, let hides = result.hides else {
            return RuleLists(owners: owners, lists: [], skipped: filters.count)
        }
        // Keep the compact JSON intact. Newlines inside strings are escaped by serde_json.
        let allowed = String(cString: exceptions).split(separator: "\n")
        var lists: [String] = []
        var skipped = result.skipped
        func append(_ lines: UnsafePointer<CChar>, endingWith suffix: [Substring] = []) {
            let rules = String(cString: lines).split(separator: "\n")
            let room = limit - suffix.count
            // Never apply a block without all its exceptions or exceed WebKit's limit.
            guard room > 0 else {
                skipped += rules.count + suffix.count
                return
            }
            for start in stride(from: 0, to: rules.count, by: room) {
                let chunk = rules[start...].prefix(room) + suffix
                lists.append("[" + chunk.joined(separator: ",") + "]")
            }
        }
        append(blocks, endingWith: allowed)
        append(hides)
        return RuleLists(owners: owners, lists: lists, skipped: skipped)
    }

    /// The `! Version:` a list states at its head, which changes with every edition of it.
    public static func version(of text: String) -> String? {
        text.prefix(2_000).split(whereSeparator: \.isNewline).lazy
            .compactMap { $0.hasPrefix("! Version:") ? $0.dropFirst(10).trimmingCharacters(in: .whitespaces) : nil }
            .first { !$0.isEmpty && $0.allSatisfy { $0.isLetter || $0.isNumber || $0 == "." } }
    }
}

/// The parameters a maintained list removes from links, such as AdGuard's URL Tracking filter.
public final class LinkCleaningRules: Sendable {
    // The engine locks its own cache, so any thread may ask while another builds a replacement.
    private nonisolated(unsafe) let rules: OpaquePointer

    /// Parse away from the main actor. Nil when `text` has no rule that removes a parameter.
    public init?(_ text: String) {
        var text = text
        guard let rules = text.withUTF8({ xenon_link_rules($0.baseAddress, $0.count) }) else { return nil }
        self.rules = rules
    }

    deinit { xenon_free_link_rules(rules) }

    /// Whether the list removes a parameter from `url`, or keeps one there whatever else would remove it.
    /// Nil leaves the choice to Xenon's own rules.
    func removal(from url: URL) -> (Substring) -> Bool? {
        let removed = names(in: url, exempt: false), kept = names(in: url, exempt: true)
        if kept == ["*"] { return { _ in false } }
        return { kept.contains($0) ? false : removed.contains($0) ? true : nil }
    }

    private func names(in url: URL, exempt: Bool) -> Set<Substring> {
        var address = url.absoluteString
        guard let names = address.withUTF8({ xenon_link_parameters(rules, $0.baseAddress, $0.count, exempt) }) else { return [] }
        defer { xenon_free_parameters(names) }
        return Set(String(cString: names).split(separator: "\n"))
    }
}
