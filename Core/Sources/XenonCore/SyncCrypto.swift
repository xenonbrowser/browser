#if XENON_FEATURE_SYNC
import Clibsodium
import CryptoKit
import Foundation

/// The encryption Xenon Sync's clients share (docs/encryption.md in xenonbrowser/sync). The formats are frozen: a
/// browser extension opens what is sealed here, and the reverse. libsodium and CryptoKit do the cryptography.
public enum SyncCrypto {
    public enum Failure: Error, Equatable {
        /// Sealed in a format this version does not know. The data is fine, so it waits for an update.
        case upgradeRequired
        /// Damaged, moved from where it was written, or sealed under another key.
        case unreadable
        /// The server asked for a key derivation weak enough to guess, or heavy enough to stall the device.
        case unsafeKeyDerivation
    }

    /// libsodium must be set up before its first use. It picks the fastest code for the processor.
    private static let sodium: Void = precondition(sodium_init() >= 0)

    // MARK: Text

    /// 32 random bytes as 43 characters: the form of every key, secret and proof.
    public static func randomSecret() -> String { encode(random(32)) }

    static func random(_ count: Int) -> Data {
        SymmetricKey(size: .init(bitCount: count * 8)).withUnsafeBytes { Data($0) }
    }

    /// Unpadded base64url.
    public static func encode(_ data: some DataProtocol) -> String {
        Data(data).base64EncodedString().replacing("+", with: "-").replacing("/", with: "_").replacing("=", with: "")
    }

    public static func decode(_ text: String) throws -> Data {
        guard !text.contains(where: { "+/=".contains($0) }),
              let data = Data(base64Encoded: text.replacing("-", with: "+").replacing("_", with: "/")
                  + String(repeating: "=", count: (4 - text.utf8.count % 4) % 4))
        else { throw Failure.unreadable }
        return data
    }

