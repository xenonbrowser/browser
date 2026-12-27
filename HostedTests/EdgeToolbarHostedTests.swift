import UIKit
import WebKit
import XCTest
@testable import Xenon
import XenonCore

final class EdgeToolbarHostedTests: HostedView {
    private let portrait = HostedVariant(size: HostedSize.padPortrait)
    private let fullRail = "tabs,handle,share,reload,bookmarks,newTab,find,newPrivateTab,history"

    // Mount the browser so both editors, the menu and Reader use the same ToolbarOrderStore.
    private func browser(_ buttons: String = "handle,tabs,settings", more: String = "",
                         tester: Bool = false, prepare: (UserDefaults) -> Void = { _ in }) async throws -> HostedBrowser {
        let host = try await HostedBrowser(in: self, feedbackPreview: tester ? FeedbackPreview() : nil) { fixture in
            let defaults = fixture.defaults
            defaults.set(false, forKey: ToolbarOptions.bottomKey)
            defaults.set(buttons, forKey: ToolbarButton.key)
            defaults.set(more, forKey: ToolbarButton.overflowKey)
            defaults.set(true, forKey: BrowserStore.Keys.feedbackTipSeen)
            defaults.set("Off", forKey: BrowserTab.darkPagesKey)
            prepare(defaults)
        }
        if tester { host.profiles.markTestFlight() }
        return host
    }

    private func switcher() async throws -> (HostedBrowser, UIWindow) {
        let host = try await browser("backForward,handle,share,profiles,tabs")
        host.profiles.create(name: "Work")
        let window = try host.mount(.browser, variant: portrait)
        try await value("Switch Profile", equals: "Default", in: window)
        try await press("Switch Profile", in: window)
        try await awaitElement("Profile settings", in: window)
        return (host, window)
    }

    func testFirstAddressLoadsAfterSwitchingIntoAProfile() async throws {
        let (host, window) = try await switcher()
        let page = try article()
        let url = try page.url()
        try await press("Switch to Work", in: window)
        try await value("Switch Profile", equals: "Work", in: window)
        let tab = try XCTUnwrap(host.browser.tabManager.selectedTab)
        let address = try await control("Address", in: window, matching: { $0 is UITextView })
        let input = try XCTUnwrap(address as? UITextView)
        XCTAssertTrue(input.becomeFirstResponder())
        try await commitDisplay(of: window)
        input.insertText(url.absoluteString)
        try await awaitCondition("First address entered") { input.text == url.absoluteString }
        guard await completedNavigation(of: tab, action: { input.insertText("\n") }) else { return }
        XCTAssertIdentical(host.browser.tabManager.selectedTab, tab)
        XCTAssertIdentical(tab.loadedWebView?.window, window)
        try await checkArticle(in: tab)
        try await awaitCondition("Address dismissed") { !input.isFirstResponder }
        try await press("Switch Profile", in: window)
        try await awaitElement("Switch to Default", in: window)
    }

    func testProfileGearOpensProfileSettingsAndRemovalUsesTheToolbar() async throws {
        let (_, window) = try await switcher()
        try await press("Profile settings", in: window)
        try await press("Edit Work", in: window)
        let bar = try await navigationBar("Edit Profile", in: window)
        let toolbar = try XCTUnwrap((bar.delegate as? UINavigationController)?.toolbar)
        let remove = try await settledElement("Remove Work", in: window)
        let bounds = toolbar.convert(toolbar.bounds, to: window.screen.coordinateSpace)
        XCTAssertTrue(bounds.contains(remove.accessibilityActivationPoint), "Removal belongs in the editor toolbar")
        XCTAssertTrue(HostedAccessibility.activate(remove))
        try await answer("Remove from This Device", in: window)
        try await awaitNoElement("Remove Work", in: window)
        try await awaitNoElement("Edit Work", in: window)
        try await awaitElement("Edit Default", in: window)
    }

    private func edit(_ window: UIWindow) async throws {
        let handle = try await settledElement("Toolbar handle", in: window)
        try await gesture(in: window, from: handle.accessibilityActivationPoint, holdingUntil: "toolbar.slot.handle")
        try await settledElement("toolbar.slot.handle", in: window)
    }

