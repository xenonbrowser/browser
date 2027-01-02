import SwiftUI
import UIKit
import WebKit
import XCTest
@testable import Xenon
import XenonCore

final class StartPageHostedTests: HostedView {
    func testReduceMotionKeepsTheMarkStillWhenTapped() async throws {
        let host = try await HostedBrowser(in: self)
        let snow = SnowMotion()
        let window = try host.mount(StartPageMark().browserPalette(.christmas.previewingBackground)
            .environment(\.snowpack, snow)
            .environment(\._accessibilityReduceMotion, true)
            .padding(40).background(Color.black))
        let button = try await settledElement("Make Xenon sparkle", in: window)
        let bounds = window.convert(button.accessibilityFrame, from: window.screen.coordinateSpace)
        let samples = [-1.0, 1.0].map { CGPoint(x: bounds.midX + $0 * (bounds.width / 2 + 2), y: bounds.midY) }
        let before = try await windowPixels(window, at: samples)
        let tap = Date.now
        XCTAssertTrue(HostedAccessibility.activate(button))
        XCTAssertLessThan(snow.force(at: tap, orientation: .portrait).dy, 0, "The tap must still nudge the snow")
        // The mark advances only on drawn frames. Its halo must stay dark after the tap.
        for _ in 0..<6 { try await commitDisplay(of: window) }
        let after = try await windowPixels(window, at: samples)
        XCTAssertEqual(after.map(\.green), before.map(\.green), "The mark lit up: \(after)")
    }

    func testEditingAWebsiteKeepsTheStartPageGutter() async throws {
        let host = try await favorites(count: 4)
        host.defaults.set(0.0, forKey: "xenon.pill.fraction")
        try await host.load(LocalPageFixture { _ in ("text/html", Data("<title>Local</title>".utf8)) })
        let tab = try XCTUnwrap(host.browser.tabManager.selectedTab)
        let window = try host.mount(.browser)
        let rail = try await settledElement("Toolbar handle", in: window).accessibilityFrame
        _ = try await edit(tab, in: window)
        let header = try await settledElement("Customize start page", in: window).accessibilityFrame
        XCTAssertLessThanOrEqual(header.maxX, rail.minX)
    }

    func testEditingBelowWindowButtonsKeepsTheStartPageHeaderClear() async throws {
        let host = try await favorites(count: 1)
        try await host.load(LocalPageFixture { _ in ("text/html", Data("<title>Local</title>".utf8)) })
        let tab = try XCTUnwrap(host.browser.tabManager.selectedTab)
        let size = CGSize(width: 240, height: 720)
        let chrome = host.chrome(for: tab, size: size, atTop: true, windowControls: 62)
        let window = try host.mount(chrome, variant: .init(size: size))
        _ = try await edit(tab, in: window)
        let cancel = try await settledElement("Cancel", in: window).accessibilityFrame
        let header = try await settledElement("Customize start page", in: window).accessibilityFrame
        XCTAssertGreaterThanOrEqual(header.minY, cancel.maxY)
    }

    private func favorites(count: Int, first: URL? = nil) async throws -> HostedBrowser {
        try await HostedBrowser(in: self) { fixture in
            let links = (1...count).map { index in
                QuickLink(title: "Tile \(index)", address: (index == 1 ? first?.absoluteString : nil) ??
                    "https://example.test/\(index)", icon: .mark("X", colour: 0))
            }
            try fixture.write(links, key: BrowserStore.Keys.shortcuts)
            fixture.defaults.set("favorites", forKey: "xenon.start.sections")
            fixture.defaults.set("Tab Overview", forKey: "xenon.tabs.opens")
            fixture.defaults.set(false, forKey: ToolbarOptions.bottomKey)
            fixture.defaults.set(true, forKey: "xenon.pill.onRight")
            fixture.defaults.set(0.14, forKey: "xenon.pill.fraction")
            fixture.defaults.set(true, forKey: "xenon.address.startPage")
        }
    }

