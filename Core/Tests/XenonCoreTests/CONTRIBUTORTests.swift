#if XENON_FEATURE_CONTRIBUTOR
import CryptoKit
import FeedbackIntakeClient
import Foundation
import XCTest
@testable import XenonCore

struct AwardPublisher {
    let key = Curve25519.Signing.PrivateKey()
    var pins: [String: Data] { ["award": key.publicKey.rawRepresentation] }

    func proof(_ recipient: Data, channels: String = "testflight") throws -> String {
        let subject = Data(SHA256.hash(data: Data("feedback-contributor/v1\n".utf8) + recipient))
        let body = "feedback-reward/v1:xenon:contributor:award:\(subject.base64EncodedString()):\(channels)"
        return try body + ":" + key.signature(for: Data(body.utf8)).base64EncodedString()
    }
}

final class AwardDevice: @unchecked Sendable {
    let local = InMemoryFeedbackReceiptStore()
    var cloud = InMemoryFeedbackReceiptStore()
    var account = Data("first".utf8)
    var refuseLocal = false
    var refuseCloud = false

    func publisher(_ signer: AwardPublisher) -> TestPublisher {
        var publisher = TestPublisher()
        publisher.vault = ContributorVault(pins: signer.pins, identity: { self.account }, read: { sync, slot in
            XCTAssertFalse(Thread.isMainThread)
            return try (sync ? self.cloud : self.local).read(slot)
        }, write: { sync, slot, value in
            XCTAssertFalse(Thread.isMainThread)
            if sync ? self.refuseCloud : self.refuseLocal { throw FeedbackRefusal.unavailable }
            let store = sync ? self.cloud : self.local
            try store.remove(slot)
            try store.insertIfAbsent(value, for: slot)
        })
        return publisher
    }
}

extension FeedbackTests {
    @MainActor
    func testCancelledContributorRestoreLeavesTheNextRefreshDeadlineAndWarningIntact() async throws {
        let signer = AwardPublisher()
        let device = AwardDevice()
        let publisher = device.publisher(signer)
        let install = TestInstall()
        let deadline = TestDeadline()
        let page = try publisher.page(1, [], for: [])
        try device.cloud.insertIfAbsent(Data(signer.proof(Data("earned".utf8)).utf8), for: "testflight")
        try await following([negotiate] + registration + [accepted, (Data(), 503, [:]), page, page],
                            publisher: publisher, deadline: deadline, install: install) { transport, _, launch in
            let store = await launch()
            try await followSiteReport(store)
            let reports = try XCTUnwrap(store.reports)
            defer { transport.duringFeed = nil; install.duringBuild = nil }
            transport.duringFeed = { await self.settle { deadline.isWaiting } }
            await reports.refresh()
            XCTAssertTrue(reports.unavailable)

            var caller: Task<Bool, Never>?
            var nextFeedHeld = false
            transport.duringFeed = {
                // Only the post-feed restore asks for the build while this hook is armed.
                install.duringBuild = {
                    install.duringBuild = nil
                    await self.settle { deadline.isWaiting }
                    caller?.cancel()
                    await self.settle { nextFeedHeld }
                    install.build = .init(version: "1.10.0", number: "9", channel: .testflight)
                }
            }
            caller = Task { await reports.refresh() }
            let cancelled = await caller?.value
            XCTAssertEqual(cancelled, false)
            XCTAssertFalse(reports.refreshing)

            var waiterFinished = false
            transport.duringFeed = {
                await self.settle { deadline.isWaiting }
                nextFeedHeld = true
                defer { nextFeedHeld = false }
                // The earned award proves the old restore returned to the main actor.
                await self.settle { reports.isContributor }
                XCTAssertTrue(reports.unavailable, "A retired pass cleared the saved-status warning")
                XCTAssertTrue(reports.refreshing)
                guard deadline.isWaiting else { return XCTFail("A retired pass cancelled the new deadline") }
                deadline.fire()
                await self.settle { waiterFinished }
            }
            let expired = await reports.backgroundRefresh(silent: false, pushAllowed: false)
            waiterFinished = true
            XCTAssertFalse(expired)
            XCTAssertFalse(reports.refreshing)
            XCTAssertTrue(nextFeedHeld, "The background waiter must finish before its feed answers")
            XCTAssertTrue(reports.unavailable, "The unanswered replacement feed timed out")
            await settle { !nextFeedHeld }
        }
    }

