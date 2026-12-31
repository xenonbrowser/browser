#if !SWIFT_PACKAGE && os(iOS)
import Foundation
import SwiftUI
import WebKit
import XCTest
@testable import Xenon
import XenonCore

@MainActor
final class BrowserRetentionTests: XCTestCase {
    func testProfilesKeepSameOriginSignInsAndStorageAcrossReconnection() async throws {
        try await usingPersistentWebData { legacy in
            let fixture = try BrowserFixture()
            defer { fixture.remove() }
            let local = try LocalPageFixture { _ in ("text/html", Data("<title>Profile</title>".utf8)) }
            let url = try local.url("/profile")
            let original = await fixture.browser(data: legacy)
            let profiles = BrowserProfiles(original: original.profile, support: fixture.directory)
            let id = profiles.create()
            let other = try XCTUnwrap(profiles.assign(id, to: "other"))
            var windows: [UIWindow] = []
            defer { for window in windows { window.isHidden = true } }
            @MainActor func open(_ browser: BrowserStore) async throws -> WKWebView {
                await browser.tabManager.finishRestoration()
                await browser.privacy.prepareContentRules()
                let tab = browser.tabManager.newTab(url: url)
                try await completedNavigation(of: tab) { windows.append(try self.showing(tab.displayWebView())) }
                return try XCTUnwrap(tab.loadedWebView)
            }
            let first = try await open(original)
            let second = try await open(other)
            XCTAssertEqual(original.handoffURL(for: try XCTUnwrap(original.tabManager.selectedTab)), url)
            XCTAssertNil(other.handoffURL(for: try XCTUnwrap(other.tabManager.selectedTab)))
            for (view, name) in [(first, "original"), (second, "other")] {
                _ = try await view.callAsyncJavaScript("""
                    document.cookie = "account=" + name + "; path=/; max-age=3600";
                    localStorage.setItem("account", name);
                    """, arguments: ["name": name], contentWorld: .page)
            }
            _ = try await first.evaluateJavaScript("""
                document.body.innerHTML = '<input>';
                document.querySelector('input').value = 'unfinished';
                history.pushState({}, '', '/draft');
                """)
            let shared = try XCTUnwrap(profiles.assign(id, to: "single"))
            XCTAssertTrue(shared.profile === other.profile)
            XCTAssertTrue(profiles.connect("other") === other)
            let back = try XCTUnwrap(profiles.assign(nil, to: "single"))
            await back.tabManager.finishRestoration()
            let resumed = try XCTUnwrap(back.tabManager.selectedTab?.loadedWebView, "Switching back lost the live form")
            let draft = try await resumed.evaluateJavaScript("location.pathname + ':' + document.querySelector('input').value")
            XCTAssertEqual(draft as? String, "/draft:unfinished")
            await original.tabManager.noteLeaving().value
            await other.tabManager.noteLeaving().value
            let reopened = BrowserProfiles(original: fixture.launch(data: legacy).profile, support: fixture.directory)
            for (scene, name) in [("single", "original"), ("other", "other")] {
                let browser = reopened.connect(scene)
                let view = try await open(browser)
                let result = try await view.evaluateJavaScript("document.cookie + ':' + localStorage.getItem('account')")
                XCTAssertEqual(result as? String, "account=\(name):\(name)")
            }
            await reopened.remove(id)
            let kept = try await first.evaluateJavaScript("document.cookie")
            XCTAssertEqual(kept as? String, "account=original")
        }
    }

