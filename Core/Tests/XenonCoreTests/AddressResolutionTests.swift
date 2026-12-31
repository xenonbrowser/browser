import Foundation
import Observation
import Testing
@testable import XenonCore

@Suite("Address resolution")
struct AddressResolutionTests {
    @Test func shortEditsKeepOnlyTwentyEligiblePages() throws {
        let root = try #require(URL(string: "https://example.org/"))
        let bookmarks = (0..<10_000).map { Bookmark(title: "Page", url: root.appending(path: String($0))) }
        var checked = 0
        let local = AddressSuggestions.LocalResults("h", visited: [], bookmarks: bookmarks, favorites: []) { url in
            checked += 1
            return url == bookmarks[0].url || url == bookmarks[1].url
        }
        #expect(checked == 22)
        #expect(local.pages(besides: []).map(\.url) == bookmarks[2..<8].map(\.url))
        let listed = Set(bookmarks[2..<21].map(\.url))
        #expect(local.pages(besides: listed).map(\.url) == [bookmarks[21].url])
    }

    @available(iOS 26, macOS 26, *)
    @Test @MainActor func rapidEditsSendOnlyTheLastSuggestionRequest() async throws {
        let urls = try ["ca", "cat", "cats"].map { query in
            try #require(SearchEngine.duckDuckGo.suggestionsURL(for: query))
        }
        var requests = [URL]()
        // Start each edit up to its first suspension, then replace it before the main actor yields.
        var pending = [Task<[String], Never>]()
        for url in urls {
            pending.last?.cancel()
            pending.append(Task.immediate { @MainActor in
                await AddressSuggestions.ProviderResults.fetch(url) { request in
                    requests.append(request)
                    throw URLError(.notConnectedToInternet)
                }
            })
        }
        for task in pending { _ = await task.value }
        #expect(requests == [urls[2]])
    }

    @Test func sectionsPrioritizeOpenTabsAndDeduplicateRecalledAndRemoteSearches() throws {
        let url = try #require(URL(string: "https://example.org/guide"))
        let tab = OpenTabCandidate(id: UUID(), title: "Guide", displayHost: "example.org", url: url)
        let local = AddressSuggestions.LocalResults("guide", visited: [], bookmarks: [.init(title: "Guide", url: url)],
                                                    favorites: [])
        #expect(local.pages(besides: []).map(\.url) == [url])
        let sections = AddressSuggestionSections(typed: "guide", engine: .standard, local: local, openTabs: [tab],
                                                 pastSearches: ["guide book"], provider: ["Guide", "Guide Book", "guide dog"])
        #expect(sections.tabs.map(\.id) == [tab.id])
        #expect(sections.pages.isEmpty)
        #expect(sections.searches.map(\.query) == ["guide", "guide book", "guide dog"])
        #expect(sections.searches.map(\.past) == [false, true, false])
        let saved = url.appending(path: "saved")
        let visited = url.appending(path: "visited")
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let matches = AddressSuggestions.LocalResults(url.absoluteString,
            visited: [.init(title: "Visited", url: visited, lastVisitedAt: now)],
            bookmarks: [.init(title: "Guide", url: url), .init(title: "Saved", url: saved)], favorites: [], now: now)
        let open = OpenTabCandidate(id: UUID(), title: "Open", displayHost: "example.org", url: url.appending(path: "open"))
        let direct = AddressSuggestionSections(typed: url.absoluteString, engine: .standard, local: matches,
                                               openTabs: [open], pastSearches: [], provider: [])
        #expect(direct.address == url && direct.searches.isEmpty)
        #expect(direct.tabs.map(\.id) == [open.id])
        #expect(direct.pages.map(\.url) == [saved, visited])
    }

