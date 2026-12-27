#if XENON_FEATURE_SYNC
import Foundation
import Testing
@testable import XenonCore

/// A profile's place in the keychain, in memory.
final class SyncMemoryStore: @unchecked Sendable {
    private let lock = NSLock()
    private var kept: Data?
    private var locked = false

    var data: Data? { lock.withLock { kept } }
    var isLocked: Bool { get { lock.withLock { locked } } set { lock.withLock { locked = newValue } } }

    var store: SyncAccount.Store {
        .init(read: { try self.lock.withLock { if self.locked { throw CocoaError(.fileReadNoPermission) }; return self.kept } },
              write: { data in try self.lock.withLock { if self.locked { throw CocoaError(.fileWriteNoPermission) }; self.kept = data } })
    }
}

/// Lets a test stop a request and see that it arrived.
actor SyncGate {
    private var isOpen = false, hasArrived = false
    private var waiting: [CheckedContinuation<Void, Never>] = [], watching: [CheckedContinuation<Void, Never>] = []

    func pass() async {
        hasArrived = true
        watching.forEach { $0.resume() }
        watching = []
        if !isOpen { await withCheckedContinuation { waiting.append($0) } }
    }
    func arrived() async { if !hasArrived { await withCheckedContinuation { watching.append($0) } } }
    func open() {
        isOpen = true
        waiting.forEach { $0.resume() }
        waiting = []
    }
}

struct SyncAccountTests {
    private let service = SyncPreview()

    private func profile(_ store: SyncMemoryStore = .init()) -> SyncAccount {
        SyncAccount(hosted: .simulated, store: store.store, transport: service.transport)
    }

    private func connected(_ store: SyncMemoryStore = .init(), as person: String = "alex", name: String = "iPhone")
        async throws -> (account: SyncAccount, kit: RecoveryKit) {
        let account = profile(store)
        try await account.signIn(with: .passkey, to: .create, using: service.signIn(as: person))
        return (account, try await account.setUp(name: name))
    }

    /// A second device of `person`'s account, let in by `approver`.
    private func joined(_ approver: SyncAccount, as person: String = "alex", name: String,
                        store: SyncMemoryStore = .init()) async throws -> SyncAccount {
        let account = profile(store)
        try await account.signIn(with: .passkey, to: .enter, using: service.signIn(as: person))
        let offer = try await account.requestPairing(name: name)
        let request = try #require(try await approver.pairingRequests().first)
        #expect(request.phrase == offer.phrase)
        #expect(try await account.collectPairing() == .waiting)
        #expect(try await approver.answer(request, approving: true))
        #expect(try await account.collectPairing() == .approved(phrase: approver.keyPhrase))
        #expect(try await !account.isConnected, "An unconfirmed key never connects a profile.")
        try await account.finishPairing()
        return account
    }

    // MARK: Signing in

    private enum Step: Sendable { case passkey(SyncAccount.Purpose), github(SyncAccount.Purpose), attachEmail, email, signOut }

    /// What the app does in each recorded case. Two cases are missing because this client cannot make their requests:
    /// it never mixes the state of two attempts, and it only ever names its own callback.
    private static let recorded: [(name: String, steps: [Step], problem: SyncProblem?)] = [
        ("social: create an account, then sign in to it again", [.github(.enter), .github(.enter), .signOut], nil),
        ("social: re-authenticate with the linked identity only", [.github(.enter), .github(.confirm), .github(.confirm)],
         .refused(status: 401, code: "denied")),
        ("social: link a provider to a signed-in account", [.passkey(.create), .github(.add), .github(.enter)], nil),
        ("social: an identity on another account is not linked", [.github(.enter), .passkey(.create), .github(.add)],
         .refused(status: 409, code: "conflict")),
        ("social: a code works once", [.github(.enter)], nil),
        ("social: a code expires after two minutes", [.github(.enter)], .refused(status: 401, code: "denied")),
        ("social: cancelled at the provider", [.github(.enter)], .signInPage("access_denied")),
        ("social: expired at the provider after ten minutes", [.github(.enter)], .signInPage("expired")),
        ("social: closed registration refuses a new account and spends the code", [.github(.enter)],
         .refused(status: 403, code: "closed")),
        ("passkey: create an account, then sign in to it again", [.passkey(.create), .passkey(.enter)], nil),
        ("passkey: closed registration refuses to begin", [.passkey(.create)], .refused(status: 403, code: "closed")),
        ("email: attach an address, then sign in with a code", [.passkey(.create), .attachEmail, .email], nil),
    ]

