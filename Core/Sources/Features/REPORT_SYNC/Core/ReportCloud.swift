import Foundation

extension EncryptedCloudStore {
    /// Capabilities follow the same opaque identity as the encrypted record,
    /// but never enter CloudKit. Missing items can arrive on a later pass.
    private func transfer(_ value: Value, named name: String) throws -> ReportTransfer {
        let data: Data
        let deleted: Bool
        switch value {
        case .live(let bytes): data = bytes; deleted = false
        case .deleted(let bytes): data = bytes; deleted = true
        }
        let record = try JSONDecoder().decode(ReportTransfer.Record.self, from: data)
        guard self.name(record.id) == name else { throw CloudFailure.invalid }
        var transfer = ReportTransfer(record: record)
        switch record.content {
        case .followed:
            guard !deleted else { throw CloudFailure.invalid }
            transfer.reader = try keys.read("read." + name)
        case .forgotten(let deletion):
            guard deleted else { throw CloudFailure.invalid }
            if deletion == .revoked { return transfer }
        }
        if let data = try keys.read("revoke." + name) {
            guard let secret = String(data: data, encoding: .utf8) else { throw CloudFailure.invalid }
            transfer.revocation = secret
        }
        return transfer
    }

    private func publishCapabilities(_ transfer: ReportTransfer, named name: String) throws {
        switch transfer.record.content {
        case .followed:
            if let reader = transfer.reader { try install(reader, in: "read." + name) }
        case .forgotten(let deletion):
            try keys.remove("read." + name)
            if deletion == .revoked { return try keys.remove("revoke." + name) }
        }
        if let secret = transfer.revocation { try install(Data(secret.utf8), in: "revoke." + name) }
    }

    func reconcile(_ reports: FeedbackReports, archive: ReportArchive, scope: String,
                   consent: UUID, rotate: Bool) async throws -> Bool {
        let remote = try await pull(scope: scope) { try await archive.requireConsent(consent) }
        // Keychain delivery is independent of the CloudKit token. Compare both
        // capabilities as well as the record before skipping a local import.
        let before = try await archive.transfers()
        var existing = [UUID: ReportTransfer]()
        for item in before {
            guard existing.updateValue(item, forKey: item.record.id) == nil else { throw CloudFailure.invalid }
        }
        var unchanged = [UUID: ReportTransfer]()
        var received = [UUID: ReportTransfer.Snapshot]()
        // Read the scoped Keychain items together, without suspending after
        // checking consent. Revalidate before every mutation below.
        try await check()
        let incoming = try remote.map { name, value in
            try Task.checkCancellation()
            return try transfer(value, named: name)
        }
        for item in incoming {
            if case .followed(let snapshot) = item.record.content {
                received[item.record.id] = snapshot
                if existing[item.record.id] == item {
                    unchanged[item.record.id] = item
                    continue
                }
            }
            try await check()
            try await reports.receive(item)
        }
        let local = unchanged.count == remote.count ? before : try await archive.transfers()
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var values = [String: Value]()
        var waiting = false
        for transfer in local {
            let record = transfer.record
            let name = name(record.id)
            switch record.content {
            case .followed(let local):
                if transfer.reader == nil || transfer.revocation == nil { waiting = true }
                // Two devices can observe the same publisher event at different
                // times. Keep local dates for expiry without bouncing that row
                // between writers. Still fill gaps in an earlier archive.
                if let prior = received[record.id], prior.revision == local.revision,
                   prior.title == local.title, prior.message == local.message {
                    values[name] = remote[name]
                } else {
                    values[name] = .live(try encoder.encode(record))
                }
            case .forgotten:
                values[name] = .deleted(try encoder.encode(record))
            }
        }
        try await push(values, against: remote, rotate: rotate)
        for transfer in local where unchanged[transfer.record.id] != transfer {
            try await check()
            try publishCapabilities(transfer, named: name(transfer.record.id))
        }
        return waiting
    }
}
