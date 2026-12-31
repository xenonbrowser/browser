#if !SWIFT_PACKAGE && os(iOS)
import Combine
import FeedbackIntakeClient
import Foundation
import SwiftUI
import UIKit
import WebKit
import XCTest
import os
@testable import Xenon
import XenonCore

@MainActor
class BrowserSessionTestCase: XCTestCase {
    /// Runs `step`, then waits under the shared ceiling for the page to report a band `matching`. Only a report made
    /// after the step starts counts, so a band an earlier step left showing cannot stand in for this step's report.
    /// Throws, ending the test, when no such report arrives.
    @MainActor func reportBand(of tab: BrowserTab, at moment: String, matching: @escaping (UIColor) -> Bool,
                               after step: @MainActor () async throws -> Void) async throws {
        let view = try XCTUnwrap(tab.loadedWebView)
        let reported = XCTestExpectation(description: "The page reported the band at \(moment)")
        reported.assertForOverFulfill = false
        // The page's report sets the under-page colour.
        let reports = view.publisher(for: \.underPageBackgroundColor, options: [.new]).sink { _ in
            if matching(tab.bandColour) { reported.fulfill() }
        }
        defer { reports.cancel() }
        try await step()
        guard await XCTWaiter().fulfillment(of: [reported], timeout: 15) == .completed else {
            throw BandUnreported(moment: moment, shown: tab.bandColour)
        }
    }

    /// Waits until any reload or live-theme cover has lifted so edge reports reach the tab directly.
    @MainActor func waitForUncoveredPage(_ view: WKWebView) async throws {
        try await rendered("Page cover lifted", timeout: 5) {
            view.superview == nil || view.superview?.subviews.last === view
        }
    }

    /// Waits for any held page cover to lift and for `PageEdges` to report the settled edges to the tab.
    @MainActor func waitForSettledBackground(of view: WKWebView) async throws {
        try await waitForUncoveredPage(view)
        _ = try await view.callAsyncJavaScript("await __xenonSettledBackground()", contentWorld: .defaultClient)
    }

    func waitForPageOutput(in root: UIViewController) async throws {
        try await rendered("Page output presented") {
            guard let output = root.presentedViewController else { return false }
            return output.viewIfLoaded?.window != nil && !output.isBeingPresented
        }
    }
}

struct BandUnreported: Error, CustomStringConvertible {
    let moment: String
    let shown: UIColor
    var description: String { "The page did not report the band at \(moment) within 15 s; it shows \(shown)" }
}

final class BrowserSessionTests: BrowserSessionTestCase {
    private func foregroundBrowserScene() async throws -> BrowserScene {
        func active() -> BrowserScene? {
            BrowserScene.activeScenes.allObjects.first { $0.windowScene?.activationState == .foregroundActive }
        }
        if active() == nil {
            let activated = expectation(forNotification: UIScene.didActivateNotification, object: nil)
            await fulfillment(of: [activated], timeout: 15)
        }
        return try XCTUnwrap(active())
    }

    func testThemeBlendSurvivesRegularTabReplacementButEndsForPrivateContent() async throws {
        let scene = try await foregroundBrowserScene()
        let window = try XCTUnwrap(scene.windowScene?.keyWindow)
        let browser = try XCTUnwrap(scene.browser)
        await browser.tabManager.finishRestoration()
        let original = browser.tabManager.selectedTabID
        let replacement = browser.tabManager.newTab(select: false)
        let hidden = browser.tabManager.newTab(isPrivate: true, select: false)
        defer {
            scene.endBlend()
            browser.tabManager.selectedTabID = original
            browser.tabManager.close(hidden)
            browser.tabManager.close(replacement)
        }
        let previous = window.subviews
        scene.blendAppearance()
        let transition = try XCTUnwrap(window.subviews.first { !previous.contains($0) })
        // Session restoration publishes the saved tab in place of the launch
        // placeholder. Check the overlay in this turn, before animation completion.
        browser.tabManager.selectedTabID = replacement.id
        XCTAssertTrue(transition.superview === window, "Replacing the regular launch tab cut the theme transition short")
        browser.tabManager.selectedTabID = hidden.id
        XCTAssertNil(transition.superview, "No previous appearance may cover a private tab")
    }

    func testPrivatePageStaysCoveredUntilTheLockTakesOver() async throws {
        let scene = try await foregroundBrowserScene()
        let ui = try XCTUnwrap(scene.windowScene)
        let window = try XCTUnwrap(ui.keyWindow)
        let browser = try XCTUnwrap(scene.browser)
        let tabs = browser.tabManager
        await tabs.finishRestoration()
        let original = tabs.selectedTabID
        let key = PrivacyController.privateLockKey
        let prior = browser.profile.defaults.object(forKey: key)
        browser.profile.setFlag(false, key)
        let regular = tabs.newTab()
        let hidden = tabs.newTab(isPrivate: true, select: false)
        defer {
            browser.profile.defaults.set(prior, forKey: key)
            tabs.selectedTabID = original
            tabs.close(hidden)
            tabs.close(regular)
            browser.returnToForeground()
            scene.sceneDidBecomeActive(ui)
        }
        let previous = window.subviews
        scene.sceneWillResignActive(ui)
        XCTAssertEqual(window.subviews, previous, "A background private tab must not hide a regular page")
        scene.sceneDidBecomeActive(ui)
        tabs.select(hidden)
        scene.sceneWillResignActive(ui)
        let cover = try XCTUnwrap(window.subviews.last.flatMap { previous.contains($0) ? nil : $0 },
                                  "The private page must be covered before backgrounding")
        XCTAssertEqual(cover.frame, window.bounds)
        XCTAssertEqual(cover.backgroundColor?.cgColor.alpha, 1)
        scene.sceneDidBecomeActive(ui)
        XCTAssertNil(cover.superview)

        await browser.privacy.setPrivateLock(true)
        XCTAssertFalse(browser.privacy.isLocked(hidden))
        scene.sceneWillResignActive(ui)
        let shield = try XCTUnwrap(window.subviews.last)
        scene.sceneDidEnterBackground(ui)
        scene.sceneDidBecomeActive(ui)
        XCTAssertTrue(browser.privacy.isLocked(hidden))
        XCTAssertIdentical(shield.superview, window, "SwiftUI has not replaced the private page yet")
        try await rendered("Private lock has taken over from the shield") { shield.superview == nil }
    }

    func testThemeTransitionStaysOnTheBrowserWhenAnotherWindowHasFocus() async throws {
        let delegate = try await foregroundBrowserScene()
        let scene = try XCTUnwrap(delegate.windowScene)
        let browser = try XCTUnwrap(scene.keyWindow)
        let overlay = UIWindow(windowScene: scene)
        overlay.windowLevel = .alert
        overlay.rootViewController = UIViewController()
        defer {
            delegate.endBlend()
            overlay.isHidden = true
            browser.makeKey()
        }
        overlay.makeKeyAndVisible()
        XCTAssertTrue(overlay.isKeyWindow)
        let previous = browser.subviews
        delegate.blendAppearance()
        let transition = try XCTUnwrap(browser.subviews.first { !previous.contains($0) },
                                       "The visible browser must blend even without keyboard focus")
        XCTAssertTrue(transition.accessibilityElementsHidden)
        XCTAssertFalse(transition.isUserInteractionEnabled)
        delegate.endBlend()
        XCTAssertNil(transition.superview)
    }

    func testSwitchingToAnEmptyProfileReturnsWithAStartPage() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let home = await fixture.browser()
        let profiles = BrowserProfiles(original: home.profile, support: fixture.directory)
        let work = profiles.create(name: "Work")
        let original = try XCTUnwrap(home.tabManager.selectedTab)
        let opened = await profiles.select(work, in: "single")
        let other = try XCTUnwrap(opened)
        await other.tabManager.finishRestoration()
        other.tabManager.close(try XCTUnwrap(other.tabManager.selectedTab))
        XCTAssertTrue(other.tabManager.tabs.isEmpty)
        let events = other.tabManager.tabOpenEvents
        let returned = await profiles.select(nil, in: "single")
        XCTAssertTrue(returned?.tabManager.selectedTab === original)

