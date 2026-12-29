#if !SWIFT_PACKAGE && os(iOS)
import CoreSpotlight
import Foundation
import UIKit
import XCTest
import os
@testable import Xenon
import XenonCore

final class SessionSystemCopiesTests: BrowserSessionTestCase {
    /// Apps share a link with its title or a preview beside it, and Messages shares one as text alone. iOS shows an action only when its rule accepts
    /// everything shared.
    func testShareActionsAcceptOneWebLinkOrTextThatMayHoldOne() throws {
        let link = ["public.url"], text = ["public.utf8-plain-text"], file = ["public.file-url", "public.url"]
        let shares: [(items: [[[String]]], shown: Bool)] = [
            ([[link]], true), ([[text, link]], true), ([[text], [link]], true), ([[link, ["public.jpeg"]]], true),
            ([[text]], true), ([[["public.plain-text"]]], true), ([[text], [text]], false), ([[["public.file-url"] + text]], false),
            ([[text, ["public.jpeg"]]], false), ([[file]], false), ([[link, link]], false), ([[link], [link]], false),
            ([[link], [link, link]], false),
        ]
        for name in ["OpenLink", "SaveBookmark", "SaveReading"] {
            let url = try XCTUnwrap(Bundle.main.builtInPlugInsURL).appending(path: "\(name).appex")
            let point = try XCTUnwrap(Bundle(url: url)?.infoDictionary?["NSExtension"] as? [String: Any])
            let attributes = try XCTUnwrap(point["NSExtensionAttributes"] as? [String: Any])
            let rule = NSPredicate(format: try XCTUnwrap(attributes["NSExtensionActivationRule"] as? String))
            for share in shares {
                let items = share.items.map { ["attachments": $0.map { ["registeredTypeIdentifiers": $0] }] }
                XCTAssertEqual(rule.evaluate(with: ["extensionItems": items]), share.shown, "\(name) \(share.items)")
            }
        }
        let shared = "https://www.reddit.com/r/goldenretrievers/s/MuRr2fihMU"
        for text in [shared, "look \(shared) ok", "a@example.com \(shared)"] {
            XCTAssertEqual(BrowserEntry.web(in: text)?.absoluteString, shared)
        }
        XCTAssertNil(BrowserEntry.web(in: "call a@example.com"))
    }

    func testShareActionsSaveTheSharedLinkInAReceipt() async throws {
        let page = try XCTUnwrap(URL(string: "https://share.example/page"))
        for kind in [BrowserEntry.Action.bookmark, .reading] {
            for source in SharedLink.allCases {
                let sheet = try ShareAction(kind, sharing: source.items(page))
                defer { sheet.remove() }
                sheet.loadViewIfNeeded()
                await fulfillment(of: [sheet.shared.ended], timeout: 15)
                XCTAssertNil(sheet.shared.refusal, "\(kind) \(source)")
                let receipts = try sheet.receipts().map(BrowserEntry.read)
                XCTAssertEqual(receipts.map(\.page), [page], "\(kind) \(source)")
                XCTAssertEqual(receipts.map(\.action), [kind], "\(source)")
            }
        }
    }

    func testShareActionsRefuseAnythingButOneWebLink() async throws {
        let page = try XCTUnwrap(URL(string: "https://share.example/page"))
        let mail = try XCTUnwrap(URL(string: "mailto:a@example.com"))
        let link = { NSItemProvider(object: page as NSURL) }
        let refused: [(String, BrowserEntry.Action?, [NSItemProvider])] = [
            ("nothing", .bookmark, []), ("two links", .bookmark, [link(), link()]),
            ("text with no link", .bookmark, [NSItemProvider(object: "call a@example.com" as NSString)]),
            ("an email address", .bookmark, [NSItemProvider(object: mail as NSURL)]),
            ("an extension with no action", nil, [link()]),
        ]
        for (name, kind, items) in refused {
            let sheet = try ShareAction(kind, sharing: items)
            defer { sheet.remove() }
            sheet.loadViewIfNeeded()
            await fulfillment(of: [sheet.shared.ended], timeout: 15)
            XCTAssertEqual((sheet.shared.refusal as? URLError)?.code, .badURL, name)
            XCTAssertEqual(sheet.receipts(), [], name)
        }
    }

