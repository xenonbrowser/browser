#if !SWIFT_PACKAGE && os(iOS)
import Foundation
import UIKit
import WebKit
import XCTest
@testable import Xenon
import XenonCore

extension BrowserSessionTests {
    func testARestartKeepsBackForwardAndTheScrollPosition() async throws {
        let site = try backForwardSite()
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let screen = try hosting(UIViewController())
        defer { screen.isHidden = true; screen.rootViewController = nil }
        let tab = try await openThreePages(of: site, in: browser, on: screen)
        let view = try XCTUnwrap(tab.loadedWebView)
        view.scrollView.contentOffset.y = 900
        await browser.tabManager.noteLeaving().value

        let relaunched = await fixture.browser()
        await relaunched.privacy.prepareContentRules()
        let restored = try XCTUnwrap(relaunched.tabManager.selectedTab)
        try await assertBackAndForward(in: restored, of: relaunched, site: site, on: screen) { view in
            try await self.rendered("the saved scroll position") { abs(view.scrollView.contentOffset.y - 900) < 2 }
        }
    }

    /// WebKit wrote 900 into the list when the page was left, and nothing since.
    func testARestartKeepsAPageThatWasScrolledBackToItsTop() async throws {
        let site = try backForwardSite()
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let screen = try hosting(UIViewController())
        defer { screen.isHidden = true; screen.rootViewController = nil }
        let tab = try await openThreePages(of: site, in: browser, on: screen)
        let view = try XCTUnwrap(tab.loadedWebView)
        // The page scrolls itself, so WebKit knows the position when the page is left.
        _ = try await view.callAsyncJavaScript("scrollTo(0, 900)", arguments: [:], in: nil, contentWorld: .page)
        // The script answers before the scroll view moves, and a page left in between is saved at its old position.
        try await rendered("the page's own scroll") { abs(view.scrollView.contentOffset.y - 900) < 2 }
        guard await completedNavigation(of: tab, action: { tab.goBack() }),
              await completedNavigation(of: tab, action: { tab.goForward() }) else { return }
        try await rendered("the page back where it was left") { abs(view.scrollView.contentOffset.y - 900) < 2 }
        view.scrollView.contentOffset.y = -view.scrollView.contentInset.top
        await browser.tabManager.noteLeaving().value

        let relaunched = await fixture.browser()
        await relaunched.privacy.prepareContentRules()
        let restored = try XCTUnwrap(relaunched.tabManager.selectedTab)
        guard await completedNavigation(of: restored, action: { self.show(restored, on: screen) }) else { return }
        try await rendered("the restored page") { restored.snapshots.hasDrawn }
        let page = try XCTUnwrap(restored.loadedWebView)
        for _ in 0..<3 {
            await withCheckedContinuation { drawn in page.afterDrawnFrame { _ in drawn.resume() } }
        }
        XCTAssertEqual(page.scrollView.contentOffset.y, -page.scrollView.contentInset.top, accuracy: 2)
    }

    func testUndoCloseAndRecentlyClosedKeepBackAndForward() async throws {
        for undo in [true, false] {
            let site = try backForwardSite()
            let fixture = try BrowserFixture()
            defer { fixture.remove() }
            let browser = await fixture.browser()
            await browser.privacy.prepareContentRules()
            let screen = try hosting(UIViewController())
            defer { screen.isHidden = true; screen.rootViewController = nil }
            let tab = try await openThreePages(of: site, in: browser, on: screen)
            browser.tabManager.close(tab)
            if undo {
                browser.tabManager.undoClose()
            } else {
                browser.tabManager.dismissUndo()
                browser.tabManager.reopen(try XCTUnwrap(browser.tabManager.recentlyClosed.first))
            }
            let reopened = try XCTUnwrap(browser.tabManager.selectedTab)
            XCTAssertFalse(reopened === tab)
            try await assertBackAndForward(in: reopened, of: browser, site: site, on: screen)
            await browser.tabManager.noteLeaving().value
        }
    }

