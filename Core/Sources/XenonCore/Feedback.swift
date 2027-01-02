import FeedbackIntakeClient
import Foundation
import ImageIO
import Observation

/// Browser-specific quick problem chips offered in Page Problem feedback mode.
public enum XenonPageProblem: String, Codable, CaseIterable, Identifiable, Sendable {
    case wontLoad
    case blockerBrokePage
    case adsGotThrough
    case darkPageWrong
    case readerBroken
    case translationIssue
    case controlsOrFold
    case openInAppIssue
    case mediaOrDownloads
    case other

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .wontLoad: "Won't load"
        case .blockerBrokePage: "Content blocker"
        case .adsGotThrough: "Ads or trackers"
        case .darkPageWrong: "Dark Page"
        case .readerBroken: "Reader"
        case .translationIssue: "Translation"
        case .controlsOrFold: "Layout / Duo fold"
        case .openInAppIssue: "Open in App"
        case .mediaOrDownloads: "Media / Downloads"
        case .other: "Other"
        }
    }

    public var symbol: String {
        switch self {
        case .wontLoad: "wifi.exclamationmark"
        case .blockerBrokePage: "shield.slash"
        case .adsGotThrough: "eye.slash"
        case .darkPageWrong: "moon"
        case .readerBroken: "doc.plaintext"
        case .translationIssue: "translate"
        case .controlsOrFold: "rectangle.split.2x1"
        case .openInAppIssue: "arrow.up.forward.app"
        case .mediaOrDownloads: "play.rectangle"
        case .other: "ellipsis.circle"
        }
    }
}

/// Optional browser area chips offered in General Feedback mode.
public enum XenonFeedbackArea: String, Codable, CaseIterable, Identifiable, Sendable {
    case tabsAndOverview
    case addressAndSearch
    case startPageAndLibrary
    case blockersAndPrivacy
    case controlsAndDuo
    case downloadsAndSharing
    case crashOrFreeze

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .tabsAndOverview: "Tabs & Overview"
        case .addressAndSearch: "Address & Search"
        case .startPageAndLibrary: "Start Page & Library"
        case .blockersAndPrivacy: "Blockers & Privacy"
        case .controlsAndDuo: "Controls & Duo"
        case .downloadsAndSharing: "Downloads & Sharing"
        case .crashOrFreeze: "Crash or freeze"
        }
    }

    public var symbol: String {
        switch self {
        case .tabsAndOverview: "square.on.square"
        case .addressAndSearch: "magnifyingglass"
        case .startPageAndLibrary: "house"
        case .blockersAndPrivacy: "shield"
        case .controlsAndDuo: "rectangle.split.2x1"
        case .downloadsAndSharing: "arrow.down.circle"
        case .crashOrFreeze: "exclamationmark.triangle"
        }
    }
}

/// Controls how much of the current page's address is shared in Page Problem mode.
public enum XenonSiteSharingMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case domainOnly
    case fullURL
    case omit

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .domainOnly: "Domain only"
        case .fullURL: "Full URL"
        case .omit: "Omit site"
        }
    }
}

/// Privacy-safe summary of the tab from which Page Problem feedback was opened.
/// Private tabs strip both `url` and `host` on construction so they can never be pre-filled or captured.
public struct XenonPageContext: Codable, Equatable, Sendable {
    public let url: URL?
    public let host: String?
    public let isPrivate: Bool
    // Older drafts have no marker. A redacted private URL alone cannot identify the start page.
    private let startPage: Bool?
    public var isStartPage: Bool { startPage == true }

    public init(url: URL?, isPrivate: Bool) {
        self.isPrivate = isPrivate
        startPage = url == nil ? true : nil
        if isPrivate {
            self.url = nil
            self.host = nil
        } else {
            self.url = url
            self.host = url?.host.flatMap { raw in
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }
        }
    }

    public var defaultSharingMode: XenonSiteSharingMode {
        (!isPrivate && host != nil) ? .fullURL : .omit
    }

    /// What the form shows and the report sends for `mode`. Login details in the address are never included.
    public func sharedSiteValue(for mode: XenonSiteSharingMode) -> String? {
        guard !isPrivate else { return nil }
        switch mode {
        case .domainOnly:
            return host
        case .fullURL:
            guard let url else { return host }
            guard var parts = URLComponents(url: PageError.sanitizeURL(url), resolvingAgainstBaseURL: false) else { return nil }
            parts.fragment = nil
            if let fields = parts.percentEncodedQueryItems {
                let kept = fields.filter {
                    !PrivacySettings.isAuthorizationParameter($0.name.removingPercentEncoding ?? $0.name, includingState: true)
                }
                if kept.count != fields.count { parts.percentEncodedQueryItems = kept.isEmpty ? nil : kept }
            }
            return parts.string
        case .omit:
            return nil
        }
    }
}

/// Whether the feedback composer is reporting a problem on a specific page or general app feedback.
public enum XenonFeedbackMode: String, Codable, Equatable, Sendable {
    case pageProblem
    case general
}

/// Device-local Xenon feedback draft.
public struct XenonFeedbackDraft: Codable, Equatable, Sendable {
    private static let titleLimit = 120
    public static let bodyLimit = 8_000
    public static let maxImages = 3

    public var remainingImageSlots: Int { max(0, Self.maxImages - images.count) }

    public func canAttachPage(tabURL: URL?, isPrivate: Bool) -> Bool {
        mode == .pageProblem && !isPrivate && pageContext?.isPrivate != true && tabURL != nil && tabURL == pageContext?.url
            && !images.contains(where: isPageScreenshot) && remainingImageSlots > 0
    }

    public var selectionSummary: String {
        switch mode {
        case .pageProblem: problems.isEmpty ? "Choose" : problems.map(\.label).joined(separator: ", ")
        case .general: areas.isEmpty ? "Optional" : areas.map(\.label).joined(separator: ", ")
        }
    }

    public var requestId: UUID
    public var mode: XenonFeedbackMode
    public var kind: FeedbackKind
    public var notes: String
    public var includeDiagnostics: Bool
    // Older drafts have none of these fields. They never enter the wire payload.
    private var optedOutOfTriage: Bool?
    fileprivate var alreadyReceived: Bool?
    /// Whole Page screenshots of a page that scrolls inside a panel, where the image stops at the visible area.
    fileprivate var visibleAreaImages: Set<UUID>?
    public var hasVisibleAreaImage: Bool { images.contains { visibleAreaImages?.contains($0.id) == true } }
    fileprivate mutating func noteVisibleArea(in image: PreparedFeedbackImage) {
        visibleAreaImages = (visibleAreaImages ?? []).union([image.id])
    }
    /// Page screenshots saved as JPEG to fit the attachment limit. Every other one is a PNG, and photos never are.
    private var jpegPageScreenshots: Set<UUID>?
    fileprivate func isPageScreenshot(_ image: PreparedFeedbackImage) -> Bool {
        image.contentType == FeedbackImageFormat.png.rawValue || jpegPageScreenshots?.contains(image.id) == true
    }
    fileprivate mutating func notePageScreenshot(_ image: PreparedFeedbackImage) {
        guard !isPageScreenshot(image) else { return }
        jpegPageScreenshots = (jpegPageScreenshots ?? []).union([image.id])
    }
    // A fix this device already has didn’t work. Older drafts have no marker.
    private var stillHappening: Bool?
    /// Set for a report opened with Still Happening, whose version tells a returned issue from an old build.
    public var isStillHappening: Bool { stillHappening == true }
    /// Every other report names its version only with diagnostics.
    public var sendsVersion: Bool { includeDiagnostics || isStillHappening }
    public var usesAITriage: Bool {
        get { optedOutOfTriage != true }
        set { optedOutOfTriage = newValue ? nil : true }
    }
    public var pageContext: XenonPageContext?
    public var siteSharing: XenonSiteSharingMode
    public var problems: [XenonPageProblem]
    public var areas: [XenonFeedbackArea]
    public var images: [PreparedFeedbackImage]

