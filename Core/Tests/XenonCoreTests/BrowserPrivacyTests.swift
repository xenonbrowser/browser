#if !SWIFT_PACKAGE && os(iOS)
import Combine
import Foundation
import LocalAuthentication
import Network
import WebKit
import XCTest
@testable import Xenon
import XenonCore

@MainActor
final class BrowserPrivacyTests: XCTestCase {
    func testPageSeesOnlyTheSelectedPrivacySignalsAtDocumentStart() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let tab = browser.tabManager.newTab()
        let view = tab.displayWebView()
        let url = try XCTUnwrap(SearchEngine.google.searchURL(for: "example"))
        let signals = """
        Object.fromEntries(['webdriver', 'hardwareConcurrency', 'globalPrivacyControl', 'doNotTrack']
          .filter(key => key in navigator).map(key => [key, String(navigator[key])])
          .concat([['hardwareGetter', String(Object.getOwnPropertyDescriptor(Navigator.prototype, 'hardwareConcurrency').get)],
                   ['canvasExport', Function.prototype.toString.call(HTMLCanvasElement.prototype.toDataURL)]]))
        """
        let html = "<script>window.firstRead = \(signals)</script>"
        for mask in 0..<8 {
            let settings = PrivacySettings(blockFingerprinting: mask & 1 != 0,
                                           sendGlobalPrivacyControl: mask & 2 != 0, sendDoNotTrack: mask & 4 != 0)
            tab.configurePrivacy(ruleList: nil, filters: [], settings: settings)
            await completedNavigation(of: tab) { view.loadHTMLString(html, baseURL: url) }
            // WebKit's isolated world has no page scripts. Preserve its automation signal and core count in
            // every mode: Costco's bot check refuses its product search once the core count's getter is replaced.
            let native = try await view.callAsyncJavaScript("return \(signals)", contentWorld: .defaultClient)
            var expected = try XCTUnwrap(native as? [String: String])
            if settings.sendGlobalPrivacyControl { expected["globalPrivacyControl"] = "true" }
            if settings.sendDoNotTrack { expected["doNotTrack"] = "1" }
            let actual = try await view.evaluateJavaScript("window.firstRead")
            XCTAssertEqual(actual as? [String: String], expected, "\(settings)")
        }
    }

    func testGoogleCookieIsAvailableToTheNextRegularSearchTab() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let first = browser.tabManager.newTab()
        let firstView = first.displayWebView()
        let url = try XCTUnwrap(SearchEngine.google.searchURL(for: "first"))
        await completedNavigation(of: first) {
            firstView.loadHTMLString("<script>document.cookie = 'fixture=present; path=/'</script>", baseURL: url)
        }
        let next = browser.tabManager.newTab()
        let nextView = next.displayWebView()
        let second = try XCTUnwrap(SearchEngine.google.searchURL(for: "second"))
        await completedNavigation(of: next) {
            nextView.loadHTMLString("<script>window.firstRead = document.cookie</script>", baseURL: second)
        }
        let cookies = try await nextView.evaluateJavaScript("window.firstRead")
        XCTAssertEqual(cookies as? String, "fixture=present")
    }

    func testSavingWebImagesRequestsOnlyAddAccessToPhotos() throws {
        let info = try XCTUnwrap(Bundle.main.infoDictionary)
        let purpose = try XCTUnwrap(info["NSPhotoLibraryAddUsageDescription"] as? String)
        XCTAssertFalse(purpose.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        XCTAssertNil(info["NSPhotoLibraryUsageDescription"])
    }

    /// WebKit refuses a site's speech recognition before asking anyone unless the app explains both uses. The simulator's
    /// mock microphone skips that check, so a page can't show the missing text there.
    func testWebsiteVoiceInputExplainsTheMicrophoneAndSpeechRecognition() throws {
        let info = try XCTUnwrap(Bundle.main.infoDictionary)
        for key in ["NSMicrophoneUsageDescription", "NSSpeechRecognitionUsageDescription"] {
            let purpose = try XCTUnwrap(info[key] as? String, key)
            XCTAssertFalse(purpose.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, key)
        }
    }

    func testHTTPAllowedOnlyForWebContent() throws {
        let policy = try XCTUnwrap(Bundle.main.infoDictionary?["NSAppTransportSecurity"] as? [String: Any])
        XCTAssertEqual(policy["NSAllowsArbitraryLoadsInWebContent"] as? Bool, true)
        XCTAssertNil(policy["NSAllowsArbitraryLoads"])
        XCTAssertNil(policy["NSExceptionDomains"])
    }

    // WebKit creates the navigation action. Stop the request before it reaches the network.
    final class NavigationCapture: NSObject, WKNavigationDelegate, WKUIDelegate {
        var matchingScheme: String?
        var action: WKNavigationAction?
        weak var policyTab: BrowserTab?
        var policy: WKNavigationActionPolicy?
        var response: WKNavigationResponse?
        var captureResponse = false
        let captured = XCTestExpectation(description: "WebKit requested a navigation decision")

        // Script windows go straight to the UI delegate, without a navigation decision in the opener.
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            let child = policyTab?.webView(webView, createWebViewWith: configuration, for: action, windowFeatures: windowFeatures)
            policy = child == nil ? .cancel : .allow
            captured.fulfill()
            return child
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
            if let matchingScheme, navigationAction.request.url?.scheme != matchingScheme { return .allow }
            // The tab restarts some links as its own load, which asks again. Keep the first decision.
            guard captureResponse || action == nil else { return .cancel }
            action = navigationAction
            if captureResponse { return .allow }
            // Consult the tab before cancelling changes WebKit's selected history entry.
            if let policyTab {
                policy = await policyTab.webView(webView, decidePolicyFor: navigationAction, preferences: WKWebpagePreferences()).0
            }
            captured.fulfill()
            return .cancel
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse) async -> WKNavigationResponsePolicy {
            response = navigationResponse
            captured.fulfill()
            return .cancel
        }
    }

    func testOnlyMainFrameLinksCanHandOffToApps() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        var handed: [URL] = []
        let browser = await fixture.browser(handLink: { url, _ in handed.append(url); return true })
        browser.profile.linkRules.otherSchemes = .allow
        browser.profile.linkRules.otherSites = .allow
        await browser.privacy.prepareContentRules()
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let view = tab.displayWebView()
        let window = try showing(view)
        defer { window.isHidden = true; window.rootViewController = nil }
        let page = try LocalPageFixture { _ in ("text/html", Data("<iframe srcdoc='<a href=about:blank target=_top>Link</a>'></iframe>".utf8)) }
        let url = try page.url()
        guard await completedNavigation(of: tab, action: { tab.load(url) }) else { return }
        defer { view.navigationDelegate = tab }
        let blob = try await view.evaluateJavaScript("URL.createObjectURL(new Blob(['example']))")
        let blobAddress = try XCTUnwrap(blob as? String)
        for (address, trigger) in [
            ("sample://redirect", "location.href = address"),
            ("sample://frame", "const a = frames[0].document.links[0]; a.href = address; a.click()"),
            (BrowserEntry.link("private").absoluteString, "const a = document.createElement('a'); a.href = address; a.click()"),
            ("data:text/plain,example", "location.href = address"),
            (blobAddress, "location.href = address"),
            ("data:text/plain,example", "const a = document.createElement('a'); a.href = address; a.click()"),
            (blobAddress, "const a = document.createElement('a'); a.href = address; a.click()"),
            ("data:text/plain,example", "const a = frames[0].document.links[0]; a.href = address; a.click()"),
            ("data:text/plain,example", "const a = frames[0].document.createElement('a'); a.href = address; a.download = 'a.txt'; a.click()"),
            (BrowserEntry.link("private").absoluteString, "frames[0].location.href = address"),
            ("xenon://private", "frames[0].location.href = address"),
            ("https://other.test/frame", "const a = frames[0].document.links[0]; a.href = address; a.click()"),
        ] {
            let capture = NavigationCapture()
            capture.policyTab = tab
            view.navigationDelegate = capture
            _ = try await view.callAsyncJavaScript(trigger, arguments: ["address": address], contentWorld: .page)
            await fulfillment(of: [capture.captured], timeout: 15)
            XCTAssertEqual(capture.action?.request.url?.absoluteString, address)
            XCTAssertEqual(capture.policy, .cancel, address)
            XCTAssertTrue(handed.isEmpty, "Handed off \(handed)")
            handed.removeAll()
            XCTAssertNil(tab.linkPrompt, address)
        }
    }

    /// WebKit refuses a website's file frame by itself and asks Xenon only about one on a local page.
    func testAFrameCannotOpenAFile() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let view = tab.displayWebView()
        view.navigationDelegate = nil
        defer { view.navigationDelegate = tab }
        view.loadHTMLString("<title>Local</title>", baseURL: URL(fileURLWithPath: "/"))
        guard await pageProcessAnswers(view) else { return }
        try await rendered("Local page") { view.title == "Local" && !view.isLoading }
        let capture = NavigationCapture()
        capture.policyTab = tab
        capture.matchingScheme = "file"
        view.navigationDelegate = capture
        _ = try await view.evaluateJavaScript("document.body.appendChild(document.createElement('iframe')).src = 'file:///private/note'")
        await fulfillment(of: [capture.captured], timeout: 15)
        XCTAssertEqual(capture.action?.request.url?.absoluteString, "file:///private/note")
        XCTAssertEqual(capture.action?.targetFrame?.isMainFrame, false)
        XCTAssertEqual(capture.policy, .cancel)
    }

    func testOnlyXenonCanEnterTheBundledChangelog() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let updates = UpdateNotices(defaults: fixture.defaults, reports: nil, preview: true)
        let browser = fixture.launch(updates: updates)
        await browser.tabManager.finishRestoration()
        await browser.privacy.prepareContentRules()
        let tab = browser.tabManager.newTab()
        let view = tab.displayWebView()
        let window = try showing(view)
        defer { window.isHidden = true; window.rootViewController = nil }
        let page = try LocalPageFixture { _ in
            ("text/html", Data("<a href='xenon-bundled://xenonbrowser.com/changelog'>Notes</a>".utf8))
        }
        let url = try page.url()
        guard await completedNavigation(of: tab, action: { tab.load(url) }) else { return }
        let readable = try await underHostCeiling("Changelog fetch settled") {
            let result = try await view.callAsyncJavaScript("""
                try { return (await (await fetch(document.links[0].href)).text()).length > 0; }
                catch { return false; }
                """, arguments: [:], contentWorld: .page)
            return try XCTUnwrap(result as? Bool)
        }
        XCTAssertEqual(readable, false, "A website read the offline changelog")
        func decision(for trigger: () async throws -> Void) async throws -> WKNavigationActionPolicy {
            let capture = NavigationCapture()
            capture.policyTab = tab
            view.navigationDelegate = capture
            let entry = try XCTUnwrap(view.backForwardList.currentItem)
            defer { view.navigationDelegate = tab }
            try await trigger()
            await fulfillment(of: [capture.captured], timeout: 15)
            // WebKit selects the entry it is asked for first. Until the page process hears that Back was refused, the
            // next Back would start one entry too far.
            try await rendered("The refused navigation left the page's history entry") { view.backForwardList.currentItem === entry }
            let action = try XCTUnwrap(capture.action)
            XCTAssertEqual(action.request.url?.absoluteString, "xenon-bundled://xenonbrowser.com/changelog")
            return try XCTUnwrap(capture.policy)
        }
        let policy = try await decision { _ = try await view.evaluateJavaScript("document.links[0].click()") }
        XCTAssertEqual(policy, .cancel, "A website could open the internal scheme")

        let notes = ReleaseNotes.page(BrowserStore.version)
        guard await completedNavigation(of: tab, action: { tab.load(notes, prefersBundled: true) }) else { return }
        XCTAssertEqual(tab.url, notes)
        guard await completedNavigation(of: tab, action: {
            view.evaluateJavaScript("location.href = '/changelog'", completionHandler: nil)
        }) else { return }
        XCTAssertEqual(view.url?.absoluteString, "xenon-bundled://xenonbrowser.com/changelog")
        XCTAssertEqual(tab.url?.absoluteString, "https://xenonbrowser.com/changelog")
        let body = try await view.evaluateJavaScript("document.body.innerText")
        XCTAssertTrue(try XCTUnwrap(body as? String).contains(BrowserStore.version))

        guard await completedNavigation(of: tab, action: { tab.load(url) }) else { return }
        let scripted = try await decision { _ = try await view.evaluateJavaScript("history.back()") }
        XCTAssertEqual(scripted, .cancel, "A website could return to bundled notes through history")
        // Like a swipe, WebKit's own history navigation bypasses BrowserTab.goBack().
        let back = try await decision { _ = view.goBack() }
        XCTAssertEqual(back, .allow, "WebKit Back could not return to the bundled history entry")
    }

    func testOnlyMissingPasscodeAllowsTheUnavailableFallback() async {
        final class Unavailable: LAContext {
            var failure: NSError?
            override func canEvaluatePolicy(_ policy: LAPolicy, error: NSErrorPointer) -> Bool {
                error?.pointee = failure
                return false
            }
        }
        let context = Unavailable()
        func allowed(_ error: NSError?, fallback: Bool = true) async -> Bool {
            context.failure = error
            return await PrivacyController.authenticate("Show private tabs", using: context, ifUnavailable: fallback)
        }
        let noPasscode = LAError(.passcodeNotSet) as NSError
        let privateTabs = await allowed(noPasscode)
        let profile = await allowed(noPasscode, fallback: false)
        XCTAssertTrue(privateTabs)
        XCTAssertFalse(profile)
        let other = NSError(domain: "fixture", code: noPasscode.code)
        for error in [LAError(.biometryLockout) as NSError, LAError(.notInteractive) as NSError, other, nil] {
            let opened = await allowed(error)
            XCTAssertFalse(opened, "Opened protected content for \(String(describing: error))")
        }
    }

    func testLockDuringAppHandoffDiscardsTheReply() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser(authenticateOwner: { _ in true })
        await browser.privacy.prepareContentRules()
        await browser.privacy.setPrivateLock(true)
        let tab = browser.tabManager.newTab(isPrivate: true)
        let view = tab.displayWebView()
        let page = try XCTUnwrap(URL(string: "https://source.test/"))
        await completedNavigation(of: tab) {
            view.loadHTMLString("<a href='https://other.test/'>Web</a><a href='maps://place'>Map</a>", baseURL: page)
        }
        let original = try XCTUnwrap(tab.currentNavigation)
        tab.standIn.linkVerdict = { _ in .open(nil) }
        tab.standIn.handLink = { [weak browser] _, _ in
            browser?.privacy.relock()
            return false
        }
        for index in 0...1 {
            let capture = NavigationCapture()
            view.navigationDelegate = capture
            _ = try await view.evaluateJavaScript("document.links[\(index)].click()")
            await fulfillment(of: [capture.captured], timeout: 15)
            let action = try XCTUnwrap(capture.action)
            view.navigationDelegate = tab
            XCTAssertFalse(tab.isPrivateLocked())
            let (decision, _) = await tab.webView(view, decidePolicyFor: action, preferences: WKWebpagePreferences())
            XCTAssertTrue(tab.isPrivateLocked(), "The handoff must reach the app")
            XCTAssertEqual(decision, .cancel)
            XCTAssertNil(tab.linkPrompt, "A late scheme failure must not present a question")
            XCTAssertTrue(tab.currentNavigation === original, "A late web failure must not start a fallback load")
            await browser.privacy.unlockPrivate()
        }
    }

    func testReplacementDuringScriptReadCancelsTheOldPolicy() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        fixture.defaults.set(DarkPageMode.off.rawValue, forKey: BrowserTab.darkPagesKey)
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let local = try LocalPageFixture { _ in ("text/html", Data("Old".utf8)) }
        let page = try local.url()
        browser.privacy.updateSite(for: page) { $0.darkPage = true }
        // Capture away from the blank tab so its prewarm never sees the old site's dark preference.
        let source = WKWebView()
        let capture = NavigationCapture()
        capture.captureResponse = true
        source.navigationDelegate = capture
        let first = try XCTUnwrap(source.load(URLRequest(url: page)))
        await fulfillment(of: [capture.captured], timeout: 15)
        let action = try XCTUnwrap(capture.action)
        let response = try XCTUnwrap(capture.response)
        let next = NavigationCapture()
        source.navigationDelegate = next
        let second = try XCTUnwrap(source.loadHTMLString("New", baseURL: nil))
        await fulfillment(of: [next.captured], timeout: 15)
        let tab = browser.tabManager.newTab()
        let view = tab.displayWebView()
        try await rendered("The blank tab installed its initial scripts") { tab.pageScriptsReady }
        let controller = view.configuration.userContentController
        func darkAtStart() -> Bool { controller.userScripts.contains { $0.source == "__xenonSetDark(true)" } }
        XCTAssertFalse(darkAtStart())
        let reading = PageScripts.reading
        defer {
            PageScripts.reading = reading
            PageScripts.loaded = true
        }
        for navigation in [first, second] {
            // Replace the navigation inside the read, before policy can stage the old site's scripts.
            var stagedOldRules = false
            PageScripts.loaded = false
            PageScripts.reading = Task { @MainActor in
                tab.webView(view, didStartProvisionalNavigation: navigation)
                tab.standIn.isExcepted = { url in
                    if url == page { stagedOldRules = true }
                    return url == page
                }
            }
            if navigation === first {
                let (decision, _) = await tab.webView(view, decidePolicyFor: action, preferences: WKWebpagePreferences())
                XCTAssertEqual(decision, .cancel)
                XCTAssertFalse(tab.allowedNavigation)
            } else {
                let decision = await tab.webView(view, decidePolicyFor: response)
                XCTAssertEqual(decision, .cancel)
                XCTAssertFalse(tab.allowedResponse)
            }
            XCTAssertTrue(tab.currentNavigation === navigation)
            tab.standIn.isExcepted = nil
            XCTAssertFalse(stagedOldRules)
            XCTAssertFalse(darkAtStart())
        }
    }

    func testSharingUsesCurrentLinkSettingsWithoutChangingThePage() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let url = try XCTUnwrap(URL(string: "https://news.example.test/article?fbclid=abc"))
        browser.profile.preferences.privacy.stripTrackingParameters = false
        browser.open(url)
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        XCTAssertEqual(tab.shareableURL, url)
        browser.profile.preferences.privacy.stripTrackingParameters = true
        XCTAssertEqual(tab.shareableURL?.absoluteString, "https://news.example.test/article")
        XCTAssertEqual(tab.url, url)
        browser.privacy.toggleShields(for: tab, feedback: .silent)
        XCTAssertEqual(tab.shareableURL, url)
        XCTAssertEqual(browser.tabManager.newTab(select: false, url: url).url, url)
    }

    func testPrivateWebsiteChangesNeverSaveTheHost() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let url = try XCTUnwrap(URL(string: "https://private.example.test/article"))
        let tab = browser.tabManager.newTab(isPrivate: true, url: url)
        browser.privacy.setZoom(1.5, for: tab)
        browser.privacy.toggleShields(for: tab)
        tab.setDarkPageOverride(true, for: url)
        XCTAssertEqual(tab.effectiveZoom, 1.5)
        XCTAssertTrue(browser.privacy.siteHasOwnSettings(url, in: tab))
        browser.tabManager.close(tab)
        await browser.profile.snapshots.finish()

        let reopened = await fixture.browser()
        XCTAssertEqual(reopened.privacy.site(for: url), SiteSettings())
        XCTAssertTrue(reopened.privacy.shieldsAreEnabled(for: url))
        for key in [BrowserStore.Keys.sites, BrowserStore.Keys.shieldExceptions] {
            XCTAssertEqual(fixture.defaults.writeCount(key), 0, key)
        }
    }

    func testPrivateWebsiteChoicesLastUntilTheProfilesLastPrivateTabCloses() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let second = fixture.launch(sceneID: "second", sharing: browser)
        await second.tabManager.finishRestoration()
        let other = try BrowserFixture()
        defer { other.remove() }
        let independent = await other.browser()
        let url = try XCTUnwrap(URL(string: "https://news.example.test/story"))
        let tracked = url.appending(queryItems: [URLQueryItem(name: "fbclid", value: "abc")])
        browser.profile.preferences.privacy.stripTrackingParameters = true
        let regular = browser.tabManager.newTab(url: url)
        browser.privacy.setZoom(1.25, for: regular)
        browser.privacy.toggleShields(for: regular)
        let first = browser.tabManager.newTab(isPrivate: true, url: url)
        let peer = second.tabManager.newTab(isPrivate: true, url: url)
        XCTAssertEqual(first.effectiveZoom, 1.25)
        XCTAssertEqual(first.cleanLink(tracked), tracked)
        browser.privacy.setZoom(1.5, for: first)
        browser.privacy.toggleShields(for: first)
        first.setDarkPageOverride(true, for: url)
        browser.tabManager.close(first)
        XCTAssertEqual(peer.effectiveZoom, 1.5)
        XCTAssertEqual(peer.darkPageOverride(for: url), true)
        XCTAssertEqual(peer.cleanLink(tracked), url)
        XCTAssertEqual(regular.effectiveZoom, 1.25)
        XCTAssertEqual(regular.cleanLink(tracked), tracked)
        let unrelated = independent.tabManager.newTab(isPrivate: true, url: url)
        XCTAssertNil(unrelated.siteSettings(url).zoom)
        XCTAssertNil(unrelated.darkPageOverride(for: url))

        browser.profile.discard(sceneID: "second")
        let fresh = browser.tabManager.newTab(isPrivate: true, url: url)
        XCTAssertEqual(fresh.effectiveZoom, 1.25)
        XCTAssertNil(fresh.darkPageOverride(for: url))
        XCTAssertEqual(fresh.cleanLink(tracked), tracked)
        await browser.profile.snapshots.finish()
        XCTAssertEqual(try fixture.read([String: SiteSettings].self, key: BrowserStore.Keys.sites),
                       ["news.example.test": SiteSettings(zoom: 1.25)])
        XCTAssertEqual(try fixture.read([String].self, key: BrowserStore.Keys.shieldExceptions), ["news.example.test"])
    }

    func testAFailedPageSharesTheDestinationItCouldNotOpen() throws {
        let earlier = try XCTUnwrap(URL(string: "https://earlier.example/"))
        let destination = try XCTUnwrap(URL(string: "https://failed.example/article"))
        let tab = BrowserTab(url: earlier, websiteDataStore: .nonPersistent()).hosted()
        let view = tab.displayWebView()
        let attempt = try XCTUnwrap(view.loadHTMLString("", baseURL: nil))
        tab.webView(view, didStartProvisionalNavigation: attempt)
        tab.webView(view, didFailProvisionalNavigation: attempt, withError: URLError(
            .cannotConnectToHost, userInfo: [NSURLErrorFailingURLErrorKey: destination]))
        XCTAssertNotNil(tab.pageError)
        XCTAssertEqual(tab.shareableURL, destination, "Share offers the address that failed, not the page before it")
    }

    func testHTTPSFirstHonorsShieldsAndSiteExceptions() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let tab = browser.tabManager.newTab()
        let view = tab.displayWebView()
        let capture = NavigationCapture()
        view.navigationDelegate = capture
        let url = try XCTUnwrap(URL(string: "http://example.test/page"))
        view.load(URLRequest(url: url))
        await fulfillment(of: [capture.captured], timeout: 15)
        let action = try XCTUnwrap(capture.action)
        view.navigationDelegate = tab

        func check(_ settings: PrivacySettings, _ expected: WKWebpagePreferences.UpgradeToHTTPSPolicy,
                   line: UInt = #line) async {
            tab.configurePrivacy(ruleList: nil, filters: [], settings: settings)
            let preferences = WKWebpagePreferences()
            preferences.preferredHTTPSNavigationPolicy = .errorOnFailure
            let (decision, result) = await tab.webView(view, decidePolicyFor: action, preferences: preferences)
            XCTAssertEqual(decision, .allow, line: line)
            XCTAssertEqual(result.preferredHTTPSNavigationPolicy, expected, line: line)
        }
        await check(PrivacySettings(upgradeConnections: true), .automaticFallbackToHTTP)
        await check(PrivacySettings(upgradeConnections: false), .keepAsRequested)
        await check(PrivacySettings(shieldLevel: .off, upgradeConnections: true), .keepAsRequested)
        tab.standIn.isExcepted = { $0.host == url.host }
        await check(PrivacySettings(upgradeConnections: true), .keepAsRequested)
    }

    /// Records the requests WebKit applied a content rule to. WebKit blocks third-party cookies by itself too, so
    /// the request alone cannot show whether Xenon's rule ran.
    private final class AppliedRules: NSObject, WKNavigationDelegate {
        var urls: [URL] = []
        var lists: Set<String> = []
        let finished = XCTestExpectation(description: "The page finished loading")

        @objc(_webView:contentRuleListWithIdentifier:performedAction:forURL:)
        func applied(_ webView: WKWebView, list: String, action: NSObject, url: URL) {
            urls.append(url)
            lists.insert(list)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finished.fulfill() }
    }

    func testSavedExceptionTurnsOffBuiltInRulesOnlyOnItsSiteAfterLaunch() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let excepted = try XCTUnwrap(URL(string: "http://bücher.example/"))
        let other = try XCTUnwrap(URL(string: "http://other.example/"))
        try fixture.write([try XCTUnwrap(DomainName.normalize(excepted.host))], key: "browser.shieldExceptions.v1")
        let local = try LocalPageFixture { _ in ("text/javascript", Data()) }
        let thirdParty = try local.url("/widget.js")
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let view = browser.tabManager.newTab().displayWebView()
        for (site, applied) in [(excepted, []), (other, [thirdParty])] {
            let page = AppliedRules()
            view.navigationDelegate = page
            view.loadHTMLString("<script src='\(thirdParty)'></script>", baseURL: site)
            guard await pageProcessAnswers(view) else { return }
            await fulfillment(of: [page.finished], timeout: 15)
            XCTAssertEqual(page.urls, applied, "\(site)")
        }
    }

    func testLaterWindowReusesTheProfilesBuiltInRules() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        var compiled: [String] = []
        let lists = FilterLists(defaults: fixture.defaults, directory: fixture.directory, bundled: [:],
                                store: fixture.ruleStore, lookup: { _, _ in nil }, compiler: { store, id, json in
            compiled.append(id)
            return try await store.compileContentRuleList(forIdentifier: id, encodedContentRuleList: json)
        })
        let first = await fixture.browser(filterLists: lists)
        await first.privacy.prepareContentRules()
        XCTAssertEqual(compiled.count, 1)
        let second = fixture.launch(sceneID: "second", sharing: first)
        await second.tabManager.finishRestoration()
        await second.privacy.prepareContentRules()
        XCTAssertTrue(second.privacy.rulesReady)
        XCTAssertNil(second.privacy.privacyError)
        XCTAssertEqual(compiled.count, 1, "A second window must reuse the live list even if WebKit evicts its disk entry")
    }

    func testOnlyTheLatestWindowCommitsBuiltInRules() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let first = #"[{"trigger":{"url-filter":"first"},"action":{"type":"block"}}]"#
        let second = #"[{"trigger":{"url-filter":"second"},"action":{"type":"block"}}]"#
        let started = expectation(description: "First window compiling shields")
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        var compiles = 0
        let lists = FilterLists(defaults: fixture.defaults, directory: fixture.directory, bundled: [:],
                                store: fixture.ruleStore, compiler: { store, id, json in
            compiles += 1
            if compiles == 1 {
                started.fulfill()
                var iterator = gate.stream.makeAsyncIterator()
                _ = await iterator.next()
            }
            return try await store.compileContentRuleList(forIdentifier: id, encodedContentRuleList: json)
        })
        let slow = Task { try await lists.builtInRules(first) }
        await fulfillment(of: [started], timeout: 15)
        let joined = expectation(description: "Another window requesting the same shields")
        let peer = Task {
            joined.fulfill()
            return try await lists.builtInRules(first)
        }
        await fulfillment(of: [joined], timeout: 15)
        let newer = try await lists.builtInRules(second)
        gate.continuation.finish()
        let older = try await slow.value
        let shared = try await peer.value
        XCTAssertEqual(older.identifier, shared.identifier)
        XCTAssertEqual(compiles, 2)
        let key = "xenon.filters.shields"
        XCTAssertEqual(fixture.defaults.string(forKey: key), newer.identifier)
        let kept = await fixture.ruleStore.availableIdentifiers() ?? []
        XCTAssertTrue(kept.contains(newer.identifier))

        // Switching back uses the cached first list and retires the second.
        _ = try await lists.builtInRules(first)
        XCTAssertEqual(compiles, 2)
        XCTAssertEqual(fixture.defaults.string(forKey: key), older.identifier)
        let remaining = await fixture.ruleStore.availableIdentifiers() ?? []
        XCTAssertEqual(remaining, [older.identifier])
    }

    /// The user allows every embedded site its cookies. `frame` is the frame that reported itself.
    private final class CookieAccess: NSObject, WKScriptMessageHandler, WKUIDelegate {
        private(set) var frame: WKFrameInfo?
        private(set) var asked: [String] = []
        let loaded = XCTestExpectation(description: "The embedded frame loaded")

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            frame = message.frameInfo
            loaded.fulfill()
        }

        @objc(_webView:requestStorageAccessPanelForDomain:underCurrentDomain:completionHandler:)
        func panel(_ webView: WKWebView, domain: String, page: String, answer: @escaping (Bool) -> Void) {
            asked.append(domain)
            answer(true)
        }
    }

    /// The `Cookie` headers localhost receives from a page on 127.0.0.1 that embeds it: from the frame, image and
    /// script before the frame has access to its cookies, and from the frame once the user allowed it. `kept` is what
    /// the frame itself can then read. Localhost has a cookie from an earlier visit, and its frame's response sets a
    /// partitioned one.
    private func embeddedCookies(isPrivate: Bool = false, _ prepare: (BrowserStore) -> Void = { _ in })
        async throws -> (before: [String], after: [String], kept: String) {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let local = try LocalPageFixture(setsCookies: [
            "/visit": "visited=1; Path=/; Max-Age=3600",
            "/frame": "partitioned=1; Path=/; Max-Age=3600; SameSite=None; Secure; Partitioned"
        ]) { path in
            switch path {
            case "/frame": ("text/html", Data("<script>webkit.messageHandlers.embedded.postMessage(0)</script>".utf8))
            case "/image": ("image/png", LocalPageFixture.pixel)
            case "/script": ("text/javascript", Data())
            default: ("text/html", Data("<p>Page</p>".utf8))
            }
        }
        let page = try local.url()
        let site = try XCTUnwrap(URL(string: "http://localhost:\(XCTUnwrap(page.port))"))
        let browser = await fixture.browser()
        prepare(browser)
        await browser.privacy.prepareContentRules()
        let tab = browser.tabManager.newTab(isPrivate: isPrivate)
        let view = tab.displayWebView()
        let window = try showing(view)
        defer { window.isHidden = true }
        let access = CookieAccess()
        view.configuration.userContentController.add(access, name: "embedded")
        view.uiDelegate = access

        // WebKit refuses access without asking until the user has interacted with the embedded site itself.
        await completedNavigation(of: tab) { tab.load(site.appending(path: "visit")) }
        let store = view.configuration.websiteDataStore
        let selector = NSSelectorFromString("_logUserInteraction:completionHandler:")
        XCTAssertTrue(store.responds(to: selector), "WebKit renamed \(selector)")
        guard store.responds(to: selector) else { throw CancellationError() }
        typealias Log = @convention(c) (NSObject, Selector, URL, @escaping @convention(block) () -> Void) -> Void
        let log = unsafeBitCast(store.method(for: selector), to: Log.self)
        await withCheckedContinuation { done in log(store, selector, site) { done.resume() } }

        await completedNavigation(of: tab) { tab.load(page) }
        _ = try await view.callAsyncJavaScript("""
            const frame = document.createElement('iframe');
            frame.src = site + '/frame';
            document.body.append(frame);
            """, arguments: ["site": site.absoluteString], contentWorld: .page)
        await fulfillment(of: [access.loaded], timeout: 15)
        let frame = try XCTUnwrap(access.frame)
        // The page asks for the image and script itself, after the frame has tried to keep its cookie.
        _ = try await view.callAsyncJavaScript("""
            for (const [tag, path] of [['img', '/image'], ['script', '/script']]) await new Promise((loaded, failed) => {
              const element = Object.assign(document.createElement(tag), {onload: loaded, onerror: failed});
              element.src = site + path;
              document.body.append(element);
            });
            """, arguments: ["site": site.absoluteString], contentWorld: .page)
        let kept = try await view.callAsyncJavaScript("""
            await fetch('/before', {credentials: 'include'});
            await document.requestStorageAccess();
            await fetch('/after', {credentials: 'include'});
            return document.cookie;
            """, in: frame, contentWorld: .page)
        XCTAssertEqual(access.asked, ["localhost"])
        let sorted = { (cookies: String) in cookies.components(separatedBy: "; ").sorted().joined(separator: "; ") }
        return (["/frame", "/image", "/script", "/before"].flatMap { local.sentCookies($0).map(sorted) },
                local.sentCookies("/after").map(sorted), sorted(try XCTUnwrap(kept as? String)))
    }

    /// WebKit's own block follows the access a user grants but lets partitioned cookies through without any, so the
    /// built-in rule stays although it also holds back the cookies of a frame that has access (XEN-590).
    func testBlockingThirdPartyCookiesSendsNoneFromEmbeddedContent() async throws {
        for isPrivate in [false, true] {
            let cookies = try await embeddedCookies(isPrivate: isPrivate)
            XCTAssertEqual(cookies.before, ["", "", "", ""], "private: \(isPrivate)")
            XCTAssertEqual(cookies.after, [""], "private: \(isPrivate)")
            XCTAssertEqual(cookies.kept, "visited=1", "private: \(isPrivate)")
        }
    }

    func testAllowingThirdPartyCookiesLeavesThemToWebKit() async throws {
        let cases: [(name: String, prepare: (BrowserStore) -> Void)] = [
            ("setting off", { $0.profile.preferences.privacy.blockThirdPartyCookies = false }),
            ("Shields off for the site", { $0.profile.shieldExceptions.insert("127.0.0.1") })
        ]
        for (name, prepare) in cases {
            let cookies = try await embeddedCookies(prepare)
            XCTAssertEqual(cookies.before, ["", "partitioned=1", "partitioned=1", "partitioned=1"], name)
            XCTAssertEqual(cookies.after, ["partitioned=1; visited=1"], name)
            XCTAssertEqual(cookies.kept, "partitioned=1; visited=1", name)
        }
    }

    func testTurningOffBuiltInRulesDetachesThemFromEveryOpenTabUntilTheyReturn() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let site = try XCTUnwrap(URL(string: "http://other.example/"))
        let local = try LocalPageFixture { _ in ("text/javascript", Data()) }
        let thirdParty = try local.url("/widget.js")
        let first = await fixture.browser()
        let second = fixture.launch(sceneID: "second", sharing: first)
        await second.tabManager.finishRestoration()
        let windows = [first, second]
        let views = windows.map { $0.tabManager.newTab().displayWebView() }
        let steps: [(String, PrivacySettings, [URL])] = [
            ("standard", PrivacySettings(), [thirdParty]),
            ("off", PrivacySettings(shieldLevel: .off), []),
            ("standard again", PrivacySettings(), [thirdParty]),
            ("every built-in rule off", PrivacySettings(blockThirdPartyCookies: false, blockFingerprinting: false), []),
            ("aggressive", PrivacySettings(shieldLevel: .aggressive), [thirdParty])
        ]
        for (name, settings, applied) in steps {
            first.profile.preferences.privacy = settings
            for (window, view) in zip(windows, views) {
                await window.privacy.prepareContentRules()
                XCTAssertNil(window.privacy.privacyError, name)
                let page = AppliedRules()
                view.navigationDelegate = page
                view.loadHTMLString("<script src='\(thirdParty)'></script>", baseURL: site)
                guard await pageProcessAnswers(view) else { return }
                await fulfillment(of: [page.finished], timeout: 15)
                XCTAssertEqual(page.urls, applied, name)
            }
        }
    }

    func testLocalPageFixtureRejectsTLSUpgradeProbeImmediately() async throws {
        let local = try LocalPageFixture { _ in ("text/html", Data("<p>ok</p>".utf8)) }
        let url = try local.url("/")
        let port = try XCTUnwrap(url.port.flatMap { NWEndpoint.Port(rawValue: UInt16($0)) })
        let client = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
        let queue = DispatchQueue(label: "XenonTests.TLSProbe")
        let closed = expectation(description: "Fixture closed the non-HTTP TLS probe immediately")
        client.stateUpdateHandler = { state in
            guard case .ready = state else { return }
            // TLS 1.0 record header (0x16 0x03 0x01) as WebKit's automaticFallbackToHTTP sends before falling back.
            let clientHello = Data([0x16, 0x03, 0x01, 0x00, 0x05, 0x01, 0x00, 0x00, 0x01, 0x00])
            client.send(content: clientHello, completion: .contentProcessed { _ in
                client.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, complete, error in
                    if complete || error != nil { closed.fulfill() }
                }
            })
        }
        client.start(queue: queue)
        defer { client.cancel() }
        await fulfillment(of: [closed], timeout: 1)
        XCTAssertEqual(local.traffic("/").unfinished, 0,
                       "A rejected TLS probe must not remain counted as an unfinished HTTP request")
    }

    func testFingerprintProtectionPreservesWebKitDeviceMemorySupport() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let tab = browser.tabManager.newTab(isPrivate: true)
        let view = tab.displayWebView()
        let html = """
        <script>
          window.firstRead = ['deviceMemory' in navigator, navigator.globalPrivacyControl];
        </script>
        """
        for address in ["https://www.homedepot.com/b/RYOBI/Tool-Savings/N-5yc1vZm5dZ1z1zuqf", "https://shop.example/"] {
            let url = try XCTUnwrap(URL(string: address))
            await completedNavigation(of: tab) { view.loadHTMLString(html, baseURL: url) }
            // The isolated world sees WebKit's native navigator without the page's privacy overrides.
            let native = try await view.callAsyncJavaScript("return 'deviceMemory' in navigator", contentWorld: .defaultClient)
            let observed = try await view.evaluateJavaScript("window.firstRead")
            XCTAssertEqual(observed as? [Bool], [try XCTUnwrap(native as? Bool), true], address)
        }
    }

    func testPermissionPromptsBelongToTheVisibleUnlockedPage() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let host = "video.example"
        // Leaving an empty start page discards its view. This request belongs to a live site.
        let tab = browser.tabManager.newTab(isPrivate: true, url: URL(string: "https://video.example/call"))
        let view = tab.displayWebView()
        XCTAssertEqual(tab.dialogs.permission(in: view, host: host), .prompt)
        XCTAssertEqual(tab.dialogs.permission(in: view, host: ""), .deny)
        browser.tabManager.newTab()
        XCTAssertEqual(tab.dialogs.permission(in: view, host: host), .deny)
        browser.tabManager.openInSplitView(tab)
        XCTAssertEqual(tab.dialogs.permission(in: view, host: host), .prompt)
        fixture.defaults.set(true, forKey: PrivacyController.privateLockKey)
        XCTAssertEqual(tab.dialogs.permission(in: view, host: host), .deny)
        browser.tabManager.close(tab)
        fixture.defaults.set(false, forKey: PrivacyController.privateLockKey)
        XCTAssertEqual(tab.dialogs.permission(in: view, host: host), .deny)
    }

    /// Supplying a URL to newTab would queue a second load while privacy rules are pending.
    private func inlinePage(_ html: String, at page: URL, in browser: BrowserStore, isPrivate: Bool = false,
                            file: StaticString = #filePath, line: UInt = #line) async -> (BrowserTab, WKWebView) {
        let tab = browser.tabManager.newTab(isPrivate: isPrivate)
        let view = tab.displayWebView()
        await completedNavigation(of: tab, action: { view.loadHTMLString(html, baseURL: page) }, file: file, line: line)
        return (tab, view)
    }

    func testLocationChoiceBelongsToOneSiteInVisibleRegularTabs() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let allowed = URL(string: "https://www.maps.example/")!, declined = URL(string: "https://ads.maps.example/")!
        browser.privacy.updateSite(for: allowed) { $0.location = true }
        browser.privacy.updateSite(for: declined) { $0.location = false }
        let (regular, view) = await inlinePage("Maps", at: allowed, in: browser)
        var decision = await regular.dialogs.locationPermission(in: view, host: "www.maps.example")
        XCTAssertEqual(decision, .grant)
        decision = await regular.dialogs.locationPermission(in: view, host: "ads.maps.example")
        XCTAssertEqual(decision, .deny)
        decision = await regular.dialogs.locationPermission(in: view, host: "video.example")
        XCTAssertEqual(decision, .prompt)

        let secret = browser.tabManager.newTab(isPrivate: true, url: allowed), secretView = secret.displayWebView()
        decision = await regular.dialogs.locationPermission(in: view, host: "www.maps.example")
        XCTAssertEqual(decision, .deny, "A hidden tab")
        for host in ["www.maps.example", "ads.maps.example"] {
            decision = await secret.dialogs.locationPermission(in: secretView, host: host)
            XCTAssertEqual(decision, .prompt, "A private tab must not learn a regular tab's choice")
        }
        XCTAssertFalse(browser.privacy.siteHasOwnSettings(allowed, in: secret))
        browser.privacy.resetSite(for: secret)
        XCTAssertEqual(browser.privacy.site(for: allowed).location, true, "Resetting a private tab's site keeps the regular choice")
        browser.tabManager.select(regular)
        browser.noteBackgrounding()
        decision = await regular.dialogs.locationPermission(in: view, host: "www.maps.example")
        XCTAssertEqual(decision, .deny, "A backgrounded window")
    }

    /// A page can ask while it is being left, and WebKit can name the next page's site for it.
    func testPageBeingLeftCannotUseTheNextSitesLocationChoice() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let source = URL(string: "https://source.example/")!, allowed = URL(string: "https://maps.example/")!
        browser.privacy.updateSite(for: allowed) { $0.location = true }
        let (tab, view) = await inlinePage("Source", at: source, in: browser)
        let next = try XCTUnwrap(view.loadHTMLString("Maps", baseURL: allowed))
        tab.webView(view, didStartProvisionalNavigation: next)
        var decision = await tab.dialogs.locationPermission(in: view, host: "maps.example")
        XCTAssertEqual(decision, .prompt, "Only a question can answer a page that is on its way out")
        tab.webView(view, didCommit: next)
        decision = await tab.dialogs.locationPermission(in: view, host: "maps.example")
        XCTAssertEqual(decision, .grant)
    }

    func testChangingLocationReloadsOnlyAPageThatHeardAnotherAnswer() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let page = URL(string: "https://maps.example/")!
        let (tab, view) = await inlinePage("Maps", at: page, in: browser)
        var reloads = 0
        func denyLocation() {
            tab.siteSettingsChanged(for: "maps.example", from: SiteSettings(), to: SiteSettings(location: false)) { _ in
                reloads += 1
            }
        }
        denyLocation()
        XCTAssertEqual(reloads, 0, "The page never asked")
        // No window shows this view, so WebKit asks the question and Xenon never learns the answer.
        let decision = await tab.dialogs.locationPermission(in: view, host: "maps.example")
        XCTAssertEqual(decision, .prompt)
        denyLocation()
        XCTAssertEqual(reloads, 1)

        // A question from the page being left says nothing about the one replacing it.
        let next = try XCTUnwrap(view.loadHTMLString("Next", baseURL: page))
        tab.webView(view, didStartProvisionalNavigation: next)
        _ = await tab.dialogs.locationPermission(in: view, host: "maps.example")
        tab.webView(view, didCommit: next)
        denyLocation()
        XCTAssertEqual(reloads, 1)
    }

    /// A question that leaves with its page is not an answer, and a private tab's answer never reaches Xenon.
    func testUnansweredAndPrivateLocationQuestionsSaveNothing() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let page = URL(string: "https://maps.example/")!
        for isPrivate in [false, true] {
            let (tab, view) = await inlinePage("Maps", at: page, in: browser, isPrivate: isPrivate)
            let window = try showing(view)
            defer { window.isHidden = true }
            let root = try XCTUnwrap(window.rootViewController)
            async let decision = tab.dialogs.locationPermission(in: view, host: "maps.example")
            if isPrivate {
                let answer = await decision
                XCTAssertEqual(answer, .prompt)
                XCTAssertNil(root.presentedViewController)
            } else {
                do {
                    defer { tab.endPageInteraction() }
                    try await rendered("Location question", timeout: 5) { root.presentedViewController is UIAlertController }
                }
                let answer = await decision
                XCTAssertEqual(answer, .deny)
            }
            XCTAssertEqual(browser.profile.siteSettings, [:])
        }
    }

    func testServerSignInAsksOnlyForTheVisiblePagesOwnServer() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let page = URL(string: "http://router.example:8080/")!
        let (tab, view) = await inlinePage("Router", at: page, in: browser)
        let window = try showing(view)
        defer { window.isHidden = true }
        let root = try XCTUnwrap(window.rootViewController)
        let basic = NSURLAuthenticationMethodHTTPBasic
        let unasked: [(String, URLProtectionSpace)] = [
            ("another host", signInSpace("ads.example", method: basic)),
            ("another port", signInSpace(port: 80, method: basic)),
            ("another scheme", signInSpace(protocol: "https", method: basic)),
            ("a proxy", URLProtectionSpace(proxyHost: "router.example", port: 8080, type: NSURLProtectionSpaceHTTPProxy,
                                           realm: nil, authenticationMethod: basic)),
            ("a certificate", signInSpace(method: NSURLAuthenticationMethodServerTrust)),
            ("a client certificate", signInSpace(method: NSURLAuthenticationMethodClientCertificate))
        ]
        for (name, space) in unasked {
            let answers = challenge(tab, in: view, space)
            XCTAssertEqual(answers.dispositions, [.performDefaultHandling], name)
            XCTAssertNil(root.presentedViewController, name)
        }
        for method in [basic, NSURLAuthenticationMethodHTTPDigest, NSURLAuthenticationMethodNTLM] {
            let answers = challenge(tab, in: view, signInSpace(method: method))
            XCTAssertTrue(root.presentedViewController is UIAlertController, method)
            XCTAssertEqual(answers.dispositions, [], method)
            tab.dialogs.cancelPanel()
            XCTAssertEqual(answers.dispositions, [.performDefaultHandling], method)
            try await promptLeaves(root)
        }
        browser.tabManager.newTab()
        XCTAssertEqual(challenge(tab, in: view, signInSpace(method: basic)).dispositions, [.performDefaultHandling])
        XCTAssertNil(root.presentedViewController, "A hidden tab")
    }

    func testProvisionalSignInUsesOnlyTheDestinationEvenBeforeWebKitUpdatesItsURL() async throws {
        let destination = try XCTUnwrap(URL(string: "HTTPS://router.example/settings"))
        let basic = NSURLAuthenticationMethodHTTPBasic
        let server = signInSpace(port: 443, protocol: "https", method: basic)
        for previous in [nil, URL(string: "http://old.example:8080/")] {
            let tab = BrowserTab(isPrivate: true, websiteDataStore: .nonPersistent()).hosted()
            let view = tab.displayWebView()
            let window = try showing(view)
            defer { tab.dialogs.cancelPanel(); window.isHidden = true }
            let root = try XCTUnwrap(window.rootViewController)
            if let previous {
                await completedNavigation(of: tab) { view.loadHTMLString("Earlier", baseURL: previous) }
            }
            // Hold the load at the privacy gate so the view still names the old page.
            tab.load(destination)
            XCTAssertFalse(tab.committed)
            XCTAssertEqual(view.url, previous)
            for other in [signInSpace("old.example", method: basic), signInSpace(port: 8443, protocol: "https", method: basic)] {
                XCTAssertEqual(challenge(tab, in: view, other).dispositions, [.performDefaultHandling])
                XCTAssertNil(root.presentedViewController)
                tab.dialogs.cancelPanel()
                try await promptLeaves(root)
            }
            let answers = challenge(tab, in: view, server)
            let prompt = root.presentedViewController as? UIAlertController
            XCTAssertEqual(prompt?.title, "https://router.example")
            XCTAssertNil(prompt?.message)
            XCTAssertTrue(answers.dispositions.isEmpty)
            tab.dialogs.cancelPanel()
            try await promptLeaves(root)
        }
    }

    /// Leaving the page takes its sign-in away, and WebKit hears one answer.
    func testServerSignInLeavesWithItsPage() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let page = URL(string: "http://router.example:8080/")!
        let leaving: [(String, @MainActor (BrowserTab, WKWebView) -> Void)] = [
            ("navigated", { tab, view in tab.webView(view, didStartProvisionalNavigation: view.loadHTMLString("Next", baseURL: nil)) }),
            ("left for another tab", { _, _ in browser.tabManager.newTab(isPrivate: true) }),
            ("closed", { tab, _ in browser.tabManager.close(tab) }),
            ("locked", { _, _ in
                fixture.defaults.set(true, forKey: PrivacyController.privateLockKey)
                browser.noteBackgrounding()
            })
        ]
        for (name, leave) in leaving {
            let (tab, view) = await inlinePage("Router", at: page, in: browser, isPrivate: true)
            let window = try showing(view)
            defer { window.isHidden = true }
            let root = try XCTUnwrap(window.rootViewController)
            let answers = challenge(tab, in: view, signInSpace(method: NSURLAuthenticationMethodHTTPBasic))
            XCTAssertTrue(root.presentedViewController is UIAlertController, name)
            leave(tab, view)
            try await promptLeaves(root)
            XCTAssertEqual(answers.dispositions, [.performDefaultHandling], name)
            tab.dialogs.cancelPanel()
            XCTAssertEqual(answers.dispositions.count, 1, name)
        }
    }

    func testPendingSignInEndsOnceWhenTheAlertOrTabGoesAway() async throws {
        let page = try XCTUnwrap(URL(string: "http://router.example:8080/"))
        for releaseTab in [false, true] {
            var tab: BrowserTab? = BrowserTab(isPrivate: true, websiteDataStore: .nonPersistent()).hosted()
            let view = try XCTUnwrap(tab?.displayWebView())
            let window = try showing(view)
            let root = try XCTUnwrap(window.rootViewController)
            defer { root.dismiss(animated: false); window.isHidden = true }
            await completedNavigation(of: try XCTUnwrap(tab)) { view.loadHTMLString("Router", baseURL: page) }
            let answers = challenge(try XCTUnwrap(tab), in: view, signInSpace(method: NSURLAuthenticationMethodHTTPBasic))
            let alert = try XCTUnwrap(root.presentedViewController as? UIAlertController)
            try await rendered("Sign-in ready") { alert.viewIfLoaded?.window != nil && !alert.isBeingPresented }
            XCTAssertTrue(answers.dispositions.isEmpty)
            if releaseTab {
                let released: @MainActor () -> Bool = { [weak tab] in tab == nil }
                tab = nil
                try await rendered("Tab released", released)
            } else {
                await withCheckedContinuation { done in root.dismiss(animated: false) { done.resume() } }
                try await promptLeaves(root)
                await ScreenRefreshes.wait(1)
            }
            XCTAssertEqual(answers.dispositions, [.performDefaultHandling], releaseTab ? "Tab released" : "Alert dismissed")
            tab?.dialogs.cancelPanel()
            XCTAssertEqual(answers.dispositions.count, 1)
        }
    }

    /// Choosing the other pane's tab changes both panes one after the other, and the page stays in sight throughout.
    func testServerSignInStaysWhileItsPageMovesToTheOtherPane() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let page = URL(string: "http://router.example:8080/")!
        let (tab, view) = await inlinePage("Router", at: page, in: browser)
        let window = try showing(view)
        defer { window.isHidden = true }
        browser.tabManager.newTab()
        browser.tabManager.openInSplitView(tab)
        let answers = challenge(tab, in: view, signInSpace(method: NSURLAuthenticationMethodHTTPBasic))
        XCTAssertTrue(window.rootViewController?.presentedViewController is UIAlertController)
        browser.tabManager.select(tab)
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        XCTAssertEqual(answers.dispositions, [])
        tab.dialogs.cancelPanel()
    }

    /// A server can refuse with nothing to read and no type, as httpbin.org does. That is its page, not a file to save.
    func testCancelledServerSignInWithoutAPageIsNotADownload() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let server = try LocalPageFixture(credentials: "reader:synthetic", refusal: ("application/octet-stream", Data())) { _ in nil }
        let page = try server.url("/settings")
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let tab = browser.tabManager.newTab(isPrivate: true, url: page)
        let downloads = DownloadStore(directory: fixture.directory.appending(path: "Downloads"))
        tab.downloads = downloads
        let window = try showing(tab.displayWebView())
        defer { window.isHidden = true }
        try await completedNavigation(of: tab, action: { tab.load(page) }, during: {
            try await cancelServerSignIn(of: tab, in: window)
        })
        XCTAssertEqual(downloads.transfers.map(\.name), [])
        XCTAssertEqual(tab.loadedWebView?.url, page)
    }

    /// UIKit lets go of a dismissed alert a moment after the call.
    private func promptLeaves(_ root: UIViewController) async throws {
        try await rendered("Sign-in alert dismissed") { root.presentedViewController == nil }
    }

    private func signInSpace(_ host: String = "router.example", port: Int = 8080, protocol scheme: String = "http",
                             method: String) -> URLProtectionSpace {
        URLProtectionSpace(host: host, port: port, protocol: scheme, realm: "Fixture", authenticationMethod: method)
    }

    private final class SignInAnswers: NSObject, URLAuthenticationChallengeSender {
        var dispositions: [URLSession.AuthChallengeDisposition] = []
        func use(_ credential: URLCredential, for challenge: URLAuthenticationChallenge) {}
        func continueWithoutCredential(for challenge: URLAuthenticationChallenge) {}
        func cancel(_ challenge: URLAuthenticationChallenge) {}
    }

    /// Sends the tab a server's question as WebKit does, and records every answer it gives.
    private func challenge(_ tab: BrowserTab, in view: WKWebView, _ space: URLProtectionSpace) -> SignInAnswers {
        let answers = SignInAnswers()
        (tab as WKNavigationDelegate).webView?(view, didReceive: URLAuthenticationChallenge(
            protectionSpace: space, proposedCredential: nil, previousFailureCount: 0, failureResponse: nil,
            error: nil, sender: answers
        )) { disposition, _ in answers.dispositions.append(disposition) }
        return answers
    }

    func testDarkPageDoesNotBorrowADownloadsShieldsException() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let styles = try LocalPageFixture(allowsCrossOrigin: true) { _ in ("text/css", Data("body{color:navy}".utf8)) }
        let sheet = try styles.url("/parent.css")
        let page = try LocalPageFixture { _ in ("text/html", Data("<link rel=stylesheet href='\(sheet)'>".utf8)) }
        let pending = expectation(description: "The exempt destination is awaiting a response")
        let release = DispatchSemaphore(value: 0)
        let file = try LocalPageFixture { path in
            guard path == "/file.bin" else { return nil }
            pending.fulfill()
            if release.wait(timeout: .now() + 15) != .success { XCTFail("Download was not released") }
            return ("application/octet-stream", Data([1, 2, 3]))
        }
        let destination = try file.url("/file.bin")
        let (_, tab) = try await filteredPage(fixture, styles: styles)
        tab.standIn.isExcepted = { $0.port == destination.port }
        let downloads = DownloadStore(directory: fixture.directory.appending(path: "Downloads"))
        let view = tab.displayWebView()
        let window = try showing(view)
        defer { window.isHidden = true; window.rootViewController = nil }
        let url = try page.url()
        await completedNavigation(of: tab) { tab.load(url) }
        try await observeDownload(downloads, in: tab, returningTo: url, from: file, path: destination.path) {
            defer { release.signal() }
            _ = try await view.callAsyncJavaScript("location.href = target", arguments: ["target": destination.absoluteString],
                                                   contentWorld: .page)
            await fulfillment(of: [pending], timeout: 15)
            let during = try await view.callAsyncJavaScript(readStylesheet, contentWorld: .defaultClient)
            XCTAssertEqual(during as? Bool, false)
            XCTAssertEqual(file.traffic(destination.path).responses, 0)
        }
        let after = try await view.callAsyncJavaScript(readStylesheet, contentWorld: .defaultClient)
        XCTAssertEqual(after as? Bool, false)
        XCTAssertEqual(styles.count("/blocked.css"), 0)
    }

    func testTurningOffDarkPagesRemovesAnOutstandingPreload() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        fixture.defaults.set("On", forKey: BrowserTab.darkPagesKey)
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let started = expectation(description: "Preload reached the server")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let styles = try LocalPageFixture(allowsCrossOrigin: true) { path in
            if path == "/pending.css" {
                started.fulfill()
                if release.wait(timeout: .now() + 15) != .success { XCTFail("Stylesheet was not released") }
            }
            return ("text/css", Data("body{color:navy}".utf8))
        }
        let sheet = try styles.url("/parent.css")
        let local = try LocalPageFixture { _ in ("text/html", Data("<link rel=stylesheet href='\(sheet)'>".utf8)) }
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let view = tab.displayWebView()
        let url = try local.url()
        await completedNavigation(of: tab) { tab.load(url) }
        let child = try styles.url("/pending.css").absoluteString
        let probe = Task { try await DarkPages.allowsStylesheet(child, in: nil, of: view) }
        await fulfillment(of: [started], timeout: 15)
        tab.toggleDarkPage()
        let links = try await view.evaluateJavaScript("document.querySelectorAll('link[rel=preload]').length")
        release.signal()
        let authorized = try await probe.value
        XCTAssertEqual(links as? Int, 0)
        XCTAssertFalse(authorized)
    }

    func testDarkPageWaitsForLinkedSheetToJoinDocument() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let view = tab.displayWebView()
        let window = try showing(view)
        defer { window.isHidden = true; window.rootViewController = nil }
        let local = try LocalPageFixture { _ in ("text/css", Data("body{color:navy}".utf8)) }
        let address = try local.url("/colors.css")
        // WebKit can expose link.sheet during parsing before it appears in document.styleSheets.
        // Hold back that list until the real parser reaches interactive.
        let html = """
            <link rel="stylesheet" href="\(address)">
            <script>
              const link = document.querySelector('link');
              const sheets = document.styleSheets;
              Object.defineProperty(document, 'styleSheets', {
                get: () => document.readyState === 'loading' ? [] : sheets
              });
              window.atStart = [document.readyState, !!link.sheet, document.styleSheets.length];
              window.result = \(PageScripts.app.call("StylesheetAccess", "link.href"));
            </script><body>Form</body>
            """
        await completedNavigation(of: tab) { view.loadHTMLString(html, baseURL: address.deletingLastPathComponent()) }
        let start = try await view.evaluateJavaScript("window.atStart.join(',')")
        XCTAssertEqual(start as? String, "loading,true,0")
        let allowed = try await view.callAsyncJavaScript("return await window.result", contentWorld: .page)
        XCTAssertEqual(allowed as? Bool, true, "WebKit listed the linked stylesheet after parsing")
    }

    func testDarkPageImportsFromAnOpaqueSheetRespectWebKitRules() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let cdn = try LocalPageFixture(allowsCrossOrigin: true) { path in
            let css = path == "/parent.css" ? "@import '/allowed.css'; @import '/blocked.css';" : "body { color: navy }"
            return ("text/css", Data(css.utf8))
        }
        let parent = try cdn.url("/parent.css")
        let local = try LocalPageFixture { _ in
            ("text/html", Data("<link rel=stylesheet href='\(parent)'><body>Article</body>".utf8))
        }
        let (browser, tab) = try await filteredPage(fixture, styles: cdn)
        let view = tab.displayWebView()
        let page = try local.url()
        await completedNavigation(of: tab) { tab.load(page) }
        XCTAssertGreaterThan(cdn.count("/allowed.css"), 0)
        let opaque = try await view.callAsyncJavaScript("""
            try { document.querySelector('link').sheet.cssRules; return false; }
            catch (error) { return error.name === 'SecurityError'; }
            """, contentWorld: .defaultClient)
        XCTAssertEqual(opaque as? Bool, true)
        _ = try await view.evaluateJavaScript("document.cookie = 'fixture=present; path=/'")
        let probe = try await DarkPages.allowsStylesheet(cdn.url("/probe.css").absoluteString, in: nil, of: view)
        XCTAssertTrue(probe)
        XCTAssertEqual(cdn.count("/probe.css"), 1)
        XCTAssertFalse(cdn.sentCookieOrReferrer("/probe.css"), "An extra preload must not send cookies or a referrer")
        let allowed = try await DarkPages.allowsStylesheet(cdn.url("/allowed.css").absoluteString, in: nil, of: view)
        XCTAssertTrue(allowed, "A loaded import can be themed even though its parent hides its rules")
        let blocked = try await view.callAsyncJavaScript(readStylesheet, contentWorld: .defaultClient)
        XCTAssertEqual(blocked as? Bool, false)
        XCTAssertEqual(cdn.count("/blocked.css"), 0)
        await completedNavigation(of: tab) { browser.privacy.toggleShields(for: tab) }
        let exempt = try await view.callAsyncJavaScript(readStylesheet, contentWorld: .defaultClient)
        XCTAssertEqual(exempt as? Bool, true)
        XCTAssertGreaterThan(cdn.count("/blocked.css"), 0)
    }

    func testRefreshProtectsExistingAndNewTabsInAnotherWindow() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let local = try LocalPageFixture { path in
            if path.contains(".png") { return ("image/png", LocalPageFixture.pixel) }
            let html = "<img src='/old.png?slot=\(path)'><img src='/new.png?slot=\(path)'>"
            return ("text/html", Data(html.utf8))
        }
        let bundled = fixture.directory.appending(path: "bundled.txt")
        try edition("1", rule: "/old.png$image").write(to: bundled)
        let update = edition("2", rule: "/new.png$image")
        fixture.defaults.removeObject(forKey: "xenon.filters.checked")
        var downloads = 0
        let lists = FilterLists(defaults: fixture.defaults, directory: fixture.directory.appending(path: "Fetched"),
                                bundled: ["easylist": bundled], store: fixture.ruleStore, fetch: filterReply { url in
            guard url.lastPathComponent == "easylist.txt" else { throw URLError(.notConnectedToInternet) }
            downloads += 1
            return update
        })
        let first = await fixture.browser(filterLists: lists)
        let second = fixture.launch(sceneID: "second", sharing: first)
        await second.tabManager.finishRestoration()
        await first.privacy.prepareContentRules()
        await second.privacy.prepareContentRules()
        let existing = try XCTUnwrap(second.tabManager.selectedTab)
        let before = try local.url("/before")
        await completedNavigation(of: existing) { existing.load(before); _ = existing.displayWebView() }
        XCTAssertEqual(local.count("/new.png?slot=/before"), 1)
        XCTAssertEqual(local.count("/old.png?slot=/before"), 0)
        await first.privacy.refreshFilters()
        await second.privacy.refreshFilters()
        XCTAssertEqual(downloads, 1)
        for (path, tab) in [("/existing", existing), ("/fresh", second.tabManager.newTab(select: false))] {
            let url = try local.url(path)
            await completedNavigation(of: tab) { tab.load(url); _ = tab.displayWebView() }
            XCTAssertEqual(local.count("/old.png?slot=" + path), 1)
            XCTAssertEqual(local.count("/new.png?slot=" + path), 0)
        }
        await second.tabManager.noteLeaving().value
    }

    func testLinkListCleansOpenedLinksAndKeepsItsLastWorkingEdition() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let bundled = fixture.directory.appending(path: "links.txt")
        let fetched = fixture.directory.appending(path: "Fetched")
        try edition("1", rule: "$removeparam=first").write(to: bundled)
        fixture.defaults.removeObject(forKey: "xenon.filters.checked")
        fixture.defaults.removeObject(forKey: "xenon.filters.linkRulesChecked")
        var instant = Date(timeIntervalSince1970: 1_700_000_000)
        let ads = edition("1", rule: "/ad.png$image")
        // AdGuard comments out the header of this list.
        var remote = Data("!".utf8) + edition("2", rule: "$removeparam=second")
        let lists = FilterLists(defaults: fixture.defaults, directory: fetched, bundled: ["adguard-links": bundled],
                                store: fixture.ruleStore, now: { instant }, fetch: filterReply { url in
            if url.lastPathComponent == "easylist.txt" { return ads }
            guard url.lastPathComponent == "17.txt" else { throw URLError(.notConnectedToInternet) }
            return remote
        })
        let browser = await fixture.browser(filterLists: lists)
        let link = try XCTUnwrap(URL(string: "https://example.test/?first=1&second=2&gclid=3"))
        await browser.privacy.prepareContentRules()
        await lists.linkRulesTask?.value
        XCTAssertEqual(browser.privacy.cleanLink(link, isPrivate: false).query, "second=2")
        XCTAssertFalse(lists.sources.contains { $0.id == "adguard-links" }, "Settings offers no second switch")

        await lists.refresh(settings: .init(stripTrackingParameters: false))
        XCTAssertEqual(browser.privacy.cleanLink(link, isPrivate: false).query, "second=2")
        await lists.refresh()
        XCTAssertEqual(browser.privacy.cleanLink(link, isPrivate: false).query, "first=1")
        remote = edition("3", rule: "$removeparam=first")
        await lists.refresh()
        XCTAssertEqual(browser.privacy.cleanLink(link, isPrivate: false).query, "first=1")
        instant.addTimeInterval(86_401)
        remote = Data("<html>Sign in to this network</html>".utf8)
        await lists.refresh()
        XCTAssertEqual(browser.privacy.cleanLink(link, isPrivate: false).query, "first=1")
        remote = edition("3", rule: "$removeparam=first")
        await lists.refresh()
        XCTAssertEqual(browser.privacy.cleanLink(link, isPrivate: false).query, "second=2")

        let reopened = FilterLists(defaults: fixture.defaults, directory: fetched, bundled: [:], store: fixture.ruleStore)
        await reopened.load(compiling: false)
        await reopened.linkRulesTask?.value
        XCTAssertEqual(PrivacySettings().cleanedLink(link, rules: reopened.linkRules).query, "second=2")
    }

    func testChangingOnlyTheSearchEngineSavesWithoutUpdatingPrivacyRules() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        XCTAssertNil(browser.privacy.privacyError)

        var privacyResults = 0
        let observer = onNextChange(of: browser.privacy.privacyError) { privacyResults += 1 }
        browser.profile.preferences.searchEngine = .brave
        await browser.privacy.prepareContentRules()
        await browser.tabManager.noteLeaving().value

        XCTAssertEqual(privacyResults, 0)
        XCTAssertEqual(try fixture.read(BrowserPreferences.self, key: "browser.preferences.v1").searchEngine, .brave)
        withExtendedLifetime(observer) {}
    }

    func testContentBlockersIgnoreHostlessPopupWithoutFeedbackOrReload() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let source = try XCTUnwrap(browser.tabManager.selectedTab)
        let blank = try XCTUnwrap(URL(string: "about:blank"))
        let view = try XCTUnwrap(source.host?.openWindow(source.displayWebView().configuration, url: blank, prompt: nil, from: source))
        let popup = try XCTUnwrap(browser.tabManager.selectedTab)
        XCTAssertEqual(popup.url, blank)
        var loads = 0
        let observer = view.publisher(for: \.isLoading, options: [.new]).sink { if $0 { loads += 1 } }
        defer { observer.cancel() }
        var impacts: [BrowserHaptics.Impact] = []
        browser.haptics.output = { impacts.append($0) }
        browser.haptics.toolbarAction(.contentBlockers) { browser.privacy.toggleShields(for: popup) }()
        await browser.privacy.prepareContentRules()
        XCTAssertTrue(browser.profile.shieldExceptions.isEmpty)
        XCTAssertEqual(loads, 0)
        XCTAssertEqual(impacts.count, 0, "A hostless page cannot change blocking")
    }

    func testContentBlockersConfirmOnlyEffectiveChangesInTheirWindow() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let other = fixture.launch(sceneID: "other", sharing: browser)
        await other.tabManager.finishRestoration()
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let site = try XCTUnwrap(URL(string: "https://example.test/"))
        tab.url = site
        var local: [BrowserHaptics.Impact] = [], remote: [BrowserHaptics.Impact] = []
        browser.haptics.output = { local.append($0) }
        other.haptics.output = { remote.append($0) }
        let toggle = browser.haptics.toolbarAction(.contentBlockers) { browser.privacy.toggleShields(for: tab) }
        toggle()
        XCTAssertEqual(browser.profile.shieldExceptions, ["example.test"])
        XCTAssertEqual(local.count, 1)
        tab.url = try XCTUnwrap(URL(string: "https://sub.example.test/"))
        toggle()
        XCTAssertFalse(browser.privacy.shieldsAreEnabled(for: tab.url))
        XCTAssertEqual(local.count, 1, "The parent exception still applies")
        browser.privacy.resetSite(for: tab)
        XCTAssertEqual(browser.profile.shieldExceptions, ["example.test"])
        tab.url = site
        fixture.defaults.set("Strong", forKey: BrowserHaptics.Strength.key)
        browser.privacy.toggleShields(for: tab) // Page menu
        XCTAssertTrue(browser.profile.shieldExceptions.isEmpty)
        XCTAssertEqual(local.count, 2)
        XCTAssertGreaterThan(try XCTUnwrap(local.last).intensity, try XCTUnwrap(local.first).intensity)
        fixture.defaults.set("Off", forKey: BrowserHaptics.Strength.key)
        toggle()
        XCTAssertEqual(browser.profile.shieldExceptions, ["example.test"])
        XCTAssertEqual(local.count, 2)
        XCTAssertTrue(remote.isEmpty)
        await browser.tabManager.noteLeaving().value
        await other.tabManager.noteLeaving().value
    }

    /// A tab holds an address submitted before its blocking rules arrive, so it reads ready to load only once
    /// its page process, its page scripts and its rules are there. UI tests time the first request from that moment.
    func testNewTabReadsReadyToLoadOnlyOnceItsRulesArrive() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let local = try LocalPageFixture { _ in ("text/html", Data("<p>Requested</p>".utf8)) }
        let ads = fixture.directory.appending(path: "ads.txt")
        try edition("1", rule: "/ad.png$image").write(to: ads)
        var compiled = false
        var tab: BrowserTab?
        var switchDuringLookup: (() -> Void)?
        let filters = FilterLists(defaults: fixture.defaults, directory: fixture.directory.appending(path: "Fetched"),
                                  bundled: ["easylist": ads], store: fixture.ruleStore,
                                  lookup: { store, id in
            if id.contains(".shields."), let switchProfiles = switchDuringLookup {
                switchDuringLookup = nil
                switchProfiles()
            }
            return try await store.contentRuleList(forIdentifier: id)
        },
                                  compiler: { store, id, json in
            if id.contains(".filters.") {
                XCTAssertTrue(tab?.readyToLoad == true,
                              "Built-in shields must unlock waiting tabs before missing filter lists compile")
                compiled = true
            }
            return try await store.compileContentRuleList(forIdentifier: id, encodedContentRuleList: json)
        })
        let browser = await fixture.browser(filterLists: filters)
        defer { browser.tabManager.noteLeaving() }
        let opened = browser.tabManager.newTab(isPrivate: true)
        tab = opened
        // Its page process and page scripts are ready, so only the rules can hold the address.
        let started = expectation(description: "The new tab's page process answered and its page scripts were read")
        let process = opened.$pageProcessReady.combineLatest(opened.$pageScriptsReady).first { $0 && $1 }
            .sink { _ in started.fulfill() }
        await fulfillment(of: [started], timeout: 15)
        process.cancel()
        XCTAssertFalse(opened.readyToLoad, "A tab without its blocking rules would hold the address it reads ready for")
        XCTAssertEqual(opened.loadedWebView?.accessibilityIdentifier, "Page.ready",
                       "BrowserTab must sync Page.ready onto the web view without waiting for SwiftUI updateUIView")

        // Switch back before the original built-in lookup can release its task.
        let profiles = BrowserProfiles(original: browser.profile, support: fixture.directory)
        let other = profiles.create()
        switchDuringLookup = {
            XCTAssertNotNil(profiles.assign(other, to: "single"))
            XCTAssertTrue(profiles.assign(nil, to: "single") === browser)
            browser.returnToForeground()
        }
        await browser.privacy.prepareContentRules()
        await profiles.remove(other)
        XCTAssertNil(switchDuringLookup)
        XCTAssertTrue(compiled)
        XCTAssertTrue(opened.readyToLoad, "Switching back during lookup must release the page waiting for rules")
        let sent = local.nextResponse(for: "/")
        browser.navigate(try local.url("/").absoluteString, in: opened)
        await fulfillment(of: [sent], timeout: 5)
        // UI tests name a missing request by this mark: Xenon sets it before WebKit may send the request.
        XCTAssertTrue(opened.allowedNavigation)
        XCTAssertTrue(["Page.requested", "Page.started", "Page.allowed", "Page.committed"]
                        .contains(opened.loadedWebView?.accessibilityIdentifier ?? ""),
                      "BrowserTab must sync the navigation stage onto the web view before SwiftUI redraws")
    }

    /// UI tests time WebKit's stages of a navigation under ceilings of their own and Xenon's under the interaction
    /// ceiling. On a hosted iPad WebKit asked for a submitted address 2.5–5.8 s after the load while Xenon was idle,
    /// and allowed a created page's navigation up to 5 s before its launching process started it, so only WebKit
    /// asking may mark the page asked and only WebKit starting the load may mark it started.
    func testAPageReadsAskedAndStartedOnlyWhenWebKitReachesThoseStages() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let tab = browser.tabManager.newTab()
        let view = tab.displayWebView()
        let capture = NavigationCapture()
        view.navigationDelegate = capture
        let url = try XCTUnwrap(URL(string: "http://example.test/page"))
        let navigation = try XCTUnwrap(view.load(URLRequest(url: url)))
        await fulfillment(of: [capture.captured], timeout: 15)
        view.navigationDelegate = tab
        let action = try XCTUnwrap(capture.action)
        // Read the page's mark as Xenon allows the navigation, after its own work on the ask.
        var markAtAllowance: String?
        let allowance = tab.$allowedNavigation.dropFirst().filter { $0 }
            .sink { _ in markAtAllowance = view.accessibilityIdentifier }
        defer { allowance.cancel() }
        let (decision, _) = await tab.webView(view, decidePolicyFor: action, preferences: WKWebpagePreferences())
        XCTAssertEqual(decision, .allow)
        XCTAssertEqual(markAtAllowance, "Page.asked", "WebKit asked for the navigation; Xenon had not allowed it")
        XCTAssertEqual(view.accessibilityIdentifier, "Page.requested",
                       "Xenon allowed the navigation; WebKit has not started it")
        tab.webView(view, didStartProvisionalNavigation: navigation)
        XCTAssertEqual(view.accessibilityIdentifier, "Page.started", "WebKit started the page's load")
    }

    private func imageRuleFixture(_ fixture: BrowserFixture) throws -> (LocalPageFixture, FilterLists) {
        let local = try LocalPageFixture { path in
            if path.contains(".png") { return ("image/png", LocalPageFixture.pixel) }
            let slot = path.dropFirst()
            let html = "<title>Local rule fixture</title><img src='/blocked.png?slot=\(slot)'><img src='/allowed.png?slot=\(slot)'>"
            return ("text/html", Data(html.utf8))
        }
        let bundled = fixture.directory.appending(path: "bundled.txt")
        try edition("1", rule: "/blocked.png$image").write(to: bundled)
        let filters = FilterLists(defaults: fixture.defaults, directory: fixture.directory.appending(path: "Fetched"),
                                  bundled: ["easylist": bundled], store: fixture.ruleStore)
        return (local, filters)
    }

    func testMovingATabKeepsItsPendingShieldsReload() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let (local, filters) = try imageRuleFixture(fixture)
        let source = await fixture.browser(filterLists: filters)
        let destination = fixture.launch(sceneID: "second", sharing: source)
        await destination.tabManager.finishRestoration()
        await source.privacy.prepareContentRules()
        await destination.privacy.prepareContentRules()
        let target = try XCTUnwrap(destination.tabManager.selectedTab)
        let tab = try XCTUnwrap(source.tabManager.selectedTab)
        let page = try local.url("/moving")
        let view = tab.displayWebView()
        guard await completedNavigation(of: tab, action: { tab.load(page) }) else { return }
        XCTAssertEqual(local.count("/blocked.png?slot=moving"), 0)
        XCTAssertEqual(source.profile.history.map(\.visitCount), [1])

        var loads = 0
        let observer = view.publisher(for: \.isLoading, options: [.new]).sink { if $0 { loads += 1 } }
        defer { observer.cancel() }
        // Both rule updates need the main actor. Move before either can start.
        source.privacy.toggleShields(for: tab)
        XCTAssertTrue(destination.tabManager.reorder(tab.id, onto: target.id))
        XCTAssertEqual(loads, 0, "Wait for the receiving window's rules")
        let finished = XCTestExpectation(description: "The moved page finished reloading")
        tab.standIn.onNavigation = { _, _, _, _ in finished.fulfill() }
        defer { tab.standIn.onNavigation = nil }
        await source.privacy.prepareContentRules()
        await destination.privacy.prepareContentRules()
        guard loads == 1 else { return XCTFail("Expected one shields reload after transfer, got \(loads)") }
        await fulfillment(of: [finished], timeout: 15)
        XCTAssertTrue(destination.tabManager.selectedTab?.loadedWebView === view)
        XCTAssertEqual(local.count("/moving"), 2)
        XCTAssertEqual(local.count("/blocked.png?slot=moving"), 1)
        XCTAssertEqual(destination.profile.history.map(\.visitCount), [1])
    }

    func testLocalRulesReachFirstAndLazyPagesAndFollowSiteAndPrivateSettings() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let (local, filters) = try imageRuleFixture(fixture)
        let frontURL = try local.url("/front")
        let lazyURL = try local.url("/lazy")
        try fixture.write([
            BrowserFixture.Tab(title: "Front", url: frontURL, group: nil, selected: true),
            BrowserFixture.Tab(title: "Lazy", url: lazyURL, group: nil, selected: nil)
        ], key: "browser.session.v1")
        let browser = await fixture.browser(filterLists: filters)
        defer { browser.tabManager.noteLeaving() }
        await browser.privacy.prepareContentRules()
        XCTAssertEqual(filters.compiledVersions(), ["easylist": "1"])

        let front = try XCTUnwrap(browser.tabManager.selectedTab)
        await completedNavigation(of: front) { _ = front.displayWebView() }
        XCTAssertEqual(local.count("/allowed.png?slot=front"), 1)
        XCTAssertEqual(local.count("/blocked.png?slot=front"), 0)

        await completedNavigation(of: front) { browser.privacy.toggleShields(for: front) }
        XCTAssertEqual(local.count("/allowed.png?slot=front"), 2)
        XCTAssertEqual(local.count("/blocked.png?slot=front"), 1)

        let lazy = try XCTUnwrap(browser.tabManager.tabs.first { $0.url == lazyURL })
        XCTAssertNil(lazy.loadedWebView)
        browser.tabManager.openInSplitView(lazy)
        await completedNavigation(of: lazy) { _ = lazy.displayWebView() }
        XCTAssertEqual(local.count("/allowed.png?slot=lazy"), 1)
        XCTAssertEqual(local.count("/blocked.png?slot=lazy"), 1)

        await completedNavigation(of: front) { browser.privacy.toggleShields(for: front) }
        let privateTab = browser.tabManager.newTab(isPrivate: true, url: try local.url("/private"))
        await completedNavigation(of: privateTab) { _ = privateTab.displayWebView() }
        XCTAssertEqual(local.count("/allowed.png?slot=private"), 1)
        XCTAssertEqual(local.count("/blocked.png?slot=private"), 0)

        await completedNavigation(of: privateTab) { browser.privacy.toggleShields(for: privateTab) }
        XCTAssertEqual(local.count("/blocked.png?slot=private"), 1)
        browser.tabManager.select(front)
        await completedNavigation(of: front) { front.reload() }
        XCTAssertEqual(local.count("/blocked.png?slot=front"), 1, "The regular page still blocks the image")
        XCTAssertEqual(local.count("/allowed.png?slot=front"), 4)
        browser.tabManager.select(privateTab)
        await completedNavigation(of: privateTab) { browser.privacy.toggleShields(for: privateTab) }
        XCTAssertEqual(local.count("/blocked.png?slot=private"), 1)

        fixture.defaults.set(false, forKey: PrivacyController.privateBlockingKey)
        await completedNavigation(of: privateTab) { browser.privacy.refreshPrivacy() }
        XCTAssertEqual(local.count("/allowed.png?slot=private"), 4)
        XCTAssertEqual(local.count("/blocked.png?slot=private"), 2)
    }

    func testAdRulesReachAPagesDataFrame() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let (local, filters) = try imageRuleFixture(fixture)
        let browser = await fixture.browser(filterLists: filters)
        await browser.privacy.prepareContentRules()
        XCTAssertEqual(browser.profile.preferences.privacy.shieldLevel, .standard)
        let page = try local.url("/front")
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let view = tab.displayWebView()
        guard await completedNavigation(of: tab, action: { tab.load(page) }) else { return }
        let answer = try await underHostCeiling("The data frame asked for its images") {
            try await view.callAsyncJavaScript(#"""
                const answer = new Promise(done => addEventListener('message', event => done(event.data), {once: true}));
                document.body.appendChild(document.createElement('iframe')).src = 'data:text/html,' + encodeURIComponent(`<script>
                  const ask = path => new Promise(done => Object.assign(new Image(),
                    {onload: () => done(path + ' loaded'), onerror: () => done(path + ' blocked'), src: '${location.origin}' + path}));
                  Promise.all(['/blocked.png?slot=frame', '/allowed.png?slot=frame'].map(ask)).then(all => parent.postMessage(all, '*'));
                <\/script>`);
                return await answer;
                """#, arguments: [:], contentWorld: .page) as? [String]
        }
        XCTAssertEqual(answer, ["/blocked.png?slot=frame blocked", "/allowed.png?slot=frame loaded"])
        XCTAssertEqual(local.count("/blocked.png?slot=frame"), 0)
        XCTAssertEqual(local.count("/allowed.png?slot=frame"), 1)
    }

    /// The private Block Ads and Trackers switch covers the downloaded lists. Every other protection has its own switch.
    func testPrivateAdBlockingSwitchKeepsCookieAndScriptRules() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let (local, filters) = try imageRuleFixture(fixture)
        fixture.defaults.set(false, forKey: PrivacyController.privateBlockingKey)
        let browser = await fixture.browser(filterLists: filters)
        await browser.privacy.prepareContentRules()
        let site = try XCTUnwrap(URL(string: "http://other.example/"))
        let tab = browser.tabManager.newTab(isPrivate: true)
        let view = tab.displayWebView()
        // Each step has its own addresses, so no answer comes from WebKit's cache.
        func load(_ step: String) async throws -> (page: AppliedRules, image: URL, script: URL)? {
            let image = try local.url("/blocked.png?slot=\(step)"), script = try local.url("/widget.js?slot=\(step)")
            let page = AppliedRules()
            view.navigationDelegate = page
            view.loadHTMLString("<img src='\(image)'><script src='\(script)'></script>", baseURL: site)
            guard await pageProcessAnswers(view) else { return nil }
            await fulfillment(of: [page.finished], timeout: 15)
            return (page, image, script)
        }

        let filter = try XCTUnwrap(browser.profile.activeFilters.first?.identifier)
        let shields = try XCTUnwrap(browser.profile.privateRuleList?.identifier)
        guard let cookies = try await load("cookies") else { return }
        XCTAssertEqual(cookies.page.lists, [shields])
        XCTAssertEqual(Set(cookies.page.urls), [cookies.image, cookies.script], "Third-party cookies stay blocked")
        XCTAssertEqual(local.count("/blocked.png?slot=cookies"), 1, "The ad image loads")

        fixture.defaults.set(true, forKey: PrivacyController.privateBlockingKey)
        browser.privacy.applyPrivacyToTabs()
        guard let blocking = try await load("blocking") else { return }
        XCTAssertEqual(blocking.page.lists, [shields, filter])
        XCTAssertEqual(local.count("/blocked.png?slot=blocking"), 0, "The ad image is blocked")

        fixture.defaults.set(false, forKey: PrivacyController.privateBlockingKey)
        browser.profile.preferences.privacy = PrivacySettings(blockThirdPartyCookies: false, blockScripts: true)
        await browser.privacy.prepareContentRules()
        // Leave JavaScript on, so only the rule can stop the script's request.
        view.configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        guard let scripts = try await load("scripts") else { return }
        XCTAssertEqual(scripts.page.urls, [scripts.script])
        XCTAssertEqual(scripts.page.lists, [try XCTUnwrap(browser.profile.privateRuleList?.identifier)])

        browser.profile.preferences.privacy.shieldLevel = .off
        await browser.privacy.prepareContentRules()
        guard let off = try await load("off") else { return }
        XCTAssertEqual(off.page.lists, [])
    }

    func testPrivateLinkCleaningFollowsItsOwnSwitchAndTheSite() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        fixture.defaults.set(false, forKey: PrivacyController.privateBlockingKey)
        let browser = await fixture.browser()
        let url = try XCTUnwrap(URL(string: "https://news.example.test/story"))
        let tracked = url.appending(queryItems: [URLQueryItem(name: "fbclid", value: "abc")])
        let tab = browser.tabManager.newTab(isPrivate: true, url: url)
        XCTAssertEqual(tab.cleanLink(tracked), url)
        var impacts = 0
        browser.haptics.output = { _ in impacts += 1 }
        browser.privacy.toggleShields(for: tab)
        XCTAssertEqual(tab.cleanLink(tracked), tracked, "The site's Shields are off")
        XCTAssertEqual(impacts, 1, "Shields still change this page")
        browser.privacy.toggleShields(for: tab)
        XCTAssertEqual(tab.cleanLink(tracked), url)
        browser.profile.preferences.privacy.stripTrackingParameters = false
        XCTAssertEqual(tab.cleanLink(tracked), tracked)
        browser.profile.preferences.privacy = PrivacySettings(shieldLevel: .off)
        XCTAssertEqual(tab.cleanLink(tracked), tracked)
    }

    func testSettingsDoNotReloadLockedPrivatePages() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let local = try LocalPageFixture { _ in ("text/html", Data("<title>Private</title>".utf8)) }
        let url = try local.url()
        var ownerResults = [false, true]
        let browser = await fixture.browser(authenticateOwner: { _ in ownerResults.removeFirst() })
        await browser.privacy.prepareContentRules()
        await browser.privacy.setPrivateLock(true)
        browser.privacy.updateSite(for: url) { $0.desktop = true }
        let tab = browser.tabManager.newTab(isPrivate: true, url: url)
        await completedNavigation(of: tab) { _ = tab.displayWebView() }
        let view = try XCTUnwrap(tab.loadedWebView)
        var loads = 0
        let observer = view.publisher(for: \.isLoading, options: [.new]).sink { if $0 { loads += 1 } }
        defer { observer.cancel() }

        fixture.defaults.set(false, forKey: PrivacyController.privateBlockingKey)
        browser.privacy.refreshPrivacy()
        // Relock before the queued rules update can run on the main actor.
        browser.noteBackgrounding()
        XCTAssertTrue(browser.privacy.isLocked(tab))
        await browser.privacy.prepareContentRules()
        XCTAssertEqual(loads, 0, "A queued privacy refresh must respect the current lock")
        browser.tabManager.newTab(url: url)
        browser.privacy.forgetSite(try XCTUnwrap(url.host))
        XCTAssertNil(browser.privacy.site(for: url).desktop)
        XCTAssertEqual(loads, 0, "Forgetting desktop mode must not reload a locked page")
        await browser.privacy.unlockPrivate()
        XCTAssertEqual(loads, 0, "A failed unlock must leave the reload pending")

        let sent = local.nextResponse(for: "/")
        await browser.privacy.unlockPrivate()
        XCTAssertFalse(browser.privacy.isLocked(tab))
        guard loads == 1 else { return XCTFail("Expected one reload after unlock, got \(loads)") }
        await fulfillment(of: [sent], timeout: 15)
        XCTAssertEqual(local.count("/"), 2)
    }

    func testDesktopChangeReloadsThePendingSite() async throws {
        try await checkPendingDesktopChange { browser, _, next in
            browser.privacy.updateSite(for: next) { $0.desktop = true }
        }
    }

    func testToolbarDesktopRequestReloadsThePendingSite() async throws {
        try await checkPendingDesktopChange(afterPost: true) { _, tab, _ in tab.toggleDesktopSite() }
    }

    private func checkPendingDesktopChange(afterPost: Bool = false,
                                           _ change: @escaping @MainActor (BrowserStore, BrowserTab, URL) -> Void) async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let local = try LocalPageFixture { _ in
            ("text/html", Data("<title>Article</title><form method='post' action='/sent'></form>".utf8))
        }
        let page = try local.url()
        let next = try XCTUnwrap(URL(string: "http://localhost:\(try XCTUnwrap(page.port))/next"))
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let view = tab.displayWebView()
        guard await completedNavigation(of: tab, action: { tab.load(page) }) else { return }
        if afterPost {
            guard await completedNavigation(of: tab, action: {
                view.evaluateJavaScript("document.forms[0].submit()", completionHandler: nil)
            }) else { return }
            XCTAssertEqual(local.submissions("/sent"), ["POST "])
        }
        try await completedNavigation(of: tab) {
            tab.load(next)
            let pending = try XCTUnwrap(tab.currentNavigation)
            change(browser, tab, next)
            XCTAssertNotNil(tab.currentNavigation)
            XCTAssertFalse(tab.currentNavigation === pending, "The pending GET must restart in the chosen layout")
        }
        XCTAssertEqual(tab.displayedPage, next)
        // The toolbar asks for the other layout, and iPad already opens the desktop one.
        XCTAssertEqual(tab.isDesktopSite, afterPost ? !BrowserTab.prefersDesktopSite : true)
        if afterPost { XCTAssertEqual(local.count("/sent"), 1) }
    }

    func testDesktopChangeDuringBackKeepsForwardHistory() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let local = try LocalPageFixture { _ in ("text/html", Data("<title>Page</title>".utf8)) }
        let first = try local.url("/first")
        let second = try XCTUnwrap(URL(string: "http://localhost:\(try XCTUnwrap(first.port))/second"))
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let view = tab.displayWebView()
        for page in [first, second] {
            guard await completedNavigation(of: tab, action: { tab.load(page) }) else { return }
        }
        var back: WKNavigation?
        let started = tab.$startedNavigation.dropFirst().first { $0 }.sink { _ in
            XCTAssertEqual(tab.url, first)
            XCTAssertEqual(tab.displayedPage, second)
            back = tab.currentNavigation
            browser.privacy.updateSite(for: first) { $0.desktop = true }
            XCTAssertTrue(tab.currentNavigation === back, "Let Back commit its history item before reloading it")
        }
        defer { started.cancel() }
        await completedNavigation(of: tab) { tab.goBack() }
        XCTAssertNotNil(back)
        XCTAssertFalse(tab.currentNavigation === back, "The destination reloaded with the new preference")
        XCTAssertTrue(tab.isDesktopSite)
        XCTAssertEqual(tab.displayedPage, first)
        XCTAssertEqual(view.backForwardList.forwardItem?.url, second)
        XCTAssertNil(view.backForwardList.backItem)
    }

    func testDeferredDesktopReloadBelongsToTheOriginalDocument() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let local = try LocalPageFixture { _ in ("text/html", Data("<title>Private</title>".utf8)) }
        let browser = await fixture.browser(authenticateOwner: { _ in true })
        await browser.privacy.prepareContentRules()
        await browser.privacy.setPrivateLock(true)
        let original = try local.url("/original")
        let desktopOnly = browser.tabManager.newTab(isPrivate: true, url: original)
        let privacy = browser.tabManager.newTab(isPrivate: true, url: original)
        for tab in [desktopOnly, privacy] {
            await completedNavigation(of: tab) { _ = tab.displayWebView() }
        }
        browser.noteBackgrounding()
        browser.privacy.refreshPrivacy()
        await browser.privacy.prepareContentRules()
        browser.privacy.updateSite(for: original) { $0.desktop = true }

        // Both pages navigate while hidden. Only the privacy refresh still applies.
        let replacement = try local.url("/replacement")
        for tab in [desktopOnly, privacy] {
            await completedNavigation(of: tab) { tab.load(replacement) }
        }
        let desktopView = try XCTUnwrap(desktopOnly.loadedWebView)
        let privacyView = try XCTUnwrap(privacy.loadedWebView)
        await browser.privacy.unlockPrivate()
        XCTAssertFalse(desktopView.isLoading, "An old desktop change must not reload the replacement page")
        XCTAssertTrue(privacyView.isLoading, "The privacy refresh applies across documents")
    }

    func testUnlockReloadsTheSameNavigationAfterItCommits() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let requested = expectation(description: "The original navigation has requested the page")
        let release = DispatchGroup()
        release.enter()
        let local = try LocalPageFixture { path in
            if path == "/page", release.wait(timeout: .now()) == .timedOut {
                requested.fulfill()
                if release.wait(timeout: .now() + 15) != .success { XCTFail("Page never released") }
            }
            return ("text/html", Data("<title>Private</title>".utf8))
        }
        let browser = await fixture.browser(authenticateOwner: { _ in true })
        await browser.privacy.prepareContentRules()
        await browser.privacy.setPrivateLock(true)
        let url = try local.url("/page")
        let tab = browser.tabManager.newTab(isPrivate: true, url: url)
        let view = tab.displayWebView()
        await fulfillment(of: [requested], timeout: 15)
        browser.noteBackgrounding()
        browser.privacy.updateSite(for: url) { $0.desktop = true }
        await completedNavigation(of: tab) { release.leave() }
        XCTAssertEqual(local.count("/page"), 1)
        await browser.privacy.unlockPrivate()
        XCTAssertTrue(view.isLoading, "Committing the captured navigation must keep its desktop reload")
    }

    func testUnlockDoesNotRetryAFailedPageForPrivacySettings() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let local = try LocalPageFixture { _ in ("text/html", Data("<title>Private</title>".utf8)) }
        let browser = await fixture.browser(authenticateOwner: { _ in true })
        await browser.privacy.prepareContentRules()
        await browser.privacy.setPrivateLock(true)
        let tab = browser.tabManager.newTab(isPrivate: true, url: try local.url())
        await completedNavigation(of: tab) { _ = tab.displayWebView() }
        browser.noteBackgrounding()
        browser.privacy.refreshPrivacy()
        await browser.privacy.prepareContentRules()
        let next = try local.url("/next")
        await completedNavigation(of: tab) { tab.load(next) }
        let view = try XCTUnwrap(tab.loadedWebView)
        tab.webViewWebContentProcessDidTerminate(view)
        XCTAssertTrue(tab.canRetryFailedNavigation)
        await browser.privacy.unlockPrivate()
        XCTAssertTrue(tab.canRetryFailedNavigation, "Only Retry should reopen the failed destination")
        XCTAssertFalse(view.isLoading)
    }

    func testDeferredPrivateRecoveryWaitsForUnlockEvenAfterFilterRefresh() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let local = try LocalPageFixture { _ in ("text/html", Data("<title>Secret</title>".utf8)) }
        let secretURL = try local.url("/secret")
        let browser = await fixture.browser(authenticateOwner: { _ in true })
        await browser.privacy.prepareContentRules()
        await browser.privacy.setPrivateLock(true)
        let regular = try XCTUnwrap(browser.tabManager.selectedTab)
        let secret = browser.tabManager.newTab(isPrivate: true, url: secretURL)
        await completedNavigation(of: secret) { _ = secret.displayWebView() }
        let secretView = try XCTUnwrap(secret.loadedWebView)

        // Hide the unlocked private tab, lose its WebContent process to queue deferred recovery,
        // then background to relock private browsing and select it before a filter refresh runs.
        browser.tabManager.select(regular)
        secret.webViewWebContentProcessDidTerminate(secretView)
        XCTAssertNil(secret.lastError)
        XCTAssertEqual(local.count("/secret"), 1)

        browser.noteBackgrounding()
        browser.returnToForeground()
        browser.tabManager.select(secret)
        XCTAssertTrue(browser.privacy.isLocked(secret))

        fixture.defaults.set(false, forKey: PrivacyController.privateBlockingKey)
        browser.privacy.refreshPrivacy()
        await browser.privacy.prepareContentRules()
        XCTAssertEqual(local.count("/secret"), 1, "A locked private tab must not load during a filter refresh")
        XCTAssertFalse(secretView.isLoading)

        await completedNavigation(of: secret) { Task { await browser.privacy.unlockPrivate() } }
        XCTAssertFalse(browser.privacy.isLocked(secret))
        XCTAssertNil(secret.lastError)
        XCTAssertEqual(local.count("/secret"), 2)
        await browser.tabManager.noteLeaving().value
    }

    func testIonDriftBestScorePersistsForRegularTabsOnly() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let regular = browser.tabManager.newTab(isPrivate: false)
        let privateTab = browser.tabManager.newTab(isPrivate: true)
        let otherPrivateTab = browser.tabManager.newTab(isPrivate: true)

        regular.recordIonDriftBestScore(25)
        XCTAssertEqual(regular.ionDriftBestScore, 25)
        XCTAssertEqual(privateTab.ionDriftBestScore, 0, "Private tabs must not read regular Ion Drift scores")

        privateTab.recordIonDriftBestScore(99)
        XCTAssertEqual(privateTab.ionDriftBestScore, 99, "A private tab keeps its own score in memory")
        XCTAssertEqual(otherPrivateTab.ionDriftBestScore, 0, "Private scores stay scoped to their own tab")
        XCTAssertEqual(regular.ionDriftBestScore, 25)
        XCTAssertEqual(fixture.defaults.integer(forKey: BrowserTab.ionDriftBestScoreKey), 25)
    }

    func testFreshInstallCompilesBundledFiltersOffline() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let filters = FilterLists(defaults: fixture.defaults, directory: fixture.directory.appending(path: "Fetched"),
                                  store: fixture.ruleStore, fetch: { _ in throw URLError(.notConnectedToInternet) })
        let rules = await filters.load()
        XCTAssertFalse(rules.isEmpty)
        XCTAssertEqual(filters.compiledVersions().count, 8)
    }

    func testRulesFromAnOlderConverterProtectTheFirstPageUntilTheirReplacementsAreReady() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let ads = fixture.directory.appending(path: "ads.txt")
        let older = try await convertedByAnOlderVersion(ads, in: fixture)
        let compiling = expectation(description: "Compiling the replacement rules")
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        let lists = FilterLists(defaults: fixture.defaults, directory: fixture.directory.appending(path: "Fetched"),
                                bundled: ["easylist": ads], store: fixture.ruleStore, compiler: { store, id, json in
            if id.contains(".filters.") {
                compiling.fulfill()
                var iterator = gate.stream.makeAsyncIterator()
                _ = await iterator.next()
            }
            return try await store.compileContentRuleList(forIdentifier: id, encodedContentRuleList: json)
        })
        let browser = await fixture.browser(filterLists: lists)
        defer { browser.tabManager.noteLeaving() }
        let page = browser.tabManager.newTab(isPrivate: true)
        let started = expectation(description: "The page's process answered and its page scripts were read")
        let process = page.$pageProcessReady.combineLatest(page.$pageScriptsReady).first { $0 && $1 }
            .sink { _ in started.fulfill() }
        defer { process.cancel() }
        let launch = Task { await browser.privacy.prepareContentRules() }
        await fulfillment(of: [started, compiling], timeout: 15)
        XCTAssertTrue(page.readyToLoad, "The first page must open while the replacement rules compile")
        XCTAssertEqual(browser.profile.activeFilters.map(\.identifier), [older])
        gate.continuation.finish()
        await launch.value
        let replaced = browser.profile.activeFilters.map(\.identifier)
        XCTAssertEqual(replaced.count, 1)
        XCTAssertNotEqual(replaced, [older])
        let kept = await fixture.ruleStore.availableIdentifiers() ?? []
        XCTAssertFalse(kept.contains(older))
    }

    func testRulesFromAnOlderConverterOutliveAFailedReplacementUntilALaterLaunch() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let ads = fixture.directory.appending(path: "ads.txt")
        let older = try await convertedByAnOlderVersion(ads, in: fixture)
        func launch(rejecting: Bool) async -> [String?] {
            let lists = FilterLists(defaults: fixture.defaults, directory: fixture.directory.appending(path: "Fetched"),
                                    bundled: ["easylist": ads], store: fixture.ruleStore, compiler: { store, id, json in
                if rejecting, id.contains(".filters.") { throw CocoaError(.fileWriteUnknown) }
                return try await store.compileContentRuleList(forIdentifier: id, encodedContentRuleList: json)
            })
            let browser = await fixture.browser(filterLists: lists)
            defer { browser.tabManager.noteLeaving() }
            await browser.privacy.prepareContentRules()
            XCTAssertEqual(lists.failed.contains("easylist"), rejecting)
            return browser.profile.activeFilters.map(\.identifier)
        }
        let failed = await launch(rejecting: true)
        XCTAssertEqual(failed, [older])
        let retried = await launch(rejecting: false)
        XCTAssertEqual(retried.count, 1)
        XCTAssertNotEqual(retried, [older])
    }

    func testRulesFromAnOlderConverterStayOffWhenTheSelectionHasChanged() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let ads = fixture.directory.appending(path: "ads.txt")
        _ = try await convertedByAnOlderVersion(ads, in: fixture)
        let lists = FilterLists(defaults: fixture.defaults, directory: fixture.directory.appending(path: "Fetched"),
                                bundled: ["easylist": ads], store: fixture.ruleStore)
        let parts = await lists.load(compiling: false, settings: PrivacySettings(blockTrackers: false))
        XCTAssertTrue(parts.isEmpty)
    }

    /// Leaves the rules as an earlier version of the app saved them, and returns the name of its one compiled list.
    private func convertedByAnOlderVersion(_ list: URL, in fixture: BrowserFixture) async throws -> String {
        try edition("1", rule: "/ad.png$image").write(to: list)
        let lists = FilterLists(defaults: fixture.defaults, directory: fixture.directory.appending(path: "Fetched"),
                                bundled: ["easylist": list], store: fixture.ruleStore)
        let parts = await lists.load()
        XCTAssertEqual(parts.count, 1)
        let key = "xenon.filters.snapshot"
        let data = try XCTUnwrap(fixture.defaults.data(forKey: key))
        var saved = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        saved["identifier"] = "dev.kil.xenon.filters.v0.older"
        fixture.defaults.set(try JSONSerialization.data(withJSONObject: saved), forKey: key)
        for part in parts { try await fixture.ruleStore.removeContentRuleList(forIdentifier: part.list.identifier) }
        let older = "dev.kil.xenon.filters.v0.older.0"
        _ = try await fixture.ruleStore.compileContentRuleList(
            forIdentifier: older,
            encodedContentRuleList: #"[{"trigger":{"url-filter":"/ad\\.png"},"action":{"type":"block"}}]"#)
        return older
    }

    func testAdOptOutKeepsTrackersBlockedWithoutWaitingForCompilation() async throws {
        try await checkAdOptOut(afterRejection: false)
    }

    func testFailedOptOutRebuildKeepsRemainingTrackerProtection() async throws {
        try await checkAdOptOut(afterRejection: true)
    }

    private func checkAdOptOut(afterRejection: Bool) async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let ads = fixture.directory.appending(path: "ads.txt")
        let trackers = fixture.directory.appending(path: "trackers.txt")
        // The tracker must survive even when the disabled list declared it first.
        try edition("1", rule: "/ad.png$image\n/tracker.png$image").write(to: ads)
        try edition("1", rule: "/tracker.png$image").write(to: trackers)
        let sibling = fixture.directory.appending(path: "other.txt")
        try edition("1", rule: "/other.png$image").write(to: sibling)
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        let hold = CurrentValueSubject<Bool, Never>(false)
        let compiling = expectation(description: "Compiling the replacement tracker list")
        let filters = FilterLists(defaults: fixture.defaults, directory: fixture.directory.appending(path: "Fetched"),
                                  bundled: ["easylist": ads, "easyprivacy": trackers, "ubo-privacy": sibling],
                                  store: fixture.ruleStore,
                                  compiler: { store, id, json in
            if hold.value && id.contains(".filters.") && json.contains("tracker") {
                compiling.fulfill()
                var iterator = gate.stream.makeAsyncIterator()
                _ = await iterator.next()
                throw CocoaError(.fileWriteUnknown)
            }
            return try await store.compileContentRuleList(forIdentifier: id, encodedContentRuleList: json)
        })
        let browser = await fixture.browser(filterLists: filters)
        await browser.privacy.prepareContentRules()
        let ad = try XCTUnwrap(browser.profile.filters.first { $0.sources == ["easylist"] }?.list)
        let tracker = try XCTUnwrap(browser.profile.filters.first {
            Set($0.sources) == ["easylist", "easyprivacy"]
        }?.list)
        XCTAssertTrue(browser.profile.activeFilters.contains(ad))
        XCTAssertTrue(browser.profile.activeFilters.contains(tracker))
        func checkOptOut(line: UInt = #line) {
            XCTAssertFalse(browser.profile.activeFilters.contains(ad), line: line)
            XCTAssertTrue(browser.profile.activeFilters.contains(tracker), line: line)
        }
        hold.value = true
        let rejected = expectation(description: "Replacement rejected")
        let failure = filters.$failed.dropFirst().first { $0.contains("easyprivacy") }.sink { _ in rejected.fulfill() }
        defer { failure.cancel() }
        if afterRejection {
            gate.continuation.finish()
            let source = try XCTUnwrap(filters.sources.first { $0.id == "easylist" })
            await browser.privacy.setFilter(source, enabled: false)
        } else {
            browser.profile.preferences.privacy.blockAds = false
            // The edit must reach the profile before the rebuild gets an actor turn.
            checkOptOut()
        }
        await fulfillment(of: [compiling], timeout: 15)
        if !afterRejection {
            checkOptOut()
            gate.continuation.finish()
        }
        await fulfillment(of: [rejected], timeout: 15)
        checkOptOut()
    }

    func testCategoryEnabledDuringWarmLookupBlocksWithoutRefresh() async throws {
        try await checkWarmLookup(adsEnabled: false) { browser in
            browser.profile.preferences.privacy.blockAds = true
        }
    }

    func testLateCacheHitKeepsNewerOptionalRulesAndFailures() async throws {
        try await checkWarmLookup(adsEnabled: true) { browser in
            let source = try XCTUnwrap(browser.profile.filterLists.sources.first { $0.id == "adguard-base" })
            await browser.privacy.setFilter(source, enabled: true)
        }
    }

    private func checkWarmLookup(adsEnabled: Bool, change: (BrowserStore) async throws -> Void) async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let trackers = fixture.directory.appending(path: "trackers.txt")
        let ads = fixture.directory.appending(path: "ads.txt")
        try edition("1", rule: "/tracker.png$image").write(to: trackers)
        let started = expectation(description: "Read compiled tracker rules")
        let reply = AsyncStream<Void>.makeStream()
        defer { reply.continuation.finish() }
        let optional = edition("1", rule: "/optional.png$image")
        let lists = FilterLists(defaults: fixture.defaults, directory: fixture.directory.appending(path: "Fetched"),
                                bundled: ["easyprivacy": trackers, "easylist": ads], store: fixture.ruleStore,
                                fetch: filterReply { _ in optional }, lookup: { store, id in
            let list = try await store.contentRuleList(forIdentifier: id)
            if list != nil, id.contains(".filters.") {
                started.fulfill()
                var iterator = reply.stream.makeAsyncIterator()
                _ = await iterator.next()
            }
            return list
        })
        let browser = await fixture.browser(filterLists: lists)
        browser.profile.preferences.privacy.blockAds = adsEnabled
        let cached = await lists.load(settings: browser.profile.preferences.privacy)
        XCTAssertEqual(cached.count, 1)
        try edition("1", rule: "/ad.png$image").write(to: ads)
        let launch = Task { await browser.privacy.refreshFilters() }
        await fulfillment(of: [started], timeout: 15)
        try await change(browser)
        reply.continuation.finish()
        await launch.value
        XCTAssertFalse(lists.failed.contains("easylist"))
        try await checkBlockedImage(adsEnabled ? "optional" : "ad", in: [browser.tabManager.newTab()])
    }

    func testUnchangedDownloadRebuildsEvictedRulesOnlyUntilTheyAreLive() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let ads = fixture.directory.appending(path: "ads.txt")
        let data = edition("1", rule: "/ad.png$image")
        try data.write(to: ads)
        let directory = fixture.directory.appending(path: "Fetched")
        let first = FilterLists(defaults: fixture.defaults, directory: directory, bundled: ["easylist": ads],
                                store: fixture.ruleStore)
        let original = await first.load()
        let id = try XCTUnwrap(original.first?.list.identifier)
        try await fixture.ruleStore.removeContentRuleList(forIdentifier: id)

        var compiled: [String] = []
        let lists = FilterLists(defaults: fixture.defaults, directory: directory, bundled: ["easylist": ads],
                                store: fixture.ruleStore, fetch: filterReply { _ in data }, compiler: { store, id, json in
            compiled.append(id)
            return try await store.compileContentRuleList(forIdentifier: id, encodedContentRuleList: json)
        })
        var activated: [String] = []
        lists.didCommit = { activated += $0.compactMap { $0.list.identifier } }
        let cached = await lists.load(compiling: false)
        XCTAssertTrue(cached.isEmpty)
        _ = await lists.rebuild(.init(), downloading: ["easylist"]).value
        XCTAssertEqual(activated, [id])
        _ = await lists.rebuild(.init(), downloading: ["easylist"]).value
        XCTAssertEqual(compiled, [id])
    }

    func testUnchangedRefreshDuringCleanupKeepsCommittedRules() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let ads = fixture.directory.appending(path: "ads.txt")
        try edition("1", rule: "/ad.png$image").write(to: ads)
        let optional = edition("1", rule: "/optional.png$image")
        let removing = expectation(description: "Removing previous rules after commit")
        let cleanup = AsyncStream<Void>.makeStream()
        defer { cleanup.continuation.finish() }
        let lists = FilterLists(defaults: fixture.defaults, directory: fixture.directory.appending(path: "Fetched"),
                                bundled: ["easylist": ads], store: fixture.ruleStore, fetch: filterReply { url in
            guard url.lastPathComponent == "2.txt" else { throw URLError(.notConnectedToInternet) }
            return optional
        }, removeList: { store, id in
            try await store.removeContentRuleList(forIdentifier: id)
            if id.contains(".filters.") {
                removing.fulfill()
                // Superseding this task cancels the pending read and releases cleanup.
                var iterator = cleanup.stream.makeAsyncIterator()
                _ = await iterator.next()
            }
        })
        let browser = await fixture.browser(filterLists: lists)
        await browser.privacy.prepareContentRules()
        let existing = browser.tabManager.newTab()
        _ = existing.displayWebView()
        let source = try XCTUnwrap(lists.sources.first { $0.id == "adguard-base" })
        let enabling = Task { await browser.privacy.setFilter(source, enabled: true) }
        await fulfillment(of: [removing], timeout: 15)
        fixture.defaults.removeObject(forKey: "xenon.filters.checked")
        await browser.privacy.refreshFilters()
        await enabling.value
        try await checkBlockedImage("optional", in: [existing, browser.tabManager.newTab()])
    }

    func testCancelledSaveKeepsReenabledTrackerProtectionWhenReplacementFails() async throws {
        try await checkReenabledTrackers(category: false)
    }

    func testCategoryEditInvalidatesSaveBeforeQueuedRebuild() async throws {
        try await checkReenabledTrackers(category: true)
    }

    private func checkReenabledTrackers(category: Bool) async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let trackers = fixture.directory.appending(path: "trackers.txt")
        try edition("1", rule: "/tracker.png$image").write(to: trackers)
        let optional = edition("1", rule: "/optional.png$image")
        let fetching = expectation(description: "Optional list requested")
        let saved = PassthroughSubject<Void, Never>()
        let ready = expectation(description: category ? "Replacement failed to compile" : "Saving without EasyPrivacy")
        let write = AsyncStream<Void>.makeStream()
        defer { write.continuation.finish() }
        let download = AsyncStream<Void>.makeStream()
        defer { download.continuation.finish() }
        let reject = CurrentValueSubject<Bool, Never>(false)
        var rejectedTracker = false
        var first = true
        let lists = FilterLists(defaults: fixture.defaults, directory: fixture.directory.appending(path: "Fetched"),
                                bundled: ["easyprivacy": trackers], store: fixture.ruleStore, fetch: filterReply { url in
            guard url.lastPathComponent == "2.txt" else { throw URLError(.notConnectedToInternet) }
            if first {
                first = false
                fetching.fulfill()
                var iterator = download.stream.makeAsyncIterator()
                _ = await iterator.next()
            }
            return optional
        }, saveDownloads: { downloads, directory in
            try await Task.detached {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try downloads["adguard-base"]?.write(to: directory.appending(path: "adguard-base.txt"))
            }.value
            if category {
                // Deliver the edit at the save completion, without yielding to a queued rebuild.
                saved.send()
            } else {
                ready.fulfill()
                var iterator = write.stream.makeAsyncIterator()
                _ = await iterator.next()
            }
        }, compiler: { store, id, json in
            if reject.value && id.contains(".filters.") {
                if json.contains("tracker") { rejectedTracker = true }
                throw CocoaError(.fileWriteUnknown)
            }
            return try await store.compileContentRuleList(forIdentifier: id, encodedContentRuleList: json)
        })
        let browser = await fixture.browser(filterLists: lists)
        await browser.privacy.prepareContentRules()
        let ads = try XCTUnwrap(lists.sources.first { $0.id == "adguard-base" })
        let privacy = try XCTUnwrap(lists.sources.first { $0.id == "easyprivacy" })
        let tracker = try XCTUnwrap(browser.profile.filters.first { $0.sources == [privacy.id] }?.list)
        XCTAssertTrue(browser.profile.activeFilters.contains(tracker))
        let enabling = Task { await browser.privacy.setFilter(ads, enabled: true) }
        await fulfillment(of: [fetching], timeout: 15)
        if category {
            let failure = lists.$failed.first { $0.contains(ads.id) }.sink { _ in ready.fulfill() }
            let edit = saved.sink {
                XCTAssertFalse(browser.profile.activeFilters.contains(tracker))
                reject.value = true
                browser.profile.preferences.privacy.blockTrackers = true
                XCTAssertTrue(browser.profile.activeFilters.contains(tracker))
            }
            defer { failure.cancel(); edit.cancel() }
            browser.profile.preferences.privacy.blockTrackers = false
            await fulfillment(of: [ready], timeout: 15)
        } else {
            let disabling = Task { await browser.privacy.setFilter(privacy, enabled: false) }
            await fulfillment(of: [ready], timeout: 15)
            XCTAssertFalse(browser.profile.activeFilters.contains(tracker))
            reject.value = true
            await browser.privacy.setFilter(privacy, enabled: true)
            await disabling.value
            XCTAssertTrue(lists.failed.contains(privacy.id))
        }
        await enabling.value
        XCTAssertTrue(rejectedTracker)
        XCTAssertEqual(browser.profile.activeFilters, [tracker])
    }

    private func checkBlockedImage(_ image: String, in tabs: [BrowserTab]) async throws {
        let local = try LocalPageFixture { path in
            if path.contains(".png") { return ("image/png", LocalPageFixture.pixel) }
            let html = "<img src='/control.png?slot=\(path)'><img src='/\(image).png?slot=\(path)'>"
            return ("text/html", Data(html.utf8))
        }
        for (index, tab) in tabs.enumerated() {
            let path = "/page\(index)"
            let url = try local.url(path)
            await completedNavigation(of: tab) { tab.load(url); _ = tab.displayWebView() }
            XCTAssertEqual(local.count("/control.png?slot=" + path), 1)
            XCTAssertEqual(local.count("/\(image).png?slot=" + path), 0, "\(image) should be blocked on \(path)")
        }
    }

    func testOptionalListChangesApplyAfterDownloadAndPersistAcrossLaunches() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let local = try LocalPageFixture { path in
            if path.contains(".png") { return ("image/png", LocalPageFixture.pixel) }
            let html = "<img src='/optional.png?slot=\(path)'><img src='/tracker.png?slot=\(path)'>"
            return ("text/html", Data(html.utf8))
        }
        let trackers = fixture.directory.appending(path: "trackers.txt")
        try edition("1", rule: "/tracker.png$image").write(to: trackers)
        let started = expectation(description: "Optional list requested")
        let response = AsyncStream<Data>.makeStream()
        defer { response.continuation.finish() }
        let directory = fixture.directory.appending(path: "Fetched")
        let lists = FilterLists(defaults: fixture.defaults, directory: directory, bundled: ["easyprivacy": trackers],
                                store: fixture.ruleStore, fetch: filterReply { url in
            XCTAssertEqual(url.lastPathComponent, "2.txt")
            started.fulfill()
            var iterator = response.stream.makeAsyncIterator()
            guard let data = await iterator.next() else { throw URLError(.cancelled) }
            return data
        })
        let browser = await fixture.browser(filterLists: lists)
        await browser.privacy.prepareContentRules()
        let source = try XCTUnwrap(lists.sources.first { $0.id == "adguard-base" })
        XCTAssertFalse(lists.isEnabled(source))
        let enabling = Task { await browser.privacy.setFilter(source, enabled: true) }
        await fulfillment(of: [started], timeout: 15)
        let tab = browser.tabManager.newTab()
        let waiting = try local.url("/waiting")
        await completedNavigation(of: tab) { tab.load(waiting); _ = tab.displayWebView() }
        XCTAssertEqual(local.count("/optional.png?slot=/waiting"), 1)
        XCTAssertEqual(local.count("/tracker.png?slot=/waiting"), 0)
        response.continuation.yield(edition("1.2", rule: "/optional.png$image\n/tracker.png$image"))
        await enabling.value
        let enabled = try local.url("/enabled")
        await completedNavigation(of: tab) { tab.load(enabled) }
        XCTAssertEqual(local.count("/optional.png?slot=/enabled"), 0)
        let reopened = FilterLists(defaults: fixture.defaults, directory: directory, bundled: [:], store: fixture.ruleStore)
        XCTAssertTrue(reopened.isEnabled(source))
        await browser.privacy.setFilter(source, enabled: false)
        let disabled = try local.url("/disabled")
        await completedNavigation(of: tab) { tab.load(disabled) }
        XCTAssertEqual(local.count("/optional.png?slot=/disabled"), 1)
        XCTAssertEqual(local.count("/tracker.png?slot=/disabled"), 0)
    }

    func testExceptionInOneListUndoesBlocksOfAnotherUntilItsListIsOff() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let local = try LocalPageFixture { path in
            if path.contains(".png") { return ("image/png", LocalPageFixture.pixel) }
            let html = "<img src='/needed.png?slot=\(path)'><img src='/ad.png?slot=\(path)'><p class=needed>Menu</p><p class=ad>Ad</p>"
            return ("text/html", Data(html.utf8))
        }
        let blocks = fixture.directory.appending(path: "blocks.txt")
        try edition("1", rule: "/needed.png$image\n/ad.png$image\n##.needed\n##.ad").write(to: blocks)
        // A list of nothing but exceptions has no part of its own.
        let exceptions = fixture.directory.appending(path: "exceptions.txt")
        try edition("1", rule: "@@/needed.png$image\n127.0.0.1#@#.needed").write(to: exceptions)
        let lists = FilterLists(defaults: fixture.defaults, directory: fixture.directory.appending(path: "Fetched"),
                                bundled: ["easylist": blocks, "ubo-filters": exceptions], store: fixture.ruleStore)
        let browser = await fixture.browser(filterLists: lists)
        await browser.privacy.prepareContentRules()
        XCTAssertEqual(lists.compiledVersions(), ["easylist": "1", "ubo-filters": "1"])
        let tab = browser.tabManager.newTab()

        func load(_ path: String) async throws -> [String] {
            let url = try local.url(path)
            await completedNavigation(of: tab) { tab.load(url); _ = tab.displayWebView() }
            let hidden = try await tab.displayWebView().evaluateJavaScript(
                "[...document.querySelectorAll('p')].filter(p => getComputedStyle(p).display === 'none').map(p => p.className)")
            let blocked = ["needed", "ad"].filter { local.count("/\($0).png?slot=" + path) == 0 }
            return blocked.map { $0 + ".png" } + (hidden as? [String] ?? [])
        }
        let together = try await load("/together")
        XCTAssertEqual(together, ["ad.png", "ad"])
        await browser.privacy.setFilter(try XCTUnwrap(lists.sources.first { $0.id == "ubo-filters" }), enabled: false)
        let alone = try await load("/alone")
        XCTAssertEqual(alone, ["needed.png", "ad.png", "needed", "ad"])
    }

    func testRejectedExceptionRollsBackItsOwnListAndKeepsTheOthers() async throws {
        let (lists, _) = try await updatedExceptions("@@/rejected.png$image", for: "/ad.png$image")
        XCTAssertEqual(lists.compiledVersions(), ["easylist": "1", "ubo-filters": "1"])
        XCTAssertTrue(lists.failed.contains("ubo-filters"))
        XCTAssertFalse(lists.failed.contains("easylist"))
    }

    func testExceptionThatLeavesAnotherListWithoutRulesTakesEffect() async throws {
        let (lists, parts) = try await updatedExceptions("##.sponsor\n#@#.ad", for: "##.ad")
        XCTAssertEqual(lists.compiledVersions(), ["easylist": "1", "ubo-filters": "2"])
        XCTAssertEqual(parts?.map(\.sources), [["ubo-filters"]])
        XCTAssertTrue(lists.failed.isDisjoint(with: ["easylist", "ubo-filters"]))
    }

    /// Both lists at their first edition, then the exceptions updated.
    private func updatedExceptions(_ update: String, for blocks: String) async throws -> (FilterLists, [FilterLists.Part]?) {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let first = fixture.directory.appending(path: "blocks.txt"), second = fixture.directory.appending(path: "exceptions.txt")
        try edition("1", rule: blocks).write(to: first)
        try edition("1", rule: "##.sponsor\n@@/needed.png$image").write(to: second)
        let next = edition("2", rule: update)
        let lists = FilterLists(defaults: fixture.defaults, directory: fixture.directory.appending(path: "Fetched"),
                                bundled: ["easylist": first, "ubo-filters": second], store: fixture.ruleStore,
                                fetch: filterReply { _ in next }, compiler: { store, id, json in
            if json.contains("rejected") { throw CocoaError(.fileWriteUnknown) }
            return try await store.compileContentRuleList(forIdentifier: id, encodedContentRuleList: json)
        })
        _ = await lists.load()
        return (lists, await lists.rebuild(.init(), downloading: ["ubo-filters"]).value)
    }

    func testUnsupportedDownloadKeepsSharedEditionWhileSiblingAdvances() async throws {
        try await checkMixedRefresh(badRule: "example.org##+js(noop)")
    }

    func testTruncatedExceptionsKeepTheWorkingEditionWhileSiblingAdvances() async throws {
        // The sibling also declares the first exception, so it needs no new slot.
        var rules = "@@/needed.png$image\n"
        for index in 1..<200_000 { rules += "news.example#@#.ad\(index)\n" }
        rules += "/partial.png$image\n@@/partial.png$image"
        try await checkMixedRefresh(badRule: rules)
    }

    func testRejectedDownloadKeepsPriorEditionWhileSiblingAdvances() async throws {
        try await checkMixedRefresh(badRule: "/partial.png$image\n##.rejected")
    }

    private func checkMixedRefresh(badRule: String) async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let directory = fixture.directory.appending(path: "Fetched")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appending(path: "easylist.txt")
        let previous = edition("1", rule: "/shared.png$image")
        try previous.write(to: file)
        try previous.write(to: directory.appending(path: "easyprivacy.txt"))
        var instant = Date(timeIntervalSince1970: 1_700_000_000)
        let bad = edition("2", rule: badRule)
        // Its exception ends up in the parts of the bad list too.
        let good = edition("3", rule: "/shared.png$image\n/new.png$image\n@@/needed.png$image")
        let lists = FilterLists(defaults: fixture.defaults, directory: directory, bundled: [:],
                                store: fixture.ruleStore, now: { instant }, fetch: filterReply { url in
            switch url.lastPathComponent {
            case "easylist.txt": return bad
            case "easyprivacy.txt": return good
            default: throw URLError(.notConnectedToInternet)
            }
        }, compiler: { store, id, json in
            if json.contains(".rejected") { throw CocoaError(.fileWriteUnknown) }
            return try await store.compileContentRuleList(forIdentifier: id, encodedContentRuleList: json)
        })
        _ = await lists.load()
        instant.addTimeInterval(86_401)
        let result = await lists.rebuild(.init(), downloading: ["easylist", "easyprivacy"]).value
        let expected = ["easylist": "1", "easyprivacy": "3"]
        XCTAssertEqual(lists.compiledVersions(), expected)
        XCTAssertTrue(lists.failed.contains("easylist"))
        XCTAssertFalse(lists.failed.contains("easyprivacy"))
        let source = try XCTUnwrap(lists.sources.first { $0.id == "easylist" })
        XCTAssertEqual(lists.edition(for: source)?.updated, instant.addingTimeInterval(-86_401))
        XCTAssertEqual(try Data(contentsOf: file), previous)
        let parts = try XCTUnwrap(result)
        XCTAssertEqual(parts.map(\.sources), [["easylist", "easyprivacy"], ["easyprivacy"]])
        let reopened = FilterLists(defaults: fixture.defaults, directory: directory, bundled: [:], store: fixture.ruleStore)
        let restored = await reopened.load(compiling: false)
        XCTAssertEqual(restored.map(\.sources), parts.map(\.sources))
        XCTAssertEqual(reopened.compiledVersions(), expected)
        XCTAssertTrue(reopened.failed.contains("easylist"))
    }

    func testColdRejectionReplacesAllOwnersWithoutActivatingPartialRules() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let directory = fixture.directory.appending(path: "Fetched")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fallback = fixture.directory.appending(path: "bundled.txt")
        try edition("1", rule: "/fallback.png$image").write(to: fallback)
        try edition("2", rule: "/partial.png$image\n##.rejected").write(to: directory.appending(path: "easylist.txt"))
        try edition("3", rule: "##.rejected").write(to: directory.appending(path: "ubo-filters.txt"))
        try edition("4", rule: "/tracker.png$image").write(to: directory.appending(path: "easyprivacy.txt"))
        let lists = FilterLists(defaults: fixture.defaults, directory: directory, bundled: ["easylist": fallback],
                                store: fixture.ruleStore, compiler: { store, id, json in
            if json.contains(".rejected") { return nil }
            return try await store.compileContentRuleList(forIdentifier: id, encodedContentRuleList: json)
        })
        let local = try LocalPageFixture { path in
            if path.contains(".png") { return ("image/png", LocalPageFixture.pixel) }
            return ("text/html", Data("<img src='/fallback.png'><img src='/partial.png'><img src='/tracker.png'>".utf8))
        }
        let browser = await fixture.browser(filterLists: lists)
        await browser.privacy.prepareContentRules()
        let tab = browser.tabManager.newTab()
        let url = try local.url("/cold")
        await completedNavigation(of: tab) { tab.load(url); _ = tab.displayWebView() }
        XCTAssertEqual(local.count("/partial.png"), 1)
        XCTAssertEqual(local.count("/fallback.png"), 0)
        XCTAssertEqual(local.count("/tracker.png"), 0)
        XCTAssertEqual(lists.compiledVersions(), ["easylist": "1", "easyprivacy": "4"])
        XCTAssertTrue(lists.failed.isSuperset(of: ["easylist", "ubo-filters"]))
        XCTAssertFalse(lists.failed.contains("easyprivacy"))
    }

    func testEnabledListsDownloadTogether() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let both = expectation(description: "Both requests in flight")
        let held = AsyncStream<Void>.makeStream()
        defer { held.continuation.finish() }
        var active = Set<String>()
        let data = edition("1", rule: "/ad.png$image")
        let lists = FilterLists(defaults: fixture.defaults, directory: fixture.directory, bundled: [:],
                                store: fixture.ruleStore, fetch: filterReply { url in
            active.insert(url.lastPathComponent)
            defer { active.remove(url.lastPathComponent) }
            if active.count == 2 { both.fulfill() }
            for await _ in held.stream {}
            return data
        })
        await lists.load(compiling: false)
        let task = lists.rebuild(.init(), downloading: ["easylist", "easyprivacy"])
        _ = await XCTWaiter().fulfillment(of: [both], timeout: 5)
        XCTAssertEqual(active, ["easylist.txt", "easyprivacy.txt"])
        held.continuation.finish()
        _ = await task.value
        XCTAssertEqual(lists.compiledVersions(), ["easylist": "1", "easyprivacy": "1"])
    }

    func testRefreshRevalidatesSavedEditionWithoutRewritingIt() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let file = fixture.directory.appending(path: "easylist.txt")
        let data = edition("1", rule: "/ad.png$image")
        let tag = #""v1""#
        let modified = "Mon, 14 Dec 2026 12:00:00 GMT"
        let first = FilterLists(defaults: fixture.defaults, directory: fixture.directory, bundled: [:],
                                store: fixture.ruleStore, fetch: { request in
            let headers = ["ETag": tag, "Last-Modified": modified]
            return (data, try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(request.url), statusCode: 200,
                                                       httpVersion: nil, headerFields: headers)))
        })
        await first.load(compiling: false)
        _ = await first.rebuild(.init(), downloading: ["easylist"]).value
        XCTAssertEqual(try Data(contentsOf: file), data)
        var requests: [URLRequest] = []
        let reopened = FilterLists(defaults: fixture.defaults, directory: fixture.directory, bundled: [:],
                                   store: fixture.ruleStore, fetch: { request in
            requests.append(request)
            return (Data(), try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(request.url), statusCode: 304,
                                                         httpVersion: nil, headerFields: nil)))
        }, saveDownloads: { _, _ in XCTFail("Rewrote unchanged list") },
           compiler: { _, _, _ in XCTFail("Recompiled unchanged rules"); return nil })
        await reopened.load(compiling: false)
        _ = await reopened.rebuild(.init(), downloading: ["easylist"]).value
        XCTAssertEqual(requests.count, 1)
        let request = try XCTUnwrap(requests.first)
        XCTAssertEqual(request.value(forHTTPHeaderField: "If-None-Match"), tag)
        XCTAssertEqual(request.value(forHTTPHeaderField: "If-Modified-Since"), modified)
        XCTAssertFalse(reopened.failed.contains("easylist"))
        XCTAssertEqual(reopened.compiledVersions(), ["easylist": "1"])
    }

    func testRevalidationRestoresMissingExceptionTextWithoutRecompiling() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let blocks = fixture.directory.appending(path: "blocks.txt")
        try edition("1", rule: "/ad.png$image\n/needed.png$image").write(to: blocks)
        let exceptions = edition("2", rule: "@@/needed.png$image")
        let file = fixture.directory.appending(path: "ubo-filters.txt")
        let tag = #""v2""#
        var requests: [String?] = []
        var compiles = 0
        let lists = FilterLists(defaults: fixture.defaults, directory: fixture.directory,
                                bundled: ["easylist": blocks], store: fixture.ruleStore, fetch: { request in
            let validator = request.value(forHTTPHeaderField: "If-None-Match")
            requests.append(validator)
            let unchanged = validator == tag
            let http = try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(request.url), statusCode: unchanged ? 304 : 200,
                                                     httpVersion: nil, headerFields: ["ETag": tag]))
            return (unchanged ? Data() : exceptions, http)
        }, compiler: { store, id, json in
            compiles += 1
            return try await store.compileContentRuleList(forIdentifier: id, encodedContentRuleList: json)
        })
        await lists.load(compiling: false)
        let initial = await lists.rebuild(.init(), downloading: ["ubo-filters"]).value
        XCTAssertEqual(initial?.map(\.sources), [["easylist"]])
        XCTAssertEqual(compiles, 1)
        try FileManager.default.removeItem(at: file)
        _ = await lists.rebuild(.init(), downloading: ["ubo-filters"]).value
        XCTAssertEqual(requests, [nil, tag, nil])
        XCTAssertEqual(try Data(contentsOf: file), exceptions)
        XCTAssertEqual(compiles, 1, "An exception-only source has no WebKit part of its own")
    }

    func testFilterUpdatesUseNoStoredData() {
        let configuration = FilterLists.downloadSession.configuration
        XCTAssertNil(configuration.httpCookieStorage)
        XCTAssertFalse(configuration.httpShouldSetCookies)
        XCTAssertEqual(configuration.httpCookieAcceptPolicy, .never)
        XCTAssertNil(configuration.urlCredentialStorage)
        XCTAssertNil(configuration.urlCache)
    }

    func testFilterDownloadRefusesAPlaintextRedirectBeforeContactingItsTarget() async throws {
        let target = try LocalPageFixture { _ in ("text/plain", Data("||ads.example^".utf8)) }
        let origin = try LocalPageFixture(redirects: ["/list": target.url("/destination")]) { _ in ("text/plain", Data()) }
        let request = try URLRequest(url: origin.url("/list"))
        do {
            _ = try await FilterLists.download(request)
            XCTFail("Followed a plaintext filter-list redirect")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .unsupportedURL)
        }
        XCTAssertEqual(origin.count("/list"), 1)
        XCTAssertEqual(target.count("/destination"), 0)
    }

    func testFilterDownloadRejectsAnOversizedStream() async throws {
        let configuration = FilterLists.downloadSession.configuration
        configuration.protocolClasses = [BoundedFetchTests.Site.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let url = try XCTUnwrap(URL(string: "https://site.example/list?parts=20971520,1"))
        do {
            _ = try await FilterLists.download(URLRequest(url: url), using: session)
            XCTFail("Accepted more than 20 MiB without a Content-Length")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .dataLengthExceedsMaximum)
        }
    }

    func testSupersededRefreshRetriesOnTheNextActivation() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        fixture.defaults.removeObject(forKey: "xenon.filters.checked")
        let update = edition("1", rule: "/ad.png$image")
        var supersede: (() -> Void)?
        let lists = FilterLists(defaults: fixture.defaults, directory: fixture.directory.appending(path: "Fetched"),
                                bundled: [:], store: fixture.ruleStore, fetch: filterReply { url in
            guard url.lastPathComponent == "easylist.txt" else { throw URLError(.notConnectedToInternet) }
            supersede?()
            return update
        })
        await lists.load(compiling: false)
        var replacement: Task<[FilterLists.Part]?, Never>?
        supersede = { replacement = lists.rebuild(.init()) }
        await lists.refresh()
        supersede = nil
        let rebuild = try XCTUnwrap(replacement)
        _ = await rebuild.value
        XCTAssertTrue(lists.compiledVersions().isEmpty)
        await lists.refresh()
        XCTAssertEqual(lists.compiledVersions(), ["easylist": "1"])
    }

    func testRefreshKeepsTheLastCompleteEditionAndHonorsTheForegroundInterval() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let bundled = fixture.directory.appending(path: "bundled.txt")
        let fetched = fixture.directory.appending(path: "Fetched")
        let previous = edition("2", rule: "/after.png$image\n##.sponsored")
        try edition("1", rule: "/before.png$image").write(to: bundled)
        var instant = Date(timeIntervalSince1970: 1_700_000_000)
        var remote = previous
        var requests = 0
        var compiles: [String] = []
        var rejectedPart: String?
        fixture.defaults.removeObject(forKey: "xenon.filters.checked")
        let filters = FilterLists(
            defaults: fixture.defaults, directory: fetched, bundled: ["easylist": bundled], store: fixture.ruleStore,
            now: { instant },
            fetch: filterReply { url in
                XCTAssertEqual(url.scheme, "https")
                guard url.lastPathComponent == "easylist.txt" else { throw URLError(.notConnectedToInternet) }
                requests += 1
                instant.addTimeInterval(60)
                if remote.isEmpty { throw URLError(.serverCertificateUntrusted) }
                return remote
            },
            compiler: { store, id, json in
                compiles.append(id)
                // The second part must fail after the first was successfully compiled.
                if json.contains(".advert") {
                    rejectedPart = id
                    throw CocoaError(.fileWriteUnknown)
                }
                return try await store.compileContentRuleList(forIdentifier: id, encodedContentRuleList: json)
            }
        )

        let cold = await filters.load()
        XCTAssertEqual(cold.count, 1)
        let coldCompiles = compiles
        let warm = await filters.load()
        XCTAssertEqual(warm.count, 1)
        XCTAssertEqual(compiles, coldCompiles)

        let accepted = await filters.refresh()
        XCTAssertEqual(accepted?.count, 2)
        XCTAssertEqual(filters.compiledVersions(), ["easylist": "2"])
        XCTAssertEqual(requests, 1)
        XCTAssertEqual(fixture.defaults.double(forKey: "xenon.filters.checked"), instant.timeIntervalSince1970)
        let tooSoon = await filters.refresh()
        XCTAssertNil(tooSoon)
        XCTAssertEqual(requests, 1)

        instant.addTimeInterval(86_401)
        remote = Data()
        let declined = await filters.refresh()
        XCTAssertNil(declined)
        XCTAssertEqual(requests, 2)
        XCTAssertEqual(filters.compiledVersions(), ["easylist": "2"])
        remote = edition("3", rule: "/wrong.png$image\n##.advert")
        let rejected = await filters.refresh()
        XCTAssertNil(rejected)
        XCTAssertEqual(requests, 3)
        let failedID = try XCTUnwrap(rejectedPart)
        XCTAssertTrue(failedID.hasSuffix(".1"))
        XCTAssertEqual(filters.compiledVersions(), ["easylist": "2"])
        XCTAssertEqual(try Data(contentsOf: fetched.appending(path: "easylist.txt")), previous)
        let identifiers = await fixture.ruleStore.availableIdentifiers() ?? []
        XCTAssertFalse(identifiers.contains(String(failedID.dropLast()) + "0"))

        let reopened = FilterLists(defaults: fixture.defaults, directory: fetched, bundled: [:], store: fixture.ruleStore)
        let afterRelaunch = await reopened.load()
        XCTAssertEqual(afterRelaunch.count, 2)
        XCTAssertEqual(reopened.compiledVersions(), ["easylist": "2"])
        instant.addTimeInterval(86_401)
        remote = edition("4", rule: "/later.png$image")
        let recovered = await filters.refresh()
        XCTAssertNotNil(recovered)
        XCTAssertEqual(filters.compiledVersions(), ["easylist": "4"])
    }

    private func filteredPage(_ fixture: BrowserFixture, styles: LocalPageFixture) async throws -> (BrowserStore, BrowserTab) {
        let bundled = fixture.directory.appending(path: "bundled.txt")
        try edition("1", rule: "/blocked.css$stylesheet").write(to: bundled)
        let filters = FilterLists(defaults: fixture.defaults, directory: fixture.directory.appending(path: "Fetched"),
                                  bundled: ["easylist": bundled], store: fixture.ruleStore)
        fixture.defaults.set("On", forKey: BrowserTab.darkPagesKey)
        let browser = await fixture.browser(filterLists: filters)
        await browser.privacy.prepareContentRules()
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        // The transport has a synthetic HTTPS endpoint. WebKit checks the real loopback import.
        let child = try styles.url("/blocked.css").absoluteString
        tab.stylesheetConfiguration.protocolClasses = [SessionDarkPageTests.FixtureSheet.self]
        tab.standIn.stylesheetPolicy = { _, frame, view in
            try await DarkPages.allowsStylesheet(child, in: frame, of: view)
        }
        return (browser, tab)
    }

    private var readStylesheet: String {
        """
        try { return !!(await webkit.messageHandlers.darkPages.postMessage('https://assets.example/card.css')); }
        catch { return false; }
        """
    }

    private func filterReply(_ body: @escaping @MainActor (URL) async throws -> Data) -> FilterLists.Fetch {
        { request in
            let url = try XCTUnwrap(request.url)
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            return (try await body(url), response)
        }
    }

    private func edition(_ version: String, rule: String) -> Data {
        Data("[Adblock Plus 2.0]\n! Version: \(version)\n\(rule)\n".utf8)
    }
}
#endif
