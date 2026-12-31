import FeedbackIntakeClient
import Foundation

/// The transport authenticates each record before import. Only this allowlist
/// is encoded. Each capability travels in its own Keychain item, never in a
/// record. A missing capability means "not here yet", never "erase".
struct ReportTransfer: Equatable, Sendable {
    struct Snapshot: Codable, Equatable, Sendable {
        let reference: String
        let date: Date
        let title: String?
        let message: String?
        let history: [FeedbackMilestone]
        let observedDates: [Date?]?
        let revision: UInt32
    }

    enum Deletion: String, Codable, Sendable {
        case pending, revoked
    }

    struct Record: Codable, Equatable, Sendable {
        enum Content: Codable, Equatable, Sendable {
            case followed(Snapshot)
            case forgotten(Deletion)
        }

        var version = 1
        let id: UUID
        let content: Content
    }

    var record: Record
    var reader: Data?
    var revocation: String?
}

/// Local metadata, committed with history. Only reports that participated
/// in sync need local-only Forget after opt-out. Tombstones outlive every
/// revision and both capabilities, including after a successful revocation.
struct ReportSync: Codable, Sendable {
    var enabled = false
    // Detaching keeps the local copy bound to its original account.
    var scope: String?
    var consent: UUID?
    var shared: Set<UUID> = []
    var reportSyncTombstones: [UUID: ReportTransfer.Deletion]?

    mutating func forget(_ id: UUID, deletion: ReportTransfer.Deletion = .pending) {
        shared.insert(id)
        if reportSyncTombstones == nil { reportSyncTombstones = [:] }
        if reportSyncTombstones?[id] != .revoked { reportSyncTombstones?[id] = deletion }
    }
}

extension ReportArchive {
    /// Recheck protection even when the foreground process has cached text.
    /// Ordinary locked feed refreshes still use the metadata file alone.
    private func transferable() throws -> State {
        let state = try load()
        guard state.origin == nil || state.origin == client.endpoint.origin,
              state.textLocked != true else { throw FeedbackRefusal.unavailable }
        if state.items.contains(where: { $0.message != nil || $0.title != nil }) {
            guard FileManager.default.isReadableFile(atPath: textFile.path) else { throw FeedbackRefusal.unavailable }
        }
        return state
    }

    func requireConsent(_ consent: UUID) throws {
        let sync = try transferable().reportSync
        guard sync?.enabled == true, sync?.consent == consent else { throw CloudFailure.changed }
    }

    func setReportSync(_ enabled: Bool, scope: String? = nil) throws -> State {
        var state = try enabled ? transferable() : load()
        var sync = state.reportSync ?? ReportSync()
        if let scope {
            guard sync.scope == nil || sync.scope == scope else { throw CloudFailure.changed }
            sync.scope = scope
        } else if sync.enabled == enabled { return state }
        sync.consent = enabled && scope != nil ? UUID() : nil
        sync.enabled = enabled
        if enabled { sync.shared.formUnion(state.items.map(\.id)) }
        state.reportSync = sync
        return try save(state)
    }

    func transfers() throws -> [ReportTransfer] {
        guard try load().reportSync?.enabled == true else { return [] }
        let state = try transferable()
        var result = try (state.reportSync?.reportSyncTombstones ?? [:]).map { id, deletion in
            // Another device can finish an offline revocation even if it
            // never received the live report. Never resend the reader.
            let secret = deletion == .pending ? try capability("revoke", id)?.secret : nil
            return ReportTransfer(record: .init(id: id, content: .forgotten(deletion)), revocation: secret)
        }
        for item in state.items {
            let reader = try capability("reader", item.id)?.privateKey
            let revocation = try capability("revoke", item.id)?.secret
            result.append(ReportTransfer(record: item.transferRecord, reader: reader, revocation: revocation))
        }
        return result
    }

    func capability(_ purpose: String, _ id: UUID, origin: URL? = nil) throws -> Capability? {
        try slot(purpose, id, origin: origin).read("").map { try JSONDecoder().decode(Capability.self, from: $0) }
    }

    private func install(_ value: Capability, purpose: String, id: UUID) throws {
        try slot(purpose, id).insertIfAbsent(JSONEncoder().encode(value), for: "")
        let stored = try capability(purpose, id)
        guard stored?.privateKey == value.privateKey, stored?.secret == value.secret else {
            throw FeedbackRefusal.conflict
        }
    }

    /// Replay a record as its capabilities arrive. Publish the row before
    /// installing either secret, so a failed history write leaves no orphan
    /// credentials. A retry completes either half without resetting a choice.
    func receive(_ transfer: ReportTransfer) throws {
        var state = try transferable()
        guard var sync = state.reportSync, sync.enabled else { throw FeedbackRefusal.unavailable }
        let record = transfer.record
        guard record.version == 1 else { throw FeedbackRefusal.invalid }
        let id = record.id
        if case .forgotten(let deletion) = record.content {
            sync.forget(id, deletion: deletion)
        }
        if let deletion = sync.reportSyncTombstones?[id] {
            if state.reportSync?.reportSyncTombstones?[id] != deletion {
                state.reportSync = sync
                state.origin = client.endpoint.origin
                state.remove(id)
                _ = try save(state)
                removedDuringRefresh.insert(id)
            }
            try eraseReader(id, origin: state.origin)
            if deletion == .revoked {
                try slot("revoke", id).remove("")
            } else if let secret = transfer.revocation {
                try install(Capability(privateKey: nil, secret: secret), purpose: "revoke", id: id)
            }
            return
        }

        // Shared IDs outlive removal of a detached copy. With no local row
        // and no global tombstone, this installation alone chose Forget.
        let index = state.items.firstIndex { $0.id == id }
        if index == nil, sync.shared.contains(id) { return }
        guard case .followed(let snapshot) = record.content, !state.revoking.contains(id) else {
            throw FeedbackRefusal.conflict
        }
        var item = index.map { state.items[$0] } ?? FollowedReport.restoring(id, from: snapshot)
        try item.merge(snapshot)
        if let index {
            if item != state.items[index] {
                state.items[index] = item
                _ = try save(state)
            }
        } else {
            state.origin = client.endpoint.origin
            state.reportSync?.shared.insert(id)
            state.items.insert(item, at: state.items.firstIndex { $0.date < item.date } ?? state.items.endIndex)
            _ = try save(state)
        }
        if let key = transfer.reader {
            let restored = try capability("reader", id) == nil
            try install(Capability(privateKey: key, secret: nil), purpose: "reader", id: id)
            // A later capability or upload can fail after the reader is
            // usable. Only a feed pass that picked it up clears this work.
            if restored { publisherCheckPending = true }
        }
        if let secret = transfer.revocation {
            try install(Capability(privateKey: nil, secret: secret), purpose: "revoke", id: id)
        }
    }
}
