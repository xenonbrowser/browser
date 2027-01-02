import CoreGraphics
import CryptoKit
import FeedbackIntakeClient
import Foundation
import ImageIO
import Observation
import UniformTypeIdentifiers
import XCTest
@testable import XenonCore

private final class StubDeviceAttestation: DeviceAttestation, @unchecked Sendable {
    let isSupported = true
    func generateKey() async throws -> String { "stub-key" }
    func attestKey(_ keyId: String, clientDataHash: Data) async throws -> Data { Data("att".utf8) }
    func generateAssertion(_ keyId: String, clientDataHash: Data) async throws -> Data { Data("asr".utf8) }
}

final class StubTransport: @unchecked Sendable {
    private let lock = NSLock()
    private var responses: [(Data, Int, [String: String])]
    var requests: [URLRequest] = []

    var duringNegotiation: (@MainActor @Sendable () throws -> Void)?
    var duringFeed: (@MainActor @Sendable () async -> Void)?
    var duringReport: (@MainActor @Sendable () async throws -> Void)?
    private var pages: [String: Data] = [:]

    /// Non-root buckets are fetched concurrently. Serve by identity, never arrival order.
    func serveBuckets(_ prefixes: Set<String>) throws {
        let values = try Dictionary(uniqueKeysWithValues: prefixes.map { ($0, try bucketPage(bucket: $0).0) })
        lock.withLock { pages = values }
    }
    private var failures: [URLError.Code]

    init(_ responses: [(Data, Int, [String: String])], failures: [URLError.Code] = []) {
        self.failures = failures
        self.responses = responses
    }

    func append(_ more: [(Data, Int, [String: String])]) { lock.withLock { responses += more } }

