import CryptoKit
import FeedbackIntakeClient
import Foundation

extension FeedbackClient {
    /// Feed and relay requests carry one fixed identity, never the app build, the CFNetwork or
    /// Darwin version, or the device's languages, so headers can't narrow a bucket to one report.
    public static func anonymous(_ transport: @escaping Transport) -> Transport {
        { request in
            var request = request
            request.setValue("Xenon", forHTTPHeaderField: "User-Agent")
            request.setValue("en", forHTTPHeaderField: "Accept-Language")
            return try await transport(request)
        }
    }
}

/// Independent of the intake client and its receipt accounts. The relay expires
/// idle registrations after 30 days. Ask Apple for a fresh token on activation.
public actor FeedbackRelay {
    private let origin: URL
    private let scope: Body
    private let account: String
    private let receipts: any FeedbackReceiptStore
    private let transport: FeedbackClient.Transport
    private var syncing = false
    private var pending: Data?
    private var prefixes: [String]?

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
        self.scope = Body(app: app, environment: environment)
        self.account = "wake.\(root.absoluteString).\(app).\(environment)"
        self.receipts = receipts ?? DeviceReceipts()
        self.transport = FeedbackClient.anonymous(transport)
    }

    @MainActor
    /// `buckets` are the followed receipts' feed buckets, or nil before they load.
    public func reconcile(in defaults: UserDefaults, authorized: Bool, token: Data?, buckets: Set<String>?,
                          register: () -> Void, unregister: () -> Void) async {
        // With nothing to follow there is nothing to be woken for.
        guard authorized, ReportNotice.wantsPush(in: defaults), buckets != [] else {
            unregister()
            await sync(token: nil)
            return
        }
        if let token { await sync(token: token, buckets: buckets) }
        else { register() }
    }

    // Drain the newest intent after each request. An opt-out that races an
    // accepted registration must unsubscribe after the server commits it.
    func sync(token: Data?, buckets: Set<String>? = nil) async {
        if let token, !(16...256).contains(token.count) { return }
        pending = token ?? Data()
        if let buckets { prefixes = Self.prefixes(buckets) }
        guard !syncing else { return }
        syncing = true
        defer { syncing = false }
        while let next = pending {
            pending = nil
            // An ambiguous result keeps the capability for reconciliation on the next activation.
            try? await update(next)
        }
    }

    private struct Body: Encodable {
        let app: String
        let environment: String
        var token: String?
        var prefixes: [String]?
    }

    /// The relay takes at most 16 prefixes. Widen to parent buckets until they fit. The empty prefix covers them all.
    static func prefixes(_ buckets: Set<String>) -> [String] {
        var set = buckets.contains("") ? [""] : buckets
        while set.count > 16 { set = Set(set.map { String($0.dropLast()) }) }
        return set.sorted()
    }

    private func update(_ token: Data) async throws {
        let existing = try receipts.read(account)
        if token.isEmpty, existing == nil { return }
        // The relay refuses a registration without prefixes. Wait for the followed reports to load.
        if !token.isEmpty, prefixes == nil { return }
        if existing == nil {
            let secret = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
            try receipts.insertIfAbsent(secret, for: account)
        }
        guard let secret = try receipts.read(account), secret.count == 32 else { return }
        var fields = scope
        if !token.isEmpty {
            fields.token = Self.hex(token)
            fields.prefixes = prefixes
        }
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
