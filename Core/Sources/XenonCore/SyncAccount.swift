#if XENON_FEATURE_SYNC
import Foundation

/// One profile's Xenon Account: who is signed in, this profile's keys as a device of the account, and every request
/// either of them makes. Nothing is sent before a person asks to connect.
///
/// A reply is only used if the profile is still the device that asked, so nothing lands in another account.
public actor SyncAccount {
    /// Where the keys are kept. The app uses the keychain.
    public struct Store: Sendable {
        let read: @Sendable () throws -> Data?
        let write: @Sendable (Data?) throws -> Void

        public init(read: @escaping @Sendable () throws -> Data?, write: @escaping @Sendable (Data?) throws -> Void) {
            (self.read, self.write) = (read, write)
        }

        static func service(_ hosted: SyncService.Hosted) -> String { "dev.kil.xenon.sync." + hosted.rawValue }

        /// `owner` is a profile. Each service keeps its own items, so credentials of one never reach the other.
        public static func keychain(_ hosted: SyncService.Hosted, owner: String) -> Store {
            @Sendable func item() -> KeychainItem {
                KeychainItem(service: service(hosted), account: owner)
            }
            return Store(read: { try item().read() },
                         write: { data in if let data { try item().replace(with: data) } else { try item().remove() } })
        }
    }

    struct Saved: Codable, Equatable {
        var device: SyncDevice?
        /// Keys of a device the service may have accepted without this profile hearing of it.
        var joining: SyncDevice?
    }

    /// A sign-in, for managing the account. It opens none of the account's data and is never stored.
    struct Session {
        let accountId: String
        var token: String
        var expiresAt: Date
        var renewAt: Date?
        /// An email code only signs in. Changing the account takes a passkey or a provider.
        let isStrong: Bool
        let signedInAt: Date
    }

    public let hosted: SyncService.Hosted
    let transport: SyncTransport
    private let store: Store
    let now: @Sendable () -> Date
    private var loaded: Saved?
    private(set) var session: Session?
    /// The service that last said it is the one this version understands.
    private var checked: SyncService?
    var pairing: SyncPairing?
    /// A custom server's current access token. Its refresh token makes another.
    var access: String?
    var refreshing: Task<String, any Error>?
    /// How often the keys were dropped. Joining counts only if that did not happen in between.
    private(set) var departures = 0

    public init(hosted: SyncService.Hosted, store: Store, transport: SyncTransport = .network,
                now: @escaping @Sendable () -> Date = { Date() }) {
        (self.hosted, self.store, self.transport, self.now) = (hosted, store, transport, now)
    }

    // MARK: Keys

    func saved() throws -> Saved {
        if let loaded { return loaded }
        // A locked keychain is not an empty one, so a failure is never taken for "no account".
        let data: Data?
        do { data = try store.read() } catch { throw SyncProblem.storage }
        let saved = data.flatMap { try? JSONDecoder().decode(Saved.self, from: $0) } ?? Saved()
        loaded = saved
        return saved
    }

    func save(_ next: Saved) throws {
        do { try store.write(next == Saved() ? nil : JSONEncoder().encode(next)) } catch { throw SyncProblem.storage }
        loaded = next
    }

    func device() throws -> SyncDevice {
        guard let device = try saved().device else { throw SyncProblem.superseded }
        return device
    }

    /// Changes the stored device, unless this profile stopped being it.
    @discardableResult
    func update(_ device: SyncDevice, _ change: (inout SyncDevice) throws -> Void) throws -> SyncDevice {
        var saved = try saved()
        guard var current = saved.device, current.deviceId == device.deviceId else { throw SyncProblem.superseded }
        try change(&current)
        saved.device = current
        try save(saved)
        return current
    }

    // MARK: Requests

    func ask<T: Decodable>(_ request: URLRequest) async throws -> T {
        try SyncTransport.decode(try await transport.answer(to: request))
    }

    /// Asks a service what it is, and stops unless it is the one that was chosen. Nothing secret goes out before.
    func check(_ service: SyncService, again: Bool = false) async throws {
        guard checked != service || again else { return }
        checked = nil
        let offer: Data
        switch service {
        case .hosted:
            offer = try await transport.answer(to: SyncTransport.request(service.version, [
                "path": "version:version", "args": [String: Any](), "format": "json",
            ]))
        case .custom: offer = try await transport.answer(to: SyncTransport.request(service.version))
        }
        var described = try? JSONSerialization.jsonObject(with: offer)
        if case .hosted = service { described = (described as? [String: Any])?["value"] }
        guard service.accepts(described) else { throw SyncProblem.incompatible }
        checked = service
    }

    /// An account path of the hosted service, such as `vault/initialize`.
    func account<T: Decodable>(_ path: String, _ body: [String: Any], token: String? = nil) async throws -> T {
        try await check(.hosted(hosted))
        let url = hosted.accounts.appending(path: "api/xenon/v1/accounts/" + path)
        return try await ask(SyncTransport.request(url, body, token: token))
    }

    enum Function: String { case query, mutation, action }
    private struct Reply<Value: Decodable>: Decodable { let status: String; let value: Value }

    /// A function of the hosted service, such as `vault:state`.
    func function<T: Decodable>(_ kind: Function, _ path: String, _ args: [String: Any]) async throws -> T {
        try await check(.hosted(hosted))
        let url = hosted.deployment.appending(path: "api/" + kind.rawValue)
        let reply: Reply<T> = try await ask(SyncTransport.request(url, ["path": path, "args": args,
                                                                                     "format": "json"]))
        guard reply.status == "success" else { throw SyncProblem.refused(status: 502, code: "") }
        return reply.value
    }

    /// Calls `path` as this device. No answer means the service refused the device's keys: they may have changed, so
    /// the new ones are fetched once before giving up.
    func call<T: Decodable>(_ kind: Function, _ path: String,
                            _ args: (SyncDevice) throws -> [String: Any] = { _ in [:] }) async throws -> T {
        let device = try device()
        guard device.isHosted, !device.accessLost else { throw SyncProblem.accessLost }
        if let reply: T = try await send(kind, path, args, as: device) { return reply }
        if let changed = try await adoptChangedKeys(device), let reply: T = try await send(kind, path, args, as: changed) {
            return reply
        }
        try update(device) { $0.accessLost = true }
        throw SyncProblem.accessLost
    }

    private func send<T: Decodable>(_ kind: Function, _ path: String, _ args: (SyncDevice) throws -> [String: Any],
                                    as device: SyncDevice) async throws -> T? {
        let reply: T? = try await function(kind, path, device.proof.merging(try args(device)) { $1 })
        guard try self.device().deviceId == device.deviceId else { throw SyncProblem.superseded }
        return reply
    }

    /// Lets a refused device ask once more.
    public func retryAccess() throws {
        let device = try device()
        if device.accessLost { try update(device) { $0.accessLost = false } }
    }

    // MARK: Signing in

    public enum Provider: String, Codable, CaseIterable, Identifiable, Sendable {
        case apple, google, github
        public var id: Self { self }
        public var title: String { self == .github ? "GitHub" : rawValue.capitalized }
    }

    public struct Methods: Decodable, Equatable, Sendable {
        public let email: Bool
        public let providers: [Provider]

        private enum Key: CodingKey { case email, providers }
        public init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: Key.self)
            email = try values.decode(Bool.self, forKey: .email)
            // One this version does not know can't be offered.
            providers = try values.decode([String].self, forKey: .providers).compactMap(Provider.init)
        }
    }

    /// The ways to sign in that the service has now. A passkey always works.
    public func methods() async throws -> Methods {
        try await check(.hosted(hosted), again: true)
        return try await ask(SyncTransport.request(hosted.accounts.appending(path: "api/xenon/v1/accounts/methods")))
    }

    public enum Method: Hashable, Sendable { case passkey, provider(Provider) }
    public enum Purpose: Hashable, Sendable {
        /// Into an account that exists. A provider creates one if there is none.
        case enter
        case create
        /// Proves the person is still there, before a sensitive change.
        case confirm
        /// Another way into the account that is signed in.
        case add
    }

    public func signIn(with method: Method, to purpose: Purpose, using system: SyncSignIn) async throws {
        if purpose == .enter || purpose == .create { try await check(.hosted(hosted), again: true) }
        switch method {
        case .passkey: try await usePasskey(to: purpose, system)
        case .provider(let provider): try await use(provider, to: purpose, system)
        }
    }

    private struct Issued: Decodable {
        let accountId, token, method: String
        let expiresAt: Double
        let renewAt: Double?
    }

    private func usePasskey(to purpose: Purpose, _ system: SyncSignIn) async throws {
        let options: SyncPasskeyOptions
        if purpose == .add {
            let session = try recentSession()
            options = try await account("passkeys/begin", ["accountId": session.accountId], token: session.token)
        } else {
            options = try await account("begin", ["purpose": purpose == .create ? "register" : "login"])
        }
        guard options.relyingParty == hosted.relyingParty else { throw SyncProblem.incompatible }
        let credential = try await system.passkey(options)
        if purpose == .add {
            let _: SyncAcknowledged = try await account("finish", credential.json)
        } else {
            try await start(account("finish", credential.json), confirming: purpose == .confirm)
        }
    }

    private struct Begun: Decodable { let redirect: URL; let state: String }

    private func use(_ provider: Provider, to purpose: Purpose, _ system: SyncSignIn) async throws {
        let session: Session? = switch purpose {
        case .confirm: try liveSession()
        case .add: try recentSession()
        case .enter, .create: nil
        }
        var body: [String: Any] = ["provider": provider.rawValue, "redirectTo": hosted.callback.absoluteString]
        if purpose == .confirm { body["reauth"] = true }
        let begun: Begun = try await account("oauth/begin", body)
        guard begun.redirect.scheme == "https" else { throw SyncProblem.incompatible }
        let returned = try await system.page(begun.redirect, hosted.callback)
        let items = URLComponents(url: returned, resolvingAgainstBaseURL: false)?.queryItems ?? []
        guard let code = items.first(where: { $0.name == "convexAuthCode" })?.value else {
            let reason = items.first { $0.name == "convexAuthError" }?.value ?? ""
            throw SyncProblem.signInPage(["access_denied", "expired"].contains(reason) ? reason : "oauth_error")
        }
        body = ["provider": provider.rawValue, "code": code, "state": begun.state]
        if let session {
            body["mode"] = purpose == .add ? "link" : "reauth"
            body["accountId"] = session.accountId
        }
        if purpose == .add {
            let _: SyncAcknowledged = try await account("oauth/finish", body, token: session?.token)
        } else {
            try await start(account("oauth/finish", body, token: session?.token), confirming: purpose == .confirm)
        }
    }

    public struct EmailChallenge: Decodable, Equatable, Sendable {
        let challenge: String
        let expiresAt: Double
        public var expires: Date { Date(milliseconds: expiresAt) }
    }

    /// Sends a code to `address`, to sign in with it or, when `attaching`, to add it to the account. The answer is
    /// the same whether or not an account has the address.
    public func beginEmail(_ address: String, attaching: Bool) async throws -> EmailChallenge {
        if !attaching { try await check(.hosted(hosted), again: true) }
        let session = attaching ? try recentSession() : nil
        var body: [String: Any] = ["email": address]
        body["accountId"] = session?.accountId
        return try await account("email/begin", body, token: session?.token)
    }

    public func finishEmail(_ challenge: EmailChallenge, code: String, attaching: Bool) async throws {
        var body: [String: Any] = ["challenge": challenge.challenge, "code": code]
        guard attaching else { return try await start(account("email/finish", body), confirming: false) }
        let session = try recentSession()
        body["accountId"] = session.accountId
        let _: SyncAcknowledged = try await account("email/finish", body, token: session.token)
    }

    private func start(_ issued: Issued, confirming: Bool) async throws {
        let next = Session(accountId: issued.accountId, token: issued.token, expiresAt: Date(milliseconds: issued.expiresAt),
                           renewAt: issued.renewAt.map { Date(milliseconds: $0) }, isStrong: issued.method != "email",
                           signedInAt: now())
        // A connected profile only ever manages its own account.
        let expected = try saved().device?.accountId ?? (confirming ? session?.accountId : nil)
        guard expected == nil || expected == next.accountId else {
            await end(next)
            throw SyncProblem.otherAccount
        }
        session = next
    }

    private func end(_ session: Session) async {
        let _: SyncAcknowledged? = try? await account("logout", ["accountId": session.accountId], token: session.token)
    }

    /// The account that is signed in, for managing it or joining it.
    public var signedInAccount: String? { (try? liveSession())?.accountId }
    /// Whether the last strong sign-in is recent enough for a sensitive change.
    public var canChangeAccount: Bool { (try? recentSession()) != nil }

    func liveSession() throws -> Session {
        guard let session, session.expiresAt > now() else { throw SyncProblem.signInNeeded }
        return session
    }

    /// The service allows five minutes. The rest is for the request itself.
    private static let recent: TimeInterval = 4.5 * 60

    private func recentSession() throws -> Session {
        let session = try liveSession()
        guard session.isStrong, now().timeIntervalSince(session.signedInAt) < Self.recent else {
            throw SyncProblem.signInNeeded
        }
        return session
    }

    public func signOut() async {
        guard let session else { return }
        self.session = nil
        await end(session)
    }

    // MARK: Managing

    public struct Inventory: Decodable, Equatable, Sendable {
        public enum Vault: String, Decodable, Sendable { case empty, ready, rotate, erasing }
        public struct Passkey: Decodable, Equatable, Identifiable, Sendable {
            public let id: String
            let createdAt: Double
            public var created: Date { Date(milliseconds: createdAt) }
        }
        public struct Activity: Decodable, Equatable, Sendable {
            public let online: Bool
            let sentAt, seenAt: Double?
            public var lastSeen: Date? { (seenAt ?? sentAt).map { Date(milliseconds: $0) } }
        }
        struct Point: Decodable, Equatable, Sendable { let createdAt: Double; let bookmarkCount: Int }

        let enrolled: [String]
        let activity: [Activity]?
        public let vault: Vault
        public let deviceLimit: Int
        public let restorePoints: Int
        let lastPoint: Point?
        public let email: Bool
        public let passkeys: [Passkey]
        let providerNames: [String]

        private enum CodingKeys: String, CodingKey {
            case enrolled, activity, vault, deviceLimit, restorePoints, lastPoint, email, passkeys
            case providerNames = "providers"
        }

        public var providers: [Provider] { providerNames.compactMap(Provider.init) }
        /// The service refuses to remove the last of these.
        public var strongMethods: Int { passkeys.count + providerNames.count }
        public var newestPoint: Date? { lastPoint.map { Date(milliseconds: $0.createdAt) } }
        /// When each device was last connected, by its ID.
        public var activityByDevice: [String: Activity] {
            guard let activity, activity.count == enrolled.count else { return [:] }
            return Dictionary(zip(enrolled, activity)) { $1 }
        }
    }

    /// What the account has, as the management sign-in sees it.
    public func inventory() async throws -> Inventory {
        let session = try await renewedSession()
        return try await manage("inventory", as: session)
    }

    /// Runs `path` for the signed-in account. A session the service no longer takes is forgotten.
    func manage<T: Decodable>(_ path: String, _ body: [String: Any] = [:], as session: Session) async throws -> T {
        do {
            let reply: T = try await account(path, body.merging(["accountId": session.accountId]) { $1 }, token: session.token)
            guard self.session?.accountId == session.accountId else { throw SyncProblem.superseded }
            return reply
        } catch SyncProblem.refused(status: 401, code: _) where path == "inventory" {
            if self.session?.token == session.token { self.session = nil }
            throw SyncProblem.signInNeeded
        }
    }

    /// Lengthens the sign-in when the service offers it. Only looking at the account does this, never a timer.
    private func renewedSession() async throws -> Session {
        let session = try liveSession()
        guard let renewAt = session.renewAt, renewAt <= now() else { return session }
        // A refused or lost renewal changes nothing: the present session still counts until it ends.
        guard let issued: Issued = try? await account("renew", ["accountId": session.accountId], token: session.token),
              issued.accountId == session.accountId, self.session?.token == session.token else { return try liveSession() }
        var next = session
        next.token = issued.token
        next.expiresAt = Date(milliseconds: issued.expiresAt)
        next.renewAt = issued.renewAt.map { Date(milliseconds: $0) }
        self.session = next
        return next
    }

    public enum Removal: Equatable, Sendable { case passkey(String), provider(Provider), email }

    public func remove(_ method: Removal) async throws {
        let session = try recentSession()
        let _: SyncAcknowledged = switch method {
        case .passkey(let id): try await manage("passkeys/remove", ["passkeyId": id], as: session)
        case .provider(let provider): try await manage("oauth/remove", ["provider": provider.rawValue], as: session)
        case .email: try await manage("email/remove", as: session)
        }
    }

    private struct Confirmation: Decodable { let confirmation: String }

    /// Erases everything the service holds for the account and disconnects this profile. The sign-in methods stay
    /// after a reset, and the account itself goes with `deletingAccount`.
    public func erase(deletingAccount: Bool) async throws {
        let session = try recentSession()
        let path = deletingAccount ? "delete" : "reset"
        let begun: Confirmation = try await manage(path + "/begin", as: session)
        let _: SyncAcknowledged = try await manage(path + "/finish", ["confirmation": begun.confirmation], as: session)
        // Every device lost its access, this one included.
        if deletingAccount { self.session = nil }
        try forget()
    }

    // MARK: Leaving

    /// Whether anything is stored, even of a device that has not finished joining.
    public var hasKeys: Bool { get throws { try saved() != Saved() } }

    /// The custom server this profile is connected to.
    public var server: URL? {
        get throws { if case .custom(let url) = try saved().device?.service { url } else { nil } }
    }

    /// Drops keys that an app deleted from this device left in its keychain.
    public func discardLeftovers() { if (try? hasKeys) == true { try? forget() } }

    /// Drops every key of this profile, on this device only.
    func forget() throws {
        try save(Saved())
        departures += 1
        pairing = nil
        access = nil
        refreshing?.cancel()
        refreshing = nil
    }

    /// Takes this profile out of its account. Its keys go first, so neither a held network nor a closed app keeps
    /// them. False means the service was not told, and the account still lists this device.
    @discardableResult
    public func disconnect(waiting: Duration = .seconds(5)) async throws -> Bool {
        let tell = try leave()
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask { await tell() }
            group.addTask {
                try? await Task.sleep(for: waiting)
                return false
            }
            defer { group.cancelAll() }
            return await group.next() ?? false
        }
    }

    /// Erases this profile's keys at once. What it gives back tells the service, for whoever has the time.
    public func leave() throws -> @Sendable () async -> Bool {
        let device = try saved().device, access = access, session = session
        try forget()
        self.session = nil
        return { [self] in
            if let session { await end(session) }
            guard let device else { return true }
            return await revoke(device, access: access)
        }
    }

    private func revoke(_ device: SyncDevice, access: String?) async -> Bool {
        guard device.isHosted else { return await revokeCustom(device, access: access) }
        var proof = device.proof
        proof["target"] = device.deviceId
        if let told: Bool = try? await function(.mutation, "vault:revoke", proof), told { return true }
        // The account's keys may have changed since. The proof only needs the number of the new ones.
        guard let held = try? await changedKeys(of: device) else { return false }
        proof["generation"] = held.generation
        let told: Bool? = try? await function(.mutation, "vault:revoke", proof)
        return told == true
    }
}

extension Date {
    init(milliseconds: Double) { self.init(timeIntervalSince1970: milliseconds / 1000) }
}
#endif
