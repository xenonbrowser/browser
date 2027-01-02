import UIKit
import WebKit
import XCTest
@testable import Xenon
import XenonCore

extension HostedView {
    /// Stops the page on the panel fixture’s /hold response, so that it draws nothing until that answers. A handler for
    /// the page's next resize would stop it too late: WebKit can draw the new size first.
    func holdPage(_ web: WKWebView, of site: LocalPageFixture) async throws {
        let held = site.count("/hold")
        _ = try await web.evaluateJavaScript("""
            setTimeout(() => {
              const request = new XMLHttpRequest();
              request.open('GET', '/hold', false);
              request.send();
            }); 0
            """)
        try await awaitCondition("Page held") { site.count("/hold") == held + 1 }
    }
}

final class ViewportHostedTests: HostedView {
    private func showPage(buttons: String = "handle,tabs", page: LocalPageFixture? = nil,
                          size: CGSize = HostedSize.phone) async throws -> (UIWindow, WKWebView) {
        let host = try await HostedBrowser(in: self) { fixture in
            fixture.defaults.set(false, forKey: ToolbarOptions.bottomKey)
            fixture.defaults.set(buttons, forKey: ToolbarButton.key)
            fixture.defaults.set("", forKey: ToolbarButton.overflowKey)
            fixture.defaults.set(true, forKey: ToolbarOptions.clearCameraOpenKey)
            fixture.defaults.set(true, forKey: ToolbarOptions.clearCameraKey)
            fixture.defaults.set(ToolbarHiding.onScroll.rawValue, forKey: ToolbarHiding.key)
            fixture.defaults.set("Bottom", forKey: AddressPosition.foldedKey)
            fixture.defaults.set("Off", forKey: BrowserTab.darkPagesKey)
            fixture.defaults.set(true, forKey: "xenon.toolbars.smartButtons")
        }
        let tab = host.browser.tabManager.newTab(isPrivate: true)
        tab.wantsAddressFocus = false
        try await host.load(page ?? article())
        let window = try host.mount(.browser, variant: .init(size: size))
        let web = try XCTUnwrap(tab.loadedWebView)
        try await awaitCondition("Article mounted in the browser") { web.window === window && !web.bounds.isEmpty }
        try await awaitElement("Tabs", in: window)
        return (window, web)
    }

    func testFoldingHidesTheOldWidthUntilThePageDraws() async throws {
        try await checkFoldCover(expire: false)
    }

    func testFoldCoverExpiresWhileThePageIsStillBlocked() async throws {
        try await checkFoldCover(expire: true)
    }

    private func checkFoldCover(expire: Bool) async throws {
        let clock = CoverClock(expected: nil)
        let browser = try await HostedBrowser(in: self, clock: clock) {
            $0.defaults.set("Off", forKey: BrowserTab.darkPagesKey)
        }
        let hold = DispatchSemaphore(value: 0)
        defer { hold.signal() }
        let site = try LocalPageFixture.panel(fixed: false, hold: hold)
        try await browser.load(site)
        let window = try browser.mount(.browser, variant: .init(size: HostedSize.duoOuter))
        let tab = try XCTUnwrap(browser.browser.tabManager.selectedTab)
        let web = try XCTUnwrap(tab.loadedWebView)
        try await awaitCondition("Outer page mounted") { web.window === window && web.bounds.width == window.bounds.width }
        let pane = try XCTUnwrap(web.superview as? BrowserWebView.PageHost)
        _ = try await web.evaluateJavaScript("""
            document.documentElement.style.background = document.body.style.background = '#101820';
            document.body.innerHTML = `<main></main><style>
              main { position: absolute; inset: 25% 0; background: lime }
              @media(min-width: 550px) { main { background: blue } }
            </style>`; 0
            """)
        let center = CGPoint(x: 200, y: 300)
        _ = try await windowPixels(window, at: [center], matching: { $0[0].green > 200 && $0[0].red < 50 })
        try await awaitCondition("Dark page background reported") {
            var red: CGFloat = 0
            return web.underPageBackgroundColor?.getRed(&red, green: nil, blue: nil, alpha: nil) == true
                && abs(red * 255 - 16) < 1
        }
        for (index, size) in [HostedSize.duoInner, HostedSize.duoOuter].enumerated() {
            if index == 1 {
                tab.snapshots.holdPage(of: web)
                XCTAssertTrue(tab.snapshots.showHeldPage(over: web, live: true))
            }
            try await holdPage(web, of: site)
            tab.noteFolding()
            window.frame.size = size
            window.layoutIfNeeded()
            let points = [center, CGPoint(x: size.width - 12, y: size.height / 2)]
            for point in points {
                let hit = try XCTUnwrap(pane.hitTest(point, with: nil))
                XCTAssertFalse(hit.isDescendant(of: web), "A fold must intercept taps on the old layout")
                XCTAssertEqual(hit.frame, pane.bounds)
            }
            // The held page cannot draw, so only the cover can turn the window to the background colour.
            _ = try await windowPixels(window, at: points, matching: { pixels in
                pixels.allSatisfy { abs($0.red - 16) <= 2 && abs($0.green - 24) <= 2 && abs($0.blue - 32) <= 2 }
            })
            if expire {
                try await awaitCondition("Two-second fold deadline armed") { clock.deadlines.contains(.seconds(2)) }
                clock.advance()
            } else {
                hold.signal()
            }
            try await awaitCondition("Page accepts taps again") {
                pane.hitTest(center, with: nil)?.isDescendant(of: web) == true
            }
            if expire {
                XCTAssertEqual(site.traffic("/hold").responses, 0)
                hold.signal()
            }
            _ = try await windowPixels(window, at: points, matching: { pixels in
                pixels.allSatisfy { (index == 0 ? $0.blue : $0.green) > 200 && $0.red < 50 }
            })
            if expire { break }
        }
    }

