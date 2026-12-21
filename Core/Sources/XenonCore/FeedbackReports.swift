import FeedbackIntakeClient
import Foundation
import Observation
import Security

/// The reference is display-only. Never keep report text, diagnostics, URLs or images here.
public struct FollowedReport: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let reference: String
    public let date: Date
    public fileprivate(set) var history: [FeedbackMilestone] = []
    fileprivate var revision: UInt32 = 0
    public var alertIdentifier: String { "feedback." + id.uuidString }
}

public enum FeedbackFollowChoice: String, Sendable, Codable {
    case never = "Don’t follow"
    case once = "Follow this report"
    case always = "Always follow"
    case skip = "Skip this report"
}

/// Only the reader needs to be usable after first unlock. Pending sends and
/// revocation capabilities require an unlocked device.
struct DeviceReceipts: FeedbackReceiptStore {
    private func query(_ key: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "xenon.feedback.v1",
         kSecAttrSynchronizable as String: false, kSecAttrAccount as String: key]
    }

    func read(_ key: String) throws -> Data? {
        var attributes = query(key)
        attributes[kSecReturnData as String] = true
        var value: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &value)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = value as? Data else { throw FeedbackRefusal.unavailable }
        return data
    }

    func insertIfAbsent(_ data: Data, for key: String) throws {
        var attributes = query(key)
        attributes[kSecAttrAccessible as String] = key.hasPrefix("reader.")
            ? kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly : kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        attributes[kSecValueData as String] = data
        let status = SecItemAdd(attributes as CFDictionary, nil)
        guard status == errSecSuccess || status == errSecDuplicateItem else { throw FeedbackRefusal.unavailable }
    }

    func remove(_ key: String) throws {
        let status = SecItemDelete(query(key) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw FeedbackRefusal.unavailable }
    }
}

/// Scope each SDK operation to the same origin, app and frozen request as the
/// client. This also lets us erase the reader independently of offline revocation.
private struct ReceiptSlot: FeedbackReceiptStore {
    let storage: any FeedbackReceiptStore
    let account: String

    func read(_ key: String) throws -> Data? { try storage.read(account) }
    func insertIfAbsent(_ data: Data, for key: String) throws { try storage.insertIfAbsent(data, for: account) }
    func remove(_ key: String) throws { try storage.remove(account) }
}

