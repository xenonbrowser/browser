import FeedbackIntakeClient
import Foundation
import Observation
import Security
import os

/// Subscriptions are device choices. They never become fields on a request.
public enum ReportNotice: String, CaseIterable, Sendable {
    case issue, matched, started, closed, available, resolved

    // A new issue and a match share one subscription and one delivery slot. So do a fix and an issue
    // that needed no update, but a fix keeps its own slot per channel.
    fileprivate var choice: Self {
        switch self {
        case .matched: .issue
        case .resolved: .available
        default: self
        }
    }

    /// The notices with a choice of their own, in the order Settings search lists them.
    static var choices: [Self] { allCases.filter { $0.choice == $0 } }

    public static let pushKey = "xenon.feedback.backgroundPush"
    public var key: String { "xenon.feedback.notice." + choice.rawValue }
    public var title: String {
        switch self {
        case .issue, .matched: "Issue Created or Matched"
        case .started: "Work Started"
        case .closed: "Closed Without a Fix"
        case .available, .resolved: "Fix Available"
        }
    }

    public static func wantsPush(in defaults: UserDefaults) -> Bool {
        // Report Notifications brings Background Push with it. Only an explicit choice turns it off.
        defaults.bool(forKey: NoticeKind.reportAlertsKey) && defaults.object(forKey: pushKey) as? Bool ?? true
    }

    public var defaultEnabled: Bool { self != .started }

    public func enabled(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: key) as? Bool ?? defaultEnabled
    }

    /// Asks about a fix the device already has. Its report's page has the answer, Still Happening.
    public static let installedBody = "Your version of Xenon should already have the fix for an issue you reported. Still happening?"

    /// Only fixed milestone wording and a validated version can reach the Lock Screen.
    public func body(for event: FeedbackMilestone, on running: ReleaseNotes.Build) -> String {
        switch self {
        case .issue: return "A new issue was created from your report."
        case .matched: return "Your report matches an existing issue."
        case .started: return "Work started on an issue you reported."
        case .closed:
            switch event.reason {
            case .cannotReproduce: return "We couldn’t reproduce an issue you reported."
            case .outOfScope: return "An issue you reported is outside what Xenon will change."
            case .noAction, nil: return "An issue you reported was closed without a change."
            }
        case .available:
            let release = event.channels.first { $0.channel == running.channel }
            if let release, running.includes(release) { return Self.installedBody }
            return "A fix for an issue you reported is in Xenon \(release?.version ?? ""). Update to get it."
        case .resolved: return "An issue you reported is resolved. No app update is needed."
        }
    }

    /// One alert for several reports with news in the same refresh. It never names any of them.
    public static func bundleBody(count: Int) -> String { "\(count) reports you follow have updates." }
}

private extension FeedbackMilestone {
    // A merged fix is a My Reports status. Only an installable build alerts.
    var notice: ReportNotice? {
        switch stage {
        case .ticketCreated: .issue
        case .confirmedExisting: .matched
        case .inProgress: .started
        case .closedWithoutFix: .closed
        case .available: .available
        case .resolved: .resolved
        case .accepted, .fixReady: nil
        }
    }

    var noticeKeys: [String] {
        guard let notice else { return [] }
        return notice == .available ? channels.map { notice.rawValue + "." + $0.channel.rawValue } : [notice.choice.rawValue]
    }
}

extension ReleaseNotes {
    /// The build this device runs. Known without the bundled notes, so a background refresh can use it.
    public struct Build: Sendable {
        public let version: String
        public let number: String
        public let channel: FeedbackMilestone.Release.Channel

        public init(version: String, number: String, channel: FeedbackMilestone.Release.Channel) {
            self.version = version
            self.number = number
            self.channel = channel
        }

        /// Whether this build already has the report's fix.
        func hasFix(for item: FollowedReport) -> Bool {
            item.available(on: channel).map(includes) == true
        }

        /// Whether this build is the release or a later one.
        /// Another channel or a version that can't be compared never counts.
        func includes(_ release: FeedbackMilestone.Release) -> Bool {
            guard release.channel == channel,
                  let mine = versionNumbers(version), let fixed = versionNumbers(release.version),
                  let myBuild = versionNumbers(number), let fixedBuild = versionNumbers(release.build) else { return false }
            return mine == fixed ? !myBuild.lexicographicallyPrecedes(fixedBuild) : fixed.lexicographicallyPrecedes(mine)
        }
    }

    /// Index the actual bundled page off the main actor. A missing channel,
    /// mismatched build or duplicate anchor cannot identify a reported fix.
    public struct Installed: Sendable {
        public let build: Build
        /// In page order.
        private let uniqueAnchors: [String]

        public static func verified(_ data: Data, build: Build) -> Self? {
            guard let html = String(data: data, encoding: .utf8),
                  html.contains(#"<article class="wrap cl-single" data-installed="\#(build.channel.rawValue):\#(build.version):\#(build.number)">"#)
            else { return nil }
            let anchors = html.matches(of: /<li id="(note-[0-9a-f]{32})">/).map { String($0.1) }
            let copies = Dictionary(grouping: anchors, by: { $0 }).mapValues(\.count)
            return Self(build: build, uniqueAnchors: anchors.filter { copies[$0] == 1 })
        }

        /// The report's own entry on this page. A fix that shipped without a note has none.
        public func fix(for item: FollowedReport) -> String? {
            guard let release = item.available(on: build.channel),
                  release.version == build.version, release.build == build.number,
                  let note = release.note, uniqueAnchors.contains(note) else { return nil }
            return note
        }

        /// The changes these reports asked for, in page order.
        func fixes(for items: [FollowedReport]) -> [String] {
            let reported = Set(items.compactMap { fix(for: $0) })
            return uniqueAnchors.filter(reported.contains)
        }
    }
}

/// Protected local history, never the wire payload. Older rows have only a reference.
public struct FollowedReport: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let reference: String
    public let date: Date
    static let generalTitle = "General Report"
    static let siteTitle = "Site Report"
    static let startPageTitle = "Start Page"
    private static let unknownTitle = "Saved Report"
    public fileprivate(set) var title: String?

    /// Previous previews stored category labels without a site. Never infer
    /// a missing domain or a report type from the private description.
    public var displayTitle: String {
        guard let title, !title.isEmpty else { return Self.unknownTitle }
        if ["Bug Report", "Feature Request", "General Feedback"].contains(where: {
            title == $0 || title.hasSuffix(" · " + $0)
        }) { return Self.generalTitle }
        if title == "Page Problem" || XenonPageProblem.allCases.contains(where: { $0.label == title }) {
            return Self.siteTitle
        }
        return title
    }

    /// The page this report named: a site's host, or nil in the context for the start page.
    /// Nothing else about the page was saved.
    var page: XenonPageContext? {
        switch displayTitle {
        case Self.generalTitle, Self.siteTitle, Self.unknownTitle: return nil
        case Self.startPageTitle: return XenonPageContext(url: nil, isPrivate: false)
        case let host:
            var address = URLComponents()
            address.scheme = "https"
            address.host = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
            return address.url.map { XenonPageContext(url: $0, isPrivate: false) }
        }
    }

    /// Whether the report was about a page, even one it left unnamed.
    var isAboutPage: Bool { page != nil || displayTitle == Self.siteTitle }

    public fileprivate(set) var message: String?

    /// What the person wrote or shared. It is stored apart from the rest of the
    /// report, in a file only an unlocked device can read.
    fileprivate struct Text: Codable, Equatable {
        var title: String?
        var message: String?
    }

