import Foundation
import Testing
@testable import XenonCore

@Suite("Open Links in Apps")
struct AppLinksTests {
    private let reddit = LinkApp(name: "Reddit", sites: ["reddit.com"], schemes: ["reddit"], detect: true)
    private let apollo = LinkApp(name: "Apollo", sites: ["reddit.com", "redd.it"], schemes: ["apollo"],
                                 rewrite: "apollo://reddit.com{path}", follow: ["reddit.com/*/*/s", "redd.it"])
    private let maps = LinkApp(name: "Google Maps", sites: ["google.com/maps"], detect: true)
    private let store = LinkApp(name: "App Store", sites: ["apps.apple.com"], schemes: ["itms-apps"])
    private var catalog: [LinkApp] { [reddit, apollo, maps, store] }
    private let post = URL(string: "https://www.reddit.com/r/swift/comments/1")!

    @Test func anAppIOSWasNotAskedAboutIsOfferedUntilItIsMissing() {
        let discord = LinkApp(name: "Discord", sites: ["discord.com"])
        let invite = URL(string: "https://discord.com/invite/1")!
        var rules = LinkRules()
        func verdict(missing: Set<String> = []) -> LinkVerdict {
            rules.verdict(for: invite, catalog: [discord], installed: [], missing: missing)
        }
        let asked = LinkVerdict.ask(LinkPrompt(url: invite, key: "discord.com", isScheme: false, apps: [discord]))
        #expect(verdict() == asked)
        #expect(verdict(missing: ["Discord"]) == .stay)
        rules.sites["discord.com"] = LinkRule(opens: true)
        rules.setSiteChoice(.ask, for: "discord.com")
        #expect(verdict() == asked)
        #expect(verdict(missing: ["Discord"]) == .stay)

        // Always was answered for this app, which can refuse one link and take the next.
        rules.sites["discord.com"] = LinkRule(opens: true, app: "Discord")
        #expect(verdict(missing: ["Discord"]) == .open(discord))
        rules.offered["Discord"] = false
        #expect(verdict() == .stay)

        // With other sites allowed, iOS picks an app that nobody chose.
        rules = LinkRules()
        rules.otherSites = .allow
        #expect(verdict() == .open(nil))
        rules.offered["Discord"] = true
        #expect(verdict() == .open(discord))
    }

    @Test func otherLinksAskOnlyAboutAnAppThatIsOffered() {
        var rules = LinkRules()
        #expect(rules.verdict(for: post, catalog: catalog, installed: []) == .stay)

        let asked = LinkPrompt(url: post, key: "reddit.com", isScheme: false, apps: [reddit])
        #expect(rules.verdict(for: post, catalog: catalog, installed: ["Reddit"]) == .ask(asked))

        // An app switched on by hand is offered, ahead of the site's own; one switched off is not.
        rules.offered = ["Apollo": true, "Reddit": false]
        let byHand = LinkPrompt(url: post, key: "reddit.com", isScheme: false, apps: [apollo])
        #expect(rules.verdict(for: post, catalog: catalog, installed: ["Reddit"]) == .ask(byHand))

        // A site's app takes only the paths it claims.
        let search = URL(string: "https://www.google.com/search?q=maps")!
        #expect(rules.verdict(for: search, catalog: catalog, installed: ["Google Maps"]) == .stay)

        rules.otherSites = .allow
        #expect(rules.verdict(for: post, catalog: catalog, installed: []) == .open(apollo))
        #expect(rules.verdict(for: search, catalog: catalog, installed: []) == .open(nil))
        rules.otherSites = .deny
        #expect(rules.verdict(for: post, catalog: catalog, installed: ["Reddit"]) == .stay)
    }

    @Test func aRememberedSiteAnswersForItsLinks() throws {
        var rules = LinkRules()
        guard case .ask(let prompt) = rules.verdict(for: post, catalog: catalog, installed: ["Reddit"]) else {
            Issue.record("An installed app's site asks")
            return
        }
        rules.remember(opens: true, in: reddit, for: prompt)
        #expect(rules.verdict(for: post, catalog: catalog, installed: ["Reddit"]) == .open(reddit))
        #expect(rules.verdict(for: post, catalog: catalog, installed: ["Apollo"]) == .stay)
        rules.offered["Reddit"] = false
        #expect(rules.verdict(for: post, catalog: catalog, installed: ["Reddit"]) == .stay)
        rules.remember(opens: true, in: nil, for: prompt)
        #expect(rules.verdict(for: post, catalog: catalog, installed: ["Apollo"]) == .open(apollo))
        #expect(rules.verdict(for: post, catalog: catalog, installed: []) == .open(nil))
        rules.remember(opens: false, in: reddit, for: prompt)
        #expect(rules.verdict(for: post, catalog: catalog, installed: ["Reddit"]) == .stay)

        // The narrower of two remembered sites answers, whatever the other links do.
        rules.otherSites = .deny
        rules.sites = ["google.com": LinkRule(opens: false), "google.com/maps": LinkRule(opens: true, app: "Google Maps")]
        let place = URL(string: "https://www.google.com/maps/place/Portland")!
        #expect(rules.verdict(for: place, catalog: catalog, installed: ["Google Maps"]) == .open(maps))

        let saved = try JSONDecoder().decode(LinkRules.self, from: JSONEncoder().encode(rules))
        #expect(saved == rules)
    }

    @Test func aDeeplinkFollowsItsScheme() {
        var rules = LinkRules()
        let app = URL(string: "itms-apps://apps.apple.com/app/id1")!
        guard case .ask(let prompt) = rules.verdict(for: app, catalog: catalog, installed: []) else {
            Issue.record("A scheme with no answer asks")
            return
        }
        #expect(prompt == LinkPrompt(url: app, key: "itms-apps", isScheme: true, apps: [store]))

        rules.remember(opens: true, in: nil, for: prompt)
        rules.otherSchemes = .deny
        #expect(rules.verdict(for: app, catalog: catalog, installed: []) == .open(nil))
        #expect(rules.verdict(for: URL(string: "unknown://x")!, catalog: catalog, installed: []) == .stay)
    }

    @Test func aSavedSiteCoversItsHostInAnyCaseAndWithClosingDots() {
        for (site, host, covered) in [("Reddit.com", "www.reddit.com", true), ("reddit.com", "REDDIT.com..", true),
                                      ("www.reddit.com", "reddit.com", false), ("reddit.com", "notreddit.com", false)] {
            #expect(LinkRules.covers(site, URL(string: "https://\(host)/r")!) == covered, "\(site) \(host)")
        }
    }

    @Test func aSavedSiteCanAskWithOtherSitesDenied() throws {
        var rules = LinkRules()
        rules.otherSites = .deny
        rules.sites["reddit.com"] = LinkRule(opens: false, app: "Reddit")
        rules.setSiteChoice(.ask, for: "reddit.com")

        let saved = try JSONDecoder().decode(LinkRules.self, from: JSONEncoder().encode(rules))
        let prompt = LinkPrompt(url: post, key: "reddit.com", isScheme: false, apps: [reddit])
        #expect(saved.verdict(for: post, catalog: catalog, installed: ["Reddit"]) == .ask(prompt))
    }

    @Test func aSavedSchemeCanAskWithOtherSchemesAllowed() throws {
        var rules = LinkRules()
        rules.otherSchemes = .allow
        let address = try #require(URL(string: "itms-apps://apps.apple.com/app/id1"))
        rules.setSchemeChoice(.deny, for: "itms-apps")
        rules.setSchemeChoice(.ask, for: "itms-apps")

        let saved = try JSONDecoder().decode(LinkRules.self, from: JSONEncoder().encode(rules))
        let prompt = LinkPrompt(url: address, key: "itms-apps", isScheme: true, apps: [store])
        #expect(saved.verdict(for: address, catalog: catalog, installed: []) == .ask(prompt))
    }

