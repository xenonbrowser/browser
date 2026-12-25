#if !SWIFT_PACKAGE && os(iOS)
import Combine
import Foundation
import SwiftUI
import UIKit
import WebKit
import XCTest
import os
@testable import Xenon
import XenonCore

extension BrowserSessionTests {
    func testOnlyOneWindowOffersAnInterruptedForegroundSession() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let first = await fixture.browser()
        first.returnToForeground()
        XCTAssertNil(first.interruptedSession)
        first.noteBackgrounding()
        let clean = await fixture.browser()
        clean.returnToForeground()
        XCTAssertNil(clean.interruptedSession, "Background eviction is a clean exit")

        let second = fixture.launch(sceneID: "second", sharing: clean)
        await second.finishRestoration()
        second.returnToForeground()
        XCTAssertNil(second.interruptedSession)
        clean.noteBackgrounding()
        // Simulate losing the process with the second scene still active.
        let relaunched = await fixture.browser()
        relaunched.returnToForeground()
        let interruption = try XCTUnwrap(relaunched.interruptedSession)
        let other = fixture.launch(sceneID: "other", sharing: relaunched)
        await other.finishRestoration()
        other.returnToForeground()
        XCTAssertNil(other.interruptedSession)
        relaunched.interruptedSession = nil
        relaunched.noteBackgrounding()
        relaunched.returnToForeground()
        XCTAssertNil(relaunched.interruptedSession)
        let next = await fixture.browser()
        next.returnToForeground()
        XCTAssertNotEqual(try XCTUnwrap(next.interruptedSession), interruption)
    }

    func testDefaultBrowserOfferWaitsForHighlightDismissal() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        fixture.defaults.set("0.0.0", forKey: "xenon.version")
        fixture.defaults.set(true, forKey: "xenon.walkthrough.seen")
        let browser = await fixture.browser()
        let tab = try XCTUnwrap(browser.selectedTab)
        var opportunities = 0
        func startPageVisible() -> Bool {
            opportunities += 1
            return true
        }
        XCTAssertTrue(browser.beginHighlights())
        await browser.prepareDefaultBrowserOffer(in: tab, isVisible: startPageVisible)
        XCTAssertEqual(opportunities, 0, "The upgrade still owns the start page")
        browser.dismissHighlights()
        await browser.prepareDefaultBrowserOffer(in: tab, isVisible: startPageVisible)
        XCTAssertEqual(opportunities, 1)
    }

    func testHighlightsWaitForOneRegularWindowAndSurviveInterruption() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        fixture.defaults.set("0.0.0", forKey: "xenon.version")
        fixture.defaults.set(true, forKey: "xenon.walkthrough.seen")
        fixture.defaults.set(false, forKey: BrowserTab.cookiePopupsKey)
        let first = await fixture.browser()
        let other = fixture.launch(sceneID: "other", sharing: first)
        await other.finishRestoration()
        XCTAssertFalse(first.owesNotes)
        let regular = try XCTUnwrap(first.selectedTab)
        let secret = first.newTab(isPrivate: true)
        XCTAssertFalse(first.beginHighlights())
        first.select(regular)
        first.splitTabID = secret.id
        XCTAssertFalse(first.beginHighlights())
        first.splitTabID = nil
        first.pendingEntry = .init(url: URL(string: "https://incoming.example")!)
        XCTAssertFalse(first.beginHighlights())
        first.pendingEntry = nil
        XCTAssertTrue(first.beginHighlights())
        XCTAssertFalse(other.beginHighlights())
        first.deferHighlights()
        XCTAssertFalse(first.beginHighlights())
        XCTAssertTrue(other.beginHighlights())
        other.profile.discard(sceneID: "other")
        let replacement = fixture.launch(sceneID: "replacement", sharing: first)
        await replacement.finishRestoration()
        XCTAssertTrue(replacement.beginHighlights(), "Discarding the presenting window must release its reservation")
        other.dismissHighlights()
        replacement.deferHighlights()

        let resumed = await fixture.browser()
        XCTAssertTrue(resumed.beginHighlights())
        resumed.dismissHighlights()
        let acknowledged = await fixture.browser()
        XCTAssertFalse(acknowledged.beginHighlights())
        XCTAssertFalse(acknowledged.profile.replayHighlights.isEmpty)
        XCTAssertFalse(fixture.defaults.bool(forKey: BrowserTab.cookiePopupsKey))

        // An older profile may still have its own version stamp from before
        // highlights belonged to the installation. Switching is not an upgrade.
        let profiles = BrowserProfiles(original: acknowledged.profile, support: fixture.directory)
        let work = profiles.create(name: "Work")
        let window = try XCTUnwrap(profiles.assign(work, to: "single"))
        await window.finishRestoration()
        window.profile.defaults.set("0.0.0", forKey: "xenon.version")
        _ = profiles.assign(nil, to: "single")
        let reopened = BrowserProfiles(original: fixture.launch().profile, support: fixture.directory)
        let switched = try XCTUnwrap(reopened.assign(work, to: "single"))
        await switched.finishRestoration()
        XCTAssertFalse(switched.hasPendingUpdate, "Switching profiles must not queue What’s New again")
        XCTAssertFalse(switched.beginHighlights())
        XCTAssertEqual(switched.profile.replayHighlights.map(\.id), acknowledged.profile.replayHighlights.map(\.id))
        await reopened.remove(work)
    }

    func testRendererLossBeforeFirstPaintOffersRecoveryWithoutReplayingThePage() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let page = try XCTUnwrap(URL(string: "https://restore.example/"))
        try fixture.write([BrowserFixture.Tab(title: "Restore", url: page, group: nil, selected: true)],
                          key: "browser.session.v1")
        let browser = await fixture.browser()
        let tab = try XCTUnwrap(browser.selectedTab)
        tab.showAtLaunch(UIImage(), scrolledTo: 10)
        let view = tab.displayWebView()
        tab.webViewWebContentProcessDidTerminate(view)
        XCTAssertTrue(tab.hasDrawn)
        XCTAssertNil(tab.launchPicture)
        XCTAssertNotNil(tab.lastError)
        XCTAssertEqual(tab.pageError?.kind, .crashed)
        XCTAssertTrue(tab.canRetryFailedNavigation)
        XCTAssertFalse(view.isLoading)
        XCTAssertTrue(browser.history.isEmpty)
        tab.load(URL(string: "about:blank")!)
        XCTAssertNil(tab.lastError)
        XCTAssertNil(tab.pageError)
        XCTAssertEqual(tab.url?.absoluteString, "about:blank")
    }

    func testInterruptedFirstNavigationRetiresItsCover() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let tab = await fixture.browser().newTab(url: URL(string: "https://waiting.example/"))
        let view = tab.displayWebView()
        tab.showAtLaunch(UIImage(), scrolledTo: 0)
        tab.webView(view, didFailProvisionalNavigation: nil, withError: URLError(.cancelled))
        XCTAssertNil(tab.launchPicture)
        XCTAssertTrue(tab.hasDrawn)
        XCTAssertNotNil(tab.lastError)
        XCTAssertEqual(tab.title, "waiting.example", "The failed tab must be identifiable in Tabs")
    }

    func testSceneChangeReturnsBeforeSnapshotObserversRun() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let key = "browser.session.v1"
        let saved = expectation(description: "The latest tab reached defaults")
        let last = try XCTUnwrap(URL(string: "about:blank#last"))
        let observer = NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification, object: fixture.defaults)
            .first { @Sendable in
                guard let data = ($0.object as? UserDefaults)?.data(forKey: key) else { return false }
                return String(decoding: data, as: UTF8.self).contains("#last")
            }.sink { @Sendable _ in saved.fulfill() }
        defer { observer.cancel() }
        browser.newTab(url: URL(string: "about:blank#first"))
        browser.noteLeaving()
        browser.noteBackgrounding()
        browser.newTab(url: last)
        browser.noteLeaving()
        XCTAssertEqual(fixture.defaults.writeCount(key), 0, "Scene changes must return without draining the writer")
        await fulfillment(of: [saved], timeout: 15)
        XCTAssertEqual(try fixture.read([BrowserFixture.Tab].self, key: key).last?.url, last)
    }

    func testLaunchDoesNotReadTheLibraryOnMain() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = fixture.launch()
        XCTAssertNotNil(browser.selectedTab)
        await browser.finishRestoration()
        XCTAssertFalse(fixture.defaults.readLibraryOnMain)
    }

    func testAddressAndSplitRemainUsableWhileTheLibraryIsHeld() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let first = URL(string: "https://first.example/")!
        let second = URL(string: "https://second.example/")!
        try fixture.write([Bookmark(title: "First", url: first)], key: "browser.bookmarks.v1")
        try fixture.write([HistoryEntry(title: "First", url: first)], key: "browser.history.v1")
        let started = expectation(description: "Library read is waiting")
        let release = DispatchSemaphore(value: 0)
        fixture.defaults.beforeLibraryRead = {
            started.fulfill()
            if release.wait(timeout: .now() + 15) != .success { XCTFail("Controls waited on storage") }
        }
        let browser = fixture.launch()
        await fulfillment(of: [started], timeout: 15)
        XCTAssertFalse(browser.startPageReady, "The start page must not draw before its favorites and history are read")
        let front = try XCTUnwrap(browser.selectedTab)
        let other = browser.newTab(isPrivate: true, select: false, url: first)
        browser.openInSplitView(other)
        browser.navigate(second.absoluteString, in: front)
        browser.toggleBookmark(for: front)
        browser.clearHistory()
        let saving = browser.noteLeaving()
        browser.select(other)
        XCTAssertTrue(browser.splitTab === front)
        XCTAssertEqual(front.url, second)
        browser.close(other)
        XCTAssertTrue(browser.selectedTab === front)
        release.signal()
        await saving.value
        let pages = try fixture.read([Bookmark].self, key: "browser.bookmarks.v1")
        XCTAssertEqual(pages.map(\.url), [second, first])
        XCTAssertTrue(try fixture.read([HistoryEntry].self, key: "browser.history.v1").isEmpty)
        XCTAssertEqual(try fixture.read([BrowserFixture.Tab].self, key: "browser.session.v1").map(\.url), [second])
    }

    private func launchHoldingSession(_ fixture: BrowserFixture) async -> (BrowserStore, DispatchSemaphore) {
        let reading = expectation(description: "The saved tabs are being read")
        let held = DispatchSemaphore(value: 0)
        let first = OSAllocatedUnfairLock(initialState: true)
        // Only this window's first read waits, and every exit releases it.
        fixture.defaults.beforeSessionRead = {
            guard first.withLock({ defer { $0 = false }; return $0 }) else { return }
            reading.fulfill()
            if !Self.signalled(held) { XCTFail("The saved tabs were never released") }
        }
        let browser = fixture.launch()
        await fulfillment(of: [reading], timeout: 15)
        return (browser, held)
    }

    func testAWindowsStartPageWaitsForItsOwnSavedTabs() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let page = try XCTUnwrap(URL(string: "https://front.example/"))
        try fixture.write([BrowserFixture.Tab(title: "Front", url: page, group: nil, selected: true)],
                          key: "browser.session.v1")
        let (browser, held) = await launchHoldingSession(fixture)
        defer { held.signal() }
        // Another window of the profile is ready, so this one still owes only its own saved tabs.
        let other = fixture.launch(sceneID: "other", sharing: browser)
        await other.finishRestoration()
        XCTAssertTrue(other.startPageReady)
        XCTAssertNil(browser.selectedTab?.url)
        XCTAssertFalse(browser.startPageReady, "The placeholder must not draw a start page a website is about to replace")
        var readyAtSwap: Bool?
        let swap = browser.$tabs.dropFirst().first().sink { _ in readyAtSwap = browser.startPageReady }
        defer { swap.cancel() }
        held.signal()
        await browser.finishRestoration()
        XCTAssertEqual(readyAtSwap, false)
        XCTAssertEqual(browser.tabs.map(\.url), [page])
        XCTAssertEqual(browser.selectedTab?.url, page)
        XCTAssertTrue(browser.startPageReady)
    }

    private func seedLaunchPicture(in fixture: BrowserFixture, matching: Bool = true,
                                   image: Data? = LocalPageFixture.pixel) throws -> URL {
        let page = try XCTUnwrap(URL(string: "https://front.example/"))
        try fixture.write([BrowserFixture.Tab(title: "Start", url: nil, group: nil, selected: nil),
                           BrowserFixture.Tab(title: "Front", url: page, group: nil, selected: true)],
                          key: "browser.session.v1")
        let metadata: [String: Any] = ["url": matching ? page.absoluteString : "https://other.example/", "top": 42]
        fixture.defaults.set(try JSONSerialization.data(withJSONObject: metadata), forKey: "browser.launchPicture.v1")
        try image?.write(to: fixture.directory.appending(path: "LaunchPicture.jpg"))
        return page
    }

    func testRestoredWebsiteHasItsPictureAtFirstSelection() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let page = try seedLaunchPicture(in: fixture)
        let browser = fixture.launch()
        var picture: UIImage?
        let selection = browser.$selectedTabID.dropFirst().first().sink { id in
            picture = browser.tabs.first { $0.id == id }?.launchPicture
        }
        defer { selection.cancel() }
        await browser.finishRestoration()
        XCTAssertEqual(browser.selectedTab?.url, page)
        XCTAssertNotNil(picture, "The first selection published a website without its saved picture")
    }

    func testUnavailableOrDisabledLaunchPictureStillRestoresTheWebsite() async throws {
        let cases: [(image: Data?, matching: Bool, previews: Bool)] = [
            (nil, true, true), (Data([0]), true, true),
            (LocalPageFixture.pixel, false, true), (LocalPageFixture.pixel, true, false)
        ]
        for (image, matching, previews) in cases {
            let reason = "bytes=\(image?.count ?? 0) matching=\(matching) previews=\(previews)"
            let fixture = try BrowserFixture()
            defer { fixture.remove() }
            let page = try seedLaunchPicture(in: fixture, matching: matching, image: image)
            fixture.defaults.set(previews, forKey: BrowserTab.previewSettingKey)
            let browser = await fixture.browser()
            XCTAssertEqual(browser.selectedTab?.url, page, reason)
            XCTAssertNil(browser.selectedTab?.launchPicture, reason)
        }
    }

    func testInvalidatingPreviewsDuringRestoreDiscardsThePreparedPicture() async throws {
        for clearHistory in [true, false] {
            let fixture = try BrowserFixture()
            defer { fixture.remove() }
            let page = try seedLaunchPicture(in: fixture)
            let (browser, held) = await launchHoldingSession(fixture)
            defer { held.signal() }
            if clearHistory {
                browser.clearHistory()
            } else {
                // Turning previews off invalidates the visible tabs, even if enabled again before the read returns.
                fixture.defaults.set(false, forKey: BrowserTab.previewSettingKey)
                browser.tabs.forEach { $0.clearPagePreview() }
                fixture.defaults.set(true, forKey: BrowserTab.previewSettingKey)
            }
            held.signal()
            await browser.finishRestoration()
            XCTAssertEqual(browser.selectedTab?.url, page)
            XCTAssertNil(browser.selectedTab?.launchPicture, clearHistory ? "History cleared" : "Previews invalidated")
        }
    }

    func testPrivateTabOpenedDuringRestoreDoesNotInheritTheSameSitesPicture() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let page = try seedLaunchPicture(in: fixture)
        let (browser, held) = await launchHoldingSession(fixture)
        defer { held.signal() }
        let front = browser.newTab(isPrivate: true, url: page)
        held.signal()
        await browser.finishRestoration()
        XCTAssertTrue(browser.selectedTab === front)
        XCTAssertTrue(browser.tabs.contains { !$0.isPrivate && $0.url == page })
        XCTAssertTrue(browser.tabs.allSatisfy { $0.launchPicture == nil })
    }

    func testTheStartPageIsReadyOnceItsKeptIconsAndPicturesAreInMemory() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let directory = fixture.directory.appending(path: "Icons")
        let kept = SiteIconStore(directory: directory)
        kept.keep(LocalPageFixture.pixel, for: "favorite.example")
        kept.keep(LocalPageFixture.pixel, for: "visited.example")
        let photo = LocalPageFixture.pixel
        try fixture.write([QuickLink(title: "Favorite", address: "https://favorite.example"),
                           QuickLink(title: "Photo", address: "https://photo.example", icon: .picture(photo))],
                          key: "browser.shortcuts.v1")
        try fixture.write(["https://visited.example/", "https://unkept.example/"].map {
            HistoryEntry(title: $0, url: try XCTUnwrap(URL(string: $0)))
        }, key: "browser.history.v1")
        let icons = SiteIcons(directory: directory) { url in
            XCTFail("The start page waited on \(url)")
            return nil
        }
        let browser = fixture.launch(icons: icons)
        let ready = expectation(description: "The start page is ready")
        var shown: (favorite: UIImage?, visited: UIImage?, unkept: UIImage?, photo: UIImage?)?
        let observer = browser.$startPageReady.first { $0 }.sink { _ in
            shown = (icons.kept(for: "favorite.example"), icons.kept(for: "visited.example"),
                     icons.kept(for: "unkept.example"), icons.picture(for: photo))
            ready.fulfill()
        }
        defer { observer.cancel() }
        await fulfillment(of: [ready], timeout: 15)
        await browser.finishRestoration()
        XCTAssertNotNil(shown?.favorite, "A favorite's kept icon must be in memory when the page is drawn")
        XCTAssertNotNil(shown?.visited, "A card's kept icon must be in memory when the page is drawn")
        XCTAssertNotNil(shown?.photo, "A favorite's chosen picture must be decoded when the page is drawn")
        XCTAssertNil(shown?.unkept)
    }

    /// One more visit than a single read of the device brings in, each with a kept icon.
    private func keptVisits(in fixture: BrowserFixture) throws -> (icons: SiteIcons, sites: [String]) {
        let directory = fixture.directory.appending(path: "Icons")
        let kept = SiteIconStore(directory: directory)
        let sites = (0...SiteIcons.batch).map { "visit\($0).example" }
        for site in sites { kept.keep(LocalPageFixture.pixel, for: site) }
        try fixture.write(sites.map { HistoryEntry(title: $0, url: try XCTUnwrap(URL(string: "https://\($0)/"))) },
                          key: "browser.history.v1")
        return (SiteIcons(directory: directory) { url in
            XCTFail("A library list asked \(url) for an icon")
            return nil
        }, sites)
    }

    func testLaunchBringsInTheKeptIconsOfALibraryListsFirstRows() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let (icons, sites) = try keptVisits(in: fixture)
        _ = await fixture.browser(icons: icons)
        XCTAssertNotNil(icons.kept(for: sites[SiteIcons.batch - 1]))
        XCTAssertNil(icons.kept(for: sites[SiteIcons.batch]), "Rows further down wait until their list is opened")
    }

    func testOpeningALibraryListBringsInTheKeptIconsOfItsLaterRows() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let (icons, sites) = try keptVisits(in: fixture)
        let browser = await fixture.browser(icons: icons)
        await browser.warmIcons(in: .history)
        XCTAssertNotNil(icons.kept(for: sites[SiteIcons.batch]))
    }

    func testKeychainDoesNotGateOrdinaryNavigationOrPrivateLocking() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let started = expectation(description: "The Keychain read is waiting")
        let release = DispatchSemaphore(value: 0)
        let token = UUID().uuidString
        let session = KagiSession(read: {
            XCTAssertFalse(Thread.isMainThread)
            started.fulfill()
            if release.wait(timeout: .now() + 15) != .success { XCTFail("Controls waited on Keychain") }
            return token
        }, write: { _ in })
        let browser = fixture.launch(kagi: session)
        await fulfillment(of: [started], timeout: 15)
        let tab = try XCTUnwrap(browser.selectedTab)
        browser.navigate("https://ordinary.example/", in: tab)
        let secret = browser.newTab(isPrivate: true, select: false)
        await browser.setPrivateLock(true)
        browser.noteBackgrounding()
        XCTAssertTrue(browser.isLocked(secret))
        XCTAssertEqual(tab.url?.host, "ordinary.example")
        release.signal()
        await browser.finishRestoration()
        XCTAssertEqual(browser.kagiToken, token)
        XCTAssertTrue(browser.isLocked(secret))
    }

    func testFirstPageShowsRunHeadingBeforeDeferredScriptFinishes() async throws {
        let requested = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        // Commit while parsing, then let WebKit paint while DOMContentLoaded is independently held.
        let parse = DispatchSemaphore(value: 0)
        let path = "/sample/project/actions/runs/42"
        let local = try LocalPageFixture(resumeHTML: {
            if parse.wait(timeout: .now() + 15) != .success { XCTFail("Parser never released") }
        }) { route in
            if route == "/deferred.js" {
                requested.signal()
                if release.wait(timeout: .now() + 15) != .success { XCTFail("Deferred script never released") }
                return ("text/javascript", Data())
            }
            guard route == path || route == "/empty" else { return nil }
            print("first-page request \(ContinuousClock.now)")
            return ("text/html", Data("""
                <!doctype html><meta name="viewport" content="width=device-width">
                <style>h1 {margin: 35vh auto; text-align:center; font: bold 36px system-ui; color:#ff00ff}</style>
                <script>addEventListener('DOMContentLoaded', () => window.ready = true)</script>
                <body><h1>\(route == path ? "Run #42" : "")</h1>
                <script defer src="/deferred.js"></script></body>
                """.utf8))
        }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        for (index, route) in ["direct", "reuse", "new", "empty"].enumerated() {
            let fixture = try BrowserFixture()
            defer { fixture.remove() }
            fixture.defaults.set(true, forKey: "xenon.walkthrough.seen")
            let clock = CoverClock()
            let browser = fixture.launch(clock: clock, handLink: { _, _ in XCTFail("Unexpected handoff"); return false })
            await browser.finishRestoration()
            await browser.prepareContentRules()
            let original = try XCTUnwrap(browser.selectedTab)
            if route == "new" { browser.open(try local.url("/other")) }
            let url = try local.url(route == "empty" ? "/empty" : path)
            func mark(_ event: String) { print("first-page \(route) \(event) \(ContinuousClock.now)") }
            mark("entry")
            if route == "direct" { browser.navigate(url.absoluteString, in: original) } else { browser.open(url) }
            let tab = try XCTUnwrap(browser.selectedTab)
            XCTAssertEqual(tab === original, route != "new")
            XCTAssertFalse(tab.isPrivate)
            let window = UIWindow(windowScene: scene)
            window.overrideUserInterfaceStyle = .light
            window.rootViewController = UIHostingController(rootView:
                BrowserRootView(windowScene: scene).environmentObject(browser).defaultAppStorage(fixture.defaults))
            defer { window.isHidden = true; window.rootViewController = nil }
            let committed = expectation(description: "Run document committed")
            let observer = tab.$committed.first(where: { $0 }).sink { _ in mark("commit"); committed.fulfill() }
            let reveal = tab.$hasDrawn.first(where: { $0 }).sink { _ in mark("uncover") }
            defer { reveal.cancel(); observer.cancel() }
            try await completedNavigation(of: tab, action: {
                _ = tab.displayWebView()
                window.isHidden = false
                window.layoutIfNeeded()
            }, during: {
                defer { mark("release"); release.signal() }
                mark("process ready")
                await fulfillment(of: [clock.started, committed], timeout: 15)
                let view = try XCTUnwrap(tab.loadedWebView)
                let state = try await view.evaluateJavaScript("document.readyState")
                parse.signal()
                XCTAssertEqual(state as? String, "loading")
                let held = await Task.detached { Self.signalled(requested) }.value
                guard held else { return XCTFail("Missing deferred script request") }
                mark("script held")
                for blank in (route == "empty" ? [true, false] : [false]) {
                    if route == "empty", !blank {
                        _ = try await view.evaluateJavaScript("document.querySelector('h1').textContent = 'Run #42'")
                    }
                    _ = try await view.callAsyncJavaScript(
                        "await new Promise(done => requestAnimationFrame(() => requestAnimationFrame(done)))",
                        contentWorld: .defaultClient)
                    mark("layout")
                    let screen = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                        XCTAssertTrue(window.drawHierarchy(in: window.bounds, afterScreenUpdates: true))
                    }
                    mark(blank ? "empty sample" : "heading sample")
                    let ready = try await view.evaluateJavaScript("!!window.ready")
                    XCTAssertEqual(ready as? Bool, false, "DOMContentLoaded must still be pending")
                    let attachment = XCTAttachment(image: screen)
                    attachment.name = "\(route)-\(blank ? "waiting" : "run")"
                    attachment.lifetime = .keepAlways
                    add(attachment)
                    XCTAssertEqual(try containsRunHeading(screen), !blank, "Xenon obscured the run heading for \(route)")
                }
            })
            XCTAssertEqual(local.count(url.path), route == "empty" ? 1 : index + 1)
            XCTAssertEqual(browser.history.map(\.visitCount), [1])
        }
    }

    // Only the heading's glyphs use magenta. Count ink, not the document's background or its load state.
    private func containsRunHeading(_ image: UIImage) throws -> Bool {
        let bitmap = try XCTUnwrap(CGContext(data: nil, width: 256, height: 256, bitsPerComponent: 8,
                                             bytesPerRow: 1024, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        bitmap.draw(try XCTUnwrap(image.cgImage), in: CGRect(x: 0, y: 0, width: 256, height: 256))
        let rgba = try XCTUnwrap(bitmap.data).assumingMemoryBound(to: UInt8.self)
        return stride(from: 0, to: 256 * 1024, by: 4).count {
            rgba[$0] > 200 && rgba[$0 + 1] < 70 && rgba[$0 + 2] > 200
        } > 20
    }

    func testNativeDeadlineRetiresCoverWithoutAWebKitReplyAndOpensThePageOnceItsRulesArrive() async throws {
        let local = try LocalPageFixture { _ in ("text/html", Data("<title>Restored</title>".utf8)) }
        let restoredURL = try local.url("/restored")
        let clock = CoverClock()
        let tab = BrowserTab(url: restoredURL, restoring: true, clock: clock, websiteDataStore: .nonPersistent())
        tab.showAtLaunch(UIImage(), scrolledTo: 20)
        let revealed = expectation(description: "The native cover ended")
        let observer = tab.$hasDrawn.first(where: { $0 }).sink { _ in revealed.fulfill() }
        defer { observer.cancel() }
        let view = tab.displayWebView()
        await fulfillment(of: [clock.started], timeout: 15)
        XCTAssertNotNil(tab.launchPicture)
        clock.advance()
        await fulfillment(of: [revealed], timeout: 15)
        XCTAssertNil(tab.launchPicture)
        XCTAssertTrue(tab.canRetryFailedNavigation)
        XCTAssertEqual(tab.pageError?.kind, .timedOut)
        XCTAssertEqual(tab.pageError?.allowsMiniGame, true)
        XCTAssertFalse(view.isLoading, "The deadline must not bypass pending privacy rules")
        XCTAssertEqual(local.count("/restored"), 0)

        // On a slow launch the rules arrive after the deadline. The page the tab held for them never reached the
        // network, so it opens then, still as a restored page and not a new history visit.
        var countedVisits: [Bool] = []
        tab.onNavigation = { _, _, _, countsAsVisit in countedVisits.append(countsAsVisit) }
        await completedNavigation(of: tab) {
            tab.configurePrivacy(ruleList: nil, filters: [], settings: PrivacySettings())
        }
        XCTAssertEqual(local.count("/restored"), 1)
        XCTAssertNil(tab.pageError)
        XCTAssertEqual(countedVisits, [false])
    }

    func testSupersededFailuresAndDownloadsCannotRetireAReplacement() throws {
        let tab = BrowserTab(websiteDataStore: .nonPersistent())
        let view = tab.displayWebView()
        let old = try XCTUnwrap(view.loadHTMLString("Old", baseURL: nil))
        tab.webView(view, didStartProvisionalNavigation: old)
        let replacement = try XCTUnwrap(view.loadHTMLString("New", baseURL: nil))
        tab.webView(view, didStartProvisionalNavigation: replacement)
        let handoff = NSError(domain: "WebKitErrorDomain", code: 102)
        tab.webView(view, didFailProvisionalNavigation: old, withError: handoff)
        XCTAssertFalse(tab.hasDrawn)
        XCTAssertNil(tab.lastError)
        tab.webView(view, didFailProvisionalNavigation: replacement, withError: handoff)
        XCTAssertTrue(tab.hasDrawn)
        XCTAssertNotNil(tab.lastError)
    }

    func testBackgroundedRestoreDefersLoadingUntilReturnToForeground() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let local = try LocalPageFixture { _ in ("text/html", Data("<title>Restored</title>".utf8)) }
        let restoredURL = try local.url("/restored")
        try fixture.write([BrowserFixture.Tab(title: "Restored", url: restoredURL, group: nil, selected: true)],
                          key: "browser.session.v1")
        let browser = await fixture.browser()
        await browser.prepareContentRules()
        let tab = try XCTUnwrap(browser.selectedTab)
        browser.noteBackgrounding()

        let view = tab.displayWebView()
        XCTAssertEqual(local.count("/restored"), 0, "A backgrounded scene must not start restored network loads")
        XCTAssertFalse(view.isLoading)
        XCTAssertNil(tab.lastError)

        await completedNavigation(of: tab) { browser.returnToForeground() }
        XCTAssertEqual(local.count("/restored"), 1)
        XCTAssertNil(tab.lastError)
        XCTAssertTrue(browser.history.isEmpty, "Resuming a restored tab must not record a duplicate history visit")
        await browser.noteLeaving().value
    }

    func testNativeDeadlineRetiresCoverWithoutAbortingAnActiveLoad() async throws {
        let requested = expectation(description: "The slow page request reached the local fixture")
        let release = DispatchGroup()
        release.enter()
        var released = false
        let releaseOnce = {
            guard !released else { return }
            released = true
            release.leave()
        }
        defer { releaseOnce() }
        let local = try LocalPageFixture { path in
            if path == "/slow", release.wait(timeout: .now()) == .timedOut {
                requested.fulfill()
                if release.wait(timeout: .now() + 15) != .success { XCTFail("Slow page never released") }
            }
            return ("text/html", Data("<title>Slow Page</title><body style='height:2000px'>Slow</body>".utf8))
        }
        let slowURL = try local.url("/slow")
        let clock = CoverClock()
        let tab = BrowserTab(url: slowURL, restoring: true, clock: clock, websiteDataStore: .nonPersistent())
        tab.configurePrivacy(ruleList: nil, filters: [], settings: PrivacySettings())
        tab.showAtLaunch(UIImage(), scrolledTo: 120)
        let revealed = expectation(description: "The native cover retired while loading continued")
        let observer = tab.$hasDrawn.first(where: { $0 }).sink { _ in revealed.fulfill() }
        defer { observer.cancel() }

        let view = tab.displayWebView()
        let hostWindow = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)
        let host = try XCTUnwrap(hostWindow)
        view.frame = CGRect(x: 0, y: 0, width: 320, height: 480)
        host.addSubview(view)
        defer { view.removeFromSuperview() }
        view.layoutIfNeeded()
        await fulfillment(of: [clock.started, requested], timeout: 15)
        clock.advance()
        await fulfillment(of: [revealed], timeout: 15)

        XCTAssertNil(tab.launchPicture)
        XCTAssertNil(tab.lastError, "The cover deadline must not fail an active network navigation")
        XCTAssertTrue(view.isLoading)

        // At launch the empty document can lay out taller than the view before the page commits. WebKit keeps
        // that size until the page's first frame, which for this page comes after the load finishes and
        // returns it to the top.
        view.scrollView.contentSize = CGSize(width: view.bounds.width, height: 2 * view.bounds.height)
        await completedNavigation(of: tab) { releaseOnce() }
        // The tab restores the position two frames after the page loads; these two frames run after its own.
        _ = try await view.callAsyncJavaScript(
            "await new Promise(done => requestAnimationFrame(() => requestAnimationFrame(done)))",
            contentWorld: .defaultClient)
        XCTAssertNil(tab.lastError)
        XCTAssertEqual(tab.url, slowURL)
        XCTAssertGreaterThan(view.scrollView.contentOffset.y, 0,
                             "Retiring the cover before commit must still restore the saved scroll position")
    }

    func testSelectedProfileCanOpenItsFirstPageBeforeAnotherSceneActivation() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let site = try LocalPageFixture { _ in ("text/html", Data("<body>Profile landing</body>".utf8)) }
        let url = try site.url("/landing")
        let first = await fixture.browser()
        let profiles = BrowserProfiles(original: first.profile, support: fixture.directory)
        let id = profiles.create()
        let selected = await profiles.select(id, in: "single")
        let work = try XCTUnwrap(selected)
        let tab = try XCTUnwrap(work.selectedTab)
        let view = tab.displayWebView()
        let window = try showing(view)
        defer { window.isHidden = true }
        let finished = await completedNavigation(of: tab) { work.open(url) }
        XCTAssertNil(tab.pageError, "Selection must release the first address without a scene phase change")
        if finished {
            let text = try await view.evaluateJavaScript("document.body.innerText")
            XCTAssertEqual(text as? String, "Profile landing")
            XCTAssertTrue(tab.hasDrawn)
        }
        XCTAssertEqual(site.count("/landing"), 1)
        await profiles.remove(id)
    }

    func testSwitchingBackCompletesTheFirstPageAlreadyInFlight() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let requested = expectation(description: "First page reached the origin")
        let firstRequest = OSAllocatedUnfairLock(initialState: true)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let site = try LocalPageFixture { path in
            guard path == "/first" else { return nil }
            if firstRequest.withLock({ first in defer { first = false }; return first }) {
                requested.fulfill()
                if release.wait(timeout: .now() + 15) != .success { XCTFail("First response was not released") }
            }
            return ("text/html", Data("<body>First page</body>".utf8))
        }
        let first = await fixture.browser()
        let profiles = BrowserProfiles(original: first.profile, support: fixture.directory)
        let id = profiles.create()
        let work = try XCTUnwrap(profiles.assign(id, to: "single"))
        await work.finishRestoration()
        await work.prepareContentRules()
        let tab = try XCTUnwrap(work.selectedTab)
        let view = tab.displayWebView()
        let window = try showing(view)
        defer { window.isHidden = true }
        guard await pageProcessAnswers(view) else { return }
        let url = try site.url("/first")
        tab.load(url)
        await fulfillment(of: [requested], timeout: 10)
        XCTAssertTrue(profiles.assign(nil, to: "single") === first)
        XCTAssertTrue(profiles.assign(id, to: "single") === work)
        work.returnToForeground()
        XCTAssertTrue(view.isLoading, "Switching back stranded the first page before its response")
        guard await completedNavigation(of: tab, action: { release.signal() }) else { return }
        let text = try await view.evaluateJavaScript("document.body.innerText")
        XCTAssertEqual(text as? String, "First page")
        XCTAssertEqual(site.count("/first"), 1)
        await profiles.remove(id)
    }

    func testBackgroundInterruptedNavigationRecoversOnceOnReturnToForeground() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let firstRequested = expectation(description: "The first load is in flight before backgrounding")
        let secondRequested = expectation(description: "The second load is in flight before backgrounding")
        final class HeldPaths: @unchecked Sendable {
            private let lock = NSLock()
            private var paths: Set<String> = ["/first", "/second"]
            func take(_ path: String) -> Bool { lock.withLock { paths.remove(path) != nil } }
        }
        let heldPaths = HeldPaths()
        let firstRelease = DispatchGroup()
        firstRelease.enter()
        let secondRelease = DispatchGroup()
        secondRelease.enter()
        var releasedFirst = false
        var releasedSecond = false
        let releaseFirst = {
            guard !releasedFirst else { return }
            releasedFirst = true
            firstRelease.leave()
        }
        let releaseSecond = {
            guard !releasedSecond else { return }
            releasedSecond = true
            secondRelease.leave()
        }
        defer {
            releaseFirst()
            releaseSecond()
        }
        let local = try LocalPageFixture { path in
            let shouldHold = heldPaths.take(path)
            if shouldHold, path == "/first" {
                firstRequested.fulfill()
                if firstRelease.wait(timeout: .now() + 15) != .success { XCTFail("First page never released") }
            } else if shouldHold, path == "/second" {
                secondRequested.fulfill()
                if secondRelease.wait(timeout: .now() + 15) != .success { XCTFail("Second page never released") }
            }
            return ("text/html", Data("<title>Recovered</title>".utf8))
        }
        let firstURL = try local.url("/first")
        let secondURL = try local.url("/second")
        let browser = await fixture.browser()
        await browser.prepareContentRules()
        let tab = try XCTUnwrap(browser.selectedTab)
        let view = tab.displayWebView()
        // Time the held request from the load, not from WebKit launching the page's process.
        guard await pageProcessAnswers(view) else { return }

        let firstNav = try XCTUnwrap(view.load(URLRequest(url: firstURL)))
        tab.webView(view, didStartProvisionalNavigation: firstNav)
        await fulfillment(of: [firstRequested], timeout: 15)
        browser.noteBackgrounding()
        tab.webView(view, didFailProvisionalNavigation: firstNav,
                    withError: URLError(.networkConnectionLost, userInfo: [NSURLErrorFailingURLErrorKey: firstURL]))
        XCTAssertNil(tab.lastError, "A background connection drop must defer instead of stranding the tab on an error")
        XCTAssertEqual(local.count("/first"), 1)

        releaseFirst()
        await completedNavigation(of: tab) { browser.returnToForeground() }
        XCTAssertNil(tab.lastError)
        XCTAssertEqual(local.count("/first"), 2)

        // A queued failure delivered just after returning to foreground retries once, then surfaces real errors.
        let secondNav = try XCTUnwrap(view.load(URLRequest(url: secondURL)))
        tab.webView(view, didStartProvisionalNavigation: secondNav)
        await fulfillment(of: [secondRequested], timeout: 15)
        browser.noteBackgrounding()
        browser.returnToForeground()
        await completedNavigation(of: tab) {
            tab.webView(view, didFailProvisionalNavigation: secondNav,
                        withError: URLError(.cannotConnectToHost, userInfo: [NSURLErrorFailingURLErrorKey: secondURL]))
            releaseSecond()
        }
        XCTAssertNil(tab.lastError)
        XCTAssertEqual(local.count("/second"), 2)

        let foregroundFailNav = try XCTUnwrap(view.load(URLRequest(url: secondURL)))
        tab.webView(view, didStartProvisionalNavigation: foregroundFailNav)
        tab.webView(view, didFailProvisionalNavigation: foregroundFailNav,
                    withError: URLError(.cannotConnectToHost, userInfo: [NSURLErrorFailingURLErrorKey: secondURL]))
        XCTAssertNotNil(tab.lastError, "A genuine foreground failure must still show recovery immediately")
        await browser.noteLeaving().value
    }

    func testReturningToWorkRecoversOnlyThePageWhoseProcessEnded() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let site = try LocalPageFixture { path in
            ("text/html", Data("<title>Work</title><input id='draft'><p>\(path)</p>".utf8))
        }
        let first = await fixture.browser()
        let profiles = BrowserProfiles(original: first.profile, support: fixture.directory)
        let id = profiles.create(name: "Work")
        let work = try XCTUnwrap(profiles.assign(id, to: "single"))
        await work.finishRestoration()
        await work.prepareContentRules()
        let url = try site.url("/work")
        let tab = try XCTUnwrap(work.selectedTab)
        let view = tab.displayWebView()
        let window = try showing(view)
        defer { window.isHidden = true }
        guard await completedNavigation(of: tab, action: { tab.load(url) }) else { return }
        _ = try await view.evaluateJavaScript("document.querySelector('#draft').value = 'unfinished'")

        // A live page should survive ordinary switches without a new navigation.
        XCTAssertTrue(profiles.assign(nil, to: "single") === first)
        XCTAssertTrue(profiles.assign(id, to: "single") === work)
        work.returnToForeground()
        XCTAssertTrue(work.selectedTab?.displayWebView() === view)
        let draft = try await view.evaluateJavaScript("document.querySelector('#draft').value")
        XCTAssertEqual(draft as? String, "unfinished")
        XCTAssertEqual(site.count("/work"), 1)

        // The same trip after WebKit reclaimed the hidden renderer needs one safe restore.
        XCTAssertTrue(profiles.assign(nil, to: "single") === first)
        tab.webViewWebContentProcessDidTerminate(view)
        XCTAssertNil(tab.pageError, "Returning to Work must not show Page Stopped Responding for a parked page")
        XCTAssertFalse(view.isLoading)
        XCTAssertEqual(site.count("/work"), 1)
        guard tab.pageError == nil else { return }
        XCTAssertTrue(profiles.assign(id, to: "single") === work)
        guard await completedNavigation(of: tab, action: { work.returnToForeground() }) else { return }
        let text = try await view.evaluateJavaScript("document.querySelector('p').textContent")
        XCTAssertEqual(text as? String, "/work")
        XCTAssertEqual(site.count("/work"), 2)
        XCTAssertEqual(work.history.first(where: { $0.url == tab.url })?.visitCount, 1)
        await profiles.remove(id)
    }

    func testBackgroundWebContentTerminationRecoversVisibleTabAndDefersHiddenTab() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let local = try LocalPageFixture { path in
            ("text/html", Data("<title>\(path)</title>".utf8))
        }
        let frontURL = try local.url("/front")
        let hiddenURL = try local.url("/hidden")
        let browser = await fixture.browser()
        await browser.prepareContentRules()
        let hidden = browser.newTab(url: hiddenURL)
        await completedNavigation(of: hidden) { _ = hidden.displayWebView() }
        let front = browser.newTab(url: frontURL)
        await completedNavigation(of: front) { _ = front.displayWebView() }
        let frontView = try XCTUnwrap(front.loadedWebView)
        let hiddenView = try XCTUnwrap(hidden.loadedWebView)
        XCTAssertEqual(browser.history.first(where: { $0.url == frontURL })?.visitCount, 1)
        XCTAssertEqual(browser.history.first(where: { $0.url == hiddenURL })?.visitCount, 1)

        browser.noteBackgrounding()
        front.webViewWebContentProcessDidTerminate(frontView)
        hidden.webViewWebContentProcessDidTerminate(hiddenView)
        XCTAssertNil(front.lastError)
        XCTAssertNil(hidden.lastError)
        XCTAssertEqual(local.count("/front"), 1, "Must not reload while backgrounded")
        XCTAssertEqual(local.count("/hidden"), 1, "Must not reload hidden tabs while backgrounded")

        await completedNavigation(of: front) { browser.returnToForeground() }
        XCTAssertNil(front.lastError)
        XCTAssertEqual(local.count("/front"), 2)
        XCTAssertEqual(local.count("/hidden"), 1, "Hidden tabs wait until selected")
        XCTAssertEqual(browser.history.first(where: { $0.url == frontURL })?.visitCount, 1)

        await completedNavigation(of: hidden) { browser.select(hidden) }
        XCTAssertNil(hidden.lastError)
        XCTAssertEqual(local.count("/hidden"), 2)
        XCTAssertEqual(browser.history.first(where: { $0.url == hiddenURL })?.visitCount, 1)

        // A live foreground termination on the visible tab shows recovery instead of auto-reloading in a loop.
        hidden.webViewWebContentProcessDidTerminate(hiddenView)
        XCTAssertNotNil(hidden.lastError)
        XCTAssertTrue(hidden.canRetryFailedNavigation)
        await browser.noteLeaving().value
    }

    func testFoldingReloadsAPageWhoseProcessEndedOnceWithoutAnotherVisit() async throws {
        let (browser, tab, local) = try await foldingPage()
        defer { withExtendedLifetime(local) {} }
        let view = try XCTUnwrap(tab.loadedWebView)

        // The scene stays active while the page moves between the displays.
        browser.noteHinge(from: 0, to: 20)
        guard await completedNavigation(of: tab, action: { tab.webViewWebContentProcessDidTerminate(view) }) else { return }
        XCTAssertNil(tab.pageError)
        XCTAssertEqual(local.count("/page"), 2)
        XCTAssertEqual(browser.history.first(where: { $0.url == tab.url })?.visitCount, 1)

        browser.noteHinge(from: 20, to: 180)
        tab.webViewWebContentProcessDidTerminate(view)
        XCTAssertNil(tab.pageError)
        tab.webViewWebContentProcessDidTerminate(view)
        XCTAssertEqual(tab.pageError?.kind, .crashed, "A page that ends again before it reloads must not loop")
        XCTAssertTrue(tab.canRetryFailedNavigation)
        await browser.noteLeaving().value
    }

    func testFoldingNeverSendsAFormAgain() async throws {
        let (browser, tab, local) = try await foldingPage()
        defer { withExtendedLifetime(local) {} }
        let view = try XCTUnwrap(tab.loadedWebView)
        guard await completedNavigation(of: tab, action: {
            view.evaluateJavaScript("document.forms[0].submit()", completionHandler: nil)
        }) else { return }
        XCTAssertEqual(local.count("/sent"), 1)

        browser.noteHinge(from: 0, to: 20)
        tab.webViewWebContentProcessDidTerminate(view)
        XCTAssertEqual(tab.pageError?.kind, .crashed)
        XCTAssertFalse(view.isLoading)
        XCTAssertEqual(local.count("/sent"), 1)
        await browser.noteLeaving().value
    }

    func testAHingeAtRestLeavesAStoppedPageOnItsError() async throws {
        let (browser, tab, local) = try await foldingPage()
        defer { withExtendedLifetime(local) {} }
        // Half open on a table, the hinge still reports small changes.
        for (old, new) in [(90.0, 94.0), (94.0, 89.0), (89.0, 93.0)] { browser.noteHinge(from: old, to: new) }
        tab.webViewWebContentProcessDidTerminate(try XCTUnwrap(tab.loadedWebView))
        XCTAssertEqual(tab.pageError?.kind, .crashed)
        XCTAssertEqual(local.count("/page"), 1)
        await browser.noteLeaving().value
    }

    private func foldingPage() async throws -> (BrowserStore, BrowserTab, LocalPageFixture) {
        let fixture = try BrowserFixture()
        addTeardownBlock { fixture.remove() }
        let local = try LocalPageFixture { path in
            ("text/html", Data("<title>\(path)</title><form method='post' action='/sent'></form>".utf8))
        }
        let browser = await fixture.browser()
        await browser.prepareContentRules()
        let tab = browser.newTab(url: try local.url("/page"))
        await completedNavigation(of: tab) { _ = tab.displayWebView() }
        XCTAssertEqual(local.count("/page"), 1)
        return (browser, tab, local)
    }

    func testProcessLossGraceExpiresSoLaterForegroundCrashShowsRecovery() async throws {
        for folding in [false, true] {
            let local = try LocalPageFixture { _ in ("text/html", Data("<title>Idle</title>".utf8)) }
            let pageURL = try local.url("/idle")
            let clock = CoverClock()
            let tab = BrowserTab(clock: clock, websiteDataStore: .nonPersistent())
            tab.configurePrivacy(ruleList: nil, filters: [], settings: PrivacySettings())
            await completedNavigation(of: tab) {
                tab.load(pageURL)
                _ = tab.displayWebView()
            }
            let view = try XCTUnwrap(tab.loadedWebView)
            XCTAssertEqual(local.count("/idle"), 1)

            var backgrounded = !folding
            tab.isSceneBackgrounded = { backgrounded }
            if !folding { tab.noteBackgrounding() }

            let graceArmed = clock.expectSleep("Grace window armed, folding: \(folding)")
            let graceEnded = clock.expectFinish("Grace window elapsed, folding: \(folding)")
            backgrounded = false
            if folding { tab.noteFolding() } else { tab.resumeAfterForeground() }
            await fulfillment(of: [graceArmed], timeout: 15)
            clock.advance()
            await fulfillment(of: [graceEnded], timeout: 15)
            await Task.yield()

            tab.webViewWebContentProcessDidTerminate(view)
            XCTAssertNotNil(tab.lastError, "A crash after the grace window must present recovery instead of reloading")
            XCTAssertTrue(tab.canRetryFailedNavigation)
            XCTAssertEqual(local.count("/idle"), 1)
        }
    }

    func testCancelledImportLeavesFoldersAndBookmarksUntouched() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let page = Bookmark(title: "Keep", url: URL(string: "https://keep.example/")!)
        browser.keepBookmark(page)
        let transfer = Task {
            try await browser.importBookmarks([Bookmark(title: "New", url: URL(string: "https://new.example/")!)],
                                              folders: [[Bookmark.Folder("New")]])
        }
        transfer.cancel()
        do {
            _ = try await transfer.value
            XCTFail("Cancelled import committed")
        } catch is CancellationError {}
        XCTAssertEqual(browser.bookmarks, [page])
        XCTAssertTrue(browser.folders.isEmpty)
    }

    func testSessionSaveNotifiesDefaultsObserversOnMainBeforeSceneExit() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let saved = expectation(description: "The session was saved without a scene change")
        let observer = NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification, object: fixture.defaults)
            .first { @Sendable in ($0.object as? UserDefaults)?.data(forKey: "browser.session.v1") != nil }
            .sink { @Sendable _ in
                XCTAssertTrue(Thread.isMainThread, "A snapshot worker must never enter SwiftUI's defaults observers")
                saved.fulfill()
            }
        defer { observer.cancel() }

        let page = try XCTUnwrap(URL(string: "https://saved.example/"))
        browser.newTab(url: page)
        await fulfillment(of: [saved], timeout: 15)
        await browser.noteLeaving().value
        let restoredURL = await fixture.browser().selectedTab?.url
        XCTAssertEqual(restoredURL, page)
    }

    func testSuggestionsReuseOneRankingUntilTheEditOrLibraryChanges() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        defer { browser.noteLeaving() }
        let tab = try XCTUnwrap(browser.selectedTab)
        let privateTab = browser.newTab(isPrivate: true, select: false)
        func matches() async -> AddressSuggestions.LocalResults {
            await browser.suggestions(for: "loc", in: tab).value
        }
        let earlier = browser.suggestions(for: "lo", in: tab)
        let original = await matches()
        XCTAssertTrue(earlier.isCancelled)
        let cached = await matches() === original
        XCTAssertTrue(cached)
        let changed = await browser.suggestions(for: "local", in: tab).value
        XCTAssertFalse(changed === original)
        let page = try XCTUnwrap(URL(string: "http://localhost:8080/article"))
        tab.load(page)
        tab.onNavigation?(tab, page, "Local article", true)
        let visited = await matches()
        let cachedVisit = await matches() === visited
        XCTAssertTrue(cachedVisit)
        XCTAssertEqual(visited.completion?.url, visited.sites.first?.url)
        XCTAssertEqual(visited.completion?.url.absoluteString, "http://localhost:8080/")
        XCTAssertEqual(visited.pages(besides: []).first?.url, page)
        XCTAssertTrue(visited.pages(besides: [page]).isEmpty)
        let privateMatch = await browser.suggestions(for: "loc", in: privateTab).value.sites.contains { $0.host == "localhost:8080" }
        XCTAssertFalse(privateMatch)
        browser.toggleBookmark(for: tab)
        let saved = await matches()
        XCTAssertEqual(saved.pages(besides: []).first?.symbol, "bookmark")
        XCTAssertFalse(visited === saved)
        browser.addShortcut(name: "Other", address: "http://local.test:9000/")
        let includesFavorite = await matches().sites.contains { $0.host == "local.test:9000" }
        XCTAssertTrue(includesFavorite)
        let refreshed = await matches() === saved
        XCTAssertFalse(refreshed)
        browser.clearHistory()
        let pages = await matches().pages(besides: []).map(\.url)
        XCTAssertEqual(pages, [page])
    }

}

