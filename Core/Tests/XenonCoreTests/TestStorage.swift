import Foundation
import Security
import XCTest

/// User defaults and a folder that belong to one test and go when it ends. A Swift Testing suite keeps one as a
/// property, since every test gets a suite value of its own. An `XCTestCase` calls the methods below instead.
final class TestStorage: Sendable {
    private let name = "XenonTests.\(UUID().uuidString)"

    var defaults: UserDefaults { UserDefaults(suiteName: name)! }

    /// Not created yet: the code under test makes its own folder, and some tests need it missing.
    var directory: URL { .temporaryDirectory.appending(path: name) }

    /// Whether this host records the class a file asks for. A Mac does. The simulator records none, and a
    /// virtual Mac, as in CI, gives every file the same one.
    static let recordsProtection: Bool = withExtendedLifetime(TestStorage()) { storage in
        let probe = storage.directory
        guard (try? Data().write(to: probe, options: .completeFileProtection)) != nil else { return false }
        return (try? recordedProtection(probe)) == .complete
    }

    static func recordedProtection(_ file: URL) throws -> FileProtectionType? {
        try FileManager.default.attributesOfItem(atPath: file.path)[.protectionKey] as? FileProtectionType
    }

    func remove() {
        UserDefaults.standard.removePersistentDomain(forName: name)
        try? FileManager.default.removeItem(at: directory)
    }

    deinit { remove() }
}

extension XCTestCase {
    func keychainAccessibility(service: String, account: String) throws -> String {
        let query: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service,
                                      kSecAttrAccount: account, kSecReturnAttributes: true]
        var found: CFTypeRef?
        XCTAssertEqual(SecItemCopyMatching(query as CFDictionary, &found), errSecSuccess)
        return try XCTUnwrap((found as? [String: Any])?[kSecAttrAccessible as String] as? String)
    }

    func makeIsolatedDefaults() -> UserDefaults { makeStorage().defaults }

    /// A path for a folder of the test's own, not created yet.
    func makeTemporaryDirectory() -> URL { makeStorage().directory }

    private func makeStorage() -> TestStorage {
        let storage = TestStorage()
        addTeardownBlock { storage.remove() }
        return storage
    }
}
