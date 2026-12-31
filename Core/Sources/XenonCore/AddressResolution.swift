import Foundation

private func formValue(_ value: String) -> String {
    var allowed = CharacterSet.alphanumerics
    allowed.insert(charactersIn: "-_.~")
    return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
}

/// Never send an address containing credentials to a search provider. A plain email is still a query.
private func signInComponents(_ text: String) -> URLComponents? {
    guard text.contains("@") else { return nil }
    let input = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if let parts = URLComponents(string: input), parts.user != nil { return parts }
    // Only infer an authority for a single address, never for prose like "contact: a@b" or an email link.
    guard !input.contains(where: \.isWhitespace), !input.lowercased().hasPrefix("mailto:"),
          let parts = URLComponents(string: "https://" + input), parts.password != nil else { return nil }
    return parts
}

/// The address a template names for `text`, which takes the place of `%s` or `{query}`. The text is escaped
/// whole, so it cannot add a parameter or hold a placeholder of its own.
private func address(_ template: String, for text: String) -> URL? {
    guard signInComponents(text) == nil else { return nil }
    let value = formValue(text)
    return URL(string: template.replacingOccurrences(of: "%s", with: value).replacingOccurrences(of: "{query}", with: value))
}

/// A search service: one Xenon offers, or one the user added by its address.
public struct SearchEngine: Codable, Hashable, Identifiable, Sendable {
    /// What saved preferences know the engine by.
    public let id: String
    public let displayName: String
    public let searchTemplate: String
    /// The service that completes what has been typed so far, in the OpenSearch shape,
    /// `["typed", ["suggestion", ...]]`. An engine without one is sent nothing until the search.
    public let suggestionsTemplate: String?

    private init(_ id: String, _ displayName: String, search: String, suggestions: String?) {
        self.id = id
        self.displayName = displayName
        searchTemplate = search
        suggestionsTemplate = suggestions
    }

    /// An engine of the user's own, new without an `id`. `nil` without a name or with an address that
    /// `accepts` refuses. A blank suggestion address counts as none.
    public init?(id: String? = nil, name: String, searchTemplate: String, suggestionsTemplate: String? = nil) {
        guard Self.acceptsName(name), Self.accepts(searchTemplate),
              Self.acceptsOptionalSuggestions(suggestionsTemplate ?? "") else { return nil }
        let suggestions = suggestionsTemplate.map(Self.completed).flatMap { $0.isEmpty ? nil : $0 }
        self.init(id ?? UUID().uuidString, name.trimmingCharacters(in: .whitespacesAndNewlines),
                  search: Self.completed(searchTemplate), suggestions: suggestions)
    }

    public static func acceptsName(_ name: String) -> Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public static func acceptsOptionalSuggestions(_ template: String) -> Bool {
        template.allSatisfy(\.isWhitespace) || accepts(template, for: .suggestions)
    }

    /// A template as it is saved. One typed without its scheme is an HTTPS address, as in the address field.
    private static func completed(_ template: String) -> String {
        let template = template.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasScheme = template.range(of: "^[a-z][a-z0-9+.-]*://", options: [.regularExpression, .caseInsensitive]) != nil
        return template.isEmpty || hasScheme ? template : "https://" + template
    }

    /// Suggestions carry every keystroke and load outside a page, where iOS refuses plain HTTP.
    public enum Purpose { case search, suggestions }

    /// Whether a template is a web address with a place for the search, somewhere that cannot change the
    /// server it is sent to.
    public static func accepts(_ template: String, for purpose: Purpose = .search) -> Bool {
        origin(completed(template), for: purpose) != nil
    }

    static func origin(_ template: String, for purpose: Purpose) -> URL? {
        func server(for text: String) -> URL? {
            guard let url = address(template, for: text),
                  url.isWebAddress, purpose == .search || url.scheme?.lowercased() == "https",
                  var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
            parts.path = ""
            parts.query = nil
            parts.fragment = nil
            return parts.url
        }
        guard template.contains("%s") || template.contains("{query}"), let first = server(for: "a b"),
              first == server(for: "c d") else { return nil }
        return first
    }

    public static let kagi = SearchEngine("kagi", "Kagi", search: "https://kagi.com/search?q=%s",
                                          suggestions: "https://kagi.com/api/autosuggest?q=%s")
    public static let google = SearchEngine("google", "Google", search: "https://www.google.com/search?q=%s",
                                            suggestions: "https://suggestqueries.google.com/complete/search?q=%s&client=firefox")
    public static let duckDuckGo = SearchEngine("duckDuckGo", "DuckDuckGo", search: "https://duckduckgo.com/?q=%s",
                                                suggestions: "https://duckduckgo.com/ac/?q=%s&type=list")
    public static let brave = SearchEngine("brave", "Brave Search", search: "https://search.brave.com/search?q=%s",
                                           suggestions: "https://search.brave.com/api/suggest?q=%s")
    public static let bing = SearchEngine("bing", "Bing", search: "https://www.bing.com/search?q=%s",
                                          suggestions: "https://api.bing.com/osjson.aspx?query=%s")
    public static let ecosia = SearchEngine("ecosia", "Ecosia", search: "https://www.ecosia.org/search?q=%s",
                                            suggestions: "https://ac.ecosia.org/autocomplete?q=%s&type=list")
    public static let qwant = SearchEngine("qwant", "Qwant", search: "https://www.qwant.com/?q=%s",
                                           suggestions: "https://api.qwant.com/v3/suggest?q=%s&client=opensearch")
    public static let startpage = SearchEngine("startpage", "Startpage", search: "https://www.startpage.com/sp/search?query=%s",
                                               suggestions: "https://www.startpage.com/osuggestions?q=%s")

