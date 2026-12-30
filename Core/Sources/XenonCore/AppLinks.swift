import Foundation

extension URLComponents {
    /// A rewrite may copy the whole authority. Remove credentials before expanding its template.
    init?(appLink url: URL) {
        self.init(url: url, resolvingAgainstBaseURL: false)
        guard host?.isEmpty == false else { return nil }
        user = nil
        password = nil
    }
}

/// An app that Open Links in Apps can hand a link to.
public struct LinkApp: Codable, Equatable, Identifiable, Sendable {
    public var name: String
    /// The sites whose links the app opens, subdomains included; "host/path" covers only that path, where "*"
    /// stands for any one part of it.
    public var sites: [String]
    /// The app's own link schemes, without "://".
    public var schemes: [String]
    /// Whether iOS can be asked if the app is installed, by its first scheme.
    public var detect: Bool?
    /// For an app that claims no site: the address it opens a link with, "{rest}" being the link
    /// after "https://" and "{path}" what follows its host.
    public var rewrite: String?
    /// Addresses on its sites that the app cannot read, such as share links, written as `sites` are. Only the site
    /// knows the page behind one, so Xenon asks it and hands that page over.
    public var follow: [String]?
    /// Whether iOS itself ties the app to its sites, as it does Apple's own, and takes their links as plain ones.
    public var direct: Bool?
    public var icon: URL?
    public var id: String { name }
    /// Whether iOS finds the app by its site's links and is not asked about it. Xenon learns that such an app is
    /// missing by trying it.
    public var isTried: Bool { detect != true && !sites.isEmpty && rewrite == nil && direct != true }

    public init(name: String, sites: [String] = [], schemes: [String] = [], detect: Bool? = nil,
                rewrite: String? = nil, follow: [String]? = nil, icon: URL? = nil) {
        self.name = name
        self.sites = sites
        self.schemes = schemes
        self.detect = detect
        self.rewrite = rewrite
        self.follow = follow
        self.icon = icon
    }

    /// What to open so that `url` shows in this app.
    public func address(for url: URL) -> URL {
        guard let clean = URLComponents(appLink: url)?.url else { return url }
        guard let rewrite, let scheme = clean.scheme else { return clean }
        let address = clean.absoluteString
        guard let prefix = address.range(of: "\(scheme)://", options: [.anchored, .caseInsensitive]) else { return clean }
        let rest = String(address[prefix.upperBound...])
        let path = String(rest.drop { !"/?#".contains($0) })
        let rewritten = rewrite.replacingOccurrences(of: "{rest}", with: rest)
            .replacingOccurrences(of: "{path}", with: path)
        guard let result = URL(string: rewritten), result.scheme != nil else { return clean }
        return URLComponents(appLink: result)?.url ?? clean
    }

    /// The page to hand this app for `url`, which is `url` itself unless the app cannot read it. Nil when no page
    /// the app can show is behind it. `redirect` tells where an address leads.
    public func page(for url: URL, redirect: (URL) async -> URL?) async -> URL? {
        func unread(_ url: URL) -> Bool { follow?.contains { LinkRules.covers($0, url) } == true }
        guard unread(url) else { return url }
        var page = url
        // One such address may lead to another, but a longer chain leads nowhere.
        for _ in 0..<3 {
            guard let next = await redirect(page), next.isHTTPOrHTTPS, site(covering: next) != nil else { return nil }
            // The site adds who shared the link, which the app has no use for.
            if !unread(next) { return PrivacySettings().cleanedLink(next) }
            page = next
        }
        return nil
    }

    func site(covering url: URL) -> String? { sites.first { LinkRules.covers($0, url) } }
}

public enum LinkChoice: String, Codable, CaseIterable, Identifiable, Sendable {
    case ask, allow, deny
    public var id: Self { self }
    public var title: String { rawValue.capitalized }