    public init(
        requestId: UUID = UUID(),
        mode: XenonFeedbackMode = .general,
        kind: FeedbackKind = .bug,
        notes: String = "",
        includeDiagnostics: Bool = true,
        pageContext: XenonPageContext? = nil,
        siteSharing: XenonSiteSharingMode? = nil,
        problems: [XenonPageProblem] = [],
        areas: [XenonFeedbackArea] = [],
        images: [PreparedFeedbackImage] = []
    ) {
        self.requestId = requestId
        self.mode = mode
        self.kind = kind
        self.notes = notes
        self.includeDiagnostics = includeDiagnostics
        self.pageContext = pageContext
        self.siteSharing = siteSharing ?? pageContext?.defaultSharingMode ?? .omit
        self.problems = problems
        self.areas = areas
        self.images = images
    }

    /// A new report that a fix didn’t work, filled with what the followed one said. It shares no
    /// identifier, receipt or attachment with that one, and nothing in it says they are related.
    init(stillHappening report: FollowedReport, choicesFrom draft: XenonFeedbackDraft) {
        // Only the site's host was saved, so that is all this shares.
        let page = report.page
        self.init(mode: report.isAboutPage ? .pageProblem : .general, notes: report.message ?? "",
                  includeDiagnostics: draft.includeDiagnostics, pageContext: page,
                  siteSharing: page?.host == nil ? .omit : .domainOnly)
        usesAITriage = draft.usesAITriage
        stillHappening = true
    }

    /// Whether the person has written, attached or chosen something here.
    var hasContent: Bool { !notes.isEmpty || !images.isEmpty || !problems.isEmpty }

    private var trimmedNotes: String {
        notes.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var sharedSite: String? {
        guard mode == .pageProblem else { return nil }
        return pageContext?.sharedSiteValue(for: siteSharing)
    }

    /// Only the on-device list uses the host as a label. Reports keep it in the Site field.
    private var sharedDomain: String? {
        guard mode == .pageProblem, siteSharing != .omit else { return nil }
        return pageContext?.sharedSiteValue(for: .domainOnly)
    }

    private func headerLines(privateURL: URL? = nil) -> [String] {
        var lines: [String] = []
        switch mode {
        case .pageProblem:
            if pageContext?.isStartPage == true {
                lines.append("Page: Start Page")
            } else if let site = sharedSite {
                lines.append("Site: \(site)")
            } else if pageContext?.isPrivate == true {
                lines.append(privateURL.map { "Site: " + $0.absoluteString } ?? "Site: (omitted from Private tab)")
            }
            if !problems.isEmpty {
                lines.append("Problem: " + problems.map(\.label).joined(separator: ", "))
            }
        case .general:
            if !areas.isEmpty {
                lines.append("Area: " + areas.map(\.label).joined(separator: ", "))
            }
        }
        return lines
    }

    public func picks(_ problem: XenonPageProblem) -> Bool {
        problems.contains(problem)
    }

    public mutating func toggle(_ problem: XenonPageProblem) {
        let chosen = Set(problems).symmetricDifference([problem])
        problems = XenonPageProblem.allCases.filter(chosen.contains)
    }

    public func picks(_ area: XenonFeedbackArea) -> Bool {
        areas.contains(area)
    }

    public mutating func toggle(_ area: XenonFeedbackArea) {
        let chosen = Set(areas).symmetricDifference([area])
        areas = XenonFeedbackArea.allCases.filter(chosen.contains)
    }

    public mutating func open(mode: XenonFeedbackMode, pageContext: XenonPageContext?) {
        let normalizedContext = mode == .pageProblem ? pageContext : nil
        // An emptied Still Happening report is an ordinary one from here on.
        if self.mode != mode || self.pageContext != normalizedContext || (isStillHappening && !hasContent) {
            requestId = UUID()
            stillHappening = nil
            usesAITriage = true
            self.mode = mode
            self.pageContext = normalizedContext
            self.siteSharing = normalizedContext?.defaultSharingMode ?? .omit
            self.problems = []
            self.areas = []
            self.notes = ""
            self.images = []
            if mode == .pageProblem {
                self.kind = .bug
            }
        }
    }

    public var validationError: String? {
        let headerLines = headerLines()
        let headerOverhead = headerLines.isEmpty ? 0 : headerLines.joined(separator: "\n").utf16.count + 2
        let available = max(0, Self.bodyLimit - headerOverhead)
        if available == 0, siteSharing == .fullURL {
            return "This page’s address is too long to send. Choose Domain only or Omit site."
        }
        if notes.utf16.count > available {
            return "Message must be \(available.formatted()) characters or fewer."
        }
        return nil
    }

    public var isComplete: Bool {
        guard validationError == nil else { return false }
        switch mode {
        case .pageProblem:
            return !trimmedNotes.isEmpty || problems.contains { $0 != .other }
        case .general:
            return !trimmedNotes.isEmpty
        }
    }

    public var reportKind: FeedbackKind {
        mode == .pageProblem ? .bug : kind
    }

    public var reportTitle: String {
        let firstLine = notes
            .split(whereSeparator: \.isNewline)
            .lazy
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty } ?? ""

        switch mode {
        case .pageProblem:
            let named = problems.filter { $0 != .other }.map(\.label)
            let problemSummary = named.isEmpty ? firstLine : named.joined(separator: ", ")
            let prefix = pageContext?.isStartPage == true ? "Start Page" : "Page problem"
            let combined = problemSummary.isEmpty ? prefix : "\(prefix): \(problemSummary)"
            return combined.utf16Prefix(Self.titleLimit).trimmingCharacters(in: .whitespaces)
        case .general:
            return firstLine.utf16Prefix(Self.titleLimit).trimmingCharacters(in: .whitespaces)
        }
    }

    /// Store only the shared host, even if the user sent a full URL.
    /// The intake title and message never supply a list label.
    fileprivate var followedTitle: String {
        guard mode == .pageProblem else { return FollowedReport.generalTitle }
        if pageContext?.isStartPage == true { return FollowedReport.startPageTitle }
        return sharedDomain?.lowercased() ?? FollowedReport.siteTitle
    }

