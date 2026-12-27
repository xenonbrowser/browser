#if XENON_FEATURE_SYNC
import Foundation

/// The one paper copy of an account's key. Whoever holds it and can sign in to the account can read everything in it.
public struct RecoveryKit: Equatable, Sendable {
    let service: String
    let accountId: String
    let generation: Int
    let kitId: String
    let code: String

    /// The saved text. The names never change, so a kit saved in one language can be read in another.
    public var text: String {
        """
        Xenon Account recovery kit
        Service: \(service)
        Account: \(accountId)
        Generation: \(generation)
        Kit: \(kitId)
        Code: \(code)

        """
    }

    init(service: String, accountId: String, generation: Int, kitId: String, code: String) {
        (self.service, self.accountId, self.generation, self.kitId, self.code) = (service, accountId, generation, kitId, code)
    }

    /// Nil unless every line is there. A page asks this at each keystroke, so text far too long for a kit isn't read.
    public init?(_ text: String) {
        guard text.utf8.count <= 10 * 1024 else { return nil }
        func field(_ name: String, _ value: String) -> String? {
            let line = try! Regex("(?im)^\\s*\(name):\\s*(\(value))\\s*$")
            return text.firstMatch(of: line)?.output[1].substring.map(String.init)
        }
        guard let service = field("Service", "\\S+"), let accountId = field("Account", "[A-Za-z0-9_-]{43}"),
              let generation = field("Generation", "[1-9][0-9]{0,8}").flatMap({ Int($0) }),
              let kitId = field("Kit", "[A-Za-z0-9_-]{43}"), let code = field("Code", "[A-Za-z0-9 -]+"),
              SyncCrypto.parseCode(code) != nil else { return nil }
        self.init(service: service, accountId: accountId, generation: generation, kitId: kitId, code: code)
    }

    /// What the service keeps of a kit: enough to check one, never enough to open it.
    struct Wire: Codable, Equatable, Sendable {
        let kitId, verifier, wrap: String
        var json: [String: Any] { ["kitId": kitId, "verifier": verifier, "wrap": wrap] }
    }

    private static func context(_ accountId: String, _ kitId: String) -> Data {
        SyncCrypto.context("xenon-sync/recovery-kit/v1", accountId, kitId)
    }

    static func make(service: String, accountId: String, generation: Int, root: String) throws -> (kit: Self, wire: Wire) {
        let code = SyncCrypto.random(SyncCrypto.codeBytes), kitId = SyncCrypto.randomSecret()
        let kit = Self(service: service, accountId: accountId, generation: generation, kitId: kitId,
                       code: SyncCrypto.crockford(code))
        let wrap = try SyncCrypto.wrap(root, key: SyncCrypto.derive(code, "xenonsync-recovery-kek-v1"),
                                       context: context(accountId, kitId))
        return (kit, Wire(kitId: kitId, verifier: SyncCrypto.verifier(of: kit.proof), wrap: wrap))
    }

    // Every kit's code was read with `parseCode` or made here.
    private var secret: Data { SyncCrypto.parseCode(code)! }
    var proof: String { SyncCrypto.encode(SyncCrypto.derive(secret, "xenonsync-recovery-auth-v1")) }

    func open(_ wrap: String) throws -> String {
        try SyncCrypto.unwrap(wrap, key: SyncCrypto.derive(secret, "xenonsync-recovery-kek-v1"),
                              context: Self.context(accountId, kitId))
    }
}

/// An account's root key in one generation. Written as a pair, `[generation, root]`.
struct SyncRoot: Codable, Equatable, Sendable {
    let generation: Int
    let key: String

    init(generation: Int, key: String) { (self.generation, self.key) = (generation, key) }

    init(from decoder: any Decoder) throws {
        var pair = try decoder.unkeyedContainer()
        self.init(generation: try pair.decode(Int.self), key: try pair.decode(String.self))
    }

    func encode(to encoder: any Encoder) throws {
        var pair = encoder.unkeyedContainer()
        try pair.encode(generation)
        try pair.encode(key)
    }
}

