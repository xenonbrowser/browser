import Foundation
import Security

/// One generic password in this device's keychain, never synced to another.
public struct KeychainItem {
    private let service: String
    private let account: String
    private let accessibility: CFString

    /// `accessibility` applies to what is saved from now on. An item already stored keeps its own.
    public init(service: String, account: String,
                accessibility: CFString = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly) {
        self.service = service
        self.account = account
        self.accessibility = accessibility
    }

    private var query: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account,
         kSecAttrSynchronizable: false]
    }

    /// Nil when nothing is stored. Any other refusal, such as a locked device, throws.
    public func read() throws -> Data? {
        var found: CFTypeRef?
        let status = SecItemCopyMatching(query.merging([kSecReturnData: true]) { $1 } as CFDictionary, &found)
        try Self.check(status, allowing: errSecItemNotFound)
        return found as? Data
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
        try Self.check(status, allowing: errSecSuccess)
    }

    public func remove() throws {
        try Self.check(SecItemDelete(query as CFDictionary), allowing: errSecItemNotFound)
    }

    private static func check(_ status: OSStatus, allowing expected: OSStatus) throws {
        guard status == errSecSuccess || status == expected else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }
}
