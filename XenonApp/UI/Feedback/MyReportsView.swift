import FeedbackIntakeClient
import SwiftUI
import XenonCore

#if XENON_FEATURE_REPORT_SYNC
@MainActor
extension FeedbackReports {
    var followLocation: String {
        syncsFeedback ? "Following this report. iCloud sync is on." : "Following on this device."
    }
}

// Keep background work out of the form. The same toolbar item owns status,
// recovery and retry on the settings, inbox, archive and detail screens.
struct ReportSyncControl: View {
    @Environment(\.browserTheme) private var theme
    @State private var showing = false
    let reports: FeedbackReports

    private var status: (symbol: String, title: String, detail: String?) {
        if reports.disableSyncFailed {
            return ("exclamationmark.icloud", "Sync is still on", "Unlock this device and turn off sync again in Feedback settings.")
        }
        if reports.restoringFeedback {
            return ("icloud.and.arrow.down", "Restoring reports", "Reports and their updates can arrive separately. Xenon will keep checking while you browse.")
        }
        if reports.syncingFeedback {
            return ("arrow.triangle.2.circlepath.icloud", "Syncing reports", "You can keep using My Reports.")
        }
        if let failure = reports.syncFailure {
            let message: String = switch failure {
            case .changed: "Return to the iCloud account you used for these reports."
            case .invalid: "Xenon couldn’t verify the iCloud copy. Your saved reports are still here."
            case .expired, .conflict: "The iCloud copy changed. Try syncing again."
            default: !reports.hasReportCloud ? "iCloud is unavailable in this build. Reports stay on this device."
                : reports.syncsFeedback ? "Xenon couldn’t reach iCloud. Your reports are saved on this device."
                : "Xenon couldn’t turn on sync. Check that you’re signed in to iCloud and try again."
            }
            return ("exclamationmark.icloud", reports.syncsFeedback ? "Sync paused" : "Sync is off", message)
        }
        if reports.unavailable {
            return ("exclamationmark.triangle", "Updates unavailable", nil)
        }
        return ("icloud", "iCloud sync is on", "Your followed reports sync across devices where you’ve turned this on.")
    }

    var body: some View {
        if reports.syncsFeedback || reports.syncingFeedback || reports.syncFailure != nil || reports.unavailable {
            let state = status
            BrowserControl(title: "Report status", symbol: state.symbol) { showing = true }
                .accessibilityValue(state.title)
                .popover(isPresented: $showing) {
                    BrowserPopover {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text(state.title).font(.headline)
                                Spacer()
                                if !reports.syncingFeedback && !reports.disableSyncFailed &&
                                    (reports.unavailable || reports.syncsFeedback && reports.syncFailure != nil) {
                                    BrowserControl(title: "Retry", symbol: "arrow.clockwise", feedback: .silent) {
                                        showing = false
                                        Task { await reports.refresh() }
                                    }
                                }
                                BrowserControl(dismissing: "Close report status") { showing = false }
                            }
                            if let detail = state.detail {
                                Text(detail).font(.subheadline).foregroundStyle(.secondary)
                            }
                            if reports.unavailable {
                                Text("Showing the last saved status. Try refreshing again when you’re online.")
                                    .font(.subheadline).foregroundStyle(.secondary)
                            }
                        }
                        .padding()
                    }
                    .browserPalette(theme)
                }
        }
    }
}
#endif

struct MyReportsView: View {
    @Environment(\.scenePhase) private var phase
    @Environment(\.browserAnimation) private var motion
    @Environment(\.browserTheme) private var theme
    @Environment(BrowserStore.self) private var browser
    @Environment(\.dismiss) private var dismiss
    @State private var forgetting: (item: FollowedReport, everywhere: Bool)?
    @State private var savingMute: UUID?
    let reports: FeedbackReports
    var reportID: UUID? = nil
    /// Lists only the opened reports that are done here. The main list links here, so it never grows with them.
    var showsArchive = false

    private var everywhere: Bool {
        #if XENON_FEATURE_REPORT_SYNC
        reports.syncsFeedback
        #else
        false
        #endif
    }

    private var forgetTitle: String {
        #if XENON_FEATURE_REPORT_SYNC
        if everywhere { return "Forget Everywhere" }
        #endif
        return "Forget Report"
    }

    private var title: String {
        if reportID != nil { return "Report Details" }
        return showsArchive ? "Archived Reports" : SettingsPage.Control.myReports
    }

    private var current: FollowedReport? {
        reports.items.first { $0.id == reportID }
    }

