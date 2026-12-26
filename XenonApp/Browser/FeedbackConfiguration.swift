import BackgroundTasks
import Darwin
import UIKit
import FeedbackIntakeClient
import Foundation
import UserNotifications
import XenonCore

extension ReleaseNotes.Installed {
    nonisolated static func read(in folder: URL, build: ReleaseNotes.Build) -> Self? {
        guard let url = ReleaseNotes.bundledURL(for: ReleaseNotes.page(build.version), in: folder),
              let resource = ReleaseNotes.bundledResource(for: url, in: folder, isTestFlight: build.channel == .testflight)
        else { return nil }
        return verified(resource.data, build: build)
    }
}

extension BrowserStore {
    /// Settings also opens from an empty regular group, with no selected tab.
    var canShowReports: Bool {
        tabManager.selectedTab?.isPrivate != true && tabManager.splitTab?.isPrivate != true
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
        let release = Self.release(bundle.object(forInfoDictionaryKey:), app: bundle.bundleIdentifier, intake: endpoint)
        var pins = release.pins
        var enabled = release.enabled
        var previewID: String?
        var receipts: (any FeedbackReceiptStore)?
        #if XENON_DEV && XENON_PREVIEW_FEEDBACK
        previewID = "development"
        #elseif DEBUG && targetEnvironment(simulator)
        previewID = defaults.string(forKey: "xenon.feedback.preview").flatMap(UUID.init(uuidString:))?.uuidString
        #endif
        #if (XENON_DEV && XENON_PREVIEW_FEEDBACK) || (DEBUG && targetEnvironment(simulator))
        if let previewID {
            let server = FeedbackPreview()
            endpoint = FeedbackEndpoint.parse(origin: "https://feedback.invalid", appId: XenonFeedbackStore.appId)
            transport = { try await server.respond($0) }
            device = server
            #if DEBUG && targetEnvironment(simulator)
            // The simulator's keychain outlives the app and each test.
            // Only this isolated, in-process preview uses disposable keys.
            receipts = InMemoryFeedbackReceiptStore()
            #endif
            defaults = UserDefaults(suiteName: "xenon.preview." + previewID)!
            directory = directory.appending(path: "Preview-" + previewID)
            pins = ["preview": server.pin]
            enabled = true
        }
        #endif
        preview = previewID != nil
        #if targetEnvironment(simulator)
        relay = nil
        #else
        relay = previewID == nil ? release.relay : nil
        #endif
        self.endpoint = endpoint
        self.transport = transport
        self.device = device
        self.defaults = defaults
        self.directory = directory
        if let endpoint {
            reports = FeedbackReports(client: FeedbackClient(endpoint: endpoint, transport: transport),
                                      publishers: pins, directory: directory.appending(path: "Reports"),
                                      enrollmentEnabled: enabled && !pins.isEmpty, receipts: receipts,
                                      loadBuild: { await Self.runningBuild() },
                                      loadNotes: { [preview] in await Self.installedNotes(preview: preview, build: $0) },
                                      presentable: Self.presentable, alerts: SystemReportAlerts())
        } else {
            reports = nil
        }
    }

    nonisolated static func changelog(preview: Bool) -> URL? {
        guard let root = Bundle.main.url(forResource: "Changelog", withExtension: nil) else { return nil }
        #if XENON_DEV
        return root.appending(path: "Dev")
        #elseif DEBUG && targetEnvironment(simulator)
        if preview { return root.appending(path: "Preview") }
        #endif
        return root
    }

    private nonisolated static func runningBuild() async -> ReleaseNotes.Build? {
        let bundle = Bundle.main
        guard let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              let number = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
              let channel = await BrowserApplication.releaseChannel() else { return nil }
        return ReleaseNotes.Build(version: version, number: number, channel: channel)
    }

    private nonisolated static func installedNotes(preview: Bool, build: ReleaseNotes.Build) async -> ReleaseNotes.Installed? {
        await Task.detached {
            changelog(preview: preview).flatMap { ReleaseNotes.Installed.read(in: $0, build: build) }
        }.value
    }

