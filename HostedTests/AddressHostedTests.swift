import UIKit
import WebKit
import XCTest
@testable import Xenon
import XenonCore

final class AddressHostedTests: HostedView {
    private func edit(_ tab: BrowserTab, in window: UIWindow) async throws -> UITextView {
        let label = tab.isPrivate ? "Address, Private Browsing" : "Address"
        try await awaitElement(label, in: window)
        let field = try XCTUnwrap(elements(in: window) { $0 is UITextView }.compactMap { $0 as? UITextView }
            .min { $0.accessibilityFrame.minX < $1.accessibilityFrame.minX })
        XCTAssertTrue(field.becomeFirstResponder())
        try await awaitCondition("Editing the selected page's address") {
            tab.editingAddress && field.isFirstResponder && field.text == tab.editableAddress &&
                field.selectedRange == NSRange(location: 0, length: tab.editableAddress.utf16.count)
        }
        return field
    }

    private func complete(_ field: UITextView, in window: UIWindow) async throws {
        // Deliver individual edits. Inserting the whole prefix after Clear can
        // coalesce the change with the preceding replacement in SwiftUI.
        for character in "wikip" {
            field.insertText(String(character))
            try await commitDisplay(of: window)
        }
        try await awaitCondition("Only the completed ending is selected") {
            field.text == "wikipedia.org" && field.selectedRange == NSRange(location: 5, length: 8)
        }
    }

    private func replaceSuffix(_ field: UITextView) async throws {
        XCTAssertTrue(field.isFirstResponder)
        field.insertText("x")
        try await awaitCondition("Typing replaced the suffix") { field.text == "wikipx" }
    }

    func testPageRedirectPreservesTheAddressEditAndSelectedCompletion() async throws {
        let host = try await HostedBrowser(in: self)
        let page = try LocalPageFixture { path in
            ("text/html", Data((path == "/" ? "<title>First page</title>" : "<title>Next page</title>").utf8))
        }
        try await host.load(page)
        let window = try host.mount(.browser)
        let tab = try XCTUnwrap(host.browser.tabManager.selectedTab)
        let view = try XCTUnwrap(tab.loadedWebView)
        let field = try await edit(tab, in: window)
        try await complete(field, in: window)
        await completedNavigation(of: tab) { view.evaluateJavaScript("location.replace('/next')", completionHandler: nil) }
        try await awaitCondition("Redirect committed behind suggestions") { tab.url?.path == "/next" && view.title == "Next page" }
        XCTAssertEqual(field.text, "wikipedia.org")
        try await replaceSuffix(field)
        try await press("Cancel", in: window)
        try await awaitCondition("Redirected site visible") { !view.accessibilityElementsHidden && field.text == "127.0.0.1" }
    }

    private func coverArticle(split: Bool) async throws {
        let host = try await HostedBrowser(in: self)
        let tabs = host.browser.tabManager
        let main = try XCTUnwrap(tabs.selectedTab)
        let page = try article()
        try await host.load(page)
        let view = try XCTUnwrap(main.loadedWebView)
        let other = split ? tabs.newTab(select: false) : nil
        if let other { tabs.openInSplitView(other) }
        let window = try host.mount(.browser, variant: .init(size: split ? HostedSize.padLandscape : HostedSize.phone))
        if let other { _ = try await loadArticle(page, in: other) }
        func readable(_ tab: BrowserTab) -> Bool {
            guard let web = tab.loadedWebView, web.window === window else { return false }
            return !web.accessibilityElementsHidden
        }
        try await awaitCondition("All articles readable") { readable(main) && (other.map(readable) ?? true) }
        let field = try await edit(main, in: window)
        field.insertText("article")
        try await awaitElement("article, Search", in: window)
        try await awaitCondition("Covered article hidden from VoiceOver") { view.accessibilityElementsHidden }
        if let other { XCTAssertTrue(readable(other)) }
        try await press("Cancel", in: window)
        try await awaitCondition("Article readable again") { readable(main) }
    }

    func testSuggestionsTakeTheCoveredPagesPlaceForVoiceOver() async throws {
        try await coverArticle(split: false)
    }

    func testSuggestionsLeaveTheOtherSplitPageReadable() async throws {
        try await coverArticle(split: true)
    }

    func testTypingReplacesOnlyTheCompletedAddressSuffix() async throws {
        let host = try await HostedBrowser(in: self)
        let tab = host.browser.tabManager.newTab(isPrivate: true)
        tab.wantsAddressFocus = false
        let window = try host.mount(.browser)
        let field = try await edit(tab, in: window)
        try await complete(field, in: window)
        try await awaitElement("Address, Private Browsing", in: window)
        try await replaceSuffix(field)
    }

    func testFillingInASearchContinuesTypingAtItsEnd() async throws {
        let short = "tanabata 🎋 七夕", completed = "wikip 七夕"
        let long = short + " wishes" + String(repeating: " paper lanterns", count: 6)
        let host = try await HostedBrowser(in: self) { fixture in
            try fixture.write([short, long, completed], key: BrowserStore.Keys.searches)
        }
        let window = try host.mount(.browser)
        let field = try await edit(XCTUnwrap(host.browser.tabManager.selectedTab), in: window)
        func fill(_ query: String, then more: String) async throws {
            try await press("Fill in " + query, in: window)
            try await awaitCondition("Caret after the entire suggestion") {
                field.isFirstResponder && field.text == query && field.selectedRange == NSRange(location: query.utf16.count, length: 0)
            }
            field.insertText(more)
            try await awaitCondition("Continued typing") { field.text == query + more }
        }
        field.insertText("tanabata")
        try await awaitElement("Fill in " + short, in: window)
        field.selectedRange = NSRange(location: 0, length: 0)
        try await fill(short, then: " w")
        try await fill(long, then: "x")
        try await press("Clear address", in: window)
        try await awaitNoElement("Clear address", in: window)
        try await awaitCondition("Cleared address") { field.text.isEmpty && field.selectedRange == NSRange(location: 0, length: 0) }
        try await complete(field, in: window)
        try await fill(completed, then: "x")
    }

