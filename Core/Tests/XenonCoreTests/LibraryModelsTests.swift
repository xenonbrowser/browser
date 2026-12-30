import Foundation
import Testing
import XCTest
@testable import XenonCore

@Suite("Bookmark and history models")
struct LibraryModelsTests {
    @Test func bookmarkTransferMessagesCountAddedAndSkippedPages() {
        for (added, total, expected) in [
            (0, 0, "Added 0 of 0 bookmarks."),
            (0, 1, "Added 0 of 1 bookmark. 1 was already saved."),
            (1, 1, "Added 1 of 1 bookmark."),
            (1, 3, "Added 1 of 3 bookmarks. 2 were already saved."),
            (2, 3, "Added 2 of 3 bookmarks. 1 was already saved."),
            (3, 3, "Added 3 of 3 bookmarks.")
        ] {
            #expect(BookmarkFile.importMessage(added: added, total: total) == expected)
        }
        #expect(BookmarkFile.exportMessage(count: 0) == "Exported 0 bookmarks.")
        #expect(BookmarkFile.exportMessage(count: 1) == "Exported 1 bookmark.")
        #expect(BookmarkFile.exportMessage(count: 3) == "Exported 3 bookmarks.")
    }

    @Test func historyGroupsAndDeletesTheSameLocalDayAcrossDaylightSaving() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/New_York"))
        let start = try Date("2026-03-08T05:00:00Z", strategy: .iso8601)
        let next = try Date("2026-03-09T04:00:00Z", strategy: .iso8601)
        let url = try #require(URL(string: "https://example.org"))
        var entry = HistoryEntry(title: "A", url: url, lastVisitedAt: next - 1, visitCount: 2)
        entry.includeVisits(from: HistoryEntry(title: "A", url: url, lastVisitedAt: next))
        let groups = HistoryDateRange.grouped([entry], calendar: calendar)
        #expect(groups[start]?.first?.lastVisitedAt == next - 1)
        #expect(groups[next]?.first?.lastVisitedAt == next)
        let range = try #require(HistoryDateRange.days(from: start + 1, through: next - 1, calendar: calendar))
        #expect(range == start..<next)
        #expect(entry.excluding(range)?.days == [next: 1])
    }

    private let storage = TestStorage()

    @Test func importKeepsTheExistingCopyAndAddsMissingFolderAncestors() async throws {
        let existing = Bookmark(title: "Edited", url: URL(string: "https://saved.example/")!)
        var imported = Bookmark(title: "Section", url: URL(string: "https://saved.example/#news")!)
        let parent = [Bookmark.Folder("Saved")]
        imported.path = parent + [Bookmark.Folder("News")]
        let empty = [Bookmark.Folder("Empty")]
        let result = await BookmarkFile.merging([Bookmark(title: "Old", url: existing.url), imported, imported],
                                                folders: [empty], into: [existing], folders: [empty])
        #expect(result.pages == [existing, imported])
        #expect(result.folders == [empty, parent, imported.path])
        try FileManager.default.createDirectory(at: storage.directory, withIntermediateDirectories: true)
        let file = storage.directory.appending(path: "bookmarks.html")
        let data = await BookmarkFile.export(result.pages, folders: result.folders)
        try data.write(to: file)
        let read = try await BookmarkFile.load(file)
        #expect(read.pages.map(\.title) == ["Edited", "Section"])
        #expect(read.pages.last?.path == imported.path)
        #expect(read.folders.contains(empty))
    }

    @Test func bookmarkCodableRoundTrip() throws {
        let bookmark = Bookmark(
            id: UUID(uuidString: "71C65FC9-E35B-4250-BDE4-8B9B7C3D9FB4")!,
            title: "Xenon Browser",
            url: URL(string: "https://example.com/")!,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let decoded = try JSONDecoder().decode(
            Bookmark.self,
            from: JSONEncoder().encode(bookmark)
        )
        #expect(decoded == bookmark)
    }

    @Test func visitsDuringRestorationKeepEarlierRemovableDays() {
        let page = URL(string: "https://visits.example/")!
        let first = Date(timeIntervalSince1970: 1_700_000_000)
        let latest = Date(timeIntervalSince1970: 1_701_000_000)
        var entry = HistoryEntry(title: "Original", url: page, lastVisitedAt: first, visitCount: 3)
        entry.includeVisits(from: HistoryEntry(title: "New", url: page, lastVisitedAt: latest, visitCount: 2))
        #expect(entry.title == "New")
        #expect(entry.visitCount == 5)
        #expect(entry.excluding(first..<latest)?.visitCount == 2)
        #expect(entry.excluding(latest..<Date.distantFuture)?.lastVisitedAt == first)
        entry.includeVisits(from: HistoryEntry(title: "Late", url: page, lastVisitedAt: first))
        #expect(entry.lastVisitedAt == latest)
        #expect(entry.days == [first: 4, latest: 2])
    }

    @Test func revisitingAnEarlierTimestampKeepsAllVisits() throws {
        let first = Date(timeIntervalSince1970: 1_700_000_000)
        let next = try #require(Calendar.current.date(byAdding: .day, value: 1, to: first))
        var entry = HistoryEntry(title: "A", url: URL(string: "https://example.org")!,
                                 lastVisitedAt: first, visitCount: 3)
        entry.recordVisit(at: next)
        entry.recordVisit(at: first)
        #expect(entry.days == [first: 4, next: 1])
        #expect(entry.excluding(next..<Date.distantFuture)?.visitCount == 4)
    }

    @Test func aVisitTakenBackLeavesTheEarlierOnesWhereTheyWere() throws {
        let page = try #require(URL(string: "https://a.test/")), other = try #require(URL(string: "https://b.test/"))
        let first = Date(timeIntervalSince1970: 1_700_000_000)
        let next = try #require(Calendar.current.date(byAdding: .day, value: 1, to: first))
        let saved = [HistoryEntry(title: "B", url: other, lastVisitedAt: first + 60),
                     HistoryEntry(title: "A", url: page, lastVisitedAt: first, visitCount: 2)]
        var history = HistoryIndex(saved)
        history.record(HistoryEntry(title: "a.test", url: page, lastVisitedAt: next))
        #expect(history.title(of: page) == "A", "A page that has no title yet keeps the one it had")
        #expect(history.entries.map(\.url) == [page, other])
        history.retitle(page, "New")
        let newest = history.withdrawVisit(to: page, since: next)
        #expect(newest)
        #expect(history.entries.map(\.title) == ["B", "New"])
        #expect(history.entries.last?.days == [first: 2])
        let older = history.withdrawVisit(to: page, since: next)
        #expect(!older, "Older visits stay once the new one is gone")
        #expect(history.entries.last?.days == [first: 2])
        _ = history.withdrawVisit(to: page, since: first)
        #expect(history.entries.last?.days == [first: 1])
        _ = history.withdrawVisit(to: page, since: first)
        #expect(history.entries == [saved[0]])
    }

    @Test func historyEntryClampsInitialVisitCount() {
        let entry = HistoryEntry(
            title: "Example",
            url: URL(string: "https://example.com/")!,
            visitCount: -4
        )
        #expect(entry.visitCount == 1)
    }

    @Test func recordingVisitUpdatesCountDateAndNonemptyTitle() {
        let firstDate = Date(timeIntervalSince1970: 100)
        let secondDate = Date(timeIntervalSince1970: 200)
        var entry = HistoryEntry(
            title: "Old",
            url: URL(string: "https://example.com/")!,
            lastVisitedAt: firstDate
        )

        entry.recordVisit(at: secondDate, title: "New")
        #expect(entry.visitCount == 2)
        #expect(entry.lastVisitedAt == secondDate)
        #expect(entry.title == "New")

        entry.recordVisit(at: Date(timeIntervalSince1970: 300), title: "")
        #expect(entry.visitCount == 3)
        #expect(entry.title == "New")
    }

    @Test func historyEntryCodableRoundTrip() throws {
        let history = HistoryEntry(
            id: UUID(uuidString: "EE069EA7-4BE7-4819-A38F-952F66F21DB2")!,
            title: "Example",
            url: URL(string: "https://example.com/page")!,
            lastVisitedAt: Date(timeIntervalSince1970: 500),
            visitCount: 7
        )
        let decoded = try JSONDecoder().decode(
            HistoryEntry.self,
            from: JSONEncoder().encode(history)
        )
        #expect(decoded == history)

        var visited = decoded
        let calendar = Calendar.current
        let start = calendar.startOfDay(for: history.lastVisitedAt)
        let next = try #require(calendar.date(byAdding: .day, value: 1, to: start))
        let end = try #require(calendar.date(byAdding: .day, value: 2, to: start))
        visited.recordVisit(at: next)
        visited.recordVisit(at: end.addingTimeInterval(-1))
        visited.recordVisit(at: end)
        let restored = try JSONDecoder().decode(HistoryEntry.self, from: JSONEncoder().encode(visited))
        let kept = try #require(restored.excluding(next..<end))
        #expect(kept.visitCount == 8)
        #expect(kept.days == [history.lastVisitedAt: 7, end: 1])
    }

    @Test func bookmarkFileKeepsTitlesAndLinksBothWays() {
        let saved = [Bookmark(title: "Tom & \"Jerry\" <3", url: URL(string: "https://example.com/it's-a-page?a=1&b=2")!),
                     Bookmark(title: "Swift", url: URL(string: "https://swift.org/")!)]
        let read = BookmarkFile.read(BookmarkFile.html(for: saved)).pages
        #expect(read.map(\.title) == saved.map(\.title))
        #expect(read.map(\.url) == saved.map(\.url))
        // Another browser's file: links that are not web pages are left out.
        let foreign = """
        <DL><p><DT><H3>Reader&apos;s</H3><DL><p>
        <DT><A HREF="https://a.test/?a=1&#38;b=2" ADD_DATE="1700000000" ICON="data:x">A&#39;s &#x27;notes&#x27; &#128218; &amp;#39;</A>
        <DT><a href="javascript:void(0)">Bookmarklet</a>
        <DT><A HREF="https://c.test/">&#xD800; &#1114112; &#xZZ; &#38;lt;</A>
        </DL><p><DT><A HREF='http://b.test/'></A></DL>
        """
        let pages = BookmarkFile.read(foreign).pages
        #expect(pages.map(\.title) == ["A's 'notes' 📚 &#39;", "&#xD800; &#1114112; &#xZZ; &lt;", "b.test"])
        #expect(pages.first?.url.absoluteString == "https://a.test/?a=1&b=2")
        #expect(pages.first?.path == [Bookmark.Folder("Reader's")])
    }

    @Test func nestedFoldersSurviveAnotherBrowsersFileAndRepeatedRoundTrips() {
        let tree = """
        <DL><p>
            <DT><H3>Work &amp; play</H3>
            <DL><p>
                <DT><A HREF="https://a.test/#one">Notes</A>
                <DT><H3>Notes</H3>
                <DL><p>
                    <DT><A HREF="https://a.test/#two">Notes</A>
                </DL><p>
                <DT><A HREF="https://b.test/">B</A>
            </DL><p>
            <DT><H3>Work &amp; play</H3>
            <DL><p>
                <DT><A HREF="https://c.test/">C</A>
            </DL><p>
        </DL><p>
        """
        let first = BookmarkFile.html(for: BookmarkFile.read(tree).pages)
        let rows = first.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        let expected = tree.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        #expect(Array(rows.drop(while: { $0 != "<DL><p>" })) == expected)
        #expect(BookmarkFile.html(for: BookmarkFile.read(first).pages) == first)
    }

    @Test func aFavoriteKeptBeforeIconsCouldBeChosenStillLoads() throws {
        let id = UUID()
        let old = #"[{"id":"\#(id.uuidString)","title":"News","address":"news.example"}]"#
        #expect(try JSONDecoder().decode([QuickLink].self, from: Data(old.utf8))
                == [QuickLink(id: id, title: "News", address: "news.example")])
        // An icon chosen for one is kept with it.
        let chosen = [QuickLink(title: "A", address: "a.example", icon: .mark("🦊", colour: 3)),
                      QuickLink(title: "B", address: "b.example", icon: .picture(Data([1, 2, 3])))]
        #expect(try JSONDecoder().decode([QuickLink].self, from: JSONEncoder().encode(chosen)) == chosen)
    }

    @Test func closingATabHandsOverInsideItsOwnSet() {
        let group = UUID()
        let regular = TabSet(isPrivate: false, group: nil)
        let grouped = TabSet(isPrivate: false, group: group)
        let secret = TabSet(isPrivate: true, group: group)
        let sets = [regular, grouped, secret, regular, grouped]
        #expect(TabSet.successor(closing: 0, in: sets) == 3)
        #expect(TabSet.successor(closing: 4, in: sets) == 1)
        // The last tab of a set has no successor, and a private tab belongs to no group.
        #expect(TabSet.successor(closing: 2, in: sets) == nil)
        #expect(secret == TabSet(isPrivate: true, group: nil))
    }
}

