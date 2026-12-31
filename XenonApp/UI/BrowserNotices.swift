import Combine
import SwiftUI
import XenonCore

/// Transient feedback belongs to the pane that owns its controls and palette.
/// Page actions stay local to their tab. Window actions appear only once in a split.
struct BrowserNotices: View {
    @Environment(\.noticeMotion) private var noticeMotion
    @Environment(BrowserStore.self) private var browser
    @Environment(\.showSheet) private var showSheet
    @Environment(\.openReportedFix) private var openReportedFix
    @State private var reportedFix: String?
    #if XENON_FEATURE_CONTRIBUTOR
    @State private var showingCredit = false
    #endif
    @Environment(\.openDownload) private var openDownload
    @ObservedObject var tab: BrowserTab
    @ObservedObject var downloads: DownloadStore
    let openSettings: (SettingsPage?) -> Void
    @State private var slowTransfer: DownloadStore.Transfer.ID?

    var body: some View {
        let primary = browser.tabManager.selectedTabID == tab.id
        VStack(spacing: 0) {
            if let id = tab.darkPageNotice {
                let dismiss: @MainActor () -> Void = { if tab.darkPageNotice == id { tab.darkPageNotice = nil } }
                let title = BrowserTab.alreadyDarkTitle
                let action = "Dismiss Dark Page explanation"
                let message = "This website uses its own dark theme. Xenon leaves it unchanged to preserve its original colors."
                NoticePill(symbol: ToolbarButton.darkPage.symbol, trigger: id, dismiss: dismiss) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(title).bold()
                        Text(message)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 12)
                    BrowserControl(dismissing: action, action: dismiss)
                }
                .noticeLifetime(nil, id: id, says: title + ". " + message, action: action, dismiss: dismiss)
            } else if primary, browser.library.notice != nil {
                LibraryNotice()
            } else if primary, let id = browser.interruptedSession {
                let dismiss: @MainActor () -> Void = { if browser.interruptedSession == id { browser.interruptedSession = nil } }
                NoticePill(symbol: "exclamationmark.triangle", dismiss: dismiss) {
                    Text("Xenon closed unexpectedly. Send report?")
                        .fixedSize(horizontal: false, vertical: true)
                    BrowserControl(title: "Send Report", symbol: "doc.text.magnifyingglass") {
                        guard browser.interruptedSession == id else { return }
                        browser.interruptedSession = nil
                        showSheet(.crashReport, tab)
                    }
                    BrowserControl(dismissing: "Dismiss crash report", action: dismiss)
                }
                .noticeLifetime(.unexpectedClose, id: id, says: "Xenon closed unexpectedly", action: "Send Report",
                                dismiss: dismiss)
            } else {
                pageNotice
                if primary {
                    if !tab.isPrivate, let openReportedFix, let reports = browser.profile.updates.reports {
                        fixNotice(reports, open: openReportedFix)
                    }
                    if !tab.isPrivate || !browser.privacy.privateIsLocked { downloadNotice }
                }
            }
            // Undo expires on its own timer, so a notice that waits for an answer must not take its place.
            if primary, !tab.isPrivate { UndoCloseButton() }
        }
        .frame(maxWidth: 420)
        .padding(.horizontal, 8)
        .animation(noticeMotion, value: browser.library.notice?.id)
        .animation(noticeMotion, value: openReportedFix == nil ? nil : reportedFix)
        .animation(noticeMotion, value: browser.interruptedSession)
        .animation(noticeMotion, value: tab.loadCutShort)
        .animation(noticeMotion, value: tab.darkPageNotice)
        .animation(noticeMotion, value: tab.deferredSettingsNotice)
        .animation(noticeMotion, value: tab.refusedAddress?.id)
        .animation(noticeMotion, value: tab.reader.readerUnavailable)
        .animation(noticeMotion, value: tab.popUps.blockedPopUps.count)
        .animation(noticeMotion, value: tab.popUps.blockedPopUps.noticeID)
        .animation(noticeMotion, value: tab.translator.translation)
        .animation(noticeMotion, value: downloads.completed)
        .animation(noticeMotion, value: downloads.transfers.last?.id)
        .animation(noticeMotion, value: slowTransfer)
        .task(id: downloads.transfers.last?.id) {
            // A quick download goes straight to its finished notice. Progress appears once it takes a moment.
            guard let id = downloads.transfers.last?.id else { return }
            try? await Task.sleep(for: .seconds(0.6))
            if !Task.isCancelled { slowTransfer = id }
        }
    }

    @ViewBuilder private func fixNotice(_ reports: FeedbackReports, open: @escaping (UUID) -> Void) -> some View {
        let current = reportedFix.flatMap { reports.report(forFix: $0) == nil ? nil : $0 }
        let note = current ?? reports.nextFix
        let item = note.flatMap { reports.report(forFix: $0) }
        #if XENON_FEATURE_CONTRIBUTOR
        let reward = showingCredit || reports.contributorReveal
        #else
        let reward = false
        #endif
        if item != nil || reward {
            let dismiss: @MainActor () -> Void = {
                if reportedFix == note { reportedFix = nil }
                #if XENON_FEATURE_CONTRIBUTOR
                showingCredit = false
                #endif
            }
            let message = "You helped make Xenon better"
            let action = "View fix"
            #if XENON_FEATURE_CONTRIBUTOR
            let detail = "Kintsugi is yours. Find it in Browser Theme and App Icon."
            let choose = "Choose Kintsugi"
            let announcement = reward ? message + ". " + detail : message
            let actions = reward ? (item == nil ? choose : choose + ", " + action) : action
            #else
            let announcement = message
            let actions = action
            #endif
            NoticePill(symbol: "checkmark.bubble.fill", trigger: item?.id, dismiss: dismiss) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(message)
                    #if XENON_FEATURE_CONTRIBUTOR
                    if reward { Text(detail).font(.footnote) }
                    #endif
                }
                .fixedSize(horizontal: false, vertical: true)
                .padding(.vertical, reward ? 10 : 0)
                #if XENON_FEATURE_CONTRIBUTOR
                if reward {
                    BrowserControl(title: choose, symbol: "paintpalette") {
                        dismiss()
                        openSettings(nil)
                    }
                }
                #endif
                if let item {
                    BrowserControl(title: action, symbol: "doc.text.magnifyingglass") {
                        dismiss()
                        open(item.id)
                    }
                }
                BrowserControl(dismissing: "Dismiss fix", action: dismiss)
            }
            .onAppear {
                if let note, reports.nextFix == note {
                    reports.acknowledgeFixes()
                    reportedFix = note
                }
                #if XENON_FEATURE_CONTRIBUTOR
                if reports.acknowledgeContributor() != nil { showingCredit = true }
                #endif
            }
            .noticeLifetime(nil, id: [note, reward ? actions : nil], says: announcement, action: actions)
        }
    }

    @ViewBuilder private var pageNotice: some View {
        if let (id, settingAllows) = tab.refusedAddress {
            let dismiss: @MainActor () -> Void = { if tab.refusedAddress?.id == id { tab.refusedAddress = nil } }
            let message = "Address not opened. "
                + (settingAllows ? "Allow sign-in details in Settings." : "It includes sign-in details.")
            let action = settingAllows ? "Search Settings" : nil
            NoticePill(symbol: "person.badge.key", trigger: id, dismiss: dismiss) {
                // Three lines on a phone, which outgrow the pill's minimum height.
                Text(message).fixedSize(horizontal: false, vertical: true).padding(.vertical, 10)
                if let action {
                    BrowserControl(title: action, symbol: "gearshape") {
                        dismiss()
                        openSettings(.search)
                    }
                }
                BrowserControl(dismissing: "Dismiss address notice", action: dismiss)
            }
            .noticeLifetime(.addressRefused, id: id, says: message, action: action, dismiss: dismiss)
        } else if let id = tab.popUps.blockedPopUps.noticeID {
            let count = tab.popUps.blockedPopUps.count
            let dismiss: @MainActor () -> Void = { tab.popUps.dismissPopUp(id) }
            let message = count == 1 ? "Pop-up blocked" : "\(count.formatted()) pop-ups blocked"
            let action = count == 1 ? "Open" : "Show blocked pop-ups"
            NoticePill(symbol: "rectangle.on.rectangle", trigger: id, dismiss: dismiss) {
                Text(message)
                    .contentTransition(.numericText())
                BrowserControl(title: action,
                               symbol: count == 1 ? "arrow.up.forward.square" : "list.bullet", feedback: .actionOwned) {
                    Task {
                        if await tab.popUps.openPopUp(id, fromNotice: true) { browser.haptics.play(.open) }
                    }
                }
                BrowserControl(dismissing: "Dismiss pop-up", action: dismiss)
            }
            .noticeLifetime(.popUps, id: id, says: message, action: action, dismiss: dismiss)
        } else if let id = tab.deferredSettingsNotice {
            let dismiss: @MainActor () -> Void = {
                if tab.deferredSettingsNotice == id { tab.deferredSettingsNotice = nil }
            }
            let message = "Changes apply the next time this page loads."
            NoticePill(symbol: "gearshape", trigger: id, dismiss: dismiss) {
                Text(message).fixedSize(horizontal: false, vertical: true)
                BrowserControl(dismissing: "Dismiss settings notice", action: dismiss)
            }
            .noticeLifetime(.changesSaved, id: id, says: message, dismiss: dismiss)
        } else if let id = tab.loadCutShort {
            let dismiss: @MainActor () -> Void = { if tab.loadCutShort == id { tab.loadCutShort = nil } }
            let message = "This page didn’t finish loading.", action = tab.holdsCallback ? nil : "Reload"
            NoticePill(symbol: "wifi.exclamationmark", dismiss: dismiss) {
                Text(message)
                if let action {
                    BrowserControl(title: action, symbol: "arrow.clockwise", feedback: .silent) { tab.reload() }
                }
                BrowserControl(dismissing: "Dismiss loading notice", action: dismiss)
            }
            .noticeLifetime(.loadCutShort, id: id, says: message, action: action, dismiss: dismiss)
        } else if tab.reader.readerUnavailable {
            let dismiss: @MainActor () -> Void = { tab.reader.readerUnavailable = false }
            let message = "Reader isn’t available for this page."
            NoticePill(symbol: "doc.plaintext", dismiss: dismiss) {
                Text(message)
                BrowserControl(dismissing: "Dismiss Reader notice", action: dismiss)
            }
            .noticeLifetime(.reader, id: tab.reader.readerFailure, says: message, dismiss: dismiss)
        } else {
            switch tab.translator.translation {
            case .translating(let request):
                let message = "Translating page", action = "Cancel Translation"
                NoticePill(symbol: nil) {
                    Text(message)
                    BrowserControl(dismissing: action, action: tab.translator.toggleTranslation)
                }
                .noticeLifetime(.translating, id: request, says: message, action: action)
            case .translated(let request, showsNotice: true):
                let message = "Page translated", action = "Show Original"
                NoticePill(symbol: "checkmark", dismiss: tab.translator.dismissTranslationNotice) {
                    Text(message)
                    BrowserControl(title: action, symbol: "arrow.uturn.backward", action: tab.translator.toggleTranslation)
                    BrowserControl(dismissing: "Dismiss Translation notice", action: tab.translator.dismissTranslationNotice)
                }
                .noticeLifetime(.translated, id: request, says: message, action: action,
                                dismiss: tab.translator.dismissTranslationNotice)
            case .failed(let request):
                let message = "Couldn’t translate page", action = "Retry Translation"
                NoticePill(symbol: "exclamationmark", dismiss: tab.translator.dismissTranslationNotice) {
                    Text(message)
                    BrowserControl(title: action, symbol: "arrow.clockwise", feedback: .silent, action: tab.translator.toggleTranslation)
                    BrowserControl(dismissing: "Dismiss Translation notice", action: tab.translator.dismissTranslationNotice)
                }
                .noticeLifetime(.translationFailed, id: request, says: message, action: action,
                                dismiss: tab.translator.dismissTranslationNotice)
            default:
                EmptyView()
            }
        }
    }

    @ViewBuilder private var downloadNotice: some View {
        if let completed = downloads.completed {
            let dismiss: @MainActor () -> Void = { if downloads.completed == completed { downloads.completed = nil } }
            NoticePill(symbol: "checkmark", badgeAction: (Self.showDownloads, {
                guard downloads.completed == completed else { return }
                downloads.completed = nil
                showSheet(.downloads, tab)
            }), dismiss: dismiss) {
                Text(completed.lastPathComponent).lineLimit(1).truncationMode(.middle)
                if let add = AddableFile(file: completed)?.action {
                    BrowserControl(title: add.title, symbol: add.symbol) {
                        dismiss()
                        openDownload(completed)
                    }
                }
                BrowserControl(dismissing: "Dismiss", action: dismiss)
            }
            // A file can carry the name of a private page, so the announcement leaves it to the notice.
            .noticeLifetime(.downloadComplete, id: downloads.completion, says: NoticeKind.downloadComplete.title,
                            action: Self.showDownloads, dismiss: dismiss)
        } else if let item = downloads.transfers.last, item.id == slowTransfer || item.failure != nil {
            let kind = item.failure == nil ? NoticeKind.downloading : .downloadFailed
            NoticePill(symbol: "arrow.down", badgeAction: (Self.showDownloads, { showSheet(.downloads, tab) }),
                       vanishes: item.finishing) {
                TransferRow(downloads: downloads, item: item)
            }
            .noticeLifetime(kind, id: item.id, says: item.failure == nil ? "Downloading" : kind.title,
                            action: Self.showDownloads)
        }
    }

    private static let showDownloads = "Show Downloads"
}

