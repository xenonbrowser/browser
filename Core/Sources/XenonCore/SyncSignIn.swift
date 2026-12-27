#if XENON_FEATURE_SYNC
import AuthenticationServices

/// The two system screens a sign-in needs. Tests answer for the person.
public struct SyncSignIn: Sendable {
    /// Creates a passkey, or asks for one.
    public let passkey: @Sendable (SyncPasskeyOptions) async throws -> SyncPasskeyCredential
    /// Opens a provider's page and gives back the address it ended on.
    public let page: @Sendable (_ start: URL, _ callback: URL) async throws -> URL

    public init(passkey: @escaping @Sendable (SyncPasskeyOptions) async throws -> SyncPasskeyCredential,
                page: @escaping @Sendable (URL, URL) async throws -> URL) {
        (self.passkey, self.page) = (passkey, page)
    }
}

/// WebAuthn options, as far as the system's passkeys use them.
public struct SyncPasskeyOptions: Decodable, Equatable, Sendable {
    public struct User: Equatable, Sendable { public let id: Data; public let name: String }

    public let challenge: Data
    public let relyingParty: String
    /// The account a new passkey is for. Nil when signing in.
    public let user: User?
    /// Passkeys that may sign in, or that the account already has.
    public let credentials: [Data]

    private struct Wire: Decodable {
        struct Party: Decodable { let id: String }
        struct Person: Decodable { let id, name: String }
        struct Credential: Decodable { let id: String }
        let challenge: String
        let rp: Party?
        let rpId: String?
        let user: Person?
        let excludeCredentials, allowCredentials: [Credential]?
    }

    public init(from decoder: any Decoder) throws {
        let wire = try Wire(from: decoder)
        challenge = try SyncCrypto.decode(wire.challenge)
        relyingParty = wire.rp?.id ?? wire.rpId ?? ""
        user = try wire.user.map { User(id: try SyncCrypto.decode($0.id), name: $0.name) }
        credentials = try (wire.excludeCredentials ?? wire.allowCredentials ?? []).map { try SyncCrypto.decode($0.id) }
    }
}

/// What the system made with a passkey, on its way to the service unchanged.
public struct SyncPasskeyCredential: Equatable, Sendable {
    public enum Proof: Equatable, Sendable {
        case created(attestation: Data)
        case signedIn(authenticatorData: Data, signature: Data, user: Data)
    }

    let id: Data
    let clientData: Data
    let proof: Proof

    public init(id: Data, clientData: Data, proof: Proof) {
        (self.id, self.clientData, self.proof) = (id, clientData, proof)
    }

    var json: [String: Any] {
        var response = ["clientDataJSON": SyncCrypto.encode(clientData)]
        switch proof {
        case .created(let attestation): response["attestationObject"] = SyncCrypto.encode(attestation)
        case .signedIn(let data, let signature, let user):
            response["authenticatorData"] = SyncCrypto.encode(data)
            response["signature"] = SyncCrypto.encode(signature)
            response["userHandle"] = SyncCrypto.encode(user)
        }
        let id = SyncCrypto.encode(id)
        return ["id": id, "rawId": id, "type": "public-key", "clientExtensionResults": [String: Any](), "response": response]
    }
}
#endif
