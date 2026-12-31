import Foundation

public enum ShieldLevel: String, Codable, CaseIterable, Identifiable, Sendable {
    case off
    case standard
    case aggressive

    public var id: String { rawValue }
}

/// Privacy controls modeled after browser shield controls. WebKit content rules
/// implement the network-facing subset; cookie and header policy can also be
/// consumed by the app's WKWebView configuration and navigation delegate.
public struct PrivacySettings: Codable, Equatable, Sendable {
    public var shieldLevel: ShieldLevel
    public var blockAds: Bool
    public var blockTrackers: Bool
    public var stripTrackingParameters: Bool
    public var blockThirdPartyCookies: Bool
    public var blockFingerprinting: Bool
    public var blockScripts: Bool
    public var upgradeConnections: Bool
    public var sendGlobalPrivacyControl: Bool
    public var sendDoNotTrack: Bool

    public init(
        shieldLevel: ShieldLevel = .standard,
        blockAds: Bool = true,
        blockTrackers: Bool = true,
        stripTrackingParameters: Bool = true,
        blockThirdPartyCookies: Bool = true,
        blockFingerprinting: Bool = true,
        blockScripts: Bool = false,
        // WebKit tries HTTPS first and can fall back to HTTP if the site doesn't support it.
        upgradeConnections: Bool = true,
        sendGlobalPrivacyControl: Bool = true,
        sendDoNotTrack: Bool = true
    ) {
        self.shieldLevel = shieldLevel
        self.blockAds = blockAds
        self.blockTrackers = blockTrackers
        self.stripTrackingParameters = stripTrackingParameters
        self.blockThirdPartyCookies = blockThirdPartyCookies
        self.blockFingerprinting = blockFingerprinting
        self.blockScripts = blockScripts
        self.upgradeConnections = upgradeConnections
        self.sendGlobalPrivacyControl = sendGlobalPrivacyControl
        self.sendDoNotTrack = sendDoNotTrack
    }

    private enum CodingKeys: String, CodingKey {
        case shieldLevel
        case blockAds
        case blockTrackers
        case stripTrackingParameters
        case blockThirdPartyCookies
        case blockFingerprinting
        case blockScripts
        // The old "upgradeConnections" choice applied to a forced rewrite without fallback.
        case upgradeConnections = "httpsFirst"
        case sendGlobalPrivacyControl
        case sendDoNotTrack
    }

