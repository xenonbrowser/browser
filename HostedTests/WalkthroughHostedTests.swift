import SwiftUI
import WebKit
import XCTest
@testable import Xenon
import XenonCore

final class WalkthroughHostedTests: HostedView {
    func testBangExamplesShowTheTiltedAddressButton() async throws {
        let host = try await HostedBrowser(in: self)
        let window = try host.mount(BangExamples())
        let example = try await settledElement("!w northern lights, Wikipedia, wikipedia.org", in: window)
        let frame = window.convert(example.accessibilityFrame, from: window.screen.coordinateSpace)
        // The stroke leans right and the dot sits to the left of the button's center.
        let center = CGPoint(x: frame.minX + 24, y: frame.minY + BrowserLayout.addressHeight / 2)
        let points = [CGPoint(x: 2, y: -6), CGPoint(x: -2, y: -6), CGPoint(x: -2, y: 8), CGPoint(x: 2, y: 8)]
        let colors = try await windowPixels(window, at: points.map { CGPoint(x: center.x + $0.x, y: center.y + $0.y) })
        let tint = colors.map { $0.blue - $0.red }
        XCTAssertGreaterThan(tint[0] - tint[1], 60, "Expected the tilted bang stroke, got \(colors)")
        XCTAssertGreaterThan(tint[2] - tint[3], 60, "Expected the offset dot, got \(colors)")
    }

    func testReduceMotionLeavesThePracticeMenuUncovered() async throws {
        let host = try await HostedBrowser(in: self)
        let view = VStack(spacing: 20) {
            ForEach([false, true], id: \.self) { active in
                PracticeBrowser(lesson: .menu, active: active, bar: false, onRight: true,
                                hasHandle: true, recall: HiddenToolbarPreferences())
            }
        }
        .environment(\._accessibilityReduceMotion, true)
        .padding()
        .background(Color.white)
        let window = try host.mount(view)
        var buttons = [NSObject]()
        try await awaitCondition("Both practice menus laid out") {
            buttons = self.elements(in: window) { $0.accessibilityLabel == "Practice page menu" }
            return buttons.count == 2 && buttons.allSatisfy { !$0.accessibilityFrame.isEmpty }
        }
        // The active lesson should look just like the inactive one, even before the first touch.
        let points = buttons.map { window.convert($0.accessibilityActivationPoint, from: window.screen.coordinateSpace) }
        let colors = try await windowPixels(window, at: points)
        XCTAssertLessThan(abs(colors[0].red - colors[1].red) + abs(colors[0].green - colors[1].green)
            + abs(colors[0].blue - colors[1].blue), 20, "A hint covers the practice menu: \(colors)")
    }

    private let portrait = HostedVariant.fastPadPortrait

    /// Use the actual upgrade cover so Finish and Close must both return control to the workspace.
    private func highlights(_ ids: [String], variant: HostedVariant = .fastPadPortrait,
                            prepare: (UserDefaults) -> Void = { _ in }) async throws -> (HostedBrowser, UIWindow) {
        let host = try await HostedBrowser(in: self) {
            $0.defaults.set(ids, forKey: BrowserStore.Keys.pendingHighlights)
            $0.defaults.set([String](), forKey: BrowserStore.Keys.seenHighlights)
            prepare($0.defaults)
        }
        let window = try host.mount(.browser, variant: variant)
        try await awaitElement("Close What’s New", in: window)
        return (host, window)
    }

    private func dismiss(_ window: UIWindow, finishing: Bool = true) async throws {
        try await press(finishing ? "Finish What’s New" : "Close What’s New", in: window)
        try await awaitNoElement("Close What’s New", in: window)
        try await awaitCondition("Returned to browser") { window.rootViewController?.presentedViewController == nil }
    }

    func testNotificationsHighlightEditsTheSettingsDuration() async throws {
        let (host, window) = try await highlights(["notifications"])
        let name = "Banner Duration"
        try await value(name, equals: "5 seconds", in: window)
        // The separate label in this lesson has the same name as the picker.
        try choose("10 seconds", from: await menu(name, in: window, matching: { $0.accessibilityValue == "5 seconds" }))
        try await value(name, equals: "10 seconds", in: window)
        try await dismiss(window)
        try await awaitNoElement(name, in: window)
        XCTAssertEqual(host.defaults.integer(forKey: NoticeKind.durationKey), 10)
        hostedScene.dismantleWindows()
        let settings = try host.mount(.settings(.notifications), variant: portrait)
        try await value(name, equals: "10 seconds", in: settings)
        try await pick("5 seconds", from: name, in: settings)
        XCTAssertEqual(host.defaults.integer(forKey: NoticeKind.durationKey), 5)
    }