    var body: some View {
        Form {
            if phase == .active, browser.canShowReports {
                #if XENON_FEATURE_REPORT_SYNC
                // The toolbar presents both feed and sync status without shifting the form.
                #else
                if reports.unavailable {
                    Label("Can’t refresh reports. Showing the last saved status.", systemImage: "exclamationmark.triangle")
                }
                #endif
                if let item = current {
                    details(item)
                } else if reportID == nil {
                    list
                }
            }
        }
        .privacySensitive()
        .animation(phase == .active ? motion : nil, value: [reports.active, reports.archived])
        .settingsPage(title)
        .onChange(of: current?.id) { _, id in
            if reportID != nil && id == nil { dismiss() }
        }
        .task { if reportID == nil, !showsArchive { await reports.refresh() } }
        .task(id: current) { if let current { await reports.markViewed(current) } }
        .refreshable { await reports.refresh() }
        .toolbar {
            #if XENON_FEATURE_REPORT_SYNC
            if phase == .active, browser.canShowReports {
                ToolbarItem(placement: .topBarTrailing) { ReportSyncControl(reports: reports) }
            }
            #endif
            if let current, browser.canShowReports {
                ToolbarItem(placement: .topBarTrailing) {
                    BrowserControl(confirming: forgetTitle) { forgetting = (current, everywhere) }
                        .foregroundStyle(.red)
                }
            }
            if reportID == nil, !showsArchive, browser.canShowReports, reports.items.contains(where: \.hasUpdate) {
                ToolbarItem(placement: .topBarTrailing) {
                    BrowserControl(title: "Mark All as Read", symbol: "checkmark.circle", feedback: .actionOwned) {
                        let shown = reports.items
                        Task {
                            if await reports.markViewed(shown) { browser.haptics.play(.tap) }
                        }
                    }
                }
            }
            ToolbarItem(placement: .primaryAction) {
                BrowserControl(title: "Refresh Reports", symbol: "arrow.clockwise", feedback: .silent) {
                    Task { await reports.refresh() }
                }
                .disabled(reports.refreshing)
            }
        }
        .confirmationDialog("Forget this report?", isPresented: Binding(
            get: { forgetting != nil }, set: { if !$0 { forgetting = nil } }
        ), titleVisibility: .visible, presenting: forgetting) { choice in
            Button(forgetTitle, role: .destructive) {
                guard browser.canShowReports, everywhere == choice.everywhere else { return }
                Task {
                    if await reports.forget(choice.item, everywhere: choice.everywhere) { browser.haptics.play(.discard) }
                }
            }
        } message: { choice in
            #if XENON_FEATURE_REPORT_SYNC
            if choice.everywhere {
                Text("Remove the saved report from iCloud and all syncing devices and stop updates. Keep sync on until deletion finishes. Support keeps your submission. You keep earned rewards.")
            } else {
                Text("Remove this copy and stop updates here. Copies in iCloud and on other devices stay. Support keeps your submission. You keep earned rewards.")
            }
            #else
            Text("This removes your saved message and history and stops updates on this device. It won’t delete the submitted report.")
            #endif
        }
    }

    @ViewBuilder private var list: some View {
        if reports.items.isEmpty {
            if reports.loaded || reports.unavailable {
                empty(reports.unavailable ? "Reports Unavailable" : "No Followed Reports",
                      reports.unavailable ? "Unlock this device and try again." : "Choose Follow Report when you send feedback.")
            } else {
                ProgressView("Loading reports")
            }
        } else {
            let shown = showsArchive ? reports.archived : reports.active
            if shown.isEmpty {
                empty(showsArchive ? "No Archived Reports" : "No Active Reports",
                      showsArchive ? "Reports move here after you open a fix that this version of Xenon has."
                          : reports.archived.allSatisfy(reports.hasFix)
                              ? "This version of Xenon has the fix for every report you follow." : nil)
            } else {
                Section {
                    rows(shown)
                } footer: {
                    #if XENON_FEATURE_REPORT_SYNC
                    Text(reports.syncsFeedback
                         ? "To restore these reports, turn on Sync Feedback with iCloud on another device with the same account and iCloud Keychain."
                         : "Sync is off on this device. Without a synced copy, losing this device means losing access to updates.")
                    #else
                    Text("Only this device can check these reports. If you lose it, you lose access to updates.")
                    #endif
                }
            }
            if !showsArchive, !reports.archived.isEmpty {
                Section {
                    SettingsLink(id: "Archived Reports") {
                        MyReportsView(reports: reports, showsArchive: true)
                    } label: {
                        LabeledContent {
                            Text(reports.archived.count.formatted()).monospacedDigit()
                        } label: {
                            Label("Archived", systemImage: "archivebox")
                        }
                    }
                    .accessibilityIdentifier("Archived Reports")
                }
            }
        }
    }

