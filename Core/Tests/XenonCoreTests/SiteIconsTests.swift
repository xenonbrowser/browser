import Foundation
import Testing
@testable import XenonCore

@Suite("Site icons")
struct SiteIconsTests {
    private let icon = Data([1, 2, 3])
    private let storage = TestStorage()

    @Test func anIconIsKeptForItsSiteAloneUntilTheIconsAreCleared() throws {
        let store = SiteIconStore(directory: storage.directory)
        store.keep(icon, for: "example.com:8080")
        #expect(store.data(for: "example.com:8080") == icon)
        if TestStorage.recordsProtection {
            let files = try FileManager.default.contentsOfDirectory(at: store.directory, includingPropertiesForKeys: nil)
            let file = try #require(files.first)
            #expect(try TestStorage.recordedProtection(file) == .complete)
        }
        #expect(store.data(for: "example.com") == nil)
        // A name with a path in it stays a file in the store's own directory.
        store.keep(icon, for: "../outside")
        #expect(store.data(for: "../outside") == icon)
        #expect(!FileManager.default.fileExists(atPath: store.directory.deletingLastPathComponent().appending(path: "outside").path))
        store.clear()
        #expect(store.data(for: "example.com:8080") == nil)
    }

    @Test func evictsLeastRecentlyReadIconsByCountAndBytes() throws {
        let store = SiteIconStore(directory: storage.directory)
        let files = FileManager.default
        try files.createDirectory(at: store.directory, withIntermediateDirectories: true)
        // Seed a full cache left by a previous launch, with distinct access dates.
        for index in 0..<500 {
            let file = store.directory.appending(path: "icon-site-\(index)")
            try icon.write(to: file)
            try files.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(index))], ofItemAtPath: file.path)
        }
        #expect(store.data(for: "site-0") == icon)
        store.keep(icon, for: "new")
        #expect(store.data(for: "site-1") == nil)
        #expect(store.data(for: "site-0") == icon)
        #expect(store.data(for: "site-2") == icon)

        let large = store.directory.appending(path: "icon-site-3")
        let handle = try FileHandle(forWritingTo: large)
        try handle.truncate(atOffset: 25 * 1024 * 1024)
        try handle.close()
        try files.setAttributes([.modificationDate: Date(timeIntervalSince1970: 3)], ofItemAtPath: large.path)
        store.keep(icon, for: "new")
        #expect(!files.fileExists(atPath: large.path))
        #expect(store.data(for: "new") == icon)
    }

    @Test func aFailedWriteKeepsNothingAndTheNextOneSucceeds() throws {
        let store = SiteIconStore(directory: storage.directory)
        // A file where the directory belongs refuses the write on every host, whoever runs the tests.
        try Data().write(to: store.directory)
        store.keep(icon, for: "example.com")
        #expect(store.data(for: "example.com") == nil)
        store.clear()
        store.keep(icon, for: "example.com")
        #expect(store.data(for: "example.com") == icon)
    }
}

#if !SWIFT_PACKAGE && os(iOS)
import Combine
import Network
import SwiftUI
import WebKit
import XCTest
@testable import Xenon

@MainActor
final class SiteIconLifecycleTests: XCTestCase {
    func testOnlyTheCurrentFavoritePhotoCanFinishEditing() async {
        let photos = FavoritePhoto()
        var icon: QuickLink.Icon?
        let letters = QuickLink.Icon.mark("X", colour: 1)
        func delayed() -> (AsyncStream<Data>.Continuation, Task<Void, Never>) {
            let gate = AsyncStream<Data>.makeStream()
            let task = photos.load {
                var iterator = gate.stream.makeAsyncIterator()
                return await iterator.next()
            } apply: { icon = $0 }
            return (gate.continuation, task)
        }
        let (first, a) = delayed()
        photos.reset()
        icon = letters
        first.yield(LocalPageFixture.pixel)
        first.finish()
        await a.value
        XCTAssertEqual(icon, letters)
        XCTAssertFalse(photos.loading)

        let (second, b) = delayed()
        let (latest, c) = delayed()
        second.yield(LocalPageFixture.pixel)
        second.finish()
        await b.value
        XCTAssertEqual(icon, letters)
        XCTAssertTrue(photos.loading)
        latest.yield(LocalPageFixture.pixel)
        latest.finish()
        await c.value
        guard case .picture(let data) = icon else { return XCTFail("Expected the current picture") }
        XCTAssertFalse(data.isEmpty)
        XCTAssertFalse(photos.loading)
    }

