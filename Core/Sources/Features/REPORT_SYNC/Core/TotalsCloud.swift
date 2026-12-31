import CryptoKit
import FeedbackIntakeClient
import Foundation

extension BrowsingTotals {
    /// Only this recorder publishes its months. A backup can restore a monthly file but
    /// never the recorder file, so importing the same backup cannot create another writer.
    static func identity(_ file: URL) -> String {
        file.deletingLastPathComponent().lastPathComponent + "/" + file.deletingPathExtension().lastPathComponent
    }

    struct Transfer {
        var enabled = true
        var revision = UUID()
        var others = [String: Month]()
        var running = false
        var unsaved = [Removal]()
        var retiringWriter: String?

        /// Keep the binding with the backup. Only the encrypted cursor cache is disposable.
        struct Plan: Codable {
            var scope: String?
            var writer: String?
            var generation = UUID()
            var retired = Set<UUID>()
            var pending = [Removal]()
        }

        /// Independent of the month rows, so a delayed save cannot undo an opt-out.
        enum Deletion: Codable {
            case retire(UUID)
            case clear(Removal)
        }

        struct Record: Codable {
            let path: String
            let generation: UUID
            private let days: Month
            // One bit per date in sorted order. Keep the exact membership of partial
            // clears without sending the same UUID up to 31 times.
            private let cleared: [String: UInt32]?
            var key: String { generation.uuidString + "/" + path }

            init(path: String, generation: UUID, days: Month) throws {
                self.path = path
                self.generation = generation
                guard days.count <= 31 else { throw CloudFailure.invalid }
                var payload = days
                var masks = [String: UInt32]()
                for (index, date) in days.keys.sorted().enumerated() {
                    // Troubleshooting attributes failures to hosts only on the recording device.
                    payload[date]?.failuresBySite = nil
                    for id in days[date]?.cleared ?? [] {
                        masks[id.uuidString, default: 0] |= 1 << index
                    }
                    payload[date]?.cleared = nil
                }
                self.days = payload
                cleared = masks.isEmpty ? nil : masks
            }

            func restoredDays() throws -> Month {
                // Older records carry their acknowledgements directly on each day.
                guard let cleared else { return days }
                let dates = days.keys.sorted()
                guard dates.count <= 31 else { throw CloudFailure.invalid }
                var result = days
                for (key, mask) in cleared {
                    guard let id = UUID(uuidString: key), mask >> dates.count == 0 else { throw CloudFailure.invalid }
                    for (index, date) in dates.enumerated() where mask & (1 << index) != 0 {
                        if result[date]?.cleared == nil { result[date]?.cleared = [] }
                        result[date]?.cleared?.append(id)
                    }
                }
                return result
            }
        }

        /// No site name survives in an erasure. Salt each comparison separately so
        /// unrelated clear operations never share a site identifier.
        struct Removal: Codable {
            let id: UUID
            let range: Range<Date>?
            let before: Date
            enum Rule: Codable { case all, host(Data), domains(Set<Data>), adult }
            let rule: Rule

            static func digest(_ host: String, _ id: UUID) -> Data {
                Data(SHA256.hash(data: Data((id.uuidString + "." + host).utf8)))
            }

            init?(_ sites: Sites, range: Range<Date>?) {
                let id = UUID()
                self.id = id
                self.range = range
                before = Date()
                switch sites {
                case .replay: return nil
                case .all: rule = .all
                case .host(let name): rule = .host(Self.digest(name, id))
                case .domains(let names): rule = .domains(Set(names.map { Self.digest($0, id) }))
                case .adult: rule = .adult
                }
            }

            var needsAdultList: Bool {
                if case .adult = rule { return true }
                return false
            }

            func canAcknowledge(using adult: AdultSiteList?) -> Bool {
                !needsAdultList || adult != nil
            }

            func matches(_ host: String, adult: AdultSiteList?) -> Bool {
                switch rule {
                case .all: true
                case .host(let value): Self.digest(host, id) == value
                case .domains(let values):
                    DomainName.suffixes(of: host).contains { values.contains(Self.digest(String($0), id)) }
                case .adult: adult?.contains(host) ?? AdultSiteList.hasAdultTLD(host)
                }
            }