    func testAShareWithNoLinkSaysSoBeforeItCloses() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let sheet = try ShareAction(.reading, sharing: [NSItemProvider(object: "no link here" as NSString)])
        defer { sheet.remove() }
        let window = UIWindow(windowScene: scene)
        window.rootViewController = sheet
        defer { window.isHidden = true; window.rootViewController = nil }
        window.isHidden = false
        try await rendered("Share refusal alert") { sheet.presentedViewController is UIAlertController }
        let alert = try XCTUnwrap(sheet.presentedViewController as? UIAlertController)
        XCTAssertEqual(alert.title, "Couldn’t save link")
        XCTAssertEqual(alert.message, "There’s no web link in what you shared.")
        XCTAssertEqual(alert.actions.map(\.title), ["OK"])
        XCTAssertNil(sheet.shared.refusal, "The share sheet stays until the message is read")
    }

    func testFailedHandoffAfterDismissalCancelsAndDiscardsTheReceipt() async throws {
        let page = try XCTUnwrap(URL(string: "https://share.example/page"))
        var sheet: ShareAction? = try ShareAction(.open, sharing: [])
        let released = { [weak sheet] in sheet == nil }
        let folder = try XCTUnwrap(sheet).incoming()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = try BrowserEntry.submit(page, action: .open, in: folder)
        let context = try XCTUnwrap(sheet?.shared)
        let completion = try XCTUnwrap(sheet).handoff(file, context: context)
        sheet = nil
        XCTAssertTrue(released())
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        completion(false)
        let error = try XCTUnwrap(context.refusal as? URLError)
        XCTAssertEqual(error.code, .unsupportedURL)
        try await rendered("Failed handoff removed the staged receipt") {
            !FileManager.default.fileExists(atPath: file.path)
        }
    }

    func testClosingTheShareSheetDiscardsAReceiptXenonNeverOpened() async throws {
        // With no window of its own yet, the action keeps its receipt until it can hand it to Xenon.
        let page = try XCTUnwrap(URL(string: "https://share.example/page"))
        let sheet = try ShareAction(.open, sharing: [NSItemProvider(object: page as NSURL)])
        defer { sheet.remove() }
        func receipts(_ count: Int) async throws {
            try await rendered("Share receipt count \(count)") { sheet.receipts().count == count }
        }
        sheet.loadViewIfNeeded()
        try await receipts(1)
        sheet.viewDidDisappear(false)
        try await receipts(0)
    }

    func testControlCenterButtonsOpenTheirDestinationAndNoOther() async throws {
        // With no window to receive it, an entry waits where the next one to open finds it.
        let scenes = BrowserScene.activeScenes.allObjects
        let waiting = BrowserApplication.deferredEntries
        BrowserScene.activeScenes.removeAllObjects()
        defer {
            scenes.forEach(BrowserScene.activeScenes.add)
            BrowserApplication.deferredEntries = waiting
        }
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let original = await fixture.browser()
        let profiles = BrowserProfiles(original: original.profile, support: fixture.directory)
        let scene = BrowserScene(profiles: profiles, sessionID: "single")
        let active = try XCTUnwrap(HostedScene.foreground)
        BrowserApplication.deferredEntries.removeAll()
        for destination in ["search", "private", "favorites", "open/receipt"] {
            _ = try await BrowserControlIntent(destination).perform()
        }
        XCTAssertEqual(BrowserApplication.deferredEntries.map { $0.0.absoluteString },
                       ["xenon://search", "xenon://private", "xenon://favorites"])
        XCTAssertTrue(BrowserApplication.deferredEntries.allSatisfy { $0.1 == nil })
        scene.sceneDidBecomeActive(active)
        let first = try XCTUnwrap(original.pendingEntry)
        guard first.url.absoluteString == "xenon://search" else {
            return XCTFail("First queued link was \(first.url) instead of search")
        }
        for address in ["xenon://private", "xenon://favorites"] {
            original.pendingEntry = nil
            try await rendered("Next queued Control Center link") { original.pendingEntry != nil }
            XCTAssertEqual(original.pendingEntry?.url.absoluteString, address)
        }
        XCTAssertTrue(BrowserApplication.deferredEntries.isEmpty)
    }

    func testEachEntryLinkIsOneRouteAndAnythingExtraRefusesIt() throws {
        let id = UUID()
        let routes: [(String, BrowserEntry.Route)] = [
            ("new", .new), ("private", .private), ("search", .search), ("bookmarks", .bookmarks), ("favorites", .favorites),
            ("reading-list", .readingList), ("downloads", .downloads), ("favorite/\(id)", .favorite(id)),
            ("bookmark/\(id)", .bookmark(id)), ("reading/\(id)", .reading(id)), ("open/\(id)", .open(id)),
            ("report", .report), ("report/\(id)", .reportItem(id)), ("report/details/\(id)", .reportDetails(id))
        ]
        for (path, route) in routes {
            XCTAssertEqual(BrowserEntry.Route(url: BrowserEntry.link(path)), route, path)
            let port = path.replacing(/^[^\/]+/) { "\($0.output):80" }
            for malformed in ["user@" + path, ":secret@" + path, port, path + "?a=1", path + "#a", path + "/more"] {
                XCTAssertNil(BrowserEntry.Route(url: BrowserEntry.link(malformed)), malformed)
            }
        }
        for unknown in ["", "settings", "favorite", "open/receipt", "new/\(id)", "report/details", "report/other/\(id)"] {
            XCTAssertNil(BrowserEntry.Route(url: BrowserEntry.link(unknown)), unknown)
        }
        XCTAssertNil(BrowserEntry.Route(url: URL(string: "https://downloads")!))
    }

    /// The extensions build without XenonCore, so the shared link check keeps its own copy of the web address rule.
    func testExtensionsAgreeWithTheAppOnWebAddresses() throws {
        for address in ["http://example.com", "HTTPS://Example.com", "httpd://example.com", "http2://example.com", "https:///page"] {
            let url = try XCTUnwrap(URL(string: address))
            XCTAssertEqual(BrowserEntry.web(url), url.isWebAddress, address)
        }
        XCTAssertFalse(BrowserEntry.web(URL(string: "https://user:secret@example.com")!))
    }

    /// Locking the original profile hides it at once; each exported copy stays reported until its removal succeeds.
    func testLockRetriesEachFailedWithdrawalOnActivationAndExportsNothingNew() async throws {
        for adapter in SystemCopies.Adapter.allCases {
            let fixture = try BrowserFixture()
            defer { fixture.remove() }
            let copies = try SystemCopies(fixture)
            defer { copies.fail(nil) }
            let browser = fixture.launch(systemLibrary: copies.library(), authenticateOwner: { _ in true })
            await browser.tabManager.finishRestoration()
            let profiles = BrowserProfiles(original: browser.profile, support: fixture.directory)
            browser.library.toggleBookmark("Clinic", URL(string: "https://clinic.example/")!)
            await browser.profile.indexing?.value
            XCTAssertEqual(copies.widgetTitles, ["Clinic"])
            XCTAssertEqual(copies.indexedTitles, ["Clinic"])
            copies.fail(adapter)
            var locked = profiles.identity(nil)
            locked.locked = true
            let saved = await profiles.save(locked, replacing: profiles.identity(nil), in: "single")
            XCTAssertTrue(saved)
            await browser.profile.indexing?.value
            XCTAssertEqual(browser.profile.systemCopies, .withdrawing, "\(adapter)")
            browser.library.toggleBookmark("Diary", URL(string: "https://diary.example/")!)
            await browser.profile.indexing?.value
            XCTAssertEqual(copies.widgetTitles, adapter == .widget ? ["Clinic"] : [], "\(adapter)")
            XCTAssertEqual(copies.indexedTitles, adapter == .spotlight ? ["Clinic"] : [], "\(adapter)")
            copies.fail(nil)
            browser.activate()
            await browser.profile.indexing?.value
            await browser.profile.importing?.value
            XCTAssertEqual(copies.widgetTitles, [], "\(adapter)")
            XCTAssertEqual(copies.indexedTitles, [], "\(adapter)")
            XCTAssertEqual(browser.profile.systemCopies, .withdrawn, "\(adapter)")
            XCTAssertTrue(copies.markerSaved, "Relaunch must keep the lock's cutoff for stale widget changes: \(adapter)")
        }
    }

    /// The widget's reading action trusts the list it shows. Changes made from a list the lock withdrew never apply,
    /// even after relaunch or unlock, and an unlock republishes the current library.
    func testWithdrawalSurvivesRelaunchAndDiscardsReadingChangesFromTheStaleWidget() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let copies = try SystemCopies(fixture)
        let browser = fixture.launch(systemLibrary: copies.library(), authenticateOwner: { _ in true })
        await browser.tabManager.finishRestoration()
        let profiles = BrowserProfiles(original: browser.profile, support: fixture.directory)
        browser.library.toggleReadingList("Clinic notes", URL(string: "https://clinic.example/notes")!)
        browser.library.toggleReadingList("Recipes", URL(string: "https://recipes.example/")!)
        await browser.profile.indexing?.value
        let notes = try XCTUnwrap(browser.profile.readingList.first { $0.title == "Clinic notes" })
        let recipes = try XCTUnwrap(browser.profile.readingList.first { $0.title == "Recipes" })
        var earlier = BrowserEntry.ReadingChange(id: recipes.id, read: true)
        earlier.date = .now.addingTimeInterval(-3600)
        try earlier.save(in: copies.incoming)
        copies.fail(.widget)
        var locked = profiles.identity(nil)
        locked.locked = true
        let saved = await profiles.save(locked, replacing: profiles.identity(nil), in: "single")
        XCTAssertTrue(saved)
        await browser.profile.indexing?.value
        XCTAssertEqual(copies.widgetTitles, ["Clinic notes", "Recipes"])
        var stale = BrowserEntry.ReadingChange(id: notes.id, read: true)
        stale.date = .now.addingTimeInterval(3600)
        try stale.save(in: copies.incoming)
        await browser.profile.snapshots.finish()

        copies.fail(nil)
        let relaunched = fixture.launch(systemLibrary: copies.library(), authenticateOwner: { _ in true })
        let again = BrowserProfiles(original: relaunched.profile, support: fixture.directory)
        await relaunched.tabManager.finishRestoration()
        await relaunched.profile.indexing?.value
        XCTAssertEqual(relaunched.profile.systemCopies, .withdrawn)
        XCTAssertEqual(copies.widgetTitles, [])
        relaunched.activate()
        await relaunched.profile.importing?.value
        XCTAssertNotNil(relaunched.profile.readingList.first { $0.id == recipes.id }?.readAt, "A change from before the lock applies")
        XCTAssertNil(relaunched.profile.readingList.first { $0.id == notes.id }?.readAt)
        XCTAssertTrue(try BrowserEntry.ReadingChange.pending(in: copies.incoming).isEmpty)

        // A stale change the unlock cannot delete keeps its cutoff, so it never applies once storage recovers.
        try BrowserEntry.ReadingChange(id: notes.id, read: true).save(in: copies.incoming)
        copies.freezeIncoming(true)
        defer { copies.freezeIncoming(false) }
        let window = await again.select(nil, in: "single")
        XCTAssertTrue(window === relaunched)
        var open = again.identity(nil)
        open.locked = false
        let unlocked = await again.save(open, replacing: again.identity(nil), in: "single")
        XCTAssertTrue(unlocked)
        await relaunched.profile.indexing?.value
        XCTAssertEqual(relaunched.profile.systemCopies, .exported)
        XCTAssertEqual(copies.widgetTitles, ["Clinic notes", "Recipes"])
        XCTAssertEqual(copies.indexedTitles, ["Clinic notes", "Recipes"])
        copies.freezeIncoming(false)
        relaunched.activate()
        await relaunched.profile.importing?.value
        XCTAssertNil(relaunched.profile.readingList.first { $0.id == notes.id }?.readAt)
        XCTAssertTrue(try BrowserEntry.ReadingChange.pending(in: copies.incoming).isEmpty)
    }

    /// A widget drawn while the device was locked could not read its list, and an unchanged library writes nothing new.
    func testActivationRedrawsAWidgetThatCouldNotReadItsUnchangedList() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let copies = try SystemCopies(fixture)
        let browser = fixture.launch(systemLibrary: copies.library())
        await browser.tabManager.finishRestoration()
        browser.library.toggleBookmark("Clinic", URL(string: "https://clinic.example/")!)
        await browser.profile.indexing?.value
        let file = BrowserEntry.widgetFile(in: copies.incoming)
        let snapshot = try Data(contentsOf: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        XCTAssertThrowsError(try BrowserEntry.widgetPages(in: copies.incoming))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        let drawn = copies.reloads
        browser.activate()
        await browser.profile.importing?.value
        XCTAssertEqual(copies.reloads, drawn + 1)
        XCTAssertEqual(try Data(contentsOf: file), snapshot)
        let pages = try BrowserEntry.widgetPages(in: copies.incoming)
        XCTAssertEqual(pages["bookmark"]?.map(\.title), ["Clinic"])
        XCTAssertEqual(pages["reading"]?.count, 0, "An empty list stays empty")
    }

    func testActivationSavesTheCopiesLockedStorageRefused() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let copies = try SystemCopies(fixture)
        let browser = fixture.launch(systemLibrary: copies.library())
        await browser.tabManager.finishRestoration()
        await browser.profile.indexing?.value
        var titles: [String] = []
        for adapter in [SystemCopies.Adapter.widget, .spotlight] {
            copies.fail(adapter)
            browser.library.toggleBookmark("\(adapter)", URL(string: "https://\(adapter).example/")!)
            await browser.profile.indexing?.value
            XCTAssertEqual(adapter == .widget ? copies.widgetTitles : copies.indexedTitles, titles, "\(adapter)")
            copies.fail(nil)
            browser.activate()
            await browser.profile.indexing?.value
            await browser.profile.importing?.value
            titles = (titles + ["\(adapter)"]).sorted()
            XCTAssertEqual(copies.widgetTitles, titles, "\(adapter)")
            XCTAssertEqual(copies.indexedTitles, titles, "\(adapter)")
        }
    }

    func testAThemeChangeRepaintsTheWidgetAndKeepsItsPages() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        fixture.defaults.set(true, forKey: "xenon.appearance.t3Unlocked")
        fixture.defaults.set("Opal", forKey: XenonTheme.Collection.privateKey)
        let copies = try SystemCopies(fixture)
        let browser = fixture.launch(systemLibrary: copies.library())
        await browser.tabManager.finishRestoration()
        browser.library.toggleBookmark("Clinic", URL(string: "https://clinic.example/")!)
        await browser.profile.indexing?.value
        await browser.profile.widgetPainted()
        XCTAssertEqual(try BrowserEntry.widgetSnapshot(in: copies.incoming).appearance, .init(theme: "Default", christmas: true))
        let drawn = copies.reloads
        XenonTheme.Collection.t3.apply(in: fixture.defaults, at: Date(timeIntervalSince1970: 0))
        await browser.profile.widgetPainted()
        XCTAssertEqual(try BrowserEntry.widgetSnapshot(in: copies.incoming).appearance, .init(theme: "T3 Code", christmas: true))
        XCTAssertEqual(copies.reloads, drawn + 1)
        XCTAssertEqual(copies.widgetTitles, ["Clinic"])
        let stored = String(decoding: try Data(contentsOf: BrowserEntry.widgetFile(in: copies.incoming)), as: UTF8.self)
        XCTAssertFalse(stored.contains("Opal"), "The private theme never reaches the widget")
    }

    func testTheWidgetFallsBackToDefaultWithoutLosingItsPages() throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let copies = try SystemCopies(fixture)
        let lists = #"{"favorite":[{"id":"6F0A3C1E-5B1D-4C55-9A57-1B7D7A1C0132","title":"Clinic"}],"bookmark":[],"reading":[]}"#
        for (name, file) in [("before themes", lists), ("no appearance", #"{"pages":\#(lists)}"#),
                             ("unknown theme", #"{"pages":\#(lists),"appearance":{"theme":"Nebula","christmas":false}}"#),
                             ("unreadable appearance", #"{"pages":\#(lists),"appearance":{"theme":7}}"#)] {
            try Data(file.utf8).write(to: BrowserEntry.widgetFile(in: copies.incoming))
            let snapshot = try BrowserEntry.widgetSnapshot(in: copies.incoming)
            XCTAssertEqual(XenonTheme.Collection.shown(snapshot.appearance, at: Date(timeIntervalSince1970: 0)), .standard, name)
            XCTAssertEqual(snapshot.pages["favorite"]?.map(\.title), ["Clinic"], name)
        }
    }

    func testRelaunchAndFavoriteEditsLeaveSpotlightAlone() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let copies = try SystemCopies(fixture)
        let page = Bookmark(title: "Clinic", url: URL(string: "https://clinic.example/")!)
        var library = SystemLibrary.Library(bookmarks: [page])
        await copies.library().publish(library, revision: 1)
        XCTAssertEqual(copies.indexedTitles, ["Clinic"])
        XCTAssertEqual(copies.takeCalls(), [.clear(["SavedPages"]), .index(["bookmark/\(page.id)"])])

        let relaunched = copies.library()
        await relaunched.publish(library, revision: 1)
        XCTAssertEqual(copies.takeCalls(), [], "Unchanged launch must leave saved pages in Spotlight")
        library.favorites = [QuickLink(title: "News", address: "https://news.example/")]
        await relaunched.publish(library, revision: 2)
        XCTAssertEqual(copies.takeCalls(), [])
        XCTAssertEqual(try BrowserEntry.widgetPages(in: copies.incoming)["favorite"]?.map(\.title), ["News"])
    }

    func testSpotlightUpdatesOnlyTheChangedPage() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let copies = try SystemCopies(fixture)
        let system = copies.library()
        let page = Bookmark(title: "Clinic", url: URL(string: "https://clinic.example/")!)
        var library = SystemLibrary.Library(bookmarks: [page])
        await system.publish(library, revision: 1)
        _ = copies.takeCalls()

        let reading = "reading/\(page.id)"
        library.reading = [page]
        await system.publish(library, revision: 2)
        XCTAssertEqual(copies.takeCalls(), [.index([reading])])
        library.reading[0].title = "Hours"
        await system.publish(library, revision: 3)
        XCTAssertEqual(copies.takeCalls(), [.index([reading])])
        XCTAssertEqual(copies.indexedTitles, ["Clinic", "Hours"])
        library.reading[0].url = URL(string: "https://hours.example/details")!
        await system.publish(library, revision: 4)
        XCTAssertEqual(copies.takeCalls(), [.index([reading])])
        library.reading = []
        await system.publish(library, revision: 5)
        XCTAssertEqual(copies.takeCalls(), [.remove([reading])])
        XCTAssertEqual(copies.indexedTitles, ["Clinic"])
    }

    func testFailedSpotlightEditsRebuildOnTheNextLaunch() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let copies = try SystemCopies(fixture)
        let page = Bookmark(title: "Clinic", url: URL(string: "https://clinic.example/")!)
        var library = SystemLibrary.Library(bookmarks: [page])
        let bookmark = "bookmark/\(page.id)", reading = "reading/\(page.id)"
        await copies.library().publish(library, revision: 1)
        _ = copies.takeCalls()
        for adding in [true, false] {
            library.reading = adding ? [page] : []
            copies.fail(.spotlight)
            let result = await copies.library().publish(library, revision: 1)
            XCTAssertEqual(result, .exporting)
            XCTAssertEqual(copies.takeCalls(), adding ? [.index([reading])] : [.remove([reading])])
            copies.fail(nil)
            let retry = await copies.library().publish(library, revision: 1)
            XCTAssertEqual(retry, .exported)
            XCTAssertEqual(copies.takeCalls(), [.clear(["SavedPages"]), .index(adding ? [bookmark, reading] : [bookmark])])
        }
    }

    func testSpotlightRebuildsOnceWhenItsDeviceRecordIsMissingDamagedOrOutdated() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let copies = try SystemCopies(fixture)
        let page = Bookmark(title: "Clinic notes", url: URL(string: "https://clinic.example/notes")!)
        let library = SystemLibrary.Library(reading: [page])
        let record = copies.record
        for reason in ["missing", "damaged", "outdated"] {
            if reason == "damaged" { try Data("broken".utf8).write(to: record) }
            if reason == "outdated" {
                var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: record)) as? [String: Any])
                fields["version"] = "0.0.0-old"
                try JSONSerialization.data(withJSONObject: fields).write(to: record)
            }
            await copies.library().publish(library, revision: 1)
            XCTAssertEqual(copies.takeCalls(), [.clear(["SavedPages"]), .index(["reading/\(page.id)"])], reason)
            guard FileManager.default.fileExists(atPath: record.path) else {
                return XCTFail("A successful rebuild must leave a device record")
            }
            XCTAssertEqual(try copies.record.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
            let stored = try String(contentsOf: record, encoding: .utf8)
            XCTAssertFalse(stored.contains(page.title))
            XCTAssertFalse(stored.contains("clinic.example"))
            await copies.library().publish(library, revision: 1)
            XCTAssertEqual(copies.takeCalls(), [], reason)
        }
    }

    func testSpotlightCanRecoverALostIndexWithoutRestoringWithdrawnPages() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let copies = try SystemCopies(fixture)
        let page = Bookmark(title: "Clinic", url: URL(string: "https://clinic.example/")!)
        let library = SystemLibrary.Library(bookmarks: [page])
        await copies.library().publish(library, revision: 1)
        copies.recovery.withLock { $0 = nil }
        let relaunched = copies.library()
        await relaunched.publish(library, revision: 1)
        _ = copies.takeCalls()

        // A fresh launch must listen even when its record matches and there was nothing to write.
        await fulfillment(of: [try copies.requestReindex()], timeout: 5)
        let id = "bookmark/\(page.id)"
        XCTAssertEqual(copies.takeCalls(), [.clear(["SavedPages"]), .index([id])])

        let removed = "reading/\(page.id)"
        await fulfillment(of: [try copies.requestReindex([id, removed])], timeout: 5)
        XCTAssertEqual(copies.takeCalls(), [.index([id]), .remove([removed])])

        await relaunched.publish(nil, revision: 2)
        _ = copies.takeCalls()
        await fulfillment(of: [try copies.requestReindex([id])], timeout: 5)
        XCTAssertEqual(copies.takeCalls(), [.clear(["SavedPages"])])
        XCTAssertEqual(copies.indexedTitles, [])
    }

    func testWithdrawalWithAReadOnlyDirectoryCannotLeaveATrustedRecord() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let copies = try SystemCopies(fixture)
        defer { copies.fail(nil) }
        let page = Bookmark(title: "Clinic", url: URL(string: "https://clinic.example/")!)
        let library = SystemLibrary.Library(bookmarks: [page])
        let system = copies.library()
        await system.publish(library, revision: 1)
        XCTAssertEqual(copies.indexedTitles, ["Clinic"])
        copies.fail(.marker)
        let locked = await system.publish(nil, revision: 2)
        XCTAssertEqual(locked, .withdrawing)
        XCTAssertEqual(copies.indexedTitles, [])
        let unlocked = await system.publish(library, revision: 3)
        XCTAssertEqual(unlocked, .exporting)
        copies.fail(nil)
        await copies.library().publish(library, revision: 1)
        XCTAssertEqual(copies.indexedTitles, ["Clinic"], "An unlock must not trust fingerprints left by a failed withdrawal")
    }

    func testALatePublishCannotRestoreWithdrawnCopies() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let copies = try SystemCopies(fixture)
        let system = copies.library()
        let library = SystemLibrary.Library(bookmarks: [Bookmark(title: "Clinic", url: URL(string: "https://clinic.example/")!)])
        await system.publish(library, revision: 1)
        XCTAssertEqual(copies.widgetTitles, ["Clinic"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: copies.record.path))
        _ = copies.takeCalls()
        await system.publish(nil, revision: 3)
        let late = await system.publish(library, revision: 2)
        XCTAssertEqual(late, .withdrawn)
        XCTAssertFalse(FileManager.default.fileExists(atPath: copies.record.path))
        XCTAssertEqual(copies.takeCalls(), [.clear(["SavedPages"])])
        XCTAssertEqual(copies.widgetTitles, [])
        XCTAssertEqual(copies.indexedTitles, [])
    }
}

