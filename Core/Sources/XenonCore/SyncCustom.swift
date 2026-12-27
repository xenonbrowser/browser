#if XENON_FEATURE_SYNC
import Foundation

/// The same account on a server someone runs themselves (docs/protocol.md §7 in xenonbrowser/sync). Its dashboard
/// manages the account. This profile only joins it, approves other devices and leaves.
extension SyncAccount {
    private struct Credentials: Decodable {
        let deviceId, accessToken, refreshToken: String
        let accountKeyVersion: Int
        /// Sealed with the password, after signing in with it.
        let wrappedAccountKey: String?
        /// Sealed by the device that approved, together with its one-time key.
        let encryptedAccountKey, approverPublicKey: String?
    }

    private static let client = ["browser": "xenon", "platform": "ios"]

    private func url(_ service: SyncService, _ path: String) throws -> URL {
        guard case .custom(let base) = service else { throw SyncProblem.superseded }
        return base.appending(path: "api/xenon/v1/" + path)
    }

    /// Joins with the account's password, which never leaves this device: the server gets a key derived from it.
    public func connect(to service: SyncService, email: String, password: String, name: String) async throws {
        struct Prelogin: Decodable { let kdfSalt: String; let kdfParams: SyncCrypto.Derivation }
        guard try saved().device == nil else { throw SyncProblem.superseded }
        let departures = departures
        try await check(service, again: true)
        let cost: Prelogin = try await ask(SyncTransport.request(try url(service, "auth/prelogin"), ["email": email]))
        let master = try SyncCrypto.masterKey(password: password, salt: cost.kdfSalt, cost.kdfParams)
        let credentials: Credentials = try await ask(SyncTransport.request(
            try url(service, "devices/register"),
            Self.client.merging(["email": email, "authKey": SyncCrypto.authKey(master), "name": SyncLabel.shortened(name)]) { $1 }))
        var device = customDevice(service, email, credentials)
        do {
            let key = try SyncCrypto.unwrap(credentials.wrappedAccountKey ?? "", key: SyncCrypto.passwordWrapKey(master))
            device.root = SyncRoot(generation: credentials.accountKeyVersion, key: key)
            guard departures == self.departures else { throw SyncProblem.superseded }
            try await join(device)
        } catch {
            _ = await revokeCustom(device, access: credentials.accessToken)
            throw error
        }
        access = credentials.accessToken
    }

    private func customDevice(_ service: SyncService, _ email: String, _ credentials: Credentials) -> SyncDevice {
        SyncDevice(service: service, accountId: email, deviceId: credentials.deviceId, token: credentials.refreshToken,
                   root: SyncRoot(generation: credentials.accountKeyVersion, key: ""))
    }

    /// Asks a connected device of the account to let this one in, without the password.
    public func requestPairing(at service: SyncService, email: String, name: String) async throws -> PairingOffer {
        struct Begun: Decodable { let id, secret, expiresAt: String }
        guard try saved().device == nil else { throw SyncProblem.superseded }
        try await check(service, again: true)
        let keys = SyncCrypto.KeyPair()
        let begun: Begun = try await ask(SyncTransport.request(try url(service, "auth/requests"), [
            "email": email, "kind": "device", "publicKey": keys.publicKey, "deviceName": SyncLabel.shortened(name),
        ]))
        let device = SyncDevice(service: service, accountId: email, token: "", root: SyncRoot(generation: 1, key: ""))
        let request = SyncPairing(device: device, requestId: begun.id, keys: keys, expires: Self.date(begun.expiresAt),
                                  secret: begun.secret)
        pairing = request
        return PairingOffer(phrase: try SyncCrypto.requestPhrase(keys.publicKey), code: nil, expires: request.expires)
    }

    func collectCustomPairing(_ request: SyncPairing) async throws -> PairingAnswer {
        struct Poll: Decodable {
            let status: String
            let credentials: Credentials?

            private enum Key: CodingKey { case status }
            init(from decoder: any Decoder) throws {
                status = try decoder.container(keyedBy: Key.self).decode(String.self, forKey: .status)
                credentials = status == "approved" ? try Credentials(from: decoder) : nil
            }
        }
        let poll: Poll
        do {
            let path = "auth/requests/\(request.requestId)/poll"
            poll = try await ask(SyncTransport.request(try url(request.device.service, path),
                                                                    Self.client.merging(["secret": request.secret]) { $1 }))
        } catch SyncProblem.refused(status: 409, code: _) { return .full }
        guard pairing?.requestId == request.requestId else {
            if let credentials = poll.credentials {
                _ = await revokeCustom(customDevice(request.device.service, request.device.accountId, credentials),
                                       access: credentials.accessToken)
            }
            throw SyncProblem.superseded
        }
        guard let credentials = poll.credentials else {
            if poll.status == "pending" { return .waiting }
            pairing = nil
            return poll.status == "denied" ? .denied : .expired
        }
        var approved = request
        approved.device = customDevice(request.device.service, request.device.accountId, credentials)
        approved.isApproved = true
        access = credentials.accessToken
        do {
            let key = try SyncCrypto.take(credentials.encryptedAccountKey ?? "", from: credentials.approverPublicKey ?? "",
                                          with: request.keys, context: Data(request.requestId.utf8))
            approved.device.root = SyncRoot(generation: credentials.accountKeyVersion, key: key)
            pairing = approved
            return .approved(phrase: try SyncCrypto.keyPhrase(key))
        } catch {
            pairing = approved
            await discardPairing()
            throw error
        }
    }