private actor ReportArchive {
    struct State: Codable, Sendable {
        var items: [FollowedReport] = []
        var revoking: Set<UUID> = []
        var always = false
        var preferenceRevision = 0
        var sequence = 0
    }

    let client: FeedbackClient
    let publishers: [String: Data]
    let directory: URL
    let receipts: any FeedbackReceiptStore
    private var file: URL { directory.appending(path: "history.json") }

    init(client: FeedbackClient, publishers: [String: Data], directory: URL, receipts: any FeedbackReceiptStore) {
        self.client = client
        self.publishers = publishers
        self.directory = directory
        self.receipts = receipts
    }

    private func slot(_ purpose: String, _ id: UUID) -> ReceiptSlot {
        let endpoint = client.endpoint
        return ReceiptSlot(storage: receipts, account: "\(purpose).\(endpoint.origin.absoluteString)/\(endpoint.appId)/\(id)")
    }

    func load() throws -> State {
        do { return try JSONDecoder().decode(State.self, from: Data(contentsOf: file)) }
        catch CocoaError.fileReadNoSuchFile { return State() }
    }

    private func save(_ value: State) throws -> State {
        var state = value
        state.sequence += 1
        var folder = directory
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var protection = URLResourceValues()
        protection.isExcludedFromBackup = true
        try folder.setResourceValues(protection)
        try JSONEncoder().encode(state).write(to: file, options: [.atomic, .completeFileProtection])
        return state
    }

    func setAlways(_ enabled: Bool) throws -> State {
        var state = try load()
        state.always = enabled
        state.preferenceRevision += 1
        return try save(state)
    }

    func deliver(_ payload: FeedbackSubmissionPayload, attachments: [Data], attestor: FeedbackAttestor,
                 retry: Bool) async -> FeedbackDeliveryOutcome {
        guard let id = UUID(uuidString: payload.requestId) else { return .conflict }
        let pending = slot("pending", id)
        do {
            if retry, let recorded = try load().items.first(where: { $0.id == id }) {
                // The archive committed before an interrupted draft cleanup.
                return .confirmed(FeedbackConfirmation(reportId: recorded.reference, follow: .accepted))
            }
            let saved = try pending.read("")
            // Never negotiate a different recipient for a restored request.
            if retry && saved == nil { throw FeedbackRefusal.unavailable }
        } catch { return .refused(.unavailable, unconfirmed: retry) }
        let outcome = await client.deliverFollowing(payload, attachments: attachments, attestor: attestor,
                                                     previouslyUnconfirmed: retry, store: pending)
        switch outcome {
        case .confirmed(let sent) where sent.follow == .accepted: break
        case .unconfirmed(let error) where !(error is FeedbackAttestor.UnsupportedError) || retry: break
        case .refused(_, true): break
        default: try? pending.remove("")
        }
        return outcome
    }

    func hasPending(_ id: UUID) throws -> Bool { try slot("pending", id).read("") != nil }

    // The pinned client's v1 store encodes both capabilities together. Keep
    // only the field needed by each API, with no retained payload fingerprint.
    private struct Capability: Codable {
        let privateKey: Data?
        let secret: String?
        var fingerprint = Data()
        var issuedAt: Int64 = 0
    }

    func confirm(_ item: FollowedReport, rememberAt revision: Int?) throws -> State {
        var state = try load()
        if state.items.contains(where: { $0.id == item.id }) { return state }
        let pending = slot("pending", item.id)
        guard let bytes = try pending.read("") else { throw FeedbackRefusal.unavailable }
        let pair = try JSONDecoder().decode(Capability.self, from: bytes)
        guard let key = pair.privateKey, let secret = pair.secret else { throw FeedbackRefusal.invalid }
        let reader = slot("reader", item.id)
        let revoke = slot("revoke", item.id)
        try reader.insertIfAbsent(JSONEncoder().encode(Capability(privateKey: key, secret: nil)), for: "")
        try revoke.insertIfAbsent(JSONEncoder().encode(Capability(privateKey: nil, secret: secret)), for: "")
        _ = try client.updateReader(requestId: item.id.uuidString, after: 0, store: reader)
        state.items.insert(item, at: 0)
        if revision == state.preferenceRevision { state.always = true }
        let saved = try save(state)
        try? pending.remove("")
        return saved
    }

    func forget(_ id: UUID) throws -> State {
        var state = try load()
        guard state.items.contains(where: { $0.id == id }) else { return state }
        state.items.removeAll { $0.id == id }
        state.revoking.insert(id)
        // Commit exclusion before any network operation. A crash here resumes cleanup.
        let saved = try save(state)
        removedDuringRefresh.insert(id)
        try? eraseReader(id)
        return saved
    }

    private func eraseReader(_ id: UUID) throws {
        try slot("pending", id).remove("")
        try slot("reader", id).remove("")
    }

    func revoke(_ id: UUID) async throws {
        try eraseReader(id)
        try await client.revokeFollow(requestId: id.uuidString, store: slot("revoke", id))
        var state = try load()
        state.revoking.remove(id)
        _ = try save(state)
    }

    private var removedDuringRefresh: Set<UUID> = []

    func refresh() async throws -> State {
        removedDuringRefresh.removeAll()
        defer { removedDuringRefresh.removeAll() }
        let initial = try load()
        for id in initial.revoking { try? await revoke(id) }
        guard !initial.items.isEmpty else { return try load() }
        let feed = try await client.feedbackFeed()
        // Yield between recipients so a large feed cannot hold up Forget.
        // Merge only into still-live rows after the final suspension.
        var matched: [UUID: FollowedReport] = [:]
        var unavailable = false
        for var item in initial.items {
            await Task.yield()
            try Task.checkCancellation()
            guard !removedDuringRefresh.contains(item.id) else { continue }
            guard var reader = try? client.updateReader(requestId: item.id.uuidString, after: item.revision,
                                                        store: slot("reader", item.id)) else {
                unavailable = true
                continue
            }
            if let events = reader.match(feed, publishers: publishers) {
                item.history = events
                item.revision = reader.revision
                matched[item.id] = item
            }
        }
        var state = try load()
        if !matched.isEmpty {
            for index in state.items.indices {
                let current = state.items[index]
                if let update = matched[current.id], update.revision > current.revision {
                    state.items[index] = update
                }
            }
            state = try save(state)
        }
        if unavailable { throw FeedbackRefusal.unavailable }
        return state
    }
}