    @Test func olderSavedLinkChoicesKeepTheirAnswers() throws {
        let data = Data("""
        {"sites":{"reddit.com":{"opens":true,"app":"Reddit"}},"schemes":{"itms-apps":false},
         "otherSites":"deny","otherSchemes":"allow","offered":{}}
        """.utf8)
        let rules = try JSONDecoder().decode(LinkRules.self, from: data)
        let address = try #require(URL(string: "itms-apps://apps.apple.com/app/id1"))
        #expect(rules.verdict(for: post, catalog: catalog, installed: ["Reddit"]) == .open(reddit))
        #expect(rules.verdict(for: address, catalog: catalog, installed: []) == .stay)
    }

    @Test(arguments: [
        ("x-safari-https://redirect.x.com/a?ct=rw-null", "https://redirect.x.com/a?ct=rw-null"),
        ("X-Safari-HTTP://example.com/", "http://example.com/"),
        ("x-safari-https://user:pass@example.com/a%2Fb?to=a@b#c", "https://example.com/a%2Fb?to=a@b#c"),
        ("x-safari-https:///path", nil),
        ("https://example.com/", nil),
        ("itms-apps://apps.apple.com/app/id1", nil),
        ("x-safari-ftp://example.com/", nil),
    ] as [(String, String?)])
    func aLinkMeantForSafariNamesItsPage(link: String, page: String?) throws {
        let url = try #require(URL(string: link))
        #expect(LinkRules.webAddress(leavingForSafari: url)?.absoluteString == page)
    }

    /// A short link's question is asked before its site redirects to the page.
    @Test(arguments: [("https://www.reddit.com/r/swift/comments/1", true), ("https://redd.it/1", true),
                      ("https://example.com/", false)])
    func aQuestionStaysWhileThePageIsOnItsAppsSites(page: String, stays: Bool) throws {
        let link = try #require(URL(string: "https://redd.it/1"))
        let prompt = LinkPrompt(url: link, key: "redd.it", isScheme: false, apps: [apollo])
        #expect(prompt.concerns(URL(string: page)) == stays)
    }

    @Test func anAppThatClaimsNoSiteOpensByItsOwnAddress() throws {
        let comment = try #require(URL(string: "https://old.reddit.com/r/swift/comments/1/_/2/?context=3"))
        #expect(apollo.address(for: comment).absoluteString == "apollo://reddit.com/r/swift/comments/1/_/2/?context=3")
        #expect(reddit.address(for: post) == post)
        let music = LinkApp(name: "Apple Music", rewrite: "music://{rest}")
        let album = try #require(URL(string: "HtTpS://music.apple.com/us/album/1?i=2"))
        #expect(music.address(for: album).absoluteString == "music://music.apple.com/us/album/1?i=2")
        let signedIn = try #require(URL(string: "https://user:pass@music.apple.com/a%2Fb?to=a@b#c"))
        #expect(music.address(for: signedIn).absoluteString == "music://music.apple.com/a%2Fb?to=a@b#c")
        #expect(reddit.address(for: signedIn).absoluteString == "https://music.apple.com/a%2Fb?to=a@b#c")
        let hostless = try #require(URL(string: "https:///album"))
        #expect(music.address(for: hostless) == hostless)
        let opaque = try #require(URL(string: "music:album/1"))
        #expect(music.address(for: opaque) == opaque)
    }

    @Test(arguments: [
        // Reddit's share link says who shared it.
        ("https://www.reddit.com/r/swift/s/abc", "https://www.reddit.com/r/swift/comments/1/?share_id=x&utm_source=share&context=3",
         "https://www.reddit.com/r/swift/comments/1/?context=3"),
        // One leads to the next.
        ("https://redd.it/1", "https://www.reddit.com/u/me/s/abc", "https://www.reddit.com/r/swift/comments/1/?context=3"),
        // It leads off the app's sites, nowhere, or in a circle.
        ("https://www.reddit.com/r/swift/s/abc", "https://example.com/", nil),
        ("https://www.reddit.com/r/swift/s/abc", nil, nil),
        ("https://redd.it/1", "https://redd.it/1", nil),
        // The app reads the link itself.
        ("https://www.reddit.com/r/s/comments/1?share_id=x", "https://example.com/", "https://www.reddit.com/r/s/comments/1?share_id=x"),
    ] as [(String, String?, String?)])
    func anAppIsGivenThePageBehindALinkItCannotRead(link: String, first: String?, page: String?) async throws {
        let second = "https://www.reddit.com/r/swift/comments/1/?utm_source=share&context=3"
        let found = await apollo.page(for: try #require(URL(string: link))) { asked in
            (asked.path.hasPrefix("/u/") ? second : first).flatMap(URL.init)
        }
        #expect(found?.absoluteString == page)
    }
}

#if !SWIFT_PACKAGE && os(iOS)
import WebKit
import XCTest
@testable import Xenon

