import Foundation
import Security

/// Generic passwords stay on this device unless created through the dedicated cloud initializer.
public struct KeychainItem {
    private let service: String
    private let account: String
    private let accessibility: CFString

    /// Only a background reader should opt into access after the first unlock.
    public init(service: String, account: String,
                accessibility: CFString = kSecAttrAccessibleWhenUnlockedThisDeviceOnly) {
        self.service = service
        self.account = account
        self.accessibility = accessibility
    }

    private var synchronizable = false

    init(synchronizing service: String, account: String) {
        self.init(service: service, account: account, accessibility: kSecAttrAccessibleWhenUnlocked)
        synchronizable = true
    }

    #if XENON_FEATURE_REPORT_SYNC || XENON_FEATURE_STATS_SYNC
    init(cloudAccount: String) {
        self.init(synchronizing: "dev.kil.xenon.dev.private-cloud.v1", account: cloudAccount)
    }
    #endif

    private var query: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account,
         kSecAttrSynchronizable: synchronizable]
    }

    /// Nil when nothing is stored. Any other refusal, such as a locked device, throws.
    public func read() throws -> Data? {
        var found: CFTypeRef?
        let request = query.merging([kSecReturnData: true, kSecReturnAttributes: true]) { $1 }
        let status = SecItemCopyMatching(request as CFDictionary, &found)
        if status == errSecItemNotFound { return nil }
        try Self.check(status)
        guard let item = found as? [String: Any], let data = item[kSecValueData as String] as? Data else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(errSecDecode))
        }
        // Change only the class. Another window may already have replaced or erased the value we read.
        if accessibility == kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
           item[kSecAttrAccessible as String] as? String == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String {
            let changes = [kSecAttrAccessible: accessibility]
            try Self.check(SecItemUpdate(query as CFDictionary, changes as CFDictionary))
        }
        return data
    }

    /// Keeps what is already stored.
    public func insertIfAbsent(_ data: Data) throws {
        let added = query.merging([kSecValueData: data, kSecAttrAccessible: accessibility]) { $1 }
        try Self.check(SecItemAdd(added as CFDictionary, nil), allowing: errSecDuplicateItem)
    }

    /// In one step, so an app closed in between has either the old data or the new.
    public func replace(with data: Data) throws {
        let changes = [kSecValueData: data, kSecAttrAccessible: accessibility] as [CFString: Any]
        let status = SecItemUpdate(query as CFDictionary, changes as CFDictionary)
        if status == errSecItemNotFound { return try insertIfAbsent(data) }
        try Self.check(status)
    }

    public func remove() throws {
        try Self.check(SecItemDelete(query as CFDictionary), allowing: errSecItemNotFound)
    }

    private static func check(_ status: OSStatus, allowing expected: OSStatus = errSecSuccess) throws {
        guard status == errSecSuccess || status == expected else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }
}