    func testBookKeepsGoldsRingsWithTheStartPageMark() async throws {
        let host = try await HostedBrowser(in: self) { fixture in
            fixture.defaults.set(true, forKey: "xenon.start.glow")
        }
        let tab = try XCTUnwrap(host.browser.tabManager.selectedTab)
        let view = NewTabView(tab: tab, controlsEdge: .bottom, controlsHeight: 58, paneWidth: 455.5,
                              margins: EdgeInsets(top: 0, leading: 495.5, bottom: 0, trailing: 0))
            .browserPalette(.gold.previewingBackground)
            .ignoresSafeArea()
        let window = try host.mount(view, variant: .init(size: HostedSize.duoInnerLandscape))
        let mark = try await settledElement("Make Xenon sparkle", in: window).accessibilityFrame
        // Gold darkens inside its innermost ring. Sample just outside the X on both sides.
        let samples = [mark.minX - 5, window.bounds.midX, mark.maxX + 5].map { CGPoint(x: $0, y: mark.midY) }
        let colors = try await windowPixels(window, at: samples)
        XCTAssertGreaterThan(colors[1].red, max(colors[0].red, colors[2].red),
                             "The dark center should follow the mark across the fold")
    }

    func testMovedAddressLeavesTheStartPageContentClearOfTheOldRail() async throws {
        let host = try await favorites(count: 4)
        host.defaults.set("Bottom", forKey: AddressPosition.foldedKey)
        host.defaults.set("handle,tabs,settings,share", forKey: ToolbarButton.key)
        host.defaults.set(0.0, forKey: "xenon.pill.fraction")
        let tab = try XCTUnwrap(host.browser.tabManager.selectedTab)
        tab.controlsAside = true
        let window = try host.mount(.browser, variant: .init(size: CGSize(width: 320, height: 720)))
        let menu = try await settledElement("Xenon menu", in: window).accessibilityFrame
        let mark = try await settledElement("Make Xenon sparkle", in: window).accessibilityFrame
        XCTAssertLessThanOrEqual(menu.maxY, mark.minY)
    }

    func testSmallHeaderRaisesFavoritesAndKeepsCustomizeClear() async throws {
        let host = try await favorites(count: 4)
        let original = try host.mount(.browser)
        let before = try await settledElement("Add favorite", in: original).accessibilityFrame
        hostedScene.dismantleWindows()
        host.defaults.set(true, forKey: "xenon.start.smallHeader")
        let window = try host.mount(.browser)
        let first = try await settledElement("Add favorite", in: window).accessibilityFrame
        let button = try await settledElement("Customize start page", in: window) { self.isHittable($0, in: window) }
        let mark = try await settledElement("Make Xenon sparkle", in: window).accessibilityFrame
        let frame = button.accessibilityFrame
        // The short header leaves just one control row above Favorites.
        XCTAssertLessThanOrEqual(first.minY, before.minY - 80)
        let heading = try await settledElement("Favorites", in: window) { $0.accessibilityTraits.contains(.button) }
        XCTAssertGreaterThanOrEqual(heading.accessibilityFrame.height, 44)
        XCTAssertGreaterThanOrEqual(min(mark.width, mark.height), 44)
        XCTAssertGreaterThanOrEqual(min(frame.width, frame.height), 44)
        XCTAssertFalse(frame.intersects(mark))
        XCTAssertLessThanOrEqual(max(frame.maxY, mark.maxY), first.minY)
    }

    func testTopAddressLeavesTheStartPageMarkClear() async throws {
        let host = try await HostedBrowser(in: self) { fixture in
            fixture.defaults.set("2026-12-24T12:00:00Z", forKey: "xenon.appearance.previewDate")
            for key in ["automaticHolidays", "christmas"] { fixture.defaults.set(true, forKey: "xenon.appearance." + key) }
            fixture.defaults.set("Top", forKey: "xenon.address.folded")
            fixture.defaults.set("Top", forKey: "xenon.address.open")
            fixture.defaults.set(true, forKey: "xenon.start.glow")
        }
        let window = try host.mount(.browser, variant: .init(size: HostedSize.padPortrait))
        let mark = try await settledElement("Make Xenon sparkle", in: window) { self.isHittable($0, in: window) }
        let address = try await control("Address", in: window, matching: { !$0.accessibilityFrame.isEmpty })
        XCTAssertLessThanOrEqual(address.accessibilityFrame.maxY, mark.accessibilityFrame.minY)
    }

    private func scrollFavorites(in window: UIWindow) async throws {
        let add = try await awaitElement("Add favorite", in: window)
        let scroll = try await reader(for: add, in: window)
        scroll.setContentOffset(CGPoint(x: 0, y: 90 - scroll.adjustedContentInset.top), animated: false)
    }

