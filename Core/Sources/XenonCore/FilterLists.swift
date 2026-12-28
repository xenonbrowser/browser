import AdblockFFI
import Foundation

/// Turns a filter list in Adblock Plus syntax, such as EasyList, into rule lists WebKit compiles.
public enum FilterListConverter {
    /// WebKit parts with the same set of declaring sources.
    public struct RuleLists: Equatable, Sendable {
        public var owners: [Int]
        public var lists: [String]
        /// The sources whose exceptions the lists apply. Any source can undo a block of any other.
        public var exceptionSources: [Int] = []
        /// Filters left out, because WebKit has no rule for them (scriptlets, redirects, procedural selectors and the
        /// like) or because their exceptions leave nothing. Includes excess exceptions. On failure, all input lines.
        public var skipped: Int
        /// Installing this edition could block requests that a discarded exception should allow.
        public var exceptionsTruncated = false
    }

    /// `text` as rule lists of at most `limit` rules, WebKit refusing a longer one.
    ///
    /// In WebKit an exception only undoes the blocks of its own list, so every list ends with those its blocks need.
    public static func ruleLists(from text: String, limit: Int = 50_000) -> RuleLists {
        ruleLists(from: [text], limit: limit).first ?? RuleLists(owners: [0], lists: [], skipped: 0)
    }

    /// A shared filter belongs to all the sources that declare it. Compile it once, and keep that
    /// part attached until its last owner is disabled, even if WebKit cannot compile a replacement.
    public static func ruleLists(from sources: [String], limit: Int = 50_000) -> [RuleLists] {
        var made: [RuleLists] = []
        withTexts(sources[...]) { texts in
            withUnsafeMutablePointer(to: &made) { made in
                xenon_convert_filters(texts, texts.count, max(limit, 0), made) { made, group in
                    FilterListConverter.receive(group, into: &made!.assumingMemoryBound(to: [RuleLists].self).pointee)
                }
            }
        }
        return made
    }

    /// Copy a borrowed group while its C buffers are live. A failure supersedes every earlier group.
    static func receive(_ group: XenonRuleLists, into result: inout [RuleLists]) {
        let lists = UnsafeBufferPointer(start: group.lists, count: group.list_count).map {
            String(decoding: UnsafeBufferPointer(start: $0.bytes, count: $0.length), as: UTF8.self)
        }
        let owners = Array(UnsafeBufferPointer(start: group.owners, count: group.owner_count))
        let exceptions = Array(UnsafeBufferPointer(start: group.exception_sources, count: group.exception_source_count))
        if group.failed { result.removeAll() }
        result.append(RuleLists(owners: owners, lists: lists, exceptionSources: exceptions,
                                skipped: group.skipped, exceptionsTruncated: group.exceptions_truncated))
    }

    /// Lends the text of all `sources` at once, without copying it.
    private static func withTexts(_ sources: ArraySlice<String>, _ texts: [XenonText] = [], _ body: ([XenonText]) -> Void) {
        guard var source = sources.first else { return body(texts) }
        source.withUTF8 {
            withTexts(sources.dropFirst(), texts + [XenonText(bytes: $0.baseAddress, length: $0.count)], body)
        }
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