    /// The engines every install offers, in the order Settings lists them.
    public static let builtIn = [kagi, google, duckDuckGo, brave, bing, ecosia, qwant, startpage]
    /// What a new install searches with: free, and it needs no account.
    public static let standard = duckDuckGo
    /// The engine Xenon suggests in settings. It is paid, so it is never chosen for the user.
    public static let recommended = kagi

    public var isBuiltIn: Bool { Self.builtIn.contains(self) }

    public func searchURL(for query: String) -> URL? { address(searchTemplate, for: query) }

    public func suggestionsURL(for typed: String) -> URL? {
        suggestionsTemplate.flatMap { address($0, for: typed) }
    }

    public static func suggestions(fromOpenSearch data: Data) -> [String] {
        let answer = try? JSONSerialization.jsonObject(with: data) as? [Any]
        return (answer?.dropFirst().first as? [Any])?.compactMap { $0 as? String } ?? []
    }
}

/// Kagi's own addresses, as its help pages document them. Kagi signs a browser in from a Session Link:
/// a search address that carries a login token.
public enum Kagi {
    /// Where an account's Session Link is copied from.
    public static let account = URL(string: "https://kagi.com/settings/user_details")!
    public static let signIn = URL(string: "https://kagi.com/signin")!
    public static let settings = URL(string: "https://kagi.com/settings")!

    private static func isKagi(_ url: URL) -> Bool {
        guard url.isHTTPOrHTTPS, let host = url.host?.lowercased() else { return false }
        return host == "kagi.com" || host.hasSuffix(".kagi.com")
    }

    /// The login token in a pasted Session Link, or the paste itself when it is only the token.
    public static func token(from pasted: String) -> String? {
        let text = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URL(string: text), url.scheme?.lowercased() == "https", isKagi(url) {
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
            return items?.first { $0.name == "token" }?.value.flatMap { $0.isEmpty ? nil : $0 }
        }
        let plain = !text.isEmpty && text.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) }
        return plain ? text : nil
    }

    /// A Kagi search or summary with the login token added, so that loading it signs the tab in.
    /// Every other address, and one that already carries a token, passes unchanged.
    public static func signedIn(_ url: URL, token: String?) -> URL {
        guard let token, url.host?.lowercased() == "kagi.com", url.scheme?.lowercased() == "https",
              url.path == "/search" || url.path.hasPrefix("/summarizer"),
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.queryItems?.contains(where: { $0.name == "token" }) != true else { return url }
        components.percentEncodedQueryItems = [URLQueryItem(name: "token", value: formValue(token))]
            + (components.percentEncodedQueryItems ?? [])
        return components.url ?? url
    }

    /// The address without its login token, for everything Xenon shows, shares or stores.
    public static func withoutToken(_ url: URL) -> URL {
        guard isKagi(url), var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let items = components.queryItems, items.contains(where: { $0.name == "token" }) else { return url }
        let kept = components.percentEncodedQueryItems?.filter { $0.name.removingPercentEncoding != "token" }
        components.percentEncodedQueryItems = kept?.isEmpty == true ? nil : kept
        return components.url ?? url
    }

    private static func tool(_ base: String, page: URL) -> URL? {
        guard page.isHTTPOrHTTPS else { return nil }
        return URL(string: base + formValue(page.absoluteString))
    }

    /// Kagi's Universal Summarizer for a page.
    public static func summary(of page: URL) -> URL? {
        tool("https://kagi.com/summarizer/index.html?url=", page: page)
    }

    /// Kagi Translate for a whole page, into the language Kagi picks for the browser.
    public static func translation(of page: URL) -> URL? {
        tool("https://translate.kagi.com/", page: page)
    }
}

/// A site the address field offers: the name it goes by and its front page.
public struct SiteSuggestion: Hashable, Identifiable, Sendable {
    public let name: String
    public let url: URL
    /// Whether the user has been to the site or saved it, as against a well-known site they have not.
    public let isOwn: Bool

    public var id: URL { url }
    /// The site's host as it is shown and completed, without a leading "www." and with a port of its own.
    public var host: String { AddressSuggestions.site(of: url) ?? "" }
}

/// What the address field offers while it is typed in.
public enum AddressSuggestions {
    fileprivate typealias OwnSites = (weights: [String: Double], fronts: [String: URL])