    func testNoFileKeepsAPrivateTabASentFormOrASignInReply() async throws {
        let site = try LocalPageFixture { path in
            // The next page's referrer still names the reply that this one replaces.
            let html = path.hasPrefix("/replaced") ? "<meta name='referrer' content='unsafe-url'><script>onload = () => location.replace('/after')</script>"
                : path == "/framed" ? "<iframe name='inner'></iframe><form method='post' action='/sent' target='inner'><input name='word' value='SECRET'></form>"
                : "<form method='post' action='/sent'><input name='word' value='SECRET'></form><input type='password'>"
            return ("text/html", Data("<title>\(path)</title>\(html)".utf8))
        }
        let (fixture, browser, screen) = try await backForwardWindow()
        let reply = "/callback?code=SECRET"
        func visit(_ paths: [String], isPrivate: Bool = false, sendingForm: Bool = false) async throws -> BrowserTab {
            let tab = browser.tabManager.newTab(isPrivate: isPrivate, url: try site.url(paths[0]))
            await completedNavigation(of: tab) { self.show(tab, on: screen) }
            for path in paths.dropFirst() { try await completedNavigation(of: tab) { tab.load(try site.url(path)) } }
            return tab
        }
        let ordinary = try await visit(["/one"])
        let password = try XCTUnwrap(ordinary.loadedWebView)
        _ = try await password.evaluateJavaScript("document.querySelector('[type=password]').value = 'SECRET'; 0")
        try await completedNavigation(of: ordinary) { ordinary.load(try site.url("/two")) }
        let secret = try await visit(["/one", "/two"], isPrivate: true)
        let callback = try await visit(["/one", reply, "/two"])
        let replaced = try await visit(["/one", "/replaced?code=SECRET"])
        try await rendered("the page after the sign-in reply") { replaced.url?.path == "/after" && replaced.finished }
        let form = try await visit(["/one"])
        await completedNavigation(of: form) {
            form.loadedWebView?.evaluateJavaScript("document.forms[0].submit()", completionHandler: nil)
        }
        let framed = try await visit(["/framed"])
        let frameView = try XCTUnwrap(framed.loadedWebView)
        _ = try await frameView.evaluateJavaScript("document.forms[0].submit(); 0")
        try await rendered("the form in the frame") { site.count("/sent") == 2 }

        func assertOnlyTheOrdinaryTabHasAFile(line: UInt = #line) async throws {
            await browser.tabManager.noteLeaving().value
            XCTAssertTrue(hasHistoryFile(ordinary, in: fixture), line: line)
            for tab in [secret, callback, replaced, form, framed] {
                XCTAssertFalse(hasHistoryFile(tab, in: fixture), tab.url?.path ?? "", line: line)
            }
            for file in try FileManager.default.contentsOfDirectory(at: historyFolder(of: fixture), includingPropertiesForKeys: nil) {
                let text = try Data(contentsOf: file).filter { $0 != 0 }
                XCTAssertNil(text.range(of: Data("SECRET".utf8)), line: line)
            }
        }
        try await assertOnlyTheOrdinaryTabHasAFile()
        // The next page still has the sent form behind it.
        for tab in [form, framed] { try await completedNavigation(of: tab) { tab.load(try site.url("/two")) } }
        try await assertOnlyTheOrdinaryTabHasAFile()
        XCTAssertEqual(site.count("/sent"), 2)
    }

    func testReopeningATabNeverSendsItsFormAgain() async throws {
        let site = try formSite()
        for later in [false, true] {
            let (_, browser, screen) = try await backForwardWindow()
            let tab = browser.tabManager.newTab(url: try site.url("/page"))
            await completedNavigation(of: tab) { self.show(tab, on: screen) }
            let before = posts(to: site)
            await completedNavigation(of: tab) {
                tab.loadedWebView?.evaluateJavaScript("document.forms[0].submit()", completionHandler: nil)
            }
            if later { try await completedNavigation(of: tab) { tab.load(try site.url("/later")) } }
            XCTAssertEqual(posts(to: site), before + 1)
            browser.tabManager.close(tab)
            browser.tabManager.undoClose()
            let reopened = try XCTUnwrap(browser.tabManager.selectedTab)
            guard await completedNavigation(of: reopened, action: { self.show(reopened, on: screen) }) else { return }
            XCTAssertEqual(reopened.url?.path, later ? "/later" : "/sent")
            // With a page after the form's answer, Back could reach that answer.
            if reopened.canGoBack { await completedNavigation(of: reopened) { reopened.goBack() } }
            XCTAssertEqual(posts(to: site), before + 1, later ? "Back sent the form again" : "Reopening sent the form again")
            await browser.tabManager.noteLeaving().value
        }
    }