    func testHistoryClearRemovesAnotherWindowsVisibleLaunchPictureAndOrphanedFiles() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let first = await fixture.browser()
        let second = fixture.launch(sceneID: "other", sharing: first)
        await second.tabManager.finishRestoration()
        let tab = try XCTUnwrap(second.tabManager.selectedTab)
        tab.snapshots.showAtLaunch(UIImage(), scrolledTo: 320)
        XCTAssertNotNil(tab.snapshots.launchPicture)
        // An earlier process stopped between unregistering a discarded scene and deleting its file.
        let orphan = fixture.directory.appending(path: "LaunchPicture.discarded.jpg")
        try LocalPageFixture.pixel.write(to: orphan)
        first.library.clearHistory()
        XCTAssertNil(tab.snapshots.launchPicture)
        await first.tabManager.noteLeaving().value
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
    }

    func testPrivateTabsDiscardBrowsingStateAndHandBackToARegularTab() async throws {
        try await usingPersistentWebData { data in
            let fixture = try BrowserFixture()
            defer { fixture.remove() }
            let local = try LocalPageFixture { path in
                if path == "/icon.png" { return ("image/png", LocalPageFixture.pixel) }
                let html = "<title>Fixture \(path)</title><link rel='apple-touch-icon' href='/icon.png'>"
                return ("text/html", Data(html.utf8))
            }
            let regularURL = try local.url("/regular")
            let privateURL = try local.url("/only-private")
            try fixture.write([BrowserFixture.Tab(title: "Regular", url: regularURL, group: nil, selected: true)],
                              key: "browser.session.v1")
            let browser = await fixture.browser(data: data)
            await browser.privacy.prepareContentRules()
            let regular = try XCTUnwrap(browser.tabManager.selectedTab)
            await completedNavigation(of: regular) { _ = regular.displayWebView() }
            await completedNavigation(of: regular) { regular.load(regularURL) }
            let regularData = try XCTUnwrap(regular.loadedWebView).configuration.websiteDataStore
            XCTAssertTrue(regularData.isPersistent)
            await regularData.httpCookieStore.setCookie(try cookie("regular", domain: "first.test"))

            let privateTab = browser.tabManager.newTab(isPrivate: true, url: privateURL)
            await completedNavigation(of: privateTab) { _ = privateTab.displayWebView() }
            let privateData = try XCTUnwrap(privateTab.loadedWebView).configuration.websiteDataStore
            XCTAssertFalse(privateData.isPersistent)
            await privateData.httpCookieStore.setCookie(try cookie("private", domain: "first.test"))
            let privateCookies = await privateData.httpCookieStore.allCookies()
            XCTAssertEqual(privateCookies.map(\.name), ["private"])

            browser.tabManager.openInSplitView(regular)
            XCTAssertEqual(browser.tabManager.splitTab?.id, regular.id)
            browser.library.toggleBookmark(for: privateTab)
            let unshown = browser.tabManager.newTab(isPrivate: true, select: false)
            browser.navigate("private fixture query", in: unshown)
            XCTAssertNil(unshown.loadedWebView)
            await browser.tabManager.noteLeaving().value
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.directory.appending(path: "LaunchPicture.jpg").path))
            XCTAssertNil(fixture.defaults.data(forKey: "browser.launchPicture.v1"))

            browser.tabManager.close([privateTab.id, unshown.id])
            await browser.tabManager.noteLeaving().value
            XCTAssertEqual(browser.tabManager.selectedTab?.id, regular.id)
            XCTAssertNil(browser.tabManager.splitTab)

            let reopened = await fixture.browser(data: data)
            XCTAssertEqual(reopened.tabManager.tabs.map(\.url), [regularURL])
            XCTAssertEqual(reopened.profile.history.map(\.url), [regularURL])
            XCTAssertTrue(reopened.profile.pastSearches.isEmpty)
            XCTAssertTrue(reopened.tabManager.recentlyClosed.isEmpty)
            XCTAssertEqual(reopened.profile.bookmarks.map(\.url), [privateURL])
            let regularCookies = await data.httpCookieStore.allCookies()
            XCTAssertEqual(regularCookies.map(\.name), ["regular"])
            let freshPrivate = reopened.tabManager.newTab(isPrivate: true)
            let freshCookies = await freshPrivate.displayWebView().configuration.websiteDataStore.httpCookieStore.allCookies()
            XCTAssertTrue(freshCookies.isEmpty)
            await reopened.tabManager.noteLeaving().value
        }
    }

    func testClearConfirmsOnlyAfterRemovingHistory() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let day = Date(timeIntervalSince1970: 1_700_000_000)
        let url = try XCTUnwrap(URL(string: "https://visit.example/"))
        try fixture.write([HistoryEntry(title: "Visit", url: url, lastVisitedAt: day)], key: "browser.history.v1")
        try fixture.write(["saved search"], key: "browser.searches.v1")
        let browser = await fixture.browser()
        var impacts: [BrowserHaptics.Impact] = []
        browser.haptics.output = { impacts.append($0) }
        var presented = false
        let clear = BrowserControl(confirming: "Clear history") { presented = true }
        clear.activation(using: browser.haptics)()
        XCTAssertTrue(presented)
        XCTAssertTrue(impacts.isEmpty, "Opening the confirmation must stay quiet")
        browser.library.clearHistory(in: Date.distantPast..<day)
        XCTAssertTrue(impacts.isEmpty, "An empty range changes nothing")
        browser.library.clearHistory(in: day..<Date.distantFuture)
        XCTAssertTrue(browser.profile.history.isEmpty)
        XCTAssertEqual(impacts.map(\.style), [.light])
        impacts.removeAll()
        browser.library.clearHistory()
        XCTAssertTrue(browser.profile.pastSearches.isEmpty)
        XCTAssertEqual(impacts.count, 1, "Clearing saved searches in the Library confirms immediately")
        browser.library.clearHistory()
        XCTAssertEqual(impacts.count, 1, "Repeating an empty clear is silent")
        await browser.tabManager.noteLeaving().value
    }

    @available(iOS 26.0, *)
    func testCombinedClearConfirmsOnlyAfterWebsiteDataRemoval() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let visit = HistoryEntry(title: "Visit", url: URL(string: "https://visit.example/")!)
        try fixture.write([visit], key: "browser.history.v1")
        let data = WKWebsiteDataStore.nonPersistent()
        let browser = await fixture.browser(data: data)
        let other = fixture.launch(sceneID: "other", sharing: browser)
        await other.tabManager.finishRestoration()
        other.tabManager.close(other.tabManager.newTab(url: visit.url))
        XCTAssertEqual(other.tabManager.undoTabs.map(\.url), [visit.url])
        var impacts: [BrowserHaptics.Impact] = []
        browser.haptics.output = { impacts.append($0) }
        other.haptics.output = { _ in XCTFail("Only the initiating window should confirm") }

        let site = try cookie("one", domain: "first.test")
        await data.httpCookieStore.setCookie(site)
        XCTAssertEqual(browser.profile.history, [visit])
        // Run through the first suspension. WebKit cannot deliver its completion on main
        // until this test yields the actor below.
        let clearing = Task.immediate { @MainActor in await browser.library.clearHistoryAndWebsiteData() }
        XCTAssertTrue(other.profile.history.isEmpty)
        XCTAssertTrue(other.tabManager.recentlyClosed.isEmpty)
        XCTAssertTrue(other.tabManager.undoTabs.isEmpty)
        XCTAssertTrue(impacts.isEmpty, "History must not confirm while WebKit removal is pending")
        fixture.defaults.set(BrowserHaptics.Strength.strong.rawValue, forKey: BrowserHaptics.Strength.key)
        await clearing.value
        XCTAssertEqual(impacts.map(\.intensity), [0.75])
        let remaining = await data.httpCookieStore.allCookies()
        XCTAssertTrue(remaining.isEmpty)

        impacts.removeAll()
        await browser.library.clearHistoryAndWebsiteData()
        XCTAssertTrue(impacts.isEmpty, "An empty clear should stay silent")
        await data.httpCookieStore.setCookie(site)
        await browser.library.clearHistoryAndWebsiteData()
        XCTAssertEqual(impacts.count, 1, "Website data alone should confirm once")
        fixture.defaults.set(BrowserHaptics.Strength.off.rawValue, forKey: BrowserHaptics.Strength.key)
        await data.httpCookieStore.setCookie(site)
        await browser.library.clearHistoryAndWebsiteData()
        XCTAssertEqual(impacts.count, 1)
    }

    func testBrowsingTotalsNeverNamePrivateOrUnrecordedSitesAndForgetClearedOnes() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let hidden = browser.tabManager.newTab(isPrivate: true, select: false)
        browser.privacy.addUnrecordedSite("secret.example")
        func visit(_ host: String, in tab: BrowserTab) throws {
            tab.host?.recordNavigation(of: tab, to: try XCTUnwrap(URL(string: "https://\(host)/path?q=words")), title: "Title", countsAsVisit: true)
        }
        /// The files added up, so a test that runs across midnight reads the same.
        func saved() async throws -> (counts: [String: Int], sites: Set<String>) {
            await browser.profile.saveTotals()
            struct Day: Decodable {
                let counts, sites: [String: Int]
                let failuresBySite: [String: [String: Int]]?
            }
            let folder = fixture.directory.appending(path: "Totals")
            let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? []
            let days = try files.filter { $0.pathExtension == "json" }
                .flatMap { try JSONDecoder().decode([String: Day].self, from: Data(contentsOf: $0)).values }
            var names = Set(days.flatMap(\.sites.keys))
            for day in days { if let failures = day.failuresBySite { names.formUnion(failures.keys) } }
            return (days.reduce(into: [:]) { $0.merge($1.counts, uniquingKeysWith: +) }, names)
        }
        for host in ["one.example", "two.example", "three.example", "later.example", "a.later.example"] { try visit(host, in: tab) }
        try visit("secret.example", in: tab)
        try visit("private.example", in: hidden)
        for (site, owner) in [("failed.later.example", tab), ("secret.example", tab), ("private.example", hidden)] {
            let page = try XCTUnwrap(URL(string: "https://\(site)/path?q=words"))
            browser.count(.pageFailed(.timedOut, host: site), in: owner, at: page)
        }
        var totals = try await saved()
        XCTAssertEqual(totals.counts["pages"], 5)
        XCTAssertEqual(totals.counts["failed.timedOut"], 1)
        XCTAssertEqual(totals.sites, ["one.example", "two.example", "three.example", "later.example", "a.later.example", "failed.later.example"])

        let one = try XCTUnwrap(browser.profile.history.first { $0.url.host == "one.example" })
        browser.library.clearHistory(in: Date.distantPast..<Date.distantFuture, only: one.id)
        browser.privacy.addUnrecordedSite("later.example")
        totals = try await saved()
        XCTAssertEqual(totals.sites, ["two.example", "three.example"])
        browser.library.clearHistory(in: Date.now.addingTimeInterval(-3600)..<Date.distantFuture)
        totals = try await saved()
        XCTAssertEqual(totals.sites, [])
        XCTAssertEqual(totals.counts["pages"], 5, "Clearing history keeps the plain counts")

        // Time is only for a page in front that may be recorded.
        browser.returnToForeground()
        for (address, counted) in [("https://secret.example/", false), ("https://two.example/", true)] {
            tab.url = URL(string: address)
            browser.profile.countTime()
            totals = try await saved()
            XCTAssertEqual(totals.counts.contains { $0.key.hasPrefix("seconds.") }, counted, address)
        }

        // Both windows hear one unfolding, and a hinge that stops half way is none.
        let second = fixture.launch(sceneID: "second", sharing: browser)
        await second.tabManager.finishRestoration()
        for (old, new) in [(180.0, 0.0), (0.0, 90.0), (90.0, 0.0), (0.0, 180.0)] {
            for window in [browser, second] { window.noteHinge(from: old, to: new) }
        }
        let before = totals.counts
        browser.open(try XCTUnwrap(URL(string: "https://two.example/?utm_source=mail")))
        browser.open(try XCTUnwrap(URL(string: "https://secret.example/?utm_source=mail")))
        browser.tabManager.close(browser.tabManager.newTab(url: URL(string: "https://two.example/")))
        browser.tabManager.undoClose()
        browser.navigate("!w words", in: tab)
        totals = try await saved()
        XCTAssertEqual(totals.counts.filter { before[$0.key] == nil }, [
            "unfolds": 1, "linksReceived": 1, "linksCleaned": 1, "tabs": 2, "mostTabs": 4, "tabsClosed": 1, "tabsReopened": 1,
            "bang.wikipedia": 1
        ])

        // A search counts by the site it goes to, not by the page it leaves.
        func searches() async throws -> Int {
            try await saved().counts.filter { $0.key.hasPrefix("search.") }.values.reduce(0, +)
        }
        let engine = try XCTUnwrap(browser.profile.preferences.searchEngine.searchURL(for: "words")?.host)
        tab.url = URL(string: "https://secret.example/")
        browser.search("words", in: tab)
        browser.search("words", in: hidden)
        let counted = try await searches()
        XCTAssertEqual(counted, 1)
        browser.privacy.addUnrecordedSite(engine)
        tab.url = URL(string: "https://two.example/")
        browser.search("more", in: tab)
        let unrecorded = try await searches()
        XCTAssertEqual(unrecorded, counted)

        try visit("two.example", in: tab)
        let report = XenonDiagnosticsSnapshot(of: tab, in: browser, window: EnvironmentValues().browserWindow, folded: false,
                                              layouts: LayoutPreferences()).formattedText
        XCTAssertFalse(report.localizedCaseInsensitiveContains("totals") || report.contains("two.example"), report)

        browser.profile.setCountsTotals(false)
        try visit("two.example", in: tab)
        totals = try await saved()
        XCTAssertTrue(totals.counts.isEmpty && totals.sites.isEmpty)
        await browser.tabManager.noteLeaving().value
    }

    func testHistoryUndoAtCapacityRestoresTheVisitBeforeEvictingTheOldest() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let base = try XCTUnwrap(URL(string: "https://history.example/"))
        let time = Date(timeIntervalSince1970: 1_700_000_000)
        let visits = (0..<1_000).map { index in
            HistoryEntry(title: "Saved", url: base.appending(path: String(index)),
                         lastVisitedAt: time.addingTimeInterval(-Double(index)))
        }
        try fixture.write(visits, key: BrowserStore.Keys.history)
        let browser = await fixture.browser()
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        browser.library.clearHistory(in: Date.distantPast..<Date.distantFuture, only: visits[0].id)
        let undo = try XCTUnwrap(browser.library.notice)
        browser.library.recordNavigation(tab: tab, url: base, title: "New", countsAsVisit: true)
        undo.perform(browser.library)
        await browser.tabManager.noteLeaving().value
        let history = try fixture.read([HistoryEntry].self, key: BrowserStore.Keys.history)
        XCTAssertEqual(history.first?.url, base)
        XCTAssertEqual(history.dropFirst().first, visits[0])
        XCTAssertEqual(history.last, visits[998])
        XCTAssertEqual(history.count, 1_000)
    }

    func testHistoryClearRevokesAnotherWindowsPendingRemovalUndo() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let visit = HistoryEntry(title: "Visit", url: URL(string: "https://visit.example/")!)
        try fixture.write([visit], key: "browser.history.v1")
        let first = await fixture.browser()
        let second = fixture.launch(sceneID: "second", sharing: first)
        await second.tabManager.finishRestoration()
        let separate = try BrowserFixture()
        defer { separate.remove() }
        let unrelated = await separate.browser()
        for window in [first, second, unrelated] {
            window.tabManager.close(window.tabManager.newTab(url: visit.url))
        }
        let open = first.tabManager.newTab(url: visit.url)
        let range = Date.distantPast..<Date.distantFuture
        second.library.clearHistory(in: range, only: visit.id)
        try XCTUnwrap(second.library.notice).perform(second.library)
        XCTAssertEqual(first.profile.history, [visit])
        second.library.clearHistory(in: range, only: visit.id)
        let pending = try XCTUnwrap(second.library.notice)
        XCTAssertEqual(second.tabManager.recentlyClosed.map(\.url), [visit.url])
        XCTAssertEqual(second.tabManager.undoTabs.map(\.url), [visit.url])
        first.library.clearHistory()
        XCTAssertTrue(first.tabManager.selectedTab === open)
        for window in [first, second] {
            XCTAssertTrue(window.tabManager.recentlyClosed.isEmpty)
            XCTAssertTrue(window.tabManager.undoTabs.isEmpty)
        }
        XCTAssertEqual(unrelated.tabManager.recentlyClosed.map(\.url), [visit.url])
        await unrelated.tabManager.noteLeaving().value
        XCTAssertNil(second.library.notice)
        pending.perform(second.library)
        await second.tabManager.noteLeaving().value
        let reopened = await fixture.browser()
        XCTAssertTrue(reopened.profile.history.isEmpty)
        let restored = fixture.launch(sceneID: "second", sharing: reopened)
        await restored.tabManager.finishRestoration()
        XCTAssertTrue(restored.tabManager.recentlyClosed.isEmpty)
    }

    /// Another window of the profile exists, but iOS has not connected it, so the pages wait for the next one.
    func testClearingReachesPagesThatWaitForTheNextWindow() async throws {
        let page = URL(string: "https://closed.example/")!
        let clears: [(name: String, clear: @MainActor (BrowserStore.Profile) -> Void, left: [URL])] = [
            ("nothing", { _ in }, [page]),
            ("everything", { _ = $0.clearClosedTabs(in: nil) }, []),
            ("a range", { _ = $0.clearClosedTabs(in: Date.distantPast..<Date.distantFuture) }, []),
        ]
        // Clearing can come while the pages are being saved, once they are, or while the next window takes them.
        enum Timing: CaseIterable { case saving, saved, taking }
        for ((name, clear, left), timing) in clears.flatMap({ clear in Timing.allCases.map { (clear, $0) } }) {
            let fixture = try BrowserFixture()
            defer { fixture.remove() }
            fixture.defaults.set("away", forKey: BrowserStore.Keys.originalScene)
            fixture.defaults.set(["away"], forKey: BrowserStore.Keys.scenes)
            let window = fixture.launch(sceneID: "gone")
            await window.tabManager.finishRestoration()
            window.open(page)
            window.profile.discard(sceneID: "gone")
            if timing != .saving { await window.profile.closedWindowMove?.value }
            if timing != .taking { clear(window.profile) }
            let started = expectation(description: "The waiting pages are being read")
            let release = DispatchSemaphore(value: 0)
            if timing == .taking {
                await window.profile.snapshots.finish()
                fixture.defaults.afterClosedRead = {
                    started.fulfill()
                    if release.wait(timeout: .now() + 15) != .success { XCTFail("The read was never released") }
                }
            } else {
                started.fulfill()
            }
            let next = fixture.launch(sceneID: "away", sharing: window)
            await fulfillment(of: [started], timeout: 15)
            if timing == .taking {
                clear(window.profile)
                release.signal()
            }
            await next.tabManager.finishRestoration()
            XCTAssertEqual(next.tabManager.recentlyClosed.map(\.url), left, "Clearing \(name) while \(timing)")
            let third = fixture.launch(sceneID: "third", sharing: window)
            await third.tabManager.finishRestoration()
            XCTAssertTrue(third.tabManager.recentlyClosed.isEmpty, "Clearing \(name) while \(timing)")
        }
    }

    func testRecentBangsRespectRecordingRulesAndHistoryClearing() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let other = browser.tabManager.newTab(isPrivate: true, select: false)
        for index in 0...9 {
            let key = "item\(index)"
            browser.profile.preferences.bangs.save(try .custom(key: key, name: key, template: "https://\(key).example/{query}"))
            browser.navigate("!\(key) words", in: tab)
        }
        browser.navigate("again !item5", in: tab)
        browser.navigate("!item0 hidden", in: other)
        browser.privacy.addUnrecordedSite("item1.example")
        browser.navigate("!item1 excluded", in: tab)
        let expected = ["item5", "item9", "item8", "item7", "item6", "item4", "item3", "item2"]
        XCTAssertEqual(browser.library.suggestedActivity(in: tab).bangs, expected)
        XCTAssertTrue(browser.library.suggestedActivity(in: other).bangs.isEmpty)
        XCTAssertTrue(browser.profile.pastSearches.isEmpty)
        browser.privacy.addUnrecordedSite("item5.example")
        XCTAssertEqual(browser.library.suggestedActivity(in: tab).bangs, Array(expected.dropFirst()))
        browser.library.clearHistory()
        XCTAssertTrue(browser.profile.searchHistory.isEmpty)
    }

    func testRangeClearUsesCloseAndSearchTimesAcrossLaunches() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let old = try XCTUnwrap(URL(string: "https://old.example/"))
        let recent = try XCTUnwrap(URL(string: "https://recent.example/"))
        try fixture.write([Bookmark(title: "Legacy", url: old)], key: BrowserStore.Keys.recentlyClosed)
        try fixture.write(["legacy"], key: BrowserStore.Keys.searches)
        let original = await fixture.browser()
        let tab = try XCTUnwrap(original.tabManager.selectedTab)
        original.library.rememberSearch("recent", in: tab)
        original.navigate("!gh recent", in: tab)
        XCTAssertFalse(original.library.suggestedActivity(in: tab).bangs.isEmpty)
        original.tabManager.close(original.tabManager.newTab(url: recent))
        await original.tabManager.noteLeaving().value

        let browser = fixture.launch()
        let now = Date.now
        browser.library.clearHistory(in: now.addingTimeInterval(-3600)..<now.addingTimeInterval(1))
        await browser.tabManager.finishRestoration()
        XCTAssertEqual(browser.tabManager.recentlyClosed.map(\.url), [old])
        XCTAssertEqual(browser.profile.pastSearches, ["legacy"])
        await browser.tabManager.noteLeaving().value
        let reopened = await fixture.browser()
        XCTAssertEqual(reopened.tabManager.recentlyClosed.map(\.url), [old])
        XCTAssertEqual(reopened.profile.pastSearches, ["legacy"])
        XCTAssertTrue(reopened.profile.searchHistory.compactMap(\.bang).isEmpty)
    }

    func testRangeClearFiltersLiveUndoAndDisconnectedWindows() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let now = Date.now
        let early = now.addingTimeInterval(-7200)
        let url = try XCTUnwrap(URL(string: "https://previous.example/"))
        let original = await fixture.browser()
        let away = fixture.launch(sceneID: "away", sharing: original)
        await away.tabManager.finishRestoration()
        let key = away.session.closed
        let entries = [early, now].map { date in
            ["id": UUID().uuidString, "title": date == early ? "Earlier" : "Recent",
             "url": url.absoluteString, "closedAt": date.timeIntervalSinceReferenceDate] as [String: Any]
        }
        fixture.defaults.set(try JSONSerialization.data(withJSONObject: entries), forKey: key)
        let browser = await fixture.browser()
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        browser.library.rememberSearch("current", in: tab)
        browser.tabManager.close(browser.tabManager.newTab(url: url))
        XCTAssertEqual(browser.tabManager.undoTabs.map(\.url), [url])
        browser.library.clearHistory(in: now.addingTimeInterval(-3600)..<Date.distantFuture)
        XCTAssertTrue(browser.tabManager.undoTabs.isEmpty)
        XCTAssertTrue(browser.profile.pastSearches.isEmpty)
        await browser.tabManager.noteLeaving().value
        let returned = fixture.launch(sceneID: "away")
        await returned.tabManager.finishRestoration()
        XCTAssertEqual(returned.tabManager.recentlyClosed.map(\.title), ["Earlier"])
    }

    func testFullClearSupersedesAnInFlightDisconnectedRangeClear() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let original = await fixture.browser()
        let away = fixture.launch(sceneID: "away", sharing: original)
        await away.tabManager.finishRestoration()
        let url = try XCTUnwrap(URL(string: "https://visit.example/"))
        let now = Date.now
        let entries = [now, now.addingTimeInterval(-7200)].map {
            TabManager.ClosedTab(id: UUID(), title: "Closed", url: url, closedAt: $0)
        }
        try fixture.write(entries, key: away.session.closed)
        let browser = await fixture.browser()
        let read = expectation(description: "Read the disconnected window")
        let release = DispatchSemaphore(value: 0)
        fixture.defaults.afterClosedRead = {
            read.fulfill()
            if release.wait(timeout: .now() + 15) != .success { XCTFail("Clear waited on storage") }
        }
        let range = now.addingTimeInterval(-3600)..<Date.distantFuture
        browser.library.clearHistory(in: range)
        await fulfillment(of: [read], timeout: 15)
        browser.library.clearHistory()
        browser.library.clearHistory(in: range)
        release.signal()
        await browser.tabManager.noteLeaving().value
        let restored = fixture.launch(sceneID: "away")
        await restored.tabManager.finishRestoration()
        XCTAssertTrue(restored.tabManager.recentlyClosed.isEmpty, "An old reply restored a tab after Clear All")
    }

    func testHistoryClearForgetsPicturesOfDisconnectedWindowsAcrossLaunches() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let original = await fixture.browser()
        let second = fixture.launch(sceneID: "second", sharing: original)
        await second.tabManager.finishRestoration()
        let file = fixture.directory.appending(path: "LaunchPicture.second.jpg")
        try LocalPageFixture.pixel.write(to: file)
        let key = "browser.launchPicture.v1.second"
        fixture.defaults.set(Data(#"{"url":"https://visit.example/","top":320}"#.utf8), forKey: key)
        // Start a new process with only the original window connected.
        let reopened = await fixture.browser()
        reopened.library.clearHistory(in: Date.distantPast..<Date.distantFuture)
        await reopened.tabManager.noteLeaving().value
        XCTAssertNil(fixture.defaults.data(forKey: key))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testHistoryClearCannotBeUndoneByQueuedSavesOrAnOutstandingIcon() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let first = try XCTUnwrap(URL(string: "https://first.test/"))
        let second = try XCTUnwrap(URL(string: "https://second.test/"))
        let bookmark = Bookmark(title: "Saved for later", url: second)
        try fixture.write([HistoryEntry(title: "First", url: first), HistoryEntry(title: "Second", url: second)],
                          key: "browser.history.v1")
        try fixture.write(["regular query"], key: "browser.searches.v1")
        try fixture.write([bookmark], key: "browser.readingList.v1")
        try fixture.write([bookmark], key: "browser.bookmarks.v1")
        try fixture.write([QuickLink(title: "Favorite", address: first.absoluteString)], key: "browser.shortcuts.v1")
        let preview = fixture.directory.appending(path: "LaunchPicture.jpg")
        try LocalPageFixture.pixel.write(to: preview)
        let download = fixture.directory.appending(path: "explicit-download.txt")
        try Data("saved download".utf8).write(to: download)

        let started = expectation(description: "The icon request started")
        let response = AsyncStream<Data>.makeStream()
        let iconDirectory = fixture.directory.appending(path: "Icons")
        let icons = SiteIcons(directory: iconDirectory) { url in
            if url == first { return LocalPageFixture.pixel }
            started.fulfill()
            var iterator = response.stream.makeAsyncIterator()
            return await iterator.next()
        }
        let browser = await fixture.browser(icons: icons)
        let control = await icons.keep(from: first, for: "first.test", since: icons.generation)
        XCTAssertNotNil(control)
        XCTAssertNotNil(icons.kept(for: "first.test"))
        let pending = Task { await icons.keep(from: second, for: "second.test", since: icons.generation) }
        await fulfillment(of: [started], timeout: 15)
        let firstVisit = try XCTUnwrap(browser.profile.history.first)
        let day = try XCTUnwrap(Calendar.current.dateInterval(of: .day, for: firstVisit.lastVisitedAt))
        browser.library.clearHistory(in: day.start..<day.end, only: firstVisit.id)
        browser.library.clearHistory()
        response.continuation.yield(LocalPageFixture.pixel)
        response.continuation.finish()
        let late = await pending.value
        XCTAssertNil(late)
        await browser.tabManager.noteLeaving().value

        let reopened = await fixture.browser()
        XCTAssertTrue(reopened.profile.history.isEmpty)
        XCTAssertTrue(reopened.profile.pastSearches.isEmpty)
        let disk = SiteIcons(directory: iconDirectory, fetch: { _ in nil })
        let cleared = await disk.keep(from: first, for: "first.test", since: disk.generation)
        let discarded = await disk.keep(from: second, for: "second.test", since: disk.generation)
        XCTAssertNil(cleared)
        XCTAssertNil(discarded)
        XCTAssertFalse(FileManager.default.fileExists(atPath: preview.path))
        XCTAssertEqual(reopened.profile.bookmarks, [bookmark])
        XCTAssertEqual(reopened.profile.readingList, [bookmark])
        XCTAssertEqual(reopened.profile.shortcuts.map(\.address), [first.absoluteString])
        XCTAssertTrue(FileManager.default.fileExists(atPath: download.path))
    }

    func testWebsiteDataDeletionDistinguishesHistoryOneSiteAndAllSites() async throws {
        try await usingPersistentWebData { data in
            let fixture = try BrowserFixture()
            defer { fixture.remove() }
            let browser = await fixture.browser(data: data)
            let mode = data.httpCookieStore
            await mode.setCookie(try cookie("one", domain: "first.test"))
            await mode.setCookie(try cookie("two", domain: "second.test"))
            let all = await browser.library.websiteData()
            XCTAssertEqual(Set(all.map(\.displayName)), ["first.test", "second.test"])
            browser.library.clearHistory()
            let afterHistory = await mode.allCookies()
            XCTAssertEqual(Set(afterHistory.map(\.name)), ["one", "two"])

            let first = try XCTUnwrap(all.first { $0.displayName == "first.test" })
            await browser.library.clearWebsiteData(for: [first], type: WKWebsiteDataTypeLocalStorage)
            let afterStorage = await mode.allCookies()
            XCTAssertEqual(Set(afterStorage.map(\.name)), ["one", "two"])
            await browser.library.clearWebsiteData(for: [first])
            let afterOneSite = await browser.library.websiteData()
            XCTAssertEqual(afterOneSite.map(\.displayName), ["second.test"])
            let survivors = await mode.allCookies()
            XCTAssertEqual(survivors.map(\.name), ["two"])

            await browser.library.clearWebsiteData()
            let reopened = await fixture.browser(data: data)
            let afterAllSites = await reopened.library.websiteData()
            let cookies = await mode.allCookies()
            XCTAssertTrue(afterAllSites.isEmpty)
            XCTAssertTrue(cookies.isEmpty)
        }
    }

    func testHistoryPreservesWebsiteStorageAndCachesUntilWebsiteDataIsCleared() async throws {
        try await usingPersistentWebData { data in
            let fixture = try BrowserFixture()
            defer { fixture.remove() }
            let local = try LocalPageFixture { _ in ("text/html", Data("<title>Storage fixture</title>".utf8)) }
            let browser = await fixture.browser(data: data)
            await browser.privacy.prepareContentRules()
            let tab = browser.tabManager.newTab(url: try local.url("/storage"))
            // Detached, the tab's web content process drops to a background role and is suspended with its storage
            // write pending. Keep the tab's page on screen from its first load.
            var window: UIWindow?
            try await completedNavigation(of: tab) { window = try self.showing(tab.displayWebView()) }
            defer { window?.isHidden = true }
            let view = try XCTUnwrap(tab.loadedWebView)
            let written = try await view.callAsyncJavaScript("""
                localStorage.setItem("fixture", "kept");
                const cache = await caches.open("fixture");
                await cache.put("/cached", new Response("kept"));
                return localStorage.getItem("fixture") + ":" + await (await cache.match("/cached")).text();
                """, contentWorld: .page)
            XCTAssertEqual(written as? String, "kept:kept")
            browser.library.clearHistory()
            let records = await browser.library.websiteData()
            let types = records.reduce(into: Set<String>()) { $0.formUnion($1.dataTypes) }
            XCTAssertTrue(types.contains(WKWebsiteDataTypeLocalStorage))
            XCTAssertTrue(types.contains(WKWebsiteDataTypeFetchCache))

            await browser.library.clearWebsiteData(for: records, type: WKWebsiteDataTypeFetchCache)
            let afterCache = await browser.library.websiteData()
            XCTAssertFalse(afterCache.contains { $0.dataTypes.contains(WKWebsiteDataTypeFetchCache) })
            XCTAssertTrue(afterCache.contains { $0.dataTypes.contains(WKWebsiteDataTypeLocalStorage) })

            await browser.library.clearWebsiteData()
            let reopened = await fixture.browser(data: data)
            let after = await reopened.library.websiteData()
            XCTAssertFalse(after.contains { $0.dataTypes.contains(WKWebsiteDataTypeLocalStorage) })
            XCTAssertFalse(after.contains { $0.dataTypes.contains(WKWebsiteDataTypeFetchCache) })
            XCTAssertNotNil(view.window, "The tab's page was off screen, so WebKit could suspend its web content process")
        }
    }

    private func cookie(_ name: String, domain: String) throws -> HTTPCookie {
        try XCTUnwrap(HTTPCookie(properties: [
            .name: name, .value: "fixture", .domain: domain, .path: "/", .expires: Date.distantFuture
        ]))
    }

    private func usingPersistentWebData(_ test: (WKWebsiteDataStore) async throws -> Void) async throws {
        let id = UUID()
        addTeardownBlock { @MainActor in
            await WKWebsiteDataStore(forIdentifier: id)
                .removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
            // WebKit removes the empty directory once its web content process has detached.
            try? await WKWebsiteDataStore.remove(forIdentifier: id)
        }
        // WebKit runs the network process, which owns this store's disk storage, at background priority and suspends
        // its storage between requests while no page is on screen. A loaded runner then starves each request for
        // minutes. Keep a page on screen, as the browser window does.
        let data = WKWebsiteDataStore(forIdentifier: id)
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = data
        let page = WKWebView(frame: .zero, configuration: configuration)
        let window = try showing(page)
        defer { window.isHidden = true }
        guard await pageProcessAnswers(page) else { return }
        try await test(data)
    }
}
#endif
