#if XENON_FEATURE_SYNC
#if !SWIFT_PACKAGE && os(iOS)
import XCTest
import os
@testable import Xenon
@testable import XenonCore

/// Xenon Accounts of several profiles, through the store that owns the profiles.
@MainActor
final class SyncProfileTests: XCTestCase {
    func testAccountKeysMigrateOnReadAndStayProtectedOnSave() throws {
        let owner = UUID().uuidString, service = SyncAccount.Store.service(.simulated)
        let legacy = KeychainItem(service: service, account: owner,
                                  accessibility: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly)
        defer { try? legacy.remove() }
        let unlocked = kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String
        let store = SyncAccount.Store.keychain(.simulated, owner: owner)
        let original = Data("original".utf8), replacement = Data("replacement".utf8)
        try legacy.insertIfAbsent(original)
        XCTAssertEqual(try store.read(), original)
        XCTAssertEqual(try keychainAccessibility(service: service, account: owner), unlocked)
        try legacy.replace(with: original)
        try store.write(replacement)
        XCTAssertEqual(try keychainAccessibility(service: service, account: owner), unlocked)
        XCTAssertEqual(try store.read(), replacement)
    }

    /// The keychain items of one installation, and a network that can go away.
    final class Device: Sendable {
        let service: SyncPreview
        init(service: SyncPreview = SyncPreview()) { self.service = service }

        let isOffline = OSAllocatedUnfairLock(initialState: false)
        private let stores = OSAllocatedUnfairLock(initialState: [String: SyncMemoryStore]())

        func keys(_ id: UUID?) -> SyncMemoryStore { keys(BrowserProfiles.routingID(id)) }
        private func keys(_ owner: String) -> SyncMemoryStore {
            stores.withLock { stores in
                let store = stores[owner] ?? SyncMemoryStore()
                stores[owner] = store
                return store
            }
        }

        @Sendable func connect(_ hosted: SyncService.Hosted, _ owner: String) -> SyncAccount {
            let service = service, isOffline = isOffline
            return SyncAccount(hosted: hosted, store: keys(owner).store, transport: SyncTransport { request in
                if isOffline.withLock({ $0 }) { throw URLError(.notConnectedToInternet) }
                return try await service.transport.send(request)
            })
        }
    }

    private func signIn(_ model: SyncModel, creating: Bool, as person: String, to device: Device) async {
        await model.load()
        model.signIn(with: .passkey, creating: creating, using: device.service.signIn(as: person))
        await model.task?.value
    }

    private func connect(_ model: SyncModel, as person: String, to device: Device) async {
        await signIn(model, creating: true, as: person, to: device)
        model.setUp(name: "iPhone")
        await model.task?.value
        XCTAssertEqual(model.stage, .connected)
    }

    private func model(_ id: UUID, in profiles: BrowserProfiles) throws -> SyncModel {
        try XCTUnwrap(profiles.assign(id, to: "single")).profile.sync
    }

    func testAnAccountIsRefusedToASecondProfileEvenWhenTheFirstIsNotOpen() async throws {
        let device = Device()
        var fixture = try BrowserFixture()
        fixture.syncAccount = device.connect
        defer { fixture.remove() }
        SyncService.Hosted.simulated.save(in: fixture.defaults)
        let original = fixture.launch().profile
        let profiles = BrowserProfiles(original: original, support: fixture.directory)
        XCTAssertTrue(profiles.canChooseSyncService)
        let work = profiles.create(name: "Work")
        await connect(try model(work, in: profiles), as: "alex", to: device)
        XCTAssertFalse(profiles.canChooseSyncService, "Another service must not meet a connected profile")

        await signIn(original.sync, creating: false, as: "alex", to: device)
        XCTAssertEqual(original.sync.takenBy, work.uuidString)
        // After a restart, only the saved mark of a profile nobody opened yet can tell.
        let restarted = fixture.launch().profile
        let reopened = BrowserProfiles(original: restarted, support: fixture.directory)
        await signIn(restarted.sync, creating: false, as: "alex", to: device)
        XCTAssertEqual(restarted.sync.takenBy, work.uuidString)
        XCTAssertNil(device.keys(nil).data)
        let kept = try model(work, in: reopened)
        await kept.load()
        XCTAssertEqual(kept.stage, .connected)
        await reopened.remove(work)
    }

    func testRemovingAProfileErasesItsKeysOfflineAndAfterAnInterruption() async throws {
        let device = Device()
        var fixture = try BrowserFixture()
        fixture.syncAccount = device.connect
        defer { fixture.remove() }
        SyncService.Hosted.simulated.save(in: fixture.defaults)
        let original = fixture.launch().profile
        let profiles = BrowserProfiles(original: original, support: fixture.directory)
        let work = profiles.create(name: "Work"), study = profiles.create(name: "Study")
        await connect(original.sync, as: "alex", to: device)
        await connect(try model(work, in: profiles), as: "robin", to: device)
        await connect(try model(study, in: profiles), as: "sam", to: device)

        device.isOffline.withLock { $0 = true }
        await profiles.remove(work)
        XCTAssertNil(device.keys(work).data, "The keys go without the network")
        XCTAssertNil(profiles.cleanup)

        // The keychain refuses, as it does before the first unlock. The next launch finishes.
        device.keys(study).isLocked = true
        await profiles.remove(study)
        XCTAssertEqual(try fixture.removalMarkers(), [study])
        device.keys(study).isLocked = false
        XCTAssertNotNil(device.keys(study).data)
        let restarted = fixture.launch().profile
        let reopened = BrowserProfiles(original: restarted, support: fixture.directory)
        let erased = await reopened.retryRemovals().value
        XCTAssertTrue(erased)
        XCTAssertNil(device.keys(study).data)

        device.isOffline.withLock { $0 = false }
        await restarted.sync.load()
        await restarted.sync.refresh()
        XCTAssertEqual(restarted.sync.stage, .connected, "Another profile's account goes on")
        XCTAssertEqual(restarted.sync.overview?.devices.count, 1)
    }
}
#endif
#endif