    func testBackAndForwardInAnUnloadedTabNeverSendAFormAgain() async throws {
        let site = try formSite()
        let (_, browser, screen) = try await backForwardWindow()
        let tab = try await unloadedTab(sendingAFormTo: site, in: browser, on: screen)
        func assertEnded(line: UInt = #line) {
            XCTAssertEqual(tab.pageError?.kind, .crashed, line: line)
            XCTAssertEqual(tab.url?.path, "/sent", line: line)
            XCTAssertEqual(posts(to: site), 1, "The form was sent again", line: line)
        }
        await failing(tab) { tab.goBack() }
        assertEnded()
        XCTAssertTrue(tab.canGoForward, "The page after the form's answer is ahead")
        guard await completedNavigation(of: tab, action: { tab.goBack() }) else { return }
        XCTAssertEqual(tab.url?.path, "/page", "Another Back opens the page before the form's answer")
        await failing(tab) { tab.goForward() }
        assertEnded()
        // WebKit goes back to the page under the error once its process hears the refusal.
        let view = try XCTUnwrap(tab.loadedWebView)
        try await rendered("WebKit is back at the page") { view.backForwardList.currentItem?.url.path == "/page" }
        tab.goBack()
        XCTAssertNil(tab.pageError)
        XCTAssertEqual(tab.url?.path, "/page")
        XCTAssertFalse(view.isLoading, "The page is still there, so nothing loads")
        await failing(tab) { tab.goForward() }
        assertEnded()
        guard await completedNavigation(of: tab, action: { tab.goForward() }) else { return }
        XCTAssertEqual(tab.url?.path, "/later", "Another Forward opens the page after it")
        XCTAssertEqual(posts(to: site), 1)
        await browser.tabManager.noteLeaving().value
    }

    func testADropOnTheWayBackKeepsThePagesAhead() async throws {
        let site = try HeldSite()
        let (_, browser, screen) = try await backForwardWindow()
        let tab = try await openThreePages(of: site.pages, in: browser, on: screen)
        func display() {
            browser.tabManager.select(tab)
            show(tab, on: screen)
            browser.returnToForeground()
        }
        // A tab that gave up its web view asks the server for the pages behind it.
        tab.evictPage()
        guard await completedNavigation(of: tab, action: display) else { return }
        guard try await completedNavigation(of: tab, action: {}, during: {
            try await loseConnection(of: tab, to: "/two", on: site) { tab.goBack() }
        }) else { return }
        XCTAssertEqual(tab.url?.path, "/two")
        XCTAssertEqual(site.pages.count("/two"), 3, "The step back was asked for once more")
        var list = try XCTUnwrap(tab.loadedWebView).backForwardList
        XCTAssertEqual(list.backList.map(\.url.path), ["/one"])
        XCTAssertEqual(list.forwardList.map(\.url.path), ["/three"])

        tab.evictPage()
        guard await completedNavigation(of: tab, action: display) else { return }
        try await loseConnection(of: tab, to: "/one", on: site) {
            tab.goBack()
            browser.tabManager.newTab()
        }
        XCTAssertTrue(tab.holdsLoad, "A hidden tab waits to be shown")
        guard await completedNavigation(of: tab, action: display) else { return }
        list = try XCTUnwrap(tab.loadedWebView).backForwardList
        XCTAssertEqual(list.currentItem?.url.path, "/one")
        XCTAssertEqual(list.backList.map(\.url.path), [])
        XCTAssertEqual(list.forwardList.map(\.url.path), ["/two", "/three"])

        // The failure page's retry is the same step.
        tab.evictPage()
        guard await completedNavigation(of: tab, action: display) else { return }
        try await loseConnection(of: tab, to: "/two", on: site, as: .notConnectedToInternet) { tab.goForward() }
        XCTAssertEqual(tab.pageError?.kind, .offline)
        guard await completedNavigation(of: tab, action: {
            browser.noteBackgrounding()
            browser.returnToForeground()
        }) else { return }
        list = try XCTUnwrap(tab.loadedWebView).backForwardList
        XCTAssertEqual(list.currentItem?.url.path, "/two")
        XCTAssertEqual(list.backList.map(\.url.path), ["/one"])
        XCTAssertEqual(list.forwardList.map(\.url.path), ["/three"])
        await browser.tabManager.noteLeaving().value
    }