    /// Forget starts revocation asynchronously. With no reports left, refresh joins it
    /// without starting a feed read, so no request can escape into the next test.
    @MainActor func forgetLast(_ item: FollowedReport, in reports: FeedbackReports) async {
        XCTAssertEqual(reports.items.map(\.id), [item.id])
        append([(Data(#"{"status":"revoked"}"#.utf8), 200, [:])])
        let forgotten = await reports.forget(item)
        XCTAssertTrue(forgotten)
        await reports.refresh()
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let next = try lock.withLock { () -> (Data, Int, [String: String]) in
            requests.append(request)
            if !failures.isEmpty { throw URLError(failures.removeFirst()) }
            let depth = pages.keys.first?.count ?? 0
            if request.url?.lastPathComponent == "buckets" { return (Data(#"{"depth":\#(depth)}"#.utf8), 200, [:]) }
            if request.isBucketPage, depth > 0 {
                guard let name = request.url?.lastPathComponent, name.first == "p",
                      let page = pages[String(name.dropFirst())] else { throw URLError(.badURL) }
                return (page, 200, [:])
            }
            precondition(!responses.isEmpty, "Unexpected request: \(request.url?.path ?? "")")
            return responses.removeFirst()
        }
        if request.httpMethod == "OPTIONS" { try await duringNegotiation?() }
        if request.isBucketPage { await duringFeed?() }
        if request.httpMethod == "POST", request.url?.lastPathComponent == "feedback" { try await duringReport?() }
        let response = HTTPURLResponse(
            url: request.url ?? URL(string: "https://intake.example.com")!,
            statusCode: next.1,
            httpVersion: "HTTP/1.1",
            headerFields: next.2
        )!
        return (next.0, response)
    }
}

private extension String {
    func leftPadded(to length: Int) -> String { String(repeating: "0", count: max(0, length - count)) + self }
}

private extension URLRequest {
    var isBucketPage: Bool { url?.deletingLastPathComponent().lastPathComponent == "buckets" }
}

/// A bucket page: `envelopes` padded with dummies to 64, as intake serves it.
private func bucketPage(_ envelopes: [[String: Any]] = [], bucket: String = "") throws -> (Data, Int, [String: String]) {
    let dummies = (envelopes.count..<64).map { _ -> [String: Any] in
        ["version": 1, "keyId": "test",
         "enc": P256.KeyAgreement.PrivateKey().publicKey.x963Representation.base64EncodedString(),
         "ciphertext": Data((0..<3072).map { _ in UInt8.random(in: 0...255) }).base64EncodedString()]
    }
    return (try JSONSerialization.data(withJSONObject: ["bucket": bucket, "envelopes": envelopes + dummies]), 200, [:])
}

final class FeedbackTests: XCTestCase {
    func testFeedbackPrivacyManifest() throws {
        #if SWIFT_PACKAGE
        let url = URL(filePath: #filePath).appending(path: "../../../../XenonApp/Resources/PrivacyInfo.xcprivacy").standardized
        #else
        let url = try XCTUnwrap(Bundle.main.url(forResource: "PrivacyInfo", withExtension: "xcprivacy"))
        #endif
        let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil)
        let manifest = try XCTUnwrap(plist as? [String: Any])
        XCTAssertEqual(manifest["NSPrivacyTracking"] as? Bool, false)
        let entries = try XCTUnwrap(manifest["NSPrivacyCollectedDataTypes"] as? [[String: Any]])
        let categories = ["PhotosorVideos", "CustomerSupport", "OtherUserContent", "BrowsingHistory",
                          "CrashData", "PerformanceData", "OtherDiagnosticData"]
        let names = try entries.map { try XCTUnwrap($0["NSPrivacyCollectedDataType"] as? String) }
        XCTAssertEqual(names.sorted(), categories.map { "NSPrivacyCollectedDataType" + $0 }.sorted())
        for entry in entries {
            XCTAssertEqual(entry["NSPrivacyCollectedDataTypeLinked"] as? Bool, false)
            XCTAssertEqual(entry["NSPrivacyCollectedDataTypeTracking"] as? Bool, false)
            XCTAssertEqual(entry["NSPrivacyCollectedDataTypePurposes"] as? [String],
                           ["NSPrivacyCollectedDataTypePurposeAppFunctionality"])
        }
        let access = try XCTUnwrap(manifest["NSPrivacyAccessedAPITypes"] as? [[String: Any]])
        let defaults = access.first { $0["NSPrivacyAccessedAPIType"] as? String == "NSPrivacyAccessedAPICategoryUserDefaults" }
        XCTAssertEqual(defaults?["NSPrivacyAccessedAPITypeReasons"] as? [String], ["CA92.1"])
    }

    func testPageContextRespectsSiteSharingAndPrivateTabPrivacy() {
        let regularURL = URL(string: "https://example.com/article?token=secret#section")!
        let regular = XenonPageContext(url: regularURL, isPrivate: false)
        XCTAssertEqual(regular.defaultSharingMode, .fullURL)
        XCTAssertEqual(regular.sharedSiteValue(for: .domainOnly), "example.com")
        XCTAssertEqual(regular.sharedSiteValue(for: .fullURL), "https://example.com/article")
        XCTAssertNil(regular.sharedSiteValue(for: .omit))

        let privateTab = XenonPageContext(url: regularURL, isPrivate: true)
        XCTAssertFalse(privateTab.isStartPage)
        XCTAssertNil(privateTab.url)
        XCTAssertNil(privateTab.host)
        XCTAssertEqual(privateTab.defaultSharingMode, .omit)
        XCTAssertNil(privateTab.sharedSiteValue(for: .domainOnly))
        XCTAssertNil(privateTab.sharedSiteValue(for: .fullURL))
        XCTAssertNil(privateTab.sharedSiteValue(for: .omit))
    }

    func testAttachmentEligibilityRequiresTheOriginalPublicPageAndRoom() throws {
        let url = try XCTUnwrap(URL(string: "https://example.org"))
        var draft = XenonFeedbackDraft(mode: .pageProblem, pageContext: .init(url: url, isPrivate: false))
        XCTAssertTrue(draft.canAttachPage(tabURL: url, isPrivate: false))
        XCTAssertFalse(draft.canAttachPage(tabURL: url, isPrivate: true))
        XCTAssertFalse(draft.canAttachPage(tabURL: url.appending(path: "next"), isPrivate: false))
        let data = try fixtureImage()
        let shot = try XCTUnwrap(FeedbackImagePreparer.prepare(data, format: .png))
        draft.images = [shot.image]
        XCTAssertEqual(draft.remainingImageSlots, 2)
        XCTAssertFalse(draft.canAttachPage(tabURL: url, isPrivate: false))
        let photo = try XCTUnwrap(FeedbackImagePreparer.prepare(data, format: .jpeg))
        draft.images = Array(repeating: photo.image, count: 2)
        XCTAssertTrue(draft.canAttachPage(tabURL: url, isPrivate: false))
        draft.images.append(photo.image)
        XCTAssertEqual(draft.remainingImageSlots, 0)
        XCTAssertFalse(draft.canAttachPage(tabURL: url, isPrivate: false))
    }

    func testPageProblemDraftValidationAndTitleGeneration() {
        let ctx = XenonPageContext(url: URL(string: "https://news.example.org/story/1")!, isPrivate: false)
        var draft = XenonFeedbackDraft()
        XCTAssertEqual(draft.selectionSummary, "Optional")
        draft.areas = [.tabsAndOverview]
        XCTAssertEqual(draft.selectionSummary, "Tabs & Overview")
        draft.open(mode: .pageProblem, pageContext: ctx)
        XCTAssertEqual(draft.selectionSummary, "Choose")

        XCTAssertEqual(draft.siteSharing, .fullURL)
        XCTAssertFalse(draft.isComplete)

        // Picking "Other" alone still requires notes.
        draft.toggle(.other)
        XCTAssertFalse(draft.isComplete)

        // Picking a concrete problem makes the report complete by itself.
        draft.toggle(.darkPageWrong)
        XCTAssertTrue(draft.isComplete)
        XCTAssertEqual(draft.reportKind, .bug)
        XCTAssertEqual(draft.reportTitle, "Page problem: Dark Page")
        XCTAssertTrue(draft.reportBody.contains("Site: https://news.example.org/story/1\n"))
        XCTAssertEqual(draft.selectionSummary, "Dark Page, Other")
        XCTAssertTrue(draft.reportBody.contains("Problem: Dark Page, Other"))

        draft.siteSharing = .domainOnly
        XCTAssertEqual(draft.reportTitle, "Page problem: Dark Page")
        XCTAssertTrue(draft.reportBody.contains("Site: news.example.org\n"))
        XCTAssertFalse(draft.reportBody.contains("/story/1"))

        // Switching to omit hides the site completely.
        draft.siteSharing = .omit
        XCTAssertEqual(draft.reportTitle, "Page problem: Dark Page")
        XCTAssertFalse(draft.reportBody.contains("news.example.org"))

        draft.open(mode: .pageProblem, pageContext: XenonPageContext(url: nil, isPrivate: true))
        draft.notes = "Missing favorites"
        XCTAssertEqual(draft.reportTitle, "Start Page: Missing favorites")
        XCTAssertEqual(draft.reportBody, "Page: Start Page\n\nMissing favorites")
        XCTAssertNil(draft.sharedSite)
    }

    func testLongPageAddressKeepsTheProblemInTheTitle() {
        let address = "https://news.example.org/search?q=" + String(repeating: "a", count: 300)
        var draft = XenonFeedbackDraft()
        draft.open(mode: .pageProblem, pageContext: XenonPageContext(url: URL(string: address), isPrivate: false))
        draft.notes = "The results never load"
        XCTAssertEqual(draft.reportTitle, "Page problem: The results never load")
        XCTAssertEqual(draft.reportBody, "Site: \(address)\n\nThe results never load")
    }

    func testAddressTooLongToSendAsksForAShorterChoice() {
        let endless = "https://news.example.org/search?q=" + String(repeating: "a", count: XenonFeedbackDraft.bodyLimit)
        var draft = XenonFeedbackDraft()
        draft.open(mode: .pageProblem, pageContext: XenonPageContext(url: URL(string: endless), isPrivate: false))
        draft.toggle(.wontLoad)
        XCTAssertEqual(draft.validationError, "This page’s address is too long to send. Choose Domain only or Omit site.")
        XCTAssertFalse(draft.isComplete)
        draft.siteSharing = .domainOnly
        XCTAssertTrue(draft.isComplete)
    }

    func testDiagnosticsSnapshotContainsOnlyAllowlistedBrowserState() {
        let snapshot = XenonDiagnosticsSnapshot(
            appVersion: "1.2.0",
            buildNumber: "42",
            osVersion: "iOS 18.2",
            deviceModel: "iPhone18,1",
            viewportSummary: "390x844 (folded, single)",
            searchEngineName: "Kagi",
            privacy: PrivacySettings(shieldLevel: .aggressive, blockScripts: true),
            filterListVersions: ["easylist": "20261210", "easyprivacy": "20261211"],
            privacyError: "Could not compile the exception for hidden.example.org",
            layoutSummary: "Toolbar: Right, Address: Bottom, Appearance: Dark",
            siteShieldsEnabled: true,
            siteOverridesSummary: "Dark Page=on, Zoom=125%",
            activePageModes: ["Dark Page", "Reader"],
            metricKitReportCount: 2,
            devDiagnosticLogTail: nil
        )
        let text = snapshot.formattedText
        XCTAssertTrue(text.contains("Xenon Browser 1.2.0 (42)"))
        XCTAssertTrue(text.contains("Search: Kagi"))
        XCTAssertTrue(text.contains("Shields: aggressive"))
        XCTAssertTrue(text.contains("Filter lists: easylist=20261210, easyprivacy=20261211"))
        XCTAssertTrue(text.contains("Privacy rule error"))
        XCTAssertFalse(text.contains("hidden.example.org"))
        XCTAssertTrue(text.contains("Active page modes: Dark Page, Reader"))
        XCTAssertTrue(text.contains("MetricKit crash/hang reports attached: 2"))
        XCTAssertFalse(text.contains("Dev Diagnostic Log"))
    }

    func testReportAlertPermissionDoesNotOptInDownloads() throws {
        let defaults = makeIsolatedDefaults()
        let device = makeIsolatedDefaults()
        device.set(true, forKey: "xenon.feedback.requestedAlertsFirst")
        XCTAssertFalse(NoticeKind.systemDownload.enabled(in: defaults, device: device))
        defaults.set(true, forKey: NoticeKind.systemDownload.key)
        XCTAssertTrue(NoticeKind.systemDownload.enabled(in: defaults, device: device))
        defaults.set(false, forKey: NoticeKind.systemDownload.key)
        XCTAssertFalse(NoticeKind.systemDownload.enabled(in: defaults, device: device))
    }

    /// A drafted idea, a saved hang to go with it, and an intake whose first send and automatic retry both fail.
    @MainActor
    private struct DraftedIdea {
        private let defaults: UserDefaults
        private let directory: URL
        private let now = Date(timeIntervalSince1970: 1_800_000_000)
        private let diagnostics: FeedbackDiagnosticStore
        let transport = StubTransport([
            (Data(#"{"challenge":"chal-1"}"#.utf8), 200, [:]),
            (Data(#"{"status":"registered"}"#.utf8), 200, [:]),
            (Data(), 500, [:]),
            (Data(), 500, [:]),
            // Only the user's own Retry gets this far.
            (Data(#"{"reportId":"98765432abcdef00","attachments":[]}"#.utf8), 202, [:]),
        ])
        let snapshot = XenonDiagnosticsSnapshot(
            appVersion: "1.0.0", buildNumber: "1", osVersion: "iOS 18.2", deviceModel: "iPhone18,1",
            viewportSummary: "390x844", searchEngineName: "DuckDuckGo", privacy: PrivacySettings(),
            layoutSummary: "Toolbar: Right"
        )

        init(defaults: UserDefaults, directory: URL) {
            self.defaults = defaults
            self.directory = directory
            diagnostics = FeedbackDiagnosticStore(directory: directory.appending(path: "Diagnostics"))
            diagnostics.record([
                FeedbackDiagnosticReport(kind: .hang, start: now.addingTimeInterval(-30).ISO8601Format(),
                                         end: now.ISO8601Format(), build: "42",
                                         frames: ["11111111-1111-4111-8111-111111111111 + 64"]),
            ], now: now)
        }

        /// The store as a launch of the app makes it, from what is saved.
        func launch() throws -> XenonFeedbackStore {
            XenonFeedbackStore(
                endpoint: try XCTUnwrap(FeedbackEndpoint.parse(origin: "https://intake.example.com", appId: "xenon")),
                transport: transport.send, device: StubDeviceAttestation(), defaults: defaults,
                directory: directory.appending(path: "Reports"), diagnosticStore: diagnostics, nowProvider: { now }
            )
        }

        func draft() throws -> XenonFeedbackStore {
            let store = try launch()
            store.open(mode: .general, pageContext: nil)
            store.edit {
                $0.kind = .feature
                $0.toggle(.controlsAndDuo)
                $0.notes = "Add keyboard shortcut for split view."
            }
            XCTAssertTrue(store.canSend)
            return store
        }

        func sendUnanswered() async throws -> XenonFeedbackStore {
            let store = try draft()
            await store.prepareDiagnostics()
            await store.send(snapshot: snapshot)
            return store
        }
    }

    @MainActor
    func testFeedbackDraftSurvivesARestart() throws {
        let defaults = makeIsolatedDefaults()
        let idea = DraftedIdea(defaults: defaults, directory: makeTemporaryDirectory())
        let editor = try idea.draft()
        let saved = try XCTUnwrap(defaults.data(forKey: XenonFeedbackStore.storageKey))
        editor.edit { $0.notes += " Now" }
        editor.edit { $0.notes += "." }
        XCTAssertEqual(defaults.data(forKey: XenonFeedbackStore.storageKey), saved,
                       "Typing must not rewrite the draft on each keystroke")
        let restored = try idea.launch()
        XCTAssertEqual(restored.draft.notes, "Add keyboard shortcut for split view. Now.")
        XCTAssertEqual(restored.draft.reportTitle, "Add keyboard shortcut for split view. Now.")
    }

    @MainActor
    func testAnOlderDraftsTitleStartsItsMessage() throws {
        let defaults = makeIsolatedDefaults()
        let idea = DraftedIdea(defaults: defaults, directory: makeTemporaryDirectory())
        _ = try idea.draft()
        let saved = try XCTUnwrap(defaults.data(forKey: XenonFeedbackStore.storageKey))
        var state = try XCTUnwrap(JSONSerialization.jsonObject(with: saved) as? [String: Any])
        var draft = try XCTUnwrap(state["draft"] as? [String: Any])
        draft["title"] = "Split view"
        state["draft"] = draft
        defaults.set(try JSONSerialization.data(withJSONObject: state), forKey: XenonFeedbackStore.storageKey)

        let restored = try idea.launch()
        XCTAssertEqual(restored.draft.notes, "Split view\nAdd keyboard shortcut for split view.")
        XCTAssertEqual(restored.draft.reportTitle, "Split view")
    }

    @MainActor
    func testUnansweredSendLocksTheReportWithItsDiagnostics() async throws {
        let idea = DraftedIdea(defaults: makeIsolatedDefaults(), directory: makeTemporaryDirectory())
        let store = try await idea.sendUnanswered()
        XCTAssertTrue(store.isLocked)
        XCTAssertNotNil(store.error)
        XCTAssertNil(store.confirmation)
        let locked = try JSONDecoder().decode(FeedbackSubmissionPayload.self, from: XCTUnwrap(store.pendingBody))
        XCTAssertEqual(locked.client.diagnosticReports?.first?.kind, .hang)
        XCTAssertNil(locked.installId)
    }

    @MainActor
    func testRetryAfterARestartSendsTheLockedReportAndConfirmsWithReference() async throws {
        let idea = DraftedIdea(defaults: makeIsolatedDefaults(), directory: makeTemporaryDirectory())
        let sent = try await idea.sendUnanswered()
        let lockedBody = try XCTUnwrap(sent.pendingBody)

        let reloaded = try idea.launch()
        XCTAssertTrue(reloaded.isLocked)
        XCTAssertEqual(reloaded.draft.notes, "Add keyboard shortcut for split view.")
        XCTAssertEqual(reloaded.pendingBody, lockedBody)

        // Retrying sends the exact locked payload and confirms with the 8-char reference.
        await reloaded.send()
        XCTAssertFalse(reloaded.isLocked)
        XCTAssertEqual(reloaded.confirmation?.reference, "98765432")
        XCTAssertEqual(reloaded.draft.notes, "")
        XCTAssertEqual(idea.transport.requests.last?.httpBody, lockedBody)
    }

    func testSanitizeDevLogRedactsURLsAndPreservesTimingEvents() {
        let lifecycle = """
        [  0.001s] tab[abc] BrowserWebView.makeUIView webView.superview=false win=false
        [  0.002s] tab[abc] PageHost.didMoveToWindow win=true
        [  0.003s] tab[abc] PageHost.layoutSubviews frame={{0, 0}, {320, 480}} win=true
        [  0.004s] tab[abc] BrowserWebView.dismantleUIView
        """
        let raw = """
        \(lifecycle)
        [  0.102s] tab[abc] didStartProvisional url=https://secret.example.com/private/path?token=123
        [  0.450s] tab[abc] didFinish url=http://intranet.local/admin theme=rgba(0,0,0,1.00)
        [  0.500s] schemeHandler url=xenon-bundled://xenonbrowser.com/secret,part
        [  0.610s] didStartProvisional url=file:///Users/secret/report
        [  0.700s] didFinish url=data:text/plain,secret%20message
        [  0.800s] postUncover dom={"href":"relative/secret","title":"A \\"quoted\\" secret","ready":"complete"}
        [  0.900s] didFail domain=NSURLErrorDomain code=-1202 msg=The server “secret.example.org” could not be verified.
        [  1.000s] Error connecting to secret.example.net.
        [  1.100s] Error connecting to PageHost.layoutSubviews.secret.example.
        """
        let sanitized = XenonDiagnosticsSnapshot.sanitizeDevLog(raw)
        XCTAssertTrue(sanitized.hasPrefix(lifecycle), sanitized)
        XCTAssertFalse(sanitized.contains("secret"), sanitized)
        XCTAssertTrue(sanitized.contains(#""ready":"complete""#))
        XCTAssertTrue(sanitized.contains("didFail domain=NSURLErrorDomain code=-1202"))
        XCTAssertFalse(sanitized.contains("token=123"))
        XCTAssertFalse(sanitized.contains("intranet.local"))
        XCTAssertTrue(sanitized.contains("url=<redacted-url>"))
        XCTAssertTrue(sanitized.contains("theme=rgba(0,0,0,1.00)"))

        let snapshot = XenonDiagnosticsSnapshot(
            appVersion: "1.0.0",
            buildNumber: "1",
            osVersion: "iOS 18.2",
            deviceModel: "iPhone18,1",
            viewportSummary: "390x844",
            searchEngineName: "DuckDuckGo",
            privacy: PrivacySettings(),
            layoutSummary: "Toolbar: Right",
            devDiagnosticLogTail: raw
        )
        XCTAssertFalse(snapshot.formattedText.contains("secret.example.com"))
        XCTAssertTrue(snapshot.formattedText.contains("<redacted-url>"))
    }

    @MainActor
    func testSwitchingContextClearsStagedImagesAndFilesAndBuildsPrivacySafeGitHubFallback() async throws {
        let defaults = makeIsolatedDefaults()
        let tempDir = makeTemporaryDirectory()

        let store = XenonFeedbackStore(endpoint: nil, defaults: defaults, directory: tempDir)
        let siteA = XenonPageContext(url: URL(string: "https://site-a.example/page?secret=1")!, isPrivate: false)
        store.open(mode: .pageProblem, pageContext: siteA)

        let imgData = try fixtureImage()
        await store.addImage(imgData, format: .jpeg)
        XCTAssertEqual(store.draft.images.count, 1)
        let stagedFile = store.imageURL(for: try XCTUnwrap(store.draft.images.first))
        XCTAssertTrue(FileManager.default.fileExists(atPath: stagedFile.path))
        XCTAssertEqual(try tempDir.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        if TestStorage.recordsProtection {
            XCTAssertEqual(try TestStorage.recordedProtection(stagedFile), .complete)
        }

        // Unconfigured fallback URL respects domain-only sharing (never leaks /page?secret=1).
        store.edit { $0.toggle(.darkPageWrong) }
        let fallback = try XCTUnwrap(store.githubFallbackURL())
        XCTAssertEqual(fallback.host, "github.com")
        XCTAssertEqual(fallback.path, "/xenonbrowser/browser/issues/new")
        XCTAssertTrue(fallback.absoluteString.contains("site-a.example"))
        XCTAssertFalse(fallback.absoluteString.contains("secret=1"))

        // Switching to a Private tab clears images from both the draft and disk.
        let privateTab = XenonPageContext(url: URL(string: "https://private.example/secret")!, isPrivate: true)
        store.open(mode: .pageProblem, pageContext: privateTab)
        XCTAssertTrue(store.draft.images.isEmpty)
        await settle { !FileManager.default.fileExists(atPath: stagedFile.path) }
    }

    /// Noise is the hardest picture to compress.
    private func fixtureImage(width: Int = 8, height: Int = 8, noise: Bool = false) throws -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let alpha: CGImageAlphaInfo = noise ? .noneSkipLast : .premultipliedLast
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: colorSpace, bitmapInfo: alpha.rawValue
        ))
        if noise { arc4random_buf(try XCTUnwrap(ctx.data), width * height * 4) }
        let cgImage = try XCTUnwrap(ctx.makeImage())
        let imgData = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(imgData, UTType.png.identifier as CFString, 1, nil))
        let camera = [kCGImagePropertyExifDictionary: [kCGImagePropertyExifUserComment: "Private"]]
        CGImageDestinationAddImage(dest, cgImage, camera as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))

        return imgData as Data
    }

    @MainActor
    private func attachment(_ image: PreparedFeedbackImage, in store: XenonFeedbackStore) async throws
        -> (size: [Int], comment: String?) {
        let saved = await store.imageData(for: image)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(try XCTUnwrap(saved) as CFData, nil))
        let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any]
        return (try [kCGImagePropertyPixelWidth, kCGImagePropertyPixelHeight].map { try XCTUnwrap(properties[$0] as? Int) },
                exif?[kCGImagePropertyExifUserComment] as? String)
    }

    @MainActor
    func testCrashReviewKeepsSavedFeedbackAndSendsNothing() async throws {
        let defaults = makeIsolatedDefaults()
        let directory = makeTemporaryDirectory()
        let transport = StubTransport([])
        let endpoint = try XCTUnwrap(FeedbackEndpoint.parse(origin: "https://intake.example.org", appId: "xenon"))
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let diagnostics = FeedbackDiagnosticStore(directory: directory)
        let crash = FeedbackDiagnosticReport(kind: .crash, start: now.ISO8601Format(), end: now.ISO8601Format(),
                                             build: "42", frames: ["11111111-1111-4111-8111-111111111111 + 64"])
        diagnostics.record([crash], now: now)
        let store = XenonFeedbackStore(endpoint: endpoint, transport: transport.send, device: StubDeviceAttestation(),
            defaults: defaults, directory: directory, diagnosticStore: diagnostics, nowProvider: { now })
        store.open(mode: .pageProblem, pageContext: XenonPageContext(url: URL(string: "https://secret.example"), isPrivate: false))
        store.edit { $0.notes = "Saved notes" }
        store.flushEdits()
        let saved = try XCTUnwrap(defaults.data(forKey: XenonFeedbackStore.storageKey))
        let review = XenonFeedbackStore(crashReportSharing: store)
        await review.prepareDiagnostics()
        XCTAssertTrue(review.canSend)
        XCTAssertEqual(review.draft.areas, [.crashOrFreeze])
        XCTAssertNil(review.draft.pageContext)
        let snapshot = XenonDiagnosticsSnapshot(appVersion: "1", buildNumber: "42", osVersion: "iOS",
            deviceModel: "iPhone", viewportSummary: "compact", searchEngineName: "Kagi", privacy: PrivacySettings(),
            privacyError: "secret", layoutSummary: "Bottom",
            lastPageError: .classify(domain: "secret", code: 1, localizedDescription: "secret", destination: nil),
            devDiagnosticLogTail: "secret")
        let payload = review.buildPayload(snapshot: snapshot)
        XCTAssertEqual(payload.client.diagnosticReports, [crash])
        XCTAssertEqual(payload.diagnostics, review.diagnosticsPreview(snapshot: snapshot))
        XCTAssertFalse(try XCTUnwrap(payload.diagnostics).contains("secret"))
        XCTAssertFalse(payload.body.contains("Saved notes"))
        let email = await review.supportEmail(snapshot: snapshot)
        let prefix = "Xenon Crash Report - "
        XCTAssertTrue(email.subject.hasPrefix(prefix), email.subject)
        XCTAssertNotNil(UUID(uuidString: String(email.subject.dropFirst(prefix.count))))
        let another = await review.supportEmail(snapshot: snapshot)
        XCTAssertNotEqual(another.subject, email.subject)
        XCTAssertEqual(email.body, review.draft.notes)
        let attachment = String(decoding: try XCTUnwrap(email.diagnostics), as: UTF8.self)
        XCTAssertTrue(attachment.hasPrefix(try XCTUnwrap(payload.diagnostics)))
        XCTAssertTrue(attachment.contains(crash.frames[0]))
        XCTAssertFalse(attachment.contains("secret"))
        review.edit { $0.includeDiagnostics = false }
        XCTAssertNil(review.buildPayload(snapshot: snapshot).client.diagnosticReports)
        XCTAssertEqual(defaults.data(forKey: XenonFeedbackStore.storageKey), saved)
        XCTAssertTrue(transport.requests.isEmpty)
    }

    @MainActor
    func testEmailWithoutDiagnosticsPreservesMultilineFeedbackAndEncodesTheSubject() async throws {
        let defaults = makeIsolatedDefaults()
        let store = XenonFeedbackStore(endpoint: nil, defaults: defaults)
        store.edit {
            $0.notes = "Tabs & Search + More?\nSteps #1 & #2"
            $0.includeDiagnostics = false
        }
        let email = await store.supportEmail(snapshot: nil)
        XCTAssertNil(email.diagnostics)
        XCTAssertEqual(email.subject, "Tabs & Search + More?")
        XCTAssertEqual(email.body, store.draft.notes)
        let url = try XCTUnwrap(email.fallbackURL)
        let parts = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(parts.path, "support@xenonbrowser.com")
        XCTAssertEqual(parts.queryItems, [URLQueryItem(name: "subject", value: email.subject),
                                          URLQueryItem(name: "body", value: email.body)])
    }

    @MainActor
    func testTransportFailureKeepsTheDraftUntilASuccessfulSend() async throws {
        let defaults = makeIsolatedDefaults()
        let directory = makeTemporaryDirectory()
        let endpoint = try XCTUnwrap(FeedbackEndpoint.parse(origin: "https://intake.example.org", appId: "xenon"))
        let transport = StubTransport([
            (Data(#"{"challenge":"fixture"}"#.utf8), 200, [:]),
            (Data(#"{"status":"registered"}"#.utf8), 200, [:]),
            (Data(#"{"reportId":"abcdef1234567890","attachments":[]}"#.utf8), 202, [:])
        ], failures: [.notConnectedToInternet, .serverCertificateUntrusted])
        let store = XenonFeedbackStore(endpoint: endpoint, transport: transport.send, device: StubDeviceAttestation(),
            defaults: defaults, directory: directory, diagnosticStore: FeedbackDiagnosticStore(directory: directory))
        store.open(mode: .general, pageContext: nil)
        store.edit { $0.toggle(.controlsAndDuo); $0.notes = "Keep this report" }
        for _ in 0..<2 {
            await store.send()
            XCTAssertNotNil(store.error)
            XCTAssertEqual(store.draft.notes, "Keep this report")
            XCTAssertNil(store.confirmation)
        }
        await store.send()
        XCTAssertNotNil(store.confirmation)
        XCTAssertEqual(transport.requests.map { $0.url?.scheme }, Array(repeating: "https", count: 5))
    }

    @MainActor
    func testUpgradingSeparatesAnEditablePrivateDraftFromRegularFeedback() async throws {
        let fixture = makeIsolatedDefaults()
        let directory = makeTemporaryDirectory()
        let endpoint = try XCTUnwrap(FeedbackEndpoint.parse(origin: "https://intake.example.org", appId: "xenon"))
        let transport = StubTransport([
            (Data(#"{"challenge":"fixture"}"#.utf8), 200, [:]),
            (Data(#"{"status":"registered"}"#.utf8), 200, [:]),
            (Data(#"{"reportId":"abcdef1234567890","attachments":[]}"#.utf8), 202, [:]),
            (Data(#"{"challenge":"fixture"}"#.utf8), 200, [:]),
            (Data(#"{"reportId":"abcdef1234567891","attachments":[]}"#.utf8), 202, [:])
        ])
        func load() -> XenonFeedbackStore {
            XenonFeedbackStore(endpoint: endpoint, transport: transport.send, device: StubDeviceAttestation(),
                defaults: fixture, directory: directory, diagnosticStore: FeedbackDiagnosticStore(directory: directory))
        }
        let prior = load()
        prior.open(mode: .pageProblem, pageContext: XenonPageContext(url: URL(string: "https://old.example"), isPrivate: true))
        prior.edit { $0.notes = "Unsent private report" }
        await prior.addImage(try fixtureImage())
        let image = try XCTUnwrap(prior.draft.images.first)
        let regular = load()
        XCTAssertTrue(regular.draft.notes.isEmpty)
        regular.open(mode: .general, pageContext: nil)
        regular.edit { $0.notes = "Regular feedback" }
        await regular.send()
        XCTAssertNotNil(regular.confirmation)
        let savedFile = prior.imageURL(for: image)
        let original = try Data(contentsOf: savedFile)
        let next = load()
        let page = try XCTUnwrap(URL(string: "https://new.example/story"))
        let report = XenonFeedbackStore(privateReportFor: page, sharing: next)
        XCTAssertTrue(report.canResumePrivateReport)
        report.resumePrivateReport()
        XCTAssertEqual(report.draft.notes, "Unsent private report")
        XCTAssertEqual(report.draft.images, [image])
        let bytes = await report.imageData(for: image)
        XCTAssertEqual(bytes, original)
        XCTAssertFalse(report.buildPayload(snapshot: nil).body.contains("new.example"))
        await report.send()
        XCTAssertNotNil(report.confirmation)
        await settle { !FileManager.default.fileExists(atPath: savedFile.path) }
        XCTAssertFalse(XenonFeedbackStore(privateReportFor: page, sharing: next).canResumePrivateReport)
    }

    @MainActor
    func testPrivateReportSharesOnlyTheReviewedAddressAndKeepsRetryBytesOffDisk() async throws {
        let defaults = makeIsolatedDefaults()
        let endpoint = try XCTUnwrap(FeedbackEndpoint.parse(origin: "https://intake.example.org", appId: "xenon"))
        let transport = StubTransport([
            (Data(#"{"challenge":"fixture"}"#.utf8), 200, [:]),
            (Data(#"{"status":"registered"}"#.utf8), 200, [:]),
            (Data(), 500, [:]), (Data(), 500, [:]),
            (Data(#"{"reportId":"abcdef1234567890","attachments":[]}"#.utf8), 202, [:])
        ])
        let directory = makeTemporaryDirectory()
        let regular = XenonFeedbackStore(endpoint: endpoint, transport: transport.send,
            device: StubDeviceAttestation(), defaults: defaults, directory: directory,
            diagnosticStore: FeedbackDiagnosticStore(directory: directory))
        regular.edit { $0.notes = "Unsent general feedback" }
        regular.flushEdits()
        let key = XenonFeedbackStore.storageKey
        let saved = try XCTUnwrap(defaults.data(forKey: key))
        let page = try XCTUnwrap(URL(string: "https://user:pass@private.example/story?token=secret#section"))
        let report = XenonFeedbackStore(privateReportFor: page, sharing: regular)
        await report.addImage(try fixtureImage())
        let photo = try XCTUnwrap(report.draft.images.first)
        XCTAssertFalse(FileManager.default.fileExists(atPath: report.imageURL(for: photo).path))
        let prepared = await report.imageData(for: photo)
        XCTAssertEqual(prepared?.count, photo.bytes)
        let replaced = await report.replaceImage(photo, with: try fixtureImage())
        XCTAssertTrue(replaced)
        let edited = try XCTUnwrap(report.draft.images.first)
        XCTAssertNotEqual(photo.id, edited.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: report.imageURL(for: edited).path))
        let original = await report.imageData(for: photo)
        XCTAssertNil(original)
        let updated = await report.imageData(for: edited)
        XCTAssertEqual(updated?.count, edited.bytes)
        report.removeImage(edited.id)
        let removed = await report.imageData(for: edited)
        XCTAssertNil(removed)
        report.edit { $0.notes = "Layout issue"; $0.includeDiagnostics = false }
        XCTAssertEqual(report.privatePageURL?.absoluteString, "https://private.example/story")
        XCTAssertEqual(report.buildPayload(snapshot: nil).body, "Site: https://private.example/story\n\nLayout issue")
        XCTAssertFalse(try XCTUnwrap(report.githubFallbackURL()).absoluteString.contains("private.example"))
        report.includePrivateURL = false
        XCTAssertFalse(report.buildPayload(snapshot: nil).body.contains("private.example"))
        report.includePrivateURL = true
        XCTAssertTrue(report.canSend)
        await report.send()
        let body = try XCTUnwrap(report.pendingBody)
        XCTAssertEqual(defaults.data(forKey: key), saved)
        await report.send()
        XCTAssertNotNil(report.confirmation)
        XCTAssertEqual(transport.requests.last?.httpBody, body)
        XCTAssertEqual(defaults.data(forKey: key), saved)
    }

    @MainActor
    func testSendUsesTriageByDefaultAndOptingOutBlocksIntakeAcrossEdits() async throws {
        let defaults = makeIsolatedDefaults()
        let transport = StubTransport([
            (Data(#"{"challenge":"fixture"}"#.utf8), 200, [:]),
            (Data(#"{"status":"registered"}"#.utf8), 200, [:]),
            (Data(#"{"reportId":"abcdef1234567890","attachments":[]}"#.utf8), 202, [:]),
            (Data(#"{"reportId":"abcdef1234567891","attachments":[]}"#.utf8), 202, [:])
        ])
        let endpoint = try XCTUnwrap(FeedbackEndpoint.parse(origin: "https://intake.example.org", appId: "xenon"))
        let store = XenonFeedbackStore(endpoint: endpoint, transport: transport.send,
            device: StubDeviceAttestation(), defaults: defaults)
        store.edit { $0.notes = "Feedback"; $0.includeDiagnostics = false }
        XCTAssertTrue(store.canSend, "Sending a complete draft needs no extra opt-in")
        XCTAssertTrue(transport.requests.isEmpty)
        store.edit { $0.usesAITriage = false }
        store.edit { $0.includeDiagnostics = true; $0.notes += " edited" }
        XCTAssertFalse(store.canSend)
        await store.send()
        XCTAssertTrue(transport.requests.isEmpty)
        store.edit { $0.usesAITriage = true }
        for message in ["First report", "Second report"] {
            store.open(mode: .general, pageContext: nil)
            XCTAssertNil(store.confirmation, "Reopening after a report must start a new form")
            store.edit { $0.notes = message }
            XCTAssertTrue(store.canSend)
            await store.send()
            XCTAssertNotNil(store.confirmation)
            XCTAssertTrue(store.draft.notes.isEmpty)
        }
        let reports = try transport.requests.filter { $0.url?.lastPathComponent == "feedback" }.map {
            try JSONDecoder().decode(FeedbackSubmissionPayload.self, from: XCTUnwrap($0.httpBody))
        }
        XCTAssertEqual(Set(reports.map(\.requestId)).count, 2)
        XCTAssertTrue(reports.allSatisfy { $0.installId == nil })
    }

    @MainActor private func saveLegacyRequest(_ draft: XenonFeedbackDraft, in defaults: UserDefaults) throws {
        let legacy = FeedbackSubmissionPayload(requestId: draft.requestId, installId: UUID(), kind: draft.reportKind,
            title: draft.reportTitle, body: draft.reportBody, client: FeedbackClientMetadata(deviceModel: "Old"))
        let saved: [String: Any] = [
            "draft": try JSONSerialization.jsonObject(with: JSONEncoder().encode(draft)),
            "pendingBody": legacy.encoded().base64EncodedString(), "refused": false
        ]
        defaults.set(try JSONSerialization.data(withJSONObject: saved), forKey: XenonFeedbackStore.storageKey)
    }

    @MainActor
    func testUpgradePreservesBothPrivateReports() throws {
        let defaults = makeIsolatedDefaults()
        let page = XenonPageContext(url: nil, isPrivate: true)
        let first = XenonFeedbackDraft(mode: .pageProblem, notes: "First", pageContext: page)
        let second = XenonFeedbackDraft(mode: .pageProblem, notes: "Second", pageContext: page)
        try saveLegacyRequest(first, in: defaults)
        let initial = XenonFeedbackStore(endpoint: nil, defaults: defaults)
        let editor = XenonFeedbackStore(privateReportFor: nil, sharing: initial)
        editor.resumePrivateReport()
        XCTAssertEqual(editor.draft.requestId, first.requestId)
        try saveLegacyRequest(second, in: defaults)
        let regular = XenonFeedbackStore(endpoint: nil, defaults: defaults)
        XCTAssertTrue(regular.draft.notes.isEmpty)
        XCTAssertTrue(editor.discardLegacyReport())
        let next = XenonFeedbackStore(privateReportFor: nil, sharing: regular)
        next.resumePrivateReport()
        XCTAssertEqual(next.draft.requestId, second.requestId)
        XCTAssertEqual(next.draft.notes, second.notes)
        XCTAssertNil(next.pendingBody)
        XCTAssertTrue(next.discardLegacyReport())
        XCTAssertFalse(XenonFeedbackStore(privateReportFor: nil, sharing: regular).canResumePrivateReport)
    }

    @MainActor
    func testRestartReclaimsOnlyUnreferencedFeedbackImages() async throws {
        let defaults = makeIsolatedDefaults()
        let directory = makeTemporaryDirectory()
        let photo = try fixtureImage()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let saved = try XCTUnwrap(FeedbackImagePreparer.prepare(photo))
        let recovery = try XCTUnwrap(FeedbackImagePreparer.prepare(photo, format: .png))
        try saved.data.write(to: directory.appending(path: saved.image.fileName))
        try recovery.data.write(to: directory.appending(path: recovery.image.fileName))
        try saveLegacyRequest(XenonFeedbackDraft(images: [recovery.image]), in: defaults)
        defaults.set(defaults.data(forKey: XenonFeedbackStore.storageKey), forKey: "xenon.feedback.privateRecovery.v1")
        let draft = XenonFeedbackDraft(images: [saved.image])
        try saveLegacyRequest(draft, in: defaults)
        // The ordinary draft is editable, so the next real write can witness startup cleanup finishing.
        let bytes = try XCTUnwrap(defaults.data(forKey: XenonFeedbackStore.storageKey))
        var record = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        record["pendingBody"] = nil
        defaults.set(try JSONSerialization.data(withJSONObject: record), forKey: XenonFeedbackStore.storageKey)
        let abandoned = ["\(UUID()).jpg", "\(UUID()).png"]
        for file in abandoned + ["unrelated.png"] { try photo.write(to: directory.appending(path: file)) }
        let store = XenonFeedbackStore(endpoint: nil, defaults: defaults, directory: directory)
        await store.addImage(photo)
        XCTAssertEqual(store.draft.images.count, 2)
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertEqual(Set(files), Set(store.draft.images.map(\.fileName) + [recovery.image.fileName, "unrelated.png"]))
    }

    @MainActor
    func testPhotoBatchKeepsTheFailureVisibleBesideSuccessfulAttachments() async throws {
        let defaults = makeIsolatedDefaults()
        let directory = makeTemporaryDirectory()
        let store = XenonFeedbackStore(endpoint: nil, defaults: defaults, directory: directory)
        let attach = store.imageImporter(format: .jpeg)
        await attach(Data("unreadable".utf8))
        await attach(try fixtureImage())
        XCTAssertEqual(store.draft.images.count, 1)
        XCTAssertNotNil(store.imageError, "The good photo hid the other screenshot’s failure")
    }

    @MainActor
    func testUnavailableAttachmentLeavesTheReportEditableForRetry() async throws {
        let defaults = makeIsolatedDefaults()
        let store = XenonFeedbackStore(endpoint: nil, defaults: defaults)
        for format in [FeedbackImageFormat.jpeg, .png] {
            let attach = store.imageImporter(format: format)
            XCTAssertNil(store.imageError)
            await attach(nil)
            XCTAssertNotNil(store.imageError)
            XCTAssertTrue(store.draft.images.isEmpty)
            XCTAssertTrue(store.edit { $0.notes += "More context" })
        }
    }

    @MainActor
    func testMarkupReplacesOneImageInAFullDraftAndRejectsStaleEdits() async throws {
        let defaults = makeIsolatedDefaults()
        let directory = makeTemporaryDirectory()
        let store = XenonFeedbackStore(endpoint: nil, defaults: defaults, directory: directory)
        let photo = try fixtureImage()
        for format in [FeedbackImageFormat.jpeg, .png, .jpeg] {
            await store.imageImporter(format: format, visibleAreaOnly: { format == .png })(photo)
        }
        let before = store.draft.images
        let screenshot = try XCTUnwrap(before.first { $0.contentType == FeedbackImageFormat.png.rawValue })
        let failed = await store.replaceImage(screenshot, with: Data())
        XCTAssertFalse(failed)
        XCTAssertEqual(store.draft.images, before)
        let saved = await store.replaceImage(screenshot, with: photo)
        XCTAssertTrue(saved)
        let late = await store.replaceImage(screenshot, with: photo)
        XCTAssertFalse(late)
        let restored = XenonFeedbackStore(endpoint: nil, defaults: defaults, directory: directory)
        let images = restored.draft.images
        XCTAssertEqual(images.count, 3)
        XCTAssertEqual(images.first, before.first)
        XCTAssertEqual(images.last, before.last)
        let edited = try XCTUnwrap(images.first { $0.contentType == screenshot.contentType })
        XCTAssertNotEqual(edited.id, screenshot.id)
        let bytes = await restored.imageData(for: edited)
        XCTAssertEqual(bytes?.count, edited.bytes)
        XCTAssertTrue(restored.draft.hasVisibleAreaImage, "The note must follow its screenshot through markup and a relaunch")
        restored.removeImage(edited.id)
        XCTAssertFalse(restored.draft.hasVisibleAreaImage)
    }

    @MainActor
    func testWholePageScreenshotKeepsItsSizeThroughMarkup() async throws {
        let store = XenonFeedbackStore(endpoint: nil, defaults: makeIsolatedDefaults(), directory: makeTemporaryDirectory())
        let page = try fixtureImage(width: 390, height: 8_000)
        await store.imageImporter(format: .png, wholePage: true)(page)
        let screenshot = try XCTUnwrap(store.draft.images.first)
        let attached = try await attachment(screenshot, in: store)
        XCTAssertEqual(attached.size, [390, 8_000])
        XCTAssertNil(attached.comment)
        let replaced = await store.replaceImage(screenshot, with: page)
        XCTAssertTrue(replaced)
        let marked = try await attachment(try XCTUnwrap(store.draft.images.first), in: store)
        XCTAssertEqual(marked.size, [390, 8_000])
        XCTAssertNil(marked.comment)
        await store.imageImporter(format: .png)(page)
        await store.imageImporter(format: .jpeg)(page)
        XCTAssertEqual(store.draft.images.count, 3)
        for image in store.draft.images.dropFirst() {
            let size = try await attachment(image, in: store).size
            XCTAssertEqual(size.last, 2_560, "Current View, photos and shared images keep their limit")
        }
    }

    @MainActor
    func testLargestWholePageScreenshotFitsTheAttachmentLimit() async throws {
        let store = XenonFeedbackStore(endpoint: nil, defaults: makeIsolatedDefaults(), directory: makeTemporaryDirectory())
        let url = try XCTUnwrap(URL(string: "https://example.org"))
        store.open(mode: .pageProblem, pageContext: .init(url: url, isPrivate: false))
        // The tallest capture, at the most pixels one can have.
        let page = try fixtureImage(width: 512, height: 32_768, noise: true)
        await store.imageImporter(format: .png, wholePage: true)(page)
        let screenshot = try XCTUnwrap(store.draft.images.first)
        XCTAssertEqual(screenshot.contentType, FeedbackImageFormat.jpeg.rawValue)
        XCTAssertLessThanOrEqual(screenshot.bytes, FeedbackImagePreparer.maxBytes)
        let size = try await attachment(screenshot, in: store).size
        XCTAssertGreaterThan(try XCTUnwrap(size.last), FeedbackImagePreparer.maxPixelSize)
        XCTAssertFalse(store.draft.canAttachPage(tabURL: url, isPrivate: false), "A JPEG is still the page’s one screenshot")
        let replaced = await store.replaceImage(screenshot, with: try fixtureImage())
        XCTAssertTrue(replaced)
        XCTAssertFalse(store.draft.canAttachPage(tabURL: url, isPrivate: false))
    }

    @MainActor
    func testDiscardRejectsALatePhotoImport() async throws {
        let defaults = makeIsolatedDefaults()
        let directory = makeTemporaryDirectory()
        try saveLegacyRequest(XenonFeedbackDraft(notes: "Pending"), in: defaults)
        let store = XenonFeedbackStore(endpoint: nil, defaults: defaults, directory: directory)
        let finishSelection = store.imageImporter(format: .jpeg)
        XCTAssertTrue(store.discardLegacyReport())
        store.open(mode: .general, pageContext: nil)
        store.edit { $0.notes = "New report" }
        let photo = try fixtureImage()
        await finishSelection(photo)
        XCTAssertTrue(store.draft.images.isEmpty)
        XCTAssertTrue(XenonFeedbackStore(endpoint: nil, defaults: defaults, directory: directory).draft.images.isEmpty)
        await store.imageImporter(format: .jpeg)(photo)
        XCTAssertEqual(store.draft.images.count, 1)
    }

    @MainActor
    func testPrivateRecoveryProtectsAnApprovedRetryAcrossWindows() async throws {
        let defaults = makeIsolatedDefaults()
        let directory = makeTemporaryDirectory()
        let prior = XenonFeedbackStore(endpoint: nil, defaults: defaults, directory: directory)
        prior.open(mode: .pageProblem, pageContext: XenonPageContext(url: nil, isPrivate: true))
        prior.edit { $0.notes = "Saved report" }
        await prior.addImage(try fixtureImage())
        let file = prior.imageURL(for: try XCTUnwrap(prior.draft.images.first))
        try saveLegacyRequest(prior.draft, in: defaults)
        let transport = StubTransport([
            (Data(#"{"challenge":"fixture"}"#.utf8), 200, [:]),
            (Data(#"{"status":"registered"}"#.utf8), 200, [:]),
            (Data(), 500, [:]), (Data(), 500, [:]),
            (Data(#"{"reportId":"abcdef1234567890","attachments":[]}"#.utf8), 202, [:])
        ])
        let endpoint = try XCTUnwrap(FeedbackEndpoint.parse(origin: "https://intake.example.org", appId: "xenon"))
        let source = XenonFeedbackStore(endpoint: endpoint, transport: transport.send,
            device: StubDeviceAttestation(), defaults: defaults, directory: directory)
        let other = XenonFeedbackStore(privateReportFor: nil, sharing: source)
        do {
            let cancelled = XenonFeedbackStore(privateReportFor: nil, sharing: source)
            cancelled.resumePrivateReport()
            cancelled.edit { $0.notes = "Leave this edit in memory" }
        }
        let report = XenonFeedbackStore(privateReportFor: nil, sharing: source)
        report.resumePrivateReport()
        XCTAssertEqual(report.draft.notes, "Saved report")
        report.edit { $0.notes = "Private edit" }
        await report.send()
        let bytes = try XCTUnwrap(report.pendingBody)
        other.resumePrivateReport()
        XCTAssertTrue(other.draft.notes.isEmpty)
        XCTAssertFalse(other.discardLegacyReport())
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        await report.send()
        XCTAssertEqual(report.confirmation?.reference, "abcdef12")
        XCTAssertEqual(transport.requests.last?.httpBody, bytes)
        await settle { !FileManager.default.fileExists(atPath: file.path) }
    }

    @MainActor
    func testLegacyPendingReportRequiresReviewWithOriginalRequestID() async throws {
        let defaults = makeIsolatedDefaults()
        let draft = XenonFeedbackDraft(notes: "Possibly sent", includeDiagnostics: false)
        try saveLegacyRequest(draft, in: defaults)
        let endpoint = try XCTUnwrap(FeedbackEndpoint.parse(origin: "https://intake.example.org", appId: "xenon"))
        let transport = StubTransport([
            (Data(#"{"challenge":"fixture"}"#.utf8), 200, [:]),
            (Data(#"{"status":"registered"}"#.utf8), 200, [:]),
            (Data(), 409, [:])
        ])
        let store = XenonFeedbackStore(endpoint: endpoint, transport: transport.send,
            device: StubDeviceAttestation(), defaults: defaults)
        store.open(mode: .pageProblem, pageContext: nil)
        XCTAssertEqual(store.draft.notes, draft.notes)
        XCTAssertEqual(store.draft.requestId, draft.requestId)
        XCTAssertNil(store.pendingBody)
        XCTAssertTrue(transport.requests.isEmpty)
        let staleWindow = XenonFeedbackStore(endpoint: endpoint, defaults: defaults)
        store.edit { $0.notes += " with an update" }
        staleWindow.discardLegacyReport()
        let reopened = XenonFeedbackStore(endpoint: endpoint, defaults: defaults)
        XCTAssertEqual(reopened.draft.notes, store.draft.notes)
        await store.send()
        let sent = try JSONDecoder().decode(FeedbackSubmissionPayload.self, from: XCTUnwrap(transport.requests.last?.httpBody))
        XCTAssertEqual(sent.requestId, draft.requestId.uuidString.lowercased())
        XCTAssertNil(sent.installId)
        XCTAssertNil(sent.client.deviceModel)
        XCTAssertFalse(store.canSend)
        XCTAssertFalse(XenonFeedbackStore(endpoint: endpoint, defaults: defaults).canSend)
        XCTAssertEqual(store.draft.requestId, draft.requestId)
        store.discardLegacyReport()
        XCTAssertNil(defaults.data(forKey: XenonFeedbackStore.storageKey))
        let page = XenonPageContext(url: URL(string: "https://news.example/"), isPrivate: false)
        staleWindow.open(mode: .pageProblem, pageContext: page)
        XCTAssertEqual(staleWindow.draft.pageContext, page)
        XCTAssertNil(staleWindow.pendingBody)
    }

    @MainActor
    func testReviewedPageFieldsMatchTheSubmittedReport() async throws {
        let page = try XCTUnwrap(URL(string: "https://reader:hunter2@news.example.org/article?q=a%26b&Code=1&state=2"
            + "&token=3&id_token=4&access_token=5&oauth_token=6&error=7&%63ode=8&q=%2B&flag#part"))
        let shared = "https://news.example.org/article?q=a%26b&q=%2B&flag"
        let endpoint = try XCTUnwrap(FeedbackEndpoint.parse(origin: "https://intake.example.org", appId: "xenon"))
        let snapshot = XenonDiagnosticsSnapshot(
            appVersion: "1", buildNumber: "42", osVersion: "iOS", deviceModel: "Fixture",
            viewportSummary: "wide", searchEngineName: "Kagi", privacy: PrivacySettings(), layoutSummary: "Top"
        )
        let cases: [(isPrivate: Bool, sharing: XenonSiteSharingMode?, diagnostics: Bool, expected: String?)] = [
            (false, .domainOnly, true, "news.example.org"),
            (false, nil, false, shared), // The choice is left unchanged.
            (false, .omit, true, nil),
            (true, .omit, false, nil)
        ]
        for (isPrivate, sharing, diagnostics, expected) in cases {
            let defaults = makeIsolatedDefaults()
            let directory = makeTemporaryDirectory()
            let transport = StubTransport([
                (Data(#"{"challenge":"fixture"}"#.utf8), 200, [:]),
                (Data(#"{"status":"registered"}"#.utf8), 200, [:]),
                (try JSONEncoder().encode(FeedbackAcceptedResponse(reportId: "abcdef1234567890", attachments: [
                    FeedbackAdmission(index: 0, status: "accepted", uploadToken: "tok-0")
                ])), 202, [:]),
                (Data(#"{"status":"stored"}"#.utf8), 200, [:])
            ])
            let regular = XenonFeedbackStore(endpoint: endpoint, transport: transport.send,
                device: StubDeviceAttestation(), defaults: defaults, directory: directory,
                diagnosticStore: FeedbackDiagnosticStore(directory: directory.appending(path: "reports")))
            let context = XenonPageContext(url: page, isPrivate: isPrivate)
            let store = isPrivate ? XenonFeedbackStore(privateReportFor: page, sharing: regular) : regular
            if isPrivate { store.includePrivateURL = false }
            else { store.open(mode: .pageProblem, pageContext: context) }
            store.edit {
                if let sharing { $0.siteSharing = sharing }
                $0.includeDiagnostics = diagnostics
                $0.toggle(.darkPageWrong)
                $0.notes = "Keep this note"
            }
            XCTAssertTrue(store.draft.images.isEmpty)
            await store.addImage(try fixtureImage())
            let reviewed = store.draft
            let bytes = await store.imageData(for: try XCTUnwrap(reviewed.images.first))
            let image = try XCTUnwrap(bytes)
            let preview = store.diagnosticsPreview(snapshot: snapshot)
            XCTAssertEqual(context.sharedSiteValue(for: reviewed.siteSharing), expected)
            let email = await store.supportEmail(snapshot: snapshot)
            XCTAssertFalse(email.subject.contains("news.example.org"))
            XCTAssertEqual(email.body, expected == nil ? reviewed.notes : reviewed.reportBody)
            if !isPrivate {
                let reopened = XenonFeedbackStore(endpoint: nil, defaults: defaults, directory: directory)
                reopened.open(mode: .pageProblem, pageContext: context)
                XCTAssertEqual(reopened.draft.siteSharing, sharing ?? .fullURL)
            }
            XCTAssertEqual(preview != nil, diagnostics)
            XCTAssertTrue(transport.requests.isEmpty)
            await store.send(snapshot: snapshot)
            let requests = transport.requests
            XCTAssertTrue(requests.allSatisfy { $0.url?.scheme == "https" })
            XCTAssertEqual(requests.map { $0.url?.lastPathComponent }, ["challenge", "register", "feedback", "0"])
            for request in requests {
                let path = request.url?.path ?? ""
                XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "Xenon", path)
                XCTAssertEqual(request.value(forHTTPHeaderField: "Accept-Language"), "en", path)
                XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"), path)
            }
            let body = try XCTUnwrap(requests.first { $0.url?.lastPathComponent == "feedback" }?.httpBody)
            let report = try JSONDecoder().decode(FeedbackSubmissionPayload.self, from: body)
            let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            XCTAssertNil(wire["installId"])
            if diagnostics {
                XCTAssertEqual(report.client.deviceModel, snapshot.deviceModel)
                XCTAssertEqual(report.client.appVersion, "1 (42)", "The build tells rebuilds of one version apart")
            } else {
                XCTAssertEqual(wire["client"] as? [String: String], ["platform": "ios"])
            }
            XCTAssertEqual(report.title, reviewed.reportTitle)
            XCTAssertEqual(report.body, reviewed.reportBody)
            XCTAssertTrue(report.body.contains("Keep this note"))
            XCTAssertEqual(report.body.contains("news.example.org"), expected != nil)
            XCTAssertEqual(report.body.contains(shared), expected == shared)
            XCTAssertFalse(try XCTUnwrap(String(data: body, encoding: .utf8)).contains("hunter2"))
            XCTAssertEqual(report.diagnostics, preview)
            XCTAssertEqual(report.attachments, reviewed.images.map(\.manifest))
            XCTAssertEqual(requests.last?.httpBody, image)
        }
    }
}

/// The release a test's device has installed, read again by each launch.
final class TestInstall: @unchecked Sendable {
    var release: ReleaseNotes.Installed? { didSet { build = release?.build } }
    /// Set alone for a build whose bundled notes can't be read.
    var build: ReleaseNotes.Build?
    var duringBuild: (@MainActor @Sendable () async -> Void)?

    @MainActor func loadBuild() async -> ReleaseNotes.Build? {
        await duringBuild?()
        return build
    }
}

/// A build from before every fix here.
private func older(_ channel: FeedbackMilestone.Release.Channel) -> ReleaseNotes.Build {
    ReleaseNotes.Build(version: "1.0", number: "1", channel: channel)
}

private func installedRelease(_ channel: FeedbackMilestone.Release.Channel, _ version: String, _ build: String,
                              notes: String = "") throws -> ReleaseNotes.Installed {
    let html = #"<article class="wrap cl-single" data-installed="\#(channel.rawValue):\#(version):\#(build)">\#(notes)</article>"#
    return try XCTUnwrap(ReleaseNotes.Installed.verified(Data(html.utf8), build: .init(version: version, number: build, channel: channel)))
}

extension FeedbackTests {
    @MainActor
    func following(_ responses: [(Data, Int, [String: String])],
                           defaults: UserDefaults? = nil, directory: URL? = nil,
                           publisher: TestPublisher? = nil, alerts: TestAlerts? = nil,
                           deadline: TestDeadline = TestDeadline(), install: TestInstall? = nil,
                           _ exercise: @MainActor (StubTransport, InMemoryFeedbackReceiptStore, @MainActor () async -> XenonFeedbackStore) async throws -> Void) async throws {
        let defaults = defaults ?? makeIsolatedDefaults()
        let directory = directory ?? makeTemporaryDirectory()
        let endpoint = try XCTUnwrap(FeedbackEndpoint.parse(origin: "https://example.invalid", appId: "xenon"))
        let transport = StubTransport(responses)
        let receipts = InMemoryFeedbackReceiptStore()
        try await exercise(transport, receipts) {
            let reports = FeedbackReports(client: FeedbackClient(endpoint: endpoint, transport: transport.send),
                                          publishers: publisher?.pins ?? [:], directory: directory, receipts: receipts,
                                          loadBuild: { await install?.loadBuild() }, loadNotes: { _ in install?.release },
                                          presentable: { alerts?.notice($0) }, alerts: alerts,
                                          timeout: { try await deadline.wait() })
            #if XENON_FEATURE_CONTRIBUTOR
            reports.contributorVault = publisher?.vault
            #endif
            await reports.load()
            return XenonFeedbackStore(endpoint: endpoint, transport: transport.send, device: StubDeviceAttestation(),
                                      defaults: defaults, directory: directory, reports: reports)
        }
    }

    @MainActor
    func testStillHappeningSendsOnlyTheVersionItShowedAndNeverReplacesAReport() async throws {
        let failure = (Data(), 500, [String: String]())
        let snapshot = XenonDiagnosticsSnapshot(
            appVersion: "1.8.0", buildNumber: "3", osVersion: "iOS", deviceModel: "Fixture",
            viewportSummary: "wide", searchEngineName: "Kagi", privacy: PrivacySettings(), layoutSummary: "Top"
        )
        try await following([negotiate] + registration + [accepted, failure, failure]) { transport, _, launch in
            var store = await launch()
            store.open(mode: .pageProblem, pageContext: XenonPageContext(url: URL(string: "https://news.example.org/a?b=1"), isPrivate: false))
            store.edit {
                $0.notes = "The menu is hidden."
                $0.siteSharing = .domainOnly
                $0.includeDiagnostics = false
            }
            let original = store.draft.requestId
            store.followChoice = .once
            await store.send()
            let report = try XCTUnwrap(store.reports?.items.first)
            let sent = transport.requests.count

            store.edit { $0.usesAITriage = false }
            store.open(stillHappening: report)
            XCTAssertFalse(store.draft.usesAITriage, "Keep a choice made before there was anything to send")
            XCTAssertEqual(store.draft.notes, "The menu is hidden.")
            XCTAssertEqual(store.draft.mode, .pageProblem)
            XCTAssertEqual(store.draft.pageContext?.sharedSiteValue(for: store.draft.siteSharing), "news.example.org")
            XCTAssertNotEqual(store.draft.requestId, original)
            store.edit {
                $0.includeDiagnostics = false
                $0.usesAITriage = true
            }

            store = await launch()
            XCTAssertEqual(transport.requests.count, sent, "Opening and closing the sheet sends nothing")
            XCTAssertEqual(store.versionPreview(snapshot: snapshot), "1.8.0 (3)")
            let payload = store.buildPayload(snapshot: snapshot)
            XCTAssertEqual(payload.client, FeedbackClientMetadata(platform: "ios", appVersion: "1.8.0 (3)"))
            XCTAssertNil(payload.diagnostics)

            store.edit { $0.notes = "The menu is still hidden." }
            let unfinished = store.draft
            store.open(stillHappening: report)
            XCTAssertEqual(store.draft, unfinished, "An unfinished report comes first")

            await store.send(snapshot: snapshot)
            let unconfirmed = try XCTUnwrap(store.pendingBody)
            XCTAssertFalse(String(decoding: unconfirmed, as: UTF8.self).contains(original.uuidString.lowercased()))
            store.open(stillHappening: report)
            XCTAssertEqual(store.pendingBody, unconfirmed, "An unconfirmed report comes first")
            XCTAssertEqual(store.versionPreview(snapshot: nil), "1.8.0 (3)")
        }
    }

    @MainActor
    func testStillHappeningNamesOnlyWhatTheReportSaved() async throws {
        let disk = ReportFiles(directory: makeTemporaryDirectory())
        let loopback = XenonPageContext(url: try XCTUnwrap(URL(string: "https://[::1]")), isPrivate: false)
        let titles: [(title: String?, mode: XenonFeedbackMode, page: XenonPageContext?)] = [
            ("General Report", .general, nil), (nil, .general, nil), ("Site Report", .pageProblem, nil),
            ("Start Page", .pageProblem, XenonPageContext(url: nil, isPrivate: false)),
            ("::1", .pageProblem, loopback), ("[::1]", .pageProblem, loopback),
            ("news.example.org", .pageProblem, XenonPageContext(url: URL(string: "https://news.example.org"), isPrivate: false))
        ]
        try await following([], directory: disk.directory) { _, _, launch in
            _ = try disk.writeEarlier(titles.enumerated().map { index, row in
                """
                {"id": "00000000-0000-0000-0000-00000000000\(index)", "reference": "report\(index)", "date": \(800000000 - index),
                 \(row.title.map { #""title": "\#($0)", "# } ?? "") "history": [], "revision": 0}
                """
            }.joined(separator: ","))
            let store = await launch()
            for (index, row) in titles.enumerated() {
                let report = try XCTUnwrap(store.reports?.items.first { $0.reference == "report\(index)" })
                store.open(stillHappening: report)
                XCTAssertEqual(store.draft.mode, row.mode, row.title ?? "Untitled")
                XCTAssertEqual(store.draft.pageContext, row.page, row.title ?? "Untitled")
                XCTAssertEqual(store.draft.notes, "", "A report saved without its message opens empty")
            }
            store.open(mode: .pageProblem, pageContext: store.draft.pageContext)
            XCTAssertFalse(store.draft.isStillHappening, "An emptied report is an ordinary one")
        }
    }

    var negotiate: (Data, Int, [String: String]) { (Data(), 204, ["X-Feedback-Follow": "1"]) }
    var registration: [(Data, Int, [String: String])] {
        [(Data(#"{"challenge":"one"}"#.utf8), 200, [:]), (Data(), 200, [:])]
    }
    var accepted: (Data, Int, [String: String]) {
        (Data(#"{"reportId":"12345678a","follow":"accepted"}"#.utf8), 202, [:])
    }

    @MainActor
    func testFollowOnceResetsAndAlwaysSkipsOnlyOneRegularReport() async throws {
        try await following([negotiate] + registration + [accepted, negotiate, accepted, accepted, accepted, negotiate, accepted]) {
            transport, _, launch in
            let store = await launch()
            XCTAssertEqual(store.followChoice, .never)
            store.followChoice = .once
            store.edit { $0.notes = "One" }
            await store.send()
            XCTAssertEqual(store.followChoice, .never)
            store.followChoice = .always
            store.edit { $0.notes = "Two" }
            await store.send()
            let next = await launch()
            let reports = try XCTUnwrap(next.reports)
            XCTAssertEqual(next.followChoice, .always)
            next.followChoice = .skip
            next.edit { $0.notes = "Skip" }
            await next.send()
            XCTAssertEqual(next.followChoice, .always)
            let temporary = XenonFeedbackStore(privateReportFor: nil, sharing: next)
            temporary.edit { $0.notes = "Private" }
            XCTAssertNil(temporary.reports)
            await temporary.send()
            next.edit { $0.notes = "Three" }
            await next.send()
            await reports.setAlways(false)
            let restored = await launch()
            XCTAssertEqual(restored.followChoice, .never)
            XCTAssertEqual(restored.reports?.items.count, 3)
            let posts = try transport.requests.filter { $0.httpMethod == "POST" && $0.url?.lastPathComponent == "feedback" }.map {
                try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap($0.httpBody)) as? [String: Any])
            }
            XCTAssertEqual(posts.map { $0["follow"] != nil }, [true, true, false, false, true])
            XCTAssertTrue(posts.allSatisfy { $0["installId"] == nil && $0["always"] == nil })
            XCTAssertEqual(Set(posts.compactMap { ($0["follow"] as? [String: Any])?["publicKey"] as? String }).count, 3)
        }
    }

    @MainActor
    func testRetryFreezesFollowAndKeepsPartialConfirmation() async throws {
        let failure = (Data(), 500, [String: String]())
        let partial = Data(#"{"reportId":"abcdef012","follow":"accepted","attachments":[{"index":0,"status":"rejected"}]}"#.utf8)
        try await following([negotiate] + registration + [failure, failure, (partial, 202, [:])]) { transport, _, launch in
            let store = await launch()
            store.edit { $0.notes = "Retry" }
            store.followChoice = .always
            await store.send()
            XCTAssertTrue(store.isLocked)
            let retry = await launch()
            XCTAssertFalse(try XCTUnwrap(retry.reports).always)
            await retry.send()
            XCTAssertEqual(transport.requests[3].httpBody, transport.requests.last?.httpBody)
            XCTAssertEqual(retry.confirmation?.droppedAttachments, 1)
            XCTAssertEqual(retry.reports?.items.first?.reference, "abcdef01")
            XCTAssertTrue(try XCTUnwrap(retry.reports).always)
        }
    }

    @MainActor
    func testFollowCancellationAndUnsupportedServerKeepPreferenceOff() async throws {
        try await following([(Data(), 204, [:])] + registration + [accepted]) { transport, _, launch in
            let store = await launch()
            store.followChoice = .always
            store.open(mode: .general, pageContext: nil)
            XCTAssertEqual(store.followChoice, .never)
            store.edit { $0.notes = "Unsupported" }
            store.followChoice = .always
            await store.send()
            XCTAssertEqual(store.confirmation?.follow, .unsupported)
            XCTAssertFalse(try XCTUnwrap(store.reports).always)
            XCTAssertTrue(try XCTUnwrap(store.reports).items.isEmpty)
            let post = try XCTUnwrap(transport.requests.last?.httpBody)
            XCTAssertNil((try JSONSerialization.jsonObject(with: post) as? [String: Any])?["follow"])
        }
    }
}

extension FeedbackTests {
    @MainActor
    func testLockedReceiptStorageDoesNotSubmitOrOptIn() async throws {
        try await following([]) { transport, vault, launch in
            let store = await launch()
            store.edit { $0.notes = "Never posted" }
            store.followChoice = .always
            vault.unreadable = { _ in true }
            await store.send()
            XCTAssertTrue(transport.requests.isEmpty)
            XCTAssertNil(store.confirmation)
            XCTAssertTrue(store.isEditable)
            XCTAssertFalse(try XCTUnwrap(store.reports).always)
        }
    }

    @MainActor
    func testMutingOneReportSurvivesRestartAndClearsOnlyItsAlerts() async throws {
        let alerts = TestAlerts()
        try await following([negotiate] + registration + [accepted, negotiate, accepted], alerts: alerts) { _, _, launch in
            let store = await launch()
            for message in ["One", "Two"] {
                store.edit { $0.notes = message }
                store.followChoice = .once
                await store.send()
            }
            let reports = try XCTUnwrap(store.reports)
            let first = try XCTUnwrap(reports.items.last)
            let other = try XCTUnwrap(reports.items.first).alertIdentifier + ".attempt"
            alerts.shown = [first.alertIdentifier, first.alertIdentifier + ".attempt", other]
            let muted = await reports.setMuted(true, for: first)
            XCTAssertTrue(muted)
            XCTAssertEqual(alerts.shown, [other], "Muting clears legacy and per-attempt alerts for only this report")
            let restored = await launch()
            let next = try XCTUnwrap(restored.reports)
            XCTAssertEqual(next.items.map(\.isMuted), [false, true])
            let unmuted = await next.setMuted(false, for: first)
            XCTAssertTrue(unmuted)
            XCTAssertEqual(next.items.map(\.isMuted), [false, false])
            XCTAssertEqual(alerts.shown, [other])
        }
    }

    @MainActor
    func testForgetDuringFeedErasesReaderAndRetriesOnlyRevocation() async throws {
        let feed = try bucketPage()
        let revoked = (Data(#"{"status":"revoked"}"#.utf8), 200, [String: String]())
        try await following([negotiate] + registration + [accepted, feed, (Data(), 503, [:]), revoked]) {
            transport, vault, launch in
            let store = await launch()
            store.edit { $0.notes = "Forget this" }
            store.followChoice = .once
            await store.send()
            let reports = try XCTUnwrap(store.reports)
            let item = try XCTUnwrap(reports.items.first)
            transport.duringFeed = {
                let removed = await reports.forget(item)
                XCTAssertTrue(removed)
                XCTAssertTrue(reports.items.isEmpty)
                XCTAssertEqual(vault.accounts.count, 1)
                XCTAssertTrue(vault.accounts.first?.hasPrefix("revoke.") == true)
            }
            await reports.refresh()
            transport.duringFeed = nil
            XCTAssertTrue(reports.items.isEmpty)
            await reports.refresh()
            let relaunched = await launch()
            XCTAssertTrue(try XCTUnwrap(relaunched.reports).items.isEmpty)
            XCTAssertTrue(vault.accounts.isEmpty)
            XCTAssertEqual(transport.requests.suffix(3).map { $0.url?.path },
                           ["/v1/apps/xenon/buckets/p", "/v1/apps/xenon/follow/revoke", "/v1/apps/xenon/follow/revoke"])
            let bodies = transport.requests.suffix(2).map(\.httpBody)
            XCTAssertEqual(bodies[0], bodies[1])
        }
    }

    @MainActor
    func testFollowRefusalAndEditedDraftUseANewRequest() async throws {
        try await following([negotiate] + registration + [(Data(), 400, [:]), negotiate, accepted]) { transport, _, launch in
            let store = await launch()
            store.edit { $0.notes = "Rejected" }
            store.followChoice = .once
            await store.send()
            XCTAssertTrue(store.isEditable)
            XCTAssertTrue(try XCTUnwrap(store.reports).items.isEmpty)
            store.edit { $0.notes = "Updated" }
            await store.send()
            let bodies = try [3, 5].map { try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(transport.requests[$0].httpBody)) as? [String: Any]) }
            XCTAssertNotEqual(bodies[0]["requestId"] as? String, bodies[1]["requestId"] as? String)
            XCTAssertNotEqual((bodies[0]["follow"] as? [String: Any])?["verifier"] as? String,
                              (bodies[1]["follow"] as? [String: Any])?["verifier"] as? String)
            XCTAssertEqual(store.reports?.items.count, 1)
        }
    }
}

extension FeedbackTests {
    @MainActor
    func testOfflineRefreshKeepsBothReportsAndUsesOneAnonymousFeed() async throws {
        let feed = try bucketPage()
        try await following([negotiate] + registration + [accepted, negotiate, accepted, (Data(), 503, [:]), feed]) {
            transport, _, launch in
            let store = await launch()
            for message in ["One", "Two"] {
                store.edit { $0.notes = message }
                store.followChoice = .once
                await store.send()
            }
            let saved = try XCTUnwrap(store.reports).items
            XCTAssertEqual(saved.count, 2)
            let next = await launch()
            let reports = try XCTUnwrap(next.reports)
            await reports.refresh()
            XCTAssertTrue(reports.unavailable)
            await reports.load()
            await reports.setAlways(true)
            XCTAssertTrue(reports.unavailable, "A local preference write cannot establish feed availability")
            XCTAssertEqual(reports.items, saved)
            await reports.refresh()
            XCTAssertFalse(reports.unavailable)
            XCTAssertEqual(reports.items, saved)
            let reads = transport.requests.filter { $0.httpMethod == "GET" }
            let feed = ["https://example.invalid/v1/apps/xenon/buckets", "https://example.invalid/v1/apps/xenon/buckets/p"]
            XCTAssertEqual(reads.map { $0.url?.absoluteString }, feed + feed)
            for request in reads {
                // Nothing that varies by build or device, so headers can't narrow a bucket.
                XCTAssertEqual(request.allHTTPHeaderFields, ["User-Agent": "Xenon", "Accept-Language": "en"])
                XCTAssertNil(request.httpBody)
                XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
                XCTAssertFalse(request.httpShouldHandleCookies)
            }
        }
    }
}

extension FeedbackTests {
    @MainActor
    func testInterruptedNegotiationResumesBeforeFirstPost() async throws {
        let defaults = makeIsolatedDefaults()
        try await following([negotiate, negotiate] + registration + [accepted], defaults: defaults) { transport, _, launch in
            var interrupted: Data?
            transport.duringNegotiation = {
                interrupted = defaults.data(forKey: XenonFeedbackStore.storageKey)
                throw URLError(.cancelled)
            }
            let store = await launch()
            store.edit { $0.notes = "Interrupted" }
            let id = store.draft.requestId
            store.followChoice = .always
            await store.send()
            transport.duringNegotiation = nil
            defaults.set(try XCTUnwrap(interrupted), forKey: XenonFeedbackStore.storageKey)
            let retry = await launch()
            await retry.send()
            XCTAssertEqual(retry.reports?.items.first?.id, id, "Interrupted OPTIONS must not permanently lock the draft")
            XCTAssertTrue(try XCTUnwrap(retry.reports).always)
            XCTAssertFalse(retry.isLocked)
        }
    }

    @MainActor
    func testFollowRetryWithoutProviderCanBeDiscardedLocally() async throws {
        let defaults = makeIsolatedDefaults()
        let directory = makeTemporaryDirectory()
        let failed = (Data(), 500, [String: String]())
        try await following([negotiate] + registration + [failed, failed],
                            defaults: defaults, directory: directory) { transport, _, launch in
            let store = await launch()
            store.edit { $0.notes = "Unknown delivery" }
            store.followChoice = .once
            await store.send()
            let restored = XenonFeedbackStore(endpoint: nil, defaults: defaults, directory: directory)
            XCTAssertTrue(restored.isLocked)
            XCTAssertTrue(restored.discardLegacyReport(), "A disabled provider must not trap the composer")
            let next = await launch()
            XCTAssertTrue(next.isEditable)
            XCTAssertTrue(next.draft.notes.isEmpty)
            XCTAssertEqual(transport.requests.count, 5)
        }
    }

    @MainActor
    func testUnconfirmedReportWithoutFollowingCanBeDiscarded() async throws {
        let defaults = makeIsolatedDefaults()
        let directory = makeTemporaryDirectory()
        let failed = (Data(), 500, [String: String]())
        let photo = try fixtureImage()
        try await following(registration + [failed, failed], defaults: defaults, directory: directory) { _, _, launch in
            let store = await launch()
            store.edit { $0.notes = "Unknown delivery" }
            await store.addImage(photo)
            let file = store.imageURL(for: try XCTUnwrap(store.draft.images.first))
            let id = store.draft.requestId
            await store.send()
            XCTAssertTrue(store.isLocked)
            XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
            XCTAssertTrue(store.discardLegacyReport(), "An unsent report must not trap the composer")
            await settle { !FileManager.default.fileExists(atPath: file.path) }
            for next in [store, await launch()] {
                XCTAssertTrue(next.isEditable)
                XCTAssertFalse(next.draft.hasContent)
                XCTAssertNotEqual(next.draft.requestId, id)
            }
        }
    }

    @MainActor
    func testReportBeingSentCannotBeDiscardedFromAnyWindow() async throws {
        let failed = (Data(), 500, [String: String]())
        for (choice, negotiation) in [(FeedbackFollowChoice.never, []), (.once, [negotiate])] {
            let defaults = makeIsolatedDefaults()
            let directory = makeTemporaryDirectory()
            try await following(negotiation + registration + [failed, failed],
                                defaults: defaults, directory: directory) { transport, _, launch in
                let store = await launch()
                store.edit { $0.notes = "On its way" }
                store.followChoice = choice
                var attempts = 0
                transport.duringReport = {
                    attempts += 1
                    let other = XenonFeedbackStore(endpoint: nil, defaults: defaults, directory: directory, reports: store.reports)
                    XCTAssertTrue(other.isLocked)
                    XCTAssertFalse(other.discardLegacyReport(), "\(choice)")
                    XCTAssertFalse(store.discardLegacyReport(), "\(choice)")
                }
                await store.send()
                XCTAssertGreaterThan(attempts, 0)
                let other = XenonFeedbackStore(endpoint: nil, defaults: defaults, directory: directory, reports: store.reports)
                XCTAssertTrue(other.discardLegacyReport(), "\(choice)")
            }
        }
    }

    @MainActor
    func testRetryAfterReceiptSaveFailureClearsThePreviousConfirmation() async throws {
        let failed = (Data(), 500, [String: String]())
        try await following([negotiate] + registration + [accepted, failed, failed]) { transport, vault, launch in
            let store = await launch()
            store.edit { $0.notes = "Retry receipt" }
            store.followChoice = .once
            vault.unreadable = { $0.hasPrefix("reader.") }
            await store.send()
            XCTAssertTrue(store.receiptUnavailable)
            XCTAssertEqual(store.confirmation?.follow, .accepted)

            vault.unreadable = nil
            var showingConfirmation: [Bool] = []
            transport.duringReport = { showingConfirmation.append(store.confirmation != nil) }
            await store.send()
            XCTAssertEqual(showingConfirmation, [false, false], "The retry must hide the previous confirmation while sending")
            XCTAssertNotNil(store.error)
            XCTAssertNil(store.confirmation, "A failed retry must not show the previous success")
        }
    }

    @MainActor
    func testRetryHoldsTheUnsentReportNoticeInPlace() async throws {
        let failed = (Data(), 500, [String: String]())
        try await following(registration + [failed, failed, failed, failed]) { transport, _, launch in
            let store = await launch()
            store.edit { $0.notes = "Unknown delivery" }
            var shown: [Bool] = []
            transport.duringReport = { shown.append(store.mayHaveArrived && store.error != nil) }
            await store.send()
            XCTAssertEqual(shown, [false, false], "A first send has nothing to warn about yet")
            XCTAssertTrue(store.mayHaveArrived)
            shown = []
            await store.send()
            XCTAssertEqual(shown, [true, true], "The form must not collapse while a retry is on its way")
        }
    }

    @MainActor
    func testInterruptedConfirmationPreservesPartialDeliveryAfterForget() async throws {
        let failed = (Data(), 500, [String: String]())
        try await following([negotiate] + registration + [failed, failed]) { transport, _, launch in
            let store = await launch()
            store.edit { $0.notes = "Partial admission" }
            store.followChoice = .once
            await store.send()
            let reports = try XCTUnwrap(store.reports)
            // Commit acceptance, then stop before the composer removes its locked draft.
            let sent = FeedbackConfirmation(reportId: "12345678abcd", droppedAttachments: 1, follow: .accepted)
            let saved = await reports.confirm(sent, id: store.draft.requestId, date: .now, rememberAt: nil)
            XCTAssertTrue(saved)
            let item = try XCTUnwrap(reports.items.first)
            await transport.forgetLast(item, in: reports)
            let retry = await launch()
            await retry.send()
            XCTAssertEqual(retry.confirmation?.droppedAttachments, 1, "Forget must not erase an outstanding delivery acknowledgement")
            XCTAssertFalse(retry.isLocked)
            XCTAssertFalse(retry.followingConfirmation)
            XCTAssertTrue(try XCTUnwrap(retry.reports).items.isEmpty)
            XCTAssertEqual(transport.requests.count, 6)
        }
    }

    @MainActor
    func testPreferenceFailureDoesNotMasqueradeAsFeedFailure() async throws {
        let directory = makeTemporaryDirectory()
        try await following([], directory: directory) { _, _, launch in
            let store = await launch()
            let reports = try XCTUnwrap(store.reports)
            try? FileManager.default.removeItem(at: directory)
            try Data().write(to: directory)
            await reports.setAlways(true)
            XCTAssertFalse(reports.always)
            XCTAssertTrue(reports.preferenceSaveFailed)
            XCTAssertFalse(reports.unavailable, "Saving preferences and refreshing reports need distinct errors")
        }
    }
}

extension FeedbackTests {
    @MainActor
    func testRevocationKeepsOriginalServiceAfterOriginChange() async throws {
        let directory = makeTemporaryDirectory()
        try await following([negotiate] + registration + [accepted], directory: directory) { transport, vault, launch in
            let store = await launch()
            store.edit { $0.notes = "Original service" }
            store.followChoice = .once
            await store.send()
            let endpoint = try XCTUnwrap(FeedbackEndpoint.parse(origin: "https://second.invalid", appId: "xenon"))
            let next = FeedbackReports(client: FeedbackClient(endpoint: endpoint, transport: transport.send),
                                       publishers: [:], directory: directory,
                                       enrollmentEnabled: false, receipts: vault)
            await next.load()
            XCTAssertFalse(next.canEnroll)
            XCTAssertTrue(next.visible)
            let item = try XCTUnwrap(next.items.first)
            await transport.forgetLast(item, in: next)
            XCTAssertTrue(vault.accounts.isEmpty)
            XCTAssertEqual(transport.requests.last?.url?.absoluteString, "https://example.invalid/v1/apps/xenon/follow/revoke")
        }
    }
}

extension FeedbackTests {
    @MainActor
    func testFollowedMessageIsLocalAndRemovedOnForget() async throws {
        let disk = ReportFiles(directory: makeTemporaryDirectory())
        try await following([negotiate] + registration + [accepted], directory: disk.directory) { transport, _, launch in
            let store = await launch()
            let address = try XCTUnwrap(URL(string: "https://sensitive.example/checkout?item=1"))
            store.open(mode: .pageProblem, pageContext: XenonPageContext(url: address, isPrivate: false))
            store.edit {
                $0.notes = "The button is hidden.\nAfter rotating the phone."
                $0.siteSharing = .fullURL
            }
            store.followChoice = .once
            await store.send()
            let restored = await launch()
            let reports = try XCTUnwrap(restored.reports)
            let item = try XCTUnwrap(reports.items.first)
            XCTAssertEqual(item.title, "sensitive.example")
            XCTAssertEqual(item.message, "The button is hidden.\nAfter rotating the phone.")
            let saved = try disk.contents()
            XCTAssertTrue(saved.contains("button is hidden"))
            XCTAssertFalse(saved.contains("checkout"))
            XCTAssertFalse(saved.contains("item=1"))
            await transport.forgetLast(item, in: reports)
            let forgotten = try disk.contents()
            XCTAssertFalse(forgotten.contains("button is hidden"))
            XCTAssertFalse(forgotten.contains("sensitive.example"))
        }
    }

    func testEarlierReportLabelsNeverInferASiteFromTheMessage() throws {
        for (title, expected) in [("Feature Request", "General Report"), ("Tabs & Overview · Bug Report", "General Report"),
                                  ("Reader", "Site Report"), (nil, "Saved Report")] {
            var row: [String: Any] = ["id": UUID().uuidString, "date": 0, "reference": "abcdefgh",
                                      "message": "See private.example", "history": [], "revision": 0]
            row["title"] = title
            let item = try JSONDecoder().decode(FollowedReport.self, from: JSONSerialization.data(withJSONObject: row))
            XCTAssertEqual(item.displayTitle, expected)
        }
    }

    @MainActor
    func testFollowedTitlesRespectTheSubmittedSiteChoice() async throws {
        try await following([negotiate] + registration + [accepted, negotiate, accepted, negotiate, accepted, negotiate, accepted]) {
            _, _, launch in
            let store = await launch()
            let url = try XCTUnwrap(URL(string: "https://shop.example/orders/123?token=hidden"))
            for sharing in [XenonSiteSharingMode.domainOnly, .omit] {
                store.open(mode: .pageProblem, pageContext: XenonPageContext(url: url, isPrivate: false))
                store.edit {
                    $0.siteSharing = sharing
                    $0.toggle(.readerBroken)
                }
                store.followChoice = .once
                await store.send()
            }
            store.open(mode: .pageProblem, pageContext: XenonPageContext(url: nil, isPrivate: false))
            store.edit { $0.notes = "Start page issue" }
            store.followChoice = .once
            await store.send()
            store.open(mode: .general, pageContext: nil)
            store.edit {
                $0.notes = "Idea"
                $0.kind = .feature
                $0.toggle(.tabsAndOverview)
            }
            store.followChoice = .once
            await store.send()
            let restored = await launch()
            XCTAssertEqual(restored.reports?.items.map(\.displayTitle),
                           ["General Report", "Start Page", "Site Report", "shop.example"])
        }
    }

    @MainActor
    func testTimelinePreservesObservationDatesAcrossRollingHistory() async throws {
        try await following([negotiate] + registration + [accepted]) { _, _, launch in
            let store = await launch()
            store.edit { $0.notes = "Timeline" }
            store.followChoice = .once
            await store.send()
            var item = try XCTUnwrap(store.reports?.items.first)
            let events = try JSONDecoder().decode([FeedbackMilestone].self, from: Data("""
                [{"stage":"accepted","channels":[]},{"stage":"ticketCreated","channels":[]},
                 {"stage":"inProgress","channels":[]},{"stage":"fixReady","channels":[]}]
                """.utf8))
            let first = item.date.addingTimeInterval(60)
            let second = first.addingTimeInterval(60)
            item.observe(Array(events.prefix(3)), at: first)
            item.observe(Array(events.dropFirst()), at: second)
            XCTAssertEqual(item.observedDates, [first, first, second])
        }
    }
}

extension FeedbackTests {
    @MainActor
    func testInstalledFixRequiresOneEntryInTheVerifiedBuildAndChannel() async throws {
        try await following([negotiate] + registration + [accepted]) { _, _, launch in
            let store = await launch()
            store.edit { $0.notes = "Restore tabs" }
            store.followChoice = .once
            await store.send()
            var item = try XCTUnwrap(store.reports?.items.first)
            let anchor = "note-0123456789abcdef0123456789abcdef"
            let event = try JSONDecoder().decode(FeedbackMilestone.self, from: Data("""
                {"stage":"available","channels":[
                  {"channel":"store","version":"2.0","build":"2","note":"\(anchor)"},
                  {"channel":"testflight","version":"2.0","build":"3","note":"\(anchor)"}]}
                """.utf8))
            item.observe([event], at: .now)
            func page(_ channel: String, _ build: String, copies: Int = 1) throws -> ReleaseNotes.Installed {
                try installedRelease(XCTUnwrap(.init(rawValue: channel)), "2.0", build,
                                     notes: String(repeating: #"<li id="\#(anchor)">Restore tabs.</li>"#, count: copies))
            }
            XCTAssertNil(try page("testflight", "2").fix(for: item))
            XCTAssertNil(try page("store", "3").fix(for: item))
            XCTAssertNil(try page("store", "2", copies: 0).fix(for: item))
            XCTAssertNil(try page("testflight", "3", copies: 2).fix(for: item))
            XCTAssertEqual(try page("store", "2").fix(for: item), anchor)
            let rebuilt = try page("testflight", "3")
            XCTAssertEqual(rebuilt.fix(for: item), anchor)
            item.observe([], at: .now)
            XCTAssertNil(rebuilt.fix(for: item))
        }
    }

    @MainActor
    func testReportAlertsOnlyUseNewMilestonesForThisChannel() async throws {
        try await following([negotiate] + registration + [accepted]) { _, _, launch in
            let store = await launch()
            store.edit { $0.notes = "Private details" }
            store.followChoice = .once
            await store.send()
            var item = try XCTUnwrap(store.reports?.items.first)
            let events = try JSONDecoder().decode([FeedbackMilestone].self, from: Data("""
                [{"stage":"confirmedExisting","channels":[]},{"stage":"inProgress","channels":[]},
                 {"stage":"fixReady","channels":[]},{"stage":"available","channels":[
                    {"channel":"testflight","version":"2.0","build":"1","note":"note-0123456789abcdef0123456789abcdef"}]}]
                """.utf8))
            item.observe(events, at: .now)
            let defaults = makeIsolatedDefaults()
            XCTAssertNil(item.alert(in: defaults, on: older(.store)))
            defaults.set(true, forKey: NoticeKind.reportAlertsKey)
            XCTAssertEqual(item.alert(in: defaults, on: older(.store))?.notice.key, ReportNotice.issue.key)
            XCTAssertEqual(item.alert(in: defaults, on: older(.store))?.body, "Your report matches an existing issue.")
            XCTAssertEqual(item.alert(in: defaults, on: older(.testflight))?.body,
                           "A fix for an issue you reported is in Xenon 2.0. Update to get it.")
            defaults.set(true, forKey: ReportNotice.started.key)
            XCTAssertEqual(item.alert(in: defaults, on: older(.store))?.notice, .started)
            // A saved choice for the retired Fix Ready alert never revives it.
            defaults.set(true, forKey: "xenon.feedback.notice.ready")
            XCTAssertEqual(item.alert(in: defaults, on: older(.store))?.notice, .started)
            var storeOnly = item
            storeOnly.observe([try JSONDecoder().decode(FeedbackMilestone.self, from: Data("""
                {"stage":"available","channels":[
                  {"channel":"store","version":"1.9.0","build":"7","note":"note-0123456789abcdef0123456789abcdef"}]}
                """.utf8))], at: .now)
            XCTAssertNil(storeOnly.alert(in: defaults, on: older(.testflight)), "TestFlight never alerts for an App Store build")
            XCTAssertEqual(storeOnly.alert(in: defaults, on: older(.store))?.body,
                           "A fix for an issue you reported is in Xenon 1.9.0. Update to get it.")
            var corrected = item
            corrected.observe([events[3], try JSONDecoder().decode(FeedbackMilestone.self, from: Data(
                #"{"stage":"accepted","channels":[]}"#.utf8))], at: .now)
            XCTAssertNil(corrected.alert(in: defaults, on: older(.testflight)),
                           "A withdrawn build must not generate an available alert")
            var restored = try JSONDecoder().decode(FollowedReport.self, from: JSONEncoder().encode(item))
            restored.observe([], at: .now)
            restored.observe(events, at: .now)
            XCTAssertNil(restored.alert(in: defaults, on: older(.testflight)), "A correction cannot re-alert across launches")
        }
    }

    /// The notes never take part, so a background refresh words the alert before they load.
    @MainActor
    func testFixAlertAsksWhetherItStillHappensOnceTheDeviceHasTheFix() async throws {
        try await following([negotiate] + registration + [accepted]) { _, _, launch in
            let store = await launch()
            store.edit { $0.notes = "Private details" }
            store.followChoice = .once
            await store.send()
            let defaults = makeIsolatedDefaults()
            defaults.set(true, forKey: NoticeKind.reportAlertsKey)
            let update = "A fix for an issue you reported is in Xenon 2.0. Update to get it."
            let question = "Your version of Xenon should already have the fix for an issue you reported. Still happening?"
            for note in [#", "note": "note-0123456789abcdef0123456789abcdef""#, ""] {
                var item = try XCTUnwrap(store.reports?.items.first)
                item.observe([try JSONDecoder().decode(FeedbackMilestone.self, from: Data("""
                    {"stage": "available", "channels": [{"channel": "testflight", "version": "2.0", "build": "3"\(note)}]}
                    """.utf8))], at: .now)
                for (version, number, body) in [("1.9", "9", update), ("2.0", "2", update), ("2.0", "3", question), ("2.1", "1", question)] {
                    let running = ReleaseNotes.Build(version: version, number: number, channel: .testflight)
                    XCTAssertEqual(item.alert(in: defaults, on: running)?.body, body, "\(version) (\(number))\(note)")
                }
            }
        }
    }

    @MainActor
    func testClosedReportsAlertOncePerReasonAndNeverAfterReopening() async throws {
        try await following([negotiate] + registration + [accepted]) { _, _, launch in
            let store = await launch()
            store.edit { $0.notes = "Private details" }
            store.followChoice = .once
            await store.send()
            let item = try XCTUnwrap(store.reports?.items.first)
            let defaults = makeIsolatedDefaults()
            defaults.set(true, forKey: NoticeKind.reportAlertsKey)
            func stage(_ json: String) throws -> FeedbackMilestone {
                try JSONDecoder().decode(FeedbackMilestone.self, from: Data(json.utf8))
            }
            func closed(_ reason: String) throws -> FeedbackMilestone {
                try stage(#"{"stage":"closedWithoutFix","reason":"\#(reason)","channels":[]}"#)
            }
            for (reason, body) in [("cannot_reproduce", "We couldn’t reproduce an issue you reported."),
                                   ("out_of_scope", "An issue you reported is outside what Xenon will change."),
                                   ("no_action", "An issue you reported was closed without a change.")] {
                var report = item
                report.observe([try closed(reason)], at: .now)
                XCTAssertEqual(report.alert(in: defaults, on: older(.store))?.notice, .closed)
                XCTAssertEqual(report.alert(in: defaults, on: older(.store))?.body, body)
            }
            var superseded = item
            superseded.observe([try closed("no_action"), try stage(#"{"stage":"inProgress","channels":[]}"#)], at: .now)
            XCTAssertNil(superseded.alert(in: defaults, on: older(.store)), "A reopened report never alerts as closed")
            defaults.set(true, forKey: ReportNotice.started.key)
            var report = item
            report.observe([try stage(#"{"stage":"fixReady","channels":[]}"#)], at: .now)
            XCTAssertNil(report.alert(in: defaults, on: older(.store)), "A merged fix is a status, not an alert")
            report.observe([try closed("no_action")], at: .now)
            XCTAssertEqual(report.alert(in: defaults, on: older(.store))?.notice, .closed)
            report.observe([try stage(#"{"stage":"inProgress","channels":[]}"#)], at: .now)
            XCTAssertEqual(report.alert(in: defaults, on: older(.store))?.notice, .started)
            report.observe([try closed("out_of_scope")], at: .now)
            XCTAssertNil(report.alert(in: defaults, on: older(.store)), "A reclosed report never alerts again")
            report.observe([try stage(#"{"stage":"inProgress","channels":[]}"#)], at: .now)
            XCTAssertNil(report.alert(in: defaults, on: older(.store)), "A reopened report never alerts again")
        }
    }

    @MainActor
    func testResolvedReportsAlertOnceUnderTheFixAvailableChoice() async throws {
        try await following([negotiate] + registration + [accepted]) { _, _, launch in
            let store = await launch()
            store.edit { $0.notes = "Private details" }
            store.followChoice = .once
            await store.send()
            let item = try XCTUnwrap(store.reports?.items.first)
            let defaults = makeIsolatedDefaults()
            defaults.set(true, forKey: NoticeKind.reportAlertsKey)
            func observe(_ stages: String..., in report: inout FollowedReport) throws {
                report.observe(try stages.map { try JSONDecoder().decode(FeedbackMilestone.self, from: Data(
                    #"{"stage":"\#($0)","channels":[]}"#.utf8)) }, at: .now)
            }
            var report = item
            try observe("resolved", in: &report)
            for channel in [FeedbackMilestone.Release.Channel.testflight, .store] {
                XCTAssertEqual(report.alert(in: defaults, on: older(channel))?.body,
                               "An issue you reported is resolved. No app update is needed.")
            }
            defaults.set(false, forKey: ReportNotice.available.key)
            XCTAssertNil(report.alert(in: defaults, on: older(.store)), "Fix Available covers a report that needed no update")
            defaults.set(true, forKey: ReportNotice.available.key)
            try observe("resolved", "inProgress", in: &report)
            XCTAssertNil(report.alert(in: defaults, on: older(.store)), "A reopened report never alerts as resolved")
            try observe("inProgress", in: &report)
            try observe("resolved", in: &report)
            XCTAssertNil(report.alert(in: defaults, on: older(.store)), "A report resolved again never alerts again")
        }
    }

    @MainActor
    func testRefreshReadsOnlyFollowedBucketsAndTheirSetFollowsForget() async throws {
        try await following([negotiate] + registration + [accepted, negotiate, accepted, negotiate, accepted]) {
            transport, _, launch in
            let store = await launch()
            for message in ["One", "Two", "Three"] {
                store.edit { $0.notes = message }
                store.followChoice = .once
                await store.send()
            }
            let reports = try XCTUnwrap(store.reports)
            XCTAssertEqual(reports.buckets(), [""], "The empty prefix covers a follow until a feed read learns its bucket")
            // The leading bits of SHA-256 over each receipt's raw public key, as feedback-feed.md defines.
            let buckets = try follows(transport).map { request -> String in
                let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
                var key = try XCTUnwrap((body["follow"] as? [String: Any])?["publicKey"] as? String)
                    .replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
                key += String(repeating: "=", count: (4 - key.count % 4) % 4)
                let digest = Array(SHA256.hash(data: try XCTUnwrap(Data(base64Encoded: key))))
                return String((0..<6).map { digest[$0 / 8] & (0x80 >> ($0 % 8)) == 0 ? "0" : "1" })
            }
            let fetched = Set(buckets).sorted()
            try transport.serveBuckets(Set(buckets))
            await reports.refresh()
            XCTAssertFalse(reports.unavailable)
            let paths = transport.requests.filter { $0.httpMethod == "GET" }.map { $0.url?.path ?? "" }
            XCTAssertEqual(paths.first, "/v1/apps/xenon/buckets")
            XCTAssertEqual(paths.dropFirst().sorted(), fetched.map { "/v1/apps/xenon/buckets/p" + $0 })
            XCTAssertEqual(reports.buckets(), Set(buckets))
            let forgotten = try XCTUnwrap(reports.items.first)
            transport.append([(Data(#"{"status":"revoked"}"#.utf8), 200, [:])])
            _ = await reports.forget(forgotten)
            XCTAssertEqual(reports.buckets(), Set(buckets.prefix(2)), "Forget drops the report's bucket")
            await reports.refresh() // Join the revocation before reopening the same archive.
            let reopened = await launch()
            XCTAssertEqual(reopened.reports?.buckets(), Set(buckets.prefix(2)))
        }
    }

    func testRelaySendsEachBucketChangeAtOnceAndNeverARequestWithoutBuckets() async throws {
        let transport = StubTransport(Array(repeating: (Data(), 204, [:]), count: 4))
        let relay = try XCTUnwrap(FeedbackRelay(origin: XCTUnwrap(URL(string: "https://relay.invalid")), app: "dev.example",
                                                environment: "sandbox", entitlement: "development", receipts: InMemoryFeedbackReceiptStore(),
                                                transport: transport.send))
        let token = Data(repeating: 4, count: 32)
        await relay.sync(token: token)
        XCTAssertTrue(transport.requests.isEmpty, "Reports that haven't loaded send nothing")
        for buckets in [["", "01"], ["0"], ["0", "1"], nil] as [Set<String>?] {
            await relay.sync(token: token, buckets: buckets)
        }
        let sent = try transport.requests.map { request -> [String] in
            XCTAssertEqual(request.allHTTPHeaderFields?["User-Agent"], "Xenon")
            XCTAssertEqual(request.allHTTPHeaderFields?["Accept-Language"], "en")
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
            return try XCTUnwrap(body["prefixes"] as? [String])
        }
        XCTAssertEqual(transport.requests.map { $0.url?.path }, ["/v1/register"] + Array(repeating: "/v1/refresh", count: 3))
        XCTAssertEqual(sent, [[""], ["0"], ["0", "1"], ["0", "1"]])
        let wide = Set((0..<20).map { String($0, radix: 2).leftPadded(to: 5) })
        let widened = FeedbackRelay.prefixes(wide)
        XCTAssertLessThanOrEqual(widened.count, 16)
        XCTAssertTrue(wide.allSatisfy { bucket in widened.contains { bucket.hasPrefix($0) } }, "Wider buckets still wake every follow")
    }

    /// A refresh on a locked device can change the buckets while the relay's capability is unreadable.
    func testLockedBucketChangeKeepsTheRegistrationUntilUnlock() async throws {
        let transport = StubTransport(Array(repeating: (Data(), 204, [:]), count: 2))
        let vault = InMemoryFeedbackReceiptStore()
        let relay = try XCTUnwrap(FeedbackRelay(origin: XCTUnwrap(URL(string: "https://relay.invalid")), app: "dev.example",
                                                environment: "production", entitlement: "production", receipts: vault,
                                                transport: transport.send))
        let token = Data(repeating: 4, count: 32)
        await relay.sync(token: token, buckets: ["0"])
        vault.unreadable = { _ in true }
        await relay.sync(token: token, buckets: ["1"])
        await relay.sync(token: nil)
        XCTAssertEqual(transport.requests.count, 1, "A locked change sends nothing, neither a registration nor its removal")
        vault.unreadable = nil
        await relay.sync(token: token, buckets: ["1"])
        XCTAssertEqual(transport.requests.map { $0.url?.path }, ["/v1/register", "/v1/refresh"])
        XCTAssertEqual(Set(transport.requests.map { $0.allHTTPHeaderFields?["Authorization"] }).count, 1, "The capability is kept")
        XCTAssertEqual(vault.accounts.count, 1)
    }

    func testFailedRelayRegistrationRetriesRegisterUntilAccepted() async throws {
        let vault = InMemoryFeedbackReceiptStore()
        let transport = StubTransport([503, 429, 201, 204].map { (Data(), $0, [:]) }, failures: [.timedOut])
        let relay = try XCTUnwrap(FeedbackRelay(origin: XCTUnwrap(URL(string: "https://relay.invalid")), app: "dev.example",
                                                environment: "sandbox", entitlement: "development", receipts: vault,
                                                transport: transport.send))
        let token = Data(repeating: 4, count: 32)
        for failure in ["timeout", "503", "429"] {
            await relay.sync(token: token, buckets: ["0"])
            XCTAssertTrue(vault.accounts.isEmpty, "Registration left a saved capability after \(failure)")
        }
        await relay.sync(token: token)
        XCTAssertEqual(vault.accounts.count, 1)
        await relay.sync(token: token)
        XCTAssertEqual(transport.requests.map { $0.url?.path },
                       ["/v1/register", "/v1/register", "/v1/register", "/v1/register", "/v1/refresh"])
        // A lost reply may hide a successful registration. Only the original capability can reclaim that token.
        XCTAssertEqual(Set(transport.requests.compactMap { $0.value(forHTTPHeaderField: "Authorization") }).count, 1)
    }

    func testRelayRenewsChangedTokenRecoversExpiryAndRevokesWithoutReportData() async throws {
        let receipts = InMemoryFeedbackReceiptStore()
        let transport = StubTransport([204, 204, 403, 204, 503, 204].map { (Data(), $0, [:]) })
        let origin = try XCTUnwrap(URL(string: "https://relay.invalid"))
        let relay = try XCTUnwrap(FeedbackRelay(origin: origin, app: "dev.example", environment: "sandbox",
                                                entitlement: "development", receipts: receipts, transport: transport.send))
        XCTAssertNil(FeedbackRelay(origin: origin, app: "dev.example", environment: "production", entitlement: "development"))
        XCTAssertNil(FeedbackRelay(origin: origin, app: "dev.example", environment: "sandbox", entitlement: nil))
        await relay.sync(token: Data(repeating: 1, count: 32), buckets: ["01"])
        await relay.sync(token: Data(repeating: 2, count: 32))
        await relay.sync(token: Data(repeating: 2, count: 32))
        await relay.sync(token: nil)
        XCTAssertEqual(receipts.accounts.count, 1, "Keep the capability for offline unsubscribe")
        await relay.sync(token: nil)
        XCTAssertTrue(receipts.accounts.isEmpty)
        let requests = transport.requests
        XCTAssertEqual(requests.map { $0.url?.path }, ["/v1/register", "/v1/refresh", "/v1/refresh",
                                                       "/v1/register", "/v1/unsubscribe", "/v1/unsubscribe"])
        let capability = try XCTUnwrap(requests.first?.value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(capability.count, 71)
        for (index, request) in requests.enumerated() {
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), capability)
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertFalse(request.httpShouldHandleCookies)
            var expected: [String: AnyHashable] = ["app": "dev.example", "environment": "sandbox"]
            if index < 4 {
                expected["token"] = String(repeating: index == 0 ? "01" : "02", count: 32)
                expected["prefixes"] = ["01"]
            }
            XCTAssertEqual(try JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: AnyHashable], expected)
        }
    }
}

extension FeedbackTests {
    @MainActor
    func testReportBackgroundWakeSharesRefreshAndCanExpireIndependently() async throws {
        guard #available(iOS 26, macOS 26, *) else { throw XCTSkip("Requires Task.immediate") }
        let page = try bucketPage()
        try await following([negotiate] + registration + [accepted, page, page]) { transport, _, launch in
            let store = await launch()
            store.edit { $0.notes = "A sample" }
            store.followChoice = .once
            await store.send()
            let reports = try XCTUnwrap(store.reports)
            _ = await reports.backgroundRefresh(silent: true, pushAllowed: false)
            XCTAssertEqual(transport.requests.filter(\.isBucketPage).count, 0)
            let foreground = Task.immediate { await reports.refresh() }
            let background = Task.immediate {
                await reports.backgroundRefresh(silent: false, pushAllowed: false)
            }
            let silent = Task.immediate {
                await reports.backgroundRefresh(silent: true, pushAllowed: true)
            }
            background.cancel()
            _ = await (background.value, foreground.value, silent.value)
            XCTAssertFalse(reports.refreshing)
            XCTAssertEqual(transport.requests.filter(\.isBucketPage).count, 1)
            let reopened = await launch()
            await reopened.reports?.refresh()
            XCTAssertEqual(transport.requests.filter(\.isBucketPage).count, 2)
        }
    }

    @MainActor
    func testReportPushFollowsReportAlertsUntilTurnedOffOrNothingIsFollowed() async throws {
        let defaults = makeIsolatedDefaults()
        let transport = StubTransport(Array(repeating: (Data(), 204, [:]), count: 6))
        let relay = try XCTUnwrap(FeedbackRelay(origin: XCTUnwrap(URL(string: "https://relay.invalid")),
                                                app: "dev.example", environment: "production", entitlement: "production",
                                                receipts: InMemoryFeedbackReceiptStore(), transport: transport.send))
        var registered = false
        func reconcile(_ authorized: Bool = true, token: Data? = nil, buckets: Set<String>? = ["1"]) async {
            await relay.reconcile(in: defaults, authorized: authorized, token: token, buckets: buckets,
                                  register: { registered = true }, unregister: { registered = false })
        }
        defaults.set(true, forKey: NoticeKind.systemDownload.key)
        await reconcile()
        XCTAssertFalse(registered, "Download alerts never register for push")
        defaults.set(true, forKey: ReportNotice.started.key)
        XCTAssertTrue(ReportNotice.started.enabled(in: defaults))
        XCTAssertFalse(ReportNotice.wantsPush(in: defaults), "Choosing a milestone must not enable report alerts")
        defaults.set(true, forKey: NoticeKind.reportAlertsKey)
        defaults.set(false, forKey: ReportNotice.started.key)
        XCTAssertFalse(ReportNotice.started.enabled(in: defaults))
        XCTAssertTrue(ReportNotice.wantsPush(in: defaults), "Opting out of one milestone must leave the master choice alone")
        await reconcile(false)
        XCTAssertFalse(registered)
        await reconcile()
        XCTAssertTrue(registered, "Report alerts bring push with them")
        let token = Data(repeating: 7, count: 32)
        await reconcile(token: token)
        await reconcile(false, token: token)
        XCTAssertFalse(registered)
        await reconcile(token: token)
        await reconcile(token: token, buckets: [])
        await reconcile(token: token)
        defaults.set(false, forKey: ReportNotice.pushKey)
        await reconcile(token: token)
        XCTAssertFalse(registered)
        XCTAssertEqual(transport.requests.map { $0.url?.path },
                       Array(repeating: ["/v1/register", "/v1/unsubscribe"], count: 3).flatMap { $0 })
        XCTAssertTrue(defaults.bool(forKey: NoticeKind.systemDownload.key))
    }
}

/// Seals feed envelopes with a pinned publisher, as the intake service does.
struct TestPublisher {
    #if XENON_FEATURE_CONTRIBUTOR
    var vault: ContributorVault?
    #endif
    let key = P256.KeyAgreement.PrivateKey()
    static let fix = ["channel": "testflight", "version": "1.10.0", "build": "9",
                      "note": "note-0123456789abcdef0123456789abcdef"]
    static let storeFix = fix.merging(["channel": "store", "build": "12"]) { $1 }
    var pins: [String: Data] { ["test": key.publicKey.x963Representation] }

    /// `available` is a fix on TestFlight, `store` one on the App Store and `available+store` one on both.
    static func events(_ stages: [String]) -> [[String: Any]] {
        let fixes = ["available": [fix], "store": [storeFix], "available+store": [fix, storeFix]]
        return stages.map {
            ["stage": fixes[$0] == nil ? $0 : "available", "channels": fixes[$0] ?? []]
                .merging($0 == "closedWithoutFix" ? ["reason": "no_action"] : [:]) { a, _ in a } as [String: Any]
        }
    }

    /// One feed page with a snapshot of `stages` for each followed request.
    func page(_ generation: UInt32, _ stages: [String], for requests: [URLRequest],
              award: ((Data) throws -> String)? = nil) throws -> (Data, Int, [String: String]) {
        let envelopes = try requests.compactMap { request -> [String: Any]? in
            guard let body = request.httpBody,
                  let follow = (try JSONSerialization.jsonObject(with: body) as? [String: Any])?["follow"] as? [String: Any],
                  let encoded = follow["publicKey"] as? String else { return nil }
            var base64 = encoded.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
            let recipient = try XCTUnwrap(Data(base64Encoded: base64))
            var sender = try HPKE.Sender(recipientKey: P256.KeyAgreement.PublicKey(x963Representation: recipient),
                                         ciphersuite: .P256_SHA256_AES_GCM_256,
                                         info: Data("feedback-update/v1\nxenon\ntest".utf8), authenticatedBy: key)
            var payload: [String: Any] = [
                "expiresAt": Int64(Date.now.addingTimeInterval(3600).timeIntervalSince1970 * 1000),
                "events": Self.events(stages)
            ]
            payload["contributor"] = try award?(recipient)
            let snapshot = try JSONSerialization.data(withJSONObject: payload)
            var message = try JSONSerialization.data(withJSONObject: ["revision": generation, "payload": snapshot.base64EncodedString()])
            message.append(Data(repeating: 32, count: 3056 - message.count))
            return ["version": 1, "keyId": "test", "enc": sender.encapsulatedKey.base64EncodedString(),
                    "ciphertext": try sender.seal(message).base64EncodedString()]
        }
        return try bucketPage(envelopes)
    }
}

/// A notification center whose next add or lookup can be held, like a slow system call.
@MainActor
final class TestAlerts: ReportAlertCenter {
    enum Step { case add, lookup }
    var shown: [String] = []
    private(set) var added: [String] = []
    private(set) var removed: [[String]] = []
    // An accepted attempt ends with its lookup. Nothing suspends after it.
    private(set) var lookups = 0
    var refuses = false
    private var hold: (step: Step, act: () -> Void)?
    private var held: CheckedContinuation<Void, Never>?

    /// Holds the next call at `step` until `release()`, and runs `act` from inside the held call. A test that waited
    /// for the call to arrive instead timed how soon a loaded runner scheduled the refresh, and released too early.
    func hold(_ step: Step, then act: @escaping () -> Void) { hold = (step, act) }

    private func pause(at step: Step) async {
        guard let hold, hold.step == step else { return }
        self.hold = nil
        await withCheckedContinuation {
            held = $0
            hold.act()
        }
    }

    private(set) var bodies: [String] = []

    func add(_ identifier: String, body: String) async -> Bool {
        added.append(identifier)
        bodies.append(body)
        await pause(at: .add)
        if refuses { return false }
        shown.append(identifier)
        return true
    }

    var sentence = "A new issue was created from your report."
    func notice(_ item: FollowedReport) -> String? { sentence }

    func release() {
        held?.resume()
        held = nil
    }

    func identifiers() async -> [String] {
        await pause(at: .lookup)
        lookups += 1
        return shown
    }

    func remove(_ identifiers: [String]) {
        removed.append(identifiers)
        shown.removeAll(where: identifiers.contains)
    }
}

/// A report archive's files. No test host locks its storage, so `lock` withholds what a locked device
/// would, judged by the protection class each file was really written with.
struct ReportFiles {
    let directory: URL

    var history: URL { directory.appending(path: "history.json") }
    var text: URL { directory.appending(path: "text.json") }

    private func files() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).filter { $0.pathExtension == "json" }
    }

    /// The recorded class, or the one the file's format calls for where the host can't tell them apart.
    func protection(_ file: URL) throws -> FileProtectionType? {
        if TestStorage.recordsProtection { return try TestStorage.recordedProtection(file) }
        let separate = try String(contentsOf: file, encoding: .utf8).contains("separateText")
        return separate ? .completeUntilFirstUserAuthentication : .complete
    }

    func lock(beforeFirstUnlock: Bool = false) throws {
        let withheld = try files().filter { try beforeFirstUnlock || protection($0) == .complete }
        XCTAssertFalse(withheld.isEmpty, "Locking must withhold something")
        for file in withheld { try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path) }
    }

    func unlock() throws {
        for file in try files() { try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path) }
    }

    /// Everything that can be read now.
    func contents() throws -> String {
        try files().filter { FileManager.default.isReadableFile(atPath: $0.path) }
            .map { try String(contentsOf: $0, encoding: .utf8) }.joined(separator: "\n")
    }

    /// An archive as Xenon saved it before the text had its own file.
    func writeEarlier(_ rows: String) throws -> Data {
        let data = Data("""
            {"acknowledgement": {"id": "00000000-0000-0000-0000-00000000000A", "reference": "aaaa1111", "droppedAttachments": 1},
             "origin": "https://example.invalid", "items": [\(rows)],
             "shownFixes": ["note-0123456789abcdef0123456789abcdef"], "revoking": ["00000000-0000-0000-0000-00000000000F"],
             "buckets": ["00000000-0000-0000-0000-00000000000A", "1a"], "always": true, "preferenceRevision": 3, "sequence": 9}
            """.utf8)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: history, options: [.atomic, .completeFileProtection])
        return data
    }

    static let alerting = """
        {"id": "00000000-0000-0000-0000-00000000000A", "reference": "aaaa1111", "date": 800000000, "title": "sensitive.example",
         "message": "The button is hidden.", "droppedAttachments": 1, "observedDates": [null, 800000100], "revision": 4,
         "unviewed": true, "seenNotices": ["issue"], "pendingNotices": ["available.testflight"],
         "history": [{"stage": "ticketCreated", "channels": []},
                     {"stage": "available", "channels": [{"channel": "testflight", "version": "1.8.0", "build": "2",
                                                          "note": "note-0123456789abcdef0123456789abcdef"}]}]}
        """
    static let muted = """
        {"id": "00000000-0000-0000-0000-00000000000B", "reference": "bbbb2222", "date": 700000000, "title": "General Report",
         "message": "An idea.", "history": [], "revision": 1, "muted": true}
        """
    static let untitled = """
        {"id": "00000000-0000-0000-0000-00000000000C", "reference": "cccc3333", "date": 600000000, "history": [], "revision": 0}
        """
}

/// The refresh deadline expires only when the test fires it.
final class TestDeadline: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: CheckedContinuation<Void, Error>?
    // A deadline fired before its pass started waiting still expires it.
    private var fired = false
    private var cancelled = false
    var wasCancelled: Bool { lock.withLock { cancelled } }
    var isWaiting: Bool { lock.withLock { pending != nil } }

    func wait() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let early = lock.withLock { () -> Result<Void, Error>? in
                    if Task.isCancelled {
                        fired = false
                        return .failure(CancellationError())
                    }
                    if fired {
                        fired = false
                        return .success(())
                    }
                    pending = continuation
                    return nil
                }
                if let early { continuation.resume(with: early) }
            }
        } onCancel: {
            take()?.resume(throwing: CancellationError())
        }
    }

    private func take() -> CheckedContinuation<Void, Error>? {
        lock.withLock {
            cancelled = true
            defer { pending = nil }
            return pending
        }
    }

    func fire() {
        let waiting = lock.withLock { () -> CheckedContinuation<Void, Error>? in
            defer { pending = nil }
            if pending == nil { fired = true }
            return pending
        }
        waiting?.resume()
    }
}

extension FeedbackTests {
    @MainActor
    func settle(_ condition: @MainActor () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        // The shared 15 s ceiling of underHostCeiling. A deadline hop leaves the main actor, so no yield count bounds it.
        let ceiling = ContinuousClock.now.advanced(by: .seconds(15))
        while !condition() {
            guard ContinuousClock.now < ceiling else {
                return XCTFail("Host load: the awaited state never arrived within 15 s", file: file, line: line)
            }
            await Task.yield()
        }
    }

    var follows: (StubTransport) -> [URLRequest] {
        { $0.requests.filter { $0.httpMethod == "POST" && $0.url?.lastPathComponent == "feedback" } }
    }

    @MainActor
    func testPartialReaderFailureStillDeliversCommittedAlertsOnce() async throws {
        let publisher = TestPublisher()
        let alerts = TestAlerts()
        try await following([negotiate] + registration + [accepted, negotiate, accepted],
                            publisher: publisher, alerts: alerts) { transport, vault, launch in
            let store = await launch()
            for message in ["Readable", "Locked"] {
                store.edit { $0.notes = message }
                store.followChoice = .once
                await store.send()
            }
            let reports = try XCTUnwrap(store.reports)
            let (locked, readable) = try (XCTUnwrap(reports.items.first), XCTUnwrap(reports.items.last))
            let page = try publisher.page(1, ["accepted", "ticketCreated"], for: follows(transport))
            transport.append([page, page])
            vault.unreadable = { $0.hasPrefix("reader.") && $0.hasSuffix(locked.id.uuidString) }
            let changed = await reports.backgroundRefresh(silent: false, pushAllowed: false)
            XCTAssertTrue(changed, "A committed match is new data even when another reader is unavailable")
            XCTAssertTrue(reports.unavailable, "The unreadable report keeps the saved-status warning")
            XCTAssertEqual(reports.items.first { $0.id == readable.id }?.history.last?.stage, .ticketCreated)
            XCTAssertEqual(alerts.added.compactMap(FollowedReport.id(forAlert:)), [readable.id])
            let again = await reports.refresh()
            XCTAssertFalse(again)
            XCTAssertTrue(reports.unavailable)
            XCTAssertEqual(alerts.added.count, 1, "A consumed alert is delivered once")
        }
    }

    @MainActor
    func testOnlyAnUnansweredFeedTurnsTheDeadlineIntoAWarning() async throws {
        let publisher = TestPublisher()
        let alerts = TestAlerts()
        let deadline = TestDeadline()
        let empty = try bucketPage()
        try await following([negotiate] + registration + [accepted, empty, empty], publisher: publisher,
                            alerts: alerts, deadline: deadline) { transport, _, launch in
            let store = await launch()
            store.edit { $0.notes = "Slow" }
            store.followChoice = .once
            await store.send()
            let reports = try XCTUnwrap(store.reports)
            let item = try XCTUnwrap(reports.items.first)

            var caller: Task<Bool, Never>?
            transport.duringFeed = { caller?.cancel() }
            caller = Task { await reports.refresh() }
            let cancelled = await caller?.value
            XCTAssertEqual(cancelled, false)
            XCTAssertFalse(reports.unavailable, "Cancelling a caller is not a feed failure")

            transport.duringFeed = {
                deadline.fire()
                await self.settle { !reports.refreshing }
            }
            let expired = await reports.refresh()
            XCTAssertFalse(expired)
            XCTAssertTrue(reports.unavailable, "A feed that misses the deadline shows the saved status")

            transport.duringFeed = nil
            transport.append([try publisher.page(1, ["ticketCreated"], for: follows(transport))])
            let changed = await reports.refresh()
            XCTAssertTrue(changed)
            XCTAssertFalse(reports.unavailable, "An answered feed clears the warning")
            XCTAssertEqual(alerts.shown.compactMap(FollowedReport.id(forAlert:)), [item.id])
        }
    }

    @MainActor
    func testBackgroundRefreshWaitsForConsumedAlertPastDeadline() async throws {
        let publisher = TestPublisher()
        let alerts = TestAlerts()
        let deadline = TestDeadline()
        try await following([negotiate] + registration + [accepted], publisher: publisher,
                            alerts: alerts, deadline: deadline) { transport, _, launch in
            let store = await launch()
            store.edit { $0.notes = "Slow alert" }
            store.followChoice = .once
            await store.send()
            let reports = try XCTUnwrap(store.reports)
            let item = try XCTUnwrap(reports.items.first)
            transport.append([try publisher.page(1, ["ticketCreated"], for: follows(transport))])

            alerts.hold(.add) {
                deadline.fire()
                Task {
                    await self.settle { deadline.wasCancelled || !reports.refreshing }
                    XCTAssertTrue(alerts.shown.isEmpty)
                    XCTAssertTrue(reports.refreshing, "The background wake ended before the notification center accepted the alert")
                    alerts.release()
                }
            }
            let changed = await reports.backgroundRefresh(silent: true, pushAllowed: true)
            XCTAssertTrue(changed)
            XCTAssertFalse(reports.unavailable, "A slow presentation is not a feed failure")
            XCTAssertEqual(alerts.shown.compactMap(FollowedReport.id(forAlert:)), [item.id],
                           "A slow but current presentation keeps its alert")
            await settle { alerts.lookups == 1 }
        }
    }

    @MainActor
    func testSeveralReportsWithNewsShareOneAlertThatMutedReportsNeverJoin() async throws {
        let publisher = TestPublisher()
        let alerts = TestAlerts()
        try await following([negotiate] + registration + [accepted, negotiate, accepted, negotiate, accepted],
                            publisher: publisher, alerts: alerts) { transport, _, launch in
            let store = await launch()
            for notes in ["One", "Two", "Three"] {
                store.edit { $0.notes = notes }
                store.followChoice = .once
                await store.send()
            }
            let reports = try XCTUnwrap(store.reports)
            XCTAssertEqual(reports.items.count, 3)
            let muted = await reports.setMuted(true, for: reports.items[0])
            XCTAssertTrue(muted)

            transport.append([try publisher.page(1, ["ticketCreated"], for: follows(transport))])
            await reports.refresh()
            XCTAssertEqual(alerts.bodies, ["2 reports you follow have updates."], "A muted report never counts")
            let bundle = try XCTUnwrap(alerts.added.first)
            XCTAssertTrue(bundle.hasPrefix(FollowedReport.bundleAlertPrefix))
            XCTAssertNil(FollowedReport.id(forAlert: bundle))

            transport.append([try publisher.page(2, ["ticketCreated"], for: follows(transport))])
            await reports.refresh()
            XCTAssertEqual(alerts.added.count, 1, "Bundled reports count as seen")

            let second = await reports.setMuted(true, for: reports.items[1])
            XCTAssertTrue(second)
            XCTAssertFalse(alerts.shown.contains(bundle), "Muting a bundled report clears the bundle")
            transport.append([try publisher.page(3, ["ticketCreated", "inProgress"], for: follows(transport))])
            await reports.refresh()
            XCTAssertEqual(alerts.bodies.last, alerts.sentence, "One report with news keeps its own sentence")
            XCTAssertEqual(alerts.added.last.flatMap(FollowedReport.id(forAlert:)), reports.items[2].id)
        }
    }

    @MainActor
    func testNewMilestoneMarksAReportUntilItIsOpened() async throws {
        let publisher = TestPublisher()
        try await following([negotiate] + registration + [accepted], publisher: publisher) { transport, _, launch in
            let store = await launch()
            store.edit { $0.notes = "Followed" }
            store.followChoice = .once
            await store.send()
            let reports = try XCTUnwrap(store.reports)
            XCTAssertFalse(reports.items[0].hasUpdate, "Sending a report is not news")

            transport.append([try publisher.page(1, ["ticketCreated"], for: follows(transport))])
            await reports.refresh()
            XCTAssertTrue(reports.items[0].hasUpdate)
            await reports.markViewed(reports.items[0])
            XCTAssertFalse(reports.items[0].hasUpdate, "Opening the report clears its mark")

            transport.append([try publisher.page(1, ["ticketCreated"], for: follows(transport))])
            await reports.refresh()
            XCTAssertFalse(reports.items[0].hasUpdate, "A replayed feed is not news")
            transport.append([try publisher.page(2, ["ticketCreated", "inProgress"], for: follows(transport))])
            await reports.refresh()
            XCTAssertTrue(reports.items[0].hasUpdate)
        }
    }

    @MainActor
    func testMarkingSeveralReportsReadKeepsAnUpdateThatArrivedSince() async throws {
        let publisher = TestPublisher()
        let install = TestInstall()
        install.release = try installedRelease(.testflight, "1.10.0", "9")
        try await following([negotiate] + registration + [accepted, negotiate, accepted, negotiate, accepted],
                            publisher: publisher, install: install) { transport, _, launch in
            let store = await launch()
            for notes in ["Fixed", "Resolved", "Open"] {
                store.edit { $0.notes = notes }
                store.followChoice = .once
                await store.send()
            }
            let reports = try XCTUnwrap(store.reports)
            let muted = await reports.setMuted(true, for: reports.items[0])
            XCTAssertTrue(muted)
            // Reports are listed newest first and requests are sent oldest first.
            let sent = follows(transport)
            XCTAssertEqual(sent.count, 3)
            for (request, stages) in zip(sent, [["available"], ["resolved"], ["ticketCreated"]]) {
                transport.append([try publisher.page(1, stages, for: [request])])
                await reports.refresh()
            }
            let shown = reports.items
            XCTAssertEqual(shown.map(\.hasUpdate), [true, true, true])
            transport.append([try publisher.page(2, ["ticketCreated", "inProgress"], for: [sent[2]])])
            await reports.refresh()
            let latest = reports.items

            let marked = await reports.markViewed(shown)
            XCTAssertTrue(marked)
            XCTAssertEqual(reports.active.map(\.message), ["Open"], "An installed fix and a resolved issue need nothing more")
            XCTAssertEqual(reports.active.map(\.hasUpdate), [true], "The list being marked did not show this update")

            let again = await reports.markViewed(shown)
            XCTAssertFalse(again, "Nothing was cleared, so nothing confirms it")

            await reports.markViewed(reports.items)
            let relaunched = await launch()
            let saved = try XCTUnwrap(relaunched.reports)
            XCTAssertEqual(saved.items.map(\.hasUpdate), [false, false, false])
            XCTAssertEqual(saved.archived.map(\.message), ["Resolved", "Fixed"])
            XCTAssertEqual(saved.items.map(\.message), latest.map(\.message))
            XCTAssertEqual(saved.items.map(\.history), latest.map(\.history))
            XCTAssertEqual(saved.items.map(\.isMuted), [true, false, false])
        }
    }

    @MainActor
    func testLoadedArchiveCanMuteWithoutReopeningHistory() async throws {
        let disk = ReportFiles(directory: makeTemporaryDirectory())
        try await following([], directory: disk.directory) { _, _, launch in
            _ = try disk.writeEarlier(ReportFiles.alerting)
            let store = await launch()
            let reports = try XCTUnwrap(store.reports)
            let item = try XCTUnwrap(reports.items.first)
            XCTAssertFalse(item.isMuted)
            // Deny reads of the existing file while still allowing atomic replacement.
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: disk.history.path)
            let muted = await reports.setMuted(true, for: item)
            try disk.unlock()
            XCTAssertTrue(muted, "A loaded archive should not need a second history read")
            let relaunched = await launch()
            XCTAssertEqual(relaunched.reports?.items.first?.isMuted, true)
        }
    }

    @MainActor
    func testReportsStayMarkedWhenReadingThemCannotBeSaved() async throws {
        let disk = ReportFiles(directory: makeTemporaryDirectory())
        try await following([], directory: disk.directory) { _, _, launch in
            let second = ReportFiles.muted.replacing(#""revision": 1"#, with: #""revision": 1, "unviewed": true"#)
            _ = try disk.writeEarlier([ReportFiles.alerting, second].joined(separator: ","))
            let store = await launch()
            let reports = try XCTUnwrap(store.reports)
            XCTAssertEqual(reports.items.map(\.hasUpdate), [true, true])
            XCTAssertFalse(reports.unavailable)

            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: disk.directory.path)
            let marked = await reports.markViewed(reports.items)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: disk.directory.path)
            XCTAssertFalse(marked)
            XCTAssertEqual(reports.items.map(\.hasUpdate), [true, true])
            XCTAssertTrue(reports.unavailable)
        }
    }

    /// A report's 90 days start at the final status this installation shows, however old the report is.
    /// A fix that is only on the other channel is not final here.
    @MainActor
    func testBucketsStayRegisteredUntilNinetyDaysAfterAReportIsResolved() async throws {
        let publisher = TestPublisher()
        let install = TestInstall()
        install.build = older(.store)
        try await following([negotiate] + registration + [accepted], publisher: publisher, install: install) { transport, _, launch in
            let store = await launch()
            store.edit { $0.notes = "Followed" }
            store.followChoice = .once
            await store.send()
            let reports = try XCTUnwrap(store.reports)
            let snapshots = [(["inProgress"], true), (["inProgress", "available"], true),
                             (["inProgress", "available", "available+store"], false), (["inProgress", "resolved"], false)]
            for (generation, (stages, registered)) in snapshots.enumerated() {
                transport.append([try publisher.page(UInt32(generation + 1), stages, for: follows(transport))])
                await reports.refresh()
                XCTAssertEqual(reports.items[0].history.count, stages.count)
                XCTAssertEqual(reports.buckets(now: .now.addingTimeInterval(89 * 86_400)), [""], "\(stages)")
                XCTAssertEqual(reports.buckets(now: .now.addingTimeInterval(91 * 86_400)), registered ? [""] : [], "\(stages)")
            }
            let sent = reports.items[0].date
            func day(_ days: Double) -> Date { sent.addingTimeInterval(days * 86_400) }
            func events(_ stages: String...) throws -> [FeedbackMilestone] {
                try JSONDecoder().decode([FeedbackMilestone].self,
                                         from: JSONSerialization.data(withJSONObject: TestPublisher.events(stages)))
            }
            let finals: [(String, FeedbackMilestone.Release.Channel?)] = [
                ("available", .testflight), ("store", .store), ("closedWithoutFix", .store), ("resolved", .store), ("resolved", nil)
            ]
            for (final, channel) in finals {
                var item = reports.items[0]
                item.observe(try events("inProgress"), at: day(1))
                XCTAssertFalse(item.expired(at: day(400), on: channel), "An open report never expires")
                item.observe(try events("inProgress", final), at: day(200))
                item.observe(try events("inProgress", final, final), at: day(250))
                XCTAssertFalse(item.expired(at: day(289), on: channel), final)
                XCTAssertTrue(item.expired(at: day(291), on: channel), "\(final): the same status does not start over")
                item.observe(try events("inProgress", final, final, "inProgress"), at: day(280))
                XCTAssertFalse(item.expired(at: day(400), on: channel), "A reopened report stops expiring")
            }
            let elsewhere: [(String, FeedbackMilestone.Release.Channel)] = [("available", .store), ("store", .testflight)]
            for (fix, channel) in elsewhere {
                var item = reports.items[0]
                item.observe(try events("inProgress", fix), at: day(1))
                XCTAssertFalse(item.expired(at: day(400), on: channel), "\(channel) still waits for the fix")
                item.observe(try events("inProgress", fix, "available+store"), at: day(200))
                XCTAssertFalse(item.expired(at: day(289), on: channel), "\(channel) counts from its own build")
                XCTAssertTrue(item.expired(at: day(291), on: channel), "\(channel)")
                XCTAssertFalse(item.expired(at: day(400), on: nil), "An unknown channel has no fix yet")
            }
        }
    }

    @MainActor
    func testResolvedReportArchivesOnceOpenedAndReturnsWhenReopened() async throws {
        let publisher = TestPublisher()
        try await following([negotiate] + registration + [accepted], publisher: publisher) { transport, _, launch in
            let store = await launch()
            store.edit { $0.notes = "Followed" }
            store.followChoice = .once
            await store.send()
            let reports = try XCTUnwrap(store.reports)
            transport.append([try publisher.page(1, ["ticketCreated"], for: follows(transport))])
            await reports.refresh()
            let opened = reports.items[0]
            transport.append([try publisher.page(2, ["ticketCreated", "resolved"], for: follows(transport))])
            await reports.refresh()
            await reports.markViewed(opened)
            XCTAssertEqual(reports.active.map(\.hasUpdate), [true], "Opening an earlier update leaves the newer one unread")
            await reports.markViewed(reports.items[0])
            XCTAssertEqual(reports.archived.count, 1)
            XCTAssertFalse(reports.hasFix(for: reports.items[0]), "No version to ask about")
            let restarted = await launch()
            XCTAssertEqual(restarted.reports?.archived.count, 1)
            transport.append([try publisher.page(3, ["ticketCreated", "resolved", "inProgress"], for: follows(transport))])
            await reports.refresh()
            await reports.markViewed(reports.items[0])
            XCTAssertEqual(reports.active.count, 1, "A later milestone reopens the report")
        }
    }

    /// Nobody can install a build from the other channel, so its fix reads as merged here.
    @MainActor
    func testStatusFollowsOnlyTheInstalledChannel() async throws {
        let publisher = TestPublisher()
        let install = TestInstall()
        install.release = try installedRelease(.store, "2.0.0", "99")
        try await following([negotiate] + registration + [accepted], publisher: publisher, install: install) { transport, _, launch in
            let store = await launch()
            store.edit { $0.notes = "Followed" }
            store.followChoice = .once
            await store.send()
            let reports = try XCTUnwrap(store.reports)
            @MainActor func stages(_ reports: FeedbackReports) -> [FeedbackMilestone.Stage] {
                reports.timeline(of: reports.items[0]).map(\.status.stage)
            }
            transport.append([try publisher.page(1, ["inProgress", "fixReady"], for: follows(transport))])
            await reports.refresh()
            await reports.markViewed(reports.items[0])
            transport.append([try publisher.page(2, ["inProgress", "fixReady", "available"], for: follows(transport))])
            await reports.refresh()
            XCTAssertEqual(reports.status(of: reports.items[0])?.stage, .fixReady)
            XCTAssertNil(reports.status(of: reports.items[0])?.release)
            XCTAssertEqual(stages(reports), [.inProgress, .fixReady], "The same status is listed once")
            XCTAssertFalse(reports.items[0].hasUpdate, "Nothing changed for this channel")
            XCTAssertTrue(reports.archived.isEmpty)

            transport.append([try publisher.page(3, ["inProgress", "fixReady", "available", "available+store"], for: follows(transport))])
            await reports.refresh()
            XCTAssertEqual(reports.status(of: reports.items[0])?.release?.build, "12")
            XCTAssertEqual(stages(reports), [.inProgress, .fixReady, .available])
            XCTAssertTrue(reports.items[0].hasUpdate)
            await reports.markViewed(reports.items[0])
            XCTAssertEqual(reports.archived.count, 1)

            install.release = try installedRelease(.testflight, "1.10.0", "9")
            let beta = await launch()
            XCTAssertEqual(beta.reports.map(stages), [.inProgress, .fixReady, .available], "The App Store build adds no second line")
            XCTAssertEqual(beta.reports.flatMap { $0.status(of: $0.items[0]) }?.release?.build, "9")
        }
    }

    @MainActor
    func testInstalledVersionArchivesAReportOnceItsFixIsOpened() async throws {
        let publisher = TestPublisher()
        let install = TestInstall()
        try await following([negotiate] + registration + [accepted], publisher: publisher, install: install) { transport, _, launch in
            let store = await launch()
            store.edit { $0.notes = "Followed" }
            store.followChoice = .once
            await store.send()
            install.release = try installedRelease(.testflight, "1.10.0", "9")
            var reports = try XCTUnwrap(store.reports)
            transport.append([try publisher.page(1, ["inProgress", "available"], for: follows(transport))])
            await reports.refresh()
            XCTAssertEqual(reports.active.count, 1, "An unopened update stays in the main list")
            install.build = older(.testflight)
            let beforeUpdating = await launch()
            XCTAssertEqual(beforeUpdating.reports?.hasFix(for: reports.items[0]), false, "Ask only once the update is installed")
            await reports.markViewed(reports.items[0])

            let installs: [(channel: FeedbackMilestone.Release.Channel, version: String, build: String, archived: Bool)] = [
                (.testflight, "1.10.0", "9", true), (.testflight, "1.10", "9", true), (.testflight, "1.10.0", "10", true),
                (.testflight, "1.10.0", "8", false), (.testflight, "1.11.0", "1", true), (.testflight, "1.9.0", "99", false),
                (.store, "2.0.0", "99", false), (.testflight, "2.x", "99", false)
            ]
            for (channel, version, build, archived) in installs {
                install.release = try installedRelease(channel, version, build)
                let launched = await launch()
                reports = try XCTUnwrap(launched.reports)
                XCTAssertEqual(reports.archived.count, archived ? 1 : 0, "\(channel) \(version) (\(build))")
                XCTAssertEqual(reports.active.count, archived ? 0 : 1, "\(channel) \(version) (\(build))")
                XCTAssertEqual(reports.hasFix(for: reports.items[0]), archived, "\(channel) \(version) (\(build))")
            }
            install.release = nil
            let unknown = await launch()
            XCTAssertEqual(unknown.reports?.active.count, 1, "An unknown channel has no comparable release")

            install.release = try installedRelease(.testflight, "1.10.0", "9")
            let restored = await launch()
            reports = try XCTUnwrap(restored.reports)
            XCTAssertEqual(reports.archived.first?.message, "Followed")
            transport.append([try publisher.page(2, ["inProgress", "available", "inProgress"], for: follows(transport))])
            await reports.refresh()
            await reports.markViewed(reports.items[0])
            XCTAssertEqual(reports.active.count, 1, "A later milestone reopens the report")
            XCTAssertFalse(reports.hasFix(for: reports.items[0]), "A reopened report has no fix to ask about")
            XCTAssertTrue(reports.archived.isEmpty)
        }
    }

    @MainActor
    func testOneNoticeSettlesEveryFixInTheInstalledUpdate() async throws {
        let disk = ReportFiles(directory: makeTemporaryDirectory())
        let install = TestInstall()
        let notes = "1234".map { "note-" + String(repeating: $0, count: 32) }
        func row(_ index: Int, _ version: String, _ build: String) -> String {
            """
            {"id": "00000000-0000-0000-0000-00000000000\(index)", "reference": "report\(index)", "date": 800000000, "revision": 1,
             "history": [{"stage": "available", "channels": [{"channel": "testflight", "version": "\(version)", "build": "\(build)",
                                                              "note": "\(notes[index])"}]}]}
            """
        }
        func page(_ version: String, _ build: String, _ indices: [Int]) throws -> ReleaseNotes.Installed {
            try installedRelease(.testflight, version, build, notes: indices.map { #"<li id="\#(notes[$0])">A change.</li>"# }.joined())
        }
        try await following([], directory: disk.directory, install: install) { _, _, launch in
            _ = try disk.writeEarlier([row(2, "1.8.0", "2"), row(3, "1.9.0", "3"), row(0, "1.8.0", "2"),
                                       row(1, "1.8.0", "2")].joined(separator: ","))
            install.release = try page("1.8.0", "2", [0, 1, 2])
            var store = await launch()
            var reports = try XCTUnwrap(store.reports)
            XCTAssertEqual(reports.nextFix, notes[0], "The notice opens the first reported change on the page")
            let save = try XCTUnwrap(reports.acknowledgeFixes())
            XCTAssertNil(reports.nextFix, "Another window must not offer the same fixes during the save")
            await save.value
            XCTAssertNil(reports.nextFix)
            XCTAssertEqual(reports.reportedNotes, Set(notes.prefix(3)), "Every reported change keeps its marker")

            store = await launch()
            reports = try XCTUnwrap(store.reports)
            XCTAssertNil(reports.nextFix, "A relaunch must not offer them again")

            install.release = try page("1.9.0", "3", [3])
            store = await launch()
            reports = try XCTUnwrap(store.reports)
            XCTAssertEqual(reports.nextFix, notes[3], "A later update has its own notice")
        }
    }

    @MainActor
    func testAttemptWhoseWordingChangedWhileAddingRemovesItself() async throws {
        let publisher = TestPublisher()
        let alerts = TestAlerts()
        try await following([negotiate] + registration + [accepted], publisher: publisher,
                            alerts: alerts) { transport, _, launch in
            let store = await launch()
            store.edit { $0.notes = "Followed" }
            store.followChoice = .once
            await store.send()
            let reports = try XCTUnwrap(store.reports)
            transport.append([try publisher.page(1, ["ticketCreated"], for: follows(transport))])
            alerts.hold(.add) {
                alerts.sentence = "Your report matches an existing issue."
                alerts.release()
            }
            _ = await reports.refresh()
            XCTAssertEqual(alerts.added.count, 1)
            XCTAssertEqual(alerts.removed, [alerts.added], "An attempt whose wording changed removes itself")
            XCTAssertTrue(alerts.shown.isEmpty)
        }
    }

    @MainActor
    func testLateAttemptCannotRemoveANewerAlertAndForgetClearsEveryAttempt() async throws {
        let publisher = TestPublisher()
        let alerts = TestAlerts()
        try await following([negotiate] + registration + [accepted], publisher: publisher, alerts: alerts) { transport, _, launch in
            let store = await launch()
            store.edit { $0.notes = "Followed" }
            store.followChoice = .once
            await store.send()
            let reports = try XCTUnwrap(store.reports)
            let item = try XCTUnwrap(reports.items.first)
            let requests = follows(transport)
            transport.append([try publisher.page(1, ["ticketCreated"], for: requests),
                              try publisher.page(2, ["ticketCreated", "inProgress"], for: requests),
                              try publisher.page(3, ["ticketCreated", "inProgress", "closedWithoutFix"], for: requests)])

            // The old attempt is accepted, then stalls looking up earlier alerts.
            var caller: Task<Bool, Never>?
            alerts.hold(.lookup) { caller?.cancel() }
            caller = Task { await reports.refresh() }
            _ = await caller?.value
            let successor = await reports.refresh()
            XCTAssertTrue(successor)
            XCTAssertEqual(alerts.added.count, 2)
            let (older, newer) = try (XCTUnwrap(alerts.added.first), XCTUnwrap(alerts.added.last))
            XCTAssertEqual(alerts.shown, [newer], "The successor replaces the earlier alert")

            alerts.release()
            await settle { alerts.lookups == 2 }
            XCTAssertEqual(alerts.removed.last, [older], "The superseded attempt removes only itself")
            XCTAssertEqual(alerts.shown, [newer])

            alerts.refuses = true
            _ = await reports.refresh()
            XCTAssertEqual(alerts.added.count, 3)
            XCTAssertEqual(alerts.shown, [newer], "A refused replacement keeps the current alert")

            let unrelated = "feedback." + UUID().uuidString
            alerts.shown += [item.alertIdentifier, unrelated]
            await transport.forgetLast(item, in: reports)
            XCTAssertEqual(alerts.shown, [unrelated])
        }
    }

    @MainActor
    func testColdLockedWakeKeepsSchedulingUntilALoadShowsNoReports() async throws {
        let directory = makeTemporaryDirectory()
        let endpoint = try XCTUnwrap(FeedbackEndpoint.parse(origin: "https://example.invalid", appId: "xenon"))
        func cold() -> FeedbackReports {
            FeedbackReports(client: FeedbackClient(endpoint: endpoint, transport: StubTransport([]).send),
                            publishers: ["test": Data()], directory: directory, receipts: InMemoryFeedbackReceiptStore())
        }
        let reports = cold()
        // An unreadable archive stands in for a device that has not been unlocked since it started.
        try FileManager.default.createDirectory(at: directory.appending(path: "history.json"), withIntermediateDirectories: true)
        let locked = await reports.backgroundRefresh(silent: false, pushAllowed: false)
        XCTAssertFalse(locked)
        XCTAssertTrue(reports.unavailable)
        XCTAssertTrue(reports.wantsBackgroundRefresh, "An unread archive is not known to be empty")
        try FileManager.default.removeItem(at: directory.appending(path: "history.json"))
        await reports.load()
        XCTAssertFalse(reports.wantsBackgroundRefresh, "A successful load proves there is nothing to follow")
        let disabled = FeedbackReports(client: FeedbackClient(endpoint: endpoint, transport: StubTransport([]).send),
                                       publishers: [:], directory: directory, enrollmentEnabled: false, receipts: InMemoryFeedbackReceiptStore())
        XCTAssertFalse(disabled.wantsBackgroundRefresh)
    }

    @MainActor
    func followSiteReport(_ store: XenonFeedbackStore) async throws {
        let address = try XCTUnwrap(URL(string: "https://sensitive.example/checkout"))
        store.open(mode: .pageProblem, pageContext: XenonPageContext(url: address, isPrivate: false))
        store.edit { $0.notes = "The button is hidden." }
        store.followChoice = .once
        await store.send()
    }

    @MainActor
    func testWakeOnALockedDeviceAlertsAndTheTextReturnsAfterUnlock() async throws {
        let disk = ReportFiles(directory: makeTemporaryDirectory())
        let publisher = TestPublisher()
        let alerts = TestAlerts()
        try await following([negotiate] + registration + [accepted], directory: disk.directory, publisher: publisher,
                            alerts: alerts) { transport, vault, launch in
            try await followSiteReport(await launch())
            try disk.lock()
            vault.unreadable = { !$0.hasPrefix("reader.") }
            let woken = await launch()
            let reports = try XCTUnwrap(woken.reports)
            transport.append([try publisher.page(1, ["ticketCreated"], for: follows(transport))])
            let changed = await reports.backgroundRefresh(silent: true, pushAllowed: true)
            XCTAssertTrue(changed, "A wake on a locked device reads the feed")
            let id = try XCTUnwrap(reports.items.first?.id)
            XCTAssertEqual(alerts.added.compactMap(FollowedReport.id(forAlert:)), [id])
            XCTAssertNil(reports.items[0].title)
            XCTAssertNil(reports.items[0].message)
            let readable = try disk.contents()
            XCTAssertTrue(readable.contains("ticketCreated"))
            XCTAssertFalse(readable.contains("sensitive.example"))
            XCTAssertFalse(readable.contains("button is hidden"))

            try disk.unlock()
            vault.unreadable = nil
            transport.append([try bucketPage()])
            await reports.refresh()
            XCTAssertEqual(reports.items[0].title, "sensitive.example")
            XCTAssertEqual(reports.items[0].message, "The button is hidden.")
            XCTAssertEqual(reports.items[0].history.map(\.stage), [.ticketCreated])
            let relaunched = await launch()
            XCTAssertEqual(relaunched.reports?.items, reports.items)
            XCTAssertEqual(alerts.added.count, 1)
        }
    }

    @MainActor
    func testLockedRefreshKeepsTextTheRunningAppHasRead() async throws {
        let disk = ReportFiles(directory: makeTemporaryDirectory())
        let publisher = TestPublisher()
        try await following([negotiate] + registration + [accepted], directory: disk.directory, publisher: publisher) { transport, _, launch in
            let store = await launch()
            try await followSiteReport(store)
            let reports = try XCTUnwrap(store.reports)
            try disk.lock()
            transport.append([try publisher.page(1, ["ticketCreated"], for: follows(transport))])
            let changed = await reports.backgroundRefresh(silent: true, pushAllowed: true)
            XCTAssertTrue(changed)
            XCTAssertEqual(reports.items.first?.title, "sensitive.example")
            try disk.unlock()
            let relaunched = await launch()
            XCTAssertEqual(relaunched.reports?.items, reports.items)
        }
    }

    @MainActor
    func testUnlockDuringALockedRefreshShowsTextBeforeTheFeedAnswers() async throws {
        let disk = ReportFiles(directory: makeTemporaryDirectory())
        let empty = try bucketPage()
        try await following([negotiate] + registration + [accepted, empty], directory: disk.directory) { transport, _, launch in
            try await followSiteReport(await launch())
            try disk.lock()
            let woken = await launch()
            let reports = try XCTUnwrap(woken.reports)
            var opened: Task<Bool, Never>?
            let shown = expectation(description: "The unlocked archive replaces the rows")
            transport.duringFeed = {
                do { try disk.unlock() } catch { XCTFail("\(error)") }
                withObservationTracking { _ = reports.items } onChange: { shown.fulfill() }
                opened = Task { await reports.refresh() }
                await self.fulfillment(of: [shown], timeout: 15)
                XCTAssertEqual(reports.items.first?.title, "sensitive.example")
            }
            _ = await reports.backgroundRefresh(silent: true, pushAllowed: true)
            _ = await opened?.value
            XCTAssertEqual(transport.requests.filter(\.isBucketPage).count, 1, "Opening the app joins the running refresh")
        }
    }

    @MainActor
    func testWakeBeforeTheFirstUnlockChangesNothing() async throws {
        let disk = ReportFiles(directory: makeTemporaryDirectory())
        let empty = try bucketPage()
        try await following([negotiate] + registration + [accepted, empty], directory: disk.directory) { transport, _, launch in
            let store = await launch()
            try await followSiteReport(store)
            let sent = try XCTUnwrap(store.reports).items
            try disk.lock(beforeFirstUnlock: true)
            let woken = await launch()
            let reports = try XCTUnwrap(woken.reports)
            let changed = await reports.backgroundRefresh(silent: true, pushAllowed: true)
            XCTAssertFalse(changed)
            XCTAssertTrue(reports.unavailable)
            XCTAssertNil(reports.buckets(), "An unread archive must not look like nothing is followed")
            XCTAssertEqual(transport.requests.filter(\.isBucketPage).count, 0)
            await reports.setAlways(true)
            XCTAssertTrue(reports.preferenceSaveFailed)

            try disk.unlock()
            await reports.refresh()
            XCTAssertFalse(reports.unavailable)
            XCTAssertEqual(reports.items, sent)
            XCTAssertEqual(reports.items.first?.message, "The button is hidden.")
        }
    }

    @MainActor
    func testChangesOnALockedDeviceNeverLoseReportText() async throws {
        let disk = ReportFiles(directory: makeTemporaryDirectory())
        try await following([negotiate] + registration + [accepted, negotiate, accepted, accepted], directory: disk.directory) { _, _, launch in
            try await followSiteReport(await launch())
            try disk.lock()
            let store = await launch()
            let reports = try XCTUnwrap(store.reports)
            let item = try XCTUnwrap(reports.items.first)
            let muted = await reports.setMuted(true, for: item)
            XCTAssertTrue(muted)
            let forgotten = await reports.forget(item)
            XCTAssertFalse(forgotten, "Forget can't succeed while the text can't be removed")
            store.edit { $0.notes = "Sent while locking" }
            store.followChoice = .once
            await store.send()
            XCTAssertTrue(store.isLocked, "A receipt whose text can't be saved waits for a retry")

            try disk.unlock()
            await reports.load()
            XCTAssertEqual(reports.items.map(\.message), ["The button is hidden."])
            XCTAssertEqual(reports.items.map(\.isMuted), [true])
            await store.send()
            let relaunched = await launch()
            XCTAssertEqual(relaunched.reports?.items.map(\.message), ["Sent while locking", "The button is hidden."])
        }
    }

    @MainActor
    func testLockedRefreshLeavesARevocationForTheNextUnlock() async throws {
        let disk = ReportFiles(directory: makeTemporaryDirectory())
        let failed = (Data(), 500, [String: String]())
        let revoked = (Data(#"{"status":"revoked"}"#.utf8), 200, [String: String]())
        let empty = try bucketPage()
        try await following([negotiate] + registration + [accepted, negotiate, accepted, failed, failed, empty],
                            directory: disk.directory) { transport, vault, launch in
            let store = await launch()
            try await followSiteReport(store)
            try await followSiteReport(store)
            let first = try XCTUnwrap(store.reports)
            let item = try XCTUnwrap(first.items.first)
            let forgotten = await first.forget(item)
            XCTAssertTrue(forgotten)
            await first.refresh()
            func revocations() -> Int { transport.requests.filter { $0.url?.lastPathComponent == "revoke" }.count }
            XCTAssertEqual(revocations(), 2)

            try disk.lock()
            vault.unreadable = { !$0.hasPrefix("reader.") }
            let woken = await launch()
            let reports = try XCTUnwrap(woken.reports)
            transport.append([empty])
            _ = await reports.backgroundRefresh(silent: true, pushAllowed: true)
            XCTAssertFalse(reports.unavailable, "A revocation that needs an unlock doesn't fail the refresh")
            XCTAssertEqual(revocations(), 2)

            try disk.unlock()
            vault.unreadable = nil
            transport.append([revoked, empty])
            await reports.refresh()
            XCTAssertEqual(revocations(), 3)
            XCTAssertFalse(vault.accounts.contains { $0.hasSuffix(item.id.uuidString) })
        }
    }

    @MainActor
    func testEarlierArchiveMovesItsTextWithoutLosingAnything() async throws {
        for rows in [[ReportFiles.alerting, ReportFiles.muted, ReportFiles.untitled], [ReportFiles.untitled]] {
            let disk = ReportFiles(directory: makeTemporaryDirectory())
            try await following([], directory: disk.directory) { _, _, launch in
                let joined = rows.joined(separator: ",")
                var earlier = try XCTUnwrap(JSONSerialization.jsonObject(with: disk.writeEarlier(joined)) as? [String: Any])
                let expected = try JSONDecoder().decode([FollowedReport].self, from: Data("[\(joined)]".utf8))
                let upgraded = await launch()
                XCTAssertEqual(upgraded.reports?.items, expected)
                let relaunched = await launch()
                XCTAssertEqual(relaunched.reports?.items, expected)
                XCTAssertEqual(relaunched.reports?.always, true)

                XCTAssertEqual(try disk.protection(disk.history), .completeUntilFirstUserAuthentication)
                if rows.count > 1 { XCTAssertEqual(try disk.protection(disk.text), .complete) }
                let history = try Data(contentsOf: disk.history)
                var moved = try XCTUnwrap(JSONSerialization.jsonObject(with: history) as? [String: Any])
                XCTAssertEqual(moved.removeValue(forKey: "separateText") as? Bool, true)
                XCTAssertEqual(moved.removeValue(forKey: "sequence") as? Int, 10, "An archive moves once")
                earlier["sequence"] = nil
                earlier["items"] = (earlier["items"] as? [[String: Any]])?.map { row in
                    row.filter { !["title", "message"].contains($0.key) }
                }
                XCTAssertEqual(moved as NSDictionary, earlier as NSDictionary, "Everything but the text stays where it was")
            }
        }
    }

    @MainActor
    func testInterruptedMoveFinishesAndDropsTextNoReportUses() async throws {
        let disk = ReportFiles(directory: makeTemporaryDirectory())
        try await following([], directory: disk.directory) { _, _, launch in
            // The text file was written and the history was not, or an older Xenon saved the history again.
            let bare = ReportFiles.muted.replacing(#""title": "General Report","#, with: "").replacing(#""message": "An idea.","#, with: "")
            _ = try disk.writeEarlier([ReportFiles.alerting, bare].joined(separator: ","))
            try Data("""
                ["00000000-0000-0000-0000-00000000000B", {"title": "General Report", "message": "An idea."},
                 "00000000-0000-0000-0000-00000000000D", {"title": "forgotten.example", "message": "Gone."}]
                """.utf8).write(to: disk.text)
            for _ in 0..<2 {
                let store = await launch()
                XCTAssertEqual(store.reports?.items.map(\.title), ["sensitive.example", "General Report"])
                XCTAssertEqual(store.reports?.items.map(\.message), ["The button is hidden.", "An idea."])
            }
            XCTAssertFalse(try disk.contents().contains("forgotten.example"))
        }
    }

    @MainActor
    func testEarlierArchiveSurvivesAMoveThatFails() async throws {
        let disk = ReportFiles(directory: makeTemporaryDirectory())
        try await following([], directory: disk.directory) { _, _, launch in
            let earlier = try disk.writeEarlier(ReportFiles.alerting)
            try disk.lock()
            let locked = await launch()
            XCTAssertEqual(locked.reports?.unavailable, true)
            try disk.unlock()
            XCTAssertEqual(try Data(contentsOf: disk.history), earlier)

            // No room to write either file.
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: disk.directory.path)
            let full = await launch()
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: disk.directory.path)
            XCTAssertEqual(full.reports?.items.first?.message, "The button is hidden.")
            XCTAssertEqual(try Data(contentsOf: disk.history), earlier)

            let moved = await launch()
            XCTAssertEqual(moved.reports?.items, full.reports?.items)
            XCTAssertEqual(try disk.protection(disk.history), .completeUntilFirstUserAuthentication)
        }
    }

    func testEquivalentRelayRootsShareOneCapabilityPerAppAndEnvironment() async throws {
        let receipts = InMemoryFeedbackReceiptStore()
        let transport = StubTransport(Array(repeating: (Data(), 204, [:]), count: 6))
        let token = Data(repeating: 3, count: 32)
        for (origin, app, environment) in [("https://relay.invalid", "dev.example", "sandbox"),
                                           ("https://relay.invalid/", "dev.example", "sandbox"),
                                           ("https://RELAY.invalid/", "dev.example", "sandbox"),
                                           ("https://relay.invalid/", "dev.other", "sandbox"),
                                           ("https://other.invalid", "dev.example", "sandbox"),
                                           ("https://relay.invalid", "dev.example", "production")] {
            let relay = try XCTUnwrap(FeedbackRelay(origin: XCTUnwrap(URL(string: origin)), app: app, environment: environment,
                                                    entitlement: environment == "sandbox" ? "development" : "production",
                                                    receipts: receipts, transport: transport.send))
            await relay.sync(token: token, buckets: ["1"])
        }
        XCTAssertEqual(transport.requests.map { $0.url?.absoluteString }, [
            "https://relay.invalid/v1/register", "https://relay.invalid/v1/refresh", "https://relay.invalid/v1/refresh",
            "https://relay.invalid/v1/register", "https://other.invalid/v1/register", "https://relay.invalid/v1/register"
        ])
        XCTAssertEqual(receipts.accounts.count, 4)
        XCTAssertEqual(Set(transport.requests.prefix(3).map { $0.value(forHTTPHeaderField: "Authorization") }).count, 1)
    }
}

#if !SWIFT_PACKAGE && DEBUG && targetEnvironment(simulator)
import UserNotifications
@testable import Xenon

extension FeedbackTests {
    /// A report is checked in the background after the first unlock. What withdraws it needs the device unlocked.
    func testOnlyTheReportReaderIsReadableWhileTheDeviceIsLocked() throws {
        let receipts = DeviceReceipts()
        for (kind, accessibility) in [("reader", kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly),
                                      ("revoke", kSecAttrAccessibleWhenUnlockedThisDeviceOnly)] {
            let key = kind + "." + UUID().uuidString
            defer { try? receipts.remove(key) }
            XCTAssertNil(try receipts.read(key))
            try receipts.insertIfAbsent(Data("first".utf8), for: key)
            try receipts.insertIfAbsent(Data("second".utf8), for: key)
            XCTAssertEqual(try receipts.read(key), Data("first".utf8), "A saved receipt is never replaced")
            XCTAssertEqual(try keychainAccessibility(service: "xenon.feedback.v1", account: key), accessibility as String, kind)
            try receipts.remove(key)
            XCTAssertNil(try receipts.read(key))
        }
    }

    @MainActor
    func testFollowedReportRequestsStandardNotificationPresentation() async throws {
        try await following([negotiate] + registration + [accepted]) { _, _, launch in
            let store = await launch()
            store.edit { $0.notes = "Sample report" }
            store.followChoice = .once
            await store.send()
            let reports = try XCTUnwrap(store.reports)
            let report = try XCTUnwrap(reports.items.first)
            let request = SystemReportAlerts.request(report.alertIdentifier, body: "A new issue was created from your report.")
            XCTAssertEqual(request.content.sound, .default)
            let id = try XCTUnwrap(FollowedReport.id(forAlert: request.identifier))
            XCTAssertEqual(SystemReportAlerts.foregroundPresentation(for: id, in: reports.items), [.banner, .list, .sound])
            XCTAssertEqual(SystemReportAlerts.foregroundPresentation(for: nil, in: reports.items), [.banner, .list, .sound])
            let muted = await reports.setMuted(true, for: report)
            XCTAssertTrue(muted)
            XCTAssertTrue(SystemReportAlerts.foregroundPresentation(for: id, in: reports.items).isEmpty)
            XCTAssertTrue(SystemReportAlerts.foregroundPresentation(for: nil, in: reports.items).isEmpty,
                          "A bundle needs a report that still alerts")
        }
    }

    #if XENON_FEATURE_CONTRIBUTOR
    @MainActor
    func testContributorLoadsTrustedGrantKeysFromTheApp() async throws {
        try await following([]) { _, _, launch in
            let store = await launch()
            let reports = try XCTUnwrap(store.reports)
            reports.enableContributor()
            let vault = try XCTUnwrap(reports.contributorVault, "The app must supply Contributor verification keys")
            // Keep the original trust anchor through rotations so saved awards still verify.
            let pin = try XCTUnwrap(vault.pins["xenon-contributor-1"])
            XCTAssertEqual(Data(SHA256.hash(data: pin)).base64EncodedString(), "KhB8WD5KU1fbPEjHIYaOlcn/gRU1oAc9HQ2I+xxPdeY=")
        }
    }
    #endif

    func testReleaseConfigurationFollowsReportsOnlyWithAPublisherPin() throws {
        let shipped = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "XenonFeedbackPublishers") as? [String: Data])
        XCTAssertFalse(shipped.isEmpty)
        for pin in shipped.values { XCTAssertNoThrow(try P256.KeyAgreement.PublicKey(x963Representation: pin)) }
        // The values project.yml gives the Release configuration, for TestFlight and the App Store alike.
        var info: [String: Any] = ["XenonFeedbackFollowing": "YES", "XenonFeedbackPublishers": shipped,
                                   "XenonFeedbackRelay": "https://push.xenonbrowser.com",
                                   "XenonFeedbackPushEnvironment": "production", "XenonFeedbackPushEntitlement": "production"]
        let intake = FeedbackEndpoint.parse(origin: "https://feedback.invalid", appId: "xenon")
        let release = FeedbackConfiguration.release({ info[$0] }, app: "dev.kil.xenon", intake: intake)
        XCTAssertTrue(release.enabled)
        XCTAssertNotNil(release.relay)
        info["XenonFeedbackPublishers"] = [String: Data]()
        let unpinned = FeedbackConfiguration.release({ info[$0] }, app: "dev.kil.xenon", intake: intake)
        // syncPush registers only while enrollment is on, so this relay can only remove an earlier registration.
        XCTAssertFalse(unpinned.enabled)
        XCTAssertNotNil(unpinned.relay, "Keep the relay so turning following off still unregisters")
    }

    /// Sends `messages` as followed reports, lets a push bring the fixes the preview publishes, and hands `exercise`
    /// the archive as a restart without a connection reads it. `launch` reads it again, and `follow` sends one more
    /// report into an archive.
    @MainActor
    private func followingInstalledFixes(
        for messages: [String],
        _ exercise: @MainActor (_ offline: FeedbackReports, _ launch: @MainActor () async -> FeedbackReports,
                                _ follow: @MainActor (String, FeedbackReports) async -> Void) async throws -> Void
    ) async throws {
        let publisher = FeedbackPreview()
        let endpoint = try XCTUnwrap(FeedbackEndpoint.parse(origin: "https://feedback.invalid", appId: "xenon"))
        let transport: FeedbackClient.Transport = { try await publisher.respond($0) }
        let version = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
        let build = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String)
        let bundle = try XCTUnwrap(FeedbackConfiguration.changelog(preview: true))
        let page = try XCTUnwrap(ReleaseNotes.Installed.read(in: bundle, build: .init(version: version, number: build, channel: .testflight)))
        let folder = makeTemporaryDirectory()
        let defaults = makeIsolatedDefaults()
        let receipts = InMemoryFeedbackReceiptStore()
        func launch() async -> FeedbackReports {
            let reports = FeedbackReports(client: FeedbackClient(endpoint: endpoint, transport: transport),
                                          publishers: ["preview": publisher.pin], directory: folder.appending(path: "Reports"),
                                          receipts: receipts, loadBuild: { page.build }, loadNotes: { _ in page })
            await reports.load()
            return reports
        }
        func follow(_ messages: [String], in reports: FeedbackReports) async {
            let composer = XenonFeedbackStore(endpoint: endpoint, transport: transport, device: publisher,
                                             defaults: defaults, directory: folder, reports: reports)
            for message in messages {
                composer.edit { $0.notes = message }
                composer.followChoice = .once
                await composer.send()
            }
        }
        let reports = await launch()
        await follow(messages, in: reports)
        XCTAssertEqual(reports.items.count, messages.count)
        _ = await reports.backgroundRefresh(silent: true, pushAllowed: false)
        XCTAssertNil(reports.nextFix)
        _ = await reports.backgroundRefresh(silent: true, pushAllowed: true)
        try await exercise(await launch(), launch) { await follow([$0], in: $1) }
    }

    @MainActor
    func testInstalledFixMatchesEachDeviceOnceAcrossReceiptsAndOfflineRestart() async throws {
        for messages in [["Sample fix", "Sample fix again"], ["Sample fix too"]] {
            try await followingInstalledFixes(for: messages) { offline, launch, follow in
                let note = try XCTUnwrap(offline.nextFix)
                XCTAssertEqual(offline.reportedNotes, [note])
                XCTAssertEqual(note, "note-0123456789abcdef0123456789abcdef")
                XCTAssertEqual(offline.items.compactMap { offline.fix(for: $0.id) }.count, messages.count)
                XCTAssertNotNil(offline.report(forFix: note))
                let save = try XCTUnwrap(offline.acknowledgeFixes())
                XCTAssertNil(offline.acknowledgeFixes(), "Another scene cannot offer the same fix during the save")
                await save.value
                await follow("Sample fix after the notice", offline)
                await offline.refresh()
                XCTAssertEqual(offline.items.count, messages.count + 1)
                let reopened = await launch()
                XCTAssertNil(reopened.nextFix)
                for item in reopened.items.dropFirst() {
                    _ = await reopened.forget(item)
                    XCTAssertNil(reopened.fix(for: item.id))
                }
                XCTAssertEqual(reopened.fix(for: try XCTUnwrap(reopened.items.first?.id)), note)
                XCTAssertNil(reopened.nextFix, "A later receipt must keep the acknowledgement when earlier reports are forgotten")
            }
        }
    }

    @MainActor
    func testReadingUpdatesArchivesOnlyTheInstalledFixAcrossRestart() async throws {
        let other = "Sample fix for the App Store"
        try await followingInstalledFixes(for: ["A sample report", other, "Sample fix"]) { reports, launch, _ in
            let shown = reports.active
            XCTAssertTrue(reports.archived.isEmpty)
            XCTAssertEqual(shown.map(\.hasUpdate), [true, true, true])
            let future = try XCTUnwrap(shown.first { $0.message == other })
            let status = try XCTUnwrap(reports.status(of: future))
            XCTAssertEqual(status.stage, .fixReady)
            XCTAssertEqual(status.description, "Fixed, coming in a future update")
            XCTAssertNil(status.release)
            XCTAssertNil(reports.fix(for: future.id))
            XCTAssertFalse(reports.hasFix(for: future))
            XCTAssertFalse(reports.timeline(of: future).contains { $0.status.stage == .available || $0.status.release != nil })

            let marked = await reports.markViewed(shown)
            XCTAssertTrue(marked)
            let saved = await launch()
            XCTAssertEqual(saved.items.map(\.hasUpdate), [false, false, false])
            XCTAssertEqual(saved.active.map(\.message), [other, "A sample report"])
            XCTAssertEqual(saved.archived.map(\.message), ["Sample fix"])
            let fix = try XCTUnwrap(saved.archived.first)
            XCTAssertEqual(saved.timeline(of: fix).last?.status.stage, .available)
            let forgotten = await saved.forget(fix)
            XCTAssertTrue(forgotten)
            XCTAssertTrue(saved.archived.isEmpty)
        }
    }

    @MainActor
    func testReportStillInProgressOffersNoInstalledFix() async throws {
        try await followingInstalledFixes(for: ["Different report"]) { offline, _, _ in
            XCTAssertEqual(offline.items.first?.history.last?.stage, .inProgress)
            XCTAssertNil(offline.nextFix)
        }
    }

    @MainActor
    func testInstalledFixWithoutANoteArchivesItsReportWithNoEntryToOpen() async throws {
        try await followingInstalledFixes(for: ["Sample fix without a note"]) { offline, _, _ in
            let item = try XCTUnwrap(offline.items.first)
            XCTAssertEqual(item.history.last?.stage, .available)
            XCTAssertNil(offline.fix(for: item.id), "There is no entry to open")
            XCTAssertNil(offline.nextFix)
            XCTAssertTrue(offline.reportedNotes.isEmpty)
            await offline.markViewed(item)
            XCTAssertEqual(offline.archived.count, 1, "The installed version has the fix all the same")
        }
    }

    @MainActor
    func testInstalledFixesForSeveralReportsNameEachNote() async throws {
        try await followingInstalledFixes(for: ["Sample fix 2", "Sample fix"]) { offline, _, _ in
            XCTAssertEqual(offline.reportedNotes, ["note-0123456789abcdef0123456789abcdef",
                                                   "note-fedcba9876543210fedcba9876543210"])
        }
    }
}
#endif