    func testScreenshotHighlightShowsThePageMenuRoute() async throws {
        let (_, window) = try await highlights(["full-page-screenshot"])
        let finish = try await awaitElement("Finish What’s New", in: window)
        let route = try XCTUnwrap(elements(in: window) {
            $0.accessibilityLabel?.range(of: "Page Menu.*More Page Tools.*Full Page Screenshot",
                                         options: .regularExpression) != nil
        }.first)
        let label = try XCTUnwrap(route.accessibilityLabel)
        XCTAssertFalse(route.accessibilityFrame.isEmpty)
        XCTAssertLessThanOrEqual(route.accessibilityFrame.maxY, finish.accessibilityFrame.minY)
        try await dismiss(window)
        try await awaitNoElement(label, in: window)
    }

    func testUnrecordedSitesHighlightPracticesWithoutChangingTheList() async throws {
        let (host, window) = try await highlights(["unrecorded-sites"])
        try await flip("Don’t Record", from: true, in: window)
        try await awaitElement("Saved to History", in: window)
        try await flip("Don’t Record", from: false, in: window)
        try await dismiss(window)
        hostedScene.dismantleWindows()
        let settings = try host.mount(.settings(.historyData), variant: portrait)
        try await press("Unrecorded Sites", in: settings)
        try await awaitElement("Website address", in: settings)
        XCTAssertNil(accessible("example.org", in: settings))
    }

    func testContextualHighlightOffersTheSharedSetting() async throws {
        let (host, window) = try await highlights(["contextual-buttons"])
        let name = "Show Contextual Buttons"
        try await flip(name, from: true, in: window)
        try await dismiss(window)
        XCTAssertEqual(host.defaults.object(forKey: ToolbarOptions.contextualKey) as? Bool, false)
        hostedScene.dismantleWindows()
        let settings = try host.mount(.settings(.toolbars), variant: portrait)
        try await press("Contextual Buttons", in: settings)
        try await flip(name, from: false, in: settings)
        XCTAssertTrue(host.defaults.bool(forKey: ToolbarOptions.contextualKey))
    }

    func testToolbarHighlightKeepsChosenActionInMore() async throws {
        let (host, window) = try await highlights(["toolbar-overflow"]) {
            $0.set(false, forKey: ToolbarOptions.bottomKey)
            $0.set("tabs,handle,share", forKey: ToolbarButton.key)
        }
        try await flip("Search", from: false, in: window)
        try await dismiss(window)
        let more = try await menu("More Toolbar Buttons", in: window)
        XCTAssertTrue(more.contains { $0.title == "Search" })
        XCTAssertTrue(host.defaults.string(forKey: ToolbarButton.overflowKey)?.split(separator: ",").contains("search") == true)
    }

    func testUpgradeHighlightsOfferIsolatedToolbarPractice() async throws {
        let (host, window) = try await highlights(["side-toolbar-editor", "hidden-toolbars"]) {
            $0.set(true, forKey: ToolbarOptions.bottomKey)
            $0.set("tabs,share", forKey: ToolbarButton.key)
        }
        let title = "Make the toolbar yours"
        try await awaitElement(title, in: window)
        let handle = try await awaitElement("Toolbar handle", in: window)
        try await gesture(in: window, from: handle.accessibilityActivationPoint, holdingUntil: "toolbar.slot.handle")
        let grip = try await settledElement("toolbar.slot.handle", in: window)
        let search = try await settledElement("toolbar.tray.search", in: window)
        try await gesture(in: window, from: search.accessibilityActivationPoint, to: grip.accessibilityActivationPoint)
        try await awaitElement("toolbar.slot.search", in: window)
        try await press("Done", in: window)
        try await awaitElement(title, in: window)
        try await dismiss(window, finishing: false)
        try await awaitNoElement(title, in: window)
        XCTAssertEqual(host.defaults.string(forKey: ToolbarButton.key), "tabs,share")
        XCTAssertTrue(host.defaults.bool(forKey: ToolbarOptions.bottomKey))
    }

