#if XENON_FEATURE_SYNC
import Foundation

/// Why something about a Xenon Account did not work. It never holds what a service wrote or what was sent, so it
/// can be shown and reported without giving away a secret.
public enum SyncProblem: Error, Equatable, Sendable {
    /// No answer came. What was asked may still have happened.
    case unreachable
    /// The service's own refusal: its HTTP status and short code.
    case refused(status: Int, code: String)
    /// Not the service that was chosen, or one from another version of the protocol.
    case incompatible
    /// The keychain could not be read or written.
    case storage
    /// This profile was disconnected, or joined another account, while the answer was on its way.
    case superseded
    /// Another device took this one out of the account.
    case accessLost
    /// The management sign-in ended, or is too old for what was asked.
    case signInNeeded
    /// The sign-in belongs to another account than this profile's.
    case otherAccount
    case kitUnreadable, kitOtherAccount, kitOutdated, kitMismatch
    /// A listed device that none of the account's devices vouched for. It is never given a key.
    case deviceUnverified
    case deviceGone
    /// Another device changed the account's keys first.
    case keysChanged
    /// The account holds as many earlier keys as the service takes.
    case keyLimit
    /// Sealed by a newer version of Xenon, so it waits for an update.
    case upgradeRequired
    /// Something sealed did not open: damaged, or not from one of the account's devices.
    case unreadable
    /// The device has no passkeys to offer, or the system refused to use one here.
    case passkeyUnavailable
    /// The provider's page ended without a sign-in: `access_denied`, `expired` or `oauth_error`.
    case signInPage(String)

    init(_ error: any Error) {
        switch error {
        case let problem as SyncProblem: self = problem
        case SyncCrypto.Failure.upgradeRequired: self = .upgradeRequired
        case is SyncCrypto.Failure: self = .unreadable
        default: self = .refused(status: 0, code: "")
        }
    }

    /// Whether the service may have done what it was asked, although it did not say so.
    var leavesDoubt: Bool {
        switch self {
        case .unreachable: true
        case .refused(let status, _): status >= 500
        default: false
        }
    }
}

/// How requests to a sync service leave the app. Tests answer them in memory.
public struct SyncTransport: Sendable {
    public let send: @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    public init(_ send: @escaping @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)) { self.send = send }

    /// Follows no redirect, since that would hand the secrets in a request to another address.
    public static let network = {
        let session = URLSession(configuration: .xenonEphemeral(timeout: 30))
        return SyncTransport { request in
            let (data, response) = try await session.boundedData(for: request, maxBytes: 16 << 20,
                                                                 requireSuccess: false, followRedirects: false)
            guard let response = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            return (data, response)
        }
    }()

    private struct Refusal: Decodable { let error: String? }

    /// The body of a successful answer.
    func answer(to request: URLRequest) async throws -> Data {
        guard let (data, response) = try? await send(request) else { throw SyncProblem.unreachable }
        guard (200..<300).contains(response.statusCode) else {
            // Codes are single words. Anything else is prose, which nobody asked to see.
            let code = (try? JSONDecoder().decode(Refusal.self, from: data))?.error ?? ""
            throw SyncProblem.refused(status: response.statusCode, code: code.contains(/^[a-z_]{1,40}$/) ? code : "")
        }
        return data
    }

    static func decode<T: Decodable>(_ data: Data) throws -> T {
        // A success without the promised fields leaves the same doubt as a lost answer.
        guard let value = try? JSONDecoder().decode(T.self, from: data) else {
            throw SyncProblem.refused(status: 502, code: "")
        }
        return value
    }

    static func request(_ url: URL, _ body: [String: Any]? = nil, token: String? = nil) -> URLRequest {
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.httpShouldHandleCookies = false
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            // Only strings, numbers, flags and lists of them are ever sent.
            request.httpBody = try! JSONSerialization.data(withJSONObject: body, options: .withoutEscapingSlashes)
        }
        if let token { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        return request
    }
}

/// Any JSON object, for an answer without fields of interest.
struct SyncAcknowledged: Decodable {}
#endif