/// A save or removal can be undone over a page or inside the library.
struct LibraryNotice: View {
    @Environment(\.noticeMotion) private var noticeMotion
    @Environment(BrowserStore.self) private var browser

    var body: some View {
        ZStack {
            if let notice = browser.library.notice {
                let dismiss: @MainActor () -> Void = { if browser.library.notice?.id == notice.id { browser.library.notice = nil } }
                NoticePill(symbol: notice.section.symbol, trigger: notice.id, dismiss: dismiss) {
                    Text(notice.kind.title)
                    BrowserControl(title: notice.action, symbol: "arrow.uturn.backward", feedback: .actionOwned) {
                        guard browser.library.notice?.id == notice.id else { return }
                        notice.perform(browser.library)
                    }
                    BrowserControl(dismissing: "Dismiss", action: dismiss)
                }
                .noticeLifetime(notice.kind, id: notice.id, says: notice.kind.title, action: notice.action,
                                dismiss: dismiss)
            }
        }
        .animation(noticeMotion, value: browser.library.notice?.id)
    }
}

/// Reads each notice out once, whichever of a profile's windows, panes and sheets show it.
@MainActor @Observable
final class NoticeAnnouncer {
    /// VoiceOver and Switch Control take longer to reach a notice's button than its timer allows.
    var waitsForAnswer = NoticeAnnouncer.assists
    /// Tests replace this.
    @ObservationIgnored var output: (String) -> Void = { text in
        // Queued, so neither what VoiceOver says about the action itself nor the next notice cuts it off.
        var announcement = AttributedString(text)
        announcement.accessibilitySpeechAnnouncementPriority = .low
        AccessibilityNotification.Announcement(announcement).post()
    }
    @ObservationIgnored private var announced = Set<AnyHashable>()
    @ObservationIgnored private var changes: AnyCancellable?