    func testProfilesHighlightPracticesWithSampleProfiles() async throws {
        let host = try await HostedBrowser(in: self)
        let highlight = try XCTUnwrap(ReleaseNotes.highlights.first { $0.id == "window-profiles" })
        let window = try host.mount(.highlights([highlight]), variant: portrait)
        try await awaitElement("A profile for each window", in: window)
        try await press("Switch to Work", in: window)
        try await awaitElement("Switch to Personal", in: window)
        XCTAssertFalse(host.profiles.hasAlternatives)
        XCTAssertNil(host.browser.profile.id)
    }

    private func replay(_ name: String, query: String) async throws -> (HostedBrowser, UIWindow) {
        let host = try await HostedBrowser(in: self)
        let window = try host.mount(.settings(), variant: portrait)
        try await searchSettings(query, in: window)
        try await press(name + ", in About", in: window)
        try await awaitElement("Release Notes", in: window)
        try await press(name, in: window)
        return (host, window)
    }

    func testAboutReplaysThisReleasesHighlights() async throws {
        var unavailable = try XCTUnwrap(ReleaseNotes.highlights.first { $0.control != nil })
        unavailable.featureID = "unavailable"
        XCTAssertNil(WhatsNewSheet(highlights: [unavailable]))
        let (_, window) = try await replay("What’s New", query: "highlights")
        try await awaitElement("A new layout for Settings", in: window)
        for group in SettingsPage.groups {
            try await awaitElement(group.title, in: window)
        }
        try await press("Next", in: window)
        try await awaitElement("Bangs in One Tap", in: window)
        try await awaitElement("!w northern lights, Wikipedia, wikipedia.org", in: window)
        try await dismiss(window, finishing: false)
        try await awaitElement("Replay Walkthrough", in: window)
    }

    private func page(_ title: String, in window: UIWindow) async throws -> CGRect {
        let label = try await awaitElement(title, in: window)
        let pager = try XCTUnwrap(elements(in: window) {
            guard let scroll = $0 as? UIScrollView, scroll.contentSize.width > scroll.bounds.width else { return false }
            return self.elements(in: scroll) { $0 === label }.first != nil
        }.compactMap { $0 as? UIScrollView }.first)
        try await awaitCondition("Settled on \(title)") {
            !pager.isDragging && !pager.isDecelerating && !pager.isScrollAnimating &&
                abs(pager.contentOffset.x.truncatingRemainder(dividingBy: pager.bounds.width)) < 1
        }
        return pager.convert(pager.bounds, to: window.screen.coordinateSpace)
    }

    private func turn(_ title: String, in window: UIWindow, forward: Bool = true, tap: Bool = false) async throws {
        let frame = try await page(title, in: window)
        let y = frame.minY + frame.height * 0.18
        let left = CGPoint(x: frame.minX + frame.width * 0.12, y: y)
        let right = CGPoint(x: frame.maxX - frame.width * 0.12, y: y)
        try await gesture(in: window, from: forward ? right : left, to: tap ? nil : (forward ? left : right))
    }

    func testHighlightsPageBySwipeAndSideTap() async throws {
        for size in [HostedSize.padPortrait, HostedSize.phone] {
            let (_, window) = try await highlights([], variant: .init(size: size)) {
                $0.set("0.0.0", forKey: BrowserStore.Keys.version)
            }
            let first = "Make the toolbar yours", second = "Choose what stays visible"
            try await turn(first, in: window, tap: true)
            let tall = try await awaitElement(second, in: window)
            let tallerY = tall.accessibilityFrame.minY
            let controls = ["Close What’s New", "Back", "Next"]
            let anchors = try controls.map { try XCTUnwrap(accessible($0, in: window)).accessibilityFrame }
            let height = try await awaitElement("Edge Tab Height", in: window)
            XCTAssertLessThanOrEqual(height.accessibilityFrame.maxY, anchors[2].minY)
            try await turn(second, in: window, forward: false, tap: true)
            try await turn(first, in: window)
            try await awaitElement(second, in: window)
            try await press("Next", in: window)
            try await awaitElement("Clean Tracking Links", in: window)
            let shorter = try await awaitElement("Cleaner links", in: window)
            for (name, anchor) in zip(controls, anchors) {
                let frame = try await awaitElement(name, in: window).accessibilityFrame
                XCTAssertEqual(frame.midX, anchor.midX, accuracy: 0.01)
                XCTAssertEqual(frame.midY, anchor.midY, accuracy: 0.01)
            }
            if size == HostedSize.phone { XCTAssertGreaterThan(shorter.accessibilityFrame.minY, tallerY) }
            else { XCTAssertEqual(shorter.accessibilityFrame.minY, tallerY, accuracy: 0.01) }
            try await press("Back", in: window)
            try await turn(second, in: window, forward: false)
            try await awaitElement(first, in: window)
            try await dismiss(window, finishing: false)
            hostedScene.dismantleWindows()
        }
    }