    fileprivate var followedMessage: String {
        if !trimmedNotes.isEmpty { return trimmedNotes }
        return problems.map(\.label).joined(separator: ", ")
    }

    public var reportBody: String { reportBody(privateURL: nil) }

    fileprivate func reportBody(privateURL: URL?) -> String {
        var parts = headerLines(privateURL: privateURL)
        if !trimmedNotes.isEmpty {
            if !parts.isEmpty { parts.append("") }
            parts.append(trimmedNotes)
        }
        return parts.joined(separator: "\n")
    }
}

/// Strictly allowlisted diagnostics snapshot formatted before send.
/// Structurally excludes browsing history, cookies, open tabs, and Kagi session tokens.
public struct XenonDiagnosticsSnapshot: Equatable, Sendable {
    public static let characterLimit = 16_384

    public var appName: String
    public var appVersion: String
    public var buildNumber: String
    public var osVersion: String
    public var deviceModel: String
    public var viewportSummary: String
    public var searchEngineName: String
    public var privacy: PrivacySettings
    public var filterListVersions: [String: String]
    private let hasPrivacyError: Bool
    public var layoutSummary: String
    public var siteShieldsEnabled: Bool?
    public var siteOverridesSummary: String?
    public var activePageModes: [String]
    private let lastPageError: String?
    public var metricKitReportCount: Int
    public var devDiagnosticLogTail: String?

    public init(
        appName: String = "Xenon Browser",
        appVersion: String,
        buildNumber: String,
        osVersion: String,
        deviceModel: String,
        viewportSummary: String,
        searchEngineName: String,
        privacy: PrivacySettings,
        filterListVersions: [String: String] = [:],
        privacyError: String? = nil,
        layoutSummary: String,
        siteShieldsEnabled: Bool? = nil,
        siteOverridesSummary: String? = nil,
        activePageModes: [String] = [],
        lastPageError: PageError? = nil,
        metricKitReportCount: Int = 0,
        devDiagnosticLogTail: String? = nil
    ) {
        self.appName = appName
        self.appVersion = appVersion
        self.buildNumber = buildNumber
        self.osVersion = osVersion
        self.deviceModel = deviceModel
        self.viewportSummary = viewportSummary
        self.searchEngineName = searchEngineName
        self.privacy = privacy
        self.filterListVersions = filterListVersions
        // Compiler errors can quote site exceptions. Record only whether compilation failed.
        hasPrivacyError = privacyError?.isEmpty == false
        self.layoutSummary = layoutSummary
        self.siteShieldsEnabled = siteShieldsEnabled
        self.siteOverridesSummary = siteOverridesSummary
        self.activePageModes = activePageModes
        // Localized errors can name a host even when they contain no URL.
        self.lastPageError = lastPageError.map { "\($0.kind.rawValue) (\($0.domain) \($0.code))" }
        self.metricKitReportCount = metricKitReportCount
        self.devDiagnosticLogTail = devDiagnosticLogTail
    }

    /// The version with its build, which tells rebuilds of one version apart.
    public var versionText: String { "\(appVersion) (\(buildNumber))" }

    public var formattedText: String {
        var shieldFlags: [String] = []
        if privacy.blockAds { shieldFlags.append("ads") }
        if privacy.blockTrackers { shieldFlags.append("trackers") }
        if privacy.blockThirdPartyCookies { shieldFlags.append("3p cookies") }
        if privacy.blockFingerprinting { shieldFlags.append("fingerprinting") }
        if privacy.blockScripts { shieldFlags.append("scripts") }
        if privacy.upgradeConnections { shieldFlags.append("HTTPS upgrade") }
        if privacy.sendGlobalPrivacyControl { shieldFlags.append("GPC") }
        if privacy.sendDoNotTrack { shieldFlags.append("DNT") }
        let shieldDetail = shieldFlags.isEmpty ? "none" : shieldFlags.joined(separator: ", ")

        var lines = [
            "\(appName) \(versionText)",
            "System: \(osVersion)",
            "Device: \(deviceModel)",
            "Viewport: \(viewportSummary)",
            "Search: \(searchEngineName)",
            "Shields: \(privacy.shieldLevel.rawValue) (\(shieldDetail))",
            "Layout: \(layoutSummary)",
        ]

        if !filterListVersions.isEmpty {
            let formatted = filterListVersions.keys.sorted().map { "\($0)=\(filterListVersions[$0] ?? "")" }.joined(separator: ", ")
            lines.append("Filter lists: \(formatted)")
        }
        if hasPrivacyError {
            lines.append("Privacy rule error: Could not compile rules")
        }
        if let siteShieldsEnabled {
            lines.append("Site blockers: \(siteShieldsEnabled ? "on" : "off")")
        }
        if let siteOverridesSummary, !siteOverridesSummary.isEmpty {
            lines.append("Site overrides: \(siteOverridesSummary)")
        }
        if !activePageModes.isEmpty {
            lines.append("Active page modes: \(activePageModes.joined(separator: ", "))")
        }
        if let lastPageError {
            lines.append("Last page error: \(lastPageError)")
        }
        if metricKitReportCount > 0 {
            lines.append("MetricKit crash/hang reports attached: \(metricKitReportCount)")
        }
        if let devLog = devDiagnosticLogTail?.trimmingCharacters(in: .whitespacesAndNewlines), !devLog.isEmpty {
            lines.append("--- Dev Diagnostic Log ---")
            lines.append(Self.sanitizeDevLog(devLog))
        }

        return lines.joined(separator: "\n").utf16Prefix(Self.characterLimit)
    }

    /// Remove page data before attaching the Dev trace. Preserve timings and error codes.
    public static func sanitizeDevLog(_ raw: String) -> String {
        // These trace labels look like hosts. Exempt only complete names, never a domain with the same prefix.
        let event = #"BrowserWebView\.(?:makeUIView|dismantleUIView)|PageHost\.(?:didMoveToWindow|layoutSubviews)"#
        let label = #"(?:(?:\#(event))(?=\s|$)|webView\.superview=)"#
        return raw.replacingOccurrences(
            of: #"(?i)("(?:href|title)"\s*:\s*)"(?:[^"\\]|\\.)*""#,
            with: #"$1"<redacted>""#, options: .regularExpression
        ).replacingOccurrences(
            of: #"\bmsg=.*"#, with: "msg=<redacted>", options: .regularExpression
        ).replacingOccurrences(
            of: #"(?i)\b(?:data:.*|[a-z][a-z0-9+.-]*://[^\s"]+)"#,
            with: "<redacted-url>", options: .regularExpression
        ).replacingOccurrences(
            of: #"\b(?!\#(label))(?:[\p{L}\p{N}-]+\.)+[\p{L}][\p{L}\p{N}-]*\b"#,
            with: "<redacted-host>", options: .regularExpression
        )
    }
}

/// Manages Xenon's persistent feedback draft, staged images, MetricKit summaries, and idempotent delivery.
@MainActor
@Observable
public final class XenonFeedbackStore {
    public static let repositoryURL = URL(string: "https://github.com/xenonbrowser/browser")!
    public static let appId = "xenon"
    public static let storageKey = "xenon.feedback.draft.v1"
    private static let recoveryKey = "xenon.feedback.privateRecovery.v1"
    private var diagnosticReports: [FeedbackDiagnosticReport] = []
    public private(set) var reviewingLegacyReport = false

