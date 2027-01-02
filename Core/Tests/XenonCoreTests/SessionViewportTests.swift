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

extension BrowserSessionTestCase {
    /// Read the rendered CSS height, not just the saved preference. The article is 300vh.
    func assertViewport(_ view: WKWebView, in window: UIWindow, zoom: Int,
                        file: StaticString = #filePath, line: UInt = #line) async throws {
        let height = window.bounds.height
        let matched = try await underHostCeiling("no viewport at \(zoom)%", file: file, line: line) {
            try await view.callAsyncJavaScript("""
                const deadline = performance.now() + 5000;
                do {
                    await new Promise(requestAnimationFrame);
                    const scale = visualViewport.scale;
                    const vh = document.body.getBoundingClientRect().height * scale / 3;
                    if (Math.round(scale * 100) === zoom && Math.abs(vh - height) <= 2) return true;
                } while (performance.now() < deadline);
                return false;
                """, arguments: ["zoom": zoom, "height": height], contentWorld: .page) as? Bool ?? false
        }
        XCTAssertEqual(matched, true, file: file, line: line)
    }
}

final class SessionViewportTests: BrowserSessionTestCase {
    func testThumbnailRefreshDoesNotReplaceTheLaunchPicture() async throws {
        let page = try article()
        try await withBrowserWindow { browser, _ in
            let tab = try XCTUnwrap(browser.tabManager.selectedTab)
            let view = try await self.loadArticle(page, in: tab)
            try await self.rendered("Initial thumbnail") { tab.snapshots.cachedPreview != nil }
            tab.snapshots.clearPagePreview()
            var picture: UIImage?
            // Both requests start on the main actor before WebKit delivers either picture.
            tab.snapshots.capturePagePreview { picture = $0 }
            tab.snapshots.capturePagePreview()
            try await self.rendered("Replacement thumbnail") { tab.snapshots.cachedPreview != nil }
            let full = try XCTUnwrap(picture, "A thumbnail replaced the launch picture")
            XCTAssertEqual(full.size.width, view.bounds.width, accuracy: 1)
        }
    }

    func testFirstTabOverviewShowsThePageThatDarkenedAfterLoading() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        fixture.defaults.set("On", forKey: BrowserTab.darkPagesKey)
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let local = try LocalPageFixture { _ in ("text/html", Data("""
            <!doctype html><meta name="color-scheme" content="dark">
            <style>html { background:white; color-scheme:dark }</style><body></body>
            """.utf8)) }
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let view = tab.displayWebView()
        let window = try showingPane(of: tab, in: browser)
        defer { window.isHidden = true; window.rootViewController = nil }
        let page = try local.url()
        await completedNavigation(of: tab) { tab.load(page) }
        try await rendered("Load-finish tab preview") { tab.snapshots.cachedPreview != nil }
        let saved = try XCTUnwrap(tab.snapshots.cachedPreview?.cgImage)
        let thumbnail = try pixels { $0.draw(saved, in: CGRect(x: 0, y: 0, width: 1, height: 1)) }[0]
        XCTAssertGreaterThan(thumbnail.red, 200, "The load-finish preview should still be light")

        guard try await underHostCeiling("The page did not paint its new background", {
            _ = try await view.callAsyncJavaScript("""
                document.documentElement.style.background = '#132947';
                await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)));
                """, contentWorld: .page)
        }) != nil else { return }
        let centre = CGPoint(x: window.bounds.midX, y: window.bounds.midY)
        let visible = try shownColours(in: window, at: [centre])[0]
        XCTAssertTrue(matches(visible, [19, 41, 71]), "The page should now be dark: \(visible)")

