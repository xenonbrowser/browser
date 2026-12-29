import Foundation

/// Only listed suffixes count here. The PSL's implicit "*" for unknown endings
/// would make file names look like addresses again.
public final class PublicSuffixList: Sendable {
    private let exact, exceptions, wildcards: Set<Substring>

    /// Split natively. NSString line enumeration on the loading task crashed a hosted launch in Foundation.
    init(_ text: String) {
        var exact = Set<Substring>(), exceptions = Set<Substring>(), wildcards = Set<Substring>()
        for line in text.split(whereSeparator: \.isNewline) {
            guard !line.hasPrefix("//"), let rule = line.split(whereSeparator: \.isWhitespace).first else { continue }
            let name = rule.lowercased()[...]
            if name.hasPrefix("!") { exceptions.insert(name.dropFirst()) }
            else if name.hasPrefix("*.") { wildcards.insert(name.dropFirst(2)) }
            else { exact.insert(name) }
        }
        self.exact = exact
        self.exceptions = exceptions
        self.wildcards = wildcards
    }

    /// URLComponents.host supplies Unicode labels, like the list itself.
    func suffix(of host: String) -> Substring? {
        // Bound the work even when a long dotted passage is pasted into the field.
        guard host.count <= DomainName.maxLength else { return nil }
        let candidates = DomainName.suffixes(of: host)
        for (candidate, parent) in zip(candidates, candidates.dropFirst()) {
            if exceptions.contains(candidate) { return parent }
            if exact.contains(candidate) || wildcards.contains(parent) { return candidate }
        }
        return candidates.last.flatMap { exact.contains($0) ? $0 : nil }
    }

    /// Compare the label immediately above the public suffix as well as the suffix itself.
    /// IP addresses, unknown suffixes and lookups before preload finishes require an exact host.
    public static func sameSite(_ first: URL, _ second: URL) -> Bool {
        func host(_ url: URL) -> String? {
            DomainName.normalize(URLComponents(url: url, resolvingAgainstBaseURL: true)?.host,
                                 stripWWW: false, maxLength: DomainName.maxLength)
        }
        guard let a = host(first), let b = host(second) else { return false }
        if a == b { return true }
        guard let list = bundled.current else { return false }
        func domain(_ host: String) -> Substring? {
            guard let suffix = list.suffix(of: host), suffix != host else { return nil }
            return DomainName.suffixes(of: host).last { $0.count > suffix.count }
        }
        guard let site = domain(a) else { return false }
        return site == domain(b)
    }

    /// The shared task starts once at launch. A resolver created during the read
    /// sees the result on its next lookup without ever waiting for the task.
    static let bundled = Source()
    static let loading = bundled.load {
        Bundle.main.url(forResource: "public_suffix_list", withExtension: "dat")
    }

    public static func preload() { _ = loading }

    typealias Source = AsyncResource<PublicSuffixList>
}

extension AsyncResource where Value == PublicSuffixList {
    func load(resource: @escaping @Sendable () async -> URL?) -> Task<Void, Never> {
        loadDetached {
            guard let url = await resource(), let data = try? Data(contentsOf: url) else { return nil }
            return PublicSuffixList(String(decoding: data, as: UTF8.self))
        }
    }
}
