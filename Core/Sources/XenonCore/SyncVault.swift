#if XENON_FEATURE_SYNC
import Foundation

/// A request to join that another device has to approve. It lives in memory: the service forgets it in minutes.
struct SyncPairing {
    /// The keys of the device this becomes. Its root is filled in once an approval arrives.
    var device: SyncDevice
    let requestId: String
    /// Opens the approval. Used for this request only.
    let keys: SyncCrypto.KeyPair
    let expires: Date
    /// Proves the request on a custom server.
    var secret = ""
    var isApproved = false
}

/// Joining an account and keeping its keys (docs/encryption.md in xenonbrowser/sync). Every key is made and opened
/// here. The service only sees public keys, verifiers and sealed text.
extension SyncAccount {
    // MARK: Joining

    private struct Enrolled: Decodable { let deviceId: String; let generation: Int }

    /// Whether this profile is a device of an account.
    public var isConnected: Bool { get throws { try saved().device != nil } }

    /// Makes the first keys of the signed-in account. Gives back the kit to save, which exists nowhere else.
    public func setUp(name: String) async throws -> RecoveryKit {
        let session = try liveSession()
        // ponytail: a lost answer is only found again in generation 1. After a reset the generation is higher, and
        // the account is reset once more, as in the extension.
        let device = newDevice(session.accountId, SyncRoot(generation: 1, key: SyncCrypto.randomSecret()), name: name)
        return try await enroll(device, as: session) { device, kit in
            ("vault/initialize", ["device": device, "kit": kit])
        }
    }

    /// Joins with a saved kit in place of another device. That spends the kit, and the returned one replaces it.
    public func recover(with text: String, name: String) async throws -> RecoveryKit {
        struct Held: Decodable { let wrap: String; let keyring: String? }
        let session = try liveSession(), used = try readKit(text, for: session.accountId)
        let claim: [String: Any] = ["kitId": used.kitId, "generation": used.generation, "proof": used.proof]
        let held: Held
        do {
            held = try await manage("recovery/begin", claim, as: session)
        } catch SyncProblem.refused(status: 401, code: _) { throw SyncProblem.kitOutdated }
        guard let key = try? used.open(held.wrap) else { throw SyncProblem.kitMismatch }
        let root = SyncRoot(generation: used.generation, key: key)
        var device = newDevice(session.accountId, root, name: name)
        device.earlier = try SyncKeyring.open(held.keyring, accountId: session.accountId, under: root)
        return try await enroll(device, as: session) { device, kit in
            ("recovery/finish", claim.merging(["device": device, "kit": kit]) { $1 })
        }
    }

    private func newDevice(_ accountId: String, _ root: SyncRoot, name: String) -> SyncDevice {
        SyncDevice(service: .hosted(hosted), accountId: accountId, token: SyncCrypto.randomSecret(), root: root,
                   identity: .init(), name: SyncLabel.shortened(name))
    }

    private func wire(_ device: SyncDevice) -> [String: Any] {
        ["publicKey": device.identity!.publicKey, "verifier": SyncCrypto.verifier(of: device.token)]
    }

    /// Joins `session`'s account as `joining`, whose ID the service picks. The request can claim the account or spend
    /// a kit even if its answer never arrives, so the keys are stored first.
    private func enroll(_ joining: SyncDevice, as session: Session,
                        _ request: ([String: Any], [String: Any]) -> (path: String, body: [String: Any])) async throws -> RecoveryKit {
        guard try saved().device == nil else { throw SyncProblem.superseded }
        let made = try RecoveryKit.make(service: hosted.accounts.absoluteString, accountId: session.accountId,
                                        generation: joining.root.generation, root: joining.root.key)
        var joining = joining
        joining.kit = made.wire
        try save(Saved(joining: joining))
        let departures = departures
        let enrolled: Enrolled
        let (path, body) = request(wire(joining), made.wire.json)
        do {
            enrolled = try await manage(path, body, as: session)
        } catch let problem as SyncProblem {
            guard problem.leavesDoubt else {
                if departures == self.departures { try save(Saved()) }
                throw problem
            }
            guard let found = try await findJoined(joining, as: session) else { throw problem }
            enrolled = found
        }
        joining.deviceId = enrolled.deviceId
        joining.root = SyncRoot(generation: enrolled.generation, key: joining.root.key)
        // Keys that were dropped while the answer was on its way stay dropped.
        guard departures == self.departures else { throw SyncProblem.superseded }
        try await join(joining)
        return RecoveryKit(service: made.kit.service, accountId: session.accountId, generation: enrolled.generation,
                           kitId: made.kit.kitId, code: made.kit.code)
    }