    func testAnOpeningDuoLaysThePageOutForTheInsideDisplayBeforeTheWindowGetsThere() async throws {
        try await checkFoldLead(opening: true)
    }

    func testAClosingDuoLaysThePageOutForTheOutsideDisplayBeforeTheWindowGetsThere() async throws {
        try await checkFoldLead(opening: false)
    }

    private func checkFoldLead(opening: Bool) async throws {
        let (host, window, web, pane) = try await openDuo()
        // A fold usually turns the page. Closing keeps it upright here, as the last fold did.
        let (here, there) = opening ? (HostedSize.duoOuter, HostedSize.duoInnerLandscape)
            : (HostedSize.duoInner, HostedSize.duoOuter)
        let angles: [Double] = opening ? [0, 6, 40] : [180, 155, 60]
        // Once as a window that changes with no word from the hinge, and once after it.
        var standing: [[CGFloat]] = []
        for led in [false, true] {
            try await resizeDuo(window, web, pane, to: HostedSize.duoInnerLandscape)
            try await resizeDuo(window, web, pane, to: here)
            try await scrollDown(web)
            if led {
                let shown = web.frame
                host.browser.noteHinge(from: angles[0], to: angles[1])
                XCTAssertEqual(web.bounds.size, there)
                XCTAssertEqual(pane.bounds.size, here)
                let cover = try XCTUnwrap(pane.hitTest(CGPoint(x: here.width - 50, y: 300), with: nil))
                XCTAssertFalse(cover.isDescendant(of: web), "The display being looked at must show a still of the page")
                XCTAssertEqual(cover.frame, shown)
                let width = try await settled("document.documentElement.clientWidth", at: "value == \(Int(there.width))", in: web)
                XCTAssertEqual(width, there.width)
                XCTAssertEqual(pane.bounds.size, here)
                host.browser.noteHinge(from: angles[1], to: angles[2])
            }
            try await resizeDuo(window, web, pane, to: there)
            standing.append([web.frame.width, web.frame.height] + edges(of: web))
        }
        XCTAssertEqual(standing[1], standing[0], "The page must come to rest as after any fold")
    }

    func testADuoThatTurnsBackGetsItsPageBack() async throws {
        try await checkFoldUndo(angles: [180, 155, 153]) { browser, _ in browser.noteHinge(from: 155, to: 158) }
    }

    func testADuoThatFoldsOnWhileItsPageComesBackDropsTheStill() async throws {
        let (host, window, web, pane) = try await openDuo()
        try await resizeDuo(window, web, pane, to: HostedSize.duoInnerLandscape)
        let shown = web.frame
        func still() -> Bool { pane.subviews.contains { $0 !== web && $0.frame == shown } }
        host.browser.noteHinge(from: 180, to: 155)
        host.browser.noteHinge(from: 155, to: 158)
        XCTAssertTrue(still(), "The still stays until WebKit has drawn the page as it was")
        window.frame.size = HostedSize.duoOuter
        window.layoutIfNeeded()
        XCTAssertFalse(still(), "The outside display must not show the inside one's page")
    }