    /// One immutable library snapshot per revision and privacy context. Only the host index is shared
    /// across edits. A superseded edit must never publish a partially built index.
    public actor Library {
        private let visited: [HistoryEntry]
        private let bookmarks: [Bookmark]
        private let favorites: [QuickLink]
        private var index: OwnSites?

        public init(visited: [HistoryEntry], bookmarks: [Bookmark], favorites: [QuickLink]) {
            self.visited = visited
            self.bookmarks = bookmarks
            self.favorites = favorites
        }

        private func sites(at now: Date) -> OwnSites {
            if let index { return index }
            var saved = [URL]()
            for link in favorites {
                guard !Task.isCancelled else { return ([:], [:]) }
                if let url = BrowserAddressResolver.resolveSaved(link.address) { saved.append(url) }
            }
            let built = own(visited: visited, bookmarks: bookmarks, saved: saved, now: now)
            if !Task.isCancelled { index = built }
            return built
        }

        public nonisolated func rank(_ typed: String, excluding: @escaping @Sendable (URL) -> Bool = { _ in false })
            -> Task<LocalResults, Never> {
            Task.detached(priority: .userInitiated) { [self] in
                let now = Date()
                let index = await sites(at: now)
                return LocalResults(typed, visited: visited, bookmarks: bookmarks, index: index,
                                    now: now, excluding: excluding)
            }
        }
    }

    /// Shared by the address field and its suggestion page for the lifetime of one edit.
    public final class LocalResults: Sendable {
        public let typed: String
        public let sites: [SiteSuggestion]
        private let pages: [(title: String, url: URL, symbol: String)]

        public convenience init(_ typed: String, visited: [HistoryEntry], bookmarks: [Bookmark], favorites: [URL],
                                now: Date = Date(), excluding: (URL) -> Bool = { _ in false }) {
            self.init(typed, visited: visited, bookmarks: bookmarks,
                      index: own(visited: visited, bookmarks: bookmarks, saved: favorites, now: now),
                      now: now, excluding: excluding)
        }

        fileprivate init(_ typed: String, visited: [HistoryEntry], bookmarks: [Bookmark], index: OwnSites,
                         now: Date, excluding: (URL) -> Bool) {
            self.typed = typed
            sites = AddressSuggestions.sites(typed, index: index, limit: 6, excluding: excluding)
            // Keep room for the direct address, site tiles and open tabs removed at display time.
            // Bookmarks come first and shadow history even when only the older title matches.
            typealias Page = (title: String, url: URL, symbol: String, weight: Double)
            var seen = Set<URL>()
            let candidates = (0..<(bookmarks.count + visited.count)).lazy.map { i -> Page in
                if i < bookmarks.count {
                    let page = bookmarks[i]
                    return (page.title, page.url, "bookmark", .infinity)
                }
                let visit = visited[i - bookmarks.count]
                return (visit.title, visit.url, "clock", visit.weight(at: now))
            }
            pages = AddressSuggestions.matches(typed, in: candidates, limit: 20,
                                               orderedBy: { $0.weight > $1.weight },
                                               eligible: { !excluding($0.url) },
                                               unbeatable: { $0.weight == .infinity }) {
                guard seen.insert($0.url).inserted else { return [] }
                return [$0.title, $0.url.host ?? "", $0.url.absoluteString]
            }.map { ($0.title, $0.url, $0.symbol) }
        }

        public func pages(besides listed: Set<URL>) -> [(title: String, url: URL, symbol: String)] {
            Array(pages.lazy.filter { !listed.contains($0.url) }.prefix(6))
        }

        public var completion: (text: String, url: URL)? {
            for site in sites.prefix(3) {
                if let text = AddressSuggestions.completion(for: typed, hosts: [site.host]) {
                    return (text, site.url)
                }
            }
            return nil
        }
    }

    /// Keep the last answer from this provider visible while the next edit is in flight.
    public struct ProviderResults {
        private var providerHost: String?
        private var pending: UUID?
        private var accepted: [String] = []

        public init() {}

        public static func request(for typed: String, engine: SearchEngine, enabled: Bool, isPrivate: Bool) -> URL? {
            guard enabled, !isPrivate, typed.count >= 2 else { return nil }
            let input = typed.trimmingCharacters(in: .whitespacesAndNewlines)
            guard BangResolver.token(in: input) == nil else { return nil }
            // A scheme alone is enough, even when the rest of the pasted link is incomplete.
            if let colon = input.firstIndex(of: ":"), URLComponents(string: String(input[...colon]))?.scheme != nil {
                return nil
            }
            // Bare hosts can be searches. Only interpret punctuation as address parts on a direct destination.
            if let url = BrowserAddressResolver().directURL(from: input),
               !url.path.isEmpty || url.query != nil || url.fragment != nil || url.port != nil {
                return nil
            }
            return engine.suggestionsURL(for: typed)
        }