    fileprivate var text: Text? {
        get { title == nil && message == nil ? nil : Text(title: title, message: message) }
        set { (title, message) = (newValue?.title, newValue?.message) }
    }

    public fileprivate(set) var observedDates: [Date?]?
    fileprivate var droppedAttachments: Int?
    public fileprivate(set) var history: [FeedbackMilestone] = []
    fileprivate var revision: UInt32 = 0
    // Existing histories predate the per-report choice.
    fileprivate var muted: Bool?
    public var isMuted: Bool { muted == true }
    // Set when the newest milestone changes, cleared when the person opens the report.
    fileprivate var unviewed: Bool?
    public var hasUpdate: Bool { unviewed == true }
    public var alertIdentifier: String { "feedback." + id.uuidString }

    /// Each presentation has its own identifier, so an attempt can remove itself
    /// without touching a newer alert for the same report.
    fileprivate func alertAttempt() -> String { alertIdentifier + "." + UUID().uuidString }

    /// A bundled alert covers several reports and opens My Reports. Its identifier lists them,
    /// so muting or forgetting any one of them clears it.
    public static let bundleAlertPrefix = "feedback.updates."
    fileprivate static func bundleAttempt(_ reports: [FollowedReport]) -> String {
        ([bundleAlertPrefix + UUID().uuidString] + reports.map(\.id.uuidString)).joined(separator: ".")
    }

    /// Whether a report's own or bundled alert identifier covers this report.
    fileprivate func covers(alert identifier: String) -> Bool {
        if Self.id(forAlert: identifier) == id { return true }
        guard identifier.hasPrefix(Self.bundleAlertPrefix) else { return false }
        return identifier.split(separator: ".").contains { UUID(uuidString: String($0)) == id }
    }

    /// The report behind a legacy or per-attempt alert identifier.
    public static func id(forAlert identifier: String) -> UUID? {
        let parts = identifier.split(separator: ".", omittingEmptySubsequences: false)
        guard (2...3).contains(parts.count), parts[0] == "feedback" else { return nil }
        return UUID(uuidString: String(parts[1]))
    }

    // Bounded by the choices and two channels, even when a publisher
    // corrects a snapshot or an event leaves and re-enters the feed window.
    fileprivate var seenNotices: Set<String>?
    fileprivate var pendingNotices: Set<String>?

    fileprivate func available(on channel: FeedbackMilestone.Release.Channel) -> FeedbackMilestone.Release? {
        history.last.flatMap { ReportStatus($0, on: channel).release }
    }

    /// Whether the newest milestone reads differently on this channel than `earlier` did. A fix that only
    /// reaches the other channel is not news. While the channel is unknown, every change counts.
    private func hasNews(since earlier: [FeedbackMilestone], on channel: FeedbackMilestone.Release.Channel?) -> Bool {
        guard let latest = history.last, latest != earlier.last else { return false }
        guard let channel else { return true }
        return ReportStatus(latest, on: channel) != earlier.last.map { ReportStatus($0, on: channel) }
    }

    /// Nothing more is expected 90 days after the report's last final status on this channel. A fix that is
    /// only on the other channel isn't final here, and neither is any fix while the channel is unknown.
    /// A history from before dates were kept counts from when the report was sent.
    func expired(at now: Date, on channel: FeedbackMilestone.Release.Channel?) -> Bool {
        let stages = history.map { ReportStatus($0, on: channel).stage }
        guard let stage = stages.last, [.available, .closedWithoutFix, .resolved].contains(stage) else { return false }
        let reached = (stages.lastIndex { $0 != stage } ?? -1) + 1
        let observed = observedDates.flatMap { $0.indices.contains(reached) ? $0[reached] : nil }
        return (observed ?? date) <= now.addingTimeInterval(-90 * 86_400)
    }

    /// The alert the system may show now: its choice and fixed wording.
    public func alert(in defaults: UserDefaults,
                      on running: ReleaseNotes.Build) -> (notice: ReportNotice, body: String)? {
        let channel = running.channel
        guard defaults.bool(forKey: NoticeKind.reportAlertsKey), !isMuted, let pendingNotices else { return nil }
        for event in history.reversed() {
            guard let notice = event.notice, notice.enabled(in: defaults) else { continue }
            if notice == .available, available(on: channel) == nil { continue }
            // A later milestone reopened the report. Its status no longer says closed or resolved.
            if notice == .closed || notice == .resolved, history.last?.notice != notice { continue }
            let key = notice == .available ? notice.rawValue + "." + channel.rawValue : notice.choice.rawValue
            if pendingNotices.contains(key), event.noticeKeys.contains(key) {
                return (notice, notice.body(for: event, on: running))
            }
        }
        return nil
    }

    /// The feed supplies an ordered window without timestamps. Preserve the
    /// device's observations across replays, corrections and a sliding window.
    mutating func observe(_ events: [FeedbackMilestone], at now: Date,
                          on channel: FeedbackMilestone.Release.Channel? = nil) {
        let dates = observedDates ?? Array(repeating: nil, count: history.count)
        var next: [Date?] = Array(repeating: now, count: events.count)
        let common = min(history.count, events.count)
        if dates.count == history.count {
            let overlap = (0...common).reversed().first { history.suffix($0).elementsEqual(events.prefix($0)) } ?? 0
            if overlap > 0 {
                next.replaceSubrange(0..<overlap, with: dates.suffix(overlap))
            } else {
                for i in 0..<common {
                    guard events[i] == history[i] else { break }
                    next[i] = dates[i]
                }
            }
        }
        let seen = seenNotices ?? Set(history.flatMap(\.noticeKeys))
        let current = Set(events.flatMap(\.noticeKeys))
        let fresh = current.subtracting(seen).union(current.intersection(pendingNotices ?? []))
        pendingNotices = fresh.isEmpty || isMuted ? nil : fresh
        seenNotices = seen.union(current)
        let earlier = history
        history = events
        if events.last?.stage != .accepted, hasNews(since: earlier, on: channel) { unviewed = true }
        observedDates = next
    }
}

/// A milestone as someone on one channel sees it. They can't install a build from the other channel,
/// so a fix that is only there reads as merged. So does any fix while the channel is unknown.
public struct ReportStatus: Equatable, Sendable {
    public let stage: FeedbackMilestone.Stage
    public let reason: FeedbackMilestone.Reason?
    public let release: FeedbackMilestone.Release?

    init(_ event: FeedbackMilestone, on channel: FeedbackMilestone.Release.Channel?) {
        release = event.channels.first { $0.channel == channel }
        stage = event.stage == .available && release == nil ? .fixReady : event.stage
        reason = event.reason
    }
}

public enum FeedbackFollowChoice: String, Sendable, Codable {
    case never = "Don’t follow"
    case once = "Follow this report"
    case always = "Always follow"
    case skip = "Skip this report"
}

/// Only the reader needs to be usable after first unlock. Pending sends and
/// revocation capabilities require an unlocked device.
struct DeviceReceipts: FeedbackReceiptStore {
    private func onItem<Result>(_ key: String, _ work: (KeychainItem) throws -> Result) throws -> Result {
        let accessibility = key.hasPrefix("reader.")
            ? kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly : kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        do {
            return try work(KeychainItem(service: "xenon.feedback.v1", account: key, accessibility: accessibility))
        } catch { throw FeedbackRefusal.unavailable }
    }

    func read(_ key: String) throws -> Data? { try onItem(key) { try $0.read() } }
    func insertIfAbsent(_ data: Data, for key: String) throws { try onItem(key) { try $0.insertIfAbsent(data) } }
    func remove(_ key: String) throws { try onItem(key) { try $0.remove() } }
}

