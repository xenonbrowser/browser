#if XENON_FEATURE_REPORT_SYNC || XENON_FEATURE_STATS_SYNC
import CryptoKit
import FeedbackIntakeClient
import Foundation

struct CloudEntry: Codable, Sendable {
    let name: String
    var bytes: Data
    var version: Data
}

struct CloudPage: Sendable {
    let records: [CloudEntry]
    let token: Data
    let more: Bool
}

public enum CloudFailure: Error {
    case expired, changed, unavailable, invalid, missingKey, conflict
}

protocol PrivateZone: Sendable {
    func account() async throws -> String
    func changes(in zone: String, since token: Data?) async throws -> CloudPage
    func save(_ entry: CloudEntry, in zone: String) async throws -> CloudEntry
}

/// Each collection has an independent private zone, writer keys and cursor.
/// The collection owns consent and reconciliation. Only ciphertext, opaque
/// names and server versions survive here between passes.
actor EncryptedCloudStore {
    enum Value: Codable, Equatable, Sendable {
        case live(Data)
        case deleted(Data)
    }

    private struct Progress: Codable {
        var token: Data?
        var entries = [String: CloudEntry]()
        var writer: String?
        var rotating = false
    }

    private struct Envelope: Codable {
        let key: String
        let sealed: Data
    }

    let zone: any PrivateZone
    let keys: any FeedbackReceiptStore
    let collection: String
    let directory: URL
    private var progress = Progress()
    private var scope = ""
    private var consent: (@Sendable () async throws -> Void)?

    init(zone: any PrivateZone, keys: any FeedbackReceiptStore, collection: String, directory: URL) {
        self.zone = zone
        self.keys = keys
        self.collection = collection
        self.directory = directory
    }

    private func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func name(_ id: UUID) -> String { name(id.uuidString) }
    func name(_ id: String) -> String { digest(scope + "." + id) }

    func currentScope() async throws -> String {
        let user = try await zone.account()
        guard !user.isEmpty else { throw CloudFailure.unavailable }
        return digest(collection + "." + user)
    }

    private var file: URL { directory.appending(path: scope + ".cloud") }

    private func checkpoint() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(progress).write(to: file, options: [.atomic, .completeFileProtection])
    }

    func check() async throws {
        try Task.checkCancellation()
        guard try await currentScope() == scope else { throw CloudFailure.changed }
        try await consent?()
    }

    /// A fresh writer chooses a unique immutable slot, even when two devices
    /// start offline. Never replace a key just because it hasn't arrived.
    private func key(_ id: String) -> String { "key." + scope + "." + id }

    private func material(_ id: String) throws -> SymmetricKey {
        guard let data = try keys.read(key(id)) else { throw CloudFailure.missingKey }
        guard data.count == 32 else { throw CloudFailure.invalid }
        return SymmetricKey(data: data)
    }

    func install(_ bytes: Data, in slot: String) throws {
        if try keys.read(slot) == nil { try keys.insertIfAbsent(bytes, for: slot) }
        guard try keys.read(slot) == bytes else { throw CloudFailure.conflict }
    }

    private func newWriter(rotating: Bool) throws {
        let id = UUID().uuidString
        try install(SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }, in: key(id))
        progress.writer = id
        progress.rotating = rotating
        try checkpoint()
    }

    private func context(_ name: String, _ id: String) -> Data {
        Data("v1.\(scope).\(name).\(id)".utf8)
    }

    private func open(_ entry: CloudEntry) throws -> Value {
        guard let envelope = try? JSONDecoder().decode(Envelope.self, from: entry.bytes),
              UUID(uuidString: envelope.key) != nil else { throw CloudFailure.invalid }
        let secret = try material(envelope.key)
        do {
            let data = try AES.GCM.open(AES.GCM.SealedBox(combined: envelope.sealed), using: secret,
                                        authenticating: context(entry.name, envelope.key))
            return try JSONDecoder().decode(Value.self, from: data)
        } catch { throw CloudFailure.invalid }
    }

    private func seal(_ value: Value, name: String) throws -> CloudEntry {
        if progress.writer == nil { try newWriter(rotating: false) }
        guard let id = progress.writer else { throw CloudFailure.missingKey }
        let box = try AES.GCM.seal(JSONEncoder().encode(value), using: material(id),
                                   authenticating: context(name, id))
        guard let bytes = box.combined else { throw CloudFailure.invalid }
        return CloudEntry(name: name, bytes: try JSONEncoder().encode(Envelope(key: id, sealed: bytes)),
                          version: progress.entries[name]?.version ?? Data())
    }

    /// Keep the old checkpoint until every page authenticates. The cache also
    /// lets a later Keychain delivery complete an unchanged record.
    func pull(scope: String, consent: @escaping @Sendable () async throws -> Void) async throws -> [String: Value] {
        self.scope = scope
        self.consent = consent
        try await check()
        do { progress = try JSONDecoder().decode(Progress.self, from: Data(contentsOf: file)) }
        catch CocoaError.fileReadNoSuchFile { progress = Progress() }
        var cursor = progress.token
        var entries = progress.entries
        var reset = false
        while true {
            let page: CloudPage
            do { page = try await zone.changes(in: scope, since: cursor) }
            catch CloudFailure.expired where cursor != nil && !reset {
                try await check()
                reset = true
                cursor = nil
                entries = [:]
                continue
            }
            try await check()
            for entry in page.records { entries[entry.name] = entry }
            cursor = page.token
            if !page.more { break }
        }
        guard progress.entries.keys.allSatisfy({ entries[$0] != nil }) else {
            // A full reset must not turn missing server data into consent to re-upload.
            throw CloudFailure.invalid
        }
        let values = try entries.mapValues(open)
        progress.entries = entries
        progress.token = cursor
        try checkpoint()
        return values
    }

    /// The source's durable values are the outbox. A failed compare-and-save
    /// leaves the local edit intact for reconciliation on the next pull.
    func push(_ values: [String: Value], against remote: [String: Value], rotate: Bool) async throws {
        try await check()
        if rotate && !progress.rotating { try newWriter(rotating: true) }
        for (name, value) in values {
            if case .deleted = remote[name], case .live = value { throw CloudFailure.conflict }
            if !progress.rotating && remote[name] == value { continue }
            try await check()
            let entry = try seal(value, name: name)
            let saved = try await zone.save(entry, in: scope)
            try await check()
            progress.entries[name] = saved
        }
        progress.rotating = false
        try checkpoint()
    }
}
#endif