/// The ways apps share one page: its address, its address beside a title, and text alone, which Messages sends as data.
private enum SharedLink: CaseIterable {
    case address, titled, text, message

    func items(_ page: URL) -> [NSItemProvider] {
        let text = "look \(page.absoluteString) ok"
        switch self {
        case .address: return [NSItemProvider(object: page as NSURL)]
        case .titled: return [NSItemProvider(object: "An article" as NSString), NSItemProvider(object: page as NSURL)]
        case .text: return [NSItemProvider(object: text as NSString)]
        case .message:
            let provider = NSItemProvider()
            provider.registerDataRepresentation(forTypeIdentifier: "public.plain-text", visibility: .all) { done in
                done(Data(text.utf8), nil)
                return nil
            }
            return [provider]
        }
    }
}

/// A share sheet action as iOS runs it in `OpenLink`, `SaveBookmark` or `SaveReading`.
private final class ShareAction: ActionController {
    final class Context: NSExtensionContext, @unchecked Sendable {
        let ended = XCTestExpectation(description: "The action finished or refused the share")
        private let item = NSExtensionItem()
        private let error = OSAllocatedUnfairLock(initialState: (any Error)?.none)
        var refusal: (any Error)? { error.withLock { $0 } }

        init(_ attachments: [NSItemProvider]) {
            super.init()
            item.attachments = attachments
        }

