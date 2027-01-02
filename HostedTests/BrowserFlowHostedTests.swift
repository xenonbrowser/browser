import SwiftUI
import UIKit
import WebKit
import XCTest
@testable import Xenon
@testable import XenonCore

final class BrowserFlowHostedTests: HostedView {
    func testSchemePromptExposesTheFullDestination() async throws {
        let host = try await HostedBrowser(in: self) { fixture in
            fixture.defaults.set("Bottom", forKey: AddressPosition.foldedKey)
            fixture.defaults.set("Bottom", forKey: AddressPosition.openKey)
        }
        let tab = try XCTUnwrap(host.browser.tabManager.selectedTab)
        let address = "maps://directions/central-station/to/museum-of-natural-history?entrance=west"
        let url = try XCTUnwrap(URL(string: address))
        tab.linkPrompt = LinkPrompt(url: url, key: "maps", isScheme: true, apps: [LinkApp(name: "Maps")])
        let window = try host.mount(.browser, variant: .init(size: CGSize(width: 667, height: 375),
                                                            textSize: .accessibilityExtraExtraExtraLarge))
        let bar = try await settledElement("Address", in: window) { $0 is UITextView }
        var available = window.convert(window.bounds, to: window.screen.coordinateSpace)
        available.size.height = bar.accessibilityFrame.minY - available.minY
        for title in ["Open Once", "Always Open", "Never", "Close"] {
            let button = try await settledElement(title, in: window) { self.isHittable($0, in: window) }
            XCTAssertTrue(available.contains(button.accessibilityFrame), "\(title) \(button.accessibilityFrame) outside \(available)")
        }
        let question = try await awaitElement("Open maps:// links in Maps?", in: window)
        let scroll = try await reader(for: question, in: window)
        XCTAssertTrue(scroll.isScrollEnabled)
        XCTAssertGreaterThan(scroll.contentSize.height, scroll.bounds.height)
        scroll.setContentOffset(CGPoint(x: 0, y: scroll.contentSize.height - scroll.bounds.height), animated: false)
        try await commitDisplay(of: window)
        let destination = try await awaitElement(address, in: window)
        XCTAssertTrue(scroll.bounds.intersects(scroll.convert(destination.accessibilityFrame, from: window.screen.coordinateSpace)))
        try await press("Close", in: window)
        try await awaitNoElement("Open Once", in: window)
    }

    func testUnfoldedDuoOffersDesktopForOneSiteAndKeepsFoldedVisitsOnTheStandardLayout() async throws {
        let host = try await HostedBrowser(in: self) { fixture in
            fixture.defaults.set(false, forKey: DesktopSites.retiredKey)
            fixture.defaults.set("Bottom", forKey: AddressPosition.openKey)
        }
        let page = try article(), tab = try XCTUnwrap(host.browser.tabManager.selectedTab)
        let url = try page.url()
        let other = try XCTUnwrap(URL(string: "http://localhost:\(try XCTUnwrap(url.port))/"))
        try await host.load(page)
        for size in [HostedSize.duoOuter, HostedSize.padLandscape] {
            let window = try host.mount(.browser, variant: .init(size: size))
            _ = try await settledElement("Address", in: window) { $0 is UITextView }
            XCTAssertNil(accessible("This Site", in: window), "Only an unfolded Duo asks: \(size)")
        }

        let unfolded = HostedVariant(size: HostedSize.duoInnerLandscape)
        var window = try host.mount(.browser, variant: unfolded)
        let question = try await settledElement("Use desktop websites when unfolded?", in: window)
        let address = try await settledElement("Address", in: window) { $0 is UITextView }
        XCTAssertLessThan(question.accessibilityFrame.maxY, window.frame.midY, "The card stands opposite the address")
        XCTAssertGreaterThan(address.accessibilityFrame.minY, window.frame.midY)
        var rows = Set<CGFloat>()
        for title in ["This Site", "All Sites", "Not Now"] {
            let button = try await settledElement(title, in: window) { self.isHittable($0, in: window) }
            rows.insert(button.accessibilityFrame.midY.rounded())
        }
        XCTAssertEqual(rows.count, 1, "The answers share one line")
        guard await completedNavigation(of: tab, action: { tab.load(other) }) else { return }
        try await settledElement("This Site", in: window)
        try await press("Close", in: window)
        try await awaitNoElement("This Site", in: window)
        XCTAssertEqual(page.count("/"), 2, "Leaving the question must not load the page again")
        guard await completedNavigation(of: tab, action: { tab.load(url) }) else { return }
        let thisSite = try await settledElement("This Site", in: window)
        guard await completedNavigation(of: tab, action: { XCTAssertTrue(HostedAccessibility.activate(thisSite)) }) else { return }
        try await awaitNoElement("This Site", in: window)
        XCTAssertEqual(host.browser.profile.siteSettings, ["127.0.0.1": SiteSettings(desktopUnfolded: true)])
        XCTAssertTrue(tab.isDesktopSite)
        XCTAssertEqual(page.userAgents("/").last?.contains("Macintosh"), true)

        window = try host.mount(.browser, variant: .init(size: HostedSize.duoOuter))
        try await awaitCondition("Folded") { host.browser.layout == .compact }
        try await awaitCondition("The folded device's own layout") { tab.finished && tab.isDesktopSite == BrowserTab.prefersDesktopSite }
        XCTAssertEqual(page.userAgents("/").last?.contains("Macintosh"), BrowserTab.prefersDesktopSite)
    }