#if DEBUG || (XENON_DEV && XENON_PREVIEW_FEEDBACK)
/// Process-only storage for tests and the explicit Xenon Dev feedback rehearsal.
public final class InMemoryFeedbackReceiptStore: FeedbackReceiptStore {
    private struct State {
        var values: [String: Data] = [:]
        var unreadable: (@Sendable (String) -> Bool)?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    public init() {}

    var accounts: [String] { state.withLock { Array($0.values.keys) } }

    /// Matching accounts fail to read, as Keychain items do on a locked device.
    var unreadable: (@Sendable (String) -> Bool)? {
        get { state.withLock { $0.unreadable } }
        set { state.withLock { $0.unreadable = newValue } }
    }

    public func read(_ key: String) throws -> Data? {
        try state.withLock {
            if $0.unreadable?(key) == true { throw FeedbackRefusal.unavailable }
            return $0.values[key]
        }
    }

    public func insertIfAbsent(_ data: Data, for key: String) throws {
        state.withLock { if $0.values[key] == nil { $0.values[key] = data } }
    }

    public func remove(_ key: String) throws { state.withLock { $0.values[key] = nil } }
}
#endif

/// Scope each SDK operation to the same origin, app and frozen request as the
/// client. This also lets us erase the reader independently of offline revocation.
struct ReceiptSlot: FeedbackReceiptStore {
    let storage: any FeedbackReceiptStore
    let account: String
    #if XENON_FEATURE_REPORT_SYNC
    var retainUntilCommit = false
    #endif