        override var inputItems: [Any] { [item] }

        override func completeRequest(returningItems items: [Any]?, completionHandler: ((Bool) -> Void)? = nil) {
            ended.fulfill()
        }

        override func cancelRequest(withError error: any Error) {
            self.error.withLock { $0 = error }
            ended.fulfill()
        }
    }

    let shared: Context
    private let kind: BrowserEntry.Action?

    private let folder = FileManager.default.temporaryDirectory.appending(path: "XenonTests." + UUID().uuidString)

    init(_ kind: BrowserEntry.Action?, sharing attachments: [NSItemProvider]) throws {
        self.kind = kind
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        shared = Context(attachments)
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override var action: BrowserEntry.Action? { kind }
    override var extensionContext: NSExtensionContext? { shared }

    override var incoming: @Sendable () throws -> URL { { [folder] in folder } }

    func receipts() -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [])) ?? []
    }

    func remove() { try? FileManager.default.removeItem(at: folder) }
}

/// The original profile's widget file, Spotlight domain and withdrawal marker, any one of which can be made to fail.
private final class SystemCopies: Sendable {
    enum Adapter: CaseIterable, Sendable { case widget, spotlight, marker }
    enum Call: Equatable { case clear([String]), remove([String]), index([String]) }

    private struct Index: SavedPagesIndex {
        let copies: SystemCopies