    /// Answers with the recorded replies, and only to the recorded requests.
    private actor Recording {
        private var steps: [[String: Any]]
        init(_ json: Data) throws { steps = try JSONSerialization.jsonObject(with: json) as! [[String: Any]] }

        private func next(_ key: String) -> [String: Any]? {
            while !steps.isEmpty {
                let step = steps.removeFirst()
                if step[key] != nil { return step }
            }
            return nil
        }

        func answer(_ request: URLRequest) throws -> (Data, HTTPURLResponse) {
            let sent = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? NSDictionary } ?? [:]
            let step: [String: Any]
            if sent["path"] as? String == "version:version" {
                step = ["status": 200, "reply": ["status": "success", "value": try SyncFixture.offer()]]
            } else {
                step = try #require(next("path"))
                #expect(request.url?.lastPathComponent == (step["path"] as? String)?.components(separatedBy: "/").last)
                #expect(sent == step["body"] as? NSDictionary)
                #expect(request.value(forHTTPHeaderField: "Authorization") == (step["token"] as? String).map { "Bearer " + $0 })
                #expect(request.value(forHTTPHeaderField: "Origin") == nil)
            }
            return (try JSONSerialization.data(withJSONObject: step["reply"]!),
                    HTTPURLResponse(url: request.url!, statusCode: step["status"] as! Int, httpVersion: nil, headerFields: nil)!)
        }

        func returned(from start: URL) throws -> URL {
            let step = try #require(next("open"))
            #expect(start.absoluteString == step["open"] as? String)
            return try #require(URL(string: step["returns"] as? String ?? ""))
        }