@MainActor
final class SnapshotOrderingTests: XCTestCase {
    /// Hold the actual encoder, not its caller. The main actor must be free to supersede the batch.
    private struct HeldValue: Encodable, Sendable {
        let started: XCTestExpectation
        let release: DispatchSemaphore

        func encode(to encoder: Encoder) throws {
            XCTAssertFalse(Thread.isMainThread)
            started.fulfill()
            guard release.wait(timeout: .now() + 15) == .success else {
                XCTFail("A pending save blocked its own replacement")
                throw CancellationError()
            }
            var container = encoder.singleValueContainer()
            try container.encode("obsolete")
        }
    }

    func testFinishWaitsForChainedPicturesAndTheirMetadata() async throws {
        let defaults = makeIsolatedDefaults()
        let snapshots = BrowserSnapshots(defaults: defaults)
        snapshots.updatePicture {
            // The main actor enters finish before this callback can queue the replacement.
            await snapshots.updatePicture {
                await snapshots.save("replacement", key: "preview")
            }
        }
        await snapshots.finish()
        let saved = defaults.data(forKey: "preview")
        await snapshots.finish() // Drain any late work even on the failing baseline.
        XCTAssertEqual(try JSONDecoder().decode(String.self, from: XCTUnwrap(saved)), "replacement")
    }

