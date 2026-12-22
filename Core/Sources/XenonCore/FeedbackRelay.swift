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
    private let now: @Sendable () -> Date
    private let jitter: @Sendable () -> TimeInterval
    private var syncing = false
    private var pending: Data?
    private var wanted: Set<String>?

    public init?(origin: URL, app: String, environment: String, entitlement: String?,
                 receipts: (any FeedbackReceiptStore)? = nil,
                 transport: @escaping FeedbackClient.Transport = FeedbackClient.defaultTransport,
                 now: @escaping @Sendable () -> Date = { .now },
                 jitter: @escaping @Sendable () -> TimeInterval = { .random(in: 3600...21_600) }) {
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
        self.now = now
        self.jitter = jitter
    }

    @MainActor
    /// `buckets` are the followed receipts' feed buckets, or nil to keep the registered ones.
    public func reconcile(in defaults: UserDefaults, authorized: Bool, token: Data?, buckets: Set<String>?,
                          register: () -> Void, unregister: () -> Void) async {
        guard authorized, ReportNotice.wantsPush(in: defaults) else {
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
        if buckets != nil { wanted = buckets }
        guard !syncing else { return }
        syncing = true
        defer { syncing = false }
        while let next = pending {
            pending = nil
            // An ambiguous result keeps the capability for reconciliation on the next activation.
            try? await update(next)
        }
    }

    /// The registered buckets and a change waiting for its jittered time. Nil prefixes mean
    /// nothing registered yet, as after an upgrade from a build that kept no lease.
    private struct Lease: Codable, Equatable {
        var prefixes: [String]?
        var next: [String]?
        var due: Date?
    }

    private struct Body: Encodable {
        let app: String
        let environment: String
        var token: String?
        var prefixes: [String]?
    }

    /// The relay takes at most 16 prefixes. Widen to parent buckets until they fit.
    static func prefixes(_ buckets: Set<String>) -> [String] {
        var set = buckets
        while set.count > 16 { set = Set(set.map { String($0.dropLast()) }) }
        return set.sorted()
    }

    private func update(_ token: Data) async throws {
        let existing = try receipts.read(account)
        let leaseAccount = account + ".prefixes"
        if token.isEmpty, existing == nil { return try receipts.remove(leaseAccount) }
        var lease = try receipts.read(leaseAccount).flatMap { try? JSONDecoder().decode(Lease.self, from: $0) }
            ?? Lease(prefixes: existing == nil ? [] : nil)
        var saved = lease
        func save() throws {
            guard lease != saved else { return }
            try receipts.remove(leaseAccount)
            try receipts.insertIfAbsent(JSONEncoder().encode(lease), for: leaseAccount)
            saved = lease
        }
        // Add and remove buckets at a random later refresh, never right after a follow,
        // Forget or expiry, so the timing can't tie a bucket to a report.
        if !token.isEmpty, let wanted {
            let target = Self.prefixes(wanted)
            if target == lease.prefixes { lease.next = nil; lease.due = nil }
            else if target != lease.next { lease.next = target; lease.due = now().addingTimeInterval(jitter()) }
        }
        var prefixes = lease.prefixes
        // With nothing registered yet, send the target at once: those buckets were already followed.
        if let next = lease.next, lease.prefixes == nil || lease.due.map({ $0 <= now() }) == true { prefixes = next }
        // The relay refuses a registration without prefixes. Wait for a target.
        if !token.isEmpty, prefixes == nil { return }
        // With nothing to follow, stop renewing and let the registration lapse.
        if !token.isEmpty, prefixes == [] {
            if lease.next == [] { lease = Lease(prefixes: []) }
            return try save()
        }
        // Keep a pending change's due time even if this renewal fails.
        try save()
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
        var status: Int
        if token.isEmpty {
            status = try await send("unsubscribe")
            if status == 204 || status == 403 {
                try receipts.remove(account)
                try receipts.remove(leaseAccount)
            }
            return
        } else if existing == nil {
            status = try await send("register")
        } else {
            status = try await send("refresh")
            if status == 403, pending == nil { status = try await send("register") }
        }
        guard status == 204 else { return }
        lease.prefixes = prefixes
        if prefixes == lease.next { lease.next = nil; lease.due = nil }
        try save()
    }

    private static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }
}