    /// Defaulted decoding keeps preferences compatible when new controls are
    /// added in a later app release.
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        shieldLevel = try values.decodeIfPresent(ShieldLevel.self, forKey: .shieldLevel) ?? .standard
        blockAds = try values.decodeIfPresent(Bool.self, forKey: .blockAds) ?? true
        blockTrackers = try values.decodeIfPresent(Bool.self, forKey: .blockTrackers) ?? true
        stripTrackingParameters = try values.decodeIfPresent(Bool.self, forKey: .stripTrackingParameters) ?? true
        blockThirdPartyCookies = try values.decodeIfPresent(Bool.self, forKey: .blockThirdPartyCookies) ?? true
        blockFingerprinting = try values.decodeIfPresent(Bool.self, forKey: .blockFingerprinting) ?? true
        blockScripts = try values.decodeIfPresent(Bool.self, forKey: .blockScripts) ?? false
        upgradeConnections = try values.decodeIfPresent(Bool.self, forKey: .upgradeConnections) ?? true
        sendGlobalPrivacyControl = try values.decodeIfPresent(Bool.self, forKey: .sendGlobalPrivacyControl) ?? true
        sendDoNotTrack = try values.decodeIfPresent(Bool.self, forKey: .sendDoNotTrack) ?? true
    }

    /// What to remove before the maintained list has loaded, or without one.
    private static let trackingKeys: Set<String> = [
        "fbclid", "gclid", "dclid", "msclkid", "yclid", "mc_cid", "mc_eid", "igshid", "igsh",
        "_hsenc", "_hsmi", "mkt_tok", "vero_id", "oly_enc_id", "oly_anon_id", "ref_src", "ref_url"
    ]

    /// Filter the original fields so repeated keys, bare flags, pluses and percent escapes survive.
    /// `rules` adds a maintained list, whose exceptions also undo the names known here.
    public func cleanedLink(_ url: URL, rules: LinkCleaningRules? = nil) -> URL {
        guard stripTrackingParameters, shieldLevel != .off,
              url.isWebAddress,
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let query = parts.percentEncodedQuery, !query.isEmpty else { return url }
        let fields = query.split(separator: "&", omittingEmptySubsequences: false)
        let listed = rules?.removal(from: url)
        let kept = fields.filter { field in
            let raw = field.prefix { $0 != "=" }
            if let removes = listed?(raw) {
                if !removes { return true }
                // The list reports names, but only removes occurrences with a nonempty value.
                if !field[raw.endIndex...].dropFirst().isEmpty { return false }
            }
            let key = (raw.removingPercentEncoding ?? String(raw)).lowercased()
            if key.hasPrefix("utm_") || Self.trackingKeys.contains(key) { return false }
            switch key {
            case "si":
                return !["youtube.com", "youtu.be", "spotify.com"].contains { LinkRules.covers($0, url) }
            case "s", "t":
                return !["x.com", "twitter.com"].contains { LinkRules.covers($0, url) }
            case "share_id":
                return !LinkRules.covers("reddit.com", url)
            default: return true
            }
        }
        guard kept.count != fields.count, !Self.hasAuthorizationResult(url, includingState: true) else { return url }
        parts.percentEncodedQuery = kept.allSatisfy(\.isEmpty) ? nil : kept.joined(separator: "&")
        return parts.url ?? url
    }

    /// Whether an address carries a sign-in result, in its query or its fragment. With `includingState`, a lone `code`
    /// is not enough: only the pairs a sign-in callback carries count, so a stray field cannot pass for one.
    public static func hasAuthorizationResult(_ url: URL?, includingState: Bool = false) -> Bool {
        guard let url, var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
        var fields = parts.queryItems ?? []
        if let fragment = parts.percentEncodedFragment {
            parts.percentEncodedQuery = fragment
            fields += parts.queryItems ?? []
        }
        let names = Set(fields.filter { $0.value != nil }.map { $0.name.lowercased() })
        guard includingState else { return names.contains { isAuthorizationParameter($0, includingState: false) } }
        return !names.isDisjoint(with: ["access_token", "id_token"])
            || names.contains("state") && !names.isDisjoint(with: ["code", "error"])
            || names.isSuperset(of: ["oauth_token", "oauth_verifier"])
    }

    static func isAuthorizationParameter(_ name: String, includingState: Bool) -> Bool {
        switch name.lowercased() {
        case "code", "access_token", "id_token": true
        case "state", "token", "oauth_token", "error": includingState
        default: false
        }
    }
}

public struct BrowserPreferences: Codable, Equatable, Sendable {
    /// The engine searches go to. Choosing a new one of the user's own adds it, and removing the chosen one goes
    /// back to the standard engine.
    public var searchEngine: SearchEngine {
        get { searchEngines.first { $0.id == searchEngineID } ?? .standard }
        set {
            if !searchEngines.contains(where: { $0.id == newValue.id }) { customSearchEngines.append(newValue) }
            searchEngineID = newValue.id
        }
    }
    public var bangs = BangPreferences()
    /// The engines the user added by their address.
    public var customSearchEngines: [SearchEngine] = []
    public var privacy: PrivacySettings
    private var searchEngineID: String

    public var searchEngines: [SearchEngine] { SearchEngine.builtIn + customSearchEngines }

    public init(
        searchEngine: SearchEngine = .standard,
        privacy: PrivacySettings = PrivacySettings()
    ) {
        self.privacy = privacy
        searchEngineID = searchEngine.id
        self.searchEngine = searchEngine
    }