    /// What a server keeps of a secret: SHA-256 of its text, in lowercase hex.
    public static func verifier(of secret: String) -> String {
        SHA256.hash(data: Data(secret.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Associated data: a compact JSON array, so no two contexts can read the same.
    public static func context(_ parts: Any...) -> Data {
        // Strings and whole numbers always serialize. Slashes stay bare, as JavaScript writes them.
        try! JSONSerialization.data(withJSONObject: parts, options: .withoutEscapingSlashes)
    }

    // MARK: Keys

    static func derive(_ secret: some ContiguousBytes, _ info: String, bytes: Int = 32) -> Data {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: secret), info: Data(info.utf8), outputByteCount: bytes)
            .withUnsafeBytes { Data($0) }
    }

    /// The key that seals an account's data in one generation of its root key.
    static func dataKey(_ root: String, generation: Int) throws -> Data {
        derive(try decode(root), "xenonsync-sdek-v\(generation)")
    }

    public struct Derivation: Codable, Equatable, Sendable {
        public let m, t, p: Int
    }

    /// The key behind a custom server's password. Neither it nor the password is ever sent.
    static func masterKey(password: String, salt: String, _ cost: Derivation) throws -> Data {
        let salt = try decode(salt)
        guard (19_456...262_144).contains(cost.m), (2...10).contains(cost.t), (1...4).contains(cost.p),
              (16...64).contains(salt.count), !password.isEmpty
        else { throw Failure.unsafeKeyDerivation }
        // libsodium runs one lane over a 16-byte salt, which is all that either Sync client has ever created.
        guard cost.p == 1, salt.count == crypto_pwhash_saltbytes() else { throw Failure.upgradeRequired }
        _ = sodium
        var key = Data(count: 32)
        let password = Data(password.utf8)
        let status = key.withUnsafeMutableBytes { key in
            password.withUnsafeBytes { password in
                salt.withUnsafeBytes { salt in
                    crypto_pwhash(key.bindMemory(to: UInt8.self).baseAddress!, 32,
                                  password.bindMemory(to: CChar.self).baseAddress!, UInt64(password.count),
                                  salt.bindMemory(to: UInt8.self).baseAddress!, UInt64(cost.t), cost.m * 1024,
                                  crypto_pwhash_alg_argon2id13())
                }
            }
        }
        guard status == 0 else { throw Failure.unsafeKeyDerivation }
        return key
    }

    /// The only thing a custom server gets in place of the password.
    static func authKey(_ master: Data) -> String { encode(derive(master, "xenonsync-auth-v1")) }
    static func passwordWrapKey(_ master: Data) -> Data { derive(master, "xenonsync-kek-v1") }

    // MARK: Sealing

    private struct Sealed { let nonce, ciphertext: String }

    private static func seal(_ plain: Data, key: Data, context: Data) -> Sealed {
        let nonce = random(24)
        var sealed = Data(count: plain.count + Int(crypto_aead_xchacha20poly1305_ietf_abytes()))
        let count = sealed.count
        // Only a message too long for memory is refused, and nothing here is.
        let status = sealed.withUnsafeMutableBytes { out in
            withBytes(plain, context, nonce, key) { plain, context, nonce, key in
                crypto_aead_xchacha20poly1305_ietf_encrypt(out.bindMemory(to: UInt8.self).baseAddress!, nil,
                                                           plain.baseAddress, UInt64(plain.count),
                                                           context.baseAddress, UInt64(context.count), nil,
                                                           nonce.baseAddress!, key.baseAddress!)
            }
        }
        precondition(status == 0 && count == sealed.count)
        return Sealed(nonce: encode(nonce), ciphertext: encode(sealed))
    }

    private static func open(_ sealed: Sealed, key: Data, context: Data) throws -> Data {
        let nonce = try decode(sealed.nonce), ciphertext = try decode(sealed.ciphertext)
        let tag = Int(crypto_aead_xchacha20poly1305_ietf_abytes())
        guard nonce.count == 24, key.count == 32, ciphertext.count >= tag else { throw Failure.unreadable }
        // One spare byte keeps the address valid for an empty message.
        var plain = Data(count: ciphertext.count - tag + 1)
        let status = plain.withUnsafeMutableBytes { out in
            withBytes(ciphertext, context, nonce, key) { ciphertext, context, nonce, key in
                crypto_aead_xchacha20poly1305_ietf_decrypt(out.bindMemory(to: UInt8.self).baseAddress!, nil, nil,
                                                           ciphertext.baseAddress!, UInt64(ciphertext.count),
                                                           context.baseAddress, UInt64(context.count),
                                                           nonce.baseAddress!, key.baseAddress!)
            }
        }
        guard status == 0 else { throw Failure.unreadable }
        return plain.dropLast()
    }

    private static func withBytes<T>(_ a: Data, _ b: Data, _ c: Data, _ d: Data,
                                     _ body: (UnsafeBufferPointer<UInt8>, UnsafeBufferPointer<UInt8>,
                                              UnsafeBufferPointer<UInt8>, UnsafeBufferPointer<UInt8>) -> T) -> T {
        _ = sodium
        return a.withUnsafeBytes { a in b.withUnsafeBytes { b in c.withUnsafeBytes { c in d.withUnsafeBytes { d in
            body(a.bindMemory(to: UInt8.self), b.bindMemory(to: UInt8.self),
                 c.bindMemory(to: UInt8.self), d.bindMemory(to: UInt8.self))
        } } } }
    }

    private static let algorithm = "xchacha20poly1305"

    /// One sealed value of an account's data, as the service stores it.
    public struct Envelope: Codable, Equatable, Sendable {
        public var v = 2
        public let keyVersion: Int
        public var alg = SyncCrypto.algorithm
        public let nonce: String
        public let ciphertext: String
    }

    public static func seal(_ plain: Data, root: String, generation: Int, context: Data) throws -> Envelope {
        let sealed = seal(plain, key: try dataKey(root, generation: generation), context: context)
        return Envelope(keyVersion: generation, nonce: sealed.nonce, ciphertext: sealed.ciphertext)
    }

    /// Checks the format before the key: data from a newer version must never look damaged.
    public static func open(_ envelope: Envelope, root: String, context: Data) throws -> Data {
        guard envelope.v == 2 else { throw Failure.upgradeRequired }
        guard envelope.alg == algorithm else { throw Failure.unreadable }
        return try open(Sealed(nonce: envelope.nonce, ciphertext: envelope.ciphertext),
                        key: try dataKey(root, generation: envelope.keyVersion), context: context)
    }

    /// A root key sealed under another key. Its own format, with its own version.
    private struct Wrap: Codable {
        var v = 1
        var alg = SyncCrypto.algorithm
        let nonce, ciphertext: String
    }

    static func wrap(_ root: String, key: Data, context: Data = Data()) throws -> String {
        let sealed = seal(try decode(root), key: key, context: context)
        return json(Wrap(nonce: sealed.nonce, ciphertext: sealed.ciphertext))
    }

    static func unwrap(_ text: String, key: Data, context: Data = Data()) throws -> String {
        guard let wrap = try? JSONDecoder().decode(Wrap.self, from: Data(text.utf8)) else { throw Failure.unreadable }
        guard wrap.v == 1, wrap.alg == algorithm else { throw Failure.upgradeRequired }
        let root = try open(Sealed(nonce: wrap.nonce, ciphertext: wrap.ciphertext), key: key, context: context)
        guard root.count == 32 else { throw Failure.unreadable }
        return encode(root)
    }

    static func json(_ value: some Encodable) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        return String(decoding: try! encoder.encode(value), as: UTF8.self)
    }