        // Inspect the handoff itself, before a view or foreground task can repair it.
        let resumed = await profiles.select(work, in: "single")
        let tab = try XCTUnwrap(resumed?.tabManager.selectedTab, "An empty profile must already have a tab when switching finishes")
        XCTAssertEqual(resumed?.tabManager.tabs.count, 1)
        XCTAssertNil(tab.url)
        XCTAssertFalse(tab.wantsAddressFocus)
        XCTAssertEqual(resumed?.tabManager.tabOpenEvents, events)
        _ = await profiles.select(nil, in: "single")
        await profiles.remove(work)
    }

    func testProfileUpgradeKeepsLegacySlotsAndReassignsOnlyOneWindow() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let url = URL(string: "https://legacy.example/")!
        let folder = [Bookmark.Folder("Imported", occurrence: 2)]
        var page = Bookmark(title: "Kept", url: url)
        page.path = folder
        try fixture.write([folder], key: "browser.bookmarkFolders.v1")
        try fixture.write([page], key: "browser.bookmarks.v1")
        try fixture.write([BrowserFixture.Tab(title: "Old", url: url, group: nil, selected: true)],
                          key: "browser.session.v1")
        var preferences = BrowserPreferences()
        preferences.searchEngine = .brave
        try fixture.write(preferences, key: "browser.preferences.v1")

        // Stop after registering a second identity, before opening any window in it.
        let initial = fixture.launch(sceneID: "one")
        let catalog = BrowserProfiles(original: initial.profile, support: fixture.directory)
        let id = catalog.create()
        await initial.tabManager.finishRestoration()
        let profiles = BrowserProfiles(original: fixture.launch(sceneID: "one").profile, support: fixture.directory)
        let original = profiles.connect("one")
        await original.tabManager.finishRestoration()
        XCTAssertEqual(original.tabManager.selectedTab?.url, url)
        XCTAssertEqual(original.profile.bookmarks, [page])
        XCTAssertEqual(original.profile.folders, [folder])
        XCTAssertEqual(original.profile.preferences.searchEngine, .brave)
        let neighbor = profiles.connect("two")
        await neighbor.tabManager.finishRestoration()
        let other = try XCTUnwrap(profiles.assign(id, to: "one"))
        await other.tabManager.finishRestoration()
        XCTAssertEqual(other.profile.defaults.string(forKey: BrowserTab.darkPagesKey), "Off")
        XCTAssertTrue(other.profile.bookmarks.isEmpty)
        XCTAssertNil(other.tabManager.selectedTab?.url)
        XCTAssertEqual(other.profile.preferences.searchEngine, BrowserPreferences().searchEngine)
        let site = URL(string: "https://second.example/")!
        other.privacy.updateSite(for: url) { $0.desktop = true }
        other.library.toggleBookmark("Second", site)
        other.open(site)
        other.tabManager.newTab(isPrivate: true, url: url)
        original.library.toggleBookmark("Stale", site)
        XCTAssertFalse(neighbor.library.isBookmarked(site))
        XCTAssertEqual(neighbor.privacy.site(for: url), SiteSettings())
        await other.tabManager.noteLeaving().value
        let again = BrowserProfiles(original: fixture.launch(sceneID: "two").profile, support: fixture.directory)
        let reopened = again.connect("one")
        await reopened.tabManager.finishRestoration()
        XCTAssertEqual(reopened.tabManager.tabs.compactMap(\.url), [site])
        XCTAssertEqual(reopened.privacy.site(for: url).desktop, true)
        XCTAssertEqual(reopened.profile.bookmarks.map(\.url), [site])
        let library = fixture.directory.appending(path: "Profiles/\(id.uuidString)/Library")
        XCTAssertTrue(FileManager.default.fileExists(atPath: library.appending(path: "browser.bookmarks.v1.json").path))
        let back = try XCTUnwrap(again.assign(nil, to: "one"))
        await back.tabManager.finishRestoration()
        XCTAssertEqual(back.tabManager.selectedTab?.url, url)
        XCTAssertEqual(back.profile.bookmarks, [page])
        await again.remove(id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: library.path))
        XCTAssertNil(again.assign(id, to: "one"))
        XCTAssertTrue(again.connect("one") === back)
        XCTAssertEqual(back.profile.folders, [folder])
    }

    func testProfileLockRejectsCancelledAndStaleSwitchesAndProtectsOtherWindows() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        var allow = true
        var interrupt: (() -> Void)?
        let first = await fixture.browser(authenticateOwner: { _ in
            interrupt?()
            return allow
        })
        let profiles = BrowserProfiles(original: first.profile, support: fixture.directory)
        let neighbor = profiles.connect("second")
        let work = profiles.create(name: "Work")
        let original = profiles.identity(nil)
        let edited = await profiles.save(.init(id: work, name: "Studio", symbol: "briefcase"),
                                         replacing: profiles.identity(work), in: "single")
        XCTAssertTrue(edited)
        var locked = original
        locked.locked = true
        let enabled = await profiles.save(locked, replacing: original, in: "single")
        XCTAssertTrue(enabled)
        XCTAssertFalse(profiles.isLocked("single"))
        XCTAssertTrue(profiles.isLocked("second"))
        profiles.background("single")
        first.coverProfile()
        XCTAssertTrue(profiles.isLocked("single"))
        let visible = try XCTUnwrap(first.tabManager.selectedTab)
        XCTAssertTrue(visible.isPrivateLocked())
        XCTAssertFalse(visible.isDisplayedInWindow())
        first.open(BrowserEntry.link("search"))
        XCTAssertTrue(first.tabManager.selectedTab === visible)

        let switched = await profiles.select(work, in: "single")
        let active = try XCTUnwrap(switched)
        await active.tabManager.finishRestoration()
        allow = false
        let refused = await profiles.select(nil, in: "single")
        XCTAssertNil(refused)
        XCTAssertTrue(profiles.connect("single") === active)
        allow = true
        interrupt = { profiles.background("single") }
        let stale = await profiles.select(nil, in: "single")
        XCTAssertNil(stale)
        XCTAssertTrue(profiles.connect("single") === active)
        interrupt = nil
        let restored = BrowserProfiles(original: fixture.launch().profile, support: fixture.directory)
        XCTAssertTrue(restored.isLocked("second"))
        XCTAssertEqual(restored.identity(work).name, "Studio")
        XCTAssertEqual(restored.identity(work).symbol, "briefcase")
        let unlocked = await profiles.select(nil, in: "second")
        XCTAssertTrue(unlocked === neighbor)
        let inUse = await profiles.delete(work, from: "second")
        XCTAssertEqual(inUse, .refused)
        XCTAssertTrue(profiles.connect("single") === active)
        let back = await profiles.select(nil, in: "single")
        XCTAssertTrue(back === first)
        let removed = await profiles.delete(work, from: "second")
        XCTAssertNotEqual(removed, .refused)
        XCTAssertNil(profiles.assign(work, to: "second"))
        XCTAssertTrue(profiles.connect("second") === neighbor)
    }

    func testProfileRemovalWaitsUntilWebKitReleasesItsStore() async throws {
        var views: [WKWebView] = []
        try await assertRemovalWaitsForFailingStore(fail: { id, _ in
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = WKWebsiteDataStore(forIdentifier: id)
            views.append(WKWebView(frame: .zero, configuration: configuration))
        }, recover: { views.removeAll() })
    }

    func testProfileRemovalWaitsUntilItsFilesCanBeDeleted() async throws {
        var root: URL?
        defer { if let root { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path) } }
        try await assertRemovalWaitsForFailingStore(fail: { _, profiles in
            root = profiles
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: profiles.path)
        }, recover: {
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: XCTUnwrap(root).path)
        })
    }

    func testRetryDuringAnotherRemovalRevisitsTheFailedProfile() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let original = await fixture.browser()
        var catalog = ProfileCatalog()
        catalog.removing = [UUID(), UUID()]
        try fixture.write(catalog, key: "browser.profiles.v1")

        // Whichever store is erased first fails once. Request a retry when the
        // other store starts, while the first is still marked as attempted.
        let failed = OSAllocatedUnfairLock<UUID?>(initialState: nil)
        weak var owner: BrowserProfiles?
        var joined: Task<Bool, Never>?
        let profiles = BrowserProfiles(original: original.profile, support: fixture.directory) { id in
            if joined == nil, let previous = failed.withLock({ $0 }), previous != id {
                joined = owner?.retryRemovals()
            }
            return KagiSession(read: {
                failed.withLock {
                    guard $0 == nil else { return nil }
                    $0 = id
                    return "token"
                }
            }, write: { _ in })
        }
        owner = profiles
        try await rendered("Retry joined the second removal") { joined != nil }
        let erased = await (try XCTUnwrap(joined)).value
        XCTAssertTrue(erased)
        XCTAssertEqual(try fixture.removalMarkers(), [])
    }

    func testProfileRemovalWaitsUntilItsCredentialIsDeleted() async throws {
        let keychainFails = OSAllocatedUnfairLock(initialState: false)
        try await assertRemovalWaitsForFailingStore(keychainFails: keychainFails, fail: { _, _ in
            keychainFails.withLock { $0 = true }
        }, recover: { keychainFails.withLock { $0 = false } })
    }

    /// One local store fails. The identity is gone at once, its session keeps an owner and Settings
    /// reports the unfinished cleanup until a retry after the store recovers erases it.
    private func assertRemovalWaitsForFailingStore(
        keychainFails: OSAllocatedUnfairLock<Bool> = .init(initialState: false),
        fail: (UUID, URL) throws -> Void, recover: () throws -> Void
    ) async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let original = await fixture.browser()
        let profiles = BrowserProfiles(original: original.profile, support: fixture.directory) { _ in
            KagiSession(read: { keychainFails.withLock { $0 } ? "token" : nil }, write: { _ in })
        }
        let kept = try fixture.profileFile(profiles.create(name: "Kept"))
        let id = profiles.create(name: "Removed")
        let saved = try fixture.profileFile(id)
        try fail(id, fixture.directory.appending(path: "Profiles"))
        let removal = await profiles.delete(id, from: "single")
        XCTAssertEqual(removal, .incomplete)
        XCTAssertEqual(profiles.cleanup, .failed)
        XCTAssertNil(profiles.resolve(id.uuidString))
        XCTAssertNil(profiles.assign(id, to: "single"))
        XCTAssertEqual(profiles.choices.map(\.name), ["Default", "Kept"])
        var completed = false
        try XCTUnwrap(profiles.downloads(for: DownloadStore.identifier(for: id))).backgroundCompletion = { completed = true }
        XCTAssertTrue(completed, "A late background event must still reach the session's owner and complete")
        let retry = profiles.retryRemovals()
        XCTAssertEqual(profiles.retryRemovals(), retry, "A retry joins the attempt in flight")
        XCTAssertEqual(profiles.cleanup, .erasing)
        let failedAgain = await retry.value
        XCTAssertFalse(failedAgain)
        XCTAssertEqual(try fixture.removalMarkers(), [id], "The marker must survive a restart until cleanup finishes")

        try recover()
        let erased = await profiles.retryRemovals().value
        XCTAssertTrue(erased)
        XCTAssertNil(profiles.cleanup)
        XCTAssertNil(profiles.downloads(for: DownloadStore.identifier(for: id)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: saved.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: kept.path))
        XCTAssertEqual(try fixture.removalMarkers(), [])
        let again = await profiles.retryRemovals().value
        XCTAssertTrue(again, "Retrying a finished removal changes nothing")
    }

    func testDiscardMovesOnlyTheClosedScenesTabsWithoutStartingDormantProfiles() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let original = await fixture.browser()
        let profiles = BrowserProfiles(original: original.profile, support: fixture.directory) { _ in
            XCTFail("Discard started a dormant profile")
            return KagiSession(read: { nil }, write: { _ in })
        }
        let id = profiles.create()
        let suite = try XCTUnwrap(Bundle.main.bundleIdentifier) + ".profile." + id.uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let folder = fixture.directory.appending(path: "Profiles/\(id.uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let closed = TabManager.Session(id: "gone", original: "gone", directory: folder)
        let other = TabManager.Session(id: "open", original: "gone", directory: folder)
        defaults.set("gone", forKey: BrowserStore.Keys.originalScene)
        defaults.set(["gone", "open"], forKey: BrowserStore.Keys.scenes)
        for slot in [closed, other] {
            for key in [slot.tabs, slot.groups, slot.closed, slot.picture] { defaults.set(Data([1]), forKey: key) }
            try Data([1]).write(to: slot.file)
        }
        let page = URL(string: "https://kept.example/")!
        let pages = [page, URL(string: "https://secret.example/")!, URL(string: "https://www.pornhub.com/watch")!].map {
            BrowserFixture.Tab(title: "Page", url: $0, group: nil, selected: nil)
        }
        defaults.set(try JSONEncoder().encode(pages), forKey: closed.tabs)
        defaults.set(try JSONEncoder().encode(["secret.example"]), forKey: BrowserStore.Keys.unrecordedSites)
        defaults.set(true, forKey: PrivacyController.excludeAdultSitesKey)
        profiles.discard("gone")
        await original.profile.snapshots.finish()
        XCTAssertEqual(defaults.stringArray(forKey: BrowserStore.Keys.scenes), ["open"])
        for key in [closed.tabs, closed.groups, closed.closed, closed.picture] { XCTAssertNil(defaults.data(forKey: key)) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: closed.file.path))
        XCTAssertEqual(defaults.data(forKey: other.tabs), Data([1]))
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.file.path))
        let kept = try XCTUnwrap(defaults.data(forKey: "browser.recentlyClosed.v1.kept"))
        XCTAssertEqual(try JSONDecoder().decode([TabManager.ClosedTab].self, from: kept).map(\.url), [page])

        // The profile's last window leaves its tabs in the slot that the next one takes over.
        defaults.set(try JSONEncoder().encode(pages), forKey: other.tabs)
        profiles.discard("open")
        await original.profile.snapshots.finish()
        XCTAssertNil(defaults.string(forKey: BrowserStore.Keys.originalScene))
        XCTAssertNil(defaults.data(forKey: other.tabs))
        let waiting = try XCTUnwrap(defaults.data(forKey: BrowserStore.Keys.session))
        XCTAssertEqual(try JSONDecoder().decode([BrowserFixture.Tab].self, from: waiting).map(\.url), [page])
        XCTAssertNil(AdultSiteList.bundled.current, "The dormant profile's check retained the domain set")
    }

    func testLegacyProfilePicturesLeaveTheRoutingCatalogAndSurviveRelaunch() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let key = "browser.profiles.v1"
        var legacy = ProfileCatalog()
        legacy.identities = [.init(id: nil, name: "Original", picture: LocalPageFixture.pixel, locked: true)]
        try fixture.write(legacy, key: key)
        let first = await fixture.browser()
        let profiles = BrowserProfiles(original: first.profile, in: fixture.directory)
        await profiles.routingTask?.value
        XCTAssertTrue(profiles.isLocked("single"))
        profiles.showsIcon = true
        await first.profile.snapshots.finish()
        let saved = try fixture.read(ProfileCatalog.self, key: key)
        XCTAssertNil(saved.identity(nil).picture, "Switching windows must not rewrite avatar bytes")
        let second = await fixture.browser()
        let restored = BrowserProfiles(original: second.profile, in: fixture.directory)
        await restored.routingTask?.value
        await second.profile.snapshots.finish()
        XCTAssertTrue(restored.showsIcon)
        XCTAssertEqual(restored.identity(nil).picture, LocalPageFixture.pixel)
    }

    func testProtectedProfileCreationSavesItsPhotoWithoutSwitching() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        var approve = false
        let window = await fixture.browser(authenticateOwner: { _ in approve })
        let profiles = BrowserProfiles(original: window.profile, support: fixture.directory)
        var draft = BrowserProfiles.Identity(id: UUID(), name: profiles.suggestedName, locked: true)
        let photos = FavoritePhoto()
        await photos.load({ LocalPageFixture.pixel }) { icon in
            if case .picture(let bytes) = icon { draft.picture = bytes }
        }.value
        let picture = try XCTUnwrap(draft.picture)
        let refused = await profiles.save(draft, replacing: nil, in: "single")
        XCTAssertFalse(refused)
        XCTAssertFalse(profiles.hasAlternatives)
        approve = true
        let discovery = try XCTUnwrap(URL(string: "https://t3.codes/"))
        XCTAssertTrue(window.profile.support.unlockAppearance(for: discovery))
        let saved = await profiles.save(draft, replacing: nil, in: "single", theme: .t3)
        XCTAssertTrue(saved)
        XCTAssertTrue(profiles.connect("single") === window)
        XCTAssertFalse(profiles.showsIcon)
        profiles.showsIcon = true
        let reopened = BrowserProfiles(original: fixture.launch().profile, support: fixture.directory)
        await reopened.original.snapshots.finish()
        XCTAssertTrue(reopened.showsIcon)
        let work = try XCTUnwrap(reopened.choices.first { $0.name == draft.name })
        XCTAssertEqual(work.picture, picture)
        XCTAssertTrue(work.locked)
        XCTAssertEqual(reopened.theme(for: work.id), .t3)
        XCTAssertNil(fixture.defaults.string(forKey: XenonTheme.Collection.themeKey))
        let changed = await reopened.save(work, replacing: work, in: "single", theme: .standard)
        XCTAssertFalse(changed)
        XCTAssertEqual(reopened.theme(for: work.id), .t3, "Declining authentication must leave the saved theme intact")
        let denied = await reopened.select(work.id, in: "second")
        XCTAssertNil(denied)
    }

    func testSavedWebsiteRoutesOverrideFocusAfterColdLaunch() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let initial = BrowserProfiles(original: fixture.launch().profile, support: fixture.directory)
        let work = initial.create(name: "Work")
        let study = initial.create(name: "Study")
        fixture.defaults.set(study.uuidString, forKey: "browser.focusProfile.v1")
        fixture.defaults.set(try JSONSerialization.data(withJSONObject: [
            "example.org": ["profile": work.uuidString, "subdomains": true],
            "docs.example.org": ["profile": "original", "subdomains": false]
        ]), forKey: "browser.websiteProfiles.v1")

        let profiles = BrowserProfiles(original: fixture.launch().profile, support: fixture.directory)
        func recipient(_ host: String) throws -> UUID? {
            let url = try XCTUnwrap(URL(string: "https://" + host + "/path"))
            return try XCTUnwrap(profiles.destination(for: url, in: "single")).id
        }
        XCTAssertEqual(try recipient("EXAMPLE.ORG"), work)
        XCTAssertEqual(try recipient("a.example.org"), work)
        XCTAssertNil(try recipient("docs.example.org"))
        XCTAssertEqual(try recipient("sub.docs.example.org"), work)
        XCTAssertEqual(try recipient("fakeexample.org"), study)
        XCTAssertEqual(try recipient("example.org.invalid"), study)
        await profiles.remove(work)
        XCTAssertEqual(try recipient("example.org"), study)
        await profiles.remove(study)
        XCTAssertNil(try recipient("example.org"))
    }

    func testKeepingSearchInProfileRecordsItOnlyAfterConsent() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let home = await fixture.browser()
        let profiles = BrowserProfiles(original: home.profile, support: fixture.directory)
        let work = profiles.create(name: "Work")
        let window = profiles.connect("single")
        let tab = try XCTUnwrap(window.tabManager.selectedTab)
        profiles.setFocus(work.uuidString)
        let query = "two profiles"
        window.navigate(query, in: tab)
        let prompt = try XCTUnwrap(window.profilePrompt)
        XCTAssertTrue(window.library.suggestedActivity(in: tab).searches.isEmpty)
        window.openHere(prompt)
        XCTAssertEqual(window.library.suggestedActivity(in: tab).searches, [query])

        window.profile.defaults.set(true, forKey: "xenon.address.allowSignIn")
        window.navigate("https://reader:synthetic@example.com/", in: tab)
        let signIn = try XCTUnwrap(window.profilePrompt)
        XCTAssertEqual(signIn.entry.url.absoluteString, "https://example.com/", "Another profile gets the address alone")
        window.openHere(signIn)
        XCTAssertEqual(tab.dialogs.addressSignIn?.credential.user, "reader")
        await profiles.remove(work)
    }

    func testKeepingANewTabLinkInProfileInsertsOneTabButAnIncomingLinkReusesTheStartPage() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let home = await fixture.browser()
        let profiles = BrowserProfiles(original: home.profile, support: fixture.directory)
        let work = profiles.create(name: "Work")
        let window = profiles.connect("single")
        await window.tabManager.finishRestoration()
        let start = try XCTUnwrap(window.tabManager.selectedTab)
        XCTAssertNil(start.url)
        let url = URL(string: "https://assigned.example/")!
        profiles.setWebsite("assigned.example", profile: work.uuidString)
        // What BrowserRootView does with a window-level answer.
        func keepHere(_ prompt: BrowserStore.ProfilePrompt) {
            window.openHere(prompt)
            if let entry = window.pendingEntry {
                window.pendingEntry = nil
                window.open(entry)
            }
        }

        // Open in New Tab and the Tabs drop: Cancel adds nothing, keeping it adds one selected tab.
        window.tabManager.newTab(url: url)
        let prompt = try XCTUnwrap(window.profilePrompt)
        XCTAssertEqual(window.tabManager.tabs.count, 1)
        keepHere(prompt)
        XCTAssertEqual(window.tabManager.tabs.count, 2)
        XCTAssertNil(start.url, "The start page stays as it was")
        XCTAssertFalse(window.tabManager.selectedTab === start)
        XCTAssertEqual(window.tabManager.selectedTab?.url, url)

        // An incoming link still lands in an empty start page.
        window.tabManager.select(start)
        window.open(url)
        keepHere(try XCTUnwrap(window.profilePrompt))
        XCTAssertEqual(window.tabManager.tabs.count, 2)
        XCTAssertTrue(window.tabManager.selectedTab === start)
        XCTAssertEqual(start.url, url)
        await profiles.remove(work)
    }

    func testLockedWindowRoutesIncomingAddressOnlyAfterUnlock() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let home = await fixture.browser(authenticateOwner: { _ in true })
        let profiles = BrowserProfiles(original: home.profile, support: fixture.directory)
        let current = profiles.create(name: "Home", locked: true)
        let window = try XCTUnwrap(profiles.assign(current, to: "single"))
        await window.tabManager.finishRestoration()
        window.coverProfile()
        let url = URL(string: "https://assigned.example/")!
        profiles.setWebsite("assigned.example", profile: "original")
        XCTAssertTrue(window.requestProfile(for: url), "Hold the address instead of approving a load behind the lock")
        XCTAssertNil(window.profilePrompt)
        let unlocked = await profiles.select(current, in: "single")
        XCTAssertTrue(unlocked === window)
        window.uncoverProfile()
        window.returnToForeground()
        XCTAssertEqual(window.profilePrompt?.target.routingID, "original")
        XCTAssertEqual(window.profilePrompt?.url, url)
        XCTAssertNil(window.pendingEntry)
        await profiles.remove(current)
    }

    func testFocusEndingDuringAuthenticationKeepsTheOriginalDefault() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        var endFocus: (() -> Void)?
        let home = await fixture.browser(authenticateOwner: { _ in endFocus?(); return true })
        let profiles = BrowserProfiles(original: home.profile, support: fixture.directory)
        let work = profiles.create(name: "Work", locked: true)
        profiles.setFocus(work.uuidString)
        endFocus = { [weak profiles] in profiles?.setFocus(nil) }
        let accepted = await profiles.select(work, in: "single", suggested: true)
        XCTAssertEqual(accepted?.profile.id, work)
        XCTAssertNil(profiles.focus)
        XCTAssertNil(profiles.preferred(for: nil, in: "single").id)
        await profiles.remove(work)
    }

    func testFocusChangesOnlyNewBrowsingAndRestoresEachWindowDefault() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let home = fixture.launch(sceneID: "one")
        let profiles = BrowserProfiles(original: home.profile, support: fixture.directory)
        let first = profiles.connect("one")
        let work = profiles.create(name: "Work")
        let locked = profiles.create(name: "Locked", locked: true)
        let other = try XCTUnwrap(profiles.assign(work, to: "two"))
        await first.tabManager.finishRestoration()
        await other.tabManager.finishRestoration()
        let tab = try XCTUnwrap(first.tabManager.selectedTab)
        let url = URL(string: "https://example.org/")!
        profiles.setFocus(work.uuidString)
        first.navigate(url.absoluteString, in: tab)
        XCTAssertEqual(first.profilePrompt?.target.id, work)
        XCTAssertNil(tab.url)
        first.profilePrompt = nil
        XCTAssertTrue(first.tabManager.selectedTab === tab)
        XCTAssertTrue(profiles.connect("two") === other)
        let switched = await profiles.select(work, in: "one", suggested: true)
        let active = try XCTUnwrap(switched)
        profiles.setFocus(locked.uuidString)
        XCTAssertEqual(profiles.destination(for: BrowserEntry.link("new"), in: "one")?.id, locked)
        let denied = await profiles.select(locked, in: "one", suggested: true)
        XCTAssertNil(denied)
        XCTAssertTrue(profiles.connect("one") === active)
        profiles.setFocus(nil)
        XCTAssertNil(profiles.preferred(for: nil, in: "one").id)
        XCTAssertEqual(profiles.preferred(for: nil, in: "two").id, work)
        XCTAssertTrue(profiles.connect("one") === active)
        profiles.setFocus(UUID().uuidString)
        XCTAssertNil(profiles.focus)
        await profiles.remove(locked)
        await profiles.remove(work)
    }

    func testWebsiteAssignmentSurvivesRestartButNeverReroutesPrivateOrExplicitLoads() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let profiles = BrowserProfiles(original: fixture.launch().profile, support: fixture.directory)
        let work = profiles.create(name: "Work", locked: true)
        let url = URL(string: "https://example.org/")!
        profiles.setWebsite("example.org", profile: work.uuidString)
        let restored = BrowserProfiles(original: fixture.launch().profile, support: fixture.directory)
        let window = restored.connect("single")
        await window.tabManager.finishRestoration()
        window.open(url)
        XCTAssertEqual(window.profilePrompt?.target.id, work)
        XCTAssertEqual(window.profilePrompt?.target.locked, true)
        window.profilePrompt = nil
        let tab = window.tabManager.newTab(isPrivate: true)
        window.navigate(url.absoluteString, in: tab)
        XCTAssertEqual(tab.url, url)
        XCTAssertNil(window.profilePrompt)
        window.open(url, routed: true)
        XCTAssertEqual(window.tabManager.selectedTab?.url, url)
        XCTAssertEqual(window.tabManager.selectedTab?.isPrivate, false)
        XCTAssertNil(window.profilePrompt)
        let pages = [Bookmark(title: "Assigned", url: url), Bookmark(title: "Other", url: URL(string: "https://example.com/")!)]
        let count = window.tabManager.tabs.count
        window.tabManager.openTabs(pages, isPrivate: false)
        XCTAssertNil(window.profilePrompt, "Pages opened together stay together")
        XCTAssertEqual(window.tabManager.tabs[count...].map(\.url), pages.map(\.url))
        window.tabManager.openTabs([pages[0]], isPrivate: false)
        XCTAssertEqual(window.profilePrompt?.target.id, work)
        restored.setWebsite("example.org", profile: nil)
        XCTAssertNil(restored.preferred(for: url.host, in: "single").id)
        await restored.remove(work)
    }

    func testFocusLeavesFormAndRedirectInOriginAndHandsOffOnlyTheNewAddress() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let local = try LocalPageFixture { path in
            let html = path == "/" ? """
                <form method="post" action="/submit"><input name="draft" value="unsent"></form>
                <script>document.cookie='source=one; path=/'</script>
                """ : "<title>Received</title>"
            return ("text/html", Data(html.utf8))
        }
        let profiles = BrowserProfiles(original: fixture.launch().profile, support: fixture.directory)
        let work = profiles.create(name: "Work")
        let source = profiles.connect("single")
        await source.tabManager.finishRestoration()
        await source.privacy.prepareContentRules()
        let tab = try XCTUnwrap(source.tabManager.selectedTab)
        let page = try local.url()
        await completedNavigation(of: tab) { tab.load(page); _ = tab.displayWebView() }
        let view = try XCTUnwrap(tab.loadedWebView)
        profiles.setFocus(work.uuidString)
        let link = try local.url("/next")
        source.navigate(link.absoluteString, in: tab)
        let offer = try XCTUnwrap(source.profilePrompt)
        XCTAssertEqual(offer.target.id, work)
        let draft = try await view.evaluateJavaScript("document.forms[0].draft.value") as? String
        XCTAssertEqual(draft, "unsent")
        XCTAssertEqual(local.count("/next"), 0)
        source.profilePrompt = nil
        try await completedNavigation(of: tab, action: {}, during: {
            _ = try await view.evaluateJavaScript("document.forms[0].submit()")
        })
        XCTAssertEqual(local.submissions("/submit"), ["POST draft=unsent"])
        try await completedNavigation(of: tab, action: {}, during: {
            _ = try await view.evaluateJavaScript("location.replace('/redirect')")
        })
        XCTAssertEqual(tab.url, try local.url("/redirect"))
        XCTAssertNil(source.profilePrompt)
        source.navigate(link.absoluteString, in: tab)
        let confirmed = try XCTUnwrap(source.profilePrompt)
        let accepted = await profiles.select(confirmed.target.id, in: "single", suggested: true)
        let target = try XCTUnwrap(accepted)
        await target.tabManager.finishRestoration()
        await target.privacy.prepareContentRules()
        let next = try XCTUnwrap(target.tabManager.selectedTab)
        await completedNavigation(of: next) { target.open(confirmed.url, routed: true); _ = next.displayWebView() }
        XCTAssertEqual(local.submissions("/next"), ["GET "])
        XCTAssertFalse(local.sentCookieOrReferrer("/next"))
        await profiles.remove(work)
    }

    func testOnlyOriginalProfileHandlesUnscopedSystemActivity() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let incoming = fixture.directory.appending(path: "Incoming")
        try FileManager.default.createDirectory(at: incoming, withIntermediateDirectories: true)
        let system = SystemLibrary(incoming: { incoming }, reload: {}, searchIndex: { nil })
        let browser = fixture.launch(systemLibrary: system)
        await browser.tabManager.finishRestoration()
        let profiles = BrowserProfiles(original: browser.profile, support: fixture.directory)
        let id = profiles.create()
        let other = try XCTUnwrap(profiles.assign(id, to: "second"))
        await other.tabManager.finishRestoration()
        let receiptLink = BrowserEntry.link("open/" + UUID().uuidString)
        let recipient = try XCTUnwrap(profiles.destination(for: receiptLink, in: "second"))
        XCTAssertNil(recipient.id)
        XCTAssertEqual(profiles.destination(for: BrowserEntry.link("search"), in: "second")?.id, id)
        XCTAssertNil(profiles.destination(for: BrowserEntry.link("open/not-a-receipt"), in: "second"))
        let imported = URL(string: "https://shared.example/")!
        let receipt = BrowserEntry.Receipt(action: .bookmark, page: imported)
        let file = incoming.appending(path: "shared.bookmark")
        try JSONEncoder().encode(receipt).write(to: file)
        browser.activate()
        await browser.profile.importing?.value
        XCTAssertTrue(browser.library.isBookmarked(imported))
        XCTAssertFalse(other.library.isBookmarked(imported))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        other.library.toggleBookmark("Other only", URL(string: "https://other.example/")!)
        await other.profile.indexing?.value
        let widget = try BrowserEntry.widgetPages(in: incoming)
        XCTAssertEqual(widget["bookmark"]?.map(\.id), browser.profile.bookmarks.map(\.id))
        let url = URL(string: "https://saved.example/")!
        let page = Bookmark(title: "Same identifier", url: url)
        let link = BrowserEntry.link("bookmark/" + page.id.uuidString)
        for window in [browser, other] {
            window.library.keepBookmark(page)
            window.open(link)
        }
        XCTAssertEqual(browser.tabManager.selectedTab?.url, url)
        XCTAssertNil(other.tabManager.selectedTab?.url, "Spotlight and widget identifiers belong to the original profile")
        await profiles.remove(id)
    }

    /// The profile a link reaches is one that opens it: saved items and reports belong to the original.
    func testEveryEntryLinkReachesAProfileThatOpensIt() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let home = await fixture.browser()
        let profiles = BrowserProfiles(original: home.profile, support: fixture.directory)
        let work = profiles.create()
        let other = try XCTUnwrap(profiles.assign(work, to: "second"))
        await other.tabManager.finishRestoration()
        let id = UUID().uuidString
        for path in ["new", "search", "private", "downloads"] {
            let target = try XCTUnwrap(profiles.destination(for: BrowserEntry.link(path), in: "second"), path)
            XCTAssertEqual(target.id, work, path)
        }
        for path in ["favorites", "bookmarks", "reading-list", "favorite/\(id)", "bookmark/\(id)", "reading/\(id)",
                     "open/\(id)", "report", "report/\(id)", "report/details/\(id)"] {
            let target = try XCTUnwrap(profiles.destination(for: BrowserEntry.link(path), in: "second"), path)
            XCTAssertNil(target.id, path)
        }
        other.open(BrowserEntry.link("favorites"))
        XCTAssertNil(other.libraryDestination)
        other.open(BrowserEntry.link("downloads"))
        XCTAssertEqual(other.libraryDestination, .downloads)
        await profiles.remove(work)
    }

    func testOnlyAnExplicitProfileSwitchTaps() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        var allow = true
        let home = await fixture.browser(authenticateOwner: { _ in allow })
        let profiles = BrowserProfiles(original: home.profile, support: fixture.directory)
        let work = profiles.create(name: "Work")
        let page = Bookmark(title: "Saved", url: URL(string: "https://saved.example/")!)
        home.library.keepBookmark(page, imported: true)
        // A window keeps one store per profile, so record both before any switch.
        let other = try XCTUnwrap(profiles.assign(work, to: "single"))
        await other.tabManager.finishRestoration()
        XCTAssertTrue(profiles.assign(nil, to: "single") === home)
        var taps = 0
        home.haptics.output = { _ in taps += 1 }
        other.haptics.output = { _ in taps += 1 }
        let scene = BrowserScene(profiles: profiles, sessionID: "single")

        let downloads = BrowserEntry.link("downloads")
        await scene.receive(downloads, target: profiles.identity(work))?.value
        XCTAssertTrue(scene.browser === other)
        XCTAssertEqual(other.pendingEntry?.url, downloads)
        let saved = BrowserEntry.link("bookmark/" + page.id.uuidString)
        await scene.receive(saved)?.value
        XCTAssertTrue(scene.browser === home)
        XCTAssertEqual(home.pendingEntry?.url, saved)
        XCTAssertEqual(taps, 0, "A notification or saved item opened the other profile, not a tap")

        var locked = profiles.identity(nil)
        locked.locked = true
        let enabled = await profiles.save(locked, replacing: profiles.identity(nil), in: "single")
        XCTAssertTrue(enabled)
        await scene.select(work)
        XCTAssertTrue(scene.browser === other)
        XCTAssertEqual(taps, 1, "An explicit switch confirms once")
        allow = false
        other.pendingEntry = nil
        await scene.receive(saved)?.value
        XCTAssertTrue(scene.browser === other)
        XCTAssertNil(other.pendingEntry)
        await scene.select(nil)
        XCTAssertTrue(scene.browser === other)
        XCTAssertEqual(taps, 1, "Rejected authentication changes nothing")

        allow = true
        fixture.defaults.set(BrowserHaptics.Strength.off.rawValue, forKey: BrowserHaptics.Strength.key)
        await scene.select(nil)
        XCTAssertTrue(scene.browser === home)
        XCTAssertEqual(taps, 1, "Haptic Strength Off silences the switch")
        await profiles.remove(work)
    }

    func testDownloadInventoriesAndAppearanceStayWithTheirProfile() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let first = await fixture.browser()
        let profiles = BrowserProfiles(original: first.profile, support: fixture.directory)
        let a = profiles.create()
        let b = profiles.create()
        let one = try XCTUnwrap(profiles.assign(a, to: "one"))
        let two = try XCTUnwrap(profiles.assign(b, to: "two"))
        one.profile.defaults.set("Dark", forKey: SettingsView.appearanceKey)
        let directory = fixture.directory.appending(path: "Profiles/\(a.uuidString)/Downloads")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appending(path: "kept.txt")
        try Data("kept".utf8).write(to: file)
        await two.profile.downloads.delete(file)
        await one.profile.downloads.refresh()
        XCTAssertTrue(two.profile.downloads.files.isEmpty)
        XCTAssertEqual(one.profile.downloads.files.map(\.lastPathComponent), ["kept.txt"])
        await profiles.remove(b)
        let relaunched = BrowserProfiles(original: first.profile, support: fixture.directory)
        let window = relaunched.connect("one")
        await window.profile.downloads.refresh()
        XCTAssertEqual(window.profile.downloads.files.map(\.lastPathComponent), ["kept.txt"])
        XCTAssertEqual(window.profile.defaults.string(forKey: SettingsView.appearanceKey), "Dark")
        XCTAssertNil(fixture.defaults.string(forKey: SettingsView.appearanceKey))
        await relaunched.remove(a)
    }

    func testHighlightSheetKeepsItsLayoutAcrossMeasuredPageHeights() throws {
        let sheet = try XCTUnwrap(WhatsNewSheet(highlights: ReleaseNotes.highlights))
        let window = BrowserWindow(size: CGSize(width: 580, height: 800), folds: false, usesBottomSheet: true)
        // Hidden Toolbars measured 465 pt stacked and 507 pt side by side, crossing the 470 pt breakpoint.
        for height: CGFloat in [465, 507] {
            XCTAssertEqual(sheet.lessonAxis(in: CGSize(width: 560, height: height), window: window), .vertical,
                           "The sheet must stay stacked at a measured height of \(height)")
        }
    }

    func testSkySheetColorsThePresentationBelowItsContent() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.overrideUserInterfaceStyle = .dark
        let appeared = expectation(description: "Sheet appeared")
        let host = UIHostingController(rootView: Color.black.sheet(isPresented: .constant(true)) {
            // Expose the presentation surface without trying to catch a frame of the opening spring.
            Color.clear.skySheet(nil, theme: .standard)
                .frame(height: 120).clipped()
                .onAppear { appeared.fulfill() }
        })
        window.rootViewController = host
        window.isHidden = false
        defer {
            host.dismiss(animated: false)
            window.isHidden = true
            window.rootViewController = nil
        }
        await fulfillment(of: [appeared], timeout: 15)
        let sheet = try XCTUnwrap(host.presentedViewController)
        if let transition = sheet.transitionCoordinator {
            let finished = expectation(description: "Presentation finished")
            if transition.animate(alongsideTransition: nil, completion: { _ in finished.fulfill() }) {
                await fulfillment(of: [finished], timeout: 15)
            }
        }
        let container = try XCTUnwrap(sheet.presentationController?.containerView)
        let frame = sheet.view.convert(sheet.view.bounds, to: container)
        let sample = CGPoint(x: frame.midX, y: frame.maxY - 12)
        let rgb = try pixel(at: sample, in: container)
        // Default's dark canvas blends navy paper into mist. System gray has nearly equal channels.
        XCTAssertGreaterThan(rgb.blue - rgb.red, 25, "Expected navy below the sheet content, got RGB \(rgb)")
    }

    func testSkySheetShowsRowsBelowTheSafeArea() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let appeared = expectation(description: "List appeared")
        let host = UIHostingController(rootView: ScrollView { Color.red.frame(height: 4000).onAppear { appeared.fulfill() } }
            .skySheet(nil, theme: .standard))
        // The home indicator's inset on a folded Duo. A section header can land inside it.
        host.additionalSafeAreaInsets.bottom = 34
        window.rootViewController = host
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        await fulfillment(of: [appeared], timeout: 15)
        let rgb = try pixel(at: CGPoint(x: window.bounds.midX, y: window.bounds.maxY - 26), in: window)
        XCTAssertGreaterThan(rgb.red - rgb.blue, 150, "Expected the red row above the bottom fade, got RGB \(rgb)")
    }

    func testTheRestingAddressStaysInSightInTheStatusBand() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        // Too long for the pill beside a Duo's clock.
        tab.url = try XCTUnwrap(URL(string: "https://getbootstrap.example.com/docs"))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.overrideUserInterfaceStyle = .light
        let host = UIHostingController(rootView:
            AddressField(tab: tab, isEditing: .constant(false), typed: .constant(""), refill: .constant(nil), choice: SuggestionChoice(),
                         handoffInset: .constant(nil), safeBottom: 0, restingWidth: 244, profileSettings: {}, pageTools: {}) {}
                .frame(width: 244, height: 46)
                .frame(maxHeight: .infinity, alignment: .top)
                .ignoresSafeArea()
                .environment(browser))
        host.additionalSafeAreaInsets.top = 82
        window.rootViewController = host
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        window.layoutIfNeeded()
        // Only the host's letters stand between the page menu's place and the lock.
        let text = CGRect(x: window.bounds.midX - 122 + 50, y: 8, width: 100, height: 30)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(bounds: text, format: format).image { _ in
            XCTAssertTrue(window.drawHierarchy(in: window.bounds, afterScreenUpdates: true))
        }
        let picture = XCTAttachment(image: image)
        picture.lifetime = .keepAlways
        add(picture)
        var greys = [UInt8](repeating: 0, count: 3000)
        let context = try XCTUnwrap(CGContext(data: &greys, width: 100, height: 30, bitsPerComponent: 8, bytesPerRow: 100,
                                              space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
        context.draw(try XCTUnwrap(image.cgImage), in: CGRect(x: 0, y: 0, width: 100, height: 30))
        let contrast = Int(try XCTUnwrap(greys.max())) - Int(try XCTUnwrap(greys.min()))
        XCTAssertGreaterThan(contrast, 100, "The pill shows no address")
    }

    /// A window's shape decides where the controls stand, and never what is stored. An iPad has one Browser Layout,
    /// so a pane as narrow as a Duo's cover still has it.
    func testResizingAWindowKeepsItsBrowserLayoutAndWritesNoPreference() async throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "Resizes windows an iPhone's screen cannot hold")
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        // Xenon's address is stored at the edge Classic Browser does not use, in both window sizes.
        let choices: [String: String] = [
            BrowserStyle.openKey: "Classic Browser", ToolbarOptions.hideStatusBarKey: "NO", "xenon.walkthrough.seen": "YES",
            AddressPosition.foldedKey: AddressPosition.choices[0], AddressPosition.openKey: AddressPosition.choices[1]
        ]
        choices.forEach { fixture.defaults.set($1, forKey: $0) }
        let browser = await fixture.browser()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let narrow = CGSize(width: 466, height: 678), wide = CGSize(width: 951, height: 669)
        func stored() -> NSDictionary {
            NSDictionary(dictionary: fixture.defaults.dictionaryRepresentation().filter { $0.key.hasPrefix("xenon.") })
        }
        func addressAtTop(in window: UIWindow) -> Bool? {
            addressY(in: window).map { $0 < window.bounds.midY }
        }
        func check(_ expected: [(CGSize, atTop: Bool)], _ name: String) async throws {
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(origin: .zero, size: expected[0].0)
            window.rootViewController = UIHostingController(rootView:
                BrowserRootView(windowScene: scene).environment(browser).environmentObject(BrowserScene())
                    .defaultAppStorage(fixture.defaults))
            let restoreKey = makingKey(window)
            defer { restoreKey() }
            let before = stored()
            for (size, atTop) in expected {
                window.frame.size = size
                window.layoutIfNeeded()
                let placement = "\(name) at \(size) has its address at the \(atTop ? "top" : "bottom")"
                try await rendered(placement, timeout: 10) { addressAtTop(in: window) == atTop }
            }
            XCTAssertEqual(stored(), before, "Resizing \(name) stored a preference")
        }
        try await check([(wide, true), (narrow, false), (CGSize(width: 669, height: 951), true), (wide, true)], "Classic Browser")
        fixture.defaults.set("Xenon", forKey: BrowserStyle.openKey)
        // Xenon's places come back as they were stored, in a window opened afterwards.
        try await check([(wide, false), (narrow, true), (wide, false)], "Xenon")
    }

    /// An unfolding iPhone Duo gives the window a new size. The controls are to be in their places on it, while a
    /// choice someone makes still moves them.
    func testControlsSlideForAChoiceButNotForANewWindowSize() async throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "Resizes windows an iPhone's screen cannot hold")
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let top = "Top", bottom = "Bottom"
        fixture.defaults.set("YES", forKey: "xenon.walkthrough.seen")
        fixture.defaults.set(top, forKey: AddressPosition.foldedKey)
        fixture.defaults.set(top, forKey: AddressPosition.openKey)
        let browser = await fixture.browser()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 951, height: 669)
        window.rootViewController = UIHostingController(rootView:
            BrowserRootView(windowScene: scene).environment(browser).environmentObject(BrowserScene())
                .defaultAppStorage(fixture.defaults)
                .environment(\._accessibilityReduceMotion, false))
        let restoreKey = makingKey(window)
        defer { restoreKey() }
        /// Every height the address is drawn at on its way to rest.
        func heights(after change: () -> Void) async throws -> [CGFloat] {
            change()
            var seen: [CGFloat] = [], still = 0
            while still < 20 {
                await ScreenRefreshes.wait(1)
                let y = try XCTUnwrap(addressY(in: window)).rounded()
                still = y == seen.last ? still + 1 : 0
                if still == 0 { seen.append(y) }
            }
            return seen
        }
        // Make the first choice as soon as the address is drawn. A retry would hide startup suppression.
        try await rendered("Address at the top") {
            guard let y = self.addressY(in: window) else { return false }
            return y > 0 && y < window.bounds.midY
        }
        let start = try XCTUnwrap(addressY(in: window)).rounded()
        let moved = try await heights { fixture.defaults.set(bottom, forKey: AddressPosition.openKey) }
        let end = try XCTUnwrap(moved.last)
        XCTAssertGreaterThan(end, window.bounds.midY)
        XCTAssertTrue(moved.contains { $0 > start && $0 < end }, "First choice jumped from \(start) to \(moved)")
        // It may be placed again as the window's edges are read, but never drawn on the way.
        let resized = try await heights { window.frame.size = CGSize(width: 466, height: 678) }
        XCTAssertLessThanOrEqual(resized.count, 3, "The address slid through \(resized)")
    }

    /// The middle of the address as drawn, partway through any animation.
    private func addressY(in window: UIWindow) -> CGFloat? {
        func field(in view: UIView) -> UIView? {
            view is UITextView ? view : view.subviews.lazy.compactMap(field).first
        }
        guard let layer = field(in: window)?.layer else { return nil }
        let drawn = layer.presentation() ?? layer
        return drawn.convert(drawn.bounds, to: window.layer.presentation() ?? window.layer).midY
    }

    private func pixel(at point: CGPoint, in view: UIView) throws -> (red: Int, green: Int, blue: Int) {
        try pixels { context in
            UIGraphicsPushContext(context)
            defer { UIGraphicsPopContext() }
            context.translateBy(x: -point.x, y: -point.y)
            XCTAssertTrue(view.drawHierarchy(in: view.bounds, afterScreenUpdates: true))
        }[0]
    }

    func testReconnectedWindowKeepsItsStartPageDeadlineUnlessALinkArrived() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        fixture.defaults.set(5, forKey: BrowserRootView.startPageAfterKey)
        let first = await fixture.browser()
        let url = URL(string: "https://existing.example/")!
        first.open(url)
        first.noteBackgrounding()
        let returned = fixture.launch(sharing: first)
        returned.returnToForeground(at: .distantFuture)
        XCTAssertNil(returned.tabManager.selectedTab?.url)
        XCTAssertEqual(returned.tabManager.tabs.count, 2)
        returned.noteBackgrounding()
        let link = URL(string: "https://incoming.example/")!
        returned.open(link)
        returned.returnToForeground(at: .distantFuture)
        XCTAssertEqual(returned.tabManager.selectedTab?.url, link)
        XCTAssertEqual(returned.tabManager.tabOpenEvents, 0)
        await returned.tabManager.noteLeaving().value
    }

    func testReplacementSceneKeepsTheResumedAndParkedProfilesAfterLateDiscard() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let first = fixture.launch(sceneID: "old", supportsMultipleScenes: false)
        await first.tabManager.finishRestoration()
        let profiles = BrowserProfiles(original: first.profile, support: fixture.directory)
        let work = profiles.create()
        let other = try XCTUnwrap(profiles.assign(work, to: "old"))
        await other.tabManager.finishRestoration()
        let replacement = profiles.connect("new")
        await replacement.tabManager.finishRestoration()
        let resumed = try XCTUnwrap(profiles.assign(nil, to: "new"))
        XCTAssertTrue(resumed === first)
        profiles.discard("old")
        XCTAssertTrue(profiles.connect("new") === resumed, "A late discard must not retire the active profile")
        XCTAssertTrue(profiles.assign(work, to: "new") === replacement, "The other live workspace must survive too")
        await profiles.remove(work)
    }

    func testFallbackSessionKeepsAnIncomingAddressDuringRestore() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let first = fixture.launch(sceneID: "old", supportsMultipleScenes: false)
        let address = URL(string: "https://incoming.example/")!
        first.open(address)
        let next = fixture.launch(sceneID: "new", sharing: first)
        first.profile.discard(sceneID: "old")
        await next.tabManager.finishRestoration()
        await first.tabManager.finishRestoration()
        await next.tabManager.noteLeaving().value
        let reopened = await fixture.browser()
        XCTAssertEqual(reopened.tabManager.tabs.map(\.url), [address])
    }

    func testChangingDesktopModeInAnotherWindowPreservesAnUnfinishedVisit() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let requested = expectation(description: "The document is waiting for its image")
        let release = DispatchGroup()
        release.enter()
        let local = try LocalPageFixture { path in
            if path == "/image", release.wait(timeout: .now()) == .timedOut {
                requested.fulfill()
                if release.wait(timeout: .now() + 15) != .success { XCTFail("Image never released") }
                return ("image/png", LocalPageFixture.pixel)
            }
            return ("text/html", Data("<title>Visit</title><img src='/image'>".utf8))
        }
        let first = await fixture.browser()
        let second = fixture.launch(sceneID: "other", sharing: first)
        await second.tabManager.finishRestoration()
        await second.privacy.prepareContentRules()
        let page = try local.url("/page")
        let tab = try XCTUnwrap(second.tabManager.selectedTab)
        tab.load(page)
        _ = tab.displayWebView()
        await fulfillment(of: [requested], timeout: 15)
        await completedNavigation(of: tab) {
            first.privacy.updateSite(for: page) { $0.desktop = true }
            release.leave()
        }
        await second.tabManager.noteLeaving().value
        XCTAssertEqual(first.profile.history.map(\.url), [page])
        XCTAssertEqual(first.profile.history.first?.visitCount, 1)
    }

    func testReconnectingASettledWindowKeepsItsPrivatePaneInMemoryOnly() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let first = await fixture.browser()
        let main = try XCTUnwrap(first.tabManager.selectedTab)
        let secret = first.tabManager.newTab(isPrivate: true, select: false, url: URL(string: "about:blank#private"))
        first.tabManager.openInSplitView(secret)
        await first.privacy.setPrivateLock(true)
        first.noteBackgrounding()
        await first.tabManager.noteLeaving().value
        let next = fixture.launch(sharing: first)
        await next.tabManager.finishRestoration()
        XCTAssertTrue(next.tabManager.selectedTab === main)
        XCTAssertTrue(next.tabManager.splitTab === secret)
        XCTAssertTrue(next.privacy.isLocked(secret))
        let cold = await fixture.browser()
        XCTAssertEqual(cold.tabManager.tabs.map(\.url), [nil])
        XCTAssertNil(cold.tabManager.splitTab)
    }

    func testMutingBookmarkSavesStillSavesAndOffersRemovalUndo() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        fixture.defaults.set(false, forKey: "xenon.notifications.bookmarkSaved")
        let browser = await fixture.browser()
        let page = try XCTUnwrap(URL(string: "https://journal.test/entry"))
        browser.library.toggleBookmark("Entry", page)
        XCTAssertEqual(browser.profile.bookmarks.map(\.url), [page])
        XCTAssertNil(browser.library.notice, "A muted bookmark save must not publish a banner")
        browser.library.toggleBookmark("Entry", page)
        let removal = try XCTUnwrap(browser.library.notice)
        XCTAssertTrue(browser.profile.bookmarks.isEmpty)
        removal.perform(browser.library)
        XCTAssertEqual(browser.profile.bookmarks.map(\.url), [page])
    }

    func testUndoKeepsTheNewerBookmarkForTheSameDestination() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let first = await fixture.browser()
        let second = fixture.launch(sceneID: "second", sharing: first)
        await second.tabManager.finishRestoration()
        let page = URL(string: "https://saved.example/page#part")!
        first.library.toggleBookmark("Original", page)
        first.library.toggleBookmark("Original", page)
        let pending = try XCTUnwrap(first.library.notice)
        second.library.toggleBookmark("Newer", page)
        let newer = try XCTUnwrap(second.profile.bookmarks.first)
        pending.perform(first.library)
        await first.tabManager.noteLeaving().value
        let reopened = await fixture.browser()
        XCTAssertEqual(reopened.profile.bookmarks, [newer])
    }

    func testReconnectWhileWebKitIsLoadingRecordsTheVisitOnce() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let local = try LocalPageFixture { _ in ("text/html", Data("<title>Visit</title>".utf8)) }
        let url = try local.url("/visit")
        let first = await fixture.browser()
        await first.privacy.prepareContentRules()
        let tab = try XCTUnwrap(first.tabManager.selectedTab)
        var connected: BrowserStore?
        await completedNavigation(of: tab) {
            tab.load(url)
            _ = tab.displayWebView()
            connected = fixture.launch(sharing: first)
        }
        let replacement = try XCTUnwrap(connected)
        await replacement.tabManager.finishRestoration()
        await replacement.tabManager.noteLeaving().value
        let reopened = await fixture.browser()
        XCTAssertEqual(reopened.profile.history.map(\.url), [url])
        XCTAssertEqual(reopened.profile.history.first?.visitCount, 1)
        XCTAssertEqual(reopened.tabManager.selectedTab?.url, url)
    }

    func testReconnectDuringRestoreKeepsTheIncomingLinkExactlyOnce() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let saved = URL(string: "https://saved.example/")!
        let link = URL(string: "https://incoming.example/")!
        try fixture.write([BrowserFixture.Tab(title: "Saved", url: saved, group: nil, selected: true)],
                          key: "browser.session.v1")
        let first = fixture.launch()
        first.open(link)
        // No suspension between connection, system delivery and reconnection.
        let next = fixture.launch(sharing: first)
        await next.tabManager.finishRestoration()
        await first.tabManager.finishRestoration()
        XCTAssertEqual(next.tabManager.tabs.map(\.url), [saved, link])
        XCTAssertEqual(next.tabManager.selectedTab?.url, link)
        await next.tabManager.noteLeaving().value
        let reopened = await fixture.browser()
        XCTAssertEqual(reopened.tabManager.tabs.map(\.url), [saved, link])
        XCTAssertEqual(reopened.tabManager.selectedTab?.url, link)
    }

    func testClosingTheOnlyWindowBringsItsTabsBackInTheNextOne() async throws {
        for multiple in [false, true] {
            let fixture = try BrowserFixture()
            defer { fixture.remove() }
            let first = fixture.launch(sceneID: "system-id", supportsMultipleScenes: multiple)
            await first.tabManager.finishRestoration()
            let front = URL(string: "https://front.example/")!
            let grouped = URL(string: "https://grouped.example/")!
            let closed = URL(string: "https://closed.example/")!
            first.profile.unrecordedSites = ["secret.example"]
            first.open(front)
            let tab = first.tabManager.newTab(select: false, url: grouped)
            first.tabManager.newGroup(named: "Work")
            let group = try XCTUnwrap(first.tabManager.groups.first)
            tab.group = group.id
            first.tabManager.newTab(select: false, url: URL(string: "https://www.secret.example/"))
            first.tabManager.newTab(isPrivate: true, select: false, url: URL(string: "https://private.example/"))
            first.tabManager.close(first.tabManager.newTab(select: false, url: closed))
            first.tabManager.selectedTabID = first.tabManager.tabs.first { $0.url == front }?.id
            await first.tabManager.noteLeaving().value

            // iOS can report one closed window twice.
            first.profile.discard(sceneID: "system-id")
            first.profile.discard(sceneID: "system-id")
            await first.profile.closedWindowMove?.value
            await first.profile.snapshots.finish()
            let reopened = fixture.launch(sceneID: "replacement", supportsMultipleScenes: multiple)
            await reopened.tabManager.finishRestoration()

            let tabs = reopened.tabManager.tabs.filter { $0.url != nil }
            XCTAssertEqual(Set(tabs.map(\.url)), [front, grouped], "Multiple windows: \(multiple)")
            XCTAssertEqual(reopened.tabManager.selectedTab?.url, front)
            XCTAssertEqual(reopened.tabManager.groups, [group])
            XCTAssertEqual(tabs.first { $0.url == grouped }?.group, group.id)
            XCTAssertEqual(reopened.tabManager.recentlyClosed.map(\.url), [closed])
        }
    }

    func testClosingAWindowDuringItsRestoreKeepsSavedAndNewTabs() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let saved = URL(string: "https://saved.example/")!
        let link = URL(string: "https://link.example/")!
        try fixture.write([BrowserFixture.Tab(title: "Saved", url: saved, group: nil, selected: true)], key: BrowserStore.Keys.session)
        let first = fixture.launch(sceneID: "first")
        first.open(link)
        first.profile.discard(sceneID: "first")
        let next = fixture.launch(sceneID: "next", sharing: first)
        await next.tabManager.finishRestoration()
        XCTAssertEqual(next.tabManager.tabs.map(\.url), [saved, link])
        XCTAssertEqual(next.tabManager.selectedTab?.url, link)
    }

    /// iOS can report a window that closed while Xenon was not running, so its lists are only in storage.
    func testClosingAnUnloadedWindowLeavesTheOthersUsableWhileStorageIsHeld() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let page = URL(string: "https://closed.example/")!
        fixture.defaults.set("gone", forKey: BrowserStore.Keys.originalScene)
        fixture.defaults.set(["gone", "live"], forKey: BrowserStore.Keys.scenes)
        try fixture.write([BrowserFixture.Tab(title: "Closed", url: page, group: nil, selected: true)], key: BrowserStore.Keys.session)
        let live = fixture.launch(sceneID: "live")
        await live.tabManager.finishRestoration()
        let started = expectation(description: "The closed window is being read")
        let release = DispatchSemaphore(value: 0)
        fixture.defaults.beforeSessionRead = {
            started.fulfill()
            if release.wait(timeout: .now() + 15) != .success { XCTFail("The read was never released") }
        }
        live.profile.discard(sceneID: "gone")
        await fulfillment(of: [started], timeout: 15)
        fixture.defaults.beforeSessionRead = nil

        let opened = live.tabManager.newTab(url: URL(string: "https://opened.example/"))
        XCTAssertTrue(live.tabManager.selectedTab === opened)
        XCTAssertTrue(live.tabManager.recentlyClosed.isEmpty)
        release.signal()
        await live.profile.closedWindowMove?.value
        XCTAssertEqual(live.tabManager.recentlyClosed.map(\.url), [page])
        XCTAssertTrue(fixture.defaults.launchReadsOnMain.isDisjoint(with: [BrowserStore.Keys.groups, BrowserStore.Keys.recentlyClosed]))
    }

    func testChangesMadeWhileAClosedWindowMovesReachItsPages() async throws {
        let page = URL(string: "https://closed.example/")!
        for clears in [true, false] {
            let fixture = try BrowserFixture()
            defer { fixture.remove() }
            fixture.defaults.set("gone", forKey: BrowserStore.Keys.originalScene)
            fixture.defaults.set(["gone", "live"], forKey: BrowserStore.Keys.scenes)
            try fixture.write([BrowserFixture.Tab(title: "Closed", url: page, group: nil, selected: true)], key: BrowserStore.Keys.session)
            let live = fixture.launch(sceneID: "live")
            await live.tabManager.finishRestoration()
            let started = expectation(description: "The closed window is being read")
            let release = DispatchSemaphore(value: 0)
            fixture.defaults.beforeSessionRead = {
                started.fulfill()
                if release.wait(timeout: .now() + 15) != .success { XCTFail("The read was never released") }
            }
            live.profile.discard(sceneID: "gone")
            await fulfillment(of: [started], timeout: 15)
            fixture.defaults.beforeSessionRead = nil
            var removal: Task<Void, Never>?
            if clears {
                live.tabManager.clearClosed()
            } else {
                live.privacy.addUnrecordedSite("closed.example")
                removal = Task { await live.privacy.removeUnrecordedSite("closed.example") }
                for _ in 0..<100 { await Task.yield() }
                XCTAssertEqual(live.profile.unrecordedSites, ["closed.example"], "The rule outlasts the pages it has to reach")
            }
            release.signal()
            await removal?.value
            await live.profile.closedWindowMove?.value
            XCTAssertTrue(live.tabManager.recentlyClosed.isEmpty, "Cleared the list: \(clears)")
        }
    }

    func testPagesOfAClosedWindowSortByDateIntoAListStillRestoring() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let now = Date.now
        let (newer, older) = (URL(string: "https://newer.example/")!, URL(string: "https://older.example/")!)
        func entry(_ url: URL, _ age: TimeInterval) -> [TabManager.ClosedTab] {
            [.init(id: UUID(), title: "Page", url: url, closedAt: now.addingTimeInterval(-age))]
        }
        fixture.defaults.set("gone", forKey: BrowserStore.Keys.originalScene)
        fixture.defaults.set(["gone", "live"], forKey: BrowserStore.Keys.scenes)
        try fixture.write(entry(older, 3600), key: BrowserStore.Keys.recentlyClosed)
        try fixture.write(entry(newer, 60), key: BrowserStore.Keys.recentlyClosed + ".live")
        let started = expectation(description: "The open window's list is being read")
        let release = DispatchSemaphore(value: 0)
        fixture.defaults.afterClosedRead = {
            started.fulfill()
            if release.wait(timeout: .now() + 15) != .success { XCTFail("The read was never released") }
        }
        let live = fixture.launch(sceneID: "live")
        await fulfillment(of: [started], timeout: 15)
        live.profile.discard(sceneID: "gone")
        await live.profile.closedWindowMove?.value
        XCTAssertEqual(live.tabManager.recentlyClosed.map(\.url), [older])
        release.signal()
        await live.tabManager.finishRestoration()
        XCTAssertEqual(live.tabManager.recentlyClosed.map(\.url), [newer, older])
    }

    func testClosingTheOnlyWindowBeforeTheAdultSiteListLoadsKeepsNoListedSite() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let safe = URL(string: "https://example.org/")!
        let tabs = [URL(string: "https://www.pornhub.com/watch")!, safe].map {
            BrowserFixture.Tab(title: "Page", url: $0, group: nil, selected: nil)
        }
        try fixture.write(tabs, key: BrowserStore.Keys.session)
        fixture.defaults.set(true, forKey: PrivacyController.excludeAdultSitesKey)
        let first = fixture.launch(sceneID: "first")
        XCTAssertNil(AdultSiteList.bundled.current)
        first.profile.discard(sceneID: "first")
        let next = fixture.launch(sceneID: "next", sharing: first)
        await next.tabManager.finishRestoration()
        XCTAssertEqual(next.tabManager.tabs.map(\.url), [safe])
        next.privacy.setExcludeAdultSites(false)
    }

    func testClosingTheOnlyWindowReopensTheProfileItShowed() async throws {
        // iOS reports a window closed while Xenon was not running at the next launch, before its profile has loaded.
        for relaunched in [false, true] { try await closeTheOnlyWindowOfAProfile(relaunched: relaunched) }
    }

    private func closeTheOnlyWindowOfAProfile(relaunched: Bool) async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let original = fixture.launch(sceneID: "old")
        await original.tabManager.finishRestoration()
        let home = URL(string: "https://home.example/")!
        original.open(home)
        let profiles = BrowserProfiles(original: original.profile, support: fixture.directory)
        let work = profiles.create()
        let window = try XCTUnwrap(profiles.assign(work, to: "old"))
        await window.tabManager.finishRestoration()
        let page = URL(string: "https://work.example/")!
        window.open(page)
        await window.tabManager.noteLeaving().value
        let closing = relaunched ? BrowserProfiles(original: original.profile, support: fixture.directory) : profiles

        closing.discard("old")

        let next = closing.connect("new")
        await next.tabManager.finishRestoration()
        XCTAssertEqual(next.profile.id, work)
        XCTAssertEqual(next.tabManager.tabs.map(\.url), [page], "Relaunched: \(relaunched)")
        let other = try XCTUnwrap(closing.assign(nil, to: "new"))
        await other.tabManager.finishRestoration()
        XCTAssertEqual(other.tabManager.tabs.map(\.url), [home], "The parked profile keeps its own tabs")
        await closing.remove(work)
    }

    func testAnotherWindowCannotSaveUnderARenamedParent() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let first = await fixture.browser()
        let second = fixture.launch(sceneID: "second", sharing: first)
        await second.tabManager.finishRestoration()
        first.library.saveFolder("Old", under: [], replacing: nil)
        let old = try XCTUnwrap(second.profile.folders.first)
        first.library.saveFolder("New", under: [], replacing: old)
        let renamed = [Bookmark.Folder("New")]
        second.library.saveFolder("Lost", under: old, replacing: nil)
        second.library.saveFolder("Child", under: renamed, replacing: nil)
        await second.tabManager.noteLeaving().value
        let reopened = await fixture.browser()
        XCTAssertEqual(reopened.profile.folders, [renamed, renamed + [Bookmark.Folder("Child")]])
    }

    func testFolderRenameRevokesBookmarkUndoWithTheOldPath() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let first = await fixture.browser()
        let second = fixture.launch(sceneID: "second", sharing: first)
        await second.tabManager.finishRestoration()
        first.library.saveFolder("Old", under: [], replacing: nil)
        var page = Bookmark(title: "Saved", url: URL(string: "https://saved.example/")!)
        page.path = try XCTUnwrap(first.profile.folders.first)
        second.library.keepBookmark(page)
        second.library.removeBookmark(page)
        try XCTUnwrap(second.library.notice).perform(second.library)
        XCTAssertEqual(first.profile.bookmarks, [page])
        second.library.removeBookmark(page)
        let undo = try XCTUnwrap(second.library.notice)
        first.library.saveFolder("New", under: [], replacing: page.path)
        XCTAssertNil(second.library.notice)
        undo.perform(second.library)
        await first.tabManager.noteLeaving().value
        let reopened = await fixture.browser()
        XCTAssertTrue(reopened.profile.bookmarks.isEmpty)
    }

    /// News holds a page, a subfolder and its page, beside a folder of the same name inside Work.
    private func newsFolders(_ fixture: BrowserFixture) throws -> (news: Bookmark.Path, folders: [Bookmark.Path], pages: [Bookmark]) {
        let news = [Bookmark.Folder("News")], work = [Bookmark.Folder("Work")]
        let local = news + [Bookmark.Folder("Local")], twin = work + news
        let folders = [work, news, twin, local]
        let pages = try [("root", []), ("news", news), ("twin", twin), ("local", local), ("work", work)].map { title, path in
            var page = Bookmark(title: title, url: try XCTUnwrap(URL(string: "https://\(title).example/")))
            page.path = path
            return page
        }
        try fixture.write(pages, key: BrowserStore.Keys.bookmarks)
        try fixture.write(folders, key: BrowserStore.Keys.folders)
        return (news, folders, pages)
    }

    func testDeletedFolderLeavesEveryWindowSpotlightTheExportAndTheSavedLibrary() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let (news, folders, pages) = try newsFolders(fixture)
        let copies = try SystemCopies(fixture)
        let first = fixture.launch(sceneID: "first", systemLibrary: copies.library())
        await first.tabManager.finishRestoration()
        let second = fixture.launch(sceneID: "second", sharing: first)
        await second.tabManager.finishRestoration()
        second.library.removeBookmark(pages[1])
        let undo = try XCTUnwrap(second.library.notice)
        let contents = await first.library.contents(of: [.folder(news)])
        XCTAssertEqual(contents?.bookmarks, 1)
        XCTAssertEqual(contents?.folders, 2)

        first.library.remove([.folder(news)])

        undo.perform(second.library)
        let kept = ["root", "twin", "work"]
        XCTAssertEqual(second.profile.bookmarks.map(\.title), kept, "Another window's Undo put a page into the deleted folder")
        XCTAssertFalse(second.library.isBookmarked(pages[3].url))
        await first.profile.indexing?.value
        XCTAssertEqual(copies.indexedTitles, kept)
        let export = BookmarkFile.read(String(decoding: await second.library.exportBookmarks().data, as: UTF8.self))
        XCTAssertEqual(Set(export.pages.map(\.title)), Set(kept))
        XCTAssertEqual(export.folders, [folders[0], folders[2]])
        await first.tabManager.noteLeaving().value
        let reopened = await fixture.browser()
        XCTAssertEqual(reopened.profile.bookmarks.map(\.title), kept)
        XCTAssertEqual(reopened.profile.folders, [folders[0], folders[2]])
    }

    func testUndoneFolderReturnsInItsOldOrderWithoutRepeatingAPageSavedSince() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let (news, folders, pages) = try newsFolders(fixture)
        let browser = await fixture.browser()
        browser.library.remove([.folder(news)])
        try XCTUnwrap(browser.library.notice).perform(browser.library)
        XCTAssertEqual(browser.profile.bookmarks, pages)
        XCTAssertEqual(browser.profile.folders, folders)

        browser.library.remove([.folder(news)])
        let undo = try XCTUnwrap(browser.library.notice)
        let other = fixture.launch(sceneID: "other", sharing: browser)
        await other.tabManager.finishRestoration()
        other.library.saveFolder("News", under: [], replacing: nil)
        other.library.toggleBookmark("Again", pages[1].url)
        undo.perform(browser.library)
        XCTAssertEqual(browser.profile.bookmarks.filter { $0.url == pages[1].url }.map(\.title), ["Again"])
        XCTAssertTrue(browser.profile.bookmarks.contains(pages[3]))
        XCTAssertEqual(browser.profile.folders.count, folders.count)
        await browser.tabManager.noteLeaving().value
        let reopened = await fixture.browser()
        XCTAssertEqual(reopened.profile.bookmarks, browser.profile.bookmarks)
        XCTAssertEqual(Set(reopened.profile.folders), Set(folders))
    }

    func testFolderDeletedDuringStartupCountsItsSavedBookmarksAndStaysGone() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let (news, _, _) = try newsFolders(fixture)
        let started = expectation(description: "Library read is waiting")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        fixture.defaults.beforeLibraryRead = {
            started.fulfill()
            if release.wait(timeout: .now() + 15) != .success { XCTFail("The saved library was never released") }
        }
        let browser = fixture.launch()
        await fulfillment(of: [started], timeout: 15)
        browser.library.saveFolder("News", under: [], replacing: nil)
        let asked = expectation(description: "Delete was chosen before the library loaded")
        let contents = Task {
            asked.fulfill()
            return await browser.library.contents(of: [.folder(news)])
        }
        await fulfillment(of: [asked], timeout: 15)
        release.signal()
        let counted = await contents.value
        XCTAssertEqual(counted?.bookmarks, 2)
        browser.library.remove([.folder(news)])
        await browser.tabManager.noteLeaving().value
        fixture.defaults.beforeLibraryRead = nil
        let reopened = await fixture.browser()
        XCTAssertEqual(reopened.profile.bookmarks.map(\.title), ["root", "twin", "work"])
        XCTAssertFalse(reopened.profile.folders.contains { $0.starts(with: news) })
    }

    func testMovedFolderTakesItsContentsAlongAndStaysMovedAfterRelaunch() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let (news, folders, pages) = try newsFolders(fixture)
        let browser = await fixture.browser()
        let library = browser.library, profile = browser.profile
        let work = folders[0], twin = folders[2], local = Bookmark.Folder("Local")

        library.move([.folder(news)], into: news + [local])
        XCTAssertEqual(profile.folders, folders, "A folder cannot go inside itself")

        // Work already has a folder called News.
        let moved = work + [Bookmark.Folder("News", occurrence: 2)]
        library.move([.folder(news)], into: work, before: [.folder(twin)])
        XCTAssertEqual(profile.folders, [work, moved, moved + [local], twin])
        XCTAssertEqual(profile.bookmarks.map(\.path), [[], moved, twin, moved + [local], work])

        library.move([.page(pages[0], depth: 0)], into: moved, before: [.page(pages[1], depth: 2)])
        XCTAssertEqual(profile.bookmarks.map(\.title), ["root", "news", "twin", "local", "work"])
        XCTAssertEqual(profile.bookmarks[0].path, moved)
        library.move([.page(pages[1], depth: 2)], into: [])
        XCTAssertEqual(profile.bookmarks.map(\.title), ["root", "twin", "local", "work", "news"])

        await browser.tabManager.noteLeaving().value
        let reopened = await fixture.browser()
        XCTAssertEqual(reopened.profile.folders, profile.folders)
        XCTAssertEqual(reopened.profile.bookmarks, profile.bookmarks)
    }

    func testPickedRowsMoveAndDeleteTogetherAndUndoPutsEachBack() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let (news, folders, pages) = try newsFolders(fixture)
        let browser = await fixture.browser()
        let library = browser.library, profile = browser.profile
        let work = folders[0], twin = folders[2], local = Bookmark.Folder("Local")
        let picked: [LibraryRows.BookmarkRow] = [.folder(news), .page(pages[4], depth: 1), .page(pages[0], depth: 0)]

        library.move(picked + [.folder(work)], into: twin)
        XCTAssertEqual(profile.bookmarks, pages, "A folder on its way into itself keeps every picked row in place")
        XCTAssertEqual(profile.folders, folders)

        library.move(picked, into: twin)
        let moved = twin + news
        XCTAssertEqual(profile.folders, [work, twin, moved, moved + [local]])
        XCTAssertEqual(profile.bookmarks.map(\.title), ["news", "twin", "local", "work", "root"])
        XCTAssertEqual(profile.bookmarks.map(\.path), [moved, twin, moved + [local], twin, twin])
        try XCTUnwrap(library.notice).perform(library)
        XCTAssertEqual(profile.bookmarks, pages)
        XCTAssertEqual(profile.folders, folders)

        library.move(picked, into: twin)
        let undo = try XCTUnwrap(library.notice)
        library.toggleBookmark("Later", try XCTUnwrap(URL(string: "https://later.example/")))
        undo.perform(library)
        XCTAssertTrue(profile.folders.contains(moved), "Undo keeps to a library nobody has changed since")

        let before = (profile.bookmarks, profile.folders)
        library.remove([.folder(moved), .page(pages[2], depth: 2)])
        XCTAssertEqual(profile.bookmarks.map(\.title), ["Later", "work", "root"])
        XCTAssertEqual(library.notice?.title, "2 folders and 3 bookmarks deleted")
        try XCTUnwrap(library.notice).perform(library)
        XCTAssertEqual(profile.bookmarks, before.0)
        XCTAssertEqual(profile.folders, before.1)
    }

    func testPickingARowInsideAPickedFolderLeavesTheRestPicked() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let (news, folders, _) = try newsFolders(fixture)
        let browser = await fixture.browser()
        let list = await browser.profile.libraryRows(.bookmarks, query: "") { _, _, _ in true }
        let rows = try XCTUnwrap(list)
        let all = rows.bookmarks()
        func title(_ row: LibraryRows.BookmarkRow) -> String {
            switch row {
            case .folder(let path): LibraryRows.name(of: path)
            case .page(let page, _): page.title
            case .nothing: "nothing"
            }
        }
        XCTAssertEqual(all.map(title), ["Work", "Work › News", "twin", "work", "News", "News › Local", "local", "news", "root"])

        var picked = BookmarkSelection()
        picked.toggle(all[6], in: rows)
        picked.toggle(all[4], in: rows)
        XCTAssertEqual(picked.rows(in: rows).map(title), ["News"], "A folder takes in what was picked inside it")
        XCTAssertEqual(all.filter(picked.contains).map(title), ["News", "News › Local", "local", "news"])
        XCTAssertEqual(picked.count(outside: Array(all[6...7])), 0, "A folder shows in a search through what it holds")
        XCTAssertEqual(picked.count(outside: [all[2]]), 1)
        picked.toggle(all[6], in: rows)
        XCTAssertEqual(all.filter(picked.contains).map(title), ["news"])
        picked.toggle(all[0], in: rows)
        picked.toggle(all[2], in: rows)
        XCTAssertEqual(picked.rows(in: rows).map(title), ["work", "news"])

        picked.toggle(all[1], in: rows)
        let renamed = folders[0] + [Bookmark.Folder("Papers")]
        picked.follow { $0 == folders[2] ? renamed : $0 }
        XCTAssertTrue(picked.contains(.folder(renamed)))
        picked.keep([], [renamed, news])
        XCTAssertEqual(picked.count, 1, "What was deleted meanwhile is no longer counted")
    }

    func testDroppedRowGoesToTheFolderItsGapBelongsTo() throws {
        typealias Row = LibraryRows.BookmarkRow
        func path(_ names: String) -> Bookmark.Path { names.split(separator: "/").map { Bookmark.Folder(String($0)) } }
        func page(_ title: String, in names: String = "") throws -> Row {
            var page = Bookmark(title: title, url: try XCTUnwrap(URL(string: "https://\(title).example/")))
            page.path = path(names)
            return .page(page, depth: page.path.count)
        }
        func name(_ row: Row?) -> String? {
            switch row {
            case .folder(let path): path.map(\.name).joined(separator: "/")
            case .page(let page, _): page.title
            default: nil
            }
        }
        // A is open and holds a1 and a2, B is closed, and C is open and empty.
        let rows: [Row] = [.folder(path("A")), try page("a1", in: "A"), try page("a2", in: "A"), .folder(path("B")),
                           .folder(path("C")), .nothing(in: path("C")), try page("x"), try page("y")]
        // The parent, the row that follows, and the row the line is drawn above. Nil stays where it is.
        let cases: [(row: Int, gap: Int, place: (String, String?, Int)?)] = [
            (7, 0, ("", "x", 6)), (7, 1, ("A", "a1", 1)), (7, 2, ("A", "a2", 2)), (7, 3, ("A", nil, 3)), (7, 4, ("", "x", 6)),
            (7, 5, ("C", nil, 6)), (7, 7, nil), (7, 8, nil), (6, 8, ("", nil, 8)), (1, 3, ("A", nil, 3)), (1, 7, ("", "y", 7)),
            (3, 0, ("", "A", 0)), (3, 1, ("A", nil, 1)), (3, 3, nil), (3, 5, ("C", nil, 6)), (3, 6, ("", nil, 6)),
            (3, 8, ("", nil, 6)), (0, 2, nil), (0, 4, ("", "C", 4)), (0, 8, ("", nil, 6)), (0, 9, nil)
        ]
        for (row, gap, expected) in cases {
            let place = LibraryRows.place([rows[row]], above: gap, in: rows, open: [path("A"), path("C")])
            let label = "\(name(rows[row]) ?? "") above row \(gap)"
            XCTAssertEqual(place?.parent, expected.map { path($0.0) }, label)
            XCTAssertEqual(name(place?.next.first), expected?.1, label)
            XCTAssertEqual(place?.line, expected?.2, label)
        }
        // Several rows at once: a folder and a bookmark each go ahead of the row of their own kind.
        let several: [(rows: [Int], gap: Int, place: (String, [String], Int)?)] = [
            ([6, 7], 1, ("A", ["a1"], 1)), ([6, 7], 8, nil), ([1, 6], 8, ("", [], 8)), ([1, 7], 2, ("A", ["a2"], 2)),
            ([3, 7], 0, ("", ["A", "x"], 0)), ([3, 7], 7, ("", [], 8)), ([0, 3], 5, ("C", [], 6)), ([0, 3], 4, nil)
        ]
        for (picked, gap, expected) in several {
            let place = LibraryRows.place(picked.map { rows[$0] }, above: gap, in: rows, open: [path("A"), path("C")])
            let label = "\(picked) above row \(gap)"
            XCTAssertEqual(place?.parent, expected.map { path($0.0) }, label)
            XCTAssertEqual(place?.next.compactMap(name), expected?.1, label)
            XCTAssertEqual(place?.line, expected?.2, label)
        }
    }

    func testFallbackReplacementTakesPendingGroupsTabsAndClosuresAwayFromTheOldStore() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let old = fixture.launch(sceneID: "original", supportsMultipleScenes: false)
        await old.tabManager.finishRestoration()
        old.tabManager.newGroup(named: "Work")
        let group = try XCTUnwrap(old.tabManager.currentGroup)
        let page = URL(string: "https://work.example/")!
        let closed = URL(string: "https://closed.example/")!
        old.tabManager.newTab(url: page)
        old.tabManager.close(old.tabManager.newTab(select: false, url: closed))
        // A different system session inherits the single-window slot before the writer runs.
        let replacement = fixture.launch(sceneID: "replacement", sharing: old)
        await replacement.tabManager.finishRestoration()
        XCTAssertEqual(replacement.tabManager.currentGroup, group)
        XCTAssertEqual(replacement.tabManager.groups.map(\.id), [group])
        XCTAssertEqual(replacement.tabManager.recentlyClosed.map(\.url), [closed])
        XCTAssertEqual(replacement.tabManager.selectedTab?.url, page)
        let latest = URL(string: "https://latest.example/")!
        replacement.tabManager.newTab(url: latest)
        old.tabManager.newTab(url: URL(string: "https://late.example/"))
        await old.tabManager.noteLeaving().value
        await replacement.tabManager.noteLeaving().value
        let reopened = await fixture.browser()
        XCTAssertEqual(reopened.tabManager.selectedTab?.url, latest)
        XCTAssertEqual(reopened.tabManager.currentGroup, group)
    }

    func testExistingTesterSeesTheTipOverTheRestoredWebsite() async throws {
        let page = try article()
        try await withBrowserWindow(buttons: "tabs,search", prepare: { fixture in
            fixture.defaults.set(false, forKey: "xenon.feedback.tipSeen")
            try fixture.write([BrowserFixture.Tab(title: "Reading fixture", url: page.url(), group: nil, selected: true)],
                              key: "browser.session.v1")
        }, configure: { $0.profile.isTestFlight = true }) { browser, window in
            let tab = try XCTUnwrap(browser.tabManager.selectedTab)
            try await rendered("restored document behind feedback tip") {
                tab.loadedWebView?.window === window && tab.snapshots.hasDrawn && !tab.isLoading
            }
            try await checkArticle(in: tab)
            try await control("Dismiss feedback tip", in: window)
        }
    }

    func testPageReportIdentifiesTheStartPage() async throws {
        // The paste journey enters from the side toolbar. Use an isolated draft here so
        // choosing This Page never edits the host app's saved feedback.
        try await withPageReport(privatePage: nil) { window in
            try await control("Start Page", in: window)
        }
    }

    private func withPageReport(privatePage: URL?, resuming: Bool = false,
                                check: (UIWindow) async throws -> Void) async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let tab: BrowserTab
        if let privatePage {
            tab = browser.tabManager.newTab(isPrivate: true)
            tab.url = privatePage
        } else {
            tab = try XCTUnwrap(browser.tabManager.selectedTab)
        }
        if resuming {
            fixture.defaults.set(Data("""
                {"draft":{"requestId":"\(UUID())","mode":"pageProblem","kind":"bug","title":"","notes":"Saved page issue",
                "includeDiagnostics":false,"pageContext":{"isPrivate":true},"siteSharing":"omit","images":[],"problems":[],"areas":[]},
                "refused":false}
                """.utf8), forKey: "xenon.feedback.privateRecovery.v1")
        }
        let endpoint = try XCTUnwrap(FeedbackEndpoint.parse(origin: "https://intake.invalid", appId: "xenon"))
        let store = XenonFeedbackStore(endpoint: endpoint, defaults: fixture.defaults, directory: fixture.directory,
                                       diagnosticStore: FeedbackDiagnosticStore(directory: fixture.directory))
        let sheet = FeedbackModalView(store: store, tab: tab, initialMode: nil) { source in
            XenonDiagnosticsSnapshot(of: source, in: browser, window: EnvironmentValues().browserWindow,
                                     folded: false, layouts: LayoutPreferences())
        }
        try await withPublishedView(sheet, of: browser, fixture) { window in
            try await activate("This Page", in: window)
            try await control("Report a Problem", in: window)
            try await check(window)
        }
    }

    func testPrivatePageCanResumeAnOlderReportWithoutAddingTheCurrentAddress() async throws {
        let page = try XCTUnwrap(URL(string: "http://127.0.0.1:8080/current"))
        try await withPageReport(privatePage: page, resuming: true) { window in
            try await control("Include Page URL", in: window)
            try await activate("Resume Saved Private Report", in: window)
            try await rendered("saved private notes without current address") {
                self.elements(in: window) { ($0 as? UITextView)?.text == "Saved page issue" }.count == 1
                    && self.accessible("Include Page URL", in: window) == nil
                    && self.accessible(page.absoluteString, in: window) == nil
            }
        }
    }

    func testPrivatePageReportOffersTheAddressAndCanOmitIt() async throws {
        let page = try XCTUnwrap(URL(string: "http://127.0.0.1:8080/current"))
        try await withPageReport(privatePage: page, resuming: false) { window in
            let toggle = try await control("Include Page URL", in: window)
            XCTAssertEqual(toggle.accessibilityValue, "1")
            try await control(page.absoluteString, in: window)
            XCTAssertTrue(toggle.accessibilityActivate())
            try await rendered("omitted private address") { self.accessible(page.absoluteString, in: window) == nil }
        }
    }

    func testPrivateLockChangeReachesEveryWindowWithoutSharingTheUnlock() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let first = await fixture.browser()
        let second = fixture.launch(sceneID: "second", sharing: first)
        await second.tabManager.finishRestoration()
        let tab = second.tabManager.newTab(isPrivate: true, url: URL(string: "about:blank#private"))
        let window = try showing(tab.displayWebView())
        let host = try XCTUnwrap(window.rootViewController)
        defer {
            host.dismiss(animated: false)
            window.isHidden = true
            window.rootViewController = nil
        }
        let store = XenonFeedbackStore(endpoint: nil, defaults: fixture.defaults, directory: fixture.directory,
                                       diagnosticStore: FeedbackDiagnosticStore(directory: fixture.directory))
        let report = FeedbackModalView(store: store, tab: tab, initialMode: .pageProblem) { _ in
            XenonDiagnosticsSnapshot(appVersion: "1", buildNumber: "1", osVersion: "iOS", deviceModel: "Fixture",
                                     viewportSummary: "wide", searchEngineName: "Kagi", privacy: PrivacySettings(),
                                     layoutSummary: "Top")
        }
        let controller = UIHostingController(rootView: report.environment(second))
        let presented = expectation(description: "Private report visible in the second window")
        host.present(controller, animated: false) { presented.fulfill() }
        await fulfillment(of: [presented], timeout: 5)
        XCTAssertTrue(host.presentedViewController === controller)
        var invalidated = false
        let changes = onNextChange(of: second.privacy.isLocked(tab)) { invalidated = true }
        defer { changes.cancel() }
        await first.privacy.setPrivateLock(true)
        XCTAssertTrue(invalidated, "The visible private page must redraw when another window enables the lock")
        XCTAssertTrue(second.privacy.isLocked(tab))
        XCTAssertFalse(first.privacy.privateIsLocked)
        try await rendered("Locked window dismissed its sheet", timeout: 5) { host.presentedViewController == nil }
        await second.tabManager.noteLeaving().value
    }

    func testDiscardingAWindowRetiresPendingSavesWithoutClosingItsNeighbor() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let first = fixture.launch(sceneID: "first")
        let second = fixture.launch(sceneID: "second", sharing: first)
        await first.tabManager.finishRestoration()
        await second.tabManager.finishRestoration()
        let retained = URL(string: "https://retained.example/")!
        first.tabManager.newTab(url: URL(string: "https://closed.example/"))
        first.profile.discard(sceneID: "first")
        // A dismissed editor or import may still hold the window after its scene has moved on.
        first.privacy.updateSite(for: retained) { $0.desktop = true }
        first.library.toggleBookmark("Late", retained)
        XCTAssertEqual(second.privacy.site(for: retained), SiteSettings())
        XCTAssertFalse(second.library.isBookmarked(retained))
        await first.tabManager.noteLeaving().value
        second.open(retained)
        await second.tabManager.noteLeaving().value
        XCTAssertNil(fixture.defaults.data(forKey: "browser.session.v1"))
        let restored = fixture.launch(sceneID: "second")
        await restored.tabManager.finishRestoration()
        XCTAssertEqual(restored.tabManager.tabs.map(\.url), [retained])
        XCTAssertEqual(restored.privacy.site(for: retained), SiteSettings())
        XCTAssertFalse(restored.library.isBookmarked(retained))
    }

    func testDiscardForConnectedSceneLeavesItsWindowLiveAndLoading() async throws {
        let application = UIApplication.shared
        let scene = try XCTUnwrap(application.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let delegate = try XCTUnwrap(application.delegate)
        let window = BrowserApplication.profile.connect(scene.session.persistentIdentifier)
        await window.tabManager.finishRestoration()
        XCTAssertTrue(BrowserApplication.profile.windows.contains(window))

        delegate.application?(application, didDiscardSceneSessions: [scene.session])

        XCTAssertTrue(BrowserApplication.profile.windows.contains(window),
                      "A late discard for a connected scene must not retire its live window")

        let local = try LocalPageFixture { _ in ("text/html", Data("<title>Kept</title>".utf8)) }
        let page = try local.url("/kept")
        let previousSelection = window.tabManager.selectedTabID
        let tab = window.tabManager.newTab(isPrivate: true, select: false)
        defer {
            window.tabManager.close(tab)
            window.tabManager.selectedTabID = previousSelection
        }
        await window.privacy.prepareContentRules()
        await completedNavigation(of: tab) {
            tab.load(page)
            _ = tab.displayWebView()
        }
        XCTAssertEqual(local.count("/kept"), 1)
        XCTAssertNil(tab.lastError)
        XCTAssertEqual(tab.url, page)
    }

    func testDiscardForUnconnectedSessionRemovesSavedStateAndKeepsConnectedSession() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let live = fixture.launch(sceneID: "connected")
        let gone = fixture.launch(sceneID: "gone", sharing: live)
        await live.tabManager.finishRestoration()
        await gone.tabManager.finishRestoration()

        gone.tabManager.newGroup(named: "Work")
        gone.open(URL(string: "https://gone.example/")!)
        gone.tabManager.close(gone.tabManager.newTab(select: false, url: URL(string: "https://closed.example/")!))
        gone.profile.unrecordedSites = ["secret.example"]
        gone.tabManager.newTab(select: false, url: URL(string: "https://secret.example/"))
        gone.tabManager.newTab(isPrivate: true, select: false, url: URL(string: "https://private.example/"))
        await gone.tabManager.noteLeaving().value
        let pictureFile = fixture.directory.appending(path: "LaunchPicture.gone.jpg")
        try LocalPageFixture.pixel.write(to: pictureFile)
        let pictureKey = "browser.launchPicture.v1.gone"
        fixture.defaults.set(Data(#"{"url":"https://gone.example/","top":120}"#.utf8), forKey: pictureKey)
        XCTAssertNotNil(fixture.defaults.data(forKey: "browser.session.v1.gone"))
        XCTAssertNotNil(fixture.defaults.data(forKey: "browser.groups.v1.gone"))
        XCTAssertNotNil(fixture.defaults.data(forKey: "browser.recentlyClosed.v1.gone"))
        XCTAssertNotNil(fixture.defaults.data(forKey: pictureKey))
        XCTAssertTrue(FileManager.default.fileExists(atPath: pictureFile.path))

        let idle = fixture.launch(sceneID: "idle", sharing: live)
        await idle.tabManager.finishRestoration()
        live.returnToForeground()

        BrowserApplication.discard(sceneIDs: ["connected", "gone"], connected: ["connected"], in: live.profile)
        await live.profile.closedWindowMove?.value
        await live.profile.snapshots.finish()

        XCTAssertTrue(live.profile.windows.contains(live))
        XCTAssertFalse(live.profile.windows.contains(gone))
        XCTAssertNil(fixture.defaults.data(forKey: "browser.session.v1.gone"))
        XCTAssertNil(fixture.defaults.data(forKey: "browser.groups.v1.gone"))
        XCTAssertNil(fixture.defaults.data(forKey: "browser.recentlyClosed.v1.gone"))
        XCTAssertNil(fixture.defaults.data(forKey: pictureKey))
        XCTAssertFalse(FileManager.default.fileExists(atPath: pictureFile.path))

        XCTAssertTrue(idle.tabManager.recentlyClosed.isEmpty, "The window used last takes the pages")
        let moved = live.tabManager.recentlyClosed
        XCTAssertEqual(moved.map(\.url), [URL(string: "https://gone.example/"), URL(string: "https://closed.example/")])
        XCTAssertEqual(try fixture.read([TabManager.ClosedTab].self, key: "browser.recentlyClosed.v1").map(\.id), moved.map(\.id))
        for entry in moved { live.tabManager.reopen(entry) }
        XCTAssertTrue(live.tabManager.recentlyClosed.isEmpty)
        XCTAssertTrue(Set(live.tabManager.tabs.map(\.url)).isSuperset(of: moved.map(\.url)))

        let local = try LocalPageFixture { _ in ("text/html", Data("<title>Live</title>".utf8)) }
        let page = try local.url("/live")
        let tab = try XCTUnwrap(live.tabManager.selectedTab)
        await live.privacy.prepareContentRules()
        await completedNavigation(of: tab) {
            tab.load(page)
            _ = tab.displayWebView()
        }
        XCTAssertEqual(local.count("/live"), 1)
        XCTAssertNil(tab.lastError)
        XCTAssertEqual(tab.url, page)
    }

    func testWindowsRestoreTheirOwnSelectionAndImportTheOldSessionOnce() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let legacy = URL(string: "https://old.example/")!
        let other = URL(string: "https://other.example/")!
        let link = URL(string: "https://incoming.example/")!
        try fixture.write([BrowserFixture.Tab(title: "Old", url: legacy, group: nil, selected: true)],
                          key: "browser.session.v1")
        let first = fixture.launch(sceneID: "first")
        let second = fixture.launch(sceneID: "second", sharing: first)
        await first.tabManager.finishRestoration()
        await second.tabManager.finishRestoration()
        XCTAssertEqual(first.tabManager.selectedTab?.url, legacy)
        XCTAssertEqual(second.tabManager.tabs.map(\.url), [nil], "A second window must start fresh")
        second.open(link)
        first.tabManager.newTab(select: false, url: other)
        second.tabManager.newTab(url: other)
        first.tabManager.newTab(isPrivate: true, select: false, url: URL(string: "https://secret.example/"))
        first.tabManager.toggleSplitView()
        second.tabManager.perform(.previousTab, in: try XCTUnwrap(second.tabManager.selectedTab))
        XCTAssertNil(second.tabManager.splitTab)
        XCTAssertEqual(first.tabManager.splitTab?.url, other)
        let saving = second.tabManager.noteLeaving()
        await first.tabManager.noteLeaving().value
        await saving.value

        // Reconnect in the opposite order. Neither connection order nor the last writer owns both sessions.
        let right = fixture.launch(sceneID: "second")
        let left = fixture.launch(sceneID: "first", sharing: right)
        await right.tabManager.finishRestoration()
        await left.tabManager.finishRestoration()
        XCTAssertEqual(right.tabManager.tabs.map(\.url), [link, other])
        XCTAssertEqual(right.tabManager.selectedTab?.url, link)
        XCTAssertEqual(left.tabManager.tabs.map(\.url), [legacy, other])
        XCTAssertEqual(left.tabManager.selectedTab?.url, legacy)
    }

    func testT3VisitOffersTheThemeOnceWithoutChangingTheIcon() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let url = URL(string: "https://t3.codes/")!
        let other = browser.tabManager.newTab(isPrivate: true, select: false)
        other.host?.recordNavigation(of: other, to: url, title: "T3 Code", countsAsVisit: true)
        tab.host?.recordNavigation(of: tab, to: url, title: "Reconstructed", countsAsVisit: false)
        for link in ["https://t3.codes.example/", "https://example.test/t3.codes", "http://t3.codes/"] {
            tab.host?.recordNavigation(of: tab, to: URL(string: link)!, title: "Other site", countsAsVisit: true)
        }
        XCTAssertNil(browser.library.notice)
        XCTAssertFalse(browser.profile.support.offers(.t3))
        XCTAssertFalse(browser.profile.support.availableIcons(in: .bundled).icons.contains { $0.id == "XeIcon" })
        let icon = UIApplication.shared.alternateIconName
        fixture.defaults.set("Gold", forKey: XenonTheme.Collection.groundKey)
        browser.library.toggleBookmark("Example", URL(string: "https://example.test/")!)
        let undo = try XCTUnwrap(browser.library.notice)
        tab.host?.recordNavigation(of: tab, to: url, title: "T3 Code", countsAsVisit: true)
        XCTAssertEqual(browser.library.notice?.id, undo.id, "The page prompt must leave the bookmark undo in place")
        XCTAssertEqual(tab.offeredTheme, .t3, "A first visit should offer the T3 Code theme")
        XCTAssertNil(other.offeredTheme)
        let restored = SupportStore(defaults: fixture.defaults)
        XCTAssertTrue(restored.offers(.t3))
        XCTAssertTrue(restored.availableIcons(in: .bundled).icons.contains { $0.id == "XeIcon" })
        XCTAssertFalse(restored.active)
        XCTAssertFalse(restored.unlockAppearance(for: url), "The unlock persists across launches")
        XCTAssertNil(fixture.defaults.string(forKey: XenonTheme.Collection.themeKey))
        XCTAssertEqual(fixture.defaults.string(forKey: XenonTheme.Collection.groundKey), "Gold")
        tab.acceptThemeOffer()
        XCTAssertNil(tab.offeredTheme)
        tab.host?.recordNavigation(of: tab, to: url, title: "T3 Code", countsAsVisit: true)
        XCTAssertNil(tab.offeredTheme, "A return visit must not prompt again")
        XCTAssertEqual(fixture.defaults.string(forKey: XenonTheme.Collection.themeKey), "T3 Code")
        XCTAssertNil(fixture.defaults.string(forKey: XenonTheme.Collection.groundKey))
        XCTAssertEqual(UIApplication.shared.alternateIconName, icon)
    }

    func testWindowsShareLiveLibraryEditsAndPreferences() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let first = fixture.launch(sceneID: "first")
        let second = fixture.launch(sceneID: "second", sharing: first)
        await first.tabManager.finishRestoration()
        await second.tabManager.finishRestoration()
        let url = URL(string: "https://shared.example/")!
        // A view that reads just the search engine should ignore
        // bookmark changes but still update on a shared preference edit.
        let refresh = OSAllocatedUnfairLock(initialState: false)
        let engine = withObservationTracking {
            first.profile.preferences.searchEngine
        } onChange: { refresh.withLock { $0 = true } }
        XCTAssertNotEqual(engine, .brave)
        first.library.toggleBookmark("Saved", url)
        XCTAssertTrue(second.library.isBookmarked(url))
        let favorite = QuickLink(title: "First", address: " https://shared.example/ ")
        let duplicate = QuickLink(title: "Second", address: url.absoluteString)
        first.library.keepShortcut(favorite)
        first.library.keepShortcut(duplicate)
        XCTAssertTrue(second.library.isFavorite(url))
        second.library.toggleFavorite("Shared", url)
        XCTAssertFalse(first.profile.shortcuts.contains { $0.id == favorite.id })
        XCTAssertTrue(first.library.isFavorite(url))
        var edited = duplicate
        edited.address += "#section"
        second.library.keepShortcut(edited)
        XCTAssertFalse(first.library.isFavorite(url))
        XCTAssertTrue(first.library.isFavorite(try XCTUnwrap(URL(string: edited.address))))
        XCTAssertFalse(refresh.withLock { $0 })
        second.profile.preferences.searchEngine = .brave
        XCTAssertTrue(refresh.withLock { $0 }, "Changing the search engine must refresh its reader in the first window")
        XCTAssertEqual(first.profile.preferences.searchEngine, .brave)
        let tab = try XCTUnwrap(second.tabManager.selectedTab)
        tab.host?.recordNavigation(of: tab, to: url, title: "Visited", countsAsVisit: true)
        XCTAssertEqual(first.profile.history.first?.url, url)
        first.library.clearHistory()
        XCTAssertTrue(second.profile.history.isEmpty)
        await first.tabManager.noteLeaving().value
        await second.tabManager.noteLeaving().value
    }
}
#endif
