import CloudKit
import FeedbackIntakeClient
import Foundation

/// The signed Dev configuration supplies exactly one private container.
/// Keep CK objects, tokens and any server errors inside this adapter.
struct PrivateCloudKit: PrivateZone {
    let identifier: String
    private var container: CKContainer { CKContainer(identifier: identifier) }
    private var database: CKDatabase { container.privateCloudDatabase }

    func account() async throws -> String {
        guard try await container.accountStatus() == .available else { throw CloudFailure.unavailable }
        return try await container.userRecordID().recordName
    }

    private func entry(_ record: CKRecord) throws -> CloudEntry {
        guard record.recordType == "SealedValue", let bytes = record["payload"] as? Data else {
            throw CloudFailure.invalid
        }
        let coder = NSKeyedArchiver(requiringSecureCoding: true)
        record.encodeSystemFields(with: coder)
        coder.finishEncoding()
        return CloudEntry(name: record.recordID.recordName, bytes: bytes, version: coder.encodedData)
    }

    func changes(in zone: String, since token: Data?) async throws -> CloudPage {
        let id = CKRecordZone.ID(zoneName: zone)
        let since = try token.map { data in
            guard let value = try NSKeyedUnarchiver.unarchivedObject(ofClass: CKServerChangeToken.self, from: data)
            else { throw CloudFailure.invalid }
            return value
        }
        do {
            if since == nil {
                do { _ = try await database.recordZone(for: id) }
                catch let error as CKError where error.code == .zoneNotFound {
                    _ = try await database.save(CKRecordZone(zoneID: id))
                }
            }
            let page = try await database.recordZoneChanges(inZoneWith: id, since: since)
            // Forget is an authenticated marker. A physical delete has no
            // authenticated disposition, so never silently recreate that row.
            guard page.deletions.isEmpty else { throw CloudFailure.invalid }
            let entries = try page.modificationResultsByID.values.map { try entry($0.get().record) }
            return CloudPage(records: entries,
                             token: try NSKeyedArchiver.archivedData(withRootObject: page.changeToken,
                                                                     requiringSecureCoding: true),
                             more: page.moreComing)
        } catch let error as CKError where error.code == .changeTokenExpired {
            throw CloudFailure.expired
        }
    }

    func save(_ entry: CloudEntry, in zone: String) async throws -> CloudEntry {
        let id = CKRecord.ID(recordName: entry.name, zoneID: CKRecordZone.ID(zoneName: zone))
        let record: CKRecord
        if entry.version.isEmpty {
            record = CKRecord(recordType: "SealedValue", recordID: id)
        } else {
            let coder = try NSKeyedUnarchiver(forReadingFrom: entry.version)
            coder.requiresSecureCoding = true
            defer { coder.finishDecoding() }
            guard let prior = CKRecord(coder: coder), prior.recordID == id, prior.recordChangeTag != nil else {
                throw CloudFailure.invalid
            }
            record = prior
        }
        record["payload"] = entry.bytes
        do {
            let result = try await database.modifyRecords(saving: [record], deleting: [],
                                                          savePolicy: .ifServerRecordUnchanged)
            guard let saved = try result.saveResults[id]?.get() else { throw CloudFailure.unavailable }
            return try self.entry(saved)
        } catch let error as CKError where error.code == .serverRecordChanged {
            throw CloudFailure.conflict
        }
    }
}

struct CloudKeychain: FeedbackReceiptStore {
    func read(_ key: String) throws -> Data? { try KeychainItem(cloudAccount: key).read() }
    func insertIfAbsent(_ data: Data, for key: String) throws {
        try KeychainItem(cloudAccount: key).insertIfAbsent(data)
    }
    func remove(_ key: String) throws { try KeychainItem(cloudAccount: key).remove() }
}

extension BrowsingTotals {
    public static var accountChanged: Notification.Name { .CKAccountChanged }
    public static var cloudAvailable: Bool { PrivateCloudKit.configured != nil }
}

extension PrivateCloudKit {
    static var configured: Self? {
        guard let id = Bundle.main.object(forInfoDictionaryKey: "XenonReportCloudContainer") as? String,
              !id.isEmpty else { return nil }
        return Self(identifier: id)
    }
}

extension FeedbackReports {
    /// Only an explicit choice passes enable. A foreground/retry pass cannot
    /// enroll an installation. No startup work or push subscription.
    public func synchronizeReports(enable: Bool = false, rotate: Bool = false) async throws {
        guard let cloud = PrivateCloudKit.configured else { throw CloudFailure.unavailable }
        do {
            try await synchronizeReports(using: cloud, keys: CloudKeychain(),
                                         enable: enable, rotate: rotate)
        } catch let error as CloudFailure { throw error }
        catch { throw CloudFailure.unavailable }
    }

    public func disableReportSync() async throws { try await setReportSync(false) }
}