    /// The device of the account that `joining`'s secret opens. Without one the request never counted, and what it
    /// left is dropped.
    private func findJoined(_ joining: SyncDevice, as session: Session) async throws -> Enrolled? {
        let inventory: Inventory = try await manage("inventory", as: session)
        for id in inventory.enrolled.reversed() {
            var candidate = joining
            candidate.deviceId = id
            let state: VaultState? = try await function(.query, "vault:state", candidate.proof)
            if state != nil { return Enrolled(deviceId: id, generation: joining.root.generation) }
        }
        if try saved().joining == joining { try save(Saved()) }
        return nil
    }

    /// Finishes joining the signed-in account if the app was cut off after the service took this device. The kit made
    /// then was never shown, so it has to be replaced.
    public func resumeJoining() async throws -> Bool {
        let session = try liveSession(), departures = departures
        guard var joining = try saved().joining, joining.accountId == session.accountId,
              let enrolled = try await findJoined(joining, as: session) else { return false }
        guard departures == self.departures else { throw SyncProblem.superseded }
        joining.deviceId = enrolled.deviceId
        try await join(joining)
        return true
    }

    /// Stores the enrolled device and tells the account's other devices its name.
    func join(_ device: SyncDevice) async throws {
        guard try saved().device == nil else { throw SyncProblem.superseded }
        try save(Saved(device: device))
        // Asked again whenever the devices are read, so a failure here is only a delay.
        try? await announceName()
        // The keys may have been dropped while the name was on its way.
        guard try saved().device?.deviceId == device.deviceId else { throw SyncProblem.superseded }
    }

    // MARK: Pairing

    /// What the person compares and scans on the device that approves.
    public struct PairingOffer: Equatable, Sendable {
        public let phrase: String
        /// Holds nothing secret. Nil on a custom server, whose devices compare the phrase.
        public let code: String?
        public let expires: Date
    }

    public func requestPairing(name: String) async throws -> PairingOffer {
        struct Begun: Decodable { let requestId, deviceId: String; let generation: Int; let expiresAt: Double }
        let session = try liveSession(), keys = SyncCrypto.KeyPair()
        var device = newDevice(session.accountId, SyncRoot(generation: 1, key: ""), name: name)
        let begun: Begun = try await manage("pairing/begin", ["publicKey": keys.publicKey, "device": wire(device)], as: session)
        device.deviceId = begun.deviceId
        device.root = SyncRoot(generation: begun.generation, key: "")
        let request = SyncPairing(device: device, requestId: begun.requestId, keys: keys,
                                  expires: Date(milliseconds: begun.expiresAt))
        pairing = request
        return PairingOffer(phrase: try SyncCrypto.requestPhrase(keys.publicKey),
                            code: PairingRequest.code(begun.requestId, begun.deviceId, keys.publicKey), expires: request.expires)
    }

    public enum PairingAnswer: Equatable, Sendable {
        case waiting, denied, expired
        /// The account has as many devices as it can. The request still waits.
        case full
        /// Approved. The phrase has to match the approving device's before the key counts.
        case approved(phrase: String)
    }

    /// Asks for the answer. An approval is handed out once.
    public func collectPairing() async throws -> PairingAnswer {
        guard var request = pairing else { throw SyncProblem.superseded }
        if request.isApproved { return .approved(phrase: try SyncCrypto.keyPhrase(request.device.root.key)) }
        if !request.device.isHosted { return try await collectCustomPairing(request) }
        let answer: Collected = try await function(.mutation, "vault:collect", [
            "accountId": request.device.accountId, "generation": request.device.root.generation,
            "token": request.device.token, "requestId": request.requestId,
        ])
        guard pairing?.requestId == request.requestId else { throw SyncProblem.superseded }
        switch answer {
        case .word("pending"): return .waiting
        case .word("quota"): return .full
        case .word("denied"):
            pairing = nil
            return .denied
        case .word:
            // A lost answer took the approval with it: the device was let in, but without the key.
            await discardPairing()
            return .expired
        case .grant(let grant):
            let device = request.device
            do {
                let key = try SyncCrypto.take(grant.grant, from: grant.approverKey, with: request.keys,
                                              context: Self.pairingContext(device, requestId: request.requestId))
                request.device.root = SyncRoot(generation: device.root.generation, key: key)
                request.device.earlier = try SyncKeyring.open(grant.keyring, accountId: device.accountId,
                                                              under: request.device.root)
            } catch {
                await discardPairing()
                throw error
            }
            request.isApproved = true
            pairing = request
            return .approved(phrase: try SyncCrypto.keyPhrase(request.device.root.key))
        }
    }