    func testADuoThatRestsPartWayGetsItsPageBack() async throws {
        try await checkFoldUndo(angles: [0, 12, 14]) { browser, clock in
            try await self.awaitCondition("Half-second rest armed") { clock.deadlines.contains(.milliseconds(500)) }
            clock.advance()
        }
    }

    private func checkFoldUndo(angles: [Double], _ end: @MainActor (BrowserStore, CoverClock) async throws -> Void) async throws {
        let clock = CoverClock(expected: nil)
        let (host, window, web, pane) = try await openDuo(clock: clock)
        try await resizeDuo(window, web, pane, to: HostedSize.duoInnerLandscape)
        if angles[0] == 0 { try await resizeDuo(window, web, pane, to: HostedSize.duoOuter) }
        try await scrollDown(web)
        let frame = web.frame, offset = web.scrollView.contentOffset
        host.browser.noteHinge(from: angles[0], to: angles[1])
        XCTAssertNotEqual(web.frame, frame)
        try await end(host.browser, clock)
        try await awaitCondition("Page back at its own size") { web.frame == frame }
        // A hinge at rest reports small changes too.
        host.browser.noteHinge(from: angles[1], to: angles[2])
        XCTAssertEqual(web.frame, frame)
        try await awaitCondition("Page live again") {
            pane.hitTest(CGPoint(x: 400, y: 300), with: nil)?.isDescendant(of: web) == true
        }
        XCTAssertEqual(web.scrollView.contentOffset, offset)
    }

    func testAPageInUseWaitsForTheWindow() async throws {
        let (host, window, web, pane) = try await openDuo()
        let tab = try XCTUnwrap(host.browser.tabManager.selectedTab)
        // It has never been on the inside display, so it has no size to go to.
        host.browser.noteHinge(from: 0, to: 20)
        XCTAssertEqual(web.bounds.size, HostedSize.duoOuter)
        try await resizeDuo(window, web, pane, to: HostedSize.duoInnerLandscape)
        func video(watched: Bool) async throws {
            _ = try await web.callAsyncJavaScript(
                "webkit.messageHandlers.xenonField.postMessage({frame: 'test', active: watched, watching: watched})",
                arguments: ["watched": watched], contentWorld: .defaultClient)
        }
        let uses: [(String, @MainActor (Bool) async throws -> Void)] = [
            ("loading", { tab.isLoading = $0 }),
            ("address", { tab.editingAddress = $0 }),
            ("video", { try await video(watched: $0) }),
            ("field", { XCTAssertTrue($0 ? web.becomeFirstResponder() : web.resignFirstResponder()) }),
            ("split", { split in
                host.browser.tabManager.toggleSplitView()
                try await self.awaitCondition("Split View settled") { (web.bounds.size != HostedSize.duoInnerLandscape) == split }
            }),
        ]
        for (name, use) in uses {
            try await use(true)
            let standing = web.bounds.size
            host.browser.noteHinge(from: 180, to: 180)
            host.browser.noteHinge(from: 180, to: 155)
            XCTAssertEqual(web.bounds.size, standing, name)
            try await use(false)
        }
        try await awaitCondition("Starts once the page is free") {
            host.browser.noteHinge(from: 155, to: 180)
            host.browser.noteHinge(from: 180, to: 155)
            return web.bounds.size == HostedSize.duoOuter
        }
    }

    /// A long page on the outside display of an iPhone Duo.
    private func openDuo(_ page: LocalPageFixture? = nil, clock: any Clock<Duration> = CoverClock(expected: nil)) async throws
        -> (HostedBrowser, UIWindow, WKWebView, BrowserWebView.PageHost) {
        let host = try await HostedBrowser(in: self, clock: clock) {
            $0.defaults.set("Off", forKey: BrowserTab.darkPagesKey)
        }
        try await host.load(page ?? article())
        let window = try host.mount(.browser, variant: .init(size: HostedSize.duoOuter))
        let web = try XCTUnwrap(host.browser.tabManager.selectedTab?.loadedWebView)
        try await awaitCondition("Page mounted") { web.window === window && web.bounds.size == window.bounds.size }
        return (host, window, web, try XCTUnwrap(web.superview as? BrowserWebView.PageHost))
    }