    private func selected(_ name: String, in window: UIWindow) async throws -> CGRect {
        try await settledElement(name, in: window) { $0.accessibilityTraits.contains(.selected) }.accessibilityFrame
    }

    func testEditingInReaderShowsTheUsualButtonsAndMore() async throws {
        let host = try await browser("tabs,handle,reader,share,reload,bookmarks,find,newTab,history", more: "settings")
        host.browser.tabManager.newTab(isPrivate: true).wantsAddressFocus = false
        try await host.load(article(), path: "/reader-auto")
        let window = try host.mount(.browser, variant: portrait)
        try await awaitElement("New Tab", in: window)
        try choose("Show Reader", from: await menu("Xenon menu", in: window))
        try await awaitElement("Reader Appearance", in: window)
        try await edit(window)
        try await awaitElement("toolbar.slot.reader", in: window)
        try await awaitElement("toolbar.slot.newTab", in: window)
        try await awaitElement("toolbar.slot.more", in: window)
        XCTAssertNil(accessible("toolbar.slot.history", in: window))
        try await press("Done", in: window)
        try await awaitElement("Reader Appearance", in: window)
        try await awaitNoElement("New Tab", in: window)
    }

    func testKeepAnExtraButtonInMoreFromTheHandle() async throws {
        let host = try await browser("backForward,handle,share,tabs,reload,find,newTab,history")
        let window = try host.mount(.browser, variant: portrait)
        try await edit(window)
        try await press("More", in: window)
        let search = "toolbar.more.search", history = "toolbar.more.history"
        let hint = try await control("Tap a button to keep", in: window, prefix: true)
        let tile = try await settledElement(search, in: window)
        XCTAssertLessThanOrEqual(hint.accessibilityFrame.maxY, tile.accessibilityFrame.minY)
        XCTAssertNil(accessible(history, in: window))
        try await press(search, in: window)
        let displaced = try await selected(history, in: window)
        let kept = try await selected(search, in: window)
        XCTAssertEqual(displaced.midY, kept.midY, accuracy: 1)
        XCTAssertLessThan(displaced.midX, kept.midX)
        try await press("Toolbar", in: window)
        try await awaitElement("toolbar.slot.more", in: window)
        XCTAssertNil(accessible("toolbar.tray.history", in: window))
        try await press("Done", in: window)
        try choose("Search", from: await menu("More Toolbar Buttons", in: window))
        try await control("Address", in: window, matching: { ($0 as? UIResponder)?.isFirstResponder == true })
    }

    func testSavedOverflowOpensItsToolbarAction() async throws {
        let host = try await browser(fullRail, more: "settings")
        let window = try host.mount(.browser, variant: portrait)
        try await awaitElement("More Toolbar Buttons", in: window)
        XCTAssertNil(accessible("History", in: window))
        try await edit(window)
        XCTAssertNil(accessible("toolbar.slot.history", in: window))
        try await press("toolbar.slot.more", in: window)
        _ = try await selected("toolbar.more.history", in: window)
        try await press("Done", in: window)
        let actions = try await menu("More Toolbar Buttons", in: window)
        XCTAssertTrue(actions.contains { $0.title == "History" })
        try choose("Settings", from: actions)
        try await awaitElement("Search Settings", in: window)
    }

    func testShortEditingRailScrollsToTheLastButton() async throws {
        let host = try await browser(fullRail)
        let window = try host.mount(.browser, variant: .init(size: HostedSize.phoneLandscape))
        try await edit(window)
        let middle = try await awaitElement("toolbar.slot.bookmarks", in: window)
        XCTAssertNil(accessible("toolbar.slot.history", in: window))
        let last = "toolbar.slot.more"
        let more = try await settledElement(last, in: window)
        if !isHittable(more, in: window) {
            let rail = try reader(for: middle, in: window)
            XCTAssertTrue(rail.isScrollEnabled)
            XCTAssertGreaterThan(rail.contentSize.height, rail.bounds.height)
            rail.scrollRectToVisible(rail.convert(more.accessibilityFrame, from: window.screen.coordinateSpace), animated: false)
            try await commitDisplay(of: window)
        }
        let target = try await control(last, in: window, matching: { self.isHittable($0, in: window) })
        XCTAssertTrue(HostedAccessibility.activate(target))
        _ = try await selected("More", in: window)
    }

