#if XENON_FEATURE_REPORT_SYNC || XENON_FEATURE_STATS_SYNC
import Foundation
import XCTest
@testable import XenonCore

actor TestZone: PrivateZone {
    var user = "first"
    var records = [String: CloudEntry]()
    var writes = 0
    var reads = 0
    var failure: CloudFailure?
    var failSave = false
    var owner: String?

    func account() throws -> String {
        guard !user.isEmpty else { throw CloudFailure.unavailable }
        return user
    }

    func changes(in zone: String, since token: Data?) throws -> CloudPage {
        reads += 1
        if let failure {
            self.failure = nil
            throw failure
        }
        if let owner, owner != zone { throw CloudFailure.changed }
        owner = zone
        let current = Data(String(writes).utf8)
        return CloudPage(records: token == current ? [] : Array(records.values), token: current, more: false)
    }

    func save(_ entry: CloudEntry, in zone: String) throws -> CloudEntry {
        if failSave {
            failSave = false
            throw CloudFailure.unavailable
        }
        guard zone == owner, entry.version == (records[entry.name]?.version ?? Data()) else {
            throw CloudFailure.conflict
        }
        var saved = entry
        writes += 1
        saved.version = Data(String(writes).utf8)
        records[entry.name] = saved
        return saved
    }
}

extension TestZone {
    func interruptUpload() { failSave = true }
    func switchTo(_ id: String) { user = id }
    func failNext(_ error: CloudFailure) { failure = error }
    func replay(_ entry: CloudEntry) throws {
        var replacement = entry
        replacement.version = records[entry.name]?.version ?? Data()
        _ = try save(replacement, in: XCTUnwrap(owner))
    }
}
#endif