        func observeRecovery(_ delegate: any CSSearchableIndexDelegate & Sendable) {
            copies.recovery.withLock { $0 = delegate }
        }

        func deleteSearchableItems(withDomainIdentifiers domainIdentifiers: [String]) async throws {
            try copies.state.withLock {
                $0.calls.append(.clear(domainIdentifiers))
                if $0.failing == .spotlight { throw CocoaError(.fileWriteUnknown) }
                $0.indexed.removeAll()
            }
        }

        func deleteSearchableItems(withIdentifiers identifiers: [String]) async throws {
            try copies.state.withLock { state in
                state.calls.append(.remove(identifiers.sorted()))
                if state.failing == .spotlight { throw CocoaError(.fileWriteUnknown) }
                for id in identifiers { state.indexed[id] = nil }
            }
        }

        func indexSearchableItems(_ items: [CSSearchableItem]) async throws {
            let titles = Dictionary(items.map { ($0.uniqueIdentifier, $0.attributeSet.title ?? "") },
                                    uniquingKeysWith: { $1 })
            try copies.state.withLock {
                $0.calls.append(.index(titles.keys.sorted()))
                if $0.failing == .spotlight { throw CocoaError(.fileWriteUnknown) }
                $0.indexed.merge(titles) { $1 }
            }
        }
    }

