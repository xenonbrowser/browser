import CryptoKit
import FeedbackIntakeClient
import Foundation

/// Independent of the intake client and its receipt accounts. The relay expires
/// idle registrations after 30 days. Ask Apple for a fresh token on activation.
public actor FeedbackRelay {
    private let origin: URL
    private let scope: [String: String]
    private let account: String
    private let receipts: any FeedbackReceiptStore
    private let transport: FeedbackClient.Transport
    private var syncing = false
    private var pending: Data?

    public init?(origin: URL, app: String, environment: String, entitlement: String?,
                 receipts: (any FeedbackReceiptStore)? = nil,
                 transport: @escaping FeedbackClient.Transport = FeedbackClient.defaultTransport) {
        guard origin.scheme == "https", origin.host != nil, origin.port == nil,
              origin.path.isEmpty || origin.path == "/", origin.query == nil, origin.fragment == nil,
              origin.user == nil, origin.password == nil, !app.isEmpty,
              (environment == "sandbox" && entitlement == "development") ||
              (environment == "production" && entitlement == "production"),
              let host = origin.host?.lowercased(), let root = URL(string: "https://" + host) else { return nil }
        // The relay accepts one capability per token. Every spelling of the same
        // root must reuse it, so the account omits the optional trailing slash.
        self.origin = root
        self.scope = ["app": app, "environment": environment]
        self.account = "wake.\(root.absoluteString).\(app).\(environment)"
        self.receipts = receipts ?? DeviceReceipts()
        self.transport = transport
    }

    @MainActor
    public func reconcile(in defaults: UserDefaults, authorized: Bool, token: Data?,
                          register: () -> Void, unregister: () -> Void) async {
        guard authorized, ReportNotice.wantsPush(in: defaults) else {
            unregister()
            await sync(token: nil)
            return
        }
        if let token { await sync(token: token) }
        else { register() }
    }

    // Drain the newest intent after each request. An opt-out that races an
    // accepted registration must unsubscribe after the server commits it.
    func sync(token: Data?) async {
        if let token, !(16...256).contains(token.count) { return }
        pending = token ?? Data()
        guard !syncing else { return }
        syncing = true
        defer { syncing = false }
        while let next = pending {
            pending = nil
            // An ambiguous result keeps the capability for reconciliation on the next activation.
            try? await update(next)
        }
    }

    private func update(_ token: Data) async throws {
        var fields = scope
        let existing = try receipts.read(account)
        if existing == nil {
            guard !token.isEmpty else { return }
            let secret = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
            try receipts.insertIfAbsent(secret, for: account)
        }
        guard let secret = try receipts.read(account), secret.count == 32 else { return }
        if !token.isEmpty { fields["token"] = Self.hex(token) }
        let body = try JSONEncoder().encode(fields)
        func send(_ action: String) async throws -> Int {
            let url = origin.appending(path: "v1/\(action)")
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
            request.httpMethod = "POST"
            request.httpShouldHandleCookies = false
            request.setValue("Bearer " + Self.hex(secret), forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
            let (data, response) = try await transport(request)
            guard response.url == url, response.statusCode != 204 || data.isEmpty else { throw URLError(.badServerResponse) }
            return response.statusCode
        }
        if token.isEmpty {
            let status = try await send("unsubscribe")
            if status == 204 || status == 403 { try receipts.remove(account) }
        } else if existing == nil {
            _ = try await send("register")
        } else if try await send("refresh") == 403, pending == nil {
            _ = try await send("register")
        }
    }

    private static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }
}
