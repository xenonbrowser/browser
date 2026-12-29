import Foundation

public extension URL {
    /// Exactly `http` or `https`, in any case. A scheme that only starts like one, such as `httpd`, is another app's.
    var isHTTPOrHTTPS: Bool { ["http", "https"].contains(scheme?.lowercased() ?? "") }

    /// A web page's address: `http` or `https`, with a host.
    var isWebAddress: Bool { isHTTPOrHTTPS && host?.isEmpty == false }
}

/// The one spelling of a host that Xenon stores, compares and shows, and the walk up its parent domains.
public enum DomainName {
    /// The longest name DNS resolves.
    public static let maxLength = 253

    /// Lower case, without the dots that close a name. `stripWWW` also drops one leading "www.".
    /// `nil` when nothing is left, or when the name is longer than `maxLength`.
    public static func normalize(_ host: String?, stripWWW: Bool = true, maxLength: Int = .max) -> String? {
        guard var host = host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")),
              !host.isEmpty, host.count <= maxLength else { return nil }
        if stripWWW, host.hasPrefix("www.") { host.removeFirst(4) }
        return host
    }

    /// The host, then each of its parents: "a.b.example", "b.example", "example".
    public static func suffixes(of host: String) -> [Substring] {
        Array(sequence(first: host[...]) { name in
            name.firstIndex(of: ".").map { name[name.index(after: $0)...] }
        }.prefix { !$0.isEmpty })
    }

    /// Whether a normalized host or one of its parents is in `domains`. It looks up only those names, even in
    /// a large list.
    public static func matches(_ host: String, in domains: Set<String>) -> Bool {
        guard !domains.isEmpty else { return false }
        // String-keyed settings can reuse one mutable lookup instead of materializing every suffix.
        var name = host
        while !name.isEmpty {
            if domains.contains(name) { return true }
            guard let dot = name.firstIndex(of: ".") else { break }
            name.removeSubrange(...dot)
        }
        return false
    }
}
