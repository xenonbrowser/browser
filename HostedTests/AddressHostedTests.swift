import SwiftUI
import UIKit
import WebKit
import XCTest
@testable import Xenon
@testable import XenonCore

final class AddressHostedTests: HostedView {
    func testNarrowAddressMakesRoomForTheHostBeforeTheProfile() async throws {
        let host = try await toolbarBrowser { defaults in
            defaults.set("Top", forKey: AddressPosition.foldedKey)
            defaults.set(1.0, forKey: "xenon.pill.fraction")
        }
        host.profiles.showsIcon = true
        try await host.load(LocalPageFixture { _ in ("text/html", Data("<title>Local</title>".utf8)) })
        let tab = try XCTUnwrap(host.browser.tabManager.selectedTab)
        tab.controlsAside = true
        let window = try host.mount(.browser, variant: .init(size: CGSize(width: 320, height: 720)))
        try await settledElement("Xenon menu", in: window)
        XCTAssertNil(accessible("Address bar profile", in: window))
        let address = try XCTUnwrap(accessible("Address", in: window) { $0 is UITextView })
        XCTAssertGreaterThan(address.accessibilityFrame.width, 72)
    }

    func testPullingAMovedAddressInwardOpensTabOverview() async throws {
        for top in [true, false] {
            let host = try await toolbarBrowser()
            let tab = try XCTUnwrap(host.browser.tabManager.selectedTab)
            tab.controlsAside = true
            var opened = false
            let chrome = host.chrome(for: tab, size: HostedSize.phone, atTop: !top) { opened = true }
            let window = try host.mount(chrome.ignoresSafeArea())
            let frame = try await settledElement("Address", in: window) { $0 is UITextView }.accessibilityFrame
            let start = CGPoint(x: frame.midX, y: frame.midY)
            let bounds = window.convert(window.bounds, to: window.screen.coordinateSpace)
            XCTAssertEqual(start.y < bounds.midY, top)
            try await gesture(in: window, from: start, to: CGPoint(x: start.x, y: start.y + (top ? 100 : -100)))
            XCTAssertTrue(opened, "Address at top: \(top)")
            hostedScene.dismantleWindows()
        }
    }

    func testStartPageCentersItsPromptWithoutWebsiteControls() async throws {
        let host = try await toolbarBrowser()
        let window = try host.mount(.browser, variant: .init(size: HostedSize.padPortrait))
        let address = try await settledElement("Address", in: window) { $0 is UITextView }.accessibilityFrame
        let bounds = window.convert(window.bounds, to: window.screen.coordinateSpace)
        XCTAssertNil(accessible("No website connection", in: window))
        XCTAssertEqual(address.midX, bounds.midX, accuracy: 1)
    }

    private func replaceSuffix(_ field: UITextView) async throws {
        XCTAssertTrue(field.isFirstResponder)
        field.insertText("x")
        try await awaitCondition("Typing replaced the suffix") { field.text == "wikipx" }
    }

    private func handOffKeyboard(_ field: UITextView, in window: UIWindow) async throws {
        try await settledElement("Cancel", in: window)
        NotificationCenter.default.post(name: UIResponder.keyboardWillHideNotification, object: window.screen,
                                        userInfo: [UIResponder.keyboardIsLocalUserInfoKey: false,
                                                   UIResponder.keyboardFrameEndUserInfoKey: CGRect.zero])
        XCTAssertTrue(field.resignFirstResponder())
        try await commitDisplay(of: window)
    }

    func testSwitchingAppsDismissesAnUntouchedAddress() async throws {
        let clock = CoverClock(expected: nil)
        let host = try await HostedBrowser(in: self, clock: clock)
        let tab = try XCTUnwrap(host.browser.tabManager.selectedTab)
        let window = try host.mount(.browser)
        let field = try await edit(tab, in: window)
        try await handOffKeyboard(field, in: window)
        clock.advance()
        try await settledElement("Address", in: window) { $0 is UITextView }
        XCTAssertFalse(tab.editingAddress, "The empty address stayed in edit mode after another app took the keyboard")
        try await awaitNoElement("Cancel", in: window)
        try await awaitElement("Xenon menu", in: window)
    }

