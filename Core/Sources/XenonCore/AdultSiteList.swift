import Foundation
import Observation
import os

/// On-device host matcher for opt-in automatic adult-site exclusion.
/// Combines the build-bundled OISD NSFW Small upstream domain list with Xenon's local
/// manual additions (`AdultSiteAdditions.txt`) and IANA-designated adult TLDs, with zero network calls.
public final class AdultSiteList: Sendable {
    public static let adultTLDs: Set<String> = ["xxx", "porn", "sex", "adult"]
    private let domains: Set<String>

    public var count: Int { domains.count }

    public init(upstream: String, additions: String = "") {
        var parsed = Set<String>()
        for text in [upstream, additions] {
            text.enumerateLines { line, _ in
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, !trimmed.hasPrefix("#"),
                      !trimmed.contains(where: \.isWhitespace),
                      let domain = Self.normalize(trimmed),
                      domain.contains(".") else { return }
                parsed.insert(domain)
            }
        }
        domains = parsed
    }

    public static func normalize(_ host: String?) -> String? {
        guard var host = host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")),
              !host.isEmpty, host.count <= 253 else { return nil }
        if host.hasPrefix("www.") { host.removeFirst(4) }
        return host.isEmpty ? nil : host
    }

    public static func hasAdultTLD(_ host: String?) -> Bool {
        guard let normalized = normalize(host) else { return false }
        let tld = normalized.lastIndex(of: ".").map { String(normalized[normalized.index(after: $0)...]) } ?? normalized
        return adultTLDs.contains(tld)
    }

    public func contains(_ host: String?) -> Bool {
        guard let normalized = Self.normalize(host) else { return false }
        if Self.hasAdultTLD(normalized) { return true }
        guard !domains.isEmpty else { return false }
        var domain = normalized[...]
        while !domain.isEmpty {
            if domains.contains(String(domain)) { return true }
            guard let dot = domain.firstIndex(of: ".") else { break }
            domain = domain[domain.index(after: dot)...]
        }
        return false
    }

    /// Starts once at launch off the main actor. Lookups never block on file I/O.
    public static let bundled = Source()
    public static let loading = bundled.load(
        upstream: { Bundle.main.url(forResource: "AdultSites", withExtension: "txt") },
        additions: { Bundle.main.url(forResource: "AdultSiteAdditions", withExtension: "txt") }
    )

    public static func preload() { _ = loading }

    public static func matchesBundled(_ host: String?) -> Bool {
        if let list = bundled.current { return list.contains(host) }
        return hasAdultTLD(host)
    }

    @Observable public final class Source: Sendable {
        private let published = OSAllocatedUnfairLock<AdultSiteList?>(initialState: nil)

        public init() {}

        public var current: AdultSiteList? {
            access(keyPath: \.current)
            return published.withLock { $0 }
        }

        public func load(
            upstream: @escaping @Sendable () async -> URL?,
            additions: @escaping @Sendable () async -> URL? = { nil }
        ) -> Task<Void, Never> {
            Task.detached {
                let upstreamURL = await upstream()
                let additionsURL = await additions()
                let upstreamText = upstreamURL.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
                let additionsText = additionsURL.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
                guard !upstreamText.isEmpty || !additionsText.isEmpty else { return }
                let list = AdultSiteList(upstream: upstreamText, additions: additionsText)
                await MainActor.run {
                    self.withMutation(keyPath: \.current) {
                        self.published.withLock { $0 = list }
                    }
                }
            }
        }
    }
}