    func testAnUnloadedTabWithASentFormStillSendsWhatThePersonAsksFor() async throws {
        let site = try formSite()
        let (_, browser, screen) = try await backForwardWindow()
        let tab = try await unloadedTab(sendingAFormTo: site, in: browser, on: screen)
        let view = try XCTUnwrap(tab.loadedWebView)
        guard await completedNavigation(of: tab, action: { view.evaluateJavaScript("document.forms[0].submit()", completionHandler: nil) }) else { return }
        XCTAssertNil(tab.pageError)
        XCTAssertEqual(posts(to: site), 2, "A new form is sent")
        tab.reload()
        let question = try XCTUnwrap(tab.formReload)
        guard await completedNavigation(of: tab, action: { tab.answerFormReload(question, send: true) }) else { return }
        XCTAssertNil(tab.pageError)
        XCTAssertEqual(posts(to: site), 3, "Send Again sends it")
        await browser.tabManager.noteLeaving().value
    }

    func testEveryRemovalDeletesTheFileAndLeavingDoesNotWriteItAgain() async throws {
        let site = try backForwardSite()
        let removals: [(String, (BrowserStore, BrowserTab) async throws -> Void)] = [
            ("history", { browser, _ in browser.library.clearHistory() }),
            ("a range of history", { browser, _ in browser.library.clearHistory(in: Date.now.addingTimeInterval(-60)..<Date.distantFuture) }),
            ("one visit", { browser, _ in
                let first = try XCTUnwrap(browser.profile.history.first { $0.url.path == "/one" })
                browser.library.clearHistory(in: .distantPast..<Date.distantFuture, only: first.id)
            }),
            ("website data", { browser, _ in await browser.library.clearWebsiteData() }),
            ("an Unrecorded Site", { browser, tab in browser.privacy.addUnrecordedSite(try XCTUnwrap(tab.url?.host)) }),
            ("the tab", { browser, tab in browser.tabManager.close(tab) }),
        ]
        for (name, remove) in removals {
            let (fixture, browser, screen) = try await backForwardWindow()
            let tab = try await openThreePages(of: site, in: browser, on: screen)
            await browser.tabManager.noteLeaving().value
            XCTAssertTrue(hasHistoryFile(tab, in: fixture), name)
            try await remove(browser, tab)
            await browser.profile.snapshots.finish()
            XCTAssertFalse(hasHistoryFile(tab, in: fixture), name)
            await browser.tabManager.noteLeaving().value
            XCTAssertFalse(hasHistoryFile(tab, in: fixture), "\(name), after leaving")
        }
    }

    func testClearingHistoryForgetsClosedAndUnopenedTabs() async throws {
        let site = try backForwardSite()
        let (fixture, browser, screen) = try await backForwardWindow()
        let tab = try await openThreePages(of: site, in: browser, on: screen)
        await browser.tabManager.noteLeaving().value
        let relaunched = await fixture.browser()
        await relaunched.privacy.prepareContentRules()
        let unopened = try XCTUnwrap(relaunched.tabManager.tabs.first { $0.id == tab.id })
        // The reply from storage arrives only after the clear.
        relaunched.library.clearHistory()
        await completedNavigation(of: unopened) { self.show(unopened, on: screen) }
        XCTAssertEqual(unopened.url, try site.url("/three"))
        XCTAssertEqual(unopened.loadedWebView?.backForwardList.backList.count, 0)

        browser.tabManager.close(tab)
        let first = try XCTUnwrap(browser.profile.history.first { $0.url.path == "/one" })
        browser.library.clearHistory(in: .distantPast..<Date.distantFuture, only: first.id)
        browser.tabManager.undoClose()
        let reopened = try XCTUnwrap(browser.tabManager.selectedTab)
        await completedNavigation(of: reopened) { self.show(reopened, on: screen) }
        XCTAssertEqual(reopened.url, try site.url("/three"))
        XCTAssertEqual(reopened.loadedWebView?.backForwardList.backList.count, 0)
        await browser.tabManager.noteLeaving().value
    }