    let incoming: URL
    private let markers: URL
    var record: URL { markers.appending(path: "SavedPages.json") }
    let recovery = OSAllocatedUnfairLock(initialState: (any CSSearchableIndexDelegate & Sendable)?.none)
    private let state = OSAllocatedUnfairLock(initialState: (failing: Adapter?.none, indexed: [String: String](),
                                                           reloads: 0, calls: [Call]()))

    func requestReindex(_ identifiers: [String]? = nil) throws -> XCTestExpectation {
        let delegate = try XCTUnwrap(recovery.withLock { $0 })
        let source = CSSearchableIndex(name: UUID().uuidString)
        let done = XCTestExpectation(description: "Spotlight reindex acknowledged")
        let acknowledge: @Sendable () -> Void = { done.fulfill() }
        if let identifiers {
            delegate.searchableIndex(source, reindexSearchableItemsWithIdentifiers: identifiers, acknowledgementHandler: acknowledge)
        } else {
            delegate.searchableIndex(source, reindexAllSearchableItemsWithAcknowledgementHandler: acknowledge)
        }
        return done
    }

    func takeCalls() -> [Call] {
        state.withLock { state in
            defer { state.calls.removeAll() }
            return state.calls
        }
    }

    init(_ fixture: BrowserFixture) throws {
        incoming = fixture.directory.appending(path: "Incoming", directoryHint: .isDirectory)
        markers = fixture.directory.appending(path: "Markers", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: incoming, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: markers, withIntermediateDirectories: true)
    }