    func read(_ key: String) throws -> Data? { try storage.read(account) }
    func insertIfAbsent(_ data: Data, for key: String) throws { try storage.insertIfAbsent(data, for: account) }
    func remove(_ key: String) throws {
        #if XENON_FEATURE_REPORT_SYNC
        if retainUntilCommit { return }
        #endif
        try storage.remove(account)
    }
}

actor ReportArchive {
    // Only one regular draft can be outstanding. Its terminal result must
    // survive Forget until that composer has removed its frozen submission.
    struct Acknowledgement: Codable, Sendable {
        let id: UUID
        let reference: String
        let droppedAttachments: Int
    }

    struct State: Codable, Sendable {
        var acknowledgement: Acknowledgement?
        var origin: URL?
        var items: [FollowedReport] = []
        // A later receipt can match the same note after its first presentation.
        var shownFixes: Set<String>?
        var revoking: Set<UUID> = []
        // Each report's feed bucket at the last read depth, for the wake relay only.
        var buckets: [UUID: String]?
        var always = false
        var preferenceRevision = 0
        var sequence = 0
        // Set once the report text has its own file. Earlier archives kept it in the rows.
        var separateText: Bool?
        // The device is locked, so the rows are here without their text. Never saved.
        var textLocked: Bool?
        #if XENON_FEATURE_REPORT_SYNC
        var reportSync: ReportSync?
        #endif

        func accepts(_ endpoint: FeedbackEndpoint) -> Bool {
            origin == nil || origin == endpoint.origin
        }

        mutating func remove(_ id: UUID) {
            items.removeAll { $0.id == id }
            buckets?[id] = nil
            // Retain only decisions still supported by another local history.
            shownFixes?.formIntersection(items.flatMap { $0.history.flatMap { $0.channels.compactMap(\.note) } })
            revoking.insert(id)
        }
    }

    let client: FeedbackClient
    let publishers: [String: Data]
    let directory: URL
    let receipts: any FeedbackReceiptStore
    // A refresh needs this file while the device is locked, so it opens from the first unlock after a restart.
    private var file: URL { directory.appending(path: "history.json") }
    var textFile: URL { directory.appending(path: "text.json") }

    init(client: FeedbackClient, publishers: [String: Data], directory: URL, receipts: any FeedbackReceiptStore) {
        self.client = client
        self.publishers = publishers
        self.directory = directory
        self.receipts = receipts
    }

    func slot(_ purpose: String, _ id: UUID, origin: URL? = nil) -> ReceiptSlot {
        let endpoint = client.endpoint
        return ReceiptSlot(storage: receipts, account: "\(purpose).\((origin ?? endpoint.origin).absoluteString)/\(endpoint.appId)/\(id)")
    }

    // This actor owns both files. A locked read or an interrupted commit must retry from disk.
    private var cached: State?
    #if XENON_FEATURE_REPORT_SYNC
    // A relaunch already starts a fresh publisher check from disk.
    var publisherCheckPending = false
    #endif
    private var savedText: [UUID: FollowedReport.Text]?

    func load() throws -> State {
        if let cached { return cached }
        var state: State
        do { state = try JSONDecoder().decode(State.self, from: Data(contentsOf: file)) }
        catch CocoaError.fileReadNoSuchFile {
            let empty = State()
            cached = empty
            return empty
        }
        guard let saved = try? loadText() else {
            state.textLocked = true
            return state
        }
        for index in state.items.indices where state.items[index].text == nil {
            state.items[index].text = saved[state.items[index].id]
        }
        // Move an earlier archive's text to its own file, or clear text an interrupted Forget left.
        // If that fails, the files still hold everything and the next load tries again.
        let ids = Set(state.items.map(\.id))
        if state.separateText != true || !saved.keys.allSatisfy(ids.contains) {
            return (try? save(state)) ?? state
        }
        cached = state
        return state
    }

    /// Throws while the device is locked. Only a missing file means there is no text.
    private func loadText() throws -> [UUID: FollowedReport.Text] {
        if let savedText { return savedText }
        let text: [UUID: FollowedReport.Text]
        do { text = try JSONDecoder().decode([UUID: FollowedReport.Text].self, from: Data(contentsOf: textFile)) }
        catch CocoaError.fileReadNoSuchFile { text = [:] }
        savedText = text
        return text
    }

    func save(_ value: State) throws -> State {
        var state = value
        if state.items.isEmpty && state.revoking.isEmpty {
            if state.origin != nil, state.origin != client.endpoint.origin { state.always = false }
            state.origin = nil
        }
        state.sequence += 1
        state.separateText = true
        var stored = state
        stored.textLocked = nil
        var text: [UUID: FollowedReport.Text] = [:]
        for index in stored.items.indices {
            text[stored.items[index].id] = stored.items[index].text
            stored.items[index].text = nil
        }
        let saved = try? loadText()
        // Never drop text that has nowhere to go.
        guard saved != nil || text.isEmpty else { throw FeedbackRefusal.unavailable }
        try FileManager.default.createFeedbackDirectory(at: directory)
        // Add text before publishing its row, remove it after committing Forget. Migration may
        // also discard orphaned text, but never removes a row from the old history.
        let ids = Set(stored.items.map(\.id))
        let kept = (saved ?? [:]).filter { ids.contains($0.key) }.merging(text) { $1 }
        let changed = saved != nil && saved != kept
        let adding = text.contains { saved?[$0.key] != $0.value }
        // A warm cache must not bypass complete protection if the device locked
        // after the last read. Metadata-only updates still work while locked.
        if changed, FileManager.default.fileExists(atPath: textFile.path),
           !FileManager.default.isReadableFile(atPath: textFile.path) { throw FeedbackRefusal.unavailable }
        cached = nil
        savedText = nil
        if changed && adding { try write(kept) }
        try JSONEncoder().encode(stored).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        if changed && !adding { try write(kept) }
        if saved != nil, state.textLocked != true {
            savedText = kept
            cached = state
        }
        return state
    }

    private func write(_ text: [UUID: FollowedReport.Text]) throws {
        try JSONEncoder().encode(text).write(to: textFile, options: [.atomic, .completeFileProtection])
    }

    func setAlways(_ enabled: Bool) throws -> State {
        var state = try load()
        state.always = enabled
        state.preferenceRevision += 1
        return try save(state)
    }

    func deliver(_ payload: FeedbackSubmissionPayload, attachments: [Data], attestor: FeedbackAttestor,
                 retry: Bool, authorize: @escaping @MainActor @Sendable () -> Bool) async -> FeedbackDeliveryOutcome {
        guard let id = UUID(uuidString: payload.requestId) else { return .conflict }
        let pending = slot("pending", id)
        do {
            let state = try load()
            if let result = state.acknowledgement, result.id == id {
                return .confirmed(FeedbackConfirmation(reportId: result.reference,
                                                       droppedAttachments: result.droppedAttachments, follow: .accepted))
            }
            guard state.accepts(client.endpoint) else { throw FeedbackRefusal.unavailable }
            if retry, let recorded = state.items.first(where: { $0.id == id }) {
                return .confirmed(FeedbackConfirmation(reportId: recorded.reference,
                                                       droppedAttachments: recorded.droppedAttachments ?? 0, follow: .accepted))
            }
            let saved = try pending.read("")
            // Never negotiate a different recipient for a restored request.
            if retry && saved == nil { throw FeedbackRefusal.unavailable }
        } catch { return .refused(.unavailable, unconfirmed: retry) }
        // The SDK stores the negotiated recipient between OPTIONS and POST.
        // Cross the durable retry boundary only when it is about to submit.
        let delivery = FeedbackClient(endpoint: client.endpoint) { [client] request in
            if request.httpMethod == "POST", request.url?.path == client.endpoint.feedbackPath {
                guard await authorize() else { throw CancellationError() }
            }
            return try await client.transport(request)
        }
        let outcome = await delivery.deliverFollowing(payload, attachments: attachments, attestor: attestor,
                                                       previouslyUnconfirmed: retry, store: pending)
        switch outcome {
        case .confirmed: break
        case .unconfirmed(let error) where !(error is FeedbackAttestor.UnsupportedError) || retry: break
        case .refused(_, true): break
        default: try? pending.remove("")
        }
        return outcome
    }

    func hasPending(_ id: UUID) throws -> Bool { try slot("pending", id).read("") != nil }

    // The pinned client's v1 store encodes both capabilities together. Keep
    // only the field needed by each API, with no retained payload fingerprint.
    struct Capability: Codable {
        let privateKey: Data?
        let secret: String?
        var fingerprint = Data()
        var issuedAt: Int64 = 0
    }

    func confirm(_ item: FollowedReport, rememberAt revision: Int?) throws -> State {
        var state = try load()
        #if XENON_FEATURE_REPORT_SYNC
        if state.reportSync?.reportSyncTombstones?[item.id] != nil { return state }
        if state.reportSync?.enabled == true { state.reportSync?.shared.insert(item.id) }
        #endif
        if state.acknowledgement?.id == item.id || state.items.contains(where: { $0.id == item.id }) { return state }
        guard state.accepts(client.endpoint) else { throw FeedbackRefusal.unavailable }
        state.origin = client.endpoint.origin
        state.acknowledgement = Acknowledgement(id: item.id, reference: item.reference,
                                                droppedAttachments: item.droppedAttachments ?? 0)
        let pending = slot("pending", item.id)
        guard let bytes = try pending.read("") else { throw FeedbackRefusal.unavailable }
        let pair = try JSONDecoder().decode(Capability.self, from: bytes)
        guard let key = pair.privateKey, let secret = pair.secret else { throw FeedbackRefusal.invalid }
        let reader = slot("reader", item.id)
        let revoke = slot("revoke", item.id)
        try reader.insertIfAbsent(JSONEncoder().encode(Capability(privateKey: key, secret: nil)), for: "")
        try revoke.insertIfAbsent(JSONEncoder().encode(Capability(privateKey: nil, secret: secret)), for: "")
        _ = try client.updateReader(requestId: item.id.uuidString, after: 0, store: reader)
        state.items.insert(item, at: 0)
        if revision == state.preferenceRevision { state.always = true }
        let saved = try save(state)
        try? pending.remove("")
        return saved
    }

    func finish(_ id: UUID, origin: URL?) throws {
        try slot("pending", id, origin: origin).remove("")
        var state = try load()
        if state.acknowledgement?.id == id {
            state.acknowledgement = nil
            _ = try save(state)
        }
    }

    func setMuted(_ muted: Bool, id: UUID) throws -> State {
        var state = try load()
        guard let index = state.items.firstIndex(where: { $0.id == id }) else { return state }
        state.items[index].muted = muted ? true : nil
        if muted { state.items[index].pendingNotices = nil }
        return try save(state)
    }

    /// An update saved after the one that was shown stays unread. Nil when there was nothing to clear.
    func markViewed(_ shown: [UUID: UInt32]) throws -> State? {
        var state = try load()
        let read = state.items.indices.filter { state.items[$0].hasUpdate && shown[state.items[$0].id] == state.items[$0].revision }
        guard !read.isEmpty else { return nil }
        for index in read { state.items[index].unviewed = nil }
        return try save(state)
    }

    func forget(_ id: UUID, everywhere: Bool?) throws -> State {
        var state = try load()
        guard state.items.contains(where: { $0.id == id }) else { return state }
        // A locked device can't remove the text, so nothing is forgotten yet.
        guard state.textLocked != true else { throw FeedbackRefusal.unavailable }
        #if XENON_FEATURE_REPORT_SYNC
        if let everywhere, everywhere != (state.reportSync?.enabled == true) { throw FeedbackRefusal.conflict }
        if state.reportSync?.enabled == true { state.reportSync?.forget(id) }
        #endif
        state.remove(id)
        // Commit exclusion before any network operation. A crash here resumes cleanup.
        let saved = try save(state)
        removedDuringRefresh.insert(id)
        try? eraseReader(id, origin: state.origin)
        return saved
    }

    func eraseReader(_ id: UUID, origin: URL?) throws {
        try slot("pending", id, origin: origin).remove("")
        try slot("reader", id, origin: origin).remove("")
    }

    func revoke(_ id: UUID) async throws {
        let saved = try load()
        guard saved.revoking.contains(id) else { return }
        let origin = saved.origin ?? client.endpoint.origin
        guard let endpoint = FeedbackEndpoint.parse(origin: origin.absoluteString, appId: client.endpoint.appId) else {
            throw FeedbackRefusal.invalid
        }
        try eraseReader(id, origin: origin)
        let source = FeedbackClient(endpoint: endpoint, transport: client.transport)
        var receipt = slot("revoke", id, origin: origin)
        #if XENON_FEATURE_REPORT_SYNC
        if let sync = saved.reportSync, sync.shared.contains(id) {
            guard sync.reportSyncTombstones?[id] == .pending else {
                // Confirmed elsewhere, or only removing a detached local copy.
                try receipt.remove("")
                return try finishRevocation(id)
            }
            // Missing is not success. A restored report may still be waiting
            // for its Keychain item. Keep it until the acknowledgement sticks.
            guard try capability("revoke", id, origin: origin)?.secret != nil else { throw FeedbackRefusal.unavailable }
            receipt.retainUntilCommit = true
        }
        #endif
        try await source.revokeFollow(requestId: id.uuidString, store: receipt)
        #if XENON_FEATURE_REPORT_SYNC
        if receipt.retainUntilCommit {
            var acknowledged = try load()
            acknowledged.reportSync?.forget(id, deletion: .revoked)
            _ = try save(acknowledged)
            try slot("revoke", id, origin: origin).remove("")
        }
        #endif
        try finishRevocation(id)
    }

    private func finishRevocation(_ id: UUID) throws {
        var state = try load()
        state.revoking.remove(id)
        _ = try save(state)
    }

    func acknowledge(_ fixes: Set<String>, in page: ReleaseNotes.Installed) throws -> State? {
        var state = try load()
        let kept = fixes.intersection(page.fixes(for: state.items))
        guard !kept.isEmpty else { return nil }
        state.shownFixes = (state.shownFixes ?? []).union(kept)
        return try save(state)
    }

    // Commit the once-only handoff before the system can present anything.
    func consumeNotice(_ item: FollowedReport) throws -> State? {
        try Task.checkCancellation()
        var state = try load()
        guard let i = state.items.firstIndex(where: { $0.id == item.id }),
              state.items[i].revision == item.revision, state.items[i].pendingNotices != nil,
              !state.items[i].isMuted, !removedDuringRefresh.contains(item.id) else { return nil }
        _ = try client.updateReader(requestId: item.id.uuidString, after: 0, store: slot("reader", item.id))
        state.items[i].pendingNotices = nil
        return try save(state)
    }

    #if XENON_FEATURE_CONTRIBUTOR
    var contributorVault: ContributorVault?
    #endif
    var removedDuringRefresh: Set<UUID> = []
    // Unchanged buckets revalidate with their ETag.
    private var cache: FeedbackBuckets?

    /// `partial` reports a reader that could not be opened. Matches for the
    /// other reports are still committed and their notices stay deliverable.
    func refresh(readFeed: Bool, channel: FeedbackMilestone.Release.Channel?, answered: @MainActor @Sendable () -> Void) async throws -> (state: State, partial: Bool) {
        removedDuringRefresh.removeAll()
        defer { removedDuringRefresh.removeAll() }
        let initial = try load()
        #if XENON_FEATURE_REPORT_SYNC
        if readFeed { publisherCheckPending = false }
        #endif
        #if XENON_FEATURE_CONTRIBUTOR
        let vault = contributorVault
        let account = vault?.identity()
        #endif
        for id in initial.revoking {
            try Task.checkCancellation()
            try? await revoke(id)
        }
        try Task.checkCancellation()
        guard !initial.items.isEmpty else { return (try load(), false) }
        guard readFeed, initial.accepts(client.endpoint) else {
            throw FeedbackRefusal.unavailable
        }
        var unavailable = false
        let readers = initial.items.compactMap { item -> (FollowedReport, FeedbackUpdateReader)? in
            guard let reader = try? client.updateReader(requestId: item.id.uuidString, after: item.revision,
                                                        store: slot("reader", item.id)) else {
                #if XENON_FEATURE_REPORT_SYNC
                // CloudKit can deliver history before Keychain delivers its reader.
                // A locked or malformed local item still needs the saved-status warning.
                if let sync = initial.reportSync, sync.enabled, sync.shared.contains(item.id),
                   (try? slot("reader", item.id).read("") == nil) == true { return nil }
                #endif
                unavailable = true
                return nil
            }
            return (item, reader)
        }
        #if XENON_FEATURE_REPORT_SYNC
        if readers.isEmpty && !unavailable {
            await answered()
            return (try load(), false)
        }
        #endif
        // Download only the followed receipts' own buckets.
        let feed = try await client.feedbackBuckets(for: readers.map(\.1), previous: cache)
        cache = feed
        await answered()
        // Yield between recipients so a large feed cannot hold up Forget.
        // Merge only into still-live rows after the final suspension.
        var matched: [UUID: (events: [FeedbackMilestone], revision: UInt32)] = [:]
        var buckets: [UUID: String] = [:]
        for (item, var reader) in readers {
            await Task.yield()
            try Task.checkCancellation()
            guard !removedDuringRefresh.contains(item.id) else { continue }
            buckets[item.id] = reader.bucketPrefix(depth: feed.depth)
            #if XENON_FEATURE_CONTRIBUTOR
            if let vault, let channel {
                // Reopen the live receipt after the last suspension for this
                // recipient. Forget and receipt replacement cannot interleave
                // between authentication and the device-only commit.
                let state = try load()
                guard let current = state.items.first(where: { $0.id == item.id }) else { continue }
                // An upgrade or interrupted write can need this exact revision.
                let after = current.revision == 0 ? 0 : current.revision - 1
                guard var live = try? client.updateReader(requestId: item.id.uuidString, after: after,
                                                          store: slot("reader", item.id)) else {
                    unavailable = true
                    continue
                }
                if let match = live.match(feed, publishers: publishers, contributorPins: vault.pins) {
                    if let grant = match.contributor, state.accepts(client.endpoint),
                       !current.expired(at: .now, on: channel) {
                        try? vault.accept(grant, on: channel, account: account)
                    }
                    if live.revision > current.revision { matched[item.id] = (match.events, live.revision) }
                }
                continue
            }
            #endif
            if let events = reader.match(feed, publishers: publishers) {
                matched[item.id] = (events, reader.revision)
            }
        }
        try Task.checkCancellation()
        var state = try load()
        let known = state.buckets ?? [:]
        state.buckets = known.merging(buckets.filter { id, _ in state.items.contains { $0.id == id } }) { $1 }
        if !matched.isEmpty || state.buckets != known {
            for index in state.items.indices {
                let current = state.items[index]
                if let update = matched[current.id], update.revision > current.revision {
                    // Derive notices from the latest row. An import, a mute or
                    // a read may have committed while the feed was in flight.
                    state.items[index].observe(update.events, at: .now, on: channel)
                    state.items[index].revision = update.revision
                }
            }
            state = try save(state)
        }
        return (state, unavailable)
    }
}

/// Pending and delivered report alerts, identified as `FollowedReport.id(forAlert:)` reads them.
@MainActor
public protocol ReportAlertCenter {
    /// Whether the system accepted the alert.
    func add(_ identifier: String, body: String) async -> Bool
    func identifiers() async -> [String]
    func remove(_ identifiers: [String])
}

/// All regular windows share one device archive. Private composers have no reference to it.
@MainActor @Observable
public final class FeedbackReports {
    #if XENON_FEATURE_CONTRIBUTOR
    var contributorVault: ContributorVault?
    public private(set) var isContributor = false
    public private(set) var contributorChecked = false
    public private(set) var contributorReveal = false
    #endif
    private let archive: ReportArchive
    private let loadBuild: @Sendable () async -> ReleaseNotes.Build?
    private let loadNotes: @Sendable (ReleaseNotes.Build) async -> ReleaseNotes.Installed?
    private var running: ReleaseNotes.Build? {
        didSet { updatePushBuckets() }
    }
    public private(set) var installed: ReleaseNotes.Installed?