    private func scroll(_ tab: BrowserTab, in window: UIWindow, from before: CGRect) async throws -> CGRect {
        try await scrollFavorites(in: window)
        try await awaitCondition("The live start page scrolled") { tab.startPageOffset > 50 }
        let moved = try await settledElement("Add favorite", in: window) { $0.accessibilityFrame.midY < before.midY - 50 }
        XCTAssertNil(accessible("browser.previewGrid", in: window))
        return moved.accessibilityFrame
    }

    func testStartPageKeepsItsAlignmentWhileScrollingPastTheToolbar() async throws {
        let host = try await favorites(count: 60)
        let window = try host.mount(.browser)
        let tab = try XCTUnwrap(host.browser.tabManager.selectedTab)
        let header = try await settledElement("Customize start page", in: window).accessibilityFrame
        let before = try await settledElement("Add favorite", in: window).accessibilityFrame
        let mark = try await control("Make Xenon sparkle", in: window, matching: { self.isHittable($0, in: window) })
        XCTAssertTrue(HostedAccessibility.activate(mark))
        let after = try await settledElement("Customize start page", in: window).accessibilityFrame
        XCTAssertEqual(after, header)
        func checkPosition() async throws {
            let frame = try await settledElement("Add favorite", in: window).accessibilityFrame
            XCTAssertEqual(frame, before)
        }
        try await checkPosition()
        _ = try await edit(tab, in: window)
        try await checkPosition()
        try await press("Cancel", in: window)
        try await awaitCondition("Address dismissed") { !tab.editingAddress }
        try await checkPosition()
        let moved = try await scroll(tab, in: window, from: before)
        let scrolled = try await settledElement("Customize start page", in: window).accessibilityFrame
        XCTAssertEqual(scrolled.midX, header.midX, accuracy: 1)
        XCTAssertEqual(moved.midX, before.midX, accuracy: 1)
    }

    func testReturningFromTheNextTabKeepsTheStartPagePosition() async throws {
        let host = try await favorites(count: 60)
        let window = try host.mount(.browser)
        let tabs = host.browser.tabManager
        let original = try XCTUnwrap(tabs.selectedTab)
        let top = try await settledElement("Add favorite", in: window).accessibilityFrame
        let moved = try await scroll(original, in: window, from: top)
        try choose("New Tab", from: await menu("Xenon menu", in: window, submenu: "Tab Actions"))
        try await press("Cancel", in: window)
        XCTAssertFalse(tabs.selectedTab === original)
        let fresh = try await settledElement("Add favorite", in: window).accessibilityFrame
        XCTAssertEqual(fresh.midY, top.midY, accuracy: 1)
        try await press("Tabs", in: window)
        try await press("Close Start Page", in: window)
        try await press("Start Page", in: window)
        try await awaitNoElement("browser.previewGrid", in: window)
        XCTAssertTrue(tabs.selectedTab === original)
        let restored = try await settledElement("Add favorite", in: window).accessibilityFrame
        XCTAssertEqual(restored.midY, moved.midY, accuracy: 1)
    }