    private enum Collected: Decodable {
        struct Grant: Decodable { let approverKey, grant: String; let keyring: String? }
        case word(String), grant(Grant)

        init(from decoder: any Decoder) throws {
            if let word = try? decoder.singleValueContainer().decode(String.self) { self = .word(word); return }
            self = .grant(try Grant(from: decoder))
        }
    }

    /// Called once the person saw the same phrase on both devices.
    public func finishPairing() async throws {
        guard let request = pairing, request.isApproved else { throw SyncProblem.superseded }
        try await join(request.device)
        pairing = nil
    }

    /// Gives the request up. A device that was let in with a key nobody confirmed is taken out again.
    public func discardPairing() async {
        guard let request = pairing else { return }
        pairing = nil
        guard request.device.isHosted else {
            if request.isApproved { await discardCustom(request.device) }
            return
        }
        let _: Bool? = try? await function(.mutation, "vault:revoke",
                                           request.device.proof.merging(["target": request.device.deviceId]) { $1 })
    }

    static func pairingContext(_ device: SyncDevice, requestId: String) -> Data {
        SyncCrypto.context("xenon-sync/pairing/v1", device.accountId, device.root.generation, requestId, device.deviceId)
    }

    /// A device asking to join this account.
    public struct PairingRequest: Equatable, Identifiable, Sendable {
        public let id: String
        /// The new device's ID at the hosted service.
        let deviceId: String
        let publicKey: String
        /// Only a custom server passes on a name. The one asking chose it.
        public let name: String?
        /// `device` at the hosted service. A custom server also has `web` and `reset`.
        public let kind: String
        public let expires: Date

        public var phrase: String { (try? SyncCrypto.requestPhrase(publicKey)) ?? "" }

        static func code(_ id: String, _ deviceId: String, _ publicKey: String) -> String {
            "xenon-pair:1:\(id):\(deviceId):\(publicKey)"
        }
        func matches(scanned code: String) -> Bool { code == Self.code(id, deviceId, publicKey) }
    }

    public func pairingRequests() async throws -> [PairingRequest] {
        guard try device().isHosted else { return try await customPairingRequests() }
        struct Pending: Decodable { let requestId, deviceId, publicKey: String; let expiresAt: Double }
        let pending: [Pending] = try await call(.query, "vault:pending")
        return pending.map {
            PairingRequest(id: $0.requestId, deviceId: $0.deviceId, publicKey: $0.publicKey, name: nil, kind: "device",
                           expires: Date(milliseconds: $0.expiresAt))
        }
    }

    /// Hands this account's key to the device whose phrase the person compared, or turns it away. False if another
    /// device answered first or the request ended.
    public func answer(_ request: PairingRequest, approving: Bool) async throws -> Bool {
        let device = try device()
        guard device.isHosted else { return try await answerCustom(request, approving: approving) }
        guard approving else {
            return try await function(.mutation, "vault:deny", device.proof.merging(["requestId": request.id]) { $1 })
        }
        var requester = device
        requester.deviceId = request.deviceId
        let given = try SyncCrypto.give(device.root.key, to: request.publicKey,
                                        context: Self.pairingContext(requester, requestId: request.id))
        let answer: String = try await function(.mutation, "vault:approve", device.proof.merging([
            "requestId": request.id, "publicKey": request.publicKey, "approverKey": given.senderKey, "grant": given.sealed,
        ]) { $1 })
        return answer == "approved"
    }

    /// The phrase of this account's key, for comparing with the device that joins.
    public var keyPhrase: String { get throws { try SyncCrypto.keyPhrase(device().root.key) } }

    // MARK: Recovery kit

    private func readKit(_ text: String, for accountId: String) throws -> RecoveryKit {
        guard let kit = RecoveryKit(text) else { throw SyncProblem.kitUnreadable }
        guard kit.service == hosted.accounts.absoluteString, kit.accountId == accountId else { throw SyncProblem.kitOtherAccount }
        return kit
    }

    /// Proves that the saved copy opens this account: its code opens what was sealed with it, and that is the key
    /// this device has.
    public func confirmKit(_ text: String) async throws {
        let device = try device(), kit = try readKit(text, for: device.accountId)
        guard kit.generation == device.root.generation, let wire = device.kit, wire.kitId == kit.kitId else {
            throw SyncProblem.kitOutdated
        }
        guard (try? kit.open(wire.wrap)) == device.root.key else { throw SyncProblem.kitMismatch }
        let accepted: Bool = try await function(.mutation, "vault:confirmKit",
                                                device.proof.merging(["kitId": kit.kitId, "proof": kit.proof]) { $1 })
        guard accepted else { throw SyncProblem.kitOutdated }
        try update(device) { if $0.kit?.kitId == kit.kitId { $0.kit = nil } }
    }