            func apply(to days: inout Month, adult: AdultSiteList?) -> Bool {
                var changed = false
                for (key, day) in days where day.first <= before && day.cleared?.contains(id) != true {
                    if let range, range.lowerBound > day.last || day.first >= range.upperBound { continue }
                    if days[key]?.eraseSites(where: { matches($0, adult: adult) }) == true {
                        changed = true
                    }
                    if canAcknowledge(using: adult) {
                        days[key]?.cleared = (day.cleared ?? []) + [id]
                        changed = true
                    }
                }
                return changed
            }
        }
    }

    private var planFile: URL {
        directory.deletingLastPathComponent().appending(path: directory.lastPathComponent + ".transfer", directoryHint: .notDirectory)
    }
    private var writerID: String? {
        try? String(contentsOf: directory.appending(path: "recorder"), encoding: .utf8)
    }
    private var cache: URL { directory.appendingPathExtension("cloud") }

    /// Flush local privacy edits before a pass can even contact iCloud. Refreshing the
    /// switch after a failed write must never replace or discard those edits.
    private func plan() throws -> Transfer.Plan {
        var saved: Transfer.Plan
        do { saved = try JSONDecoder().decode(Transfer.Plan.self, from: Data(contentsOf: planFile)) }
        catch CocoaError.fileReadNoSuchFile { saved = Transfer.Plan() }
        guard !transfer.unsaved.isEmpty || transfer.retiringWriter != nil else { return saved }
        saved.pending += transfer.unsaved
        if let writer = transfer.retiringWriter, writer == saved.writer {
            saved.retired.insert(saved.generation)
            saved.generation = UUID()
        }
        try persist(saved)
        transfer.unsaved.removeAll()
        transfer.retiringWriter = nil
        return saved
    }

