import UserNotifications
import SwiftUI
import XenonCore

struct ReportNotificationSettings: View {
    var body: some View {
        Form { Section { SystemAlertToggle(reports: true, showChoices: true) } }
    }
}

/// iOS grants one permission to Xenon. Each use still needs its own choice.
struct SystemAlertToggle: View {
    @Environment(\.browserTheme) private var theme
    let reports: Bool
    @AppStorage(ReportNotice.issue.key, store: .standard) private var issue = ReportNotice.issue.defaultEnabled
    @AppStorage(ReportNotice.started.key, store: .standard) private var started = ReportNotice.started.defaultEnabled
    @AppStorage(ReportNotice.closed.key, store: .standard) private var closed = ReportNotice.closed.defaultEnabled
    @AppStorage(ReportNotice.available.key, store: .standard) private var available = ReportNotice.available.defaultEnabled
    @AppStorage(ReportNotice.pushKey, store: .standard) private var push = true
    @State private var restricted = false
    // Banners or sounds switched off for Xenon in iOS Settings.
    @State private var quiet = false
    var showChoices = false
    @AppStorage(NoticeKind.systemDownload.key) private var downloads: Bool?
    // Report subscriptions belong to the device. The rest of the scene uses
    // profile defaults, which can change underneath a presented Settings page.
    @AppStorage(NoticeKind.reportAlertsKey, store: .standard) private var reportAlerts: Bool?
    @AppStorage(NoticeKind.reportAlertsFirstKey, store: .standard) private var reportsFirst = false
    @AppStorage(NoticeKind.reportAlertsKey) private var legacyChoice: Bool?
    @AppStorage(NoticeKind.reportAlertsFirstKey) private var legacyFirst = false
    @Environment(\.scenePhase) private var scene
    @Environment(\.openURL) private var openURL
    @State private var status: UNAuthorizationStatus?
    @State private var requesting = false

    private var enabled: Bool {
        get { reports ? (reportAlerts ?? legacyChoice ?? false) : (downloads ?? !reportsFirst) }
        nonmutating set {
            if reports { reportAlerts = newValue } else { downloads = newValue }
        }
    }

    var body: some View {
        let title = reports ? SettingsPage.Control.reportNotifications : NoticeKind.systemDownload.title
        settingToggle(title, isOn: Binding {
            !restricted && enabled && (status == .authorized || (reports && (status == nil || status == .provisional)))
        } set: { on in
            // Remember the explicit request before the system dialog or app
            // switch. A later return from Settings must not require another tap.
            enabled = on
            if reports { Task { await FeedbackConfiguration.shared.syncPush() } }
            guard on, status != .authorized || restricted else { return }
            if status == .notDetermined {
                requesting = true
                if reports { reportsFirst = true }
                Task {
                    let center = UNUserNotificationCenter.current()
                    _ = try? await center.requestAuthorization(options: [.alert, .sound])
                    await readPermission()
                    requesting = false
                    if reports { await FeedbackConfiguration.shared.syncPush() }
                }
            } else if let url = URL(string: UIApplication.openNotificationSettingsURLString) {
                openURL(url)
            }
        }, reports
            ? "See when an issue is created, work starts, a fix is in an update or a report is closed. Your message and website stay private. Choose updates in Settings → Notifications → Report Notifications."
            : "Lets iOS notify you about downloads outside Xenon. This needs notification permission and is separate from in-app banners.")
        // iOS owns the choice once it's off there. The row below opens it.
        .disabled(status == nil || requesting || (reports && (status == .denied || restricted)))
        .task(id: scene) {
            guard scene == .active else { return }
            if reports, reportAlerts == nil, let legacyChoice { reportAlerts = legacyChoice }
            if legacyFirst && !reportsFirst { reportsFirst = true }
            await readPermission()
        }
        if reports && (status == .denied || restricted || (quiet && enabled)) {
            Button {
                if let url = URL(string: UIApplication.openNotificationSettingsURLString) { openURL(url) }
            } label: {
                HStack {
                    Label(restricted ? "Notifications are restricted on this device."
                          : status == .denied ? "Notifications are off in iOS." : "Banners or sounds are off for Xenon in iOS.",
                          systemImage: "bell.slash")
                        .font(.subheadline)
                    Spacer(minLength: 8)
                    Image(systemName: "arrow.up.forward").font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
                }
            }
            .foregroundStyle(theme.ink)
            .accessibilityHint("Opens Notification Settings")
        }
        if reports && showChoices {
            Toggle(ReportNotice.issue.title, isOn: $issue)
            Toggle(ReportNotice.started.title, isOn: $started)
            Toggle(ReportNotice.available.title, isOn: $available)
            Toggle(ReportNotice.closed.title, isOn: $closed)
            Toggle(SettingsPage.Control.backgroundPush, isOn: Binding { push && enabled } set: { push = $0 })
                .disabled(FeedbackConfiguration.shared.relay == nil || !enabled || restricted || status != .authorized)
                .settingHelp(SettingsPage.Control.backgroundPush, "Lets updates reach you while Xenon is in the background. A separate service stores this device’s Apple push token to prompt checks, without report details. Turning this off requests removal. Registrations expire after 30 days without renewal. iOS may skip checks. My Reports works without push.")
                .onChange(of: push) { Task { await FeedbackConfiguration.shared.syncPush() } }
            if FeedbackConfiguration.shared.relay == nil {
                Text("Background push is unavailable in this build.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private func readPermission() async {
        let settings = reports ? await FeedbackConfiguration.notificationSettings()
            : await UNUserNotificationCenter.current().notificationSettings()
        status = settings.authorizationStatus
        restricted = reports && status == .authorized && !FeedbackConfiguration.allowsAlerts(settings)
        // Only switches iOS shows. An install that never asked for sound has none to turn on.
        quiet = reports && (status == .provisional ||
            (status == .authorized && (settings.alertSetting == .disabled || settings.soundSetting == .disabled)))
    }
}
