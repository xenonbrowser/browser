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
#endif