@MainActor
final class LinkConsentTests: XCTestCase {
    func testSupersededPromptsCannotOpenOrReplaceANewerChoice() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        var attempts = 0
        let first = await fixture.browser(handLink: { _, _ in attempts += 1; return true })
        let second = fixture.launch(sceneID: "second", sharing: first)
        await second.tabManager.finishRestoration()
        let source = try XCTUnwrap(first.tabManager.selectedTab)
        let app = LinkApp(name: "Fixture", sites: ["sample.test"], schemes: ["sample"])
        for address in ["sample://item", "https://sample.test/maps/item"] {
            let url = try XCTUnwrap(URL(string: address))
            guard case .ask(let prompt) = first.profile.linkRules.verdict(for: url, catalog: [app], installed: ["Fixture"])
            else { return XCTFail("Expected an initial prompt") }
            source.linkPrompt = prompt
            if prompt.isScheme { second.profile.linkRules.otherSchemes = .deny }
            else {
                second.profile.linkRules.sites["sample.test/maps"] = LinkRule(opens: true)
                second.profile.linkRules.setSiteChoice(.ask, for: "sample.test/maps")
            }
            XCTAssertNil(source.linkPrompt)
            let opened = await first.open(prompt, in: app, always: true)
            XCTAssertFalse(opened)
        }
        XCTAssertEqual(attempts, 0)
        XCTAssertNil(first.profile.linkRules.schemes["sample"])
        XCTAssertNil(first.profile.linkRules.sites["sample.test"])
        await first.tabManager.noteLeaving().value
    }

    func testAlwaysOpenDoesNotOverrideANewerDefaultOrCoveringSiteRule() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        weak var other: BrowserStore?
        let first = await fixture.browser(handLink: { url, _ in
            if url.scheme == "sample" { other?.profile.linkRules.otherSchemes = .deny }
            else if url.host == "nested.example.test" {
                other?.profile.linkRules.sites["example.test"] = LinkRule(opens: false)
            } else { other?.profile.linkRules.otherSites = .deny }
            return true
        })
        let second = fixture.launch(sceneID: "second", sharing: first)
        other = second
        await second.tabManager.finishRestoration()
        let app = LinkApp(name: "Fixture", sites: ["sample.test", "nested.example.test"], schemes: ["sample"])
        for address in ["sample://item", "https://nested.example.test/page", "https://sample.test/page"] {
            let url = try XCTUnwrap(URL(string: address))
            guard case .ask(let prompt) = first.profile.linkRules.verdict(for: url, catalog: [app], installed: ["Fixture"])
            else { return XCTFail("Expected a choice for \(address)") }
            let opened = await first.open(prompt, in: app, always: true)
            XCTAssertTrue(opened)
            XCTAssertEqual(second.profile.linkRules.verdict(for: url, catalog: [app], installed: ["Fixture"]), .stay)
        }
        await first.tabManager.noteLeaving().value
    }

    func testLateAppDiscoveryCannotOverrideAnotherWindowsDenialOrSurviveRetirement() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let first = await fixture.browser()
        let second = fixture.launch(sceneID: "second", sharing: first)
        await second.tabManager.finishRestoration()
        let tab = try XCTUnwrap(first.tabManager.selectedTab)
        first.profile.linkRules.otherSites = .allow
        let url = URL(string: "https://handoff.example/article")!
        XCTAssertEqual(tab.linkVerdict(url), .open(nil))
        tab.host?.noteAppFound(for: url, from: tab)
        XCTAssertEqual(second.profile.linkRules.sites["handoff.example"]?.choice, .allow)
        XCTAssertEqual(tab.linkVerdict(url), .open(nil))
        second.profile.linkRules.setSiteChoice(.deny, for: "handoff.example")
        tab.host?.noteAppFound(for: url, from: tab)
        let other = URL(string: "https://late.example/")!
        XCTAssertEqual(tab.linkVerdict(other), .open(nil))
        first.profile.discard(sceneID: "single")
        tab.host?.noteAppFound(for: other, from: tab)
        await second.tabManager.noteLeaving().value
        let reopened = await fixture.browser()
        XCTAssertEqual(reopened.profile.linkRules.sites["handoff.example"]?.choice, .deny)
        XCTAssertNil(reopened.profile.linkRules.sites["late.example"])
    }

    /// Only a web link has a site to turn off. A scheme that merely starts like one follows its own rule.
    func testOnlyAWebLinkAnAppTookListsItsSite() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        browser.profile.linkRules.otherSites = .allow
        browser.profile.linkRules.otherSchemes = .allow
        for (address, listed) in [("httpd://daemon.example/", false), ("http2://second.example/", false),
                                  ("HTTPS://mixed.example/", true)] {
            let url = try XCTUnwrap(URL(string: address))
            tab.host?.noteAppFound(for: url, from: tab)
            XCTAssertEqual(browser.profile.linkRules.sites[try XCTUnwrap(url.host)] != nil, listed, address)
        }
    }

    func testOnlySuccessfulRememberedChoicesSurviveRelaunch() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let app = LinkApp(name: "Fixture", sites: ["sample.test"], schemes: ["sample"])
        let other = LinkApp(name: "Other", sites: ["second.test"], schemes: ["second"])
        var attempts: [URL] = []
        var available = false
        let browser = await fixture.browser(handLink: { url, _ in attempts.append(url); return available })
        let source = browser.tabManager.newTab(select: false)
        browser.tabManager.openInSplitView(source)
        let primary = browser.tabManager.selectedTabID
        for (address, different) in [("https://sample.test/story", "https://second.test"),
                                     ("sample://item", "second://item")] {
            let url = try XCTUnwrap(URL(string: address))
            let second = try XCTUnwrap(URL(string: different))
            func verdict(_ url: URL) async -> LinkVerdict {
                let current = browser.profile.linkRules.verdict(for: url, catalog: [app, other], installed: ["Fixture", "Other"])
                await browser.tabManager.noteLeaving().value
                let restored = await fixture.browser().profile.linkRules.verdict(for: url, catalog: [app, other], installed: ["Fixture", "Other"])
                XCTAssertEqual(restored, current)
                return restored
            }
            guard case .ask(let prompt) = await verdict(url) else { return XCTFail("Expected a choice") }
            source.linkPrompt = prompt
            source.linkPrompt = nil
            XCTAssertTrue(attempts.isEmpty)
            let dismissed = await verdict(url)
            XCTAssertEqual(dismissed, .ask(prompt))
            let failed = await browser.open(prompt, in: app, always: true)
            XCTAssertFalse(failed)
            let afterFailure = await verdict(url)
            XCTAssertEqual(afterFailure, .ask(prompt))
            available = true
            let once = await browser.open(prompt, in: app, always: false)
            XCTAssertTrue(once)
            let afterOnce = await verdict(url)
            XCTAssertEqual(afterOnce, .ask(prompt))
            let remembered = await browser.open(prompt, in: app, always: true)
            XCTAssertTrue(remembered)
            let always = await verdict(url)
            XCTAssertEqual(always, .open(prompt.isScheme ? nil : app))
            guard case .ask = await verdict(second) else { return XCTFail("Choices must stay separate") }
            browser.profile.linkRules.remember(opens: false, in: app, for: prompt)
            let staying = await verdict(url)
            XCTAssertEqual(staying, .stay)
            browser.profile.linkRules = LinkRules()
            let reset = await verdict(url)
            XCTAssertEqual(reset, .ask(prompt))
            XCTAssertEqual(attempts, [url, url, url])
            XCTAssertEqual(browser.tabManager.selectedTabID, primary)
            XCTAssertEqual(browser.tabManager.splitTabID, source.id)
            attempts.removeAll()
            available = false
        }
    }

    func testIncomingAllowUsesTheFirstInstalledAppScan() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        var handed: [String] = []
        let started = expectation(description: "Installed-app scan started")
        let release = XCTestExpectation(description: "Return installed apps")
        let browser = fixture.launch(heldAppScan: (started, release, ["Apollo"]), handLink: { _, app in
            handed.append(app?.name ?? "none")
            return true
        })
        await browser.tabManager.finishRestoration()
        browser.profile.linkRules.sites["reddit.com"] = LinkRule(opens: true)
        let post = try XCTUnwrap(URL(string: "https://reddit.com/r/swift"))
        let opening = try XCTUnwrap(browser.open(.init(url: post, incoming: true)))
        var finished = false
        let completion = Task { await opening.value; finished = true }
        await fulfillment(of: [started], timeout: 15)
        XCTAssertFalse(finished)
        XCTAssertTrue(handed.isEmpty)
        release.fulfill()
        await completion.value
        XCTAssertEqual(handed, ["Apollo"])
    }

    func testALinkFromAnotherAppGoesToItsSitesApp() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        var handed: [String] = []
        let (scene, browser, _) = await incoming(fixture) { url, app in
            handed.append("\(app?.name ?? "none") \(url.absoluteString)")
            return true
        }
        browser.profile.linkRules.sites["reddit.com"] = LinkRule(opens: true, app: "Apollo")
        let post = URL(string: "https://www.reddit.com/r/swift/comments/1")!
        await deliver(post, to: scene)
        XCTAssertEqual(handed, ["Apollo \(post)"])
        XCTAssertEqual(browser.tabManager.tabs.map(\.url), [nil], "The page must not load as well")

        let second = URL(string: "https://reddit.com/r/swift/comments/2")!
        await deliver(second, to: scene)
        XCTAssertEqual(handed, ["Apollo \(post)", "Apollo \(second)"])

        // An app that sends the link straight back cannot show it. Handing it over again would never end.
        // Apollo is given the site without "www." and returns it that way.
        let returned = URL(string: "https://reddit.com/r/swift/comments/1")!
        await deliver(returned, to: scene)
        XCTAssertEqual(browser.tabManager.tabs.map(\.url), [returned])
        await deliver(second, to: scene)
        XCTAssertEqual(browser.tabManager.selectedTab?.url, second)
        XCTAssertEqual(handed.count, 2, "Both returned links stay")
        await deliver(post, to: scene)
        XCTAssertEqual(handed.count, 3, "Only the returned link stays")
        await browser.tabManager.noteLeaving().value
    }

    func testAnAllowedLinkThatStartsXenonLeavesForItsApp() async throws { try await checkLinkThatStartsXenon(.allow) }
    func testALinkThatStartsXenonAsksWhenItsSiteAsks() async throws { try await checkLinkThatStartsXenon(.ask) }
    func testADeniedLinkThatStartsXenonStays() async throws { try await checkLinkThatStartsXenon(.deny) }
    func testALinkThatStartsXenonWithoutARuleStays() async throws { try await checkLinkThatStartsXenon(nil) }

    /// The link that starts Xenon arrives before its saved choices have been read.
    private func checkLinkThatStartsXenon(_ choice: LinkChoice?) async throws {
        let post = try XCTUnwrap(URL(string: "https://www.reddit.com/r/swift"))
        let front = try XCTUnwrap(URL(string: "https://front.example/"))
        let last = try XCTUnwrap(URL(string: "https://last.example/"))
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        try writeRules(choice, in: fixture)
        try fixture.write([front, last].map { BrowserFixture.Tab(title: "Saved", url: $0, group: nil, selected: $0 == front) },
                          key: "browser.session.v1")
        var handed: [String] = []
        let browser = fixture.launch(handLink: { url, app in
            handed.append("\(app?.name ?? "none") \(url.absoluteString)")
            return true
        })
        // No suspension before the link. The saved rules cannot publish yet.
        browser.open(.init(url: post, incoming: true))
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        XCTAssertEqual(tab.url, post, "The requested address shows at once")
        await browser.tabManager.finishRestoration()
        switch choice {
        case .allow:
            try await rendered("the saved tab once the link has left") { browser.tabManager.selectedTab?.url == front }
            XCTAssertEqual(browser.tabManager.tabs.map(\.url), [front, last])
        case .ask:
            try await rendered("the question about the link") { tab.linkPrompt != nil }
            XCTAssertEqual(tab.linkPrompt?.apps.first?.name, "Apollo")
        case .deny, nil:
            XCTAssertNil(tab.linkPrompt)
        }
        if choice != .allow {
            XCTAssertTrue(browser.tabManager.selectedTab === tab)
            XCTAssertEqual(browser.tabManager.tabs.map(\.url), [front, last, post])
        }
        XCTAssertEqual(handed, choice == .allow ? ["Apollo \(post)"] : [])
        await browser.tabManager.noteLeaving().value
    }

    private func writeRules(_ choice: LinkChoice?, in fixture: BrowserFixture) throws {
        var rules = LinkRules()
        rules.offered["Apollo"] = true
        if let choice {
            rules.sites["reddit.com"] = LinkRule(opens: true, app: "Apollo")
            rules.setSiteChoice(choice, for: "reddit.com")
        }
        try fixture.write(rules, key: BrowserStore.Keys.links)
    }

    func testALinkThatStartsXenonInTheBackgroundWaitsForItsWindow() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        try writeRules(.allow, in: fixture)
        var handed: [URL] = []
        let browser = fixture.launch(handLink: { url, _ in handed.append(url); return true })
        browser.noteBackgrounding()
        let post = try XCTUnwrap(URL(string: "https://www.reddit.com/r/swift"))
        browser.open(.init(url: post, incoming: true))
        await browser.tabManager.finishRestoration()
        XCTAssertEqual(browser.tabManager.tabs.map(\.url), [nil])
        browser.returnToForeground()
        await settle(browser)
        XCTAssertEqual(handed, [post])
        await browser.tabManager.noteLeaving().value
    }

    /// Any later step, before the saved choice is known or before the apps are, keeps the link in Xenon.
    func testALaterStepKeepsALinkThatStartedXenonOutOfItsApp() async throws {
        let post = try XCTUnwrap(URL(string: "https://www.reddit.com/r/swift"))
        let steps: [(name: String, act: @MainActor (BrowserStore, BrowserTab) -> Void)] = [
            ("navigation", { $0.navigate("https://elsewhere.example/", in: $1) }),
            ("editing the address", { $1.editingAddress = true }),
            ("another tab", { browser, _ in browser.tabManager.newTab() }),
            ("closing", { $0.tabManager.close($1) }),
            ("private lock", { browser, _ in browser.privacy.relock() }),
            ("background", { browser, _ in browser.noteBackgrounding(); browser.returnToForeground() }),
            ("profile switch", { browser, _ in browser.coverProfile(); browser.uncoverProfile() }),
            ("discard", { browser, _ in browser.profile.discard(sceneID: "single") }),
        ]
        for duringScan in [false, true] {
            for step in steps {
                let name = "\(step.name) \(duringScan ? "during the app scan" : "before the saved choice")"
                let fixture = try BrowserFixture()
                defer { fixture.remove() }
                try writeRules(.allow, in: fixture)
                let isPrivate = step.name == "private lock"
                fixture.defaults.set(isPrivate, forKey: PrivacyController.alwaysOpenPrivateKey)
                fixture.defaults.set(isPrivate, forKey: PrivacyController.privateLockKey)
                var handed: [URL] = []
                let started = XCTestExpectation(description: "Installed-app scan started")
                let release = XCTestExpectation(description: "Return installed apps")
                let browser = fixture.launch(heldAppScan: (started, release, ["Apollo"]), handLink: { url, _ in
                    handed.append(url)
                    return true
                })
                browser.open(.init(url: post, incoming: true))
                let tab = try XCTUnwrap(browser.tabManager.selectedTab)
                if !duringScan { step.act(browser, tab) }
                await browser.tabManager.finishRestoration()
                // Before the choice is known nothing has asked for the apps, so ask here to see the scan end.
                if !duringScan { browser.findInstalledApps() }
                await fulfillment(of: [started], timeout: 15)
                if duringScan { step.act(browser, tab) }
                release.fulfill()
                try await rendered("the end of the app scan, \(name)") { browser.installedApps == ["Apollo"] }
                await ScreenRefreshes.wait(2)
                XCTAssertEqual(handed, [], name)
                XCTAssertNil(browser.pendingEntry, name)
                await browser.tabManager.noteLeaving().value
            }
        }
    }

    func testALinkThatStartsXenonRequestsNothingWhileItsAppIsAsked() async throws {
        let site = try LocalPageFixture { _ in ("text/html", Data("<p>Page</p>".utf8)) }
        defer { withExtendedLifetime(site) {} }
        let later = try site.url("/later")
        // iOS sends Xenon to the background before it answers that the app opened.
        let answers: [(name: String, taken: Bool, meanwhile: @MainActor (BrowserStore, BrowserTab) -> Void, left: URL?)] = [
            ("taken", true, { browser, _ in browser.noteBackgrounding() }, nil),
            ("refused", false, { _, _ in }, try site.url("/refused")),
            ("taken-late", true, { $0.navigate(later.absoluteString, in: $1) }, later),
        ]
        for (name, taken, meanwhile, left) in answers {
            let fixture = try BrowserFixture()
            defer { fixture.remove() }
            let page = try site.url("/\(name)")
            var rules = LinkRules()
            rules.sites[try XCTUnwrap(page.host)] = LinkRule(opens: true)
            try fixture.write(rules, key: BrowserStore.Keys.links)
            let started = expectation(description: "Installed-app scan started")
            let release = XCTestExpectation(description: "Return installed apps")
            var handed: [URL] = []
            var act: @MainActor () -> Void = {}
            let browser = fixture.launch(heldAppScan: (started, release, []), handLink: { url, _ in
                handed.append(url)
                act()
                return taken
            })
            browser.open(.init(url: page, incoming: true))
            let tab = try XCTUnwrap(browser.tabManager.selectedTab)
            act = { meanwhile(browser, tab) }
            let window = try showing(tab.displayWebView())
            defer { window.isHidden = true }
            await browser.privacy.prepareContentRules()
            await fulfillment(of: [started], timeout: 15)
            XCTAssertEqual(tab.url, page)
            XCTAssertTrue(tab.holdsLoad, "The page waits for its app's answer")
            if let left {
                await completedNavigation(of: tab) { release.fulfill() }
                XCTAssertEqual(browser.tabManager.tabs.map(\.url), [left], name)
            } else {
                release.fulfill()
                try await rendered("a start page once the link has left") { browser.tabManager.tabs.map(\.url) == [nil] }
            }
            XCTAssertEqual(handed, [page], name)
            XCTAssertEqual(site.count(page.path), taken ? 0 : 1, name)
            await browser.tabManager.noteLeaving().value
        }
    }

    func testApolloIsGivenTheThreadBehindAShareLink() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let share = URL(string: "https://www.reddit.com/r/swift/s/abc")!
        let thread = URL(string: "https://www.reddit.com/r/swift/comments/1/")!
        var answer: URL? = thread
        var handed: [URL] = []
        let (scene, browser, _) = await incoming(fixture, redirect: { _ in answer }) { url, _ in
            handed.append(url)
            return true
        }
        browser.profile.linkRules.sites["reddit.com"] = LinkRule(opens: true, app: "Apollo")
        await deliver(share, to: scene)
        XCTAssertEqual(handed, [thread])
        XCTAssertEqual(browser.tabManager.tabs.map(\.url), [nil])

        // Open in the question's card takes the same way.
        browser.profile.linkRules.setSiteChoice(.ask, for: "reddit.com")
        guard case .ask(let prompt) = browser.profile.linkRules.verdict(for: share, catalog: LinkApp.catalog, installed: ["Apollo"])
        else { return XCTFail("The site asks") }
        let opened = await browser.open(prompt, in: prompt.apps.first, always: true)
        XCTAssertTrue(opened)
        XCTAssertEqual(handed, [thread, thread])

        // Without an answer from Reddit, Apollo could only show a web view, so the page loads here.
        answer = nil
        await deliver(share, to: scene)
        XCTAssertEqual(handed.count, 2)
        XCTAssertEqual(browser.tabManager.tabs.map(\.url), [share])
        await browser.tabManager.noteLeaving().value
    }

    /// The lookup takes a request, so the person may have gone elsewhere before it answers.
    func testALateLookupLeavesTheNewerPageAlone() async throws {
        for answer in [URL(string: "https://www.reddit.com/r/swift/comments/1/"), nil] {
            let fixture = try BrowserFixture()
            defer { fixture.remove() }
            var leave: () async -> Void = {}
            let answered = expectation(description: "The link was answered after the newer page loaded")
            let browser = await fixture.browser(handLink: { url, _ in
                XCTFail("\(url) left Xenon")
                return true
            }, redirect: { _ in
                await leave()
                return answer
            })
            browser.profile.linkRules.offered["Apollo"] = true
            browser.profile.linkRules.sites["reddit.com"] = LinkRule(opens: true, app: "Apollo")
            let (tab, view, page) = try await openedPage(browser)
            let next = try page.url("/next")
            leave = { await self.completedNavigation(of: tab) { tab.load(next) } }
            defer { tab.standIn.handLink = nil }
            tab.standIn.handLink = { [weak tab, window = tab.standIn.window] url, app in
                guard let tab else { return false }
                let handed = await window?.handLink(url, to: app, from: tab) == true
                answered.fulfill()
                return handed
            }
            _ = try await view.evaluateJavaScript("""
                const link = document.createElement('a');
                link.href = 'https://www.reddit.com/r/swift/s/abc';
                document.body.append(link);
                link.click();
                """)
            await fulfillment(of: [answered], timeout: 15)
            // WebKit hears what became of the link before it answers this.
            _ = try await view.evaluateJavaScript("1")
            XCTAssertEqual(tab.url, next)
            XCTAssertEqual(view.url, next)
        }
    }

    func testAnAnsweredQuestionStopsItsLookup() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        var asked = true
        let browser = await fixture.browser(handLink: { url, _ in
            XCTFail("\(url) left Xenon")
            return true
        }, redirect: { _ in
            asked = false
            return URL(string: "https://www.reddit.com/r/swift/comments/1/")
        })
        _ = await LinkApp.loadedCatalog()
        let share = URL(string: "https://www.reddit.com/r/swift/s/abc")!
        guard case .ask(let prompt) = browser.profile.linkRules.verdict(for: share, catalog: LinkApp.catalog, installed: ["Apollo"])
        else { return XCTFail("The site asks") }
        let opened = await browser.open(prompt, in: prompt.apps.first, always: true) { asked }
        XCTAssertFalse(opened)
        XCTAssertNil(browser.profile.linkRules.sites["reddit.com"])
    }

    func testALookupThatTakesTooLongCountsAsNone() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let clock = CoverClock()
        let held = AsyncStream<Void>.makeStream()
        defer { held.continuation.finish() }
        let browser = fixture.launch(clock: clock, handLink: { url, _ in
            XCTFail("\(url) left Xenon")
            return true
        }, redirect: { _ in
            for await _ in held.stream {}
            XCTAssertTrue(Task.isCancelled, "Only the deadline ends the lookup")
            return nil
        })
        await browser.tabManager.finishRestoration()
        _ = await LinkApp.loadedCatalog()
        let share = URL(string: "https://www.reddit.com/r/swift/s/abc")!
        guard case .ask(let prompt) = browser.profile.linkRules.verdict(for: share, catalog: LinkApp.catalog, installed: ["Apollo"])
        else { return XCTFail("The site asks") }
        let opening = Task { await browser.open(prompt, in: prompt.apps.first, always: false) }
        await fulfillment(of: [clock.started], timeout: 15)
        clock.advance()
        let opened = await opening.value
        XCTAssertFalse(opened)
    }

    /// iOS answers for 25 apps at most. Trying a link is the only way to learn about the rest.
    func testAnAppIOSWasNotAskedAboutIsOfferedUntilItTurnsOutMissing() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        var installed = true
        var handed: [String] = []
        let browser = await fixture.browser(handLink: { _, app in
            handed.append(app?.name ?? "none")
            return installed
        })
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let invite = URL(string: "https://discord.com/invite/swift")!
        let first = await tab.route(invite)
        let prompt = try XCTUnwrap(first.prompt, "An app that may be installed is offered")
        XCTAssertEqual(prompt.apps.map(\.name), ["Discord"])
        let opened = await browser.open(prompt, in: prompt.apps.first, always: false)
        XCTAssertTrue(opened)
        XCTAssertEqual(handed, ["Discord"])

        installed = false
        let refused = await browser.open(prompt, in: prompt.apps.first, always: true)
        XCTAssertFalse(refused)
        XCTAssertTrue(browser.profile.linkRules.sites.isEmpty)
        let later = await tab.route(invite)
        XCTAssertFalse(later.handed, "The page loads in Xenon")
        XCTAssertNil(later.prompt)
        XCTAssertEqual(handed.count, 2, "A missing app is not tried again")

        // Open Once on the failure card can still find it.
        for present in [true, false] {
            installed = present
            _ = await browser.open(prompt, in: prompt.apps.first, always: false)
            let next = await tab.route(invite)
            XCTAssertEqual(next.prompt, present ? prompt : nil)
        }

        // It may have been installed while Xenon was away.
        browser.noteBackgrounding()
        browser.returnToForeground()
        let returned = await tab.route(invite)
        XCTAssertEqual(returned.prompt, prompt)

        // Always goes straight to the app, and the page loads in the same tap when it is gone.
        browser.profile.linkRules.remember(opens: true, in: prompt.apps.first, for: prompt)
        for present in [false, true] {
            installed = present
            let always = await tab.route(invite)
            XCTAssertEqual(always.handed, present)
            XCTAssertNil(always.prompt)
        }
        XCTAssertEqual(handed.count, 6)
    }

    func testALinkFromAnotherAppStaysWithoutARuleThatOpensIt() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let (scene, browser, _) = await incoming(fixture) { url, _ in
            XCTFail("\(url) left Xenon")
            return true
        }
        browser.profile.linkRules.otherSites = .allow
        browser.profile.linkRules.sites["never.example"] = LinkRule(opens: false)
        browser.profile.linkRules.sites["reddit.com"] = LinkRule(opens: true, app: "Apollo")
        browser.profile.linkRules.setSiteChoice(.ask, for: "reddit.com")
        for (address, app) in [("https://unknown.example/", nil), ("https://never.example/", nil),
                               ("https://www.reddit.com/r/swift", "Apollo")] as [(String, String?)] {
            await deliver(URL(string: address)!, to: scene)
            let tab = try XCTUnwrap(browser.tabManager.selectedTab)
            XCTAssertEqual(tab.url?.absoluteString, address)
            XCTAssertEqual(tab.linkPrompt?.apps.first?.name, app, address)
        }
        await browser.tabManager.noteLeaving().value
    }

    func testALinkFromAnotherAppLoadsWhenItsAppCannotTakeIt() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        var attempts = 0
        let (scene, browser, _) = await incoming(fixture) { _, _ in attempts += 1; return false }
        browser.profile.linkRules.sites["reddit.com"] = LinkRule(opens: true, app: "Apollo")
        let post = URL(string: "https://www.reddit.com/r/swift")!
        await scene.receive(post)?.value
        let entry = try XCTUnwrap(browser.pendingEntry)
        browser.pendingEntry = nil
        await browser.open(entry)?.value
        // BrowserRootView must reveal the page again if a sheet opened during the handoff.
        let fallback = try XCTUnwrap(browser.pendingEntry)
        XCTAssertNotEqual(fallback.id, entry.id)
        XCTAssertEqual(fallback.url, post)
        XCTAssertFalse(fallback.incoming)
        await settle(browser)
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(browser.tabManager.tabs.map(\.url), [post])
        await browser.tabManager.noteLeaving().value
    }

    /// iOS refuses to open another app from the background, so the link waits for the window.
    func testALinkFromAnotherAppWaitsForItsWindow() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        var handed: [URL] = []
        let (scene, browser, _) = await incoming(fixture) { url, _ in handed.append(url); return true }
        browser.profile.linkRules.sites["reddit.com"] = LinkRule(opens: true, app: "Apollo")
        let post = URL(string: "https://www.reddit.com/r/swift")!
        scene.receive(post)
        let opening = browser.open(try XCTUnwrap(browser.pendingEntry))
        browser.pendingEntry = nil
        // The window can leave after the link arrives and before the app opens.
        browser.noteBackgrounding()
        await opening?.value
        await settle(browser)
        XCTAssertEqual(handed, [])
        XCTAssertEqual(browser.tabManager.tabs.map(\.url), [nil])
        browser.returnToForeground()
        await settle(browser)
        XCTAssertEqual(handed, [post])
        await browser.tabManager.noteLeaving().value
    }

    func testOnlyALinkFromAnotherAppFollowsItsRuleAfterTheProfileQuestion() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        var handed: [URL] = []
        let (scene, browser, profiles) = await incoming(fixture) { url, _ in handed.append(url); return true }
        let work = profiles.create(name: "Work")
        profiles.setWebsite("www.reddit.com", profile: work.uuidString)
        browser.profile.linkRules.sites["reddit.com"] = LinkRule(opens: true, app: "Apollo")
        let post = URL(string: "https://www.reddit.com/r/swift")!
        let saved = Bookmark(title: "Saved", url: post)
        browser.library.keepBookmark(saved, imported: true)
        // A saved page was chosen in Xenon, so it loads. The same page sent by another app leaves.
        for (link, expected) in [(BrowserEntry.link("bookmark/\(saved.id)"), []), (post, [post])] {
            await deliver(link, to: scene)
            browser.openHere(try XCTUnwrap(browser.profilePrompt))
            browser.profilePrompt = nil
            await settle(browser)
            XCTAssertEqual(handed, expected)
            XCTAssertEqual(browser.tabManager.tabs.map(\.url), [post])
        }
        await profiles.remove(work)
    }

    /// A number or address in the text opens nothing by itself. A map link set to Always that no app takes
    /// says so instead of doing nothing.
    func testAnAlwaysMapLinkNoAppTakesSaysSo() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        var attempts: [URL] = []
        let tried = expectation(description: "The map link was handed over")
        let browser = await fixture.browser(handLink: { url, _ in
            attempts.append(url)
            tried.fulfill()
            return false
        })
        browser.profile.linkRules.schemes["maps"] = .allow
        await browser.privacy.prepareContentRules()
        let page = try LocalPageFixture { _ in ("text/html", Data("""
            <p>Call +44 20 7946 0958 or +33 1 70 36 39 50.</p>
            <p>Musterstraße 1, 10115 Berlin</p>
            <a id=map href="maps:?q=Musterstra%C3%9Fe%201%2C%2010115%20Berlin">Map</a>
            """.utf8)) }
        let url = try page.url()
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let view = tab.displayWebView()
        await completedNavigation(of: tab) { tab.load(url) }
        XCTAssertTrue(attempts.isEmpty)
        XCTAssertNil(tab.linkPrompt)

        _ = try await view.callAsyncJavaScript("document.getElementById('map').click()", contentWorld: .page)
        await fulfillment(of: [tried], timeout: 15)
        try await rendered("Link prompt", timeout: 5) { tab.linkPrompt != nil }
        XCTAssertEqual(attempts, [URL(string: "maps:?q=Musterstra%C3%9Fe%201%2C%2010115%20Berlin")!])
        XCTAssertEqual(tab.linkPrompt?.failed, true)
        XCTAssertEqual(tab.linkPrompt?.apps.map(\.name), ["Apple Maps"])
        XCTAssertEqual(tab.url, url)
    }

    func testScriptAppLinksAskInTheOpenerWithoutCreatingATab() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        browser.profile.linkRules.otherSchemes = .ask
        let (tab, view, page) = try await openedPage(browser)
        view.configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
        for address in ["mailto:hello@example.test", "tel:5550100", "sample://item"] {
            tab.linkPrompt = nil
            _ = try await view.evaluateJavaScript("void window.open('\(address)')")
            try await rendered("App question or child window for \(address)") {
                tab.linkPrompt != nil || browser.tabManager.tabs.count > 1
            }
            XCTAssertEqual(browser.tabManager.tabs.count, 1, address)
            XCTAssertEqual(tab.linkPrompt?.url.absoluteString, address)
            XCTAssertEqual(tab.linkPrompt?.isScheme, true)
            XCTAssertEqual(tab.linkPrompt?.failed, false)
            XCTAssertTrue(browser.tabManager.selectedTab === tab)
            XCTAssertEqual(view.url, try page.url())
            if browser.tabManager.tabs.count != 1 { return }
        }
    }

    func testBlankAndBlobWindowsStillOpenInWebKit() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let (tab, view, _) = try await openedPage(browser)
        view.configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
        for address in ["''", "'about:blank'", "URL.createObjectURL(new Blob(['<title>Blob</title>'], {type:'text/html'}))"] {
            let opened = try await view.evaluateJavaScript("window.open(\(address)) !== null")
            XCTAssertEqual(opened as? Bool, true, address)
            let child = try XCTUnwrap(browser.tabManager.selectedTab)
            XCTAssertFalse(child === tab)
            if address.hasPrefix("URL.") {
                try await rendered("Blob document") { child.committed && child.loadedWebView?.title == "Blob" }
                XCTAssertEqual(child.displayHost, view.url?.host)
                XCTAssertEqual(child.connection, .none)
            }
            XCTAssertNil(child.linkPrompt)
            XCTAssertNil(tab.linkPrompt)
            browser.tabManager.close(child)
        }
    }

    func testALinkWhoseSchemeOnlyStartsLikeHTTPSaysNoAppTookIt() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser(handLink: { _, _ in false })
        browser.profile.linkRules.otherSchemes = .allow
        let (tab, view, _) = try await openedPage(browser)
        for address in ["httpd://example.com/", "http2://example.com/"] {
            tab.linkPrompt = nil
            _ = try await view.callAsyncJavaScript("""
                const link = document.createElement('a');
                link.href = address;
                document.body.append(link);
                link.click();
                """, arguments: ["address": address], contentWorld: .page)
            try await rendered("Link prompt", timeout: 5) { tab.linkPrompt != nil }
            XCTAssertEqual(tab.linkPrompt?.url.absoluteString, address)
            XCTAssertEqual(tab.linkPrompt?.failed, true, address)
        }
    }

    /// X sends an iPhone or iPad browser without Safari's tokens on to Safari, and other sites call it unsupported.
    /// A desktop page with the phone's tokens would get the phone layout from sites that look for "Mobi".
    func testWebsitesAndTheirServersSeeSafarisAgentForEachLayout() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let (tab, view, page) = try await openedPage(fixture.browser())
        let standard = try await webKitPrefersDesktop(page)
        for (step, desktop) in [("As opened", standard), ("Switched", !standard), ("Switched back", standard)] {
            if step != "As opened" { await completedNavigation(of: tab) { tab.toggleDesktopSite() } }
            let agent = try await agent(in: view)
            try assertSafari(agent, desktop: desktop, step)
            XCTAssertEqual(page.userAgents("/").last, agent, step)
        }
    }

    /// The initial empty document is scripted before any navigation asks Xenon for its layout.
    func testATabOpenedByAPageKeepsTheAgentOfThePage() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let (tab, view, page) = try await openedPage(browser)
        view.configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
        let opener = try await agent(in: view)
        try await assertSafari(opener, desktop: webKitPrefersDesktop(page), "Opener")
        let blank = try await view.evaluateJavaScript("window.open('').navigator.userAgent") as? String
        XCTAssertEqual(blank, opener)

        _ = try await view.evaluateJavaScript("void window.open('/child')")
        let child = try XCTUnwrap(browser.tabManager.tabs.last { $0 !== tab })
        try await rendered("The opened page") { child.committed && child.loadedWebView?.isLoading == false }
        let opened = try await agent(in: XCTUnwrap(child.loadedWebView))
        XCTAssertEqual(opened, opener)
        XCTAssertEqual(page.userAgents("/child"), [opener])

        browser.tabManager.select(tab)
        await completedNavigation(of: tab) { tab.toggleDesktopSite() }
        let switched = try await agent(in: view)
        XCTAssertNotEqual(switched, opener)
        let scripted = try await view.evaluateJavaScript("window.open('').navigator.userAgent") as? String
        XCTAssertEqual(scripted, switched)
    }

    /// What WebKit gives a site on this device when nobody chose: desktop on most iPads, mobile on iPhone and some iPad minis.
    private func webKitPrefersDesktop(_ page: LocalPageFixture) async throws -> Bool {
        let view = WKWebView()
        let address = try page.url("/plain")
        view.load(URLRequest(url: address))
        try await rendered("A plain web view's page") { view.url == address && !view.isLoading }
        return try await agent(in: view).contains("Macintosh")
    }

    private func agent(in view: WKWebView) async throws -> String {
        let agent = try await view.evaluateJavaScript("navigator.userAgent") as? String
        return try XCTUnwrap(agent)
    }

    private func assertSafari(_ agent: String, desktop: Bool, _ message: String, line: UInt = #line) throws {
        let system = ProcessInfo.processInfo.operatingSystemVersion
        let safari = "Version/\(system.majorVersion).\(system.minorVersion)"
        if desktop {
            XCTAssertEqual(agent, "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) "
                + "\(safari) Safari/605.1.15", message, line: line)
        } else {
            let device = UIDevice.current.userInterfaceIdiom == .pad ? "iPad; CPU OS" : "iPhone; CPU iPhone OS"
            let shape = try Regex(#"Mozilla/5\.0 \(\#(device) [0-9_]+ like Mac OS X\) AppleWebKit/605\.1\.15 \(KHTML, like Gecko\) "#
                + NSRegularExpression.escapedPattern(for: "\(safari) Mobile/15E148 Safari/604.1"))
            XCTAssertNotNil(agent.wholeMatch(of: shape), "\(message): \(agent)", line: line)
        }
    }

    func testTappedLinkIsCleanedBeforeTheFirstRequest() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let (tab, view, page) = try await openedPage(browser)
        await completedNavigation(of: tab) {
            view.evaluateJavaScript("""
                const link = document.createElement('a');
                link.href = '/article?q=swift&utm_source=mail';
                document.body.append(link);
                link.click();
                """)
        }
        XCTAssertEqual(browser.tabManager.selectedTab?.url, try page.url("/article?q=swift"))
        XCTAssertEqual(page.count("/article?q=swift"), 1)
        XCTAssertEqual(page.count("/article?q=swift&utm_source=mail"), 0)
    }

    func testBackSkipsAPageThatRedirectsByScript() async throws {
        try await checkBackSkips("<script>location.href = '\(Self.offer)'</script>")
    }

    func testBackSkipsAPageThatReplacesItself() async throws {
        try await checkBackSkips("<script>location.replace('\(Self.offer)')</script>")
    }

    /// A second is the longest refresh for which WebKit replaces the page. It asks Xenon just after that.
    func testBackSkipsAPageThatRefreshesAfterASecond() async throws {
        try await checkBackSkips("<meta http-equiv=refresh content='1; url=\(Self.offer)'>", idle: .milliseconds(1100))
    }

    /// The server's redirect belongs to the load the page started, so it replaces that page too.
    func testBackSkipsAPageThatRedirectsThroughAServer() async throws {
        try await checkBackSkips("<script>location.href = '/hop'</script>")
    }

    func testAServerRedirectIsCleanedAndBackReturnsToTheLink() async throws {
        let (tab, _, page) = try await followedLink(to: "/hop")
        XCTAssertEqual(tab.url, try page.url("/offer?id=1"))
        XCTAssertEqual(page.count(Self.offer), 0)
        await completedNavigation(of: tab) { tab.goBack() }
        XCTAssertEqual(tab.url, try page.url("/results"))
    }

    func testAScriptsLinkIsCleanedOnceItsPageHasBeenIdle() async throws {
        let (tab, clock, page) = try await followedLink(to: "/offer")
        clock.pass(.milliseconds(1500))
        try await checkScriptIsCleaned(tab, page)
    }

    func testAnIdlePageStaysIdleThroughALinkThatOpensNothing() async throws {
        let (tab, clock, page) = try await followedLink(to: "/offer")
        clock.pass(.milliseconds(1500))
        let view = try XCTUnwrap(tab.loadedWebView), sent = page.nextResponse(for: "/empty")
        _ = try await view.evaluateJavaScript("location.href = '/empty'; 0")
        await fulfillment(of: [sent], timeout: 15)
        try await rendered("WebKit returned to the page after a 204") { !view.isLoading && tab.finished }
        try await checkScriptIsCleaned(tab, page)
    }

    private static let offer = "/offer?id=1&utm_source=mail"

    private func checkScriptIsCleaned(_ tab: BrowserTab, _ page: LocalPageFixture, line: UInt = #line) async throws {
        await completedNavigation(of: tab) {
            tab.loadedWebView?.evaluateJavaScript("location.href = '\(Self.offer)'", completionHandler: nil)
        }
        XCTAssertEqual(tab.url, try page.url("/offer?id=1"), line: line)
        XCTAssertEqual(page.count(Self.offer), 0, line: line)
    }

    private func checkBackSkips(_ redirect: String, idle: Duration = .zero, line: UInt = #line) async throws {
        let (tab, _, page) = try await followedLink(to: "/redirect", redirect: redirect, idle: idle)
        let results = try page.url("/results")
        XCTAssertEqual(tab.loadedWebView?.backForwardList.backList.map(\.url), [results], line: line)
        XCTAssertEqual(tab.shareableURL, try page.url("/offer?id=1"), line: line)
        await completedNavigation(of: tab) { tab.goBack() }
        XCTAssertEqual(tab.url, results, line: line)
    }

    /// Follows a link on a page of results and returns once the offer it leads to has loaded. `idle` passes on the
    /// clock as a page that redirects finishes.
    private func followedLink(to path: String, redirect: String = "",
                              idle: Duration = .zero) async throws -> (BrowserTab, CoverClock, LocalPageFixture) {
        let fixture = try BrowserFixture()
        let clock = CoverClock(expected: nil)
        let browser = fixture.launch(clock: clock)
        // The tab holds its browser weakly, and cleans nothing without it.
        addTeardownBlock { @MainActor in withExtendedLifetime(browser) { fixture.remove() } }
        await browser.tabManager.finishRestoration()
        await browser.privacy.prepareContentRules()
        let page = try LocalPageFixture(redirects: ["/hop": XCTUnwrap(URL(string: Self.offer))], noContent: "/empty") { path in
            ("text/html", Data((path == "/redirect" ? redirect : "<p>\(path)</p>").utf8))
        }
        let results = try page.url("/results")
        let tab = try XCTUnwrap(browser.tabManager.selectedTab), view = tab.displayWebView()
        guard await completedNavigation(of: tab, action: { tab.load(results) }) else { throw CancellationError() }
        // WebKit's refresh runs on real time, so the clock moves within the finish itself.
        tab.standIn.onNavigation = { _, url, _, _ in if url.path == "/redirect" { clock.pass(idle) } }
        _ = try await view.evaluateJavaScript("""
            const link = document.createElement('a');
            link.href = '\(path)';
            document.body.append(link);
            link.click();
            """)
        try await rendered("The offer") { tab.displayedPage?.path == "/offer" && tab.finished && !view.isLoading }
        return (tab, clock, page)
    }

    func testASiteThatPutsItsParameterBackLoadsInsteadOfReloadingForever() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let page = try LocalPageFixture(redirects: ["/needs": XCTUnwrap(URL(string: "/needs?utm_source=site"))]) { _ in
            ("text/html", Data("<p>Page</p>".utf8))
        }
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        _ = tab.displayWebView()
        let answered = page.nextResponse(for: "/needs?utm_source=site")
        tab.load(try page.url("/needs?utm_source=mail"))
        await fulfillment(of: [answered], timeout: 15)
        XCTAssertEqual(page.count("/needs"), 1)
        XCTAssertEqual(page.count("/needs?utm_source=mail"), 0)
    }

    func testALinkMeantForSafariLoadsInTheTab() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let (tab, view, page) = try await openedPage(browser)
        let next = try page.url("/next")
        await completedNavigation(of: tab) {
            view.evaluateJavaScript("location.href = 'x-safari-\(next.absoluteString)'")
        }
        XCTAssertEqual(tab.url, next)
        XCTAssertNil(tab.linkPrompt)

        let receipt = try page.url("/receipt")
        view.configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
        let opened = try await view.evaluateJavaScript("window.open('x-safari-\(receipt.absoluteString)?utm_source=shop') !== null")
        XCTAssertEqual(opened as? Bool, true, "The Safari link should open a browser window")
        let child = try XCTUnwrap(browser.tabManager.tabs.first { $0 !== tab })
        try await rendered("The child loaded the cleaned web address") {
            child.committed && child.loadedWebView?.url == receipt && child.loadedWebView?.isLoading == false
        }
        XCTAssertEqual(page.count("/receipt"), 1)
        XCTAssertEqual(view.url, next)
        XCTAssertNil(tab.linkPrompt)
        XCTAssertNil(child.linkPrompt)
    }

    func testAFrameCannotMoveTheTabWithALinkMeantForSafari() async throws {
        // A frame opening the link itself, targeting the whole tab or asking for a new window.
        let frames = [
            "const frame = document.createElement('iframe'); frame.src = link; document.body.append(frame);",
            """
            const frame = document.createElement('iframe');
            frame.srcdoc = `<a target=_top href="${link}">Away</a>`;
            frame.onload = () => frame.contentDocument.querySelector('a').click();
            document.body.append(frame);
            """,
            """
            const frame = document.createElement('iframe');
            frame.srcdoc = `<script>window.open('${link}')</script>`;
            document.body.append(frame);
            """,
        ]
        for script in frames {
            let fixture = try BrowserFixture()
            defer { fixture.remove() }
            let browser = await fixture.browser()
            let (tab, view, page) = try await openedPage(browser)
            view.configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
            let start = try page.url()
            // A refused frame must stop at navigation policy, before an app decision.
            let capture = BrowserPrivacyTests.NavigationCapture()
            capture.policyTab = tab
            capture.matchingScheme = "x-safari-http"
            view.navigationDelegate = capture
            view.uiDelegate = capture
            defer { view.navigationDelegate = tab; view.uiDelegate = tab }
            let link = "x-safari-" + (try page.url("/next").absoluteString)
            _ = try await view.callAsyncJavaScript(script, arguments: ["link": link], contentWorld: .page)
            await fulfillment(of: [capture.captured], timeout: 15)
            XCTAssertEqual(capture.policy, .cancel, script)
            XCTAssertNil(tab.linkPrompt, script)
            XCTAssertEqual(tab.url, start, script)
            XCTAssertEqual(view.url, start, script)
            XCTAssertEqual(browser.tabManager.tabs.count, 1, script)
        }
    }

    private func incoming(
        _ fixture: BrowserFixture, redirect: @escaping @MainActor (URL) async -> URL? = { _ in nil },
        handLink: @escaping @MainActor (URL, LinkApp?) async -> Bool
    ) async -> (BrowserScene, BrowserStore, BrowserProfiles) {
        let browser = await fixture.browser(handLink: handLink, redirect: redirect)
        browser.profile.linkRules.offered["Apollo"] = true
        let profiles = BrowserProfiles(original: browser.profile, support: fixture.directory)
        return (BrowserScene(profiles: profiles, sessionID: "single"), browser, profiles)
    }

    /// A link as iOS hands it to the window.
    private func deliver(_ url: URL, to scene: BrowserScene) async {
        await scene.receive(url)?.value
        if let browser = scene.browser { await settle(browser) }
    }

    /// What BrowserRootView does with a waiting entry.
    private func settle(_ browser: BrowserStore) async {
        while let entry = browser.pendingEntry {
            browser.pendingEntry = nil
            await browser.open(entry)?.value
        }
    }

    private func openedPage(_ browser: BrowserStore) async throws -> (BrowserTab, WKWebView, LocalPageFixture) {
        await browser.privacy.prepareContentRules()
        let page = try LocalPageFixture { _ in ("text/html", Data("<p>Page</p>".utf8)) }
        let url = try page.url()
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let view = tab.displayWebView()
        await completedNavigation(of: tab) { tab.load(url) }
        return (tab, view, page)
    }
}
#endif