    func testTheTextBeingReadStaysInPlaceAtEveryWidth() async throws {
        let (window, web, pane) = try await openLongRead()
        let start = try await readingPlace(web)
        // Opened, closed, turned, opened the other way up, and then an iPad whose Split View divider is dragged across.
        let sizes = [HostedSize.duoInnerLandscape, HostedSize.duoOuter, CGSize(width: 678, height: 466), HostedSize.duoInner,
                     HostedSize.padPortrait, CGSize(width: 620, height: 1194), CGSize(width: 507, height: 1194)]
        for size in sizes {
            try await resizeDuo(window, web, pane, to: size)
            let now = try await readingPlace(web)
            // The line it was on can wrap before the word, and WebKit rounds the offset.
            XCTAssertEqual(now, start, accuracy: Self.line + 1, "\(size)")
        }
    }

    func testFoldingBackAndForthNeverDrifts() async throws {
        let (window, web, pane) = try await openLongRead()
        let offset = web.scrollView.contentOffset
        for _ in 0..<5 {
            try await resizeDuo(window, web, pane, to: HostedSize.duoInnerLandscape)
            _ = try await readingPlace(web)
            XCTAssertNotEqual(web.scrollView.contentOffset.y, offset.y, accuracy: 100, "The text must need another offset")
            try await resizeDuo(window, web, pane, to: HostedSize.duoOuter)
            _ = try await readingPlace(web)
        }
        XCTAssertEqual(web.scrollView.contentOffset, offset)

        // WebKit sometimes puts the page back to where it was before the fold, for a frame.
        _ = try await web.evaluateJavaScript("""
            { const before = scrollY;
              addEventListener('resize', () => {
                const now = scrollY;
                scrollTo(0, before);
                requestAnimationFrame(() => scrollTo(0, now));
              }) }; 0
            """)
        for size in [HostedSize.duoInnerLandscape, HostedSize.duoOuter] {
            try await resizeDuo(window, web, pane, to: size)
            _ = try await readingPlace(web)
        }
        XCTAssertEqual(web.scrollView.contentOffset, offset)
    }

    func testAPageAtItsTopStaysThereAsTheWidthChanges() async throws {
        let (window, web, pane) = try await openLongRead()
        web.scrollView.contentOffset.y = -web.scrollView.contentInset.top
        try await rest(web)
        for size in [HostedSize.duoInnerLandscape, HostedSize.duoOuter] {
            try await resizeDuo(window, web, pane, to: size)
            _ = try await readingPlace(web)
            XCTAssertEqual(web.scrollView.contentOffset.y, -web.scrollView.contentInset.top, "\(size)")
        }
    }

    func testAPageThatScrollsItselfHasTheLastWord() async throws {
        // To a place of its own, then back to the offset it had, and last when it is told of the new size before anything
        // has seen that layout, as happens on a busy device.
        let early = """
            requestAnimationFrame(function look() {
              if (document.documentElement.clientWidth === 466) requestAnimationFrame(look);
              else dispatchEvent(new Event('resize'));
            });
            """
        for (place, setUp) in [("2000", ""), ("before", ""), ("2000", early)] {
            let (window, web, pane) = try await openLongRead()
            let before = try await settled("scrollY", at: "true", in: web)
            _ = try await web.evaluateJavaScript("""
                { const before = scrollY; addEventListener('resize', () => scrollTo(0, \(place)), {once: true}) }
                \(setUp) 0
                """)
            try await resizeDuo(window, web, pane, to: HostedSize.duoInnerLandscape)
            try await rest(web)
            let offset = try await settled("scrollY", at: "true", in: web)
            XCTAssertEqual(offset, place == "before" ? before : 2000, accuracy: 1, place + setUp)
        }
    }

    func testAPageBeingTypedInKeepsItsOffset() async throws {
        // A field of the page, and one inside a frame, of which the page is only told that the frame has focus.
        for field in ["document.querySelector('input')", "document.body.appendChild(document.createElement('iframe'))"] {
            try await checkOffsetKept { web, _ in
                _ = try await web.evaluateJavaScript("\(field).focus({preventScroll: true}); 0")
                let focused = try await web.evaluateJavaScript("document.activeElement.matches('input, iframe')") as? Bool
                XCTAssertEqual(focused, true, field)
            }
        }
    }

    func testAPageUnderAKeyboardKeepsItsOffset() async throws {
        // All that a page is told of a keyboard opened from a field inside a frame.
        try await checkOffsetKept { web, _ in
            _ = try await web.callAsyncJavaScript(
                "Object.defineProperty(visualViewport, 'height', {get: () => innerHeight / 2})", contentWorld: .defaultClient)
        }
    }