    func testFoldingSwitchesEachPageToTheLayoutChosenForThatDisplay() async throws {
        let host = try await HostedBrowser(in: self)
        let browser = host.browser, tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let page = try LocalPageFixture { _ in ("text/html", Data("<title>Article</title><input>".utf8)) }
        let url = try page.url()
        // The same two answers on every simulator: an iPad asks for desktop pages by itself.
        browser.privacy.updateSite(for: url, in: tab) { ($0.desktop, $0.desktopUnfolded) = (false, true) }
        let unfolded = HostedVariant(size: HostedSize.duoInner), folded = HostedVariant(size: HostedSize.duoOuter)
        func asksForDesktop(_ path: String = "/") -> Bool? { page.userAgents(path).last?.contains("Macintosh") }
        try host.mount(.browser, variant: unfolded)
        try await host.load(page)
        XCTAssertEqual(asksForDesktop(), true)

        guard await completedNavigation(of: tab, action: { browser.layout = .compact }) else { return }
        XCTAssertEqual(asksForDesktop(), false, "Folding brings back the mobile website")
        XCTAssertFalse(tab.isDesktopSite)
        try host.mount(.browser, variant: folded)
        guard await completedNavigation(of: tab, action: { browser.layout = .wide }) else { return }
        XCTAssertEqual(asksForDesktop(), true, "Opening brings the desktop website again")
        try host.mount(.browser, variant: unfolded)

        // The page before this one was asked for on the other display.
        guard await completedNavigation(of: tab, action: { tab.load(url.appending(path: "next")) }) else { return }
        guard await completedNavigation(of: tab, action: { browser.layout = .compact }) else { return }
        try host.mount(.browser, variant: folded)
        XCTAssertEqual(asksForDesktop("/next"), false)
        tab.goBack()
        try await awaitCondition("Back shows the mobile website") { tab.url == url && tab.finished && asksForDesktop() == false }

        // A tab behind this one follows when it comes forward.
        let other = browser.tabManager.newTab()
        try host.mount(.browser, variant: unfolded)
        XCTAssertTrue(tab.finished, "A hidden tab waits")
        guard await completedNavigation(of: tab, action: { browser.tabManager.select(tab) }) else { return }
        XCTAssertEqual(asksForDesktop(), true)
        browser.tabManager.close(other)

        let view = try XCTUnwrap(tab.loadedWebView), loads = page.count("/")
        _ = try await view.evaluateJavaScript("""
            const field = document.querySelector('input');
            field.value = 'draft';
            field.dispatchEvent(new Event('input', {bubbles: true}));
            """)
        try await rendered("the edit reached the tab") { !tab.canEvictPage }
        browser.layout = .compact
        XCTAssertTrue(tab.finished, "Folding never throws away typed text")
        XCTAssertTrue(tab.isDesktopSite)
        guard await completedNavigation(of: tab, action: { tab.load(url.appending(path: "next")) }) else { return }
        XCTAssertFalse(tab.isDesktopSite)
        guard await completedNavigation(of: tab, action: { tab.goBack() }) else { return }
        try await rendered("the kept page still holds the edit") { !tab.canEvictPage }
        // Xenon asked the page the same way when it came back, so this answer follows its decision.
        let draft = try await view.callAsyncJavaScript("await new Promise(done => setTimeout(done)); return document.querySelector('input').value",
                                                       contentWorld: .defaultClient)
        XCTAssertEqual(draft as? String, "draft", "Neither does going back to it")
        XCTAssertTrue(tab.finished && tab.isDesktopSite)
        XCTAssertEqual(page.count("/"), loads)
    }

