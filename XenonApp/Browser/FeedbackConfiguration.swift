import BackgroundTasks
import UIKit
import FeedbackIntakeClient
import Foundation
import UserNotifications
import XenonCore

extension BrowserStore {
    /// Settings also opens from an empty regular group, with no selected tab.
    var canShowReports: Bool {
        selectedTab?.isPrivate != true && splitTab?.isPrivate != true
    }
}

@MainActor
struct FeedbackConfiguration {
    static let shared = FeedbackConfiguration()
    let relay: FeedbackRelay?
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
        relay = previewID == nil ? Self.configuredRelay(bundle, intake: endpoint) : nil
        self.endpoint = endpoint
        self.transport = transport
        self.device = device
        self.defaults = defaults
        self.directory = directory
        if let endpoint {
            reports = FeedbackReports(client: FeedbackClient(endpoint: endpoint, transport: transport),
                                      publishers: pins, directory: directory.appending(path: "Reports"),
                                      enrollmentEnabled: enabled && !pins.isEmpty, receipts: receipts,
                                      loadNotes: { [preview] in await Self.installedNotes(preview: preview) },
                                      presentAlert: Self.present, clearAlerts: Self.clearAlert)
        } else {
            reports = nil
        }
    }

    private nonisolated static func installedNotes(preview: Bool) async -> ReleaseNotes.Installed? {
        guard let channel = await BrowserApplication.releaseChannel() else { return nil }
        return await Task.detached { () -> ReleaseNotes.Installed? in
            let bundle = Bundle.main
            guard let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
                  let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String else { return nil }
            #if (XENON_DEV && XENON_PREVIEW_REPORTS) || (DEBUG && targetEnvironment(simulator))
            if preview { return FeedbackPreview.notes(version: version, build: build, channel: channel) }
            #endif
            guard var folder = bundle.url(forResource: "Changelog", withExtension: nil) else { return nil }
            if channel == .testflight { folder.append(path: "testflight") }
            guard let bytes = try? Data(contentsOf: folder.appending(path: "installed.json")) else { return nil }
            return ReleaseNotes.Installed.verified(bytes, version: version, build: build, channel: channel)
        }.value
    }

    static let refreshID = (Bundle.main.bundleIdentifier ?? "xenon") + ".reports"

    func scheduleRefresh() {
        guard reports?.canEnroll == true, reports?.items.isEmpty == false else { return }
        let request = BGAppRefreshTaskRequest(identifier: Self.refreshID)
        request.earliestBeginDate = .now.addingTimeInterval(3600)
        try? BGTaskScheduler.shared.submit(request)
    }

    func backgroundRefresh(silent: Bool) async -> Bool {
        guard let reports else { return false }
        defer { scheduleRefresh() }
        var pushAllowed = false
        if silent, relay != nil {
            pushAllowed = await Self.permission() && ReportNotice.wantsPush(in: .standard)
        }
        return await reports.backgroundRefresh(protectedData: UIApplication.shared.isProtectedDataAvailable,
                                               silent: silent, pushAllowed: pushAllowed)
    }

    func syncPush(token: Data? = nil) async {
        guard let relay else { return }
        let allowed = await Self.permission()
        let application = UIApplication.shared
        await relay.reconcile(in: .standard, authorized: allowed && reports?.canEnroll == true, token: token) {
            application.registerForRemoteNotifications()
        } unregister: {
            if application.isRegisteredForRemoteNotifications { application.unregisterForRemoteNotifications() }
        }
    }

    private static func configuredRelay(_ bundle: Bundle, intake: FeedbackEndpoint?) -> FeedbackRelay? {
        #if targetEnvironment(simulator)
        return nil
        #else
        guard let app = bundle.bundleIdentifier,
              let name = bundle.object(forInfoDictionaryKey: "XenonFeedbackRelay") as? String,
              let url = URL(string: name), url.host?.lowercased() != intake?.origin.host?.lowercased(),
              let environment = bundle.object(forInfoDictionaryKey: "XenonFeedbackPushEnvironment") as? String else { return nil }
        return FeedbackRelay(origin: url, app: app, environment: environment,
                             entitlement: bundle.object(forInfoDictionaryKey: "XenonFeedbackPushEntitlement") as? String)
        #endif
    }

    static func clearAlert(_ identifier: String) {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [identifier])
        center.removeDeliveredNotifications(withIdentifiers: [identifier])
    }

    static func permission() async -> Bool {
        allowsAlerts(await UNUserNotificationCenter.current().notificationSettings())
    }

    static func allowsAlerts(_ settings: UNNotificationSettings) -> Bool {
        switch settings.authorizationStatus {
        case .authorized: return settings.alertSetting != .disabled || settings.notificationCenterSetting == .enabled
        case .provisional, .ephemeral: return true
        default: return false
        }
    }

    private static func present(_ item: FollowedReport, stillOwned: @MainActor () -> Bool) async {
        guard UserDefaults.standard.bool(forKey: NoticeKind.reportAlertsKey),
              await permission() else { return }
        guard let channel = await BrowserApplication.releaseChannel() else { return }
        let defaults = UserDefaults.standard
        guard UIApplication.shared.isProtectedDataAvailable, stillOwned(),
              let event = item.notice(in: defaults, channel: channel) else { return }
        let content = UNMutableNotificationContent()
        content.title = "Xenon"
        content.body = event.body
        let request = UNNotificationRequest(identifier: item.alertIdentifier, content: content, trigger: nil)
        try? await UNUserNotificationCenter.current().add(request)
        // Removal can race the notification center's asynchronous add.
        if !stillOwned() || item.notice(in: defaults, channel: channel) != event {
            clearAlert(item.alertIdentifier)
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
actor FeedbackPreview: DeviceAttestation {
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
                updates[id] = try envelope(key, fixed: (fields["body"] as? String)?.contains("Sample fix") == true)
                return try response(202, ["reportId": id, "follow": "accepted"])
            }
            return try response(202, ["reportId": id])
        default: throw URLError(.unsupportedURL)
        }
    }

    static func notes(version: String, build: String,
                      channel: FeedbackMilestone.Release.Channel) -> ReleaseNotes.Installed? {
        let data = Data("""
            {"version":"\(version)","build":"\(build)","channel":"testflight","entries":[
            {"text":"Find a saved bookmark faster."},
            {"anchor":"note-0123456789abcdef0123456789abcdef","text":"Tabs reopen in the right order."}]}
            """.utf8)
        return ReleaseNotes.Installed.verified(data, version: version, build: build, channel: channel)
    }

    private func envelope(_ key: String, fixed: Bool) throws -> [String: Any] {
        let encoded = key.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        guard let bytes = Data(base64Encoded: encoded + "=") else { throw FeedbackRefusal.invalid }
        var sender = try HPKE.Sender(recipientKey: P256.KeyAgreement.PublicKey(x963Representation: bytes),
                                     ciphersuite: .P256_SHA256_AES_GCM_256,
                                     info: Data("feedback-update/v1\nxenon\npreview".utf8), authenticatedBy: publisher)
        var events = ["accepted", "ticketCreated", "inProgress"].map { ["stage": $0, "channels": []] as [String: Any] }
        if fixed {
            let release = ["channel": "testflight", "note": "note-0123456789abcdef0123456789abcdef",
                           "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
                           "build": Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""]
            events.append(["stage": "available", "channels": [release]])
        }
        let snapshot = try JSONSerialization.data(withJSONObject: [
            "expiresAt": Int64(Date.now.addingTimeInterval(3600).timeIntervalSince1970 * 1000),
            "events": events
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
