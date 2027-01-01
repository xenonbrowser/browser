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

/// Pages with a form and a cookie, on a site that can hold one request. WebKit sends a GET again by itself when a server
/// closes its connection, so only a held request lets a test lose the connection once.
final class HeldSite: Sendable {
    let pages: LocalPageFixture
    private let held: OSAllocatedUnfairLock<String?>
    private let gate: DispatchSemaphore

    init() throws {
        let held = OSAllocatedUnfairLock<String?>(initialState: nil), gate = DispatchSemaphore(value: 0)
        (self.held, self.gate) = (held, gate)
        pages = try LocalPageFixture(setsCookies: ["/page": "visitor=private"]) { path in
            let holds = held.withLock { held in
                guard held == path else { return false }
                held = nil
                return true
            }
            if holds, gate.wait(timeout: .now() + 15) != .success { XCTFail("\(path) was never released") }
            return ("text/html", Data("<title>\(path)</title><form method='post' action='/sent'></form>".utf8))
        }
    }

    func hold(_ path: String) { held.withLock { $0 = path } }
    func release() { gate.signal() }
}

extension BrowserSessionTests {
    func testOnlyOneWindowOffersAnInterruptedForegroundSession() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let first = await fixture.browser()
        first.returnToForeground()
        XCTAssertNil(first.interruptedSession)
        first.noteBackgrounding()
        let clean = await fixture.browser()
        clean.returnToForeground()
        XCTAssertNil(clean.interruptedSession, "Background eviction is a clean exit")