    func testALeavingPopUpNoticeLeavesTheLockItsTaps() async throws {
        let host = try await HostedBrowser(in: self) { fixture in
            fixture.defaults.set(-1, forKey: NoticeKind.popUps.durationKey)
        }
        let page = try LocalPageFixture.blockedPopUps(timeout: 15)
        let tabs = host.browser.tabManager
        let tab = tabs.newTab(isPrivate: true)
        tab.wantsAddressFocus = false
        try await host.load(page)
        let window = try host.mount(.browser)
        try await awaitElement("2 pop-ups blocked", in: window)
        let lock = try await awaitElement("Connection is not secure", in: window)
        let point = lock.accessibilityActivationPoint
        let local = window.convert(point, from: window.screen.coordinateSpace)
        let target = try XCTUnwrap(window.hitTest(local, with: nil))
        try await press("Dismiss pop-up", in: window)
        // Sample the first committed dismissal frame before querying the tree again.
        try await commitDisplay(of: window)
        XCTAssertNil(tab.popUps.blockedPopUps.noticeID)
        XCTAssertIdentical(window.hitTest(local, with: nil), target)
        try await gesture(in: window, from: point)
        try await press("Blocked Pop-ups", in: window)
        var invoice: NSObject?
        try await awaitCondition("Invoice in the blocked list") {
            invoice = self.elements(in: window, firstOnly: true) { $0.accessibilityLabel?.contains("/invoice") == true }.first
            return invoice != nil
        }
        XCTAssertEqual(page.count("/invoice"), 0)
        XCTAssertTrue(HostedAccessibility.activate(try XCTUnwrap(invoice)))
        try await awaitCondition("Selected invoice loaded in a new tab") {
            guard let selected = tabs.selectedTab, selected !== tab, selected.url?.path == "/invoice" else { return false }
            return selected.committed && !selected.isLoading
        }
        let web = try XCTUnwrap(tabs.selectedTab?.loadedWebView)
        let text = try await web.evaluateJavaScript("document.body.innerText")
        XCTAssertEqual(text as? String, "Selected invoice")
        XCTAssertEqual(page.count("/receipt"), 0)
    }

    func testLockAndPageMenuOpenTheConnectionPanelForAnInsecurePage() async throws {
        let host = try await HostedBrowser(in: self)
        try await host.load(article())
        let window = try host.mount(.browser)
        let status = "Connection is not secure"
        try await press(status, in: window)
        try await awaitElement("Page Tools", in: window)
        let panel = try frontView(in: window)
        try await control(status, in: panel, prefix: true)
        try await control("Cookies and site data", in: panel, prefix: true)
        XCTAssertNil(accessible("Certificate", in: panel))
        try await press("Website Settings", in: window)
        try await awaitElement("Increase page zoom", in: window)
        try await press("Close", in: window)
        try await awaitCondition("Website Settings closed") { window.rootViewController?.presentedViewController == nil }
        try choose(status, from: await menu("Xenon menu", in: window, submenu: "More Page Tools"))
        try await awaitElement("Page Tools", in: window)
    }

    private func failedPage() async throws -> (UIWindow, URL) {
        let host = try await HostedBrowser(in: self) { fixture in
            fixture.defaults.set("tabs,share", forKey: ToolbarButton.key)
        }
        let page = try article()
        addTeardownBlock { withExtendedLifetime(page) {} }
        let url = try page.url("/unreachable")
        let tab = host.browser.tabManager.newTab(isPrivate: true)
        tab.wantsAddressFocus = false
        await host.browser.privacy.prepareContentRules()
        let window = try host.mount(.browser)
        tab.load(url)
        try await awaitElement("PageErrorTitle", in: window)
        return (window, url)
    }

    func testSharePresentsTheShareSheetOnAFailedPage() async throws {
        let (window, _) = try await failedPage()
        try await press("Share", in: window)
        let sheet = try await presentedController(UIActivityViewController.self, in: window)
        sheet.dismiss(animated: false)
        try await awaitCondition("Share sheet dismissed") { sheet.presentingViewController == nil }
    }

    func testEditingAFailedDestinationKeepsTheAttemptedAddress() async throws {
        let (window, url) = try await failedPage()
        try await press("PageErrorDetailsToggle", in: window)
        try await awaitElement(XCTUnwrap(url.host), in: window)
        try await press("PageErrorCopyDetails", in: window)
        try await awaitElement("Copied", in: window)
        if let stage = accessible("PageErrorStage", in: window) {
            try await gesture(in: window, from: stage.accessibilityActivationPoint)
            try await awaitElement("IonDriftScore", in: window)
        }
        try await press("Edit Address", in: window)
        try await awaitCondition("Focused attempted address") {
            self.elements(in: window, firstOnly: true) {
                guard let field = $0 as? UITextView else { return false }
                return field.isFirstResponder && field.text == url.absoluteString
            }.first != nil
        }
    }
}