    func discardCustom(_ device: SyncDevice) async {
        _ = await revokeCustom(device, access: access)
        access = nil
    }

    // MARK: As a connected device

    /// A request as this device. An access token lasts minutes, so one refusal is answered with a new one.
    private func callCustom(_ path: String, _ body: [String: Any]? = nil) async throws -> Data {
        let device = try device()
        guard !device.accessLost else { throw SyncProblem.accessLost }
        let address = try url(device.service, path)
        func send(_ token: String) async throws -> Data {
            let data = try await transport.answer(to: Self.versioned(SyncTransport.request(address, body, token: token)))
            guard try self.device().deviceId == device.deviceId else { throw SyncProblem.superseded }
            return data
        }
        let token = if let access { access } else { try await refresh(device) }
        do { return try await send(token) } catch SyncProblem.refused(status: 401, code: _) {
            // Another request may have fetched a new one meanwhile.
            let next = if let access, access != token { access } else { try await refresh(device) }
            return try await send(next)
        }
    }

    private static func versioned(_ request: URLRequest) -> URLRequest {
        var request = request
        request.setValue("1", forHTTPHeaderField: "X-Protocol-Version")
        return request
    }

    private struct Refreshed: Decodable { let accessToken, refreshToken: String }

    /// The server replaces the refresh token on every use, so simultaneous requests have to share one.
    private func refresh(_ device: SyncDevice) async throws -> String {
        if let refreshing { return try await refreshing.value }
        let task = Task {
            defer { refreshing = nil }
            let tokens: Refreshed
            do {
                tokens = try await ask(SyncTransport.request(try url(device.service, "devices/credentials/refresh"),
                                                                          ["refreshToken": device.token]))
            } catch SyncProblem.refused(let status, let code) {
                guard status != 429, status < 500 else { throw SyncProblem.refused(status: status, code: code) }
                try update(device) { $0.accessLost = true }
                throw SyncProblem.accessLost
            }
            try update(device) { $0.token = tokens.refreshToken }
            access = tokens.accessToken
            return tokens.accessToken
        }
        refreshing = task
        return try await task.value
    }

    func revokeCustom(_ device: SyncDevice, access: String?) async -> Bool {
        guard let address = try? url(device.service, "devices/self/revoke") else { return false }
        func send(_ token: String) async throws {
            _ = try await transport.answer(to: Self.versioned(SyncTransport.request(address, [:], token: token)))
        }
        do {
            if let access, (try? await send(access)) != nil { return true }
            let tokens: Refreshed = try await ask(SyncTransport.request(
                try url(device.service, "devices/credentials/refresh"), ["refreshToken": device.token]))
            try await send(tokens.accessToken)
            return true
        } catch { return false }
    }

    func customPairingRequests() async throws -> [PairingRequest] {
        struct Pending: Decodable { let id, kind, publicKey, expiresAt: String; let deviceName: String? }
        let answer = try await callCustom("devices/auth-requests")
        guard let pending = try? JSONDecoder().decode([Pending].self, from: answer) else { throw SyncProblem.refused(status: 502, code: "") }
        // A password reset is approved in the dashboard's own flow, which needs two devices.
        return pending.filter { ["device", "web"].contains($0.kind) }.map {
            PairingRequest(id: $0.id, deviceId: "", publicKey: $0.publicKey, name: $0.deviceName, kind: $0.kind,
                           expires: Self.date($0.expiresAt))
        }
    }

    func answerCustom(_ request: PairingRequest, approving: Bool) async throws -> Bool {
        let root = try device().root.key
        var body: [String: Any] = ["approve": approving]
        if approving {
            body["approvalSignature"] = try SyncCrypto.approval(root: root, id: request.id, kind: request.kind,
                                                                publicKey: request.publicKey)
            // A dashboard session gets no key: only a device may read the account's data.
            if request.kind == "device" {
                let given = try SyncCrypto.give(root, to: request.publicKey, context: Data(request.id.utf8))
                body["approverPublicKey"] = given.senderKey
                body["encryptedAccountKey"] = given.sealed
            }
        }
        do {
            _ = try await callCustom("devices/auth-requests/\(request.id)/respond", body)
            return true
        } catch SyncProblem.refused(status: 404, code: _) { return false }
    }

    /// An unreadable date counts as over, so nothing waits on it.
    private static func date(_ text: String) -> Date {
        (try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
            ?? (try? Date(text, strategy: .iso8601)) ?? .distantPast
    }
}
#endif