    /// Replay one edit made while the saved preferences were still loading.
    /// Compare successive values so toggling twice also overrides a saved choice.
    public mutating func applyEdit(from before: Self, to after: Self) {
        func copy<Value: Equatable>(_ key: WritableKeyPath<Self, Value>) {
            if before[keyPath: key] != after[keyPath: key] { self[keyPath: key] = after[keyPath: key] }
        }
        copy(\.privacy.shieldLevel)
        copy(\.privacy.blockAds)
        copy(\.privacy.blockTrackers)
        copy(\.privacy.stripTrackingParameters)
        copy(\.privacy.blockThirdPartyCookies)
        copy(\.privacy.blockFingerprinting)
        copy(\.privacy.blockScripts)
        copy(\.privacy.upgradeConnections)
        copy(\.privacy.sendGlobalPrivacyControl)
        copy(\.privacy.sendDoNotTrack)
        if before.customSearchEngines != after.customSearchEngines {
            let previous = Set(before.customSearchEngines.map(\.id))
            customSearchEngines.removeAll { previous.contains($0.id) }
            customSearchEngines.append(contentsOf: after.customSearchEngines)
        }
        if before.bangs != after.bangs { bangs.applyEdit(from: before.bangs, to: after.bangs) }
        copy(\.searchEngineID)
    }

    private enum CodingKeys: String, CodingKey {
        case searchEngineID = "searchEngine"
        case customSearchEngines, bangs
        case privacy
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        searchEngineID = try values.decodeIfPresent(String.self, forKey: .searchEngineID) ?? SearchEngine.standard.id
        bangs = try values.decodeIfPresent(BangPreferences.self, forKey: .bangs) ?? BangPreferences()
        customSearchEngines = try values.decodeIfPresent([SearchEngine].self, forKey: .customSearchEngines) ?? []
        privacy = try values.decodeIfPresent(PrivacySettings.self, forKey: .privacy) ?? PrivacySettings()
    }
}

public enum ContentBlockerRuleError: Error, Equatable, Sendable {
    case invalidJSONObject
    case invalidUTF8
}

/// Xenon-specific privacy switches operate independently of downloaded filter lists.
public enum ContentBlockerRuleGenerator {
    /// Nil when the settings need no rules, since WebKit refuses to compile an empty list.
    public static func makeJSON(
        settings: PrivacySettings,
        exceptions: [String] = []
    ) throws -> String? {
        let object = rules(settings: settings, exceptions: exceptions)
        guard !object.isEmpty else { return nil }
        guard JSONSerialization.isValidJSONObject(object) else {
            throw ContentBlockerRuleError.invalidJSONObject
        }
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        guard let json = String(data: data, encoding: .utf8) else {
            throw ContentBlockerRuleError.invalidUTF8
        }
        return json
    }

    private static func rules(
        settings: PrivacySettings,
        exceptions: [String]
    ) -> [[String: Any]] {
        guard settings.shieldLevel != .off else { return [] }
        var result: [[String: Any]] = []

        // Fingerprint protection and aggressive social-widget blocking have their own user controls.
        if settings.blockFingerprinting {
            result.append(contentsOf: blockingRules(
                domains: ["fingerprint.com", "fingerprintjs.com", "fpjs.io", "deviceatlas.com"],
                resourceTypes: ["script", "raw"]
            ))
        }

        if settings.shieldLevel == .aggressive {
            result.append(contentsOf: blockingRules(
                domains: [
                    "connect.facebook.net", "platform.twitter.com", "platform.linkedin.com",
                    "widgets.pinterest.com", "disqus.com"
                ],
                resourceTypes: ["script", "raw"]
            ))
        }

        // WebKit's own block lets partitioned cookies through. This rule stops them too, and cannot make an exception
        // for a frame the user allowed.
        if settings.blockThirdPartyCookies {
            result.append(rule(
                urlFilter: ".*",
                action: "block-cookies",
                loadTypes: ["third-party"]
            ))
        }

        if settings.blockScripts {
            result.append(rule(
                urlFilter: ".*",
                action: "block",
                resourceTypes: ["script"]
            ))
        }

        let domains = normalizedExceptionDomains(exceptions)
        if !domains.isEmpty {
            result.append([
                "trigger": [
                    "url-filter": ".*",
                    "if-domain": domains.flatMap { [$0, "*.\($0)"] }
                ],
                "action": ["type": "ignore-previous-rules"]
            ])
        }
        return result
    }