    /// Whether the fix is on this device already, with or without a note about it.
    public func hasFix(for item: FollowedReport) -> Bool { running?.hasFix(for: item) == true }

    /// The report's newest status for this installation, or nil before its first milestone.
    public func status(of item: FollowedReport) -> ReportStatus? {
        item.history.last.map { ReportStatus($0, on: running?.channel) }
    }

    /// Every status this installation went through, each with the date it first applied.
    /// A milestone that changed only the other channel adds nothing.
    public func timeline(of item: FollowedReport) -> [(status: ReportStatus, date: Date?)] {
        var timeline: [(status: ReportStatus, date: Date?)] = []
        for (index, event) in item.history.enumerated() {
            let status = ReportStatus(event, on: running?.channel)
            guard status != timeline.last?.status else { continue }
            let dates = item.observedDates
            timeline.append((status, dates?.indices.contains(index) == true ? dates?[index] : nil))
        }
        return timeline
    }

    public func fix(for id: UUID) -> String? {
        guard canEnroll, !archiveUnavailable, let item = items.first(where: { $0.id == id }) else { return nil }
        return installed?.fix(for: item)
    }

    private var fixes: [String] {
        guard canEnroll, !archiveUnavailable, let installed else { return [] }
        return installed.fixes(for: items)
    }