    func testBookRestoresFavoritesIndependentlyWhenTheTabReturns() async throws {
        let host = try await favorites(count: 40)
        host.defaults.set("favorites,bookmarks", forKey: StartSection.key)
        host.browser.library.toggleBookmark("Atlas", try XCTUnwrap(URL(string: "https://atlas.test")))
        let tab = try XCTUnwrap(host.browser.tabManager.selectedTab)
        func mountPage() throws -> UIWindow {
            let left = EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 495.5)
            let right = EdgeInsets(top: 0, leading: 495.5, bottom: 0, trailing: 0)
            let page = NewTabView(tab: tab, controlsEdge: .bottom, controlsHeight: 58, paneWidth: 455.5, margins: right)
                .environment(\.startPageRegions, (favorites: left, lists: right))
            return try host.mount(page, variant: .init(size: HostedSize.duoInnerLandscape))
        }
        let window = try mountPage()
        let before = try await settledElement("Add favorite", in: window).accessibilityFrame
        XCTAssertLessThan(before.maxX, window.bounds.midX)
        try await scrollFavorites(in: window)
        let moved = try await settledElement("Add favorite", in: window) { $0.accessibilityFrame.midY < before.midY - 50 }
            .accessibilityFrame
        XCTAssertEqual(tab.startPageOffset, 0, accuracy: 1)
        // BrowserPage recreates the page by tab ID when a different tab comes to the front.
        window.rootViewController = nil
        let restored = try await settledElement("Add favorite", in: mountPage()).accessibilityFrame
        XCTAssertEqual(restored.midY, moved.midY, accuracy: 1)
    }

    @Observable final class FoldPosture { var laptop = true }

    /// The live start page of an upright inner display, which BrowserRootView divides while the Duo stands like a laptop.
    private struct FoldingStartPage: View {
        let tab: BrowserTab
        let posture: FoldPosture
        static let upper = EdgeInsets(top: 0, leading: 0, bottom: 456, trailing: 0)
        static let lower = EdgeInsets(top: 495, leading: 0, bottom: 0, trailing: 0)

        var body: some View {
            // BrowserRootView passes the top inset through so the header clears the status bar.
            GeometryReader { proxy in
                NewTabView(tab: tab, controlsEdge: .bottom, controlsHeight: 58,
                           topInset: proxy.safeAreaInsets.top, paneWidth: HostedSize.duoInner.width,
                           margins: posture.laptop ? Self.lower : EdgeInsets())
                    .environment(\.startPageRegions, posture.laptop ? (favorites: Self.upper, lists: Self.lower) : nil)
                    // BrowserRootView animates its layout when a fold arrives.
                    .transaction(value: posture.laptop) { $0.animation = .spring(.browser) }
            }
        }
    }

    /// A start page with three Favorites and a bookmark, at rest on a Duo that stands like a laptop.
    private func foldingStartPage(sections: String) async throws -> (window: UIWindow, posture: FoldPosture) {
        let host = try await favorites(count: 3)
        host.defaults.set(sections, forKey: StartSection.key)
        host.browser.library.toggleBookmark("Atlas", try XCTUnwrap(URL(string: "https://atlas.test")))
        let tab = try XCTUnwrap(host.browser.tabManager.selectedTab), posture = FoldPosture()
        let window = try host.mount(FoldingStartPage(tab: tab, posture: posture), variant: .init(size: HostedSize.duoInner))
        try await settledElement("Bookmarks", in: window) { $0.accessibilityFrame.minY > FoldingStartPage.lower.top }
        return (window, posture)
    }

    private typealias Pixels = [(red: Int, green: Int, blue: Int)]

    private func drawnPixels(of window: UIWindow) async throws -> Pixels {
        try await commitDisplay(of: window)
        let image = try windowImage(window)
        return try pixels(width: image.width, height: image.height) { $0.draw(image, in: window.bounds) }
    }

    private func differences(_ page: Pixels, _ other: Pixels, in range: Range<Int>) -> Int {
        range.count { max(abs(page[$0].red - other[$0].red), abs(page[$0].green - other[$0].green),
                          abs(page[$0].blue - other[$0].blue)) > 24 }
    }

    /// Moves the hinge and checks each frame until the lists rest in the new posture, or for `limit` frames.
    private func turn(_ posture: FoldPosture, toLaptop laptop: Bool, in window: UIWindow, limit: Int = .max,
                      checking check: (Pixels) -> Void) async throws {
        let viewports = { self.elements(in: window) { $0 is UIScrollView }.compactMap { ($0 as? UIScrollView)?.bounds.height } }
        let before = viewports()
        // iOS lays the window out for a new fold inside an animation of its own, which Reduce Motion leaves running.
        UIView.animate(withDuration: 0.5) {
            posture.laptop = laptop
            window.rootViewController?.view.setNeedsLayout()
            window.layoutIfNeeded()
            XCTAssertEqual(viewports(), before, "iOS would slide the page's scroll views with both copies in them")
        }
        var stillness = Stillness<CGFloat>(), drawn = 0
        let deadline = ContinuousClock.now + .seconds(15)
        while drawn < limit {
            check(try await drawnPixels(of: window))
            drawn += 1
            let top = accessible("Bookmarks", in: window)?.accessibilityFrame.minY ?? 0
            if stillness.settles(at: top), (top > FoldingStartPage.lower.top) == laptop { return }
            _ = try XCTUnwrap(ContinuousClock.now < deadline ? true : nil, "Bookmarks never came to rest")
        }
    }

    func testFavoritesStayInOnePieceWhileTheDuoStraightensAndBends() async throws {
        let (window, posture) = try await foldingStartPage(sections: "favorites,bookmarks")
        let customize = try await settledElement("Customize start page", in: window).accessibilityFrame
        XCTAssertGreaterThanOrEqual(customize.minY, window.safeAreaInsets.top)
        let tile = try await settledElement("Tile 2", in: window).accessibilityFrame
        let rest = try await drawnPixels(of: window), width = Int(window.bounds.width)
        // The logo, Customize and Favorites stand in the same place in both postures.
        let lead = 0..<Int(tile.maxY) * width
        let icon = rest[(Int(tile.minY) + 8) * width + Int(tile.midX)]
        // Turn back once on the way, as a hinge does when it moves past the fold and returns.
        for (laptop, limit) in [(false, Int.max), (true, .max), (false, 3), (true, .max)] {
            var changed = 0, copies = 0
            try await turn(posture, toLaptop: laptop, in: window, limit: limit) { page in
                changed = max(changed, differences(page, rest, in: lead))
                let below = stride(from: lead.upperBound + Int(tile.midX), to: page.count, by: width).map { page[$0] }
                copies = max(copies, below.count - differences(below, below.map { _ in icon }, in: below.indices))
            }
            XCTAssertLessThan(changed, 200, "Pixels of the logo and Favorites changed on the way to \(laptop ? "laptop" : "upright")")
            XCTAssertEqual(copies, 0, "Rows below Favorites showed a second Tile 2 on the way to \(laptop ? "laptop" : "upright")")
        }
    }

    func testSectionsThatWouldCrossChangePlacesAtOnceAsTheDuoStraightens() async throws {
        let (window, posture) = try await foldingStartPage(sections: "bookmarks,favorites")
        let laptop = try await drawnPixels(of: window)
        var frames: [Pixels] = []
        try await turn(posture, toLaptop: false, in: window) { frames.append($0) }
        let upright = try XCTUnwrap(frames.last)
        XCTAssertGreaterThan(differences(laptop, upright, in: laptop.indices), 200)
        let between = frames.count { min(differences($0, laptop, in: $0.indices), differences($0, upright, in: $0.indices)) > 200 }
        XCTAssertEqual(between, 0, "Frames showed Bookmarks and Favorites on their way past each other")
    }

    func testTheStartPageStaysInUseWhileTheAddressHasTheKeyboard() async throws {
        let host = try await HostedBrowser(in: self)
        let tab = host.browser.tabManager.newTab(isPrivate: true)
        let window = try host.mount(.browser, variant: .init(usesLocalKeyboard: false))
        try await control("Address, Private Browsing", in: window, matching: { ($0 as? UIResponder)?.isFirstResponder == true })
        let add = try await settledElement("Add favorite", in: window) { self.isHittable($0, in: window) }
        XCTAssertTrue(tab.editingAddress)
        try await gesture(in: window, from: add.accessibilityActivationPoint)
        try await awaitElement("URL", in: window)
    }

    func testOpeningAFavoriteEndsAddressEditing() async throws {
        let page = try article()
        defer { withExtendedLifetime(page) {} }
        let host = try await favorites(count: 1, first: page.url())
        let window = try host.mount(.browser)
        let tab = try XCTUnwrap(host.browser.tabManager.selectedTab)
        for _ in 0..<2 {
            let address = try await edit(tab, in: window)
            let tile = try await settledElement("Tile 1", in: window) { self.isHittable($0, in: window) }
            let response = page.nextResponse(for: "/")
            XCTAssertTrue(HostedAccessibility.activate(tile))
            await fulfillment(of: [response], timeout: 15)
            try await awaitCondition("Favorite opened and address stopped editing") {
                !address.isFirstResponder && !tab.editingAddress && address.text == "127.0.0.1" &&
                    tab.loadedWebView?.window === window && tab.loadedWebView?.isLoading == false
            }
            try await checkArticle(in: tab)
        }
    }

    func testSwitchingCollectionsEndsFavoriteReordering() async throws {
        let host = try await favorites(count: 2)
        let window = try host.mount(.browser)
        try await press("Favorites", in: window)
        try await press("Reorder Favorites", in: window)
        try await awaitElement("Done Reordering", in: window)
        try await press("Bookmarks", in: window)
        try await awaitElement("Bookmark options", in: window)
        try await press("Favorites", in: window)
        try await awaitElement("Reorder Favorites", in: window)
    }
}
