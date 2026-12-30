import UIKit
import XCTest
@testable import Xenon
import XenonCore

final class TabOverviewHostedTests: HostedView {
    private func tiledOverview() async throws -> HostedBrowser {
        let host = try await HostedBrowser(in: self) { fixture in
            fixture.defaults.set("Tiles", forKey: ToolbarOptions.tabLayoutKey)
        }
        let tabs = host.browser.tabManager
        for index in 1...11 { tabs.newTab(select: false).title = "Tile \(index)" }
        return host
    }

    private func tiles(in size: CGSize, fold: CGRect) async throws -> [CGRect] {
        let host = try await tiledOverview()
        let window = try host.mount(.overview, variant: .init(size: size), division: fold)
        let first = try await settledElement("Start Page", in: window)
        let others = elements(in: window) { $0.accessibilityLabel?.hasPrefix("Tile ") == true && $0.accessibilityTraits.contains(.button) }
        return ([first] + others).map { window.convert($0.accessibilityFrame, from: window.screen.coordinateSpace) }
            .filter { !$0.isEmpty && window.bounds.contains($0) }
    }

    func testResizingTilesReflowsWithoutRebuildingAnUnchangedCard() async throws {
        let host = try await tiledOverview()
        let tab = try XCTUnwrap(host.browser.tabManager.selectedTab)
        let window = try host.mount(.overview, variant: .init(size: HostedSize.duoOuter))
        let before = try await settledElement("Start Page", in: window).accessibilityFrame
        let count = tab.cardEvaluations
        XCTAssertGreaterThan(count, 0)
        window.frame.size = HostedSize.duoInnerLandscape
        try await settledElement("Start Page", in: window) { $0.accessibilityFrame.width != before.width }
        XCTAssertEqual(tab.cardEvaluations, count)
        tab.title = "Updated title"
        try await awaitElement("Updated title", in: window)
    }

    func testBookTilesLeaveTheFoldBetweenEqualColumns() async throws {
        let size = HostedSize.duoInnerLandscape
        let fold = CGRect(x: size.width / 2 - 20, y: 0, width: 40, height: size.height)
        let frames = try await tiles(in: size, fold: fold)
        XCTAssertFalse(frames.contains { $0.intersects(fold) }, "\(frames)")
        let left = frames.filter { $0.maxX <= fold.minX }
        XCTAssertFalse(left.isEmpty)
        XCTAssertEqual(left.count, frames.count / 2)
    }

    func testLaptopTilesLeaveTheFoldBetweenRows() async throws {
        let size = HostedSize.duoInner
        let fold = CGRect(x: 0, y: size.height / 2 - 20, width: size.width, height: 40)
        let frames = try await tiles(in: size, fold: fold)
        XCTAssertTrue(frames.contains { $0.maxY <= fold.minY })
        XCTAssertTrue(frames.contains { $0.minY >= fold.maxY })
        XCTAssertFalse(frames.contains { $0.intersects(fold) }, "\(frames)")
    }

    func testClearingATabSearchKeepsItOpen() async throws {
        let host = try await HostedBrowser(in: self)
        let window = try host.mount(.overview)
        try await press("Tab options", in: window)
        try await press("Search Tabs", in: window)
        let search = try await field(in: window) { $0.isFirstResponder }
        try await awaitElement("Start Page", in: window)
        search.insertText("nowhere")
        try await awaitNoElement("Start Page", in: window)
        try await press("Clear search", in: window)
        try await awaitElement("Start Page", in: window)
        try await control("End tab search", in: window, matching: { self.isHittable($0, in: window) })
        XCTAssertEqual(search.text, "")
    }

    func testTabOptionsConfirmOpeningAndChangingLayoutOnce() async throws {
        let key = "xenon.tabs.layout"
        let host = try await HostedBrowser(in: self) { $0.defaults.set("Stack", forKey: key) }
        let window = try host.mount(.overview)
        var taps = 0
        host.browser.haptics.output = { _ in taps += 1 }
        try await press("Tab options", in: window)
        try await awaitElement("Tiles", in: window)
        XCTAssertEqual(taps, 1)
        try await press("Tiles", in: window)
        try await awaitCondition("Tiles selected") { host.defaults.string(forKey: key) == "Tiles" }
        XCTAssertEqual(taps, 2)
    }

    private let card = "Private tab, Start Page"

    private func privateStack() async throws -> UIWindow {
        let host = try await HostedBrowser(in: self) { fixture in
            fixture.defaults.set("Stack", forKey: "xenon.tabs.layout")
        }
        host.browser.tabManager.newTab(isPrivate: true).wantsAddressFocus = false
        let window = try host.mount(.overview)
        try await awaitElement(card, in: window)
        return window
    }