    public var reportedNotes: Set<String> { Set(fixes) }

    public func report(forFix note: String) -> FollowedReport? {
        guard canEnroll, !archiveUnavailable, let installed else { return nil }
        return items.first { installed.fix(for: $0) == note }
    }

    private var acknowledging = Set<String>()

    private var unshownFixes: [String] {
        let shown = acknowledging.union(state.shownFixes ?? [])
        return fixes.filter { !shown.contains($0) }
    }

    /// Where the one notice for every fix not shown yet leads: the first of them on the page.
    public var nextFix: String? { unshownFixes.first }

    /// Settles every fix known now, because the page marks them all. Called synchronously as the
    /// pill appears or a fix opens. Reserve them across scenes before yielding, then finish the
    /// save even if the pane goes away during the write.
    @discardableResult
    public func acknowledgeFixes() -> Task<Void, Never>? {
        let notes = Set(unshownFixes)
        guard let installed, !notes.isEmpty else { return nil }
        acknowledging.formUnion(notes)
        return Task {
            defer { acknowledging.subtract(notes) }
            if let snapshot = try? await archive.acknowledge(notes, in: installed) { apply(snapshot) }
        }
    }

    /// The alert wording the system may show for a report now, or nil.
    public typealias Presentable = @MainActor (FollowedReport) async -> String?
    private let presentable: Presentable
    private let alerts: (any ReportAlertCenter)?
    private let timeout: @Sendable () async throws -> Void
    private var state = ReportArchive.State()
    public var items: [FollowedReport] { state.items }
    /// Opened reports with nothing left to wait for: this installation has the fix, or none was needed.
    /// Derived, so a reopened report leaves by itself.
    public var archived: [FollowedReport] { items.filter(isArchived) }
    public var active: [FollowedReport] { items.filter { !isArchived($0) } }
    private func isArchived(_ item: FollowedReport) -> Bool {
        !item.hasUpdate && (hasFix(for: item) || item.history.last?.stage == .resolved)
    }
    private let enrollmentEnabled: Bool
    public var canEnroll: Bool { enrollmentEnabled && state.accepts(archive.client.endpoint) }
    public var visible: Bool { canEnroll || !items.isEmpty }
    /// A wake before the first unlock can't read the archive. Only a successful
    /// load can show that nothing is followed.
    public var wantsBackgroundRefresh: Bool { canEnroll && (!loaded || !items.isEmpty) }
    public var always: Bool { canEnroll && state.always }
    /// The buckets the wake relay should follow, or nil before the archive loads. A bucket
    /// lapses with its report. Muted reports stay in, so muting
    /// never shows up at the relay. Until a feed read learns a report's bucket, the empty prefix covers it.
    public func buckets(now: Date = .now) -> Set<String>? {
        guard loaded, !archiveUnavailable else { return nil }
        let live = items.filter { !$0.expired(at: now, on: running?.channel) }
        return Set(live.map { state.buckets?[$0.id] ?? "" })
    }
    var preferenceRevision: Int { state.preferenceRevision }
    public private(set) var loaded = false
    public private(set) var pushBuckets: Set<String>?
    private var archiveUnavailable = false {
        didSet { if archiveUnavailable { pushBuckets = nil } }
    }

    private func updatePushBuckets() {
        let next = buckets()
        if next != pushBuckets { pushBuckets = next }
    }

    private var feedUnavailable = false
    public var unavailable: Bool { archiveUnavailable || feedUnavailable }
    public private(set) var preferenceSaveFailed = false
    public private(set) var refreshing = false
    private var sending = Set<UUID>()
    private var revocations: [UUID: Task<Void, Never>] = [:]

    public init(client: FeedbackClient, publishers: [String: Data], directory: URL,
                enrollmentEnabled: Bool = true, receipts: (any FeedbackReceiptStore)? = nil,
                loadBuild: @escaping @Sendable () async -> ReleaseNotes.Build? = { nil },
                loadNotes: @escaping @Sendable (ReleaseNotes.Build) async -> ReleaseNotes.Installed? = { _ in nil },
                presentable: @escaping Presentable = { _ in nil }, alerts: (any ReportAlertCenter)? = nil,
                timeout: @escaping @Sendable () async throws -> Void = { try await Task.sleep(for: .seconds(20)) }) {
        archive = ReportArchive(client: FeedbackClient(endpoint: client.endpoint, transport: FeedbackClient.anonymous(client.transport)),
                                publishers: publishers, directory: directory, receipts: receipts ?? DeviceReceipts())
        self.loadBuild = loadBuild
        self.loadNotes = loadNotes
        self.enrollmentEnabled = enrollmentEnabled
        self.presentable = presentable
        self.alerts = alerts
        self.timeout = timeout
    }

    private func apply(_ snapshot: ReportArchive.State) {
        guard snapshot.sequence >= state.sequence else { return }
        var next = snapshot
        if next.textLocked == true {
            // A refresh on a locked device keeps the text this process has already read.
            for index in next.items.indices where next.items[index].text == nil {
                next.items[index].text = items.first { $0.id == next.items[index].id }?.text
            }
            if loaded { next.textLocked = state.textLocked }
        }
        state = next
        loaded = true
        archiveUnavailable = false
        updatePushBuckets()
    }

    #if XENON_FEATURE_CONTRIBUTOR
    public func checkContributor() async {
        guard let contributorVault else { contributorChecked = true; return }
        if running == nil { running = await loadBuild() }
        guard let channel = running?.channel,
              let result = await archive.restoreContributor(contributorVault, on: channel) else { return }
        contributorChecked = true
        // An overlapping load can return after the first scene claimed the notice.
        if result.earned, !isContributor {
            isContributor = true
            contributorReveal = result.reveal
        }
    }

    /// Reserve the reveal across windows before handing the device-only save to the archive.
    @discardableResult
    public func acknowledgeContributor() -> Task<Void, Never>? {
        guard contributorReveal, let contributorVault, let channel = running?.channel else { return nil }
        contributorReveal = false
        return Task {
            _ = await archive.restoreContributor(contributorVault, on: channel, acknowledging: true)
        }
    }
    #endif

    public func load() async {
        #if XENON_FEATURE_CONTRIBUTOR
        await checkContributor()
        #endif
        do {
            apply(try await archive.load())
            guard !items.isEmpty else { return }
            // Saved reports show this channel's status even when following is off.
            if running == nil { running = await loadBuild() }
            if canEnroll, installed == nil, let running { installed = await loadNotes(running) }
        } catch { archiveUnavailable = true }
    }

    public func setAlways(_ enabled: Bool) async {
        guard canEnroll else { return }
        preferenceSaveFailed = false
        let before = state.always
        state.always = enabled
        do { apply(try await archive.setAlways(enabled)) }
        catch {
            state.always = before
            preferenceSaveFailed = true
        }
    }