    func testDividerResizeHoldsTheAddressAboveTheReturningKeyboard() async throws {
        try await checkAddressDraft(resizing: true)
    }

    func testSwitchingAppsLowersTheAddressAndKeepsTheDraft() async throws {
        try await checkAddressDraft(resizing: false)
    }

    private func checkAddressDraft(resizing: Bool) async throws {
        let clock = CoverClock(expected: nil)
        let host = try await HostedBrowser(in: self, clock: clock)
        let tab = try XCTUnwrap(host.browser.tabManager.selectedTab)
        let window = try host.mount(.browser)
        let root = try XCTUnwrap(window.rootViewController)
        let keyboardHeight: CGFloat = 190
        root.additionalSafeAreaInsets.bottom = keyboardHeight
        let field = try await edit(tab, in: window)
        field.insertText("alpine trains")
        try await awaitElement("alpine trains, Search", in: window)
        let before = try await settledElement("Cancel", in: window).accessibilityFrame
        // Typing has already slept on this clock for its autofill.
        let armed = clock.expectSleep("Armed the keyboard handoff")
        let checked = clock.expectFinish("Checked the keyboard handoff")
        try await handOffKeyboard(field, in: window)
        await fulfillment(of: [armed], timeout: 15)
        if resizing { window.frame.size.width += 300 }
        root.additionalSafeAreaInsets.bottom = 0
        if resizing {
            try await settledElement("Cancel", in: window) { $0.accessibilityFrame.midX > before.midX + 100 }
        }
        clock.advance()
        await fulfillment(of: [checked], timeout: 15)
        try await settledElement("Address", in: window) { $0 is UITextView }
        XCTAssertEqual(field.text, "alpine trains")
        try await awaitElement("alpine trains, Search", in: window)
        let after = try await settledElement("Cancel", in: window).accessibilityFrame
        XCTAssertEqual(after.midY, before.midY + (resizing ? 0 : keyboardHeight), accuracy: 1)
        XCTAssertTrue(field.becomeFirstResponder())
        field.insertText(" by rail")
        try await awaitElement("alpine trains by rail, Search", in: window)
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

    func testKeyboardFocusChoosesThePaneKeptInANarrowWindow() async throws {
        let host = try await HostedBrowser(in: self)
        let tabs = host.browser.tabManager
        let other = tabs.newTab(isPrivate: true, select: false)
        tabs.openInSplitView(other)
        let window = try host.mount(.browser, variant: .init(size: HostedSize.duoInnerLandscape, style: .dark))
        let address = "Address, Private Browsing"
        try await awaitElement(address, in: window)
        // Command-L can focus a field without a tap. Its pane stays active after editing ends.
        tabs.perform(.focusAddress, in: other)
        try await awaitCondition("Companion editing") { other.editingAddress }
        try await press("Cancel", in: window)
        try await awaitCondition("Companion stopped editing") { !other.editingAddress }
        window.frame.size = HostedSize.duoOuter
        try await awaitCondition("Only one pane remains") {
            self.elements(in: window) { $0 is UITextView }.count == 1
        }
        XCTAssertNotNil(accessible(address, in: window), "The window kept the unfocused regular page")
    }

    func testKeyboardCommandsFollowTheLastTouchedPaneAndSelectedTab() async throws {
        let host = try await HostedBrowser(in: self)
        let tabs = host.browser.tabManager
        let first = try XCTUnwrap(tabs.selectedTab), second = tabs.newTab(select: false), third = tabs.newTab(select: false)
        let left = try article(title: "Left"), right = try article(title: "Right")
        try await host.load(left)
        tabs.openInSplitView(second)
        let (window, keyboard) = try host.mountWithKeyboard(variant: .init(size: HostedSize.padLandscape))
        try await loadArticle(right, in: second)
        func touch(_ tab: BrowserTab) async throws {
            let view = try XCTUnwrap(tab.loadedWebView)
            try await awaitCondition("The page in its pane") { view.window === window && !view.bounds.isEmpty }
            // Near the leading edge, which stays on an iPad's screen in portrait too.
            let point = CGPoint(x: 60, y: view.bounds.midY)
            try await gesture(in: window, from: view.convert(point, to: window.screen.coordinateSpace))
        }
        // The page touched first keeps the keyboard's focus while the other one is only touched.
        try await touch(first)
        XCTAssertTrue(first.loadedWebView?.scrollView.subviews.contains { $0.becomeFirstResponder() } == true)
        try await awaitCondition("The first pane took the keyboard") { keyboard.tab === first }
        try await touch(second)
        try await awaitCondition("Commands moved to the touched pane") { keyboard.tab === second }
        let reloaded = right.nextResponse(for: "/")
        keyboard.send(.reload)
        await fulfillment(of: [reloaded], timeout: 15)
        XCTAssertEqual(left.count("/"), 1, "Command-R reloaded the page in the other pane")
        keyboard.send(.focusAddress)
        try await awaitCondition("Command-L in the touched pane") { second.editingAddress && !first.editingAddress }
        try await press("Cancel", in: window)
        tabs.select(third)
        try await awaitCondition("Commands moved to the selected tab") { keyboard.tab === third }
        withExtendedLifetime((left, right)) {}
    }

    /// The pane keeps one address field for every tab it shows, so a tab taking the pane must not inherit the edit.
    func testAnAddressEditEndsWithItsTab() async throws {
        let host = try await HostedBrowser(in: self)
        let tabs = host.browser.tabManager
        let first = try XCTUnwrap(tabs.selectedTab)
        let window = try host.mount(.browser)
        let field = try await edit(first, in: window)
        field.insertText("draft")
        try await awaitElement("draft, Search", in: window)
        tabs.perform(.newTab, in: first)
        let second = try XCTUnwrap(tabs.selectedTab)
        try await awaitCondition("An empty address in the new tab") {
            second.editingAddress && !first.editingAddress && self.elements(in: window, firstOnly: true) {
                ($0 as? UITextView).map { $0.isFirstResponder && $0.text.isEmpty } == true
            }.first != nil
        }
        tabs.perform(.closeTab, in: second)
        try await awaitNoElement("Cancel", in: window)
        XCTAssertIdentical(tabs.selectedTab, first)
        XCTAssertFalse(first.editingAddress)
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

    private func editPrivateTab(clock: any Clock<Duration> = ContinuousClock()) async throws -> (HostedBrowser, UIWindow, UITextView) {
        let host = try await HostedBrowser(in: self, clock: clock)
        let tab = host.browser.tabManager.newTab(isPrivate: true)
        tab.wantsAddressFocus = false
        let window = try host.mount(.browser)
        return (host, window, try await edit(tab, in: window))
    }

    func testAutofillWaitsUntilAnUnfinishedWordIsConfirmed() async throws {
        let clock = CoverClock(expected: nil)
        let (host, window, field) = try await editPrivateTab(clock: clock)
        func pause(_ description: String, after action: () -> Void) async {
            let waiting = clock.expectSleep(description)
            action()
            await fulfillment(of: [waiting], timeout: 15)
        }
        for end in 1...4 {
            field.setMarkedText(String("wikip".prefix(end)), selectedRange: NSRange(location: end, length: 0))
            try await commitDisplay(of: window)
        }
        await pause("The whole word started its wait") {
            field.setMarkedText("wikip", selectedRange: NSRange(location: 5, length: 0))
        }
        // Suggestions follow the word, and hold the site that autofill would write.
        try await awaitElement("Wikipedia, wikipedia.org", in: window)
        await pause("The wait started over") { clock.advance() }
        XCTAssertEqual(field.text, "wikip")
        XCTAssertNotNil(field.markedTextRange, "Autofill took the unfinished word from the keyboard")
        XCTAssertEqual(field.selectedRange, NSRange(location: 5, length: 0))
        field.unmarkText()
        await pause("Confirming the word started a full wait") { clock.advance() }
        clock.advance()
        try await awaitCondition("The confirmed word was completed") {
            field.text == "wikipedia.org" && field.selectedRange == NSRange(location: 5, length: 8)
        }
        withExtendedLifetime(host) {}
    }

    /// Pinyin spaces the letters of an unfinished word, so choosing them as typed shortens the text.
    func testAutofillCompletesAWordThatConfirmingShortened() async throws {
        let (host, window, field) = try await editPrivateTab()
        field.setMarkedText("wi ki p", selectedRange: NSRange(location: 7, length: 0))
        try await awaitElement("wi ki p, Search", in: window)
        field.insertText("wikip")
        try await awaitCondition("The confirmed word was completed") {
            field.text == "wikipedia.org" && field.selectedRange == NSRange(location: 5, length: 8)
        }
        withExtendedLifetime(host) {}
    }

    /// A hardware key as UIKit hands it to the focused field. XCTest's own Escape never reaches the app: the simulator
    /// swaps the on-screen keyboard for it instead.
    private func press(_ code: UIKeyboardHIDUsage, _ character: String, on field: UITextView) {
        final class Key: UIKey {
            var code = UIKeyboardHIDUsage.keyboardErrorUndefined, text = ""
            override var keyCode: UIKeyboardHIDUsage { code }
            override var characters: String { text }
            override var charactersIgnoringModifiers: String { text }
            override var modifierFlags: UIKeyModifierFlags { [] }
        }
        final class Press: UIPress {
            var made: Key?
            override var key: UIKey? { made }
            override var phase: UIPress.Phase { .began }
        }
        let key = Key(), press = Press()
        key.code = code
        key.text = character
        press.made = key
        field.pressesBegan([press], with: UIPressesEvent())
    }

    private func isChosen(_ label: String, in window: UIWindow) -> Bool {
        accessible(label, in: window)?.accessibilityTraits.contains(.selected) == true
    }

    func testAnUnfinishedWordKeepsTheKeysThatChooseSuggestions() async throws {
        let (host, window, field) = try await editPrivateTab()
        let site = "Wikipedia, wikipedia.org"
        field.setMarkedText("wikip", selectedRange: NSRange(location: 5, length: 0))
        try await awaitElement(site, in: window)
        press(.keyboardDownArrow, UIKeyCommand.inputDownArrow, on: field)
        press(.keyboardEscape, UIKeyCommand.inputEscape, on: field)
        try await commitDisplay(of: window)
        XCTAssertFalse(isChosen(site, in: window))
        XCTAssertTrue(field.isFirstResponder)
        XCTAssertNotNil(field.markedTextRange)
        field.unmarkText()
        press(.keyboardDownArrow, UIKeyCommand.inputDownArrow, on: field)
        try await awaitCondition("The confirmed word gives Down to the suggestions") { self.isChosen(site, in: window) }
        field.insertText("e")
        try await awaitCondition("Typing went back to the text") { !self.isChosen(site, in: window) }
        withExtendedLifetime(host) {}
    }

    func testEscapeClearsTheSuggestionThenLeavesTheAddress() async throws {
        let host = try await HostedBrowser(in: self)
        try await host.load(article())
        let tab = try XCTUnwrap(host.browser.tabManager.selectedTab), page = tab.url, site = "Wikipedia, wikipedia.org"
        let window = try host.mount(.browser)
        let field = try await edit(tab, in: window)
        field.insertText("wikip")
        try await awaitCondition("The address was completed") { field.text == "wikipedia.org" }
        press(.keyboardEscape, UIKeyCommand.inputEscape, on: field)
        try await awaitCondition("Escape removed the ending") { field.text == "wikip" }
        press(.keyboardDownArrow, UIKeyCommand.inputDownArrow, on: field)
        try await awaitCondition("Down chose the site") { self.isChosen(site, in: window) }
        press(.keyboardEscape, UIKeyCommand.inputEscape, on: field)
        try await awaitCondition("Escape removed the choice") { !self.isChosen(site, in: window) }
        XCTAssertTrue(tab.editingAddress)
        XCTAssertEqual(field.text, "wikip")
        press(.keyboardEscape, UIKeyCommand.inputEscape, on: field)
        try await awaitCondition("Escape brought back the page's address") {
            !tab.editingAddress && !field.isFirstResponder && field.text == "127.0.0.1"
        }
        XCTAssertEqual(tab.url, page)
    }

    func testDownLeavesAWrappedAddressFromItsLastLine() async throws {
        let (host, window, field) = try await editPrivateTab()
        let query = String(repeating: "paper lanterns ", count: 12) + "end"
        field.insertText(query)
        let search = query + ", Search"
        try await awaitElement(search, in: window)
        field.selectedRange = NSRange(location: 0, length: 0)
        press(.keyboardDownArrow, UIKeyCommand.inputDownArrow, on: field)
        try await commitDisplay(of: window)
        XCTAssertFalse(isChosen(search, in: window), "Down left the first line of a wrapped address")
        field.selectedRange = NSRange(location: query.utf16.count, length: 0)
        press(.keyboardDownArrow, UIKeyCommand.inputDownArrow, on: field)
        try await awaitCondition("Down left the last line") { self.isChosen(search, in: window) }
        withExtendedLifetime(host) {}
    }

    func testReturnFillsInAChosenBangAndKeepsTheKeyboard() async throws {
        await BangTable.loading.value
        let (host, window, field) = try await editPrivateTab()
        field.insertText("!git")
        let bang = "Fill in !ghr, GitHub Repo"
        try await awaitElement(bang, in: window)
        for _ in 0..<12 where !isChosen(bang, in: window) {
            press(.keyboardDownArrow, UIKeyCommand.inputDownArrow, on: field)
            try await commitDisplay(of: window)
        }
        XCTAssertTrue(isChosen(bang, in: window))
        field.insertText("\n")
        try await awaitCondition("Ready to enter a repository") {
            field.text == "!ghr " && field.isFirstResponder && field.selectedRange == NSRange(location: 5, length: 0)
        }
        XCTAssertNil(host.browser.tabManager.selectedTab?.url)
    }

    func testTypingKeepsEveryLetterWhileThePageRedrawsBehindIt() async throws {
        let host = try await HostedBrowser(in: self)
        let tab = host.browser.tabManager.newTab(isPrivate: true)
        tab.wantsAddressFocus = false
        let window = try host.mount(.browser)
        let field = try await edit(tab, in: window)
        let address = "http://127.0.0.1:49425/pinned"
        // On a busy main thread letters arrive in one burst, among page updates still waiting to be drawn.
        // SwiftUI draws the animated ones apart from the rest, so an older draft can reach the field after a newer one.
        for (index, letter) in address.enumerated() {
            field.insertText(String(letter))
            if index.isMultiple(of: 2) { withAnimation { tab.objectWillChange.send() } } else { tab.objectWillChange.send() }
        }
        try await commitDisplay(of: window)
        try await commitDisplay(of: window)
        XCTAssertEqual(field.text, address)
        XCTAssertEqual(field.selectedRange, NSRange(location: address.utf16.count, length: 0))
    }

    func testReturnOpensTheAddressWithAnyPartOfItSelected() async throws {
        let host = try await HostedBrowser(in: self)
        let page = try LocalPageFixture { _ in ("text/html", Data("<title>Opened page</title>".utf8)) }
        let tab = host.browser.tabManager.newTab(isPrivate: true)
        tab.wantsAddressFocus = false
        let window = try host.mount(.browser)
        var field = try await edit(tab, in: window)
        field.insertText(try page.url("/typed").absoluteString)
        try await commitDisplay(of: window)
        field.selectAll(nil)
        await completedNavigation(of: tab) { field.insertText("\n") }
        XCTAssertEqual(tab.url?.path, "/typed")
        try await awaitNoElement("Cancel", in: window)
        // Editing selects the whole address. A tap then only moves the caret into it.
        field = try await edit(tab, in: window)
        field.selectedRange = NSRange(location: 4, length: 0)
        await completedNavigation(of: tab) { field.insertText("\n") }
        XCTAssertFalse(tab.editingAddress)
    }

    private func insertBang(in window: UIWindow) async throws {
        try await settledElement("Cancel", in: window)
        let button = try XCTUnwrap(accessible("Insert bang", in: window), "Missing bang button while editing")
        XCTAssertTrue(HostedAccessibility.activate(button))
    }

    func testBangFavoriteFillsOnlyTheShortcutAndPreviewsTheCurrentQuery() async throws {
        let host = try await HostedBrowser(in: self)
        let tab = try XCTUnwrap(host.browser.tabManager.selectedTab)
        let bang = try BangShortcut.custom(key: "docs", name: "Docs", template: "https://docs.example/find?q={query}")
        host.browser.profile.preferences.bangs.save(bang)
        host.browser.profile.preferences.bangs.setFavorite(true, key: bang.key)
        let window = try host.mount(.browser)
        let field = try await edit(tab, in: window)
        field.insertText("two words")
        try await insertBang(in: window)
        try await awaitCondition("Inserted trailing bang") { field.text == "two words !" }
        try await commitDisplay(of: window)
        XCTAssertNil(accessible("two words !, Search", in: window), "A bang must offer local shortcuts instead of Search")
        try await press("Fill in !docs, Docs", in: window)
        try await awaitCondition("Focused completion") {
            field.isFirstResponder && field.text == "two words !docs" && field.selectedRange == NSRange(location: 15, length: 0)
        }
        try await awaitElement("Open Docs, https://docs.example/find?q=two%20words", in: window)
        XCTAssertNil(tab.url)
        XCTAssertTrue(host.browser.profile.searchHistory.isEmpty)
    }

    func testBangPreviewRejectsReplacedCatalogAndOpensTheCurrentAlias() async throws {
        let host = try await HostedBrowser(in: self)
        await BangTable.loading.value
        let work = host.profiles.create(name: "Work")
        host.profiles.setWebsite("github.com", profile: work.uuidString)
        let tab = try XCTUnwrap(host.browser.tabManager.selectedTab)
        let window = try host.mount(.browser)
        let field = try await edit(tab, in: window)
        field.insertText("!git")
        try await press("Fill in !ghr, GitHub Repo", in: window)
        try await awaitCondition("Ready to enter a repository") {
            field.text == "!ghr " && field.isFirstResponder && field.selectedRange == NSRange(location: 5, length: 0)
        }
        field.insertText("onedr0p/home-ops")
        let label = "Open GitHub Repo, https://github.com/onedr0p/home-ops"
        let old = try await settledElement(label, in: window)
        let override = try BangShortcut.custom(key: "ghr", name: "Work", template: "https://work.example/{query}")
        host.browser.profile.preferences.bangs.save(override)
        _ = HostedAccessibility.activate(old)
        try await awaitElement("Open Work, https://work.example/onedr0p%2Fhome-ops", in: window)
        XCTAssertNil(host.browser.profilePrompt)
        XCTAssertTrue(field.isFirstResponder)
        host.browser.profile.preferences.bangs.delete(override)
        try await press(label, in: window)
        try await awaitCondition("Preview routed to the repository") {
            host.browser.profilePrompt?.url.absoluteString == "https://github.com/onedr0p/home-ops"
        }
    }

    func testBangReturnAndProfileSwitchDoNotWaitForMatching() async throws {
        let host = try await HostedBrowser(in: self)
        await BangTable.loading.value
        let gate = AsyncStream<Void>.makeStream()
        let table = BangTable.shared
        let index = Task {
            for await _ in gate.stream { break }
            return await BangIndex.build(table)
        }
        defer { gate.continuation.finish() }
        let browser = host.browser
        browser.library.bangSearch = BangSearch(table: table, index: index)
        let work = host.profiles.create(name: "Work")
        host.profiles.setWebsite("github.com", profile: work.uuidString)
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let window = try host.mount(.browser)
        let field = try await edit(tab, in: window)
        field.insertText("!gh")
        try await awaitElement("Open GitHub, https://github.com", in: window)
        field.insertText(" news")
        try await awaitElement("Open GitHub, https://github.com/search?q=news", in: window)
        field.insertText("\n")
        try await awaitCondition("Go routed while matching was suspended") {
            browser.profilePrompt?.url.absoluteString == "https://github.com/search?q=news"
        }
        browser.profilePrompt = nil
        await host.scene.select(work)
        await host.browser.tabManager.finishRestoration()
        XCTAssertEqual(host.browser.profile.id, work)
        gate.continuation.finish()
        _ = await index.value
        try await awaitElement("Address", in: window)
        XCTAssertNil(accessible("Fill in !gh, GitHub", in: window))
        XCTAssertTrue(host.browser.profile.searchHistory.isEmpty)
    }

    func testBangReplacesSelectedTextAndKeepsThePrivateDraftFocused() async throws {
        let host = try await HostedBrowser(in: self)
        await BangTable.loading.value
        let tab = host.browser.tabManager.newTab(isPrivate: true)
        tab.wantsAddressFocus = false
        try await host.load(article())
        let window = try host.mount(.browser, variant: .init(size: HostedSize.duoOuter, style: .dark, textSize: .extraExtraLarge))
        let field = try await edit(tab, in: window)
        func insert(expect draft: String, caret: Int) async throws {
            try await insertBang(in: window)
            try await awaitCondition("Focused draft \(draft)") {
                field.isFirstResponder && field.text == draft && field.selectedRange == NSRange(location: caret, length: 0)
            }
        }
        var taps = 0
        host.browser.haptics.output = { _ in taps += 1 }
        try await insert(expect: "!", caret: 1)
        try await insert(expect: "!", caret: 1)
        XCTAssertEqual(taps, 1)
        field.insertText("sr news")
        try await awaitElement("Open Reddit subreddit, https://www.reddit.com/r/news", in: window)
        try await press("Clear address", in: window)
        try await awaitNoElement("Clear address", in: window)
        field.insertText("news   ")
        try await commitDisplay(of: window)
        try await insert(expect: "news !", caret: 6)
        field.insertText("sr")
        try await awaitElement("Open Reddit subreddit, https://www.reddit.com/r/news", in: window)
        field.selectedRange = NSRange(location: 0, length: 4)
        try await commitDisplay(of: window)
        try await insert(expect: "! !sr", caret: 1)
        try await awaitElement("Address, Private Browsing", in: window)
        try await press("Cancel", in: window)
        try await awaitNoElement("Insert bang", in: window)
        XCTAssertEqual(tab.url?.host, "127.0.0.1")
    }

    func testBangDiscardsTheCompletedSuffixAndSubmitsTheEditedSearch() async throws {
        let host = try await HostedBrowser(in: self)
        await BangTable.loading.value
        let work = host.profiles.create(name: "Work")
        host.profiles.setWebsite("github.com", profile: work.uuidString)
        let tab = try XCTUnwrap(host.browser.tabManager.selectedTab)
        let window = try host.mount(.browser)
        let field = try await edit(tab, in: window)
        try await complete(field, in: window)
        try await insertBang(in: window)
        try await awaitCondition("Only the typed prefix and bang remain") {
            field.text == "wikip !" && field.selectedRange == NSRange(location: 7, length: 0) && field.isFirstResponder
        }
        field.insertText("gh")
        try await awaitElement("Open GitHub, https://github.com/search?q=wikip", in: window)
        field.insertText("\n")
        try await awaitCondition("Go offered the GitHub search to Work") { host.browser.profilePrompt != nil }
        XCTAssertEqual(host.browser.profilePrompt?.url.absoluteString, "https://github.com/search?q=wikip")
        XCTAssertTrue(host.browser.profile.searchHistory.isEmpty, "A profile prompt isn't a submission")
    }

    func testHiddenBangButtonLeavesManualBangsAvailable() async throws {
        await BangTable.loading.value
        let host = try await HostedBrowser(in: self) {
            $0.defaults.set(false, forKey: "xenon.address.showBangButton")
            $0.defaults.set(true, forKey: ToolbarOptions.standardKeyboardKey)
        }
        for isPrivate in [false, true] {
            // Let the new tab focus its own editor before checking its keyboard and controls.
            host.browser.tabManager.newTab(isPrivate: isPrivate)
            let window = try host.mount(.browser)
            let label = isPrivate ? "Address, Private Browsing" : "Address"
            let editor = try await control(label, in: window) { ($0 as? UITextView)?.isFirstResponder == true }
            let field = try XCTUnwrap(editor as? UITextView)
            try await settledElement("Cancel", in: window)
            XCTAssertNil(accessible("Insert bang", in: window))
            XCTAssertEqual(field.keyboardType, .default)
            let query = isPrivate ? "news !sr" : "!sr news"
            field.insertText(query)
            try await awaitElement("Open Reddit subreddit, https://www.reddit.com/r/news", in: window)
            try await press("Cancel", in: window)
            try await awaitNoElement("Cancel", in: window)
            hostedScene.dismantleWindows()
        }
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

    func testLockedTabIgnoresPageCommandsUntilUnlock() async throws {
        let host = try await HostedBrowser(in: self, authenticateOwner: { _ in true })
        let tabs = host.browser.tabManager
        await host.browser.privacy.setPrivateLock(true)
        let neighbor = tabs.newTab(isPrivate: true)
        let tab = tabs.newTab(isPrivate: true)
        tab.wantsAddressFocus = false
        let site = try LocalPageFixture { _ in ("text/html", Data("<title>Private page</title>".utf8)) }
        try await host.load(site, path: "/first")
        try await host.load(site, path: "/middle")
        try await host.load(site, path: "/last")
        guard await completedNavigation(of: tab, action: { tabs.perform(.back, in: tab) }) else { return }
        try await awaitCondition("History on both sides") { tab.canGoBack && tab.canGoForward }
        let view = try XCTUnwrap(tab.loadedWebView)
        let middle = try site.url("/middle")
        let navigation = try XCTUnwrap(tab.currentNavigation)
        let find = try XCTUnwrap(view.findInteraction)

        host.browser.privacy.relock()
        XCTAssertTrue(host.browser.privacy.isLocked(tab))
        tabs.perform(.focusAddress, in: tab)
        XCTAssertFalse(tab.wantsAddressFocus, "Command-L requested the locked address")
        tabs.perform(.find, in: tab)
        XCTAssertFalse(find.isFindNavigatorVisible)
        for command in [BrowserCommand.back, .forward, .reload] {
            tabs.perform(command, in: tab)
            XCTAssertEqual(view.url, middle, command.title)
            XCTAssertIdentical(tab.currentNavigation, navigation, command.title)
        }
        tabs.perform(.nextTab, in: tab)
        XCTAssertIdentical(tabs.selectedTab, neighbor)
        tabs.perform(.previousTab, in: neighbor)
        XCTAssertIdentical(tabs.selectedTab, tab)

        await host.browser.privacy.unlockPrivate()
        tabs.perform(.focusAddress, in: tab)
        XCTAssertTrue(tab.wantsAddressFocus)
        guard await completedNavigation(of: tab, action: { tabs.perform(.reload, in: tab) }) else { return }
        XCTAssertFalse(tab.currentNavigation === navigation)
    }

    func testSharePresentsTheShareSheetOnAFailedPage() async throws {
        let (window, _) = try await failedPage()
        try await press("Share", in: window)
        try await dismissShareSheet(in: window)
    }

    func testOfflineStageOffersOneVoiceOverActionAndAnnouncesTheScore() async throws {
        let host = try await HostedBrowser(in: self)
        let tab = try XCTUnwrap(host.browser.tabManager.selectedTab)
        let error = PageError.classify(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet,
                                       localizedDescription: "Offline", destination: URL(string: "https://example.test"))
        let window = try host.mount(PageErrorView(tab: tab, error: error))
        let stage = try await settledElement("PageErrorStage", in: window)
        XCTAssertTrue(stage.accessibilityTraits.contains(.button))
        XCTAssertEqual(stage.accessibilityLabel, "Ion Drift mini-game")
        XCTAssertEqual(stage.accessibilityHint, "Double-tap to play Ion Drift")
        XCTAssertNil(accessible("IonDriftCue", in: window))
        XCTAssertNil(accessible(error.badge, in: window))
        XCTAssertTrue(HostedAccessibility.activate(stage))
        try await awaitElement("IonDriftScore", in: window)
        XCTAssertTrue(tab.isPlayingIonDrift, "The page must not load again under the game")
    }

    func testIdleErrorPageSchedulesNoIonDriftFrames() {
        func frames(_ phase: IonDriftGame.Phase, covered: Bool = false) -> [Date] {
            let schedule = PageErrorView.stageSchedule(for: phase, active: true, covered: covered)
            return Array(schedule.entries(from: Date(timeIntervalSinceReferenceDate: 0), mode: .normal).prefix(2))
        }
        XCTAssertEqual(frames(.playing).count, 2)
        XCTAssertEqual(frames(.playing, covered: true), [])
        XCTAssertEqual(frames(.idle), [])
    }

    func testEditingAFailedDestinationKeepsTheAttemptedAddress() async throws {
        let (window, url) = try await failedPage()
        let details = try await settledElement("PageErrorDetailsToggle", in: window)
        XCTAssertGreaterThanOrEqual(details.accessibilityFrame.height, 44)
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
