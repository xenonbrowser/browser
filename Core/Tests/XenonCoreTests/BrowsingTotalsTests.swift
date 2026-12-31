import Foundation
import Testing
@testable import XenonCore

@Suite("Browsing totals")
struct BrowsingTotalsTests {
    private let storage = TestStorage()
    private let zone = TimeZone(identifier: "America/New_York")!
    private var directory: URL { storage.directory }

    private func moment(_ text: String) throws -> Date { try Date(text, strategy: .iso8601) }

    private func files() -> [URL] {
        let all = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil)?.allObjects as? [URL]
        return (all ?? []).filter { $0.pathExtension == "json" }.sorted { $0.path < $1.path }
    }

    private func days() throws -> [String: BrowsingTotals.Day] {
        try files().reduce(into: [:]) { days, file in
            days.merge(try JSONDecoder().decode([String: BrowsingTotals.Day].self, from: Data(contentsOf: file))) { $1 }
        }
    }

    @Test func troubleshootingGroupsOnlyRecentRepeatedFailures() async throws {
        let totals = BrowsingTotals(directory: directory)
        let today = try moment("2027-02-01T15:00:00Z")
        let lastMonth = try moment("2027-01-26T15:00:00Z")
        let stale = try moment("2027-01-25T15:00:00Z")
        func count(_ event: BrowsingTotals.Event, on date: Date) { totals.add(event, at: date, in: zone) }
        func findings() async -> [BrowsingTotals.Finding] {
            await totals.findings(version: "2", at: today, in: zone)
        }
        #expect(await findings().isEmpty)
        for _ in 0..<5 { count(.pageFailed(.crashed), on: stale) }
        count(.page(host: "example.org", 40), on: lastMonth)
        count(.search(engine: "Example"), on: today)
        #expect(await findings().isEmpty)
        count(.pageFailed(.offline), on: lastMonth)
        count(.pageFailed(.timedOut), on: today)
        count(.pageFailed(.offline), on: today)
        for _ in 0..<3 { count(.pageFailed(.crashed), on: today) }
        #expect(await findings() == [
            .failures(.crashed, 3, sites: [.init(host: nil, count: 3)]),
            .failures(.offline, 2, sites: [.init(host: nil, count: 2)]),
            .failures(.timedOut, 1, sites: [.init(host: nil, count: 1)])
        ])
        count(.page(host: "example.org", 1_000), on: today)
        #expect(await findings().isEmpty, "A handful of failures among many visits is not a pattern")
    }

    @Test(arguments: [(20, 20, 0, true), (19, 20, 0, false), (20, 19, 0, false), (20, 40, 2, false)])
    func troubleshootingComparesRatesOnlyWithEnoughPages(before: Int, after: Int, earlierFailures: Int,
                                                        expectsRise: Bool) async throws {
        let totals = BrowsingTotals(directory: directory)
        let first = try moment("2027-01-31T15:00:00Z")
        let change = try moment("2027-02-01T15:00:00Z")
        let today = try moment("2027-02-02T15:00:00Z")
        func record(_ version: String, pages: Int, failures: Int, on date: Date) {
            totals.add(.version(version), at: date, in: zone)
            totals.add(.page(host: "example.org", pages), at: date, in: zone)
            for _ in 0..<failures { totals.add(.pageFailed(.offline), at: date, in: zone) }
        }
        record("1", pages: before, failures: earlierFailures, on: first)
        // The update day cannot supply missing pages to either version.
        record("1", pages: 10, failures: 0, on: change)
        record("2", pages: 10, failures: 0, on: change)
        record("2", pages: after, failures: 4, on: today)
        let findings = await totals.findings(version: "2", at: today, in: zone)
        #expect(findings.contains(.moreFailuresSinceUpdate) == expectsRise)
        let total = 4 + earlierFailures
        #expect(findings.last == .failures(.offline, total, sites: [.init(host: nil, count: total)]))
    }

    @Test func troubleshootingKeepsSitesSeparate() async throws {
        let totals = BrowsingTotals(directory: directory)
        let today = try moment("2027-02-01T15:00:00Z")
        let yesterday = try moment("2027-01-31T15:00:00Z")
        // The first record predates site attribution. Its visits must not inherit its crashes.
        totals.add(.page(host: "busy.example", 1_000), at: yesterday, in: zone)
        for _ in 0..<4 { totals.add(.pageFailed(.crashed), at: yesterday, in: zone) }
        await totals.finish()
        let folder = try #require(files().first).deletingLastPathComponent()
        let instant = today.timeIntervalSinceReferenceDate
        let saved = """
        {"2027-02-01":{"first":\(instant),"last":\(instant),"counts":{"failed.crashed":7},"sites":{},
          "failuresBySite":{"one.example":{"crashed":4},"two.example":{"crashed":3}}}}
        """
        try Data(saved.utf8).write(to: folder.appending(path: "2027-02.json"))
        func findings() async -> [BrowsingTotals.Finding] {
            await totals.findings(version: "2", at: today, in: zone)
        }
        #expect(await findings() == [.failures(.crashed, 11, sites: [
            .init(host: "one.example", count: 4), .init(host: "two.example", count: 3), .init(host: nil, count: 4)
        ])])
        totals.eraseSites { $0 == "one.example" }
        #expect(await findings() == [.failures(.crashed, 11, sites: [
            .init(host: "two.example", count: 3), .init(host: nil, count: 8)
        ])])
        totals.eraseSites()
        #expect(await findings().isEmpty)
    }

    @Test func eachDayKeepsItsOwnCountsAcrossLaunches() async throws {
        // Late evening in New York is already the next month in UTC.
        let evening = try moment("2027-02-01T03:30:00Z"), morning = try moment("2027-02-01T14:00:00Z")
        var totals = BrowsingTotals(directory: directory)
        totals.add(.page(host: "example.com"), at: evening, in: zone)
        totals.add(.tab(open: 7), at: evening, in: zone)
        totals.add(.time(seconds: 10), at: evening, in: zone)
        await totals.finish()

        totals = BrowsingTotals(directory: directory)
        for event: BrowsingTotals.Event in [.page(host: "example.com"), .page(host: "other.example"), .tab(open: 3), .time(seconds: 10),
                                            .search(engine: "Kagi"), .action("reader"), .bang("w"), .version("2.0.0"), .version("2.0.0"),
                                            .pageFailed(.offline), .tally(.downloads),
                                            .tally(.pointsScrolled, 900)] {
            totals.add(event, at: evening, in: zone)
        }
        totals.add(.page(host: "example.com"), at: morning, in: zone)
        // A visit taken back leaves no trace of its site.
        totals.add(.page(host: "redirect.example"), at: morning, in: zone)
        totals.add(.page(host: "redirect.example", -1), at: morning, in: zone)
        await totals.finish()

        let summary = await totals.summary()
        #expect(summary.first == evening)
        #expect(summary.days == 2 && summary.pages == 4 && summary.tabs == 2)
        let days = try days()
        #expect(files().map(\.lastPathComponent) == ["2027-01.json", "2027-02.json"])
        #expect(days["2027-01-31"]?.counts == ["pages": 3, "tabs": 2, "mostTabs": 7, "seconds.22": 20, "search.Kagi": 1,
                                               "action.reader": 1, "bang.w": 1, "version.2.0.0": 1, "failed.offline": 1, "downloads": 1,
                                               "pointsScrolled": 900])
        #expect(days["2027-01-31"]?.sites == ["example.com": 2, "other.example": 1])
        #expect(days["2027-02-01"]?.sites == ["example.com": 1])
    }

    @Test func erasingSitesInARangeKeepsEveryCountAndTheOtherDays() async throws {
        let totals = BrowsingTotals(directory: directory)
        let dates = try ["2027-01-10T15:00:00Z", "2027-02-10T15:00:00Z", "2027-03-10T15:00:00Z"].map(moment)
        for date in dates {
            totals.add(.page(host: "example.com"), at: date, in: zone)
            totals.add(.page(host: "other.example"), at: date, in: zone)
        }
        totals.eraseSites(in: dates[1]..<dates[1].addingTimeInterval(60))
        totals.eraseSites(in: dates[2]..<Date.distantFuture) { $0 == "example.com" }
        // The month being counted is read again, so an erased name does not return with the next page.
        totals.add(.page(host: "new.example"), at: dates[2], in: zone)
        await totals.finish()
        let days = try days()
        #expect(days["2027-01-10"]?.sites == ["example.com": 1, "other.example": 1])
        #expect(days["2027-02-10"]?.sites == [:])
        #expect(days["2027-03-10"]?.sites == ["other.example": 1, "new.example": 1])
        #expect(days.values.map { $0.counts["pages"] } .sorted { $0! < $1! } == [2, 2, 3])
    }

    @Test func aRestoredBackupKeepsTheEarlierFilesAndStartsItsOwn() async throws {
        let date = try moment("2027-01-10T15:00:00Z")
        let first = BrowsingTotals(directory: directory)
        first.add(.page(host: "example.com"), at: date, in: zone)
        await first.finish()
        let recorder = directory.appending(path: "recorder")
        #expect(try recorder.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        let earlier = try #require(files().first)
        let saved = try Data(contentsOf: earlier)

        try FileManager.default.removeItem(at: recorder)
        let restored = BrowsingTotals(directory: directory)
        restored.add(.page(host: "example.com"), at: date, in: zone)
        await restored.finish()
        let summary = await restored.summary()
        #expect(summary.days == 1 && summary.pages == 2)
        #expect(files().count == 2)
        #expect(try Data(contentsOf: earlier) == saved)

        // Erasing reaches what the earlier device wrote too.
        restored.eraseSites()
        await restored.finish()
        #expect(try days().values.allSatisfy(\.sites.isEmpty))
        restored.eraseAll()
        await restored.finish()
        #expect(await restored.summary().days == 0)
        #expect(!FileManager.default.fileExists(atPath: directory.path))
    }

    @Test func aLockedMonthIsNeverReplaced() async throws {
        let date = try moment("2027-01-10T15:00:00Z")
        let first = BrowsingTotals(directory: directory)
        first.add(.page(host: "example.com"), at: date, in: zone)
        await first.finish()
        let file = try #require(files().first)
        let saved = try Data(contentsOf: file)
        // Unreadable permissions give the same error as a file still protected before the first unlock.
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        let locked = BrowsingTotals(directory: directory)
        locked.add(.page(host: "lost.example"), at: date, in: zone)
        locked.eraseSites()
        await locked.finish()
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        #expect(try Data(contentsOf: file) == saved)
        // The same recorder carries on once the file opens.
        locked.add(.page(host: "example.com"), at: date, in: zone)
        await locked.finish()
        #expect(try days()["2027-01-10"]?.sites == ["example.com": 2])
    }
}
