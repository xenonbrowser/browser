import FeedbackIntakeClient
import Foundation
import UserNotifications
import XenonCore

@MainActor
struct FeedbackConfiguration {
    static let shared = FeedbackConfiguration()
    let reports: FeedbackReports?
    private let endpoint: FeedbackEndpoint?
    private let transport: FeedbackClient.Transport
    private let device: any DeviceAttestation
    private let defaults: UserDefaults
    private let directory: URL
    let preview: Bool

    private init() {
        let bundle = Bundle.main
        let origin = bundle.object(forInfoDictionaryKey: "XenonFeedbackOrigin") as? String
        var endpoint = FeedbackEndpoint.parse(origin: origin, appId: XenonFeedbackStore.appId)
        var transport = FeedbackClient.defaultTransport
        var device: any DeviceAttestation = AppleDeviceAttestation()
        var defaults = UserDefaults.standard
        var directory = XenonFeedbackStore.defaultDirectory
        var pins = bundle.object(forInfoDictionaryKey: "XenonFeedbackPublishers") as? [String: Data] ?? [:]
        var enabled = bundle.object(forInfoDictionaryKey: "XenonFeedbackFollowing") as? Bool == true
        var previewID: String?
        var receipts: (any FeedbackReceiptStore)?
        #if XENON_DEV && XENON_PREVIEW_REPORTS
        previewID = "development"
        #elseif DEBUG && targetEnvironment(simulator)
        previewID = defaults.string(forKey: "xenon.feedback.preview").flatMap(UUID.init(uuidString:))?.uuidString
        #endif
        #if (XENON_DEV && XENON_PREVIEW_REPORTS) || (DEBUG && targetEnvironment(simulator))
        if let previewID {
            let server = FeedbackPreview()
            endpoint = FeedbackEndpoint.parse(origin: "https://feedback.invalid", appId: XenonFeedbackStore.appId)
            transport = { try await server.respond($0) }
            device = server
            #if DEBUG && targetEnvironment(simulator)
            // The unsigned simulator runner has no Keychain access group.
            // Only its isolated, in-process preview uses disposable keys.
            receipts = PreviewReceipts()
            #endif
            defaults = UserDefaults(suiteName: "xenon.preview." + previewID)!
            directory = directory.appending(path: "Preview-" + previewID)
            pins = ["preview": server.pin]
            enabled = true
        }
        #endif
        preview = previewID != nil
        self.endpoint = endpoint
        self.transport = transport
        self.device = device
        self.defaults = defaults
        self.directory = directory
        if let endpoint {
            reports = FeedbackReports(client: FeedbackClient(endpoint: endpoint, transport: transport),
                                      publishers: pins, directory: directory.appending(path: "Reports"),
                                      enrollmentEnabled: enabled && !pins.isEmpty, receipts: receipts) { identifier in
                let center = UNUserNotificationCenter.current()
                center.removePendingNotificationRequests(withIdentifiers: [identifier])
                center.removeDeliveredNotifications(withIdentifiers: [identifier])
            }
        } else {
            reports = nil
        }
    }

    func composer() -> XenonFeedbackStore {
        XenonFeedbackStore(endpoint: endpoint, transport: transport, device: device, defaults: defaults,
                           directory: directory, reports: reports)
    }
}

#if (XENON_DEV && XENON_PREVIEW_REPORTS) || (DEBUG && targetEnvironment(simulator))
import CryptoKit

/// Disposable, in-process preview intake. Nothing submitted here goes to the network.
/// Keep only synthetic envelopes until exit. The ordinary client still verifies every update.
private actor FeedbackPreview: DeviceAttestation {
    nonisolated let isSupported = true
    private let publisher = P256.KeyAgreement.PrivateKey()
    nonisolated var pin: Data { publisher.publicKey.x963Representation }
    private var updates: [String: [String: Any]] = [:]

    func generateKey() async throws -> String { "preview" }
    func attestKey(_ keyId: String, clientDataHash: Data) async throws -> Data { clientDataHash }
    func generateAssertion(_ keyId: String, clientDataHash: Data) async throws -> Data { clientDataHash }

    func respond(_ request: URLRequest) throws -> (Data, HTTPURLResponse) {
        guard let url = request.url else { throw URLError(.badURL) }
        func response(_ status: Int, _ json: [String: Any]) throws -> (Data, HTTPURLResponse) {
            (try JSONSerialization.data(withJSONObject: json),
             HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: ["X-Feedback-Follow": "1"])!)
        }
        if request.httpMethod == "OPTIONS" { return try response(204, [:]) }
        switch url.lastPathComponent {
        case "challenge": return try response(200, ["challenge": "preview"])
        case "register": return try response(200, [:])
        case "revoke": return try response(200, ["status": "revoked"])
        case "updates": return try response(200, ["generation": 1, "envelopes": Array(updates.values.prefix(16))])
        case "feedback":
            guard let data = request.httpBody, let fields = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let id = fields["requestId"] as? String else { throw URLError(.badServerResponse) }
            if let follow = fields["follow"] as? [String: Any], let key = follow["publicKey"] as? String {
                updates[id] = try envelope(key)
                return try response(202, ["reportId": id, "follow": "accepted"])
            }
            return try response(202, ["reportId": id])
        default: throw URLError(.unsupportedURL)
        }
    }

    private func envelope(_ key: String) throws -> [String: Any] {
        let encoded = key.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        guard let bytes = Data(base64Encoded: encoded + "=") else { throw FeedbackRefusal.invalid }
        var sender = try HPKE.Sender(recipientKey: P256.KeyAgreement.PublicKey(x963Representation: bytes),
                                     ciphersuite: .P256_SHA256_AES_GCM_256,
                                     info: Data("feedback-update/v1\nxenon\npreview".utf8), authenticatedBy: publisher)
        let snapshot = try JSONSerialization.data(withJSONObject: [
            "expiresAt": Int64(Date.now.addingTimeInterval(3600).timeIntervalSince1970 * 1000),
            "events": ["accepted", "ticketCreated", "inProgress"].map { ["stage": $0, "channels": []] as [String: Any] }
        ])
        var message = try JSONSerialization.data(withJSONObject: ["revision": 1, "payload": snapshot.base64EncodedString()])
        message.append(Data(repeating: 32, count: 3056 - message.count))
        return ["version": 1, "keyId": "preview", "enc": sender.encapsulatedKey.base64EncodedString(),
                "ciphertext": try sender.seal(message).base64EncodedString()]
    }
}
#endif

#if DEBUG && targetEnvironment(simulator)
import os

private final class PreviewReceipts: FeedbackReceiptStore {
    private let values = OSAllocatedUnfairLock(initialState: [String: Data]())

    func read(_ key: String) throws -> Data? { values.withLock { $0[key] } }
    func insertIfAbsent(_ data: Data, for key: String) throws {
        values.withLock { if $0[key] == nil { $0[key] = data } }
    }
    func remove(_ key: String) throws { values.withLock { $0[key] = nil } }
}
#endif