    private static var assists: Bool { UIAccessibility.isVoiceOverRunning || UIAccessibility.isSwitchControlRunning }

    init() {
        let center = NotificationCenter.default
        changes = center.publisher(for: UIAccessibility.voiceOverStatusDidChangeNotification)
            .merge(with: center.publisher(for: UIAccessibility.switchControlStatusDidChangeNotification))
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.waitsForAnswer = Self.assists } }
    }

    func announce(_ event: AnyHashable, _ message: String, action: String?) {
        guard announced.insert(event).inserted else { return }
        output(action.map { message + (message.hasSuffix(".") ? " " : ". ") + $0 + " button" } ?? message)
    }
}

extension View {
    /// `says` is what the notice is read out as, without anything a page supplied, and `action` its button.
    /// Leave both out for a control that is always there.
    func noticeLifetime<ID: Hashable>(_ kind: NoticeKind?, id: ID, says message: String?, action: String? = nil,
                                      dismiss: (@MainActor () -> Void)? = nil) -> some View {
        modifier(NoticeLifetime(kind: kind, event: [AnyHashable(kind), AnyHashable(id)], message: message,
                                action: action, dismiss: dismiss)).id(kind).id(id)
    }
}

/// Keep a timer attached to one event across layout changes. Progress can disappear without cancelling its work.
private struct NoticeLifetime: ViewModifier {
    @Environment(BrowserStore.self) private var browser
    @Environment(\.scenePhase) private var scenePhase
    let kind: NoticeKind?
    let event: [AnyHashable]
    let message: String?
    let action: String?
    let dismiss: (@MainActor () -> Void)?
    @AppStorage(NoticeKind.durationKey) private var standard = NoticeKind.defaultSeconds
    @AppStorage private var enabled: Bool
    @AppStorage private var seconds: Int
    @State private var expired = false