        @MainActor public static func fetch(_ url: URL?, using transport: @MainActor (URL) async throws -> (Data, URLResponse)) async -> [String] {
            guard let url, !Task.isCancelled else { return [] }
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return [] }
            guard !Task.isCancelled, let (data, response) = try? await transport(url),
                  let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return [] }
            return SearchEngine.suggestions(fromOpenSearch: data)
        }

        public mutating func begin(for url: URL?) -> UUID {
            let request = UUID()
            accepted = rows(for: url)
            providerHost = url?.host
            pending = url == nil ? nil : request
            return request
        }

        public mutating func receive(_ rows: [String], from request: UUID) {
            guard pending == request else { return }
            pending = nil
            accepted = rows
        }

        public func rows(for url: URL?) -> [String] {
            guard let providerHost, url?.host == providerHost else { return [] }
            return accepted
        }
    }

    /// The items every typed word starts a word of, best first: a text that starts with what was typed, then
    /// the rest in their given order. `texts` names an item's searchable texts, most telling first.
    public static func matches<Item>(_ typed: String, in items: some Sequence<Item>, limit: Int,
                                     orderedBy: ((Item, Item) -> Bool)? = nil,
                                     eligible: (Item) -> Bool = { _ in true },
                                     unbeatable: (Item) -> Bool = { _ in false },
                                     texts: (Item) -> [String]) -> [Item] {
        let words = typed.lowercased().split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty, limit > 0 else { return [] }
        let whole = words.joined(separator: " ")
        var best: [(leading: Bool, item: Item)] = []
        for item in items {
            guard !Task.isCancelled else { return [] }
            let candidates = texts(item).map { $0.lowercased() }
            guard words.allSatisfy({ word in candidates.contains { startsAWord(word, in: $0) } }) else { continue }
            let leading = candidates.contains { $0.hasPrefix(whole) }
            retain((leading, item), in: &best, limit: limit, eligible: eligible(item)) { a, b in
                a.leading != b.leading ? a.leading : orderedBy?(a.item, b.item) ?? false
            }
            if best.count == limit, let last = best.last, last.leading,
               orderedBy == nil || unbeatable(last.item) { break }
        }
        return best.map(\.item)
    }

    /// Insert after equal scores to preserve input order. Check privacy only for a contender,
    /// before it can displace any eligible result.
    private static func retain<Item>(_ item: Item, in best: inout [Item], limit: Int,
                                     eligible: @autoclosure () -> Bool, before: (Item, Item) -> Bool) {
        guard limit > 0, best.count < limit || before(item, best[best.count - 1]), eligible() else { return }
        if best.count == limit { best.removeLast() }
        let position = best.firstIndex { before(item, $0) } ?? best.endIndex
        best.insert(item, at: position)
    }

    /// Whether `start` begins the text or a word in it. A match after an ASCII letter or digit is the middle of
    /// a word; scripts written without spaces match anywhere.
    static func startsAWord(_ start: some StringProtocol, in text: String) -> Bool {
        var from = text.startIndex
        while let found = text.range(of: start, range: from..<text.endIndex) {
            guard found.lowerBound > text.startIndex else { return true }
            let before = text[text.index(before: found.lowerBound)]
            if !(before.isASCII && (before.isLetter || before.isNumber)) { return true }
            from = text.index(after: found.lowerBound)
        }
        return false
    }

    static func bare(_ host: String) -> String {
        DomainName.normalize(host) ?? host
    }

    /// What tells one site from another: the bare host, and its port where the address names one, since
    /// two ports on a host are two services.
    public static func site(of url: URL) -> String? {
        url.host.map { bare($0) + (url.port.map { ":\($0)" } ?? "") }
    }

    private static let names = Dictionary(WellKnownSites.all.map { ($0.host, $0.name) },
                                          uniquingKeysWith: { first, _ in first })

    /// The user's own sites: how much each counts, by how often and how lately it was visited, and its front
    /// page.
    private static func own(visited: [HistoryEntry], bookmarks: [Bookmark] = [], saved: [URL], now: Date) -> OwnSites {
        var weights: [String: Double] = [:], fronts: [String: URL] = [:]
        func count(_ url: URL, _ weight: Double) {
            guard url.isWebAddress, let scheme = url.scheme?.lowercased(),
                  let host = url.host, let site = site(of: url)
            else { return }
            weights[site, default: 0] += weight
            if fronts[site] == nil {
                fronts[site] = URL(string: scheme + "://" + host + (url.port.map { ":\($0)" } ?? "") + "/")
            }
        }
        // A saved site counts as five fresh visits.
        for page in bookmarks {
            guard !Task.isCancelled else { return ([:], [:]) }
            count(page.url, 5)
        }
        for url in saved {
            guard !Task.isCancelled else { return ([:], [:]) }
            count(url, 5)
        }
        for visit in visited {
            guard !Task.isCancelled else { return ([:], [:]) }
            count(visit.url, visit.weight(at: now))
        }
        return (weights, fronts)
    }

    /// The sites visited most, best first, each at its front page: what a favorite is most likely wanted for.
    public static func mostVisited(_ visited: [HistoryEntry], limit: Int, now: Date = Date()) -> [SiteSuggestion] {
        let (weights, fronts) = own(visited: visited, saved: [], now: now)
        return weights.sorted { ($1.value, $0.key) < ($0.value, $1.key) }.prefix(limit).compactMap { site, _ in
            fronts[site].map { SiteSuggestion(name: names[site] ?? site, url: $0, isOwn: true) }
        }
    }

    /// The sites a typed start points at, best first. A site matches when its host or its name starts with
    /// what was typed, or less well when a later part of either does. The user's own sites, `visited` and
    /// `saved`, lead by how often and how lately they were visited; well-known sites follow once two
    /// characters are typed.
    public static func sites(_ typed: String, visited: [HistoryEntry], saved: [URL], limit: Int,
                             now: Date = Date(), excluding: (URL) -> Bool = { _ in false }) -> [SiteSuggestion] {
        sites(typed, index: own(visited: visited, saved: saved, now: now), limit: limit, excluding: excluding)
    }

    private static func sites(_ typed: String, index: OwnSites, limit: Int,
                              excluding: (URL) -> Bool) -> [SiteSuggestion] {
        let start = typed.lowercased().trimmingCharacters(in: .whitespaces)
        guard !start.isEmpty, !Task.isCancelled else { return [] }
        let (weights, fronts) = index
        // 0 when the host or the name starts with what was typed, 1 when a later label or word does.
        func rank(host: String, name: String?) -> Int? {
            let name = name?.lowercased() ?? ""
            if host.hasPrefix(start) || name.hasPrefix(start) { return 0 }
            let site = host.split(separator: ".").dropLast().joined(separator: ".")
            return startsAWord(start, in: site) || startsAWord(start, in: name) ? 1 : nil
        }
        var found: [(rank: Int, weight: Double, host: String, site: SiteSuggestion)] = []
        func offer(_ site: SiteSuggestion, host: String, rank: Int, weight: Double) {
            retain((rank, weight, host, site), in: &found, limit: limit, eligible: !excluding(site.url)) {
                ($0.rank, -$0.weight, $0.host) < ($1.rank, -$1.weight, $1.host)
            }
        }
        for (host, weight) in weights {
            if Task.isCancelled { return [] }
            guard let rank = rank(host: host, name: names[host]), let front = fronts[host] else { continue }
            offer(SiteSuggestion(name: names[host] ?? host, url: front, isOwn: true), host: host, rank: rank, weight: weight)
        }
        if start.count >= 2 {
            for (place, known) in WellKnownSites.all.enumerated() {
                guard !Task.isCancelled else { return [] }
                guard weights[known.host] == nil else { continue }
                // A site kept under another's name, such as "open.spotify.com", is found by its name alone:
                // "open" and "store" are not what anyone calls it.
                let host = known.host.split(separator: ".").count > 2 ? "" : known.host
                guard let rank = rank(host: host, name: known.name),
                      let front = URL(string: "https://" + known.host + "/") else { continue }
                // Below every site of the user's own, in the list's order.
                offer(SiteSuggestion(name: known.name, url: front, isOwn: false),
                      host: known.host, rank: rank, weight: -Double(place) - 1)
            }
        }
        return found.map(\.site)
    }

    /// The rest of an address the user has started: the first of `hosts` that begins with what was typed,
    /// with or without its "www.", written the way it was typed. `nil` when nothing does.
    public static func completion(for typed: String, hosts: [String]) -> String? {
        let start = typed.lowercased()
        guard start.count >= 2, !start.contains(where: { $0.isWhitespace || $0 == "/" }) else { return nil }
        for host in hosts {
            let host = host.lowercased()
            for candidate in [host, bare(host)]
            where candidate.hasPrefix(start) && candidate.count > start.count {
                return typed + candidate.dropFirst(start.count)
            }
        }
        return nil
    }
}