    func testReaderHighlightSetsTheThemeForArticles() async throws {
        let (host, window) = try await highlights(["reader-appearance"])
        try await press("Sepia", in: window)
        try await control("Sepia", in: window, matching: { $0.accessibilityTraits.contains(.selected) })
        try await dismiss(window, finishing: false)
        try await awaitNoElement("Sepia", in: window)
        XCTAssertEqual(host.defaults.string(forKey: "xenon.reader.theme"), "sepia")
        hostedScene.dismantleWindows()
        let tab = host.browser.tabManager.newTab(isPrivate: true)
        tab.wantsAddressFocus = false
        try await host.load(article(), path: "/reader-auto")
        let browser = try host.mount(.browser, variant: portrait)
        try choose("Show Reader", from: await menu("Xenon menu", in: browser))
        try await awaitCondition("Private article in Reader") { tab.reader.isReader }
        try choose("Reader Appearance", from: await menu("Xenon menu", in: browser))
        let sepia = try await awaitElement("Sepia", in: browser)
        XCTAssertTrue(sepia.accessibilityTraits.contains(.selected))
    }

    func testHighlightEditPersistsInToolbarSettings() async throws {
        let (host, window) = try await highlights(["hidden-toolbars"])
        let picker = "Hidden Toolbars"
        try await value(picker, equals: "Edge Tab", in: window)
        try await pick("Address Pill", from: picker, in: window)
        try await awaitElement("Choose what stays visible", in: window)
        try await dismiss(window, finishing: false)
        try await awaitNoElement(picker, in: window)
        XCTAssertEqual(host.defaults.string(forKey: HiddenToolbars.key), "Address Pill")
        hostedScene.dismantleWindows()
        let settings = try host.mount(.settings(.toolbars), variant: portrait)
        _ = try await requireElementScrolling(picker, in: settings)
        try await value(picker, equals: "Address Pill", in: settings)
        try await pick("Edge Tab", from: picker, in: settings)
        XCTAssertEqual(host.defaults.string(forKey: HiddenToolbars.key), "Edge Tab")
    }

    private func step(_ number: Int, in window: UIWindow) async throws {
        _ = try await presentedController(UIViewController.self, in: window)
        try await commitDisplay(of: window)
        let dots = try await awaitElement("Step 1 of 8", in: window).accessibilityFrame
        let x = dots.minX + (CGFloat(number) - 0.5) * dots.width / 8
        try await gesture(in: window, from: CGPoint(x: x, y: dots.midY))
    }

    // Back also exists in the browser and in About beneath the full-screen tour.
    private func navigate(_ title: String, in window: UIWindow) async throws {
        let cover = try frontView(in: window)
        let button = try await control(title, in: cover, matching: {
            !$0.accessibilityFrame.isEmpty && $0.accessibilityTraits.contains(.button)
        })
        try await gesture(in: window, from: button.accessibilityActivationPoint)
    }