    init(kind: NoticeKind?, event: [AnyHashable], message: String?, action: String?,
         dismiss: (@MainActor () -> Void)?) {
        self.kind = kind
        self.event = event
        self.message = message
        self.action = action
        self.dismiss = dismiss
        let setting = kind ?? .undoClose
        _enabled = AppStorage(wrappedValue: true, setting.key)
        _seconds = AppStorage(wrappedValue: setting.initialDuration, setting.durationKey)
    }

    func body(content: Content) -> some View {
        // A requested explanation follows Banner Duration without requiring a
        // notification preference. Untimed announcements have no dismiss action.
        if kind != nil || dismiss != nil {
            // BrowserTab has already applied any per-site override to the global pop-up switch.
            let visible = kind == nil || kind == .popUps || enabled
            let duration = action != nil && browser.profile.announcer.waitsForAnswer ? nil
                : kind == nil || seconds == 0 ? standard : seconds
            if visible && !expired {
                announced(content).task(id: duration) {
                    guard let duration, NoticeKind.durations.contains(duration) else { return }
                    do { try await browser.profile.clock.sleep(for: .seconds(duration)) } catch { return }
                    guard !Task.isCancelled else { return }
                    if let dismiss { dismiss() } else { expired = true }
                }
            } else if !visible, kind != .undoClose, let dismiss {
                Color.clear.frame(width: 0, height: 0).task { dismiss() }
            }
        } else {
            announced(content)
        }
    }