    func testLibraryFlushTakesOnlyTheLatestValuesAndOrdersErasureAfterEncoding() async throws {
        let writer = BrowserSnapshots(defaults: makeIsolatedDefaults(), supportDirectory: makeTemporaryDirectory())
        let started = expectation(description: "History encoding started")
        let release = DispatchSemaphore(value: 0)
        writer.saveLibrary(key: "history") { HeldValue(started: started, release: release) }
        writer.flushLibrary()
        await fulfillment(of: [started], timeout: 15)
        writer.removeLibrary("history")
        writer.saveLibrary(key: "bookmarks") {
            XCTFail("An obsolete collection was requested")
            return ["old"]
        }
        writer.saveLibrary(key: "bookmarks") { ["latest"] }
        release.signal()
        await writer.finish(includingPictures: false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: writer.libraryFile("history").path))
        let data = try Data(contentsOf: writer.libraryFile("bookmarks"))
        XCTAssertEqual(try JSONDecoder().decode([String].self, from: data), ["latest"])
    }

    func testClearAndReplacementWinWhileAnOlderBatchIsEncoding() async throws {
        let defaults = makeIsolatedDefaults()
        let writer = BrowserSnapshots(defaults: defaults)
        let started = expectation(description: "The old batch entered its encoder")
        let release = DispatchSemaphore(value: 0)
        writer.save(HeldValue(started: started, release: release), key: "session")
        writer.save("old image", key: "preview")
        await fulfillment(of: [started], timeout: 15)
        writer.save("intermediate", key: "session")
        writer.save("latest", key: "session")
        writer.remove("preview")
        release.signal()
        await writer.finish()
        let data = try XCTUnwrap(defaults.data(forKey: "session"))
        XCTAssertEqual(try JSONDecoder().decode(String.self, from: data), "latest")
        XCTAssertNil(defaults.data(forKey: "preview"))
    }
}