    /// A cache over icons kept on the device for `sites`. Asking a site for one fails the test.
    private func icons(keeping sites: [String]) -> SiteIcons {
        let directory = makeTemporaryDirectory()
        let kept = SiteIconStore(directory: directory)
        for site in sites { kept.keep(LocalPageFixture.pixel, for: site) }
        return SiteIcons(directory: directory) { url in
            XCTFail("Warming asked \(url) for an icon")
            return nil
        }
    }

    /// One more site than a single read of the device brings in.
    private static let sites = (0...SiteIcons.batch).map { "site\($0).example" }

    /// Warms `sites` and runs `act` while the second read is held: after the first has landed and been announced
    /// to the tiles on screen, and before the second can answer.
    private func warming(_ icons: SiteIcons, then act: @escaping @MainActor (Task<Void, Never>) -> Void) async {
        let warming = Task { await icons.warm(Self.sites) }
        let held = DispatchSemaphore(value: 0)
        let changes = icons.changes(for: Self.sites[0])
        defer { withExtendedLifetime(changes) {} }
        let announced = changes.objectWillChange.first().sink { _ in
            SiteIcons.files.async {
                if !Self.signalled(held) { XCTFail("The second read of the icons was never released") }
            }
            Task { @MainActor in
                act(warming)
                held.signal()
            }
        }
        await warming.value
        announced.cancel()
    }

    func testWarmingRestoresKeptIconsWithoutAskingASite() async {
        let icons = icons(keeping: ["kept.example"])
        var broadcast = false
        let observer = icons.objectWillChange.sink { broadcast = true }
        defer { observer.cancel() }
        await icons.warm(["kept.example", "unkept.example"])
        XCTAssertFalse(broadcast, "Warming one host must not redraw unrelated tiles")
        XCTAssertNotNil(icons.kept(for: "kept.example"))
        XCTAssertNil(icons.kept(for: "unkept.example"))
    }

    func testACancelledWarmKeepsOnlyTheSitesBeforeItsUnfinishedRead() async {
        let icons = icons(keeping: Self.sites)
        await warming(icons) { $0.cancel() }
        XCTAssertNotNil(icons.kept(for: Self.sites[SiteIcons.batch - 1]))
        XCTAssertNil(icons.kept(for: Self.sites[SiteIcons.batch]))
    }

    func testAnIconReadAcrossAClearIsDropped() async {
        let icons = icons(keeping: Self.sites)
        await warming(icons) { _ in icons.clear() }
        XCTAssertNil(icons.kept(for: Self.sites[SiteIcons.batch]), "An icon read before the clear must not come back")
    }