    func testAZoomedPageKeepsItsOffset() async throws {
        try await checkOffsetKept { web, _ in
            // The page can still have an older scale on its way, which takes the place of this one.
            try await self.awaitCondition("Page zoomed into") {
                if web.scrollView.zoomScale != 2 { web.scrollView.setZoomScale(2, animated: true) }
                return web.scrollView.zoomScale == 2 && !web.scrollView.isZooming
            }
            let scale = try await self.settled("visualViewport.scale", at: "value == 2", in: web)
            XCTAssertEqual(scale, 2)
        }
    }

    /// With WebKit's own way to hold a place turned off, only Xenon's could move the page once `use` has begun.
    private func checkOffsetKept(_ use: @MainActor (WKWebView, UIWindow) async throws -> Void) async throws {
        let (window, web, _) = try await openLongRead()
        _ = try await web.evaluateJavaScript("document.documentElement.style.overflowAnchor = 'none'; 0")
        try await use(web, window)
        _ = try await readingPlace(web)
        let offset = try await settled("scrollY", at: "true", in: web)
        window.frame.size = HostedSize.duoInnerLandscape
        window.layoutIfNeeded()
        let width = try await settled("document.documentElement.clientWidth", at: "value == 951", in: web)
        XCTAssertEqual(width, 951)
        _ = try await readingPlace(web)
        let now = try await settled("scrollY", at: "true", in: web)
        XCTAssertEqual(now, offset, accuracy: 1)
    }

    nonisolated private static let line: CGFloat = 24

    /// An article whose lines wrap anew at every width. One paragraph fills several screens, with the word to read on from
    /// inside it: WebKit holds a page by the edge of an element, and here there is none on screen.
    private func longRead() throws -> LocalPageFixture {
        let text = String(repeating: "Lines of an article wrap anew at every width of the page. ", count: 8)
        let long = String(repeating: text, count: 8)
        let paragraphs = (0..<40).map { "<p>\($0 == 10 ? "\(long)Taxonomy \(long)" : text)</p>" }
        return try LocalPageFixture { _ in
            ("text/html", Data("""
                <!doctype html><meta name="viewport" content="width=device-width,initial-scale=1"><title>Long read</title>
                <style>body { margin: 20px; font: 17px/\(Self.line)px -apple-system }</style>
                <div style="aspect-ratio:3;background:teal"></div><input>\(paragraphs.joined())
                """.utf8))
        }
    }

    /// A long article on the outside display of an iPhone Duo, scrolled to the word and there long enough to be read.
    private func openLongRead() async throws -> (UIWindow, WKWebView, BrowserWebView.PageHost) {
        let (_, window, web, pane) = try await openDuo(longRead())
        _ = try await web.callAsyncJavaScript("""
            const start = setTimeout;
            globalThis.rests = {due: 0, done: 0};
            globalThis.setTimeout = (run, wait) => {
              if (run.name !== 'rest') return start(run, wait);
              rests.due++;
              return start(() => { run(); rests.due--; rests.done++; }, wait);
            }
            """, contentWorld: .defaultClient)
        for _ in 0..<2 {
            web.scrollView.contentOffset.y += (try await readingPlace(web) - 30).rounded()
        }
        try await rest(web)
        let place = try await readingPlace(web)
        XCTAssertEqual(place, 30, accuracy: Self.line)
        return (window, web, pane)
    }

    /// Xenon notes what is on screen from a timer of `ReadingPlace.js`, which starts over while the page moves.
    private func rest(_ web: WKWebView) async throws {
        _ = try await readingPlace(web)
        _ = try await web.callAsyncJavaScript("""
            for (let frame = 0; frame < 300 && (!rests.done || rests.due); frame++) await new Promise(requestAnimationFrame);
            rests.done = 0
            """, contentWorld: .defaultClient)
    }

    /// How far the word stands below the controls on the top edge once the page has stopped moving.
    private func readingPlace(_ web: WKWebView) async throws -> CGFloat {
        let answer = try await web.callAsyncJavaScript("""
            const range = document.createRange(), text = document.querySelectorAll('p')[10].firstChild;
            range.setStart(text, text.data.indexOf('Taxonomy'));
            range.setEnd(text, text.data.indexOf('Taxonomy') + 8);
            let last, still = 0;
            for (let frame = 0; frame < 300 && still < 10; frame++) {
              await new Promise(requestAnimationFrame);
              const {top} = range.getBoundingClientRect();
              still = top === last ? still + 1 : 0;
              last = top;
            }
            return last + scrollY
            """, contentWorld: .defaultClient)
        return try XCTUnwrap(answer as? CGFloat) - web.scrollView.contentOffset.y - web.scrollView.contentInset.top
    }