    func testAPageClearedWhileOnScreenIsNotSavedBehindTheNextOne() async throws {
        let site = try backForwardSite()
        let (fixture, browser, screen) = try await backForwardWindow()
        let tab = browser.tabManager.newTab(url: try site.url("/one"))
        await completedNavigation(of: tab) { self.show(tab, on: screen) }
        browser.library.clearHistory()
        try await completedNavigation(of: tab) { tab.load(try site.url("/two")) }
        XCTAssertEqual(tab.loadedWebView?.backForwardList.backList.map(\.url), [try site.url("/one")])
        await browser.tabManager.noteLeaving().value
        XCTAssertFalse(hasHistoryFile(tab, in: fixture))
    }

    func testAnUnusableFileLoadsTheSavedAddress() async throws {
        let site = try backForwardSite()
        let (fixture, browser, screen) = try await backForwardWindow()
        let tab = try await openThreePages(of: site, in: browser, on: screen)
        await browser.tabManager.noteLeaving().value
        let files = browser.profile.snapshots.tabHistories
        let saved = try XCTUnwrap(files.load(tab.id))
        let pages = try ["/three", "/two"].map(site.url)
        let unusable: [(String, () throws -> Void)] = [
            ("missing", { files.remove([tab.id]) }),
            ("damaged", {
                files.save(saved, for: tab.id)
                let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: files.directory, includingPropertiesForKeys: nil).first)
                try Data("damaged".utf8).write(to: file)
            }),
            ("refused by WebKit", { files.save(TabHistory(state: Data("old".utf8), pages: pages), for: tab.id) }),
            ("at another page", { files.save(TabHistory(state: saved.state, pages: pages.reversed()), for: tab.id) }),
        ]
        for (name, spoil) in unusable {
            try spoil()
            let relaunched = await fixture.browser()
            await relaunched.privacy.prepareContentRules()
            let restored = try XCTUnwrap(relaunched.tabManager.selectedTab)
            guard await completedNavigation(of: restored, action: { self.show(restored, on: screen) }) else { return }
            XCTAssertEqual(restored.loadedWebView?.url, pages[0], name)
            XCTAssertEqual(restored.loadedWebView?.backForwardList.backList.count, 0, name)
            await relaunched.profile.snapshots.finish()
        }
    }

    func testSavedListsAreReadOnlyWhenTheirTabIsShown() async throws {
        let site = try backForwardSite()
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let saved = try (0..<50).map { TabManager.SavedTab(id: UUID(), title: "Page \($0)", url: try site.url("/three")) }
        try fixture.write(saved, key: "browser.session.v1")
        let screen = try backForwardScreen()
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let restored = browser.tabManager.tabs
        XCTAssertEqual(restored.map(\.id), saved.compactMap(\.id))
        // The files arrive only now, so a read at launch found none.
        let source = try await openThreePages(of: site, in: browser, on: screen)
        await browser.tabManager.noteLeaving().value
        let files = browser.profile.snapshots.tabHistories
        let history = try XCTUnwrap(files.load(source.id))
        for tab in restored { files.save(history, for: tab.id) }

        guard await completedNavigation(of: restored[0], action: { self.show(restored[0], on: screen) }) else { return }
        XCTAssertEqual(restored[0].loadedWebView?.backForwardList.backList.count, 2, "The shown tab reads its list")
        files.remove(where: nil)
        guard await completedNavigation(of: restored[1], action: { self.show(restored[1], on: screen) }) else { return }
        XCTAssertEqual(restored[1].loadedWebView?.backForwardList.backList.count, 0, "Its list was not read before")
        await browser.tabManager.noteLeaving().value
    }

    func testAListStillBeingReadNeverHoldsTheControls() async throws {
        let site = try backForwardSite()
        let (_, browser, screen) = try await backForwardWindow()
        let tabs = browser.tabManager
        let source = try await openThreePages(of: site, in: browser, on: screen)
        await tabs.noteLeaving().value
        let history = try XCTUnwrap(browser.profile.snapshots.tabHistories.load(source.id))
        let asked = expectation(description: "The shown tab asked for its list")
        asked.assertForOverFulfill = false
        let (replies, reply) = AsyncStream<TabHistory>.makeStream()
        let read = Task<TabHistory?, Never> {
            for await history in replies { return history }
            return nil
        }
        addTeardownBlock { reply.finish() }
        let closed = TabManager.ClosedTab(id: UUID(), title: "Page", url: try site.url("/three"), closedAt: .now)
        tabs.receive([closed], closedAt: .now, histories: [closed.id: .stored { asked.fulfill(); return await read.value }])
        tabs.reopen(closed)
        let front = try XCTUnwrap(tabs.selectedTab)
        show(front, on: screen)
        await fulfillment(of: [asked], timeout: 15)

        tabs.select(source)
        XCTAssertTrue(tabs.selectedTab === source)
        tabs.close(source)
        XCTAssertTrue(tabs.selectedTab === front)
        let typed = try ["/typed", "/next"].map(site.url)
        guard await completedNavigation(of: front, action: { front.load(typed[0]) }) else { return }
        reply.yield(history)
        _ = await read.value
        guard await completedNavigation(of: front, action: { front.load(typed[1]) }) else { return }
        XCTAssertEqual(front.url, typed[1])
        XCTAssertEqual(front.loadedWebView?.backForwardList.backList.map(\.url), [typed[0]], "A late list replaces nothing")
        await tabs.noteLeaving().value
    }

    func testPagesOfAClosedWindowKeepBackAndForwardInRecentlyClosed() async throws {
        let site = try backForwardSite()
        let (_, browser, screen) = try await backForwardWindow()
        let closed = try await pageOfADiscardedWindow(beside: browser, site: site, on: screen)
        browser.tabManager.reopen(closed)
        try await assertBackAndForward(in: try XCTUnwrap(browser.tabManager.selectedTab), of: browser, site: site, on: screen)
        await browser.tabManager.noteLeaving().value
    }

    func testAClearReachesTheBackListsOfAWindowThatIsStillClosing() async throws {
        let site = try backForwardSite()
        let (_, browser, screen) = try await backForwardWindow()
        let closed = try await pageOfADiscardedWindow(beside: browser, site: site, on: screen) {
            await browser.library.clearWebsiteData()
        }
        browser.tabManager.reopen(closed)
        let reopened = try XCTUnwrap(browser.tabManager.selectedTab)
        guard await completedNavigation(of: reopened, action: { self.show(reopened, on: screen) }) else { return }
        XCTAssertEqual(reopened.url, try site.url("/three"))
        XCTAssertEqual(reopened.loadedWebView?.backForwardList.backList.count, 0)
        await browser.tabManager.noteLeaving().value
    }

    // MARK: Fixture

    private func backForwardScreen() throws -> UIWindow {
        let screen = try hosting(UIViewController())
        addTeardownBlock { @MainActor in
            screen.isHidden = true
            screen.rootViewController = nil
        }
        return screen
    }

    private func backForwardWindow() async throws -> (BrowserFixture, BrowserStore, UIWindow) {
        let fixture = try BrowserFixture()
        addTeardownBlock { fixture.remove() }
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        return (fixture, browser, try backForwardScreen())
    }

    private func historyFolder(of fixture: BrowserFixture) -> URL { TabHistoryFiles(supportDirectory: fixture.directory).directory }

    private func hasHistoryFile(_ tab: BrowserTab, in fixture: BrowserFixture) -> Bool {
        FileManager.default.fileExists(atPath: historyFolder(of: fixture).appending(path: "\(tab.id).plist").path)
    }

    private func backForwardSite() throws -> LocalPageFixture {
        try LocalPageFixture { path in
            ("text/html", Data("<meta name='viewport' content='width=device-width'><title>\(path)</title><body style='margin:0;height:4000px'>\(path)".utf8))
        }
    }

    private func formSite() throws -> LocalPageFixture {
        try LocalPageFixture { path in ("text/html", Data("<title>\(path)</title><form method='post' action='/sent'></form>".utf8)) }
    }

    private func posts(to site: LocalPageFixture) -> Int { site.submissions("/sent").filter { $0.hasPrefix("POST") }.count }

    /// A tab at `/later`, with the answer to the form on `/page` behind it, that gave up its web view and came back.
    private func unloadedTab(sendingAFormTo site: LocalPageFixture, in browser: BrowserStore, on screen: UIWindow) async throws -> BrowserTab {
        let tab = browser.tabManager.newTab(url: try site.url("/page"))
        await completedNavigation(of: tab) { self.show(tab, on: screen) }
        await completedNavigation(of: tab) {
            tab.loadedWebView?.evaluateJavaScript("document.forms[0].submit()", completionHandler: nil)
        }
        try await completedNavigation(of: tab) { tab.load(try site.url("/later")) }
        tab.evictPage()
        XCTAssertNil(tab.loadedWebView)
        await completedNavigation(of: tab) {
            self.show(tab, on: screen)
            browser.returnToForeground()
        }
        XCTAssertEqual(tab.loadedWebView?.backForwardList.backList.map(\.url.path), ["/page", "/sent"])
        return tab
    }

    private func show(_ tab: BrowserTab, on screen: UIWindow) {
        let view = tab.displayWebView()
        view.scrollView.contentInsetAdjustmentBehavior = .never
        view.frame = screen.bounds
        screen.rootViewController?.view.addSubview(view)
    }

    private func openThreePages(of site: LocalPageFixture, in browser: BrowserStore, on screen: UIWindow) async throws -> BrowserTab {
        let tab = browser.tabManager.newTab(url: try site.url("/one"))
        await completedNavigation(of: tab) { self.show(tab, on: screen) }
        for path in ["/two", "/three"] { try await completedNavigation(of: tab) { tab.load(try site.url(path)) } }
        return tab
    }

    /// Opens three pages in a second window that iOS then closes. `closing` starts before its pages have moved.
    private func pageOfADiscardedWindow(beside browser: BrowserStore, site: LocalPageFixture, on screen: UIWindow,
                                        closing: () async -> Void = {}) async throws -> TabManager.ClosedTab {
        let other = browser.profile.connect("other")
        await other.tabManager.finishRestoration()
        await other.privacy.prepareContentRules()
        let tab = try await openThreePages(of: site, in: other, on: screen)
        await other.tabManager.noteLeaving().value
        let files = browser.profile.snapshots.tabHistories
        XCTAssertNotNil(files.load(tab.id))
        browser.profile.discard(sceneID: "other")
        XCTAssertNotNil(browser.profile.closedWindowMove)
        await closing()
        await browser.profile.closedWindowMove?.value
        await browser.profile.snapshots.finish()
        XCTAssertNil(files.load(tab.id))
        return try XCTUnwrap(browser.tabManager.recentlyClosed.first { $0.url?.path == "/three" })
    }

    /// Restoring shows the third page without a visit. Back then reaches the first and Forward the third again.
    private func assertBackAndForward(in tab: BrowserTab, of browser: BrowserStore, site: LocalPageFixture, on screen: UIWindow,
                                      restored: (WKWebView) async throws -> Void = { _ in }) async throws {
        let pages = try ["/one", "/two", "/three"].map(site.url)
        guard await completedNavigation(of: tab, action: { self.show(tab, on: screen) }) else { return }
        let view = try XCTUnwrap(tab.loadedWebView)
        XCTAssertEqual(view.url, pages[2])
        XCTAssertEqual(view.backForwardList.backList.map(\.url), Array(pages[0..<2]))
        XCTAssertEqual(browser.profile.history.first { $0.url == pages[2] }?.visitCount, 1, "Restoring is not a visit")
        try await restored(view)
        guard view.backForwardList.backList.count == 2 else { return }
        for page in [pages[1], pages[0]] {
            guard await completedNavigation(of: tab, action: { tab.goBack() }) else { return }
            XCTAssertEqual(tab.url, page)
        }
        XCTAssertFalse(tab.canGoBack)
        for page in [pages[1], pages[2]] {
            guard await completedNavigation(of: tab, action: { tab.goForward() }) else { return }
            XCTAssertEqual(tab.url, page)
        }
        XCTAssertFalse(tab.canGoForward)
    }
}
#endif
