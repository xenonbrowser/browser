#if XENON_FEATURE_SYNC
#if DEBUG || XENON_DEV
import Foundation

/// The hosted account service, inside the app. It answers the same requests with the same rules, so tests, UI tests
/// and Xenon Dev can go through every step without a network, a passkey or a real account.
public actor SyncPreview {
    struct Device: Codable {
        let id, publicKey, verifier: String
        var active = true
        var label: Label?
        /// The current root key, sealed to this device by a key change.
        var wrap: String?
    }
    struct Label: Codable { let sealed: String; let revision: Int }
    struct Kit: Codable { let kitId, verifier, wrap: String; var confirmed = false }
    struct Account: Codable {
        let id: String
        var generation = 1
        var kit: Kit?
        var keyring: String?
        var devices: [Device] = []
        var rotate = false
        var passkeys: [String] = []
        var providers: [String: String] = [:]
        var email: String?
        var name: String?
        var image: Data?
    }
    private struct Saved: Codable { var accounts: [String: Account] = [:] }

    private struct Session { let accountId, method: String; let at: Date }
    private struct Pairing {
        let id, accountId, publicKey: String
        let device: Device
        let generation: Int
        let expires: Date
        var answer: [String: Any]?
        var denied = false
    }

    /// What a test does to the next matching request.
    enum Fault: Sendable {
        /// The request counts, but its answer is lost.
        case loseAnswer
        case refuse(Int, String)
        /// The answer waits until the closure returns.
        case hold(@Sendable () async -> Void)
    }

    private let hosted: SyncService.Hosted
    private let file: URL?
    private let now: @Sendable () -> Date
    private var saved: Saved
    private var sessions: [String: Session] = [:]
    private var pairings: [Pairing] = []
    private var challenges: [String: String] = [:]
    private var attempts: [String: (provider: String, code: String?, person: String?)] = [:]
    private var confirmations: [String: String] = [:]
    private var faults: [(path: String, fault: Fault)] = []
    private(set) var paths: [String] = []
    /// Everything that was sent, for looking for what never may be.
    private(set) var bodies: [Data] = []
    /// What the account's stored files answer, by function.
    private var files: [String: Data] = [:]
    var registrationOpen = true
    var methods: [String: Any] = ["email": true, "providers": ["apple", "google", "github"]]
    static let code = "123456"

    init(hosted: SyncService.Hosted = .simulated, file: URL? = nil, now: @escaping @Sendable () -> Date = { Date() }) {
        (self.hosted, self.file, self.now) = (hosted, file, now)
        saved = file.flatMap { try? JSONDecoder().decode(Saved.self, from: Data(contentsOf: $0)) } ?? Saved()
    }

    public nonisolated var transport: SyncTransport {
        SyncTransport { request in try await self.respond(to: request) }
    }

    // MARK: Test controls

    func fail(_ path: String, with fault: Fault) { faults.append((path, fault)) }
    func closeRegistration() { registrationOpen = false }
    func offer(_ methods: [String: any Sendable]) { self.methods = methods }
    func account(_ id: String) -> Account? { saved.accounts[id] }
    func add(_ account: Account) { saved.accounts[account.id] = account }
    func edit(_ id: String, _ change: @Sendable (inout Account) -> Void) {
        guard var account = saved.accounts[id] else { return }
        change(&account)
        saved.accounts[id] = account
    }
    func store(_ answer: Data, for function: String) { files[function] = answer }
    var requestCount: Int { paths.count }

    // MARK: The person

    /// Answers the system's sign-in screens as `person`. A nil person closes them.
    public nonisolated func signIn(as person: String?) -> SyncSignIn {
        SyncSignIn(passkey: { options in
            guard let person else { throw CancellationError() }
            return SyncPasskeyCredential(id: Data(person.utf8), clientData: options.challenge,
                                         proof: options.user != nil ? .created(attestation: Data("synthetic".utf8))
                                             : .signedIn(authenticatorData: Data(), signature: Data(), user: Data()))
        }, page: { start, callback in
            guard let person else { throw CancellationError() }
            return try await self.visit(start, as: person, returningTo: callback)
        })
    }

    private func visit(_ start: URL, as person: String, returningTo callback: URL) throws -> URL {
        let state = URLComponents(url: start, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "state" }?.value
        guard let state, attempts[state] != nil else { throw URLError(.badURL) }
        guard person != "declines" else { return callback.appending(queryItems: [.init(name: "convexAuthError", value: "access_denied")]) }
        let code = SyncCrypto.randomSecret()
        attempts[state]?.code = code
        attempts[state]?.person = person
        return callback.appending(queryItems: [.init(name: "convexAuthCode", value: code)])
    }

    // MARK: Requests

    private struct Refusal: Error { let status: Int; let code: String }

    private func respond(to request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard let url = request.url, [hosted.accounts.host(), hosted.deployment.host()].contains(url.host()) else {
            throw URLError(.cannotFindHost)
        }
        let body = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        let isFunction = url.host() == hosted.deployment.host()
        let path = isFunction ? body["path"] as? String ?? "" : url.path().replacing("/api/xenon/v1/accounts/", with: "")
        paths.append(path)
        request.httpBody.map { bodies.append($0) }
        let fault = faults.firstIndex { $0.path == path }.map { faults.remove(at: $0).fault }
        func reply(_ status: Int, _ value: Any) throws -> (Data, HTTPURLResponse) {
            (try JSONSerialization.data(withJSONObject: value),
             HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
        if case .refuse(let status, let code) = fault { return try reply(status, ["error": code]) }
        let answer: (Data, HTTPURLResponse)
        do {
            if isFunction {
                answer = try reply(200, ["status": "success", "value": function(path, body["args"] as? [String: Any] ?? [:])])
            } else {
                let token = request.value(forHTTPHeaderField: "Authorization")?.replacing("Bearer ", with: "")
                answer = try reply(200, account(path, body, token))
            }
        } catch let refusal as Refusal { answer = try reply(refusal.status, ["error": refusal.code]) }
        if let file { try? JSONEncoder().encode(saved).write(to: file, options: .atomic) }
        switch fault {
        case .loseAnswer: throw URLError(.networkConnectionLost)
        case .hold(let wait): await wait()
        default: break
        }
        return answer
    }

    private let denied = Refusal(status: 401, code: "denied")

    private func session(_ token: String?, _ body: [String: Any], recent: Bool = false) throws -> Session {
        guard let token, let session = sessions[token], session.accountId == body["accountId"] as? String,
              now().timeIntervalSince(session.at) < 3600,
              !recent || (session.method != "email" && now().timeIntervalSince(session.at) < 300) else { throw denied }
        return session
    }

    private func issue(_ accountId: String, _ method: String) -> [String: Any] {
        let token = SyncCrypto.randomSecret()
        sessions[token] = Session(accountId: accountId, method: method, at: now())
        let ends = now().addingTimeInterval(method == "email" ? 900 : 3600).timeIntervalSince1970 * 1000
        return ["accountId": accountId, "token": token, "expiresAt": ends, "method": method, "scope": "manage"]
    }

    private func create() throws -> Account {
        guard registrationOpen else { throw Refusal(status: 403, code: "closed") }
        let account = Account(id: SyncCrypto.randomSecret())
        saved.accounts[account.id] = account
        return account
    }

    private func account(_ path: String, _ body: [String: Any], _ token: String?) throws -> [String: Any] {
        let id = body["accountId"] as? String ?? ""
        switch path {
        case "methods": return methods
        case "begin", "passkeys/begin":
            let registers = path == "passkeys/begin" || body["purpose"] as? String == "register"
            if path == "passkeys/begin" { _ = try session(token, body, recent: true) }
            else if registers, !registrationOpen { throw Refusal(status: 403, code: "closed") }
            let challenge = SyncCrypto.randomSecret()
            challenges[challenge] = path == "passkeys/begin" ? id : registers ? "register" : "login"
            guard registers else { return ["challenge": challenge, "rpId": hosted.relyingParty, "allowCredentials": [Any]()] }
            return ["challenge": challenge, "rp": ["id": hosted.relyingParty, "name": "Xenon Sync"], "excludeCredentials": [Any](),
                    "user": ["id": SyncCrypto.randomSecret(), "name": "Xenon Account"]]
        case "finish":
            let response = body["response"] as? [String: Any], passkey = body["id"] as? String ?? ""
            guard let challenge = response?["clientDataJSON"] as? String, let use = challenges.removeValue(forKey: challenge)
            else { throw denied }
            if use == "login" {
                guard let account = saved.accounts.values.first(where: { $0.passkeys.contains(passkey) }) else { throw denied }
                return issue(account.id, "passkey")
            }
            let account = use == "register" ? try create() : saved.accounts[use]!
            saved.accounts[account.id]?.passkeys.append(passkey)
            return use == "register" ? issue(account.id, "passkey") : [:]
        case "passkeys/remove", "oauth/remove":
            _ = try session(token, body, recent: true)
            let account = saved.accounts[id]!
            guard account.passkeys.count + account.providers.count > 1 else { throw Refusal(status: 409, code: "last") }
            saved.accounts[id]?.passkeys.removeAll { $0 == body["passkeyId"] as? String }
            if let provider = body["provider"] as? String { saved.accounts[id]?.providers[provider] = nil }
            return [:]
        case "oauth/begin":
            guard body["redirectTo"] as? String == hosted.callback.absoluteString else { throw denied }
            let state = SyncCrypto.randomSecret()
            attempts[state] = (body["provider"] as? String ?? "", nil, nil)
            return ["redirect": "https://provider.example.test/authorize?state=" + state, "state": state]
        case "oauth/finish":
            let state = body["state"] as? String ?? "", provider = body["provider"] as? String ?? ""
            guard let attempt = attempts[state], attempt.provider == provider, let person = attempt.person,
                  attempt.code == body["code"] as? String else { throw denied }
            attempts[state] = nil
            let owner = saved.accounts.values.first { $0.providers[provider] == person }
            switch body["mode"] as? String {
            case "link":
                _ = try session(token, body, recent: true)
                guard owner == nil else { throw Refusal(status: 409, code: "conflict") }
                saved.accounts[id]?.providers[provider] = person
                return [:]
            case "reauth":
                _ = try session(token, body)
                guard owner?.id == id else { throw denied }
                return issue(id, provider)
            default:
                let account = try owner ?? create()
                saved.accounts[account.id]?.providers[provider] = person
                return issue(account.id, provider)
            }
        case "email/begin":
            if !id.isEmpty { _ = try session(token, body, recent: true) }
            let challenge = SyncCrypto.randomSecret()
            challenges[challenge] = body["email"] as? String
            return ["challenge": challenge, "expiresAt": now().addingTimeInterval(600).timeIntervalSince1970 * 1000]
        case "email/finish":
            let challenge = body["challenge"] as? String ?? ""
            guard body["code"] as? String == Self.code, let email = challenges.removeValue(forKey: challenge) else { throw denied }
            let owner = saved.accounts.values.first { $0.email == email }
            if !id.isEmpty {
                _ = try session(token, body, recent: true)
                guard owner == nil || owner?.id == id else { throw Refusal(status: 409, code: "conflict") }
                saved.accounts[id]?.email = email
                return [:]
            }
            guard let owner else { throw denied }
            return issue(owner.id, "email")
        case "email/remove":
            _ = try session(token, body, recent: true)
            saved.accounts[id]?.email = nil
            return [:]
        case "logout":
            _ = try session(token, body)
            sessions[token!] = nil
            return [:]
        case "inventory":
            _ = try session(token, body)
            let account = saved.accounts[id]!, devices = account.devices.filter(\.active)
            return ["accountId": id, "enrolled": devices.map(\.id), "deviceLimit": 10, "restorePoints": 0, "lastPoint": NSNull(),
                    "activity": devices.map { _ in ["online": true, "sync": "off", "sentAt": NSNull(), "seenAt": NSNull()] },
                    "vault": account.kit == nil ? "empty" : account.rotate ? "rotate" : "ready", "email": account.email != nil,
                    "passkeys": account.passkeys.map { ["id": $0, "createdAt": now().timeIntervalSince1970 * 1000] },
                    "providers": account.providers.keys.sorted()]
        case "reset/begin", "delete/begin":
            _ = try session(token, body, recent: true)
            let confirmation = SyncCrypto.randomSecret()
            confirmations[confirmation] = path
            return ["confirmation": confirmation, "expiresAt": 0]
        case "reset/finish", "delete/finish":
            _ = try session(token, body, recent: true)
            guard confirmations.removeValue(forKey: body["confirmation"] as? String ?? "") == path.replacing("finish", with: "begin")
            else { throw denied }
            if path == "delete/finish" {
                saved.accounts[id] = nil
                sessions = sessions.filter { $0.value.accountId != id }
            } else {
                saved.accounts[id]?.devices = []
                saved.accounts[id]?.kit = nil
                saved.accounts[id]?.keyring = nil
                saved.accounts[id]?.rotate = false
                saved.accounts[id]?.generation += 1
            }
            return [:]
        case "vault/initialize":
            _ = try session(token, body)
            guard saved.accounts[id]?.kit == nil else { throw Refusal(status: 409, code: "exists") }
            return try enroll(body, in: id)
        case "recovery/begin", "recovery/finish":
            _ = try session(token, body)
            guard let account = saved.accounts[id], let kit = account.kit, kit.kitId == body["kitId"] as? String,
                  account.generation == body["generation"] as? Int,
                  SyncCrypto.verifier(of: body["proof"] as? String ?? "") == kit.verifier else { throw denied }
            if path == "recovery/finish" { return try enroll(body, in: id) }
            var held: [String: Any] = ["wrap": kit.wrap]
            held["keyring"] = account.keyring
            return held
        case "pairing/begin":
            _ = try session(token, body)
            let pairing = Pairing(id: SyncCrypto.randomSecret(), accountId: id, publicKey: body["publicKey"] as? String ?? "",
                                  device: try device(body), generation: saved.accounts[id]!.generation,
                                  expires: now().addingTimeInterval(300))
            pairings.append(pairing)
            return ["requestId": pairing.id, "deviceId": pairing.device.id, "generation": pairing.generation,
                    "expiresAt": pairing.expires.timeIntervalSince1970 * 1000]
        default: throw Refusal(status: 404, code: "")
        }
    }

    private func device(_ body: [String: Any]) throws -> Device {
        guard let device = body["device"] as? [String: String], let key = device["publicKey"], let verifier = device["verifier"]
        else { throw denied }
        return Device(id: SyncCrypto.randomSecret(), publicKey: key, verifier: verifier)
    }

    private func kit(_ value: Any?) throws -> Kit {
        guard let kit = value as? [String: String], let id = kit["kitId"], let verifier = kit["verifier"], let wrap = kit["wrap"]
        else { throw denied }
        return Kit(kitId: id, verifier: verifier, wrap: wrap)
    }

    private func enroll(_ body: [String: Any], in id: String) throws -> [String: Any] {
        let device = try device(body)
        saved.accounts[id]?.kit = try kit(body["kit"])
        saved.accounts[id]?.devices.append(device)
        return ["deviceId": device.id, "generation": saved.accounts[id]!.generation]
    }

    private func function(_ path: String, _ args: [String: Any]) throws -> Any {
        let id = args["accountId"] as? String ?? "", secret = SyncCrypto.verifier(of: args["token"] as? String ?? "")
        if path == "version:version" {
            return ["protocol": "xenon-sync", "apiVersion": "v1", "protocolVersion": 1, "minimumSupportedProtocolVersion": 1,
                    "capabilitiesVersion": 1, "profile": "hosted", "transport": "subscription", "envelopeVersion": 2, "history": false]
        }
        if path == "vault:collect" { return collect(id, args, secret) }
        guard let account = saved.accounts[id],
              let own = account.devices.firstIndex(where: { $0.id == args["deviceId"] as? String && $0.active && $0.verifier == secret })
        else { return ["vault:revoke", "vault:deny", "vault:confirmKit", "vault:replaceKit"].contains(path) ? false : NSNull() }
        if path == "vault:rekey" {
            guard let wrap = account.devices[own].wrap else { return NSNull() }
            return ["generation": account.generation, "wrap": wrap, "keyring": account.keyring as Any? ?? NSNull()]
        }
        let target = args["target"] as? String
        guard args["generation"] as? Int == account.generation else {
            return ["vault:revoke", "vault:deny", "vault:confirmKit", "vault:replaceKit"].contains(path) ? false : NSNull()
        }
        switch path {
        case "vault:state":
            return ["kit": account.kit.map { ["kitId": $0.kitId, "confirmed": $0.confirmed] } as Any? ?? NSNull(), "rotate": account.rotate,
                    "devices": account.devices.map { device in
                var listed: [String: Any] = ["deviceId": device.id, "active": device.active, "publicKey": device.publicKey]
                listed["label"] = device.label.map { ["sealed": $0.sealed, "revision": $0.revision] }
                return listed
            }]
        case "vault:describe":
            guard let index = account.devices.firstIndex(where: { $0.id == target }), let revision = args["revision"] as? Int,
                  let sealed = args["sealed"] as? String else { return "denied" }
            guard revision == (account.devices[index].label?.revision ?? 0) + 1 else { return "conflict" }
            saved.accounts[id]?.devices[index].label = Label(sealed: sealed, revision: revision)
            return "accepted"
        case "vault:confirmKit":
            guard account.kit?.kitId == args["kitId"] as? String,
                  account.kit?.verifier == SyncCrypto.verifier(of: args["proof"] as? String ?? "") else { return false }
            saved.accounts[id]?.kit?.confirmed = true
            return true
        case "vault:replaceKit":
            saved.accounts[id]?.kit = try kit(args["kit"])
            return true
        case "vault:revoke":
            guard let index = account.devices.firstIndex(where: { $0.id == target && $0.active }) else { return false }
            saved.accounts[id]?.devices[index].active = false
            saved.accounts[id]?.rotate = true
            return true
        case "vault:rotate":
            let wraps = args["wraps"] as? [[String: String]] ?? []
            let active = Set(account.devices.filter(\.active).map(\.id))
            guard Set(wraps.compactMap { $0["deviceId"] }) == active, wraps.count == active.count else { return NSNull() }
            for wrap in wraps {
                let index = account.devices.firstIndex { $0.id == wrap["deviceId"] }!
                saved.accounts[id]?.devices[index].wrap = wrap["wrap"]
            }
            saved.accounts[id]?.kit = try kit(args["kit"])
            saved.accounts[id]?.keyring = args["keyring"] as? String
            saved.accounts[id]?.generation += 1
            saved.accounts[id]?.rotate = false
            return account.generation + 1
        case "vault:pending":
            return pairings.filter { waits($0, in: account) }.map {
                ["requestId": $0.id, "deviceId": $0.device.id, "publicKey": $0.publicKey, "expiresAt": $0.expires.timeIntervalSince1970 * 1000]
            }
        case "vault:approve", "vault:deny":
            let approves = path == "vault:approve"
            guard let index = pairings.firstIndex(where: { $0.id == args["requestId"] as? String && waits($0, in: account) })
            else { return approves ? "expired" : false }
            guard approves else {
                pairings[index].denied = true
                return true
            }
            guard pairings[index].publicKey == args["publicKey"] as? String else { return "denied" }
            var answer: [String: Any] = ["deviceId": pairings[index].device.id, "approverKey": args["approverKey"]!, "grant": args["grant"]!]
            answer["keyring"] = account.keyring
            pairings[index].answer = answer
            return "approved"
        case "profile:forDevice":
            return ["name": account.name as Any? ?? NSNull(), "image": account.image?.base64EncodedString() as Any? ?? NSNull()]
        case _ where files[path] != nil: return try JSONSerialization.jsonObject(with: files[path]!)
        case "points:list": return ["points": [Any]()]
        case "archive:read": return ["rows": [Any](), "cursor": "", "done": true]
        default: throw Refusal(status: 400, code: "")
        }
    }

    private func waits(_ pairing: Pairing, in account: Account) -> Bool {
        pairing.accountId == account.id && pairing.generation == account.generation && pairing.answer == nil && !pairing.denied
            && pairing.expires > now()
    }

    private func collect(_ id: String, _ args: [String: Any], _ secret: String) -> Any {
        guard let index = pairings.firstIndex(where: { $0.id == args["requestId"] as? String }), pairings[index].accountId == id,
              pairings[index].device.verifier == secret else { return "expired" }
        let pairing = pairings[index]
        if pairing.denied { return "denied" }
        guard let answer = pairing.answer else { return pairing.expires > now() ? "pending" : "expired" }
        pairings.remove(at: index)
        saved.accounts[id]?.devices.append(pairing.device)
        return answer
    }
}

extension SyncPreview {
    /// The person every sign-in screen answers as.
    public static let person = "alex"
    /// Someone who already has an account, whose other device approves whoever asks to join.
    public static let owner = "owner"

    /// One service for the whole app, remembered between launches. `owner`'s account is there from the start.
    public static let shared: SyncPreview = {
        let preview = SyncPreview(file: .cachesDirectory.appending(path: "sync-preview.json"))
        Task.detached { await preview.keepCompanion() }
        return preview
    }()

    /// Another device of `owner`'s account. It lets in whoever asks, after the time a person would take.
    private func keepCompanion() async {
        let kept = URL.cachesDirectory.appending(path: "sync-preview-companion.json")
        let store = SyncAccount.Store(read: { try? Data(contentsOf: kept) }, write: { try $0?.write(to: kept, options: .atomic) })
        let companion = SyncAccount(hosted: .simulated, store: store, transport: transport)
        // Both files go together. One without the other starts over.
        if (try? await companion.overview()) == nil {
            try? await companion.forget()
            try? await companion.signIn(with: .passkey, to: .create, using: signIn(as: Self.owner))
            guard let kit = try? await companion.setUp(name: "MacBook") else { return }
            try? await companion.confirmKit(kit.text)
            if let id = await companion.signedInAccount { edit(id) { $0.name = "Alex Rivera" } }
        }
        if let id = try? await companion.device().accountId { edit(id) { $0.email = $0.email ?? "alex@example.test" } }
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(4))
            for request in (try? await companion.pairingRequests()) ?? [] { _ = try? await companion.answer(request, approving: true) }
        }
    }
}
#endif
#endif