/// A shortcut resolved entirely on-device. `key` is stored without the leading `!`.
public struct BangShortcut: Codable, Hashable, Identifiable, Sendable {
    /// How the query is written into the address.
    public enum Format: String, Codable, Sendable {
        case percentEncoded = "url_encode_placeholder"
        case plusForSpace = "url_encode_space_to_plus"
    }

    public let key: String
    /// Other keys for the same bang.
    public let aliases: [String]?
    public let name: String
    public let destinationTemplate: String
    /// What the bang opens without a query.
    public let homepage: URL
    /// `nil` percent-encodes the query. A list names everything the site wants, so an empty one leaves the query as typed.
    public let format: [Format]?
    public let category: String?

    public var id: String { key }

    /// A bang in a sentence. A line can end after "!", so a word joiner keeps the bang in one piece.
    public static func inText(_ key: String) -> String { "!\u{2060}" + key }

    /// Short names keep thousands of bangs small on disk. `scripts/third-party-bangs.js` writes them.
    private enum CodingKeys: String, CodingKey {
        case key = "k", aliases = "a", name = "n", destinationTemplate = "u", homepage = "h", format = "f", category = "c"
    }

    public init(key: String, aliases: [String]? = nil, name: String, destinationTemplate: String, homepage: URL,
                format: [Format]? = nil, category: String? = nil) {
        self.key = key
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "!"))
        self.aliases = aliases
        self.name = name
        self.destinationTemplate = destinationTemplate
        self.homepage = homepage
        self.format = format
        self.category = category
    }

    public func destination(for query: String) -> URL? {
        guard !query.isEmpty else { return homepage }
        let format = format ?? [.percentEncoded]
        let words = format.contains(.plusForSpace) ? query.components(separatedBy: " ") : [query]
        let value = words.map { format.contains(.percentEncoded) ? formValue($0) : $0 }.joined(separator: "+")
        return URL(string: destinationTemplate.replacingOccurrences(of: "{query}", with: value))
    }

    public static let defaults: [BangShortcut] = [
        BangShortcut(
            key: "kagi",
            name: "Kagi",
            destinationTemplate: "https://kagi.com/search?q={query}",
            homepage: URL(string: "https://kagi.com/")!
        ),
        BangShortcut(
            key: "g",
            name: "Google",
            destinationTemplate: "https://www.google.com/search?q={query}",
            homepage: URL(string: "https://www.google.com/")!
        ),
        BangShortcut(
            key: "ddg",
            name: "DuckDuckGo",
            destinationTemplate: "https://duckduckgo.com/?q={query}",
            homepage: URL(string: "https://duckduckgo.com/")!
        ),
        BangShortcut(
            key: "b",
            name: "Brave Search",
            destinationTemplate: "https://search.brave.com/search?q={query}",
            homepage: URL(string: "https://search.brave.com/")!
        ),
        BangShortcut(
            key: "w",
            name: "Wikipedia",
            destinationTemplate: "https://en.wikipedia.org/w/index.php?search={query}",
            homepage: URL(string: "https://en.wikipedia.org/")!
        ),
        BangShortcut(
            key: "yt",
            name: "YouTube",
            destinationTemplate: "https://www.youtube.com/results?search_query={query}",
            homepage: URL(string: "https://www.youtube.com/")!
        ),
        BangShortcut(
            key: "maps",
            name: "Apple Maps",
            destinationTemplate: "https://maps.apple.com/?q={query}",
            homepage: URL(string: "https://maps.apple.com/")!
        ),
        BangShortcut(
            key: "gh",
            name: "GitHub",
            destinationTemplate: "https://github.com/search?q={query}",
            homepage: URL(string: "https://github.com/")!
        )
    ]
}

