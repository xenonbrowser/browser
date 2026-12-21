import FeedbackIntakeClient
import Foundation
import Observation
import Security

/// Protected local history, never the wire payload. Older rows have only a reference.
public struct FollowedReport: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let reference: String
    public let date: Date
    static let generalTitle = "General Report"
    static let siteTitle = "Site Report"
    public fileprivate(set) var title: String?

    /// Previous previews stored category labels without a site. Never infer
    /// a missing domain or a report type from the private description.
    public var displayTitle: String {
        guard let title, !title.isEmpty else { return "Saved Report" }
        if ["Bug Report", "Feature Request", "General Feedback"].contains(where: {
            title == $0 || title.hasSuffix(" · " + $0)
        }) { return Self.generalTitle }
        if title == "Page Problem" || XenonPageProblem.allCases.contains(where: { $0.label == title }) {
            return Self.siteTitle
        }
        return title
    }

    public fileprivate(set) var message: String?
    public fileprivate(set) var observedDates: [Date?]?
    fileprivate var droppedAttachments: Int?
    public fileprivate(set) var history: [FeedbackMilestone] = []
    fileprivate var revision: UInt32 = 0
    // Existing histories predate the per-report choice.
    fileprivate var muted: Bool?
    public var isMuted: Bool { muted == true }
    public var alertIdentifier: String { "feedback." + id.uuidString }

    /// The feed supplies an ordered window without timestamps. Preserve the
    /// device's observations across replays, corrections and a sliding window.
    mutating func observe(_ events: [FeedbackMilestone], at now: Date) {
        let dates = observedDates ?? Array(repeating: nil, count: history.count)
        var next: [Date?] = Array(repeating: now, count: events.count)
        let common = min(history.count, events.count)
        if dates.count == history.count {
            let overlap = (0...common).reversed().first { history.suffix($0).elementsEqual(events.prefix($0)) } ?? 0
            if overlap > 0 {
                next.replaceSubrange(0..<overlap, with: dates.suffix(overlap))
            } else {
                for i in 0..<common {
                    guard events[i] == history[i] else { break }
                    next[i] = dates[i]
                }
            }
        }
        history = events
        observedDates = next
    }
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
    // Only one regular draft can be outstanding. Its terminal result must
    // survive Forget until that composer has removed its frozen submission.
    struct Acknowledgement: Codable, Sendable {
        let id: UUID
        let reference: String
        let droppedAttachments: Int
    }

    struct State: Codable, Sendable {
        var acknowledgement: Acknowledgement?
        var origin: URL?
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

    private func slot(_ purpose: String, _ id: UUID, origin: URL? = nil) -> ReceiptSlot {
        let endpoint = client.endpoint
        return ReceiptSlot(storage: receipts, account: "\(purpose).\((origin ?? endpoint.origin).absoluteString)/\(endpoint.appId)/\(id)")
    }

    func load() throws -> State {
        do { return try JSONDecoder().decode(State.self, from: Data(contentsOf: file)) }
        catch CocoaError.fileReadNoSuchFile { return State() }
    }

    private func save(_ value: State) throws -> State {
        var state = value
        if state.items.isEmpty && state.revoking.isEmpty {
            if state.origin != nil, state.origin != client.endpoint.origin { state.always = false }
            state.origin = nil
        }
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
                 retry: Bool, authorize: @escaping @MainActor @Sendable () -> Bool) async -> FeedbackDeliveryOutcome {
        guard let id = UUID(uuidString: payload.requestId) else { return .conflict }
        let pending = slot("pending", id)
        do {
            let state = try load()
            if let result = state.acknowledgement, result.id == id {
                return .confirmed(FeedbackConfirmation(reportId: result.reference,
                                                       droppedAttachments: result.droppedAttachments, follow: .accepted))
            }
            guard state.origin == nil || state.origin == client.endpoint.origin else { throw FeedbackRefusal.unavailable }
            if retry, let recorded = state.items.first(where: { $0.id == id }) {
                return .confirmed(FeedbackConfirmation(reportId: recorded.reference,
                                                       droppedAttachments: recorded.droppedAttachments ?? 0, follow: .accepted))
            }
            let saved = try pending.read("")
            // Never negotiate a different recipient for a restored request.
            if retry && saved == nil { throw FeedbackRefusal.unavailable }
        } catch { return .refused(.unavailable, unconfirmed: retry) }
        // The SDK stores the negotiated recipient between OPTIONS and POST.
        // Cross the durable retry boundary only when it is about to submit.
        let delivery = FeedbackClient(endpoint: client.endpoint) { [client] request in
            if request.httpMethod == "POST", request.url?.path == client.endpoint.feedbackPath {
                guard await authorize() else { throw CancellationError() }
            }
            return try await client.transport(request)
        }
        let outcome = await delivery.deliverFollowing(payload, attachments: attachments, attestor: attestor,
                                                       previouslyUnconfirmed: retry, store: pending)
        switch outcome {
        case .confirmed: break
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
        if state.acknowledgement?.id == item.id || state.items.contains(where: { $0.id == item.id }) { return state }
        guard state.origin == nil || state.origin == client.endpoint.origin else { throw FeedbackRefusal.unavailable }
        state.origin = client.endpoint.origin
        state.acknowledgement = Acknowledgement(id: item.id, reference: item.reference,
                                                droppedAttachments: item.droppedAttachments ?? 0)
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

    func finish(_ id: UUID, origin: URL?) throws {
        try slot("pending", id, origin: origin).remove("")
        var state = try load()
        if state.acknowledgement?.id == id {
            state.acknowledgement = nil
            _ = try save(state)
        }
    }

    func setMuted(_ muted: Bool, id: UUID) throws -> State {
        var state = try load()
        guard let index = state.items.firstIndex(where: { $0.id == id }) else { return state }
        state.items[index].muted = muted ? true : nil
        return try save(state)
    }

    func forget(_ id: UUID) throws -> State {
        var state = try load()
        guard state.items.contains(where: { $0.id == id }) else { return state }
        state.items.removeAll { $0.id == id }
        state.revoking.insert(id)
        // Commit exclusion before any network operation. A crash here resumes cleanup.
        let saved = try save(state)
        removedDuringRefresh.insert(id)
        try? eraseReader(id, origin: state.origin)
        return saved
    }

    private func eraseReader(_ id: UUID, origin: URL?) throws {
        try slot("pending", id, origin: origin).remove("")
        try slot("reader", id, origin: origin).remove("")
    }

    func revoke(_ id: UUID) async throws {
        let saved = try load()
        guard saved.revoking.contains(id) else { return }
        let origin = saved.origin ?? client.endpoint.origin
        guard let endpoint = FeedbackEndpoint.parse(origin: origin.absoluteString, appId: client.endpoint.appId) else {
            throw FeedbackRefusal.invalid
        }
        try eraseReader(id, origin: origin)
        let source = FeedbackClient(endpoint: endpoint, transport: client.transport)
        try await source.revokeFollow(requestId: id.uuidString, store: slot("revoke", id, origin: origin))
        var state = try load()
        state.revoking.remove(id)
        _ = try save(state)
    }

    private var removedDuringRefresh: Set<UUID> = []

    func refresh(readFeed: Bool) async throws -> State {
        removedDuringRefresh.removeAll()
        defer { removedDuringRefresh.removeAll() }
        let initial = try load()
        for id in initial.revoking { try? await revoke(id) }
        guard !initial.items.isEmpty else { return try load() }
        guard readFeed, initial.origin == nil || initial.origin == client.endpoint.origin else {
            throw FeedbackRefusal.unavailable
        }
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
                item.observe(events, at: .now)
                item.revision = reader.revision
                matched[item.id] = item
            }
        }
        var state = try load()
        if !matched.isEmpty {
            for index in state.items.indices {
                let current = state.items[index]
                if let update = matched[current.id], update.revision > current.revision {
                    // Keep the local notification choice made while the feed was in flight.
                    state.items[index].history = update.history
                    state.items[index].observedDates = update.observedDates
                    state.items[index].revision = update.revision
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
    private let enrollmentEnabled: Bool
    public var canEnroll: Bool { enrollmentEnabled && (state.origin == nil || state.origin == archive.client.endpoint.origin) }
    public var visible: Bool { canEnroll || !items.isEmpty }
    public var always: Bool { canEnroll && state.always }
    var preferenceRevision: Int { state.preferenceRevision }
    public private(set) var loaded = false
    private var archiveUnavailable = false
    private var feedUnavailable = false
    public var unavailable: Bool { archiveUnavailable || feedUnavailable }
    public private(set) var preferenceSaveFailed = false
    public private(set) var refreshing = false
    private var sending = Set<UUID>()
    private var revocations: [UUID: Task<Void, Never>] = [:]

    public init(client: FeedbackClient, publishers: [String: Data], directory: URL,
                enrollmentEnabled: Bool = true, receipts: (any FeedbackReceiptStore)? = nil, clearAlerts: @escaping (String) -> Void = { _ in }) {
        archive = ReportArchive(client: client, publishers: publishers, directory: directory, receipts: receipts ?? DeviceReceipts())
        self.enrollmentEnabled = enrollmentEnabled
        self.clearAlerts = clearAlerts
    }

    private func apply(_ snapshot: ReportArchive.State) {
        guard snapshot.sequence >= state.sequence else { return }
        state = snapshot
        loaded = true
        archiveUnavailable = false
    }

    public func load() async {
        do { apply(try await archive.load()) } catch { archiveUnavailable = true }
    }

    public func setAlways(_ enabled: Bool) async {
        guard canEnroll else { return }
        preferenceSaveFailed = false
        let before = state.always
        state.always = enabled
        do { apply(try await archive.setAlways(enabled)) }
        catch {
            state.always = before
            preferenceSaveFailed = true
        }
    }

    public func refresh() async {
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        await load()
        for operation in revocations.values { await operation.value }
        do {
            apply(try await archive.refresh(readFeed: canEnroll))
            feedUnavailable = false
        } catch {
            await load()
            feedUnavailable = true
        }
    }

    public func setMuted(_ muted: Bool, for item: FollowedReport) async -> Bool {
        do {
            apply(try await archive.setMuted(muted, id: item.id))
            guard items.contains(where: { $0.id == item.id && $0.isMuted == muted }) else { return false }
            if muted { clearAlerts(item.alertIdentifier) }
            return true
        } catch {
            archiveUnavailable = true
            return false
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
            archiveUnavailable = true
            return false
        }
    }

    func deliver(_ payload: FeedbackSubmissionPayload, attachments: [Data], attestor: FeedbackAttestor,
                 retry: Bool, id: UUID, authorize: @escaping @MainActor @Sendable () -> Bool) async -> FeedbackDeliveryOutcome? {
        guard sending.insert(id).inserted else { return nil }
        return await archive.deliver(payload, attachments: attachments, attestor: attestor, retry: retry, authorize: authorize)
    }

    func endSending(_ id: UUID) { sending.remove(id) }
    func isSending(_ id: UUID) -> Bool { sending.contains(id) }

    func finish(_ id: UUID, origin: URL?) async { try? await archive.finish(id, origin: origin) }

    func hasPending(_ id: UUID) async -> Bool? { try? await archive.hasPending(id) }

    func confirm(_ sent: FeedbackConfirmation, id: UUID, date: Date, title: String? = nil,
                 message: String? = nil, rememberAt revision: Int?) async -> Bool {
        do {
            apply(try await archive.confirm(FollowedReport(id: id, reference: sent.reference, date: date,
                                                           title: title, message: message, droppedAttachments: sent.droppedAttachments),
                                            rememberAt: revision))
            return true
        } catch {
            archiveUnavailable = true
            return false
        }
    }
}
