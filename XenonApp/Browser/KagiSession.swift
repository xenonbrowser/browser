import Foundation
import Security

/// The login token from the user's Kagi Session Link. It opens their Kagi account, so it lives in the
/// keychain, on this device only, and never in preferences or a backup.
actor KagiSession {
    private let load: @Sendable () -> String?
    private let account: String?
    private let save: @Sendable (String?) -> Void

    init(read: @escaping @Sendable () -> String?, write: @escaping @Sendable (String?) -> Void) {
        account = nil
        load = read
        save = write
    }

    func read() -> String? { load() }

    func replace(with token: String?) -> String? {
        save(token)
        return load()
    }

    static let device = KagiSession(account: "session-link")

    static func device(for id: UUID) -> KagiSession {
        KagiSession(account: "session-link." + id.uuidString)
    }

    private init(account: String) {
        self.account = account
        load = { Item(account: account).token }
        save = { Item(account: account).token = $0 }
    }

    func erase() -> Bool {
        guard let account else { return replace(with: nil) == nil }
        let status = SecItemDelete(Item(account: account).item as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    private struct Item {
        let account: String
        var item: [CFString: Any] { [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: "dev.kil.xenon.kagi",
            kSecAttrAccount: account
        ] }

        var token: String? {
            get {
                var found: CFTypeRef?
                let query = item.merging([kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne]) { $1 }
                guard SecItemCopyMatching(query as CFDictionary, &found) == errSecSuccess,
                      let data = found as? Data else { return nil }
                return String(data: data, encoding: .utf8)
            }
            nonmutating set {
                SecItemDelete(item as CFDictionary)
                guard let newValue else { return }
                let added = item.merging([
                    kSecValueData: Data(newValue.utf8),
                    kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
                ]) { $1 }
                SecItemAdd(added as CFDictionary, nil)
            }
        }
    }
}