    @ObservationIgnored private var deadline: Task<Void, Never>?
    @ObservationIgnored private var operation: Task<Void, Never>?
    @ObservationIgnored private var waiters: [UUID: CheckedContinuation<Bool, Never>] = [:]

    /// Runs on a locked device too, once it has been unlocked since it started.
    public func backgroundRefresh(silent: Bool, pushAllowed: Bool) async -> Bool {
        guard canEnroll, !silent || pushAllowed else { return false }
        return await refresh()
    }

    /// Manual, foreground and background callers share a single pass. One
    /// cancelled view must not end another window's or background task's wait.
    @discardableResult
    public func refresh() async -> Bool {
        guard !Task.isCancelled else { return false }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                waiters[id] = continuation
                guard operation == nil else {
                    // The running pass may have started on a locked device. Show the text without waiting for its feed.
                    if state.textLocked == true { Task { await load() } }
                    return
                }
                refreshing = true
                let pass = Pass()
                deadline = Task { [timeout] in
                    do { try await timeout() } catch { return }
                    guard !Task.isCancelled else { return }
                    // Only an unanswered feed is a failure.
                    if pass.feedPending { feedUnavailable = true }
                    finishRefresh(false)
                }
                operation = Task {
                    guard !Task.isCancelled else { return }
                    let changed = await refreshOnce(pass)
                    if !Task.isCancelled { finishRefresh(changed) }
                }
            }
        } onCancel: {
            Task { @MainActor in
                guard let waiter = self.waiters.removeValue(forKey: id) else { return }
                waiter.resume(returning: false)
                if self.waiters.isEmpty { self.finishRefresh(false) }
            }
        }
    }

    private func finishRefresh(_ changed: Bool) {
        deadline?.cancel()
        deadline = nil
        operation?.cancel()
        operation = nil
        refreshing = false
        let callbacks = waiters.values
        waiters.removeAll()
        for callback in callbacks { callback.resume(returning: changed) }
    }

    // One per shared pass, so a late operation cannot report for its successor.
    @MainActor private final class Pass {
        var feedPending = false
    }

    private func refreshOnce(_ pass: Pass) async -> Bool {
        await load()
        guard !archiveUnavailable, !Task.isCancelled else { return false }
        #if XENON_FEATURE_REPORT_SYNC
        let priorDeletions = state.reportSync?.reportSyncTombstones
        // An import also requests a feed refresh. Only actual changes below
        // need to schedule a second pass while that import is running.
        if !syncingFeedback { requestReportSync() }
        #endif
        let before = items.map(\.history)
        for operation in revocations.values { await operation.value }
        let result: (state: ReportArchive.State, partial: Bool)
        pass.feedPending = true
        do {
            try Task.checkCancellation()
            result = try await archive.refresh(readFeed: canEnroll, channel: running?.channel) { pass.feedPending = false }
        } catch {
            pass.feedPending = false
            guard !Task.isCancelled else { return false }
            await load()
            feedUnavailable = true
            return false
        }
        guard !Task.isCancelled else { return false }
        apply(result.state)
        #if XENON_FEATURE_CONTRIBUTOR
        await checkContributor()
        // The last waiter may have left and another pass may now own the warning and deadline.
        guard !Task.isCancelled else { return false }
        #endif
        // Another report's unreadable receipt keeps the warning without hiding this pass's matches.
        feedUnavailable = result.partial
        let changed = before != items.map(\.history)
        #if XENON_FEATURE_REPORT_SYNC
        if changed || result.state.reportSync?.reportSyncTombstones != priorDeletions { requestReportSync() }
        #endif
        // Once consumed, a notice cannot be retried. Keep background callers waiting for the system handoff.
        deadline?.cancel()
        var consumed: [FollowedReport] = []
        for item in items where item.pendingNotices != nil {
            do {
                guard let snapshot = try await archive.consumeNotice(item) else { continue }
                apply(snapshot)
            } catch is CancellationError {
                break
            } catch {
                feedUnavailable = true
                continue
            }
            consumed.append(item)
        }
        // Finish committed handoffs even if the last caller explicitly cancelled.
        await present(consumed)
        return changed
    }

    /// One report with news keeps its own sentence. Several share one alert and one sound.
    private func present(_ consumed: [FollowedReport]) async {
        guard let alerts else { return }
        var news: [FollowedReport] = []
        for item in consumed {
            if await presentable(item) != nil { news.append(item) }
        }
        // A report muted or forgotten while this pass ran never counts.
        news.removeAll { item in !items.contains { $0.id == item.id && !$0.isMuted } }
        if news.count == 1 { return await present(news[0]) }
        guard news.count > 1, canEnroll else { return }
        _ = await alerts.add(FollowedReport.bundleAttempt(news), body: ReportNotice.bundleBody(count: news.count))
    }

    private func present(_ item: FollowedReport) async {
        guard let alerts else { return }
        func owned() -> Bool {
            canEnroll && items.contains { $0.id == item.id && !$0.isMuted && $0.revision == item.revision }
        }
        guard let body = await presentable(item), owned() else { return }
        // Each attempt has its own identifier and removes only itself once it loses
        // ownership. It replaces earlier alerts after the system accepts it, and only
        // while it still owns the report, so a late attempt cannot remove a newer one.
        let attempt = item.alertAttempt()
        guard await alerts.add(attempt, body: body) else { return }
        let current = await presentable(item)
        guard owned(), current == body else { return alerts.remove([attempt]) }
        let earlier = await alerts.identifiers().filter { $0 != attempt && FollowedReport.id(forAlert: $0) == item.id }
        guard owned() else { return alerts.remove([attempt]) }
        if !earlier.isEmpty { alerts.remove(earlier) }
    }

    private func clearAlerts(for item: FollowedReport) async {
        guard let alerts else { return }
        let attempts = await alerts.identifiers().filter(item.covers(alert:))
        if !attempts.isEmpty { alerts.remove(attempts) }
    }

    public func setMuted(_ muted: Bool, for item: FollowedReport) async -> Bool {
        do {
            apply(try await archive.setMuted(muted, id: item.id))
            guard items.contains(where: { $0.id == item.id && $0.isMuted == muted }) else { return false }
            if muted { await clearAlerts(for: item) }
            return true
        } catch {
            archiveUnavailable = true
            return false
        }
    }

    /// Opening a report's details clears its Updated mark.
    public func markViewed(_ item: FollowedReport) async { await markViewed([item]) }

    /// Clears the Updated marks these reports were shown with, in one save. False when it cleared none.
    @discardableResult
    public func markViewed(_ shown: [FollowedReport]) async -> Bool {
        let updated = shown.filter(\.hasUpdate)
        guard !updated.isEmpty else { return false }
        do {
            guard let saved = try await archive.markViewed(Dictionary(uniqueKeysWithValues: updated.map { ($0.id, $0.revision) }))
            else { return false }
            apply(saved)
            return true
        } catch {
            archiveUnavailable = true
            return false
        }
    }

    #if XENON_FEATURE_REPORT_SYNC
    @ObservationIgnored private var transferring = false
    @ObservationIgnored private var consentRevision = 0
    @ObservationIgnored var reportCloud: (zone: any PrivateZone, keys: any FeedbackReceiptStore)?
    @ObservationIgnored private var syncAgain = false
    private var syncTask: Task<Bool, Never>?
    public var syncingFeedback: Bool { syncTask != nil }
    public var syncsFeedback: Bool { state.reportSync?.enabled == true }
    public var restoringFeedback: Bool { syncsFeedback && !disableSyncFailed && syncFailure == .missingKey }
    public var needsReportRetry: Bool {
        guard syncsFeedback, hasReportCloud, !disableSyncFailed else { return false }
        switch syncFailure {
        case .missingKey, .conflict, .expired, .unavailable: return true
        case .changed, .invalid, nil: return false
        }
    }
    public var hasReportCloud: Bool { reportCloud != nil }
    public private(set) var syncFailure: CloudFailure?
    public private(set) var disableSyncFailed = false

    /// Archive changes during a pass need another pull. Never make local
    /// confirmation, the feed or notification delivery wait for CloudKit.
    @discardableResult
    public func requestReportSync(enable: Bool = false) -> Task<Bool, Never>? {
        guard loaded, !disableSyncFailed, enable || syncsFeedback else { return nil }
        if let syncTask {
            syncAgain = true
            return syncTask
        }
        let revision = consentRevision
        let task = Task { () -> Bool in
            defer { syncTask = nil }
            guard let reportCloud else {
                syncFailure = .unavailable
                return false
            }
            var enrolling = enable
            repeat {
                guard revision == consentRevision else { return false }
                syncAgain = false
                do {
                    let waiting = try await synchronizeReports(using: reportCloud.zone, keys: reportCloud.keys, enable: enrolling)
                    guard revision == consentRevision else { return false }
                    syncFailure = waiting ? .missingKey : nil
                    if canEnroll, await archive.publisherCheckPending {
                        // The foreground pass may already have collected its
                        // readers. Join it before requesting a fresh feed.
                        if refreshing { await refresh() }
                        if await archive.publisherCheckPending { await refresh() }
                    }
                } catch {
                    guard revision == consentRevision else { return false }
                    syncFailure = error as? CloudFailure ?? .unavailable
                }
                enrolling = false
            } while syncAgain && syncsFeedback
            return syncsFeedback && syncFailure == nil
        }
        syncTask = task
        return task
    }

    public func disableReportSync() async throws {
        syncFailure = nil
        do {
            try await setReportSync(false)
            disableSyncFailed = false
        } catch {
            disableSyncFailed = true
            throw error
        }
    }

    @discardableResult
    func synchronizeReports(using zone: any PrivateZone, keys: any FeedbackReceiptStore,
                            enable: Bool = false, rotate: Bool = false) async throws -> Bool {
        guard enable || state.reportSync?.consent != nil else { return false }
        guard !transferring else { throw CloudFailure.conflict }
        transferring = true
        defer { transferring = false }
        let endpoint = archive.client.endpoint
        let cloud = EncryptedCloudStore(zone: zone, keys: keys,
                                        collection: "reports.v1.\(endpoint.origin.absoluteString)/\(endpoint.appId)",
                                        directory: archive.directory)
        let prior = consentRevision
        let scope = try await cloud.currentScope()
        guard prior == consentRevision else { throw CloudFailure.changed }
        if enable { apply(try await archive.setReportSync(true, scope: scope)) }
        guard let consent = state.reportSync?.consent, state.reportSync?.scope == scope else {
            throw CloudFailure.changed
        }
        return try await cloud.reconcile(self, archive: archive, scope: scope, consent: consent, rotate: rotate)
    }

    func setReportSync(_ enabled: Bool) async throws {
        consentRevision += 1
        apply(try await archive.setReportSync(enabled))
    }

    func reportTransfers() async throws -> [ReportTransfer] {
        try await archive.transfers()
    }

    func receive(_ transfer: ReportTransfer) async throws {
        let prior = items.first { $0.id == transfer.record.id }
        do {
            try await archive.receive(transfer)
        } catch {
            // A row may already be durable when a Keychain write fails.
            await reloadAfterTransfer(prior)
            throw error
        }
        await reloadAfterTransfer(prior)
    }

    private func reloadAfterTransfer(_ prior: FollowedReport?) async {
        await load()
        if let prior, !items.contains(where: { $0.id == prior.id }) { await clearAlerts(for: prior) }
    }
    #endif

    public func forget(_ item: FollowedReport, everywhere: Bool? = nil) async -> Bool {
        do {
            apply(try await archive.forget(item.id, everywhere: everywhere))
            #if XENON_FEATURE_REPORT_SYNC
            // Publish the deletion even if the service revocation stalls.
            requestReportSync()
            #endif
            await clearAlerts(for: item)
            revocations[item.id] = Task {
                try? await archive.revoke(item.id)
                revocations[item.id] = nil
                #if XENON_FEATURE_REPORT_SYNC
                requestReportSync()
                #endif
            }
            return true
        } catch {
            archiveUnavailable = true
            return false
        }
    }

    func deliver(_ payload: FeedbackSubmissionPayload, attachments: [Data], attestor: FeedbackAttestor,
                 retry: Bool, authorize: @escaping @MainActor @Sendable () -> Bool) async -> FeedbackDeliveryOutcome {
        await archive.deliver(payload, attachments: attachments, attestor: attestor, retry: retry, authorize: authorize)
    }

    func beginSending(_ id: UUID) -> Bool { sending.insert(id).inserted }
    func endSending(_ id: UUID) { sending.remove(id) }
    func isSending(_ id: UUID) -> Bool { sending.contains(id) }

    func finish(_ id: UUID, origin: URL?) async { try? await archive.finish(id, origin: origin) }

    func hasPending(_ id: UUID) async -> Bool? { try? await archive.hasPending(id) }

    func confirm(_ sent: FeedbackConfirmation, id: UUID, date: Date, title: String? = nil,
                 message: String? = nil, rememberAt revision: Int?) async -> Bool {
        do {
            apply(try await archive.confirm(FollowedReport(id: id, reference: sent.reference, date: date,
                                                           title: title, message: message, droppedAttachments: sent.droppedAttachments),
                                            rememberAt: revision))
            #if XENON_FEATURE_REPORT_SYNC
            requestReportSync()
            #endif
            return true
        } catch {
            archiveUnavailable = true
            return false
        }
    }
}