    /// Scrolls until the page itself stands there too. The pane takes a jump off the top for one the page's script made,
    /// and moves it on by the top inset, so a second one is what stays.
    private func scrollDown(_ web: WKWebView) async throws {
        for _ in 0..<2 {
            web.scrollView.contentOffset.y = 700
            web.superview?.setNeedsLayout()
            web.superview?.layoutIfNeeded()
        }
        let place = try await settled("scrollY", at: "value > 600", in: web)
        XCTAssertGreaterThan(place, 600)
        XCTAssertEqual(web.scrollView.contentOffset.y, 700)
    }

    /// What the page itself reads once it meets a condition, or after a few seconds of frames.
    private func settled(_ value: String, at condition: String, in web: WKWebView) async throws -> CGFloat {
        let answer = try await web.callAsyncJavaScript("""
            let value = \(value);
            for (let frame = 0; frame < 300 && !(\(condition)); frame++) {
              await new Promise(requestAnimationFrame);
              value = \(value);
            }
            return value
            """, contentWorld: .defaultClient)
        return try XCTUnwrap(answer as? CGFloat)
    }

    private func edges(of web: WKWebView) -> [CGFloat] {
        guard #available(iOS 26, *) else { return [] }
        return [web.obscuredContentInsets.top, web.obscuredContentInsets.bottom, web.scrollView.contentInset.top,
                web.scrollView.contentOffset.y]
    }

    private func resizeDuo(_ window: UIWindow, _ web: WKWebView, _ pane: BrowserWebView.PageHost, to size: CGSize) async throws {
        window.frame.size = size
        window.layoutIfNeeded()
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        var last: [CGFloat] = []
        try await awaitCondition("Page live on the other display") {
            let now = self.edges(of: web)
            defer { last = now }
            return web.bounds.size == size && pane.hitTest(center, with: nil)?.isDescendant(of: web) == true
                && web.scrollView.contentSize.width == size.width && now == last
        }
    }

    func testZoomPickerReflectsTheSitesZoom() async throws {
        let (window, web) = try await showPage(buttons: "tabs,siteSettings", size: HostedSize.padPortrait)
        try await press("Website Settings", in: window)
        try await awaitElement("Increase page zoom", in: window)
        try choose("125%", from: await menu("Page Zoom, Default (100%)", in: window))
        let choices = try await menu("Page Zoom, 125%", in: window)
        XCTAssertTrue(choices.contains { $0.title == "Default (100%)" })
        try choose("125%", from: choices)
        try await press("Increase page zoom", in: window)
        try await awaitElement("130%", in: window)
        try await press("Close", in: window)
        try await awaitCondition("Site settings dismissed") { window.rootViewController?.presentedViewController == nil }
        try await assertViewport(web, in: window, zoom: 130)
        let zoom = try await menu("Xenon menu", in: window, submenu: "Page Zoom")
        XCTAssertEqual(zoom.filter { $0.state == .on }.map(\.title), ["130%"])
    }

    func testTappingToolbarZoomAgainDismissesThePopover() async throws {
        let (window, web) = try await showPage(buttons: "tabs,siteSettings,pageZoom")
        let button = try await press("Page Zoom", in: window)
        let point = button.accessibilityActivationPoint
        try await press("Increase page zoom", in: window)
        try await awaitElement("115%", in: window)
        try await press("Increase page zoom", in: window)
        try await assertViewport(web, in: window, zoom: 125)
        try await control("Increase page zoom", in: window, matching: { self.isHittable($0, in: window) })
        try await gesture(in: window, from: point)
        try await awaitNoElement("Increase page zoom", in: window)
    }

    func testConnectionZoomReplacesTheTabsOwnZoom() async throws {
        let (window, web) = try await showPage()
        try choose("75%", from: await menu("Xenon menu", in: window, submenu: "Page Zoom"))
        try await assertViewport(web, in: window, zoom: 75)
        try await press("Connection is not secure", in: window)
        try choose("Page Zoom", from: await menu("Page Tools", in: window))
        try await awaitElement("Increase page zoom", in: window)
        try await awaitNoElement("Page Tools", in: window)
        try await press("Increase page zoom", in: window)
        try await assertViewport(web, in: window, zoom: 115)
    }