    func testTapToAddAndRemoveToolbarButton() async throws {
        let host = try await browser("handle,tabs")
        let window = try host.mount(.browser, variant: portrait)
        try await edit(window)
        let tile = "toolbar.tray.search", slot = "toolbar.slot.search"
        try await press(tile, in: window)
        let added = try await settledElement(slot, in: window)
        let tabs = try await awaitElement("toolbar.slot.tabs", in: window)
        XCTAssertGreaterThan(added.accessibilityFrame.midY, tabs.accessibilityFrame.midY)
        try await awaitNoElement(tile, in: window)
        try await press(slot, in: window)
        try await awaitElement(tile, in: window)
        try await awaitNoElement(slot, in: window)
    }

    private func lockedFeedback(_ name: String, in window: UIWindow, settings: Bool) async throws -> NSObject {
        let root = try frontView(in: window)
        let button = try await settledElement(name, in: root) { $0.accessibilityTraits.contains(.notEnabled) }
        XCTAssertEqual(button.accessibilityLabel, "Send Feedback")
        let explanation = "You can’t remove Send Feedback from the toolbar in TestFlight builds."
        // Tap the help overlay at the center of the disabled row, away from its reorder grip.
        let frame = button.accessibilityFrame
        let center = CGPoint(x: frame.midX, y: frame.midY)
        try await gesture(in: window, from: center)
        try await awaitElement(explanation, in: window)
        try await awaitElement("Close help", in: window)
        if settings {
            try await gesture(in: window, from: center)
        } else {
            try await press("Close help", in: window)
        }
        try await awaitNoElement(explanation, in: window)
        return try await settledElement(name, in: root)
    }

    func testTestFlightFeedbackStaysLockedInBothToolbarEditors() async throws {
        let host = try await browser("handle,tabs", more: "feedback", tester: true)
        let window = try host.mount(.browser, variant: portrait)
        try await awaitElement("Send Feedback", in: window)
        try await edit(window)
        let name = "toolbar.slot.feedback"
        let slot = try await lockedFeedback(name, in: window, settings: false)
        let tabs = try await settledElement("toolbar.slot.tabs", in: window)
        let destination = tabs.accessibilityFrame
        let movingUp = slot.accessibilityFrame.midY > destination.midY
        try await gesture(in: window, from: slot.accessibilityActivationPoint, to: tabs.accessibilityActivationPoint)
        try await settledElement(name, in: window) { destination.contains($0.accessibilityActivationPoint) }
        try await press("Toolbar Settings", in: window)
        let firstPair = movingUp ? "Handle, Send Feedback" : "Handle, Show Tabs"
        try await navigationBar("Toolbars", in: window)
        let preview = try await settledElement("Toolbar preview", in: window)
        let summary = try XCTUnwrap(preview.accessibilityValue)
        XCTAssertTrue(summary.contains(firstPair), summary)
        try await press("Toolbar Buttons", in: window)
        let bar = try await navigationBar("Toolbar Buttons", in: window)
        let navigation = try XCTUnwrap(bar.delegate as? UINavigationController)
        try await awaitCondition("Toolbar buttons presented") { navigation.transitionCoordinator == nil }
        try await commitDisplay(of: window)
        _ = try await lockedFeedback("Send Feedback", in: window, settings: true)
    }

    // MARK: - Feedback attachments

    private func report(in window: UIWindow) async throws {
        try await press("Send Feedback", in: window)
        try await press("This Page", in: window)
        try await navigationBar("Report a Problem", in: window)
        try await awaitElement("Screenshots 0/3", in: window)
    }

    private func capture(_ choice: String, in window: UIWindow) async throws {
        try await press("Attach Current Page Screenshot", in: window)
        try await answer(choice, in: window) { alert in
            for option in ["Current View", "Whole Page"] {
                XCTAssertTrue(alert.actions.contains { $0.title == option && $0.isEnabled })
            }
            XCTAssertNotNil(self.accessible("Screenshots 0/3", in: window))
        }
        try await awaitElement("Screenshots 1/3", in: window)
    }