private final class CoverClock: Clock, @unchecked Sendable {
    let now = ContinuousClock.now
    let minimumResolution = Duration.nanoseconds(1)
    let started = XCTestExpectation(description: "Native deadline is armed")
    private let lock = NSLock()
    private var nextSleep: XCTestExpectation?
    private var nextFinish: XCTestExpectation?
    private let ticks = AsyncStream<Void>.makeStream()

    func expectSleep(_ description: String) -> XCTestExpectation {
        let expectation = XCTestExpectation(description: description)
        lock.withLock { nextSleep = expectation }
        return expectation
    }

    func expectFinish(_ description: String) -> XCTestExpectation {
        let expectation = XCTestExpectation(description: description)
        lock.withLock { nextFinish = expectation }
        return expectation
    }

    func sleep(until deadline: ContinuousClock.Instant, tolerance: Duration?) async throws {
        XCTAssertEqual(now.duration(to: deadline), .seconds(3))
        let (sleepExpectation, finishExpectation) = lock.withLock {
            let pair = (nextSleep, nextFinish)
            nextSleep = nil
            nextFinish = nil
            return pair
        }
        (sleepExpectation ?? started).fulfill()
        for await _ in ticks.stream { break }
        try Task.checkCancellation()
        finishExpectation?.fulfill()
    }

    func advance() { ticks.continuation.yield(()) }
}
#endif