    func testUnrecordedVisitCannotKeepItsIconOnDisk() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let local = try LocalPageFixture { path in
            if path == "/mark.png" { return ("image/png", LocalPageFixture.pixel) }
            return ("text/html", Data("<link rel='icon' href='/mark.png'>".utf8))
        }
        let page = try local.url()
        let site = try XCTUnwrap(AddressSuggestions.site(of: page))
        let disk = SiteIconStore(directory: fixture.directory.appending(path: "Icons"))
        let icons = SiteIcons(directory: disk.directory) { _ in LocalPageFixture.pixel }
        let browser = await fixture.browser(icons: icons)
        await browser.privacy.prepareContentRules()
        browser.privacy.addUnrecordedSite(try XCTUnwrap(page.host))
        XCTAssertTrue(browser.privacy.isUnrecorded(page))
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let found = expectation(description: "Discovered the unrecorded page’s icon")
        let observation = tab.$faviconURL.compactMap { $0 }.first().sink { _ in found.fulfill() }
        defer { observation.cancel() }
        await completedNavigation(of: tab) { tab.load(page); _ = tab.displayWebView() }
        await fulfillment(of: [found], timeout: 15)
        // A tile can request the same icon while the visit's download is in flight.
        await icons.keep(from: try XCTUnwrap(tab.faviconURL), for: site, since: icons.generation)
        XCTAssertNil(disk.data(for: site))
        XCTAssertNil(icons.kept(for: site))
        browser.privacy.setExcludeAdultSites(true)
        defer { browser.privacy.setExcludeAdultSites(false) }
        await browser.profile.adultSiteUpdate?.value
        await icons.keep(from: page, for: "example.adult", since: icons.generation)
        XCTAssertNil(disk.data(for: "example.adult"))
    }

    func testUnrecordedSiteDropsOnlyUnsavedIconsIncludingLateDownloads() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let disk = SiteIconStore(directory: fixture.directory.appending(path: "Icons"))
        let kept = ["book.example.org", "favorite.example.org", "other.test"]
        let removed = ["example.org", "sub.example.org:8080"]
        for site in kept + removed { disk.keep(LocalPageFixture.pixel, for: site) }
        try fixture.write([Bookmark(title: "Book", url: URL(string: "https://book.example.org/")!)], key: BrowserStore.Keys.bookmarks)
        try fixture.write([QuickLink(title: "Favorite", address: "https://favorite.example.org")], key: BrowserStore.Keys.shortcuts)
        var exclude: (() -> Void)?
        let icons = SiteIcons(directory: disk.directory) { _ in
            exclude?()
            return LocalPageFixture.pixel
        }
        let browser = await fixture.browser(icons: icons)
        await icons.warm(["example.org"])
        XCTAssertNotNil(icons.kept(for: "example.org"))
        exclude = { [weak browser] in browser?.privacy.addUnrecordedSite("example.org") }
        await icons.keep(from: URL(string: "https://late.example.org/icon"), for: "late.example.org", since: icons.generation)
        XCTAssertNil(icons.kept(for: "example.org"))
        let reopened = SiteIcons(directory: disk.directory)
        await reopened.warm(kept + removed + ["late.example.org"])
        for site in kept { XCTAssertNotNil(reopened.kept(for: site), site) }
        for site in removed + ["late.example.org"] { XCTAssertNil(disk.data(for: site), site) }
    }

    func testSameSiteLinkDropsThePreviousDocumentsIcon() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let local = try LocalPageFixture { path in
            if path == "/mark.png" { return ("image/png", LocalPageFixture.pixel) }
            let html = path == "/" ? """
                <link rel="icon" href="/mark.png"><a href="/next">Next</a>
                <script>
                const from = Array.from;
                Array.from = function (items, ...args) {
                    if (items instanceof NodeList) return [{href: location.origin + '/forged.png'}];
                    return from.call(this, items, ...args);
                };
                </script>
                """ : "<p>Next</p>"
            return ("text/html", Data(html.utf8))
        }
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let first = try local.url()
        let mark = try local.url("/mark.png")
        let icon = expectation(description: "Discovered the first document's icon")
        let observation = tab.$faviconURL.compactMap { $0 }.first().sink { url in
            XCTAssertEqual(url, mark, "Page scripts must not substitute the tab icon")
            icon.fulfill()
        }
        defer { observation.cancel() }
        await completedNavigation(of: tab) { tab.load(first); _ = tab.displayWebView() }
        await fulfillment(of: [icon], timeout: 15)
        let view = try XCTUnwrap(tab.loadedWebView)
        await completedNavigation(of: tab) { view.evaluateJavaScript("document.querySelector('a').click()", completionHandler: nil) }
        XCTAssertEqual(tab.url, try local.url("/next"))
        XCTAssertNil(tab.faviconURL)
    }

    func testCorruptIconBytesAreNeverShownOrKeptAndAnotherAddressReplacesThem() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let url = try XCTUnwrap(URL(string: "https://icons.test/icon.png"))
        let changed = try XCTUnwrap(URL(string: "https://icons.test/changed.png"))
        let store = SiteIconStore(directory: fixture.directory.appending(path: "Icons"))
        var answers = [Data("not an image".utf8), LocalPageFixture.pixel]
        let icons = SiteIcons(directory: store.directory) { _ in answers.removeFirst() }
        let truncated = LocalPageFixture.pixel.prefix(8)
        store.keep(truncated, for: "icons.test")

        let corrupt = await icons.keep(from: url, for: "icons.test", since: icons.generation)
        XCTAssertNil(corrupt)
        XCTAssertNil(icons.kept(for: "icons.test"))
        XCTAssertEqual(store.data(for: "icons.test"), truncated, "An answer that is no image must not be written")

        let replaced = await icons.keep(from: changed, for: "icons.test", since: icons.generation)
        XCTAssertNotNil(replaced)
        XCTAssertNotNil(icons.kept(for: "icons.test"))
        XCTAssertEqual(store.data(for: "icons.test"), LocalPageFixture.pixel)
    }

    /// Icons over a directory of their own, asked for over the network as the app does.
    private func downloading() -> SiteIcons {
        let directory = FileManager.default.temporaryDirectory.appending(path: "XenonTests.\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return SiteIcons(directory: directory)
    }

    func testASiteThatAnswersWithoutAnIconIsAskedOnceUntilTheIconsAreCleared() async throws {
        // The refusal's body is an icon, so showing one would mean that the body of an error was read.
        let path = "/apple-touch-icon.png"
        let refusing = try LocalPageFixture(forbids: path) { _ in ("image/png", LocalPageFixture.pixel) }
        let page = try LocalPageFixture { _ in ("text/html", LocalPageFixture.pixel) }
        for (answer, local) in ["refused": refusing, "a page": page] {
            let icons = downloading()
            let url = try local.url(path)
            for _ in 1...3 {
                let icon = await icons.keep(from: url, for: "icons.test", since: icons.generation)
                XCTAssertNil(icon, answer)
            }
            XCTAssertEqual(local.count(path), 1, answer)
            icons.clear()
            _ = await icons.keep(from: url, for: "icons.test", since: icons.generation)
            XCTAssertEqual(local.count(path), 2, answer)
        }
    }

    func testIconRequestsUseTheProfilesCurrentWebKitProxy() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        // URLSession connects directly to loopback destinations even with a proxy set.
        // Only the proxy is local. It refuses the tunnel without resolving the target.
        let proxy = try LocalPageFixture(forbids: "icons.invalid:443") { _ in ("text/plain", Data()) }
        let browser = await fixture.browser(icons: downloading())
        let icons = browser.profile.siteIcons
        let port = try XCTUnwrap(NWEndpoint.Port(rawValue: UInt16(try XCTUnwrap(proxy.url().port))))
        browser.profile.websiteDataStore.proxyConfigurations = [
            ProxyConfiguration(httpCONNECTProxy: .hostPort(host: "127.0.0.1", port: port))
        ]
        let target = try XCTUnwrap(URL(string: "https://icons.invalid/icon"))
        _ = await icons.keep(from: target, for: "icons.invalid", since: icons.generation)
        XCTAssertEqual(proxy.submissions("icons.invalid:443").first, "CONNECT ", proxy.trace())
    }

    func testShieldsCheckTheSiteBeforeFetchingAnIconAndAtEveryRedirect() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let destination = try LocalPageFixture { _ in ("image/png", LocalPageFixture.pixel) }
        let port = try XCTUnwrap(destination.url().port)
        let target = try XCTUnwrap(URL(string: "http://localhost:\(port)/icon"))
        let first = try LocalPageFixture(redirects: ["/redirect": target]) { _ in ("text/html", Data()) }
        let browser = await fixture.browser(icons: downloading())
        let icons = browser.profile.siteIcons
        let site = try XCTUnwrap(AddressSuggestions.site(of: first.url()))
        let redirect = try first.url("/redirect")
        let icon = await icons.keep(from: redirect, for: site, since: icons.generation)
        XCTAssertNil(icon)
        XCTAssertEqual(destination.count("/icon"), 0)
        XCTAssertEqual(first.count("/redirect"), 1)
        browser.profile.shieldExceptions.insert("127.0.0.1")
        let allowed = await icons.keep(from: redirect, for: site, since: icons.generation)
        XCTAssertNotNil(allowed)
        XCTAssertEqual(destination.count("/icon"), 1)
    }

    func testShieldedIconsShareARegistrableDomainButNotAPublicSuffix() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        var asked = [URL]()
        let icons = SiteIcons(directory: makeTemporaryDirectory()) { asked.append($0); return nil }
        let browser = await fixture.browser(icons: icons)
        let same = try XCTUnwrap(URL(string: "https://cdn.example.co.uk/icon"))
        let other = try XCTUnwrap(URL(string: "https://tracker.co.uk/icon"))
        let file = URL(fileURLWithPath: "/icon")
        for icon in [same, other, file] {
            _ = await icons.keep(from: icon, for: "news.example.co.uk", since: icons.generation)
        }
        XCTAssertEqual(asked, [same])
        browser.profile.preferences.privacy.shieldLevel = .off
        for icon in [other, file] {
            _ = await icons.keep(from: icon, for: "news.example.co.uk", since: icons.generation)
        }
        XCTAssertEqual(asked, [same, other])
    }

    func testAnIconWhoseConnectionFailedIsAskedForAgain() async throws {
        let path = "/apple-touch-icon.png"
        let local = try LocalPageFixture(truncateFirst: path) { _ in ("image/png", LocalPageFixture.pixel) }
        let icons = downloading()
        let url = try local.url(path)
        let interrupted = await icons.keep(from: url, for: "icons.test", since: icons.generation)
        XCTAssertNil(interrupted)
        let complete = await icons.keep(from: url, for: "icons.test", since: icons.generation)
        XCTAssertNotNil(complete)
        XCTAssertEqual(local.count(path), 2)
    }

    func testADownloadedIconIsAnnouncedToATileThatFoundNone() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "XenonTests.\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let icons = SiteIcons(directory: directory) { _ in LocalPageFixture.pixel }
        // The tab overview's tile, which only looks on the device.
        let found = await icons.keep(from: nil, for: "icons.test", since: icons.generation)
        XCTAssertNil(found)
        var announced = false
        let changes = icons.changes(for: "icons.test")
        let observer = changes.objectWillChange.sink { announced = true }
        defer { withExtendedLifetime(changes) {} }
        defer { observer.cancel() }
        let url = try XCTUnwrap(URL(string: "https://icons.test/icon.png"))
        let downloaded = await icons.keep(from: url, for: "icons.test", since: icons.generation)
        XCTAssertNotNil(downloaded)
        XCTAssertTrue(announced, "A tile already on screen must draw the icon a page's visit brings in")
    }

    func testTheTabOverviewReadsAKeptIconWithoutAskingTheSite() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let local = try LocalPageFixture { path in
            path == "/" ? ("text/html", Data("<link rel='icon' href='/mark.png'>".utf8)) : ("image/png", LocalPageFixture.pixel)
        }
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let page = try local.url()
        let found = expectation(description: "The tab knows its icon's address")
        let observation = tab.$faviconURL.first { $0 != nil }.sink { _ in found.fulfill() }
        defer { observation.cancel() }
        await completedNavigation(of: tab) { tab.load(page); _ = tab.displayWebView() }
        await fulfillment(of: [found], timeout: 15)

        // A cache of the overview's own: only a tile it draws brings the icon into memory.
        let site = try XCTUnwrap(AddressSuggestions.site(of: page))
        let icons = icons(keeping: [site])
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView:
            TabOverview(workspace: BrowserLayout(size: window.bounds.size, division: nil, split: false),
                        band: nil, pageInsets: EdgeInsets(), addressEdge: .top, addressRoom: 0,
                        covers: .constant(true), openSettings: { _ in }, close: {}, page: tab.set)
                .environment(browser).environment(\.profileIcons, icons).defaultAppStorage(fixture.defaults))
        defer { makingKey(window)() }
        window.isHidden = false
        try await rendered("Overview loaded the kept icon") { icons.kept(for: site) != nil }
        // A request the overview had made would reach the site before this one, which follows it.
        _ = try await URLSession.shared.data(from: local.url("/after.png"))
        XCTAssertEqual(local.count("/mark.png"), 0)
    }

    func testCopiesFromTheSharedSessionAreRemovedOnce() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let cache = URLCache(memoryCapacity: 1_000_000, diskCapacity: 1_000_000,
                             directory: fixture.directory.appending(path: "Shared"))
        let cookies = try XCTUnwrap(URLSessionConfiguration.ephemeral.httpCookieStorage)
        let url = try XCTUnwrap(URL(string: "https://icons.test/icon.png"))
        let cookie = try XCTUnwrap(HTTPCookie(properties: [.name: "seen", .value: "1", .domain: "icons.test", .path: "/"]))
        func fill() {
            cache.storeCachedResponse(CachedURLResponse(
                response: URLResponse(url: url, mimeType: "image/png", expectedContentLength: 3, textEncodingName: nil),
                data: Data([1, 2, 3])), for: URLRequest(url: url))
            cookies.setCookie(cookie)
        }
        fill()
        XCTAssertNotNil(cache.cachedResponse(for: URLRequest(url: url)))
        XCTAssertEqual(cookies.cookies?.count, 1)

        await SiteIcons.removeSharedCopies(defaults: fixture.defaults, cache: cache, cookies: cookies)
        XCTAssertNil(cache.cachedResponse(for: URLRequest(url: url)))
        XCTAssertEqual(cookies.cookies, [])

        fill()
        await SiteIcons.removeSharedCopies(defaults: fixture.defaults, cache: cache, cookies: cookies)
        XCTAssertEqual(cookies.cookies?.count, 1, "A later launch must leave the shared session alone")
    }

    func testAnIconTheDeviceCannotStoreIsStillShown() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let url = try XCTUnwrap(URL(string: "https://icons.test/icon.png"))
        let store = SiteIconStore(directory: fixture.directory.appending(path: "Icons"))
        try Data().write(to: store.directory)
        let icons = SiteIcons(directory: store.directory) { _ in LocalPageFixture.pixel }

        let shown = await icons.keep(from: url, for: "icons.test", since: icons.generation)
        XCTAssertNotNil(shown)
        XCTAssertNotNil(icons.kept(for: "icons.test"))
        XCTAssertNil(store.data(for: "icons.test"))
    }

    func testConcurrentMissesShareOneFetchAndRenderingNeverReadsTheFile() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let site = "icons.test"
        let url = try XCTUnwrap(URL(string: "https://icons.test/icon.png"))
        let directory = fixture.directory.appending(path: "Icons")
        let initial = SiteIconStore(directory: directory)
        initial.keep(LocalPageFixture.pixel, for: "cached.test")
        let started = expectation(description: "The first fetch began")
        let gate = AsyncStream<Data>.makeStream()
        var calls = [URL]()
        let icons = SiteIcons(directory: directory) { request in
            calls.append(request)
            if calls.count == 1 {
                started.fulfill()
                var iterator = gate.stream.makeAsyncIterator()
                return await iterator.next()
            }
            return LocalPageFixture.pixel
        }
        XCTAssertNil(icons.kept(for: "cached.test"))
        let localOnly = await icons.keep(from: nil, for: site, since: icons.generation)
        XCTAssertNil(localOnly)
        XCTAssertTrue(calls.isEmpty)
        XCTAssertNil(initial.data(for: site))
        let first = Task { await icons.keep(from: url, for: site, since: 0) }
        await fulfillment(of: [started], timeout: 15)
        let localFinished = expectation(description: "Local-only lookup finishes while the download is held")
        let privateTile = Task {
            let result = await icons.keep(from: nil, for: site, since: icons.generation)
            XCTAssertNil(result)
            localFinished.fulfill()
        }
        await fulfillment(of: [localFinished], timeout: 15)
        let second = Task { await icons.keep(from: url, for: site, since: 0) }
        gate.continuation.yield(LocalPageFixture.pixel)
        gate.continuation.finish()
        await privateTile.value
        let firstResult = await first.value
        let secondResult = await second.value
        XCTAssertNotNil(firstResult)
        XCTAssertNotNil(secondResult)
        XCTAssertNotNil(icons.kept(for: site))
        XCTAssertEqual(initial.data(for: site), LocalPageFixture.pixel)
        // A private tile can restore an earlier regular visit without a source URL.
        let localHit = await icons.keep(from: nil, for: "cached.test", since: icons.generation)
        XCTAssertNotNil(localHit)
        XCTAssertNotNil(icons.kept(for: "cached.test"))
        let reopened = SiteIcons(directory: directory) { request in calls.append(request); return nil }
        let restored = await reopened.keep(from: url, for: "cached.test", since: reopened.generation)
        XCTAssertNotNil(restored)
        XCTAssertEqual(calls, [url])
    }
}
#endif