    private func empty(_ title: String, _ description: String?) -> some View {
        ContentUnavailableView {
            EmptyScene(symbol: SettingsPage.feedback.symbol)
            Text(title).font(.title2.bold()).foregroundStyle(theme.ink)
        } description: {
            if let description { Text(description) }
        }
    }

    private func rows(_ items: [FollowedReport]) -> some View {
        ForEach(items) { item in
            SettingsLink(id: item.id.uuidString) {
                MyReportsView(reports: reports, reportID: item.id)
            } label: {
                AdaptiveStack(alignment: .leading, columnSpacing: 8) { row in
                    identity(item).fixedSize(horizontal: row, vertical: row)
                    if row { Spacer(minLength: 8) }
                    badge(item).fixedSize(horizontal: row, vertical: row)
                }
                .padding(.vertical, 4)
            }
            .listRowBackground(UpdatedRowBackground(reports: reports, id: item.id))
            .accessibilityValue(item.hasUpdate ? "Updated" : "")
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                Button(forgetTitle, systemImage: "trash") { forgetting = (item, everywhere) }
                    .tint(.red)
                Button(item.isMuted ? "Unmute" : "Mute",
                       systemImage: item.isMuted ? "bell" : "bell.slash") {
                    setMuted(!item.isMuted, for: item)
                }
                .tint(theme.tint)
                .disabled(savingMute != nil)
            }
        }
    }

    private func identity(_ item: FollowedReport) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(verbatim: item.displayTitle)
                    .font(.headline).lineLimit(2)
                if item.isMuted {
                    Image(systemName: "bell.slash.fill").font(.caption)
                        .foregroundStyle(.secondary).accessibilityLabel("Muted")
                }
            }
            Text(item.date.formatted(date: .abbreviated, time: .shortened))
                .font(.subheadline).foregroundStyle(.secondary)
        }
    }

    private func badge(_ item: FollowedReport) -> some View {
        let status = reports.status(of: item)
        let short: String? = switch status?.stage {
        case .resolved: "Resolved"
        case .closedWithoutFix: "Closed"
        case .fixReady: "Fixed"
        default: status?.description
        }
        return Text(short ?? "Received")
            .statusBadge(tint: status?.stage == .available ? theme.success : theme.tint)
    }

    @ViewBuilder private func details(_ item: FollowedReport) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                Label(item.displayTitle, systemImage: SettingsPage.feedback.symbol)
                    .font(.headline).foregroundStyle(theme.tint)
                if let message = item.message {
                    Text(verbatim: message).fixedSize(horizontal: false, vertical: true)
                }
                Text("Reference \(item.reference)").font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)
            if reports.hasFix(for: item) { Text("Your version of Xenon should already have this fix.") }
            if reports.fix(for: item.id) != nil {
                Button {
                    browser.requestedReportFix = item.id
                    browser.haptics.play(.tap)
                } label: {
                    ReportStatusPanel.viewFix
                }
            }
            if reports.hasFix(for: item) {
                Button {
                    browser.stillHappeningReport = item
                    browser.haptics.play(.tap)
                } label: {
                    Label("Still Happening", systemImage: "arrow.counterclockwise")
                }
            }
            settingToggle("Mute Notifications", isOn: Binding(
                get: { item.isMuted },
                set: { setMuted($0, for: item) }
            ), "Stop alerts for this report only. Its status still updates in My Reports.")
            .disabled(savingMute != nil)
        }
        Section {
            ReportStatusPanel(content: .history(sent: item.date, reports.timeline(of: item)))
                .padding(.vertical, 6)
        }
    }

    private func setMuted(_ muted: Bool, for item: FollowedReport) {
        guard savingMute == nil else { return }
        savingMute = item.id
        Task {
            defer { savingMute = nil }
            if await reports.setMuted(muted, for: item) { browser.haptics.play(.tap) }
        }
    }
}

/// A report with news since it was last opened: an accent edge over a faint wash. It reads the report itself,
/// because a list holds a row's new background until rows leaving in the same update have gone.
private struct UpdatedRowBackground: View {
    @Environment(\.browserAnimation) private var motion
    @Environment(\.browserTheme) private var theme
    let reports: FeedbackReports
    let id: UUID

    var body: some View {
        let updated = reports.items.contains { $0.id == id && $0.hasUpdate }
        theme.panel.overlay(alignment: .leading) {
            if updated {
                LinearGradient(colors: [theme.tint.opacity(0.1), .clear], startPoint: .leading, endPoint: .trailing)
                    .overlay(alignment: .leading) {
                        // Inset clear of the section's rounded corners.
                        Capsule().fill(theme.tint).frame(width: 4).padding(.vertical, 12).padding(.leading, 6)
                    }
                    .transition(.opacity)
            }
        }
        .animation(motion, value: updated)
    }
}
