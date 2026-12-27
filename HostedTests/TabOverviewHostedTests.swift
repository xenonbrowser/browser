import UIKit
import XCTest
@testable import Xenon
import XenonCore

final class TabOverviewHostedTests: HostedView {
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
        let row = try await control("Closed article", in: list, matching: { self.isHittable($0, in: window) })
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
        let button = try await awaitElement("New private tab", in: window)
        let point = button.accessibilityActivationPoint
        let view = try XCTUnwrap(window.hitTest(window.convert(point, from: window.screen.coordinateSpace), with: nil))
        let interaction = try XCTUnwrap(view.interactions.compactMap { $0 as? UIContextMenuInteraction }.first)
        var menu: UIMenu?
        try await gesture(in: window, from: point, whilePressed: {
            try await self.awaitCondition("New tab context menu") {
                interaction.updateVisibleMenu { menu = $0; return $0 }
                return menu != nil
            }
        })
        interaction.dismissMenu()
        let title = "Close Private Tab"
        try choose(title, from: HostedAccessibility.menuActions(in: XCTUnwrap(menu)))
        let alert = try await presentedController(UIAlertController.self, in: window)
        XCTAssertEqual(alert.title, title + "?")
        try HostedAccessibility.tap(title, in: alert)
        try await checkEmptyStack(in: window)
    }

    func testClosingTheLastTabLeavesNoTabsUntilOneIsOpened() async throws {
        let host = try await HostedBrowser(in: self)
        let tabs = host.browser.tabManager
        let window = try host.mount(.browser)
        try await awaitElement("Tabs", in: window)
        tabs.close(try XCTUnwrap(tabs.selectedTab))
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
}