public struct BangResolution: Equatable, Sendable {
    public let shortcut: BangShortcut
    public let query: String
    public let url: URL

    /// Never present credentials, fragments or private parameters from a saved template.
    /// Keep the actual path and the user's search field where they are safe to display.
    public func preview(of destination: URL) -> String? {
        let clean = PageError.sanitizeURL(destination)
        guard var parts = URLComponents(url: clean, resolvingAgainstBaseURL: false),
              parts.host?.isEmpty == false, parts.user == nil, parts.password == nil else { return nil }
        parts.fragment = nil
        let input = (query.removingPercentEncoding ?? query).lowercased()
        if input.contains("@") || input.contains("://") || input.contains("=") {
            parts.path = ""
            parts.query = nil
        } else if let items = parts.percentEncodedQueryItems {
            let shown = items.filter { item in
                let name = (item.name.removingPercentEncoding ?? item.name).lowercased()
                return BangShortcut.searchFields.contains(name)
                    && !query.isEmpty && item.value?.removingPercentEncoding == query
            }
            parts.percentEncodedQueryItems = shown.isEmpty ? nil : shown
        }
        return parts.string
    }
}

/// Finds a bang in the first word, then in the last. Unknown bangs deliberately return nil
/// so they can be sent to the selected search engine unchanged.
public struct BangResolver: Sendable {
    public let table: BangTable
    let bangs: BangPreferences

    public init(table: BangTable = .shared, bangs: BangPreferences = .init()) {
        self.table = table
        self.bangs = bangs
    }

    /// A user can also give just one alias its own destination.
    public subscript(key: String) -> BangShortcut? {
        let key = key.lowercased()
        if let custom = bangs.byKey[key] { return custom }
        guard let listed = table[key] else { return nil }
        if let override = bangs.byKey[listed.key] { return override }
        return bangs.removed.contains(listed.key) ? nil : listed
    }

    /// List only aliases that really open this row, including those inherited by an override.
    public func aliases(for bang: BangShortcut) -> [String] {
        guard let listed = table[bang.key], listed.key == bang.key else { return [] }
        return (listed.aliases ?? []).filter { self[$0]?.key == bang.key }
    }

    /// The spelling a person looked for wins. Otherwise teach the shortest available shortcut.
    public func displayKeys(for bang: BangShortcut, query: String, removed: Bool = false) -> (primary: String, others: String) {
        let all = [bang.key] + (removed ? bang.aliases ?? [] : aliases(for: bang))
        let input = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let typed = input.hasPrefix("!") ? String(input.dropFirst()) : input
        let match = input.hasPrefix("!") || input != bang.name.lowercased() ? all.first { $0.lowercased() == typed } : nil
        let primary = match ?? all.min { $0.count < $1.count } ?? bang.key
        let others = all.filter { $0 != primary }.map { "!" + $0 }.joined(separator: "  ")
        return ("!" + primary, others)
    }

    public var favorites: [BangShortcut] {
        var seen = Set<String>()
        return bangs.favorites.sorted().compactMap { key in
            guard let bang = self[key], seen.insert(bang.key).inserted else { return nil }
            return bang
        }
    }

    public var count: Int {
        let hidden = bangs.removed.union(bangs.byKey.keys).count { table[$0]?.key == $0 }
        return table.keys.count - hidden + bangs.byKey.count
    }

    init(shortcuts: [BangShortcut]) { self.init(table: BangTable(shortcuts)) }