    /// VoiceOver says nothing for a window that is not in front, so a notice waits for it to come back.
    private func announced(_ content: Content) -> some View {
        content.onChange(of: scenePhase == .active, initial: true) { _, active in
            if active, let message { browser.profile.announcer.announce(event, message, action: action) }
        }
    }
}

extension EnvironmentValues {
    /// Only notices in a page pane emerge from its address. Library sheets and Tabs keep their own transition.
    @Entry var noticeEdge: VerticalEdge?

    fileprivate var noticeMotion: Animation? {
        if noticeEdge != nil { return browserAnimation }
        return browserAnimation == nil ? nil : .spring(duration: 0.34, bounce: 0.14)
    }
}

private extension AnyTransition {
    @MainActor static func notice(from edge: VerticalEdge?) -> AnyTransition {
        guard let edge else { return XenonTheme.rise }
        return .offset(y: edge == .top ? -32 : 32).combined(with: .opacity).combined(with: .untouchable)
    }

    /// A leaving notice slides over the address. The page clips its drawing there, but not its touches.
    @MainActor static var untouchable: AnyTransition {
        .modifier(active: NoticeTouches(allowed: false), identity: NoticeTouches(allowed: true))
    }
}

private struct NoticeTouches: ViewModifier {
    let allowed: Bool

    func body(content: Content) -> some View { content.allowsHitTesting(allowed) }
}

/// The same glass, accent, type and transition for every notice, including Undo Close in Tabs.
private struct NoticePill<Content: View>: View {
    @Environment(\.browserTheme) private var theme
    @Environment(\.browserAnimation) private var motion
    @Environment(\.noticeEdge) private var edge
    @Environment(BrowserStore.self) private var browser
    @GestureState private var drag: CGSize?
    let symbol: String?
    var trigger: UUID?
    var badgeAction: (title: String, perform: () -> Void)?
    var dismiss: (() -> Void)?
    /// A pill the next notice replaces leaves at once, so the two never stack while one slides under the address.
    var vanishes = false
    @ViewBuilder let content: () -> Content