    @Test func suggestionRequestsSkipAddressesAndResumeForSearches() throws {
        let custom = try #require(SearchEngine(name: "Find", searchTemplate: "find.example/?q=%s",
                                               suggestionsTemplate: "find.example/suggest?q=%s"))
        for engine in SearchEngine.builtIn + [custom] {
            func request(_ text: String) -> URL? {
                AddressSuggestions.ProviderResults.request(for: text, engine: engine, enabled: true, isPrivate: false)
            }
            for address in ["https://example.com", " https://user@example.com/reset?code=abc\n",
                            "file:///private/note", "mailto:person@example.com", "custom+app:secret",
                            "example.com/", "example.com/share", "example.com?key=abc", "example.com#secret",
                            "127.0.0.1:8080", "!", "! news", "news !", "!sr news", "news !sr",
                            "  !unknown\tnews ", "news\u{2003}!unknown  "] {
                #expect(request(address) == nil)
            }
            for search in ["cats", "where is the moon?", "example.com", "and/or", "what is 16:9",
                           "news!", "wow! cats", "news !sr today"] {
                #expect(request(search) != nil)
            }
        }
    }

    @Test @MainActor func suggestionTransportHonorsPrivacyAndRecoversWithoutChangingSchemes() async {
        typealias Provider = AddressSuggestions.ProviderResults
        var requests = [URL]()
        func rows(enabled: Bool, isPrivate: Bool) async -> [String] {
            let url = Provider.request(for: "cats", engine: .duckDuckGo, enabled: enabled, isPrivate: isPrivate)
            return await Provider.fetch(url) { url in
                requests.append(url)
                switch requests.count {
                case 1: throw URLError(.notConnectedToInternet)
                case 2: throw URLError(.serverCertificateUntrusted)
                default:
                    let data = Data(#"["cats",["cats in space"]]"#.utf8)
                    return (data, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
                }
            }
        }
        #expect(await rows(enabled: true, isPrivate: true).isEmpty)
        #expect(await rows(enabled: false, isPrivate: false).isEmpty)
        #expect(requests.isEmpty)
        #expect(await rows(enabled: true, isPrivate: false).isEmpty)
        #expect(await rows(enabled: true, isPrivate: false).isEmpty)
        #expect(await rows(enabled: true, isPrivate: false) == ["cats in space"])
        #expect(requests.map(\.scheme) == ["https", "https", "https"])
    }

    @Test func providerRowsStayVisibleUntilTheNextAnswer() throws {
        let first = try #require(SearchEngine.duckDuckGo.suggestionsURL(for: "cat"))
        let second = try #require(SearchEngine.duckDuckGo.suggestionsURL(for: "cats"))
        var results = AddressSuggestions.ProviderResults()
        let request = results.begin(for: first)
        results.receive(["cat videos"], from: request)

        // SwiftUI reads the new edit before its task starts.
        #expect(results.rows(for: second) == ["cat videos"])
        let next = results.begin(for: second)
        #expect(results.rows(for: second) == ["cat videos"])
        results.receive(["cats in space"], from: next)
        #expect(results.rows(for: second) == ["cats in space"])
        let retry = results.begin(for: first)
        results.receive([], from: retry)
        #expect(results.rows(for: first).isEmpty)
    }

    @Test(arguments: ["cats", "c", "!sr cats", "cats !"])
    @MainActor func leavingTheProviderDiscardsRowsAndPendingAnswers(edit: String) async throws {
        typealias Provider = AddressSuggestions.ProviderResults
        let url = try #require(Provider.request(for: "cats", engine: .google, enabled: true, isPrivate: false))
        let switchEngine = edit == "cats"
        let next = Provider.request(for: edit, engine: switchEngine ? .duckDuckGo : .google, enabled: true, isPrivate: false)
        var results = Provider()
        let request = results.begin(for: url)
        results.receive(["cat videos"], from: request)
        let pending = results.begin(for: url)
        #expect(results.rows(for: next).isEmpty)
        let current = results.begin(for: next)
        results.receive(["late"], from: pending)
        #expect(results.rows(for: url).isEmpty)
        var sent = [URL]()
        let rows = await Provider.fetch(next) { request in
            sent.append(request)
            throw URLError(.notConnectedToInternet)
        }
        let expected = switchEngine ? [try #require(next)] : []
        #expect(sent == expected)
        results.receive(rows, from: current)
        let resumed = results.begin(for: url)
        #expect(results.rows(for: url).isEmpty)
        results.receive(["cats again"], from: resumed)
        #expect(results.rows(for: url) == ["cats again"])
    }

    @Test func anOlderAnswerCannotReplaceTheCurrentRequestsResult() throws {
        let url = try #require(SearchEngine.duckDuckGo.suggestionsURL(for: "cats"))
        var results = AddressSuggestions.ProviderResults()
        let older = results.begin(for: url)
        let current = results.begin(for: url)
        results.receive(["cats in space"], from: current)
        results.receive(["cats in hats"], from: older)
        #expect(results.rows(for: url) == ["cats in space"])
    }

    @Test(arguments: [
        ("example.com", "example.com", true), ("www.Example.com", ".example.com", true),
        ("badexample.com", "example.com", false), ("example.com", "www.example.com", false), ("example.com", "", false),
    ])
    func hostIsWithinItsDomainAndSubdomainsOnly(_ host: String, _ domain: String, _ within: Bool) {
        #expect(host.isHost(within: domain) == within)
    }

    @Test func emptyInputHasNoDestination() {
        #expect(BrowserAddressResolver().resolve("  \n ") == nil)
    }

    @Test func explicitHTTPSURLIsPreserved() {
        let result = BrowserAddressResolver().resolveDetailed("https://example.com/path?q=one")
        #expect(result?.url.absoluteString == "https://example.com/path?q=one")
        #expect(result?.kind == .direct)
    }

    @Test func schemelessDomainGetsHTTPS() {
        for input in ["example.com/@alice", "example.com/redirect?next=https://example.org/"] {
            #expect(BrowserAddressResolver().resolve(input)?.absoluteString == "https://" + input)
        }
        #expect(
            BrowserAddressResolver().resolve("example.com/articles/1")?.absoluteString
                == "https://example.com/articles/1"
        )
    }

    @Test func localhostAndIPAddressesAreNavigable() {
        #expect(
            BrowserAddressResolver().resolve("localhost:8080/health")?.absoluteString
                == "https://localhost:8080/health"
        )
        #expect(
            BrowserAddressResolver().resolve("192.168.1.8:3000")?.absoluteString
                == "https://192.168.1.8:3000"
        )
    }

    @Test func invalidNumericAddressBecomesSearch() {
        let result = BrowserAddressResolver().resolveDetailed("999.999.999.999")
        #expect(result?.kind == .search(query: "999.999.999.999", engine: .standard))
    }

    private static var listURL: URL? {
        #if SWIFT_PACKAGE
        URL(filePath: #filePath).appending(path: "../../../../node_modules/public-suffix-list/public_suffix_list.dat").standardized
        #else
        Bundle.main.url(forResource: "public_suffix_list", withExtension: "dat")
        #endif
    }

    #if SWIFT_PACKAGE
    private static let installed = PublicSuffixList.Source()
    private static let loading = installed.load { listURL }
    #endif

    private func readyResolver() async throws -> BrowserAddressResolver {
        #if SWIFT_PACKAGE
        var resolver = BrowserAddressResolver(searchEngine: .duckDuckGo)
        resolver.suffixes = Self.installed
        await Self.loading.value
        #else
        let resolver = BrowserAddressResolver(searchEngine: .duckDuckGo)
        await PublicSuffixList.loading.value
        #endif
        _ = try #require(resolver.suffixes.current)
        return resolver
    }

    @Test func resolutionDoesNotWaitForTheList() async {
        let gate = AsyncStream<URL>.makeStream()
        var resolver = BrowserAddressResolver()
        resolver.suffixes = PublicSuffixList.Source()
        let loading = resolver.suffixes.load {
            var iterator = gate.stream.makeAsyncIterator()
            return await iterator.next()
        }
        await confirmation("Refresh the displayed address suggestion when the list arrives") { refresh in
            let kind = withObservationTracking {
                resolver.resolveDetailed("notes.txt")?.kind
            } onChange: { refresh() }
            #expect(kind == .direct)
            if let url = Self.listURL { gate.continuation.yield(url) }
            gate.continuation.finish()
            await loading.value
        }
        #expect(resolver.resolveDetailed("notes.txt")?.kind == .search(query: "notes.txt", engine: .standard))
    }

    #if !SWIFT_PACKAGE
    @Test func savedSitesKeepTheirDestinationAfterLaunch() async throws {
        let resolver = try await readyResolver()
        let site = "intranet.corp"
        #expect(resolver.resolveDetailed(site)?.kind == .search(query: site, engine: .duckDuckGo))
        #expect(BrowserAddressResolver.resolveSaved(site)?.absoluteString == "https://intranet.corp")
        #expect(BrowserAddressResolver.resolveSaved("planets:8080")?.host == "duckduckgo.com")
    }
    #endif

    @Test func resolversShareTheParsedList() async throws {
        let first = try await readyResolver()
        let second = try await readyResolver()
        #expect(first.suffixes.current === second.suffixes.current)
    }

    // publicsuffix/list tests/test_psl.txt, including the exception below each wildcard.
    @Test(arguments: [
        ("www.example.com", "com"), ("a.b.example.uk.com", "uk.com"), ("foo.github.io", "github.io"),
        ("b.test.ck", "test.ck"), ("www.www.ck", "ck"),
        ("b.c.kobe.jp", "c.kobe.jp"), ("www.city.kobe.jp", "kobe.jp"),
    ])
    func longestListedSuffix(_ host: String, _ suffix: String) async throws {
        let resolver = try await readyResolver()
        #expect(resolver.suffixes.current?.suffix(of: host) == Substring(suffix))
    }

    @Test(arguments: [
        "example.com", "bbc.co.uk", "foo.github.io", "xn--85x722f.xn--fiqs8s", "example.zip",
        "nas.local", "router.lan:8080", "router.lan", "nas.home.arpa", "build.internal", "site.localhost",
        "localhost", "localhost:3000", "build:8080", "build.corp:8080", "example.com:8443",
        "192.168.1.1", "192.168.1.1:8080", "[::1]", "[::1]:8080",
        "http://build.corp", "https://notes.txt", "http://16:9", "https://16:9"
    ])
    func knownOrExplicitAddressesStayDirect(_ input: String) async throws {
        let resolver = try await readyResolver()
        #expect(resolver.resolveDetailed(input)?.kind == .direct)
    }

    @Test(arguments: ["notes.txt", "index.js", "main.swift", "config.json", "16:9", "4:3", "12:30"])
    func fileNamesRatiosAndTimesUseSelectedSearchEngine(_ input: String) async throws {
        let resolver = try await readyResolver()
        let result = try #require(resolver.resolveDetailed(input))
        #expect(result.kind == .search(query: input, engine: .duckDuckGo))
        #expect(result.url.host == "duckduckgo.com")
        #expect(URLComponents(url: result.url, resolvingAgainstBaseURL: false)?.queryItems?.first?.value == input)
    }

    @Test func wordsAndEmailsBecomeSearches() throws {
        let resolver = BrowserAddressResolver(searchEngine: .duckDuckGo)
        let words = try #require(resolver.resolveDetailed("xenon browser ios"))
        let email = resolver.resolveDetailed("hello@example.com")

        #expect(words.kind == .search(query: "xenon browser ios", engine: .duckDuckGo))
        #expect(
            URLComponents(url: words.url, resolvingAgainstBaseURL: false)?.queryItems?.first?.value
                == "xenon browser ios"
        )
        #expect(email?.kind == .search(query: "hello@example.com", engine: .duckDuckGo))
        for contact in ["contact: alice@example.com", "mailto:alice@example.com"] {
            #expect(resolver.resolveDetailed(contact)?.kind == .search(query: contact, engine: .duckDuckGo))
        }
    }

    @Test(arguments: ["javascript:alert(1)", "https://", "http:///test", "https://:8080"])
    func unsupportedSchemesAndMissingHostsBecomeSearches(_ input: String) {
        let result = BrowserAddressResolver().resolveDetailed(input)
        #expect(result?.kind == .search(query: input, engine: .standard))
    }

    @Test func pastedCredentialsNeverNavigateOrReachSearch() {
        let resolver = BrowserAddressResolver()
        for input in ["https://bank.com@other.example/", "http://user:pass@example.com/", "https://@example.com/",
                      "user:pass@example.com/", "name+tag:p%40ss@example.com/"] {
            #expect(resolver.resolveDetailed(input) == nil)
            let sections = AddressSuggestionSections(typed: input, engine: .standard, local: nil,
                                                     openTabs: [], pastSearches: [], provider: [])
            #expect(sections.searches.isEmpty)
            #expect(SearchEngine.standard.suggestionsURL(for: input) == nil)
        }
        let page = "https://example.com/@name?to=a@b"
        #expect(resolver.resolve(page)?.absoluteString == page)
    }

    @Test func aboutBlankIsAllowed() {
        #expect(BrowserAddressResolver().resolve("about:blank")?.absoluteString == "about:blank")
    }

    @Test func knownBangIsResolvedLocallyAndCaseInsensitively() throws {
        let result = try #require(BrowserAddressResolver().resolveDetailed("!YT swift concurrency"))
        #expect(result.kind == .bang(key: "yt", query: "swift concurrency"))
        #expect(result.url.host == "www.youtube.com")
        #expect(
            URLComponents(url: result.url, resolvingAgainstBaseURL: false)?.queryItems?.first?.value
                == "swift concurrency"
        )
    }

    @Test func bangQueryCannotInjectAnotherParameter() throws {
        let result = try #require(BrowserAddressResolver().resolve("!g cats&safe=off"))
        let components = URLComponents(url: result, resolvingAgainstBaseURL: false)
        #expect(components?.queryItems?.count == 1)
        #expect(components?.queryItems?.first?.value == "cats&safe=off")
    }

    @Test func allSearchProvidersRoundTripQueryAsOneItem() throws {
        let query = "C++ & x=5% + %2B"
        for engine in SearchEngine.builtIn {
            for url in [try #require(engine.searchURL(for: query)), try #require(engine.suggestionsURL(for: query))] {
                #expect(url.scheme == "https")
                let encoded = try #require(url.query(percentEncoded: true))
                let values = encoded.split(separator: "&").compactMap { pair -> String? in
                    let fields = pair.split(separator: "=", maxSplits: 1)
                    guard fields.count == 2, fields[0] == "q" || fields[0] == "query" else { return nil }
                    return fields[1].replacingOccurrences(of: "+", with: " ").removingPercentEncoding
                }
                #expect(values == [query])
            }
        }
    }

    @Test func suggestionsAreReadFromTheOpenSearchAnswer() {
        let answer = Data(#"["fo", ["fox", "food near me"], [], {"extra": 1}]"#.utf8)
        #expect(SearchEngine.suggestions(fromOpenSearch: answer) == ["fox", "food near me"])
        #expect(SearchEngine.suggestions(fromOpenSearch: Data("<html>".utf8)).isEmpty)
    }

    @Test func typedWordsFindItemsAndPrefixesLead() {
        let pages = [("Swift forums", "forums.swift.org"), ("Apple", "apple.com/swift"), ("News", "example.com")]
        let found = AddressSuggestions.matches("swift", in: pages, limit: 5) { [$0.0, $0.1] }
        #expect(found.map(\.0) == ["Swift forums", "Apple"])
        // Every word has to appear, in any of the texts.
        #expect(AddressSuggestions.matches("apple swift", in: pages, limit: 5) { [$0.0, $0.1] }.map(\.0) == ["Apple"])
        #expect(AddressSuggestions.matches("swift", in: pages, limit: 1) { [$0.0, $0.1] }.count == 1)
        #expect(AddressSuggestions.matches("  ", in: pages, limit: 5) { [$0.0, $0.1] }.isEmpty)
    }

    @Test func aTypedWordMatchesTheStartOfAWordNotItsMiddle() {
        let pages = [("Renewables", "energy.example"), ("What's new", "example.com/news")]
        #expect(AddressSuggestions.matches("new", in: pages, limit: 5) { [$0.0, $0.1] }.map(\.0) == ["What's new"])
        // A script written without spaces has no word starts to hold out for.
        #expect(AddressSuggestions.matches("京", in: [("東京", "tokyo.example")], limit: 5) { [$0.0, $0.1] }.count == 1)
    }

    @Test func sitesTheUserVisitsLeadWellKnownOnesAndFrequentOnesLeadRareOnes() {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        func visit(_ address: String, count: Int, daysAgo: Double) -> HistoryEntry {
            HistoryEntry(title: address, url: URL(string: address)!,
                         lastVisitedAt: now.addingTimeInterval(-daysAgo * 86_400), visitCount: count)
        }
        let visited = [visit("https://wiki.example/page", count: 1, daysAgo: 0),
                       visit("https://www.wikihow.test/a", count: 9, daysAgo: 1),
                       visit("https://www.wikihow.test/b", count: 9, daysAgo: 1),
                       visit("https://old.wikis.test/", count: 50, daysAgo: 400)]
        let sites = AddressSuggestions.sites("wiki", visited: visited, saved: [], limit: 5, now: now)
        // The user's own by visits and recency, then well-known ones, then sites where a later part matches.
        // A site is listed once, at its front page.
        #expect(sites.map(\.host) == ["wikihow.test", "wiki.example", "wikipedia.org", "commons.wikimedia.org",
                                      "old.wikis.test"])
        #expect(sites.first?.url == URL(string: "https://www.wikihow.test/"))
        #expect(sites[2].name == "Wikipedia")
        #expect(sites.map(\.isOwn) == [true, true, false, false, true])
        // A saved site outweighs one visited once, and a name finds a site its host does not spell.
        let saved = AddressSuggestions.sites("wiki", visited: [visited[0]], saved: [URL(string: "https://wikis.test/a")!],
                                             limit: 2, now: now)
        #expect(saved.map(\.host) == ["wikis.test", "wiki.example"])
        #expect(AddressSuggestions.sites("hacker n", visited: [], saved: [], limit: 3, now: now).map(\.host)
                == ["news.ycombinator.com"])
        // Hidden favorites must not fill the six slots ahead of a permitted completion.
        let hidden = (1...6).map { URL(string: "https://wiki\($0).example/")! }
        let allowed = URL(string: "https://wiki7.test/")!
        let local = AddressSuggestions.LocalResults("wiki", visited: [], bookmarks: [],
                                                    favorites: hidden + [allowed], now: now) {
            $0.host?.isHost(within: "example") == true
        }
        #expect(local.completion?.url == allowed)
        // Two ports on a host are two sites, each opened at its own port.
        let ported = AddressSuggestions.sites("local", visited: [visit("http://localhost:8080/admin", count: 2, daysAgo: 0),
                                                                 visit("http://localhost:3000/", count: 1, daysAgo: 0)],
                                              saved: [], limit: 3, now: now)
        #expect(ported.map(\.url) == [URL(string: "http://localhost:8080/")!, URL(string: "http://localhost:3000/")!])
        #expect(ported.map(\.host) == ["localhost:8080", "localhost:3000"])
        // A well-known site kept under a subdomain is found by its name, not by the subdomain.
        #expect(AddressSuggestions.sites("store", visited: [], saved: [], limit: 3, now: now).isEmpty)
        // One letter offers only the user's own sites; nothing typed offers none.
        #expect(AddressSuggestions.sites("w", visited: [], saved: [], limit: 3, now: now).isEmpty)
        #expect(AddressSuggestions.sites(" ", visited: visited, saved: [], limit: 3, now: now).isEmpty)
    }

    @Test func theSitesVisitedMostAreOfferedAtTheirFrontPages() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func visit(_ address: String, count: Int, daysAgo: Double) -> HistoryEntry {
            HistoryEntry(title: "", url: URL(string: address)!, lastVisitedAt: now.addingTimeInterval(-daysAgo * 86_400),
                         visitCount: count)
        }
        // A site's pages count together, and a visit long ago counts for little.
        let visited = [visit("https://old.test/", count: 30, daysAgo: 400),
                       visit("https://news.ycombinator.com/item?id=1", count: 3, daysAgo: 0),
                       visit("https://news.ycombinator.com/newest", count: 3, daysAgo: 0),
                       visit("https://www.blog.test/post", count: 4, daysAgo: 0),
                       visit("about:blank", count: 99, daysAgo: 0)]
        let sites = AddressSuggestions.mostVisited(visited, limit: 2, now: now)
        #expect(sites.map(\.url) == [URL(string: "https://news.ycombinator.com/")!, URL(string: "https://www.blog.test/")!])
        #expect(sites.map(\.name) == ["Hacker News", "blog.test"])
    }

    @Test func aSiteIsTheSameWithItsClosingDot() {
        #expect(AddressSuggestions.site(of: URL(string: "https://www.Example.com.:8443/a")!) == "example.com:8443")
    }

    @Test func aStartedAddressIsCompletedFromKnownHosts() {
        let hosts = ["www.example.com", "exchange.test"]
        #expect(AddressSuggestions.completion(for: "Exa", hosts: hosts) == "Example.com")
        #expect(AddressSuggestions.completion(for: "exc", hosts: hosts) == "exchange.test")
        // One letter, a search phrase, a path and a finished host are left as typed.
        for typed in ["e", "exa mple", "example.com/", "exchange.test", "zz"] {
            #expect(AddressSuggestions.completion(for: typed, hosts: hosts) == nil)
        }
    }

    // The built-in bangs answer alike before and after the bundled list is read.
    @Test(arguments: SearchEngine.builtIn)
    func aKnownBangOpensItsSiteWithEveryEngine(_ engine: SearchEngine) {
        let resolver = BrowserAddressResolver(searchEngine: engine)
        for typed in ["!gh xenon", "xenon !gh", " xenon  !GH "] {
            #expect(resolver.resolve(typed)?.absoluteString == "https://github.com/search?q=xenon", "\(typed)")
        }
        #expect(resolver.resolve("!gh one two !w")?.absoluteString == "https://github.com/search?q=one%20two%20%21w")
        // Kagi's own bangs and the user's reach Kagi. So does any other that Xenon does not know.
        for typed in ["!i cats", "cats !unknown", "rust !gh lifetimes", "hello!gh", "!", "cats !"] {
            #expect(resolver.resolveDetailed(typed)?.kind == .search(query: typed, engine: engine), "\(typed)")
        }
    }

    @Test func aSessionLinkSignsInKagiAndStaysOutOfWhatIsShown() throws {
        // The token comes out of the link as Kagi hands it over, with or without a query placeholder.
        #expect(Kagi.token(from: " https://kagi.com/search?token=Ab-1_2.x&q=%s\n") == "Ab-1_2.x")
        #expect(Kagi.token(from: "Ab-1_2.x") == "Ab-1_2.x")
        for other in ["", "https://kagi.com/search?q=cats", "http://kagi.com/search?token=abc",
                      "https://example.com/?token=abc", "two words"] {
            #expect(Kagi.token(from: other) == nil)
        }

        let search = try #require(SearchEngine.kagi.searchURL(for: "a&b"))
        let signed = Kagi.signedIn(search, token: "Ab-1")
        let items = URLComponents(url: signed, resolvingAgainstBaseURL: false)?.queryItems
        #expect(items == [URLQueryItem(name: "token", value: "Ab-1"), URLQueryItem(name: "q", value: "a&b")])
        #expect(Kagi.signedIn(signed, token: "other") == signed)
        #expect(Kagi.signedIn(search, token: nil) == search)
        // The token goes to Kagi's search and summarizer only.
        let elsewhere = try #require(URL(string: "https://example.com/search?q=a"))
        let translate = try #require(URL(string: "https://translate.kagi.com/example.com"))
        #expect(Kagi.signedIn(elsewhere, token: "Ab-1") == elsewhere)
        #expect(Kagi.signedIn(translate, token: "Ab-1") == translate)

        #expect(Kagi.withoutToken(signed) == search)
        for base in ["HTTPS://kagi.com/search", "http://kagi.com/search", "hTtPs://translate.kagi.com/search"] {
            let link = try #require(URL(string: "\(base)?token=secret"))
            #expect(Kagi.withoutToken(link).absoluteString == base)
        }
        let secure = try #require(URL(string: "HtTpS://kagi.com/search"))
        let plain = try #require(URL(string: "http://kagi.com/search"))
        #expect(Kagi.signedIn(secure, token: "Ab-1").query == "token=Ab-1")
        #expect(Kagi.signedIn(plain, token: "Ab-1") == plain)
        let foreign = try #require(URL(string: "https://example.com/?token=abc"))
        #expect(Kagi.withoutToken(foreign) == foreign)
    }

    @Test func kagiToolsCarryThePageAddressWhole() throws {
        let page = try #require(URL(string: "https://example.com/a b?x=1&y=2#top".replacingOccurrences(of: " ", with: "%20")))
        let summary = try #require(Kagi.summary(of: page))
        let items = URLComponents(url: summary, resolvingAgainstBaseURL: false)?.queryItems
        #expect(items == [URLQueryItem(name: "url", value: page.absoluteString)])
        let translation = try #require(Kagi.translation(of: page))
        #expect(translation.host == "translate.kagi.com")
        #expect(translation.path.dropFirst() == Substring(page.absoluteString))
        #expect(Kagi.summary(of: try #require(URL(string: "about:blank"))) == nil)
    }

    /// Reads saved preferences as the app does, which starts over with new ones when it cannot.
    private func saved(_ json: String) -> BrowserPreferences {
        (try? JSONDecoder().decode(BrowserPreferences.self, from: Data(json.utf8))) ?? BrowserPreferences()
    }

    @Test(arguments: [
        ("kagi", "kagi.com"), ("google", "www.google.com"), ("duckDuckGo", "duckduckgo.com"),
        ("brave", "search.brave.com"), ("bing", "www.bing.com"), ("ecosia", "www.ecosia.org"),
        ("qwant", "www.qwant.com"), ("startpage", "www.startpage.com"), ("retired", "duckduckgo.com")
    ])
    func savedEngineChoiceKeepsItsSearchAndPrivacySettings(_ engine: String, _ host: String) {
        let preferences = saved(#"{"searchEngine": "\#(engine)", "privacy": {"blockAds": false}}"#)
        #expect(BrowserAddressResolver.resolveSaved("tree planting", preferences: preferences)?.host == host)
        #expect(!preferences.privacy.blockAds)
    }

    @Test(arguments: ["%s", "{query}"])
    func savedCustomEngineReceivesTheWholeSearchAsOneValue(_ placeholder: String) throws {
        let preferences = saved("""
        {"searchEngine": "B5A1", "customSearchEngines": [{"id": "B5A1", "displayName": "Find",
         "searchTemplate": "https://find.example/s?q=\(placeholder)&lang=en"}]}
        """)
        let query = "C++ & x=5% #1 &lang=de %s {query}"
        let url = try #require(BrowserAddressResolver.resolveSaved(query, preferences: preferences))
        #expect(url.host == "find.example")
        #expect(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
            == [URLQueryItem(name: "q", value: query), URLQueryItem(name: "lang", value: "en")])
        // Only Kagi answers bangs itself.
        #expect(BrowserAddressResolver.resolveSaved("!w swift", preferences: preferences)?.host == "en.wikipedia.org")
    }

    @Test(arguments: [
        "", "ftp://find.example/s?q=%s", "javascript:alert(%s)", "https:///s?q=%s",
        "https://find.example/s", "https://find.example/s?q=%S", "https://find.example/?q=a%20b&r=c%20d",
        // The search must never choose the server.
        "https://%s/", "https://%s.example/", "https://find.example:%s/", "https://%s@find.example/", "%s://find.example/"
    ])
    func addressesThatCannotCarryASearchAreRefused(_ template: String) {
        #expect(SearchEngine(name: "Find", searchTemplate: template) == nil)
        // An engine works without suggestions, so a blank address is none rather than a mistake.
        let engine = SearchEngine(name: "Find", searchTemplate: "https://find.example/%s", suggestionsTemplate: template)
        #expect(engine?.suggestionsTemplate == nil)
        #expect((engine != nil) == template.isEmpty)
        // iOS blocks plain HTTP outside a page, so such a service would never answer.
        #expect(!SearchEngine.accepts("http://find.example/?q=%s", for: .suggestions))
    }

    @Test(arguments: ["find.example/s?q=%s", "find.example:8080/s?q=%s", "find.example/go?to=https://a.example/%s"])
    func addressTypedWithoutItsSchemeUsesHTTPS(_ typed: String) {
        let engine = SearchEngine(name: "Find", searchTemplate: typed, suggestionsTemplate: typed)
        #expect(engine?.searchTemplate == "https://" + typed)
        #expect(engine?.suggestionsTemplate == "https://" + typed)
    }

    @Test func removingTheChosenCustomEngineReturnsToTheStandardOne() throws {
        #expect(SearchEngine(name: " ", searchTemplate: "https://find.example/?q=%s") == nil)
        let engine = try #require(SearchEngine(name: " Find ", searchTemplate: " http://find.example:8080/?q={query}\n"))
        #expect(engine.displayName == "Find")
        var preferences = BrowserPreferences()
        preferences.saveSearchEngine(engine)
        #expect(BrowserPreferences(searchEngine: engine) == preferences)
        preferences = try JSONDecoder().decode(BrowserPreferences.self, from: JSONEncoder().encode(preferences))
        #expect(preferences.searchEngine == engine)
        #expect(preferences.customSearchEngines == [engine])
        // Without a suggestion address nothing typed leaves the device.
        #expect(AddressSuggestions.ProviderResults.request(for: "cats", engine: engine, enabled: true, isPrivate: false) == nil)

        let renamed = try #require(SearchEngine(id: engine.id, name: "Seek", searchTemplate: engine.searchTemplate))
        preferences.saveSearchEngine(renamed)
        #expect(preferences.searchEngine == renamed)
        preferences.removeSearchEngines(at: IndexSet(integer: 0))
        #expect(preferences.customSearchEngines.isEmpty)
        #expect(preferences.searchEngine == .duckDuckGo)
    }

    @Test func preferencesSelectSearchEngine() {
        // A new install searches with DuckDuckGo; Kagi is suggested, never chosen for the user.
        #expect(BrowserPreferences().searchEngine == .duckDuckGo)
        #expect(SearchEngine.recommended == .kagi)

        let preferences = BrowserPreferences(searchEngine: .ecosia)
        #expect(
            BrowserAddressResolver.resolveSaved("tree planting", preferences: preferences)?.host
                == "www.ecosia.org"
        )
    }
}