    @MainActor
    func testContributorRestoresOnAnEmptyDeviceAfterForget() async throws {
        let signer = AwardPublisher()
        let first = AwardDevice()
        let publisher = first.publisher(signer)
        let alerts = TestAlerts()
        let install = TestInstall()
        install.build = .init(version: "1.10.0", number: "9", channel: .testflight)
        try await following([negotiate] + registration + [accepted], publisher: publisher,
                            alerts: alerts, install: install) { transport, _, launch in
            let store = await launch()
            try await followSiteReport(store)
            let reports = try XCTUnwrap(store.reports)
            let requests = follows(transport)
            // Only the signed award changes across reseals, not the report's milestones.
            let events = ["available+store"]
            transport.append([try publisher.page(2, events, for: requests) { try signer.proof($0) }])
            await reports.refresh()
            let slot = "testflight"
            XCTAssertTrue(reports.contributorReveal)
            let save = try XCTUnwrap(reports.acknowledgeContributor())
            XCTAssertNil(reports.acknowledgeContributor(), "A second window must not repeat the thank-you")
            await save.value
            let original = try XCTUnwrap(first.local.read(slot))
            let published = try XCTUnwrap(first.cloud.read(slot))
            let restart = await launch()
            let inbox = try XCTUnwrap(restart.reports)
            XCTAssertTrue(inbox.isContributor)
            let report = try XCTUnwrap(inbox.items.first)
            XCTAssertEqual(inbox.status(of: report)?.stage, .available)

            func expansion(_ revision: UInt32) throws -> (Data, Int, [String: String]) {
                try publisher.page(revision, events, for: requests) {
                    try signer.proof($0, channels: "testflight,store")
                }
            }
            transport.append([try expansion(1), try expansion(3), try expansion(3), try expansion(4),
                              try publisher.page(5, events, for: requests) { try signer.proof($0) }])
            await inbox.refresh()
            XCTAssertEqual(try first.local.read(slot), original, "A stale expansion cannot add coverage")
            first.refuseLocal = true
            await inbox.refresh()
            first.refuseLocal = false
            XCTAssertEqual(try first.local.read(slot), original)
            XCTAssertEqual(try first.cloud.read(slot), published)
            first.refuseCloud = true
            await inbox.refresh()
            XCTAssertNotEqual(try first.local.read(slot), original, "Retry the current revision after a failed local write")
            XCTAssertEqual(try first.cloud.read(slot), published)
            first.refuseCloud = false
            await inbox.load()
            XCTAssertNotEqual(try first.cloud.read(slot), published, "Retry the broader proof over a narrower cloud copy")
            await inbox.refresh()
            await inbox.refresh()
            XCTAssertFalse(inbox.contributorReveal, "Resealing a grant must not celebrate twice")
            XCTAssertEqual(alerts.added.count, 1)
            await transport.forgetLast(report, in: inbox)
            XCTAssertTrue(inbox.isContributor, "A live authenticated award must survive Forget")
            install.build = .init(version: "1.10.0", number: "12", channel: .store)
            first.cloud.unreadable = { _ in true }
            let restored = await launch()
            XCTAssertEqual(restored.reports?.isContributor, true, "Store must restore offline after expansion and Forget")
            XCTAssertEqual(restored.reports?.contributorReveal, false, "An expanded grant stays acknowledged")
            first.cloud.unreadable = nil
        }
        let second = AwardDevice()
        second.cloud = first.cloud
        try await following([], publisher: second.publisher(signer), install: install) { transport, _, launch in
            let restored = await launch()
            XCTAssertEqual(restored.reports?.items.count, 0)
            XCTAssertEqual(restored.reports?.isContributor, true, "Restore without the report or a network request")
            XCTAssertEqual(restored.reports?.contributorReveal, false, "Another device restores silently")
            XCTAssertTrue(transport.requests.isEmpty)
        }
    }

