#if !SWIFT_PACKAGE && os(iOS)
import AVFoundation
import Combine
import Foundation
import SwiftUI
import UIKit
import WebKit
import XCTest
import os
@testable import Xenon
import XenonCore

extension BrowserSessionTests {
    func testReturnSubmitsTheWholePastedSearch() {
        var text = ""
        var submissions: [String] = []
        let field = Binding(get: { text }, set: { text = $0 })
        let input = field.submittingAddress(selection: nil) { submissions.append(text) }
        input.wrappedValue = "first\nsecond"
        XCTAssertTrue(submissions.isEmpty)
        // Replacing the query with the same paste still isn't a Return.
        let all = TextSelection(range: text.startIndex..<text.endIndex)
        field.submittingAddress(selection: all) { submissions.append(text) }.wrappedValue = "first\nsecond"
        XCTAssertTrue(submissions.isEmpty)
        input.wrappedValue = text + "\n"
        XCTAssertEqual(submissions, ["first second"])
    }

    func testOneTrustSavesOnlyRequiredCookies() async throws {
        try await checkOneTrust(inPrivateFrame: false)
    }

    func testOneTrustInCrossOriginFrameOfPrivateTab() async throws {
        try await checkOneTrust(inPrivateFrame: true)
    }

    private func checkOneTrust(inPrivateFrame: Bool) async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        // With no saved choice, both the blocker and the answering script must default to answering.
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let banner = try LocalPageFixture { path in
            if path == "/saved" { return ("text/plain", Data()) }
            return ("text/html", Data("""
                <!doctype html><div id="onetrust-banner-sdk">
                <button id="onetrust-pc-btn-handler">Choices</button>
                <section hidden><input type="checkbox" checked disabled>Required
                <button class="save-preference-btn-handler">Save</button></section></div>
                <script>
                const banner = document.querySelector('#onetrust-banner-sdk');
                const panel = banner.querySelector('section');
                banner.querySelector('button').onclick = () => {
                  panel.hidden = false;
                  for (const name of ['Performance Cookies', 'Functional Cookies', 'Targeting Cookies']) {
                    panel.insertAdjacentHTML('beforeend', `<div class="category-item">
                      <span class="category-header">${name}</span>
                      <label><input class="category-switch-handler" type="checkbox" checked></label></div>`);
                  }
                };
                panel.querySelector('button').onclick = () => {
                  if (panel.hidden) return;
                  const choices = Array.from(panel.querySelectorAll('input'), input => input.checked);
                  banner.remove();
                  fetch('/saved', {method:'POST', body:JSON.stringify([...choices, banner.isConnected])});
                };
                </script>
                """.utf8))
        }
        let origin = try banner.url()
        let parent = try LocalPageFixture { path in
            if path != "/" { return ("text/html", Data("<p>Embedded article</p>".utf8)) }
            return ("text/html", Data("""
                <iframe src="/article"></iframe>
                <iframe src="\(origin.absoluteString)"></iframe>
                """.utf8))
        }
        defer { withExtendedLifetime(parent) {} }
        let page = try inPrivateFrame ? parent.url() : origin
        let saved = banner.nextResponse(for: "/saved")
        let tab = browser.tabManager.newTab(isPrivate: inPrivateFrame)
        let view = tab.displayWebView()
        let window = try showing(view)
        defer { window.isHidden = true; window.rootViewController = nil }
        let controller = view.configuration.userContentController
        if inPrivateFrame {
            // Install the probe after the tab has installed its scripts, before the next document starts.
            guard await completedNavigation(of: tab, action: { tab.load(page.appendingPathComponent("start")) }) else { return }
            controller.addUserScript(WKUserScript(source: """
                const repeat = window.setInterval.bind(window);
                window.scans = 0;
                window.setInterval = (...args) => { window.scans++; return repeat(...args); };
                """, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: PageTools.consentWorld))
        }
        guard await completedNavigation(of: tab, action: { tab.load(page) }) else { return }
        await fulfillment(of: [saved], timeout: 15)
        XCTAssertEqual(banner.submissions("/saved"), ["POST [true,false,false,false,false]"])
        if inPrivateFrame {
            let source = await PageTools.consentSource.value?.engine
            let script = try XCTUnwrap(controller.userScripts.first { $0.source == source })
            XCTAssertTrue(script.isForMainFrameOnly, "Ordinary frames receive the entire consent engine")
            let scans = try await view.callAsyncJavaScript("return [window.scans, frames[0].scans]",
                                                           contentWorld: PageTools.consentWorld)
            XCTAssertEqual(scans as? [Int], [1, 0], "The embedded article must not start a consent scan")
        }
    }

    func testOneTrustRejectsOptionalCookiesWithoutASettingsButton() async throws {
        try await checkOneTrustBanner(canReject: true, reports: #"[[true,false,false,false,false],"closed"]"#)
    }

    func testOneTrustLeavesAnUnconfirmedChoiceOpenWithoutAVisibleRejection() async throws {
        try await checkOneTrustBanner(canReject: false, reports: #"["open"]"#)
    }

    // Tylenol's OneTrust banner has no settings button. The preference center is already in the DOM.
    private func checkOneTrustBanner(canReject: Bool, reports: String) async throws {
        try await checkAnswer(to: """
            <div id="onetrust-consent-sdk">
              <div id="onetrust-banner-sdk">
                <button id="onetrust-reject-all-handler" \(canReject ? "" : "hidden")>Reject</button>
                <button id="onetrust-accept-btn-handler">Accept</button>
              </div>
              <div id="onetrust-pc-sdk" class="otPcCenter" hidden>
                <input type="checkbox" checked disabled>
                <button class="save-preference-btn-handler">Confirm My Choices</button>
              </div>
            </div>
            <script>
            const banner = document.querySelector('#onetrust-banner-sdk'), saves = [];
            const panel = document.querySelector('#onetrust-pc-sdk');
            for (const id of ['C2', 'C4', 'C3', 'C5']) {
              panel.insertAdjacentHTML('beforeend', `<input type="checkbox" class="category-switch-handler" id="ot-group-id-${id}">`);
            }
            if (banner.firstElementChild.hidden) panel.lastElementChild.indeterminate = true;
            for (const button of document.querySelectorAll('button')) button.onclick = () => {
              for (const input of panel.querySelectorAll('.category-switch-handler')) {
                if (button.id) input.checked = button.id === 'onetrust-accept-btn-handler';
              }
              saves.push(Array.from(panel.querySelectorAll('input'), input => input.checked));
              banner.remove();
            };
            const report = () => JSON.stringify([...saves, banner.isConnected ? 'open' : 'closed']);
            </script>
            """, reports: reports)
    }

    func testOneTrustAnswersOnceWhenTheBannerAppearsAfterInitialRetries() async throws {
        let actions = try await delayedOneTrust(reveal: true)
        XCTAssertEqual(actions, ["open", "save required only"])
    }

    func testHiddenOneTrustBannerStopsScanning() async throws {
        let actions = try await delayedOneTrust(reveal: false)
        XCTAssertEqual(actions, [])
    }

    private func delayedOneTrust(reveal: Bool) async throws -> [String] {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let local = try LocalPageFixture { path in
            if path == "/" { return ("text/html", Data("<title>Start</title>".utf8)) }
            return ("text/html", Data("""
                <!doctype html><div class="js-consent-banner" hidden>
                  <button class="js-cookie-settings">Choices</button>
                  <section hidden><div class="s-modal--body">
                    <input type="checkbox" checked disabled>Required
                    <div class="grid ai-center"><span class="grid--cell">Performance Cookies</span>
                      <input type="checkbox" checked></div>
                    <button class="js-consent-save">Save</button>
                  </div></section>
                </div><output></output>
                <script>
                const panel = document.querySelector('section');
                const record = action => document.querySelector('output').append(action + ',');
                document.querySelector('.js-cookie-settings').onclick = () => {
                  record(panel.parentElement.hidden ? 'opened while hidden' : 'open');
                  panel.id = 'onetrust-banner-sdk';
                  panel.hidden = false;
                };
                // Leave the banner in place so an unwanted second attempt is observable.
                document.querySelector('.js-consent-save').onclick = () => {
                  const [required, optional] = panel.querySelectorAll('input');
                  record(required.checked && !optional.checked ? 'save required only' : 'wrong choices');
                };
                </script>
                """.utf8))
        }
        defer { withExtendedLifetime(local) {} }
        let url = try local.url()
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let view = tab.displayWebView()
        _ = tab.standIn
        let window = try showing(view)
        defer { window.isHidden = true; window.rootViewController = nil }
        // The tab replaces every user script when it first installs its own, so add the clock only after it has.
        guard await completedNavigation(of: tab, action: { tab.load(url) }) else {
            throw XCTestError(.failureWhileWaiting)
        }
        // Install the clock before the next document's consent script, in its isolated world only.
        let world = WKContentWorld.world(name: "XenonConsent")
        view.configuration.userContentController.addUserScript(WKUserScript(source: """
            const timers = new Map();
            let now = 0, next = 0;
            window.setTimeout = (run, delay = 0, repeat = false) => {
              timers.set(++next, {run, at: now + Number(delay), repeat, delay: Number(delay)});
              return next;
            };
            window.setInterval = (run, delay) => setTimeout(run, delay, true);
            window.clearTimeout = window.clearInterval = id => timers.delete(id);
            """, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: world))
        await completedNavigation(of: tab) { tab.load(url.appendingPathComponent("banner")) }
        let result = try await view.callAsyncJavaScript("""
            if (!timers.size) throw Error('Consent scan did not start');
            const banner = document.querySelector('.js-consent-banner');
            if (reveal) setTimeout(() => banner.hidden = false, 3000);
            // A task boundary drains promises and mutation callbacks before advancing again.
            const channel = new MessageChannel();
            for (let step = 0; timers.size && step < 100; step++) {
              const [id, timer] = [...timers].sort((a, b) => a[1].at - b[1].at)[0];
              now = timer.at;
              if (!reveal && now > 5000) throw Error('Hidden banner extended the scan');
              if (timer.repeat) timer.at += timer.delay;
              else timers.delete(id);
              timer.run();
              await new Promise(done => { channel.port1.onmessage = done; channel.port2.postMessage(null); });
            }
            banner.toggleAttribute('hidden');
            await Promise.resolve();
            if (timers.size) throw Error('Consent scan still active');
            return document.querySelector('output').textContent.split(',').filter(Boolean);
            """, arguments: ["reveal": reveal], contentWorld: world)
        XCTAssertEqual(tab.standIn.tallies[.bannersAnswered], reveal ? 1 : nil)
        return try XCTUnwrap(result as? [String])
    }

    func testChefCookieDeclinesProfiling() async throws {
        try await checkChefCookie(control: #"<input type="checkbox" checked>"#, saved: "[[true,false]]", inFrame: true)
    }

    func testChefCookieKeepsProfilingOff() async throws {
        try await checkChefCookie(control: #"<input type="checkbox">"#, saved: "[[true,false]]")
    }

    func testChefCookieLeavesUnknownChoiceUnanswered() async throws {
        try await checkChefCookie(control: "", saved: "[]")
    }

    func testChefCookieDoesNotSaveWhenRefusalFails() async throws {
        try await checkChefCookie(control: #"<input type="checkbox" checked onclick="return false">"#, saved: "[]")
    }

    private func checkChefCookie(control: String, saved: String, inFrame: Bool = false) async throws {
        try await checkAnswer(to: """
            <div class="chefcookie" id="cc-banner">
              <button class="chefcookie__button--settings">Settings</button>
              <section hidden>
                <div class="chefcookie__group"><span class="chefcookie__group-title">Required</span>
                  <input type="checkbox" checked disabled></div>
                <div class="chefcookie__group">
                  <span class="chefcookie__group-title">Cookie di profilazione - facoltativi</span>
                  <label>\(control)<span class="chefcookie__group-checkbox-icon">Profiling</span></label></div>
                <button class="chefcookie__button--accept">Save</button>
              </section>
            </div>
            <script>
            const panel = document.querySelector('section'), saves = [];
            document.querySelector('button').onclick = () => { panel.hidden = false; };
            panel.querySelector('button').onclick = () => {
              saves.push(Array.from(panel.querySelectorAll('input'), input => input.checked));
            };
            const report = () => panel.hidden ? 'unopened' : JSON.stringify(saves);
            </script>
            """, reports: saved, inFrame: inFrame)
    }

    func testBannerWithOnlyACurrentRuleSavesOnlyRequiredCookies() async throws {
        try await checkComplianz(reports: "[[true,false,false,false]]")
    }

    func testBannerWithACategoryItsRuleDoesNotKnowIsLeftOpen() async throws {
        try await checkComplianz(extra: #"<label><input type="checkbox" checked>Not strictly necessary</label>"#, reports: "[]")
    }

    /// Complianz has a rule in the extension's current list only. Its required category is checked and enabled.
    private func checkComplianz(extra: String = "", reports: String) async throws {
        try await checkAnswer(to: """
            <div id="cmplz-cookiebanner-container"><div class="cmplz-cookiebanner">
              <button class="cmplz-accept">Accept</button>
              <button class="cmplz-view-preferences">View preferences</button>
              <section hidden>
                <span class="cmplz-always-active"><input type="checkbox" id="cmplz-functional-optin" checked></span>
                <input type="checkbox" id="cmplz-statistics-optin" checked>
                <input type="checkbox" id="cmplz-preferences-optin">
                <input type="checkbox" id="cmplz-marketing-optin" checked>\(extra)
                <button class="cmplz-save-preferences">Save</button>
              </section>
            </div></div>
            <script>
            const panel = document.querySelector('section'), saves = [];
            document.querySelector('.cmplz-accept').onclick = () => saves.push('accepted');
            document.querySelector('.cmplz-view-preferences').onclick = () => { panel.hidden = false; };
            panel.querySelector('button').onclick = () => {
              if (!panel.hidden) saves.push(Array.from(panel.querySelectorAll('input'), input => input.checked));
            };
            const report = () => JSON.stringify(saves);
            </script>
            """, reports: reports)
    }

    func testTrustArcPanelSavesOnlyRequiredCookiesAndUncoversTheForm() async throws {
        try await checkTrustArc(refusable: true, reports: #"[["Submit",false,false],"form reachable"]"#)
    }

    func testTrustArcPanelStaysOpenWhenARefusalFails() async throws {
        try await checkTrustArc(refusable: false, reports: #"["form covered"]"#)
    }

    /// TrustArc's panel as bambulab.com shows it: a shadow root in the page itself, with every category already on.
    private func checkTrustArc(refusable: Bool, reports: String) async throws {
        try await checkAnswer(to: """
            <input id="email" type="email">
            <div id="truste-consent-track">
              <div id="truste-consent-content">
                <button id="truste-show-consent">Cookie Settings</button><button id="truste-consent-button">OK</button>
              </div>
            </div>
            <script>
            const banner = document.querySelector('#truste-consent-track'), saves = [];
            const category = name => `<div role="radiogroup" class="bucket-switch-wrapper stv-radio-buttons-wrapper">
              <label role="option" aria-selected="false" class="trustarc-optout-btn choicebutton">NO ${name}</label>
              <label role="option" aria-selected="true" class="trustarc-optin-btn choicebutton">YES ${name}</label></div>`;
            document.querySelector('#truste-consent-button').onclick = () => saves.push(['OK']);
            document.querySelector('#truste-show-consent').onclick = () => {
              const overlay = document.createElement('div');
              overlay.className = 'truste_box_overlay';
              overlay.style = 'position:fixed;inset:0;background:white';
              overlay.innerHTML = '<div class="truste_popframe trustarc_newcm_container"></div>';
              document.body.append(overlay);
              const root = overlay.firstChild.attachShadow({mode: 'open'});
              root.innerHTML = category('Analytical') + category('Advertising') + `
                <button class="btn trustarc-primary-btn submit">Submit</button>
                <button class="btn trustarc-acceptall-btn submit">Accept All</button>`;
              const refusable = [true, \(refusable)];
              root.querySelectorAll('[role=radiogroup]').forEach((group, index) => {
                const choices = [...group.children];
                for (const choice of choices) choice.onclick = () => {
                  // The real panel redraws after the click has returned.
                  if (refusable[index]) setTimeout(() => choices.forEach(
                    other => other.setAttribute('aria-selected', other === choice)));
                };
              });
              for (const button of root.querySelectorAll('button')) button.onclick = () => {
                saves.push([button.textContent, ...Array.from(root.querySelectorAll('.trustarc-optin-btn'),
                                                              choice => choice.ariaSelected === 'true')]);
                overlay.remove();
                banner.remove();
              };
            };
            const report = () => {
              const field = document.querySelector('#email'), box = field.getBoundingClientRect();
              const front = document.elementFromPoint(box.x + box.width / 2, box.y + box.height / 2);
              return JSON.stringify([...saves, front === field ? 'form reachable' : 'form covered']);
            };
            </script>
            """, reports: reports)
    }

    func testDataGrailBannerSavesOnlyRequiredCookies() async throws {
        try await checkDataGrail(layer: #"<button class="dg-button accept_all">Accept All</button>"#
            + #"<button class="dg-button reject_all">Reject All</button>"#, reports: #"["reject_all"]"#, inFrame: true)
    }

    func testDataGrailOptOutNoticeClosesWithTheSavedChoice() async throws {
        try await checkDataGrail(layer: Self.dataGrailNotice, saved: "dg-category-essential:1|dg-category-marketing:0",
                                 reports: #"["closed"]"#)
    }

    func testDataGrailOptOutNoticeStaysOpenWithoutASavedChoice() async throws {
        try await checkDataGrail(layer: Self.dataGrailNotice, reports: "[]")
    }

    private static let dataGrailNotice = """
        <button class="dg-header-close" aria-label="Close"></button>
        <div class="dg-browser-signal-notice">Your browser's opt-out signal is being honored.</div>
        """

    /// DataGrail's banner as traeger.com shows it. Closing it before a choice is stored would turn every category on.
    private func checkDataGrail(layer: String, saved: String? = nil, reports: String, inFrame: Bool = false) async throws {
        let cookie = saved.map { "document.cookie = 'datagrail_consent_preferences=\($0); path=/';" } ?? ""
        try await checkAnswer(to: """
            <aside class="dg-consent-banner dg-bottom"></aside>
            <script>
            \(cookie)
            const banner = document.querySelector('aside'), actions = [];
            const root = banner.attachShadow({mode: 'open'});
            root.innerHTML = `<div class="dg-app" role="dialog">\(layer)</div>`;
            for (const button of root.querySelectorAll('button')) button.onclick = () => {
              const saved = document.cookie.includes('datagrail_consent_preferences=');
              actions.push(button.matches('.dg-button') ? button.classList[1] : saved ? 'closed' : 'closed, all on');
              banner.style.display = 'none';
            };
            const report = () => JSON.stringify(actions);
            </script>
            """, reports: reports, inFrame: inFrame)
    }

    /// Loads a banner page and compares what its `report()` returns once the engine has finished with it.
    private func checkAnswer(to body: String, reports: String, inFrame: Bool = false,
                             file: StaticString = #filePath, line: UInt = #line) async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        fixture.defaults.set(true, forKey: BrowserTab.cookiePopupsKey)
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let banner = try LocalPageFixture { path in
            if path == "/" { return ("text/html", Data("<title>Start</title>".utf8)) }
            if path == "/embed" { return ("text/html", Data("<iframe src='/banner'></iframe>".utf8)) }
            if path == "/finished" { return ("text/plain", Data()) }
            return ("text/html", Data("""
                <!doctype html><meta charset="utf-8">\(body)
                <script>
                document.addEventListener('finished', () => fetch('/finished', {method:'POST', body:report()}));
                </script>
                """.utf8))
        }
        let page = try banner.url()
        let finished = banner.nextResponse(for: "/finished")
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let view = tab.displayWebView()
        let window = try showing(view)
        defer { window.isHidden = true; window.rootViewController = nil }
        // The tab replaces every user script when it first installs its own, so add the hook only after it has.
        guard await completedNavigation(of: tab, action: { tab.load(page) }) else { return }
        // The pinned engine calls window.focus after both success and failure, even on an unfocused view.
        // On a banner no rule knows it only stops scanning, with its one five-second timer.
        view.configuration.userContentController.addUserScript(WKUserScript(source: """
            const focusWindow = window.focus.bind(window), later = window.setTimeout.bind(window);
            const finish = () => document.dispatchEvent(new Event('finished'));
            window.focus = () => { focusWindow(); finish(); };
            window.setTimeout = (run, delay) => later(delay === 5000 ? () => { run(); finish(); } : run, delay);
            """, injectionTime: .atDocumentStart, forMainFrameOnly: !inFrame, in: PageTools.consentWorld))
        let next = page.appendingPathComponent(inFrame ? "embed" : "banner")
        guard await completedNavigation(of: tab, action: { tab.load(next) }) else { return }
        await fulfillment(of: [finished], timeout: 15)
        XCTAssertEqual(banner.submissions("/finished"), ["POST \(reports)"], file: file, line: line)
    }

    func testDisablingCookieAnswersRemovesTheScriptOnNextNavigation() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        fixture.defaults.set(true, forKey: BrowserTab.cookiePopupsKey)
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let local = try LocalPageFixture { _ in ("text/html", Data("<title>Privacy</title>".utf8)) }
        let page = try local.url()
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let view = tab.displayWebView()
        let controller = view.configuration.userContentController
        await completedNavigation(of: tab) { tab.load(page) }
        let source = await PageTools.consentSource.value?.engine
        let consent = try XCTUnwrap(source)
        XCTAssertTrue(controller.userScripts.contains { $0.source == consent })
        fixture.defaults.set(false, forKey: BrowserTab.cookiePopupsKey)
        await completedNavigation(of: tab) { tab.load(page.appendingPathComponent("next")) }
        XCTAssertFalse(controller.userScripts.contains { $0.source == consent })
        withExtendedLifetime(local) {}
    }

    func testConnectionPanelReadsAndClearsTheTabsOwnSiteDataAndClosesOnNavigation() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        defer { browser.tabManager.noteLeaving() }
        await browser.privacy.prepareContentRules()
        let local = try LocalPageFixture { _ in ("text/html", Data("<title>Site</title>".utf8)) }
        let page = try local.url()
        let regular = try XCTUnwrap(browser.tabManager.selectedTab), incognito = browser.tabManager.newTab(isPrivate: true)
        var windows: [UIWindow] = []
        defer { windows.forEach { $0.isHidden = true; $0.rootViewController = nil } }
        for tab in [regular, incognito] {
            windows.append(try showing(tab.displayWebView()))
            await completedNavigation(of: tab) { tab.load(page) }
        }
        // A committed page can still write cookies in its load handler. Connection gets
        // one automatic read, so it must not publish the incomplete list as final.
        regular.isLoading = true
        let premature = await regular.siteDataRecords()
        XCTAssertNil(premature, "Wait for the page to finish before reading its stored data")
        let cookie = try XCTUnwrap(HTTPCookie(properties: [.domain: "127.0.0.1", .path: "/", .name: "visit", .value: "1"]))
        await regular.loadedWebView?.configuration.websiteDataStore.httpCookieStore.setCookie(cookie)
        regular.isLoading = false

        // Loading the page leaves data in each tab's store; only the regular one holds the cookie.
        let cookies = { (records: [WKWebsiteDataRecord]?) in
            (records ?? []).filter { $0.dataTypes.contains(WKWebsiteDataTypeCookies) }.map(\.displayName)
        }
        let found = await regular.siteDataRecords()
        let stored = try XCTUnwrap(found)
        XCTAssertEqual(cookies(stored), ["127.0.0.1"])
        let privateRecords = await incognito.siteDataRecords()
        XCTAssertEqual(cookies(privateRecords), [], "A private tab reads only its own store")
        await regular.removeSiteData(stored)
        let cleared = await regular.siteDataRecords()
        XCTAssertEqual(cleared?.count, 0, "Removing the site's records clears every kind of its data")

        regular.showsConnection = true
        await completedNavigation(of: regular) { regular.load(page.appendingPathComponent("next")) }
        XCTAssertFalse(regular.showsConnection, "The panel never describes a page the tab has left")
        withExtendedLifetime(local) {}
    }

    /// The address, and the lock beside it, as the controls show them.
    private struct ShownAddress: Equatable {
        let host: String?
        let connection: BrowserTab.Connection

        @MainActor init(_ tab: BrowserTab) { (host, connection) = (tab.displayHost, tab.connection) }
        init(_ host: String?, _ connection: BrowserTab.Connection) { (self.host, self.connection) = (host, connection) }
    }

    /// An HTTPS address on another host than the test's pages. Its server accepts the connection and never answers.
    private func unansweredBank() throws -> (server: LocalPageFixture, url: URL) {
        let server = try LocalPageFixture(silent: true) { _ in nil }
        let port = try XCTUnwrap(try server.url().port)
        return (server, try XCTUnwrap(URL(string: "https://localhost:\(port)/signin")))
    }

    /// Waits until WebKit names `destination` as the tab's address, which it does while the last page still shows.
    @MainActor private func waiting(_ tab: BrowserTab, for destination: URL, action: @MainActor () async throws -> Void) async rethrows {
        let named = expectation(description: "WebKit named the address that never answers")
        let observer = tab.$url.first { $0 == destination }.sink { _ in named.fulfill() }
        defer { observer.cancel() }
        try await action()
        await fulfillment(of: [named], timeout: 15)
    }

    func testAPageKeepsItsOwnAddressAndLockWhileItOpensASiteThatNeverAnswers() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let local = try LocalPageFixture { _ in ("text/html", Data("<title>Page</title>".utf8)) }
        let bank = try unansweredBank()
        defer { withExtendedLifetime(bank.server) {} }
        let tab = try XCTUnwrap(browser.tabManager.selectedTab), page = try local.url()
        await completedNavigation(of: tab) { tab.load(page); _ = tab.displayWebView() }
        let view = try XCTUnwrap(tab.loadedWebView)
        XCTAssertEqual(ShownAddress(tab), ShownAddress("127.0.0.1", .http))
        try await assertPageTools(tab, for: page)
        let original = tab.currentNavigation

        try await waiting(tab, for: bank.url) {
            _ = try await view.evaluateJavaScript("location.href = '\(bank.url.absoluteString)'; 0")
        }
        XCTAssertEqual(ShownAddress(tab), ShownAddress("127.0.0.1", .http), "The page on screen is not the bank's")
        XCTAssertEqual(tab.editableAddress, page.absoluteString)
        try await rendered("The link began loading") { view.isLoading && tab.currentNavigation !== original }
        XCTAssertFalse(tab.canCaptureScreenshot)
        XCTAssertNil(tab.continuationURL)

        let restored = expectation(description: "Stopping put the page's address back")
        let observer = tab.$url.first { $0 == page }.sink { _ in restored.fulfill() }
        defer { observer.cancel() }
        tab.reloadOrStop()
        await fulfillment(of: [restored], timeout: 15)
        XCTAssertEqual(ShownAddress(tab), ShownAddress("127.0.0.1", .http))
        try await assertPageTools(tab, for: page)
        withExtendedLifetime(local) {}
    }

    func testNoContentLeavesTheDisplayedPageUsable() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let local = try LocalPageFixture(noContent: "/empty") { _ in ("text/html", Data("<p>Article</p>".utf8)) }
        let tab = try XCTUnwrap(browser.tabManager.selectedTab), view = tab.displayWebView()
        let page = try local.url()
        guard await completedNavigation(of: tab, action: { tab.load(page) }) else { return }
        let sent = local.nextResponse(for: "/empty")
        _ = try await view.evaluateJavaScript("location.href = '/empty'; 0")
        await fulfillment(of: [sent], timeout: 15)
        try await rendered("WebKit returned to the article after a 204") { !view.isLoading && tab.url == page }
        XCTAssertEqual(browser.profile.history.map(\.url), [page])
        try await assertPageTools(tab, for: page)
        withExtendedLifetime(local) {}
    }

    func testANewTabOnADownloadOrAnEmptyReplyShowsNoFailure() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let local = try LocalPageFixture(noContent: "/empty") { path in
            path == "/empty" ? ("text/html", Data()) : ("application/zip", Data("archive".utf8))
        }
        let downloads = DownloadStore(directory: fixture.directory.appending(path: "Downloads"))
        defer { downloads.transfers.forEach(downloads.cancel) }
        for path in ["/archive.zip", "/empty"] {
            let address = try local.url(path)
            let tab = browser.tabManager.newTab(url: address)
            tab.downloads = downloads
            let host = tab.standIn, view = tab.displayWebView()
            try await rendered("The load of \(path) ended") {
                local.count(path) > 0 && tab.snapshots.hasDrawn && tab.currentNavigation == nil && !view.isLoading
            }
            XCTAssertNil(tab.pageError, path)
            XCTAssertEqual(host.failures, [], path)
            XCTAssertEqual(tab.editableAddress, address.absoluteString)
            XCTAssertEqual(local.count(path), 1, path)
        }
        try await rendered("The file reached Downloads") { downloads.completed != nil }
        XCTAssertEqual(downloads.completed?.lastPathComponent, "archive.zip")
        XCTAssertEqual(local.count("/archive.zip"), 1)
    }

    func testStoppingAFirstLoadLeavesAnEmptyTabThatReloadsItsAddress() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let silent = try LocalPageFixture(silent: true) { _ in nil }
        let address = try silent.url("/slow")
        let tab = browser.tabManager.newTab(url: address)
        let host = tab.standIn, view = tab.displayWebView()
        defer { view.stopLoading() }
        try await rendered("The request reached the server") { silent.trace().contains("opened") && tab.startedNavigation }

        XCTAssertTrue(tab.stop())
        XCTAssertNil(tab.pageError)
        XCTAssertEqual(host.failures, [])
        try await rendered("The tab stopped loading") { !tab.isLoading && !view.isLoading }
        XCTAssertFalse(tab.stop(), "Nothing is left to stop")
        XCTAssertNil(tab.pageError)
        XCTAssertEqual(tab.editableAddress, address.absoluteString)
        XCTAssertEqual(tab.title, "127.0.0.1", "The empty tab must be identifiable in Tabs")

        let stopped = silent.mark("stopped")
        tab.reload()
        try await rendered("Reload asked for the address again") { silent.trace(from: stopped).contains("opened") && tab.isLoading }
        XCTAssertEqual(tab.url, address)
    }

    /// A file's address must not be asked for again, and saved twice, because the tab was put away or its settings changed.
    func testATabLeftEmptyAsksAgainOnlyWhenReloaded() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let tab = browser.tabManager.newTab(url: URL(string: "https://files.example/archive"))
        let host = tab.standIn, view = tab.displayWebView()
        tab.webView(view, didFailProvisionalNavigation: nil, withError: NSError(domain: "WebKitErrorDomain", code: 102))
        XCTAssertFalse(tab.holdsLoad)

        tab.webViewWebContentProcessDidTerminate(view)
        XCTAssertFalse(tab.holdsLoad)
        tab.applySettingsReload(.privacy)
        XCTAssertFalse(tab.holdsLoad)
        tab.evictPage()
        _ = tab.displayWebView()
        XCTAssertFalse(tab.holdsLoad)
        XCTAssertNil(tab.pageError)
        XCTAssertEqual(host.failures, [])

        tab.reload()
        XCTAssertTrue(tab.holdsLoad)
    }

    /// `pages` by path, each with a picture that holds up its finish until `pictures` is signalled.
    private func pagesStillLoading(_ pages: [String: String] = [:]) async throws
        -> (browser: BrowserStore, tab: BrowserTab, local: LocalPageFixture, pictures: DispatchSemaphore) {
        let fixture = try BrowserFixture()
        addTeardownBlock { @MainActor in fixture.remove() }
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let pictures = DispatchSemaphore(value: 0)
        // Its own server, because one that waits answers nothing else.
        let held = try LocalPageFixture { _ in
            XCTAssertEqual(pictures.wait(timeout: .now() + 30), .success, "The test never let its picture go")
            pictures.signal()
            return nil
        }
        let picture = try held.url("/picture").absoluteString
        let local = try LocalPageFixture { path in
            let slow = pages[path] ?? (path.hasPrefix("/slow") ? "<title>Slow</title><p>Readable</p>" : nil)
            return ("text/html", Data((slow.map { $0 + "<img src='\(picture)'>" } ?? "<p>Read</p>").utf8))
        }
        let tab = try XCTUnwrap(browser.tabManager.selectedTab), view = tab.displayWebView()
        let window = try showing(view)
        addTeardownBlock { @MainActor in
            tab.loadedWebView?.stopLoading()
            window.isHidden = true
            pictures.signal()
            withExtendedLifetime((held, local)) {}
        }
        return (browser, tab, local, pictures)
    }

    private func visits(_ browser: BrowserStore) -> [String] {
        browser.profile.history.map { "\($0.url.path) \($0.title) \($0.visitCount)" }
    }

    func testAPageLeftBeforeItFinishesIsRecorded() async throws {
        let (browser, tab, local, _) = try await pagesStillLoading()
        tab.load(try local.url("/slow"))
        try await rendered("The page that is still loading in history") { self.visits(browser) == ["/slow Slow 1"] }
        XCTAssertFalse(tab.finished)
        // The link goes through a redirect, which never appears.
        let redirector = try LocalPageFixture(redirects: ["/hop": local.url("/next")]) { _ in ("text/html", Data()) }
        let view = try XCTUnwrap(tab.loadedWebView), hop = try redirector.url("/hop")
        await completedNavigation(of: tab) { view.evaluateJavaScript("location.href = '\(hop)'") }
        withExtendedLifetime(redirector) {}
        XCTAssertEqual(visits(browser), ["/next 127.0.0.1 1", "/slow Slow 1"])

        // An address the person enters leaves the unfinished page the same way.
        tab.load(try local.url("/slow-too"))
        try await rendered("The second unfinished page in history") { self.visits(browser).first == "/slow-too Slow 1" }
        let last = try local.url("/last")
        await completedNavigation(of: tab) { tab.load(last) }
        XCTAssertEqual(visits(browser), ["/last 127.0.0.1 1", "/slow-too Slow 1", "/next 127.0.0.1 1", "/slow Slow 1"])
    }

    func testAPageStoppedAndReloadedBeforeItFinishesIsOneVisit() async throws {
        let (browser, tab, local, _) = try await pagesStillLoading()
        tab.load(try local.url("/slow"))
        try await rendered("The page is on screen") { tab.snapshots.hasDrawn && tab.title == "Slow" }
        tab.reloadOrStop()
        try await rendered("The page stopped") { !tab.isLoading }
        XCTAssertNil(tab.pageError)
        XCTAssertEqual(visits(browser), ["/slow Slow 1"])

        tab.reload()
        try await rendered("The page appeared again") { local.count("/slow") == 2 && tab.committed && tab.title == "Slow" }
        XCTAssertEqual(visits(browser), ["/slow Slow 1"])
        // Its page gives up its web view and comes back.
        tab.evictPage()
        _ = tab.displayWebView()
        browser.returnToForeground()
        try await rendered("The reclaimed page appeared") { local.count("/slow") == 3 && tab.committed }
        XCTAssertEqual(visits(browser), ["/slow Slow 1"])
    }

    func testReloadCommandStartsALoadingPageAgain() async throws {
        let (browser, tab, local, _) = try await pagesStillLoading()
        tab.load(try local.url("/slow"))
        try await rendered("The page is on screen") { tab.committed && tab.isLoading && tab.title == "Slow" }
        let first = tab.currentNavigation
        browser.tabManager.perform(.reload, in: tab)
        try await rendered("Command-R asked for the page again or stopped it") { local.count("/slow") == 2 || !tab.isLoading }
        XCTAssertEqual(local.count("/slow"), 2, "Command-R stopped the page")
        XCTAssertTrue(tab.isLoading)
        XCTAssertFalse(tab.currentNavigation === first)
        XCTAssertNil(tab.pageError)
    }

    func testReloadCommandRestartsThePageOnItsWay() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let local = try LocalPageFixture { _ in ("text/html", Data("<title>Page</title>".utf8)) }
        let silent = try LocalPageFixture(silent: true) { _ in nil }
        let tab = try XCTUnwrap(browser.tabManager.selectedTab), page = try local.url(), next = try silent.url("/next")
        await completedNavigation(of: tab) { tab.load(page); _ = tab.displayWebView() }
        try await waiting(tab, for: next) { tab.load(next) }
        let pending = try XCTUnwrap(tab.currentNavigation)
        browser.tabManager.perform(.reload, in: tab)
        XCTAssertFalse(tab.currentNavigation === pending, "The page on its way must start again")
        XCTAssertEqual(tab.url, next)
        try await rendered("The restarted load is running") { tab.isLoading }
        XCTAssertEqual(local.count("/"), 1, "Command-R reloaded the page being left")
        withExtendedLifetime((local, silent)) {}
    }

    func testReloadCommandStartsAPendingBackAgain() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let answers = DispatchSemaphore(value: 0)
        answers.signal()
        let slow = try LocalPageFixture { _ in
            _ = answers.wait(timeout: .now() + 30)
            return ("text/html", Data("<title>First</title>".utf8))
        }
        let local = try LocalPageFixture { _ in ("text/html", Data("<title>Later</title>".utf8)) }
        let tab = try XCTUnwrap(browser.tabManager.selectedTab), view = tab.displayWebView()
        let first = try slow.url("/first")
        // WebKit keeps the last two pages in memory and returns to them without a request.
        for page in try [first, local.url("/2"), local.url("/3"), local.url("/4")] {
            guard await completedNavigation(of: tab, action: { tab.load(page) }) else { return }
        }
        tab.go(to: try XCTUnwrap(view.backForwardList.backList.first))
        try await rendered("Back is waiting for its page") { slow.count("/first") == 2 && !tab.committed }
        let pending = tab.currentNavigation
        browser.tabManager.perform(.reload, in: tab)
        try await rendered("Command-R asked for the page again") {
            tab.currentNavigation != nil && tab.currentNavigation !== pending
        }
        XCTAssertEqual(tab.url, first)
        await completedNavigation(of: tab) { (0..<2).forEach { _ in answers.signal() } }
        XCTAssertEqual(tab.displayedPage, first)
        XCTAssertEqual(local.count("/4"), 1, "Command-R reloaded the page being left")
        XCTAssertEqual(view.backForwardList.forwardList.count, 3)
        XCTAssertNil(view.backForwardList.backItem)
    }

    func testReloadCommandNeverSendsALoadingFormWithoutConsent() async throws {
        let form = "<title>Form</title><form method='post' action='/sent'></form>"
        let (browser, tab, local, _) = try await pagesStillLoading(["/form": form, "/sent": form.replacingOccurrences(of: "Form", with: "Sent")])
        let silent = try LocalPageFixture(silent: true) { _ in nil }
        let view = try XCTUnwrap(tab.loadedWebView)
        tab.load(try local.url("/form"))
        try await rendered("The form is on screen") { tab.committed && tab.title == "Form" }
        view.evaluateJavaScript("document.forms[0].submit()", completionHandler: nil)
        try await rendered("The answer is on screen, still loading") { tab.committed && tab.isLoading && tab.title == "Sent" }
        browser.tabManager.perform(.reload, in: tab)
        let question = try XCTUnwrap(tab.formReload)
        XCTAssertEqual(local.count("/sent"), 1)
        tab.answerFormReload(question, send: true)
        try await rendered("Send Again sent the form") { local.count("/sent") == 2 && tab.committed && tab.title == "Sent" }

        let next = try silent.url("/sent")
        try await waiting(tab, for: next) {
            view.evaluateJavaScript("document.forms[0].action = '\(next)'; document.forms[0].submit()", completionHandler: nil)
        }
        let pending = try XCTUnwrap(tab.currentNavigation)
        browser.tabManager.perform(.reload, in: tab)
        XCTAssertTrue(tab.currentNavigation === pending, "Command-R touched a form on its way")
        XCTAssertNil(tab.formReload)
        XCTAssertTrue(tab.isLoading)
        withExtendedLifetime(silent) {}
    }

    func testStopCommandStopsOnlyALoadingPage() async throws {
        let (browser, tab, local, _) = try await pagesStillLoading()
        tab.load(try local.url("/slow"))
        try await rendered("The page is on screen") { tab.committed && tab.isLoading && tab.title == "Slow" }
        browser.tabManager.perform(.stop, in: tab)
        try await rendered("Command-Period stopped the page") { !tab.isLoading }
        XCTAssertNil(tab.pageError)
        browser.tabManager.perform(.stop, in: tab)
        XCTAssertNil(tab.pageError)
        XCTAssertFalse(tab.isLoading)
        XCTAssertEqual(local.count("/slow"), 1, "Command-Period reloaded a finished page")
    }

    func testAPageThatChangesItsAddressWhileItLoadsIsOneVisit() async throws {
        for (change, page) in [("replaceState({}, '', '/slow')", "/slow?from=mail"), ("pushState({}, '', '/slow')", "/slow-first")] {
            let (browser, tab, local, pictures) = try await pagesStillLoading([
                page: "<title>Slow</title><script>history.\(change); document.title = 'Final'</script>"
            ])
            tab.load(try local.url(page))
            try await rendered("The page changed its address") { tab.title == "Final" }
            XCTAssertEqual(browser.profile.history.map(\.visitCount), [1], page)
            XCTAssertEqual(browser.profile.history.first?.title == "Final", change.hasPrefix("replace"), "Another page's title belongs to its own visit")
            await completedNavigation(of: tab) { pictures.signal() }
            XCTAssertEqual(visits(browser), ["/slow Final 1"], page)
            XCTAssertEqual(browser.profile.history.first?.url, try local.url("/slow"))
        }
    }

    func testAPageTheSiteOpensWithoutLoadingItIsRecorded() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let local = try LocalPageFixture { _ in ("text/html", Data("<title>First</title><p>Video</p>".utf8)) }
        let tab = try XCTUnwrap(browser.tabManager.selectedTab), view = tab.displayWebView()
        let first = try local.url("/watch?v=1"), second = try local.url("/watch?v=2")
        guard await completedNavigation(of: tab, action: { tab.load(first) }) else { return }
        await browser.tabManager.noteLeaving().value

        _ = try await view.evaluateJavaScript("history.pushState({}, '', '/watch?v=2'); document.title = 'Second'; 0")
        try await rendered("The second video in history") { browser.profile.history.first?.url == second }
        XCTAssertEqual(browser.profile.history.map(\.url), [second, first])
        XCTAssertEqual(browser.profile.history.first?.title, "Second")
        XCTAssertEqual(browser.profile.history.map(\.visitCount), [1, 1])
        let saved = try fixture.read([BrowserFixture.Tab].self, key: "browser.session.v1")
        XCTAssertEqual(saved.map(\.url), [second], "A relaunch would reopen the first video")

        tab.goBack()
        try await rendered("Back at the first video in history") { browser.profile.history.first?.url == first }
        XCTAssertEqual(browser.profile.history.map(\.visitCount), [2, 1])
        withExtendedLifetime(local) {}
    }

    /// A finished page whose changed addresses wait on the test's clock.
    private func pageAwaitingVisits(noContent: String? = nil) async throws
        -> (fixture: BrowserFixture, local: LocalPageFixture, browser: BrowserStore, tab: BrowserTab, clock: CoverClock) {
        let fixture = try BrowserFixture()
        addTeardownBlock { @MainActor in fixture.remove() }
        let clock = CoverClock(expected: nil)
        let browser = fixture.launch(clock: clock)
        await browser.tabManager.finishRestoration()
        await browser.privacy.prepareContentRules()
        let local = try LocalPageFixture(noContent: noContent) { _ in ("text/html", Data("<p>Feed</p>".utf8)) }
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        _ = tab.displayWebView()
        let page = try local.url("/start")
        guard await completedNavigation(of: tab, action: { tab.load(page) }) else { throw CancellationError() }
        return (fixture, local, browser, tab, clock)
    }

    /// Runs `script` in the page and returns once the address it leaves is waiting to be recorded.
    private func move(_ tab: BrowserTab, on clock: CoverClock, _ script: String) async throws {
        let waiting = clock.expectSleep("The new address is waiting: \(script)")
        _ = try await XCTUnwrap(tab.loadedWebView).evaluateJavaScript(script + "; 0")
        await fulfillment(of: [waiting], timeout: 15)
        XCTAssertEqual(clock.deadlines.last, .seconds(1))
    }

    func testOnlyTheAddressASiteStopsAtIsRecorded() async throws {
        let (_, local, browser, tab, clock) = try await pageAwaitingVisits()
        for path in ["/one", "/two", "/three"] {
            try await move(tab, on: clock, "history.replaceState({}, '', '\(path)')")
        }
        await completedNavigation(of: tab) { clock.advance() }
        XCTAssertEqual(browser.profile.history.map(\.url.path), ["/three", "/start"])

        // A new fragment starts no wait, so the next one belongs to the next page.
        let waits = clock.deadlines.count
        let section = try local.url("/three#comments")
        _ = try await XCTUnwrap(tab.loadedWebView).evaluateJavaScript("location.hash = 'comments'; 0")
        try await rendered("The tab moved to the comments") { tab.displayedPage == section }
        try await move(tab, on: clock, "history.pushState({}, '', '/four')")
        XCTAssertEqual(clock.deadlines.count, waits + 1)
        await completedNavigation(of: tab) { clock.advance() }
        XCTAssertEqual(browser.profile.history.map(\.url.path), ["/four", "/three", "/start"])
        XCTAssertEqual(browser.profile.history.map(\.visitCount), [1, 1, 1])
    }

    func testAnAddressLeftForAnotherPageIsNotRecorded() async throws {
        let (_, local, browser, tab, clock) = try await pageAwaitingVisits()
        try await move(tab, on: clock, "history.pushState({}, '', '/passed')")
        let next = try local.url("/next")
        await completedNavigation(of: tab) { tab.load(next) }
        try await move(tab, on: clock, "history.pushState({}, '', '/last')")
        await completedNavigation(of: tab) { clock.advance() }
        XCTAssertEqual(browser.profile.history.map(\.url.path), ["/last", "/next", "/start"])
    }

    func testALinkThatOpensNothingKeepsTheVisitWaiting() async throws {
        let (_, local, browser, tab, clock) = try await pageAwaitingVisits(noContent: "/empty")
        try await move(tab, on: clock, "history.pushState({}, '', '/article')")
        try await move(tab, on: clock, "location.href = '/empty'")
        await completedNavigation(of: tab) { clock.advance() }
        XCTAssertEqual(browser.profile.history.map(\.url.path), ["/article", "/start"])
        withExtendedLifetime(local) {}
    }

    func testClearingHistoryDropsTheVisitStillWaiting() async throws {
        let (_, local, browser, tab, clock) = try await pageAwaitingVisits()
        try await move(tab, on: clock, "history.pushState({}, '', '/before')")
        browser.library.clearHistory()
        clock.advance()
        try await move(tab, on: clock, "history.pushState({}, '', '/after')")
        clock.advance()
        try await rendered("The next page in history") { browser.profile.history.first?.url.path == "/after" }
        XCTAssertEqual(browser.profile.history.map(\.url.path), ["/after"])
        withExtendedLifetime(local) {}
    }

    func testAWindowAPageOpensShowsNoSiteUntilItsPageArrives() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let clock = CoverClock()
        let browser = fixture.launch(clock: clock)
        await browser.tabManager.finishRestoration()
        await browser.privacy.prepareContentRules()
        let source = try XCTUnwrap(browser.tabManager.selectedTab)
        let bank = try unansweredBank()
        defer { withExtendedLifetime(bank.server) {} }
        let opener = source.displayWebView()
        let child = try XCTUnwrap(source.host?.openWindow(opener.configuration, url: bank.url, prompt: nil, from: source))
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        XCTAssertTrue(tab.loadedWebView === child)
        XCTAssertEqual(ShownAddress(tab), ShownAddress("about:blank", .none))

        let requested = expectation(description: "The window began its load")
        let started = tab.$startedNavigation.first { $0 }.sink { _ in requested.fulfill() }
        let uncovered = expectation(description: "The window's cover lifted")
        let cover = tab.snapshots.$hasDrawn.first { $0 }.sink { _ in uncovered.fulfill() }
        defer { started.cancel(); cover.cancel() }
        child.load(URLRequest(url: bank.url))
        await fulfillment(of: [requested, clock.started], timeout: 15)
        clock.advance()
        await fulfillment(of: [uncovered], timeout: 15)
        XCTAssertNil(tab.pageError)
        XCTAssertEqual(ShownAddress(tab), ShownAddress("about:blank", .none), "Nothing has arrived from the bank")
        XCTAssertTrue(tab.stop())
        XCTAssertNil(tab.pageError)
        XCTAssertEqual(ShownAddress(tab), ShownAddress("about:blank", .none), "The page that opened the window can still write in it")
    }

    func testAnAddressAPersonPicksShowsAtOnceAndItsLockOnlyWithItsPage() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let local = try LocalPageFixture { _ in ("text/html", Data("<title>Page</title>".utf8)) }
        let bank = try unansweredBank()
        defer { withExtendedLifetime(bank.server) {} }
        let tab = try XCTUnwrap(browser.tabManager.selectedTab), view = tab.displayWebView(), page = try local.url()
        tab.load(page)
        XCTAssertEqual(tab.displayHost, "127.0.0.1")
        XCTAssertNotEqual(tab.connection, .http, "No page has arrived to describe")
        await completedNavigation(of: tab) {}
        XCTAssertEqual(ShownAddress(tab), ShownAddress("127.0.0.1", .http))

        let requested = expectation(description: "The bank's load began")
        let started = tab.$startedNavigation.dropFirst().first { $0 }.sink { _ in requested.fulfill() }
        defer { started.cancel() }
        tab.load(bank.url)
        XCTAssertEqual(tab.displayHost, "localhost")
        await fulfillment(of: [requested], timeout: 15)
        XCTAssertEqual(tab.displayHost, "localhost")
        XCTAssertNotEqual(tab.connection, .https, "The bank has not answered")

        let stopped = expectation(description: "WebKit put the page's address back")
        let observer = tab.$url.first { $0 == page }.sink { _ in stopped.fulfill() }
        defer { observer.cancel() }
        view.stopLoading()
        await fulfillment(of: [stopped], timeout: 15)
        XCTAssertEqual(ShownAddress(tab), ShownAddress("127.0.0.1", .http))
        withExtendedLifetime(local) {}
    }

    func testASecurePageKeepsItsLockWhileItOpensAnotherSite() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let bank = try unansweredBank()
        defer { withExtendedLifetime(bank.server) {} }
        let tab = try XCTUnwrap(browser.tabManager.selectedTab), view = tab.displayWebView()
        let shop = try XCTUnwrap(URL(string: "https://www.shop.example/cart"))
        await completedNavigation(of: tab) {
            view.loadSimulatedRequest(URLRequest(url: shop), responseHTML: "<title>Shop</title>")
        }
        try await waiting(tab, for: bank.url) {
            _ = try await view.evaluateJavaScript("location.href = '\(bank.url.absoluteString)'; 0")
        }
        XCTAssertEqual(ShownAddress(tab), ShownAddress("shop.example", .https))
        view.stopLoading()
    }

    func testInternationalHostsStayInASCIIInTheAddressPill() throws {
        for (label, ascii) in [("аpple", "xn--pple-43d"), ("аррӏе", "xn--80ak6aa92e"), ("مثال", "xn--mgbh0fb")] {
            let url = try XCTUnwrap(URL(string: "https://\(label).example/"))
            let tab = BrowserTab(url: url, websiteDataStore: .nonPersistent()).hosted()
            XCTAssertEqual(tab.displayHost, ascii + ".example")
        }
    }

    func testAnAddressWithoutASiteNeverShowsTheNameWrittenInIt() throws {
        for (address, shown) in [
            ("blob:https://www.shop.example/7f1c-bank.example", "shop.example"),
            ("blob:null/7f1c-bank.example", "blob:"),
            ("about:blank", "about:blank"),
            ("about:blank#https://bank.example", "about:"),
            ("about://bank.example", "about:"),
            ("data:text/html,Sign%20in#https://bank.example", "data:"),
            ("data://bank.example/,Sign%20in", "data:"),
        ] {
            let tab = BrowserTab(url: try XCTUnwrap(URL(string: address)), websiteDataStore: .nonPersistent()).hosted()
            XCTAssertEqual(tab.displayHost, shown, address)
            let edited = address.hasPrefix("blob:") ? address : ""
            XCTAssertEqual(tab.editableAddress, edited, "The field offers no name a page wrote")
        }
    }

    func testTheAddressFollowsThePagesOwnChangesAndItsHistory() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let local = try LocalPageFixture { _ in ("text/html", Data("<title>Page</title>".utf8)) }
        let tab = try XCTUnwrap(browser.tabManager.selectedTab), view = tab.displayWebView()
        let page = try local.url("/list"), opened = try local.url("/list/item"), next = try local.url("/next")
        await completedNavigation(of: tab) { tab.load(page) }
        try await waiting(tab, for: opened) {
            _ = try await view.evaluateJavaScript("history.pushState({}, '', '/list/item'); 0")
        }
        XCTAssertEqual(tab.editableAddress, opened.absoluteString)
        XCTAssertEqual(ShownAddress(tab), ShownAddress("127.0.0.1", .http))

        await completedNavigation(of: tab) { tab.load(next) }
        XCTAssertEqual(tab.editableAddress, next.absoluteString)
        for (destination, step) in [(opened, tab.goBack), (next, tab.goForward)] {
            var named: String?
            let started = tab.$startedNavigation.dropFirst().first { $0 }.sink { _ in named = tab.editableAddress }
            await completedNavigation(of: tab) { step() }
            started.cancel()
            XCTAssertEqual(named, destination.absoluteString, "A step the person took names where it goes")
            XCTAssertEqual(tab.editableAddress, destination.absoluteString)
            XCTAssertEqual(tab.connection, .http)
        }

        withExtendedLifetime(local) {}
    }

    func testBlockedPopUpsShareOneNoticeAndRemainInConnectionAfterDismissal() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        fixture.defaults.set(-1, forKey: NoticeKind.popUps.durationKey)
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let tab = browser.tabManager.newTab(isPrivate: true)
        let page = try LocalPageFixture.blockedPopUps(timeout: 15)
        let url = try page.url()
        guard await completedNavigation(of: tab, action: { tab.load(url) }) else { return }
        let notices = BrowserNotices(tab: tab, downloads: browser.profile.downloads, openSettings: { _ in })
        try await withPublishedView(notices, of: browser, fixture) { window in
            try await control("2 pop-ups blocked", in: window)
            XCTAssertEqual(elements(in: window) { $0.accessibilityLabel == "Dismiss pop-up" }.count, 1)
            try await activate("Dismiss pop-up", in: window)
            try await rendered("dismissed notice") { self.accessible("Dismiss pop-up", in: window) == nil }
        }
        // The UI journey taps the lock while the notice is leaving. Here, read
        // the destinations kept by that same tab after its notice is gone.
        try await withPublishedView(ConnectionPanel(tab: tab) { EmptyView() }, of: browser, fixture) { window in
            try await control("Connection", in: window)
            let blocked = try await control("Blocked Pop-ups", in: window)
            XCTAssertEqual(blocked.accessibilityValue, "2")
            XCTAssertTrue(blocked.accessibilityActivate())
            try await rendered("blocked destinations") {
                tab.connectionPath == [.blockedPopUps] &&
                    self.elements(in: window, firstOnly: true) { $0.accessibilityLabel?.contains("/invoice") == true }.first != nil
            }
            XCTAssertNotNil(accessible("Blocked Pop-ups", in: window))
            XCTAssertEqual(page.count("/invoice"), 0)
            XCTAssertEqual(page.count("/receipt"), 0)
        }
    }

    private func suggestions(_ query: String, for tab: BrowserTab) -> some View {
        AddressSuggestionsPage(tab: tab, typed: .constant(query), choice: SuggestionChoice(), onStartPage: true,
                               controlsEdge: .bottom, controlsHeight: 0, statusLane: nil, fill: { _ in }, done: {})
    }

    func testAddressSuggestionIdentifiesAndSwitchesToTheOpenSite() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let page = try article()
        let article = browser.tabManager.newTab(isPrivate: true)
        let web = try showing(article.displayWebView())
        defer { web.isHidden = true; web.rootViewController = nil }
        try await loadArticle(page, in: article)
        let tab = browser.tabManager.newTab(isPrivate: true)
        try await withPublishedView(suggestions("reading", for: tab), of: browser, fixture) { window in
            try await activate("Reading fixture, 127.0.0.1, Switch to Tab", in: window)
            XCTAssertTrue(browser.tabManager.selectedTab === article)
            try await checkArticle(in: article)
        }
    }

    func testPrivateAddressSuggestionsOmitRegularVisits() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        fixture.defaults.set(false, forKey: ToolbarOptions.suggestionsKey)
        let title = "Regular suggestion fixture"
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:8080/"))
        try fixture.write([HistoryEntry(title: title, url: url)], key: "browser.history.v1")
        let saved = try XCTUnwrap(URL(string: "https://bookmark.example/"))
        try fixture.write([Bookmark(title: title + " bookmark", url: saved)], key: "browser.bookmarks.v1")
        let browser = await fixture.browser()
        for privacy in [false, true] {
            let tab = browser.tabManager.newTab(isPrivate: privacy)
            try await withPublishedView(suggestions(title, for: tab), of: browser, fixture) { window in
                try await control(title + ", Search", in: window)
                // The search action arrives before ranking. A matching bookmark witnesses
                // the same ranked publication as the visit, including on the private side.
                try await rendered("ranked bookmark") {
                    self.elements(in: window) { $0.accessibilityLabel?.contains("bookmark.example") == true }.first != nil
                }
                let visits = elements(in: window) {
                    let label = $0.accessibilityLabel ?? ""
                    return label.hasPrefix(title) && label.contains("127.0.0.1")
                }
                XCTAssertEqual(visits.isEmpty, privacy)
            }
        }
    }

    func testErrorMessageStaysClearOfTheSideToolbar() async throws {
        let page = try article()
        try await withBrowserWindow(buttons: "backForward,share,handle,tabs,search,darkPage",
                                    privateTab: true, largeText: true, prepare: { fixture in
            fixture.defaults.set(true, forKey: ToolbarOptions.rightKey)
            fixture.defaults.set(1.0, forKey: "xenon.pill.fraction")
            fixture.defaults.set("Bottom", forKey: AddressPosition.foldedKey)
            fixture.defaults.set("Bottom", forKey: AddressPosition.openKey)
        }) { browser, window in
            let tab = try XCTUnwrap(browser.tabManager.selectedTab)
            try await failing(tab) { tab.load(try page.url("/unreachable")) }
            let rail = try await control("Share", in: window)
            let reason = try await control("No internet connection", in: window)
            XCTAssertLessThan(reason.accessibilityFrame.maxX, rail.accessibilityFrame.minX)
            try await activate("Details", in: window)
            let detail = try await control("NSURLErrorNetworkConnectionLost", in: window)
            XCTAssertLessThan(detail.accessibilityFrame.maxX, rail.accessibilityFrame.minX)
        }
    }

    func testAFailedPageShowsItsAddressUntilThePersonGoesBack() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let local = try LocalPageFixture { $0 == "/" ? ("text/html", Data("<title>Page</title>".utf8)) : nil }
        let tab = try XCTUnwrap(browser.tabManager.selectedTab), view = tab.displayWebView(), page = try local.url()
        await completedNavigation(of: tab) { tab.load(page) }
        let port = try XCTUnwrap(page.port), broken = "http://localhost:\(port)/broken"
        try await failing(tab) { _ = try await view.evaluateJavaScript("location.href = '\(broken)'; 0") }
        XCTAssertEqual(ShownAddress(tab), ShownAddress("localhost", .none))
        XCTAssertEqual(tab.editableAddress, broken)
        tab.goBack()
        XCTAssertEqual(ShownAddress(tab), ShownAddress("127.0.0.1", .http))
        XCTAssertEqual(tab.editableAddress, page.absoluteString)
        withExtendedLifetime(local) {}
    }

    /// Waits for the error page that `action` ends on.
    @MainActor func failing(_ tab: BrowserTab, action: @MainActor () async throws -> Void) async rethrows {
        let failed = expectation(description: "The error page came up")
        let observer = tab.objectWillChange.receive(on: DispatchQueue.main).first { _ in
            MainActor.assumeIsolated { tab.pageError != nil }
        }.sink { _ in failed.fulfill() }
        defer { observer.cancel() }
        try await action()
        await fulfillment(of: [failed], timeout: 15)
    }

    /// WebKit resets the page and calls its delegate before this request returns.
    /// A kill alone can leave the old page answering after other tests have run.
    @MainActor func endProcess(of view: WKWebView) throws {
        final class Termination: NSObject, WKNavigationDelegate {
            let tab: BrowserTab
            var terminatedView: WKWebView?

            init(_ tab: BrowserTab) { self.tab = tab }

            func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
                tab.webViewWebContentProcessDidTerminate(webView)
                terminatedView = webView
            }
        }

        let reset = NSSelectorFromString("_killWebContentProcessAndResetState")
        _ = try XCTUnwrap(view.responds(to: reset) ? reset : nil,
                          "WebKit cannot end the page process and reset its state")
        let observer = Termination(try XCTUnwrap(view.navigationDelegate as? BrowserTab))
        view.navigationDelegate = observer
        defer { view.navigationDelegate = observer.tab }
        view.perform(reset)
        _ = try XCTUnwrap(observer.terminatedView === view ? view : nil,
                          "WebKit did not report termination of this page's process")
    }

    /// Pages titled with their own path. The server drops `/broken`, so a link there fails.
    private func pagesWithABrokenLink() throws -> LocalPageFixture {
        try LocalPageFixture { $0 == "/broken" ? nil : ("text/html", Data("<title>\($0)</title><p>\($0)</p>".utf8)) }
    }

    func testBackFromAFailedLinkShowsThePageItWasOn() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let local = try pagesWithABrokenLink()
        let tab = try XCTUnwrap(browser.tabManager.selectedTab), view = tab.displayWebView()
        let first = try local.url("/a"), second = try local.url("/b")
        await completedNavigation(of: tab) { tab.load(first) }
        await completedNavigation(of: tab) { tab.load(second) }
        // The toolbar and the keyboard each have their own way in.
        for back in [{ browser.tabManager.goBack(from: tab) }, { browser.tabManager.perform(.back, in: tab) }] {
            try await failing(tab) { _ = try await view.evaluateJavaScript("location.href = '/broken'; 0") }
            back()
            XCTAssertNil(tab.pageError)
            XCTAssertEqual(tab.url, second)
            XCTAssertFalse(view.isLoading, "The page is still there, so nothing loads")
            XCTAssertNotNil(tab.continuationURL, "The page has its own tools again")
        }
        await completedNavigation(of: tab) { browser.tabManager.goBack(from: tab) }
        XCTAssertEqual(tab.url, first, "The next step goes on from there")
        withExtendedLifetime(local) {}
    }

    func testBackFromAFailedLinkKeepsATabThatALinkOpened() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let local = try pagesWithABrokenLink()
        let source = try XCTUnwrap(browser.tabManager.selectedTab), landing = try local.url("/landing")
        source.host?.openInBackground(landing, from: source)
        let linked = try XCTUnwrap(browser.tabManager.tabs.last)
        browser.tabManager.select(linked)
        await completedNavigation(of: linked) { _ = linked.displayWebView() }
        let view = try XCTUnwrap(linked.loadedWebView)
        try await failing(linked) { _ = try await view.evaluateJavaScript("location.href = '/broken'; 0") }
        browser.tabManager.goBack(from: linked)
        XCTAssertTrue(browser.tabManager.tabs.contains { $0 === linked }, "The tab has a page to go back to")
        XCTAssertNil(linked.pageError)
        XCTAssertEqual(linked.url, landing)

        // A tab whose very first page fails has none, so it still closes into the tab its link came from.
        source.host?.openInBackground(try local.url("/broken"), from: source)
        let empty = try XCTUnwrap(browser.tabManager.tabs.last)
        browser.tabManager.select(empty)
        await failing(empty) { _ = empty.displayWebView() }
        browser.tabManager.goBack(from: empty)
        XCTAssertFalse(browser.tabManager.tabs.contains { $0 === empty })
        XCTAssertTrue(browser.tabManager.selectedTab === source)
        withExtendedLifetime(local) {}
    }

    func testBackLoadsAPageWhoseProcessEndedBehindAnErrorOnce() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let local = try pagesWithABrokenLink()
        let tab = try XCTUnwrap(browser.tabManager.selectedTab), view = tab.displayWebView()
        let first = try local.url("/a"), second = try local.url("/b")
        await completedNavigation(of: tab) { tab.load(first) }
        await completedNavigation(of: tab) { tab.load(second) }
        try await failing(tab) { _ = try await view.evaluateJavaScript("location.href = '/broken'; 0") }
        try endProcess(of: view)
        XCTAssertNotNil(tab.pageError, "The error stays up")
        guard await completedNavigation(of: tab, action: { browser.tabManager.goBack(from: tab) }) else { return }
        XCTAssertNil(tab.pageError)
        XCTAssertEqual(tab.url, second)
        let text = try await view.evaluateJavaScript("document.body.innerText")
        XCTAssertEqual(text as? String, "/b")
        XCTAssertEqual(browser.profile.history.first { $0.url == second }?.visitCount, 1, "Coming back is no new visit")
        guard await completedNavigation(of: tab, action: { browser.tabManager.goBack(from: tab) }) else { return }
        XCTAssertEqual(tab.url, first, "The page is in the tab's history once")
        withExtendedLifetime(local) {}
    }

    func testBackNeverSendsAFormAgainOnceItsProcessEnded() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        // The second round reaches the form's answer through history, where WebKit no longer calls it a form.
        for returns in [false, true] {
            let local = try LocalPageFixture { path in
                path == "/broken" ? nil : ("text/html", Data("""
                    <title>\(path)</title><form method='post' action='/sent'><input name='a' value='b'></form>
                    """.utf8))
            }
            func sent() -> Int { local.submissions("/sent").filter { $0.hasPrefix("POST") }.count }
            let tab = browser.tabManager.newTab(), view = tab.displayWebView(), form = try local.url("/form")
            await completedNavigation(of: tab) { tab.load(form) }
            await completedNavigation(of: tab) { view.evaluateJavaScript("document.forms[0].submit()", completionHandler: nil) }
            if returns {
                await completedNavigation(of: tab) { view.evaluateJavaScript("location.href = '/next'", completionHandler: nil) }
                await completedNavigation(of: tab) { tab.goBack() }
            }
            XCTAssertEqual(sent(), 1)
            try await failing(tab) { _ = try await view.evaluateJavaScript("location.href = '/broken'; 0") }
            try endProcess(of: view)
            await failing(tab) { tab.goBack() }
            XCTAssertEqual(tab.pageError?.kind, .crashed)
            XCTAssertEqual(tab.url?.path, "/sent")
            XCTAssertEqual(sent(), 1, "Back must not send the form again")
            guard await completedNavigation(of: tab, action: { tab.goBack() }) else { return }
            XCTAssertEqual(tab.url, form)
            XCTAssertEqual(sent(), 1, "Nor may the step after it")
            withExtendedLifetime(local) {}
        }
    }

    func testReloadingAFormsAnswerThatWasCutShortNeverSendsTheFormAgain() async throws {
        let tab = BrowserTab(websiteDataStore: .nonPersistent()).hosted()
        tab.configurePrivacy(ruleList: nil, filters: [], settings: PrivacySettings())
        let view = tab.displayWebView()
        let window = try showing(view)
        defer { window.isHidden = true }
        let answer = "<form method='post' action='/sent'></form>" + String(repeating: "<p>Readable text</p>", count: 2000)
        let local = try LocalPageFixture(truncateFirst: "/sent") { _ in ("text/html", Data(answer.utf8)) }
        let form = try local.url("/form")
        await completedNavigation(of: tab) { tab.load(form) }
        let offered = expectation(description: "The page offers to load again")
        let notice = tab.$loadCutShort.first { $0 != nil }.sink { _ in offered.fulfill() }
        defer { notice.cancel() }
        _ = try await view.evaluateJavaScript("document.forms[0].submit(); 0")
        await fulfillment(of: [offered], timeout: 15)
        guard await completedNavigation(of: tab, action: { tab.reload() }) else { return }
        XCTAssertEqual(local.submissions("/sent").map { $0.prefix(4) }, ["POST", "GET "])
        guard await completedNavigation(of: tab, action: { tab.goBack() }) else { return }
        XCTAssertEqual(tab.url, form)
        XCTAssertEqual(local.count("/sent"), 2, "Going on back must not send it either")
        withExtendedLifetime(local) {}
    }

    func testBackNeverAsksForASignInResultAgain() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let local = try pagesWithABrokenLink(), callback = try local.url("/return?code=fixture-result")
        let source = try XCTUnwrap(browser.tabManager.selectedTab)
        let view = try XCTUnwrap(source.host?.openWindow(source.displayWebView().configuration, url: callback, prompt: nil, from: source))
        let child = try XCTUnwrap(browser.tabManager.selectedTab)
        await completedNavigation(of: child) { child.load(callback) }
        try await failing(child) { _ = try await view.evaluateJavaScript("location.href = '/broken'; 0") }
        try endProcess(of: view)
        child.goBack()
        XCTAssertEqual(child.pageError?.kind, .crashed)
        XCTAssertFalse(child.canRetryFailedNavigation)
        XCTAssertFalse(view.isLoading)
        withExtendedLifetime(local) {}
    }

    func testAFailedPageIsNamedAfterItsOwnAddress() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let local = try pagesWithABrokenLink()
        let tab = try XCTUnwrap(browser.tabManager.selectedTab), view = tab.displayWebView(), page = try local.url("/b")
        await completedNavigation(of: tab) { tab.load(page) }
        let port = try XCTUnwrap(page.port)
        let link = "location.href = 'http://localhost:\(port)/broken'; 0"
        try await failing(tab) { _ = try await view.evaluateJavaScript(link) }
        XCTAssertEqual(tab.title, "localhost")
        await browser.tabManager.noteLeaving().value
        XCTAssertEqual(try fixture.read([BrowserFixture.Tab].self, key: "browser.session.v1").map(\.title), ["localhost"])

        // A failed retry must not lose the page's own title.
        await failing(tab) { tab.retryFailedNavigation() }
        browser.tabManager.goBack(from: tab)
        XCTAssertEqual(tab.title, "/b", "Back brings the page's title back")

        try await failing(tab) { _ = try await view.evaluateJavaScript(link) }
        browser.tabManager.close(tab)
        XCTAssertEqual(browser.tabManager.recentlyClosed.map(\.title), ["localhost"])
        withExtendedLifetime(local) {}
    }

    func testARestoredPageThatCannotLoadKeepsItsSavedTitle() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let local = try pagesWithABrokenLink()
        try fixture.write([BrowserFixture.Tab(title: "Saved title", url: try local.url("/broken"), group: nil, selected: true)],
                          key: "browser.session.v1")
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        await failing(tab) { _ = tab.displayWebView() }
        XCTAssertEqual(tab.title, "Saved title", "The title already belongs to the address that failed")
        withExtendedLifetime(local) {}
    }

    func testAConnectionThatDropsKeepsAPageWithSomethingToRead() async throws {
        let body = (1...400).map { "<p>Line \($0)</p>" }.joined()
        let page = try LocalPageFixture(truncateFirst: "/") { _ in
            ("text/html", Data("<!doctype html><meta name='viewport' content='width=device-width'><title>Long</title>\(body)".utf8))
        }
        try await withBrowserWindow(prepare: { fixture in
            fixture.defaults.set(-1, forKey: NoticeKind.loadCutShort.durationKey)
            try fixture.write([BrowserFixture.Tab(title: "Long", url: page.url(), group: nil, selected: true)],
                              key: "browser.session.v1")
        }) { browser, window in
            let tab = try XCTUnwrap(browser.tabManager.selectedTab)
            let notice = "This page didn’t finish loading."
            try await control(notice, in: window)
            let view = try XCTUnwrap(tab.loadedWebView)
            let text = try await view.evaluateJavaScript("document.body.innerText")
            XCTAssertTrue((text as? String)?.hasPrefix("Line 1") == true)
            XCTAssertNil(tab.pageError, "An error must not replace a page that can be read")
            XCTAssertNil(accessible("PageErrorTitle", in: window))
            XCTAssertNotNil(tab.loadCutShort)
            let reload = try await control("Reload", in: window)
            await completedNavigation(of: tab) { XCTAssertTrue(reload.accessibilityActivate()) }
            XCTAssertNil(tab.loadCutShort, "The whole page is here")
            try await rendered("notice dismissed after reload") { self.accessible(notice, in: window) == nil }
            XCTAssertEqual(page.count("/"), 2)
        }
    }

    func testAConnectionThatDropsBeforeAnythingShowsIsAnError() async throws {
        // Enough of a document for WebKit to commit it: with nothing in it to draw, then with a body its page still hides.
        for body in ["<!--" + String(repeating: "x", count: 40_000) + "-->",
                     "<body style='display:none'>" + String(repeating: "<p>Hidden text</p>", count: 2000)] {
            let fixture = try BrowserFixture()
            defer { fixture.remove() }
            let browser = await fixture.browser()
            await browser.privacy.prepareContentRules()
            let tab = try XCTUnwrap(browser.tabManager.selectedTab)
            let window = try showing(tab.displayWebView())
            defer { window.isHidden = true }
            let page = try LocalPageFixture(truncateFirst: "/") { _ in ("text/html", Data("<!doctype html><title>Empty</title>\(body)".utf8)) }
            let committed = expectation(description: "WebKit committed the empty document")
            let observer = tab.$committed.first { $0 }.sink { _ in committed.fulfill() }
            defer { observer.cancel() }
            try await failing(tab) { tab.load(try page.url()) }
            await fulfillment(of: [committed], timeout: 0)
            XCTAssertEqual(browser.profile.history, [], "A page with nothing to show was never visited")
            await completedNavigation(of: tab) { tab.retryFailedNavigation() }
            XCTAssertEqual(browser.profile.history.map(\.visitCount), [1])
        }
    }

    func testAPageThatStoppedRunningStillShowsThatItsConnectionDropped() async throws {
        let clock = CoverClock(expected: nil), release = DispatchSemaphore(value: 0)
        let tab = BrowserTab(clock: clock, websiteDataStore: .nonPersistent()).hosted()
        tab.configurePrivacy(ruleList: nil, filters: [], settings: PrivacySettings())
        let view = tab.displayWebView()
        let window = try showing(view)
        defer { window.isHidden = true }
        // The last byte never comes, so the load is still the tab's own when its page stops running.
        let local = try LocalPageFixture(resumeHTML: { _ = release.wait(timeout: .now() + 30) }) { _ in
            ("text/html", Data(String(repeating: "<p>Readable text</p>", count: 2000).utf8))
        }
        defer { release.signal() }
        let drawn = expectation(description: "The page is on screen")
        let observer = tab.snapshots.$hasDrawn.first { $0 }.sink { _ in drawn.fulfill() }
        defer { observer.cancel() }
        tab.load(try local.url())
        await fulfillment(of: [drawn], timeout: 15)
        let navigation = try XCTUnwrap(Mirror(reflecting: tab).descendant("currentNavigation") as? WKNavigation)
        view.evaluateJavaScript("for (const end = Date.now() + 8000; Date.now() < end;);", completionHandler: nil)
        await failing(tab) {
            tab.webView(view, didFail: navigation, withError: URLError(.networkConnectionLost))
            clock.advance()
        }
        XCTAssertEqual(clock.deadlines.last, .seconds(3))
        XCTAssertNil(tab.loadCutShort)
        withExtendedLifetime(local) {}
    }

    func testAnOpenedDownloadCoversThePage() async throws {
        final class Shown: ObservableObject { @Published var file: URL?; @Published var covers = false }
        struct Page: View {
            @ObservedObject var shown: Shown
            var body: some View { Color.clear.opensDownload($shown.file, covers: $shown.covers) }
        }
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".txt")
        try Data("Saved".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene), shown = Shown()
        let root = UIHostingController(rootView: Page(shown: shown))
        window.rootViewController = root
        window.isHidden = false
        window.layoutIfNeeded()
        defer { window.isHidden = true; window.rootViewController = nil }
        for covers in [true, false] {
            let changed = expectation(description: "The preview \(covers ? "came up" : "left")")
            let observer = shown.$covers.dropFirst().first { $0 == covers }.sink { _ in changed.fulfill() }
            defer { observer.cancel() }
            if covers {
                shown.file = file
            } else {
                // The binding can change while Quick Look is still opening. UIKit can ignore dismissal then.
                try await waitForPageOutput(in: root)
                XCTAssertTrue(shown.covers, "The page must stay covered while the preview is visible")
                root.dismiss(animated: false)
            }
            await fulfillment(of: [changed], timeout: 15)
        }
    }

    func testSettingsReturnsTheRunningErrorPageGameToIdle() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        // Neither the walkthrough nor What's New may cover the page first.
        fixture.defaults.set(true, forKey: "xenon.walkthrough.seen")
        fixture.defaults.set(BrowserStore.version, forKey: "xenon.version")
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        // Report the offline failure before any load starts. A blank page would race the next test.
        let page = try XCTUnwrap(URL(string: "https://offline.example/"))
        tab.webView(tab.displayWebView(), didFailProvisionalNavigation: nil,
                    withError: URLError(.notConnectedToInternet, userInfo: [NSURLErrorFailingURLErrorKey: page]))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let settings = SettingsView.Presentation()
        let root = BrowserRootView(windowScene: scene, settings: settings)
        try await withPublishedView(root, of: browser, fixture) { window in
            try await activate("PageErrorStage", in: window)
            try await control("IonDriftScore", in: window)
            settings.isPresented = true
            try await rendered("Settings returned the running game to idle") {
                self.accessible("PageErrorStage", in: window)?.accessibilityLabel == "Ion Drift mini-game"
                    && self.accessible("IonDriftScore", in: window) == nil
            }
        }
    }

    func testNextTabInTheSecondPaneChangesOnlyThatPane() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        defer { browser.tabManager.noteLeaving() }
        let first = try XCTUnwrap(browser.tabManager.selectedTab)
        let second = browser.tabManager.newTab(select: false), third = browser.tabManager.newTab(select: false)
        browser.tabManager.openInSplitView(second)
        browser.tabManager.perform(.nextTab, in: second)
        XCTAssertEqual(browser.tabManager.selectedTabID, first.id)
        XCTAssertEqual(browser.tabManager.splitTabID, third.id)
        // The tab the other pane shows is passed over, so the next press keeps going round.
        browser.tabManager.perform(.nextTab, in: third)
        XCTAssertEqual(browser.tabManager.splitTabID, second.id)
        XCTAssertEqual(browser.tabManager.selectedTabID, first.id)
    }

    func testListenToPagePrefersInstalledHighQualityVoicesInTheSpeechLanguage() {
        let standard = ("standard", "en-US", AVSpeechSynthesisVoiceQuality.default)
        let enhanced = ("enhanced", "en-US", AVSpeechSynthesisVoiceQuality.enhanced)
        let premium = ("premium", "en-US", AVSpeechSynthesisVoiceQuality.premium)
        let other = ("other", "fr-FR", AVSpeechSynthesisVoiceQuality.premium)
        let voices = [standard, other, enhanced, premium]
        XCTAssertEqual(AVSpeechSynthesisVoice.articleVoiceID(language: "en-US", installed: voices,
                                                            preferred: "enhanced"), "enhanced")
        XCTAssertEqual(AVSpeechSynthesisVoice.articleVoiceID(language: "en-US", installed: voices,
                                                            preferred: "removed"), "premium")
        XCTAssertEqual(AVSpeechSynthesisVoice.articleVoiceID(language: "en-US", installed: voices,
                                                            preferred: "standard"), "premium")
        XCTAssertEqual(AVSpeechSynthesisVoice.articleVoiceID(language: "en-US", installed: voices), "premium")
        XCTAssertEqual(AVSpeechSynthesisVoice.articleVoiceID(language: "en-US", installed: [standard, other, enhanced]),
                       "enhanced")
        // A basic voice in the article's language beats a better one in another. iOS chooses among the basic ones.
        let basic = ["de-DE", "fr-CA", "fr-FR", "ja-JP"].flatMap { language in
            ["robot", "usual"].map { ("\($0).\(language)", language, AVSpeechSynthesisVoiceQuality.default) }
        }
        for (language, expected) in [("de", "usual.de-DE"), ("fr", "usual.fr-FR"), ("fr-CA", "usual.fr-CA"), ("ja", "usual.ja-JP")] {
            XCTAssertEqual(AVSpeechSynthesisVoice.articleVoiceID(language: language, installed: basic + [premium],
                                                                preferred: expected), expected)
        }
        XCTAssertEqual(AVSpeechSynthesisVoice.articleVoiceID(language: "fr", installed: basic + [other]), "other")
        XCTAssertNil(AVSpeechSynthesisVoice.articleVoiceID(language: "it", installed: basic + voices, preferred: "premium"))
        // A picked voice reads its own language, whatever its rank, and no other.
        for (language, expected) in [("en-GB", "enhanced"), ("fr", "other"), ("de", "robot.de-DE")] {
            XCTAssertEqual(AVSpeechSynthesisVoice.articleVoiceID(language: language, installed: basic + voices,
                                                                picked: "enhanced"), expected)
        }
        // A Hong Kong voice speaks Cantonese.
        let chinese = [("cantonese", "zh-HK", AVSpeechSynthesisVoiceQuality.premium), ("mandarin", "zh-TW", .default)]
        XCTAssertEqual(AVSpeechSynthesisVoice.articleVoiceID(language: "zh-Hant", installed: chinese), "mandarin")
        XCTAssertEqual(AVSpeechSynthesisVoice.articleVoiceID(language: "zh-Hant-HK", installed: chinese), "cantonese")
    }

    func testAbandonedListenRetryDoesNotRestoreThePreviousFailure() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        fixture.defaults.set(AVSpeechSynthesisVoice.systemVoice, forKey: AVSpeechSynthesisVoice.readingVoiceKey)
        let browser = await fixture.browser()
        defer { browser.tabManager.noteLeaving() }
        await browser.privacy.prepareContentRules()
        let local = try LocalPageFixture { _ in ("text/html", Data("<p>No article</p>".utf8)) }
        defer { withExtendedLifetime(local) {} }
        let tab = browser.tabManager.newTab(url: try local.url())
        guard await completedNavigation(of: tab, action: { _ = tab.displayWebView() }) else { return }
        let view = try XCTUnwrap(tab.loadedWebView)
        let speech = SpokenArticle.shared
        defer { speech.stop() }
        for cancel in [true, false] {
            await speech.play(tab)
            XCTAssertTrue(tab.reader.readerUnavailable)
            let address = tab.url
            // Interrupt the retry as it clears the notice, before extraction can fail again.
            let retry = Task { await speech.play(tab) }
            let observer = tab.reader.$readerUnavailable.first(where: { !$0 }).sink { _ in
                if cancel { retry.cancel() }
                else { tab.webViewWebContentProcessDidTerminate(view) }
            }
            await retry.value
            observer.cancel()
            XCTAssertEqual(tab.url, address)
            XCTAssertFalse(tab.reader.readerUnavailable, "An abandoned retry must not report a failure")
        }
    }

    func testOnlyTheFirstListenWithoutAnInstalledVoiceOffersSettings() async throws {
        for hasVoice in [false, true] {
            let fixture = try BrowserFixture()
            defer { fixture.remove() }
            let browser = await fixture.browser()
            let first = try XCTUnwrap(browser.tabManager.selectedTab)
            XCTAssertEqual(first.shouldOfferVoiceDownload(hasMatchingVoice: hasVoice), !hasVoice)
            XCTAssertFalse(browser.tabManager.newTab(isPrivate: true).shouldOfferVoiceDownload(hasMatchingVoice: false))
            await browser.tabManager.noteLeaving().value
            let reopened = await fixture.browser()
            let next = try XCTUnwrap(reopened.tabManager.selectedTab)
            XCTAssertFalse(next.shouldOfferVoiceDownload(hasMatchingVoice: false))
            await reopened.tabManager.noteLeaving().value
        }
    }

    func testTerminatedPageReleasesReaderAndTranslationBeforeAnotherCommit() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let page = try article()
        let tab = try XCTUnwrap(browser.tabManager.selectedTab), view = tab.displayWebView()
        let url = try page.url("/reader-auto")
        _ = tab.standIn
        guard await completedNavigation(of: tab, action: { tab.load(url) }) else { return }
        tab.reader.toggleReader()
        try await rendered("Reader opened") { tab.reader.isReader }
        XCTAssertEqual(tab.standIn.tallies[.articles], 1)

        // End the process in the same actor turn, before Reader's suspended work can finish.
        tab.reader.toggleReader()
        XCTAssertTrue(tab.reader.changingReader)
        try endProcess(of: view)
        XCTAssertFalse(tab.reader.changingReader)
        XCTAssertFalse(tab.reader.isReader)
        tab.translator.toggleTranslation()
        XCTAssertNotNil(tab.translator.translation.request)
        tab.webViewWebContentProcessDidTerminate(view)
        XCTAssertEqual(tab.translator.translation, .original)
        tab.reader.toggleReader()
        XCTAssertTrue(tab.reader.changingReader)
        tab.webViewWebContentProcessDidTerminate(view)
    }

    func testPrivateReaderAppliesTheSavedFontOnlyAfterUnlock() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        fixture.defaults.set("Mono", forKey: "xenon.reader.font")
        let browser = await fixture.browser(authenticateOwner: { _ in true })
        await browser.privacy.setPrivateLock(true)
        await browser.privacy.prepareContentRules()
        let article = try LocalPageFixture { _ in
            let prose = String(repeating: "The river winds past the village, then turns towards the mountains. ", count: 10)
            return ("text/html", Data("<article><h1>Crossing the pass</h1><p>\(prose)</p></article>".utf8))
        }
        defer { withExtendedLifetime(article) {} }
        let tab = browser.tabManager.newTab(isPrivate: true, url: try article.url())
        await completedNavigation(of: tab) { _ = tab.displayWebView() }
        let shown = expectation(description: "Reader opened the private article")
        let reader = tab.reader.$isReader.first(where: { $0 }).sink { _ in shown.fulfill() }
        defer { reader.cancel() }
        tab.reader.toggleReader()
        await fulfillment(of: [shown], timeout: 15)
        let view = try XCTUnwrap(tab.reader.webView)
        let face = "getComputedStyle(document.body).fontFamily"
        let original = try await view.evaluateJavaScript(face) as? String
        XCTAssertEqual(original, "ui-monospace, monospace")

        browser.noteBackgrounding()
        browser.returnToForeground()
        XCTAssertTrue(browser.privacy.isLocked(tab))
        fixture.defaults.set("family:American Typewriter", forKey: "xenon.reader.font")
        // Force an appearance update while locked, even if defaults delivery is deferred.
        tab.reader.readerInsets.left += 1
        let locked = try await view.evaluateJavaScript(face) as? String
        XCTAssertEqual(locked, original, "A locked Reader must defer the new font until unlock")
        let changed = expectation(description: "Reader picked up the saved family on unlock")
        let selection = tab.reader.$readerFamily.first(where: { $0 == "American Typewriter" }).sink { _ in changed.fulfill() }
        defer { selection.cancel() }
        await browser.privacy.unlockPrivate()
        await fulfillment(of: [changed], timeout: 15)
        let unlocked = try await view.evaluateJavaScript(face) as? String
        XCTAssertTrue(unlocked?.contains("American Typewriter") == true, "The article kept its fallback after unlock")
    }

    func testReaderSuppressesImageAndLinkReferrers() async throws {
        try await checkReaderReferrers(automatic: false)
    }

    func testAutomaticReaderHonorsNoReferrerRelation() async throws {
        try await checkReaderReferrers(automatic: true)
    }

    private func checkReaderReferrers(automatic: Bool) async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let receiver = try LocalPageFixture { path in
            if path == "/link" { return ("text/html", Data("<p>Destination</p>".utf8)) }
            return ("image/png", LocalPageFixture.pixel)
        }
        let base = try receiver.url().absoluteString
        let restriction = automatic ? "rel='external NoReferrer'" : "referrerpolicy='no-referrer'"
        let prose = String(repeating: "The river winds past the village, then turns towards the mountains. ", count: 10)
        // Check the live page can send a referrer. Only Reader requests the two lazy images.
        let article = try LocalPageFixture { _ in
            ("text/html", Data("""
                <!doctype html><meta name="referrer" content="origin">
                <nav><img src="\(base)control.png"></nav>
                <article><h1>Crossing the pass</h1><p>\(prose)</p>
                <img data-src="\(base)river.png" alt="River">
                <img data-src="\(base)pass.png" alt="Pass" referrerpolicy="no-referrer">
                <p><a href="\(base)link" \(restriction)>Map of the pass</a></p></article>
                """.utf8))
        }
        defer { withExtendedLifetime(article) {} }
        let tab = browser.tabManager.newTab(isPrivate: true, url: try article.url())
        if automatic { browser.privacy.setAutomaticReader(true, for: tab) }
        let shown = expectation(description: "Reader opened the article")
        let observer = tab.reader.$isReader.first(where: { $0 }).sink { _ in shown.fulfill() }
        defer { observer.cancel() }
        let images = ["/control.png", "/river.png", "/pass.png"].map { receiver.nextResponse(for: $0) }
        await completedNavigation(of: tab) { _ = tab.displayWebView() }
        if !automatic { tab.reader.toggleReader() }
        await fulfillment(of: [shown], timeout: 15)
        let view = try XCTUnwrap(tab.reader.webView)
        let attributes = try await view.evaluateJavaScript("""
            [document.images[1].referrerPolicy, document.links[0].referrerPolicy, document.links[0].rel]
            """) as? [String]
        await fulfillment(of: images, timeout: 15)
        XCTAssertTrue(receiver.sentReferrer("/control.png"), "WebKit must send a permitted referrer")
        XCTAssertFalse(receiver.sentReferrer("/river.png"))
        XCTAssertFalse(receiver.sentCookieOrReferrer("/pass.png"), "Reader image disclosed the article")
        XCTAssertEqual(attributes, automatic ? ["no-referrer", "", "noreferrer"] : ["no-referrer", "no-referrer", ""])
        guard await completedNavigation(of: tab, action: {
            view.evaluateJavaScript("document.links[0].click()", completionHandler: nil)
        }) else { return }
        XCTAssertEqual(tab.loadedWebView?.url, try receiver.url("/link"))
        XCTAssertFalse(tab.reader.isReader)
        XCTAssertFalse(receiver.sentCookieOrReferrer("/link"), "Reader link disclosed the article")
    }

    func testPrivateReaderAndBannerChoicesStayInThePrivateSession() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        defer { browser.tabManager.noteLeaving() }
        let regular = try XCTUnwrap(browser.tabManager.selectedTab)
        let secret = browser.tabManager.newTab(isPrivate: true, select: false)
        let page = try XCTUnwrap(URL(string: "https://journal.test/story"))
        regular.url = page
        secret.url = page
        let peer = browser.tabManager.newTab(isPrivate: true, select: false, url: page)
        fixture.defaults.set(false, forKey: BrowserTab.popUpBannersKey)
        XCTAssertFalse(regular.popUps.allowsPopUpBanners)
        browser.privacy.setPopUpBanners(true, for: secret)
        XCTAssertTrue(secret.popUps.allowsPopUpBanners)
        XCTAssertFalse(regular.popUps.allowsPopUpBanners)
        browser.privacy.setAutomaticReader(true, for: secret)
        XCTAssertTrue(secret.reader.usesAutomaticReader)
        XCTAssertTrue(peer.reader.usesAutomaticReader)
        XCTAssertTrue(peer.popUps.allowsPopUpBanners)
        XCTAssertFalse(browser.privacy.siteHasOwnSettings(page))
        browser.privacy.setAutomaticReader(true, for: regular)
        browser.privacy.setPopUpBanners(true, for: regular)
        browser.privacy.resetSite(for: secret)
        XCTAssertFalse(secret.popUps.allowsPopUpBanners)
        XCTAssertTrue(regular.popUps.allowsPopUpBanners)
        XCTAssertFalse(secret.reader.usesAutomaticReader)
        XCTAssertFalse(peer.reader.usesAutomaticReader)
        XCTAssertFalse(peer.popUps.allowsPopUpBanners)
        XCTAssertFalse(browser.privacy.siteHasOwnSettings(page, in: secret))
        XCTAssertTrue(regular.reader.usesAutomaticReader)
        browser.privacy.resetSite(for: regular)
        XCTAssertFalse(regular.popUps.allowsPopUpBanners)
        XCTAssertFalse(regular.reader.usesAutomaticReader)
    }

    func testResettingOneSiteLeavesAnotherSitesSettings() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        defer { browser.tabManager.noteLeaving() }
        let first = try XCTUnwrap(browser.tabManager.selectedTab), second = browser.tabManager.newTab(select: false)
        first.url = URL(string: "https://first.test/a")
        second.url = URL(string: "https://second.test/b")
        for tab in [first, second] {
            browser.privacy.updateSite(for: tab.url) { $0.zoom = 1.25; $0.darkPage = true }
            browser.privacy.toggleShields(for: tab)
        }
        XCTAssertTrue(browser.privacy.siteHasOwnSettings(first.url))
        browser.privacy.resetSite(for: first)
        XCTAssertFalse(browser.privacy.siteHasOwnSettings(first.url))
        XCTAssertTrue(browser.privacy.shieldsAreEnabled(for: first.url))
        XCTAssertEqual(browser.privacy.site(for: second.url), SiteSettings(zoom: 1.25, darkPage: true))
        XCTAssertFalse(browser.privacy.shieldsAreEnabled(for: second.url))
    }

    func testSiteZoomReplacesOnlyTheZoomOfTheTabItIsSetFrom() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        defer { browser.tabManager.noteLeaving() }
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let sameSite = browser.tabManager.newTab(select: false), following = browser.tabManager.newTab(select: false)
        let elsewhere = browser.tabManager.newTab(select: false)
        tab.url = URL(string: "https://www.first.test/a")
        sameSite.url = URL(string: "https://first.test/b")
        following.url = URL(string: "https://first.test/c")
        elsewhere.url = URL(string: "https://second.test/")
        (tab.zoom, sameSite.zoom) = (1.5, 2)
        browser.privacy.setZoom(1.25, for: tab)
        XCTAssertEqual([tab, sameSite, following, elsewhere].map(\.effectiveZoom), [1.25, 2, 1.25, 1],
                       "The page menu's zoom on another tab stays that tab's own")
        // Default is a choice too, even where the site never had a zoom of its own.
        elsewhere.zoom = 3
        browser.privacy.setZoom(nil, for: elsewhere)
        XCTAssertEqual(elsewhere.effectiveZoom, 1)
        tab.zoom = 1.5
        browser.privacy.resetSite(for: tab)
        XCTAssertEqual([tab, sameSite, following].map(\.effectiveZoom), [1, 2, 1])
    }

    func testSystemActionsPreserveThePageAndResolveOnlyCurrentFavorites() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let original = URL(string: "https://original.example/")!
        browser.open(original)
        browser.open(URL(string: "xenon://private")!)
        XCTAssertTrue(browser.tabManager.selectedTab?.isPrivate == true)
        let favorite = QuickLink(title: "Saved", address: "https://saved.example/a?b=1#part")
        browser.library.keepShortcut(favorite)
        let request = URL(string: "xenon://favorite/\(favorite.id)")!
        browser.open(request)
        XCTAssertEqual(browser.tabManager.selectedTab?.url?.absoluteString, favorite.address)
        XCTAssertFalse(try XCTUnwrap(browser.tabManager.selectedTab).isPrivate)
        browser.library.removeShortcut(favorite)
        browser.open(request)
        XCTAssertEqual(browser.tabManager.tabs.map(\.url), [original, nil, URL(string: favorite.address)])
    }

    func testWidgetAndStartPageUseTheCurrentSearchEngineForSavedQueries() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let saved = QuickLink(title: "Planets", address: "nearby planets")
        browser.library.keepShortcut(saved)
        browser.profile.preferences.searchEngine = .brave
        browser.open(BrowserEntry.link("favorite/\(saved.id)"))
        XCTAssertEqual(browser.tabManager.selectedTab?.url, SearchEngine.brave.searchURL(for: saved.address))
        let start = browser.tabManager.newTab()
        browser.openSavedLink(saved.address, in: start)
        XCTAssertEqual(start.url, SearchEngine.brave.searchURL(for: saved.address))
    }

    func testWidgetReadingStateSurvivesReopeningAndSkipsRemovedPages() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let directory = fixture.directory.appending(path: "Incoming", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let article = URL(string: "https://reading.example/article?source=test#paragraph")!
        browser.library.toggleReadingList("Article", article)
        let saved = try XCTUnwrap(browser.profile.readingList.first)
        XCTAssertThrowsError(try BrowserEntry.widgetPages(in: directory))
        XCTAssertTrue(try SystemLibrary.publishWidget(in: directory, bookmarks: [], reading: [saved], favorites: []))
        let snapshot = try Data(contentsOf: BrowserEntry.widgetFile(in: directory))
        XCTAssertFalse(String(decoding: snapshot, as: UTF8.self).contains("reading.example"))
        try BrowserEntry.ReadingChange(id: saved.id, read: true).save(in: directory)
        let shown = try BrowserEntry.widgetPages(in: directory)
        XCTAssertEqual(shown["reading"]?.first?.read, true)
        let changes = try BrowserEntry.ReadingChange.pending(in: directory).map(\.1)
        browser.library.applyReadingChanges(changes)
        XCTAssertNotNil(browser.profile.readingList.first?.readAt)
        browser.library.removeReading(saved)
        browser.library.toggleReadingList("Saved again", article)
        browser.library.applyReadingChanges(changes)
        XCTAssertNil(try XCTUnwrap(browser.profile.readingList.first).readAt)
    }

    func testRejectMalformedIncomingLink() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        browser.open(URL(string: "https:missing-host")!)
        XCTAssertNil(browser.tabManager.selectedTab?.url)
    }

    private func pageWithBlockedPopUp() throws -> LocalPageFixture {
        try LocalPageFixture { path in
            ("text/html", Data((path == "/" ? "<script>window.open('/receipt')</script>" : "<p>Receipt</p>").utf8))
        }
    }

    func testRecoveredPopUpWaitsForRulesAndTracksItsFirstFailure() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let source = try XCTUnwrap(browser.tabManager.selectedTab)
        // Give only the opener its rules. A new window still has to wait for its own.
        browser.privacy.configure(source)
        let local = try pageWithBlockedPopUp()
        let url = try local.url()
        guard await completedNavigation(of: source, action: { source.load(url); _ = source.displayWebView() }) else { return }
        let offer = try XCTUnwrap(source.popUps.blockedPopUps.recent.first)
        let opened = await source.popUps.openPopUp(offer.id)
        XCTAssertTrue(opened)
        let child = try XCTUnwrap(browser.tabManager.selectedTab)
        XCTAssertFalse(child === source)
        let view = try XCTUnwrap(child.loadedWebView)
        defer { view.stopLoading() }
        XCTAssertTrue(child.holdsLoad)
        XCTAssertFalse(view.isLoading)
        XCTAssertNil(child.currentNavigation)
        browser.privacy.configure(child)
        let navigation = try XCTUnwrap(child.currentNavigation, "Track the load before WebKit calls didStart")
        child.webView(view, didFailProvisionalNavigation: navigation, withError: URLError(
            .cannotConnectToHost, userInfo: [NSURLErrorFailingURLErrorKey: offer.url]))
        XCTAssertEqual(child.pageError?.destination, offer.url)
        XCTAssertTrue(child.snapshots.hasDrawn)
    }

    func testMovingBetweenWindowsTransfersTheLiveTabWithoutClosingIt() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let source = await fixture.browser()
        let destination = fixture.launch(sceneID: "second", sharing: source)
        await destination.tabManager.finishRestoration()
        await source.privacy.prepareContentRules()
        await destination.privacy.prepareContentRules()
        destination.tabManager.newGroup(named: "Receiving")
        let target = try XCTUnwrap(destination.tabManager.selectedTab)
        let local = try pageWithBlockedPopUp()
        let page = try local.url()
        let moving = source.tabManager.newTab()
        let view = moving.displayWebView()
        let window = try showing(view)
        defer { window.isHidden = true; window.rootViewController = nil }
        await completedNavigation(of: moving) { moving.load(page) }
        try await rendered("Source tab preview") { moving.snapshots.cachedPreview != nil }
        let preview = try XCTUnwrap(moving.snapshots.cachedPreview)
        let offer = try XCTUnwrap(moving.popUps.blockedPopUps.noticeID)
        let secret = source.tabManager.newTab(isPrivate: true, select: false)
        source.haptics.output = { _ in XCTFail("Transferring is not a close") }
        destination.haptics.output = { _ in XCTFail("Receiving is not a new tab") }
        XCTAssertFalse(destination.tabManager.reorder(secret.id, onto: target.id))
        XCTAssertTrue(destination.tabManager.reorder(moving.id, onto: target.id))
        XCTAssertEqual(destination.tabManager.siblings(of: target).map(\.id), [moving.id, target.id])
        XCTAssertTrue(moving.snapshots.cachedPreview === preview)
        XCTAssertTrue(destination.tabManager.selectedTab === moving)
        XCTAssertTrue(destination.tabManager.selectedTab?.loadedWebView === view)
        XCTAssertFalse(source.tabManager.tabs.contains { $0 === moving })
        XCTAssertTrue(source.tabManager.recentlyClosed.isEmpty)
        XCTAssertEqual(source.tabManager.tabCloseEvents, 0)
        XCTAssertFalse(destination.tabManager.reorder(moving.id, onto: moving.id))
        XCTAssertEqual(destination.tabManager.tabs.count, 3)

        XCTAssertEqual(moving.popUps.blockedPopUps.noticeID, offer, "The receiving window still offers the blocked pop-up")
        let remaining = source.tabManager.tabs.map(\.id)
        let committed = expectation(description: "The pop-up loaded in the receiving window")
        let observer = observeNewWindow(in: destination, finished: committed) { _ = $0.displayWebView() }
        defer { observer.cancel() }
        let opened = await moving.popUps.openPopUp(offer, fromNotice: true)
        XCTAssertTrue(opened)
        guard opened else { return }
        await fulfillment(of: [committed], timeout: 15)
        let child = try XCTUnwrap(destination.tabManager.selectedTab)
        XCTAssertEqual(child.url, try local.url("/receipt"))
        XCTAssertNotNil(target.group)
        XCTAssertEqual(child.group, target.group)
        XCTAssertEqual(destination.tabManager.tabs.count, 4)
        XCTAssertEqual(source.tabManager.tabs.map(\.id), remaining)
        XCTAssertEqual(local.count("/receipt"), 1)

        XCTAssertEqual(moving.popUps.blockedPopUps.count, 1, "Connection keeps the pop-up while the page is open")
        destination.haptics.output = { _ in }
        destination.tabManager.close(moving)
        XCTAssertEqual(moving.popUps.blockedPopUps.count, 0)
    }

    func testPrivateTransferKeepsItsPopUpUntilTheReceivingWindowLocks() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let source = await fixture.browser()
        let destination = fixture.launch(sceneID: "second", sharing: source)
        await destination.tabManager.finishRestoration()
        await source.privacy.prepareContentRules()
        let local = try pageWithBlockedPopUp()
        let page = try local.url()
        let staying = source.tabManager.newTab(isPrivate: true), moving = source.tabManager.newTab(isPrivate: true)
        for tab in [staying, moving] {
            await completedNavigation(of: tab) { tab.load(page); _ = tab.displayWebView() }
            XCTAssertNotNil(tab.popUps.blockedPopUps.noticeID)
        }
        let hidden = destination.tabManager.newTab(isPrivate: true)
        await source.privacy.setPrivateLock(true)
        let anchor = destination.tabManager.newTab(isPrivate: true)
        XCTAssertFalse(destination.privacy.isLocked(anchor))
        XCTAssertFalse(destination.tabManager.reorder(moving.id, onto: hidden.id))
        XCTAssertTrue(destination.tabManager.reorder(moving.id, onto: anchor.id))
        XCTAssertTrue(destination.tabManager.selectedTab === moving)
        XCTAssertFalse(destination.privacy.isLocked(moving))
        XCTAssertTrue(destination.privacy.isLocked(hidden))
        XCTAssertEqual(moving.popUps.blockedPopUps.count, 1)
        destination.privacy.relock()
        XCTAssertTrue(destination.privacy.isLocked(moving))
        XCTAssertEqual(moving.popUps.blockedPopUps.count, 0)

        XCTAssertEqual(staying.popUps.blockedPopUps.count, 1)
        await destination.privacy.setPrivateLock(true)
        XCTAssertTrue(source.privacy.isLocked(staying))
        XCTAssertEqual(staying.popUps.blockedPopUps.count, 0)
    }

    func testIncomingAddressStaysPublicAndPreservesItsScheme() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let incoming = try XCTUnwrap(URL(string: "http://example.test:8080/path"))
        // On a narrow window only the active pane is visible. The system link must
        // reveal the empty regular tab it reuses, even after using the private pane.
        let tabs = browser.tabManager
        let start = try XCTUnwrap(tabs.selectedTab)
        let other = tabs.newTab(isPrivate: true, select: false)
        tabs.openInSplitView(other)
        tabs.activatePane(other)
        XCTAssertIdentical(tabs.activeTab, other)
        browser.open(incoming.appending(queryItems: [URLQueryItem(name: "utm_source", value: "app")]))
        XCTAssertIdentical(tabs.activeTab, start, "The incoming page opened behind the visible pane")
        XCTAssertIdentical(tabs.splitTab, other)
        XCTAssertEqual(browser.tabManager.selectedTab?.url, incoming)
        XCTAssertTrue(browser.profile.preferences.privacy.upgradeConnections)
        let marker = UUID().uuidString
        let page = try XCTUnwrap(SearchEngine.kagi.searchURL(for: "ordinary"))
        let signed = Kagi.signedIn(page, token: marker)
        browser.open(signed)
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        XCTAssertTrue(tab.url == page && tab.editableAddress == page.absoluteString)
        await browser.tabManager.noteLeaving().value
    }

    func testDiagnosticTraceLeavesOutSessionTokensAndPrivateAddresses() throws {
        let page = try XCTUnwrap(SearchEngine.kagi.searchURL(for: "ordinary"))
        let signed = Kagi.signedIn(page, token: "secret-token")
        XCTAssertTrue(signed.absoluteString.contains("secret-token"))
        XCTAssertEqual(DiagnosticLog.redacted(signed, isPrivate: false), page.absoluteString)
        XCTAssertEqual(DiagnosticLog.redacted(signed, isPrivate: true), "<private>")
        let other = try XCTUnwrap(URL(string: "https://example.test/path?token=theirs#part"))
        XCTAssertEqual(DiagnosticLog.redacted(other, isPrivate: false), other.absoluteString)
        for isPrivate in [false, true] { XCTAssertEqual(DiagnosticLog.redacted(nil, isPrivate: isPrivate), "nil") }
    }

    func testPostUncoverDiagnosticsOnlyDescribeXenonPagesWithoutSignInDetails() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let view = tab.displayWebView()
        defer { DiagnosticLog.clear() }
        for (host, allowed) in [("xenonbrowser.com", true), ("docs.xenonbrowser.com", true),
                                ("evil-xenonbrowser.com.example", false)] {
            let url = try XCTUnwrap(URL(string: "https://\(host)/page?code=secret#hidden"))
            guard await completedNavigation(of: tab, action: {
                view.loadHTMLString("<title>Personal title</title><body>Page</body>", baseURL: url)
            }) else { return }
            XCTAssertEqual(tab.url, url)
            DiagnosticLog.clear()
            await tab.snapshots.recordPostUncoverSnapshot()
            let line = DiagnosticLog.text.split(separator: "\n").first { $0.contains("postUncover") }
            if allowed {
                let snapshot = try XCTUnwrap(line)
                XCTAssertTrue(snapshot.contains(#""ready":"complete""#))
                XCTAssertFalse(snapshot.contains("Personal title"))
                XCTAssertFalse(snapshot.contains("secret"))
                XCTAssertFalse(snapshot.contains("hidden"))
            } else {
                XCTAssertNil(line)
            }
        }
    }

    func testFeedbackTraceNeverStartsInsideAnAddress() {
        DiagnosticLog.clear()
        defer { DiagnosticLog.clear() }
        DiagnosticLog.record("didStartProvisional url=https://example.org/" + String(repeating: "a", count: 4_000) + "/secret")
        DiagnosticLog.record("didFinish")
        let trace = XenonDiagnosticsSnapshot.sanitizeDevLog(DiagnosticLog.feedbackTail)
        XCTAssertTrue(trace.contains("didFinish"))
        XCTAssertFalse(trace.contains("secret"))
    }

    func testDiagnosticTraceKeepsItsNewest400Entries() {
        DiagnosticLog.clear()
        defer { DiagnosticLog.clear() }
        for number in 1...402 { DiagnosticLog.record("entry \(number).") }
        XCTAssertEqual(DiagnosticLog.count, 400)
        let kept = DiagnosticLog.text.split(separator: "\n").filter { $0.contains("entry ") }
        XCTAssertEqual(kept.count, 400)
        XCTAssertTrue(kept.first?.hasSuffix("entry 3.") == true && kept.last?.hasSuffix("entry 402.") == true)
    }

    /// The device's own session, under an account no profile uses.
    func testTheKagiSessionTokenStaysInThisDevicesKeychain() async throws {
        let id = UUID()
        let service = "dev.kil.xenon.kagi", account = "session-link." + id.uuidString
        let legacy = KeychainItem(service: service, account: account,
                                  accessibility: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly)
        defer { try? legacy.remove() }
        let unlocked = kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String
        let session = KagiSession.device(for: id)
        let empty = await session.read()
        XCTAssertNil(empty)
        try legacy.insertIfAbsent(Data("first".utf8))
        let first = await session.read()
        XCTAssertEqual(first, "first")
        XCTAssertEqual(try keychainAccessibility(service: service, account: account), unlocked)
        let second = await session.replace(with: "second")
        XCTAssertEqual(second, "second")
        let relaunched = await KagiSession.device(for: id).read()
        XCTAssertEqual(relaunched, "second")
        XCTAssertEqual(try keychainAccessibility(service: service, account: account), unlocked)

        let removed = await session.replace(with: nil)
        XCTAssertNil(removed)
        XCTAssertNil(try legacy.read())
        _ = await session.replace(with: "third")
        XCTAssertEqual(try keychainAccessibility(service: service, account: account), unlocked)
        let erased = await session.erase()
        XCTAssertTrue(erased)
        XCTAssertNil(try legacy.read())
        let erasedAgain = await session.erase()
        XCTAssertTrue(erasedAgain, "Removing a profile that never had a token succeeds")
    }

    func testKagiRepliesRespectNewerRequestsAndSurviveWindowRetirement() async throws {
        guard #available(iOS 26, *) else { throw XCTSkip("Requires Task.immediate") }
        for clearInOtherWindow in [true, false] {
            let fixture = try BrowserFixture()
            defer { fixture.remove() }
            let writes = OSAllocatedUnfairLock(initialState: [String?]())
            let session = KagiSession(read: { writes.withLock { $0.last ?? nil } },
                                      write: { token in writes.withLock { $0.append(token) } })
            let first = await fixture.browser(kagi: session)
            let other = fixture.launch(sceneID: "other", sharing: first)
            await other.tabManager.finishRestoration()
            let token = UUID().uuidString
            // Interleave at the Keychain hop, before the main actor can publish the paste.
            let paste = Task.immediate { await first.setKagiSession(token) }
            if clearInOtherWindow {
                let clear = Task.immediate { await other.setKagiSession(nil) }
                let change = onNextChange(of: other.profile.kagiToken) {
                    XCTFail("A superseded paste became visible after the clear request")
                }
                defer { change.cancel() }
                _ = await paste.value
                let cleared = await clear.value
                XCTAssertTrue(cleared)
            } else {
                first.profile.discard(sceneID: "single")
                XCTAssertTrue(first.retired)
                _ = await paste.value
            }
            XCTAssertEqual(writes.withLock { $0 }, clearInOtherWindow ? [token, nil] : [token])
            XCTAssertEqual(other.profile.kagiToken, clearInOtherWindow ? nil : token)
        }
    }

    func testSessionSettingStaysOutOfPublicAndSavedAddresses() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let token = OSAllocatedUnfairLock(initialState: String?.none)
        let isolated = KagiSession(read: { token.withLock { $0 } },
                                   write: { value in token.withLock { $0 = value } })
        let browser = await fixture.browser(kagi: isolated)
        let first = UUID().uuidString
        let marker = UUID().uuidString
        let accepted = await browser.setKagiSession(first)
        XCTAssertTrue(accepted)
        let firstToken = await fixture.browser(kagi: isolated).profile.kagiToken == first
        XCTAssertTrue(firstToken)
        let rejected = await browser.setKagiSession("not a link")
        XCTAssertFalse(rejected)
        XCTAssertEqual(token.withLock { $0 }, first)
        let updated = await browser.setKagiSession(marker)
        XCTAssertTrue(updated)
        let latestToken = await fixture.browser(kagi: isolated).profile.kagiToken == marker
        XCTAssertTrue(latestToken)
        let publicPage = try XCTUnwrap(SearchEngine.kagi.searchURL(for: "ordinary"))
        let signed = Kagi.signedIn(publicPage, token: marker)
        XCTAssertTrue(signed.absoluteString.contains(marker))
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        tab.load(signed)
        tab.host?.recordNavigation(of: tab, to: signed, title: "Ordinary page", countsAsVisit: true)
        await browser.tabManager.noteLeaving().value
        let page = try XCTUnwrap(tab.url)
        XCTAssertTrue(page == publicPage && tab.editableAddress == publicPage.absoluteString)
        XCTAssertTrue(browser.profile.history.first?.url == publicPage)
        XCTAssertEqual(browser.profile.history.first?.title, "Ordinary page")
        let session = try fixture.read([BrowserFixture.Tab].self, key: "browser.session.v1")
        XCTAssertTrue(session.first?.url == publicPage)
        let data = try PropertyListSerialization.data(fromPropertyList: fixture.defaults.dictionaryRepresentation(),
                                                       format: .binary, options: 0)
        XCTAssertNil(data.range(of: Data(marker.utf8)))
        var draft = XenonFeedbackDraft()
        draft.open(mode: .pageProblem, pageContext: XenonPageContext(url: page, isPrivate: false))
        draft.siteSharing = .fullURL
        XCTAssertTrue(draft.reportBody.contains("ordinary") && !draft.reportBody.contains(marker))
        let removed = await browser.setKagiSession(nil)
        XCTAssertTrue(removed)
        let cleared = await fixture.browser(kagi: isolated).profile.kagiToken
        XCTAssertNil(cleared)
    }

    func testSavedSectionsReopenIndependentlyWhileVisitsAggregate() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let sections = try ["one", "two"].map { try XCTUnwrap(URL(string: "https://example.test/page#\($0)")) }
        let imported = BookmarkFile.read(BookmarkFile.html(for:
            sections.map { Bookmark(title: "Section", url: $0) })).pages
        let added = try await browser.library.importBookmarks(imported)
        let duplicates = try await browser.library.importBookmarks(imported)
        XCTAssertEqual(added, 2)
        XCTAssertEqual(duplicates, 0)
        let exported = BookmarkFile.read(BookmarkFile.html(for: browser.profile.bookmarks)).pages
        XCTAssertEqual(exported.map(\.url), sections)
        for page in exported {
            browser.navigate(page.url.absoluteString, in: tab)
            XCTAssertEqual(tab.url, page.url)
            browser.library.toggleReadingList(for: tab)
            tab.host?.recordNavigation(of: tab, to: page.url, title: page.title, countsAsVisit: true)
        }
        XCTAssertEqual(browser.profile.history.map(\.visitCount), [2])
        XCTAssertEqual(browser.profile.readingList.map(\.url), Array(sections.reversed()))
        browser.library.toggleReadingList(for: tab)
        browser.library.toggleBookmark(for: tab)
        XCTAssertEqual(browser.profile.readingList.map(\.url), [sections[0]])
        XCTAssertEqual(browser.profile.bookmarks.map(\.url), [sections[0]])
        await browser.tabManager.noteLeaving().value
    }

    func testOnlyTheMainPageCanOfferABlockedPopUp() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let source = try XCTUnwrap(browser.tabManager.selectedTab)
        let local = try LocalPageFixture { path in
            let html = switch path {
            case "/": """
                <iframe sandbox="allow-scripts" src="/frame"></iframe>
                <script>
                  window.hasPopUpBridge = !!window.webkit?.messageHandlers?.xenonBlockedPopUp;
                  window.onload = () => window.open('/page-window');
                </script>
                """
            case "/frame": "<script>window.open('/frame-window')</script>"
            default: "<p>Next page</p>"
            }
            return ("text/html", Data(html.utf8))
        }
        let page = try local.url()
        let offered = expectation(description: "The first offered window belongs to the page")
        let observer = source.popUps.$blockedPopUps.compactMap(\.noticeID).first().sink { _ in offered.fulfill() }
        defer { observer.cancel() }
        await completedNavigation(of: source) { source.load(page); _ = source.displayWebView() }
        await fulfillment(of: [offered], timeout: 15)
        let exposed = try await source.displayWebView().evaluateJavaScript("window.hasPopUpBridge")
        XCTAssertEqual(exposed as? Bool, false, "Page scripts can call the blocked pop-up handler")
        XCTAssertEqual(local.count("/frame"), 1)
        XCTAssertEqual(source.popUps.blockedPopUps.recent.map(\.url), [try local.url("/page-window")])
        let next = try local.url("/next")
        await completedNavigation(of: source) { source.load(next) }
        XCTAssertTrue(source.popUps.blockedPopUps.recent.isEmpty)
        XCTAssertEqual(source.popUps.blockedPopUps.count, 0)
        XCTAssertNil(source.popUps.blockedPopUps.noticeID)
    }

    func testPageShowsTheDataAndBlobFramesItMakes() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let local = try LocalPageFixture { _ in ("text/html", Data(#"""
            <body><script>
            const heard = [], says = kind => `<script>parent.postMessage('${kind}', '*')<\/script>`;
            addEventListener('message', event => { heard.push(event.data); document.title = heard.sort().join(' '); });
            const show = address => Object.assign(document.body.appendChild(document.createElement('iframe')), address);
            show({src: 'data:text/html,' + encodeURIComponent(says('data'))});
            show({src: URL.createObjectURL(new Blob([says('blob')], {type: 'text/html'}))});
            show({srcdoc: says('srcdoc')});
            </script>
            """#.utf8)) }
        let page = try local.url()
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let view = tab.displayWebView()
        let heard = XCTKVOExpectation(keyPath: "title", object: view, expectedValue: "blob data srcdoc")
        guard await completedNavigation(of: tab, action: { tab.load(page) }) else { return }
        _ = await XCTWaiter().fulfillment(of: [heard], timeout: 15)
        XCTAssertEqual(view.title, "blob data srcdoc", "Frames whose scripts reached the page")
        XCTAssertEqual(tab.url, page)
    }

    func testPopUpRecoveryFollowsTheMainDocumentSandboxThroughHistory() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let tab = browser.tabManager.newTab(isPrivate: true)
        let local = try LocalPageFixture(contentSecurityPolicies: [
            "/blocked": "sandbox allow-scripts",
            "/inherited": "img-src 'self'; sandbox allow-scripts allow-popups",
            "/allowed": "sandbox allow-scripts allow-popups allow-popups-to-escape-sandbox"
        ]) { _ in
            ("text/html", Data("<script>window.attempted = window.open('/receipt') === null</script>".utf8))
        }
        let receipt = try local.url("/receipt")
        _ = tab.standIn
        for path in ["/blocked", "/inherited", "/ordinary", "/allowed"] {
            let page = try local.url(path)
            await completedNavigation(of: tab) { tab.load(page); _ = tab.displayWebView() }
            let attempted = try await tab.displayWebView().evaluateJavaScript("window.attempted")
            XCTAssertEqual(attempted as? Bool, true, path)
            let permitted = path == "/ordinary" || path == "/allowed"
            XCTAssertEqual(tab.popUps.blockedPopUps.recent.map(\.url), permitted ? [receipt] : [], path)
            XCTAssertEqual(tab.popUps.blockedPopUps.noticeID != nil, permitted, path)
        }
        XCTAssertEqual(tab.standIn.tallies[.popUpsBlocked], 2)
        let restricted = try XCTUnwrap(tab.navigationHistory(backwards: true).first { $0.url.path == "/inherited" })
        await completedNavigation(of: tab) { tab.go(to: restricted) }
        try await reportBlockedPopUp(in: tab.displayWebView())
        XCTAssertEqual(tab.url, restricted.url)
        XCTAssertEqual(tab.popUps.blockedPopUps.count, 0)
        await completedNavigation(of: tab) { tab.goForward() }
        try await reportBlockedPopUp(in: tab.displayWebView())
        XCTAssertEqual(tab.popUps.blockedPopUps.recent.first?.url, receipt)
    }

    private func observeNewWindow(in browser: BrowserStore, finished: XCTestExpectation,
                                  onOpen: ((BrowserTab) -> Void)? = nil) -> AnyCancellable {
        onNextChange(of: browser.tabManager.tabs) {
            // The child joins the window right after this, before its page can load.
            Task {
                guard let child = browser.tabManager.tabs.last else { return }
                let record = child.standIn.onNavigation
                child.standIn.onNavigation = { tab, url, title, counts in
                    record?(tab, url, title, counts)
                    finished.fulfill()
                }
                onOpen?(child)
            }
        }
    }

    func testChildWindowKeepsItsOpenersSandboxForPopUpRecovery() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let source = try XCTUnwrap(browser.tabManager.selectedTab)
        let local = try LocalPageFixture(contentSecurityPolicies: [
            "/inherited": "sandbox allow-scripts allow-popups",
            "/escaped": "sandbox allow-scripts allow-popups allow-popups-to-escape-sandbox"
        ]) { path in
            let html = path == "/child" ? "<script>window.open('/receipt')</script>" : "<p>Parent</p>"
            return ("text/html", Data(html.utf8))
        }
        let view = source.displayWebView()
        for path in ["/inherited", "/escaped"] {
            let page = try local.url(path)
            await completedNavigation(of: source) { source.load(page) }
            let opened = expectation(description: "The WebKit child committed its own response")
            let observer = observeNewWindow(in: browser, finished: opened)
            defer { observer.cancel() }
            view.configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
            _ = try await view.evaluateJavaScript("void window.open('/child')")
            await fulfillment(of: [opened], timeout: 15)
            let child = try XCTUnwrap(browser.tabManager.selectedTab)
            XCTAssertEqual(child.url, try local.url("/child"))
            XCTAssertEqual(child.popUps.blockedPopUps.recent.map(\.url.path), path == "/escaped" ? ["/receipt"] : [], path)
            browser.tabManager.close(child)
        }
    }

    func testSameHostPopUpIgnoresCaseWhenCheckingForApps() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let local = try LocalPageFixture { _ in ("text/html", Data("<p>Receipt</p>".utf8)) }
        let page = try XCTUnwrap(URL(string: local.url().absoluteString.replacingOccurrences(of: "127.0.0.1", with: "localhost")))
        let tab = browser.tabManager.newTab()
        await completedNavigation(of: tab) { tab.load(page); _ = tab.displayWebView() }
        // Preserve the spelling at the message boundary. new URL() would lowercase it first.
        try await reportBlockedPopUp("http://LocalHost:\(try XCTUnwrap(page.port))/receipt", in: tab.displayWebView())
        let link = try XCTUnwrap(tab.popUps.blockedPopUps.recent.first)
        XCTAssertEqual(link.url.host, "LocalHost")
        XCTAssertEqual(tab.loadedWebView?.url?.host, "localhost")
        tab.standIn.linkVerdict = { _ in
            XCTFail("A same-host link must stay in the browser without checking for an app")
            return .stay
        }
        let loaded = expectation(description: "Opened the receipt in a new tab")
        let observer = observeNewWindow(in: browser, finished: loaded)
        defer { observer.cancel() }
        let opened = await tab.popUps.openPopUp(link.id)
        XCTAssertTrue(opened)
        await fulfillment(of: [loaded], timeout: 15)
        XCTAssertEqual(local.count("/receipt"), 1)
        XCTAssertEqual(local.count("/"), 1)
    }

    func testPopUpOpenDiscardsALateAppReplyAfterNavigation() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let local = try LocalPageFixture(contentSecurityPolicies: ["/next": "sandbox allow-scripts"]) { path in
            let html = path == "/" ? "<script>window.open('https://receipt.test/')</script>" : "<p>Next</p>"
            return ("text/html", Data(html.utf8))
        }
        let page = try local.url(), next = try local.url("/next")
        await completedNavigation(of: tab) { tab.load(page); _ = tab.displayWebView() }
        let pending = try XCTUnwrap(tab.popUps.blockedPopUps.noticeID)
        tab.standIn.linkVerdict = { _ in .open(nil) }
        tab.standIn.handLink = { [weak tab] _, _ in
            if let tab { await self.completedNavigation(of: tab) { tab.load(next) } }
            return false
        }
        let opened = await tab.popUps.openPopUp(pending, fromNotice: true)
        XCTAssertEqual(tab.url, next)
        XCTAssertFalse(opened)
        XCTAssertTrue(browser.tabManager.selectedTab === tab)
        XCTAssertEqual(browser.tabManager.tabs.count, 1)
    }

    func testPopUpOpenDiscardsALateAppReplyAfterAPrivateLock() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        fixture.defaults.set(true, forKey: PrivacyController.privateLockKey)
        let browser = await fixture.browser(authenticateOwner: { _ in true })
        await browser.privacy.prepareContentRules()
        let tab = browser.tabManager.newTab(isPrivate: true)
        let local = try LocalPageFixture { _ in
            ("text/html", Data("<script>window.open('https://receipt.test/')</script>".utf8))
        }
        let page = try local.url()
        await completedNavigation(of: tab) { tab.load(page); _ = tab.displayWebView() }
        let pending = try XCTUnwrap(tab.popUps.blockedPopUps.noticeID)
        let tabs = browser.tabManager.tabs.map(\.id)
        tab.standIn.linkVerdict = { _ in .open(nil) }
        tab.standIn.handLink = { [weak browser] _, _ in
            browser?.noteBackgrounding()
            browser?.returnToForeground()
            await browser?.privacy.unlockPrivate()
            return false
        }
        let opened = await tab.popUps.openPopUp(pending, fromNotice: true)
        XCTAssertFalse(browser.privacy.isLocked(tab), "The owner is back before the app answers")
        XCTAssertFalse(opened)
        XCTAssertEqual(browser.tabManager.tabs.map(\.id), tabs)
    }

    func testMutedPopUpsKeepTheLatestDestinationsWithoutPublishingANotice() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let source = try XCTUnwrap(browser.tabManager.selectedTab)
        let local = try LocalPageFixture { _ in
            ("text/html", Data("<script>for (let i = 1; i <= 51; i++) window.open('/' + i)</script>".utf8))
        }
        let page = try local.url()
        browser.privacy.updateSite(for: page) { $0.popUpBanners = false }
        let recorded = expectation(description: "All blocked attempts were counted")
        let observer = source.popUps.$blockedPopUps.first { $0.count == 51 }.sink { _ in recorded.fulfill() }
        defer { observer.cancel() }
        await completedNavigation(of: source) { source.load(page); _ = source.displayWebView() }
        await fulfillment(of: [recorded], timeout: 15)
        XCTAssertNil(source.popUps.blockedPopUps.noticeID)
        XCTAssertEqual(source.popUps.blockedPopUps.recent.map(\.url.path), (2...51).reversed().map { "/\($0)" })
        XCTAssertTrue(browser.tabManager.selectedTab === source)
    }

    func testSignInWindowCanMessageItsOpenerAcrossATrackedRedirect() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let source = try XCTUnwrap(browser.tabManager.selectedTab)
        let callback = try LocalPageFixture { _ in ("text/html", Data("<title>Signed in</title>".utf8)) }
        let final = try callback.url("/return?utm_source=provider").absoluteString
            .replacingOccurrences(of: "127.0.0.1", with: "localhost")
        let destination = try XCTUnwrap(URL(string: final))
        let start = "/authorize?utm_source=store"
        let local = try LocalPageFixture(redirects: [start: destination, "/authorize": destination]) { _ in
            ("text/html", Data("<script>onmessage = event => document.title = event.data</script>".utf8))
        }
        let page = try local.url()
        let view = source.displayWebView()
        await completedNavigation(of: source) { source.load(page) }
        view.configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
        let opened = expectation(description: "The provider returned to the callback")
        let observer = observeNewWindow(in: browser, finished: opened)
        defer { observer.cancel() }
        _ = try await view.evaluateJavaScript("void window.open('\(start)')")
        await fulfillment(of: [opened], timeout: 15)
        let child = try XCTUnwrap(browser.tabManager.selectedTab?.loadedWebView)
        let connected = try await child.evaluateJavaScript("window.opener !== null")
        XCTAssertEqual(connected as? Bool, true, "The sign-in window lost its opener")
        XCTAssertEqual(local.count(start), 1)
        XCTAssertEqual(child.url, destination)
        guard connected as? Bool == true else { return }
        let received = expectation(description: "The opener received the sign-in message")
        let title = source.$title.first { $0 == "Authorized" }.sink { _ in received.fulfill() }
        defer { title.cancel() }
        _ = try await child.evaluateJavaScript("window.opener.postMessage('Authorized', '*')")
        await fulfillment(of: [received], timeout: 15)
    }

    func testTappedNewWindowOffersAndLoadsTheCleanLink() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        var offered: [URL] = []
        let browser = await fixture.browser(handLink: { url, _ in offered.append(url); return false })
        browser.profile.linkRules.otherSites = .allow
        await browser.privacy.prepareContentRules()
        let source = try XCTUnwrap(browser.tabManager.selectedTab)
        let local = try LocalPageFixture { _ in ("text/html", Data("<p>Article</p>".utf8)) }
        let page = try local.url()
        let clean = try local.url("/article?q=swift").absoluteString.replacingOccurrences(of: "127.0.0.1", with: "localhost")
        let view = source.displayWebView()
        await completedNavigation(of: source) { source.load(page) }
        view.configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
        let opened = expectation(description: "The link stayed in a new tab")
        let observer = observeNewWindow(in: browser, finished: opened)
        defer { observer.cancel() }
        _ = try await view.evaluateJavaScript("""
            const link = document.createElement('a');
            link.href = '\(clean)&utm_source=mail';
            link.target = '_blank';
            document.body.append(link);
            link.click();
            """)
        await fulfillment(of: [opened], timeout: 15)
        XCTAssertEqual(offered.map(\.absoluteString), [clean])
        XCTAssertEqual(browser.tabManager.selectedTab?.url?.absoluteString, clean)
        XCTAssertEqual(local.count("/article?q=swift&utm_source=mail"), 0)
    }

    func testNewWindowSubmitsTheOriginalFormOnce() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let action = "/receipt?utm_source=form"
        let local = try LocalPageFixture { path in
            let form = """
            <form method="post" action="\(action)" target="_blank">
            <input name="note" value="one+two"></form>
            """
            return ("text/html", Data((path == action ? "<!doctype html><title>Receipt</title><p>Saved</p>" : form).utf8))
        }
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        browser.tabManager.newGroup(named: "Source")
        let source = try XCTUnwrap(browser.tabManager.selectedTab)
        let url = try local.url()
        await completedNavigation(of: source) { source.load(url); _ = source.displayWebView() }
        let view = try XCTUnwrap(source.loadedWebView)
        view.uiDelegate?.webViewDidClose?(view)
        XCTAssertTrue(browser.tabManager.selectedTab === source)
        let previous = browser.tabManager.newTab(select: false, url: try local.url("/previous"))
        browser.tabManager.close(previous)
        // The ordinary close successor is deliberately not the opener.
        browser.tabManager.newTab(select: false, url: try local.url("/other"))
        view.configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
        let opened = expectation(description: "The new tab finished loading")
        let titled = expectation(description: "WebKit published the receipt title")
        var titleObserver: AnyCancellable?
        let observer = observeNewWindow(in: browser, finished: opened) { child in
            titleObserver = child.$title.first { $0 == "Receipt" }.sink { _ in titled.fulfill() }
            _ = child.displayWebView()
        }
        defer { observer.cancel(); titleObserver?.cancel() }
        _ = try await view.evaluateJavaScript("document.forms[0].submit()")
        await fulfillment(of: [opened, titled], timeout: 15)
        XCTAssertEqual(local.submissions(action), ["POST note=one%2Btwo"])
        XCTAssertEqual(browser.tabManager.selectedTab?.title, "Receipt")
        XCTAssertEqual(browser.tabManager.selectedTab?.group, source.group)
        XCTAssertTrue(source.loadedWebView === view)
        let receipt = try XCTUnwrap(browser.tabManager.selectedTab)
        await browser.tabManager.noteLeaving().value
        let restored = await fixture.browser()
        XCTAssertEqual(restored.profile.history.first?.url, receipt.url)
        XCTAssertEqual(restored.tabManager.selectedTab?.url, receipt.url)
        let restoredView = try XCTUnwrap(restored.tabManager.selectedTab?.displayWebView())
        restoredView.uiDelegate?.webViewDidClose?(restoredView)
        XCTAssertEqual(restored.tabManager.selectedTab?.url, receipt.url)

        let closed = expectation(description: "WebKit closed the receipt")
        let removal = onNextChange(of: browser.tabManager.tabs) { closed.fulfill() }
        defer { removal.cancel() }
        _ = try await receipt.displayWebView().evaluateJavaScript("window.close()")
        await fulfillment(of: [closed], timeout: 15)
        XCTAssertTrue(browser.tabManager.selectedTab === source)
        XCTAssertEqual(browser.tabManager.undoTabs.map(\.id), [previous.id])
        XCTAssertEqual(browser.tabManager.recentlyClosed.map(\.id), [previous.id])
    }

    func testPrivateCompanionWindowKeepsItsStoreAndLeavesTheFrontPageAlone() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let primary = try XCTUnwrap(browser.tabManager.selectedTab)
        let source = browser.tabManager.newTab(isPrivate: true, select: false)
        browser.tabManager.openInSplitView(source)
        let local = try LocalPageFixture { _ in ("text/html", Data("<title>Companion</title>".utf8)) }
        let page = try local.url()
        await completedNavigation(of: source) { source.load(page); _ = source.displayWebView() }
        let configuration = try XCTUnwrap(source.loadedWebView?.configuration)
        let child = try XCTUnwrap(source.host?.openWindow(configuration, url: try local.url("/link"), prompt: nil, from: source))
        let window = try XCTUnwrap(browser.tabManager.splitTab)
        XCTAssertTrue(window.isPrivate)
        XCTAssertTrue(window.displayWebView() === child)
        XCTAssertTrue(child.configuration.websiteDataStore === configuration.websiteDataStore)
        XCTAssertFalse(child.configuration.userContentController === source.loadedWebView?.configuration.userContentController)
        XCTAssertTrue(browser.tabManager.selectedTab === primary)
        await completedNavigation(of: window) { window.load(page) }
        browser.tabManager.openInSplitView(source)
        NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        XCTAssertNil(window.loadedWebView)
        browser.tabManager.openInSplitView(window)
        await completedNavigation(of: window) { _ = window.displayWebView() }
        let restored = try XCTUnwrap(window.loadedWebView)
        XCTAssertTrue(restored.configuration.websiteDataStore === configuration.websiteDataStore,
                      "Restoring a private popup must keep the opener's ephemeral store")
        restored.uiDelegate?.webViewDidClose?(restored)
        XCTAssertTrue(browser.tabManager.splitTab === source)
        XCTAssertTrue(browser.tabManager.selectedTab === primary)
        let orphan = try XCTUnwrap(source.host?.openWindow(configuration, url: page, prompt: nil, from: source))
        browser.tabManager.close(source)
        XCTAssertNil(source.host?.openWindow(configuration, url: page, prompt: nil, from: source))
        XCTAssertTrue(browser.tabManager.splitTab?.loadedWebView === orphan)
        orphan.uiDelegate?.webViewDidClose?(orphan)
        XCTAssertNil(browser.tabManager.splitTab)
        XCTAssertTrue(browser.profile.history.isEmpty)
    }

    func testWindowClosedInAParkedProfileStaysClosedAfterRelaunch() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let tabs = browser.tabManager
        let source = try XCTUnwrap(tabs.selectedTab)
        let receipt = try XCTUnwrap(URL(string: "https://shop.example/receipt"))
        let child = try XCTUnwrap(source.host?.openWindow(source.displayWebView().configuration,
                                                         url: receipt, prompt: nil, from: source))
        await tabs.noteLeaving().value
        let before = try fixture.read([BrowserFixture.Tab].self, key: browser.session.tabs)
        XCTAssertEqual(before.first { $0.selected == true }?.url, receipt)
        let parked = try XCTUnwrap(browser.profile.detach(sceneID: "single"))
        child.uiDelegate?.webViewDidClose?(child)
        XCTAssertTrue(tabs.selectedTab === source)
        XCTAssertEqual(tabs.tabs.count, 1)
        parked.resumeWorkspace()
        await tabs.noteLeaving().value
        let restored = await fixture.browser()
        XCTAssertEqual(restored.tabManager.tabs.count, 1)
        XCTAssertNil(restored.tabManager.selectedTab?.url)
    }

    func testWindowCloseRequiresTheLiveChildAndKeepsBackgroundFocus() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let source = try XCTUnwrap(browser.tabManager.selectedTab)
        let view = source.displayWebView()
        let url = try XCTUnwrap(URL(string: "about:blank#child"))
        let child = try XCTUnwrap(source.host?.openWindow(view.configuration, url: url, prompt: nil, from: source))
        let window = try XCTUnwrap(browser.tabManager.selectedTab)
        child.uiDelegate?.webViewDidClose?(view)
        XCTAssertTrue(browser.tabManager.selectedTab === window)
        let front = browser.tabManager.newTab()
        var impacts: [BrowserHaptics.Impact] = []
        browser.haptics.output = { impacts.append($0) }
        child.uiDelegate?.webViewDidClose?(child)
        XCTAssertEqual(browser.tabManager.tabCloseEvents, 0)
        XCTAssertEqual(browser.tabManager.tabs.map(\.id), [source.id, front.id])
        XCTAssertTrue(browser.tabManager.selectedTab === front)

        browser.tabManager.select(source)
        let orphan = try XCTUnwrap(source.host?.openWindow(view.configuration, url: url, prompt: nil, from: source))
        browser.tabManager.close(source)
        child.uiDelegate?.webViewDidClose?(child)
        XCTAssertTrue(browser.tabManager.selectedTab?.loadedWebView === orphan)
        orphan.uiDelegate?.webViewDidClose?(orphan)
        XCTAssertTrue(browser.tabManager.selectedTab === front)
        XCTAssertEqual(browser.tabManager.tabs.map(\.id), [front.id])
        XCTAssertEqual(impacts.map(\.style), [.soft], "Only the user closing the opener should play")
    }

    func testBackClosesALinkedTabIntoItsSourceOnlyAfterItsOwnHistory() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let local = try LocalPageFixture { path in ("text/html", Data("<title>\(path)</title>".utf8)) }
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let source = try XCTUnwrap(browser.tabManager.selectedTab)
        let results = try local.url("/results")
        await completedNavigation(of: source) { source.load(results); _ = source.displayWebView() }
        let sourceView = try XCTUnwrap(source.loadedWebView)
        source.host?.openInBackground(try local.url("/landing"), from: source)
        let linked = try XCTUnwrap(browser.tabManager.tabs.last)
        XCTAssertTrue(browser.tabManager.selectedTab === source, "A background link stays in the background")
        XCTAssertFalse(browser.tabManager.canGoBack(source), "A tab nothing opened has nowhere to go back to")
        // Switching and reordering leave the source by identity; its neighbour is never chosen.
        let neighbour = browser.tabManager.newTab(url: try local.url("/landing"))
        XCTAssertTrue(browser.tabManager.reorder(neighbour.id, onto: source.id))
        browser.tabManager.select(linked)
        await completedNavigation(of: linked) { _ = linked.displayWebView() }
        let next = try local.url("/next")
        await completedNavigation(of: linked) { linked.load(next) }
        let returned = expectation(description: "Back returned to the landing page")
        let observer = linked.$canGoBack.first { !$0 }.sink { _ in returned.fulfill() }
        defer { observer.cancel() }
        XCTAssertTrue(linked.canGoBack)
        browser.tabManager.goBack(from: linked)
        await fulfillment(of: [returned], timeout: 15)
        XCTAssertTrue(browser.tabManager.tabs.contains { $0 === linked }, "History comes before closing")
        XCTAssertTrue(browser.tabManager.canGoBack(linked))

        browser.tabManager.goBack(from: linked)
        XCTAssertFalse(browser.tabManager.tabs.contains { $0 === linked })
        XCTAssertTrue(browser.tabManager.selectedTab === source)
        XCTAssertTrue(source.loadedWebView === sourceView, "The source keeps its page")
        XCTAssertEqual(browser.tabManager.undoTabs.map(\.id), [linked.id], "Back closes like the Close button")
        XCTAssertEqual(browser.tabManager.tabCloseEvents, 1)
    }

    func testBackHasNoSourceForScriptsClosedSourcesPinsLocksOrOtherGroups() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser { _ in false }
        let source = try XCTUnwrap(browser.tabManager.selectedTab)
        let view = source.displayWebView()
        let script = try XCTUnwrap(source.host?.openWindow(view.configuration, url: try XCTUnwrap(URL(string: "about:blank#w")), prompt: nil, from: source))
        let window = try XCTUnwrap(browser.tabManager.tabs.first { $0.loadedWebView === script })
        XCTAssertFalse(browser.tabManager.canGoBack(window), "A script's window never closes into its opener")

        let page = try XCTUnwrap(URL(string: "https://example.com/result"))
        source.host?.openInBackground(page, from: source)
        let pinned = try XCTUnwrap(browser.tabManager.tabs.last)
        browser.tabManager.togglePin(pinned)
        XCTAssertFalse(browser.tabManager.canGoBack(pinned))
        browser.tabManager.goBack(from: pinned)
        XCTAssertTrue(browser.tabManager.tabs.contains { $0 === pinned })

        source.host?.openInBackground(page, from: source)
        let moved = try XCTUnwrap(browser.tabManager.tabs.last)
        browser.tabManager.newGroup(named: "Elsewhere")
        browser.tabManager.move([moved.id], toGroup: browser.tabManager.currentGroup)
        XCTAssertFalse(browser.tabManager.canGoBack(moved), "A tab moved to another group has no source there")

        source.host?.openInBackground(page, from: source)
        let orphan = try XCTUnwrap(browser.tabManager.tabs.last)
        browser.tabManager.select(orphan)
        browser.tabManager.close(source)
        XCTAssertFalse(browser.tabManager.canGoBack(orphan))
        browser.tabManager.goBack(from: orphan)
        XCTAssertTrue(browser.tabManager.selectedTab === orphan, "With its source gone the tab stays open")

        let privateSource = browser.tabManager.newTab(isPrivate: true)
        privateSource.host?.openInBackground(page, from: privateSource)
        let privateLink = try XCTUnwrap(browser.tabManager.tabs.last)
        XCTAssertTrue(privateLink.isPrivate)
        XCTAssertTrue(browser.tabManager.canGoBack(privateLink))
        await browser.privacy.setPrivateLock(true)
        browser.noteBackgrounding()
        browser.returnToForeground()
        XCTAssertTrue(browser.privacy.isLocked(privateSource))
        XCTAssertFalse(browser.tabManager.canGoBack(privateLink), "A locked tab is no way back")
    }

    func testBackFromALinkedTabInASplitPaneNeverShowsItsSourceTwice() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let source = try XCTUnwrap(browser.tabManager.selectedTab)
        let page = try XCTUnwrap(URL(string: "https://example.com/result"))
        source.host?.openInBackground(page, from: source)
        let beside = try XCTUnwrap(browser.tabManager.tabs.last)
        browser.tabManager.openInSplitView(beside)
        browser.tabManager.goBack(from: beside)
        XCTAssertTrue(browser.tabManager.selectedTab === source)
        XCTAssertNil(browser.tabManager.splitTab, "The source already shows in the other pane")

        source.host?.openInBackground(page, from: source)
        let linked = try XCTUnwrap(browser.tabManager.tabs.last)
        let other = browser.tabManager.newTab()
        browser.tabManager.openInSplitView(linked)
        browser.tabManager.goBack(from: linked)
        XCTAssertTrue(browser.tabManager.selectedTab === other, "The other pane keeps its tab")
        XCTAssertTrue(browser.tabManager.splitTab === source, "The source takes the closed tab's pane")
    }

    func testChildCallbackStaysLiveButOutOfSavedBrowsingData() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let local = try LocalPageFixture { path in
            ("text/html", Data("<title>\(path)</title><p>Finished</p>".utf8))
        }
        let clock = CoverClock(expected: nil)
        let browser = fixture.launch(clock: clock)
        await browser.tabManager.finishRestoration()
        await browser.privacy.prepareContentRules()
        let source = try XCTUnwrap(browser.tabManager.selectedTab)
        let page = try local.url("/article?code=ordinary")
        await completedNavigation(of: source) { source.load(page); _ = source.displayWebView() }
        let callback = try local.url("/return?state=local&code=fixture-result&utm_source=login")
        let view = try XCTUnwrap(source.host?.openWindow(source.displayWebView().configuration, url: callback, prompt: nil, from: source))
        let child = try XCTUnwrap(browser.tabManager.selectedTab)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        window.rootViewController?.view = view
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        await completedNavigation(of: child) { child.load(callback) }
        let location = try await view.evaluateJavaScript("location.href")
        XCTAssertEqual(location as? String, callback.absoluteString)
        let preview: UIImage? = await withCheckedContinuation { continuation in
            child.snapshots.capturePagePreview { continuation.resume(returning: $0) }
        }
        XCTAssertNil(preview)
        func checkSavedPages() async throws {
            await browser.tabManager.noteLeaving().value
            XCTAssertEqual(browser.profile.history.map(\.url), [page])
            let saved = try fixture.read([BrowserFixture.Tab].self, key: "browser.session.v1")
            XCTAssertEqual(saved.map(\.url), [page])
            let restored = await fixture.browser()
            XCTAssertEqual(restored.tabManager.tabs.map(\.url), [page])
            XCTAssertEqual(restored.profile.history.map(\.url), [page])
            XCTAssertTrue(restored.tabManager.recentlyClosed.isEmpty)
            XCTAssertTrue(browser.tabManager.undoTabs.isEmpty)
            XCTAssertNil(fixture.defaults.data(forKey: "browser.launchPicture.v1"))
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.directory.appending(path: "LaunchPicture.jpg").path))
        }
        try await checkSavedPages()
        // Removing the result from the address does not replace the callback document or its title.
        let clean = try local.url("/return")
        try await move(child, on: clock, "history.replaceState(null, '', '/return')")
        XCTAssertEqual(child.url, clean)
        await completedNavigation(of: child) { clock.advance() }
        try await checkSavedPages()
        view.uiDelegate?.webViewDidClose?(view)
        XCTAssertTrue(browser.tabManager.selectedTab === source)
        try await checkSavedPages()
    }

    func testManualCloseOmitsOnlyTheCallbackChild() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let source = try XCTUnwrap(browser.tabManager.selectedTab)
        let page = try XCTUnwrap(URL(string: "https://example.test/receipt"))
        let configuration = source.displayWebView().configuration
        _ = try XCTUnwrap(source.host?.openWindow(configuration, url: page, prompt: nil, from: source))
        let receipt = try XCTUnwrap(browser.tabManager.selectedTab)
        let callback = try XCTUnwrap(URL(string: "https://example.test/return#access_token=fixture-result"))
        _ = try XCTUnwrap(receipt.host?.openWindow(receipt.displayWebView().configuration, url: callback, prompt: nil, from: receipt))
        let child = try XCTUnwrap(browser.tabManager.selectedTab)
        XCTAssertEqual(child.url, callback)
        await browser.tabManager.noteLeaving().value
        let restoredPages = await fixture.browser().tabManager.tabs.compactMap(\.url)
        XCTAssertEqual(restoredPages, [page])
        browser.tabManager.close([receipt.id, child.id])
        XCTAssertEqual(browser.tabManager.undoTabs.map(\.url), [page])
        XCTAssertEqual(browser.tabManager.recentlyClosed.map(\.url), [page])
    }
}
#endif
