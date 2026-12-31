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
        totals.eraseSites(matching: .host("one.example"))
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
    @Test func failureHostsStayLocalAndRespectAnotherDevicesClear() async throws {
        let cloud = TestZone(), keys = InMemoryFeedbackReceiptStore()
        let a = BrowsingTotals(directory: directory.appending(path: "a"))
        let b = BrowsingTotals(directory: directory.appending(path: "b"))
        let date = try moment("2026-01-10T15:00:00Z")
        for _ in 0..<3 { a.add(.pageFailed(.offline, host: "failure.example"), at: date, in: zone) }
        try await a.synchronize(using: cloud, keys: keys)
        try await b.synchronize(using: cloud, keys: keys)
        let day = try #require(await b.combinedDays()["2026-01-10"])
        #expect(day.counts["failed.offline"] == 3)
        #expect(day.failuresBySite == nil, "Troubleshooting hosts must never transfer")
        #expect(await b.findings(version: "1", at: date, in: zone).isEmpty)
        #expect(await a.combinedDays()["2026-01-10"]?.failuresBySite?["failure.example"]?["offline"] == 3)
        b.eraseSites(matching: .host("failure.example"))
        try await b.synchronize(using: cloud, keys: keys)
        try await a.synchronize(using: cloud, keys: keys)
        let cleared = try #require(await a.combinedDays()["2026-01-10"])
        #expect(cleared.failuresBySite?["failure.example"] == nil, "A remote clear includes failure-only hosts")
        #expect(cleared.counts["failed.offline"] == 3)
    }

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

    @Test func repeatedClearsFitOneEncryptedMonth() async throws {
        let cloud = TestZone(), keys = InMemoryFeedbackReceiptStore()
        let a = BrowsingTotals(directory: directory.appending(path: "a"))
        let b = BrowsingTotals(directory: directory.appending(path: "b"))
        let start = try moment("2020-01-01T15:00:00Z")
        for day in 0..<31 {
            a.add(.page(host: "old.example"), at: start.addingTimeInterval(Double(day) * 86_400), in: zone)
        }
        try await a.synchronize(using: cloud, keys: keys)
        let stale = try #require(await cloud.records.values.first)

        // Resume the offline outbox in one pass, without rewriting the plan 500 times.
        var plan = BrowsingTotals.Transfer.Plan()
        plan.pending = try (0..<500).map { _ in try #require(BrowsingTotals.Transfer.Removal(.all, range: nil)) }
        try JSONEncoder().encode(plan).write(to: directory.appending(path: "b.transfer"))
        try await b.synchronize(using: cloud, keys: keys)
        try await a.synchronize(using: cloud, keys: keys)
        let records = await cloud.records
        #expect(records.count == 501)
        let size = try #require(records[stale.name]).bytes.count
        print("Encrypted month after 500 clears: \(size) bytes")
        #expect(size < 1_000_000)

        try await cloud.replay(stale)
        try await b.synchronize(using: cloud, keys: keys)
        let replayed = await b.combinedDays()
        #expect(replayed.count == 31)
        #expect(replayed.values.allSatisfy { $0.sites.isEmpty })
        a.add(.page(host: "fresh.example"), at: start.addingTimeInterval(1), in: zone)
        try await a.synchronize(using: cloud, keys: keys)
        try await b.synchronize(using: cloud, keys: keys)
        let updated = await b.combinedDays()
        #expect(updated["2020-01-01"]?.sites == ["fresh.example": 1])
        #expect(updated.values.flatMap(\.sites.keys) == ["fresh.example"])
        #expect(await b.summary().pages == 32)
    }

    @Test func legacyDayClearsSurviveTheNextMonthUpload() async throws {
        let cloud = TestZone(), keys = InMemoryFeedbackReceiptStore()
        let a = BrowsingTotals(directory: directory.appending(path: "a"))
        let b = BrowsingTotals(directory: directory.appending(path: "b"))
        let start = try moment("2020-01-01T15:00:00Z")
        let end = start.addingTimeInterval(30 * 86_400)
        a.add(.page(host: "kept.example"), at: start, in: zone)
        a.add(.page(host: "old.example"), at: end, in: zone)
        a.eraseSites(in: end..<end.addingTimeInterval(1))
        a.add(.page(host: "fresh.example"), at: end.addingTimeInterval(1), in: zone)
        try await a.synchronize(using: cloud, keys: keys)

        // Earlier writers sent the local day dictionary, including its per-day UUID arrays.
        let file = try #require(a.months().first)
        let path = BrowsingTotals.identity(file)
        let plan = try JSONDecoder().decode(BrowsingTotals.Transfer.Plan.self,
                                            from: Data(contentsOf: directory.appending(path: "a.transfer")))
        let legacy = try JSONSerialization.data(withJSONObject: [
            "path": path, "generation": plan.generation.uuidString,
            "days": JSONSerialization.jsonObject(with: Data(contentsOf: file))
        ])
        let writer = EncryptedCloudStore(zone: cloud, keys: keys, collection: "totals.original",
                                         directory: directory.appending(path: "legacy"))
        let remote = try await writer.pull(scope: writer.currentScope()) {}
        let name = await writer.name(plan.generation.uuidString + "/" + path)
        try await writer.push([name: .live(legacy)], against: remote, rotate: false)
        try await b.synchronize(using: cloud, keys: keys)
        let restored = await b.combinedDays()
        #expect(restored["2020-01-31"]?.sites == ["fresh.example": 1])
        #expect(restored["2020-01-01"]?.cleared == nil)

        a.add(.page(host: "new.example"), at: start.addingTimeInterval(86_400), in: zone)
        try await a.synchronize(using: cloud, keys: keys)
        try await b.synchronize(using: cloud, keys: keys)
        let updated = await b.combinedDays()
        #expect(updated["2020-01-02"]?.sites == ["new.example": 1])
        #expect(updated["2020-01-31"] == restored["2020-01-31"])
        #expect(updated["2020-01-01"] == restored["2020-01-01"])
        #expect(await cloud.records.count == 2)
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