    public func resolve(_ input: String) -> BangResolution? { Self.resolve(input) { self[$0] } }

    /// Return a slice of the original draft so filling a shortcut preserves the query verbatim.
    public static func token(in input: String) -> Substring? {
        let start = input.drop(while: \.isWhitespace)
        guard let end = start.lastIndex(where: { !$0.isWhitespace }) else { return nil }
        return candidates(in: start[...end]).first?.word
    }

    public static func filling(_ token: Substring, with trigger: String) -> String {
        let draft = token.base
        let after = draft[token.endIndex...]
        let space = after.isEmpty && draft[..<token.startIndex].allSatisfy(\.isWhitespace) ? " " : ""
        return draft.replacingCharacters(in: token.startIndex..<token.endIndex, with: trigger + space)
    }

    /// Include a lone ! and unknown shortcuts before checking the local catalog.
    private static func candidates(in text: Substring) -> [(word: Substring, rest: Substring)] {
        let first = text.prefix { !$0.isWhitespace }
        var words = [(word: first, rest: text[first.endIndex...])]
        if let space = text.lastIndex(where: \.isWhitespace) {
            words.append((text[text.index(after: space)...], text[..<space]))
        }
        return words.filter { $0.word.first == "!" }
    }

    static func resolve(_ input: String, lookup: (String) -> BangShortcut?) -> BangResolution? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        for (word, rest) in candidates(in: text[...]) where word.count > 1 {
            let query = rest.trimmingCharacters(in: .whitespacesAndNewlines)
            if let shortcut = lookup(word.dropFirst().lowercased()), let url = shortcut.destination(for: query) {
                return BangResolution(shortcut: shortcut, query: query, url: url)
            }
        }
        return nil
    }
}

public struct ResolvedAddress: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case direct
        case search(query: String, engine: SearchEngine)
        case bang(key: String, query: String)
    }

    public let url: URL
    public let kind: Kind
}

/// Converts omnibox text into a URL, prioritizing local bangs, then navigable
/// host names, and finally the selected search engine.
public struct BrowserAddressResolver: Sendable {
    public let searchEngine: SearchEngine
    public let bangResolver: BangResolver
    var suffixes = PublicSuffixList.bundled
    private var savedLink = false

    /// A saved link keeps to the built-in bangs, so it opens the same page before and after the list is read.
    public init(searchEngine: SearchEngine = .standard, savedLink: Bool = false, bangs: BangPreferences = .init()) {
        self.init(searchEngine: searchEngine,
                  bangResolver: BangResolver(table: savedLink ? .builtIn : .shared, bangs: savedLink ? .init() : bangs))
        self.savedLink = savedLink
    }

    init(searchEngine: SearchEngine = .standard, bangResolver: BangResolver) {
        self.searchEngine = searchEngine
        self.bangResolver = bangResolver
    }

    public func resolve(_ input: String) -> URL? {
        resolveDetailed(input)?.url
    }

    /// Only the address field may opt in. Neither the destination nor its history needs the password.
    public static func signInAddress(_ input: String) -> (url: URL, user: String, password: String)? {
        guard let parts = signInComponents(input), !input.contains(where: \.isWhitespace),
              let user = parts.user, !user.isEmpty, let password = parts.password, !password.isEmpty,
              let address = parts.url, address.isWebAddress,
              var clean = URLComponents(appLink: address) else { return nil }
        if clean.path.isEmpty { clean.path = "/" }
        guard let url = clean.url else { return nil }
        return (url, user, password)
    }

    /// The stable destination of a saved favorite, including one that stores a query.
    public static func resolveSaved(_ input: String, preferences: BrowserPreferences = BrowserPreferences()) -> URL? {
        BrowserAddressResolver(searchEngine: preferences.searchEngine, savedLink: true).resolve(input)
    }

    public func resolveDetailed(_ input: String, allowSearch: Bool = true) -> ResolvedAddress? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if let bang = bangResolver.resolve(trimmed) {
            return ResolvedAddress(
                url: bang.url,
                kind: .bang(key: bang.shortcut.key, query: bang.query)
            )
        }

        if let url = directURL(from: trimmed) {
            return ResolvedAddress(url: url, kind: .direct)
        }