    func testAPageWithNoBarOfItsOwnKeepsItsPlaceWhenTheToolbarsTuck() async throws {
        let key = ToolbarHiding.key
        let previous = UserDefaults.standard.string(forKey: key)
        defer { UserDefaults.standard.set(previous, forKey: key) }
        UserDefaults.standard.set(ToolbarHiding.onScroll.rawValue, forKey: key)
        let (window, web) = try await showPage()
        func checkPage() async throws {
            try await assertViewport(web, in: window, zoom: 100)
            let frame = web.convert(web.bounds, to: window)
            XCTAssertEqual(frame.minY, window.bounds.minY, accuracy: 1)
            XCTAssertEqual(frame.height, window.bounds.height, accuracy: 1)
        }
        try await checkPage()
        // Scrolling tucks the toolbars. Tapping the handle hides them until recalled.
        let frame = web.convert(web.bounds, to: window.screen.coordinateSpace)
        try await gesture(in: window, from: CGPoint(x: frame.midX, y: frame.midY + frame.height / 4),
                          to: CGPoint(x: frame.midX, y: frame.midY - frame.height / 4))
        try await awaitElement("Show toolbars", in: window)
        try await awaitNoElement("Tabs", in: window)
        try await awaitCondition("Article finished scrolling") {
            !web.scrollView.isDragging && !web.scrollView.isDecelerating
        }
        XCTAssertGreaterThan(web.scrollView.contentOffset.y, 0, "The article must scroll when the toolbars tuck")
        try await checkPage()
    }

    func testFixedButtonOnlyRisesWhenScrollingBackBringsTheToolbarsOut() async throws {
        guard #available(iOS 26, *) else { throw XCTSkip("WebKit takes obscured insets from iOS 26") }
        let page = try LocalPageFixture { _ in
            ("text/html", Data("""
                <!doctype html><meta name="viewport" content="width=device-width,initial-scale=1">
                <body style="margin:0;background:white"><main style="height:500vh">Article</main>
                <button style="position:fixed;left:20%;bottom:60px;width:60%;height:48px;background:red;border:0"></button>
                """.utf8))
        }
        let (window, web) = try await showPage(page: page, size: HostedSize.duoOuter)
        let frame = web.convert(web.bounds, to: window.screen.coordinateSpace)
        let upper = CGPoint(x: frame.midX, y: frame.midY - 120)
        let lower = CGPoint(x: frame.midX, y: frame.midY + 120)
        let coordinator = try XCTUnwrap(web.scrollView.delegate as? BrowserWebView.Coordinator)
        // Start mid-article. A pull past the top can stretch a fixed button with the page.
        let scroll = web.scrollView
        try await awaitCondition("Article can scroll") { scroll.contentSize.height > scroll.bounds.height + 700 }
        try await awaitCondition("Page clear of both toolbars") {
            web.obscuredContentInsets.bottom > 0 && web.obscuredContentInsets.top > 0 && coordinator.slidingTo == nil
        }
        try await gesture(in: window, from: lower, to: upper)
        try await awaitElement("Show toolbars", in: window)
        try await awaitCondition("Toolbars tucked away") {
            !scroll.isDragging && !scroll.isDecelerating && web.obscuredContentInsets == .zero
        }
        scroll.contentOffset.y = 700
        var resting = Stillness<CGFloat>()
        try await awaitCondition("Article at rest below the fold") {
            scroll.contentOffset.y > 500 && resting.settles(at: scroll.contentOffset.y)
        }

        // Measure the painted edge. The DOM and accessibility report the intended position
        // even when the compositor has carried the button down with the article.
        let height = Int(window.bounds.height)
        let strip = CGRect(x: window.bounds.midX, y: 0, width: 1, height: CGFloat(height))
        func buttonTop() throws -> Int? {
            let column = try windowImage(window, in: strip)
            return try pixels(height: height) {
                $0.draw(column, in: CGRect(x: 0, y: 0, width: 1, height: height))
            }.firstIndex { $0.red > 200 && $0.green < 50 && $0.blue < 50 }
        }
        let rest = height - 108
        _ = try await windowPixels(window, at: [CGPoint(x: window.bounds.midX, y: CGFloat(rest + 2))]) {
            $0[0].red > 200 && $0[0].green < 50 && $0[0].blue < 50
        }
        var positions = [Int]()
        var dragInsets = [CGFloat]()
        let link = UIUpdateLink(windowScene: try XCTUnwrap(window.windowScene))
        link.addAction(to: .afterCATransactionCommit) { _, _ in
            positions.append((try? buttonTop()) ?? height)
            if web.scrollView.isDragging { dragInsets.append(web.obscuredContentInsets.top) }
        }
        link.requiresContinuousUpdates = true
        link.isEnabled = true
        defer { link.isEnabled = false }
        let offset = web.scrollView.contentOffset.y
        try await gesture(in: window, from: upper, to: lower)
        try await awaitCondition("Button painted above the returned controls") {
            let bottom = web.obscuredContentInsets.bottom
            return bottom > 0 && coordinator.slidingTo == nil && abs((positions.last ?? height) - rest + Int(bottom)) <= 1
        }
        link.isEnabled = false
        try await awaitElement("Tabs", in: window)
        XCTAssertEqual(try XCTUnwrap(dragInsets.max()), 0, "The camera inset jumped during the drag")
        XCTAssertGreaterThan(offset - scroll.contentOffset.y, 16)
        XCTAssertLessThanOrEqual(try XCTUnwrap(positions.max()), rest + 1, "Button descended from y=\(rest): \(positions)")
    }