/// What makes one profile a device of an account. All of it stays in this device's keychain.
struct SyncDevice: Codable, Equatable, Sendable {
    let service: SyncService
    /// Random for a hosted account, the email address on a custom server.
    let accountId: String
    var deviceId = ""
    /// Proves the device: its own secret at the hosted service, the current refresh token on a custom server.
    var token: String
    var root: SyncRoot
    /// The roots before this one, newest last. They open what was sealed before the keys changed.
    var earlier: [SyncRoot] = []
    /// A new root is sealed to this key. Custom servers never change theirs.
    var identity: SyncCrypto.KeyPair?
    /// The kit made here, until its saved copy was read back.
    var kit: RecoveryKit.Wire?
    /// The device's name, until the account has it.
    var name: String?
    var accessLost = false

    var isHosted: Bool { if case .hosted = service { true } else { false } }

    var proof: [String: Any] {
        ["accountId": accountId, "deviceId": deviceId, "generation": root.generation, "token": token]
    }

    func key(for generation: Int) -> String? {
        generation == root.generation || !isHosted ? root.key : earlier.first { $0.generation == generation }?.key
    }

    func open(_ sealed: SyncCrypto.Envelope, context: Data) throws -> Data {
        guard let key = key(for: sealed.keyVersion) else { throw SyncCrypto.Failure.unreadable }
        return try SyncCrypto.open(sealed, root: key, context: context)
    }
}

/// The earlier roots, sealed under the current one.
enum SyncKeyring {
    private static let limit = 12_288

    private static func context(_ accountId: String, _ generation: Int) -> Data {
        SyncCrypto.context("keyring", accountId, generation)
    }

    /// Nil past the service's limit: leaving a root out would make what it protects unreadable.
    // ponytail: ends key changes after about 130. The extension shares the limit, so both lift it together.
    static func seal(_ earlier: [SyncRoot], accountId: String, under root: SyncRoot) throws -> String? {
        let sealed = SyncCrypto.json(try SyncCrypto.seal(Data(SyncCrypto.json(earlier).utf8), root: root.key,
                                                         generation: root.generation,
                                                         context: context(accountId, root.generation)))
        return sealed.utf8.count <= limit ? sealed : nil
    }

    static func open(_ sealed: String?, accountId: String, under root: SyncRoot) throws -> [SyncRoot] {
        guard let sealed else { return [] }
        let envelope = try JSONDecoder().decode(SyncCrypto.Envelope.self, from: Data(sealed.utf8))
        let plain = try SyncCrypto.open(envelope, root: root.key, context: context(accountId, root.generation))
        return try JSONDecoder().decode([SyncRoot].self, from: plain)
    }
}

/// A device's name together with its identity key, sealed under the account's key. The service writes the list of
/// devices, so one whose key no label holds was not put there by the account's own devices.
struct SyncLabel: Codable, Equatable, Sendable {
    let name, key: String

    /// Counted as the extension counts it, which keeps the sealed label well under the service's limit.
    static func shortened(_ name: String) -> String {
        var name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        while name.utf16.count > 64 { name.removeLast() }
        return name
    }

    private static func context(_ deviceId: String, _ generation: Int, _ revision: Int) -> Data {
        SyncCrypto.context("deviceLabel", deviceId, generation, revision)
    }

    static func seal(name: String, key: String, for deviceId: String, revision: Int, by device: SyncDevice) throws -> String {
        let label = Self(name: shortened(name), key: key)
        return SyncCrypto.json(try SyncCrypto.seal(Data(SyncCrypto.json(label).utf8), root: device.root.key,
                                                   generation: device.root.generation,
                                                   context: context(deviceId, device.root.generation, revision)))
    }

    /// Nil for a label this device can't read.
    init?(_ sealed: String, revision: Int, of deviceId: String, for device: SyncDevice) {
        guard let envelope = try? JSONDecoder().decode(SyncCrypto.Envelope.self, from: Data(sealed.utf8)),
              let plain = try? device.open(envelope, context: Self.context(deviceId, envelope.keyVersion, revision)),
              let label = try? JSONDecoder().decode(Self.self, from: plain),
              !Self.shortened(label.name).isEmpty else { return nil }
        self.init(name: Self.shortened(label.name), key: label.key)
    }

    private init(name: String, key: String) { (self.name, self.key) = (name, key) }
}
#endif
