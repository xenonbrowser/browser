import Foundation
import XenonCore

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
        load = { (try? Self.item(account).read()).flatMap { String(data: $0, encoding: .utf8) } }
        save = { token in
            let item = Self.item(account)
            if let token { try? item.replace(with: Data(token.utf8)) } else { try? item.remove() }
        }
    }

    func erase() -> Bool {
        guard let account else { return replace(with: nil) == nil }
        return (try? Self.item(account).remove()) != nil
    }

    private static func item(_ account: String) -> KeychainItem {
        KeychainItem(service: "dev.kil.xenon.kagi", account: account)
    }
}