#if XENON_FEATURE_REPORT_SYNC
extension FollowedReport {
    var transferRecord: ReportTransfer.Record {
        .init(id: id, content: .followed(.init(reference: reference, date: date, title: title, message: message,
                                               history: history, observedDates: observedDates, revision: revision)))
    }

    static func restoring(_ id: UUID, from snapshot: ReportTransfer.Snapshot) -> Self {
        Self(id: id, reference: snapshot.reference, date: snapshot.date)
    }

    mutating func merge(_ snapshot: ReportTransfer.Snapshot) throws {
        guard reference == snapshot.reference, date == snapshot.date,
              snapshot.observedDates.map({ $0.count == snapshot.history.count }) ?? true,
              snapshot.revision != 0 || snapshot.history.isEmpty else { throw FeedbackRefusal.invalid }
        // Older devices may have no text. Filling a gap never clears a local
        // value, even when the incoming publisher revision is newer.
        title = title ?? snapshot.title
        message = message ?? snapshot.message
        guard snapshot.revision > revision else {
            if snapshot.revision == revision, snapshot.history != history { throw FeedbackRefusal.conflict }
            return
        }
        var seen = seenNotices ?? Set(history.flatMap(\.noticeKeys))
        seen.formUnion(snapshot.history.flatMap(\.noticeKeys))
        seenNotices = seen
        pendingNotices = nil
        history = snapshot.history
        revision = snapshot.revision
        observedDates = snapshot.observedDates
    }
}
#endif
