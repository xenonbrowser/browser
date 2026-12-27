import UIKit
import WebKit
import XCTest
@testable import Xenon
import XenonCore

final class ViewportHostedTests: HostedView {
    private func showPage(buttons: String = "handle,tabs", page: LocalPageFixture? = nil,
                          size: CGSize = HostedSize.phone) async throws -> (UIWindow, WKWebView) {
        let host = try await HostedBrowser(in: self) { fixture in
            fixture.defaults.set(false, forKey: ToolbarOptions.bottomKey)
            fixture.defaults.set(buttons, forKey: ToolbarButton.key)
            fixture.defaults.set("", forKey: ToolbarButton.overflowKey)
            fixture.defaults.set(true, forKey: "xenon.toolbars.clearCamera.open")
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
        var frames = [String: CGRect]()
        var changed = ContinuousClock.now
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
            if next != frames {
                frames = next
                changed = .now
            }
            return changed.duration(to: .now) >= .milliseconds(150)
        }
        return frames
    }

    func testControlsMoveAsideFromEdgeTargetsAndReturnToTheirPlace() async throws {
        let page = try LocalPageFixture { _ in ("text/html", Data(Self.edgesHTML.utf8)) }
        let (window, web) = try await showPage(buttons: ToolbarButton.standard, page: page, size: HostedSize.padPortrait)
        let home = try await controlFrames(in: window, aside: false)
        let rects = try await web.evaluateJavaScript("""
            Object.fromEntries(Array.from(document.querySelectorAll('button'), b => {
                const r = b.getBoundingClientRect(); return [b.textContent, [r.x, r.y, r.width, r.height].map(v => v * visualViewport.scale)]
            }))
            """)
        let buttons = try XCTUnwrap(rects as? [String: [Double]])
        XCTAssertEqual(Set(buttons.keys), ["Top left", "Top right", "Bottom left", "Bottom right", "Footer"])
        // A page below the status band starts at a negative scroll offset.
        // Convert from the scroll view so the hit includes that inset.
        let targets = buttons.mapValues { rect in
            web.scrollView.convert(CGRect(x: rect[0], y: rect[1], width: rect[2], height: rect[3]), to: window.screen.coordinateSpace)
        }
        XCTAssertTrue(targets.values.contains { target in home.values.contains { $0.intersects(target) } })
        try choose("Move Aside", from: await menu("Xenon menu", in: window))
        let tabs = try XCTUnwrap(home["Tabs"])
        let aside = try await controlFrames(in: window, aside: true, home: tabs)
        XCTAssertNotEqual(home["Tabs"], aside["Tabs"])
        for (name, target) in targets.sorted(by: { $0.key < $1.key }) {
            XCTAssertFalse(aside.values.contains { $0.intersects(target) }, name)
            let point = CGPoint(x: target.midX, y: target.midY)
            let local = window.convert(point, from: window.screen.coordinateSpace)
            let hit = try XCTUnwrap(window.hitTest(local, with: nil), "\(name) at \(local) outside \(window.bounds)")
            XCTAssertTrue(hit.isDescendant(of: web), "\(name) hit \(hit)")
            try await gesture(in: window, from: point)
            try await awaitCondition("Tapped " + name) { web.title == "Tapped " + name }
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
        <p id="log" style="position:fixed;top:40%;width:100%;text-align:center">Nothing tapped</p>
        <button>Top left</button><button class="right">Top right</button>
        <button class="bottom">Bottom left</button><button class="bottom right">Bottom right</button>
        <button class="bottom center">Footer</button>
        <script>
          for (const b of document.querySelectorAll('button')) {
            b.onclick = () => document.title = document.getElementById('log').textContent = 'Tapped ' + b.textContent
          }
        </script>
        """
}