    private func persist(_ plan: Transfer.Plan) throws {
        try FileManager.default.createDirectory(at: planFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(plan).write(to: planFile, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    func rememberRemoval(_ sites: Sites, range: Range<Date>?, adult: AdultSiteList?) -> Transfer.Removal? {
        guard let removal = Transfer.Removal(sites, range: range) else { return nil }
        transfer.revision = UUID()
        for key in transfer.others.keys {
            _ = removal.apply(to: &transfer.others[key, default: [:]], adult: adult)
        }
        transfer.unsaved.append(removal)
        _ = try? plan()
        return removal
    }

    public func accountDidChange() {
        queue.async { [self] in
            transfer.revision = UUID()
            transfer.others = [:]
        }
    }

    public func setCloudEnabled(_ enabled: Bool, remove: Bool = false) {
        queue.async { [self] in
            if enabled { transfer.enabled = true }
            else { stopTransfer(remove: remove) }
        }
    }

    func stopTransfer(remove: Bool) {
        transfer.enabled = false
        transfer.revision = UUID()
        transfer.others = [:]
        try? FileManager.default.removeItem(at: cache)
        guard remove, let writerID else { return }
        transfer.retiringWriter = writerID
        _ = try? plan()
    }

    private func onQueue<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { done in
            queue.async { done.resume(with: Result { try work() }) }
        }
    }

    public func synchronize(profile: UUID?) async throws {
        guard let cloud = PrivateCloudKit.configured else { throw CloudFailure.unavailable }
        try await synchronize(using: cloud, keys: CloudKeychain(), profile: profile)
    }

    func synchronize(using zone: any PrivateZone, keys: any FeedbackReceiptStore, profile: UUID? = nil,
                     adultSites: AdultSiteList? = AdultSiteList.bundled.current) async throws {
        let store = EncryptedCloudStore(zone: zone, keys: keys, collection: "totals." + (profile?.uuidString ?? "original"),
                                        directory: cache)
        guard let revision = try await onQueue({ [self] () throws -> UUID? in
            let saved = try plan()
            guard transfer.enabled || !saved.retired.isEmpty else { return nil }
            guard !transfer.running else { throw CloudFailure.conflict }
            transfer.running = true
            return transfer.revision
        }) else { return }
        defer { queue.async { [self] in transfer.running = false } }
        do {
            let scope = try await store.currentScope()
            try await onQueue { [self] in
                guard revision == transfer.revision else { throw CloudFailure.changed }
                var saved = try plan()
                if let prior = saved.scope, prior != scope { throw CloudFailure.changed }
                saved.scope = scope
                try persist(saved)
                try FileManager.default.createFeedbackDirectory(at: cache)
            }
            let remote = try await store.pull(scope: scope) { [self] in
                try await onQueue { [self] in
                    guard revision == transfer.revision else { throw CloudFailure.changed }
                }
            }
            var received = [String: Transfer.Record]()
            var removals = [Transfer.Removal]()
            var retired = Set<UUID>()
            for (name, value) in remote {
                switch value {
                case .live(let data):
                    let record = try JSONDecoder().decode(Transfer.Record.self, from: data)
                    guard await store.name(record.key) == name else { throw CloudFailure.invalid }
                    received[name] = record
                case .deleted(let data):
                    if data.isEmpty { continue }
                    switch try JSONDecoder().decode(Transfer.Deletion.self, from: data) {
                    case .clear(let removal):
                        guard await store.name(removal.id) == name else { throw CloudFailure.invalid }
                        removals.append(removal)
                    case .retire(let generation):
                        guard await store.name(generation) == name else { throw CloudFailure.invalid }
                        retired.insert(generation)
                    }
                }
            }
            let visible = received.filter { !retired.contains($0.value.generation) }
            let pendingAdult = try await onQueue { [self] in try plan().pending.contains(where: \.needsAdultList) }
            let list = AdultSiteList.Source()
            if adultSites == nil && (pendingAdult || removals.contains(where: \.needsAdultList)) {
                await list.loadBundled().value
                guard list.current != nil else { throw CloudFailure.unavailable }
            }
            let adult = adultSites ?? list.current
            try await store.check()
            let (outgoing, saved) = try await onQueue { [self, removals] in
                guard revision == transfer.revision else { throw CloudFailure.changed }
                return try reconcile(visible, removals: removals, adult: adult)
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            var changes = [String: EncryptedCloudStore.Value]()
            for (name, record) in received where saved.retired.contains(record.generation) {
                changes[name] = .deleted(Data())
            }
            for generation in saved.retired {
                changes[await store.name(generation)] = .deleted(try encoder.encode(Transfer.Deletion.retire(generation)))
            }
            for marker in saved.pending {
                changes[await store.name(marker.id)] = .deleted(try encoder.encode(Transfer.Deletion.clear(marker)))
            }
            for record in outgoing {
                changes[await store.name(record.key)] = .live(try encoder.encode(record))
            }
            try await store.push(changes, against: remote, rotate: false)
            try await onQueue { [self] in
                guard revision == transfer.revision else { throw CloudFailure.changed }
                var completed = try plan()
                completed.retired.subtract(saved.retired)
                let delivered = Set(saved.pending.map(\.id))
                completed.pending.removeAll { delivered.contains($0.id) }
                try persist(completed)
                if !transfer.enabled { try? FileManager.default.removeItem(at: cache) }
            }
        } catch {
            queue.async { [self] in transfer.others = [:] }
            throw error
        }
    }

    private func reconcile(_ records: [String: Transfer.Record], removals: [Transfer.Removal], adult: AdultSiteList?) throws
        -> ([Transfer.Record], Transfer.Plan) {
        var saved = try plan()
        guard transfer.enabled else {
            saved.pending = []
            return ([], saved)
        }
        let rules = removals + saved.pending
        func scrub(_ days: inout Month) -> Bool {
            var changed = false
            for rule in rules where rule.apply(to: &days, adult: adult) { changed = true }
            return changed
        }
        save()
        if !rules.isEmpty { editMonths(scrub) }
        let writer = writerID
        if let writer, writer != saved.writer {
            saved.writer = writer
            saved.generation = UUID()
            try persist(saved)
        }
        var others = [String: Month]()
        for record in records.values where !saved.retired.contains(record.generation) {
            if let writer, record.path.hasPrefix(writer + "/") { continue }
            var days = try record.restoredDays()
            _ = scrub(&days)
            others[record.path] = days
        }
        transfer.others = others
        var outgoing = [Transfer.Record]()
        if let writer {
            for file in months() where file.deletingLastPathComponent().lastPathComponent == writer {
                var days = try read(file)
                _ = scrub(&days)
                outgoing.append(try .init(path: Self.identity(file), generation: saved.generation, days: days))
            }
        }
        return (outgoing, saved)
    }
}