    // MARK: Between devices

    private static let requestLabel = "xenonsync-auth-request-v1"

    /// A device's P-256 key pair. The private half is its 32 raw bytes, as text.
    public struct KeyPair: Codable, Equatable, Sendable {
        public let privateKey, publicKey: String

        public init() {
            let key = P256.KeyAgreement.PrivateKey()
            privateKey = SyncCrypto.encode(key.rawRepresentation)
            publicKey = SyncCrypto.encode(key.publicKey.x963Representation)
        }
    }

    private static func shared(_ key: P256.KeyAgreement.PrivateKey, with peer: String) throws -> Data {
        guard let peer = try? P256.KeyAgreement.PublicKey(x963Representation: decode(peer)),
              let secret = try? key.sharedSecretFromKeyAgreement(with: peer) else { throw Failure.unreadable }
        return secret.withUnsafeBytes { derive(Data($0), requestLabel) }
    }

    /// Seals a root key to another device's public key, from a key pair used only this once.
    static func give(_ root: String, to publicKey: String, context: Data) throws -> (senderKey: String, sealed: String) {
        let sender = P256.KeyAgreement.PrivateKey()
        return (encode(sender.publicKey.x963Representation),
                try wrap(root, key: shared(sender, with: publicKey), context: context))
    }

    static func take(_ sealed: String, from senderKey: String, with pair: KeyPair, context: Data) throws -> String {
        guard let key = try? P256.KeyAgreement.PrivateKey(rawRepresentation: decode(pair.privateKey))
        else { throw Failure.unreadable }
        return try unwrap(sealed, key: shared(key, with: senderKey), context: context)
    }

    /// What both devices show for one request, so a key a server swapped in is seen.
    public static func requestPhrase(_ publicKey: String) throws -> String {
        crockford(Data(SHA256.hash(data: Data(requestLabel.utf8) + (try decode(publicKey)))).prefix(10))
    }

    /// What both devices show for the root key itself. The service never holds that key, so it cannot make this.
    public static func keyPhrase(_ root: String) throws -> String {
        crockford(derive(try decode(root), "xenonsync-key-check-v1", bytes: 10))
    }

    /// Proves to a custom server that a device holding the account's key approved this exact request.
    static func approval(root: String, id: String, kind: String, publicKey: String) throws -> String {
        let label = "xenonsync-approval-v1"
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: derive(try decode(root), label))
        return encode(try key.signature(for: Data([label, id, kind, publicKey].joined(separator: "\n").utf8)))
    }

    // MARK: Codes

    // Crockford's base 32 has no I, L, O or U.
    private static let digits = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")

    static func crockford(_ data: Data) -> String {
        var bits = 0, value = 0
        var text = [Character]()
        for byte in data {
            value = (value << 8 | Int(byte)) & 0xffff
            bits += 8
            while bits >= 5 {
                text.append(digits[value >> (bits - 5) & 31])
                bits -= 5
            }
        }
        return stride(from: 0, to: text.count, by: 4).map { String(text[$0..<min($0 + 4, text.count)]) }.joined(separator: "-")
    }

    static let codeBytes = 20

    /// A typed recovery code. Reads I and L as 1 and O as 0, and ignores case, spaces and dashes.
    static func parseCode(_ text: String) -> Data? {
        let characters = text.uppercased().filter { !$0.isWhitespace && $0 != "-" }
            .map { "IL".contains($0) ? "1" : $0 == "O" ? "0" : $0 }
        guard characters.count == codeBytes * 8 / 5 else { return nil }
        var bits = 0, value = 0
        var data = Data()
        for character in characters {
            guard let digit = digits.firstIndex(of: character) else { return nil }
            value = (value << 5 | digit) & 0xfff
            bits += 5
            if bits >= 8 {
                data.append(UInt8(value >> (bits - 8) & 0xff))
                bits -= 8
            }
        }
        return data
    }
}
#endif