    var body: some View {
        let compact = edge != nil
        let shape = RoundedRectangle(cornerRadius: 22, style: .continuous).inset(by: compact ? 4 : 0)
        HStack(spacing: compact ? 0 : 4) {
            if let badgeAction {
                Button(action: badgeAction.perform) {
                    badge.frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(badgeAction.title)
                .help(badgeAction.title)
            } else {
                badge.padding(.leading, compact ? 12 : 5).padding(.trailing, compact ? 7 : 5)
                    .accessibilityHidden(true)
            }
            content()
        }
        .font(compact ? .footnote.weight(.medium) : .subheadline.weight(.semibold))
        .foregroundStyle(theme.ink)
        .padding(.trailing, 4)
        .frame(minHeight: 44)
        .background(theme.panel(opacity: 0.84), in: shape)
        .floatingBrowserControl(in: shape)
        .overlay {
            if !theme.increasedContrast && !theme.reduceTransparency {
                shape.strokeBorder(.white.opacity(0.28), lineWidth: 0.75).allowsHitTesting(false)
            }
        }
        .shadow(color: theme.secondary.opacity(compact ? 0.08 : 0.18), radius: compact ? 3 : 9, y: compact ? 1 : 4)
        .contentShape(Capsule())
        .geometryGroup()
        .offset(drag ?? .zero)
        .animateDragReset(drag, with: motion)
        .gesture(DragGesture(minimumDistance: 12, coordinateSpace: .global)
            .updating($drag) { value, shift, _ in
                let delta = value.translation
                shift = abs(delta.width) > abs(delta.height)
                    ? CGSize(width: delta.width, height: 0)
                    : CGSize(width: 0, height: max(0, delta.height))
            }
            .onEnded { value in
                let delta = value.translation
                let projected = value.predictedEndTranslation
                let sideways = abs(delta.width) > abs(delta.height)
                guard let dismiss, sideways ? abs(projected.width) > 80 : delta.height > 0 && projected.height > 44
                else { return }
                dismiss()
                browser.haptics.play(.swipeOrBulkClose)
            }, including: dismiss == nil || edge == nil ? .subviews : .all)
        .transition(motion == nil ? .identity : .asymmetric(insertion: .notice(from: edge), removal: removal))
    }

    private var removal: AnyTransition {
        if vanishes { return .identity }
        guard let drag, drag != .zero else { return .notice(from: edge) }
        let exit: Edge = drag.height > 0 ? .bottom : drag.width < 0 ? .leading : .trailing
        return .move(edge: exit).combined(with: .opacity).combined(with: .untouchable)
    }

    private var badge: some View {
        ZStack {
            if edge == nil {
                Circle().fill(theme.badgeGradient(isPrivate: false)).frame(width: 34, height: 34)
            }
            if let symbol {
                Image(systemName: symbol)
                    .font(edge == nil ? .system(size: 16, weight: .bold) : .footnote.weight(.semibold))
                    .foregroundStyle(edge == nil ? Color.white : theme.tint)
                    .symbolEffect(.bounce, value: motion == nil || edge != nil ? nil : trigger)
            } else {
                ProgressView().tint(edge == nil ? .white : theme.tint)
            }
        }
        .frame(minWidth: edge == nil ? 34 : 18, minHeight: edge == nil ? 34 : 18)
    }
}

struct UndoCloseButton: View {
    @Environment(\.noticeMotion) private var noticeMotion
    @Environment(\.noticeEdge) private var edge
    @Environment(BrowserStore.self) private var browser
    @Environment(\.browserAnimation) private var motion
    var includeRecent = false
    /// The overview must capture the source and freeze its cards before restoring the tab.
    var perform: ((() -> Void) -> Void)?

    var body: some View {
        let count = browser.tabManager.undoTabs.count
        let last = includeRecent && count == 0 ? browser.tabManager.recentlyClosed.first : nil
        let title = last != nil ? "Reopen last closed tab" : count == 1 ? "Undo close tab" : "Undo close \(count) tabs"
        let trigger = browser.tabManager.undoTabs.first?.id ?? last?.id
        let dismiss: @MainActor () -> Void = { if browser.tabManager.undoTabs.first?.id == trigger { browser.tabManager.dismissUndo() } }
        ZStack {
            if trigger != nil {
                Button {
                    let restore = {
                        if let last { browser.tabManager.reopen(last) } else { browser.tabManager.undoClose() }
                    }
                    if let perform { perform(restore) } else { withAnimation(motion) { restore() } }
                } label: {
                    NoticePill(symbol: "arrow.uturn.backward", trigger: trigger, dismiss: dismiss) {
                        Text(last != nil ? "Reopen Tab" : count > 1 ? "Undo Close \(count) Tabs" : "Undo Close")
                            .contentTransition(.numericText())
                            .padding(.trailing, 12)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(title)
                .help(title)
                // A swipe away has no VoiceOver or Switch Control equivalent, and its notice no longer leaves by itself.
                .accessibilityActions { if last == nil { Button("Dismiss", action: dismiss) } }
                .noticeLifetime(last == nil ? .undoClose : nil, id: trigger,
                                says: last != nil ? nil : count == 1 ? "Tab closed" : "\(count) tabs closed",
                                action: "Undo", dismiss: dismiss)
                .transition(motion == nil ? .identity : .notice(from: edge))
            }
        }
        .animation(noticeMotion, value: trigger)
    }
}