    func testWholePageReportOfAPanelPageSaysOnlyTheVisibleAreaWasCaptured() async throws {
        let host = try await browser(tester: true)
        try await host.load(.panel(fixed: true))
        let window = try host.mount(.browser, variant: portrait)
        try await report(in: window)
        try await capture("Whole Page", in: window)
        let note = "This page scrolls inside a panel, so only the visible area was captured."
        try await awaitElement(note, in: window)
        try await press("Remove screenshot", in: window)
        try await awaitNoElement(note, in: window)
        try await awaitElement("Screenshots 0/3", in: window)
    }

    private func checkPaint(in window: UIWindow, blue: Bool = false,
                            file: StaticString = #filePath, line: UInt = #line) async throws {
        let center = CGPoint(x: window.bounds.midX, y: window.bounds.midY)
        let pixel = try await windowPixels(window, at: [center])[0]
        XCTAssertLessThan(pixel.red, 100, file: file, line: line)
        XCTAssertGreaterThan(blue ? pixel.blue : pixel.green, 180, file: file, line: line)
        XCTAssertLessThan(blue ? pixel.green : pixel.blue, 100, file: file, line: line)
    }

    func testPageReportAttachesAndRemovesTheCurrentScreenshot() async throws {
        let host = try await browser(tester: true)
        let page = try LocalPageFixture { _ in
            ("text/html", Data("""
                <!doctype html><meta name="viewport" content="width=device-width">
                <body style="background:white;margin:0"><button style="position:fixed;top:25%;left:35%"
                onclick="document.body.style.background='lime'">Paint page</button>
                <div style="height:100vh"></div><div style="height:200vh;background:blue"></div>
                """.utf8))
        }
        try await host.load(page)
        let window = try host.mount(.browser, variant: portrait)
        let view = try XCTUnwrap(host.browser.tabManager.selectedTab?.loadedWebView)
        try await settledElement("Send Feedback", in: window)
        let painted = try await underHostCeiling("Paint page") {
            try await view.callAsyncJavaScript("""
                document.querySelector('button').click();
                await new Promise(requestAnimationFrame);
                await new Promise(requestAnimationFrame);
                return getComputedStyle(document.body).backgroundColor;
                """, contentWorld: .page) as? String ?? ""
        }
        XCTAssertEqual(painted, "rgb(0, 255, 0)")
        try await checkPaint(in: window)
        try await report(in: window)
        try await capture("Current View", in: window)
        try await press("View screenshot", in: window)
        try await settledElement("Attached screenshot", in: window)
        try await checkPaint(in: window)
        try await press("Done", in: window)
        try await awaitNoElement("Attached screenshot", in: window)
        try await press("Remove screenshot", in: window)
        try await awaitElement("Screenshots 0/3", in: window)
        try await capture("Whole Page", in: window)
        try await press("View screenshot", in: window)
        try await settledElement("Attached screenshot", in: window)
        try await checkPaint(in: window, blue: true)
    }