    func testAllSitesAsksForDesktopInEveryUnfoldedTabAndTurnsOnTheDefault() async throws {
        let host = try await HostedBrowser(in: self) { $0.defaults.set(false, forKey: DesktopSites.retiredKey) }
        let browser = host.browser
        let page = try LocalPageFixture(noContent: "/empty") { _ in ("text/html", Data("<title>Article</title>Article".utf8)) }
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        try await host.load(page)
        let unfolded = HostedVariant(size: HostedSize.duoInner)
        var window = try host.mount(.browser, variant: unfolded)
        try await press("Not Now", in: window)
        try await awaitNoElement("All Sites", in: window)
        XCTAssertEqual(page.count("/"), 1)
        let url = try XCTUnwrap(URL(string: "http://localhost:\(try XCTUnwrap(page.url().port))/"))
        guard await completedNavigation(of: tab, action: { tab.load(url) }) else { return }
        let allSites = try await settledElement("All Sites", in: window)
        guard await completedNavigation(of: tab, action: { XCTAssertTrue(HostedAccessibility.activate(allSites)) }) else { return }
        try await awaitNoElement("All Sites", in: window)
        XCTAssertEqual(page.userAgents("/").last?.contains("Macintosh"), true)
        XCTAssertTrue(browser.profile.siteSettings.isEmpty)
        // A tab opened behind this one has no pane to tell it the layout.
        let behind = browser.tabManager.newTab(select: false, url: try page.url("/behind"))
        XCTAssertEqual(behind.layoutChoice(for: behind.url), true)

        window = try host.mount(.settings(.websiteSettings), variant: unfolded)
        try await flip("Desktop Websites When Unfolded", from: true, in: window)
        XCTAssertNil(behind.layoutChoice(for: behind.url))
        XCTAssertTrue(tab.isDesktopSite, "A page keeps the layout it was asked for until its next visit")
        window = try host.mount(.browser, variant: unfolded)
        _ = try await settledElement("Address", in: window) { $0 is UITextView }
        XCTAssertNil(accessible("This Site", in: window), "Settings has answered the question")
        let view = try XCTUnwrap(tab.loadedWebView), sent = page.nextResponse(for: "/empty")
        _ = try await view.evaluateJavaScript("location.href = '/empty'; 0")
        await fulfillment(of: [sent], timeout: 15)
        try await rendered("WebKit returned to the page after a 204") { !view.isLoading && tab.finished }
        XCTAssertTrue(tab.isDesktopSite, "A link that opens nothing leaves the page as it was asked for")
    }

    func testOnlyRegularAppPromptsRequestAnIcon() async throws {
        let host = try await HostedBrowser(in: self)
        let icons = try LocalPageFixture { _ in ("image/png", LocalPageFixture.pixel) }
        let tabs = host.browser.tabManager
        let regular = try XCTUnwrap(tabs.selectedTab)
        let privateTab = tabs.newTab(isPrivate: true)
        for tab in [privateTab, regular] {
            let icon = try icons.url(tab.isPrivate ? "/private.png" : "/regular.png")
            let app = LinkApp(name: "Maps", sites: ["maps.test"], icon: icon)
            tab.linkPrompt = LinkPrompt(url: try XCTUnwrap(URL(string: "https://maps.test/place")),
                                        key: "maps.test", isScheme: false, apps: [app])
            let window = try hostWindow(PagePromptCard(tab: tab).environment(host.browser))
            try await awaitElement("Open Once", in: window)
            try await commitDisplay(of: window)
        }
        try await awaitCondition("Regular prompt requested its icon") { icons.count("/regular.png") > 0 }
        XCTAssertEqual(icons.count("/private.png"), 0)
    }