        let second = fixture.launch(sceneID: "second", sharing: clean)
        await second.tabManager.finishRestoration()
        second.returnToForeground()
        XCTAssertNil(second.interruptedSession)
        clean.noteBackgrounding()
        // Simulate losing the process with the second scene still active.
        let relaunched = await fixture.browser()
        relaunched.returnToForeground()
        let interruption = try XCTUnwrap(relaunched.interruptedSession)
        let other = fixture.launch(sceneID: "other", sharing: relaunched)
        await other.tabManager.finishRestoration()
        other.returnToForeground()
        XCTAssertNil(other.interruptedSession)
        relaunched.interruptedSession = nil
        relaunched.noteBackgrounding()
        relaunched.returnToForeground()
        XCTAssertNil(relaunched.interruptedSession)
        let next = await fixture.browser()
        next.returnToForeground()
        XCTAssertNotEqual(try XCTUnwrap(next.interruptedSession), interruption)
    }

    func testDefaultBrowserOfferWaitsForHighlightDismissal() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        fixture.defaults.set("0.0.0", forKey: "xenon.version")
        fixture.defaults.set(true, forKey: "xenon.walkthrough.seen")
        let browser = await fixture.browser()
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        var opportunities = 0
        func startPageVisible() -> Bool {
            opportunities += 1
            return true
        }
        XCTAssertTrue(browser.beginHighlights())
        await browser.prepareDefaultBrowserOffer(in: tab, isVisible: startPageVisible)
        XCTAssertEqual(opportunities, 0, "The upgrade still owns the start page")
        browser.dismissHighlights()
        await browser.prepareDefaultBrowserOffer(in: tab, isVisible: startPageVisible)
        XCTAssertEqual(opportunities, 1)
    }

    func testHighlightsWaitForOneRegularWindowAndSurviveInterruption() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        fixture.defaults.set("0.0.0", forKey: "xenon.version")
        fixture.defaults.set(true, forKey: "xenon.walkthrough.seen")
        fixture.defaults.set(false, forKey: BrowserTab.cookiePopupsKey)
        fixture.defaults.set(["internal:offline"], forKey: BrowserStore.Keys.pendingHighlights)
        let first = await fixture.browser()
        let other = fixture.launch(sceneID: "other", sharing: first)
        await other.tabManager.finishRestoration()
        XCTAssertFalse(first.profile.updates.owesNotes)
        let regular = try XCTUnwrap(first.tabManager.selectedTab)
        let secret = first.tabManager.newTab(isPrivate: true)
        XCTAssertFalse(first.beginHighlights())
        first.tabManager.select(regular)
        first.tabManager.splitTabID = secret.id
        XCTAssertFalse(first.beginHighlights())
        first.tabManager.splitTabID = nil
        first.pendingEntry = .init(url: URL(string: "https://incoming.example")!)
        XCTAssertFalse(first.beginHighlights())
        first.pendingEntry = nil
        XCTAssertTrue(first.beginHighlights())
        XCTAssertFalse(other.beginHighlights())
        first.deferHighlights()
        XCTAssertFalse(first.beginHighlights())
        XCTAssertTrue(other.beginHighlights())
        other.profile.discard(sceneID: "other")
        let replacement = fixture.launch(sceneID: "replacement", sharing: first)
        await replacement.tabManager.finishRestoration()
        XCTAssertTrue(replacement.beginHighlights(), "Discarding the presenting window must release its reservation")
        other.dismissHighlights()
        replacement.deferHighlights()

        let resumed = await fixture.browser()
        XCTAssertTrue(resumed.beginHighlights())
        resumed.dismissHighlights()
        let acknowledged = await fixture.browser()
        XCTAssertFalse(acknowledged.beginHighlights())
        XCTAssertEqual(fixture.defaults.stringArray(forKey: BrowserStore.Keys.pendingHighlights), ["internal:offline"])
        XCTAssertFalse(acknowledged.profile.updates.replayHighlights.isEmpty)
        XCTAssertFalse(fixture.defaults.bool(forKey: BrowserTab.cookiePopupsKey))

        // An older profile may still have its own version stamp from before
        // highlights belonged to the installation. Switching is not an upgrade.
        let profiles = BrowserProfiles(original: acknowledged.profile, support: fixture.directory)
        let work = profiles.create(name: "Work")
        let window = try XCTUnwrap(profiles.assign(work, to: "single"))
        await window.tabManager.finishRestoration()
        window.profile.defaults.set("0.0.0", forKey: "xenon.version")
        _ = profiles.assign(nil, to: "single")
        let reopened = BrowserProfiles(original: fixture.launch().profile, support: fixture.directory)
        let switched = try XCTUnwrap(reopened.assign(work, to: "single"))
        await switched.tabManager.finishRestoration()
        XCTAssertFalse(switched.hasPendingUpdate, "Switching profiles must not queue What’s New again")
        XCTAssertFalse(switched.beginHighlights())
        XCTAssertEqual(switched.profile.updates.replayHighlights.map(\.id), acknowledged.profile.updates.replayHighlights.map(\.id))
        await reopened.remove(work)
    }

    func testRendererLossBeforeFirstPaintOffersRecoveryWithoutReplayingThePage() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let page = try XCTUnwrap(URL(string: "https://restore.example/"))
        try fixture.write([BrowserFixture.Tab(title: "Restore", url: page, group: nil, selected: true)],
                          key: "browser.session.v1")
        let browser = await fixture.browser()
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        tab.snapshots.showAtLaunch(UIImage(), scrolledTo: 10)
        let view = tab.displayWebView()
        tab.webViewWebContentProcessDidTerminate(view)
        XCTAssertTrue(tab.snapshots.hasDrawn)
        XCTAssertNil(tab.snapshots.launchPicture)
        XCTAssertNotNil(tab.lastError)
        XCTAssertEqual(tab.pageError?.kind, .crashed)
        XCTAssertTrue(tab.canRetryFailedNavigation)
        XCTAssertFalse(view.isLoading)
        XCTAssertTrue(browser.profile.history.isEmpty)
        tab.load(URL(string: "about:blank")!)
        XCTAssertNil(tab.lastError)
        XCTAssertNil(tab.pageError)
        XCTAssertEqual(tab.url?.absoluteString, "about:blank")
    }

    func testInterruptedFirstNavigationRetiresItsCover() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let tab = browser.tabManager.newTab(url: URL(string: "https://waiting.example/"))
        let view = tab.displayWebView()
        tab.snapshots.showAtLaunch(UIImage(), scrolledTo: 0)
        tab.webView(view, didFailProvisionalNavigation: nil, withError: URLError(.cancelled))
        XCTAssertNil(tab.snapshots.launchPicture)
        XCTAssertTrue(tab.snapshots.hasDrawn)
        XCTAssertNil(tab.lastError)
        XCTAssertEqual(tab.title, "waiting.example", "The empty tab must be identifiable in Tabs")
    }

    func testSceneChangeReturnsBeforeSnapshotObserversRun() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let key = "browser.session.v1"
        let saved = expectation(description: "The latest tab reached defaults")
        let last = try XCTUnwrap(URL(string: "about:blank#last"))
        let observer = NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification, object: fixture.defaults)
            .first { @Sendable in
                guard let data = ($0.object as? UserDefaults)?.data(forKey: key) else { return false }
                return String(decoding: data, as: UTF8.self).contains("#last")
            }.sink { @Sendable _ in saved.fulfill() }
        defer { observer.cancel() }
        browser.tabManager.newTab(url: URL(string: "about:blank#first"))
        browser.tabManager.noteLeaving()
        browser.noteBackgrounding()
        browser.tabManager.newTab(url: last)
        browser.tabManager.noteLeaving()
        XCTAssertEqual(fixture.defaults.writeCount(key), 0, "Scene changes must return without draining the writer")
        await fulfillment(of: [saved], timeout: 15)
        XCTAssertEqual(try fixture.read([BrowserFixture.Tab].self, key: key).last?.url, last)
    }

    func testDamagedRowsLeaveTheRestOfEachSavedListInOrder() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let urls = try ["first", "last"].map { try XCTUnwrap(URL(string: "https://\($0).example/")) }
        func damage<T: Encodable>(_ rows: [T], key: String) throws {
            let data = try JSONEncoder().encode(rows)
            var objects = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [Any])
            objects.insert(["title": "sensitive marker", "url": 4], at: 1)
            fixture.defaults.set(try JSONSerialization.data(withJSONObject: objects), forKey: key)
        }
        try damage(urls.map { BrowserFixture.Tab(title: "Page", url: $0, group: nil, selected: nil) }, key: "browser.session.v1")
        let now = Date()
        let pages = urls.map { Bookmark(title: "Page", url: $0, createdAt: now) }
        for key in ["browser.bookmarks.v1", "browser.readingList.v1", "browser.recentlyClosed.v1"] {
            try damage(pages, key: key)
        }
        try damage(urls.map { QuickLink(title: "Page", address: $0.absoluteString) }, key: "browser.shortcuts.v1")
        try damage(urls.map { HistoryEntry(title: "Page", url: $0, lastVisitedAt: now) }, key: "browser.history.v1")
        DiagnosticLog.clear()
        defer { DiagnosticLog.clear() }
        let browser = await fixture.browser()
        XCTAssertEqual(browser.tabManager.tabs.compactMap(\.url), urls)
        XCTAssertEqual(browser.tabManager.recentlyClosed.compactMap(\.url), urls)
        XCTAssertEqual(browser.profile.bookmarks, pages)
        XCTAssertEqual(browser.profile.readingList, pages)
        XCTAssertEqual(browser.profile.shortcuts.map(\.address), urls.map(\.absoluteString))
        XCTAssertEqual(browser.profile.history.map(\.url), urls)
        XCTAssertTrue(DiagnosticLog.text.contains("Skipped 1 unreadable"))
        XCTAssertFalse(DiagnosticLog.text.contains("sensitive marker"))
    }

    func testUnreadableSessionKeepsOneRecoveryCopyAcrossSaves() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let key = "browser.session.v1"
        let corrupt = Data("[{".utf8)
        fixture.defaults.set(corrupt, forKey: key)
        let browser = await fixture.browser()
        XCTAssertEqual(fixture.defaults.data(forKey: key), corrupt)
        await browser.tabManager.noteLeaving().value
        XCTAssertEqual(fixture.defaults.data(forKey: key + ".unreadable"), corrupt)
        XCTAssertEqual(try fixture.read([BrowserFixture.Tab].self, key: key).count, 1)
        fixture.defaults.set(Data("[null]".utf8), forKey: key)
        let next = await fixture.browser()
        await next.tabManager.noteLeaving().value
        XCTAssertEqual(fixture.defaults.data(forKey: key + ".unreadable"), corrupt)
        XCTAssertEqual(fixture.defaults.writeCount(key + ".unreadable"), 1)
    }

    func testEmptyWindowAddressRestoresAsABlankTabBesideItsOpener() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let page = try XCTUnwrap(URL(string: "about:blank#opener"))
        try fixture.write([BrowserFixture.Tab(title: "Opener", url: page, group: nil, selected: true)], key: "browser.session.v1")
        let browser = await fixture.browser()
        let opener = try XCTUnwrap(browser.tabManager.selectedTab)
        let empty = try XCTUnwrap(URLComponents().url)
        XCTAssertTrue(empty.absoluteString.isEmpty)
        _ = try XCTUnwrap(browser.tabManager.openWindow(opener.displayWebView().configuration, url: empty, prompt: nil, from: opener))
        await browser.tabManager.noteLeaving().value
        let restored = await fixture.browser()
        XCTAssertEqual(restored.tabManager.tabs.map(\.url), [page, nil])
    }

    func testLibraryMigrationRetainsLegacyBytesUntilFilesAreVerified() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let directory = fixture.directory.appending(path: "Library")
        let page = Bookmark(title: "Saved", url: try XCTUnwrap(URL(string: "https://saved.example/")))
        let visit = HistoryEntry(title: page.title, url: page.url)
        let favorite = QuickLink(title: page.title, address: page.url.absoluteString)
        let keys = BrowserStore.Keys.self
        try fixture.write([page], key: keys.bookmarks)
        try fixture.write([page], key: keys.readingList)
        try fixture.write([visit], key: keys.history)
        try fixture.write([favorite], key: keys.shortcuts)
        let originals = try Dictionary(uniqueKeysWithValues: [keys.bookmarks, keys.readingList, keys.history, keys.shortcuts].map {
            ($0, try XCTUnwrap(fixture.defaults.data(forKey: $0)))
        })

        // A regular file where the directory belongs makes creation fail even on a privileged host.
        try Data().write(to: directory)
        let blocked = await fixture.browser()
        await blocked.profile.snapshots.finish()
        XCTAssertEqual(blocked.profile.bookmarks, [page])
        for (key, bytes) in originals { XCTAssertEqual(fixture.defaults.data(forKey: key), bytes) }
        try FileManager.default.removeItem(at: directory)
        let upgraded = await fixture.browser()
        await upgraded.profile.snapshots.finish()
        for (key, bytes) in originals {
            XCTAssertNil(fixture.defaults.object(forKey: key), "Legacy collection still in preferences: \(key)")
            XCTAssertEqual(try Data(contentsOf: directory.appending(path: key + ".json")), bytes)
        }
        let restored = await fixture.browser()
        XCTAssertEqual(restored.profile.bookmarks, [page])
        XCTAssertEqual(restored.profile.readingList, [page])
        XCTAssertEqual(restored.profile.history, [visit])
        XCTAssertEqual(restored.profile.shortcuts, [favorite])
    }

    func testRevisitingTheOldestPageAtCapacityKeepsItsIdentityAndEvictsOnlyTheNextOldest() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let base = try XCTUnwrap(URL(string: "https://history.example/"))
        let visits = (0..<1_000).map { HistoryEntry(title: "Saved", url: base.appending(path: String($0))) }
        let key = BrowserStore.Keys.history
        try fixture.write(visits, key: key)
        let browser = await fixture.browser()
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let target = try XCTUnwrap(URL(string: "https://history.example/999#section"))
        let before = fixture.defaults.writeCount(key)
        browser.library.recordNavigation(tab: tab, url: target, title: "Revisited", countsAsVisit: true)
        browser.library.recordNavigation(tab: tab, url: base, title: "New", countsAsVisit: true)
        await browser.tabManager.noteLeaving().value
        XCTAssertEqual(fixture.defaults.writeCount(key), before, "Visits should not write preferences")
        let restored = await fixture.browser()
        let history = restored.profile.history
        XCTAssertEqual(history.count, 1_000)
        XCTAssertEqual(history.first?.url, base)
        XCTAssertEqual(history.dropFirst().first?.id, visits[999].id)
        XCTAssertEqual(history.dropFirst().first?.visitCount, 2)
        XCTAssertEqual(history.last?.id, visits[997].id)
    }

    func testLaunchDoesNotReadTheLibraryOnMain() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let page = try XCTUnwrap(URL(string: "https://history.example/"))
        let entry = HistoryEntry(title: "Visit", url: page)
        try fixture.write(Array(repeating: entry, count: 1_000), key: "browser.history.v1")
        let browser = fixture.launch()
        XCTAssertNotNil(browser.tabManager.selectedTab)
        await browser.tabManager.finishRestoration()
        XCTAssertEqual(browser.profile.history.count, 1_000)
        XCTAssertEqual(fixture.defaults.historyReads, 1)
        XCTAssertFalse(fixture.defaults.readLibraryOnMain)
        XCTAssertEqual(fixture.defaults.launchReadsOnMain, [])
    }

    func testBangEditsDuringRestoreStayWithTheirProfileAcrossRelaunch() async throws {
        let first = try BrowserFixture()
        defer { first.remove() }
        let other = try BrowserFixture()
        defer { other.remove() }
        let shortcut = try BangShortcut.custom(key: "tasks", name: "Tasks", template: "https://tasks.example/{query}")
        var saved = BrowserPreferences()
        saved.bangs.save(shortcut)
        try first.write(saved, key: BrowserStore.Keys.preferences)
        let browser = first.launch()
        let added = try BangShortcut.custom(key: "work", name: "Work", template: "https://work.example/{query}")
        browser[editing: \.preferences].bangs.save(added)
        browser[editing: \.preferences].bangs.setFavorite(true, key: "work")
        await browser.tabManager.finishRestoration()
        await browser.profile.snapshots.finish()
        let loaded = await first.browser()
        let isolated = await other.browser()
        let resolver = BangResolver(bangs: loaded.profile.preferences.bangs)
        XCTAssertEqual(resolver["tasks"], shortcut)
        XCTAssertEqual(resolver.favorites, [added])
        XCTAssertEqual(isolated.profile.preferences.bangs, BangPreferences())
    }

    func testColdReturnUsesTheSavedBangInsteadOfTheBundledSite() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let shortcut = BangShortcut(key: "w", name: "Work", destinationTemplate: "https://work.example/{query}",
                                    homepage: try XCTUnwrap(URL(string: "https://work.example")))
        try fixture.write(["bangs": ["custom": [shortcut]]], key: BrowserStore.Keys.preferences)
        let browser = fixture.launch()
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        browser.navigate("!w draft", in: tab)
        XCTAssertNil(tab.url, "Do not send a profile search to the built-in site during restore")
        await browser.tabManager.finishRestoration()
        XCTAssertEqual(tab.url?.absoluteString, "https://work.example/draft")
        XCTAssertFalse(browser.profile.pastSearches.contains("!w draft"))
        await browser.tabManager.noteLeaving().value
        let reopened = await fixture.browser()
        let data = try JSONEncoder().encode(reopened.profile.searchHistory)
        let rows = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        XCTAssertEqual(rows.compactMap { $0["bang"] as? String }, ["w"], "Remember only the submitted shortcut")
        XCTAssertNil(rows.first?["query"])
        XCTAssertTrue(reopened.profile.pastSearches.isEmpty)
    }

    func testColdSearchOnlySubmitsToTheSavedProvider() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        try fixture.write(BrowserPreferences(searchEngine: .brave), key: BrowserStore.Keys.preferences)
        let browser = fixture.launch()
        let typed = try XCTUnwrap(browser.tabManager.selectedTab)
        let explicit = browser.tabManager.newTab(select: false)
        let replaced = browser.tabManager.newTab(select: false)
        let refused = browser.tabManager.newTab(select: false)
        let credentials = "user:pass@example.com/"
        let direct = try XCTUnwrap(URL(string: "https://example.org/"))
        // No suspension before these submissions. The settings task cannot publish yet.
        browser.navigate("first query", in: typed)
        browser.navigate(credentials, in: refused)
        browser.search("example.com", in: explicit)
        browser.search("superseded", in: replaced)
        browser.navigate(direct.absoluteString, in: replaced)
        XCTAssertEqual(replaced.url, direct)
        XCTAssertNil(typed.url, "Return chose a provider before settings arrived")
        XCTAssertNil(explicit.url, "Explicit search chose a provider before settings arrived")
        await browser.tabManager.finishRestoration()
        XCTAssertEqual(typed.url, SearchEngine.brave.searchURL(for: "first query"))
        XCTAssertEqual(explicit.url, SearchEngine.brave.searchURL(for: "example.com"))
        XCTAssertEqual(replaced.url, direct)
        XCTAssertFalse(browser.profile.pastSearches.contains("superseded"))
        XCTAssertNil(refused.url)
        XCTAssertEqual(refused.refusedAddress?.settingAllows, true, "Nothing opened, so the tab has to say why")
        browser.navigate("https://" + credentials, in: refused)
        XCTAssertNil(refused.url)
        browser.search(credentials, in: refused)
        XCTAssertNil(refused.url)
        XCTAssertFalse(browser.profile.pastSearches.contains(credentials))
        fixture.defaults.set(true, forKey: "xenon.address.allowSignIn")
        browser.search(credentials, in: refused)
        XCTAssertNil(refused.url, "Opting in must never enable a credentialed search")
        browser.navigate("https://bank.com@other.example/", in: refused)
        XCTAssertNil(refused.url, "A user name alone must not hide the destination")
        browser.navigate(credentials, in: refused)
        XCTAssertEqual(refused.url?.absoluteString, "https://example.com/")
        XCTAssertNil(refused.refusedAddress)
    }

    func testEarlyLinkChoicesPreserveUneditedSitesSchemesAndApps() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let key = BrowserStore.Keys.links
        var expected = LinkRules()
        expected.sites["saved.example"] = LinkRule(opens: false)
        expected.schemes["maps"] = .deny
        expected.offered["Saved"] = true
        expected.otherSchemes = .allow
        try fixture.write(expected, key: key)
        let browser = fixture.launch()
        browser[editing: \.linkRules].otherSites = .deny
        browser[editing: \.linkRules].offered["Other"] = false
        expected.otherSites = .deny
        expected.offered["Other"] = false
        await browser.tabManager.finishRestoration()
        await browser.profile.snapshots.finish()
        XCTAssertEqual(browser.profile.linkRules, expected)
        XCTAssertEqual(try fixture.read(LinkRules.self, key: key), expected)
    }

    func testResetAllDuringLaunchClearsUnreadLinkRulesButKeepsLaterEdits() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let key = BrowserStore.Keys.links
        var saved = LinkRules()
        saved.schemes["maps"] = .deny
        try fixture.write(saved, key: key)
        let browser = fixture.launch()
        browser.profile.resetLinkRules()
        browser[editing: \.linkRules].otherSites = .allow
        await browser.tabManager.finishRestoration()
        await browser.profile.snapshots.finish()
        var expected = LinkRules()
        expected.otherSites = .allow
        XCTAssertEqual(try fixture.read(LinkRules.self, key: key), expected)
    }

    func testPrivacyEditDuringLaunchPreservesUnrelatedPreferences() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let engine = try XCTUnwrap(SearchEngine(name: "Custom", searchTemplate: "https://example.org/find?q=%s"))
        var expected = BrowserPreferences(searchEngine: engine)
        expected.privacy.blockAds = false
        expected.privacy.blockScripts = true
        try fixture.write(expected, key: BrowserStore.Keys.preferences)
        let browser = fixture.launch()
        browser[editing: \.preferences].privacy.sendGlobalPrivacyControl = false
        expected.privacy.sendGlobalPrivacyControl = false
        await browser.tabManager.finishRestoration()
        await browser.profile.snapshots.finish()
        XCTAssertEqual(browser.profile.preferences, expected)
        XCTAssertEqual(try fixture.read(BrowserPreferences.self, key: BrowserStore.Keys.preferences), expected)
    }

    func testEarlySiteChoicesKeepTheSitesOtherSavedChoices() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let saved = SiteSettings(zoom: 1.5, darkPage: true, desktop: true, reader: true, popUpBanners: false,
                                 location: false, clearCamera: true)
        let names = ["zoomed.example", "cleared.example", "reset.example"]
        try fixture.write(Dictionary(uniqueKeysWithValues: names.map { ($0, saved) }), key: BrowserStore.Keys.sites)
        try fixture.write(["reset.example", "shown.example", "untouched.example"], key: BrowserStore.Keys.shieldExceptions)
        let browser = fixture.launch()
        // No suspension before these choices. The saved settings cannot publish yet.
        let tabs = (names + ["shown.example"]).map {
            browser.tabManager.newTab(select: false, url: URL(string: "https://\($0)/"))
        }
        browser.privacy.setZoom(1.25, for: tabs[0])
        browser.privacy.setZoom(nil, for: tabs[1])
        browser.privacy.resetSite(for: tabs[2])
        for _ in 0..<2 { browser.privacy.toggleShields(for: tabs[3]) }
        await browser.tabManager.finishRestoration()
        await browser.tabManager.noteLeaving().value

        var zoomed = saved, cleared = saved
        zoomed.zoom = 1.25
        cleared.zoom = nil
        let expected = ["zoomed.example": zoomed, "cleared.example": cleared]
        XCTAssertEqual(browser.profile.siteSettings, expected)
        XCTAssertEqual(try fixture.read([String: SiteSettings].self, key: BrowserStore.Keys.sites), expected)
        XCTAssertEqual(browser.profile.shieldExceptions, ["untouched.example"], "Turning shields off and on again is a choice")
        let reopened = await fixture.browser()
        XCTAssertEqual(reopened.profile.siteSettings, expected)
        XCTAssertEqual(reopened.profile.shieldExceptions, ["untouched.example"])
    }

    func testEarlyPrivateSiteChoicesInheritTheSavedOnesAndStayPrivate() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let saved = SiteSettings(zoom: 1.5, darkPage: true, desktop: true, reader: true, location: false)
        let sites = ["secret.example": saved, "reset.example": saved]
        try fixture.write(sites, key: BrowserStore.Keys.sites)
        try fixture.write(["reset.example"], key: BrowserStore.Keys.shieldExceptions)
        let browser = fixture.launch()
        let secret = browser.tabManager.newTab(isPrivate: true, select: false, url: URL(string: "https://secret.example/"))
        let reset = browser.tabManager.newTab(isPrivate: true, select: false, url: URL(string: "https://reset.example/"))
        browser.privacy.setZoom(2, for: secret)
        browser.privacy.resetSite(for: reset)
        await browser.tabManager.finishRestoration()
        await browser.tabManager.noteLeaving().value

        XCTAssertEqual(secret.siteSettings(secret.url), SiteSettings(zoom: 2, desktop: true, reader: true))
        XCTAssertFalse(browser.privacy.siteHasOwnSettings(reset.url, in: reset))
        XCTAssertEqual(browser.profile.siteSettings, sites)
        XCTAssertEqual(browser.profile.shieldExceptions, ["reset.example"])
        XCTAssertEqual(try fixture.read([String: SiteSettings].self, key: BrowserStore.Keys.sites), sites)
    }

    func testAnEarlyAddressIsCleanedOnlyAsTheSavedSettingsSay() async throws {
        let site = try LocalPageFixture { _ in ("text/html", Data("<p>Page</p>".utf8)) }
        defer { withExtendedLifetime(site) {} }
        let host = try XCTUnwrap(site.url().host)
        var optedOut = BrowserPreferences()
        optedOut.privacy.stripTrackingParameters = false
        for (preferences, exceptions, cleans) in [(BrowserPreferences(), [], true), (optedOut, [], false),
                                                  (BrowserPreferences(), [host], false)] as [(_, [String], _)] {
            let name = "strip=\(preferences.privacy.stripTrackingParameters) exceptions=\(exceptions)"
            let fixture = try BrowserFixture()
            defer { fixture.remove() }
            try fixture.write(preferences, key: BrowserStore.Keys.preferences)
            try fixture.write(exceptions, key: BrowserStore.Keys.shieldExceptions)
            fixture.defaults.set(true, forKey: ToolbarOptions.addressSignInKey)
            func address(_ page: String, clean: Bool) throws -> URL {
                try site.url("/\(page)?q=\(cleans)\(exceptions.count)\(clean ? "" : "&utm_source=mail")")
            }
            let browser = fixture.launch()
            let typed = try XCTUnwrap(browser.tabManager.selectedTab)
            // No suspension before these addresses. The saved settings cannot publish yet.
            let raw = try address("typed", clean: false)
            browser.navigate(raw.absoluteString.replacingOccurrences(of: "://", with: "://user:pass@"), in: typed)
            let added = browser.tabManager.newTab(select: false, url: try address("new", clean: false))
            let secret = browser.tabManager.newTab(isPrivate: true, select: false, url: try address("private", clean: false))
            browser.open(.init(url: try address("incoming", clean: false), incoming: true))
            let incoming = try XCTUnwrap(browser.tabManager.selectedTab)
            XCTAssertEqual(typed.url?.path, "/typed", "The requested address shows at once")
            await browser.tabManager.finishRestoration()
            await browser.tabManager.noteLeaving().value

            let pages = [("typed", typed), ("new", added), ("private", secret), ("incoming", incoming)]
            for (page, tab) in pages { XCTAssertEqual(tab.url, try address(page, clean: cleans), "\(page) \(name)") }
            XCTAssertEqual(typed.dialogs.addressSignIn?.url, typed.url, "The sign-in belongs to the address that opens, \(name)")
            XCTAssertEqual(try fixture.read([BrowserFixture.Tab].self, key: "browser.session.v1").map(\.url),
                           try ["typed", "new", "incoming"].map { try address($0, clean: cleans) }, name)
            let totals = try await fixture.totals(of: browser)
            XCTAssertEqual(totals.counts["linksCleaned"], cleans ? 3 : nil, name)

            await browser.privacy.prepareContentRules()
            await completedNavigation(of: incoming) { _ = incoming.displayWebView() }
            XCTAssertEqual(site.count(try requestPath(address("incoming", clean: cleans))), 1, name)
            XCTAssertEqual(site.count(try requestPath(address("incoming", clean: !cleans))), 0, name)
        }
    }

    private func requestPath(_ url: URL) throws -> String { url.path + "?" + (try XCTUnwrap(url.query)) }

    func testControlsRemainUsableWhileTheSettingsAreHeld() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let saved = SiteSettings(desktop: true, location: false)
        try fixture.write(["typed.example": saved], key: BrowserStore.Keys.sites)
        let started = expectation(description: "Settings read is waiting")
        let release = DispatchSemaphore(value: 0)
        fixture.defaults.beforeSettingsRead = {
            started.fulfill()
            if release.wait(timeout: .now() + 15) != .success { XCTFail("Controls waited on the saved settings") }
        }
        let browser = fixture.launch()
        await fulfillment(of: [started], timeout: 15)
        let front = try XCTUnwrap(browser.tabManager.selectedTab)
        let page = try XCTUnwrap(URL(string: "https://typed.example/?q=1&utm_source=mail"))
        front.editingAddress = true
        browser.navigate(page.absoluteString, in: front)
        front.editingAddress = false
        XCTAssertEqual(front.url, page, "Return shows the requested address before its settings are known")
        browser.privacy.setZoom(1.25, for: front)
        XCTAssertEqual(front.effectiveZoom, 1.25)
        let link = try XCTUnwrap(URL(string: "https://incoming.example/"))
        browser.open(.init(url: link, incoming: true))
        let other = try XCTUnwrap(browser.tabManager.selectedTab)
        XCTAssertEqual(other.url, link)
        browser.tabManager.openInSplitView(front)
        XCTAssertTrue(browser.tabManager.splitTab === front)
        browser.tabManager.select(front)
        XCTAssertTrue(browser.tabManager.splitTab === other)
        browser.tabManager.close(other)
        XCTAssertEqual(browser.tabManager.tabs.map(\.id), [front.id])
        XCTAssertEqual(fixture.defaults.launchReadsOnMain, [])
        release.signal()
        await browser.tabManager.finishRestoration()
        XCTAssertEqual(front.url?.absoluteString, "https://typed.example/?q=1")
        XCTAssertEqual(front.siteSettings(front.url), SiteSettings(zoom: 1.25, desktop: true, location: false))
        await browser.tabManager.noteLeaving().value
    }

    func testAddressAndSplitRemainUsableWhileTheLibraryIsHeld() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let first = URL(string: "https://first.example/")!
        let second = URL(string: "https://second.example/")!
        try fixture.write([Bookmark(title: "First", url: first)], key: "browser.bookmarks.v1")
        try fixture.write([HistoryEntry(title: "First", url: first)], key: "browser.history.v1")
        let started = expectation(description: "Library read is waiting")
        let release = DispatchSemaphore(value: 0)
        fixture.defaults.beforeLibraryRead = {
            started.fulfill()
            if release.wait(timeout: .now() + 15) != .success { XCTFail("Controls waited on storage") }
        }
        let browser = fixture.launch()
        await fulfillment(of: [started], timeout: 15)
        XCTAssertFalse(browser.tabManager.startPageReady, "The start page must not draw before its favorites and history are read")
        let front = try XCTUnwrap(browser.tabManager.selectedTab)
        let other = browser.tabManager.newTab(isPrivate: true, select: false, url: first)
        browser.tabManager.openInSplitView(other)
        browser.navigate(second.absoluteString, in: front)
        browser.library.toggleBookmark(for: front)
        browser.library.clearHistory()
        let saving = browser.tabManager.noteLeaving()
        browser.tabManager.select(other)
        XCTAssertTrue(browser.tabManager.splitTab === front)
        XCTAssertEqual(front.url, second)
        browser.tabManager.close(other)
        XCTAssertTrue(browser.tabManager.selectedTab === front)
        release.signal()
        await saving.value
        let pages = try fixture.read([Bookmark].self, key: "browser.bookmarks.v1")
        XCTAssertEqual(pages.map(\.url), [second, first])
        XCTAssertNil(fixture.defaults.data(forKey: BrowserStore.Keys.history))
        XCTAssertFalse(FileManager.default.fileExists(atPath: browser.profile.snapshots.libraryFile(BrowserStore.Keys.history).path))
        XCTAssertEqual(try fixture.read([BrowserFixture.Tab].self, key: "browser.session.v1").map(\.url), [second])
    }

    func testTabsRemainUsableWhileThePageScriptsAreHeld() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let site = try LocalPageFixture { _ in ("text/html", Data("<title>Ready</title>".utf8)) }
        defer { withExtendedLifetime(site) {} }
        let address = try site.url()
        let browser = await fixture.browser()
        defer { browser.tabManager.noteLeaving() }
        await browser.privacy.prepareContentRules()
        await PageScripts.load()
        let read = PageScripts.reading
        let (gate, release) = AsyncStream.makeStream(of: Void.self)
        PageScripts.reading = Task { for await _ in gate {} }
        PageScripts.loaded = false
        defer {
            release.finish()
            PageScripts.reading = read
            PageScripts.loaded = true
        }
        let tab = browser.tabManager.newTab()
        let other = browser.tabManager.newTab(isPrivate: true)
        browser.tabManager.close(other)
        browser.tabManager.select(tab)
        // Leaving a blank tab drops its page, so take the one that stays.
        let view = tab.displayWebView()
        XCTAssertTrue(view.configuration.userContentController.userScripts.isEmpty, "Opening a tab joined the script read")
        tab.reader.toggleReader()
        await completedNavigation(of: tab) { tab.load(address) } during: {
            XCTAssertFalse(tab.committed, "A page opened without its scripts")
            XCTAssertFalse(tab.reader.readerUnavailable, "Reader ran without its script")
            release.finish()
        }
        XCTAssertTrue(view.configuration.userContentController.userScripts.contains { $0.source.contains("xenonBlockedPopUp") })
    }

    private func launchHoldingSession(_ fixture: BrowserFixture) async -> (BrowserStore, DispatchSemaphore) {
        let reading = expectation(description: "The saved tabs are being read")
        let held = DispatchSemaphore(value: 0)
        let first = OSAllocatedUnfairLock(initialState: true)
        // Only this window's first read waits, and every exit releases it.
        fixture.defaults.beforeSessionRead = {
            guard first.withLock({ defer { $0 = false }; return $0 }) else { return }
            reading.fulfill()
            if !Self.signalled(held) { XCTFail("The saved tabs were never released") }
        }
        let browser = fixture.launch()
        await fulfillment(of: [reading], timeout: 15)
        return (browser, held)
    }

    func testColdEntriesReplaceOnlyTheUnusedLaunchTab() async throws {
        let saved = try XCTUnwrap(URL(string: "https://saved.example/"))
        let external = try XCTUnwrap(URL(string: "https://incoming.example/"))
        for url in [BrowserEntry.link("search"), BrowserEntry.link("new"), BrowserEntry.link("private"), external] {
            let fixture = try BrowserFixture()
            defer { fixture.remove() }
            try fixture.write([BrowserFixture.Tab(title: "Saved", url: saved, group: nil, selected: true)],
                              key: "browser.session.v1")
            let browser = fixture.launch()
            browser.privacy.setAlwaysOpenPrivateTabs(url == external)
            // No suspension until the incoming action has selected its destination.
            browser.open(url)
            let target = try XCTUnwrap(browser.tabManager.selectedTab)
            await browser.tabManager.finishRestoration()
            XCTAssertTrue(browser.tabManager.selectedTab === target, url.absoluteString)
            XCTAssertEqual(target.isPrivate, url == external || url == BrowserEntry.link("private"))
            XCTAssertEqual(browser.tabManager.tabs.map(\.url), [saved, url == external ? external : nil], url.absoluteString)
            await browser.profile.snapshots.finish()
            let session = try fixture.read([BrowserFixture.Tab].self, key: "browser.session.v1")
            XCTAssertEqual(session.map(\.url), target.isPrivate ? [saved] : [saved, nil], url.absoluteString)
            if target.isPrivate { XCTAssertEqual(session.first?.selected, true) }
        }
    }

    func testClosingTheLaunchTabRestoresTheSavedSelection() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let front = try XCTUnwrap(URL(string: "https://front.example/"))
        try fixture.write([BrowserFixture.Tab(title: "Other", url: nil, group: nil, selected: nil),
                           BrowserFixture.Tab(title: "Front", url: front, group: nil, selected: true)],
                          key: "browser.session.v1")
        let browser = fixture.launch()
        browser.tabManager.close(try XCTUnwrap(browser.tabManager.selectedTab))
        await browser.tabManager.finishRestoration()
        XCTAssertEqual(browser.tabManager.selectedTab?.url, front)
        XCTAssertEqual(browser.tabManager.selectedTabID, browser.tabManager.tabs.last?.id)
    }

    func testEmptyGroupChosenDuringRestoreKeepsItsSelection() async throws {
        for closeFirst in [false, true] {
            let fixture = try BrowserFixture()
            defer { fixture.remove() }
            let saved = TabGroup(name: "Saved")
            let empty = TabGroup(name: "Empty")
            let page = try XCTUnwrap(URL(string: "https://front.example/"))
            try fixture.write([saved, empty], key: "browser.groups.v1")
            try fixture.write([BrowserFixture.Tab(title: "Front", url: page, group: saved.id, selected: true)],
                              key: "browser.session.v1")
            let browser = fixture.launch()
            let tabs = browser.tabManager
            if closeFirst { tabs.close(try XCTUnwrap(tabs.selectedTab)) }
            let choice = closeFirst ? nil : empty.id
            tabs.show(group: choice)
            await tabs.finishRestoration()
            XCTAssertEqual(tabs.tabs.map(\.url), [page])
            XCTAssertEqual(tabs.currentGroup, choice)
            XCTAssertNil(tabs.selectedTabID)
        }
    }

    func testForegroundDeadlineYieldsToPendingLinksAndProfilePrompts() async throws {
        let url = try XCTUnwrap(URL(string: "https://incoming.example/"))
        for alwaysPrivate in [false, true] {
            let fixture = try BrowserFixture()
            defer { fixture.remove() }
            fixture.defaults.set(5, forKey: BrowserRootView.startPageAfterKey)
            let browser = await fixture.browser()
            let work = UUID()
            let profiles = try fixture.routingProfiles(original: browser.profile, alternative: work)
            profiles.setWebsite("incoming.example", profile: work.uuidString)
            let window = profiles.connect("single")
            window.open(try XCTUnwrap(URL(string: "https://existing.example/")))
            let original = try XCTUnwrap(window.tabManager.selectedTabID)
            window.noteBackgrounding()
            if alwaysPrivate {
                window.privacy.setAlwaysOpenPrivateTabs(true)
                window.pendingEntry = BrowserStore.Entry(url: url, incoming: true)
            } else {
                XCTAssertTrue(window.requestProfile(for: url, incoming: true))
            }
            window.returnToForeground(at: .distantFuture)
            if alwaysPrivate { XCTAssertEqual(window.pendingEntry?.url, url) }
            else { XCTAssertEqual(window.profilePrompt?.target.id, work) }
            XCTAssertEqual(window.tabManager.tabs.map(\.id), [original])
        }
    }

    func testAWindowsStartPageWaitsForItsOwnSavedTabs() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let page = try XCTUnwrap(URL(string: "https://front.example/"))
        try fixture.write([BrowserFixture.Tab(title: "Front", url: page, group: nil, selected: true)],
                          key: "browser.session.v1")
        let (browser, held) = await launchHoldingSession(fixture)
        defer { held.signal() }
        // Another window of the profile is ready, so this one still owes only its own saved tabs.
        let other = fixture.launch(sceneID: "other", sharing: browser)
        await other.tabManager.finishRestoration()
        XCTAssertTrue(other.tabManager.startPageReady)
        XCTAssertNil(browser.tabManager.selectedTab?.url)
        XCTAssertFalse(browser.tabManager.startPageReady, "The placeholder must not draw a start page a website is about to replace")
        var readyAtSwap: Bool?
        let swap = onNextChange(of: browser.tabManager.tabs) { readyAtSwap = browser.tabManager.startPageReady }
        defer { swap.cancel() }
        held.signal()
        await browser.tabManager.finishRestoration()
        XCTAssertEqual(readyAtSwap, false)
        XCTAssertEqual(browser.tabManager.tabs.map(\.url), [page])
        XCTAssertEqual(browser.tabManager.selectedTab?.url, page)
        XCTAssertTrue(browser.tabManager.startPageReady)
    }

    private func seedLaunchPicture(in fixture: BrowserFixture, matching: Bool = true,
                                   image: Data? = LocalPageFixture.pixel) throws -> URL {
        let page = try XCTUnwrap(URL(string: "https://front.example/"))
        try fixture.write([BrowserFixture.Tab(title: "Start", url: nil, group: nil, selected: nil),
                           BrowserFixture.Tab(title: "Front", url: page, group: nil, selected: true)],
                          key: "browser.session.v1")
        let metadata: [String: Any] = ["url": matching ? page.absoluteString : "https://other.example/", "top": 42]
        fixture.defaults.set(try JSONSerialization.data(withJSONObject: metadata), forKey: "browser.launchPicture.v1")
        try image?.write(to: fixture.directory.appending(path: "LaunchPicture.jpg"))
        return page
    }

    func testRestoredWebsiteHasItsPictureAtFirstSelection() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let page = try seedLaunchPicture(in: fixture)
        let browser = fixture.launch()
        var picture: UIImage?
        let selection = onNextChange(of: browser.tabManager.selectedTabID) {
            // The restored tabs are in place, and only the one about to come to the front may have a picture.
            picture = browser.tabManager.tabs.lazy.compactMap(\.snapshots.launchPicture).first
        }
        defer { selection.cancel() }
        await browser.tabManager.finishRestoration()
        XCTAssertEqual(browser.tabManager.selectedTab?.url, page)
        XCTAssertNotNil(picture, "The first selection published a website without its saved picture")
    }

    func testUnavailableOrDisabledLaunchPictureStillRestoresTheWebsite() async throws {
        let cases: [(image: Data?, matching: Bool, previews: Bool)] = [
            (nil, true, true), (Data([0]), true, true),
            (LocalPageFixture.pixel, false, true), (LocalPageFixture.pixel, true, false)
        ]
        for (image, matching, previews) in cases {
            let reason = "bytes=\(image?.count ?? 0) matching=\(matching) previews=\(previews)"
            let fixture = try BrowserFixture()
            defer { fixture.remove() }
            let page = try seedLaunchPicture(in: fixture, matching: matching, image: image)
            fixture.defaults.set(previews, forKey: BrowserTab.previewSettingKey)
            let browser = await fixture.browser()
            XCTAssertEqual(browser.tabManager.selectedTab?.url, page, reason)
            XCTAssertNil(browser.tabManager.selectedTab?.snapshots.launchPicture, reason)
        }
    }

    func testInvalidatingPreviewsDuringRestoreDiscardsThePreparedPicture() async throws {
        for clearHistory in [true, false] {
            let fixture = try BrowserFixture()
            defer { fixture.remove() }
            let page = try seedLaunchPicture(in: fixture)
            let (browser, held) = await launchHoldingSession(fixture)
            defer { held.signal() }
            if clearHistory {
                browser.library.clearHistory()
            } else {
                // Turning previews off invalidates the visible tabs, even if enabled again before the read returns.
                fixture.defaults.set(false, forKey: BrowserTab.previewSettingKey)
                browser.tabManager.tabs.forEach { $0.snapshots.clearPagePreview() }
                fixture.defaults.set(true, forKey: BrowserTab.previewSettingKey)
            }
            held.signal()
            await browser.tabManager.finishRestoration()
            XCTAssertEqual(browser.tabManager.selectedTab?.url, page)
            XCTAssertNil(browser.tabManager.selectedTab?.snapshots.launchPicture, clearHistory ? "History cleared" : "Previews invalidated")
        }
    }

    func testPrivateTabOpenedDuringRestoreDoesNotInheritTheSameSitesPicture() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let page = try seedLaunchPicture(in: fixture)
        let (browser, held) = await launchHoldingSession(fixture)
        defer { held.signal() }
        let front = browser.tabManager.newTab(isPrivate: true, url: page)
        held.signal()
        await browser.tabManager.finishRestoration()
        XCTAssertTrue(browser.tabManager.selectedTab === front)
        XCTAssertTrue(browser.tabManager.tabs.contains { !$0.isPrivate && $0.url == page })
        XCTAssertTrue(browser.tabManager.tabs.allSatisfy { $0.snapshots.launchPicture == nil })
    }

    func testTheStartPageIsReadyOnceItsKeptIconsAndPicturesAreInMemory() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let directory = fixture.directory.appending(path: "Icons")
        let kept = SiteIconStore(directory: directory)
        kept.keep(LocalPageFixture.pixel, for: "favorite.example")
        kept.keep(LocalPageFixture.pixel, for: "visited.example")
        let photo = LocalPageFixture.pixel
        let photoID = UUID()
        try fixture.write([QuickLink(title: "Favorite", address: "https://favorite.example"),
                           QuickLink(id: photoID, title: "Photo", address: "https://photo.example", icon: .picture(photo))],
                          key: "browser.shortcuts.v1")
        try fixture.write(["https://visited.example/", "https://unkept.example/"].map {
            HistoryEntry(title: $0, url: try XCTUnwrap(URL(string: $0)))
        }, key: "browser.history.v1")
        let icons = SiteIcons(directory: directory) { url in
            XCTFail("The start page waited on \(url)")
            return nil
        }
        let browser = fixture.launch(icons: icons)
        let ready = expectation(description: "The start page is ready")
        var shown: (favorite: UIImage?, visited: UIImage?, unkept: UIImage?, photo: UIImage?)?
        let observer = onNextChange(of: browser.tabManager.startPageReady) {
            shown = (icons.kept(for: "favorite.example"), icons.kept(for: "visited.example"),
                     icons.kept(for: "unkept.example"), icons.picture(id: photoID.uuidString, source: photo))
            ready.fulfill()
        }
        defer { observer.cancel() }
        await fulfillment(of: [ready], timeout: 15)
        await browser.tabManager.finishRestoration()
        XCTAssertNotNil(shown?.favorite, "A favorite's kept icon must be in memory when the page is drawn")
        XCTAssertNotNil(shown?.visited, "A card's kept icon must be in memory when the page is drawn")
        XCTAssertNotNil(shown?.photo, "A favorite's chosen picture must be decoded when the page is drawn")
        XCTAssertNil(shown?.unkept)
    }

    /// One more visit than a single read of the device brings in, each with a kept icon.
    private func keptVisits(in fixture: BrowserFixture) throws -> (icons: SiteIcons, sites: [String]) {
        let directory = fixture.directory.appending(path: "Icons")
        let kept = SiteIconStore(directory: directory)
        let sites = (0...SiteIcons.batch).map { "visit\($0).example" }
        for site in sites { kept.keep(LocalPageFixture.pixel, for: site) }
        try fixture.write(sites.map { HistoryEntry(title: $0, url: try XCTUnwrap(URL(string: "https://\($0)/"))) },
                          key: "browser.history.v1")
        return (SiteIcons(directory: directory) { url in
            XCTFail("A library list asked \(url) for an icon")
            return nil
        }, sites)
    }

    func testLaunchBringsInTheKeptIconsOfALibraryListsFirstRows() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let (icons, sites) = try keptVisits(in: fixture)
        _ = await fixture.browser(icons: icons)
        XCTAssertNotNil(icons.kept(for: sites[SiteIcons.batch - 1]))
        XCTAssertNil(icons.kept(for: sites[SiteIcons.batch]), "Rows further down wait until their list is opened")
    }

    func testOpeningALibraryListBringsInTheKeptIconsOfItsLaterRows() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let (icons, sites) = try keptVisits(in: fixture)
        let browser = await fixture.browser(icons: icons)
        await browser.tabManager.warmIcons(in: .history)
        XCTAssertNotNil(icons.kept(for: sites[SiteIcons.batch]))
    }

    func testKeychainDoesNotGateOrdinaryNavigationOrPrivateLocking() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let started = expectation(description: "The Keychain read is waiting")
        let release = DispatchSemaphore(value: 0)
        let token = UUID().uuidString
        let session = KagiSession(read: {
            XCTAssertFalse(Thread.isMainThread)
            started.fulfill()
            if release.wait(timeout: .now() + 15) != .success { XCTFail("Controls waited on Keychain") }
            return token
        }, write: { _ in })
        let browser = fixture.launch(kagi: session)
        await fulfillment(of: [started], timeout: 15)
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        browser.navigate("https://ordinary.example/", in: tab)
        let secret = browser.tabManager.newTab(isPrivate: true, select: false)
        await browser.privacy.setPrivateLock(true)
        browser.noteBackgrounding()
        XCTAssertTrue(browser.privacy.isLocked(secret))
        XCTAssertEqual(tab.url?.host, "ordinary.example")
        release.signal()
        await browser.tabManager.finishRestoration()
        XCTAssertEqual(browser.profile.kagiToken, token)
        XCTAssertTrue(browser.privacy.isLocked(secret))
    }

    func testTypedFirstPageShowsRunHeadingBeforeDeferredScriptFinishes() async throws {
        try await assertFirstPageShowsRunHeading(route: "direct")
    }

    func testDiscardedBlankTabIsNotKeptAliveByAPendingScrollProbe() {
        weak var discarded: BrowserTab?
        do {
            let tab = BrowserTab(websiteDataStore: .nonPersistent()).hosted()
            tab.prewarm()
            tab.notePinnedTop()
            discarded = tab
            XCTAssertNotNil(tab.loadedWebView)
            tab.discardUnusedWebView()
            XCTAssertNil(tab.loadedWebView)
        }
        // Before yielding to any of the queued main actor tasks.
        XCTAssertNil(discarded)
    }

    func testFirstPageInTheBlankTabShowsRunHeadingBeforeDeferredScriptFinishes() async throws {
        try await assertFirstPageShowsRunHeading(route: "reuse")
    }

    func testFirstPageInANewTabShowsRunHeadingBeforeDeferredScriptFinishes() async throws {
        try await assertFirstPageShowsRunHeading(route: "new")
    }

    func testFirstPageThatStartsEmptyShowsRunHeadingBeforeDeferredScriptFinishes() async throws {
        try await assertFirstPageShowsRunHeading(route: "empty")
    }

    private func assertFirstPageShowsRunHeading(route: String) async throws {
        let requested = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        // Commit while parsing, then let WebKit paint while DOMContentLoaded is independently held.
        let parse = DispatchSemaphore(value: 0)
        let path = "/sample/project/actions/runs/42"
        let local = try LocalPageFixture(resumeHTML: {
            if parse.wait(timeout: .now() + 15) != .success { XCTFail("Parser never released") }
        }) { requestedPath in
            if requestedPath == "/deferred.js" {
                requested.signal()
                if release.wait(timeout: .now() + 15) != .success { XCTFail("Deferred script never released") }
                return ("text/javascript", Data())
            }
            guard requestedPath == path || requestedPath == "/empty" else { return nil }
            print("first-page request \(ContinuousClock.now)")
            return ("text/html", Data("""
                <!doctype html><meta name="viewport" content="width=device-width">
                <style>h1 {margin: 35vh auto; text-align:center; font: bold 36px system-ui; color:#ff00ff}</style>
                <script>addEventListener('DOMContentLoaded', () => window.ready = true)</script>
                <body><h1>\(requestedPath == path ? "Run #42" : "")</h1>
                <script defer src="/deferred.js"></script></body>
                """.utf8))
        }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        fixture.defaults.set(true, forKey: "xenon.walkthrough.seen")
        let clock = CoverClock()
        let browser = fixture.launch(clock: clock, handLink: { _, _ in XCTFail("Unexpected handoff"); return false })
        await browser.tabManager.finishRestoration()
        await browser.privacy.prepareContentRules()
        let original = try XCTUnwrap(browser.tabManager.selectedTab)
        if route == "new" { browser.open(try local.url("/other")) }
        let url = try local.url(route == "empty" ? "/empty" : path)
        func mark(_ event: String) { print("first-page \(route) \(event) \(ContinuousClock.now)") }
        mark("entry")
        if route == "direct" { browser.navigate(url.absoluteString, in: original) } else { browser.open(url) }
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        XCTAssertEqual(tab === original, route != "new")
        XCTAssertFalse(tab.isPrivate)
        let window = UIWindow(windowScene: scene)
        window.overrideUserInterfaceStyle = .light
        window.rootViewController = UIHostingController(rootView:
            BrowserRootView(windowScene: scene).environment(browser).environmentObject(BrowserScene())
                .defaultAppStorage(fixture.defaults))
        defer { window.isHidden = true; window.rootViewController = nil }
        let committed = expectation(description: "Run document committed")
        let observer = tab.$committed.first(where: { $0 }).sink { _ in mark("commit"); committed.fulfill() }
        let reveal = tab.snapshots.$hasDrawn.first(where: { $0 }).sink { _ in mark("uncover") }
        defer { reveal.cancel(); observer.cancel() }
        try await completedNavigation(of: tab, action: {
            _ = tab.displayWebView()
            window.isHidden = false
            window.layoutIfNeeded()
        }, during: {
            defer { mark("release"); release.signal() }
            mark("process ready")
            await fulfillment(of: [clock.started, committed], timeout: 15)
            let view = try XCTUnwrap(tab.loadedWebView)
            let state = try await view.evaluateJavaScript("document.readyState")
            parse.signal()
            XCTAssertEqual(state as? String, "loading")
            let held = await Task.detached { Self.signalled(requested) }.value
            guard held else { return XCTFail("Missing deferred script request") }
            mark("script held")
            for blank in (route == "empty" ? [true, false] : [false]) {
                if route == "empty", !blank {
                    _ = try await view.evaluateJavaScript("document.querySelector('h1').textContent = 'Run #42'")
                }
                _ = try await view.callAsyncJavaScript(
                    "await new Promise(done => requestAnimationFrame(() => requestAnimationFrame(done)))",
                    contentWorld: .defaultClient)
                mark("layout")
                let screen = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                    XCTAssertTrue(window.drawHierarchy(in: window.bounds, afterScreenUpdates: true))
                }
                mark(blank ? "empty sample" : "heading sample")
                let ready = try await view.evaluateJavaScript("!!window.ready")
                XCTAssertEqual(ready as? Bool, false, "DOMContentLoaded must still be pending")
                let attachment = XCTAttachment(image: screen)
                attachment.name = "\(route)-\(blank ? "waiting" : "run")"
                attachment.lifetime = .keepAlways
                add(attachment)
                XCTAssertEqual(try containsRunHeading(screen), !blank, "Xenon obscured the run heading for \(route)")
            }
        })
        XCTAssertEqual(local.count(url.path), 1)
        XCTAssertEqual(browser.profile.history.map(\.visitCount), [1])
    }

    // Only the heading's glyphs use magenta. Count ink, not the document's background or its load state.
    private func containsRunHeading(_ image: UIImage) throws -> Bool {
        let picture = try XCTUnwrap(image.cgImage)
        return try pixels(width: 256, height: 256) {
            $0.draw(picture, in: CGRect(x: 0, y: 0, width: 256, height: 256))
        }.count { $0.red > 200 && $0.green < 70 && $0.blue > 200 } > 20
    }

    func testNativeDeadlineRetiresCoverWithoutAWebKitReplyAndOpensThePageOnceItsRulesArrive() async throws {
        let local = try LocalPageFixture { _ in ("text/html", Data("<title>Restored</title>".utf8)) }
        let restoredURL = try local.url("/restored")
        let clock = CoverClock()
        let tab = BrowserTab(url: restoredURL, restoring: true, clock: clock, websiteDataStore: .nonPersistent()).hosted()
        tab.snapshots.showAtLaunch(UIImage(), scrolledTo: 20)
        let revealed = expectation(description: "The native cover ended")
        let observer = tab.snapshots.$hasDrawn.first(where: { $0 }).sink { _ in revealed.fulfill() }
        defer { observer.cancel() }
        let view = tab.displayWebView()
        await fulfillment(of: [clock.started], timeout: 15)
        XCTAssertNotNil(tab.snapshots.launchPicture)
        clock.advance()
        await fulfillment(of: [revealed], timeout: 15)
        XCTAssertNil(tab.snapshots.launchPicture)
        XCTAssertNil(tab.pageError, "No server failed a page that was never requested")
        XCTAssertFalse(view.isLoading, "The deadline must not bypass pending privacy rules")
        // Reload has nothing to ask for again yet. The restored page keeps waiting.
        tab.reload()
        XCTAssertEqual(local.count("/restored"), 0)

        // On a slow launch the rules arrive after the deadline. The page opens then, still as a restored page and
        // not a new history visit.
        var countedVisits: [Bool] = []
        tab.standIn.onNavigation = { _, _, _, countsAsVisit in countedVisits.append(countsAsVisit) }
        await completedNavigation(of: tab) {
            tab.configurePrivacy(ruleList: nil, filters: [], settings: PrivacySettings())
        }
        XCTAssertEqual(local.count("/restored"), 1)
        XCTAssertNil(tab.pageError)
        XCTAssertEqual(tab.standIn.failures, [])
        XCTAssertEqual(countedVisits, [false])
    }

    /// Holds WebKit's ask to open a page, so WebKit has not reported its start.
    private final class HeldStart: NSObject, WKNavigationDelegate {
        let tab: BrowserTab
        let asked = XCTestExpectation(description: "WebKit asked to open the page")
        private let gate = AsyncStream<Void>.makeStream()

        init(_ tab: BrowserTab) { self.tab = tab }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     preferences: WKWebpagePreferences) async -> (WKNavigationActionPolicy, WKWebpagePreferences) {
            asked.fulfill()
            for await _ in gate.stream {}
            return await tab.webView(webView, decidePolicyFor: action, preferences: preferences)
        }

        /// The tab hears everything after the ask.
        func release() {
            tab.loadedWebView?.navigationDelegate = tab
            gate.continuation.finish()
        }
    }

    func testNativeDeadlineLeavesARestoredPageLoadingBeforeWebKitReportsItsStart() async throws {
        let local = try LocalPageFixture { _ in ("text/html", Data("<title>Restored</title>".utf8)) }
        let page = try local.url("/restored")
        let source = BrowserTab(url: page, websiteDataStore: .nonPersistent()).hosted()
        source.configurePrivacy(ruleList: nil, filters: [], settings: PrivacySettings())
        guard await completedNavigation(of: source, action: { _ = source.displayWebView() }) else { return }
        let history = try XCTUnwrap(source.heldHistory)
        let opened = local.count("/restored")

        let clock = CoverClock()
        let tab = BrowserTab(url: page, restoring: true, history: history, clock: clock,
                             websiteDataStore: .nonPersistent()).hosted()
        tab.snapshots.showAtLaunch(UIImage(), scrolledTo: 0)
        let revealed = expectation(description: "The native cover ended")
        let observer = tab.snapshots.$hasDrawn.first(where: { $0 }).sink { _ in revealed.fulfill() }
        defer { observer.cancel() }
        let view = tab.displayWebView()
        let start = HeldStart(tab)
        defer { start.release() }
        view.navigationDelegate = start
        tab.configurePrivacy(ruleList: nil, filters: [], settings: PrivacySettings())
        await fulfillment(of: [clock.started, start.asked], timeout: 15)
        clock.advance()
        await fulfillment(of: [revealed], timeout: 15)
        XCTAssertNil(tab.currentNavigation, "WebKit must not have reported the start yet")
        XCTAssertTrue(view.isLoading)
        XCTAssertNil(tab.pageError, "WebKit is still opening the page")
        XCTAssertNil(tab.snapshots.launchPicture)

        var countedVisits: [Bool] = []
        tab.standIn.onNavigation = { _, _, _, countsAsVisit in countedVisits.append(countsAsVisit) }
        await completedNavigation(of: tab) { start.release() }
        XCTAssertEqual(local.count("/restored") - opened, 1)
        XCTAssertNil(tab.pageError)
        XCTAssertEqual(tab.standIn.failures, [])
        XCTAssertEqual(countedVisits, [false])
    }

    func testNativeDeadlineOffersRecoveryOnceNothingIsLeftToLoad() async throws {
        let clock = CoverClock()
        let tab = BrowserTab(url: URL(string: "https://waiting.example/"), clock: clock, websiteDataStore: .nonPersistent()).hosted()
        let revealed = expectation(description: "The native cover ended")
        let observer = tab.snapshots.$hasDrawn.first(where: { $0 }).sink { _ in revealed.fulfill() }
        defer { observer.cancel() }
        let view = tab.displayWebView()
        await fulfillment(of: [clock.started], timeout: 15)
        XCTAssertTrue(tab.dropHeldLoad())
        XCTAssertFalse(view.isLoading)
        clock.advance()
        await fulfillment(of: [revealed], timeout: 15)
        XCTAssertEqual(tab.pageError?.kind, .timedOut)
        XCTAssertTrue(tab.canRetryFailedNavigation)
    }

    func testAPageThatFailsAfterTheNativeDeadlineShowsItsError() async throws {
        // Nothing listens on this port, and WebKit allows it, so WebKit itself reports the refused connection.
        let page = try XCTUnwrap(URL(string: "http://127.0.0.1:2/"))
        let clock = CoverClock()
        let tab = BrowserTab(url: page, restoring: true, clock: clock, websiteDataStore: .nonPersistent()).hosted()
        let revealed = expectation(description: "The native cover ended")
        let observer = tab.snapshots.$hasDrawn.first(where: { $0 }).sink { _ in revealed.fulfill() }
        defer { observer.cancel() }
        _ = tab.displayWebView()
        await fulfillment(of: [clock.started], timeout: 15)
        clock.advance()
        await fulfillment(of: [revealed], timeout: 15)
        XCTAssertNil(tab.pageError)
        tab.configurePrivacy(ruleList: nil, filters: [], settings: PrivacySettings())
        try await rendered("WebKit's failure") { tab.pageError != nil }
        XCTAssertEqual(tab.pageError?.code, NSURLErrorCannotConnectToHost)
        XCTAssertEqual(tab.standIn.failures.count, 1)
    }

    func testSupersededFailuresAndDownloadsCannotRetireAReplacement() throws {
        let tab = BrowserTab(websiteDataStore: .nonPersistent()).hosted()
        let view = tab.displayWebView()
        let old = try XCTUnwrap(view.loadHTMLString("Old", baseURL: nil))
        tab.webView(view, didStartProvisionalNavigation: old)
        let replacement = try XCTUnwrap(view.loadHTMLString("New", baseURL: nil))
        tab.webView(view, didStartProvisionalNavigation: replacement)
        let handoff = NSError(domain: "WebKitErrorDomain", code: 102)
        tab.webView(view, didFailProvisionalNavigation: old, withError: handoff)
        XCTAssertFalse(tab.snapshots.hasDrawn)
        XCTAssertNil(tab.lastError)
        tab.webView(view, didFailProvisionalNavigation: replacement, withError: handoff)
        XCTAssertTrue(tab.snapshots.hasDrawn)
        XCTAssertNil(tab.lastError)
        XCTAssertEqual(tab.standIn.failures, [])
    }

    func testBackgroundedRestoreDefersLoadingUntilReturnToForeground() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let local = try LocalPageFixture { _ in ("text/html", Data("<title>Restored</title>".utf8)) }
        let restoredURL = try local.url("/restored")
        try fixture.write([BrowserFixture.Tab(title: "Restored", url: restoredURL, group: nil, selected: true)],
                          key: "browser.session.v1")
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        browser.noteBackgrounding()

        let view = tab.displayWebView()
        XCTAssertEqual(local.count("/restored"), 0, "A backgrounded scene must not start restored network loads")
        XCTAssertFalse(view.isLoading)
        XCTAssertNil(tab.lastError)

        await completedNavigation(of: tab) { browser.returnToForeground() }
        XCTAssertEqual(local.count("/restored"), 1)
        XCTAssertNil(tab.lastError)
        XCTAssertTrue(browser.profile.history.isEmpty, "Resuming a restored tab must not record a duplicate history visit")
        await browser.tabManager.noteLeaving().value
    }

    func testNativeDeadlineRetiresCoverWithoutAbortingAnActiveLoad() async throws {
        let requested = expectation(description: "The slow page request reached the local fixture")
        let release = DispatchGroup()
        release.enter()
        var released = false
        let releaseOnce = {
            guard !released else { return }
            released = true
            release.leave()
        }
        defer { releaseOnce() }
        let local = try LocalPageFixture { path in
            if path == "/slow", release.wait(timeout: .now()) == .timedOut {
                requested.fulfill()
                if release.wait(timeout: .now() + 15) != .success { XCTFail("Slow page never released") }
            }
            return ("text/html", Data("<title>Slow Page</title><body style='height:2000px'>Slow</body>".utf8))
        }
        let slowURL = try local.url("/slow")
        let clock = CoverClock()
        let tab = BrowserTab(url: slowURL, restoring: true, clock: clock, websiteDataStore: .nonPersistent()).hosted()
        tab.configurePrivacy(ruleList: nil, filters: [], settings: PrivacySettings())
        tab.snapshots.showAtLaunch(UIImage(), scrolledTo: 120)
        let revealed = expectation(description: "The native cover retired while loading continued")
        let observer = tab.snapshots.$hasDrawn.first(where: { $0 }).sink { _ in revealed.fulfill() }
        defer { observer.cancel() }

        let view = tab.displayWebView()
        let hostWindow = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)
        let host = try XCTUnwrap(hostWindow)
        view.frame = CGRect(x: 0, y: 0, width: 320, height: 480)
        host.addSubview(view)
        defer { view.removeFromSuperview() }
        view.layoutIfNeeded()
        await fulfillment(of: [clock.started, requested], timeout: 15)
        clock.advance()
        await fulfillment(of: [revealed], timeout: 15)

        XCTAssertNil(tab.snapshots.launchPicture)
        XCTAssertNil(tab.lastError, "The cover deadline must not fail an active network navigation")
        XCTAssertTrue(view.isLoading)

        // At launch the empty document can lay out taller than the view before the page commits. WebKit keeps
        // that size until the page's first frame, which for this page comes after the load finishes and
        // returns it to the top.
        view.scrollView.contentSize = CGSize(width: view.bounds.width, height: 2 * view.bounds.height)
        await completedNavigation(of: tab) { releaseOnce() }
        // The tab restores the position two frames after the page loads; these two frames run after its own.
        _ = try await view.callAsyncJavaScript(
            "await new Promise(done => requestAnimationFrame(() => requestAnimationFrame(done)))",
            contentWorld: .defaultClient)
        XCTAssertNil(tab.lastError)
        XCTAssertEqual(tab.url, slowURL)
        XCTAssertGreaterThan(view.scrollView.contentOffset.y, 0,
                             "Retiring the cover before commit must still restore the saved scroll position")
    }

    func testSelectedProfileCanOpenItsFirstPageBeforeAnotherSceneActivation() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let site = try LocalPageFixture { _ in ("text/html", Data("<body>Profile landing</body>".utf8)) }
        let url = try site.url("/landing")
        let first = await fixture.browser()
        let profiles = BrowserProfiles(original: first.profile, support: fixture.directory)
        let id = profiles.create()
        let selected = await profiles.select(id, in: "single")
        let work = try XCTUnwrap(selected)
        let tab = try XCTUnwrap(work.tabManager.selectedTab)
        let view = tab.displayWebView()
        let window = try showing(view)
        defer { window.isHidden = true }
        let finished = await completedNavigation(of: tab) { work.open(url) }
        XCTAssertNil(tab.pageError, "Selection must release the first address without a scene phase change")
        if finished {
            let text = try await view.evaluateJavaScript("document.body.innerText")
            XCTAssertEqual(text as? String, "Profile landing")
            XCTAssertTrue(tab.snapshots.hasDrawn)
        }
        XCTAssertEqual(site.count("/landing"), 1)
        await profiles.remove(id)
    }

    func testSwitchingBackCompletesTheFirstPageAlreadyInFlight() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let requested = expectation(description: "First page reached the origin")
        let firstRequest = OSAllocatedUnfairLock(initialState: true)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let site = try LocalPageFixture { path in
            guard path == "/first" else { return nil }
            if firstRequest.withLock({ first in defer { first = false }; return first }) {
                requested.fulfill()
                if release.wait(timeout: .now() + 15) != .success { XCTFail("First response was not released") }
            }
            return ("text/html", Data("<body>First page</body>".utf8))
        }
        let first = await fixture.browser()
        let profiles = BrowserProfiles(original: first.profile, support: fixture.directory)
        let id = profiles.create()
        let work = try XCTUnwrap(profiles.assign(id, to: "single"))
        await work.tabManager.finishRestoration()
        await work.privacy.prepareContentRules()
        let tab = try XCTUnwrap(work.tabManager.selectedTab)
        let view = tab.displayWebView()
        let window = try showing(view)
        defer { window.isHidden = true }
        guard await pageProcessAnswers(view) else { return }
        let url = try site.url("/first")
        tab.load(url)
        await fulfillment(of: [requested], timeout: 10)
        XCTAssertTrue(profiles.assign(nil, to: "single") === first)
        XCTAssertTrue(profiles.assign(id, to: "single") === work)
        work.returnToForeground()
        XCTAssertTrue(view.isLoading, "Switching back stranded the first page before its response")
        guard await completedNavigation(of: tab, action: { release.signal() }) else { return }
        let text = try await view.evaluateJavaScript("document.body.innerText")
        XCTAssertEqual(text as? String, "First page")
        XCTAssertEqual(site.count("/first"), 1)
        await profiles.remove(id)
    }

    /// Starts a page's load and hands it to `exercise` in flight, with its first request held until `release`.
    private func withLoadInFlight(holdScript: DispatchGroup? = nil,
                                  _ exercise: (_ browser: BrowserStore, _ tab: BrowserTab, _ view: WKWebView,
                                               _ navigation: WKNavigation, _ local: LocalPageFixture,
                                               _ release: @escaping @MainActor () -> Void) async throws -> Void) async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let requested = expectation(description: "The load is in flight before backgrounding")
        let isFirst = OSAllocatedUnfairLock(initialState: true)
        let held = DispatchSemaphore(value: 0)
        defer { held.signal() }
        let local = try LocalPageFixture { path in
            if path == "/script", let holdScript {
                if holdScript.wait(timeout: .now() + 15) != .success { XCTFail("Script was never released") }
                return ("text/javascript", Data())
            }
            if isFirst.withLock({ first in defer { first = false }; return first }) {
                requested.fulfill()
                if held.wait(timeout: .now() + 15) != .success { XCTFail("The page was never released") }
            }
            let script = holdScript == nil ? "" : "<script src='/script'></script>"
            return ("text/html", Data("<title>Recovered</title>\(script)".utf8))
        }
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let view = tab.displayWebView()
        // Time the held request from the load, not from WebKit launching the page's process.
        guard await pageProcessAnswers(view) else { return }
        tab.load(try local.url("/page"))
        let navigation = try XCTUnwrap(tab.currentNavigation)
        await fulfillment(of: [requested], timeout: 15)
        try await exercise(browser, tab, view, navigation, local) { held.signal() }
        await browser.tabManager.noteLeaving().value
    }

    func testBackgroundProcessLossBeforeFirstCommitResumesOnReturn() async throws {
        try await withLoadInFlight { browser, tab, view, _, local, release in
            XCTAssertFalse(tab.hasRenderedDocument)
            browser.noteBackgrounding()
            try endProcess(of: view)
            XCTAssertNil(tab.pageError, "Losing the first document in the background should defer its load")
            guard tab.pageError == nil else { return }
            XCTAssertFalse(view.isLoading)
            XCTAssertEqual(local.count("/page"), 1)
            release()
            guard await completedNavigation(of: tab, action: { browser.returnToForeground() }) else { return }
            XCTAssertEqual(view.url, try local.url("/page"))
            XCTAssertEqual(local.count("/page"), 2)
            XCTAssertEqual(browser.profile.history.first(where: { $0.url == view.url })?.visitCount, 1)
        }
    }

    func testBackgroundInterruptedNavigationRecoversOnceOnReturnToForeground() async throws {
        try await withLoadInFlight { browser, tab, view, navigation, local, release in
            browser.noteBackgrounding()
            tab.webView(view, didFailProvisionalNavigation: navigation,
                        withError: URLError(.networkConnectionLost, userInfo: [NSURLErrorFailingURLErrorKey: try local.url("/page")]))
            XCTAssertNil(tab.lastError, "A background connection drop must defer instead of stranding the tab on an error")
            XCTAssertEqual(local.count("/page"), 1)

            release()
            await completedNavigation(of: tab) { browser.returnToForeground() }
            XCTAssertNil(tab.lastError)
            XCTAssertEqual(local.count("/page"), 2)
        }
    }

    func testFailureQueuedBeforeTheReturnToForegroundRetriesOnceThenSurfacesRealErrors() async throws {
        try await withLoadInFlight { browser, tab, view, navigation, local, release in
            let page = try local.url("/page")
            let failure = URLError(.cannotConnectToHost, userInfo: [NSURLErrorFailingURLErrorKey: page])
            browser.noteBackgrounding()
            browser.returnToForeground()
            await completedNavigation(of: tab) {
                tab.webView(view, didFailProvisionalNavigation: navigation, withError: failure)
                release()
            }
            XCTAssertNil(tab.lastError)
            XCTAssertEqual(local.count("/page"), 2)

            let foreground = try XCTUnwrap(view.load(URLRequest(url: page)))
            tab.webView(view, didStartProvisionalNavigation: foreground)
            tab.webView(view, didFailProvisionalNavigation: foreground, withError: failure)
            XCTAssertNotNil(tab.lastError, "A genuine foreground failure must still show recovery immediately")
        }
    }

    func testADropAfterTheReturnToForegroundRetriesOnceAndCountsOneVisit() async throws {
        let (browser, tab, local) = try await foldingPage()
        defer { withExtendedLifetime(local) {} }
        let view = try XCTUnwrap(tab.loadedWebView), next = try local.url("/next")
        // Nothing is loading during the trip, so iOS closes only idle connections.
        browser.noteBackgrounding()
        browser.returnToForeground()
        try await completedNavigation(of: tab) {
            let navigation = try XCTUnwrap(view.load(URLRequest(url: next)))
            tab.webView(view, didStartProvisionalNavigation: navigation)
            tab.webView(view, didFailProvisionalNavigation: navigation,
                        withError: URLError(.networkConnectionLost, userInfo: [NSURLErrorFailingURLErrorKey: next]))
            XCTAssertNil(tab.pageError, "A dropped connection must not read as offline before one retry")
        }
        XCTAssertEqual(tab.url, next)
        XCTAssertEqual(local.count("/next"), 1)
        XCTAssertEqual(browser.profile.history.first { $0.url == next }?.visitCount, 1)
        await browser.tabManager.noteLeaving().value
    }

    func testASecondDropShowsTheFailurePageAndTheNextLoadGetsItsOwnRetry() async throws {
        let (browser, tab, site) = try await heldPage()
        let view = try XCTUnwrap(tab.loadedWebView), broken = try site.pages.url("/broken")
        try await loseConnection(of: tab, to: "/broken", on: site) {
            view.evaluateJavaScript("location.href = '/broken'", completionHandler: nil)
        }
        XCTAssertNil(tab.pageError)
        func drop() {
            tab.webView(view, didFailProvisionalNavigation: tab.currentNavigation,
                        withError: URLError(.networkConnectionLost, userInfo: [NSURLErrorFailingURLErrorKey: broken]))
        }
        tab.reload()
        drop()
        XCTAssertNil(tab.pageError, "Reload in place of the retry is a load of its own")
        view.stopLoading()
        drop()
        XCTAssertEqual(tab.pageError?.kind, .offline)
        XCTAssertNil(tab.currentNavigation, "A second drop must not start a third load")
        XCTAssertEqual(tab.standIn.failures, [.offline], "The drop before the retry is no failure of its own")

        tab.goBack()
        guard try await completedNavigation(of: tab, action: {}, during: {
            try await loseConnection(of: tab, to: "/next", on: site) {
                view.evaluateJavaScript("location.href = '/next'", completionHandler: nil)
            }
        }) else { return }
        XCTAssertEqual(site.pages.count("/next"), 2)
        XCTAssertLessThanOrEqual(site.pages.count("/broken"), 3)
        await browser.tabManager.noteLeaving().value
    }

    func testADroppedFormIsNotSentAgainButALinkFromItsAnswerRetries() async throws {
        let (browser, tab, site) = try await heldPage()
        let view = try XCTUnwrap(tab.loadedWebView), submit = "document.forms[0].submit()"
        try await loseConnection(of: tab, to: "/sent", on: site) { view.evaluateJavaScript(submit, completionHandler: nil) }
        XCTAssertEqual(tab.pageError?.kind, .offline)
        XCTAssertNil(tab.currentNavigation)
        view.stopLoading()
        tab.goBack()
        guard await completedNavigation(of: tab, action: { view.evaluateJavaScript(submit, completionHandler: nil) }) else { return }
        XCTAssertEqual(site.pages.submissions("/sent").map { $0.prefix(4) }, ["POST", "POST"], "One for each time it was sent")
        guard try await completedNavigation(of: tab, action: {}, during: {
            try await loseConnection(of: tab, to: "/next", on: site) {
                view.evaluateJavaScript("location.href = '/next'", completionHandler: nil)
            }
        }) else { return }
        XCTAssertEqual(tab.url?.path, "/next")
        XCTAssertEqual(site.pages.count("/sent"), 2)
        await browser.tabManager.noteLeaving().value
    }

    func testADropOnTheWayBackToAFormsAnswerDoesNotAskForItAgain() async throws {
        let (browser, tab, site) = try await heldPage()
        let view = try XCTUnwrap(tab.loadedWebView)
        for script in ["document.forms[0].submit()", "location.href = '/next'"] {
            guard await completedNavigation(of: tab, action: {
                view.evaluateJavaScript(script, completionHandler: nil)
            }) else { return }
        }
        // WebKit keeps the answer in memory until its process ends, and then asks the site for it.
        try endProcess(of: view)
        try await loseConnection(of: tab, to: "/sent", on: site) { tab.goBack() }
        XCTAssertEqual(tab.pageError?.kind, .offline)
        XCTAssertNil(tab.currentNavigation)
        view.stopLoading()
        await browser.tabManager.noteLeaving().value
    }

    func testADroppedPrivateLoadRetriesInItsOwnStoreAndNeverBehindTheLock() async throws {
        let (browser, tab, site) = try await heldPage(isPrivate: true)
        let view = try XCTUnwrap(tab.loadedWebView)
        XCTAssertFalse(view.configuration.websiteDataStore.isPersistent)
        guard try await completedNavigation(of: tab, action: {}, during: {
            try await loseConnection(of: tab, to: "/next", on: site) {
                view.evaluateJavaScript("location.href = '/next'", completionHandler: nil)
            }
        }) else { return }
        XCTAssertTrue(tab.loadedWebView === view)
        XCTAssertEqual(site.pages.sentCookies("/next"), ["visitor=private", "visitor=private"])

        await browser.privacy.setPrivateLock(true)
        browser.noteBackgrounding()
        browser.returnToForeground()
        XCTAssertTrue(tab.isPrivateLocked())
        try await loseConnection(of: tab, to: "/locked", on: site) {
            view.evaluateJavaScript("location.href = '/locked'", completionHandler: nil)
        }
        XCTAssertFalse(tab.holdsLoad)
        XCTAssertNil(tab.currentNavigation, "A locked tab must not ask for the page again")
        await browser.tabManager.noteLeaving().value
    }

    func testAFailurePageLoadsAgainWhenXenonReturnsToTheFront() async throws {
        let (browser, tab, local) = try await foldingPage()
        defer { withExtendedLifetime(local) {} }
        let page = try local.url("/page")
        func visits() -> Int? { browser.profile.history.first { $0.url == page }?.visitCount }
        guard await completedNavigation(of: tab, action: tab.reload) else { return }
        XCTAssertEqual(visits(), 2)
        tab.reload()
        fail(tab, at: page)
        XCTAssertEqual(tab.pageError?.kind, .offline)
        guard await completedNavigation(of: tab, action: {
            browser.noteBackgrounding()
            XCTAssertNotNil(tab.pageError, "Nothing loads in the background")
            browser.returnToForeground()
            XCTAssertNil(tab.pageError, "The return to the front retries the page")
        }) else { return }
        XCTAssertEqual(tab.url, page)
        XCTAssertEqual(local.count("/page"), 3)
        XCTAssertEqual(visits(), 3, "A reload counts once, whether or not it failed first")
        await browser.tabManager.noteLeaving().value
    }

    func testAFailurePageLoadsAgainOncePerReturnOfTheNetwork() async throws {
        let network = NetworkPath()
        let (browser, tab, local) = try await foldingPage(network: network)
        defer { withExtendedLifetime(local) {} }
        let next = try local.url("/next")
        func networkReturns() {
            network.note(usable: false)
            network.note(usable: true)
        }
        tab.load(next)
        fail(tab, at: next, as: .timedOut)
        XCTAssertEqual(tab.pageError?.kind, .timedOut)
        network.note(usable: true)
        XCTAssertNotNil(tab.pageError, "The network never went away")
        networkReturns()
        XCTAssertNil(tab.pageError)
        fail(tab, at: next)
        XCTAssertEqual(tab.pageError?.kind, .offline)
        browser.tabManager.resumeDisplayedTabs()
        network.note(usable: true)
        XCTAssertNotNil(tab.pageError, "A failed retry waits for the next return")
        XCTAssertNil(tab.currentNavigation)

        networkReturns()
        XCTAssertNil(tab.pageError)
        fail(tab, at: next)
        guard await completedNavigation(of: tab, action: networkReturns) else { return }
        XCTAssertEqual(tab.url, next)
        XCTAssertEqual(local.count("/next"), 1)
        XCTAssertEqual(browser.profile.history.first { $0.url == next }?.visitCount, 1, "The page the person opened is visited once")
        await browser.tabManager.noteLeaving().value
    }

    func testAHiddenFailurePageLoadsAgainOnceItIsShown() async throws {
        let network = NetworkPath()
        let (browser, tab, local) = try await foldingPage(network: network)
        defer { withExtendedLifetime(local) {} }
        let next = try local.url("/next")
        tab.load(next)
        fail(tab, at: next)
        let other = browser.tabManager.newTab()
        network.note(usable: false)
        network.note(usable: true)
        browser.noteBackgrounding()
        browser.returnToForeground()
        XCTAssertNotNil(tab.pageError, "A hidden tab waits to be shown")
        XCTAssertNil(tab.currentNavigation)

        browser.tabManager.select(tab)
        XCTAssertNil(tab.pageError)
        fail(tab, at: next)
        browser.tabManager.select(other)
        browser.tabManager.select(tab)
        XCTAssertNotNil(tab.pageError, "Both returns together allow one retry")

        browser.tabManager.select(other)
        network.note(usable: false)
        network.note(usable: true)
        guard await completedNavigation(of: tab, action: { browser.tabManager.select(tab) }) else { return }
        XCTAssertEqual(local.count("/next"), 1)
        await browser.tabManager.noteLeaving().value
    }

    func testOnlyAPageThatCouldNotBeReachedLoadsAgainByItself() async throws {
        let (browser, tab, local) = try await foldingPage()
        defer { withExtendedLifetime(local) {} }
        let next = try local.url("/next")
        func returnToFront() {
            browser.noteBackgrounding()
            browser.returnToForeground()
        }
        let ended = NSError(domain: WKError.errorDomain, code: WKError.webContentProcessTerminated.rawValue)
        for (error, kind) in [(URLError(.serverCertificateUntrusted) as NSError, PageErrorKind.certificate), (ended, .crashed)] {
            tab.load(next)
            fail(tab, at: next, with: error)
            returnToFront()
            XCTAssertEqual(tab.pageError?.kind, kind)
        }

        tab.load(next)
        fail(tab, at: next)
        tab.isPlayingIonDrift = true
        returnToFront()
        XCTAssertNotNil(tab.pageError, "The game goes on")
        tab.isPlayingIonDrift = false
        returnToFront()
        XCTAssertNil(tab.pageError)
        fail(tab, at: next)

        let stopped = browser.tabManager.newTab(url: next)
        _ = stopped.displayWebView()
        XCTAssertTrue(stopped.stop())
        returnToFront()
        XCTAssertNil(stopped.currentNavigation, "A load the person stopped stays stopped")
        XCTAssertEqual(local.count("/next"), 0)
        await browser.tabManager.noteLeaving().value
    }

    func testADroppedFormIsNotSentAgainWhenXenonReturnsToTheFront() async throws {
        let (browser, tab, site) = try await heldPage()
        let view = try XCTUnwrap(tab.loadedWebView)
        try await loseConnection(of: tab, to: "/sent", on: site) {
            view.evaluateJavaScript("document.forms[0].submit()", completionHandler: nil)
        }
        browser.noteBackgrounding()
        browser.returnToForeground()
        XCTAssertEqual(tab.pageError?.kind, .offline)
        XCTAssertNil(tab.currentNavigation)
        XCTAssertEqual(site.pages.submissions("/sent").map { $0.prefix(4) }, ["POST"])
        view.stopLoading()
        await browser.tabManager.noteLeaving().value
    }

    func testALockedPrivateFailurePageLoadsAgainOnlyOnceUnlocked() async throws {
        let (browser, tab, site) = try await heldPage(isPrivate: true)
        await browser.privacy.setPrivateLock(true)
        let next = try site.pages.url("/next")
        tab.load(next)
        fail(tab, at: next)
        browser.noteBackgrounding()
        browser.returnToForeground()
        XCTAssertTrue(tab.isPrivateLocked())
        XCTAssertNotNil(tab.pageError, "A locked tab asks for nothing")
        XCTAssertNil(tab.currentNavigation)
        await browser.privacy.unlockPrivate()
        XCTAssertNil(tab.pageError, "Unlocking shows the tab")
        try await rendered("the page after the unlock") { tab.finished && tab.url == next }
        XCTAssertEqual(site.pages.count("/next"), 1)
        await browser.tabManager.noteLeaving().value
    }

    /// Ends the load under way before its request leaves.
    private func fail(_ tab: BrowserTab, at address: URL, as code: URLError.Code = .notConnectedToInternet) {
        fail(tab, at: address, with: URLError(code) as NSError)
    }

    private func fail(_ tab: BrowserTab, at address: URL, with error: NSError) {
        guard let view = tab.loadedWebView, let navigation = tab.currentNavigation else {
            return XCTFail("No load is under way")
        }
        tab.webView(view, didFailProvisionalNavigation: navigation, withError:
            NSError(domain: error.domain, code: error.code, userInfo: [NSURLErrorFailingURLErrorKey: address]))
        view.stopLoading()
    }

    /// A tab at `/page` of a site that can hold a request.
    private func heldPage(isPrivate: Bool = false) async throws -> (BrowserStore, BrowserTab, HeldSite) {
        let fixture = try BrowserFixture()
        addTeardownBlock { fixture.remove() }
        let site = try HeldSite()
        addTeardownBlock { withExtendedLifetime(site) {} }
        let browser = await fixture.browser(authenticateOwner: { _ in true })
        await browser.privacy.prepareContentRules()
        let tab = browser.tabManager.newTab(isPrivate: isPrivate, url: try site.pages.url("/page"))
        await completedNavigation(of: tab) { _ = tab.displayWebView() }
        return (browser, tab, site)
    }

    /// Reports that the load `action` starts lost its connection, while the site still holds its request.
    func loseConnection(of tab: BrowserTab, to path: String, on site: HeldSite,
                        as code: URLError.Code = .networkConnectionLost, action: () -> Void) async throws {
        let before = site.pages.count(path), last = tab.currentNavigation
        site.hold(path)
        defer { site.release() }
        action()
        try await rendered("the request for \(path)") {
            site.pages.count(path) > before && tab.currentNavigation != nil && tab.currentNavigation !== last
        }
        let address = try site.pages.url(path), view = try XCTUnwrap(tab.loadedWebView)
        // A hidden tab's retry waits to be shown, so nothing else ends the request the site holds.
        if !tab.isDisplayedInWindow() { view.stopLoading() }
        tab.webView(view, didFailProvisionalNavigation: tab.currentNavigation,
                    withError: URLError(code, userInfo: [NSURLErrorFailingURLErrorKey: address]))
    }

    func testReturningToWorkRecoversOnlyThePageWhoseProcessEnded() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let site = try LocalPageFixture { path in
            ("text/html", Data("<title>Work</title><input id='draft'><p>\(path)</p>".utf8))
        }
        let first = await fixture.browser()
        let profiles = BrowserProfiles(original: first.profile, support: fixture.directory)
        let id = profiles.create(name: "Work")
        let work = try XCTUnwrap(profiles.assign(id, to: "single"))
        await work.tabManager.finishRestoration()
        await work.privacy.prepareContentRules()
        XCTAssertEqual(work.profile.filterLists.compiledVersions(), [:],
                       "A second profile compiled the app's own filter lists instead of the fixture's")
        let url = try site.url("/work")
        let tab = try XCTUnwrap(work.tabManager.selectedTab)
        let view = tab.displayWebView()
        let window = try showing(view)
        defer { window.isHidden = true }
        guard await completedNavigation(of: tab, action: { tab.load(url) }) else { return }
        _ = try await view.evaluateJavaScript("document.querySelector('#draft').value = 'unfinished'")

        // A live page should survive ordinary switches without a new navigation.
        XCTAssertTrue(profiles.assign(nil, to: "single") === first)
        XCTAssertTrue(profiles.assign(id, to: "single") === work)
        work.returnToForeground()
        XCTAssertTrue(work.tabManager.selectedTab?.displayWebView() === view)
        let draft = try await view.evaluateJavaScript("document.querySelector('#draft').value")
        XCTAssertEqual(draft as? String, "unfinished")
        XCTAssertEqual(site.count("/work"), 1)

        // The same trip after WebKit reclaimed the hidden renderer needs one safe restore.
        XCTAssertTrue(profiles.assign(nil, to: "single") === first)
        tab.webViewWebContentProcessDidTerminate(view)
        XCTAssertNil(tab.pageError, "Returning to Work must not show Page Stopped Responding for a parked page")
        XCTAssertFalse(view.isLoading)
        XCTAssertEqual(site.count("/work"), 1)
        guard tab.pageError == nil else { return }
        XCTAssertTrue(profiles.assign(id, to: "single") === work)
        guard await completedNavigation(of: tab, action: { work.returnToForeground() }) else { return }
        let text = try await view.evaluateJavaScript("document.querySelector('p').textContent")
        XCTAssertEqual(text as? String, "/work")
        XCTAssertEqual(site.count("/work"), 2)
        XCTAssertEqual(work.profile.history.first(where: { $0.url == tab.url })?.visitCount, 1)
        await profiles.remove(id)
    }

    func testBackgroundLimitRestoresTheLeastRecentlySelectedPageAndItsHistory() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let site = try LocalPageFixture { path in ("text/html", Data("<title>\(path)</title>".utf8)) }
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let tabs = browser.tabManager
        // WebKit suspends a page that is off screen, and a loaded host can take longer than a wait to wake it. Every page
        // has to answer the playback check here, so keep them all on screen. The limit goes by each window's tabs.
        let window = try hosting(UIViewController())
        defer { window.isHidden = true; window.rootViewController = nil }
        func show(_ tab: BrowserTab) {
            let view = tab.displayWebView()
            view.frame = window.bounds
            window.rootViewController?.view.addSubview(view)
        }
        let recent = tabs.newTab(url: try site.url("/recent"))
        await completedNavigation(of: recent) { show(recent) }
        let previous = try site.url("/previous")
        let current = try site.url("/current")
        let oldest = tabs.newTab(url: previous)
        await completedNavigation(of: oldest) { show(oldest) }
        await completedNavigation(of: oldest) { oldest.load(current) }
        tabs.select(recent)

        // The other window shares this profile's budget. Its visible page is outside the eight.
        let other = fixture.launch(sceneID: "other", sharing: browser)
        await other.tabManager.finishRestoration()
        await other.privacy.prepareContentRules()
        for index in 0..<8 {
            let tab = other.tabManager.newTab(url: try site.url("/page-\(index)"))
            await completedNavigation(of: tab) { show(tab) }
        }
        XCTAssertNotNil(oldest.loadedWebView)
        tabs.newTab()
        try await rendered("background eviction after playback checks") {
            oldest.loadedWebView == nil || recent.loadedWebView == nil
        }
        XCTAssertNotNil(recent.loadedWebView)
        XCTAssertNil(oldest.loadedWebView, "The ninth background page should give up its web view")
        guard oldest.loadedWebView == nil else { return }

        tabs.select(oldest)
        await completedNavigation(of: oldest) { show(oldest) }
        let restored = try XCTUnwrap(oldest.loadedWebView)
        XCTAssertEqual(restored.url, current)
        XCTAssertEqual(browser.profile.history.first { $0.url == current }?.visitCount, 1)
        XCTAssertEqual(restored.backForwardList.backItem?.url, previous)
        guard restored.canGoBack else { return }
        await completedNavigation(of: oldest) { oldest.goBack() }
        XCTAssertEqual(restored.url, previous)
        XCTAssertEqual(restored.backForwardList.forwardItem?.url, current)
    }

    func testBackgroundLimitKeepsDetachedAudioAndAnEditedForm() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let tabs = browser.tabManager
        let site = try LocalPageFixture { path in
            switch path {
            case "/shadow":
                return ("text/html", Data("""
                    <div id="host"></div>
                    <script>
                    const shadow = document.getElementById('host').attachShadow({mode: 'closed'});
                    const field = document.createElement('textarea');
                    shadow.appendChild(field);
                    window.editShadow = text => {
                        field.value = text;
                        field.dispatchEvent(new InputEvent('input', {
                            bubbles: true, composed: true, inputType: 'insertText', data: text
                        }));
                    };
                    window.readShadow = () => field.value;
                    </script>
                    """.utf8))
            case "/next":
                return ("text/html", Data("<title>next</title>".utf8))
            default:
                return ("text/html", Data("<input>".utf8))
            }
        }
        let player = tabs.newTab(url: try site.url("/audio"))
        await completedNavigation(of: player) { _ = player.displayWebView() }
        let view = try XCTUnwrap(player.loadedWebView)
        // Detached audio reports playback through WebKit without a document media event.
        fixture.playingMedia.add(view)
        let draft = tabs.newTab(url: try site.url("/draft"))
        await completedNavigation(of: draft) { _ = draft.displayWebView() }
        let editor = try XCTUnwrap(draft.loadedWebView)
        _ = try await editor.evaluateJavaScript("""
            const field = document.querySelector('input');
            field.value = 'draft';
            field.dispatchEvent(new Event('input', {bubbles: true}));
            """)
        try await rendered("the edit reached the tab") { !draft.canEvictPage }
        let shadowDraft = tabs.newTab(url: try site.url("/shadow"))
        await completedNavigation(of: shadowDraft) { _ = shadowDraft.displayWebView() }
        let shadowEditor = try XCTUnwrap(shadowDraft.loadedWebView)
        _ = try await shadowEditor.evaluateJavaScript("""
            window.editShadow('closed shadow draft');
            window.editShadow('closed shadow draft updated');
            """)
        try await rendered("the closed-shadow edit reached the tab") { !shadowDraft.canEvictPage }
        // Nine newer, idle views. Only the oldest of these should be reclaimed.
        let idle = (0..<9).map { _ in tabs.newTab(select: false) }
        for tab in idle { _ = tab.displayWebView() }
        tabs.newTab()
        XCTAssertNil(idle[0].loadedWebView)
        XCTAssertTrue(player.loadedWebView === view, "Detached audio must survive a tab switch")
        XCTAssertTrue(draft.loadedWebView === editor)
        XCTAssertTrue(shadowDraft.loadedWebView === shadowEditor)
        let savedShadowDraft = try await shadowEditor.evaluateJavaScript("window.readShadow()") as? String
        XCTAssertEqual(savedShadowDraft, "closed shadow draft updated")
        XCTAssertEqual(idle.compactMap { $0.loadedWebView }.count, 8)

        // Navigating away replaces the document, so the old closed-shadow draft no longer protects it.
        let replacement = try site.url("/next")
        tabs.select(shadowDraft)
        await completedNavigation(of: shadowDraft) { shadowDraft.load(replacement) }
        XCTAssertTrue(shadowDraft.canEvictPage)
        let newerIdle = (0..<8).map { _ in tabs.newTab(select: false) }
        for tab in newerIdle { _ = tab.displayWebView() }
        tabs.newTab()
        XCTAssertNil(shadowDraft.loadedWebView, "Navigating away must make the replacement document eligible for eviction")
        XCTAssertTrue(player.loadedWebView === view)
        XCTAssertTrue(draft.loadedWebView === editor)
        XCTAssertEqual(newerIdle.compactMap { $0.loadedWebView }.count, 8)
    }

    func testMemoryWarningReclaimsHiddenWindowsAndPreviewsButKeepsBothPanes() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let tabs = browser.tabManager
        let site = try LocalPageFixture { path in ("text/html", Data("<title>\(path)</title>".utf8)) }
        let hidden = tabs.newTab(isPrivate: true, url: try site.url("/private"))
        await completedNavigation(of: hidden) { _ = hidden.displayWebView() }
        let front = tabs.newTab()
        let frontView = front.displayWebView()
        let window = try showing(frontView)
        defer { window.isHidden = true; window.rootViewController = nil }
        let page = try site.url("/front")
        await completedNavigation(of: front) { front.load(page) }
        try await rendered("visible thumbnail") { front.snapshots.cachedPreview != nil }
        let split = tabs.newTab(select: false)
        tabs.openInSplitView(split)
        let splitView = split.displayWebView()

        let parked = fixture.launch(sceneID: "parked", sharing: browser)
        await parked.tabManager.finishRestoration()
        let parkedTab = parked.tabManager.newTab()
        XCTAssertTrue(browser.profile.detach(sceneID: "parked") === parked)
        let scene = UUID().uuidString
        let disconnected = fixture.launch(sceneID: scene, sharing: browser)
        await disconnected.tabManager.finishRestoration()
        let disconnectedTab = disconnected.tabManager.newTab()
        disconnected.noteBackgrounding()
        BrowserScene.disconnected[scene] = disconnected
        defer { BrowserScene.disconnected[scene] = nil }
        for tab in [hidden, parkedTab, disconnectedTab] { XCTAssertNotNil(tab.loadedWebView) }

        NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        XCTAssertNil(front.snapshots.cachedPreview)
        for tab in [hidden, parkedTab, disconnectedTab] { XCTAssertNil(tab.loadedWebView) }
        XCTAssertTrue(front.loadedWebView === frontView)
        XCTAssertTrue(split.loadedWebView === splitView)
    }

    func testBackgroundWebContentTerminationRecoversVisibleTabAndDefersHiddenTab() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let local = try LocalPageFixture { path in
            ("text/html", Data("<title>\(path)</title>".utf8))
        }
        let frontURL = try local.url("/front")
        let hiddenURL = try local.url("/hidden")
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let hidden = browser.tabManager.newTab(url: hiddenURL)
        await completedNavigation(of: hidden) { _ = hidden.displayWebView() }
        let front = browser.tabManager.newTab(url: frontURL)
        await completedNavigation(of: front) { _ = front.displayWebView() }
        let frontView = try XCTUnwrap(front.loadedWebView)
        let hiddenView = try XCTUnwrap(hidden.loadedWebView)
        XCTAssertEqual(browser.profile.history.first(where: { $0.url == frontURL })?.visitCount, 1)
        XCTAssertEqual(browser.profile.history.first(where: { $0.url == hiddenURL })?.visitCount, 1)

        browser.noteBackgrounding()
        front.webViewWebContentProcessDidTerminate(frontView)
        hidden.webViewWebContentProcessDidTerminate(hiddenView)
        XCTAssertNil(front.lastError)
        XCTAssertNil(hidden.lastError)
        XCTAssertEqual(local.count("/front"), 1, "Must not reload while backgrounded")
        XCTAssertEqual(local.count("/hidden"), 1, "Must not reload hidden tabs while backgrounded")

        await completedNavigation(of: front) { browser.returnToForeground() }
        XCTAssertNil(front.lastError)
        XCTAssertEqual(local.count("/front"), 2)
        XCTAssertEqual(local.count("/hidden"), 1, "Hidden tabs wait until selected")
        XCTAssertEqual(browser.profile.history.first(where: { $0.url == frontURL })?.visitCount, 1)

        await completedNavigation(of: hidden) { browser.tabManager.select(hidden) }
        XCTAssertNil(hidden.lastError)
        XCTAssertEqual(local.count("/hidden"), 2)
        XCTAssertEqual(browser.profile.history.first(where: { $0.url == hiddenURL })?.visitCount, 1)

        // A live foreground termination on the visible tab shows recovery instead of auto-reloading in a loop.
        hidden.webViewWebContentProcessDidTerminate(hiddenView)
        XCTAssertNotNil(hidden.lastError)
        XCTAssertTrue(hidden.canRetryFailedNavigation)
        await browser.tabManager.noteLeaving().value
    }

    func testLaterBackgroundTripRecoversAnUnfinishedReload() async throws {
        try await checkInterruptedRecovery(firstVisitFinished: true)
    }

    func testInterruptedRecoveryKeepsTheFirstVisitUntilItFinishes() async throws {
        try await checkInterruptedRecovery(firstVisitFinished: false)
    }

    private func checkInterruptedRecovery(firstVisitFinished: Bool) async throws {
        let script = DispatchGroup()
        try await withLoadInFlight(holdScript: script) { browser, tab, view, _, local, release in
            if firstVisitFinished {
                guard await completedNavigation(of: tab, action: release) else { return }
            }
            browser.noteBackgrounding()
            try endProcess(of: view)
            if !firstVisitFinished { release() }
            do {
                script.enter()
                defer { script.leave() }
                browser.returnToForeground()
                try await rendered("The recovery committed") { local.count("/page") == 2 && tab.hasRenderedDocument }
                XCTAssertFalse(tab.finished)

                browser.noteBackgrounding()
                try endProcess(of: view)
                XCTAssertNil(tab.pageError, "A later trip to the background should allow another recovery")
                guard tab.pageError == nil else { return }
                XCTAssertFalse(view.isLoading)
                XCTAssertEqual(local.count("/page"), 2)
            }
            guard await completedNavigation(of: tab, action: { browser.returnToForeground() }) else { return }
            XCTAssertEqual(local.count("/page"), 3)
            XCTAssertEqual(browser.profile.history.first(where: { $0.url == view.url })?.visitCount, 1)
        }
    }

    func testBackgroundRecoveryRecordsTheBundledChangelogVisitOnce() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let updates = UpdateNotices(defaults: fixture.defaults, reports: nil, preview: true)
        let browser = fixture.launch(updates: updates)
        await browser.tabManager.finishRestoration()
        await browser.privacy.prepareContentRules()
        await FeedbackConfiguration.changelogIndex(preview: true).load.value
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let view = tab.displayWebView()
        guard await pageProcessAnswers(view) else { return }
        let notes = ReleaseNotes.page(BrowserStore.version)
        tab.load(notes, prefersBundled: true)
        XCTAssertEqual(view.url?.scheme, ReleaseNotes.bundledScheme)
        browser.noteBackgrounding()
        try endProcess(of: view)
        guard await completedNavigation(of: tab, action: { browser.returnToForeground() }) else { return }
        XCTAssertEqual(view.url?.scheme, ReleaseNotes.bundledScheme)
        XCTAssertEqual(browser.profile.history.first(where: { $0.url == notes })?.visitCount, 1)
        await browser.tabManager.noteLeaving().value
    }

    func testFoldingReloadsAPageWhoseProcessEndedOnceWithoutAnotherVisit() async throws {
        let (browser, tab, local) = try await foldingPage()
        defer { withExtendedLifetime(local) {} }
        let view = try XCTUnwrap(tab.loadedWebView)

        // The scene stays active while the page moves between the displays.
        browser.noteHinge(from: 0, to: 20)
        guard await completedNavigation(of: tab, action: { tab.webViewWebContentProcessDidTerminate(view) }) else { return }
        XCTAssertNil(tab.pageError)
        XCTAssertEqual(local.count("/page"), 2)
        XCTAssertEqual(browser.profile.history.first(where: { $0.url == tab.url })?.visitCount, 1)

        browser.noteHinge(from: 20, to: 180)
        tab.webViewWebContentProcessDidTerminate(view)
        XCTAssertNil(tab.pageError)
        tab.webViewWebContentProcessDidTerminate(view)
        XCTAssertEqual(tab.pageError?.kind, .crashed, "A page that ends again before it reloads must not loop")
        XCTAssertEqual(tab.standIn.failures, [.crashed], "Only the failure page counts, not the reloads before it")
        XCTAssertTrue(tab.canRetryFailedNavigation)
        await browser.tabManager.noteLeaving().value
    }

    func testSearchAndEmbeddedFormsLeaveThePageRecoverable() async throws {
        let (browser, tab, local) = try await foldingPage()
        defer { withExtendedLifetime(local) {} }
        let view = try XCTUnwrap(tab.loadedWebView)
        guard await completedNavigation(of: tab, action: {
            view.evaluateJavaScript("""
                const form = document.forms[0];
                form.method = 'get';
                form.innerHTML = '<input name="q" value="cats">';
                form.submit()
                """, completionHandler: nil)
        }) else { return }
        let results = "/sent?q=cats"
        XCTAssertEqual(local.count(results), 1)
        browser.noteBackgrounding()
        tab.webViewWebContentProcessDidTerminate(view)
        XCTAssertNil(tab.pageError, "A search result should recover when the tab returns")
        guard tab.pageError == nil, await completedNavigation(of: tab, action: { browser.returnToForeground() }) else { return }
        XCTAssertEqual(local.count(results), 2)

        _ = try await view.callAsyncJavaScript("""
            const frame = document.createElement('iframe');
            frame.name = 'child';
            document.body.append(frame);
            const form = document.forms[0];
            form.target = frame.name;
            await new Promise(resolve => {
                frame.onload = () => { if (frame.contentWindow.location.pathname === '/sent') resolve(); };
                form.submit();
            });
            """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(local.count("/sent"), 1)
        browser.noteBackgrounding()
        tab.webViewWebContentProcessDidTerminate(view)
        XCTAssertNil(tab.pageError, "An embedded POST does not own the page")
        guard tab.pageError == nil, await completedNavigation(of: tab, action: { browser.returnToForeground() }) else { return }
        XCTAssertEqual(local.count(results), 3)
        XCTAssertEqual(local.count("/sent"), 1)
        await browser.tabManager.noteLeaving().value
    }

    func testFoldingNeverSendsAFormAgain() async throws { try await checkFormIsSentOnce(folding: true) }

    func testALostFormResultOnScreenNeverSendsTheFormAgain() async throws { try await checkFormIsSentOnce(folding: false) }

    private func checkFormIsSentOnce(folding: Bool) async throws {
        let (browser, tab, local) = try await foldingPage()
        defer { withExtendedLifetime(local) {} }
        let view = try XCTUnwrap(tab.loadedWebView)
        guard await completedNavigation(of: tab, action: {
            view.evaluateJavaScript("document.forms[0].submit()", completionHandler: nil)
        }) else { return }
        XCTAssertEqual(local.count("/sent"), 1)

        if folding { browser.noteHinge(from: 0, to: 20) }
        tab.webViewWebContentProcessDidTerminate(view)
        XCTAssertEqual(tab.pageError?.kind, .crashed)
        XCTAssertFalse(view.isLoading)
        XCTAssertEqual(local.count("/sent"), 1)
        await browser.tabManager.noteLeaving().value
    }

    func testAHingeAtRestLeavesAStoppedPageOnItsError() async throws {
        let (browser, tab, local) = try await foldingPage()
        defer { withExtendedLifetime(local) {} }
        // Half open on a table, the hinge still reports small changes.
        for (old, new) in [(90.0, 94.0), (94.0, 89.0), (89.0, 93.0)] { browser.noteHinge(from: old, to: new) }
        let view = try XCTUnwrap(tab.loadedWebView)
        guard await completedNavigation(of: tab, action: { tab.webViewWebContentProcessDidTerminate(view) }) else { return }
        XCTAssertNil(tab.pageError, "A page on screen reloads once before its error shows")
        XCTAssertEqual(local.count("/page"), 2)
        XCTAssertEqual(browser.profile.history.first(where: { $0.url == tab.url })?.visitCount, 1)

        tab.webViewWebContentProcessDidTerminate(view)
        XCTAssertEqual(tab.pageError?.kind, .crashed)
        XCTAssertEqual(tab.standIn.failures, [.crashed])
        XCTAssertEqual(local.count("/page"), 2)
        await browser.tabManager.noteLeaving().value
    }

    func testFollowingALinkLetsTheNextPageReloadToo() async throws {
        let (browser, tab, local) = try await foldingPage()
        defer { withExtendedLifetime(local) {} }
        let view = try XCTUnwrap(tab.loadedWebView)
        guard await completedNavigation(of: tab, action: { tab.webViewWebContentProcessDidTerminate(view) }),
              await completedNavigation(of: tab, action: {
                  view.evaluateJavaScript("""
                      const link = document.createElement('a');
                      link.href = '/next';
                      document.body.append(link);
                      link.click()
                      """, completionHandler: nil)
              }),
              await completedNavigation(of: tab, action: { tab.webViewWebContentProcessDidTerminate(view) }) else { return }
        XCTAssertNil(tab.pageError)
        XCTAssertEqual(local.count("/next"), 2)
        await browser.tabManager.noteLeaving().value
    }

    func testAPageLostOnScreenReloadsWhereItWas() async throws { try await checkReloadedPosition() }

    func testAPageLostInTheBackgroundReloadsWhereItWas() async throws { try await checkReloadedPosition(inBackground: true) }

    func testAReloadedPageThatCameBackShorterRestsAtItsEnd() async throws { try await checkReloadedPosition(height: 2500) }

    func testAReloadedPageStaysCoveredUntilItReachesWhereItWas() async throws { try await checkReloadedPosition(growsLate: true) }

    /// Ends the process of a page scrolled 1,800 points down. `height` is how tall the page comes back.
    private func checkReloadedPosition(inBackground: Bool = false, height: Int = 6000, growsLate: Bool = false) async throws {
        let rest = DispatchSemaphore(value: 0)
        defer { rest.signal() }
        let requests = OSAllocatedUnfairLock(initialState: 0)
        // WebKit draws nothing until a page has more than a few words to show.
        let opening = String(repeating: "The path follows the river into the hills. ", count: 12)
        let local = try LocalPageFixture { path in
            if path == "/rest.js" {
                if !Self.signalled(rest) { XCTFail("The rest of the page was never released") }
                return ("text/javascript", Data())
            }
            let first = requests.withLock { $0 += 1; return $0 == 1 }
            let wait = growsLate && !first ? "<script src='/rest.js'></script>" : ""
            return ("text/html", Data("""
                <!doctype html><meta name='viewport' content='width=device-width'><title>Story</title>
                <body style='margin:0'><p>\(opening)</p>\(wait)<div style='height:\(first ? 6000 : height)px'></div>
                """.utf8))
        }
        let page = try local.url("/story")
        // The cover's deadline never passes, so only the page can take the cover away.
        let tab = BrowserTab(clock: CoverClock(), websiteDataStore: .nonPersistent()).hosted()
        tab.configurePrivacy(ruleList: nil, filters: [], settings: PrivacySettings())
        var backgrounded = false
        tab.standIn.isSceneBackgrounded = { backgrounded }
        let view = tab.displayWebView()
        let window = try showing(view)
        defer { window.isHidden = true; window.rootViewController = nil }
        guard await completedNavigation(of: tab, action: { tab.load(page) }) else { return }
        try await rendered("the whole page") { view.scrollView.contentSize.height > 5000 }
        // The toolbar's room below the page is part of how far it scrolls.
        view.scrollView.contentInset.bottom = 76
        view.scrollView.contentOffset.y = 1800
        try await drawFrames(in: view)

        var shownAt: CGFloat?
        let observer = tab.snapshots.$hasDrawn.dropFirst().filter { $0 }.sink { _ in shownAt = view.scrollView.contentOffset.y }
        defer { observer.cancel() }
        if inBackground {
            backgrounded = true
            tab.noteBackgrounding()
            try endProcess(of: view)
        }
        guard try await completedNavigation(of: tab, action: {
            guard inBackground else {
                try self.endProcess(of: view)
                return XCTAssertNil(tab.pageError, "A page on screen must reload before its error shows")
            }
            backgrounded = false
            tab.resumeAfterForeground()
        }, during: {
            guard growsLate else { return }
            try await rendered("the page's first part") { tab.committed }
            try await drawFrames(in: view)
            XCTAssertFalse(tab.snapshots.hasDrawn, "A page too short for its position must not show its top")
            rest.signal()
        }) else { return }
        try await rendered("the reloaded page") { tab.snapshots.hasDrawn }
        try await drawFrames(in: view)
        XCTAssertEqual(local.count("/story"), 2)
        XCTAssertFalse(view.canGoBack, "Back must not lead to the page that was lost")
        let expected = min(1800, view.scrollView.contentSize.height - view.bounds.height + 76)
        XCTAssertGreaterThan(expected, 0)
        XCTAssertEqual(view.scrollView.contentOffset.y, expected, accuracy: 2)
        XCTAssertEqual(try XCTUnwrap(shownAt, "The page was never covered"), expected, accuracy: 2, "The page must not show its top first")
        // Returning from the background opens a grace period of its own.
        guard !inBackground else { return }
        try endProcess(of: view)
        XCTAssertEqual(tab.pageError?.kind, .crashed, "A page that ends again right after its reload must not loop")
        XCTAssertFalse(view.isLoading)
        XCTAssertEqual(local.count("/story"), 2)
    }

    private func drawFrames(in view: WKWebView) async throws {
        _ = try await view.callAsyncJavaScript(
            "await new Promise(done => requestAnimationFrame(() => requestAnimationFrame(() => requestAnimationFrame(done))))",
            contentWorld: .defaultClient)
    }

    private func foldingPage(network: NetworkPath = NetworkPath()) async throws -> (BrowserStore, BrowserTab, LocalPageFixture) {
        let fixture = try BrowserFixture()
        addTeardownBlock { fixture.remove() }
        let local = try LocalPageFixture { path in
            ("text/html", Data("<title>\(path)</title><form method='post' action='/sent'></form>".utf8))
        }
        let browser = fixture.launch(network: network)
        await browser.tabManager.finishRestoration()
        await browser.privacy.prepareContentRules()
        let tab = browser.tabManager.newTab(url: try local.url("/page"))
        await completedNavigation(of: tab) { _ = tab.displayWebView() }
        XCTAssertEqual(local.count("/page"), 1)
        return (browser, tab, local)
    }

    func testProcessLossGraceExpiresSoLaterForegroundCrashShowsRecovery() async throws {
        for folding in [false, true] {
            let local = try LocalPageFixture { _ in ("text/html", Data("<title>Idle</title>".utf8)) }
            let pageURL = try local.url("/idle")
            let clock = CoverClock()
            let tab = BrowserTab(clock: clock, websiteDataStore: .nonPersistent()).hosted()
            tab.configurePrivacy(ruleList: nil, filters: [], settings: PrivacySettings())
            await completedNavigation(of: tab) {
                tab.load(pageURL)
                _ = tab.displayWebView()
            }
            let view = try XCTUnwrap(tab.loadedWebView)
            XCTAssertEqual(local.count("/idle"), 1)

            var backgrounded = !folding
            tab.standIn.isSceneBackgrounded = { backgrounded }
            if !folding { tab.noteBackgrounding() }

            let graceArmed = clock.expectSleep("Grace window armed, folding: \(folding)")
            let graceEnded = clock.expectFinish("Grace window elapsed, folding: \(folding)")
            backgrounded = false
            if folding { tab.noteFolding() } else { tab.resumeAfterForeground() }
            await fulfillment(of: [graceArmed], timeout: 15)
            clock.advance()
            await fulfillment(of: [graceEnded], timeout: 15)
            await Task.yield()

            for reloads in 1...2 {
                guard await completedNavigation(of: tab, action: { tab.webViewWebContentProcessDidTerminate(view) }) else { return }
                XCTAssertNil(tab.pageError)
                XCTAssertEqual(local.count("/idle"), 1 + reloads)
                clock.pass(.seconds(reloads == 1 ? 30 : 29))
            }
            tab.webViewWebContentProcessDidTerminate(view)
            XCTAssertEqual(tab.pageError?.kind, .crashed, "A page that ends within 30 seconds of its reload must not loop")
            XCTAssertTrue(tab.canRetryFailedNavigation)
            XCTAssertFalse(view.isLoading)
            XCTAssertEqual(local.count("/idle"), 3)
        }
    }

    func testCancelledImportLeavesFoldersAndBookmarksUntouched() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let page = Bookmark(title: "Keep", url: URL(string: "https://keep.example/")!)
        browser.library.keepBookmark(page)
        let transfer = Task {
            try await browser.library.importBookmarks([Bookmark(title: "New", url: URL(string: "https://new.example/")!)],
                                              folders: [[Bookmark.Folder("New")]])
        }
        transfer.cancel()
        do {
            _ = try await transfer.value
            XCTFail("Cancelled import committed")
        } catch is CancellationError {}
        XCTAssertEqual(browser.profile.bookmarks, [page])
        XCTAssertTrue(browser.profile.folders.isEmpty)
    }

    func testSessionSaveEndsOnceWhenExpirationOverlapsCompletion() async {
        let task = UIBackgroundTaskIdentifier(rawValue: 42)
        let ended = OSAllocatedUnfairLock(initialState: [UIBackgroundTaskIdentifier]())
        let expiration = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
        defer { expiration.withLock { $0 = nil } }
        let finish = await TabManager.beginSessionSave { expire in
            XCTAssertFalse(Thread.isMainThread, "Registering background work must not block the scene callback")
            expiration.withLock { $0 = expire }
            return task
        } end: { id in
            // Deliver expiration inside the first end call, before completion can return.
            let first = ended.withLock { $0.append(id); return $0.count == 1 }
            if first { expiration.withLock { $0 }?() }
        }
        finish()
        XCTAssertEqual(ended.withLock { $0 }, [task])
    }

    func testSessionSaveNotifiesDefaultsObserversOnMainBeforeSceneExit() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let saved = expectation(description: "The session was saved without a scene change")
        let observer = NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification, object: fixture.defaults)
            .first { @Sendable in ($0.object as? UserDefaults)?.data(forKey: "browser.session.v1") != nil }
            .sink { @Sendable _ in
                XCTAssertTrue(Thread.isMainThread, "A snapshot worker must never enter SwiftUI's defaults observers")
                saved.fulfill()
            }
        defer { observer.cancel() }

        let page = try XCTUnwrap(URL(string: "https://saved.example/"))
        browser.tabManager.newTab(url: page)
        await fulfillment(of: [saved], timeout: 15)
        await browser.tabManager.noteLeaving().value
        let restoredURL = await fixture.browser().tabManager.selectedTab?.url
        XCTAssertEqual(restoredURL, page)
    }

    func testSuggestionsReuseOneRankingUntilTheEditOrLibraryChanges() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        defer { browser.tabManager.noteLeaving() }
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let privateTab = browser.tabManager.newTab(isPrivate: true, select: false)
        func matches() async -> AddressSuggestions.LocalResults {
            await browser.library.suggestions(for: "loc", in: tab).value
        }
        let earlier = browser.library.suggestions(for: "lo", in: tab)
        let original = await matches()
        XCTAssertTrue(earlier.isCancelled)
        let cached = await matches() === original
        XCTAssertTrue(cached)
        let changed = await browser.library.suggestions(for: "local", in: tab).value
        XCTAssertFalse(changed === original)
        let page = try XCTUnwrap(URL(string: "http://localhost:8080/article"))
        tab.load(page)
        tab.host?.recordNavigation(of: tab, to: page, title: "Local article", countsAsVisit: true)
        let visited = await matches()
        let cachedVisit = await matches() === visited
        XCTAssertTrue(cachedVisit)
        XCTAssertEqual(visited.completion?.url, visited.sites.first?.url)
        XCTAssertEqual(visited.completion?.url.absoluteString, "http://localhost:8080/")
        XCTAssertEqual(visited.pages(besides: []).first?.url, page)
        XCTAssertTrue(visited.pages(besides: [page]).isEmpty)
        let privateMatch = await browser.library.suggestions(for: "loc", in: privateTab).value.sites.contains { $0.host == "localhost:8080" }
        XCTAssertFalse(privateMatch)
        browser.library.toggleBookmark(for: tab)
        let saved = await matches()
        XCTAssertEqual(saved.pages(besides: []).first?.symbol, "bookmark")
        XCTAssertFalse(visited === saved)
        browser.library.addShortcut(name: "Other", address: "http://local.test:9000/")
        let includesFavorite = await matches().sites.contains { $0.host == "local.test:9000" }
        XCTAssertTrue(includesFavorite)
        let refreshed = await matches() === saved
        XCTAssertFalse(refreshed)
        browser.library.clearHistory()
        let pages = await matches().pages(besides: []).map(\.url)
        XCTAssertEqual(pages, [page])
    }

}

