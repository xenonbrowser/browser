#if XENON_FEATURE_SYNC
import Foundation
import Testing
@testable import XenonCore

/// Two profiles of one installation, as Settings sees their accounts.
@MainActor
struct SyncModelTests {
    @Test func guideCloseFollowsTheCurrentAccountAndKitStep() {
        func step(_ stage: SyncModel.Stage, recovering: Bool = false, kit: Bool = false,
                  checks: Bool = false, signingIn: Bool = false) -> SyncGuideState.Step {
            SyncGuideState.step(stage: stage, recovering: recovering, hasKit: kit, checks: checks, signingIn: signingIn)
        }
        #expect(step(.signedOut).close == .stopTour)
        #expect(step(.signedIn(.empty)).close == .confirm)
        #expect(step(.signedIn(.ready)) == .unlock)
        #expect(step(.signedIn(.ready), recovering: true) == .recover)
        #expect(step(.signedIn(.erasing)) == .erasing)
        #expect(step(.comparing(phrase: "sample")).close == .abandonPairing)
        #expect(step(.connected, signingIn: true) == .preparing)
        #expect(step(.connected, kit: true) == .kit)
        #expect(step(.connected, kit: true, checks: true) == .check)
        #expect(step(.connected, kit: true, checks: true).close == .confirm)
        #expect(step(.connected).close == .dismiss)
    }

