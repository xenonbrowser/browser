import Foundation

public struct ProfileIdentity: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID?
    public var name: String
    public var symbol: String
    public var picture: Data?
    /// A committed file is authoritative. Older catalogs instead carry picture bytes.
    public var pictureFile: UUID?
    public var locked: Bool

    public init(id: UUID?, name: String, symbol: String = "person.crop.circle", picture: Data? = nil, locked: Bool = false) {
        self.id = id
        self.name = name
        self.symbol = symbol
        self.picture = picture
        self.locked = locked
    }

    public static func routingID(_ id: UUID?) -> String { id?.uuidString ?? "original" }
    public var routingID: String { Self.routingID(id) }
}

public struct WebsiteProfileRule: Codable, Equatable, Sendable {
    public var profile: String
    public var subdomains: Bool

    public init(profile: String, subdomains: Bool) {
        self.profile = profile
        self.subdomains = subdomains
    }
}

public struct ProfileCatalog: Codable, Sendable {
    public var ids: Set<UUID> = []
    // Optional for catalogs written before profiles could be named.
    public var identities: [ProfileIdentity]?
    public var showsIcon: Bool?
    public var assignments: [String: UUID] = [:]
    public var beforeFocus: [String: String]?
    public var removing: Set<UUID> = []

    public init() {}

    public func identity(_ id: UUID?) -> ProfileIdentity {
        identities?.first { $0.id == id } ?? Self.fallback(id)
    }

    private static func fallback(_ id: UUID?) -> ProfileIdentity {
        ProfileIdentity(id: id, name: id.map { "Profile " + $0.uuidString.prefix(4) } ?? "Default")
    }

    public var choices: [ProfileIdentity] {
        let indexed = Dictionary((identities ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return [indexed[nil] ?? Self.fallback(nil)] + ids.map { indexed[$0] ?? Self.fallback($0) }.sorted {
            $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    public func available(_ name: String, excluding current: ProfileIdentity? = nil) -> Bool {
        !name.isEmpty && !choices.contains { $0 != current && $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }
    }

    public var suggestedName: String {
        var number = ids.count + 2
        while !available("Profile \(number)") { number += 1 }
        return "Profile \(number)"
    }

    public func resolve(_ key: String) -> ProfileIdentity? {
        if key == "original" { return identity(nil) }
        guard let id = UUID(uuidString: key), ids.contains(id) else { return nil }
        return identity(id)
    }

    // Walk label boundaries from most specific to least. Unlike content settings,
    // "www" and the bare domain remain distinct unless the user opts in.
    public func matchingWebsite(_ host: String, in websites: [String: WebsiteProfileRule], excludingExact: Bool = false) -> String? {
        DomainName.suffixes(of: host).lazy.map(String.init).first { key in
            guard let rule = websites[key] else { return false }
            return (key == host ? !excludingExact : rule.subdomains) && resolve(rule.profile) != nil
        }
    }

    public func preferred(for host: String?, in key: String, websites: [String: WebsiteProfileRule],
                          focus: String?, excludingExact: Bool = false) -> ProfileIdentity {
        if let host, let key = matchingWebsite(host, in: websites, excludingExact: excludingExact),
           let rule = websites[key], let target = resolve(rule.profile) { return target }
        return focus.flatMap(resolve) ?? beforeFocus?[key].flatMap(resolve) ?? identity(assignments[key])
    }
}