    @MainActor
    func testContributorRechecksAnOldRevisionWithoutRepeatingNotices() async throws {
        let signer = AwardPublisher()
        let device = AwardDevice()
        var publisher = device.publisher(signer)
        let vault = publisher.vault
        publisher.vault = nil
        let install = TestInstall()
        install.build = .init(version: "1.10.0", number: "9", channel: .testflight)
        let alerts = TestAlerts()
        let directory = makeTemporaryDirectory()
        try await following([negotiate] + registration + [accepted], directory: directory,
                            publisher: publisher, alerts: alerts, install: install) { transport, _, launch in
            let store = await launch()
            try await followSiteReport(store)
            let reports = try XCTUnwrap(store.reports)
            let requests = follows(transport)
            var expected: String?
            let page = try publisher.page(2, ["available"], for: requests) {
                let proof = try signer.proof($0)
                expected = proof
                return proof
            }
            transport.append([page, page, try publisher.page(3, ["available"], for: requests) { try signer.proof($0) }])
            await reports.refresh()
            XCTAssertEqual(reports.status(of: try XCTUnwrap(reports.items.first))?.stage, .available)
            XCTAssertFalse(reports.isContributor)
            let before = alerts.added
            XCTAssertEqual(before.count, 1)
            // Older archives predate the optional origin. The Keychain reader
            // is still bound to this exact endpoint and request.
            let file = ReportFiles(directory: directory).history
            var history = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
            history["origin"] = nil
            try JSONSerialization.data(withJSONObject: history).write(to: file, options: .atomic)
            let upgraded = await launch()
            let inbox = try XCTUnwrap(upgraded.reports)
            inbox.contributorVault = vault
            await inbox.refresh()
            XCTAssertTrue(inbox.isContributor)
            XCTAssertTrue(inbox.contributorReveal, "A previously followed report can earn the first reveal")
            await inbox.acknowledgeContributor()?.value
            let slot = try XCTUnwrap(device.cloud.accounts.first)
            let proof = try XCTUnwrap(device.cloud.read(slot))
            XCTAssertEqual(String(decoding: proof, as: UTF8.self), expected)
            await inbox.refresh()
            XCTAssertEqual(try device.cloud.read(slot), proof)
            XCTAssertEqual(alerts.added, before)
            XCTAssertFalse(inbox.contributorReveal)
        }
    }

    @MainActor
    func testContributorRequiresReceiptSignatureAndInstalledChannel() async throws {
        let signer = AwardPublisher()
        let device = AwardDevice()
        let publisher = device.publisher(signer)
        let install = TestInstall()
        install.build = .init(version: "1.10.0", number: "12", channel: .store)
        try await following([negotiate] + registration + [accepted], publisher: publisher, install: install) { transport, _, launch in
            let store = await launch()
            try await followSiteReport(store)
            let reports = try XCTUnwrap(store.reports)
            let requests = follows(transport)
            transport.append([
                try publisher.page(1, ["store"], for: requests) { _ in try signer.proof(Data(), channels: "store") },
                try publisher.page(2, ["store"], for: requests) { try AwardPublisher().proof($0, channels: "store") },
                try publisher.page(3, ["available"], for: requests) { try signer.proof($0) },
                try publisher.page(4, ["available+store"], for: requests) { try signer.proof($0, channels: "testflight,store") }
            ])
            for stage in [FeedbackMilestone.Stage.available, .available, .fixReady] {
                await reports.refresh()
                XCTAssertEqual(reports.status(of: try XCTUnwrap(reports.items.first))?.stage, stage)
                XCTAssertFalse(reports.isContributor)
                XCTAssertTrue(device.cloud.accounts.isEmpty)
            }
            await reports.refresh()
            XCTAssertTrue(reports.isContributor)
        }
    }

