#if DEBUG || XENON_PREVIEW_FEEDBACK
import CryptoKit
import FeedbackIntakeClient
import Foundation
import XenonCore

/// Disposable, in-process preview intake. Nothing submitted here goes to the network.
/// Keep only synthetic envelopes until exit. The ordinary client still verifies every update.
actor FeedbackPreview: DeviceAttestation {
    nonisolated let isSupported = true
    #if XENON_FEATURE_CONTRIBUTOR
    #if XENON_DEV && XENON_PREVIEW_FEEDBACK
    private let signer = Curve25519.Signing.PrivateKey()
    nonisolated var awardPin: Data { signer.publicKey.rawRepresentation }
    #endif
    #endif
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
        case "buckets": return try response(200, ["depth": 0])
        case "p":
            // One depth-0 bucket, padded to 64 entries like the real feed.
            let dummies = (min(updates.count, 64)..<64).map { _ -> [String: Any] in
                ["version": 1, "keyId": "preview",
                 "enc": P256.KeyAgreement.PrivateKey().publicKey.x963Representation.base64EncodedString(),
                 "ciphertext": SymmetricKey(size: .init(bitCount: 3072 * 8)).withUnsafeBytes { Data($0) }.base64EncodedString()]
            }
            return try response(200, ["bucket": "", "envelopes": Array(updates.values) + dummies])
        case "feedback":
            guard let data = request.httpBody, let fields = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let id = fields["requestId"] as? String else { throw URLError(.badServerResponse) }
            if let follow = fields["follow"] as? [String: Any], let key = follow["publicKey"] as? String {
                let message = fields["body"] as? String ?? ""
                updates[id] = try envelope(key, message: message)
                return try response(202, ["reportId": id, "follow": "accepted"])
            }
            return try response(202, ["reportId": id])
        default: throw URLError(.unsupportedURL)
        }
    }

    private func envelope(_ key: String, message: String) throws -> [String: Any] {
        let encoded = key.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        guard let bytes = Data(base64Encoded: encoded + "=") else { throw FeedbackRefusal.invalid }
        var sender = try HPKE.Sender(recipientKey: P256.KeyAgreement.PublicKey(x963Representation: bytes),
                                     ciphersuite: .P256_SHA256_AES_GCM_256,
                                     info: Data("feedback-update/v1\nxenon\npreview".utf8), authenticatedBy: publisher)
        var events = ["accepted", "ticketCreated", "inProgress"].map { ["stage": $0, "channels": []] as [String: Any] }
        if message.contains("Sample merged") { events.append(["stage": "fixReady", "channels": []]) }
        if message.contains("Sample closed") {
            events.append(["stage": "closedWithoutFix", "reason": "cannot_reproduce", "channels": []])
        }
        if message.contains("Sample resolved") { events.append(["stage": "resolved", "channels": []]) }
        if message.contains("Sample fix"), let folder = FeedbackConfiguration.changelog(preview: true),
           let sample = try? String(contentsOf: folder.appending(path: "sample.txt"), encoding: .utf8),
           let note = sample.split(separator: "\n").dropFirst(message.contains("Sample fix 2") ? 1 : 0).first {
            var release = ["channel": "testflight", "note": String(note),
                           "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
                           "build": Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""]
            if message.contains("without a note") { release["note"] = nil }
            if message.contains("for the App Store") { release["channel"] = "store" }
            events.append(["stage": "available", "channels": [release]])
        }
        var payload: [String: Any] = [
            "expiresAt": Int64(Date.now.addingTimeInterval(3600).timeIntervalSince1970 * 1000),
            "events": events
        ]
        #if XENON_FEATURE_CONTRIBUTOR
        #if XENON_DEV && XENON_PREVIEW_FEEDBACK
        if events.last?["stage"] as? String == "available" {
            let subject = Data(SHA256.hash(data: Data("feedback-contributor/v1\n".utf8) + bytes))
            let body = "feedback-reward/v1:xenon:contributor:preview:\(subject.base64EncodedString()):testflight"
            payload["contributor"] = try body + ":" + signer.signature(for: Data(body.utf8)).base64EncodedString()
        }
        #endif
        #endif
        let snapshot = try JSONSerialization.data(withJSONObject: payload)
        var message = try JSONSerialization.data(withJSONObject: ["revision": 1, "payload": snapshot.base64EncodedString()])
        message.append(Data(repeating: 32, count: 3056 - message.count))
        return ["version": 1, "keyId": "preview", "enc": sender.encapsulatedKey.base64EncodedString(),
                "ciphertext": try sender.seal(message).base64EncodedString()]
    }
}
#endif