    public private(set) var draft: XenonFeedbackDraft
    public private(set) var pendingBody: Data? {
        didSet { decodedPending = nil }
    }
    @ObservationIgnored private var decodedPending: Result<FeedbackSubmissionPayload, Error>?
    public private(set) var isSending = false
    private var retrying = false
    public var alreadyReceived: Bool { draft.alreadyReceived == true }
    public private(set) var error: String?
    public private(set) var imageError: String?
    public private(set) var confirmation: FeedbackConfirmation?

    public let reports: FeedbackReports?
    private var selection: FeedbackFollowChoice?
    private var pendingFollow: Bool?
    private var preparingFollow = false
    private var pendingOrigin: URL?
    private var rememberAt: Int?
    public private(set) var requestedFollow = false
    public private(set) var receiptUnavailable = false
    private var confirmedRequest: UUID?
    public var followingConfirmation: Bool {
        guard let confirmedRequest else { return false }
        return reports?.items.contains { $0.id == confirmedRequest } == true
    }
    public var offersFollow: Bool {
        guard !temporary, !reviewingLegacyReport, draft.pageContext?.isPrivate != true,
              draft.usesAITriage, isAvailable, !isLocked else { return false }
        return reports?.canEnroll == true
    }
    public var followChoice: FeedbackFollowChoice {
        get {
            guard offersFollow else { return .never }
            if reports?.always == true { return selection == .skip || selection == .never ? .skip : .always }
            return selection == .skip ? .never : selection ?? .never
        }
        set {
            guard offersFollow, isEditable else { return }
            selection = newValue
        }
    }

    // Every window has its own composer, but the draft and staged files are shared.
    private var savedRevision: Data?
    private var refused: Bool
    public private(set) var privatePageURL: URL?
    private var privateImages: [UUID: Data]?
    private var temporary: Bool { privateImages != nil }
    // Private edits never advance the on-disk revision. Only the sheet that resumed
    // a report may use its files. A dismissed sheet releases ownership when its
    // last in-flight task finishes, without retaining any private content.
    private static let privateEditors = NSMapTable<NSUUID, XenonFeedbackStore>.strongToWeakObjects()
    private var savedPrivateReport: StoredState?
    private var resumed = false
    public var includePrivateURL = true
    private let client: FeedbackClient?
    private let attestor: FeedbackAttestor?
    private let defaults: UserDefaults
    private let directory: URL
    private let diagnosticStore: FeedbackDiagnosticStore
    private let nowProvider: @Sendable () -> Date

    private struct StoredState: Codable {
        var draft: XenonFeedbackDraft
        var pendingBody: Data?
        var refused: Bool
        var pendingFollow: Bool?
        var preparingFollow: Bool?
        var pendingOrigin: URL?
        var rememberAt: Int?
        var approvedRetry: Bool?
        var reviewingLegacyReport: Bool?

        /// Older drafts had a title of their own, which now starts the message.
        private struct Titled: Decodable {
            struct Draft: Decodable { var title: String? }
            var draft: Draft
        }

        static func restore(_ data: Data?) -> Self? {
            guard let data, var state = try? JSONDecoder().decode(Self.self, from: data) else { return nil }
            // Pre-permission bytes contain a persistent ID and may already have arrived.
            // Recover only the editable fields, retaining the request ID for deduplication.
            if state.pendingBody != nil && state.approvedRetry != true {
                state.pendingBody = nil
                state.reviewingLegacyReport = true
                state.refused = false
            }
            if let title = try? JSONDecoder().decode(Titled.self, from: data).draft.title, !title.isEmpty {
                state.draft.notes = [title, state.draft.notes].filter { !$0.isEmpty }.joined(separator: "\n")
            }
            return state
        }
    }

    // Older builds stored one redacted private draft. Keep its exact bytes at the
    // front so appending another recovery never invalidates an active editor.
    private static func recoveries(in defaults: UserDefaults) -> [Data] {
        let stored = defaults.object(forKey: recoveryKey)
        if let single = stored as? Data { return [single] }
        return stored as? [Data] ?? []
    }

    // All windows share one directory. Queue one sweep before its first write, never
    // between a later window's write and the main actor recording the new image.
    private static var checkedDirectories: Set<URL> = []