    static let refreshID = (Bundle.main.bundleIdentifier ?? "xenon") + ".reports"

    func scheduleRefresh() {
        guard reports?.wantsBackgroundRefresh == true else { return }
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
        return await reports.backgroundRefresh(silent: silent, pushAllowed: pushAllowed)
    }

    func syncPush(token: Data? = nil) async {
        guard let relay else { return }
        let allowed = await Self.permission()
        let application = UIApplication.shared
        if let reports, !reports.loaded { await reports.load() }
        await relay.reconcile(in: .standard, authorized: allowed && reports?.canEnroll == true, token: token,
                              buckets: reports?.buckets()) {
            application.registerForRemoteNotifications()
        } unregister: {
            if application.isRegisteredForRemoteNotifications { application.unregisterForRemoteNotifications() }
        }
    }

    /// Every release channel reads the same Info.plist values; there is no channel check. Enrollment needs the
    /// flag and a trusted publisher pin. The relay only registers while enrollment is on (`syncPush`), but stays
    /// configured without it so a build that turns following off can still remove an earlier registration.
    nonisolated static func release(_ info: (String) -> Any?, app: String?,
                                    intake: FeedbackEndpoint?) -> (pins: [String: Data], enabled: Bool, relay: FeedbackRelay?) {
        let pins = info("XenonFeedbackPublishers") as? [String: Data] ?? [:]
        let enabled = info("XenonFeedbackFollowing") as? String == "YES" && !pins.isEmpty
        guard let app, let name = info("XenonFeedbackRelay") as? String,
              let url = URL(string: name), url.host?.lowercased() != intake?.origin.host?.lowercased(),
              let environment = info("XenonFeedbackPushEnvironment") as? String else { return (pins, enabled, nil) }
        return (pins, enabled, FeedbackRelay(origin: url, app: app, environment: environment,
                                             entitlement: info("XenonFeedbackPushEntitlement") as? String))
    }

    static func permission() async -> Bool {
        allowsAlerts(await notificationSettings())
    }

    static let askedForSoundKey = "xenon.notifications.askedForSound"

    /// Xenon 1.7 and 1.8 asked for banners alone, so those installs have no Sounds switch.
    /// Asking again once permission exists never prompts; iOS adds the switch quietly. Done once per install.
    static func notificationSettings() async -> UNNotificationSettings {
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: askedForSoundKey), settings.authorizationStatus == .authorized,
              settings.soundSetting != .enabled else { return settings }
        defaults.set(true, forKey: askedForSoundKey)
        _ = try? await center.requestAuthorization(options: [.alert, .sound])
        return await center.notificationSettings()
    }

    static func allowsAlerts(_ settings: UNNotificationSettings) -> Bool {
        switch settings.authorizationStatus {
        case .authorized: return settings.alertSetting != .disabled || settings.notificationCenterSetting == .enabled
        case .provisional, .ephemeral: return true
        default: return false
        }
    }

    private static func presentable(_ item: FollowedReport) async -> String? {
        guard UserDefaults.standard.bool(forKey: NoticeKind.reportAlertsKey), await permission(),
              let running = await runningBuild() else { return nil }
        return item.alert(in: .standard, on: running)?.body
    }

    func composer() -> XenonFeedbackStore {
        XenonFeedbackStore(endpoint: endpoint, transport: transport, device: device, defaults: defaults,
                           directory: directory, reports: reports)
    }
}

