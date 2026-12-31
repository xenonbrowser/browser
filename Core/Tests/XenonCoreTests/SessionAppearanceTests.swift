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

final class SessionAppearanceTests: BrowserSessionTestCase {
    func testStatusBandCompositesTheThemeInSRGBBeforeChoosingThePageAppearance() {
        let traits = UITraitCollection(userInterfaceStyle: .light)
        func check(_ named: UIColor, over own: UIColor, expected: [Int], line: UInt = #line) {
            let band = BrowserTab.bandColour(named: named, own: own, dark: false, traits: traits)
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            XCTAssertTrue(band.getRed(&r, green: &g, blue: &b, alpha: &a), line: line)
            XCTAssertEqual([r, g, b].map { Int(($0 * 255).rounded()) }, expected, line: line)
            XCTAssertEqual(a, 1, line: line)
        }
        check(UIColor(white: 0, alpha: 0.2), over: .systemBackground, expected: [204, 204, 204])
        check(UIColor(white: 1, alpha: 0.2), over: .blue, expected: [51, 51, 255])
        check(UIColor(displayP3Red: 1, green: 0, blue: 0, alpha: 0.2), over: .white, expected: [255, 204, 204])
        let pattern = UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1)).image { _ in }
        check(UIColor(patternImage: pattern), over: .blue, expected: [0, 0, 255])
    }

    func testDarkPagesThemeTheFirstFrameAndKeepTheHeader() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        fixture.defaults.set("On", forKey: BrowserTab.darkPagesKey)
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let local = try LocalPageFixture { _ in ("text/html", Data("""
            <!doctype html><head><script>
            const rgb = (element, key) => getComputedStyle(element)[key].match(/[0-9]+/g).map(Number);
            window.start = rgb(document.documentElement, 'backgroundColor');
            </script><style>body{background:white;color:black}header{background:#002855;color:white}</style>
            </head><body><header>Shop</header>Product<script>
            window.frame = new Promise(resolve => requestAnimationFrame(() => {
              const header = document.querySelector('header');
              resolve([rgb(document.body,'backgroundColor'), rgb(document.body,'color'),
                       rgb(header,'backgroundColor'), rgb(header,'color')]);
            }));
            </script></body>
            """.utf8)) }
        let page = try local.url()
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let view = tab.displayWebView()
        let window = try showing(view)
        defer { window.isHidden = true; window.rootViewController = nil }
        await completedNavigation(of: tab) { tab.load(page) }
        let result = try await view.callAsyncJavaScript("return [window.start, ...await window.frame]", contentWorld: .page)
        let colours = try XCTUnwrap(result as? [[Int]])
        guard colours.count == 5, colours.allSatisfy({ $0.count >= 3 }) else { return XCTFail("Missing frame colours") }
        XCTAssertEqual(colours[0].count, 3, "The first page script must already see an opaque background")
        XCTAssertLessThan(colours[0][0], 100)
        XCTAssertLessThan(colours[1][0], 100, "First frame must have a dark body")
        XCTAssertGreaterThan(colours[2][0], 180)
        XCTAssertLessThan(colours[3][0], 40)
        XCTAssertLessThan(colours[3][2], 120)
        XCTAssertGreaterThan(colours[3][2], colours[3][1])
        XCTAssertGreaterThan(try XCTUnwrap(colours[4].min()), 180)
        var red: CGFloat = 0
        tab.bandColour.getRed(&red, green: nil, blue: nil, alpha: nil)
        XCTAssertEqual(red * 255, CGFloat(colours[1][0]), accuracy: 1)
    }

    func testDarkPagesStayCoveredWhileAStylesheetLoadsAndAcrossAReload() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        fixture.defaults.set("On", forKey: BrowserTab.darkPagesKey)
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let requested = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal(); release.signal() }
        let local = try LocalPageFixture { path in
            if path == "/site.css" {
                requested.signal()
                if release.wait(timeout: .now() + 15) != .success { XCTFail("Stylesheet was not released") }
                return ("text/css", Data("main{background:white;color:black}".utf8))
            }
            if path == "/late.js" { return ("text/javascript", Data()) }
            // Like a real page, the document is still parsing while its stylesheet loads:
            // the script after the content waits for the stylesheet.
            return ("text/html", Data("""
                <!doctype html><head><link rel="stylesheet" href="/site.css"></head>
                <body><main>Cameras</main><script src="/late.js"></script></body>
                """.utf8))
        }
        let page = try local.url()
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let view = tab.displayWebView()
        let window = try showing(view)
        defer { window.isHidden = true; window.rootViewController = nil }
        func red(_ colour: String) -> Int { Int(colour.split(whereSeparator: { !$0.isNumber }).first ?? "") ?? 255 }
        func main() async throws -> String {
            // A document that finishes parsing without `main` answers null instead of waiting forever.
            let colour = try await view.callAsyncJavaScript("""
                const main = document.querySelector('main') ?? (document.readyState !== 'loading' ? null :
                  await new Promise(resolve => {
                    const observer = new MutationObserver(() => {
                      const found = document.querySelector('main');
                      if (found) { observer.disconnect(); resolve(found); }
                    });
                    observer.observe(document, {childList: true, subtree: true});
                    addEventListener('DOMContentLoaded', () => {
                      observer.disconnect();
                      resolve(document.querySelector('main'));
                    }, {once: true});
                  }));
                return main && getComputedStyle(main).backgroundColor;
                """, contentWorld: .page)
            return try XCTUnwrap(colour as? String)
        }
        func checkCovered(_ moment: String, navigate: @escaping @MainActor () -> Void) async throws {
            var loading = ""
            try await completedNavigation(of: tab, action: navigate) {
                let arrived = await Task.detached { Self.signalled(requested) }.value
                guard arrived else { return XCTFail("The page never asked for its stylesheet, \(moment)") }
                loading = try await main()
                release.signal()
            }
            let loaded = try await main()
            XCTAssertTrue(loading.hasPrefix("rgb("), "Unthemed while the stylesheet loads, \(moment): \(loading)")
            XCTAssertLessThan(red(loading), 60, "Light while the stylesheet loads, \(moment): \(loading)")
            XCTAssertLessThan(red(loaded), 60, "Light once the stylesheet loaded, \(moment): \(loaded)")
        }
        try await checkCovered("on a fresh load") { tab.load(page) }
        try await checkCovered("after a reload") { tab.reload() }
    }

    func testStatusBandTracksTheBannerAndStickyHeaderWithDarkPagesOff() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        fixture.defaults.set("Off", forKey: BrowserTab.darkPagesKey)
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let local = try LocalPageFixture { _ in ("text/html", Data("""
            <meta name="viewport" content="width=device-width, initial-scale=1">
            <meta name="theme-color" content="white">
            <style>body{margin:0;background:white;height:250vh}
            aside{height:25px;background:black}nav{position:sticky;top:0;height:42px;
            background:linear-gradient(#00478f,#002855);color:white}</style>
            <aside></aside><nav>Shop</nav><main>Cameras</main>
            """.utf8)) }
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let view = tab.displayWebView()
        view.scrollView.contentInsetAdjustmentBehavior = .never
        let window = try showing(view, style: .light)
        defer { window.isHidden = true; window.rootViewController = nil }
        let page = try local.url()
        // Each step changes the band, so the page's report of the new colour shows the step took effect.
        func checkBand(at offset: Int, blue: Int, after step: (@MainActor () async throws -> Void)? = nil) async throws {
            func scroll() async throws {
                let position = try await view.callAsyncJavaScript("scrollTo(0, target); return scrollY",
                                                                 arguments: ["target": offset], contentWorld: .page)
                XCTAssertEqual(position as? Int, offset)
            }
            // WebKit's UI process confirms a script's scroll, so on a loaded host the band confirms its new colour
            // frames after the script returns. The page's report, not the script's return, shows the band moved.
            try await reportBand(of: tab, at: "offset \(offset)", matching: { colour in
                var r: CGFloat = 0, b: CGFloat = 0
                return colour.getRed(&r, green: nil, blue: &b, alpha: nil) && r < 0.01 && abs(b * 255 - CGFloat(blue)) <= 1
            }, after: step ?? scroll)
            var r: CGFloat = 0, b: CGFloat = 0
            XCTAssertTrue(tab.bandColour.getRed(&r, green: nil, blue: &b, alpha: nil))
            XCTAssertEqual(r, 0, accuracy: 0.01, "The white body must not replace the top edge at \(offset)")
            XCTAssertEqual(b * 255, CGFloat(blue), accuracy: 1, "Wrong header colour at \(offset)")
        }
        try await checkBand(at: 0, blue: 0) {
            guard await self.completedNavigation(of: tab, action: { tab.load(page) }) else { throw CancellationError() }
        }
        try await checkBand(at: 60, blue: 143)
        try await checkBand(at: 0, blue: 0)
        // While the viewport shrinks, the sticky bar can still cover the
        // edge even though WebKit reports its top several pixels above it.
        _ = try await view.evaluateJavaScript("document.querySelector('nav').style.transform = 'translateY(-9px)'")
        try await checkBand(at: 58, blue: 143)
        _ = try await view.evaluateJavaScript("document.querySelector('nav').style.removeProperty('transform')")
        // During sticky layout WebKit can expose the white content under the bar for one frame.
        var flashedWhite = false
        let paints = view.publisher(for: \.underPageBackgroundColor).sink { color in
            var red: CGFloat = 0
            if color?.getRed(&red, green: nil, blue: nil, alpha: nil) == true && red > 0.9 { flashedWhite = true }
        }
        _ = try await view.callAsyncJavaScript("""
            const nav = document.querySelector('nav');
            nav.style.visibility = 'hidden';
            // A style mutation and a scroll can report the same gap before the next paint.
            document.body.classList.add('scrolling');
            scrollTo(0, 59);
            dispatchEvent(new Event('scroll'));
            await new Promise(resolve => requestAnimationFrame(resolve));
            nav.style.removeProperty('visibility');
            document.body.classList.remove('scrolling');
            scrollTo(0, 58);
            """, contentWorld: .page)
        // The page reports in order, so its report of the banner here follows anything the gap made it report.
        // At 22 the banner covers the edge wherever WebKit has the sticky bar, so this scroll cannot paint white.
        try await checkBand(at: 22, blue: 0)
        paints.cancel()
        XCTAssertFalse(flashedWhite, "A transient gap must not flash the page background behind the status icons")
        try await checkBand(at: 26, blue: 143)
        tab.toggleDarkPage()
        try await checkBand(at: 0, blue: 0)
        tab.toggleDarkPage()
        try await checkBand(at: 26, blue: 143)
    }

    func testTurningOnDarkPageKeepsAnUnchangedBandColour() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        fixture.defaults.set("Off", forKey: BrowserTab.darkPagesKey)
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let local = try LocalPageFixture { _ in ("text/html", Data("""
            <!doctype html><meta name="viewport" content="width=device-width, initial-scale=1">
            <meta name="theme-color" content="white">
            <style>body{margin:0;background:white;height:250vh}aside{height:25px;background:black}</style>
            <aside></aside><main>Cameras</main>
            """.utf8)) }
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let view = tab.displayWebView()
        view.scrollView.contentInsetAdjustmentBehavior = .never
        let window = try showing(view, style: .light)
        defer { window.isHidden = true; window.rootViewController = nil }
        let page = try local.url()
        guard await completedNavigation(of: tab, action: { tab.load(page) }) else { return }
        try await waitForSettledBackground(of: view)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0
        XCTAssertTrue(tab.bandColour.getRed(&r, green: &g, blue: &b, alpha: nil))
        XCTAssertEqual([r, g, b], [0, 0, 0])
        // Turning Dark Page on while a black banner already covers the top edge leaves the edges unchanged,
        // so lifting the theme-change cover must preserve the banner's band colour instead of clearing it.
        tab.toggleDarkPage()
        try await waitForUncoveredPage(view)
        XCTAssertTrue(tab.bandColour.getRed(&r, green: &g, blue: &b, alpha: nil))
        XCTAssertEqual([r, g, b], [0, 0, 0], "Lifting the Dark Page cover must not clear an unchanged band colour")
    }

    func testStatusBandTakesTheColourInsideATransparentShadowHost() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        fixture.defaults.set("Off", forKey: BrowserTab.darkPagesKey)
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let local = try LocalPageFixture { _ in ("text/html", Data("""
            <!doctype html><meta name="viewport" content="width=device-width, initial-scale=1">
            <meta name="theme-color" content="#fa320a">
            <style>body{margin:0;background:white}site-header{display:block}</style>
            <site-header><template shadowrootmode="open">
              <div style="height:55px;background:#fa320a">Movies</div>
            </template></site-header>
            """.utf8)) }
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let view = tab.displayWebView()
        let window = try showing(view)
        defer { window.isHidden = true; window.rootViewController = nil }
        let page = try local.url()
        guard await completedNavigation(of: tab, action: { tab.load(page) }) else { return }
        guard try await underHostCeiling("The page did not report its settled edges", {
            try await self.waitForSettledBackground(of: view)
        }) != nil else { return }
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0
        XCTAssertTrue(tab.bandColour.getRed(&r, green: &g, blue: &b, alpha: nil))
        XCTAssertEqual([r, g, b].map { Int(($0 * 255).rounded()) }, [250, 50, 10])
    }

    func testDarkStatusBandMatchesTheStripAboveTheSiteHeader() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        fixture.defaults.set("On", forKey: BrowserTab.darkPagesKey)
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let local = try LocalPageFixture { _ in ("text/html", Data("""
            <meta name="viewport" content="width=device-width">
            <style>body{margin:0;background:white} nav{position:sticky;top:0;background:#00478f;color:white}
            #strip{height:22px;background:black linear-gradient(white,navy) bottom/100% 6px no-repeat}
            nav:focus-within #strip{visibility:hidden}</style>
            <nav><div id="strip"></div><input type="button" value="Shop"></nav><main style="height:200vh">Photo</main>
            """.utf8)) }
        let page = try local.url()
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let view = tab.displayWebView()
        view.scrollView.contentInsetAdjustmentBehavior = .never
        let window = try showing(view)
        defer { window.isHidden = true; window.rootViewController = nil }
        let black: (UIColor) -> Bool = { colour in
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0
            return colour.getRed(&r, green: &g, blue: &b, alpha: nil) && max(r, g, b) < 0.5 / 255
        }
        try await reportBand(of: tab, at: "the strip", matching: black) {
            guard await self.completedNavigation(of: tab, action: { tab.load(page) }) else { throw CancellationError() }
        }
        let result = try await view.callAsyncJavaScript("""
            await document.fonts.ready;
            await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)));
            return [document.querySelector('#strip'), document.body].map(e => getComputedStyle(e).backgroundColor)
            """, contentWorld: .page)
        let colors = try XCTUnwrap(result as? [String])
        XCTAssertEqual(colors.first, "rgb(0, 0, 0)")
        XCTAssertNotEqual(colors.first, colors.last)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0
        XCTAssertTrue(tab.bandColour.getRed(&r, green: &g, blue: &b, alpha: nil))
        XCTAssertEqual([r, g, b], [0, 0, 0], "The band should meet the black strip without a charcoal seam")
        // Hold the document below the viewport edge while the page reports its colour.
        view.scrollView.contentOffset.y = -60
        let pull = try await view.callAsyncJavaScript("""
            await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)));
            dispatchEvent(new Event('resize'));
            await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)));
            return [scrollY, document.querySelector('#strip').getBoundingClientRect().top];
            """, contentWorld: .page)
        let offsets = try XCTUnwrap(pull as? [Double])
        XCTAssertLessThan(try XCTUnwrap(offsets.first), -1)
        XCTAssertGreaterThan(try XCTUnwrap(offsets.last), 1)
        XCTAssertTrue(tab.bandColour.getRed(&r, green: &g, blue: &b, alpha: nil))
        XCTAssertEqual([r, g, b], [0, 0, 0], "Pulling down must not replace the black strip with the body colour")
        view.scrollView.contentOffset.y = 0
        // Focus within the page needs the web view to be first responder. Taken before the load, it made an
        // iPhone set up its keyboard while WebKit launched the page's process.
        let restoreKey = makingKey(window)
        defer { restoreKey() }
        view.becomeFirstResponder()
        var focused: Any?
        try await reportBand(of: tab, at: "the focused header", matching: { !black($0) }) {
            focused = try await view.callAsyncJavaScript("""
                await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)));
                const control = document.querySelector('nav input');
                control.focus({preventScroll: true});
                if (document.activeElement !== control) throw new Error('Focus did not move');
                await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)));
                if (getComputedStyle(document.querySelector('#strip')).visibility !== 'hidden') throw new Error('Strip still present');
                return getComputedStyle(document.querySelector('nav')).backgroundColor.match(/[0-9]+/g).map(Number);
                """, contentWorld: .page)
        }
        let color = try XCTUnwrap(focused as? [Int])
        XCTAssertGreaterThan(try XCTUnwrap(color.last), 0)
        XCTAssertTrue(tab.bandColour.getRed(&r, green: &g, blue: &b, alpha: nil))
        XCTAssertEqual(b * 255, CGFloat(try XCTUnwrap(color.last)), accuracy: 1, "Focus changed the header without scrolling")
    }

    func testDarkBandUsesAVerticalEndpointOrThePageBehindAnUnsupportedGradient() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        fixture.defaults.set("On", forKey: BrowserTab.darkPagesKey)
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let local = try LocalPageFixture { path in
            let fill = path == "/" ? "linear-gradient(0deg, black, white)" : "linear-gradient(to right, navy, black)"
            return ("text/html", Data("""
                <style>body{margin:0;background:white}header{height:60px;background:red \(fill)}</style>
                <header>Shop</header>
                """.utf8))
        }
        let page = try local.url()
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let view = tab.displayWebView()
        let window = try showing(view)
        defer { window.isHidden = true; window.rootViewController = nil }
        await completedNavigation(of: tab) { tab.load(page) }
        let result = try await view.evaluateJavaScript("""
            const gradient = getComputedStyle(document.querySelector('header')).backgroundImage;
            Array.from(gradient.matchAll(/rgb[(]([0-9]+),/g), match => Number(match[1]))
            """)
        let stops = try XCTUnwrap(result as? [Int])
        XCTAssertEqual(stops.count, 2)
        XCTAssertNotEqual(stops.first, stops.last)
        var red: CGFloat = 0
        XCTAssertTrue(tab.bandColour.getRed(&red, green: nil, blue: nil, alpha: nil))
        XCTAssertEqual(red * 255, CGFloat(try XCTUnwrap(stops.last)), accuracy: 1)

        let horizontal = try local.url("/horizontal")
        await completedNavigation(of: tab) { tab.load(horizontal) }
        let backgrounds = try await view.evaluateJavaScript("""
            [document.querySelector('header'), document.body].map(e =>
              Number(getComputedStyle(e).backgroundColor.match(/[0-9]+/)[0]))
            """)
        let channels = try XCTUnwrap(backgrounds as? [Int])
        XCTAssertNotEqual(channels.first, channels.last)
        XCTAssertTrue(tab.bandColour.getRed(&red, green: nil, blue: nil, alpha: nil))
        XCTAssertEqual(red * 255, CGFloat(try XCTUnwrap(channels.last)), accuracy: 1,
                       "An opaque gradient hides the red backing colour")
    }

    /// What shows below a page with no readable colour of its own is WebKit's white only on a page that is not dark.
    func testOnlyAPageThatIsNotDarkContinuesInWhiteBelowItsEnd() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        fixture.defaults.set("Off", forKey: BrowserTab.darkPagesKey)
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let local = try LocalPageFixture { path in
            let head = switch path {
            case "/style": "<style>:root{color-scheme:dark}</style>"
            case "/meta": "<meta name='color-scheme' content='dark'>"
            // Dark Pages can recolour this page, and its floor stays a gradient Xenon cannot read.
            case "/gradient": "<style>body{background:radial-gradient(white,silver)}</style>"
            default: ""
            }
            return ("text/html", Data("<!doctype html>\(head)<p>Short</p>".utf8))
        }
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let view = tab.displayWebView()
        let window = try showing(view)
        defer { window.isHidden = true; window.rootViewController = nil }
        func floor() async throws -> UIColor? {
            try await waitForSettledBackground(of: view)
            return tab.floorColour
        }
        for (path, isDark) in [("/", false), ("/style", true), ("/meta", true), ("/gradient", false)] {
            let page = try local.url(path)
            guard await completedNavigation(of: tab, action: { tab.load(page) }) else { return }
            let shown = try await floor()
            XCTAssertEqual(shown, isDark ? nil : UIColor(red: 1, green: 1, blue: 1, alpha: 1), path)
        }
        tab.toggleDarkPage()
        let recoloured = try await floor()
        XCTAssertNil(recoloured, "A page Dark Pages recoloured must not continue in white")
    }

    func testNewFrameKeepsTheDisplayedThemeAfterADownload() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let local = try LocalPageFixture { path in
            if path == "/file.bin" { return ("application/octet-stream", Data([1, 2, 3])) }
            return ("text/html", Data("<body style='background:white'>Article</body>".utf8))
        }
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let downloads = DownloadStore(directory: fixture.directory.appending(path: "Downloads"))
        let view = tab.displayWebView()
        let window = try showing(view)
        defer { window.isHidden = true; window.rootViewController = nil }
        let page = try local.url()
        await completedNavigation(of: tab) { tab.load(page) }
        tab.toggleDarkPage()
        try await observeDownload(downloads, in: tab, returningTo: page, from: local, path: "/file.bin") {
            _ = try await view.evaluateJavaScript("location.href = '/file.bin'")
        }
        try await assertPageTools(tab, for: page)
        XCTAssertTrue(tab.isDarkPage)
        let result = try await view.callAsyncJavaScript("""
            const frame = document.createElement('iframe');
            frame.srcdoc = '<body style="background:white">Child</body>';
            const loaded = new Promise(resolve => frame.onload = resolve);
            document.body.append(frame);
            await loaded;
            await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)));
            return [window, frame.contentWindow].map(w => w.getComputedStyle(w.document.body).backgroundColor);
            """, contentWorld: .page)
        XCTAssertEqual(result as? [String], ["rgb(24, 26, 27)", "rgb(24, 26, 27)"])
    }
}
#endif