    private let service: SyncPreview
    private let clock = Clock()

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var passed: TimeInterval = 0
        var now: Date { lock.withLock { Date().addingTimeInterval(passed) } }
        func advance(_ seconds: TimeInterval) { lock.withLock { passed += seconds } }
    }

    init() {
        let clock = clock
        service = SyncPreview(now: { clock.now })
    }

    private struct Profile {
        let model: SyncModel
        let store: SyncMemoryStore
        let defaults: UserDefaults
    }

    private func profile(_ name: String, store: SyncMemoryStore = .init(), defaults: UserDefaults? = nil) -> Profile {
        let service = service, clock = clock, defaults = defaults ?? UserDefaults(suiteName: "sync-\(name)-\(UUID())")!
        return Profile(model: SyncModel(owner: name, defaults: defaults, hosted: .simulated) { hosted, _ in
            SyncAccount(hosted: hosted, store: store.store, transport: service.transport, now: { clock.now })
        }, store: store, defaults: defaults)
    }

    private func connect(_ profile: Profile, as person: String) async {
        await profile.model.load()
        profile.model.signIn(with: .passkey, creating: true, using: service.signIn(as: person))
        await profile.model.task?.value
        #expect(profile.model.stage == .signedIn(.empty))
        profile.model.setUp(name: "iPhone")
        await profile.model.task?.value
        #expect(profile.model.stage == .connected)
    }

    @Test func aProfileWithoutAnAccountSendsNothing() async {
        let work = profile("work")
        #expect(SyncModel.mark(in: work.defaults) == nil)
        await work.model.loadProfile()
        await work.model.load()
        await work.model.refresh()
        #expect(work.model.stage == .signedOut)
        #expect(await service.requestCount == 0)
    }

    @Test func anAccountConnectsToOneProfile() async throws {
        let personal = profile("personal"), work = profile("work")
        work.model.otherOwner = { personal.model.has($0) ? "personal" : nil }
        await connect(personal, as: "alex")
        await work.model.load()
        work.model.signIn(with: .passkey, creating: false, using: service.signIn(as: "alex"))
        await work.model.task?.value
        #expect(work.model.takenBy == "personal")
        #expect(work.model.stage == .signedOut)
        #expect(work.store.data == nil)
        #expect(await work.model.account.signedInAccount == nil)

        personal.model.disconnect()
        await personal.model.task?.value
        #expect(personal.model.stage == .signedOut && personal.store.data == nil && !personal.model.isMarked)
        work.model.signIn(with: .passkey, creating: false, using: service.signIn(as: "alex"))
        await work.model.task?.value
        #expect(work.model.takenBy == nil)
        // The account wants new keys: the profile that left still knows the old ones.
        #expect(work.model.stage == .signedIn(.rotate))
    }

    @Test func theNameAndPictureFollowTheAccountAndLeaveWithIt() async throws {
        let work = profile("work")
        await connect(work, as: "alex")
        #expect(work.model.profile?.name == nil)
        let id = try #require(await work.model.account.signedInAccount)
        await service.edit(id) { $0.name = "Alex" }
        await work.model.refresh()
        #expect(work.model.profile?.name == "Alex")

        // The next launch finds the account without asking the person anything.
        let relaunched = profile("work", store: work.store, defaults: work.defaults)
        await relaunched.model.loadProfile()
        #expect(relaunched.model.profile?.name == "Alex")
        relaunched.model.disconnect()
        await relaunched.model.task?.value
        #expect(relaunched.model.profile == nil)
    }

    @Test func keysOfAnEarlierInstallationAreDropped() async {
        let before = profile("original")
        await connect(before, as: "alex")
        let reinstalled = profile("original", store: before.store)
        await reinstalled.model.load()
        #expect(reinstalled.model.stage == .signedOut)
        #expect(before.store.data == nil)
    }

    /// The app can end after Disconnect erased the keys and before it dropped the mark.
    @Test func anInterruptedDisconnectFreesTheAccount() async throws {
        let first = profile("personal")
        await connect(first, as: "alex")
        _ = try await first.model.account.leave()
        #expect(first.model.isMarked)
        let relaunched = profile("personal", store: first.store, defaults: first.defaults)
        await relaunched.model.load()
        #expect(relaunched.model.stage == .signedOut)
        #expect(!relaunched.model.isMarked)
    }

    @Test func aClosedProfileKeepsNothingFromALateAnswer() async throws {
        let work = profile("work"), gate = SyncGate()
        await work.model.load()
        work.model.signIn(with: .passkey, creating: true, using: service.signIn(as: "alex"))
        await work.model.task?.value
        await service.fail("vault/initialize", with: .hold { await gate.pass() })
        work.model.setUp(name: "iPhone")
        await gate.arrived()
        let account = work.model.account, joining = work.model.task
        work.model.close()
        _ = try await account.leave()
        await gate.open()
        await joining?.value
        #expect(work.store.data == nil)
        #expect(work.model.stage != .connected)
    }

    @Test func nobodyIsLetInWithoutTheDeviceOwner() async throws {
        let personal = profile("personal"), joining = SyncMemoryStore()
        await connect(personal, as: "alex")
        let other = SyncAccount(hosted: .simulated, store: joining.store, transport: service.transport)
        try await other.signIn(with: .passkey, to: .enter, using: service.signIn(as: "alex"))
        let offer = try await other.requestPairing(name: "Mac")
        await personal.model.refresh()
        let request = try #require(personal.model.requests.first)

        personal.model.authorize = { _ in false }
        var confirmations = 0
        personal.model.answer(request, approving: true) { confirmations += 1 }
        await personal.model.task?.value
        #expect(confirmations == 0)
        #expect(try await other.collectPairing() == .waiting)
        #expect(personal.model.requests == [request] && personal.model.problem == nil)

        personal.model.authorize = { _ in true }
        personal.model.approve(scanned: "xenon-pair:1:other:other:other")
        #expect(personal.model.problem != nil && personal.model.work == nil)
        personal.model.approve(scanned: try #require(offer.code)) { confirmations += 1 }
        await personal.model.task?.value
        #expect(confirmations == 1)
        let phrase = try #require(personal.model.sharedPhrase)
        #expect(try await other.collectPairing() == .approved(phrase: phrase))
    }

    @Test func aSensitiveChangeWaitsForANewSignIn() async throws {
        let work = profile("work")
        await connect(work, as: "alex")
        await work.model.account.signOut()
        work.model.signIn(with: .passkey, creating: false, using: service.signIn(as: "alex"))
        await work.model.task?.value
        let id = try #require(await work.model.account.signedInAccount)
        clock.advance(600)
        var removed = false
        work.model.erase(deletingAccount: true) { removed = true }
        await work.model.task?.value
        #expect(work.model.needsConfirmation && !removed)
        #expect(await service.account(id) != nil)
        work.model.confirm(with: .passkey, using: service.signIn(as: nil))
        await work.model.task?.value
        #expect(!work.model.needsConfirmation && !removed, "Closing the sign-in changes nothing.")
        work.model.erase(deletingAccount: true) { removed = true }
        await work.model.task?.value
        work.model.confirm(with: .passkey, using: service.signIn(as: "alex"))
        await work.model.task?.value
        #expect(removed && work.model.stage == .signedOut && work.store.data == nil)
        #expect(await service.account(id) == nil)
    }

    @Test func productionAndStagingShareNothing() {
        let production = SyncService.Hosted.production, staging = SyncService.Hosted.staging
        #expect([staging.accounts, staging.deployment].map(\.absoluteString)
                == ["https://auth-staging.xenonbrowser.com", "https://sync-staging.xenonbrowser.com"])
        #expect(staging.relyingParty == "account-staging.xenonbrowser.com")
        #expect([production.accounts, production.deployment].map(\.absoluteString)
                == ["https://auth.xenonbrowser.com", "https://sync.xenonbrowser.com"])
        #expect(production.relyingParty == "account.xenonbrowser.com")
        #expect(SyncAccount.Store.service(production) != SyncAccount.Store.service(staging))
    }

    @Test func theServiceOnlyChangesWithoutAnAccount() async {
        let work = profile("work")
        await connect(work, as: "alex")
        work.model.use(.staging)
        #expect(work.model.hosted == .simulated)
        work.model.disconnect()
        await work.model.task?.value
        work.model.use(.staging)
        #expect(work.model.hosted == .staging && work.model.stage == .signedOut)
    }
}
#endif
