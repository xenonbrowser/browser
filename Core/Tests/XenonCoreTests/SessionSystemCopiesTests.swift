#if !SWIFT_PACKAGE && os(iOS)
import CoreSpotlight
import Foundation
import XCTest
import os
@testable import Xenon
import XenonCore

extension BrowserSessionTests {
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

    /// Locking the original profile hides it at once; each exported copy stays reported until its removal succeeds.
    func testLockRetriesEachFailedWithdrawalOnActivationAndExportsNothingNew() async throws {
        for adapter in SystemCopies.Adapter.allCases {
            let fixture = try BrowserFixture()
            defer { fixture.remove() }
            let copies = try SystemCopies(fixture)
            defer { copies.fail(nil) }
            let browser = fixture.launch(systemLibrary: copies.library(), authenticateOwner: { _ in true })
            await browser.finishRestoration()
            let profiles = BrowserProfiles(original: browser.profile, support: fixture.directory)
            browser.toggleBookmark("Clinic", URL(string: "https://clinic.example/")!)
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
            browser.toggleBookmark("Diary", URL(string: "https://diary.example/")!)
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
        await browser.finishRestoration()
        let profiles = BrowserProfiles(original: browser.profile, support: fixture.directory)
        browser.toggleReadingList("Clinic notes", URL(string: "https://clinic.example/notes")!)
        browser.toggleReadingList("Recipes", URL(string: "https://recipes.example/")!)
        await browser.profile.indexing?.value
        let notes = try XCTUnwrap(browser.readingList.first { $0.title == "Clinic notes" })
        let recipes = try XCTUnwrap(browser.readingList.first { $0.title == "Recipes" })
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
        await relaunched.finishRestoration()
        await relaunched.profile.indexing?.value
        XCTAssertEqual(relaunched.profile.systemCopies, .withdrawn)
        XCTAssertEqual(copies.widgetTitles, [])
        relaunched.activate()
        await relaunched.profile.importing?.value
        XCTAssertNotNil(relaunched.readingList.first { $0.id == recipes.id }?.readAt, "A change from before the lock applies")
        XCTAssertNil(relaunched.readingList.first { $0.id == notes.id }?.readAt)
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
        XCTAssertNil(relaunched.readingList.first { $0.id == notes.id }?.readAt)
        XCTAssertTrue(try BrowserEntry.ReadingChange.pending(in: copies.incoming).isEmpty)
    }

    func testALatePublishCannotRestoreWithdrawnCopies() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let copies = try SystemCopies(fixture)
        let system = copies.library()
        let library = SystemLibrary.Library(bookmarks: [Bookmark(title: "Clinic", url: URL(string: "https://clinic.example/")!)])
        await system.publish(library, revision: 1)
        XCTAssertEqual(copies.widgetTitles, ["Clinic"])
        await system.publish(nil, revision: 3)
        let late = await system.publish(library, revision: 2)
        XCTAssertEqual(late, .withdrawn)
        XCTAssertEqual(copies.widgetTitles, [])
        XCTAssertEqual(copies.indexedTitles, [])
    }
}

/// The original profile's widget file, Spotlight domain and withdrawal marker, any one of which can be made to fail.
private final class SystemCopies: Sendable {
    enum Adapter: CaseIterable, Sendable { case widget, spotlight, marker }

    private struct Index: SavedPagesIndex {
        let copies: SystemCopies

        func deleteSearchableItems(withDomainIdentifiers domainIdentifiers: [String]) async throws {
            try copies.state.withLock {
                if $0.failing == .spotlight { throw CocoaError(.fileWriteUnknown) }
                $0.indexed.removeAll()
            }
        }

        func indexSearchableItems(_ items: [CSSearchableItem]) async throws {
            let titles = Dictionary(items.map { ($0.uniqueIdentifier, $0.attributeSet.title ?? "") },
                                    uniquingKeysWith: { $1 })
            try copies.state.withLock {
                if $0.failing == .spotlight { throw CocoaError(.fileWriteUnknown) }
                $0.indexed.merge(titles) { $1 }
            }
        }
    }

    let incoming: URL
    private let markers: URL
    private let state = OSAllocatedUnfairLock(initialState: (failing: Adapter?.none, indexed: [String: String]()))

    init(_ fixture: BrowserFixture) throws {
        incoming = fixture.directory.appending(path: "Incoming", directoryHint: .isDirectory)
        markers = fixture.directory.appending(path: "Markers", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: incoming, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: markers, withIntermediateDirectories: true)
    }

    /// A launch's actor. Each relaunch shares the files and index with the last.
    func library() -> SystemLibrary {
        SystemLibrary(incoming: { [incoming] in incoming }, reload: {}, searchIndex: { Index(copies: self) },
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

    var indexedTitles: [String] { state.withLock { $0.indexed.values.sorted() } }
}
#endif