    public init(from decoder: any Decoder) throws {
        let value = try decoder.singleValueContainer()
        // Remembered schemes were stored as booleans before they could explicitly ask.
        if let opens = try? value.decode(Bool.self) {
            self = opens ? .allow : .deny
        } else {
            let rawValue = try value.decode(String.self)
            guard let choice = Self(rawValue: rawValue) else {
                throw DecodingError.dataCorruptedError(in: value, debugDescription: "Unknown app link choice")
            }
            self = choice
        }
    }
}

/// What was answered for a site: whether its links leave Xenon, and for which app.
public struct LinkRule: Codable, Equatable, Sendable {
    public var choice: LinkChoice
    public var app: String?

    public init(opens: Bool, app: String? = nil) {
        choice = opens ? .allow : .deny
        self.app = app
    }

    // The same key also decodes older boolean choices.
    private enum CodingKeys: String, CodingKey { case choice = "opens", app }
}

/// The question a link raises: whether it, and the links like it, open in another app.
public struct LinkPrompt: Equatable, Identifiable, Sendable {
    public let url: URL
    /// What an answer is remembered for: a site ("amazon.com") or a scheme ("itms-apps").
    public let key: String
    public let isScheme: Bool
    /// The apps that can take the link; none when Xenon does not know the scheme's app.
    public let apps: [LinkApp]
    /// No app took the link: the question has become the notice that says so.
    public var failed = false
    public var id: URL { url }

    /// Whether the question still belongs over a page: a site's does while the page is that site's, or another its
    /// apps open, as when a short link redirects.
    public func concerns(_ page: URL?) -> Bool {
        guard !isScheme, let page else { return false }
        return LinkRules.covers(key, page) || apps.contains { $0.site(covering: page) != nil }
    }
}

extension LinkPrompt {
    /// The question for a link to another app, naming the apps known to take its scheme.
    init(scheme url: URL, catalog: [LinkApp]) {
        let scheme = url.scheme?.lowercased() ?? ""
        self.init(url: url, key: scheme, isScheme: true, apps: catalog.filter { $0.schemes.contains(scheme) })
    }

    /// The notice for a link to another app that none took.
    public static func unopened(_ url: URL, catalog: [LinkApp]) -> LinkPrompt {
        var prompt = LinkPrompt(scheme: url, catalog: catalog)
        prompt.failed = true
        return prompt
    }
}

public enum LinkVerdict: Equatable, Sendable {
    /// Xenon keeps the link.
    case stay
    /// The link goes to the app, or to whichever app iOS picks.
    case open(LinkApp?)
    case ask(LinkPrompt)
}

/// The answers behind Open Links in Apps.
public struct LinkRules: Codable, Equatable, Sendable {
    /// By site, written as `LinkApp.sites` are.
    public var sites: [String: LinkRule] = [:]
    /// The explicit choice for a link scheme.
    public var schemes: [String: LinkChoice] = [:]
    public var otherSites = LinkChoice.ask
    public var otherSchemes = LinkChoice.ask
    /// Apps switched on or off by hand; the rest are offered unless iOS reports them missing.
    public var offered: [String: Bool] = [:]

    public init() {}

    /// A change to a default must leave individual answers intact. Replay changed
    /// keys (including removals) without replacing unrelated saved dictionaries.
    public mutating func applyEdit(from before: Self, to after: Self) {
        func replay<Value: Equatable>(_ key: WritableKeyPath<Self, [String: Value]>) {
            let old = before[keyPath: key], new = after[keyPath: key]
            for name in Set(old.keys).union(new.keys) where old[name] != new[name] {
                self[keyPath: key][name] = new[name]
            }
        }
        replay(\.sites)
        replay(\.schemes)
        replay(\.offered)
        if before.otherSites != after.otherSites { otherSites = after.otherSites }
        if before.otherSchemes != after.otherSchemes { otherSchemes = after.otherSchemes }
    }

    public func offers(_ app: LinkApp, installed: Set<String>) -> Bool {
        offered[app.name] ?? (app.isTried || installed.contains(app.name))
    }

    public mutating func setSiteChoice(_ choice: LinkChoice, for site: String) {
        sites[site]?.choice = choice
    }

