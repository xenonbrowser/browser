import SwiftUI
import UIKit
import WebKit
import XCTest
@testable import Xenon
import XenonCore

final class LibraryHostedTests: HostedView {
    func testSavedPageLookupsReadTheLibraryOnceAfterRestoration() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = fixture.launch()
        let saved = try XCTUnwrap(URL(string: "https://article.test/#saved"))
        let other = try XCTUnwrap(URL(string: "https://article.test/#other"))
        let page = Bookmark(title: "Article", url: saved)
        var reads = 0
        let pages = Array(repeating: page, count: 10_000).lazy.map { page in
            reads += 1
            return page
        }
        var index: Set<String>?
        XCTAssertTrue(browser.library.contains(saved, in: pages, index: &index))
        XCTAssertNil(index, "A lookup during restoration must see early edits without indexing a partial list")
        await browser.tabManager.finishRestoration()
        reads = 0
        XCTAssertFalse(browser.library.contains(other, in: pages, index: &index))
        XCTAssertTrue(browser.library.contains(saved, in: pages, index: &index))
        XCTAssertFalse(browser.library.contains(other, in: pages, index: &index))
        XCTAssertEqual(reads, pages.count, "Repeated lookups must traverse the saved pages only once")
    }

    func testSavedPageMenusFollowEditsAcrossWindows() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let first = await fixture.browser()
        let second = fixture.launch(sceneID: "second", sharing: first)
        await second.tabManager.finishRestoration()
        let original = try XCTUnwrap(URL(string: "https://article.test/#original"))
        let edited = try XCTUnwrap(URL(string: "https://article.test/#edited"))
        let menu = first.library
        XCTAssertNil(first.profile.bookmarkAddresses)
        XCTAssertNil(first.profile.readingAddresses)
        XCTAssertFalse(menu.isBookmarked(original))
        XCTAssertFalse(menu.isInReadingList(original))

        XCTAssertNotNil(first.profile.bookmarkAddresses)
        XCTAssertNotNil(first.profile.readingAddresses)
        // A second render with warm indexes must still observe the underlying lists.
        var changed = false
        let observer = onNextChange(of: menu.isBookmarked(original)) { changed = true }
        defer { observer.cancel() }
        _ = try await second.library.importBookmarks([Bookmark(title: "Article", url: original)])
        XCTAssertTrue(changed)
        XCTAssertTrue(menu.isBookmarked(original))
        XCTAssertFalse(menu.isInReadingList(original))
        second.library.toggleReadingList("Article", original)
        XCTAssertTrue(menu.isInReadingList(original))
        var page = try XCTUnwrap(second.profile.bookmarks.first)
        page.url = edited
        second.library.keepBookmark(page)
        XCTAssertFalse(menu.isBookmarked(original))
        XCTAssertTrue(menu.isBookmarked(edited))
        XCTAssertTrue(menu.isInReadingList(original))
        XCTAssertFalse(menu.isInReadingList(edited))
        try XCTUnwrap(second.library.notice).perform(second.library)
        XCTAssertTrue(menu.isBookmarked(original))
        XCTAssertFalse(menu.isBookmarked(edited))
    }

    private func readingList(orphan: UUID? = nil) async throws -> (HostedBrowser, Bookmark, URL) {
        var page = Bookmark(title: "Saved article", url: try XCTUnwrap(URL(string: "https://article.test")))
        let copy = UUID()
        page.offlineCopy = copy
        let host = try await HostedBrowser(in: self) { fixture in
            let folder = fixture.directory.appending(path: "Reading")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("Saved text".utf8).write(to: folder.appending(path: copy.uuidString))
            if let orphan { try Data("Removed".utf8).write(to: folder.appending(path: orphan.uuidString)) }
            try fixture.write([page], key: BrowserStore.Keys.readingList)
        }
        await host.browser.profile.hydrateLibrary?.value
        return (host, page, host.fixture.directory.appending(path: "Reading/\(copy.uuidString)"))
    }

    func testRemovalUndoRestoresReadableOfflineArticle() async throws {
        let (host, page, _) = try await readingList()
        let browser = host.browser
        XCTAssertTrue(browser.library.isInReadingList(page.url))
        browser.library.removeReading(page)
        XCTAssertTrue(browser.profile.readingList.isEmpty)
        XCTAssertFalse(browser.library.isInReadingList(page.url))
        try XCTUnwrap(browser.library.notice).perform(browser.library)
        XCTAssertTrue(browser.library.isInReadingList(page.url))
        let restored = try XCTUnwrap(browser.profile.readingList.first)
        let text = await browser.profile.articles.text(restored, for: browser)
        XCTAssertEqual(text, "Saved text")
    }

    func testDismissedRemovalDiscardsCopyAndInvalidatesCapturedUndo() async throws {
        let (host, page, file) = try await readingList()
        let library = host.browser.library
        library.removeReading(page)
        let captured = try XCTUnwrap(library.notice)
        library.notice = nil
        captured.perform(library)
        XCTAssertTrue(host.browser.profile.readingList.isEmpty)
        try await awaitCondition("Dismissed article removed") { !FileManager.default.fileExists(atPath: file.path) }
    }

    func testRevokedUndoDismissesWithoutRestoringTheArticle() async throws {
        let (host, page, file) = try await readingList()
        let library = host.browser.library
        library.removeReading(page)
        library.revokeUndo()
        try await awaitCondition("Revoked article removed") { !FileManager.default.fileExists(atPath: file.path) }
        try XCTUnwrap(library.notice).perform(library)
        XCTAssertTrue(host.browser.profile.readingList.isEmpty)
        XCTAssertNil(library.notice)
    }

    func testReplacingRemovalDiscardsOfflineCopy() async throws {
        let (host, page, file) = try await readingList()
        let library = host.browser.library
        library.removeReading(page)
        library.toggleBookmark(page.title, page.url)
        try await awaitCondition("Replaced article removed") { !FileManager.default.fileExists(atPath: file.path) }
    }

    func testLaunchRemovesOnlyOrphanedArticles() async throws {
        let orphan = UUID()
        let (host, page, file) = try await readingList(orphan: orphan)
        let old = file.deletingLastPathComponent().appending(path: orphan.uuidString)
        try await awaitCondition("Orphaned article removed") { !FileManager.default.fileExists(atPath: old.path) }
        let text = await host.browser.profile.articles.text(page, for: host.browser)
        XCTAssertEqual(text, "Saved text")
    }

    func testMissingOfflineArticleAnnouncesOnlineRecovery() async throws {
        let (host, page, file) = try await readingList()
        try FileManager.default.removeItem(at: file)
        var spoken: [String] = []
        host.browser.profile.announcer.output = { spoken.append($0) }
        var opened: URL?
        let window = try host.mount(LibraryList(kind: .reading) { opened = $0 })
        let row = try await control("Saved article,", in: window, prefix: true)
        XCTAssertTrue(HostedAccessibility.activate(row))
        let message = "This offline copy couldn’t be opened."
        try await awaitCondition("The failed read finishes presenting or dismissing") {
            guard host.browser.profile.articles.failed.contains(page.id) else { return false }
            if let sheet = window.rootViewController?.presentedViewController {
                return !sheet.isBeingPresented && !sheet.isBeingDismissed && self.accessible(message, in: window) != nil
            }
            return self.accessible("Saved article,", in: window, prefix: true)?.accessibilityLabel?.contains("retry") == true
        }
        _ = try XCTUnwrap(accessible(message, in: window), "The offline error must stay visible")
        try await awaitCondition("VoiceOver offers the online action") {
            spoken.contains(message + " Open Online button")
        }
        XCTAssertNil(opened)
        try await press("Open Online", in: window)
        try await awaitCondition("Open Online delivered the article address") { opened != nil }
        try await awaitNoElement("Close offline article", in: window)
        XCTAssertEqual(opened, page.url)
    }

    func testFavoriteColorsFitNarrowRowsWithoutOverlapping() async throws {
        let host = try await HostedBrowser(in: self)
        let favorite = QuickLink(title: "Library", address: "https://library.test", icon: .mark("L", colour: 2))
        let window = try host.mount(FavoriteEditor(favorite: favorite, tab: nil),
                                    variant: .init(size: CGSize(width: 375, height: 812)))
        var targets: [CGRect] = []
        for choice in FavoriteIcon.colours {
            let frame = try await settledElement(choice.name, in: window).accessibilityFrame
            XCTAssertGreaterThanOrEqual(min(frame.width, frame.height), 44, choice.name)
            XCTAssertTrue(window.bounds.contains(window.convert(frame, from: nil)), choice.name)
            XCTAssertFalse(targets.contains { $0.intersects(frame) && !$0.intersection(frame).isEmpty }, choice.name)
            targets.append(frame)
        }
    }

    func testInvalidPhotoKeepsTheFavoriteIconAndAllowsSaving() async throws {
        var favorite = QuickLink(title: "Library", address: "https://library.test", icon: .mark("L", colour: 2))
        let host = try await HostedBrowser(in: self) { fixture in
            try fixture.write([favorite], key: BrowserStore.Keys.shortcuts)
        }
        favorite.title = "My Library"
        let photos = FavoritePhoto()
        let window = try host.mount(FavoriteEditor(favorite: favorite, tab: nil, photos: photos))
        try await press("Photo", in: window)
        try await awaitElement("Choose Photo", in: window)
        await photos.load { Data("not a photo".utf8) } apply: { _ in XCTFail("Invalid bytes replaced the icon") }.value
        XCTAssertTrue(photos.failed)
        try await settledElement("Save", in: window, matching: { !$0.accessibilityTraits.contains(.notEnabled) })
        XCTAssertNotNil(accessible("Choose another image. This one couldn’t be opened.", in: window))
        try await press("Save", in: window)
        try await awaitCondition("Favorite saved") { host.browser.profile.shortcuts.first?.title == "My Library" }
        XCTAssertEqual(host.browser.profile.shortcuts.first?.icon, favorite.icon)
    }

    private func settings(_ name: String, in host: HostedBrowser) async throws -> UIWindow {
        let tabs = host.browser.tabManager
        let window = try host.mount(.browser)
        try await awaitElement("Tabs", in: window)
        tabs.close(try XCTUnwrap(tabs.selectedTab))
        try await awaitElement("No Tabs", in: window)
        try await press("Tab options", in: window)
        try await press("Settings", in: window)
        try await openSettingsRow("Library", in: window)
        try await press(name, in: window)
        XCTAssertTrue(tabs.tabs.isEmpty)
        return window
    }

    func testHistoryFromEmptyOverviewSettingsShowsTheChosenPage() async throws {
        let page = try article()
        defer { withExtendedLifetime(page) {} }
        let url = try page.url()
        let host = try await HostedBrowser(in: self) { fixture in
            try fixture.write([HistoryEntry(title: "Saved page", url: url)], key: BrowserStore.Keys.history)
        }
        let window = try await settings("History", in: host)
        let row = try await control("Saved page,", in: window, prefix: true)
        let request = page.nextResponse(for: "/")
        XCTAssertTrue(HostedAccessibility.activate(row))
        await fulfillment(of: [request], timeout: 15)
        try await awaitCondition("History opened the selected page in a new tab") {
            guard let view = host.browser.tabManager.selectedTab?.loadedWebView else { return false }
            return view.window === window && view.url == url && !view.isLoading
        }
        try await checkArticle(in: XCTUnwrap(host.browser.tabManager.selectedTab))
        try await awaitNoElement("Tab options", in: window)
        try await control("Tabs", in: window, matching: { self.isHittable($0, in: window) })
    }

    func testBookmarkEditorFromSettingsNeedsNoOpenTab() async throws {
        let host = try await HostedBrowser(in: self) { fixture in
            let link = Bookmark(title: "Saved bookmark", url: try XCTUnwrap(URL(string: "https://a.test")))
            let other = Bookmark(title: "Other bookmark", url: try XCTUnwrap(URL(string: "https://b.test")))
            try fixture.write([link, other], key: BrowserStore.Keys.bookmarks)
        }
        let window = try await settings("Bookmarks", in: host)
        try choose("Edit Bookmark", from: await menu("Actions for Saved bookmark", in: window))
        try await navigationBar("Edit Bookmark", in: window)
        XCTAssertTrue(host.browser.tabManager.tabs.isEmpty)
        try await settledElement("Save", in: window) { !$0.accessibilityTraits.contains(.notEnabled) }
        let address = try await field(in: window) { $0.text == "https://a.test" }
        address.text = "https://b.test"
        address.sendActions(for: .editingChanged)
        try await settledElement("Save", in: window) { $0.accessibilityTraits.contains(.notEnabled) }
        host.browser.profile.bookmarks.removeLast()
        try await settledElement("Save", in: window) { !$0.accessibilityTraits.contains(.notEnabled) }
    }

    private func folders() async throws -> (HostedBrowser, UIWindow) {
        let host = try await HostedBrowser(in: self) { fixture in
            let news = [Bookmark.Folder("News")]
            let local = news + [Bookmark.Folder("Local")]
            var pages = [Bookmark]()
            for (index, path) in [news, local, []].enumerated() {
                var page = Bookmark(title: "Page \(index)", url: try XCTUnwrap(URL(string: "https://page\(index).test")))
                page.path = path
                pages.append(page)
            }
            try fixture.write(pages, key: BrowserStore.Keys.bookmarks)
            try fixture.write([news, local, [Bookmark.Folder("Empty")]], key: BrowserStore.Keys.folders)
            // Undo stays until it is pressed.
            fixture.defaults.set(-1, forKey: NoticeKind.folderRemoved.durationKey)
        }
        return (host, try host.mount(.library(.bookmarks)))
    }

    func testDeletingAFolderNamesItsBookmarksAndWaitsForAnAnswer() async throws {
        let (host, window) = try await folders()
        let profile = host.browser.profile
        for choice in ["Cancel", "Delete"] {
            let saved = profile.bookmarks
            try choose("Delete Folder", from: await menu("Actions for News", in: window))
            try await answer(choice, in: window) {
                XCTAssertEqual($0.title, "Delete “News” and its 2 bookmarks?")
                XCTAssertEqual(profile.bookmarks, saved, "Nothing goes before the answer")
            }
            if choice == "Cancel" { XCTAssertEqual(profile.bookmarks, saved) }
        }
        try await awaitNoElement("News", in: window)
        XCTAssertEqual(profile.bookmarks.map(\.title), ["Page 2"])
        try await press("Undo removal", in: window)
        try await awaitElement("News", in: window)
        XCTAssertEqual(profile.bookmarks.map(\.title), ["Page 0", "Page 1", "Page 2"])

        try choose("Delete Folder", from: await menu("Actions for News", in: window))
        let question = try await presentedController(UIAlertController.self, in: window)
        host.browser.library.saveFolder("Papers", under: [], replacing: [Bookmark.Folder("News")])
        try await awaitCondition("The question ends when another window renames its folder") {
            question.viewIfLoaded?.window == nil
        }
    }

    func testSwipingAnEmptyFolderAwayOffersItBack() async throws {
        let (_, window) = try await folders()
        let row = try await settledElement("Empty", in: window)
        let start = row.accessibilityActivationPoint
        try await gesture(in: window, from: start, to: CGPoint(x: start.x - 120, y: start.y))
        try await press("Delete", in: window)
        try await awaitNoElement("Empty", in: window)
        XCTAssertNil(window.rootViewController?.presentedViewController, "An empty folder has nothing to ask about")
        try await press("Undo removal", in: window)
        try await awaitElement("Empty", in: window)
    }

    func testFoldersOpenInPlaceAndStayOpenThroughEdits() async throws {
        let (host, window) = try await folders()
        let library = host.browser.library
        try await press("News", in: window)
        try await awaitElement("Page 0, page0.test", in: window)
        XCTAssertNotNil(accessible("Empty", in: window), "Opening a folder must keep the rest of the list")
        XCTAssertNotNil(accessible("Page 2, page2.test", in: window))
        try await press("Local", in: window)
        try await awaitElement("Page 1, page1.test", in: window)

        let news = [Bookmark.Folder("News")], renamed = [Bookmark.Folder("Papers")]
        library.saveFolder("Papers", under: [], replacing: news)
        try await awaitElement("Papers", in: window)
        XCTAssertNotNil(accessible("Page 1, page1.test", in: window), "A renamed folder stays open")
        library.remove([.folder(renamed + [Bookmark.Folder("Local")])])
        try await awaitNoElement("Page 1, page1.test", in: window)
        XCTAssertNotNil(accessible("Page 0, page0.test", in: window), "Its parent stays open")
        try await press("Undo removal", in: window)
        try await awaitElement("Page 1, page1.test", in: window)

        library.move([.folder(renamed + [Bookmark.Folder("Local")])], into: [])
        try await awaitCondition("The folder shows at the top level") {
            self.accessible("Local", in: window)?.accessibilityFrame.minX
                == self.accessible("Papers", in: window)?.accessibilityFrame.minX
        }
        XCTAssertNotNil(accessible("Page 1, page1.test", in: window), "A folder stays open when it moves")
        library.move([.folder([Bookmark.Folder("Local")])], into: renamed)

        try await press("Papers", in: window)
        try await awaitNoElement("Page 1, page1.test", in: window)
        XCTAssertNil(accessible("Local", in: window))
    }

    func testAFolderMadeInsideAnotherShowsThere() async throws {
        let (host, window) = try await folders()
        try choose("New Folder Inside", from: await menu("Actions for Empty", in: window))
        let naming = try await presentedController(UIAlertController.self, in: window)
        naming.textFields?.first?.insertText("Later")
        try await awaitCondition("Save accepts the name") { naming.actions.contains { $0.title == "Save" && $0.isEnabled } }
        try await answer("Save", in: window)
        try await awaitElement("Later", in: window)
        XCTAssertEqual(host.browser.profile.folders.last, [Bookmark.Folder("Empty"), Bookmark.Folder("Later")])
    }

    func testSelectedBookmarksMoveByButtonDeleteAndOpenTogether() async throws {
        let (host, window) = try await folders()
        let profile = host.browser.profile
        func select(_ rows: String...) async throws {
            try choose("Select Bookmarks", from: await menu("Bookmark options", in: window))
            try await awaitElement("Done Selecting", in: window)
            for row in rows { try await press(row, in: window) }
            try await awaitElement("\(rows.count) selected", in: window)
        }
        try await select("Page 2, page2.test", "Empty")
        XCTAssertNil(accessible("Actions for News", in: window), "The rows put their own menus away")
        try await press("Open News", in: window)
        try await press("Page 0, page0.test", in: window)
        try await awaitElement("3 selected", in: window)
        let news = [Bookmark.Folder("News")]
        try choose("News › Local", from: await menu("Move selected bookmarks", in: window))
        try await awaitElement("Bookmark options", in: window)
        let local = news + [Bookmark.Folder("Local")]
        XCTAssertEqual(profile.bookmarks.map(\.title), ["Page 1", "Page 0", "Page 2"])
        XCTAssertEqual(Set(profile.bookmarks.map(\.path)), [local])
        XCTAssertEqual(profile.folders, [news, local, local + [Bookmark.Folder("Empty")]])

        try await select("News")
        try await press("Delete selected bookmarks", in: window)
        try await answer("Cancel", in: window) { XCTAssertEqual($0.title, "Delete “News” and its 3 bookmarks?") }
        try await awaitElement("1 selected", in: window)
        try choose("Open in New Tabs", from: await menu("More for selected bookmarks", in: window))
        let tabs = host.browser.tabManager.tabs.suffix(3)
        XCTAssertEqual(tabs.compactMap { $0.url?.host }, ["page1.test", "page0.test", "page2.test"])
        XCTAssertEqual(host.browser.tabManager.selectedTab?.id, tabs.first?.id)
        XCTAssertNil(tabs.last?.loadedWebView, "Only the page on screen loads at once")
    }

    func testSelectedFolderRenamedWhileANewOneIsNamedStillGoesIntoIt() async throws {
        let (host, window) = try await folders()
        try choose("Select Bookmarks", from: await menu("Bookmark options", in: window))
        try await awaitElement("Done Selecting", in: window)
        try await press("Empty", in: window)
        try await awaitElement("1 selected", in: window)
        try choose("New Folder", from: await menu("Move selected bookmarks", in: window))
        let naming = try await presentedController(UIAlertController.self, in: window)
        host.browser.library.saveFolder("Renamed", under: [], replacing: [Bookmark.Folder("Empty")])
        naming.textFields?.first?.insertText("Later")
        try await awaitCondition("Save accepts the name") { naming.actions.contains { $0.title == "Save" && $0.isEnabled } }
        try await answer("Save", in: window)
        XCTAssertEqual(host.browser.profile.folders.last, [Bookmark.Folder("Later"), Bookmark.Folder("Renamed")])
    }

    func testMoveActionsStepABookmarkIntoAndOutOfAnOpenFolder() async throws {
        let (host, window) = try await folders()
        let news = [Bookmark.Folder("News")]
        func move(_ name: String, _ row: String) async throws {
            let actions = try await settledElement(row, in: window).accessibilityCustomActions ?? []
            let action = try XCTUnwrap(actions.first { $0.name == name }, "\(row) offers \(actions.map(\.name))")
            XCTAssertEqual(action.actionHandler?(action), true)
        }
        try await press("News", in: window)
        try await awaitElement("Page 0, page0.test", in: window)
        let last = try await settledElement("Empty", in: window).accessibilityCustomActions ?? []
        XCTAssertFalse(last.contains { $0.name == "Move Later" }, "Bookmarks stay below the last folder")

        try await move("Move Earlier", "Page 2, page2.test")
        XCTAssertEqual(host.browser.profile.bookmarks.last?.path, news)
        try await awaitCondition("The bookmark shows inside the folder, above the next one") {
            guard let page = self.accessible("Page 2, page2.test", in: window),
                  let next = self.accessible("Empty", in: window) else { return false }
            return page.accessibilityFrame.minY < next.accessibilityFrame.minY
        }
        try await move("Move Later", "Page 2, page2.test")
        XCTAssertEqual(host.browser.profile.bookmarks.last?.path, [])
    }

    func testLibraryRemainsInteractiveWhileFiltering() async throws {
        let host = try await HostedBrowser(in: self)
        let browser = host.browser
        await browser.profile.hydrateLibrary?.value
        let tabs = browser.tabManager
        let other = tabs.newTab(select: false)
        let url = try XCTUnwrap(URL(string: "https://library.test"))
        // The list makes every row at once, so one that looks through the others never shows a library this large.
        browser.profile.bookmarks = (0..<5_000).map { Bookmark(title: "Page \($0)", url: url.appending(path: "\($0)")) }

        let started = XCTestExpectation(description: "The first letter reached the filter")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        var closed = false
        let window = try host.mount(NavigationStack {
            LibraryList(kind: .bookmarks, selection: .constant(.bookmarks), close: { closed = true },
                        match: { query, title, address in
                if query == "z", title == "Page 0" {
                    started.fulfill()
                    if Thread.isMainThread {
                        XCTFail("Library search ran the first letter on the keyboard's main thread")
                    } else {
                        XCTAssertEqual(release.wait(timeout: .now() + 15), .success)
                    }
                }
                return LibraryList.matches(query, title, address)
            }) { _ in }
        })
        try await awaitElement("Page 0, library.test", in: window)
        try await press("Filter", in: window)
        let input = try await field(in: window) { $0.isFirstResponder }
        input.insertText("z")
        let result = await XCTWaiter().fulfillment(of: [started], timeout: 15)
        guard result == .completed else { return XCTFail("Filter did not start") }
        try await commitDisplay(of: window)
        _ = try await requireElementScrolling("Page 25, library.test", in: window)
        input.insertText("a")
        XCTAssertEqual(input.text, "za")
        input.deleteBackward()
        input.deleteBackward()
        XCTAssertEqual(input.text, "")
        try await press("Close", in: window)
        XCTAssertTrue(closed)
        tabs.select(other)
        XCTAssertTrue(tabs.selectedTab === other)
    }

    /// A fold moves the Library to another presentation, which builds its list again.
    func testFoldingKeepsOpenFoldersAndTheLibraryFilter() async throws {
        let (host, _) = try await folders()
        let shown = BrowserSheet.Presentation(destination: .bookmarks, tab: nil)
        func library(spread: Bool) throws -> UIWindow {
            try host.mount(LibraryView(presentation: .constant(shown), showing: shown, spread: spread),
                           variant: .init(size: HostedSize.duoInnerLandscape))
        }
        var window = try library(spread: false)
        try await press("News", in: window)
        try await awaitElement("Page 0, page0.test", in: window)
        window = try library(spread: true)
        try await awaitElement("Page 0, page0.test", in: window)

        try await press("Filter", in: window)
        try await field(in: window) { $0.isFirstResponder }.insertText("Page 2")
        try await awaitNoElement("Page 0, page0.test", in: window)
        window = try library(spread: false)
        try await awaitElement("Page 2, page2.test", in: window)
        try await awaitNoElement("Page 0, page0.test", in: window)
    }

    /// Beside their names every list can follow another, in a Library that opened from the tab overview too.
    func testListsBesideTheirNamesDropThePickedRowsAndReportAnOpenedPage() async throws {
        struct Shelf: View {
            @State var shown: BrowserSheet.Presentation?
            let didOpen: () -> Void

            var body: some View {
                if let shown { LibraryView(presentation: $shown, showing: shown, spread: true, didOpen: didOpen) }
            }
        }
        let host = try await HostedBrowser(in: self) { fixture in
            try fixture.write([HistoryEntry(title: "Visit", url: try XCTUnwrap(URL(string: "https://visit.test")))],
                              key: BrowserStore.Keys.history)
        }
        let shown = BrowserSheet.Presentation(destination: .bookmarks, tab: nil)
        shown.browsing.picked = BookmarkSelection()
        var opened = false
        let window = try host.mount(Shelf(shown: shown) { opened = true })
        try await press("Downloads", in: window)
        try await press("History", in: window)
        let visit = try await control("Visit,", in: window, prefix: true)
        XCTAssertNil(shown.browsing.picked, "History must not show the bookmarks that were picked")
        XCTAssertTrue(visit.accessibilityActivate())
        try await awaitCondition("the overview to hear of the page") { opened }
    }

    /// A page of Settings keeps its own filter, which a move to the other presentation would clear.
    func testAFilteredPageStaysWhereItIsUntilTheFilterClears() async throws {
        let fold = PaneFold()
        let browsing = LibraryBrowsing()
        browsing.query = "page"
        struct Page: View {
            @Bindable var browsing: LibraryBrowsing
            var body: some View { NavigationStack { Form { Text("Row") }.listFilter("Search", query: $browsing.query) } }
        }
        let host = try await HostedBrowser(in: self)
        let window = try host.mount(Page(browsing: browsing).environment(\.paneFold, fold))
        try await awaitElement("Row", in: window)
        let size = CGSize(width: 951, height: 669)
        fold.update(BrowserWindow(size: size, folds: true, division: CGRect(x: 455, y: 0, width: 40, height: 669)))
        try await settledElement("Row", in: window)
        XCTAssertFalse(fold.isSpread, "A fold must leave a filtered page in place")
        browsing.query = ""
        try await awaitCondition("the move after the filter cleared") { fold.isSpread }
    }

    /// Panes that fill an open Duo part around its fold. The sheet keeps that gap while it comes back, and they must not.
    func testFullScreenPanesCloseTheGapOnceThePhoneIsOpen() async throws {
        @MainActor final class Phone: ObservableObject {
            @Published var window = BrowserWindow(size: HostedSize.duoInnerLandscape, folds: true)
        }
        struct Panes: View {
            @ObservedObject var phone: Phone
            let fold: PaneFold
            var body: some View {
                FoldedPanes(sheetShows: .list, sheetHasSky: false, close: {}, list: { Text("List") }, page: { Text("Page") })
                    .environment(\.browserWindow, phone.window)
                    .environment(\.paneFold, fold)
                    .onChange(of: phone.window, initial: true) { fold.update(phone.window) }
            }
        }
        let phone = Phone(), fold = PaneFold()
        fold.remember(.init(isExpanded: true))
        let host = try await HostedBrowser(in: self)
        let window = try host.mount(Panes(phone: phone, fold: fold), variant: .init(size: HostedSize.duoInnerLandscape))
        let flat = try await settledElement("Page", in: window).accessibilityFrame.minX
        phone.window.division = CGRect(x: 455, y: 0, width: 40, height: 669)
        try await settledElement("Page", in: window) { $0.accessibilityFrame.minX > flat + 5 }
        phone.window.division = nil
        try await settledElement("Page", in: window) { abs($0.accessibilityFrame.minX - flat) < 1 }
        XCTAssertTrue(fold.isSpread, "Opening the phone must keep the full screen")
    }

    func testHistoryOpensInTheCurrentTimeZoneAfterRestoration() async throws {
        let local = Calendar.current
        let day = local.startOfDay(for: Date(timeIntervalSinceReferenceDate: 720014400))
        let offset = local.timeZone.secondsFromGMT(for: day)
        let shift = offset < 0 ? 4 : -4
        let zone = try XCTUnwrap(TimeZone(secondsFromGMT: offset + shift * 3600))
        let instant = day.addingTimeInterval(shift > 0 ? 22 * 3600 : 2 * 3600)
        let host = try await HostedBrowser(in: self) { fixture in
            let visit = HistoryEntry(title: "Overnight", url: try XCTUnwrap(URL(string: "https://trip.test")),
                                     lastVisitedAt: instant)
            try fixture.write([visit], key: BrowserStore.Keys.history)
        }
        let window = try host.mount(LibraryList(kind: .history) { _ in }.environment(\.timeZone, zone))
        try await control("Overnight,", in: window, prefix: true)
        let heading = instant.formatted(Date.FormatStyle(date: .long, time: .omitted, timeZone: zone))
        XCTAssertNotNil(accessible(heading, in: window), "History must use the new local day, \(heading)")
    }

    func testHistoryFilterTracksVisitsAndUndo() async throws {
        let host = try await HostedBrowser(in: self) { fixture in
            try fixture.write([HistoryEntry(title: "Other", url: try XCTUnwrap(URL(string: "https://other.test")))],
                              key: BrowserStore.Keys.history)
        }
        let browser = host.browser
        let window = try host.mount(.library(.history))
        try await control("Other,", in: window, prefix: true)
        try await press("Filter", in: window)
        let field = try await field(in: window) { $0.isFirstResponder }
        field.insertText("needle")
        try await control("No Results", in: window, prefix: true)
        let visit = HistoryEntry(title: "Saved", url: try XCTUnwrap(URL(string: "https://library.test/needle")))
        browser.profile.history.insert(visit, at: 0)
        try await control("Saved,", in: window, prefix: true)
        XCTAssertNil(accessible("Other,", in: window, prefix: true))
        let day = try XCTUnwrap(HistoryDateRange.days(from: visit.lastVisitedAt, through: visit.lastVisitedAt))
        browser.library.clearHistory(in: day, only: visit.id)
        try await control("No Results", in: window, prefix: true)
        try XCTUnwrap(browser.library.notice).perform(browser.library)
        try await control("Saved,", in: window, prefix: true)
        XCTAssertEqual(field.text, "needle")
    }

    func testClearLatestDayKeepsEarlierHistory() async throws {
        let host = try await HostedBrowser(in: self) { fixture in
            let latest = Date(timeIntervalSinceReferenceDate: 720014400)
            let earlier = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: -3, to: latest))
            try fixture.write([
                HistoryEntry(title: "Latest", url: try XCTUnwrap(URL(string: "https://a.test")), lastVisitedAt: latest),
                HistoryEntry(title: "Earlier", url: try XCTUnwrap(URL(string: "https://b.test")), lastVisitedAt: earlier)
            ], key: BrowserStore.Keys.history)
        }
        let window = try host.mount(.library(.history))
        try await control("Latest,", in: window, prefix: true)
        try await press("Clear history", in: window)
        let cancel = try await settledElement("Cancel", in: window)
        let bar = try await navigationBar("Clear history", in: window)
        XCTAssertLessThan(cancel.accessibilityFrame.midX, bar.convert(bar.bounds, to: nil).midX)
        try await press("Clear Selected Dates", in: window)
        try await answer("Confirm Clear", in: window)
        try await awaitCondition("Only earlier visits remain") {
            self.accessible("Latest,", in: window, prefix: true) == nil &&
                self.accessible("Earlier,", in: window, prefix: true) != nil &&
                host.browser.profile.history.map(\.title) == ["Earlier"]
        }
    }
}