    private static func reclaimImages(in directory: URL, defaults: UserDefaults) {
        guard directory != defaultDirectory || defaults === UserDefaults.standard,
              checkedDirectories.insert(directory).inserted else { return }
        let regular = defaults.data(forKey: storageKey)
        let reports = recoveries(in: defaults) + [regular].compactMap { $0 }
        PreparedFeedbackImage.files.async {
            var keep = Set<String>()
            for report in reports {
                // An unreadable draft might still own files that a later build can recover.
                guard let state = StoredState.restore(report) else { return }
                keep.formUnion(state.draft.images.map(\.fileName))
            }
            let manager = FileManager.default
            guard let files = try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey]) else { return }
            for file in files where !keep.contains(file.lastPathComponent) {
                guard ["jpg", "png"].contains(file.pathExtension),
                      UUID(uuidString: file.deletingPathExtension().lastPathComponent) != nil,
                      (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
                try? manager.removeItem(at: file)
            }
        }
    }

    private static func saveRecoveries(_ copies: [Data], in defaults: UserDefaults) {
        switch copies.count {
        case 0: defaults.removeObject(forKey: recoveryKey)
        case 1: defaults.set(copies[0], forKey: recoveryKey)
        default: defaults.set(copies, forKey: recoveryKey)
        }
    }

    public nonisolated static var defaultDirectory: URL {
        URL.applicationSupportDirectory.appending(path: "XenonFeedback", directoryHint: .isDirectory)
    }

    public init(
        endpoint: FeedbackEndpoint?,
        transport: @escaping FeedbackClient.Transport = FeedbackClient.defaultTransport,
        device: any DeviceAttestation = AppleDeviceAttestation(),
        defaults: UserDefaults = .standard,
        directory: URL = XenonFeedbackStore.defaultDirectory,
        diagnosticStore: FeedbackDiagnosticStore = .shared,
        nowProvider: @escaping @Sendable () -> Date = { .now },
        reports: FeedbackReports? = nil
    ) {
        self.reports = reports
        let client = endpoint.map { FeedbackClient(endpoint: $0, transport: FeedbackClient.anonymous(transport)) }
        self.client = client
        self.attestor = client.map {
            FeedbackAttestor(device: device, client: $0, keyStore: UserDefaultsFeedbackKeyStore(defaults: defaults))
        }
        self.defaults = defaults
        self.directory = directory
        self.diagnosticStore = diagnosticStore
        self.nowProvider = nowProvider

        Self.typing.object(forKey: defaults)?.flushEdits()
        Self.reclaimImages(in: directory, defaults: defaults)
        let data = defaults.data(forKey: Self.storageKey)
        var stored = StoredState.restore(data)
        // Older versions saved a redacted private draft in the ordinary slot. Preserve it
        // before opening another topic can replace it. Locked requests keep their exact retry path.
        if let old = stored, old.pendingBody == nil, old.draft.pageContext?.isPrivate == true {
            if old.draft.hasContent, let recovered = try? JSONEncoder().encode(old) {
                var copies = Self.recoveries(in: defaults)
                if !copies.contains(where: { StoredState.restore($0)?.draft.requestId == old.draft.requestId }) {
                    copies.append(recovered)
                    Self.saveRecoveries(copies, in: defaults)
                }
            }
            defaults.removeObject(forKey: Self.storageKey)
            stored = nil
        }
        savedRevision = stored == nil ? nil : data
        self.draft = stored?.draft ?? XenonFeedbackDraft()
        self.pendingBody = stored?.pendingBody
        pendingFollow = stored?.pendingFollow
        preparingFollow = stored?.preparingFollow == true
        pendingOrigin = stored?.pendingOrigin
        rememberAt = stored?.rememberAt
        self.refused = stored?.refused ?? false
        reviewingLegacyReport = stored?.reviewingLegacyReport == true
        if reviewingLegacyReport && stored?.approvedRetry == nil { persist() }
        if pendingBody != nil {
            self.error = FeedbackClient.unconfirmedGuidance
        } else if !draft.images.isEmpty {
            let images = draft.images
            Task { [weak self] in
                let missing = await Task.detached {
                    images.filter { !FileManager.default.fileExists(atPath: $0.url(in: directory).path) }
                }.value
                guard let self, !missing.isEmpty, isEditable, !isSending else { return }
                draft.images.removeAll { missing.contains($0) }
            }
        }
    }

    private var isCrashReport = false

    /// Private and crash reports own their drafts and retry bytes only while the sheet is open.
    private init(temporaryDraft: XenonFeedbackDraft, sharing source: XenonFeedbackStore) {
        reports = nil
        client = source.client
        attestor = source.attestor
        defaults = source.defaults
        diagnosticStore = source.diagnosticStore
        nowProvider = source.nowProvider
        directory = source.directory
        privateImages = [:]
        refused = false
        draft = temporaryDraft
    }

    /// Never borrow a saved draft, private recovery, page address or screenshot.
    public convenience init(crashReportSharing source: XenonFeedbackStore) {
        self.init(temporaryDraft: XenonFeedbackDraft(notes: "Xenon closed unexpectedly.", areas: [.crashOrFreeze]),
                  sharing: source)
        isCrashReport = true
    }

    public convenience init(privateGeneralSharing source: XenonFeedbackStore) {
        self.init(temporaryDraft: XenonFeedbackDraft(), sharing: source)
    }

    public convenience init(privateReportFor url: URL?, sharing source: XenonFeedbackStore) {
        let context = XenonPageContext(url: url, isPrivate: true)
        self.init(temporaryDraft: XenonFeedbackDraft(mode: .pageProblem, pageContext: context), sharing: source)
        let recovery = Self.recoveries(in: defaults).first
        savedRevision = recovery
        savedPrivateReport = StoredState.restore(recovery)
        if let url, url.isWebAddress,
           var parts = URLComponents(url: PageError.sanitizeURL(url), resolvingAgainstBaseURL: false) {
            parts.query = nil
            parts.fragment = nil
            privatePageURL = parts.url
        }
    }

    public var canResumePrivateReport: Bool {
        savedPrivateReport != nil && !resumed && isEditable && !draft.hasContent
    }

    public func resumePrivateReport() {
        guard canResumePrivateReport, let savedPrivateReport else { return }
        let key = savedPrivateReport.draft.requestId as NSUUID
        guard Self.recoveries(in: defaults).first == savedRevision else {
            self.savedPrivateReport = nil
            error = "This saved report is no longer available."
            return
        }
        guard Self.privateEditors.object(forKey: key) == nil else {
            error = "This report is open in another window. Close it there before resuming here."
            return
        }
        Self.privateEditors.setObject(self, forKey: key)
        error = nil
        // The previous version did not retain the original private page address.
        privatePageURL = nil
        includePrivateURL = false
        reviewingLegacyReport = savedPrivateReport.reviewingLegacyReport == true
        draft = savedPrivateReport.draft
        refused = savedPrivateReport.refused
        resumed = true
    }

    public var isAvailable: Bool { client != nil }
    public var isLocked: Bool { pendingBody != nil }
    public var isEditable: Bool { !isSending && !isLocked }
    private var submissionBody: String {
        draft.reportBody(privateURL: includePrivateURL ? privatePageURL : nil)
    }

    public var validationError: String? {
        if let error = draft.validationError { return error }
        if submissionBody.utf16.count > XenonFeedbackDraft.bodyLimit {
            return "Shorten the message or turn off Include Page URL."
        }
        return nil
    }

    public var canSend: Bool {
        if offersFollow, let reports, !reports.loaded && !reports.unavailable { return false }
        return isAvailable && !isSending && (isLocked || (draft.usesAITriage && !alreadyReceived
            && draft.isComplete && validationError == nil))
    }

    public var metricKitReportCount: Int { diagnosticReports.count }

    public func prepareDiagnostics() async {
        guard isEditable, draft.includeDiagnostics else { return }
        let requestID = draft.requestId
        let reports = await Task.detached { [diagnosticStore, nowProvider] in
            diagnosticStore.recent(now: nowProvider()).map(\.report)
        }.value
        guard !Task.isCancelled, draft.requestId == requestID, isEditable,
              draft.includeDiagnostics else { return }
        diagnosticReports = isCrashReport ? reports.filter { $0.kind == .crash } : reports
    }

    public func imageURL(for image: PreparedFeedbackImage) -> URL {
        image.url(in: directory)
    }

    /// Prepared private photos live only in this sheet. Disk reads are limited to ordinary
    /// attachments and the files belonging to a recovered report from an older build.
    public func imageData(for image: PreparedFeedbackImage) async -> Data? {
        if let data = privateImages?[image.id] { return data }
        guard !temporary || (resumed && savedPrivateReport?.draft.images.contains(image) == true) else { return nil }
        let url = imageURL(for: image)
        return await Task.detached { try? Data(contentsOf: url) }.value
    }

    private func removeFiles(_ images: [PreparedFeedbackImage]) {
        for image in images { image.discard(from: directory) }
    }

    private var revisionMatches: Bool {
        if temporary && !resumed { return true }
        if temporary { return Self.recoveries(in: defaults).first == savedRevision }
        if let writer = Self.typing.object(forKey: defaults), writer !== self { writer.flushEdits() }
        return defaults.data(forKey: Self.storageKey) == savedRevision
    }

    private func checkRevision() -> Bool {
        guard !revisionMatches else { return true }
        error = "This report changed in another window. Close and reopen feedback to review the latest copy."
        return false
    }

    /// Starts a presentation on the latest saved draft. False when a report that may have arrived must be shown first.
    private func beginEditing() -> Bool {
        confirmation = nil
        selection = nil
        requestedFollow = false
        confirmedRequest = nil
        receiptUnavailable = false
        if !temporary, !isSending, !revisionMatches {
            savedRevision = defaults.data(forKey: Self.storageKey)
            let latest = StoredState.restore(savedRevision)
            draft = latest?.draft ?? XenonFeedbackDraft()
            pendingBody = latest?.pendingBody
            pendingFollow = latest?.pendingFollow
            preparingFollow = latest?.preparingFollow == true
            pendingOrigin = latest?.pendingOrigin
            rememberAt = latest?.rememberAt
            refused = latest?.refused ?? false
            reviewingLegacyReport = latest?.reviewingLegacyReport == true
            error = isLocked ? FeedbackClient.unconfirmedGuidance : nil
            diagnosticReports = []
            // A sibling may have sent or discarded the old draft. Apply the requested
            // topic as on a fresh open, with locked and legacy copies still protected.
        }
        imageError = nil
        guard isEditable else { return false }
        diagnosticReports = []
        return !reviewingLegacyReport
    }

    /// Fills a new report from one whose fix didn’t work. An unfinished or unconfirmed report stays
    /// as it is and is shown first.
    public func open(stillHappening report: FollowedReport) {
        guard beginEditing(), !draft.hasContent, draft.areas.isEmpty else { return }
        edit { $0 = XenonFeedbackDraft(stillHappening: report, choicesFrom: $0) }
    }

    public func open(mode: XenonFeedbackMode, pageContext: XenonPageContext?) {
        guard beginEditing() else { return }
        let normalizedContext = mode == .pageProblem ? pageContext : nil
        let contextChanged = draft.mode != mode || draft.pageContext != normalizedContext
        let previousImages = draft.images
        if edit({ $0.open(mode: mode, pageContext: pageContext) }), contextChanged {
            if temporary { privateImages?.removeAll() } else { removeFiles(previousImages) }
        }
    }

    /// A snapshot for the system composer. Never export an intake request, its identifiers or staged photos.
    public struct SupportEmail: Identifiable, Sendable {
        public static let recipient = "support@xenonbrowser.com"
        public static let filename = "Xenon Diagnostics.txt"
        public let id: UUID
        public let subject: String
        public let body: String
        public let diagnostics: Data?

        public var fallbackURL: URL? {
            var parts = URLComponents()
            parts.scheme = "mailto"
            parts.path = Self.recipient
            parts.queryItems = [URLQueryItem(name: "subject", value: subject), URLQueryItem(name: "body", value: body)]
            parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
            return parts.url
        }
    }

    private var fallbackTitle: String {
        draft.reportTitle.isEmpty ? "Xenon Browser feedback" : draft.reportTitle
    }

    public func supportEmail(snapshot: XenonDiagnosticsSnapshot?) async -> SupportEmail {
        // Use the new mail draft's identity, never the session marker or feedback request ID.
        let id = UUID()
        let crash = isCrashReport || (draft.kind == .bug && draft.picks(.crashOrFreeze))
        let subject = crash ? "Xenon Crash Report - \(id.uuidString)" : fallbackTitle
        let body = draft.sharedSite == nil ? draft.notes : draft.reportBody
        let preview = diagnosticsPreview(snapshot: snapshot)
        let reports = diagnosticReports
        return await Task.detached {
            var file = preview.map { Data($0.utf8) }
            if file != nil, !reports.isEmpty, let stacks = try? JSONEncoder().encode(reports) {
                file?.append(Data("\n\n".utf8))
                file?.append(stacks)
            }
            return SupportEmail(id: id, subject: subject, body: body, diagnostics: file)
        }.value
    }

    /// Fallback GitHub Issues URL used only in builds where `XENON_FEEDBACK_ORIGIN` is unset.
    /// Respects the user's site-sharing and Private-tab rules by using only `draft.reportTitle` and `draft.reportBody`.
    public func githubFallbackURL(diagnostics: String? = nil) -> URL? {
        var components = URLComponents(url: Self.repositoryURL.appending(path: "issues/new"), resolvingAgainstBaseURL: false)
        let title = fallbackTitle
        var bodyParts: [String] = []
        if !draft.reportBody.isEmpty { bodyParts.append(draft.reportBody) }
        if draft.includeDiagnostics, let diagnostics, !diagnostics.isEmpty {
            bodyParts.append("```\n\(diagnostics)\n```")
        }
        var items = [URLQueryItem(name: "title", value: title)]
        if !bodyParts.isEmpty {
            items.append(URLQueryItem(name: "body", value: bodyParts.joined(separator: "\n\n")))
        }
        components?.queryItems = items
        return components?.url
    }

    @discardableResult
    public func edit(_ mutate: (inout XenonFeedbackDraft) -> Void) -> Bool {
        guard isEditable, checkRevision() else { return false }
        var updated = draft
        mutate(&updated)
        guard updated != draft else { return false }
        if refused {
            updated.requestId = UUID()
            refused = false
            error = nil
        }
        var textEdit = draft
        textEdit.notes = updated.notes
        draft = updated
        if !temporary, updated == textEdit {
            scheduleSave()
        } else {
            persist()
        }
        return true
    }

    /// Bind the whole selection before the picker or page snapshot provider suspends. `visibleAreaOnly` is read once
    /// the image has arrived, and saved with it. A `wholePage` capture keeps its size, so its text stays readable.
    public func imageImporter(format: FeedbackImageFormat, wholePage: Bool = false,
                              visibleAreaOnly: @escaping @MainActor () -> Bool = { false })
        -> @MainActor (Data?) async -> Void {
        let requestID = draft.requestId
        // Clear an old error once per selection. A later success must not hide a failed sibling.
        imageError = nil
        return { [weak self] data in
            guard let self, !Task.isCancelled, self.draft.requestId == requestID, self.isEditable else { return }
            guard let data else {
                self.imageError = format == .png
                    ? "Couldn’t capture this page. Try again or choose a photo."
                    : "Couldn’t load a photo. Try choosing it again."
                return
            }
            await self.addImage(data, format: format, wholePage: wholePage, visibleAreaOnly: visibleAreaOnly())
        }
    }

    /// Stage the replacement before changing the draft. A failed or stale save
    /// must leave the original attachment and its position intact.
    public func replaceImage(_ original: PreparedFeedbackImage, with data: Data) async -> Bool {
        guard let format = FeedbackImageFormat(rawValue: original.contentType) else { return false }
        return await addImage(data, format: format, replacing: original)
    }

    @discardableResult
    func addImage(_ data: Data, format: FeedbackImageFormat = .jpeg, wholePage: Bool = false, visibleAreaOnly: Bool = false,
                  replacing original: PreparedFeedbackImage? = nil) async -> Bool {
        guard isEditable else { return false }
        guard original != nil || draft.remainingImageSlots > 0 else {
            imageError = "Attach up to \(XenonFeedbackDraft.maxImages) images."
            return false
        }
        let requestID = draft.requestId
        func stillEditing() -> Bool {
            guard !Task.isCancelled, draft.requestId == requestID, isEditable, checkRevision() else { return false }
            if let original { return draft.images.contains(original) }
            return draft.remainingImageSlots > 0
        }
        // Markup returns the attachment at the size it was prepared to.
        let keepsSize = wholePage || original != nil
        let prepared = await Task.detached {
            keepsSize ? FeedbackImagePreparer.prepareKeepingSize(data, format: format)
                : FeedbackImagePreparer.prepare(data, format: format)
        }.value
        guard stillEditing() else { return false }
        guard let prepared else {
            if original == nil { imageError = "This image could not be used." }
            return false
        }
        let image = prepared.image
        if !temporary {
            do {
                try await image.stage(prepared.data, in: directory)
            } catch {
                if stillEditing(), original == nil { imageError = "This image could not be saved." }
                return false
            }
        }
        // The sheet can close or another window can edit the draft during the write.
        guard stillEditing(), edit({ draft in
            if format == .png || original.map(draft.isPageScreenshot) == true { draft.notePageScreenshot(image) }
            if let original {
                guard let index = draft.images.firstIndex(of: original) else { return }
                draft.images[index] = image
                // A marked-up screenshot still stops at the visible area.
                if draft.visibleAreaImages?.contains(original.id) == true { draft.noteVisibleArea(in: image) }
            } else {
                draft.images.append(image)
                if visibleAreaOnly { draft.noteVisibleArea(in: image) }
            }
        }) else {
            if !temporary { image.discard(from: directory) }
            return false
        }
        privateImages?[image.id] = prepared.data
        if let original {
            if temporary { privateImages?[original.id] = nil } else { original.discard(from: directory) }
        }
        return true
    }

    public func removeImage(_ id: UUID) {
        guard isEditable, let removed = draft.images.first(where: { $0.id == id }) else { return }
        guard edit({ $0.images.removeAll { $0.id == id } }) else { return }
        if temporary { privateImages?[id] = nil } else { removed.discard(from: directory) }
    }

    private var pendingPayload: FeedbackSubmissionPayload? {
        guard let pendingBody else { return nil }
        if decodedPending == nil {
            decodedPending = Result { try JSONDecoder().decode(FeedbackSubmissionPayload.self, from: pendingBody) }
        }
        return try? decodedPending?.get()
    }

    /// The version text the report will send, or nil when it sends none.
    public func versionPreview(snapshot: XenonDiagnosticsSnapshot?) -> String? {
        if isLocked { return pendingPayload?.client.appVersion }
        return draft.sendsVersion ? snapshot?.versionText : nil
    }

    public func diagnosticsPreview(snapshot: XenonDiagnosticsSnapshot?) -> String? {
        if isLocked { return pendingPayload?.diagnostics }
        guard draft.includeDiagnostics else { return nil }
        if isCrashReport, let snapshot {
            // Never include navigation traces or free-form errors, even in a Dev build.
            return """
            Xenon Browser \(snapshot.versionText)
            System: \(snapshot.osVersion)
            Device: \(snapshot.deviceModel)
            Unexpected close while active
            Recent MetricKit crash reports attached: \(metricKitReportCount)
            """
        }
        var preview = snapshot
        preview?.metricKitReportCount = metricKitReportCount
        return preview?.formattedText
    }

    public func buildPayload(snapshot: XenonDiagnosticsSnapshot?) -> FeedbackSubmissionPayload {
        let diagReports = draft.includeDiagnostics ? diagnosticReports : []
        let effectiveSnapshot = draft.includeDiagnostics ? snapshot : nil

        return FeedbackSubmissionPayload(
            requestId: draft.requestId,
            kind: draft.reportKind,
            title: draft.reportTitle,
            body: submissionBody,
            client: FeedbackClientMetadata(
                platform: "ios",
                appVersion: versionPreview(snapshot: snapshot),
                osVersion: effectiveSnapshot?.osVersion,
                deviceModel: effectiveSnapshot?.deviceModel,
                diagnosticReports: diagReports.isEmpty ? nil : diagReports
            ),
            diagnostics: diagnosticsPreview(snapshot: effectiveSnapshot),
            attachments: draft.images.isEmpty ? nil : draft.images.map(\.manifest)
        )
    }

    /// Send authorizes the report as shown. Freeze the bytes before any asynchronous attachment reads.
    public func send(snapshot: XenonDiagnosticsSnapshot? = nil) async {
        guard canSend, let client, let attestor else { return }
        confirmation = nil
        let body = pendingBody ?? buildPayload(snapshot: snapshot).encoded()
        let choice = followChoice
        let follow = isLocked ? pendingFollow == true : choice == .once || choice == .always
        let revision = isLocked ? rememberAt : choice == .always && reports?.always == false ? reports?.preferenceRevision : nil
        let id = draft.requestId
        isSending = true
        retrying = isLocked
        // Keep the unsent report warning visible during a retry.
        if !retrying { error = nil }
        defer { isSending = false }

        var attachmentData: [Data] = []
        for image in draft.images {
            guard let bytes = await imageData(for: image) else {
                // Already submitted reports can still be confirmed. Never shift later attachments
                // into a missing image’s position when retrying the original payload.
                if isLocked { break }
                imageError = "A screenshot is unavailable. Remove it and try again."
                return
            }
            attachmentData.append(bytes)
        }

        // Another window can edit or discard the draft while attachments are being read.
        guard checkRevision() else { return }
        let wasLocked = isLocked
        if pendingBody == nil {
            pendingBody = body
            pendingFollow = follow ? true : nil
            preparingFollow = follow
            pendingOrigin = follow ? client.endpoint.origin : nil
            rememberAt = revision
            persist()
        }

        // Another window must neither send nor discard this report until it is answered.
        guard reports?.beginSending(id) != false else {
            error = "This report can’t be retried right now. Try again later."
            return
        }
        defer { reports?.endSending(id) }

        requestedFollow = follow
        receiptUnavailable = false
        let outcome: FeedbackDeliveryOutcome
        if follow {
            let mayHavePosted = wasLocked && !preparingFollow
            guard let reports, pendingOrigin == nil || pendingOrigin == client.endpoint.origin,
                  mayHavePosted || reports.canEnroll,
                  let payload = pendingPayload,
                  payload.requestId == id.uuidString.lowercased() else {
                error = "This report can’t be retried right now. Try again later."
                return
            }
            outcome = await reports.deliver(payload, attachments: attachmentData, attestor: attestor,
                                            retry: mayHavePosted, authorize: { [self] in
                guard checkRevision(), draft.requestId == id, isLocked else { return false }
                if preparingFollow {
                    preparingFollow = false
                    persist()
                }
                return true
            })
            if case .confirmed(let sent) = outcome, sent.follow == .accepted {
                confirmedRequest = id
                receiptUnavailable = !(await reports.confirm(sent, id: id, date: nowProvider(),
                                                              title: draft.followedTitle, message: draft.followedMessage, rememberAt: revision))
                if receiptUnavailable {
                    confirmation = sent
                    error = "Sent. Retry to finish saving the receipt on this device."
                    return
                }
            } else if case .unconfirmed = outcome, preparingFollow, await reports.hasPending(id) == false {
                // Negotiation or secure storage failed before the first signed POST.
                guard checkRevision() else { return }
                pendingBody = nil
                error = "Couldn’t prepare a receipt. Try again or choose Don’t follow."
                persist()
                return
            }
        } else {
            outcome = await client.deliver(body: body, attachments: attachmentData, attestor: attestor,
                                           previouslyUnconfirmed: wasLocked)
        }

        guard checkRevision() else {
            if case .confirmed(let sent) = outcome { confirmation = sent }
            return
        }
        switch outcome {
        case .confirmed(let sent):
            let origin = pendingOrigin
            clearReport()
            confirmation = sent
            if follow { await reports?.finish(id, origin: origin) }
        case .conflict:
            pendingBody = nil
            error = nil
            // A conflict confirms this ID is in use. Never offer the same draft under a fresh ID.
            reviewingLegacyReport = true
            draft.alreadyReceived = true
            persist()
        case .refused(let refusal, let unconfirmed):
            if unconfirmed {
                error = FeedbackClient.userMessage(for: refusal) + "\n" + FeedbackClient.unconfirmedGuidance
            } else {
                pendingBody = nil
                refused = !reviewingLegacyReport
                error = FeedbackClient.userMessage(for: refusal)
            }
            persist()
        case .unconfirmed(let underlying):
            if !wasLocked && underlying is FeedbackAttestor.UnsupportedError {
                pendingBody = nil
                error = FeedbackClient.userMessage(for: underlying)
            } else {
                error = FeedbackClient.unconfirmedGuidance
            }
            persist()
        }
    }

    /// An earlier send of this report may have arrived. Holds through a retry, but not through the first send.
    public var mayHaveArrived: Bool { reviewingLegacyReport || (isLocked && (!isSending || retrying)) }

    public var canDiscard: Bool {
        mayHaveArrived && !isSending && reports?.isSending(draft.requestId) != true
    }

    @discardableResult
    public func discardLegacyReport() -> Bool {
        guard canDiscard, checkRevision() else { return false }
        if isLocked, pendingFollow == true, let reports {
            let id = draft.requestId
            let origin = pendingOrigin
            Task { await reports.finish(id, origin: origin) }
        }
        clearReport()
        return true
    }

    private func clearReport() {
        cancelSave()
        diagnosticReports = []
        if !temporary {
            defaults.removeObject(forKey: Self.storageKey)
            removeFiles(draft.images)
        } else if resumed, let savedPrivateReport {
            Self.privateEditors.removeObject(forKey: savedPrivateReport.draft.requestId as NSUUID)
            Self.saveRecoveries(Array(Self.recoveries(in: defaults).dropFirst()), in: defaults)
            removeFiles(savedPrivateReport.draft.images)
            self.savedPrivateReport = nil
        }
        savedRevision = nil
        privateImages?.removeAll()
        draft = XenonFeedbackDraft()
        selection = nil
        reviewingLegacyReport = false
        pendingBody = nil
        pendingFollow = nil
        preparingFollow = false
        pendingOrigin = nil
        rememberAt = nil
        refused = false
        error = nil
        imageError = nil
    }

    // The shared draft has only one writer. An editor opening in another window must
    // see the pending text before checking its own revision or taking ownership.
    private static let typing = NSMapTable<UserDefaults, XenonFeedbackStore>.weakToWeakObjects()
    @ObservationIgnored private var pendingSave: Task<Void, Never>?

    private func cancelSave() {
        pendingSave?.cancel()
        pendingSave = nil
        if Self.typing.object(forKey: defaults) === self { Self.typing.removeObject(forKey: defaults) }
    }

    public func flushEdits() {
        guard pendingSave != nil else { return }
        guard checkRevision() else { cancelSave(); return }
        persist()
    }

    private func scheduleSave() {
        pendingSave?.cancel()
        Self.typing.setObject(self, forKey: defaults)
        pendingSave = Task {
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            let state = storedState
            let data = await Task.detached(priority: .utility) { try? JSONEncoder().encode(state) }.value
            guard !Task.isCancelled else { return }
            cancelSave()
            if checkRevision(), let data { commit(data) }
        }
    }

    private var storedState: StoredState {
        StoredState(draft: draft, pendingBody: pendingBody, refused: refused,
                    pendingFollow: pendingBody == nil ? nil : pendingFollow,
                    preparingFollow: pendingBody != nil && preparingFollow ? true : nil,
                    pendingOrigin: pendingBody == nil ? nil : pendingOrigin,
                    rememberAt: pendingBody == nil ? nil : rememberAt,
                    approvedRetry: pendingBody != nil, reviewingLegacyReport: reviewingLegacyReport)
    }

    private func persist() {
        guard !temporary else { return }
        cancelSave()
        if let data = try? JSONEncoder().encode(storedState) { commit(data) }
    }

    private func commit(_ data: Data) {
        savedRevision = data
        defaults.set(data, forKey: Self.storageKey)
    }
}

