#if !SWIFT_PACKAGE && os(iOS)
import Combine
import Foundation
import SwiftUI
import UIKit
import WebKit
import XCTest
import os
@testable import Xenon
import XenonCore

final class SessionDarkPageTests: BrowserSessionTestCase {
    // The keyboard journeys cover the two gestures. Run the other preference combinations
    // through the same WebKit forms and server, without refocusing a revealed password.
    func testRevealedPasswordInPrivateTab() async throws {
        try await signIn(reveal: true, privateTab: true, darkPages: .on, shields: .aggressive)
    }

    func testPasswordOnNextPageInRegularTab() async throws {
        try await signIn(reveal: false, privateTab: false, darkPages: .on, shields: .aggressive)
    }

    func testRevealedPasswordMatchingSystemAppearance() async throws {
        try await signIn(reveal: true, privateTab: false, darkPages: .match, shields: .aggressive)
    }

    func testPasswordOnNextPageMatchingSystemAppearance() async throws {
        try await signIn(reveal: false, privateTab: true, darkPages: .match, shields: .standard)
    }

    // Only the offline rule cache and its selection snapshot survive between forms.
    // Each browser still owns its preferences, tabs, cookies and filter-list instance.
    private nonisolated static let signInRules = TestStorage()

    override class func tearDown() {
        signInRules.remove()
        super.tearDown()
    }

    private func signIn(reveal: Bool, privateTab: Bool, darkPages: DarkPageMode, shields: ShieldLevel) async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        fixture.defaults.set(darkPages.rawValue, forKey: BrowserTab.darkPagesKey)
        fixture.defaults.set(true, forKey: PrivacyController.privateBlockingKey)
        fixture.defaults.set(true, forKey: BrowserTab.cookiePopupsKey)
        let preferences = BrowserPreferences(privacy: PrivacySettings(shieldLevel: shields))
        try fixture.write(preferences, key: BrowserStore.Keys.preferences)
        let cache = Self.signInRules
        try FileManager.default.createDirectory(at: cache.directory, withIntermediateDirectories: true)
        let store = try XCTUnwrap(WKContentRuleListStore(url: cache.directory))
        let filters = FilterLists(defaults: cache.defaults, directory: fixture.directory.appending(path: "Fetched"),
                                  store: store, fetch: { _ in throw URLError(.notConnectedToInternet) })
        let browser = await fixture.browser(filterLists: filters)
        await browser.privacy.prepareContentRules()
        XCTAssertTrue(filters.failed.isEmpty, "Unavailable bundled filters: \(filters.failed)")
        guard !browser.profile.activeFilters.isEmpty else {
            return XCTFail("Sign-in must exercise the bundled blocking rules")
        }
        let local = try LocalPageFixture.signIn(timeout: 15)
        let first = try local.url(reveal ? "/reveal" : "/login")
        let tab = browser.tabManager.newTab(isPrivate: privateTab, select: false)
        browser.tabManager.select(tab)
        let view = tab.displayWebView()
        let window = try showing(view, style: .dark)
        defer { window.isHidden = true; window.rootViewController = nil }
        guard await completedNavigation(of: tab, action: { tab.load(first) }) else { return }
        XCTAssertTrue(tab.isDarkPage)
        XCTAssertEqual(browser.profile.preferences.privacy.shieldLevel, shields)