    @MainActor
    func testContributorRestoresOnlyChannelsInTheSignedProof() async throws {
        let signer = AwardPublisher()
        let device = AwardDevice()
        let install = TestInstall()
        install.build = .init(version: "1.10.0", number: "12", channel: .store)
        try await following([], publisher: device.publisher(signer), install: install) { _, _, launch in
            let slot = "testflight"
            let recipient = Data("one receipt".utf8)
            try device.cloud.insertIfAbsent(Data(signer.proof(recipient).utf8), for: slot)
            let store = await launch()
            let reports = try XCTUnwrap(store.reports)
            XCTAssertFalse(reports.isContributor)
            let primary = AppIconEntry(id: "Main", title: "Main", primary: true)
            let icon = AppIconEntry(id: "KintsugiIcon", title: "Kintsugi")
            var earned = AppIconCategory(id: "credit", title: "Contributor", icons: [icon])
            earned.requirement = .contributor
            let catalog = AppIconCatalog(categories: [.init(id: "free", title: "Free", icons: [primary]), earned])
            let paid = SupportAccess(supporter: true, highestTipTier: 4999, unlockedT3: true, tipIcons: [])
                .includingCredit(from: reports)
            XCTAssertEqual(paid.availableIcons(in: catalog).icons, [primary])
            XCTAssertEqual(paid.fallback(for: icon.id, in: catalog, saved: icon.id), primary)
            XCTAssertEqual(paid.confirmed(.kintsugi, resolved: true), .standard)
            XCTAssertEqual(paid.privateTheme(matching: .standard, selection: .kintsugi).collection, .standard)
            try device.cloud.remove(slot)
            let both = try signer.proof(recipient, channels: "testflight,store")
            try device.cloud.insertIfAbsent(Data(both.utf8), for: slot)
            await reports.load()
            XCTAssertTrue(reports.isContributor, "A TestFlight award covering both channels also restores on the App Store")
            let access = SupportAccess(supporter: false, highestTipTier: 0, unlockedT3: false, tipIcons: [])
                .includingCredit(from: reports)
            XCTAssertEqual(access.availableIcons(in: catalog).icons, [primary, icon])
            XCTAssertNil(access.fallback(for: icon.id, in: catalog, saved: nil))
            XCTAssertNil(access.returning(icon.id, over: nil, in: catalog, saved: nil), "No automatic icon change")
            XCTAssertEqual(access.privateTheme(matching: .kintsugi, selection: nil).collection, .kintsugi)
            XCTAssertEqual(access.confirmed(.kintsugi, resolved: false), .kintsugi)
        }
    }