extension AddressResolutionTests {
    /// Serialized: these are the only tests that build a table, and one counts how many are built.
    @Suite("Bangs", .serialized)
    struct Bangs {
        @Test func localBangsReplaceOrdinarySearchAndLibraryRows() {
            for typed in ["!", "news !", "!gh xenon", "xenon !gh", "!git"] {
                let sections = AddressSuggestionSections(typed: typed, engine: .standard, local: nil,
                                                         openTabs: [], pastSearches: [], provider: ["old answer"])
                #expect(sections.searches.isEmpty, "\(typed) should only offer local bang actions")
            }
        }

        // The shape scripts/third-party-bangs.js writes.
        private static let list = #"""
        [{"k":"plus","a":["p","alternate"],"n":"Plus","u":"https://example.com/?q={query}","h":"https://example.com/home","c":"Tech",
          "f":["url_encode_placeholder","url_encode_space_to_plus"]},
         {"k":"raw","n":"Raw","u":"https://example.com/{query}","h":"https://example.com/","f":[]},
         {"k":"p","n":"Later","u":"https://later.example/{query}","h":"https://later.example/"}]
        """#

        @Test func fillingABangPreservesQueryAndFirstWordPrecedence() throws {
            for (input, expected) in [("!g", "!gh "), ("  !g  two words", "  !gh  two words"),
                                      ("🎋 news   !g", "🎋 news   !gh"), ("!g news !w", "!gh news !w")] {
                let token = try #require(BangResolver.token(in: input))
                #expect(BangResolver.filling(token, with: "!gh") == expected)
            }
            #expect(BangResolver.token(in: "onedr0p/home-ops") == nil)
            #expect(BangResolver.token(in: "middle !gh word") == nil)
        }

        @Test func previewsKeepTheDestinationButOmitPrivateValues() throws {
            let shortcut = BangShortcut(key: "docs", name: "Docs",
                destinationTemplate: "https://name:pass@docs.example/find?token=secret&q={query}#credentials",
                homepage: try #require(URL(string: "https://docs.example/")))
            let resolver = BangResolver(shortcuts: [shortcut])
            for (input, expected) in [("!docs", "https://docs.example/"),
                                      ("go !docs", "https://docs.example/find?q=go"),
                                      ("!docs https://kagi.com/search?token=private", "https://docs.example")] {
                let result = try #require(resolver.resolve(input))
                #expect(result.preview(of: result.url) == expected)
            }
            #expect(resolver.resolve("!unknown go") == nil)
        }

        @Test @MainActor func suggestionsFollowTheActiveKeysAndIgnoreShadowedAliases() async throws {
            let table = try JSONDecoder().decode(BangTable.self, from: Data(Self.list.utf8))
            let search = BangSearch(table: table)
            var bangs = BangPreferences()
            bangs.setFavorite(true, key: "p", table: table)
            let resolver = BangResolver(table: table, bangs: bangs)
            #expect(await resolver.suggestions(recent: ["raw", "p", "plus", "raw"]) == ["plus", "raw"])
            #expect(await search.suggestions(for: "!alternate", bangs: bangs) == ["plus"])
            let replacement = try BangShortcut.custom(key: "alternate", name: "Other", template: "https://other.example/{query}")
            bangs.save(replacement, table: table)
            #expect(await search.suggestions(for: "!alternate", bangs: bangs) == ["alternate"])
            bangs.delete(try #require(table["plus"]), table: table)
            #expect(await search.suggestions(for: "!plus", bangs: bangs).isEmpty)
            let removed = BangResolver(table: table, bangs: bangs)
            #expect(await removed.suggestions(recent: ["plus", "raw"]) == ["raw"])
            #expect(removed.resolve("!p search") == nil)
            let defaults = BangResolver(table: .builtIn)
            #expect(await defaults.suggestions(recent: []) == ["kagi", "g", "ddg", "b"])
        }

        @Test func profileBangsOverrideAndRestoreTheSelectedEngine() throws {
            var profile = try JSONDecoder().decode(BrowserPreferences.self, from: Data("{}".utf8))
            #expect(profile.bangs == BangPreferences())
            let other = profile
            let jira = try BangShortcut.custom(key: "JIRA", name: "Jira",
                                               template: "https://example.atlassian.net/search?q={query}")
            profile.bangs.save(jira)
            let saved = try JSONEncoder().encode(profile)
            let restored = try JSONDecoder().decode(BrowserPreferences.self, from: saved)
            #expect(other.bangs.custom.isEmpty)
            for engine in SearchEngine.builtIn {
                let resolver = BrowserAddressResolver(searchEngine: engine, bangs: restored.bangs)
                for text in ["!jira ABC-1", "ABC-1 !jira"] {
                    #expect(resolver.resolve(text)?.absoluteString == "https://example.atlassian.net/search?q=ABC-1")
                }
                #expect(resolver.resolve("!JIRA")?.absoluteString == "https://example.atlassian.net")
            }
            let table = BangTable.builtIn
            let original = try #require(table["w"])
            let work = try BangShortcut.custom(key: "w", name: "Work", template: "https://work.example/{query}")
            profile.bangs.save(work)
            func resolve() -> URL? {
                BrowserAddressResolver(searchEngine: .brave, bangResolver: BangResolver(table: table, bangs: profile.bangs))
                    .resolve("!w cats")
            }
            #expect(resolve()?.host == "work.example")
            profile.bangs.delete(work, table: table)
            #expect(resolve() == original.destination(for: "cats"))
            profile.bangs.delete(original, table: table)
            #expect(resolve() == SearchEngine.brave.searchURL(for: "!w cats"))
            profile.bangs.restore(original)
            #expect(resolve() == original.destination(for: "cats"))
        }

        @Test func renamingAListedBangPreservesHowItsSiteReceivesSearches() throws {
            let table = try JSONDecoder().decode(BangTable.self, from: Data(Self.list.utf8))
            let listed = try #require(table["plus"])
            let renamed = try BangShortcut.custom(key: listed.key, name: "Work", template: listed.destinationTemplate)
            var bangs = BangPreferences()
            bangs.save(renamed, replacing: listed, table: table)
            let resolver = BangResolver(table: table, bangs: bangs)
            #expect(resolver.resolve("!plus")?.url.absoluteString == "https://example.com/home")
            #expect(resolver.resolve("!plus a b")?.url.absoluteString == "https://example.com/?q=a+b")
            let changed = try BangShortcut.custom(key: listed.key, name: "Work", template: "https://new.example/{query}")
            let saved = try #require(bangs.custom.first)
            bangs.save(changed, replacing: saved, table: table)
            #expect(BangResolver(table: table, bangs: bangs).resolve("!plus a b")?.url.absoluteString == "https://new.example/a%20b")
        }

        @Test func favoritesFollowTheActiveKeyAcrossAliasesEditsAndRelaunch() throws {
            let table = try JSONDecoder().decode(BangTable.self, from: Data(Self.list.utf8))
            let listed = try #require(table["plus"])
            let custom = try BangShortcut.custom(key: "plus", name: "Edited", template: "https://edited.example/{query}")
            var preferences = BrowserPreferences()
            func favorites() -> [BangShortcut] { BangResolver(table: table, bangs: preferences.bangs).favorites }
            preferences.bangs.setFavorite(true, key: "p", table: table)
            preferences.bangs.setFavorite(true, key: "plus", table: table)
            #expect(favorites() == [listed])
            preferences.bangs.save(custom)
            preferences = try JSONDecoder().decode(BrowserPreferences.self, from: JSONEncoder().encode(preferences))
            #expect(favorites() == [custom])
            preferences.bangs.delete(custom, table: table)
            #expect(favorites() == [listed])
            preferences.bangs.delete(listed, table: table)
            #expect(favorites().isEmpty)
            #expect(BangResolver(table: table, bangs: preferences.bangs).resolve("!p text") == nil)
            preferences.bangs.restore(listed)
            #expect(favorites().isEmpty)
            let mine = try BangShortcut.custom(key: "p", name: "Personal", template: "https://mine.example/{query}")
            preferences.bangs.save(mine)
            preferences.bangs.setFavorite(true, key: "p", table: table)
            #expect(favorites() == [mine])
            preferences.bangs.delete(mine, table: table)
            #expect(favorites() == [listed], "The same key still resolves as a bundled alias")
            preferences.bangs.setFavorite(false, key: "p", table: table)
            #expect(favorites().isEmpty)
        }

        @Test func aSearchAddressCanBecomeABangWithoutChangingOtherParameters() throws {
            let sample = "https://example.org/find?lang=en&q=red+fox&page=1#results"
            let offer = try #require(BangShortcut.suggestion(for: sample))
            #expect(offer.term == "red fox")
            let bang = try BangShortcut.custom(key: "find", name: "Find", template: offer.template)
            #expect(bang.destination(for: "a&b")?.absoluteString == "https://example.org/find?lang=en&q=a%26b&page=1#results")
            for address in ["https://example.org/?token=secret", "https://example.org/?q=a&q=b",
                            "https://example.org/?q={query}", "http://example.org/?q=cats"] {
                #expect(BangShortcut.suggestion(for: address) == nil)
            }
        }

        @Test func customBangsRequireAKeyNameAndFixedHTTPSOrigin() {
            for (key, name, template) in [("a b", "One", "https://example.org/{query}"),
                                          ("!a", "One", "https://example.org/{query}"),
                                          ("a", " ", "https://example.org/{query}"),
                                          ("a", "One", "https://example.org/"),
                                          ("a", "One", "http://example.org/{query}"),
                                          ("a", "One", "https://{query}.example.org/")] {
                #expect(throws: BangShortcut.Problem.self) {
                    try BangShortcut.custom(key: key, name: name, template: template)
                }
            }
        }

        @Test @MainActor func thePageCanFilterBeforeTheIndexFinishesAndOnlyAppliesTheLastEdit() async throws {
            let table = try JSONDecoder().decode(BangTable.self, from: Data(Self.list.utf8))
            let gate = AsyncStream<Void>.makeStream()
            let build = Task {
                for await _ in gate.stream { break }
                return await BangIndex.build(table)
            }
            defer { gate.continuation.finish() }
            let page = BangSearch(table: table, index: build)
            let bangs = BangPreferences()
            #expect(await page.initialKeys(bangs) == ["plus", "raw"])
            var filter = BangFilter()
            var displayed = [[String]]()
            var requests = [Task<Void, Never>]()
            for i in 1...20 {
                filter.query = i == 20 ? "Ráw" : "plus"
                requests.append(page.update(filter, bangs: bangs) { displayed.append($0) })
            }
            #expect(displayed.isEmpty)
            #expect(requests.dropLast().allSatisfy { $0.isCancelled })
            gate.continuation.finish()
            for request in requests { await request.value }
            #expect(displayed == [["raw"]])
        }

        @Test @MainActor func bangSearchRanksTheSiteAndItsToolsBeforeIncidentalHosts() async throws {
            let data = #"""
            [{"k":"elm","n":"Elm Search","u":"https://elm.github.io/?q={query}","h":"https://elm.github.io"},
             {"k":"tool","n":"A GitHub tool","u":"https://tool.example/{query}","h":"https://tool.example"},
             {"k":"ghrepo","a":["ghr"],"n":"GitHub Repo","u":"https://github.com/{query}","h":"https://github.com"},
             {"k":"gh","a":["github"],"n":"GitHub","u":"https://github.com/search?q={query}","h":"https://github.com"}]
            """#
            let table = try JSONDecoder().decode(BangTable.self, from: Data(data.utf8))
            let page = BangSearch(table: table)
            var bangs = BangPreferences()
            bangs.save(try .custom(key: "ghdocs", name: "GitHub Docs", template: "https://docs.example/{query}"))
            bangs.setFavorite(true, key: "ghrepo", table: table)
            func results(_ query: String) async -> [String] {
                var filter = BangFilter()
                filter.query = query
                var keys = [String]()
                await page.update(filter, bangs: bangs) { keys = $0 }.value
                return keys
            }
            #expect(await results("GitHub") == ["gh", "ghrepo", "ghdocs", "tool", "elm"])
            #expect(await results("  repo   GITHUB ") == ["ghrepo"])
            let resolver = BangResolver(table: table, bangs: bangs)
            let repo = try #require(resolver["ghr"])
            #expect(resolver.displayKeys(for: repo, query: "GitHub").primary == "!ghr")
            #expect(resolver.displayKeys(for: repo, query: "!ghrepo").primary == "!ghrepo")
            #expect(resolver.displayKeys(for: repo, query: "!ghrepo").others == "!ghr")
            #expect(await results("!ghr").first == "ghrepo")
            #expect(await results("docs").first == "ghdocs")
        }

        @Test @MainActor func filtersUseTheCurrentOverlayAndTheListedCategory() async throws {
            let table = try JSONDecoder().decode(BangTable.self, from: Data(Self.list.utf8))
            let page = BangSearch(table: table)
            var bangs = BangPreferences()
            var filter = BangFilter()
            var displayed = [String]()
            func results() async -> [String] {
                await page.update(filter, bangs: bangs) { displayed = $0 }.value
                return displayed
            }
            bangs.save(try .custom(key: "page", name: "Page", template: "https://page.example/{query}"))
            filter.query = "!p"
            #expect(await results().first == "plus")
            bangs.delete(try #require(bangs.custom.first), table: table)
            let override = try BangShortcut.custom(key: "plus", name: "Work", template: "https://work.example/{query}")
            bangs.save(override)
            filter.query = "altern"
            filter.source = .yours
            #expect(await results() == ["plus"])
            bangs.delete(override, table: table)
            filter.source = .all
            filter.category = "Tech"
            filter.query = "EXAMPLE.COM"
            #expect(await results() == ["plus"])
            let listed = try #require(table["plus"])
            bangs.delete(listed, table: table)
            #expect(await results() == [])
            filter.source = .removed
            #expect(await results() == ["plus"])
            filter = BangFilter()
            filter.source = .yours
            filter.query = "cafe"
            bangs.save(try .custom(key: "raw", name: "Café", template: "https://mine.example/{query}"))
            #expect(await results() == ["raw"])
            bangs.save(try .custom(key: "raw", name: "Tea", template: "https://mine.example/{query}"))
            #expect(await results() == [])
            filter = BangFilter()
            filter.source = .builtIn
            #expect(await results() == [])
        }

        @Test func aBangWritesItsQueryTheWayItsSiteReadsIt() throws {
            let table = try JSONDecoder().decode(BangTable.self, from: Data(Self.list.utf8))
            let resolver = BangResolver(table: table)
            #expect(resolver.resolve("!p a b&c")?.url.absoluteString == "https://example.com/?q=a+b%26c")
            #expect(resolver.resolve("!raw one/two")?.url.absoluteString == "https://example.com/one/two")
            #expect(resolver.resolve("!plus")?.url.absoluteString == "https://example.com/home")
        }

        @Test func builtInBangsServeUntilTheListIsRead() async throws {
            let file = FileManager.default.temporaryDirectory.appending(path: "Bangs-\(UUID().uuidString).json")
            try Data(Self.list.utf8).write(to: file)
            defer { try? FileManager.default.removeItem(at: file) }
            let gate = AsyncStream<URL>.makeStream()
            let source = BangTable.Source()
            let loading = source.load {
                var iterator = gate.stream.makeAsyncIterator()
                return await iterator.next()
            }
            func resolve(_ typed: String) -> URL? {
                BrowserAddressResolver(bangResolver: BangResolver(table: source.current ?? .builtIn)).resolve(typed)
            }
            #expect(BangShortcut.defaults.count == 8)
            for bang in BangShortcut.defaults { #expect(resolve("!" + bang.key) == bang.homepage) }
            #expect(resolve("example.com")?.host == "example.com")
            #expect(resolve("!raw one")?.host == "duckduckgo.com")
            gate.continuation.yield(file)
            await loading.value
            #expect(resolve("!raw one")?.absoluteString == "https://example.com/one")
        }

        @Test func everyResolverSharesOneTable() async throws {
            let builtIn = BangTable.builtIn
            await BangTable.loading.value
            let table = BangTable.shared
            let builds = BangTable.builds.withLock { $0 }
            BangTable.preload()
            for _ in 0..<1_000 { #expect(BrowserAddressResolver().bangResolver.table === table) }
            #expect(BrowserAddressResolver(savedLink: true).bangResolver.table === builtIn)
            var bangs = BangPreferences()
            for number in 0..<100 {
                let key = "local\(number)"
                for name in ["Initial", "Edited"] {
                    bangs.save(try BangShortcut.custom(key: key, name: name, template: "https://example.org/{query}"))
                    let resolver = BrowserAddressResolver(bangs: bangs).bangResolver
                    #expect(resolver.table === table)
                    #expect(resolver[key]?.name == name)
                }
                bangs.delete(try #require(bangs.custom.first))
                let listed = try #require(table[table.keys[number % table.keys.count]])
                bangs.delete(listed)
                #expect(BrowserAddressResolver(bangs: bangs).bangResolver[listed.key] == nil)
                bangs.restore(listed)
                #expect(BrowserAddressResolver(bangs: bangs).bangResolver.table === table)
            }
            let favorites = (0..<500).map { QuickLink(title: "Site \($0)", address: "site\($0).example") }
            let ranked = await AddressSuggestions.Library(visited: [], bookmarks: [], favorites: favorites).rank("site1").value
            #expect(!ranked.sites.isEmpty)
            #expect(BangTable.builds.withLock { $0 } == builds)
        }

        @Test func aLongListCostsAtMostTwoLookups() throws {
            let home = try #require(URL(string: "https://example.com/"))
            let table = BangTable((0..<100_000).map {
                BangShortcut(key: "key\($0)", name: "", destinationTemplate: "https://example.com/{query}", homepage: home)
            })
            for (typed, expected, found) in [
                ("!key99999 x", 1, true), ("x !key99999", 1, true), ("!no x !key7", 2, true), ("!no x !nope", 2, false),
                ("rust !key1 lifetimes", 0, false), ("hello!key1", 0, false), ("plain words", 0, false),
            ] {
                var lookups = 0
                let result = BangResolver.resolve(typed) { lookups += 1; return table[$0] }
                #expect(lookups == expected && (result != nil) == found, "\(typed)")
            }
        }

        #if !SWIFT_PACKAGE
        // Only a built app holds the list the build wrote.
        @Test @MainActor func theBundledListOpensSitesWithoutASearchEngine() async throws {
            let file = try #require(Bundle.main.url(forResource: "Bangs", withExtension: "json", subdirectory: "KagiBangs"))
            let bangs = try JSONDecoder().decode([BangShortcut].self, from: Data(contentsOf: file))
            #expect(bangs.count > 10_000)
            #expect(bangs.filter { $0.destination(for: "xenon") == nil }.map(\.key) == [])

            await BangTable.loading.value
            let page = BangSearch(table: .shared)
            let keys = await page.suggestions(for: "!git", bangs: .init())
            #expect(keys.first == "gh")
            #expect(keys.count <= 8)
            #expect(keys.contains("ghrepo") && keys.contains("ghus"))
            for engine in SearchEngine.builtIn {
                let resolver = BrowserAddressResolver(searchEngine: engine)
                for (typed, address) in [
                    ("!gh xenon", "https://github.com/search?q=xenon"), ("xenon !gh", "https://github.com/search?q=xenon"),
                    ("!sr news", "https://www.reddit.com/r/news"), ("news !sr", "https://www.reddit.com/r/news"),
                    ("!ghr onedr0p/home-ops", "https://github.com/onedr0p/home-ops"),
                    ("!w xenon", "https://wikipedia.org/w/index.php?search=xenon"),
                    ("xenon !imdb", "https://www.imdb.com/find?s=all&q=xenon"),
                    ("xenon !yt", "https://www.youtube.com/results?search_query=xenon"),
                    ("xenon !g", "https://www.google.com/search?q=xenon"),
                    ("!hn", "https://news.ycombinator.com"), ("!caniuse", "https://caniuse.com/"),
                    ("!bunpro a b", "https://bunpro.jp/search?query=a+b"),
                ] {
                    #expect(resolver.resolve(typed)?.absoluteString == address, "\(typed)")
                }
                // Kagi's image search, and a search of one site that only Kagi can run.
                for typed in ["!i cats", "!4chan cats"] {
                    #expect(resolver.resolveDetailed(typed)?.kind == .search(query: typed, engine: engine), "\(typed)")
                }
            }
        }
        #endif
    }
}