/// Holds every timer until the test moves one on. A nil `expected` takes any deadline.
final class CoverClock: Clock, @unchecked Sendable {
    var now: ContinuousClock.Instant { lock.withLock { time } }
    let minimumResolution: Duration = .nanoseconds(1)
    let started = XCTestExpectation(description: "Native deadline is armed")
    private let lock = NSLock()
    private var time = ContinuousClock.now
    private var nextSleep: XCTestExpectation?
    private var nextFinish: XCTestExpectation?
    private var asked: [Duration] = []
    private let expected: Duration?
    private var waiting: [UUID: AsyncStream<Void>.Continuation] = [:]
    /// Advanced before anything slept, so the next sleep ends at once.
    private var advancedEarly = false

    init(expected: Duration? = .seconds(3)) { self.expected = expected }

    var deadlines: [Duration] { lock.withLock { asked } }

    func expectSleep(_ description: String) -> XCTestExpectation {
        let expectation = XCTestExpectation(description: description)
        lock.withLock { nextSleep = expectation }
        return expectation
    }

    func expectFinish(_ description: String) -> XCTestExpectation {
        let expectation = XCTestExpectation(description: description)
        lock.withLock { nextFinish = expectation }
        return expectation
    }

    func sleep(until deadline: ContinuousClock.Instant, tolerance: Duration?) async throws {
        let duration = now.duration(to: deadline)
        if let expected { XCTAssertEqual(duration, expected) }
        let (sleepExpectation, finishExpectation) = lock.withLock {
            asked.append(duration)
            let pair = (nextSleep, nextFinish)
            nextSleep = nil
            nextFinish = nil
            return pair
        }
        // Each sleep has its own stream: cancelling one ends its stream, which would wake every later sleep.
        let (stream, tick) = AsyncStream<Void>.makeStream()
        let id = UUID()
        tick.onTermination = { [weak self] _ in
            guard let self else { return }
            _ = lock.withLock { self.waiting.removeValue(forKey: id) }
        }
        let early = lock.withLock {
            defer { advancedEarly = false }
            if !advancedEarly { waiting[id] = tick }
            return advancedEarly
        }
        if early { tick.yield() }
        (sleepExpectation ?? started).fulfill()
        for await _ in stream { break }
        try Task.checkCancellation()
        finishExpectation?.fulfill()
    }

    /// Moves the time this clock reads. Sleeps still wait for `advance()`.
    func pass(_ duration: Duration) { lock.withLock { time += duration } }

    /// Ends every sleep under way.
    func advance() {
        let sleeping = lock.withLock {
            defer { waiting = [:] }
            advancedEarly = waiting.isEmpty
            return Array(waiting.values)
        }
        for tick in sleeping { tick.yield() }
    }
}
#endif
