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
        totals.eraseSites(in: dates[2]..<Date.distantFuture, matching: .host("example.com"))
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

#if XENON_FEATURE_REPORT_SYNC
extension BrowsingTotalsTests {
    @Test func twoDevicesCombineEarlierDays() async throws {
        let cloud = TestZone(), keys = InMemoryFeedbackReceiptStore()
        let a = BrowsingTotals(directory: directory.appending(path: "a"))
        let b = BrowsingTotals(directory: directory.appending(path: "b"))
        let date = try moment("2026-01-10T15:00:00Z")
        for client in [a, b] {
            client.add(.page(host: "private.example"), at: date, in: zone)
            client.add(.version("1.2"), at: date, in: zone)
            client.add(.tab(open: client === a ? 8 : 4), at: date, in: zone)
            await client.finish()
        }
        try await a.synchronize(using: cloud, keys: keys)
        try await b.synchronize(using: cloud, keys: keys)
        try await a.synchronize(using: cloud, keys: keys)
        for client in [a, b] {
            let summary = await client.summary()
            #expect(summary.pages == 2)
            #expect(summary.days == 1 && summary.tabs == 2)
            let day = await client.combinedDays()["2026-01-10"]
            #expect(day?.counts["mostTabs"] == 8)
            #expect(day?.counts["version.1.2"] == 1)
            #expect(day?.sites == ["private.example": 2])
        }
        let entries = await cloud.records
        #expect(entries.count == 2)
        for (name, entry) in entries {
            #expect(name.count == 64 && name.allSatisfy(\.isHexDigit))
            #expect(!String(decoding: entry.bytes, as: UTF8.self).contains("private.example"))
        }
    }

    @Test func restoringTheSameBackupTwiceKeepsOneCopyOfEachMonth() async throws {
        let cloud = TestZone(), keys = InMemoryFeedbackReceiptStore()
        let original = directory.appending(path: "a")
        let a = BrowsingTotals(directory: original)
        a.add(.page(host: "old.example"))
        try await a.synchronize(using: cloud, keys: keys)
        for name in ["b", "c"] {
            let copy = directory.appending(path: name)
            try FileManager.default.copyItem(at: original, to: copy)
            try FileManager.default.removeItem(at: copy.appending(path: "recorder"))
            try FileManager.default.copyItem(at: directory.appending(path: "a.transfer"),
                                             to: directory.appending(path: name + ".transfer"))
            let restored = BrowsingTotals(directory: copy)
            restored.add(.page(host: "new.example"))
            try await restored.synchronize(using: cloud, keys: keys)
            #expect(await restored.summary().pages == (name == "b" ? 2 : 3))
        }
        try await a.synchronize(using: cloud, keys: keys)
        #expect(await a.summary().pages == 3)
        #expect(await cloud.records.count == 3)
    }

    @Test func offlineErasuresReachUnseenMonthsAndSurviveReplay() async throws {
        let cloud = TestZone(), keys = InMemoryFeedbackReceiptStore()
        let list = AdultSiteList(upstream: "adult.example")
        let a = BrowsingTotals(directory: directory.appending(path: "a"))
        let b = BrowsingTotals(directory: directory.appending(path: "b"))
        let date = try moment("2026-01-10T15:00:00Z")
        let later = try moment("2026-02-10T15:00:00Z")
        for host in ["one.example", "two.exclude.example", "test.xxx", "adult.example", "kept.example"] {
            b.add(.page(host: host), at: date, in: zone)
        }
        b.add(.page(host: "kept.example"), at: later, in: zone)
        try await b.synchronize(using: cloud, keys: keys, adultSites: list)
        let first = await cloud.records
        a.eraseSites(in: date..<date.addingTimeInterval(1), matching: .host("one.example"))
        a.eraseSites(matching: .domains(["exclude.example"]))
        a.eraseSites(matching: .adult)
        a.eraseSites(in: later..<later.addingTimeInterval(1))
        await a.finish()
        let resumed = BrowsingTotals(directory: directory.appending(path: "a"))
        try await resumed.synchronize(using: cloud, keys: keys, adultSites: list)
        try await b.synchronize(using: cloud, keys: keys, adultSites: list)
        for record in first.values { try await cloud.replay(record) }
        try await resumed.synchronize(using: cloud, keys: keys, adultSites: list)
        for client in [resumed, b] {
            let days = await client.combinedDays()
            #expect(days["2026-01-10"]?.sites == ["kept.example": 1])
            #expect(days["2026-02-10"]?.sites == [:])
            #expect(await client.summary().pages == 6)
        }
        b.eraseSites()
        b.add(.page(host: "after.example"), at: date, in: zone)
        try await b.synchronize(using: cloud, keys: keys, adultSites: list)
        try await resumed.synchronize(using: cloud, keys: keys, adultSites: list)
        #expect(await resumed.combinedDays()["2026-01-10"]?.sites == ["after.example": 1])
    }