    /// A launch's actor. Each relaunch shares the files and index with the last.
    func library() -> SystemLibrary {
        SystemLibrary(incoming: { [incoming] in incoming }, reload: { [state] in state.withLock { $0.reloads += 1 } },
                      searchIndex: { Index(copies: self) },
                      writeWidget: { [state] data, file in
                          if state.withLock({ $0.failing == .widget }) { throw CocoaError(.fileWriteNoPermission) }
                          try SystemLibrary.writeWidget(data, to: file)
                      }, marker: markers.appending(path: "SystemLibraryWithdrawal.json"))
    }

    /// A read-only folder refuses the marker the way unavailable storage would.
    func fail(_ adapter: Adapter?) {
        state.withLock { $0.failing = adapter }
        try? FileManager.default.setAttributes([.posixPermissions: adapter == .marker ? 0o555 : 0o755],
                                              ofItemAtPath: markers.path)
    }

    /// Files in a read-only folder stay readable but cannot be deleted.
    func freezeIncoming(_ frozen: Bool) {
        try? FileManager.default.setAttributes([.posixPermissions: frozen ? 0o555 : 0o755], ofItemAtPath: incoming.path)
    }

    var markerSaved: Bool { FileManager.default.fileExists(atPath: markers.appending(path: "SystemLibraryWithdrawal.json").path) }

    /// Saved pages the widget lists. Favorites start with Xenon's own and are not part of the library under test.
    var widgetTitles: [String] {
        let pages = (try? BrowserEntry.widgetPages(in: incoming)) ?? [:]
        return ["bookmark", "reading"].flatMap { pages[$0] ?? [] }.map(\.title).sorted()
    }

    var reloads: Int { state.withLock { $0.reloads } }

    var indexedTitles: [String] { state.withLock { $0.indexed.values.sorted() } }
}
#endif