    private static func rule(
        urlFilter: String,
        action: String,
        resourceTypes: [String]? = nil,
        loadTypes: [String]? = nil
    ) -> [String: Any] {
        var trigger: [String: Any] = ["url-filter": urlFilter]
        if let resourceTypes { trigger["resource-type"] = resourceTypes }
        if let loadTypes { trigger["load-type"] = loadTypes }
        return ["trigger": trigger, "action": ["type": action]]
    }

    private static func blockingRules(
        domains: [String],
        resourceTypes: [String]
    ) -> [[String: Any]] {
        domains.map { domain in
            let escapedDomain = domain.replacingOccurrences(of: ".", with: #"\."#)
            return rule(
                urlFilter: #"^https?://([^/]+\.)?"# + escapedDomain + "/",
                action: "block",
                resourceTypes: resourceTypes
            )
        }
    }

    private static func normalizedExceptionDomains(_ domains: [String]) -> [String] {
        var seen = Set<String>()
        return domains.compactMap { rawDomain in
            let candidate = rawDomain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !candidate.isEmpty else { return nil }
            let withScheme = candidate.contains("://") ? candidate : "https://\(candidate)"
            // WebKit rejects a whole rule list for one domain that is not in punycode, which `host` decodes.
            guard let host = DomainName.normalize(URLComponents(string: withScheme)?.encodedHost, stripWWW: false),
                  host.contains(".") || host == "localhost", let domain = DomainName.normalize(host) else { return nil }
            guard seen.insert(domain).inserted else { return nil }
            return domain
        }.sorted()
    }
}

/// Raw values preserve choices saved by earlier versions. Only the labels changed.
public enum DarkPageMode: String, CaseIterable, Sendable {
    public static let key = "xenon.site.darkPages"
    public static let privateKey = "xenon.private.darkPages"
    case off = "Off", match = "Match System", on = "On"

    public var title: String {
        switch self {
        case .off: "Off"
        case .match: "Match Appearance"
        case .on: "Always On"
        }
    }

    public func enabled(darkAppearance: Bool) -> Bool {
        self == .on || (self == .match && darkAppearance)
    }

    public static func prepare(_ defaults: UserDefaults, existing: Bool) {
        if defaults.object(forKey: Self.key) == nil {
            defaults.set((existing ? Self.match : .off).rawValue, forKey: Self.key)
        }
        // The old switch meant force on or inherit. Inheritance has no stored value.
        let key = Self.privateKey
        if let old = defaults.object(forKey: key) as? Bool {
            defaults.set(old ? Self.on.rawValue : nil, forKey: key)
        }
    }
}

extension PrivacySettings {
    public static let cookiePopupsKey = "xenon.privacy.cookiePopups"
    public static let cookiePopupsDefault = true

    public static func registerDefaults(in defaults: UserDefaults) {
        defaults.register(defaults: [cookiePopupsKey: cookiePopupsDefault])
    }

    /// Return the original host for insertion. Only the storage boundary strips a leading www.
    public static func unrecordedCandidate(_ address: String, existing: Set<String>) -> String? {
        guard let result = BrowserAddressResolver(savedLink: true).resolveDetailed(address), result.kind == .direct,
              let host = result.url.host, newUnrecordedHost(host, existing: existing) != nil else { return nil }
        return host
    }

    public static func newUnrecordedHost(_ host: String, existing: Set<String>) -> String? {
        guard let normalized = DomainName.normalize(host), !DomainName.matches(normalized, in: existing) else { return nil }
        return normalized
    }
}