    func testPastedImagesAttachToTheReportUpToTheLimit() async throws {
        let host = try await browser(tester: true)
        let window = try host.mount(.browser, variant: portrait)
        try await report(in: window)
        let field = try await control("feedback.message", in: window, matching: { ($0 as? UITextView)?.isEditable == true })
        let message = try XCTUnwrap(field as? UITextView)
        XCTAssertTrue(message.becomeFirstResponder())
        let clipboard = UIPasteboard.general
        clipboard.string = "Pasted words"
        var written = clipboard.changeCount
        defer { if clipboard.changeCount == written { clipboard.items = [] } }
        message.paste(nil)
        try await value("feedback.message", equals: "Pasted words", in: window)
        XCTAssertNotNil(accessible("Screenshots 0/3", in: window))
        let image = UIGraphicsImageRenderer(size: CGSize(width: 60, height: 60)).image { context in
            UIColor.systemGreen.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 60, height: 60))
        }
        clipboard.images = [image]
        written = clipboard.changeCount
        message.paste(nil)
        try await awaitElement("Screenshots 1/3", in: window)
        try await awaitElement("View screenshot", in: window)
        XCTAssertEqual(message.text, "Pasted words")
        clipboard.images = [image, image, image]
        written = clipboard.changeCount
        message.paste(nil)
        try await awaitElement("Screenshots 3/3", in: window)
        try await awaitElement("Attach up to 3 images.", in: window)
        XCTAssertEqual(message.text, "Pasted words")
    }

    // MARK: - A site's fixed controls under the browser chrome

    private func site(bottom: Bool = false, right: Bool = false, fraction: Double = 1,
                      pill: Bool = false, top: Bool = false) async throws -> (UIWindow, WKWebView) {
        let host = try await browser { defaults in
            defaults.set(bottom, forKey: ToolbarOptions.bottomKey)
            defaults.set(false, forKey: ToolbarOptions.besideKey)
            defaults.set(false, forKey: ToolbarOptions.contextualKey)
            defaults.set(right, forKey: ToolbarOptions.rightKey)
            defaults.set(fraction, forKey: "xenon.pill.fraction")
            defaults.set(pill ? "Address Pill" : "Edge Tab", forKey: HiddenToolbars.key)
            defaults.set(top ? "Top" : "Bottom", forKey: AddressPosition.openKey)
            defaults.set(top ? "Top" : "Bottom", forKey: AddressPosition.foldedKey)
        }
        let page = try LocalPageFixture { _ in
            ("text/html", Data("""
                <!doctype html><meta name="viewport" content="width=device-width,initial-scale=1">
                <main style="height:400vh;padding-top:20vh">Long article<i id="vh" style="position:absolute;height:100vh"></i></main>
                <script>\(LocalPageFixture.siteBars)</script>
                """.utf8))
        }
        let tab = host.browser.tabManager.newTab(isPrivate: true)
        tab.wantsAddressFocus = false
        try await host.load(page, path: "/tabbar")
        let window = try host.mount(.browser, variant: top ? .init(size: HostedSize.padLandscape) : portrait)
        let view = try XCTUnwrap(tab.loadedWebView)
        try await awaitCondition("Private page mounted") { view.window === window && !view.bounds.isEmpty }
        try await settledElement("Tabs", in: window)
        if top {
            try await awaitCondition("WebKit reported the site's fixed header") { tab.pinsItsTop && tab.topBar > 0 }
        }
        return (window, view)
    }

    private let address = "Address, Private Browsing"

    // Convert CSS document coordinates through the actual scroll view, including its top inset.
    // Re-read DOM geometry until the site's bar has followed the browser's final layout.
    private func frame(_ name: String, in view: WKWebView, matching ready: @escaping (CGRect) -> Bool = { _ in true },
                       file: StaticString = #filePath, line: UInt = #line) async throws -> CGRect {
        let screen = try XCTUnwrap(view.window).screen.coordinateSpace
        let script = """
            const button = [...document.querySelectorAll('button')].find(b => b.textContent === name);
            const r = button.getBoundingClientRect(), scale = visualViewport.scale;
            return [r.x + scrollX, r.y + scrollY, r.width, r.height].map(n => n * scale);
            """
        var pending = false
        var result: Result<CGRect, Error>?
        try await awaitCondition("Site button \(name) in position", file: file, line: line) {
            if result != nil { return true }
            if !pending {
                pending = true
                view.callAsyncJavaScript(script, arguments: ["name": name], in: nil, in: .page) { reply in
                    pending = false
                    if case let .failure(error) = reply { result = .failure(error); return }
                    guard case let .success(value) = reply, let r = value as? [Double], r.count == 4 else { return }
                    let rect = CGRect(x: r[0], y: r[1], width: r[2], height: r[3])
                    let frame = view.scrollView.convert(rect, to: screen)
                    if !frame.isEmpty && ready(frame) { result = .success(frame) }
                }
            }
            return false
        }
        return try XCTUnwrap(result).get()
    }

    private func tapSiteButtons(in view: WKWebView, names: [String] = ["Shop", "Deals", "Account"]) async throws {
        let window = try XCTUnwrap(view.window)
        for name in names {
            let button = try await frame(name, in: view)
            let point = CGPoint(x: button.midX, y: button.midY)
            let hit = try XCTUnwrap(window.hitTest(window.convert(point, from: window.screen.coordinateSpace), with: nil))
            XCTAssertTrue(hit.isDescendant(of: view), "\(name) is covered")
            try await gesture(in: window, from: point)
            let tapped = try await underHostCeiling("Tap on \(name)") {
                try await view.callAsyncJavaScript("""
                    const output = document.getElementById('chose'), end = performance.now() + 5000;
                    while (output.textContent !== 'Chose ' + name && performance.now() < end)
                        await new Promise(requestAnimationFrame);
                    return output.textContent;
                    """, arguments: ["name": name], contentWorld: .page) as? String ?? ""
            }
            XCTAssertEqual(tapped, "Chose " + name)
        }
    }

    private func checkLift(in view: WKWebView, bottom: Bool = false) async throws {
        let window = try XCTUnwrap(view.window)
        let field = try await awaitElement(address, in: window).accessibilityFrame
        let deals = try await frame("Deals", in: view) { $0.maxY <= field.minY }
        XCTAssertLessThan(deals.minX, field.midX)
        XCTAssertGreaterThan(deals.maxX, field.midX)
        XCTAssertLessThanOrEqual(deals.maxY, field.minY)
        if bottom {
            let buttons = try await awaitElement("Tabs", in: window).accessibilityFrame
            XCTAssertLessThan(field.maxY, buttons.minY)
            XCTAssertLessThanOrEqual(deals.maxY, buttons.minY)
        }
    }

    func testASitesBottomTabBarStandsAboveTheAddressAndTakesTaps() async throws {
        let (window, view) = try await site()
        try await checkLift(in: view)
        try await tapSiteButtons(in: view)
        if #available(iOS 26, *) {
            let height = try await view.evaluateJavaScript("document.getElementById('vh').offsetHeight * visualViewport.scale")
            let scale = try await view.evaluateJavaScript("visualViewport.scale")
            XCTAssertEqual(scale as? Double, 1)
            XCTAssertEqual(try XCTUnwrap(height as? Double), window.bounds.height, accuracy: 2)
        }
    }

    func testASitesBottomTabBarStandsAboveAButtonBarAlongTheBottomEdge() async throws {
        let (_, view) = try await site(bottom: true)
        try await checkLift(in: view, bottom: true)
        try await tapSiteButtons(in: view)
    }

    private func atBottom(_ view: WKWebView) async throws -> CGRect {
        let page = view.convert(view.bounds, to: try XCTUnwrap(view.window).screen.coordinateSpace)
        let deals = try await frame("Deals", in: view) { abs($0.maxY - page.maxY) < 1 }
        XCTAssertLessThan(abs(deals.maxY - page.maxY), 1)
        return deals
    }

    func testASitesBottomTabBarTakesTheBottomEdgeWhileTheControlsAreMovedAside() async throws {
        let (window, view) = try await site(right: true)
        try await checkLift(in: view)
        let original = try await awaitElement(address, in: window).accessibilityFrame
        try choose("Move Aside", from: await menu("Xenon menu", in: window))
        let middle = view.convert(view.bounds, to: window.screen.coordinateSpace).midY
        try await control(address, in: window, matching: { !$0.accessibilityFrame.isEmpty && $0.accessibilityFrame.midY < middle })
        _ = try await atBottom(view)
        try await tapSiteButtons(in: view)
        XCTAssertNil(accessible("Put Back", in: window))
        try choose("Put Back", from: await menu("Xenon menu", in: window))
        // Crossing the midpoint still leaves the field moving. Wait for the original row.
        try await control(address, in: window, matching: { abs($0.accessibilityFrame.minY - original.minY) <= 1 })
        try await checkLift(in: view)
    }

    private func hide(in window: UIWindow, pill: Bool = false, width: CGFloat = 44, height: CGFloat = 60) async throws -> NSObject {
        try await press("Toolbar handle", in: window)
        return try await settledElement("Show toolbars", in: window) {
            let size = $0.accessibilityFrame.size
            return pill ? size.width > 62 && abs(size.height - 44) <= 1 :
                abs(size.width - width) <= 1 && abs(size.height - height) <= 1
        }
    }

    private func restore(in window: UIWindow) async throws {
        try await press("Show toolbars", in: window)
        try await awaitElement("Tabs", in: window)
        try await awaitNoElement("Show toolbars", in: window)
    }

    private func checkNub(aside: Bool) async throws {
        let (window, view) = try await site(fraction: aside ? 0 : 1)
        let bounds = window.convert(window.bounds, to: window.screen.coordinateSpace)
        let handle = "Toolbar handle"
        let initial = try await settledElement(handle, in: window).accessibilityFrame
        XCTAssertLessThan(initial.midX, bounds.midX)
        if aside {
            try choose("Move Aside", from: await menu("Xenon menu", in: window))
            try await settledElement(handle, in: window) { $0.accessibilityFrame.midX > bounds.midX }
        }
        let nub = try await hide(in: window).accessibilityFrame
        let deals = try await atBottom(view)
        let header = try await frame("Menu", in: view)
        XCTAssertGreaterThanOrEqual(nub.minY, header.maxY)
        XCTAssertLessThanOrEqual(nub.maxY, deals.minY)
        if aside { XCTAssertGreaterThan(nub.maxX, bounds.maxX - 6) }
        else { XCTAssertLessThan(nub.minX, bounds.minX + 6) }
        try await tapSiteButtons(in: view)
        try await restore(in: window)
        try await control(address, in: window, matching: { self.isHittable($0, in: window) })
    }

    func testHiddenToolbarsLeaveAnEdgeNubClearOfASitesBarsAtRest() async throws {
        try await checkNub(aside: false)
    }

    func testHiddenToolbarsLeaveAnEdgeNubClearOfASitesBarsWithTheControlsMovedAside() async throws {
        try await checkNub(aside: true)
    }

    func testHiddenToolbarsLeaveTheHostPillAboveASitesTabBar() async throws {
        let (window, view) = try await site(pill: true)
        let pill = try await hide(in: window, pill: true)
        XCTAssertEqual(pill.accessibilityValue, "127.0.0.1")
        XCTAssertTrue(pill.accessibilityLabel?.contains("Private Browsing") == true)
        _ = try await frame("Deals", in: view) { $0.maxY <= pill.accessibilityFrame.minY }
        try await tapSiteButtons(in: view)
        try await restore(in: window)
    }

    func testHiddenToolbarsLeaveTheHostPillAboveASitesHeader() async throws {
        let (window, view) = try await site(pill: true, top: true)
        let pill = try await hide(in: window, pill: true)
        _ = try await frame("Menu", in: view) { $0.minY >= pill.accessibilityFrame.maxY }
        try await commitDisplay(of: window)
        try await tapSiteButtons(in: view, names: ["Menu"])
        try await restore(in: window)
    }

    func testHiddenToolbarsLeaveAnEdgeTabSizedInSettings() async throws {
        let host = try await browser { defaults in
            defaults.set("Edge Tab", forKey: HiddenToolbars.key)
            defaults.set(38, forKey: HiddenToolbars.widthKey)
            defaults.set(118, forKey: HiddenToolbars.heightKey)
        }
        let window = try host.mount(.browser, variant: portrait)
        try await press("Settings", in: window)
        try await openSettingsRow("Toolbars", in: window)
        try await arrives("Toolbar Buttons", on: "Toolbars", in: window)
        for (title, maximum) in [("Edge Tab Width", 40), ("Edge Tab Height", 120)] {
            let slider = try await requireElementScrolling(title, in: window)
            XCTAssertEqual(slider.accessibilityValue, "\(maximum - 2) points")
            slider.accessibilityIncrement()
            try await value(title, equals: "\(maximum) points", in: window)
        }
        try await back(from: "Toolbars", in: window)
        try await closeSettings(in: window)
        // The 40 x 120 point tab adds 22 horizontal and 8 vertical points of touch area.
        _ = try await hide(in: window, width: 62, height: 128)
    }
}