    private func checkEmptyStack(in window: UIWindow) async throws {
        try await awaitNoElement(card, in: window)
        try await control("New private tab", in: window, matching: { self.isHittable($0, in: window) })
    }

    func testTabActionsCanSelectAndCloseAStackCard() async throws {
        let window = try await privateStack()
        try await press("Tab options", in: window)
        try choose("Select Tabs", from: await menu("Tab Actions", in: window))
        try await awaitElement("Selected tab actions, 0 selected", in: window)
        try await press(card, in: window)
        try choose("Close 1 Tab", from: await menu("Selected tab actions, 1 selected", in: window))
        try await checkEmptyStack(in: window)
    }

    func testClosingTheLastTabInTheListOffersItBack() async throws {
        let host = try await HostedBrowser(in: self) { fixture in
            fixture.defaults.set("Tab List", forKey: "xenon.tabs.opens")
            fixture.defaults.set(3, forKey: "xenon.notifications.undoClose.seconds")
        }
        try await host.load(article(title: "Closed article"))
        let window = try host.mount(.browser)
        try await press("Tabs", in: window)
        let sheet = try await presentedController(UIViewController.self, in: window)
        let list = try XCTUnwrap(sheet.view)
        let row = try await settledElement("Closed article", in: list, matching: { self.isHittable($0, in: window) })
        let frame = row.accessibilityFrame
        try await gesture(in: window, from: CGPoint(x: frame.maxX - 12, y: frame.midY),
                          to: CGPoint(x: frame.minX + 12, y: frame.midY))
        try await awaitCondition("List row deleted or ready for confirmation") {
            self.accessible("Closed article", in: list) == nil || self.accessible("Delete", in: list) != nil
        }
        if let delete = accessible("Delete", in: list) { XCTAssertTrue(HostedAccessibility.activate(delete)) }
        try await awaitNoElement("Closed article", in: window)
        try await control("No Tabs", in: list, matching: { self.isHittable($0, in: window) })
        let reopen = try await control("Reopen last closed tab", in: list, matching: { self.isHittable($0, in: window) })
        XCTAssertTrue(HostedAccessibility.activate(reopen))
        try await awaitCondition("List restored the closed article") {
            self.accessible("No Tabs", in: list) == nil && self.accessible("Closed article", in: list) != nil
        }
    }

    func testALongPressOnNewTabOffersToCloseThePagesTabs() async throws {
        let window = try await privateStack()
        let button = try await settledElement("New private tab", in: window)
        let actions = try await contextActions(for: button, in: window)
        let title = "Close Private Tab"
        try choose(title, from: actions)
        try await answer(title, in: window) { alert in
            XCTAssertEqual(alert.title, title + "?")
        }
        try await checkEmptyStack(in: window)
    }

    func testClosingTheLastTabLeavesNoTabsUntilOneIsOpened() async throws {
        let host = try await HostedBrowser(in: self)
        let tabs = host.browser.tabManager
        let window = try host.mount(.browser)
        try await awaitElement("Tabs", in: window)
        tabs.close(try XCTUnwrap(host.browser.tabManager.selectedTab))
        try await awaitElement("No Tabs", in: window)
        try await press("Tab options", in: window)
        try await press("Settings", in: window)
        try await awaitElement("Browser Theme", in: window)
        try await closeSettings(in: window)
        try await awaitElement("No Tabs", in: window)
        XCTAssertTrue(tabs.tabs.isEmpty)
        try await press("New tab", in: window)
        try await awaitNoElement("No Tabs", in: window)
        try await awaitElement("Address", in: window)
        XCTAssertEqual(tabs.tabs.count, 1)
    }

    func testKeyboardCommandsWorkWithNoTabInFront() async throws {
        let host = try await HostedBrowser(in: self)
        let tabs = host.browser.tabManager
        let window = try host.mount(.browser)
        try await awaitElement("Tabs", in: window)
        tabs.close(try XCTUnwrap(tabs.selectedTab))
        try await awaitElement("No Tabs", in: window)
        tabs.perform(.settings, in: nil)
        try await awaitElement("Browser Theme", in: window)
        try await closeSettings(in: window)
        try await awaitElement("No Tabs", in: window)
        tabs.perform(.newPrivateTab, in: nil)
        try await awaitCondition("the private tab") { !tabs.tabs.isEmpty }
        XCTAssertEqual(tabs.tabs.map(\.isPrivate), [true])
        try await awaitNoElement("No Tabs", in: window)
    }
}
