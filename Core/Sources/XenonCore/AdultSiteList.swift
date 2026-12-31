import Foundation

/// On-device host matcher for opt-in automatic adult-site exclusion.
/// Combines the build-bundled OISD NSFW Small upstream domain list with Xenon's local
/// manual additions (`AdultSiteAdditions.txt`) and IANA-designated adult TLDs, with zero network calls.
public final class AdultSiteList: Sendable {
    public static let adultTLDs: Set<String> = ["xxx", "porn", "sex", "adult"]
    private let domains: Set<Substring>

    public var count: Int { domains.count }

    public init(upstream: String, additions: String = "") {
        var parsed = Set<Substring>()
        for text in [upstream, additions] {
            for line in text.split(whereSeparator: \.isNewline) {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, !trimmed.hasPrefix("#"),
                      !trimmed.contains(where: \.isWhitespace),
                      let domain = Self.normalize(trimmed),
                      domain.contains(".") else { continue }
                parsed.insert(domain[...])
            }
        }
        domains = parsed
    }

    public static func normalize(_ host: String?) -> String? {
        DomainName.normalize(host, maxLength: DomainName.maxLength)
    }

    public static func hasAdultTLD(_ host: String?) -> Bool {
        guard let normalized = normalize(host) else { return false }
        return adultEnding(normalized)
    }

    private static let endings = Set(adultTLDs.map { $0[...] })

    private static func adultEnding(_ host: String) -> Bool {
        let start = host.lastIndex(of: ".").map { host.index(after: $0) } ?? host.startIndex
        return endings.contains(host[start...])
    }

    public func contains(_ host: String?) -> Bool {
        guard let normalized = Self.normalize(host) else { return false }
        return Self.adultEnding(normalized) || DomainName.suffixes(of: normalized).contains(where: domains.contains)
    }

    /// All enabled profiles share one read. A window does not own the preference.
    public static let bundled = Source()
    @MainActor private static let profiles = NSHashTable<AnyObject>.weakObjects()
    @MainActor public private(set) static var loading: Task<Void, Never>?

    @MainActor public static func setEnabled(_ enabled: Bool, for profile: AnyObject) {
        if enabled {
            profiles.add(profile)
            if loading == nil {
                loading = bundled.loadBundled()
            }
        } else {
            profiles.remove(profile)
            if profiles.allObjects.isEmpty, let task = loading {
                task.cancel()
                loading = nil
                bundled.clear()
            }
        }
    }

    public static func matchesBundled(_ host: String?) -> Bool {
        if let list = bundled.current { return list.contains(host) }
        return hasAdultTLD(host)
    }

    public typealias Source = AsyncResource<AdultSiteList>
}

extension AsyncResource where Value == AdultSiteList {
    func loadBundled() -> Task<Void, Never> {
        load(upstream: { Bundle.main.url(forResource: "AdultSites", withExtension: "txt") },
             additions: { Bundle.main.url(forResource: "AdultSiteAdditions", withExtension: "txt") })
    }

    public func load(
        upstream: @escaping @Sendable () async -> URL?,
        additions: @escaping @Sendable () async -> URL? = { nil }
    ) -> Task<Void, Never> {
        loadDetached {
            let upstreamURL = await upstream()
            let additionsURL = await additions()
            let upstreamText = upstreamURL.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
            let additionsText = additionsURL.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
            guard !upstreamText.isEmpty || !additionsText.isEmpty else { return nil }
            return AdultSiteList(upstream: upstreamText, additions: additionsText)
        }
    }
}