    /// A new kit in place of one that was lost or never confirmed.
    public func replaceKit() async throws -> RecoveryKit {
        let _: VaultState = try await call(.query, "vault:state")
        let device = try device()
        let made = try RecoveryKit.make(service: hosted.accounts.absoluteString, accountId: device.accountId,
                                        generation: device.root.generation, root: device.root.key)
        // Stored first, so even after a lost answer this device can confirm the new kit.
        try update(device) { $0.kit = made.wire }
        let accepted: Bool = try await function(.mutation, "vault:replaceKit", device.proof.merging(["kit": made.wire.json]) { $1 })
        guard accepted else { throw SyncProblem.keysChanged }
        return made.kit
    }

    // MARK: Devices

    struct VaultState: Decodable {
        struct Kit: Decodable { let kitId: String; let confirmed: Bool }
        struct Label: Decodable { let sealed: String; let revision: Int }
        struct Listed: Decodable {
            let deviceId: String
            let active: Bool
            let publicKey: String?
            let label: Label?
        }
        let kit: Kit?
        let rotate: Bool
        let devices: [Listed]
    }

    public struct Overview: Equatable, Sendable {
        public struct Device: Equatable, Identifiable, Sendable {
            public let id: String
            /// Nil for a device that none of the account's devices vouched for.
            public let name: String?
            public let isThis: Bool
        }
        public enum Kit: Sendable { case none, unconfirmed, confirmed }

        public let kit: Kit
        /// A device was removed and still has the old keys, so nothing new is accepted until they change.
        public let needsNewKeys: Bool
        public let devices: [Device]
    }

    /// The account's kit and devices, as this device sees them.
    public func overview() async throws -> Overview {
        try? await announceName()
        let state: VaultState = try await call(.query, "vault:state")
        let device = try device()
        return Overview(kit: state.kit.map { $0.confirmed ? .confirmed : .unconfirmed } ?? .none, needsNewKeys: state.rotate,
                        devices: state.devices.filter(\.active).map {
            // This device needs nobody's word. Its name may not have reached the account yet.
            let isThis = $0.deviceId == device.deviceId
            return .init(id: $0.deviceId, name: vouched($0, by: device) ?? (isThis ? device.name : nil), isThis: isThis)
        })
    }

    /// The name of a listed device whose key a label under the account's key holds too.
    private func vouched(_ listed: VaultState.Listed, by device: SyncDevice) -> String? {
        guard let wire = listed.label,
              let label = SyncLabel(wire.sealed, revision: wire.revision, of: listed.deviceId, for: device),
              label.key == listed.publicKey else { return nil }
        return label.name
    }

    /// Another device's rename in between makes the revision stale, so it is read again once.
    public func rename(_ id: String, to name: String) async throws {
        for attempt in 0... {
            let state: VaultState = try await call(.query, "vault:state")
            guard let listed = state.devices.first(where: { $0.deviceId == id && $0.active }) else { throw SyncProblem.deviceGone }
            let device = try device(), isThis = id == device.deviceId
            guard isThis || vouched(listed, by: device) != nil, let identity = device.identity,
                  let key = isThis ? identity.publicKey : listed.publicKey else { throw SyncProblem.deviceUnverified }
            let revision = (listed.label?.revision ?? 0) + 1
            let sealed = try SyncLabel.seal(name: name, key: key, for: id, revision: revision, by: device)
            let result: String = try await function(.mutation, "vault:describe", device.proof.merging([
                "target": id, "sealed": sealed, "revision": revision,
            ]) { $1 })
            if result == "accepted" {
                if isThis { try update(device) { $0.name = nil } }
                return
            }
            if result != "conflict" || attempt > 0 { throw SyncProblem.keysChanged }
        }
    }

    private func announceName() async throws {
        let device = try device()
        if device.isHosted, !device.accessLost, let name = device.name { try await rename(device.deviceId, to: name) }
    }

    /// Takes another device out and changes the account's keys, so what is written from now on is closed to it.
    public func remove(device id: String) async throws -> RecoveryKit {
        let _: Bool = try await call(.mutation, "vault:revoke") { _ in ["target": id] }
        return try await changeKeys(after: id)
    }