    public mutating func setSchemeChoice(_ choice: LinkChoice, for scheme: String) {
        schemes[scheme] = choice
    }

    /// The specific rule and fallback that apply to a link, including the most specific matching path.
    public func policy(for url: URL) -> (site: String?, rule: LinkRule?, choice: LinkChoice) {
        guard url.isHTTPOrHTTPS else {
            return (nil, nil, schemes[url.scheme?.lowercased() ?? ""] ?? otherSchemes)
        }
        let site = sites.keys.filter { Self.covers($0, url) }.max { $0.count < $1.count }
        let rule = site.flatMap { sites[$0] }
        return (site, rule, rule?.choice ?? otherSites)
    }

    /// A prompt may still be on screen when another window changes the answer or its scope.
    public func canAnswer(_ prompt: LinkPrompt) -> Bool {
        let current = policy(for: prompt.url)
        return current.choice == .ask && (current.site == nil || current.site == prompt.key)
    }

    /// Where a link the user followed goes. It raises no question about the apps found `missing` when tried.
    public func verdict(for url: URL, catalog: [LinkApp], installed: Set<String>,
                        missing: Set<String> = []) -> LinkVerdict {
        guard url.scheme != nil else { return .stay }
        let (site, rule, choice) = policy(for: url)
        guard url.isHTTPOrHTTPS else {
            switch choice {
            case .allow: return .open(nil)
            case .deny: return .stay
            case .ask: return .ask(LinkPrompt(scheme: url, catalog: catalog))
            }
        }
        if choice == .allow, let name = rule?.app {
            guard let app = catalog.first(where: { $0.name == name }), offers(app, installed: installed) else { return .stay }
            return .open(app)
        }
        // An app that claims no site was added on purpose, so it comes before the site's own app.
        let claiming = catalog.filter { offers($0, installed: installed) && $0.site(covering: url) != nil }
        let apps = claiming.filter { $0.rewrite != nil } + claiming.filter { $0.rewrite == nil }
        switch choice {
        case .deny: return .stay
        // iOS picks among the apps that nobody chose and that may not be here.
        case .allow: return .open(apps.first { !$0.isTried || offered[$0.name] == true })
        case .ask:
            let present = apps.filter { !missing.contains($0.name) }
            guard present.isEmpty == apps.isEmpty, let key = site ?? present.first?.site(covering: url) else { return .stay }
            return .ask(LinkPrompt(url: url, key: key, isScheme: false, apps: present))
        }
    }

    /// Keeps an answer for the prompt's site or scheme.
    public mutating func remember(opens: Bool, in app: LinkApp?, for prompt: LinkPrompt) {
        if prompt.isScheme {
            setSchemeChoice(opens ? .allow : .deny, for: prompt.key)
        } else {
            sites[prompt.key] = LinkRule(opens: opens, app: app?.name)
        }
    }

    /// The page behind a link that asks to leave an app's web view for Safari ("x-safari-https://…").
    /// Xenon is the browser it asks for, so the page loads here.
    public static func webAddress(leavingForSafari url: URL) -> URL? {
        guard let scheme = url.scheme?.lowercased(), ["x-safari-http", "x-safari-https"].contains(scheme),
              var parts = URLComponents(appLink: url) else { return nil }
        parts.scheme = String(scheme.dropFirst("x-safari-".count))
        return parts.url
    }

    static func covers(_ site: String, _ url: URL) -> Bool {
        let parts = site.split(separator: "/", maxSplits: 1)
        // "www." stays, so a rule for "www.example.com" leaves the rest of "example.com" alone.
        guard let host = DomainName.normalize(url.host, stripWWW: false),
              let claimed = DomainName.normalize(parts.first.map(String.init), stripWWW: false),
              DomainName.matches(host, in: [claimed]) else { return false }
        guard parts.count > 1 else { return true }
        let claimedPath = parts[1].split(separator: "/"), path = url.path.split(separator: "/")
        return path.count >= claimedPath.count && zip(claimedPath, path).allSatisfy { $0 == "*" || $0 == $1 }
    }
}