        func enter(_ value: String, in field: String, before button: String, focus: Bool) async throws {
            let entered = try await view.callAsyncJavaScript("""
                const input = document.querySelector('[aria-label="' + field + '"]');
                const submit = document.querySelector('button');
                if (!input?.getClientRects().length || input.disabled || !submit?.getClientRects().length ||
                    submit.textContent !== button) return false;
                if (focus) input.focus();
                return document.activeElement === input && document.execCommand('insertText', false, value);
                """, arguments: ["field": field, "button": button, "value": value, "focus": focus], contentWorld: .page)
            XCTAssertEqual(entered as? Bool, true, "Could not enter \(field) before \(button)")
        }
        func submit() async -> Bool {
            await completedNavigation(of: tab, action: {
                view.evaluateJavaScript("document.querySelector('button').click()", completionHandler: nil)
            })
        }
        try await enter("reader@example.test", in: "Email", before: "Next", focus: true)
        if reveal {
            _ = try await view.evaluateJavaScript("document.querySelector('button').click()")
        } else {
            guard await submit() else { return }
            local.assertUsernameSubmission()
        }
        try await enter("sample123", in: "Password", before: "Sign in", focus: !reveal)
        guard await submit() else { return }
        let destination = try await view.evaluateJavaScript("document.body.innerText")
        XCTAssertEqual(destination as? String, "Signed in")
        local.assertSignInSubmission(reveal: reveal)
    }

    private func waitForUncoveredPage(_ view: WKWebView) async throws {
        try await rendered("Reloaded page uncovered", timeout: 5) { view.superview?.subviews.last === view }
    }

    func testLiveDarkPageToggleCannotChangeAnIncomingDocument() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        fixture.defaults.set("Off", forKey: BrowserTab.darkPagesKey)
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let local = try LocalPageFixture { _ in ("text/html", Data("<body>Article</body>".utf8)) }
        let page = try local.url()
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let view = tab.displayWebView()
        await completedNavigation(of: tab) { tab.load(page) }
        let next = try XCTUnwrap(view.loadHTMLString("Next", baseURL: URL(string: "https://next.example/")))
        tab.webView(view, didStartProvisionalNavigation: next)
        tab.toggleDarkPage()
        XCTAssertTrue(tab.isDarkPage)
        tab.webView(view, didCommit: next)
        XCTAssertFalse(tab.isDarkPage, "The button's choice belongs to the outgoing document's site")
    }

    func testPrivateDarkPageFollowsAppearanceAfterCancelledNavigation() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        fixture.defaults.set("Match System", forKey: BrowserTab.darkPagesKey)
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let local = try LocalPageFixture { _ in ("text/html", Data("<body>Article</body>".utf8)) }
        let page = try local.url()
        let tab = browser.tabManager.newTab(isPrivate: true)
        let view = tab.displayWebView()
        let window = try showing(view, style: .dark)
        defer { window.isHidden = true; window.rootViewController = nil }
        await completedNavigation(of: tab) { tab.load(page) }
        tab.toggleDarkPage()
        XCTAssertFalse(tab.isDarkPage)
        let destination = try XCTUnwrap(URL(string: "https://download.example/"))
        browser.privacy.updateSite(for: destination) { $0.darkPage = false }
        let next = try XCTUnwrap(view.loadHTMLString("Next", baseURL: destination))
        tab.webView(view, didStartProvisionalNavigation: next)
        tab.url = destination
        tab.toggleDarkPage()
        XCTAssertTrue(tab.isDarkPage)
        XCTAssertNil(tab.darkPageOverride(for: page))
        view.stopLoading()
        tab.webView(view, didFailProvisionalNavigation: next, withError: URLError(.cancelled))
        tab.url = page
        let light = expectation(description: "The page left on screen follows appearance again")
        let subscription = tab.$isDarkPage.first { !$0 }.sink { _ in light.fulfill() }
        defer { subscription.cancel() }
        window.overrideUserInterfaceStyle = .light
        await fulfillment(of: [light], timeout: 10)
        // The address may already show the download. Only one document committed.
        XCTAssertEqual(tab.documents, 1)
        let text = try await view.evaluateJavaScript("document.body.textContent") as? String
        XCTAssertEqual(text, "Article")
    }

    func testPreparingAnotherNavigationKeepsTheCurrentThemeUntilCommit() async {
        let configuration = WKWebViewConfiguration()
        let bridge = DarkPages(configuration: configuration, network: .ephemeral)
        await bridge.prepare()
        let controller = configuration.userContentController
        bridge.install(on: controller, enabled: true)
        bridge.committed()
        controller.removeAllUserScripts()
        bridge.install(on: controller, enabled: false)
        XCTAssertTrue(bridge.enabled, "A cancelled navigation or download leaves the current document active")
        bridge.committed()
        XCTAssertFalse(bridge.enabled)
    }

    func testOffOnlySamplesMainFrameEdgesOncePerPaint() async throws {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let bridge = DarkPages(configuration: configuration, network: .ephemeral)
        await bridge.prepare()
        let controller = configuration.userContentController
        controller.addUserScript(WKUserScript(source: """
            const observe = MutationObserver.prototype.observe;
            window.broad = 0;
            MutationObserver.prototype.observe = function(node, options) {
              if (options.subtree && (node === document || node === document.body)) broad++;
              return observe.call(this, node, options);
            };
            """, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .defaultClient))
        bridge.install(on: controller, enabled: false)
        XCTAssertTrue(controller.userScripts.allSatisfy(\.isForMainFrameOnly), "Off installed scripts in subframes")
        let view = WKWebView(frame: .zero, configuration: configuration)
        let window = try showing(view)
        defer { window.isHidden = true; window.rootViewController = nil }
        let sampled = expectation(description: "Initial edge colours")
        bridge.onEdges = { _, _ in sampled.fulfill(); bridge.onEdges = nil }
        view.loadHTMLString("<body><main>Article</main></body>", baseURL: nil)
        await fulfillment(of: [sampled], timeout: 5)
        let samples = try await view.callAsyncJavaScript("""
            const frame = requestAnimationFrame, hit = document.elementsFromPoint.bind(document);
            const pending = [];
            let reads = 0;
            try {
              window.requestAnimationFrame = callback => pending.push(callback);
              document.elementsFromPoint = (x, y) => { if (y === 1) reads++; return hit(x, y); };
              for (const node of [document.body, document.documentElement, document.head]) {
                if (node === document.head) node.append(document.createElement('style'));
                else node.classList.add('change');
                await Promise.resolve();
              }
              const before = reads;
              pending.splice(0).forEach(callback => callback(0));
              const after = reads;
              dispatchEvent(new PageTransitionEvent('pagehide'));
              document.body.className = '';
              await Promise.resolve();
              return [Number(typeof __xenonSetDark === 'function'), broad, before, after, pending.length];
            } finally {
              window.requestAnimationFrame = frame;
              document.elementsFromPoint = hit;
            }
            """, contentWorld: .defaultClient)
        XCTAssertEqual(samples as? [Int], [0, 0, 0, 1, 0], "Theme, broad observers, reads before/after paint, work after hide")
    }

    func testToggleReachesAFrameStillLoadingAnImage() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        fixture.defaults.set("Off", forKey: BrowserTab.darkPagesKey)
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let started = expectation(description: "Frame is waiting for its image")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let local = try LocalPageFixture { path in
            if path == "/held.png" {
                started.fulfill()
                if release.wait(timeout: .now() + 15) != .success { XCTFail("Frame did not resume") }
                return ("image/png", LocalPageFixture.pixel)
            }
            return ("text/html", Data("<body style='background:white'>Article</body>".utf8))
        }
        let page = try local.url()
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let view = tab.displayWebView()
        await completedNavigation(of: tab) { tab.load(page) }
        _ = try await view.evaluateJavaScript("""
            window.frameShown = new Promise(resolve => {
              const frame = document.createElement('iframe');
              frame.srcdoc = '<body style="background:white"><img src="/held.png"></body>';
              frame.onload = () => resolve(true);
              document.body.append(frame);
            }); true
            """)
        await fulfillment(of: [started], timeout: 15)
        tab.toggleDarkPage()
        release.signal()
        _ = try await view.callAsyncJavaScript("return await window.frameShown", contentWorld: .page)
        let color = try await view.evaluateJavaScript("frames[0].getComputedStyle(frames[0].document.body).backgroundColor")
        XCTAssertEqual(color as? String, "rgb(24, 26, 27)")
    }

    /// Dark Reader allows only public HTTPS names on the default port. Only the native
    /// session can see this sheet. WebKit itself never needs a live network connection.
    final class FixtureSheet: URLProtocol, @unchecked Sendable {
        override class func canInit(with request: URLRequest) -> Bool {
            request.url?.lastPathComponent == "card.css"
        }

        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            if request.url?.host != "assets.example" { XCTFail("Blocked CSS reached the native network") }
            if let query = request.url?.query, query.hasPrefix("hold-") {
                NotificationCenter.default.post(name: Notification.Name(String(query.prefix { $0 != "&" })), object: nil)
                return
            }
            let legacy = request.url?.query == "legacy"
            let type = legacy ? "text/css; charset=windows-1252" : "text/css"
            guard let url = request.url else { return }
            var headers = ["Content-Type": type]
            if url.query != "denied", request.value(forHTTPHeaderField: "Origin") != nil {
                headers["Access-Control-Allow-Origin"] = url.query?.hasPrefix("http:") == true ? url.query : "*"
            }
            if url.query?.hasPrefix("http:") == true, url.query != "http://other.example" {
                XCTAssertEqual(request.value(forHTTPHeaderField: "Origin"), url.query)
            }
            guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                  headerFields: headers) else { return }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if let query = request.url?.query, let count = Int(query) {
                client?.urlProtocol(self, didLoad: Data(repeating: 32, count: count))
                if count != 16_385 { client?.urlProtocolDidFinishLoading(self) }
                return
            }
            let css = legacy ? Data([46, 99, 97, 102, 233, 123, 125]) : Data("#card { background-color: white !important; color: black }".utf8)
            client?.urlProtocol(self, didLoad: css)
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    func testDarkPagesRespectEachDocumentsActiveScheme() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        fixture.defaults.set("On", forKey: BrowserTab.darkPagesKey)
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let local = try LocalPageFixture { path in
            let scheme = path == "/blue" ? "dark" : "light dark"
            return ("text/html", Data("""
                <!doctype html><meta name="theme-color" content="black">
                <style>
                  :root { color-scheme: \(scheme) }
                  body { background: #06f; color: white }
                  button { background: linear-gradient(red, blue) }
                </style>
                <body>Ocean <button>Waves</button>
                <iframe srcdoc="<meta name=color-scheme content=dark><body style='background:#06f'>Sea"></iframe>
                <iframe srcdoc="<meta name=color-scheme content=light><body style='background:white'>Sand"></iframe>
                """.utf8))
        }
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let view = tab.displayWebView()
        let window = try showing(view, style: .light)
        defer { window.isHidden = true; window.rootViewController = nil }
        let blue = try local.url("/blue"), dual = try local.url("/dual")
        func paint() async throws -> [String] {
            let result = try await view.evaluateJavaScript("""
                [getComputedStyle(document.body).backgroundColor, getComputedStyle(document.body).color,
                 getComputedStyle(document.querySelector('button')).backgroundImage,
                 ...Array.from(frames, f => f.getComputedStyle(f.document.body).backgroundColor)]
                """)
            return try XCTUnwrap(result as? [String])
        }
        let original = ["rgb(0, 102, 255)", "rgb(255, 255, 255)", "linear-gradient(rgb(255, 0, 0), rgb(0, 0, 255))"]
        let mixed = original + ["rgb(0, 102, 255)", "rgb(24, 26, 27)"]
        await completedNavigation(of: tab) { tab.load(blue) }
        let first = try await paint()
        XCTAssertEqual(first, mixed)
        XCTAssertTrue(tab.isDarkPage)
        XCTAssertNil(browser.privacy.site(for: blue).darkPage)
        await completedNavigation(of: tab) { tab.reload() }
        let reload = try await paint()
        XCTAssertEqual(reload, mixed)
        await completedNavigation(of: tab) { tab.load(dual) }
        let light = try await paint()
        XCTAssertNotEqual(light.first, original.first, "A light appearance still needs Dark Pages")
        XCTAssertEqual(light.suffix(2), mixed.suffix(2))
        await completedNavigation(of: tab) { tab.goBack() }
        let back = try await paint()
        XCTAssertEqual(back, mixed)
        _ = try await view.callAsyncJavaScript("await __xenonSettledBackground()", contentWorld: .defaultClient)
        tab.toggleDarkPage()
        XCTAssertNil(browser.privacy.site(for: blue).darkPage, "The restored site is already dark")
        XCTAssertTrue(tab.isDarkPage)
        let previous = tab.documents
        await completedNavigation(of: tab) { tab.goForward() }
        let forward = try await paint()
        XCTAssertEqual(forward, light)
        _ = try await view.callAsyncJavaScript("""
            await webkit.messageHandlers.darkPages.postMessage({generation: previous, siteDark: true});
            """, arguments: ["previous": previous], contentWorld: .defaultClient)
        tab.toggleDarkPage()
        let off = try await paint()
        XCTAssertEqual(off, original + ["rgb(0, 102, 255)", "rgb(255, 255, 255)"])
        XCTAssertEqual(browser.privacy.site(for: dual).darkPage, false)
    }

    func testLiveSchemeObservationInEitherScriptOrder() async throws {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let bridge = DarkPages(configuration: configuration, network: .ephemeral)
        await bridge.prepare()
        let controller = configuration.userContentController
        bridge.install(on: controller, enabled: true)
        // Run the installed scripts explicitly so WebKit can't pick the order for us.
        let frameScripts = controller.userScripts.filter { !$0.isForMainFrameOnly }
        let observer = try XCTUnwrap(frameScripts.first { $0.source.contains("CSSStyleRule.prototype") }).source
        let client = try XCTUnwrap(frameScripts.first { $0.source.contains("DarkReader") }).source
        controller.removeAllUserScripts()
        var channels = Set<String>()
        for clientFirst in [true, false] {
            let view = WKWebView(frame: .zero, configuration: configuration)
            _ = try await view.evaluateJavaScript("""
                document.head.innerHTML = '<style id="theme">:root { color-scheme: dark }</style>';
                // Observe the real signal without depending on its name.
                window.signals = [];
                const send = document.dispatchEvent.bind(document);
                document.dispatchEvent = event => { signals.push(event.type); return send(event); };
                true
                """)
            if !clientFirst { _ = try await view.evaluateJavaScript(observer) }
            _ = try await view.callAsyncJavaScript(client + "\n;__xenonSetDark(true)", contentWorld: .defaultClient)
            if clientFirst { _ = try await view.evaluateJavaScript(observer) }
            let signal = try await view.callAsyncJavaScript("""
                signals.length = 0;
                window.edit = scheme => document.getElementById('theme').sheet.cssRules[0].style.colorScheme = scheme;
                edit('only dark');
                await Promise.resolve();
                return signals[0];
                """, contentWorld: .page)
            let name = try XCTUnwrap(signal as? String)
            XCTAssertTrue(channels.insert(name).inserted, "Two documents shared a scheme event")

            // Hold the next frame and count actual cascade reads during a burst.
            let reads = try await view.callAsyncJavaScript("""
                // Drop the frame requested by the edit that identified the signal.
                __xenonSetDark(false);
                __xenonSetDark(true);
                const computed = getComputedStyle;
                const frame = requestAnimationFrame;
                const pending = [];
                let count = 0;
                try {
                  window.getComputedStyle = node => { count++; return computed(node); };
                  window.requestAnimationFrame = callback => pending.push(callback);
                  for (let i = 0; i < 20; i++) document.dispatchEvent(new Event(name));
                  const before = count;
                  pending.splice(0).forEach(callback => callback(0));
                  return [before, count];
                } finally {
                  window.getComputedStyle = computed;
                  window.requestAnimationFrame = frame;
                }
                """, arguments: ["name": name], contentWorld: .defaultClient)
            XCTAssertEqual(reads as? [Int], [0, 1], "A burst needs just one read on the next frame")

            _ = try await view.evaluateJavaScript("""
                signals.length = 0;
                Map.prototype.has = () => true;
                Object.defineProperty = () => {};
                Reflect.apply = () => null;
                window.Event = function() {};
                document.dispatchEvent = () => false;
                true
                """)
            for (enabled, scheme, expected) in [(true, "dark", 1), (false, "only dark", 1), (true, "dark", 2)] {
                _ = try await view.callAsyncJavaScript("__xenonSetDark(\(enabled))", contentWorld: .defaultClient)
                let count = try await view.callAsyncJavaScript("""
                    edit(scheme);
                    await Promise.resolve();
                    return signals.filter(type => type === name).length;
                    """, arguments: ["scheme": scheme, "name": name], contentWorld: .page)
                XCTAssertEqual(count as? Int, expected, "clientFirst=\(clientFirst), enabled=\(enabled)")
            }
        }
    }

    func testPrivateDarkPageReevaluatesLateStylesAndAppearance() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        fixture.defaults.set("Off", forKey: BrowserTab.darkPagesKey)
        let browser = await privateDarkBrowser(fixture, blocking: false)
        let local = try LocalPageFixture { path in
            if path == "/theme.css" {
                return ("text/css", Data(":root { color-scheme:light dark } .day:root { color-scheme:only light }".utf8))
            }
            return ("text/html", Data("<!doctype html><body style='background:white'>Article".utf8))
        }
        let page = try local.url()
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let view = tab.displayWebView()
        let window = try showing(view, style: .dark)
        defer { window.isHidden = true; window.rootViewController = nil }
        await completedNavigation(of: tab) { tab.load(page) }
        // The page is checked before its next paint, or a little later when the last check was slow.
        func check(_ expected: String, line: UInt = #line) async throws {
            let color = try await view.callAsyncJavaScript("""
                const color = () => getComputedStyle(document.body).backgroundColor;
                for (let frames = 0; frames < 300 && color() !== expected; frames++) await new Promise(requestAnimationFrame);
                return color();
                """, arguments: ["expected": expected], contentWorld: .page)
            XCTAssertEqual(color as? String, expected, line: line)
        }
        let themed = "rgb(24, 26, 27)", original = "rgb(255, 255, 255)"
        try await check(themed)
        _ = try await view.callAsyncJavaScript("""
            const link = document.createElement('link');
            link.rel = 'stylesheet';
            link.href = '/theme.css';
            await new Promise((resolve, reject) => {
              link.onload = resolve;
              link.onerror = reject;
              document.head.append(link);
            });
            """, contentWorld: .page)
        try await check(original)
        // Editing a live rule changes the cascade without a DOM mutation or a link load.
        for (scheme, expected) in [("light", themed), ("light dark", original)] {
            _ = try await view.callAsyncJavaScript("""
                const sheet = document.querySelector('link').sheet;
                sheet.cssRules[0].style.colorScheme = scheme;
                """, arguments: ["scheme": scheme], contentWorld: .page)
            try await check(expected)
        }
        _ = try await view.evaluateJavaScript("document.documentElement.className = 'day'")
        try await check(themed)
        _ = try await view.evaluateJavaScript("document.documentElement.className = ''")
        try await check(original)
        _ = try await view.evaluateJavaScript("""
            window.light = new Promise(resolve => matchMedia('(prefers-color-scheme: light)')
              .addEventListener('change', event => resolve(event.matches), {once: true})); true
            """)
        window.overrideUserInterfaceStyle = .light
        let light = try await view.callAsyncJavaScript("return await window.light", contentWorld: .page)
        XCTAssertEqual(light as? Bool, true)
        try await check(themed)
        XCTAssertTrue(tab.isDarkPage)
        XCTAssertNil(browser.privacy.site(for: page).darkPage)
    }

    func testBackRestoresTheCurrentDarkPagePreference() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let local = try LocalPageFixture { _ in ("text/html", Data("""
            <body style="background:white"><script>
            addEventListener('pageshow', event => window.restored = event.persisted);
            </script>Article</body>
            """.utf8)) }
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let view = tab.displayWebView()
        let window = try showing(view)
        defer { window.isHidden = true; window.rootViewController = nil }
        let first = try local.url("/first"), second = try local.url("/second")
        await completedNavigation(of: tab) { tab.load(first) }
        tab.toggleDarkPage()
        let color = "getComputedStyle(document.body).backgroundColor"
        let dark = try await view.evaluateJavaScript(color)
        XCTAssertEqual(dark as? String, "rgb(24, 26, 27)")
        await completedNavigation(of: tab) { tab.load(second) }
        tab.toggleDarkPage()
        await completedNavigation(of: tab) { tab.goBack() }
        let restored = try await view.evaluateJavaScript("window.restored")
        XCTAssertEqual(restored as? Bool, true)
        let current = try await view.evaluateJavaScript(color)
        XCTAssertEqual(current as? String, "rgb(255, 255, 255)")
        XCTAssertFalse(tab.isDarkPage)
    }

    func testBackThemesFramesCachedWithDarkPagesOff() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        fixture.defaults.set("Off", forKey: BrowserTab.darkPagesKey)
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let local = try LocalPageFixture { path in
            let frame = path == "/first" ? "<iframe src='/child'></iframe>" : ""
            return ("text/html", Data("<body style='background:white'>Article\(frame)</body>".utf8))
        }
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let view = tab.displayWebView()
        let window = try showing(view)
        defer { window.isHidden = true; window.rootViewController = nil }
        let first = try local.url("/first"), second = try local.url("/second")
        await completedNavigation(of: tab) { tab.load(first) }
        _ = try await view.evaluateJavaScript("frames[0].cached = true")
        await completedNavigation(of: tab) { tab.load(second) }
        tab.toggleDarkPage()
        await completedNavigation(of: tab) { tab.goBack() }
        let colours = try await underHostCeiling("Cached main frame did not darken") {
            try await view.callAsyncJavaScript("""
                const background = w => w.getComputedStyle(w.document.body).backgroundColor;
                while (background(window) === 'rgb(255, 255, 255)') await new Promise(requestAnimationFrame);
                return [background(window), frames[0].cached ? background(frames[0]) : 'reloaded'];
                """, contentWorld: .page) as? [String] ?? []
        }
        XCTAssertEqual(colours, ["rgb(24, 26, 27)", "rgb(24, 26, 27)"])
    }

    func testLightNavigationOnlyCapturesThePageForReload() async throws {
        final class CountingView: WKWebView {
            var captures = 0
            override func snapshotView(afterScreenUpdates afterUpdates: Bool) -> UIView? {
                captures += 1
                return UIView()
            }
        }
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        fixture.defaults.set(DarkPageMode.off.rawValue, forKey: BrowserTab.darkPagesKey)
        let local = try LocalPageFixture { _ in ("text/html", Data("<a href='/next'>Next</a>".utf8)) }
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let page = try local.url()
        _ = tab.displayWebView()
        await completedNavigation(of: tab) { tab.load(page) }
        let view = CountingView(frame: .zero, configuration: WKWebViewConfiguration())
        let window = try showing(view)
        defer { window.isHidden = true; window.rootViewController = nil }
        tab.dialogs.mainFrameDestination = try local.url("/next")
        tab.snapshots.holdPage(of: view)
        XCTAssertEqual(view.captures, 0)
        tab.dialogs.mainFrameDestination = page
        tab.snapshots.holdPage(of: view)
        XCTAssertEqual(view.captures, 1)
        XCTAssertTrue(tab.snapshots.showHeldPage(over: view))
        tab.snapshots.releaseHeldPage()
    }

    /// The picture of the previous page lifts on these reports, so a check still resting must run before each.
    func testAWaitingSchemeCheckRunsBeforeThePageIsReportedReady() async throws {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let bridge = DarkPages(configuration: configuration, network: .ephemeral)
        bridge.heldHeight = { 1 }
        await bridge.prepare()
        // The clock runs backwards, so a rest never ends on its own.
        configuration.userContentController.addUserScript(WKUserScript(source: """
            let clock = -1;
            performance.now = () => clock *= 10;
            const handler = webkit.messageHandlers.darkPages, post = handler.postMessage.bind(handler);
            globalThis.reports = [];
            handler.postMessage = message => {
              if (['themed', 'pictured'].includes(message)) reports.push(message, getComputedStyle(document.body).backgroundColor);
              return post(message);
            };
            """, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .defaultClient))
        bridge.install(on: configuration.userContentController, enabled: true)
        let view = WKWebView(frame: .zero, configuration: configuration)
        let window = try showing(view)
        defer { window.isHidden = true; window.rootViewController = nil }
        // Dark at first, light once its style arrives, then dark again after it has loaded.
        view.loadHTMLString("""
            <!doctype html><html style="color-scheme:dark">
            <style>:root { color-scheme:light !important } body { background:white }</style><body>Article
            <script>addEventListener('load', () => document.documentElement.style.setProperty('color-scheme', 'dark', 'important'))</script>
            """, baseURL: nil)
        try await rendered("Page loaded", timeout: 5) { !view.isLoading }
        let reports = try await view.callAsyncJavaScript("""
            for (let frames = 0; frames < 300 && reports.length < 4; frames++) await new Promise(requestAnimationFrame);
            return reports;
            """, contentWorld: .defaultClient)
        XCTAssertEqual(reports as? [String], ["themed", "rgb(24, 26, 27)", "pictured", "rgb(255, 255, 255)"])
    }

    func testLateFrameStaysDarkWhileReloading() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        fixture.defaults.set("On", forKey: BrowserTab.darkPagesKey)
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let requested = expectation(description: "Sign-in frame requested")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let form = try LocalPageFixture { _ in
            requested.fulfill()
            if release.wait(timeout: .now() + 15) != .success { XCTFail("Frame did not resume") }
            return ("text/html", Data("<body style='background:navy;color:white'>Account</body>".utf8))
        }
        let site = try LocalPageFixture { _ in
            ("text/html", Data("<!doctype html><meta name=viewport content='width=device-width'><body style='background:white'>Account".utf8))
        }
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let view = tab.displayWebView()
        let window = try showing(view)
        defer { window.isHidden = true; window.rootViewController = nil }
        let page = try site.url()
        guard await completedNavigation(of: tab, action: { tab.load(page) }),
              await completedNavigation(of: tab, action: { tab.reload() }) else { return }
        try await waitForUncoveredPage(view)
        func center(_ name: String) async throws -> [Int] {
            _ = try await view.callAsyncJavaScript("await __xenonSettledBackground()", contentWorld: .defaultClient)
            let shot = try await view.takeSnapshot(configuration: nil)
            let attachment = XCTAttachment(image: shot)
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
            let image = try XCTUnwrap(shot.cgImage)
            let sample = try XCTUnwrap(image.cropping(to: CGRect(x: image.width / 2, y: image.height / 2, width: 1, height: 1)))
            let pixel = try pixels { $0.draw(sample, in: CGRect(x: 0, y: 0, width: 1, height: 1)) }[0]
            return [pixel.red, pixel.green, pixel.blue]
        }
        let background = try await center("Parent")
        XCTAssertLessThan(try XCTUnwrap(background.max()), 60)
        _ = try await view.callAsyncJavaScript("""
            const frame = document.createElement('iframe');
            frame.style = 'position:fixed;inset:10%;width:80%;height:80%;border:none';
            frame.src = address;
            window.shown = new Promise(resolve => frame.onload = () => resolve(true));
            document.body.append(frame);
            """, arguments: ["address": try form.url().absoluteString], contentWorld: .page)
        await fulfillment(of: [requested], timeout: 15)
        let loading = try await center("Loading")
        XCTAssertLessThan(try XCTUnwrap(loading.max()), 60, "The late frame flashed white: \(loading)")
        release.signal()
        _ = try await view.callAsyncJavaScript("await window.shown", contentWorld: .page)
        let loaded = try await center("Loaded")
        XCTAssertGreaterThan(loaded[2], loaded[0] + 40, "The form should show its own blue background")
    }

    func testReloadKeepsTheDarkPageOnScreenUntilTheNewOneIsThemed() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        fixture.defaults.set("On", forKey: BrowserTab.darkPagesKey)
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let requested = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let local = try LocalPageFixture { path in
            if path == "/site.css" {
                requested.signal()
                if release.wait(timeout: .now() + 15) != .success { XCTFail("Stylesheet was not released") }
                return ("text/css", Data("header{background:navy;color:white}".utf8))
            }
            if path == "/late.js" { return ("text/javascript", Data()) }
            return ("text/html", Data("""
                <!doctype html><head><link rel="stylesheet" href="/site.css"></head>
                <body><header>Cameras</header><script src="/late.js"></script></body>
                """.utf8))
        }
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let view = tab.displayWebView()
        let window = try showing(view)
        defer { window.isHidden = true; window.rootViewController = nil }
        let page = try local.url()
        release.signal()
        await completedNavigation(of: tab) { tab.load(page) }
        XCTAssertTrue(tab.isDarkPage)
        var whileLoading: UIView?
        var tapped: UIView?
        try await completedNavigation(of: tab, action: { tab.reload() }) {
            let arrived = await Task.detached { Self.signalled(requested) && Self.signalled(requested) }.value
            guard arrived else { return XCTFail("The reloaded page never asked for its stylesheet") }
            whileLoading = view.superview?.subviews.last
            tapped = view.superview?.hitTest(CGPoint(x: view.frame.midX, y: view.frame.midY), with: nil)
            release.signal()
        }
        XCTAssertFalse(whileLoading === view, "The dark page being left stays on screen while the new one is themed")
        XCTAssertFalse(tapped?.isDescendant(of: view) ?? true, "A tap on the picture never reaches the page hidden under it")
        // A reload also waits for the page to be rebuilt; testReloadKeepsThePageOnScreenUntilItsScriptsHaveRebuiltIt
        // proves that report lifts the picture without the deadline.
        try await waitForUncoveredPage(view)
        XCTAssertTrue(view.superview?.subviews.last === view, "The themed page shows once it is ready")
    }

    func testReloadKeepsThePageOnScreenUntilItsScriptsHaveRebuiltIt() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        fixture.defaults.set("Off", forKey: BrowserTab.darkPagesKey)
        let contentRequested = DispatchSemaphore(value: 0)
        let releaseContent = DispatchSemaphore(value: 0)
        defer { releaseContent.signal() }
        // A 1×1 PNG.
        let png = try XCTUnwrap(Data(base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII="))
        // Each load asks for its own content, so a reload can never take it from the cache.
        let loads = OSAllocatedUnfairLock(initialState: 0)
        let local = try LocalPageFixture { path in
            if path.hasPrefix("/photo") { return ("image/png", png) }
            if path.hasPrefix("/content") {
                contentRequested.signal()
                if releaseContent.wait(timeout: .now() + 15) != .success { XCTFail("Content was not released") }
                return ("text/html", Data("""
                    <header style="position:fixed;top:0;left:0;right:0;height:50px;background:rgb(0,0,128)">Shop</header>
                    <div style="height:6000px;padding-top:50px">Cameras<img src="/photo.png" width="100" height="100"></div>
                    """.utf8))
            }
            let load = loads.withLock { $0 += 1; return $0 }
            // Like many shops, the page builds its content with a script after load.
            return ("text/html", Data("""
                <!doctype html><meta name="viewport" content="width=device-width"><body style="margin:0"><main></main>
                <script>addEventListener('load', async () => {
                  document.querySelector('main').innerHTML = await (await fetch('/content\(load)')).text();
                });</script></body>
                """.utf8))
        }
        let page = try local.url()
        // Only the page's own report can lift the picture: the native deadline never fires.
        let tab = BrowserTab(defaults: fixture.defaults, clock: StoppedClock(), websiteDataStore: .nonPersistent()).hosted()
        tab.configurePrivacy(ruleList: nil, filters: [], settings: PrivacySettings())
        let view = tab.displayWebView()
        let window = try showing(view)
        defer { window.isHidden = true; window.rootViewController = nil }
        releaseContent.signal()
        await completedNavigation(of: tab) { tab.load(page) }
        let built = await Task.detached { Self.signalled(contentRequested) }.value
        XCTAssertTrue(built, "The first load fetched its content")
        // The picture records the height the web view reports, which follows the page a frame later.
        try await rendered("Rebuilt document height", timeout: 5) {
            view.scrollView.contentSize.height / view.scrollView.zoomScale >= 5000
        }
        // The bar arrives after load, so nothing has looked for it yet.
        tab.notePinnedTop()
        // Its colour is sampled on the frame after the bar is found.
        let band = UIColor(red: 0, green: 0, blue: 128 / 255, alpha: 1)
        try await rendered("Page pinned at the top, under a band in its colour", timeout: 5) { tab.pinsItsTop && tab.bandColour == band }
        // Every colour the band takes, since a wrong one can be gone by the frame after the page shows.
        var bands: [UIColor] = []
        let shown = view.publisher(for: \.underPageBackgroundColor).sink { _ in bands.append(tab.bandColour) }
        defer { shown.cancel() }
        await completedNavigation(of: tab) { tab.reload() }
        let asked = await Task.detached { Self.signalled(contentRequested) }.value
        XCTAssertTrue(asked, "The reloaded page asked for its content")
        // The empty page has loaded and had time to report itself; its content is still on its way.
        _ = try await view.callAsyncJavaScript("""
            for (let frame = 0; frame < 12; frame++) await new Promise(next => requestAnimationFrame(next));
            """, contentWorld: .defaultClient)
        XCTAssertFalse(view.superview?.subviews.last === view,
                       "A reload keeps the page on screen until its scripts have rebuilt it")
        XCTAssertTrue(tab.pinsItsTop, "The band keeps the held page's bar while the empty page sits under the picture")
        XCTAssertEqual(tab.bandColour, band, "The band keeps the held page's colour")
        releaseContent.signal()
        try await waitForUncoveredPage(view)
        XCTAssertTrue(view.superview?.subviews.last === view,
                      "The rebuilt page shows once its pictures on screen are drawn")
        XCTAssertTrue(tab.pinsItsTop, "The rebuilt page's bar, added after load, is found before the page shows")
        XCTAssertEqual(tab.bandColour, band, "The band takes the rebuilt page's colour, not the empty page's")
        XCTAssertTrue(bands.allSatisfy { $0 == band }, "The band flashed another colour as the rebuilt page showed: \(bands)")
    }

    func testLiveDarkPageKeepsEmbeddedTextReadable() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        fixture.defaults.set("Off", forKey: BrowserTab.darkPagesKey)
        let browser = fixture.launch(clock: StoppedClock())
        await browser.tabManager.finishRestoration()
        await browser.privacy.prepareContentRules()
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        tab.stylesheetConfiguration.protocolClasses = [FixtureSheet.self]
        // Hold the first four reads. Only the last sheet supplies the form's own colours.
        let gates = (0..<4).map { _ in AsyncStream<Void>.makeStream() }
        defer { gates.forEach { $0.continuation.finish() } }
        let occupied = expectation(description: "Four stylesheet reads in flight")
        occupied.expectedFulfillmentCount = gates.count
        var reads = 0
        tab.standIn.stylesheetPolicy = { address, _, _ in
            guard URL(string: address)?.host == "assets.example" else { return false }
            let index = reads
            reads += 1
            if gates.indices.contains(index) {
                occupied.fulfill()
                var iterator = gates[index].stream.makeAsyncIterator()
                _ = await iterator.next()
            }
            return true
        }
        let local = try LocalPageFixture { path in
            if path != "/form" {
                return ("text/html", Data("""
                    <!doctype html><meta name="viewport" content="width=device-width">
                    <body style="background:white;height:300vh;padding-top:180px"><iframe style="border:none" src="/form"></iframe>
                    """.utf8))
            }
            let imports = (2...4).map { "<style>@import url('https://assets.example/card.css?\($0)');</style>" }.joined()
            return ("text/html", Data("""
                <meta http-equiv="Content-Security-Policy" content="style-src 'unsafe-inline'">
                <style>@import url('https://assets.example/card.css?1'); body { color: #1d1d1f; font: 20px system-ui }</style>
                \(imports)
                <style>@import url('https://assets.example/card.css');</style>
                <div id="card">Account<input></div><p>Privacy information</p>
                """.utf8))
        }
        let view = tab.displayWebView()
        let window = try showing(view)
        defer { window.isHidden = true; window.rootViewController = nil }
        let page = try local.url()
        guard await completedNavigation(of: tab, action: { tab.load(page) }) else { return }
        _ = try await view.evaluateJavaScript("scrollTo(0, 100); frames[0].document.querySelector('input').value = 'Draft'")
        func paint(_ stage: String? = nil, settled: Bool = false) async throws -> [String] {
            let result = try await underHostCeiling("Form colours at " + (stage ?? "repeat toggle")) {
                try await view.callAsyncJavaScript("""
                    const w = frames[0], doc = w.document, card = doc.getElementById('card');
                    const css = node => w.getComputedStyle(node);
                    do { await new Promise(requestAnimationFrame); }
                    while (settled && doc.querySelector('.darkreader--fallback')?.textContent);
                    return [getComputedStyle(document.body).backgroundColor, css(card).backgroundColor,
                            css(card).color, css(doc.querySelector('p')).color];
                    """, arguments: ["settled": settled], contentWorld: .page) as? [String] ?? []
            }
            if let stage {
                let shot = XCTAttachment(image: try await view.takeSnapshot(configuration: nil))
                shot.name = stage
                shot.lifetime = .keepAlways
                add(shot)
            }
            return try XCTUnwrap(result)
        }
        let original = try await paint("Original")
        XCTAssertEqual(original.last, "rgb(29, 29, 31)")
        tab.toggleDarkPage()
        await fulfillment(of: [occupied], timeout: 15)
        let live = try await paint("Live")
        XCTAssertFalse(view.superview?.subviews.last === view, "Do not show controls in temporary colours")
        XCTAssertEqual(reads, 4)
        XCTAssertEqual(live.first, "rgb(24, 26, 27)")
        XCTAssertEqual(live.suffix(2), ["rgb(232, 230, 227)", "rgb(232, 230, 227)"], "Pending form: \(live)")
        gates.forEach { $0.continuation.finish() }
        let themed = try await paint("Themed", settled: true)
        XCTAssertEqual(themed, ["rgb(24, 26, 27)", "rgb(24, 26, 27)", "rgb(232, 230, 227)", "rgb(213, 209, 204)"])
        try await waitForUncoveredPage(view)
        // Seven more activations would exhaust the document's 32 reads if each fetched five sheets.
        for _ in 0..<7 {
            tab.toggleDarkPage()
            let light = try await paint()
            XCTAssertEqual(light, original)
            tab.toggleDarkPage()
            let repeated = try await paint(settled: true)
            try await waitForUncoveredPage(view)
            XCTAssertEqual(repeated, themed)
        }
        XCTAssertEqual(reads, 5, "The same document already supplied all five sheets")
        let state = try await view.evaluateJavaScript("[String(scrollY), frames[0].document.querySelector('input').value]")
        XCTAssertEqual(state as? [String], ["100", "Draft"])
        tab.toggleDarkPage()
        let restored = try await paint("Off")
        XCTAssertEqual(restored, original)
        tab.toggleDarkPage()
        guard await completedNavigation(of: tab, action: { tab.reload() }) else { return }
        let reloaded = try await paint("Reload", settled: true)
        XCTAssertEqual(reloaded, themed)
    }

    func testDarkPageButtonKeepsItsChoiceForTheSite() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        fixture.defaults.set("Off", forKey: BrowserTab.darkPagesKey)
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let local = try LocalPageFixture { _ in ("text/html", Data("<body style='background:white'>Article</body>".utf8)) }
        let page = try local.url()
        var windows: [UIWindow] = []
        defer { windows.forEach { $0.isHidden = true; $0.rootViewController = nil } }
        // Dark Reader themes only a document on screen, as a selected tab is.
        func open(_ tab: BrowserTab) async throws {
            await completedNavigation(of: tab) { _ = tab.displayWebView() }
            windows.append(try showing(tab.displayWebView()))
        }
        func reloaded(_ tab: BrowserTab) async throws -> String? {
            await completedNavigation(of: tab) { tab.reload() }
            return try await tab.displayWebView().evaluateJavaScript("getComputedStyle(document.body).backgroundColor") as? String
        }
        let tab = browser.tabManager.newTab(url: page)
        try await open(tab)
        tab.toggleDarkPage()
        let kept = try await reloaded(tab)
        XCTAssertTrue(tab.isDarkPage, "A reload keeps the button's choice")
        XCTAssertEqual(kept, "rgb(24, 26, 27)")
        XCTAssertEqual(browser.privacy.site(for: page).darkPage, true, "The Shields panel shows the button's choice")
        let other = browser.tabManager.newTab(url: page)
        try await open(other)
        XCTAssertTrue(other.isDarkPage, "Another tab on the site opens dark")

        browser.tabManager.select(tab)
        tab.toggleDarkPage()
        let light = try await reloaded(tab)
        XCTAssertFalse(tab.isDarkPage, "Turning it back off also lasts")
        XCTAssertEqual(light, "rgb(255, 255, 255)")
        XCTAssertNil(browser.privacy.site(for: page).darkPage, "A choice that matches the setting is forgotten")

        let secret = browser.tabManager.newTab(isPrivate: true, url: page)
        try await open(secret)
        let view = secret.displayWebView()
        func scheme(_ value: String) async throws {
            _ = try await view.callAsyncJavaScript("""
                document.documentElement.style.colorScheme = value;
                await __xenonSettledBackground();
                """, arguments: ["value": value], contentWorld: .defaultClient)
        }
        try await scheme("dark")
        secret.toggleDarkPage()
        XCTAssertNil(secret.darkPageOverride(for: page), "A site's own theme must not create a private override")
        XCTAssertFalse(secret.isDarkPage)
        try await scheme("light")
        secret.toggleDarkPage()
        _ = try await reloaded(secret)
        XCTAssertTrue(secret.isDarkPage, "A private tab keeps its choice while it is open")
        XCTAssertNil(browser.privacy.site(for: page).darkPage, "A private choice leaves no site setting behind")
        XCTAssertEqual(secret.darkPageOverride(for: page), true)
        XCTAssertTrue(browser.privacy.siteHasOwnSettings(page, in: secret))
        browser.privacy.resetSite(for: secret)
        XCTAssertFalse(secret.isDarkPage)
        XCTAssertFalse(browser.privacy.siteHasOwnSettings(page, in: secret))
        tab.setDarkPageOverride(true, for: page)
        XCTAssertTrue(secret.isDarkPage, "Private tabs inherit Website Settings until overridden")
        secret.setDarkPageOverride(false, for: page)
        XCTAssertFalse(secret.isDarkPage)
        XCTAssertTrue(tab.isDarkPage)
        browser.privacy.resetSite(for: secret)
        XCTAssertTrue(secret.isDarkPage)
        XCTAssertEqual(browser.privacy.site(for: page).darkPage, true)
        tab.setDarkPageOverride(nil, for: page)

        browser.tabManager.select(tab)
        // The same fixture under another name is another site.
        var elsewhere = try XCTUnwrap(URLComponents(url: page, resolvingAgainstBaseURL: false))
        elsewhere.host = "localhost"
        let next = try XCTUnwrap(elsewhere.url)
        await completedNavigation(of: tab) {
            tab.load(next)
            tab.toggleDarkPage()
        }
        XCTAssertEqual(browser.privacy.site(for: page).darkPage, true, "A load on its way leaves the choice with the page on screen")
        XCTAssertNil(browser.privacy.site(for: next).darkPage)
    }

    private func privateDarkBrowser(_ fixture: BrowserFixture, blocking: Bool) async -> BrowserStore {
        fixture.defaults.set(true, forKey: BrowserTab.privateDarkPagesKey)
        fixture.defaults.set(blocking, forKey: PrivacyController.privateBlockingKey)
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let tab = browser.tabManager.newTab(isPrivate: true, select: false)
        tab.stylesheetConfiguration.protocolClasses = [FixtureSheet.self]
        // Only the synthetic HTTPS origin is supplied by URLProtocol instead of WebKit.
        // Exercise the real frame policy for every other address, with shields both on and off.
        tab.standIn.stylesheetPolicy = { address, frame, view in
            if URL(string: address)?.host == "assets.example" { return true }
            return try await DarkPages.allowsStylesheet(address, in: frame, of: view)
        }
        browser.tabManager.select(tab)
        return browser
    }

    func testDisablingShieldsStillRespectsDocumentStylePolicy() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await privateDarkBrowser(fixture, blocking: false)
        let local = try LocalPageFixture { _ in ("text/html", Data("""
            <meta http-equiv="Content-Security-Policy" content="style-src 'unsafe-inline'">
            <style>@import url("https://forbidden.example/card.css");</style>
            """.utf8)) }
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let view = tab.displayWebView()
        let page = try local.url()
        await completedNavigation(of: tab) { tab.load(page) }
        let denied = try await view.callAsyncJavaScript("""
            try {
              await webkit.messageHandlers.darkPages.postMessage('https://forbidden.example/card.css');
              return false;
            } catch { return true; }
            """, contentWorld: .defaultClient)
        XCTAssertEqual(denied as? Bool, true)
    }

    func testTogglesBoundFrameWorkAndStopTargetingInvalidFrames() async throws {
        final class FrameView: WKWebView {
            var targets = 0

            override func __evaluateJavaScript(_ script: String, inFrame frame: WKFrameInfo?, in world: WKContentWorld,
                                               completionHandler: (@MainActor @Sendable (Any?, Error?) -> Void)?) {
                guard frame != nil else { completionHandler?(nil, nil); return }
                targets += 1
                // One target disappeared without pagehide. A script failure in another is recoverable.
                completionHandler?(nil, WKError(targets == 1 ? .javaScriptInvalidFrameTarget : .javaScriptExceptionOccurred))
            }
        }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let bridge = DarkPages(configuration: configuration, network: .ephemeral)
        let view = FrameView(frame: .zero, configuration: configuration)
        // Exercise the registration path with distinct document IDs using one real child frame.
        _ = try await view.callAsyncJavaScript("""
            const child = document.body.appendChild(document.createElement('iframe'));
            const bridge = child.contentWindow.webkit.messageHandlers.darkPages;
            await Promise.all(Array.from({length: 65}, (_, i) => bridge.postMessage({id: String(i), active: true})));
            """, contentWorld: .defaultClient)
        bridge.apply(to: view, enabled: true)
        let first = view.targets
        XCTAssertEqual(first, 64)
        bridge.apply(to: view, enabled: true)
        XCTAssertEqual(view.targets - first, first - 1, "Only the invalid target should be gone on the next refresh")
    }

    func testRemovingAFrameReleasesItsStylesheetSlots() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await privateDarkBrowser(fixture, blocking: false)
        let name = "hold-" + UUID().uuidString
        let imports = (0..<4).map { "<style>@import url('https://assets.example/card.css?\(name)&slot=\($0)');</style>" }.joined()
        let local = try LocalPageFixture { path in
            let html = path == "/frame"
                ? "<meta http-equiv=\"Content-Security-Policy\" content=\"style-src 'unsafe-inline'\">" + imports
                : "<iframe src='/frame'></iframe>"
            return ("text/html", Data(html.utf8))
        }
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let view = tab.displayWebView()
        let window = try showing(view)
        defer { window.isHidden = true; window.rootViewController = nil }
        let started = expectation(forNotification: Notification.Name(name), object: nil)
        started.expectedFulfillmentCount = 4
        let page = try local.url()
        await completedNavigation(of: tab) { tab.load(page) }
        await fulfillment(of: [started], timeout: 15)
        let loaded = try await view.callAsyncJavaScript("""
            document.querySelector('iframe').remove();
            try { return !!(await webkit.messageHandlers.darkPages.postMessage('https://assets.example/card.css')); }
            catch { return false; }
            """, contentWorld: .defaultClient)
        XCTAssertEqual(loaded as? Bool, true, "A removed frame must not starve the parent")
    }

    func testTurningDarkPagesBackOnReleasesOccupiedSlots() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await privateDarkBrowser(fixture, blocking: false)
        let local = try LocalPageFixture { _ in ("text/html", Data("<body>Article</body>".utf8)) }
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let view = tab.displayWebView()
        let page = try local.url()
        await completedNavigation(of: tab) { tab.load(page) }
        let name = "hold-" + UUID().uuidString
        let started = expectation(forNotification: Notification.Name(name), object: nil)
        started.expectedFulfillmentCount = 4
        _ = try await view.callAsyncJavaScript("""
            const bridge = webkit.messageHandlers.darkPages;
            window.requests = Promise.allSettled(Array.from({length: 5}, () =>
              bridge.postMessage('https://assets.example/card.css?' + name)));
            """, arguments: ["name": name], contentWorld: .defaultClient)
        await fulfillment(of: [started], timeout: 15)
        tab.toggleDarkPage()
        let cancelled = try await underHostCeiling("Cancel four active reads and the queued fifth") {
            try await view.callAsyncJavaScript("""
                return (await window.requests).filter(result => result.status === 'rejected').length
                """, contentWorld: .defaultClient) as? Int ?? 0
        }
        XCTAssertEqual(cancelled, 5)
        tab.toggleDarkPage()
        let loaded = try await view.callAsyncJavaScript("""
            try { return !!(await webkit.messageHandlers.darkPages.postMessage('https://assets.example/card.css')); }
            catch { return false; }
            """, contentWorld: .defaultClient)
        XCTAssertEqual(loaded as? Bool, true, "Cancelled requests must release the occupied slots")
    }

    func testStylesheetBudgetChargesOnlyDeliveredBytesAcrossCancellation() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FixtureSheet.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let capacity = 32_768
        var remaining = capacity
        func read(_ count: Int, cancel: Bool = false) async throws -> String {
            let url = try XCTUnwrap(URL(string: "https://assets.example/card.css?\(count)"))
            return try await DarkPages.stylesheet(url, origin: "https://assets.example", session: session, limit: remaining) { charge in
                guard charge <= remaining else { return false }
                remaining -= charge
                if cancel && remaining == 0 { withUnsafeCurrentTask { $0?.cancel() } }
                return true
            }
        }
        let partial = Task { try await read(16_385, cancel: true) }
        _ = await partial.result
        XCTAssertTrue(partial.isCancelled, "The first byte of the second chunk must reach the reader")
        XCTAssertEqual(remaining, capacity - 16_385)
        let tiny = try await read(1)
        XCTAssertEqual(tiny.utf8.count, 1)
        XCTAssertEqual(remaining, capacity - 16_386)
        let rest = try await read(capacity - 16_386)
        XCTAssertEqual(rest.utf8.count, capacity - 16_386)
        XCTAssertEqual(remaining, 0)
    }

    func testNativeStylesheetBudgetBelongsToTheDocument() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await privateDarkBrowser(fixture, blocking: false)
        let local = try LocalPageFixture { _ in ("text/html", Data("<body>Article</body>".utf8)) }
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let view = tab.displayWebView()
        let first = try local.url("/article"), second = try local.url("/next")
        await completedNavigation(of: tab) { tab.load(first) }
        let load = """
            const bridge = webkit.messageHandlers.darkPages;
            let loaded = 0;
            for (let i = 0; i < count; ++i) {
              try {
                await bridge.postMessage('https://assets.example/card.css?' + i);
                loaded++;
              } catch { break; }
            }
            return loaded;
            """
        let limited = try await view.callAsyncJavaScript(load, arguments: ["count": 33], contentWorld: .defaultClient)
        XCTAssertEqual(limited as? Int, 32)
        await completedNavigation(of: tab) { tab.load(second) }
        let next = try await view.callAsyncJavaScript(load, arguments: ["count": 1], contentWorld: .defaultClient)
        XCTAssertEqual(next as? Int, 1)
    }

    func testCrossOriginStylesheetsStayOffPrivateNetworks() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await privateDarkBrowser(fixture, blocking: false)
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let view = tab.displayWebView()
        let local = try LocalPageFixture { _ in ("text/html", Data("<body>Article</body>".utf8)) }
        let page = try local.url()
        await completedNavigation(of: tab) { tab.load(page) }
        let loaded = try await view.callAsyncJavaScript("""
            // Model sheets WebKit already loaded without making requests to any of these hosts.
            const sheets = [];
            Object.defineProperty(document, 'styleSheets', {value: sheets});
            const loaded = [];
            for (const host of ['127.0.0.1', '10.0.0.1', '172.31.0.1', '192.168.1.1', '169.254.1.1',
                                '100.64.0.1', '[::1]', '[fc00::1]', '[fe80::1]', '[::ffff:127.0.0.1]', 'assets.example']) {
              const href = 'https://' + host + '/card.css';
              sheets.push({href, cssRules: []});
              try {
                await webkit.messageHandlers.darkPages.postMessage(href);
                loaded.push(host);
              } catch {}
            }
            return loaded;
            """, contentWorld: .defaultClient)
        XCTAssertEqual(loaded as? [String], ["assets.example"])
    }

    func testPrivateDarkPageThemesCrossOriginSheet() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await privateDarkBrowser(fixture, blocking: false)
        let local = try LocalPageFixture { _ in
            ("text/html", Data("""
                <meta http-equiv="Content-Security-Policy" content="style-src 'unsafe-inline'">
                <style>@import url("https://assets.example/card.css");</style>
                <div id=card>Card</div>
                """.utf8))
        }
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let view = tab.displayWebView()
        let window = try showing(view)
        defer { window.isHidden = true; window.rootViewController = nil }
        let page = try local.url()
        await completedNavigation(of: tab) { tab.load(page) }
        XCTAssertFalse(view.configuration.websiteDataStore.isPersistent)
        XCTAssertNil(tab.stylesheetConfiguration.httpCookieStorage)
        XCTAssertNil(tab.stylesheetConfiguration.urlCredentialStorage)
        XCTAssertNil(tab.stylesheetConfiguration.urlCache)
        let permissions = try await view.callAsyncJavaScript("""
            const read = async query => {
              try { return !!(await webkit.messageHandlers.darkPages.postMessage('https://assets.example/card.css?' + query)); }
              catch { return false; }
            };
            return await Promise.all(['denied', 'http://other.example', location.origin].map(read));
            """, contentWorld: .defaultClient)
        XCTAssertEqual(permissions as? [Bool], [false, false, true], "Only a matching CORS grant should return CSS")
        let legacy = try await view.callAsyncJavaScript("""
            return await webkit.messageHandlers.darkPages.postMessage('https://assets.example/card.css?legacy');
            """, contentWorld: .defaultClient)
        XCTAssertEqual(legacy as? String, ".café{}")
        let styled = expectation(description: "The cross-origin background is themed")
        view.callAsyncJavaScript("""
            const card = document.querySelector('#card');
            const color = () => getComputedStyle(card).backgroundColor;
            if (!globalThis.DarkReader?.isEnabled() || color() !== 'rgba(0, 0, 0, 0)') return color();
            return new Promise(resolve => {
              const observer = new MutationObserver(() => {
                if (color() === 'rgba(0, 0, 0, 0)') return;
                observer.disconnect();
                resolve(color());
              });
              observer.observe(document.head, {childList: true, subtree: true});
            });
            """, arguments: [:], in: nil, in: .defaultClient) { result in
                XCTAssertEqual(try? result.get() as? String, "rgb(24, 26, 27)")
                styled.fulfill()
            }
        await fulfillment(of: [styled], timeout: 15)
    }

    func testRemovingDarkPageOverrideRestoresTheOpenDocument() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        fixture.defaults.set("Off", forKey: BrowserTab.darkPagesKey)
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let local = try LocalPageFixture { _ in ("text/html", Data("""
            <body style="background:white">Light<iframe srcdoc="<body style='background:white'>Light"></iframe></body>
            """.utf8)) }
        let page = try local.url()
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        await completedNavigation(of: tab) { tab.load(page); _ = tab.displayWebView() }
        let view = try XCTUnwrap(tab.loadedWebView)
        let dark = expectation(description: "The page was darkened")
        let state = tab.$isDarkPage.first { $0 }.sink { _ in dark.fulfill() }
        defer { state.cancel() }
        browser.privacy.updateSite(for: page) { $0.darkPage = true }
        await fulfillment(of: [dark], timeout: 15)
        let backgrounds = """
            [document, frames[0].document].map(doc => doc.defaultView.getComputedStyle(doc.body).backgroundColor)
            """
        let themed = try await view.evaluateJavaScript(backgrounds)
        XCTAssertEqual(themed as? [String], ["rgb(24, 26, 27)", "rgb(24, 26, 27)"])
        browser.privacy.updateSite(for: page) { $0.darkPage = nil }
        let restored = try await view.evaluateJavaScript(backgrounds)
        XCTAssertEqual(restored as? [String], ["rgb(255, 255, 255)", "rgb(255, 255, 255)"])
        XCTAssertFalse(tab.isDarkPage)
        XCTAssertEqual(local.count("/"), 1)
    }

    func testDarkPageUpgradePreservesImplicitAndPrivateChoices() throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        fixture.defaults.set("1.0.0", forKey: "xenon.version")
        fixture.defaults.set(true, forKey: BrowserTab.privateDarkPagesKey)
        let browser = fixture.launch()
        defer { browser.tabManager.noteLeaving() }
        XCTAssertEqual(fixture.defaults.string(forKey: BrowserTab.darkPagesKey), "Match System")
        XCTAssertEqual(fixture.defaults.string(forKey: BrowserTab.privateDarkPagesKey), "On")
        let site = try XCTUnwrap(URL(string: "https://excluded.example/"))
        let tab = browser.tabManager.newTab(isPrivate: true)
        browser.privacy.updateSite(for: site) { $0.darkPage = false }
        XCTAssertEqual(tab.inheritedDarkPage(for: site), .off, "Upgrading must keep saved exclusions in private tabs")
        fixture.defaults.set("Off", forKey: BrowserTab.darkPagesKey)
        fixture.defaults.set(false, forKey: BrowserTab.privateDarkPagesKey)
        let reopened = fixture.launch()
        defer { reopened.tabManager.noteLeaving() }
        XCTAssertEqual(fixture.defaults.string(forKey: BrowserTab.darkPagesKey), "Off")
        XCTAssertNil(fixture.defaults.object(forKey: BrowserTab.privateDarkPagesKey))
    }

    func testDarkPageDefaultsAndZoomFollowTheCurrentSite() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let local = try LocalPageFixture { _ in ("text/html", Data("<body style='background:white'>Light</body>".utf8)) }
        let page = try local.url()
        let cases: [(String, String?, UIUserInterfaceStyle, Bool)] = [
            ("On", nil, .light, true), ("Off", nil, .dark, false),
            ("Match System", nil, .dark, true), ("Match System", nil, .light, false),
            ("Off", "On", .light, true), ("On", "Off", .dark, false),
            ("On", "Match System", .light, false), ("Off", "Match System", .dark, true)
        ]
        for (choice, privateChoice, style, expectedDark) in cases {
            fixture.defaults.set(choice, forKey: BrowserTab.darkPagesKey)
            fixture.defaults.set(privateChoice, forKey: BrowserTab.privateDarkPagesKey)
            let tab = browser.tabManager.newTab(isPrivate: privateChoice != nil)
            let view = tab.displayWebView()
            let window = try showing(view, style: style)
            defer { window.isHidden = true; window.rootViewController = nil }
            view.updateTraitsIfNeeded()
            XCTAssertEqual(view.traitCollection.userInterfaceStyle, style)
            browser.privacy.updateSite(for: page) { $0.darkPage = false; $0.zoom = 1.25 }
            await completedNavigation(of: tab) { tab.load(page) }
            tab.defaultZoom = 1
            XCTAssertEqual(tab.effectiveZoom, 1.25)
            tab.zoom = 1.5
            XCTAssertEqual(tab.effectiveZoom, 1.5)
            browser.privacy.forgetSite("127.0.0.1")
            tab.zoom = nil
            XCTAssertEqual(tab.effectiveZoom, 1)
            let applied = try await view.evaluateJavaScript(
                "getComputedStyle(document.body).backgroundColor !== 'rgb(255, 255, 255)'", contentWorld: .defaultClient)
            XCTAssertEqual(applied as? Bool, expectedDark, "Regular \(choice), private \(privateChoice ?? "unset"), style \(style)")
            browser.tabManager.close(tab)
        }
    }

}

/// A clock whose deadlines never arrive, so only the page's own reports move the tab on.
/// (`CoverClock` asserts the 3 s cover deadline, so it cannot stand in for other deadlines.)
private struct StoppedClock: Clock {
    var now: ContinuousClock.Instant { .now }
    var minimumResolution: Duration { .nanoseconds(1) }
    func sleep(until deadline: ContinuousClock.Instant, tolerance: Duration?) async throws {
        // The stream never yields; cancelling the waiting task ends it.
        let (never, source) = AsyncStream<Void>.makeStream()
        for await _ in never { break }
        withExtendedLifetime(source) {}
        try Task.checkCancellation()
    }
}
#endif