    func testAutomaticPopUpWaitsForOpenInPrivateTab() async throws {
        let host = try await HostedBrowser(in: self) { fixture in
            fixture.defaults.set("Tiles", forKey: "xenon.tabs.layout")
            fixture.defaults.set("Top", forKey: "xenon.address.open")
            fixture.defaults.set("Top", forKey: "xenon.address.folded")
            fixture.defaults.set(-1, forKey: NoticeKind.popUps.durationKey)
        }
        let page = try LocalPageFixture { path in
            let html = path == "/" ? """
                <title>Checkout</title><p>Checkout</p><script>setTimeout(() => window.open('/receipt'), 0)</script>
                """ : "<title>Receipt</title><p>Order receipt</p>"
            return ("text/html", Data(html.utf8))
        }
        let tabs = host.browser.tabManager
        tabs.newTab(isPrivate: true).wantsAddressFocus = false
        try await host.load(page)
        let window = try host.mount(.browser)
        try await awaitElement("Pop-up blocked", in: window)
        let dismiss = try await settledElement("Dismiss pop-up", in: window)
        let menu = try await awaitElement("Xenon menu", in: window)
        let gap = dismiss.accessibilityFrame.minY - menu.accessibilityFrame.maxY
        XCTAssertTrue((0...8).contains(gap), "Gap above the notice: \(gap)")
        XCTAssertEqual(page.count("/receipt"), 0)
        let receipt = page.nextResponse(for: "/receipt")
        try await press("Open", in: window)
        await fulfillment(of: [receipt], timeout: 15)
        try await awaitCondition("Receipt visible") {
            guard let view = tabs.selectedTab?.loadedWebView else { return false }
            return view.window === window && view.title == "Receipt" && !view.isLoading
        }
        let text = try await tabs.selectedTab?.loadedWebView?.evaluateJavaScript("document.body.innerText")
        XCTAssertEqual(text as? String, "Order receipt")
        try await awaitNoElement("Pop-up blocked", in: window)
        try await press("Tabs", in: window)
        try await awaitElement("Private tab, Checkout", in: window)
        try await awaitElement("Private tab, Receipt", in: window)
    }

    private func routerURL() throws -> URL {
        let page = try LocalPageFixture(credentials: "reader:synthetic") { _ in
            ("text/html", Data("<title>Router</title><p>Router settings</p>".utf8))
        }
        addTeardownBlock { withExtendedLifetime(page) {} }
        return try page.url("/settings")
    }

    private func router(privateTab: Bool = false, bookmark: Bool = false) async throws -> (HostedBrowser, UIWindow, URL) {
        let url = try routerURL()
        let host = try await HostedBrowser(in: self) { fixture in
            if bookmark { try fixture.write([Bookmark(title: "Router", url: url)], key: BrowserStore.Keys.bookmarks) }
        }
        if privateTab { host.browser.tabManager.newTab(isPrivate: true).wantsAddressFocus = false }
        if bookmark { try await host.load(article()) }
        let window = try host.mount(.browser)
        try await awaitElement("Tabs", in: window)
        if bookmark {
            try choose("Bookmarks", from: await menu("Xenon menu", in: window, submenu: "Library"))
            let row = try await settledElement("Router, 127.0.0.1", in: window)
            XCTAssertTrue(HostedAccessibility.activate(row))
        } else {
            await host.browser.privacy.prepareContentRules()
            try XCTUnwrap(host.browser.tabManager.selectedTab).load(url)
        }
        return (host, window, url)
    }

    private func signIn(_ url: URL, in window: UIWindow, refused: Bool = false,
                        password: String? = nil) async throws {
        let prompt = try await presentedController(UIAlertController.self, in: window)
        XCTAssertEqual(prompt.title, "http://127.0.0.1:\(try XCTUnwrap(url.port))")
        let warning = "Your password will be sent without encryption."
        XCTAssertEqual(prompt.message, (refused ? "The user name or password is incorrect. " : "") + warning)
        let user = try XCTUnwrap(prompt.textFields?.first { $0.placeholder == "User Name" })
        let secret = try XCTUnwrap(prompt.textFields?.first { $0.placeholder == "Password" && $0.isSecureTextEntry })
        XCTAssertTrue(prompt.actions.contains { $0.title == "Sign In" && $0.isEnabled })
        if refused { XCTAssertEqual(user.text, "reader") }
        if let password {
            if !refused {
                user.text = "reader"
                user.sendActions(for: .editingChanged)
            }
            secret.text = password
            secret.sendActions(for: .editingChanged)
        }
        try await answer(password == nil ? "Cancel" : "Sign In", in: window)
    }

    private func routerPage(_ expected: String, in host: HostedBrowser, window: UIWindow) async throws {
        let view = try XCTUnwrap(host.browser.tabManager.selectedTab?.loadedWebView)
        try await awaitCondition("Server response after sign-in") {
            view.window === window && !view.isLoading && view.url?.path == "/settings" &&
                window.rootViewController?.presentedViewController == nil
        }
        let text = try await view.evaluateJavaScript("document.body.innerText")
        XCTAssertEqual(text as? String, expected)
    }

