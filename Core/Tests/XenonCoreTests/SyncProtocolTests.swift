#if XENON_FEATURE_SYNC
import CryptoKit
import Foundation
import Testing
@testable import XenonCore

/// Synthetic vectors copied unchanged from xenonbrowser/sync (web/src/vault/fixtures and web/src/crypto/fixtures).
/// Its extension and service pass the same files.
enum SyncFixture {
    static func json(_ name: String) throws -> [String: Any] {
        #if SWIFT_PACKAGE
        let url = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "SyncFixtures/\(name).json")
        #else
        let url = try #require(Bundle(for: Token.self).url(forResource: name, withExtension: "json"))
        #endif
        return try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    static func decode<T: Decodable>(_ value: Any?) throws -> T {
        try JSONDecoder().decode(T.self, from: JSONSerialization.data(withJSONObject: try #require(value)))
    }

    static func verifyingKey(_ text: String) throws -> Curve25519.Signing.PublicKey {
        try .init(rawRepresentation: SyncCrypto.decode(text))
    }

    private final class Token {}
}

struct SyncProtocolTests {
    @Test func serviceIdentityIsCheckedAgainstTheChoice() throws {
        let fixture = try SyncFixture.json("protocol-v1")
        let offers = try #require(fixture["offers"] as? [String: [String: Any]])
        let cases = try #require(fixture["negotiation"] as? [[String: Any]])
        #expect(cases.count == 13)
        for item in cases {
            let offer = try #require(offers[item["offer"] as? String ?? ""])
                .merging(item["patch"] as? [String: Any] ?? [:]) { $1 }
            let service: SyncService = item["selected"] as? String == "hosted"
                ? .hosted(.production) : .custom(URL(string: "https://sync.example.test")!)
            #expect(service.accepts(offer) == (item["expect"] as? String != "unsupported"), "\(item["name"] ?? "")")
        }
        #expect(!SyncService.hosted(.production).accepts(nil))
    }

    @Test func customAddressesNeedHTTPSExceptOnThisDevice() throws {
        let cases = try #require(try SyncFixture.json("protocol-v1")["endpoints"] as? [[String: String]])
        #expect(cases.count == 11)
        for item in cases {
            let name = item["name"] ?? "", typed = try #require(item["typed"])
            switch item["expect"] {
            case "insecure": #expect(throws: SyncService.AddressProblem.insecure, "\(name)") { try SyncService.custom(typed: typed) }
            case "invalid": #expect(throws: SyncService.AddressProblem.invalid, "\(name)") { try SyncService.custom(typed: typed) }
            default: #expect(try SyncService.custom(typed: typed).version.absoluteString == item["version"], "\(name)")
            }
        }
    }

    @Test func recordsOpenOnlyWithTheirKeyAndPlace() throws {
        let fixture = try SyncFixture.json("protocol-v1"), vectors = try SyncFixture.json("extension-vectors")
        let root = try #require(vectors["akB64"] as? String)
        let bookmark = try #require(vectors["bookmark"] as? [String: Any])
        let rotated = try #require(fixture["rotated"] as? [String: Any])
        let newRoot = try #require(rotated["akB64"] as? String)
        let expected = try #require(bookmark["plaintext"] as? NSDictionary)

        for item in try #require(fixture["records"] as? [[String: Any]]) where item["source"] as? String != "visit" {
            let name = item["name"] as? String ?? "", isRotated = item["source"] as? String == "rotated"
            var sealed = try #require((isRotated ? rotated : bookmark)["envelope"] as? [String: Any])
            if let v = item["v"] { sealed["v"] = v }
            if item["flipFirstBit"] != nil {
                var bytes = try SyncCrypto.decode(try #require(sealed["ciphertext"] as? String))
                bytes[0] ^= 0x80
                sealed["ciphertext"] = SyncCrypto.encode(bytes)
            }
            let envelope: SyncCrypto.Envelope = try SyncFixture.decode(sealed)
            let place = SyncCrypto.context("bookmark", try #require(bookmark["objectId"] as? String),
                                           item["operationType"] as? String ?? "create")
            let open = { try SyncCrypto.open(envelope, root: item["key"] == nil ? root : newRoot, context: place) }
            switch item["expect"] as? String {
            case "upgrade_required": #expect(throws: SyncCrypto.Failure.upgradeRequired, "\(name)") { try open() }
            case "unreadable": #expect(throws: SyncCrypto.Failure.unreadable, "\(name)") { try open() }
            default: #expect(try JSONSerialization.jsonObject(with: open()) as? NSDictionary == expected, "\(name)")
            }
        }
    }

    @Test func passwordKeysMatchTheExtension() throws {
        let account = try #require(try SyncFixture.json("protocol-v1")["customAccount"] as? [String: Any])
        let registration = try #require(account["registration"] as? [String: Any])
        let cost: SyncCrypto.Derivation = try SyncFixture.decode(registration["kdfParams"])
        let salt = try #require(registration["kdfSalt"] as? String), password = try #require(account["password"] as? String)
        let master = try SyncCrypto.masterKey(password: password, salt: salt, cost)
        #expect(SyncCrypto.authKey(master) == registration["authKey"] as? String)
        let root = try SyncCrypto.unwrap(try #require(registration["wrappedAk"] as? String), key: SyncCrypto.passwordWrapKey(master))
        #expect(root == (try SyncFixture.json("extension-vectors")["akB64"] as? String))

        #expect(throws: SyncCrypto.Failure.unreadable) {
            let wrong = try SyncCrypto.masterKey(password: password + "x", salt: salt, cost)
            return try SyncCrypto.unwrap(registration["wrappedAk"] as! String, key: SyncCrypto.passwordWrapKey(wrong))
        }
        for unsafe in [SyncCrypto.Derivation(m: 1024, t: 2, p: 1), .init(m: 19_456, t: 1, p: 1), .init(m: 1 << 22, t: 2, p: 1)] {
            #expect(throws: SyncCrypto.Failure.unsafeKeyDerivation) {
                try SyncCrypto.masterKey(password: password, salt: salt, unsafe)
            }
        }
    }

    /// What the extension sealed opens here, and what is sealed here has the same form.
    @Test func hostedKeysMatchTheExtension() throws {
        struct Vectors: Decodable {
            struct Kit: Decodable { let text, wrap: String }
            struct Pairing: Decodable { let approverKey, grant: String }
            struct Label: Decodable { let sealed, name: String; let revision: Int }
            let accountId, deviceId, requestId, root, requestPhrase, keyPhrase, rekey, keyring: String
            let generation: Int
            let earlier: [SyncRoot]
            let kit: Kit
            let identity: SyncCrypto.KeyPair
            let pairing: Pairing
            let label: Label
        }
        let made: Vectors = try SyncFixture.decode(SyncFixture.json("hosted-keys-v1"))
        let root = SyncRoot(generation: made.generation, key: made.root)
        var device = SyncDevice(service: .hosted(.production), accountId: made.accountId, deviceId: made.deviceId, token: "",
                                root: root, identity: made.identity)
        let kit = try #require(RecoveryKit(made.kit.text))
        #expect(try kit.open(made.kit.wrap) == made.root)
        #expect(try SyncCrypto.requestPhrase(made.identity.publicKey) == made.requestPhrase)
        #expect(try SyncCrypto.keyPhrase(made.root) == made.keyPhrase)
        #expect(try SyncCrypto.take(made.pairing.grant, from: made.pairing.approverKey, with: made.identity,
                                    context: SyncAccount.pairingContext(device, requestId: made.requestId)) == made.root)
        #expect(try SyncAccount.openChangedRoot(made.rekey, generation: made.generation, for: device) == made.root)
        #expect(try SyncKeyring.open(made.keyring, accountId: made.accountId, under: root) == made.earlier)
        let label = SyncLabel(made.label.sealed, revision: made.label.revision, of: made.deviceId, for: device)
        #expect(label?.name == made.label.name && label?.key == made.identity.publicKey)
        #expect(SyncLabel(made.label.sealed, revision: made.label.revision + 1, of: made.deviceId, for: device) == nil)
        device.root = SyncRoot(generation: made.generation, key: SyncCrypto.randomSecret())
        #expect(SyncLabel(made.label.sealed, revision: made.label.revision, of: made.deviceId, for: device) == nil)
    }

    /// Ed25519 signatures from CryptoKit are randomized, so this checks the signature instead of its bytes.
    @Test func approvalsVerifyWithTheRegisteredKey() throws {
        let vector = try SyncFixture.json("approval-vector")
        let request = try #require(vector["request"] as? [String: String])
        let signature = try SyncCrypto.approval(root: try #require(vector["akB64"] as? String), id: request["id"]!,
                                                kind: request["kind"]!, publicKey: request["publicKey"]!)
        let key = try SyncFixture.verifyingKey(try #require(vector["approvalPublicKey"] as? String))
        let message = Data(["xenonsync-approval-v1", request["id"]!, request["kind"]!, request["publicKey"]!].joined(separator: "\n").utf8)
        #expect(key.isValidSignature(try SyncCrypto.decode(signature), for: message))
        #expect(key.isValidSignature(try SyncCrypto.decode(try #require(vector["signature"] as? String)), for: message))
    }
}
#endif