    @Test func pendingClearSurvivesAnUnwritablePlanAndPreferenceRefresh() async throws {
        let cloud = TestZone(), keys = InMemoryFeedbackReceiptStore()
        let a = BrowsingTotals(directory: directory.appending(path: "a"))
        let b = BrowsingTotals(directory: directory.appending(path: "b"))
        b.add(.page(host: "forgotten.example"))
        try await b.synchronize(using: cloud, keys: keys)
        try await a.synchronize(using: cloud, keys: keys)
        #expect(await a.combinedDays().values.first?.sites == ["forgotten.example": 1])
        let reads = await cloud.reads
        do {
            let fm = FileManager.default
            try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
            defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path) }
            a.eraseSites()
            a.setCloudEnabled(true)
            await #expect(throws: CocoaError.self) { try await a.synchronize(using: cloud, keys: keys) }
            #expect(await cloud.reads == reads)
        }
        try await a.synchronize(using: cloud, keys: keys)
        try await b.synchronize(using: cloud, keys: keys)
        #expect(await b.combinedDays().values.first?.sites == [:], "A failed plan write must not lose the clear")
    }

    @Test func adultClearNeedsTheCompleteListBeforeAcknowledgement() async throws {
        let totals = BrowsingTotals(directory: directory.appending(path: "a"))
        let date = try moment("2026-01-10T15:00:00Z")
        totals.add(.page(host: "listed.example"), at: date, in: zone)
        totals.add(.page(host: "allowed.example"), at: date, in: zone)
        totals.eraseSites(matching: .adult)
        await totals.finish()
        let saved = try JSONDecoder().decode(BrowsingTotals.Transfer.Plan.self,
                                             from: Data(contentsOf: directory.appending(path: "a.transfer")))
        let rule = try #require(saved.pending.first)
        var month = await totals.combinedDays()
        _ = rule.apply(to: &month, adult: nil)
        _ = rule.apply(to: &month, adult: AdultSiteList(upstream: "listed.example"))
        #expect(month.values.first?.sites == ["allowed.example": 1], "The full matcher must still erase listed hosts")
    }

    @Test func accountAndTransportFailuresKeepNewCountsLocal() async throws {
        let cloud = TestZone(), keys = InMemoryFeedbackReceiptStore()
        let a = BrowsingTotals(directory: directory.appending(path: "a"))
        let b = BrowsingTotals(directory: directory.appending(path: "b"))
        b.add(.page(host: "other.example"))
        try await b.synchronize(using: cloud, keys: keys)
        a.add(.page(host: "local.example"))
        try await a.synchronize(using: cloud, keys: keys)
        #expect(await a.summary().pages == 2)
        let writes = await cloud.writes
        await cloud.switchTo("")
        await #expect(throws: CloudFailure.unavailable) { try await a.synchronize(using: cloud, keys: keys) }
        #expect(await a.summary().pages == 1)
        await cloud.switchTo("other")
        let restored = BrowsingTotals(directory: directory.appending(path: "a"))
        restored.add(.page(host: "later.example"))
        let reads = await cloud.reads
        await #expect(throws: CloudFailure.changed) { try await restored.synchronize(using: cloud, keys: keys) }
        #expect(await cloud.reads == reads)
        await cloud.switchTo("first")
        await cloud.failNext(.unavailable)
        await #expect(throws: CloudFailure.unavailable) { try await restored.synchronize(using: cloud, keys: keys) }
        #expect(await restored.summary().pages == 2)
        #expect(await cloud.writes == writes)
        try await restored.synchronize(using: cloud, keys: keys)
        #expect(await restored.summary().pages == 3)
    }

    @Test func optingOutKeepsLocalCountsAndRetriesRemovalAfterRestart() async throws {
        let cloud = TestZone(), keys = InMemoryFeedbackReceiptStore()
        let a = BrowsingTotals(directory: directory.appending(path: "a"))
        let b = BrowsingTotals(directory: directory.appending(path: "b"))
        a.add(.page(host: "local.example"))
        b.add(.page(host: "remote.example"))
        try await a.synchronize(using: cloud, keys: keys)
        try await b.synchronize(using: cloud, keys: keys)
        a.setCloudEnabled(false)
        a.add(.page(host: "offline.example"))
        try await a.synchronize(using: cloud, keys: keys)
        try await b.synchronize(using: cloud, keys: keys)
        #expect(await b.summary().pages == 2)
        a.setCloudEnabled(false, remove: true)
        await cloud.failNext(.unavailable)
        await #expect(throws: CloudFailure.unavailable) { try await a.synchronize(using: cloud, keys: keys) }
        let retry = BrowsingTotals(directory: directory.appending(path: "a"))
        retry.setCloudEnabled(false)
        try await retry.synchronize(using: cloud, keys: keys)
        #expect(await retry.summary().pages == 2)
        try await b.synchronize(using: cloud, keys: keys)
        #expect(await b.summary().pages == 1)
        retry.setCloudEnabled(true)
        try await retry.synchronize(using: cloud, keys: keys)
        try await b.synchronize(using: cloud, keys: keys)
        #expect(await b.summary().pages == 3)
        let stale = await cloud.records
        retry.eraseAll()
        try await retry.synchronize(using: cloud, keys: keys)
        try await b.synchronize(using: cloud, keys: keys)
        #expect(await retry.summary().pages == 0)
        #expect(await b.summary().pages == 1)
        for record in stale.values { try await cloud.replay(record) }
        try await b.synchronize(using: cloud, keys: keys)
        #expect(await b.summary().pages == 1, "Replaying retired months must not restore an erased recorder")
    }
}
#endif