/// All regular windows share one device archive. Private composers have no reference to it.
@MainActor @Observable
public final class FeedbackReports {
    private let archive: ReportArchive
    private let clearAlerts: (String) -> Void
    private var state = ReportArchive.State()
    public var items: [FollowedReport] { state.items }
    public var always: Bool { state.always }
    var preferenceRevision: Int { state.preferenceRevision }
    public private(set) var loaded = false
    public private(set) var unavailable = false
    public private(set) var refreshing = false
    private var sending = Set<UUID>()
    private var revocations: [UUID: Task<Void, Never>] = [:]

    public init(client: FeedbackClient, publishers: [String: Data], directory: URL,
                receipts: (any FeedbackReceiptStore)? = nil, clearAlerts: @escaping (String) -> Void = { _ in }) {
        archive = ReportArchive(client: client, publishers: publishers, directory: directory, receipts: receipts ?? DeviceReceipts())
        self.clearAlerts = clearAlerts
    }

    private func apply(_ snapshot: ReportArchive.State) {
        guard snapshot.sequence >= state.sequence else { return }
        state = snapshot
        loaded = true
        unavailable = false
    }

    public func load() async {
        do { apply(try await archive.load()) } catch { unavailable = true }
    }

    public func setAlways(_ enabled: Bool) async {
        let before = state.always
        state.always = enabled
        do { apply(try await archive.setAlways(enabled)) }
        catch {
            state.always = before
            unavailable = true
        }
    }

    public func refresh() async {
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        await load()
        for operation in revocations.values { await operation.value }
        do { apply(try await archive.refresh()) }
        catch {
            await load()
            unavailable = true
        }
    }

    public func forget(_ item: FollowedReport) async -> Bool {
        do {
            apply(try await archive.forget(item.id))
            clearAlerts(item.alertIdentifier)
            revocations[item.id] = Task {
                try? await archive.revoke(item.id)
                revocations[item.id] = nil
            }
            return true
        } catch {
            unavailable = true
            return false
        }
    }

    func deliver(_ payload: FeedbackSubmissionPayload, attachments: [Data], attestor: FeedbackAttestor,
                 retry: Bool, id: UUID) async -> FeedbackDeliveryOutcome? {
        guard sending.insert(id).inserted else { return nil }
        defer { sending.remove(id) }
        return await archive.deliver(payload, attachments: attachments, attestor: attestor, retry: retry)
    }

    func hasPending(_ id: UUID) async -> Bool? { try? await archive.hasPending(id) }

    func confirm(_ sent: FeedbackConfirmation, id: UUID, date: Date, rememberAt revision: Int?) async -> Bool {
        do {
            apply(try await archive.confirm(FollowedReport(id: id, reference: sent.reference, date: date),
                                            rememberAt: revision))
            return true
        } catch {
            unavailable = true
            return false
        }
    }
}