    func testAddressSignInRequiresOptInAndConfirmationAtTheNamedServer() async throws {
        let url = try routerURL()
        let input = url.absoluteString.replacingOccurrences(of: "://", with: "://reader:synth%65tic@") + "?utm_source=x"
        let host = try await HostedBrowser(in: self)
        let tab = try XCTUnwrap(host.browser.tabManager.selectedTab)
        host.browser.navigate(input, in: tab)
        XCTAssertNil(tab.url)
        let settings = try host.mount(.settings(.search), variant: .fastPadPortrait)
        _ = try await requireElementScrolling("Standard Keyboard", in: settings)
        let title = "Allow Sign-In Details in Addresses"
        _ = try XCTUnwrap(accessible(title, in: settings), "Missing address sign-in switch")
        try await flip(title, from: false, in: settings)
        hostedScene.dismantleWindows()

        let window = try host.mount(.browser)
        try await awaitElement("Tabs", in: window)
        await host.browser.privacy.prepareContentRules()
        host.browser.navigate(input, in: tab)
        XCTAssertEqual(tab.url, url)
        let prompt = try await presentedController(UIAlertController.self, in: window)
        XCTAssertEqual(prompt.title, "http://127.0.0.1:\(try XCTUnwrap(url.port))")
        XCTAssertEqual(prompt.textFields?.first?.text, "reader")
        XCTAssertEqual(prompt.textFields?.last?.isSecureTextEntry, true)
        XCTAssertEqual(prompt.textFields?.last?.text, "synthetic")
        try await answer("Sign In", in: window)
        try await routerPage("Router settings", in: host, window: window)
        XCTAssertEqual(tab.editableAddress, url.absoluteString)
        XCTAssertFalse(host.browser.profile.pastSearches.contains(input))
    }

    func testARefusedSignInAddressSaysWhyAndOpensItsSetting() async throws {
        let host = try await HostedBrowser(in: self)
        let window = try host.mount(.browser)
        try await awaitElement("Tabs", in: window)
        let tab = try XCTUnwrap(host.browser.tabManager.selectedTab)
        let input = "reader:synthetic@example.com/"
        host.browser.search(input, in: tab)
        try await awaitElement("Address not opened. It includes sign-in details.", in: window)
        XCTAssertNil(accessible("Search Settings", in: window), "The setting never allows a search")

        host.browser.navigate(input, in: tab)
        try await awaitElement("Address not opened. Allow sign-in details in Settings.", in: window)
        try await press("Search Settings", in: window)
        try await navigationBar("Search & Address Bar", in: window)
        XCTAssertNil(tab.url)
    }

    func testServerSignInAsksAgainAfterAWrongPassword() async throws {
        let (host, window, url) = try await router()
        try await signIn(url, in: window, password: "wrong")
        try await signIn(url, in: window, refused: true, password: "synthetic")
        try await routerPage("Router settings", in: host, window: window)
    }

    func testPrivateServerSignInStaysInItsTab() async throws {
        let (host, window, url) = try await router(privateTab: true)
        try await signIn(url, in: window, password: "synthetic")
        try await routerPage("Router settings", in: host, window: window)
        let regular = host.browser.tabManager.newTab(isPrivate: false)
        regular.wantsAddressFocus = false
        try await awaitElement("Address", in: window)
        regular.load(url)
        try await signIn(url, in: window)
        try await routerPage("Sign in", in: host, window: window)
    }

    func testCancellingARefusedServerSignInShowsTheServersPage() async throws {
        let (host, window, url) = try await router()
        try await signIn(url, in: window, password: "")
        try await signIn(url, in: window, refused: true)
        try await routerPage("Sign in", in: host, window: window)
    }

    func testServerSignInAppearsWhenABookmarkClosesTheLibrary() async throws {
        let (host, window, url) = try await router(bookmark: true)
        try await signIn(url, in: window)
        try await routerPage("Sign in", in: host, window: window)
    }

    func testTypingAnAddressSuggestsASiteToOpen() async throws {
        let host = try await HostedBrowser(in: self)
        let tab = host.browser.tabManager.newTab(isPrivate: true)
        tab.wantsAddressFocus = false
        let window = try host.mount(.browser)
        let field = try await edit(tab, in: window)
        try await complete(field, in: window)
        try await awaitElement("Wikipedia, wikipedia.org", in: window)
    }
}