    /// Gives the account a new root key, sealed to every remaining device, and a new kit. Refused while a device is
    /// listed that nobody vouched for, or the removed one still is: the service could have put it there to be given
    /// the key.
    public func changeKeys(after removed: String? = nil) async throws -> RecoveryKit {
        let state: VaultState = try await call(.query, "vault:state")
        let device = try device()
        guard let identity = device.identity else { throw SyncProblem.accessLost }
        let accountId = device.accountId
        let root = SyncRoot(generation: device.root.generation + 1, key: SyncCrypto.randomSecret())
        let earlier = device.earlier + [device.root]
        let made = try RecoveryKit.make(service: hosted.accounts.absoluteString, accountId: accountId,
                                        generation: root.generation, root: root.key)
        let wraps = try state.devices.filter(\.active).map { listed in
            let isThis = listed.deviceId == device.deviceId
            guard listed.deviceId != removed, isThis || vouched(listed, by: device) != nil,
                  let key = isThis ? identity.publicKey : listed.publicKey else { throw SyncProblem.deviceUnverified }
            let given = try SyncCrypto.give(root.key, to: key,
                                            context: Self.rekeyContext(accountId, root.generation, listed.deviceId))
            return ["deviceId": listed.deviceId, "wrap": SyncCrypto.json([given.senderKey, given.sealed])]
        }
        guard let keyring = try SyncKeyring.seal(earlier, accountId: accountId, under: root) else { throw SyncProblem.keyLimit }
        let committed: Int?? = try? await function(.mutation, "vault:rotate", device.proof.merging([
            "wraps": wraps, "kit": made.wire.json, "keyring": keyring,
        ]) { $1 })
        if committed != root.generation {
            // The answer was lost, or another device changed the keys first: go by what the service holds now.
            guard try await adoptChangedKeys(device)?.root == root else { throw SyncProblem.keysChanged }
        }
        try update(device) {
            guard $0.root.generation <= root.generation else { return }
            ($0.root, $0.earlier, $0.kit) = (root, earlier, made.wire)
        }
        return made.kit
    }

    private static func rekeyContext(_ accountId: String, _ generation: Int, _ deviceId: String) -> Data {
        SyncCrypto.context("xenon-sync/rekey/v1", accountId, generation, deviceId)
    }

    static func openChangedRoot(_ wrap: String, generation: Int, for device: SyncDevice) throws -> String {
        guard let pair = try? JSONDecoder().decode([String].self, from: Data(wrap.utf8)), pair.count == 2,
              let identity = device.identity else { throw SyncCrypto.Failure.unreadable }
        return try SyncCrypto.take(pair[1], from: pair[0], with: identity,
                                   context: rekeyContext(device.accountId, generation, device.deviceId))
    }

    struct ChangedKeys: Decodable { let generation: Int; let wrap: String; let keyring: String? }

    func changedKeys(of device: SyncDevice) async throws -> ChangedKeys? {
        try await function(.query, "vault:rekey", ["accountId": device.accountId, "deviceId": device.deviceId,
                                                   "token": device.token])
    }

    /// Takes up keys that another device changed to. They only count if the keyring sealed under the new root holds
    /// this device's present one: the service could seal a root of its own, but it never held the old one.
    func adoptChangedKeys(_ device: SyncDevice) async throws -> SyncDevice? {
        guard let held = try await changedKeys(of: device), held.generation > device.root.generation else { return nil }
        let root = SyncRoot(generation: held.generation,
                            key: try Self.openChangedRoot(held.wrap, generation: held.generation, for: device))
        let earlier = try SyncKeyring.open(held.keyring, accountId: device.accountId, under: root)
        guard earlier.contains(device.root) else { throw SyncCrypto.Failure.unreadable }
        return try update(device) {
            guard $0.root.generation < root.generation else { return }
            ($0.root, $0.earlier, $0.kit) = (root, earlier, nil)
        }
    }

    // MARK: Name and picture

    public struct Profile: Equatable, Sendable {
        public let name: String?
        /// A JPEG the person chose in the account portal.
        public let picture: Data?
    }

    /// The account's own name and picture. Neither is ever taken from a provider or this device.
    public func profile() async throws -> Profile {
        struct Wire: Decodable { let name: String?; let image: String? }
        guard try device().isHosted else { return Profile(name: nil, picture: nil) }
        let wire: Wire = try await call(.query, "profile:forDevice")
        let picture = wire.image.flatMap { Data(base64Encoded: $0) }
        return Profile(name: wire.name.flatMap { $0.isEmpty ? nil : String($0.prefix(40)) },
                       picture: picture.flatMap { $0.count <= 64 << 10 && $0.starts(with: [0xff, 0xd8, 0xff]) ? $0 : nil })
    }
}
#endif