    @MainActor
    func testContributorDoesNotImportAfterConcurrentForget() async throws {
        let signer = AwardPublisher()
        let device = AwardDevice()
        let publisher = device.publisher(signer)
        let install = TestInstall()
        install.build = .init(version: "1.10.0", number: "9", channel: .testflight)
        try await following([negotiate] + registration + [accepted], publisher: publisher, install: install) { transport, _, launch in
            let store = await launch()
            try await followSiteReport(store)
            let reports = try XCTUnwrap(store.reports)
            let report = try XCTUnwrap(reports.items.first)
            transport.append([try publisher.page(1, ["available"], for: follows(transport)) { try signer.proof($0) },
                              (Data(#"{"status":"revoked"}"#.utf8), 200, [:])])
            transport.duringFeed = {
                let forgotten = await reports.forget(report)
                XCTAssertTrue(forgotten)
            }
            await reports.refresh()
            transport.duringFeed = nil
            await reports.refresh()
            XCTAssertTrue(reports.items.isEmpty)
            XCTAssertFalse(reports.isContributor)
            XCTAssertTrue(device.local.accounts.isEmpty && device.cloud.accounts.isEmpty)
        }
    }

    @MainActor
    func testContributorKeepsOneAwardWhenTheAccountChangesDuringRefresh() async throws {
        let device = AwardDevice()
        let signer = AwardPublisher()
        let publisher = device.publisher(signer)
        let install = TestInstall()
        install.build = .init(version: "1.10.0", number: "9", channel: .testflight)
        try await following([negotiate] + registration + [accepted, negotiate, accepted],
                            publisher: publisher, install: install) { transport, _, launch in
            let store = await launch()
            for message in ["First", "Second"] {
                store.edit { $0.notes = message }
                store.followChoice = .once
                await store.send()
            }
            let reports = try XCTUnwrap(store.reports)
            let requests = follows(transport)
            XCTAssertEqual(requests.count, 2)
            transport.append([try publisher.page(1, ["available"], for: requests) { try signer.proof($0) }])
            let original = device.account
            transport.duringFeed = { device.account = Data("switched".utf8) }
            await reports.refresh()
            transport.duringFeed = nil
            XCTAssertTrue(reports.isContributor)
            XCTAssertTrue(device.cloud.accounts.isEmpty)
            XCTAssertEqual(device.local.accounts.count, 1)
            device.account = original
            await reports.load()
            XCTAssertEqual(device.cloud.accounts.count, 1)
        }
    }

    @MainActor
    func testContributorRetriesOnlyForTheOriginalAccountAndKeepsLocalAccess() async throws {
        let signer = AwardPublisher()
        let device = AwardDevice()
        device.refuseCloud = true
        let publisher = device.publisher(signer)
        let install = TestInstall()
        install.build = .init(version: "1.10.0", number: "9", channel: .testflight)
        try await following([negotiate] + registration + [accepted], publisher: publisher, install: install) { transport, _, launch in
            let store = await launch()
            try await followSiteReport(store)
            let reports = try XCTUnwrap(store.reports)
            transport.append([try publisher.page(1, ["available"], for: follows(transport)) { try signer.proof($0) }])
            await reports.refresh()
            await transport.forgetLast(try XCTUnwrap(reports.items.first), in: reports)
            XCTAssertTrue(reports.isContributor)
            XCTAssertTrue(device.cloud.accounts.isEmpty)
            device.refuseCloud = false
            let first = device.account
            device.account = Data("second".utf8)
            let restart = await launch()
            let inbox = try XCTUnwrap(restart.reports)
            XCTAssertTrue(inbox.isContributor)
            XCTAssertTrue(device.cloud.accounts.isEmpty, "Never transfer a pending award to another account")
            device.account = first
            device.local.unreadable = { _ in true }
            await inbox.load()
            XCTAssertTrue(inbox.isContributor)
            device.local.unreadable = nil
            await inbox.load()
            XCTAssertEqual(device.cloud.accounts.count, 1)
        }
    }

    @MainActor
    func testContributorReverifiesDelayedProofWithoutPromotingItToAnotherAccount() async throws {
        let signer = AwardPublisher()
        let device = AwardDevice()
        let install = TestInstall()
        install.build = .init(version: "1.10.0", number: "9", channel: .testflight)
        try await following([], publisher: device.publisher(signer), install: install) { _, _, launch in
            let store = await launch()
            let reports = try XCTUnwrap(store.reports)
            XCTAssertFalse(reports.isContributor)
            let proof = try signer.proof(Data("synthetic recipient".utf8))
            let slot = "testflight"
            try device.cloud.insertIfAbsent(Data((proof + "!").utf8), for: slot)
            await reports.load()
            XCTAssertFalse(reports.isContributor)
            try device.cloud.remove(slot)
            try device.cloud.insertIfAbsent(Data(proof.utf8), for: slot)
            await reports.load()
            XCTAssertTrue(reports.isContributor)
            device.cloud = InMemoryFeedbackReceiptStore()
            device.account = Data("another".utf8)
            let restarted = await launch()
            XCTAssertEqual(restarted.reports?.isContributor, true)
            XCTAssertTrue(device.cloud.accounts.isEmpty)
        }
    }

}
#endif