extension FileManager {
    func createFeedbackDirectory(at directory: URL) throws {
        var folder = directory
        try createDirectory(at: folder, withIntermediateDirectories: true)
        var protection = URLResourceValues()
        protection.isExcludedFromBackup = true
        try folder.setResourceValues(protection)
    }
}

private extension FeedbackImagePreparer {
    /// The most pixels a whole page capture can have (`PageDocument.canDraw`).
    static let maxPixels = 16 * 1024 * 1024

    /// Limits the short side and the total pixels, so a tall page keeps its width. An image over the attachment
    /// limit becomes a JPEG, then shrinks until it fits.
    static func prepareKeepingSize(_ data: Data, format: FeedbackImageFormat) -> (image: PreparedFeedbackImage, data: Data)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Double,
              let height = properties[kCGImagePropertyPixelHeight] as? Double, width > 0, height > 0 else { return nil }
        let scale = min(1, Double(maxPixelSize) / min(width, height), (Double(maxPixels) / (width * height)).squareRoot())
        var longest = Int(max(width, height) * scale)
        // Each attempt frees its bitmap before the next one.
        func attempt(_ format: FeedbackImageFormat) -> (image: PreparedFeedbackImage, data: Data)? {
            autoreleasepool { prepare(data, format: format, maxPixelSize: longest) }
        }
        if format == .png, let png = attempt(.png) { return png }
        while longest > maxPixelSize {
            if let jpeg = attempt(.jpeg) { return jpeg }
            longest = longest * 3 / 4
        }
        return attempt(.jpeg)
    }
}

private extension PreparedFeedbackImage {
    static let files = DispatchQueue(label: "Xenon.feedback.images", qos: .userInitiated)

    func url(in directory: URL) -> URL { directory.appending(path: fileName) }

    func stage(_ data: Data, in directory: URL) async throws {
        try await withCheckedThrowingContinuation { continuation in
            Self.files.async {
                continuation.resume(with: Result {
                    try FileManager.default.createFeedbackDirectory(at: directory)
                    try data.write(to: url(in: directory), options: [.atomic, .completeFileProtection])
                })
            }
        }
    }

    func discard(from directory: URL) {
        let url = url(in: directory)
        Self.files.async { try? FileManager.default.removeItem(at: url) }
    }
}