        /// The credential is made between two requests, so it is read from the next one.
        func credential() throws -> SyncPasskeyCredential {
            let step = try #require(steps.first { $0["credential"] != nil })
            let body = try #require(step["body"] as? [String: Any]), response = try #require(body["response"] as? [String: String])
            func data(_ key: String) throws -> Data { try SyncCrypto.decode(try #require(response[key])) }
            return SyncPasskeyCredential(id: try SyncCrypto.decode(try #require(body["id"] as? String)), clientData: try data("clientDataJSON"),
                                         proof: response["attestationObject"] != nil ? .created(attestation: try data("attestationObject"))
                                             : .signedIn(authenticatorData: try data("authenticatorData"), signature: try data("signature"),
                                                         user: try data("userHandle")))
        }

        func mailedCode() throws -> String { try #require(next("mail")?["code"] as? String) }
    }

    @Test(arguments: recorded.indices) func signInMatchesTheRecordedService(index: Int) async throws {
        let expected = Self.recorded[index]
        let cases = try #require(try SyncFixture.json("native-sign-in-v1")["cases"] as? [[String: Any]])
        let steps = try #require(cases.first { $0["name"] as? String == expected.name }?["steps"])
        let json = String(decoding: try JSONSerialization.data(withJSONObject: steps, options: .withoutEscapingSlashes), as: UTF8.self)
        let recording = try Recording(Data(json.replacing("sync.example.test", with: SyncService.Hosted.production.relyingParty).utf8))
        let account = SyncAccount(hosted: .production, store: SyncMemoryStore().store,
                                  transport: .init { try await recording.answer($0) },
                                  now: { Date(timeIntervalSince1970: 1_767_225_600) })
        let person = SyncSignIn(passkey: { _ in try await recording.credential() },
                                page: { start, _ in try await recording.returned(from: start) })
        var problem: SyncProblem?
        for step in expected.steps {
            #expect(problem == nil)
            do {
                switch step {
                case .passkey(let purpose): try await account.signIn(with: .passkey, to: purpose, using: person)
                case .github(let purpose): try await account.signIn(with: .provider(.github), to: purpose, using: person)
                case .attachEmail, .email:
                    var attaching = false
                    if case .attachEmail = step { attaching = true }
                    let challenge = try await account.beginEmail("alex@example.test", attaching: attaching)
                    try await account.finishEmail(challenge, code: recording.mailedCode(), attaching: attaching)
                case .signOut: await account.signOut()
                }
            } catch let refused as SyncProblem { problem = refused }
        }
        #expect(problem == expected.problem)
    }

    @Test func nothingSecretGoesToAServiceThatIsNotTheChosenOne() async throws {
        let asked = SyncMemoryStore()
        let account = SyncAccount(hosted: .production, store: SyncMemoryStore().store, transport: .init { request in
            #expect(asked.data == nil, "Only the version may be asked.")
            try asked.store.write(request.httpBody ?? Data())
            let reply: [String: Any] = ["status": "success", "value": ["apiVersion": "v1", "protocolVersion": 1]]
            return (try JSONSerialization.data(withJSONObject: reply),
                    HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        await #expect(throws: SyncProblem.incompatible) {
            try await account.signIn(with: .passkey, to: .create, using: service.signIn(as: "alex"))
        }
        await #expect(throws: SyncProblem.superseded) { try await account.overview() }
    }

    @Test func anEmailCodeCannotCreateOrChangeAnAccount() async throws {
        let account = profile()
        await #expect(throws: SyncProblem.refused(status: 401, code: "denied")) {
            try await account.finishEmail(account.beginEmail("new@example.test", attaching: false), code: SyncPreview.code, attaching: false)
        }
        try await account.signIn(with: .provider(.apple), to: .enter, using: service.signIn(as: "alex"))
        try await account.finishEmail(account.beginEmail("alex@example.test", attaching: true), code: SyncPreview.code, attaching: true)
        await account.signOut()
        try await account.finishEmail(account.beginEmail("alex@example.test", attaching: false), code: SyncPreview.code, attaching: false)
        #expect(try await account.inventory().email)
        let sent = await service.requestCount
        await #expect(throws: SyncProblem.signInNeeded) { try await account.remove(.email) }
        await #expect(throws: SyncProblem.signInNeeded) { try await account.erase(deletingAccount: true) }
        #expect(await service.requestCount == sent)
    }

    @Test func aConnectedProfileOnlyManagesItsOwnAccount() async throws {
        let (account, _) = try await connected()
        await account.signOut()
        await #expect(throws: SyncProblem.otherAccount) {
            try await account.signIn(with: .provider(.google), to: .enter, using: service.signIn(as: "blair"))
        }
        #expect(await account.signedInAccount == nil)
    }

    // MARK: Keys

    @Test func aKitIsConfirmedOnceAndSpentByRecovery() async throws {
        let store = SyncMemoryStore(), (account, kit) = try await connected(store)
        #expect(try await account.overview().kit == .unconfirmed)
        let typed = kit.text.lowercased().replacing("https", with: "https").components(separatedBy: "\n").map { "  " + $0 }
        // The names and the code may be typed in any case, the identifiers may not.
        await #expect(throws: SyncProblem.kitOtherAccount) { try await account.confirmKit(typed.joined(separator: "\n")) }
        await #expect(throws: SyncProblem.kitUnreadable) { try await account.confirmKit("Code: " + kit.code) }
        let wrongCode = kit.code.hasPrefix("0") ? "1" + kit.code.dropFirst() : "0" + kit.code.dropFirst()
        await #expect(throws: SyncProblem.kitMismatch) { try await account.confirmKit(kit.text.replacing(kit.code, with: wrongCode)) }
        try await account.confirmKit("My notes\n" + kit.text.replacing(kit.code, with: kit.code.lowercased().replacing("-", with: " ")))
        #expect(try await account.overview().kit == .confirmed)

        let lost = profile()
        try await lost.signIn(with: .passkey, to: .enter, using: service.signIn(as: "alex"))
        let next = try await lost.recover(with: kit.text, name: "New iPhone")
        #expect(try await lost.keyPhrase == account.keyPhrase)
        #expect(Set(try await account.overview().devices.map(\.name)) == ["iPhone", "New iPhone"])
        let third = profile()
        try await third.signIn(with: .passkey, to: .enter, using: service.signIn(as: "alex"))
        await #expect(throws: SyncProblem.kitOutdated) { try await third.recover(with: kit.text, name: "Third") }
        #expect(try await !third.isConnected)
        await #expect(throws: SyncProblem.kitOutdated) { try await account.confirmKit(next.text) }

        // Neither the key nor the code is ever sent.
        let root = try JSONDecoder().decode(SyncAccount.Saved.self, from: try #require(store.data)).device!.root.key
        for body in await service.bodies {
            let text = String(decoding: body, as: UTF8.self)
            #expect(!text.contains(root) && !text.contains(kit.code) && !text.contains(next.code))
        }
    }

    @Test func removingADeviceChangesTheKeysForTheRest() async throws {
        let (first, _) = try await connected(), second = try await joined(first, name: "iPad")
        let lost = try await joined(first, name: "Lost phone")
        let before = try await first.keyPhrase
        let target = try #require(try await first.overview().devices.first { $0.name == "Lost phone" })
        _ = try await first.remove(device: target.id)
        #expect(try await first.keyPhrase != before)
        // The iPad takes the new key up by itself, and only because the old one vouches for it.
        #expect(try await second.overview().devices.map(\.name) == ["iPhone", "iPad"])
        #expect(try await second.keyPhrase == first.keyPhrase)
        await #expect(throws: SyncProblem.accessLost) { try await lost.overview() }
        let sent = await service.requestCount
        await #expect(throws: SyncProblem.accessLost) { try await lost.overview() }
        #expect(await service.requestCount == sent, "A device that lost access stops asking.")
    }

    @Test func noKeyGoesToADeviceNobodyVouchedFor() async throws {
        let (account, _) = try await connected()
        let id = try #require(await account.signedInAccount)
        await service.edit(id) { $0.devices.append(.init(id: "added", publicKey: SyncCrypto.KeyPair().publicKey, verifier: "")) }
        #expect(try await account.overview().devices.contains { $0.id == "added" && $0.name == nil })
        await #expect(throws: SyncProblem.deviceUnverified) { try await account.changeKeys() }
        await #expect(throws: SyncProblem.deviceUnverified) { try await account.rename("added", to: "Trusted") }
    }

    @Test func aRootTheServiceMadeUpIsRefused() async throws {
        let (account, _) = try await connected()
        let id = try #require(await account.signedInAccount), phrase = try await account.keyPhrase
        let device = try #require(await service.account(id)?.devices.first)
        let forged = SyncRoot(generation: 2, key: SyncCrypto.randomSecret())
        let given = try SyncCrypto.give(forged.key, to: device.publicKey,
                                        context: SyncCrypto.context("xenon-sync/rekey/v1", id, 2, device.id))
        let keyring = try SyncKeyring.seal([SyncRoot(generation: 1, key: SyncCrypto.randomSecret())], accountId: id, under: forged)
        await service.edit(id) {
            $0.generation = 2
            $0.keyring = keyring
            $0.devices[0].wrap = SyncCrypto.json([given.senderKey, given.sealed])
        }
        await #expect(throws: SyncCrypto.Failure.unreadable) { try await account.overview() }
        #expect(try await account.keyPhrase == phrase)
    }

    @Test func aDeniedOrAbandonedRequestLeavesNothing() async throws {
        let (approver, _) = try await connected(), store = SyncMemoryStore(), account = profile(store)
        try await account.signIn(with: .passkey, to: .enter, using: service.signIn(as: "alex"))
        _ = try await account.requestPairing(name: "iPad")
        #expect(try await approver.answer(try #require(try await approver.pairingRequests().first), approving: false))
        #expect(try await account.collectPairing() == .denied)

        // Approved, but the phrases did not match: the device is taken out again.
        _ = try await account.requestPairing(name: "iPad")
        #expect(try await approver.answer(try #require(try await approver.pairingRequests().first), approving: true))
        guard case .approved = try await account.collectPairing() else { return #expect(Bool(false), "not approved") }
        #expect(try await approver.overview().devices.count == 2)
        await account.discardPairing()
        #expect(try await approver.overview().devices.count == 1)
        #expect(store.data == nil)
    }

    // MARK: Lost and late answers

    @Test func anInterruptedSetupIsFinishedLater() async throws {
        // The answer is lost, and the account shows that the request counted.
        await service.fail("vault/initialize", with: .loseAnswer)
        let (account, kit) = try await connected()
        try await account.confirmKit(kit.text)

        // The app is closed before it could look.
        let store = SyncMemoryStore(), interrupted = profile(store)
        try await interrupted.signIn(with: .passkey, to: .create, using: service.signIn(as: "blair"))
        await service.fail("vault/initialize", with: .loseAnswer)
        await service.fail("inventory", with: .refuse(503, "unavailable"))
        await #expect(throws: SyncProblem.refused(status: 503, code: "unavailable")) { try await interrupted.setUp(name: "iPhone") }
        let relaunched = profile(store)
        #expect(try await !relaunched.isConnected)
        try await relaunched.signIn(with: .passkey, to: .enter, using: service.signIn(as: "blair"))
        #expect(try await relaunched.resumeJoining())
        try await relaunched.confirmKit(relaunched.replaceKit().text)
        #expect(try await relaunched.overview().devices.map(\.name) == ["iPhone"])
    }

    @Test func aLateAnswerNeverReachesTheNextAccount() async throws {
        let store = SyncMemoryStore(), (account, _) = try await connected(store)
        let gate = SyncGate()
        await service.fail("profile:forDevice", with: .hold { await gate.pass() })
        let late = Task { try await account.profile() }
        await gate.arrived()
        #expect(try await account.disconnect())
        #expect(store.data == nil)
        try await account.signIn(with: .passkey, to: .create, using: service.signIn(as: "blair"))
        _ = try await account.setUp(name: "iPhone")
        let kept = store.data
        await gate.open()
        await #expect(throws: SyncProblem.superseded) { try await late.value }
        #expect(store.data == kept)
    }

    @Test func aSetupThatOutlastsItsKeysConnectsNothing() async throws {
        let store = SyncMemoryStore(), account = profile(store), gate = SyncGate()
        try await account.signIn(with: .passkey, to: .create, using: service.signIn(as: "alex"))
        await service.fail("vault:describe", with: .hold { await gate.pass() })
        let late = Task { try await account.setUp(name: "iPhone") }
        await gate.arrived()
        _ = try await account.disconnect()
        await gate.open()
        await #expect(throws: SyncProblem.superseded) { try await late.value }
        #expect(store.data == nil)
    }

    @Test func disconnectingNeedsNoNetwork() async throws {
        let store = SyncMemoryStore(), (account, _) = try await connected(store)
        let id = try #require(await account.signedInAccount)
        await service.fail("vault:revoke", with: .refuse(503, "unavailable"))
        #expect(try await !account.disconnect(), "The account still lists the device, and the person is told.")
        #expect(store.data == nil)
        #expect(await service.account(id)?.devices.first?.active == true)
        let sent = await service.requestCount
        await #expect(throws: SyncProblem.superseded) { try await account.overview() }
        #expect(await service.requestCount == sent)
    }

    @Test func twoProfilesKeepTheirAccountsAcrossARelaunch() async throws {
        let stores = [SyncMemoryStore(), SyncMemoryStore()]
        for (store, person) in zip(stores, ["alex", "blair"]) {
            let (account, _) = try await connected(store, as: person, name: person)
            let id = try #require(await account.signedInAccount)
            await service.edit(id) { $0.name = person }
        }
        for (store, person) in zip(stores, ["alex", "blair"]) {
            let account = profile(store)
            #expect(try await account.profile().name == person)
            #expect(try await account.overview().devices.map(\.name) == [person])
        }
    }

    @Test func aLockedKeychainIsNotAnEmptyOne() async throws {
        let store = SyncMemoryStore()
        _ = try await connected(store)
        store.isLocked = true
        let account = profile(store)
        await #expect(throws: SyncProblem.storage) { try await account.isConnected }
        store.isLocked = false
        #expect(try await account.isConnected)
    }

    // MARK: Export

    @Test func anExportOpensWhatItCanAndHoldsNoKey() async throws {
        let made = try SyncFixture.json("hosted-keys-v1"), id = try #require(made["accountId"] as? String)
        let token = SyncCrypto.randomSecret(), root = try #require(made["root"] as? String), deviceId = made["deviceId"] as! String
        let identity: SyncCrypto.KeyPair = try SyncFixture.decode(made["identity"])
        let device = SyncDevice(service: .hosted(.simulated), accountId: id, deviceId: deviceId, token: token,
                                root: SyncRoot(generation: 3, key: root), identity: identity)
        let store = SyncMemoryStore()
        try store.store.write(JSONEncoder().encode(SyncAccount.Saved(device: device)))
        await service.add(.init(id: id, generation: 3, devices: [.init(id: deviceId, publicKey: identity.publicKey,
                                                                        verifier: SyncCrypto.verifier(of: token))]))
        let point = try #require(made["point"] as? [String: Any]), text = Data((point["text"] as! String).utf8)
        let operation = try #require(made["operation"] as? [String: Any])
        var damaged = operation
        damaged["operationType"] = "delete"
        for (function, answer) in [
            "points:list": ["points": [["id": point["id"], "codec": point["codec"], "createdAt": 1]]],
            "points:read": ["bytes": text.base64EncodedString(), "chunks": 1, "sha256": SyncCrypto.verifier(of: point["text"] as! String)],
        ] as [String: [String: Any]] { await service.store(try JSONSerialization.data(withJSONObject: answer), for: function) }
        await service.store(try JSONSerialization.data(withJSONObject: ["rows": [operation, damaged], "cursor": "x", "done": true]),
                            for: "archive:read")
        let file = try await profile(store).export()
        let exported = try #require(try JSONSerialization.jsonObject(with: file) as? [String: Any])
        let operations = try #require(exported["operations"] as? [[String: Any]])
        #expect(operations[0]["payload"] as? NSDictionary == ["title": "Example"])
        #expect(operations[1]["payload"] as? NSDictionary == ["unreadable": true])
        let points = try #require(exported["restorePoints"] as? [[String: Any]])
        #expect(points[0]["content"] as? NSDictionary == point["plain"] as? NSDictionary)
        let written = String(decoding: file, as: UTF8.self)
        #expect(!written.contains(root) && !written.contains(token) && !written.contains(identity.privateKey))
    }

    @Test func startingOverAndDeletingDisconnect() async throws {
        let store = SyncMemoryStore(), (account, _) = try await connected(store), other = try await joined(account, name: "iPad")
        let id = try #require(await account.signedInAccount)
        try await account.erase(deletingAccount: false)
        #expect(store.data == nil)
        await #expect(throws: SyncProblem.accessLost) { try await other.overview() }
        #expect(try await account.inventory().vault == .empty)
        try await account.erase(deletingAccount: true)
        #expect(await service.account(id) == nil)
        #expect(await account.signedInAccount == nil)
    }
}

/// One account on a server someone runs, with the synthetic password vectors.
private actor SyncServer {
    private var access = "", refresh = "", refreshes = 0
    private(set) var devices: Set<String> = []
    private(set) var log: [String] = []
    private var request: (publicKey: String, answer: [String: Any]?)?
    let registration: [String: Any]
    init() throws {
        registration = try #require((try SyncFixture.json("protocol-v1")["customAccount"] as? [String: Any])?["registration"] as? [String: Any])
    }

    func expireAccess() { access = "expired" }
    func dropDevice() { (access, refresh) = ("dropped", "dropped") }
    func approve(_ root: String) throws {
        let given = try SyncCrypto.give(root, to: request!.publicKey, context: Data("request".utf8))
        request!.answer = ["encryptedAccountKey": given.sealed, "approverPublicKey": given.senderKey]
    }

    private func credentials() -> [String: Any] {
        (access, refresh) = (SyncCrypto.randomSecret(), SyncCrypto.randomSecret())
        return ["accessToken": access, "refreshToken": refresh]
    }

    private func enroll() -> [String: Any] {
        devices.insert("device")
        return credentials().merging(["deviceId": "device", "accountKeyVersion": 1]) { $1 }
    }

    func answer(_ request: URLRequest) throws -> (Data, HTTPURLResponse) {
        let path = request.url!.path().replacing("/api/xenon/v1/", with: "")
        let body = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        let signedIn = request.value(forHTTPHeaderField: "Authorization") == "Bearer " + access
        log.append(path)
        var status = 200, reply: Any = [String: Any]()
        switch path {
        case "version": reply = try #require((try SyncFixture.json("protocol-v1")["offers"] as? [String: [String: Any]])?["custom"])
        case "auth/prelogin": reply = ["kdfSalt": registration["kdfSalt"], "kdfParams": registration["kdfParams"]]
        case "devices/register":
            #expect(body["password"] == nil)
            if body["authKey"] as? String == registration["authKey"] as? String {
                reply = enroll().merging(["wrappedAccountKey": registration["wrappedAk"]!]) { $1 }
            } else { (status, reply) = (401, ["error": "invalid_credentials"]) }
        case "auth/requests":
            self.request = (body["publicKey"] as! String, nil)
            reply = ["id": "request", "secret": "secret", "expiresAt": "2099-01-01T00:00:00.000Z"]
        case "auth/requests/request/poll":
            reply = self.request?.answer.map { $0.merging(enroll()) { $1 }.merging(["status": "approved"]) { $1 } } ?? ["status": "pending"]
        case "devices/credentials/refresh":
            if body["refreshToken"] as? String == refresh { reply = credentials() } else { (status, reply) = (401, ["error": "unauthorized"]) }
        case "devices/auth-requests": if signedIn { reply = [Any]() } else { status = 401 }
        case "devices/self/revoke": if signedIn { devices.remove("device") } else { status = 401 }
        default: status = 404
        }
        return (try JSONSerialization.data(withJSONObject: reply),
                HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
}

struct SyncCustomServerTests {
    private let email = "sync@example.test", password = "correct horse battery staple"

    private func start() throws -> (server: SyncServer, service: SyncService, store: SyncMemoryStore, account: SyncAccount) {
        let server = try SyncServer(), store = SyncMemoryStore()
        return (server, try SyncService.custom(typed: "https://sync.example.test"), store,
                SyncAccount(hosted: .simulated, store: store.store, transport: .init { try await server.answer($0) }))
    }

    @Test func thePasswordJoinsAndStaysHere() async throws {
        let (server, service, store, account) = try start()
        await #expect(throws: SyncProblem.refused(status: 401, code: "invalid_credentials")) {
            try await account.connect(to: service, email: email, password: "wrong", name: "iPhone")
        }
        #expect(store.data == nil)
        try await account.connect(to: service, email: email, password: password, name: "iPhone")
        let root = try #require(try SyncFixture.json("extension-vectors")["akB64"] as? String)
        #expect(try await account.keyPhrase == SyncCrypto.keyPhrase(root))

        // Two requests at once share one new token, since the server takes each refresh token once.
        await server.expireAccess()
        async let first = account.pairingRequests(), second = account.pairingRequests()
        let requests = try await first + second
        #expect(requests.isEmpty)
        #expect(await server.log.filter { $0 == "devices/credentials/refresh" }.count == 1)

        // A relaunched app has only the refresh token.
        let relaunched = SyncAccount(hosted: .simulated, store: store.store, transport: .init { try await server.answer($0) })
        #expect(try await relaunched.pairingRequests().isEmpty)
        #expect(try await relaunched.disconnect())
        #expect(await server.devices.isEmpty)
        #expect(store.data == nil)
    }

    @Test func aDeviceTheServerDroppedHearsThatItLostItsAccess() async throws {
        let (server, service, _, account) = try start()
        try await account.connect(to: service, email: email, password: password, name: "iPhone")
        await server.dropDevice()
        await #expect(throws: SyncProblem.accessLost) { try await account.pairingRequests() }
    }

    @Test func anotherDeviceLetsThisOneIn() async throws {
        let (server, service, store, account) = try start(), root = SyncCrypto.randomSecret()
        for matches in [false, true] {
            let offer = try await account.requestPairing(at: service, email: email, name: "iPhone")
            #expect(offer.code == nil)
            #expect(try await account.collectPairing() == .waiting)
            try await server.approve(root)
            #expect(try await account.collectPairing() == .approved(phrase: SyncCrypto.keyPhrase(root)))
            if matches { try await account.finishPairing() } else { await account.discardPairing() }
            #expect(await server.devices.isEmpty == !matches)
            #expect((store.data == nil) == !matches)
        }
        #expect(try await account.keyPhrase == SyncCrypto.keyPhrase(root))
    }
}

extension SyncFixture {
    static func offer() throws -> [String: Any] {
        try #require((try json("protocol-v1")["offers"] as? [String: [String: Any]])?["hosted"])
    }
}
#endif