    func testWalkthroughPowerFeaturesPageOnFromYoureSet() async throws {
        let host = try await HostedBrowser(in: self) {
            $0.defaults.set(false, forKey: BrowserStore.Keys.walkthroughSeen)
            $0.defaults.set(false, forKey: ToolbarOptions.bottomKey)
            $0.defaults.set(true, forKey: ToolbarOptions.rightKey)
        }
        let window = try host.mount(.browser, variant: portrait)
        let center = window.convert(window.bounds, to: window.screen.coordinateSpace).midX
        try await step(8, in: window)
        let heading = try await awaitElement("You’re set", in: window)
        XCTAssertEqual(heading.accessibilityFrame.midX, center, accuracy: 1,
                       "A walkthrough page must not become accessible before scrolling into view")
        let explore = try await awaitElement("Explore power features", in: window)
        let invitation = try await awaitElement("Want more? See what Xenon can do for power users.", in: window)
        let frame = explore.accessibilityFrame
        XCTAssertEqual(frame.midX, invitation.accessibilityFrame.midX, accuracy: 1)
        XCTAssertTrue((0...frame.height).contains(frame.minY - invitation.accessibilityFrame.maxY))
        func explorePowerFeatures() async throws {
            try await press("Explore power features", in: window)
            // Explore inserts the extra pages first. The new heading can exist while the
            // footer still belongs to step eight of the essentials.
            let viewport = try await page("Move the buttons", in: window)
            try await awaitElement("Step 1 of 8", in: window)
            try await control("Move the buttons", in: window, matching: {
                abs($0.accessibilityFrame.midX - viewport.midX) <= 1
            })
        }
        try await explorePowerFeatures()
        try await navigate("Back", in: window)
        let returned = try await awaitElement("You’re set", in: window)
        XCTAssertEqual(returned.accessibilityFrame.midX, center, accuracy: 1,
                       "Returning to You’re set must not expose it before scrolling into view")
        try await awaitElement("Step 8 of 8", in: window)
        try await explorePowerFeatures()
        // Both the workspace and the lesson own a handle. Drag only the one in the tour.
        let cover = try frontView(in: window)
        let handle = try await control("Toolbar handle", in: cover, matching: {
            $0.accessibilityFrame.midX > center && $0.accessibilityValue?.hasPrefix("Right edge") == true
        })
        let origin = CGPoint(x: handle.accessibilityFrame.midX, y: handle.accessibilityFrame.midY)
        try await gesture(in: window, from: origin, to: CGPoint(x: origin.x - 200, y: origin.y - 20))
        let moved = try await control("Toolbar handle", in: cover, matching: {
            $0.accessibilityFrame.midX < center && $0.accessibilityFrame.midY < origin.y &&
                $0.accessibilityValue?.hasPrefix("Left edge") == true
        })
        let place = try XCTUnwrap(moved.accessibilityValue)
        XCTAssertNotNil(place.wholeMatch(of: /Left edge, \d+% down/))
        try await turn("Move the buttons", in: window)
        try await awaitElement("Bangs", in: window)
        for name in ["!w northern lights, Wikipedia, wikipedia.org", "dune !imdb, IMDb, www.imdb.com"] {
            try await awaitElement(name, in: window)
        }
        for title in ["Bangs", "Tab groups and Search Tabs", "Tab layout", "Website Settings",
                      "Lock private tabs", "Open Links in Apps"] {
            if title == "Tab groups and Search Tabs" {
                try await awaitElement("Settings → Tabs → Tab Groups", in: window)
            }
            if title == "Tab layout" { try await awaitElement("Tab Layout", in: window) }
            try await turn(title, in: window)
        }
        try await turn("Make it yours", in: window, tap: true)
        try await awaitElement("Make it yours", in: window)
        try await press("Finish walkthrough", in: window)
        try await awaitNoElement("Finish walkthrough", in: window)
        try await awaitElement("Xenon menu", in: window)
    }

    func testWalkthroughReplaysFromAboutAndEditsLiveSettings() async throws {
        let (host, window) = try await replay("Replay Walkthrough", query: "walkthrough")
        try await awaitElement("Welcome to Xenon", in: window)
        try await step(6, in: window)
        try await awaitElement("Privacy", in: window)
        let detail = try await control("Xenon blocks ads", in: window, prefix: true)
        XCTAssertTrue(detail.accessibilityLabel?.contains("declines optional cookies") == true,
                      "The Privacy introduction should explain cookie choices before the switches")
        let cookies = try await awaitElement("Answer Cookie Popups", in: window)
        XCTAssertEqual(cookies.accessibilityLabel, "Answer Cookie Popups")
        let name = "Block Ads and Trackers"
        let initial = host.browser.profile.preferences.privacy.shieldLevel != .off
        try await flip(name, from: initial, in: window)
        try await navigate("Back", in: window)
        try await awaitElement("Search Engine", in: window)
        try await navigate("Next", in: window)
        try await flip(name, from: !initial, in: window)
        try await navigate("Next", in: window)
        try await awaitElement("Dark Pages", in: window)
        try await navigate("Next", in: window)
        try await awaitElement("You’re set", in: window)
        try await press("Finish walkthrough", in: window)
        try await awaitElement("Replay Walkthrough", in: window)
    }
}