        guard allowSearch, let url = searchEngine.searchURL(for: trimmed) else { return nil }
        return ResolvedAddress(
            url: url,
            kind: .search(query: trimmed, engine: searchEngine)
        )
    }

    fileprivate func directURL(from input: String) -> URL? {
        guard !input.contains(where: { $0.isWhitespace }) else { return nil }

        if input.caseInsensitiveCompare("about:blank") == .orderedSame {
            return URL(string: "about:blank")
        }

        // Only treat the prefix as an explicit scheme when it uses the standard
        // scheme separator. This avoids mistaking `localhost:8080` for a custom
        // `localhost` URL scheme.
        let prefix = input.prefix { !"/?#".contains($0) }
        if prefix.last == ":", input.dropFirst(prefix.count).hasPrefix("//"),
           let components = URLComponents(string: input) {
            guard components.user == nil, components.password == nil,
                  let url = components.url, url.isWebAddress else { return nil }
            return url
        }

        // An @ in schemeless input is much more likely an email/search than a URL
        // containing credentials.
        guard !prefix.contains("@"),
              let components = URLComponents(string: "https://\(input)"),
              let host = components.host,
              looksLikeHost(host, hasPort: components.port != nil) else {
            return nil
        }
        return components.url
    }

    private func looksLikeHost(_ host: String, hasPort: Bool) -> Bool {
        let normalized = host.lowercased()
        if normalized == "localhost" { return true }
        if normalized.contains(":") { return true } // IPv6 literal

        let labels = normalized.split(separator: ".", omittingEmptySubsequences: false)
        if labels.count == 4,
           labels.allSatisfy({ label in
               guard let byte = UInt8(label) else { return false }
               return String(byte) == label || label == "0"
           }) {
            return true
        }

        guard labels.allSatisfy({ label in
            !label.isEmpty && label.first != "-" && label.last != "-"
                && label.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" }
        }) else { return false }

        // Persisted text represents both sites and searches. Keep the original
        // interpretation independent of launch timing and future list updates.
        // Without a letter, the text is a ratio or a time such as 16:9 or 12:30, not a host and port.
        if !savedLink && hasPort && normalized.contains(where: \.isLetter) { return true }
        guard labels.count >= 2, let ending = labels.last else { return false }
        guard !savedLink, let list = suffixes.current else {
            return ending.count >= 2 && ending.contains(where: \Character.isLetter)
        }
        switch ending {
        case "local", "lan", "internal", "localhost": return true
        default: return normalized.isHost(within: "home.arpa") || list.suffix(of: normalized) != nil
        }
    }
}

public extension String {
    /// Whether this host is `domain` or one of its subdomains, as a cookie's or a site data record's domain
    /// covers it. Case and a leading dot on the domain are ignored.
    func isHost(within domain: String) -> Bool {
        let host = lowercased()
        let domain = domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return !domain.isEmpty && (host == domain || host.hasSuffix("." + domain))
    }
}

extension BrowserPreferences {
    /// A new engine becomes selected. Editing a different one leaves the selection alone.
    public mutating func saveSearchEngine(_ engine: SearchEngine) {
        if let place = customSearchEngines.firstIndex(where: { $0.id == engine.id }) {
            customSearchEngines[place] = engine
        } else {
            searchEngine = engine
        }
    }

    public mutating func removeSearchEngines(at offsets: IndexSet) {
        for index in offsets.reversed() { customSearchEngines.remove(at: index) }
    }
}

/// An immutable snapshot of an unlocked tab in the same browsing mode.
public struct OpenTabCandidate: Identifiable, Sendable {
    public let id: UUID
    public let title: String
    public let displayHost: String?
    public let url: URL?

    public init(id: UUID, title: String, displayHost: String?, url: URL?) {
        self.id = id
        self.title = title
        self.displayHost = displayHost
        self.url = url
    }

    @concurrent public static func suggestions(in tabs: [Self], matching typed: String?,
                                               excluding: @Sendable (URL) -> Bool) async -> [Self] {
        func eligible(_ tab: Self) -> Bool {
            guard let url = tab.url else { return false }
            return !excluding(url)
        }
        guard let typed else { return tabs.filter(eligible) }
        return AddressSuggestions.matches(typed, in: tabs, limit: 3, eligible: eligible) {
            [$0.title, $0.displayHost ?? "", $0.url?.absoluteString ?? ""]
        }
    }
}

/// Compose already-ranked results. Never start another library ranking while laying out the page.
public struct AddressSuggestionSections {
    public let bang: Substring?
    public let address: URL?
    public let sites: [SiteSuggestion]
    public let tabs: [OpenTabCandidate]
    public let pages: [(title: String, url: URL, symbol: String)]
    public let searches: [(query: String, past: Bool)]

    public init(typed: String, engine: SearchEngine, local: AddressSuggestions.LocalResults?,
                openTabs: [OpenTabCandidate], pastSearches: [String], provider: [String]) {
        bang = BangResolver.token(in: typed)
        if bang != nil {
            address = nil
            sites = []
            tabs = []
            pages = []
            searches = []
            return
        }
        let resolved = BrowserAddressResolver(searchEngine: engine).resolveDetailed(typed)
        let direct = resolved?.kind == .direct ? resolved?.url : nil
        address = direct
        sites = local?.sites.filter { $0.url != direct } ?? []
        tabs = openTabs
        let listed = Set(sites.map(\.url) + tabs.compactMap(\.url) + [direct].compactMap { $0 })
        pages = local?.pages(besides: listed) ?? []

        guard resolved != nil else { searches = []; return }
        let start = typed.trimmingCharacters(in: .whitespaces)
        let recalled = AddressSuggestions.matches(typed, in: pastSearches, limit: 2) { [$0] }
        var found = direct == nil ? [(query: start, past: false)] : []
        for query in recalled + provider where query.caseInsensitiveCompare(start) != .orderedSame
            && !found.contains(where: { $0.query.caseInsensitiveCompare(query) == .orderedSame }) {
            found.append((query, recalled.contains(query)))
        }
        searches = Array(found.prefix(6))
    }
}