    func testTappingTheButtonPillsHandleHidesTheToolbars() async throws {
        let (window, _) = try await showPage()
        let handle = try await awaitElement("Toolbar handle", in: window)
        try await gesture(in: window, from: handle.accessibilityActivationPoint)
        try await awaitElement("Show toolbars", in: window)
        try await awaitCondition("Tabs no longer takes taps") {
            guard let tabs = self.accessible("Tabs", in: window) else { return true }
            return !self.isHittable(tabs, in: window)
        }
    }

    private func controlFrames(in window: UIWindow, aside: Bool, home: CGRect? = nil) async throws -> [String: CGRect] {
        let labels = ["Address, Private Browsing", "Tabs", "Share", "Back", "Toolbar handle"] + (aside ? ["Put Back"] : [])
        var stillness = Stillness<[String: CGRect]>()
        try await awaitCondition("Toolbar controls settled") {
            var next = [String: CGRect]()
            for label in labels {
                guard let frame = self.accessible(label, in: window)?.accessibilityFrame, !frame.isEmpty else { return false }
                next[label] = frame
            }
            // Put Back can appear before the first frame of the slide.
            if let home, let tabs = next["Tabs"] {
                if aside ? tabs.intersects(home) : tabs != home { return false }
            }
            return stillness.settles(at: next)
        }
        return try XCTUnwrap(stillness.value)
    }

    func testControlsMoveAsideFromEdgeTargetsAndReturnToTheirPlace() async throws {
        let page = try LocalPageFixture { _ in ("text/html", Data(Self.edgesHTML.utf8)) }
        let (window, web) = try await showPage(buttons: ToolbarButton.standard, page: page, size: HostedSize.padPortrait)
        let home = try await controlFrames(in: window, aside: false)
        let targets = ["Top left", "Top right", "Bottom left", "Bottom right", "Footer"]
        // The page can still be sliding to its place once the controls rest. Only its footer starts under them.
        let address = try XCTUnwrap(home["Address, Private Browsing"])
        _ = try await frame("Footer", in: web) { $0.intersects(address) }
        try choose("Move Aside", from: await menu("Xenon menu", in: window))
        let tabs = try XCTUnwrap(home["Tabs"])
        let aside = try await controlFrames(in: window, aside: true, home: tabs)
        XCTAssertNotEqual(home["Tabs"], aside["Tabs"])
        try await tapSiteButtons(in: web, names: targets) { name, target in
            XCTAssertFalse(aside.values.contains { $0.intersects(target) }, name)
        }
        try await press("Put Back", in: window)
        try await awaitNoElement("Put Back", in: window)
        let restored = try await controlFrames(in: window, aside: false, home: tabs)
        XCTAssertEqual(restored, home)
    }

    nonisolated private static let edgesHTML = """
        <!doctype html><meta name="viewport" content="width=device-width,initial-scale=1"><title>Edges</title>
        <style>
          html,body{margin:0;height:100%;overflow:hidden}
          button{position:fixed;width:120px;height:44px;top:60px;left:4px}
          .bottom{top:calc(100vh - 92px)} .right{left:calc(100vw - 124px)} .center{left:calc(50vw - 60px)}
        </style>
        <p id="chose" style="position:fixed;top:40%;width:100%;text-align:center">Nothing tapped</p>
        <button>Top left</button><button class="right">Top right</button>
        <button class="bottom">Bottom left</button><button class="bottom right">Bottom right</button>
        <button class="bottom center">Footer</button>
        <script>
          for (const b of document.querySelectorAll('button')) {
            b.onclick = () => document.getElementById('chose').textContent = 'Chose ' + b.textContent
          }
        </script>
        """
}
