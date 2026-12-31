#if XENON_FEATURE_REPORT_SYNC
import FeedbackIntakeClient
import Foundation
import XCTest
@testable import XenonCore

extension FeedbackTests {
    @MainActor
    func testForgetOfAnOptedOutCopyNeverRevokesOtherDevices() async throws {
        let disk = ReportFiles(directory: makeTemporaryDirectory())
        try await following([negotiate] + registration + [accepted], directory: disk.directory) { transport, vault, launch in
            let store = await launch()
            try await followSiteReport(store)
            let item = try XCTUnwrap(store.reports?.items.first)
            // Relaunch with a previously shared copy and sync now disabled.
            var history = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: disk.history)) as? [String: Any])
            history["reportSync"] = ["enabled": false, "shared": [item.id.uuidString]]
            try JSONSerialization.data(withJSONObject: history).write(to: disk.history, options: .atomic)
            let local = await launch()
            let reports = try XCTUnwrap(local.reports)
            XCTAssertEqual(reports.items, [item])
            await transport.forgetLast(item, in: reports)
            XCTAssertTrue(reports.items.isEmpty)
            XCTAssertTrue(vault.accounts.isEmpty)
            XCTAssertFalse(transport.requests.contains { $0.url?.lastPathComponent == "revoke" },
                           "Removing an opted-out copy revoked the shared follow")
        }
    }

    @MainActor
    func testReportSyncMigratesOnlyConfirmedContentAndKeepsExpiryLocal() async throws {
        let disk = ReportFiles(directory: makeTemporaryDirectory())
        let beta = TestInstall()
        beta.build = .init(version: "2.0", number: "100", channel: .testflight)
        let store = TestInstall()
        store.build = .init(version: "2.0", number: "100", channel: .store)
        let archived = ReportFiles.alerting.replacingOccurrences(of: #""unviewed": true"#, with: #""unviewed": false"#)
        _ = try disk.writeEarlier([archived, ReportFiles.muted, ReportFiles.untitled].joined(separator: ","))
        try await following([], directory: disk.directory, install: beta) { _, _, launch in
            let first = await launch()
            let a = try XCTUnwrap(first.reports)
            XCTAssertEqual(a.archived.count, 1)
            let disabled = try await a.reportTransfers()
            XCTAssertTrue(disabled.isEmpty)
            try await a.setReportSync(true)
            let changes = try await a.reportTransfers()
            XCTAssertEqual(changes.count, 3)
            let bytes = try JSONEncoder().encode(changes.map(\.record))
            let encoded = String(decoding: bytes, as: UTF8.self)
            for key in ["acknowledgement", "droppedAttachments", "muted", "unviewed", "pendingNotices",
                        "seenNotices", "shownFixes", "buckets", "always", "origin", "revoking"] {
                XCTAssertFalse(encoded.contains("\"\(key)\""))
            }
            let records = try JSONDecoder().decode([ReportTransfer.Record].self, from: bytes)
            try await following([], install: store) { _, _, restore in
                let second = await restore()
                let b = try XCTUnwrap(second.reports)
                do {
                    try await b.receive(changes[0])
                    XCTFail("A new device must opt in before receiving anything")
                } catch FeedbackRefusal.unavailable {}
                try await b.setReportSync(true)
                for record in records + records.reversed() { try await b.receive(.init(record: record)) }
                XCTAssertEqual(b.active.map(\.id), a.items.map(\.id))
                XCTAssertEqual(b.items.map(\.message), ["The button is hidden.", "An idea.", nil])
                XCTAssertEqual(b.items.first?.title, "sensitive.example")
                XCTAssertFalse(b.items.contains { $0.hasUpdate || $0.isMuted })
                XCTAssertFalse(b.always)
                let expiry = Date(timeIntervalSinceReferenceDate: 800000100 + 90 * 86400)
                let item = try XCTUnwrap(b.items.first)
                XCTAssertTrue(item.expired(at: expiry, on: .testflight))
                XCTAssertFalse(item.expired(at: expiry, on: .store))
                try await b.setReportSync(false)
                let relaunched = await restore()
                XCTAssertEqual(relaunched.reports?.items, b.items)
                let afterOptOut = try await relaunched.reports?.reportTransfers()
                XCTAssertEqual(afterOptOut?.count, 0)
            }
        }
    }

    @MainActor
    func testReportSyncRetriesInterruptedImportAndNeverExportsLockedText() async throws {
        let disk = ReportFiles(directory: makeTemporaryDirectory())
        let publisher = TestPublisher()
        try await following([negotiate] + registration + [accepted], directory: disk.directory,
                            publisher: publisher) { transport, _, launch in
            let first = await launch()
            try await followSiteReport(first)
            let a = try XCTUnwrap(first.reports)
            try await a.setReportSync(true)
            try disk.lock()
            defer { try? disk.unlock() }
            do {
                _ = try await a.reportTransfers()
                XCTFail("Cached text must not bypass complete protection")
            } catch FeedbackRefusal.unavailable {}
            let locked = await launch()
            let wake = try XCTUnwrap(locked.reports)
            transport.append([try publisher.page(1, ["ticketCreated"], for: follows(transport))])
            await wake.refresh()
            XCTAssertNil(wake.items.first?.message)
            try disk.unlock()
            let changes = try await wake.reportTransfers()
            let transfer = try XCTUnwrap(changes.first)
            let record = String(decoding: try JSONEncoder().encode(transfer.record), as: UTF8.self)
            XCTAssertFalse(record.contains("checkout"))
            XCTAssertFalse(record.contains(try XCTUnwrap(transfer.revocation)))
            XCTAssertFalse(record.contains(try XCTUnwrap(transfer.reader).base64EncodedString()))
            let target = ReportFiles(directory: makeTemporaryDirectory())
            try await following([], directory: target.directory) { _, keys, restore in
                let second = await restore()
                let b = try XCTUnwrap(second.reports)
                try await b.setReportSync(true)
                var future = transfer
                future.record.version += 1
                do {
                    try await b.receive(future)
                    XCTFail("A future format cannot replace a known record")
                } catch FeedbackRefusal.invalid {}
                // Publish text, then fail the history replacement and start again.
                let backup = target.directory.appending(path: "before")
                try FileManager.default.moveItem(at: target.history, to: backup)
                try FileManager.default.createDirectory(at: target.history, withIntermediateDirectories: false)
                do {
                    try await b.receive(transfer)
                    XCTFail("History was not writable")
                } catch is CocoaError {}
                XCTAssertTrue(keys.accounts.isEmpty)
                try FileManager.default.removeItem(at: target.history)
                try FileManager.default.moveItem(at: backup, to: target.history)
                let restarted = await restore()
                let retry = try XCTUnwrap(restarted.reports)
                XCTAssertTrue(retry.items.isEmpty)
                try await retry.receive(transfer)
                XCTAssertEqual(retry.items.map(\.message), ["The button is hidden."])
                XCTAssertEqual(retry.items.first?.history.map(\.stage), [.ticketCreated])
                XCTAssertFalse(try String(contentsOf: target.history, encoding: .utf8).contains("hidden"))
                XCTAssertEqual(try target.protection(target.text), .complete)
            }
        }
    }

    @MainActor
    func testReportSyncMergesPublisherCorrectionsWithoutReplayingAlerts() async throws {
        let publisher = TestPublisher()
        let alerts = TestAlerts()
        try await following([negotiate] + registration + [accepted], publisher: publisher) { feed, _, launch in
            let first = await launch()
            try await followSiteReport(first)
            let a = try XCTUnwrap(first.reports)
            try await a.setReportSync(true)
            let requests = follows(feed)
            feed.append([try publisher.page(1, ["ticketCreated", "resolved"], for: requests)])
            await a.refresh()
            let changes = try await a.reportTransfers()
            let original = try XCTUnwrap(changes.first)
            try await following([], publisher: publisher, alerts: alerts) { other, keys, restore in
                let second = await restore()
                let b = try XCTUnwrap(second.reports)
                try await b.setReportSync(true)
                try await b.receive(.init(record: original.record))
                XCTAssertEqual(b.archived.count, 1)
                XCTAssertTrue(keys.accounts.isEmpty)
                try await b.receive(.init(record: original.record, reader: original.reader))
                XCTAssertEqual(keys.accounts.count, 1)
                other.append([try publisher.page(2, ["ticketCreated", "resolved", "inProgress"], for: requests)])
                await b.refresh()
                XCTAssertEqual(b.active.map(\.hasUpdate), [true])
                XCTAssertEqual(alerts.added.count, 1)
                let reopened = try await b.reportTransfers()
                let update = try XCTUnwrap(reopened.first)
                let item = try XCTUnwrap(a.items.first)
                await a.markViewed(item)
                _ = await a.setMuted(true, for: item)
                try await a.receive(update)
                try await a.receive(original)
                XCTAssertEqual(a.active.map(\.isMuted), [true])
                XCTAssertFalse(try XCTUnwrap(a.items.first).hasUpdate)
                XCTAssertEqual(a.items.first?.history.last?.stage, .inProgress)
                feed.append([try publisher.page(3, ["ticketCreated"], for: requests)])
                await a.refresh()
                let corrected = try await a.reportTransfers()
                try await b.receive(try XCTUnwrap(corrected.first))
                try await b.receive(update)
                XCTAssertEqual(b.items.first?.history.map(\.stage), [.ticketCreated])
                XCTAssertEqual(b.items.map(\.hasUpdate), [true])
                XCTAssertEqual(keys.accounts.count, 2)
                other.append([try publisher.page(4, ["ticketCreated", "inProgress"], for: requests)])
                await b.refresh()
                XCTAssertEqual(alerts.added.count, 1, "Previously seen stages must not alert again")
            }
        }
    }

    @MainActor
    func testReportSyncImportDuringRefreshDoesNotReplayTheImportedAlert() async throws {
        let publisher = TestPublisher()
        let alerts = TestAlerts()
        try await following([negotiate] + registration + [accepted], publisher: publisher) { feed, _, launch in
            let first = await launch()
            try await followSiteReport(first)
            let a = try XCTUnwrap(first.reports)
            try await a.setReportSync(true)
            let initial = try await a.reportTransfers()
            let requests = follows(feed)
            feed.append([try publisher.page(1, ["ticketCreated"], for: requests)])
            await a.refresh()
            let changed = try await a.reportTransfers()
            let imported = try XCTUnwrap(changed.first)
            let later = try publisher.page(2, ["ticketCreated"], for: requests)
            try await following([later], publisher: publisher, alerts: alerts) { other, _, restore in
                let second = await restore()
                let b = try XCTUnwrap(second.reports)
                try await b.setReportSync(true)
                try await b.receive(try XCTUnwrap(initial.first))
                other.duringFeed = {
                    do { try await b.receive(imported) } catch { XCTFail("Import failed: \(error)") }
                }
                await b.refresh()
                other.duringFeed = nil
                XCTAssertEqual(b.items.first?.history.map(\.stage), [.ticketCreated])
                XCTAssertTrue(alerts.added.isEmpty, "A later feed replayed an imported milestone")
            }
        }
    }

    @MainActor
    func testReportSyncDeletionSurvivesOfflineRetryAndLateRefresh() async throws {
        let publisher = TestPublisher()
        let failed = (Data(), 503, [String: String]())
        let revoked = (Data(#"{"status":"revoked"}"#.utf8), 200, [String: String]())
        try await following([negotiate] + registration + [accepted], publisher: publisher) { feed, vault, launch in
            let first = await launch()
            try await followSiteReport(first)
            let a = try XCTUnwrap(first.reports)
            try await a.setReportSync(true)
            let original = try await a.reportTransfers()
            let stale = try XCTUnwrap(original.first)
            try await following([], publisher: publisher) { other, keys, restore in
                let second = await restore()
                let b = try XCTUnwrap(second.reports)
                try await b.setReportSync(true)
                try await b.receive(.init(record: stale.record, reader: stale.reader))
                let item = try XCTUnwrap(b.items.first)
                let removed = await b.forget(item)
                XCTAssertTrue(removed)
                await b.refresh()
                XCTAssertTrue(keys.accounts.isEmpty)
                XCTAssertTrue(other.requests.isEmpty)
                let deleted = try await b.reportTransfers()
                let marker = try XCTUnwrap(deleted.first)
                XCTAssertEqual(marker.record.content, .forgotten(.pending))
                feed.append([try publisher.page(5, ["inProgress"], for: follows(feed))])
                feed.duringFeed = {
                    do { try await a.receive(marker) } catch { XCTFail("Deletion failed: \(error)") }
                }
                await a.refresh()
                feed.duringFeed = nil
                XCTAssertTrue(a.items.isEmpty)
                XCTAssertEqual(vault.accounts.count, 1)
                feed.append([failed])
                await a.refresh()
                let restarted = await launch()
                let retry = try XCTUnwrap(restarted.reports)
                try await retry.receive(stale)
                XCTAssertTrue(retry.items.isEmpty)
                feed.append([revoked])
                await retry.refresh()
                XCTAssertTrue(vault.accounts.isEmpty)
                XCTAssertEqual(feed.requests.suffix(2).map { $0.url?.lastPathComponent }, ["revoke", "revoke"])
                let settled = try await retry.reportTransfers()
                let final = try XCTUnwrap(settled.first)
                XCTAssertEqual(final.record.content, .forgotten(.revoked))
                try await b.receive(stale)
                XCTAssertEqual(keys.accounts.count, 1, "Only the delayed revocation secret can return")
                try await b.receive(final)
                try await b.receive(marker)
                try await b.receive(stale)
                await b.refresh()
                XCTAssertTrue(other.requests.isEmpty)
                XCTAssertTrue(keys.accounts.isEmpty)
                XCTAssertTrue(b.items.isEmpty)
            }
        }
    }

    @MainActor
    func testReportSyncAnotherDeviceCanFinishAnOfflineRevocation() async throws {
        let failed = (Data(), 503, [String: String]())
        let revoked = (Data(#"{"status":"revoked"}"#.utf8), 200, [String: String]())
        try await following([negotiate] + registration + [accepted, failed, failed]) { feed, keys, launch in
            let first = await launch()
            try await followSiteReport(first)
            let a = try XCTUnwrap(first.reports)
            try await a.setReportSync(true)
            let item = try XCTUnwrap(a.items.first)
            let removed = await a.forget(item)
            XCTAssertTrue(removed)
            await a.refresh()
            let changes = try await a.reportTransfers()
            let pending = try XCTUnwrap(changes.first)
            XCTAssertEqual(pending.record.content, .forgotten(.pending))
            XCTAssertNil(pending.reader)
            try await following([revoked]) { other, restoredKeys, restore in
                let second = await restore()
                let b = try XCTUnwrap(second.reports)
                try await b.setReportSync(true)
                try await b.receive(pending)
                await b.refresh()
                let request = try XCTUnwrap(other.requests.first, "The second device could not finish the offline revocation")
                XCTAssertEqual(request.url?.lastPathComponent, "revoke")
                XCTAssertEqual(request.httpBody, feed.requests.last?.httpBody)
                XCTAssertTrue(restoredKeys.accounts.isEmpty)
                let acknowledged = try await b.reportTransfers()
                let completion = try XCTUnwrap(acknowledged.first)
                XCTAssertEqual(completion.record.content, .forgotten(.revoked))
                XCTAssertNil(completion.revocation)
                try await a.receive(completion)
                await a.refresh()
                XCTAssertTrue(keys.accounts.isEmpty)
            }
        }
    }
}

extension FeedbackTests {
    @MainActor
    func testRestoredFollowGetsLiveUpdatesAndRespectsBothForgetScopes() async throws {
        let zone = TestZone()
        let keys = InMemoryFeedbackReceiptStore()
        let publisher = TestPublisher()
        let alerts = TestAlerts()
        try await following([negotiate] + registration + [accepted], publisher: publisher) { feed, _, launch in
            let original = await launch()
            try await followSiteReport(original)
            let a = try XCTUnwrap(original.reports)
            let requests = follows(feed)
            feed.append([try publisher.page(1, ["ticketCreated", "resolved"], for: requests)])
            await a.refresh()
            try await a.synchronizeReports(using: zone, keys: keys, enable: true)
            try await following([], publisher: publisher, alerts: alerts) { other, vault, restore in
                let second = await restore()
                let b = try XCTUnwrap(second.reports)
                try await b.synchronizeReports(using: zone, keys: keys, enable: true)
                XCTAssertEqual(b.archived.count, 1)
                XCTAssertTrue(alerts.added.isEmpty)
                other.append([try publisher.page(2, ["ticketCreated", "resolved", "inProgress"], for: requests)])
                await b.refresh()
                XCTAssertEqual(b.active.first?.history.last?.stage, .inProgress)
                XCTAssertEqual(alerts.added.count, 1)
                try await b.synchronizeReports(using: zone, keys: keys)
                try await a.synchronizeReports(using: zone, keys: keys)
                XCTAssertEqual(a.active.first?.history.last?.stage, .inProgress)
                try await b.disableReportSync()
                await other.forgetLast(try XCTUnwrap(b.active.first), in: b)
                XCTAssertTrue(other.requests.allSatisfy { $0.httpMethod == "GET" })
                let reopened = await restore()
                let detached = try XCTUnwrap(reopened.reports)
                try await detached.synchronizeReports(using: zone, keys: keys, enable: true)
                XCTAssertTrue(detached.items.isEmpty, "A locally forgotten report returned on rejoining iCloud")
                XCTAssertTrue(vault.accounts.isEmpty)
                await feed.forgetLast(try XCTUnwrap(a.active.first), in: a)
                try await a.synchronizeReports(using: zone, keys: keys)
                try await detached.synchronizeReports(using: zone, keys: keys)
                XCTAssertTrue(detached.items.isEmpty)
                XCTAssertEqual(feed.requests.filter { $0.url?.lastPathComponent == "revoke" }.count, 1)
            }
        }
    }

    @MainActor
    func testReportCloudRestoresOnlyAfterConsent() async throws {
        let zone = TestZone()
        let keys = InMemoryFeedbackReceiptStore()
        try await following([negotiate] + registration + [accepted]) { _, _, launch in
            let first = await launch()
            try await followSiteReport(first)
            let a = try XCTUnwrap(first.reports)
            let item = try XCTUnwrap(a.items.first)
            try await a.synchronizeReports(using: zone, keys: keys, enable: true)
            try await following([]) { transport, vault, restore in
                let second = await restore()
                let b = try XCTUnwrap(second.reports)
                let before = await zone.reads
                try await b.synchronizeReports(using: zone, keys: keys)
                let after = await zone.reads
                XCTAssertEqual(before, after)
                XCTAssertTrue(b.items.isEmpty)
                try await b.synchronizeReports(using: zone, keys: keys, enable: true)
                XCTAssertEqual(b.items.map(\.id), [item.id], "Missing opted-in report on second device")
                XCTAssertEqual(b.items.first?.message, "The button is hidden.")
                XCTAssertEqual(vault.accounts.count, 2)
                XCTAssertTrue(transport.requests.isEmpty)
                let entries = await zone.records
                let entry = try XCTUnwrap(entries.values.first)
                let transfers = try await a.reportTransfers()
                let transfer = try XCTUnwrap(transfers.first)
                for value in [item.reference, "sensitive.example", "The button is hidden.", item.id.uuidString,
                              try XCTUnwrap(transfer.revocation), try XCTUnwrap(transfer.reader).base64EncodedString()] {
                    XCTAssertNil(entry.bytes.range(of: Data(value.utf8)))
                    XCTAssertFalse(entry.name.contains(value))
                    XCTAssertFalse(keys.accounts.contains { $0.contains(value) })
                }
                XCTAssertNil(entry.bytes.range(of: try XCTUnwrap(transfer.reader)))
                let writes = await zone.writes
                XCTAssertEqual(writes, 1)
            }
        }
    }
}

extension FeedbackTests {
    @MainActor
    func testFailedDisableDoesNotOfferAnotherTransfer() async throws {
        let disk = ReportFiles(directory: makeTemporaryDirectory())
        try await following([], directory: disk.directory) { _, _, launch in
            let store = await launch()
            let reports = try XCTUnwrap(store.reports)
            try await reports.synchronizeReports(using: TestZone(), keys: InMemoryFeedbackReceiptStore(), enable: true)
            let backup = disk.directory.appending(path: "before")
            try FileManager.default.moveItem(at: disk.history, to: backup)
            try FileManager.default.createDirectory(at: disk.history, withIntermediateDirectories: false)
            do {
                try await reports.disableReportSync()
                XCTFail("The preference could not be written")
            } catch is CocoaError {}
            XCTAssertTrue(reports.syncsFeedback)
            XCTAssertNil(reports.syncFailure, "A failed opt-out must not offer Retry Feedback Sync")
            XCTAssertTrue(reports.disableSyncFailed)
            XCTAssertNil(reports.requestReportSync(), "Do not resume automatically after an unsuccessful opt-out")
            try FileManager.default.removeItem(at: disk.history)
            try FileManager.default.moveItem(at: backup, to: disk.history)
            try await reports.disableReportSync()
            XCTAssertFalse(reports.syncsFeedback)
            XCTAssertFalse(reports.disableSyncFailed)
        }
    }

    @MainActor
    func testReportSyncRetryChecksReaderInstalledBeforeFailure() async throws {
        let zone = TestZone()
        let keys = InMemoryFeedbackReceiptStore()
        try await following([negotiate] + registration + [accepted]) { _, _, launch in
            let original = await launch()
            try await followSiteReport(original)
            let source = try XCTUnwrap(original.reports)
            try await source.synchronizeReports(using: zone, keys: keys, enable: true)
            for upload in [false, true] {
                try await following([try TestPublisher().page(1, [], for: [])]) { feed, local, restore in
                    let second = await restore()
                    let reports = try XCTUnwrap(second.reports)
                    if upload { await zone.interruptUpload() }
                    else { local.unreadable = { $0.hasPrefix("revoke.") } }
                    do {
                        try await reports.synchronizeReports(using: zone, keys: keys, enable: true, rotate: upload)
                        XCTFail("Expected an interruption after restoring the reader")
                    } catch CloudFailure.unavailable where upload {
                    } catch FeedbackRefusal.unavailable where !upload {}
                    XCTAssertTrue(local.accounts.contains { $0.hasPrefix("reader.") })
                    local.unreadable = nil
                    reports.reportCloud = (zone, keys)
                    _ = await reports.requestReportSync()?.value
                    XCTAssertNil(reports.syncFailure)
                    XCTAssertTrue(feed.requests.contains { $0.url?.deletingLastPathComponent().lastPathComponent == "buckets" },
                                  "Retry missed the restored reader after \(upload ? "upload" : "revocation") failed")
                }
            }
        }
    }

    @MainActor
    func testReportCloudRetriesAfterRestartWithoutCrossingAccounts() async throws {
        let zone = TestZone()
        let keys = InMemoryFeedbackReceiptStore()
        try await following([negotiate] + registration + [accepted]) { _, _, launch in
            let first = await launch()
            try await followSiteReport(first)
            let reports = try XCTUnwrap(first.reports)
            await zone.failNext(.unavailable)
            reports.reportCloud = (zone, keys)
            _ = await reports.requestReportSync(enable: true)?.value
            XCTAssertEqual(reports.syncFailure, .unavailable)
            XCTAssertTrue(reports.syncsFeedback)
            let restarted = await launch()
            let retry = try XCTUnwrap(restarted.reports)
            retry.reportCloud = (zone, keys)
            XCTAssertEqual(retry.items.count, 1)
            for account in ["", "second"] {
                await zone.switchTo(account)
                _ = await retry.requestReportSync()?.value
                XCTAssertEqual(retry.syncFailure, account.isEmpty ? .unavailable : .changed)
            }
            let attempts = await zone.reads
            XCTAssertEqual(attempts, 1)
            XCTAssertTrue(keys.accounts.isEmpty)
            await zone.switchTo("first")
            _ = await retry.requestReportSync()?.value
            XCTAssertNil(retry.syncFailure)
            let saved = await zone.records
            XCTAssertEqual(saved.count, 1)
            await zone.switchTo("second")
            do {
                try await retry.synchronizeReports(using: zone, keys: keys, enable: true)
                XCTFail("New consent must not transfer an old account's archive")
            } catch CloudFailure.changed {}
            let reads = await zone.reads
            XCTAssertEqual(reads, 2)
        }
    }

    @MainActor
    func testReportCloudRejectsTamperingAndRetriesLateKeys() async throws {
        let zone = TestZone()
        let keys = InMemoryFeedbackReceiptStore()
        try await following([negotiate] + registration + [accepted]) { _, _, launch in
            let first = await launch()
            try await followSiteReport(first)
            let a = try XCTUnwrap(first.reports)
            try await a.synchronizeReports(using: zone, keys: keys, enable: true)
            let saved = await zone.records
            let entry = try XCTUnwrap(saved.values.first)
            try await following([]) { feed, local, restore in
                let second = await restore()
                let b = try XCTUnwrap(second.reports)
                let arriving = InMemoryFeedbackReceiptStore()
                do {
                    try await b.synchronizeReports(using: zone, keys: arriving, enable: true)
                    XCTFail("No decryption key yet")
                } catch CloudFailure.missingKey {}
                XCTAssertTrue(arriving.accounts.isEmpty)
                let key = try XCTUnwrap(keys.accounts.first { $0.hasPrefix("key.") })
                try arriving.insertIfAbsent(XCTUnwrap(keys.read(key)), for: key)
                var damaged = entry
                damaged.bytes[damaged.bytes.count - 1] ^= 1
                try await zone.replay(damaged)
                do {
                    try await b.synchronizeReports(using: zone, keys: arriving)
                    XCTFail("Unauthenticated ciphertext accepted")
                } catch CloudFailure.invalid {}
                XCTAssertTrue(b.items.isEmpty)
                try await zone.replay(entry)
                b.reportCloud = (zone, arriving)
                _ = await b.requestReportSync()?.value
                XCTAssertEqual(b.syncFailure, .missingKey)
                XCTAssertEqual(b.items.map(\.transferRecord), a.items.map(\.transferRecord))
                XCTAssertTrue(local.accounts.isEmpty)
                await b.refresh()
                await settle { !b.syncingFeedback }
                XCTAssertFalse(b.unavailable, "A restored report waiting for its reader is not a failed feed")
                XCTAssertTrue(feed.requests.isEmpty, "There is no receipt to refresh yet")
                await zone.failNext(.unavailable)
                _ = await b.requestReportSync()?.value
                XCTAssertTrue(b.needsReportRetry, "An offline retry must not strand a pending receipt")
                b.reportCloud = nil
                XCTAssertFalse(b.needsReportRetry)
                let relaunched = await restore()
                let retry = try XCTUnwrap(relaunched.reports)
                keys.unreadable = { _ in true }
                do {
                    try await retry.synchronizeReports(using: zone, keys: keys)
                    XCTFail("Locked Keychain must pause transfer")
                } catch FeedbackRefusal.unavailable {}
                keys.unreadable = nil
                feed.append([try TestPublisher().page(1, [], for: [])])
                retry.reportCloud = (zone, keys)
                let beforeRestore = await zone.reads
                _ = await retry.requestReportSync()?.value
                let afterRestore = await zone.reads
                XCTAssertEqual(afterRestore - beforeRestore, 1, "Checking the restored reader must not restart an unchanged cloud pass")
                XCTAssertNil(retry.syncFailure)
                XCTAssertTrue(feed.requests.contains { $0.url?.deletingLastPathComponent().lastPathComponent == "buckets" },
                              "A delayed reader should resume publisher checks on arrival")
                XCTAssertEqual(local.accounts.count, 2)
                let writes = await zone.writes
                XCTAssertEqual(writes, 3, "Retries must not replace the original ciphertext")
            }
        }
    }

    @MainActor
    func testReportCloudForgetSurvivesRotationTokenExpiryAndStaleReplay() async throws {
        let zone = TestZone()
        let keys = InMemoryFeedbackReceiptStore()
        try await following([negotiate] + registration + [accepted]) { transport, _, launch in
            let first = await launch()
            try await followSiteReport(first)
            let a = try XCTUnwrap(first.reports)
            try await a.synchronizeReports(using: zone, keys: keys, enable: true)
            let original = await zone.records
            let stale = try XCTUnwrap(original.values.first)
            try await following([]) { _, vault, restore in
                let second = await restore()
                let b = try XCTUnwrap(second.reports)
                try await b.synchronizeReports(using: zone, keys: keys, enable: true)
                try await a.synchronizeReports(using: zone, keys: keys, rotate: true)
                let rotated = await zone.records
                XCTAssertNotEqual(rotated[stale.name]?.bytes, stale.bytes)
                XCTAssertEqual(keys.accounts.filter { $0.hasPrefix("key.") }.count, 2)
                await transport.forgetLast(try XCTUnwrap(a.items.first), in: a)
                try await a.synchronizeReports(using: zone, keys: keys)
                XCTAssertTrue(keys.accounts.allSatisfy { $0.hasPrefix("key.") })
                await zone.failNext(.expired)
                try await b.synchronizeReports(using: zone, keys: keys)
                XCTAssertTrue(b.items.isEmpty)
                XCTAssertTrue(vault.accounts.isEmpty)
                try await zone.replay(stale)
                let restarted = await restore()
                let retry = try XCTUnwrap(restarted.reports)
                try await retry.synchronizeReports(using: zone, keys: keys)
                XCTAssertTrue(retry.items.isEmpty)
                let repaired = await zone.records
                XCTAssertNotEqual(repaired[stale.name]?.bytes, stale.bytes)
                XCTAssertEqual(repaired.count, 1)
            }
        }
    }
}

extension FeedbackTests {
    @MainActor
    func testReportCloudConcurrentWritersKeepBothKeysAndRejectStaleSaves() async throws {
        let zone = TestZone()
        let keys = InMemoryFeedbackReceiptStore()
        let a = EncryptedCloudStore(zone: zone, keys: keys, collection: "test", directory: makeTemporaryDirectory())
        let b = EncryptedCloudStore(zone: zone, keys: keys, collection: "test", directory: makeTemporaryDirectory())
        let scope = try await a.currentScope()
        // Both clients finished their first pull before either writer committed.
        let left = try await a.pull(scope: scope) {}
        let right = try await b.pull(scope: scope) {}
        let one = EncryptedCloudStore.Value.live(Data([1]))
        let two = EncryptedCloudStore.Value.live(Data([2]))
        try await a.push(["one": one], against: left, rotate: false)
        try await b.push(["two": two], against: right, rotate: false)
        XCTAssertEqual(keys.accounts.count, 2)
        let both = try await a.pull(scope: scope) {}
        XCTAssertEqual(both, ["one": one, "two": two])
        let outdated = try await b.pull(scope: scope) {}
        let marker = EncryptedCloudStore.Value.deleted(Data([3]))
        try await a.push(["one": marker], against: both, rotate: false)
        do {
            try await b.push(["one": two], against: outdated, rotate: false)
            XCTFail("Overwrote a concurrent deletion")
        } catch CloudFailure.conflict {}
        let latest = try await b.pull(scope: scope) {}
        XCTAssertEqual(latest, ["one": marker, "two": two])
        do {
            try await b.push(["one": one], against: latest, rotate: false)
            XCTFail("Republished a deleted record")
        } catch CloudFailure.conflict {}
    }
}

extension FeedbackTests {
    @MainActor
    func testUnchangedReportsShareAccountChecks() async throws {
        let zone = TestZone(), keys = InMemoryFeedbackReceiptStore()
        let disk = ReportFiles(directory: makeTemporaryDirectory())
        _ = try disk.writeEarlier([ReportFiles.alerting, ReportFiles.muted, ReportFiles.untitled].joined(separator: ","))
        try await following([], directory: disk.directory) { _, _, launch in
            let store = await launch()
            let reports = try XCTUnwrap(store.reports)
            try await reports.synchronizeReports(using: zone, keys: keys, enable: true)
            let stored = await zone.records
            XCTAssertEqual(stored.count, 3)
            let before = await zone.accountChecks
            try await reports.synchronizeReports(using: zone, keys: keys)
            let lookups = await zone.accountChecks - before
            XCTAssertLessThanOrEqual(lookups, 5, "An unchanged pull must not contact iCloud again per report")
        }
    }

    @MainActor
    func testReportCloudEqualRevisionKeepsLocalObservationDatesWithoutReuploading() async throws {
        let zone = TestZone()
        let keys = InMemoryFeedbackReceiptStore()
        for seen in [800000100, 800000200] {
            let disk = ReportFiles(directory: makeTemporaryDirectory())
            _ = try disk.writeEarlier(ReportFiles.alerting.replacingOccurrences(of: "800000100", with: String(seen)))
            try await following([], directory: disk.directory) { _, _, launch in
                let store = await launch()
                let client = try XCTUnwrap(store.reports)
                try await client.synchronizeReports(using: zone, keys: keys, enable: true)
                let item = try XCTUnwrap(client.items.first)
                XCTAssertEqual(item.observedDates, [nil, Date(timeIntervalSinceReferenceDate: Double(seen))])
            }
        }
        let writes = await zone.writes
        XCTAssertEqual(writes, 1, "The same publisher revision was uploaded again")
    }
}
#endif