        // Mount and sample in the same turn as the request, before WebKit can deliver the replacement.
        tab.snapshots.capturePagePreview()
        let first = try mountOverview(of: browser, in: fixture, flying: tab)
        defer { first.isHidden = true; first.rootViewController = nil }
        let opening = try shownColours(in: first, at: [centre], attachment: "First overview frame")[0]
        XCTAssertTrue(matches(opening, visible), "First overview frame \(opening) should match the visible page \(visible)")
    }

    func testDefaultZoomLeavesTheViewportAloneUntilZoomedAndRestoresItOnReset() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let page = try article()
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let view = tab.displayWebView()
        let window = try showing(view)
        defer { window.isHidden = true; window.rootViewController = nil }
        let address = try page.url()
        guard await completedNavigation(of: tab, action: { tab.load(address) }) else { return }
        // Count entry into PageZoom, including an evaluation that leaves the viewport unchanged.
        view.configuration.userContentController.addUserScript(WKUserScript(source: """
            let state;
            window.zoomReads = 0;
            Object.defineProperty(window, 'xenonZoom', {
              configurable: true, get() { zoomReads++; return state; }, set(value) { state = value; }
            });
            """, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .defaultClient))
        guard await completedNavigation(of: tab, action: { tab.reload() }) else { return }
        let reads = try await view.evaluateJavaScript("zoomReads", contentWorld: .defaultClient)
        XCTAssertEqual(reads as? Int, 0, "An untouched document ran PageZoom at 100%")
        let viewport = "document.querySelector('meta[name=viewport]')"
        tab.zoom = 1.25
        let scaled = try await underHostCeiling("WebKit did not scale the viewport") {
            try await view.callAsyncJavaScript("""
                const meta = \(viewport);
                while (!meta.content.includes('1.25')) await new Promise(requestAnimationFrame);
                const evaluations = zoomReads;
                window.zoomObserver = xenonZoom.observer;
                return evaluations;
                """, contentWorld: .defaultClient) as? Int ?? 0
        }
        XCTAssertGreaterThan(scaled ?? 0, 0)
        tab.zoom = 1
        let restored = try await underHostCeiling("WebKit did not restore the viewport") {
            try await view.callAsyncJavaScript("""
                const meta = \(viewport);
                while (meta.content.includes('1.25')) await new Promise(requestAnimationFrame);
                const original = meta.content;
                meta.content = 'width=800';
                return [original, String(zoomObserver.takeRecords().length)];
                """, contentWorld: .defaultClient) as? [String] ?? []
        }
        XCTAssertEqual(restored, ["width=device-width,initial-scale=1", "0"])
    }

    func testAddressFloatsOverTheFullPageAndZoomKeepsItsHeight() async throws {
        let page = try article()
        try await withBrowserWindow(privateTab: true) { browser, window in
            let tab = try XCTUnwrap(browser.tabManager.selectedTab)
            let view = try await loadArticle(page, in: tab)
            let frame = view.convert(view.bounds, to: window)
            XCTAssertEqual(frame.minY, window.bounds.minY, accuracy: 1)
            XCTAssertEqual(frame.height, window.bounds.height, accuracy: 1)
            XCTAssertEqual(frame.maxY, window.bounds.maxY, accuracy: 1)
            let address = try await control("Address, Private Browsing", in: window)
            let field = address.accessibilityFrame
            XCTAssertTrue(UIAccessibility.convertToScreenCoordinates(frame, in: window).contains(CGPoint(x: field.midX, y: field.midY)))
            // The Connection journey drives the system menu. Its per-tab picker
            // writes this value, which must resize the CSS viewport over the full page.
            tab.zoom = 1.25
            try await assertViewport(view, in: window, zoom: 125)
        }
    }

    func testCancelledAppLinkPreservesTheDesktopUserAgent() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let local = try LocalPageFixture { _ in ("text/html", Data("<a href='maps://place'>Map</a>".utf8)) }
        let page = try local.url()
        browser.privacy.updateSite(for: page) { $0.desktop = true }
        let tab = browser.tabManager.newTab()
        let view = tab.displayWebView()
        await completedNavigation(of: tab) { tab.load(page) }
        let agent = view.customUserAgent
        if UIDevice.current.userInterfaceIdiom == .phone {
            XCTAssertTrue(agent?.contains("Macintosh") == true)
        }
        tab.standIn.linkVerdict = { _ in .open(nil) }
        tab.standIn.handLink = { _, _ in false }
        _ = try await view.evaluateJavaScript("document.links[0].click()")
        try await rendered("The app link was cancelled") { tab.linkPrompt?.failed == true }
        XCTAssertEqual(view.customUserAgent, agent)
        XCTAssertEqual(view.url, page)
    }

    func testSiteAppearanceFollowsTheDisplayedPageUntilCommit() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        fixture.defaults.set("Off", forKey: BrowserTab.darkPagesKey)
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let requested = expectation(description: "The other site is loading")
        let release = DispatchGroup()
        release.enter()
        let local = try LocalPageFixture { path in
            if path == "/next", release.wait(timeout: .now()) == .timedOut {
                requested.fulfill()
                if release.wait(timeout: .now() + 15) != .success { XCTFail("Destination never released") }
            }
            return ("text/html", Data("""
                <!doctype html><meta name="viewport" content="width=device-width,initial-scale=1">
                <body style="margin:0;height:300vh;background:white;font:24px system-ui">
                <h1>\(path == "/" ? "Current page" : "Next page")</h1>Reading preferences
                """.utf8))
        }
        let page = try local.url()
        var address = try XCTUnwrap(URLComponents(url: local.url("/next"), resolvingAgainstBaseURL: false))
        address.host = "localhost"
        let next = try XCTUnwrap(address.url)
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let view = tab.displayWebView()
        let window = try showing(view)
        defer { window.isHidden = true; window.rootViewController = nil }
        guard await completedNavigation(of: tab, action: { tab.load(page) }) else { return }
        try await completedNavigation(of: tab, action: { tab.load(next) }) {
            defer { release.leave() }
            await fulfillment(of: [requested], timeout: 15)
            XCTAssertEqual(tab.displayedPage, page)
            XCTAssertEqual(tab.url, next)
            let navigation = try XCTUnwrap(tab.currentNavigation)
            browser.privacy.updateSite(for: next) { $0.darkPage = true; $0.zoom = 1.5 }
            XCTAssertFalse(tab.isDarkPage)
            XCTAssertEqual(tab.effectiveZoom, 1)
            browser.privacy.updateSite(for: page) { $0.darkPage = true; $0.zoom = 1.25; $0.desktop = true }
            XCTAssertTrue(tab.currentNavigation === navigation)
            XCTAssertTrue(tab.isDarkPage)
            XCTAssertEqual(tab.effectiveZoom, 1.25)
            try await assertViewport(view, in: window, zoom: 125)
            let centre = CGPoint(x: window.bounds.midX, y: window.bounds.midY)
            let colour = try shownColours(in: window, at: [centre], attachment: "Current site during navigation")[0]
            XCTAssertTrue(matches(colour, [24, 26, 27]), "Current page background: \(colour)")
            browser.privacy.forgetSite(try XCTUnwrap(page.host))
            XCTAssertFalse(tab.isDarkPage)
        }
        XCTAssertEqual(tab.displayedPage, next)
        XCTAssertTrue(tab.isDarkPage)
        try await assertViewport(view, in: window, zoom: 150)
    }

    func testSiteZoomFitsAtTheLargestTextSize() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let tab = browser.tabManager.newTab(isPrivate: true)
        tab.url = try XCTUnwrap(URL(string: "https://article.example/"))
        // Keep the real Settings row in view even when the other site choices
        // would push it off the bottom of a phone at the largest text size.
        // Reopen the row against the same site for each action. The second
        // activation then uses the saved zoom, never an outgoing picker button.
        for (initial, action, zoom) in [("Default (100%)", "Decrease page zoom", 0.85), ("85%", "Increase page zoom", 1.0)] {
            let form = Form { Section { SiteZoomPicker(tab: tab) } }
                .settingsPage("Website Settings").environment(\.dynamicTypeSize, .accessibility5)
            try await withPublishedView(form, of: browser, fixture) { window in
                // A wide form hides the native picker's title. The compact menu
                // exposes the title and percentage together.
                @MainActor func picker(showing value: String) -> NSObject? {
                    self.elements(in: window, firstOnly: true) { item in
                        let label = item.accessibilityLabel
                        return label == "Page Zoom, " + value || label == value
                            || (label == "Page Zoom" && item.accessibilityValue == value)
                    }.first
                }
                let minus = try await control("Decrease page zoom", in: window)
                let plus = try await control("Increase page zoom", in: window)
                try await rendered("initial site zoom") { picker(showing: initial) != nil }
                let choice = try XCTUnwrap(picker(showing: initial))
                let bounds = UIAccessibility.convertToScreenCoordinates(window.bounds, in: window)
                for item in [minus, choice, plus] {
                    let frame = item.accessibilityFrame
                    XCTAssertFalse(frame.isEmpty)
                    XCTAssertGreaterThanOrEqual(frame.minX, bounds.minX)
                    XCTAssertLessThanOrEqual(frame.maxX, bounds.maxX)
                }
                try await activate(action, in: window)
                let percent = zoom.formatted(.percent)
                try await rendered("private site zoom " + percent) { tab.effectiveZoom == zoom }
                try await rendered("visible site zoom " + percent) { picker(showing: percent) != nil }
            }
        }
    }

    func testToolbarZoomStaysOpenOverThePageAndSavesForTheSite() async throws {
        let page = try article()
        try await withBrowserWindow(buttons: "tabs,newPrivateTab,siteSettings,pageZoom", privateTab: true) { browser, window in
            let view = try await loadArticle(page, in: XCTUnwrap(browser.tabManager.selectedTab))
            try await activate("Page Zoom", in: window)
            try await activate("Increase page zoom", in: window)
            try await activate("Increase page zoom", in: window)
            try await assertViewport(view, in: window, zoom: 125)
            let plus = try await control("Increase page zoom", in: window)
            XCTAssertFalse(plus.accessibilityTraits.contains(.notEnabled))
            // A touch outside the popover belongs to UIKit. The UI journey owns
            // that dismissal. Here the site must keep the setting across surfaces.
            let host = try XCTUnwrap(window.rootViewController)
            try await waitForPageOutput(in: host)
            host.dismiss(animated: false)
            try await rendered("popover closed") { host.presentedViewController == nil }
            try await activate("Website Settings", in: window)
            try await control("Website Settings", in: window)
            try await control("125%", in: window)
        }
    }

    func testPageZoomSteps() {
        XCTAssertEqual(BrowserTab.zoomSteps, [0.5, 0.75, 0.85, 1, 1.15, 1.25, 1.3, 1.4, 1.5, 1.6, 1.75, 2, 3])
        XCTAssertEqual(BrowserTab.zoomNeighbors(of: 0.5).lower, 0.5)
        XCTAssertEqual(BrowserTab.zoomNeighbors(of: 3).higher, 3)
        for (lower, higher) in zip(BrowserTab.zoomSteps, BrowserTab.zoomSteps.dropFirst()) {
            XCTAssertEqual(BrowserTab.zoomNeighbors(of: lower).higher, higher)
            XCTAssertEqual(BrowserTab.zoomNeighbors(of: higher).lower, lower)
        }
    }

    /// A scroll view that reports what UIKit does of a flung page: a drag still, and a coast once the finger lifts.
    private final class FlungScroll: UIScrollView {
        var coasting = false
        override var isDragging: Bool { true }
        override var isDecelerating: Bool { coasting }
    }

    func testScrollUsesTheProfilesToolbarChoiceWhenItChanges() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        fixture.defaults.set(true, forKey: BrowserWebView.bounceKey)
        fixture.defaults.set(ToolbarHiding.never.rawValue, forKey: ToolbarHiding.key)
        let pane = try await loadedPane(showing: try tallPage(pinned: false), in: fixture)
        defer { pane.window.isHidden = true; pane.window.rootViewController = nil }
        let coordinator = try XCTUnwrap(pane.view.scrollView.delegate as? BrowserWebView.Coordinator)
        let scroll = FlungScroll(frame: pane.view.bounds)
        scroll.contentSize = CGSize(width: scroll.bounds.width, height: 20_000)
        func drag() {
            coordinator.scrollViewWillBeginDragging(scroll)
            scroll.contentOffset.y += 200
            coordinator.scrollViewDidScroll(scroll)
        }
        drag()
        XCTAssertEqual(pane.tab.controls, .shown)
        fixture.defaults.set(ToolbarHiding.untilTapped.rawValue, forKey: ToolbarHiding.key)
        // A second preference on the same representable marks the completed update.
        fixture.defaults.set(false, forKey: BrowserWebView.bounceKey)
        try await rendered("Profile preferences applied") { !pane.view.scrollView.bounces }
        pane.tab.controls = .shown
        drag()
        XCTAssertEqual(pane.tab.controls, .away)
    }

    func testAPageStillCoastingLeavesToolbarsThatWereBroughtBack() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        _ = tab.standIn
        let coordinator = BrowserWebView.Coordinator(tab: tab)
        let scroll = FlungScroll(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        scroll.contentSize = CGSize(width: 400, height: 20_000)
        coordinator.scrollViewWillBeginDragging(scroll)
        scroll.contentOffset.y = 200
        coordinator.scrollViewDidScroll(scroll)
        XCTAssertEqual(tab.controls, .tucked, "The fixture's drag down must hide the toolbars")
        // The finger lifts, and a tap on the edge nub brings the toolbars back while the page coasts on.
        scroll.coasting = true
        tab.controls = .shown
        scroll.contentOffset.y = 600
        coordinator.scrollViewDidScroll(scroll)
        XCTAssertEqual(tab.controls, .shown, "The coast hid the toolbars again")
        // The next drag down hides them as any other does.
        scroll.coasting = false
        coordinator.scrollViewWillBeginDragging(scroll)
        scroll.contentOffset.y = 800
        coordinator.scrollViewDidScroll(scroll)
        XCTAssertEqual(tab.controls, .tucked, "The next drag down hides the toolbars")
        coordinator.scrollViewDidEndDragging(scroll, willDecelerate: false)
        XCTAssertEqual(tab.standIn.tallies[.pointsScrolled], 800, "Both drags and the coast count")
    }

    func testAPageThatGoesSomewhereElseBringsHiddenToolbarsBack() async throws {
        // The edge nub that hidden toolbars leave shows no host, so a page must not get anywhere new behind it.
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let local = try LocalPageFixture { _ in ("text/html", Data("<a href='/next'>Next</a>".utf8)) }
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let first = try local.url()
        await completedNavigation(of: tab) { tab.load(first); _ = tab.displayWebView() }
        let view = try XCTUnwrap(tab.loadedWebView)
        tab.controls = .away
        await completedNavigation(of: tab) { view.evaluateJavaScript("document.querySelector('a').click()", completionHandler: nil) }
        XCTAssertEqual(tab.url, try local.url("/next"))
        XCTAssertEqual(tab.controls, .shown, "The page went on with the address hidden")
    }

    /// Keeps the main thread away from its run loop, as a loaded runner does, so no frame is drawn until the frame
    /// clock has moved on by `seconds`. It sleeps, because a spin takes a whole core from WebKit's processes.
    private func holdMainThread(for seconds: TimeInterval) {
        Thread.sleep(forTimeInterval: seconds)
    }

    /// Shows a tab's page as its pane does, filling the window and inset below an 82pt status band, or as the `lower`
    /// pane of a horizontal split, which has no band.
    private func showingPane(of tab: BrowserTab, in browser: BrowserStore, keepsBarsBelowTop: Bool = true,
                             lower: Bool = false, top: CGFloat? = nil) throws -> UIWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let band = top ?? (lower ? 0 : 82)
        window.rootViewController = UIHostingController(rootView:
            BrowserWebView(tab: tab, top: band, atWindowTop: !lower, keepsBarsBelowTop: keepsBarsBelowTop,
                           defaultZoom: 1, folded: true, onPinchClosed: {})
                .environment(browser)
                .defaultAppStorage(tab.defaults)
                .ignoresSafeArea())
        window.isHidden = false
        return window
    }

    /// A page three windows tall, with a tab bar fixed to its bottom when `pinned`.
    private func tallPage(pinned: Bool) throws -> LocalPageFixture {
        try LocalPageFixture { _ in ("text/html", Data("""
            <!doctype html><meta name="viewport" content="width=device-width, initial-scale=1">
            <style>body{margin:0;height:300vh}nav{position:\(pinned ? "fixed" : "static");bottom:0;left:0;right:0;
            height:50px}</style><nav>Shop</nav><main>Cameras</main>
            """.utf8)) }
    }

    /// How far the site's tab bar ends below the page's visible bottom, where the controls begin, once the
    /// page has come to rest at its top or away from it. The page checks its deadline only when it draws a frame,
    /// so a host that draws none meets the host ceiling instead.
    private func overhang(in view: WKWebView, atTop: Bool, file: StaticString = #filePath,
                          line: UInt = #line) async throws -> Int? {
        try await underHostCeiling("the page drew no frame to measure its tab bar", file: file, line: line) {
            try await view.callAsyncJavaScript("""
                const nav = document.querySelector('nav'), deadline = performance.now() + 5000;
                const overhang = () => Math.round(nav.getBoundingClientRect().bottom) - innerHeight;
                const frame = () => new Promise(requestAnimationFrame);
                while ((scrollY === 0) !== atTop && performance.now() < deadline) await frame();
                await frame(); await frame();
                while (overhang() !== 0 && performance.now() < deadline) await frame();
                return overhang();
                """, arguments: ["atTop": atTop], contentWorld: .page) as? Int
        } ?? nil
    }

    /// Told of the controls over its bottom edge, WebKit no longer counts the scroll view's top inset: unless
    /// it is told of the status band too, a new page starts under the band and its tab bar hangs that far below
    /// the controls while the page rests at its top.
    @available(iOS 26.0, *)
    private func assertASitesTabBarEndsWhereTheControlsBegin(keepsBarsBelowTop: Bool, file: StaticString = #filePath,
                                                             line: UInt = #line) async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        fixture.defaults.set("Off", forKey: BrowserTab.darkPagesKey)
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let local = try tallPage(pinned: true)
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let view = tab.displayWebView()
        let window = try showingPane(of: tab, in: browser, keepsBarsBelowTop: keepsBarsBelowTop)
        defer { window.isHidden = true; window.rootViewController = nil }
        tab.pageBottom = BrowserLayout.PageBottom(expanded: 76, obscured: 76)
        let scroll = view.scrollView
        for visit in ["first", "next"] {
            let page = try local.url()
            await completedNavigation(of: tab) { tab.load(page) }
            let top = try await overhang(in: view, atTop: true, file: file, line: line)
            XCTAssertEqual(scroll.contentOffset.y, -82, "The \(visit) page starts below the band", file: file, line: line)
            XCTAssertEqual(top, 0, "At the top of the \(visit) page", file: file, line: line)
            scroll.contentOffset.y = 300
            let scrolled = try await overhang(in: view, atTop: false, file: file, line: line)
            XCTAssertEqual(scrolled, 0, "Scrolled down the \(visit) page", file: file, line: line)
        }
        // A page that sends itself back to its top comes to rest below the band, as one pulled there does.
        try await view.evaluateJavaScript("scrollTo(0, 0)", contentWorld: .page)
        let returned = try await overhang(in: view, atTop: true, file: file, line: line)
        XCTAssertEqual(scroll.contentOffset.y, -82, "A page sent to its top rests below the band", file: file, line: line)
        XCTAssertEqual(returned, 0, "Back at the top of the page", file: file, line: line)
    }

    func testASitesTabBarEndsWhereTheControlsBeginOnAPageKeptBelowTheStatusBand() async throws {
        guard #available(iOS 26.0, *) else { throw XCTSkip("WebKit takes obscured insets from iOS 26") }
        try await assertASitesTabBarEndsWhereTheControlsBegin(keepsBarsBelowTop: true)
    }

    func testASitesTabBarEndsWhereTheControlsBeginOnAPageThatScrollsUnderTheStatusBand() async throws {
        guard #available(iOS 26.0, *) else { throw XCTSkip("WebKit takes obscured insets from iOS 26") }
        try await assertASitesTabBarEndsWhereTheControlsBegin(keepsBarsBelowTop: false)
    }

    /// WebKit seats a page's pinned bars where the page will come to rest, at once. Edges changed in one step
    /// drop a site's tab bar below the window, to ride back up as the page slides: against the way the toolbars
    /// leave. Moved a frame at a time with the page, the bar goes down with them.
    func testASitesTabBarGoesDownWithTheToolbarsThatSlideAway() async throws {
        guard #available(iOS 26.0, *) else { throw XCTSkip("WebKit takes obscured insets from iOS 26") }
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        fixture.defaults.set("Off", forKey: BrowserTab.darkPagesKey)
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let local = try tallPage(pinned: true)
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let view = tab.displayWebView()
        let window = try showingPane(of: tab, in: browser)
        defer { window.isHidden = true; window.rootViewController = nil }
        tab.pageBottom = BrowserLayout.PageBottom(expanded: 76, obscured: 76)
        let page = try local.url()
        await completedNavigation(of: tab) { tab.load(page) }
        let shown = try await overhang(in: view, atTop: true)
        XCTAssertEqual(shown, 0, "The site's tab bar starts where the controls begin")
        let gone = expectation(description: "Nothing covers the page")
        var steps: [UIEdgeInsets] = []
        let observer = view.publisher(for: \.obscuredContentInsets).removeDuplicates()
            .handleEvents(receiveOutput: { steps.append($0) })
            .first { $0.top == 0 && $0.bottom == 0 }.sink { _ in gone.fulfill() }
        defer { observer.cancel() }
        tab.controls = .away
        tab.pageBottom = BrowserLayout.PageBottom(expanded: 76, obscured: 0)
        // A busy runner, or phone, draws the first frame of the slide late. Start the slide now and hold the
        // main thread past the toolbars' whole curve: the edges still leave a frame at a time from that frame.
        window.layoutIfNeeded()
        holdMainThread(for: Spring.browser.settlingDuration)
        await fulfillment(of: [gone], timeout: 5)
        XCTAssertTrue(steps.contains { $0.bottom > 0 && $0.bottom < 76 }, "The site's tab bar dropped in one step: \(steps)")
        XCTAssertTrue(steps.contains { $0.top > 0 && $0.top < 82 }, "The page lost its top cover in one step: \(steps)")
        XCTAssertEqual(steps.map(\.bottom), steps.map(\.bottom).sorted(by: >), "The site's tab bar rose on its way down")
        XCTAssertEqual(view.scrollView.contentOffset.y, 0, "The page comes to rest at the window's top")
    }

    /// The red, green and blue the screen shows at each of `points`.
    private func shownColours(in window: UIWindow, at points: [CGPoint], attachment: String? = nil) throws -> [[Int]] {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let picture = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        if let attachment {
            let shot = XCTAttachment(image: picture)
            shot.name = attachment
            shot.lifetime = .keepAlways
            add(shot)
        }
        return try points.map { point in
            let image = try XCTUnwrap(picture.cgImage?.cropping(to: CGRect(x: point.x, y: point.y, width: 1, height: 1)))
            let pixel = try pixels { $0.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1)) }[0]
            return [pixel.red, pixel.green, pixel.blue]
        }
    }

    /// Opens a web app like Fastmail in a pane with controls over its bottom 76pt. The document never scrolls and is
    /// one colour. The app then draws a screen inside it with colours of its own, here a slanted gradient that is
    /// level along the top, and `footer`. A white backing for the header waits over it at zero opacity, as a site
    /// keeps one to fade in once the page scrolls. `check` gets the header's and the screen's last colours as the
    /// page has them.
    private func showingAWebAppsOwnScreen(dark: Bool, footer: String,
                                          background: String = "linear-gradient(315deg,#0067b9 .15%,#296b9f 27.85%,#243959 54.6%)",
                                          check: (UIWindow, [[Int]]) throws -> Void) async throws {
        guard #available(iOS 26, *) else { throw XCTSkip("The page ends above the controls from iOS 26") }
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        fixture.defaults.set(dark ? "On" : "Off", forKey: BrowserTab.darkPagesKey)
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let local = try LocalPageFixture { _ in ("text/html", Data("""
            <!doctype html><meta name="viewport" content="width=device-width, initial-scale=1">
            <style>html,body{margin:0;height:100%;overflow:hidden;position:relative}html{background:#f4f5f5}
            #app,.screen{position:absolute;inset:0}
            .screen{background:\(background)}
            header,.stuck div{height:56px}.stuck{position:absolute;inset:0 0 auto;opacity:0}.stuck div{background:#fff}
            footer{position:absolute;bottom:0;width:100%;height:50px;background:#7a1f1f}</style>
            <div id="app"></div>
            """.utf8)) }
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let view = tab.displayWebView()
        let window = try showingPane(of: tab, in: browser)
        defer { window.isHidden = true; window.rootViewController = nil }
        tab.pageBottom = BrowserLayout.PageBottom(expanded: 76, obscured: 76)
        let page = try local.url()
        await completedNavigation(of: tab) { tab.load(page) }
        // The page samples its edges in the first frame after the change and reports in order, so its report is in
        // before the script's answer a frame later.
        let painted = try await view.callAsyncJavaScript("""
            document.querySelector('#app').innerHTML =
                '<div class="screen"><header>Mail</header><div class="stuck"><div></div></div>' + footer + '</div>';
            await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)));
            const channels = text => text.match(/rgb[(]([^)]+)[)]/g).at(-1).match(/[0-9]+/g).map(Number);
            const last = document.querySelector('.screen').lastElementChild;
            return [channels(getComputedStyle(document.querySelector('.screen')).backgroundImage),
                    last.localName === 'footer' ? channels(getComputedStyle(last).backgroundColor) : []];
            """, arguments: ["footer": footer], contentWorld: .page)
        try await check(window, try XCTUnwrap(painted as? [[Int]]))
    }

    private nonisolated func matches(_ shown: [Int], _ expected: [Int], within: Int = 2) -> Bool {
        zip(shown, expected).allSatisfy { abs($0 - $1) <= within }
    }

    private func assertTheEdgesContinueAWebAppsOwnScreen(dark: Bool) async throws {
        try await showingAWebAppsOwnScreen(dark: dark, footer: "<footer>Compose</footer>") { window, colours in
            XCTAssertEqual(colours == [[36, 57, 89], [122, 31, 31]], !dark, "Dark Page recolours the screen: \(colours)")
            let shown = try shownColours(in: window, at: [CGPoint(x: window.bounds.midX, y: 40),
                                                          CGPoint(x: window.bounds.midX, y: window.bounds.maxY - 38)])
            XCTAssertTrue(matches(shown[0], colours[0]), "The status band shows \(shown[0]) over a header of \(colours[0])")
            XCTAssertTrue(matches(shown[1], colours[1]), "The controls stand on \(shown[1]) under a footer of \(colours[1])")
        }
    }

    func testTheEdgesContinueAWebAppsOwnScreenWithDarkPagesOn() async throws {
        try await assertTheEdgesContinueAWebAppsOwnScreen(dark: true)
    }

    func testTheEdgesContinueAWebAppsOwnScreenWithDarkPagesOff() async throws {
        try await assertTheEdgesContinueAWebAppsOwnScreen(dark: false)
    }

    func testStatusBandUsesTheColourAfterAHardStopAtTheTopEdge() async throws {
        // The top edge cuts through the middle of a 100px tile, exactly where the two stops meet.
        let fill = "linear-gradient(to bottom, #112233 50%, #445566 50%) 0 -50px / 100% 100px"
        try await showingAWebAppsOwnScreen(dark: false, footer: "", background: fill) { window, _ in
            let shown = try shownColours(in: window, at: [CGPoint(x: window.bounds.midX, y: 40)],
                                         attachment: "Hard stop at the top edge")[0]
            XCTAssertTrue(matches(shown, [68, 85, 102]), "Expected #445566 at the hard stop, got \(shown)")
        }
    }

    func testTheStripUnderTheControlsContinuesASlantedGradientFromSideToSide() async throws {
        try await showingAWebAppsOwnScreen(dark: false, footer: "") { window, _ in
            let edge = window.bounds.maxY - 76
            let points = [20, window.bounds.maxX - 20].flatMap { [CGPoint(x: $0, y: edge - 3), CGPoint(x: $0, y: edge + 38)] }
            let shown = try shownColours(in: window, at: points)
            XCTAssertTrue(matches(shown[0], shown[1], within: 6) && matches(shown[2], shown[3], within: 6),
                          "The strip breaks from the page above it, left then right: \(shown)")
            XCTAssertFalse(matches(shown[1], shown[3], within: 20), "The page is not slanted here: \(shown)")
        }
    }

    /// Host the real SwiftUI pane with controls over its bottom 76pt, without launching the UI runner.
    private func loadedPane(showing local: LocalPageFixture, in fixture: BrowserFixture) async throws
        -> (tab: BrowserTab, view: WKWebView, host: BrowserWebView.PageHost, window: UIWindow) {
        fixture.defaults.set("Off", forKey: BrowserTab.darkPagesKey)
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let view = tab.displayWebView()
        let window = try showingPane(of: tab, in: browser, keepsBarsBelowTop: false)
        window.layoutIfNeeded()
        let host = try XCTUnwrap(view.superview as? BrowserWebView.PageHost)
        tab.pageBottom = BrowserLayout.PageBottom(expanded: 76, obscured: 76)
        let page = try local.url()
        await completedNavigation(of: tab) { tab.load(page) }
        return (tab, view, host, window)
    }

    /// Tapping a suggested code sends it to the field UIKit last matched, and UIKit forgets that field when the
    /// address leaves the window. Only the keyboard's own process can tap, so this hands UIKit what a tap does.
    func testASuggestedCodeFillsThePagesFieldOnceTheToolbarsTuckAway() async throws {
        guard #available(iOS 26, *) else { throw XCTSkip("The toolbars stay before iOS 26") }
        let local = try LocalPageFixture { _ in ("text/html", Data("""
            <!doctype html><meta name="viewport" content="width=device-width"><title>Code</title>
            <input inputmode="numeric" autocomplete="one-time-code">
            <script>var heard = new Promise(done => document.querySelector('input').addEventListener('input',
              event => { if (event.target.value === '123456') done(); }));</script>
            """.utf8)) }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        for isPrivate in [false, true] {
            let fixture = try BrowserFixture()
            defer { fixture.remove() }
            fixture.defaults.set(true, forKey: "xenon.walkthrough.seen")
            let browser = await fixture.browser()
            await browser.privacy.prepareContentRules()
            if isPrivate { browser.tabManager.newTab(isPrivate: true) }
            let tab = try XCTUnwrap(browser.tabManager.selectedTab)
            XCTAssertEqual(tab.isPrivate, isPrivate)
            let window = UIWindow(windowScene: scene)
            window.rootViewController = UIHostingController(rootView:
                BrowserRootView(windowScene: scene).environment(browser).environmentObject(BrowserScene())
                    .defaultAppStorage(fixture.defaults))
            let restoreKey = makingKey(window)
            defer { restoreKey() }
            let page = try local.url()
            await completedNavigation(of: tab) { tab.load(page) }
            let view = try XCTUnwrap(tab.loadedWebView)
            try await waitForAddress(in: window, shown: true)

            view.becomeFirstResponder()
            _ = try await view.evaluateJavaScript("document.querySelector('input').focus()", contentWorld: .page)
            try await waitForAddress(in: window, shown: false)
            try offerCode("123456")

            let heard = XCTestExpectation(description: "The page heard the code, private \(isPrivate)")
            view.callAsyncJavaScript("await heard", in: nil, in: .page) { result in
                if case .success = result { heard.fulfill() }
            }
            await fulfillment(of: [heard], timeout: 5)
        }
    }

    /// iOS can announce a second frame for a keyboard that is already up, without the Done bar over its keys, while
    /// the bar stays. Its first keyboard does so at random, so this announces that frame itself.
    func testAKeyboardFrameWithoutTheDoneBarLeavesTheFieldAboveTheBar() async throws {
        guard #available(iOS 27.3, *) else { throw XCTSkip("Older WebKit does not shrink the page for the keyboard") }
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone, "The iPad keyboard has no Done bar over its keys")
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let local = try LocalPageFixture { _ in ("text/html", Data("""
            <!doctype html><meta name="viewport" content="width=device-width,interactive-widget=resizes-content">
            <style>html,body{margin:0;height:100%;overflow:hidden}#shell{height:100%;overflow-y:auto}
            input{display:block;height:44px;font-size:18px}</style>
            <div id="shell"><div style="height:calc(100vh - 160px)"></div><input></div>
            """.utf8)) }
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let view = tab.displayWebView()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        // A landscape phone has no portrait status band above the page; an 82pt band leaves less room above the
        // landscape keyboard's Done bar than the 44pt field itself.
        let topBand: CGFloat = scene.coordinateSpace.bounds.width > scene.coordinateSpace.bounds.height ? 0 : 82
        let window = try showingPane(of: tab, in: browser, top: topBand)
        let restoreKey = makingKey(window)
        defer { restoreKey() }
        let page = try local.url()
        await completedNavigation(of: tab) { tab.load(page) }

        var announced: CGRect?
        let shown = expectation(forNotification: UIResponder.keyboardDidShowNotification, object: nil) { note in
            announced = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
            return true
        }
        view.becomeFirstResponder()
        _ = try await view.evaluateJavaScript("document.querySelector('input').focus()", contentWorld: .page)
        await fulfillment(of: [shown], timeout: 15)
        let field = try XCTUnwrap(view.scrollView.subviews.first(where: \.isFirstResponder))
        let bar = try XCTUnwrap(field.inputAccessoryView)
        let edge = view.convert(bar.bounds, from: bar).minY
        // Where the field ends in the web view, once the page has stopped bringing it up.
        let fieldEnd: @MainActor @Sendable (Bool) async throws -> CGFloat? = { requireRoom in
            try await view.callAsyncJavaScript("""
                while ((requireRoom && !globalThis.__xenonShell?.room)
                       || globalThis.__xenonShell?.rising || globalThis.__xenonGlide) {
                    await new Promise(requestAnimationFrame);
                }
                return document.querySelector('input').getBoundingClientRect().bottom;
                """, arguments: ["requireRoom": requireRoom], contentWorld: .defaultClient) as? CGFloat
        }
        let revealed = try await underHostCeiling("the page never finished bringing its field up") {
            try await fieldEnd(true)
        }
        let top = view.scrollView.contentInset.top
        XCTAssertLessThanOrEqual(try XCTUnwrap(revealed ?? nil) + top, edge, "The keyboard's first frame")

        var keys = try XCTUnwrap(announced)
        keys.size.height -= bar.bounds.height
        keys.origin.y += bar.bounds.height
        NotificationCenter.default.post(name: UIResponder.keyboardWillChangeFrameNotification, object: window.screen,
                                        userInfo: [UIResponder.keyboardFrameEndUserInfoKey: keys])
        let left = try await underHostCeiling("the page never answered the second frame") {
            try await fieldEnd(true)
        }
        XCTAssertLessThanOrEqual(try XCTUnwrap(left ?? nil) + top, edge, "The field stops behind the Done bar")

        // A rising notification can arrive before the field is first responder or before the keyboard frame is on
        // screen. Once keyboardDidShow reports the on-screen frame, the page must still reveal the field above the bar.
        var hidden = try XCTUnwrap(announced)
        hidden.origin.y = window.screen.bounds.maxY
        NotificationCenter.default.post(name: UIResponder.keyboardWillHideNotification, object: window.screen,
                                        userInfo: [UIResponder.keyboardFrameEndUserInfoKey: hidden])
        _ = try await underHostCeiling("the page never lowered its field") {
            try await view.callAsyncJavaScript("""
                while (globalThis.__xenonShell?.room || globalThis.__xenonGlide) await new Promise(requestAnimationFrame);
                return true;
                """, contentWorld: .defaultClient) as? Bool
        }
        NotificationCenter.default.post(name: UIResponder.keyboardDidShowNotification, object: window.screen,
                                        userInfo: [UIResponder.keyboardFrameEndUserInfoKey: keys])
        let recovered = try await underHostCeiling("the page never answered keyboardDidShow") {
            try await fieldEnd(false)
        }
        XCTAssertLessThanOrEqual(try XCTUnwrap(recovered ?? nil) + top, edge,
                                 "keyboardDidShow reveals the field above the Done bar")
    }

    private func waitForAddress(in window: UIWindow, shown: Bool) async throws {
        func shows(_ view: UIView) -> Bool {
            guard !view.isHidden, view.layer.opacity > 0.01 else { return false }
            return view is UITextView || view.subviews.contains(where: shows)
        }
        try await rendered("The address is \(shown ? "shown" : "tucked away")", timeout: 10) {
            shows(window) == shown
        }
    }

    /// What the keyboard's process sends UIKit for a tapped code. UIKit has no public way to do it, so each private
    /// step is checked before it is taken, and an iOS that changes one fails here by name.
    private func offerCode(_ code: String) throws {
        let changed = "iOS \(UIDevice.current.systemVersion) changed the private keyboard path this test types a code through: "
        func selector(_ name: String, of target: NSObjectProtocol) throws -> Selector {
            let selector = NSSelectorFromString(name)
            return try XCTUnwrap(target.responds(to: selector) ? selector : nil, changed + "\(target) has no \(name)")
        }
        func answer(_ name: String, from target: NSObjectProtocol) throws -> NSObject {
            try XCTUnwrap(target.perform(selector(name, of: target))?.takeUnretainedValue() as? NSObject,
                          changed + "\(name) returned no object")
        }
        let type = try XCTUnwrap(NSClassFromString("UIKeyboardImpl") as? NSObjectProtocol, changed + "no UIKeyboardImpl")
        let state = try answer("keyboardStateManager", from: answer("activeInstance", from: type))
        state.perform(try selector("performKeyboardOutputInfo:", of: state), with: ["AutofillOneTimeCode": code])
    }

    func testPinnedBarsOutsideTheCentreAreFoundWithoutMeasuringTheArticle() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let local = try LocalPageFixture { _ in ("text/html", Data("""
            <!doctype html><meta name="viewport" content="width=device-width">
            <style>header,footer{position:fixed;height:42px;width:38%}header{left:0;top:0}footer{right:0;bottom:0}</style>
            <main>\(String(repeating: "<p>article</p>", count: 3100))</main><header>News</header><footer>Share</footer>
            """.utf8)) }
        let pane = try await loadedPane(showing: local, in: fixture)
        defer { pane.window.isHidden = true; pane.window.rootViewController = nil }
        await pane.tab.readPinnedBars { true }
        XCTAssertTrue(pane.tab.pinsItsTop)
        // Exercise the framed (pre-obscured-insets) probe even on a current WebKit.
        let probe = PageScripts.app.call("PinnedBars", "true", "innerHeight")
        let result = try await pane.view.callAsyncJavaScript("""
            const rect = Element.prototype.getBoundingClientRect;
            const height = Object.getOwnPropertyDescriptor(window, 'innerHeight');
            // The status band clips the whole footer out of the hit-testable viewport.
            const hits = document.elementsFromPoint.bind(document);
            Object.defineProperty(window, 'innerHeight', { configurable: true, value: document.documentElement.clientHeight - 82 });
            document.elementsFromPoint = (x, y) => y >= innerHeight ? [] : hits(x, y);
            let reads = 0;
            Element.prototype.getBoundingClientRect = function() {
              if (this.tagName === 'P') reads++;
              return rect.call(this);
            };
            try {
              const bars = \(probe);
              return [Math.round(bars[1] * innerWidth), reads];
            } finally {
              Element.prototype.getBoundingClientRect = rect;
              delete document.elementsFromPoint;
              if (height) Object.defineProperty(window, 'innerHeight', height);
              else delete window.innerHeight;
            }
            """, contentWorld: .defaultClient)
        XCTAssertEqual(result as? [Int], [42, 0])
    }

    func testUnpinnedPageKeepsTheWholePanesViewportBehindControls() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let pane = try await loadedPane(showing: try tallPage(pinned: false), in: fixture)
        defer { pane.window.isHidden = true; pane.window.rootViewController = nil }
        let frame = pane.view.convert(pane.view.bounds, to: pane.window)
        XCTAssertEqual(frame.minY, pane.window.bounds.minY, accuracy: 1)
        XCTAssertEqual(frame.height, pane.window.bounds.height, accuracy: 1)
        // Measure a CSS viewport unit independently of the native frame. The fixture body is 300vh.
        let height = try await pane.view.evaluateJavaScript(
            "document.body.getBoundingClientRect().height * visualViewport.scale / 3", contentWorld: .page)
        XCTAssertEqual(try XCTUnwrap(height as? Double), Double(pane.window.bounds.height), accuracy: 2)
    }

    private func framedPane(pinned: Bool, in fixture: BrowserFixture) async throws
        -> (tab: BrowserTab, view: WKWebView, host: BrowserWebView.PageHost, window: UIWindow) {
        if #available(iOS 26, *) { throw XCTSkip("Runs before iOS 26, where the web view is framed") }
        return try await loadedPane(showing: try tallPage(pinned: pinned), in: fixture)
    }

    /// Before iOS 26 WebKit is told nothing of what covers a page. A page with a tab bar of its own ends above
    /// the controls instead, and below the status band its bar would otherwise hang under.
    func testASitesTabBarEndsAboveTheControlsWhereWebKitTakesNoObscuredInsets() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let pane = try await framedPane(pinned: true, in: fixture)
        defer { pane.window.isHidden = true; pane.window.rootViewController = nil }
        // The page is ended above the controls once its bar is found, a look at the page after it has loaded.
        let ended = CGRect(x: 0, y: 82, width: pane.host.bounds.width, height: pane.host.bounds.height - 82 - 76)
        try await rendered("Page framed above the controls", timeout: 5) { pane.view.frame == ended }
        XCTAssertEqual(pane.view.frame, ended, "The page runs from the status band to the controls")
        let top = try await overhang(in: pane.view, atTop: true)
        XCTAssertEqual(top, 0, "At the top of the page")
        pane.view.scrollView.contentOffset.y = 300
        let scrolled = try await overhang(in: pane.view, atTop: false)
        XCTAssertEqual(scrolled, 0, "Scrolled down the page")
    }

    func testAPageWithNoBarOfItsOwnScrollsClearOfTheControlsWhereWebKitTakesNoObscuredInsets() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let pane = try await framedPane(pinned: false, in: fixture)
        defer { pane.window.isHidden = true; pane.window.rootViewController = nil }
        XCTAssertEqual(pane.view.frame, pane.host.bounds, "The page runs behind the controls")
        XCTAssertEqual(pane.view.scrollView.contentInset.bottom, 76, "Its end scrolls up clear of them")
    }

    /// Hides the controls over a lower split pane scrolled down a page with a fixed header, and brings them back. The
    /// header's green button is measured on screen, as WebKit holds the header down from iOS 26 and the web view's
    /// frame does before.
    private func assertAHostPillHoldsAFixedHeaderBelowIt(_ hidden: ControlsVisibility) async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        fixture.defaults.set("Off", forKey: BrowserTab.darkPagesKey)
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let local = try LocalPageFixture { _ in ("text/html", Data("""
            <!doctype html><meta name="viewport" content="width=device-width, initial-scale=1">
            <style>body{margin:0;height:300vh}nav{position:fixed;top:0;left:0;right:0;height:44px;background:navy}
            button{position:absolute;left:25%;width:50%;height:44px;border:0;border-radius:0;background:lime}</style>
            <nav><button></button></nav><main>Cameras</main>
            """.utf8)) }
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let view = tab.displayWebView()
        let window = try showingPane(of: tab, in: browser, lower: true)
        defer { window.isHidden = true; window.rootViewController = nil }
        let page = try local.url()
        await completedNavigation(of: tab) { tab.load(page) }
        try await view.evaluateJavaScript("scrollTo(0, 300)", contentWorld: .page)
        tab.recallTop = 46
        let host = try XCTUnwrap(view.superview as? BrowserWebView.PageHost)
        let coordinator = try XCTUnwrap(view.scrollView.delegate as? BrowserWebView.Coordinator)
        let green = [0, 255, 0]
        // How far the document has gone up the screen, whether its scroll or the web view's own frame took it there.
        func scrolled() -> CGFloat { view.scrollView.contentOffset.y - view.frame.minY }
        func headerStarts(at top: CGFloat) async throws {
            let points = [max(0, top - 2), top + 2, top + 42, top + 46].map { CGPoint(x: window.bounds.midX, y: $0) }
            try await rendered("The header starts \(top)pt down the pane and the document stays where it was") {
                // The button can cross the sample points before WebKit has finished the slide.
                // Wait for the pinned bar and the final inset before drawing the window.
                guard tab.pinsItsTop, host.band == top, coordinator.slidingTo == nil,
                      abs(scrolled() - 300) <= 1 else { return false }
                let shown = try? self.shownColours(in: window, at: points)
                return shown?.map { self.matches($0, green) } == [top == 0, true, true, false]
                    && abs(scrolled() - 300) <= 1
            }
        }
        try await headerStarts(at: 0)
        tab.controls = hidden
        try await headerStarts(at: 46)
        tab.controls = .shown
        try await headerStarts(at: 0)
    }

    func testAHostPillHoldsAFixedHeaderBelowItInALowerPaneAfterScrolling() async throws {
        try await assertAHostPillHoldsAFixedHeaderBelowIt(.tucked)
    }

    func testAHostPillHoldsAFixedHeaderBelowItInALowerPaneUntilTapped() async throws {
        try await assertAHostPillHoldsAFixedHeaderBelowIt(.away)
    }

    /// Scrolls a page whose blue bar has pinned, pulls it slowly down with the toolbars tucked, and hands `exercise`
    /// the page just before they return.
    private func pullingAPinnedPageDown(_ exercise: (BrowserTab, WKWebView) async throws -> Void) async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        fixture.defaults.set("Off", forKey: BrowserTab.darkPagesKey)
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let local = try LocalPageFixture { _ in ("text/html", Data("""
            <!doctype html><meta name="viewport" content="width=device-width, initial-scale=1">
            <style>body{margin:0;height:300vh}aside{height:25px;background:black}
            nav{position:sticky;top:0;height:42px;background:navy;color:white}</style>
            <aside></aside><nav>Shop</nav><main>Cameras</main>
            """.utf8)) }
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let view = tab.displayWebView()
        let window = try showingPane(of: tab, in: browser)
        defer { window.isHidden = true; window.rootViewController = nil }
        let page = try local.url()
        await completedNavigation(of: tab) { tab.load(page) }
        tab.controls = .tucked
        let pinned = expectation(description: "The blue navigation bar is pinned")
        let pin = tab.$pinsItsTop.first(where: { $0 }).sink { _ in pinned.fulfill() }
        defer { pin.cancel() }
        // The band is blue before the pull, so any other colour it shows after is a flash.
        try await reportBand(of: tab, at: "the pinned bar", matching: { $0 == Self.navy }) {
            _ = try await view.evaluateJavaScript("scrollTo(0, 200)")
        }
        tab.notePinnedTop()
        await fulfillment(of: [pinned], timeout: 15)
        let y = try await view.evaluateJavaScript("document.querySelector('nav').getBoundingClientRect().top")
        XCTAssertEqual(y as? Int, 0)
        if #available(iOS 26, *) {
            for y in stride(from: 200, through: 183, by: -1) { view.scrollView.contentOffset.y = CGFloat(y) }
        } else {
            // Older WebKit can discard a burst of native offsets in one turn. Drive
            // the same pull from the page, one point per frame, before moving its frame.
            let pulled = try await underHostCeiling("The page did not finish the pull") {
                try await view.callAsyncJavaScript("""
                    for (let y = 199; y >= 183; y--) {
                        await new Promise(requestAnimationFrame);
                        scrollTo(0, y);
                    }
                    return scrollY;
                    """, arguments: [:], contentWorld: .page) as? Int
            }
            XCTAssertEqual(pulled ?? nil, 183)
            try await rendered("WebKit reached the end of the pull") { view.scrollView.contentOffset.y == 183 }
        }
        XCTAssertEqual(view.frame.minY, 0, accuracy: 1)
        try await exercise(tab, view)
    }

    private static let navy = UIColor(red: 0, green: 0, blue: 128 / 255, alpha: 1)

    /// Ends the pull, which brings the toolbars back, and returns each place the page's top took on its way to the
    /// bottom of the status band.
    private func endPull(of tab: BrowserTab, in view: WKWebView) async throws -> [CGFloat] {
        let restored = expectation(description: "The header reached the bottom of the status band")
        var positions: [CGFloat] = []
        let frame = view.scrollView.publisher(for: \.contentOffset).map { _ in view.frame.minY }
        let position: AnyPublisher<CGFloat, Never>
        if #available(iOS 26.0, *) {
            position = frame.combineLatest(view.publisher(for: \.obscuredContentInsets))
                .map { $0 + $1.top }.eraseToAnyPublisher()
        } else {
            position = frame.eraseToAnyPublisher()
        }
        let observer = position.removeDuplicates().handleEvents(receiveOutput: { positions.append($0) })
            .first { $0 >= 82 }.sink { _ in restored.fulfill() }
        defer { observer.cancel() }
        tab.controls = try XCTUnwrap(ToolbarHiding.onScroll.dragged(.tucked, from: 200, to: 183, within: 0...1000))
        await fulfillment(of: [restored], timeout: 5)
        return positions
    }

    func testBandUsesWholePointsWhenTheDisplayScaleIsUnknown() {
        let position = BrowserWebView.Coordinator.Edges.position(from: 0, to: 21, progress: 0.5, scale: 0)
        XCTAssertEqual(position, 11)
    }

    func testBandReleasesTheBackdropWhileWebKitIsStillSettling() async throws {
        let clock = CoverClock(expected: .milliseconds(250))
        let tab = BrowserTab(clock: clock, websiteDataStore: .nonPersistent()).hosted()
        let view = tab.displayWebView()
        let host = BrowserWebView.PageHost(frame: CGRect(x: 0, y: 0, width: 400, height: 600))
        host.addSubview(view)
        let controller = UIViewController()
        controller.view = host
        let window = try hosting(controller)
        defer { window.isHidden = true; window.rootViewController = nil }
        let coordinator = BrowserWebView.Coordinator(tab: tab)
        defer { coordinator.stopBandAnimation() }
        _ = try await view.evaluateJavaScript("""
            globalThis.__xenonSettledBackground = () => new Promise(resolve => {
                globalThis.releaseBand = resolve;
                document.title = 'waiting for paint';
            }); void 0
            """, contentWorld: .defaultClient)
        defer { view.evaluateJavaScript("globalThis.releaseBand?.()", in: nil, in: .defaultClient, completionHandler: nil) }
        coordinator.slideEdges(of: host, from: .init(band: 0, inset: 0, bottom: 0),
                               to: .init(band: 24, inset: 24, bottom: 0), lift: -24)
        try await rendered("WebKit is holding the final background sample") { view.title == "waiting for paint" }
        await fulfillment(of: [clock.started], timeout: 15)
        XCTAssertTrue(host.sliding)
        XCTAssertEqual(clock.deadlines, [.milliseconds(250)], "Missing native backdrop deadline")
        guard !clock.deadlines.isEmpty else { return }
        clock.advance()
        try await rendered("Native deadline released the band") { coordinator.slidingTo == nil }
        XCTAssertFalse(host.sliding)
    }

    func testSlowPullReturnsThePinnedHeaderWithoutAFullBandJump() async throws {
        try await pullingAPinnedPageDown { tab, view in
            let scroll = view.scrollView
            var offsets = [CGFloat]()
            let movement = scroll.publisher(for: \.contentOffset).map(\.y).removeDuplicates().sink { offsets.append($0) }
            defer { movement.cancel() }
            let positions = try await endPull(of: tab, in: view)
            XCTAssertTrue(positions.contains { $0 > 0 && $0 < 82 }, "The entire band moved in one step: \(positions)")
            if #available(iOS 26.0, *) {
                XCTAssertEqual(offsets, [183], "Restoring controls must not write over the user's scroll")
                XCTAssertEqual(view.obscuredContentInsets.top, 82, accuracy: 1)
            } else {
                XCTAssertEqual(view.frame.minY, 82, accuracy: 1)
            }
            XCTAssertEqual(scroll.contentOffset.y - view.frame.minY, 183, accuracy: 1)
        }
    }

    func testSlowPullKeepsTheStatusBandOnThePinnedHeadersColour() async throws {
        guard #available(iOS 26.0, *) else { throw XCTSkip("The page slides under the band from iOS 26") }
        try await pullingAPinnedPageDown { tab, view in
            // The exposed edge stays white from the first intermediate viewport height to the frame after the final
            // one, long enough for the page to report it. It must not replace the blue band at the end of the slide.
            let host = try XCTUnwrap(view.superview as? BrowserWebView.PageHost)
            let coordinator = try XCTUnwrap(view.scrollView.delegate as? BrowserWebView.Coordinator)
            var paints: [UIColor?] = []
            let paint = host.publisher(for: \.backgroundColor, options: [.new]).sink { paints.append($0) }
            defer { paint.cancel() }
            _ = try await view.evaluateJavaScript("""
                const heightBefore = visualViewport.height;
                const nav = document.querySelector('nav');
                let intermediate = false;
                visualViewport.addEventListener('resize', () => {
                  const covered = heightBefore - visualViewport.height;
                  if (covered > 0 && covered < 82) {
                    intermediate = true;
                    nav.style.background = 'white';
                  } else {
                    // The first callback runs in this resize's own frame, where the page still samples its edge.
                    requestAnimationFrame(() => requestAnimationFrame(() => { nav.style.background = ''; }));
                  }
                });
                """)
            _ = try await endPull(of: tab, in: view)
            let settled = try await view.callAsyncJavaScript("""
                await new Promise(resolve => requestAnimationFrame(() =>
                  requestAnimationFrame(() => requestAnimationFrame(resolve))));
                return intermediate && getComputedStyle(nav).backgroundColor === 'rgb(0, 0, 128)';
                """, contentWorld: .page)
            XCTAssertEqual(settled as? Bool, true)
            // The slide keeps its backdrop until the page reports its settled edge, then hands the band over.
            try await rendered("Status band handed back to the page") { coordinator.slidingTo == nil }
            XCTAssertEqual(host.backgroundColor, Self.navy, "The status band ended the slide off the pinned bar's blue")
            XCTAssertTrue(paints.allSatisfy { $0 == Self.navy },
                          "The status band flashed an intermediate colour at the end of the slide: \(paints)")
            XCTAssertEqual(view.scrollView.contentOffset.y - view.frame.minY, 183, accuracy: 1)
        }
    }
}
#endif