extension XenonDiagnosticsSnapshot {
    /// What a report says about the window it is sent from and, for a page problem, about its page.
    @MainActor
    init(of tab: BrowserTab?, in browser: BrowserStore, window: BrowserWindow, folded: Bool, layouts: LayoutPreferences) {
        let device = UIDevice.current, defaults = browser.profile.defaults
        let style = layouts.style(on: window.display)
        let side = defaults.object(forKey: ToolbarOptions.rightKey) as? Bool ?? true ? "Right" : "Left"
        let shape = "\(folded ? "duo-fold" : window.layout.rawValue), \(browser.tabManager.splitTab != nil ? "split" : "single")"
        // Classic Browser places its own controls, so the places saved for Xenon's would describe another window.
        let controls = switch style {
        case .classic: "Browser Layout: \(style.rawValue)"
        case .xenon: "Toolbar: \(defaults.bool(forKey: ToolbarOptions.bottomKey) ? "Bottom" : side), "
            + "Address: \(layouts.address(window.layout).wrappedValue)"
        }
        let appearance = defaults.string(forKey: SettingsView.appearanceKey) ?? SettingsView.appearances[0]

        var siteShields: Bool?
        var siteOverrides: String?
        var activeModes: [String] = []
        if let tab {
            if !tab.isPrivate, let url = tab.url {
                siteShields = browser.privacy.shieldsAreEnabled(for: url)
                siteOverrides = browser.privacy.site(for: url).diagnosticSummary
            }
            if tab.isDarkPage { activeModes.append("Dark Page") }
            if tab.reader.isReader { activeModes.append("Reader") }
            if tab.translator.isTranslated { activeModes.append("Translated") }
            if tab.isDesktopSite { activeModes.append("Desktop") }
            if tab.isPrivate { activeModes.append("Private") }
        }

        self.init(
            appVersion: BrowserStore.version,
            buildNumber: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?",
            osVersion: "\(device.systemName) \(device.systemVersion)",
            deviceModel: Self.hardwareIdentifier(),
            viewportSummary: "\(Int(window.size.width.rounded()))x\(Int(window.size.height.rounded())) (\(shape))",
            // A name the user typed stays out of the report.
            searchEngineName: browser.profile.preferences.searchEngine.isBuiltIn ? browser.profile.preferences.searchEngine.displayName : "Custom",
            privacy: browser.profile.preferences.privacy,
            filterListVersions: browser.profile.filterLists.compiledVersions(),
            privacyError: browser.privacy.privacyError,
            layoutSummary: "\(controls), Hide: \(layouts.hiding(window.layout).wrappedValue), Appearance: \(appearance)",
            siteShieldsEnabled: siteShields,
            siteOverridesSummary: siteOverrides,
            activePageModes: activeModes,
            lastPageError: tab?.lastError,
            devDiagnosticLogTail: DiagnosticLog.isEnabled ? String(DiagnosticLog.text.suffix(4_000)) : nil
        )
    }

    private static func hardwareIdentifier() -> String {
        if let simulated = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] {
            return simulated
        }
        var systemInfo = utsname()
        uname(&systemInfo)
        return withUnsafePointer(to: &systemInfo.machine) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: Int(_SYS_NAMELEN)) {
                String(cString: $0)
            }
        }
    }
}

struct SystemReportAlerts: ReportAlertCenter {
    private var center: UNUserNotificationCenter { .current() }

    static func request(_ identifier: String, body: String) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = "Xenon"
        content.body = body
        content.sound = .default
        return UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
    }

    /// A nil report is a bundled alert, shown while any followed report still alerts.
    static func foregroundPresentation(for id: UUID?, in reports: [FollowedReport]) -> UNNotificationPresentationOptions {
        guard reports.contains(where: { (id == nil || $0.id == id) && !$0.isMuted }) else { return [] }
        return [.banner, .list, .sound]
    }

    func add(_ identifier: String, body: String) async -> Bool {
        (try? await center.add(Self.request(identifier, body: body))) != nil
    }

    func identifiers() async -> [String] {
        await center.pendingNotificationRequests().map(\.identifier)
            + center.deliveredNotifications().map(\.request.identifier)
    }

    func remove(_ identifiers: [String]) {
        center.removePendingNotificationRequests(withIdentifiers: identifiers)
        center.removeDeliveredNotifications(withIdentifiers: identifiers)
    }
}

#if (XENON_DEV && XENON_PREVIEW_FEEDBACK) || (DEBUG && targetEnvironment(simulator))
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
