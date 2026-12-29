import SwiftUI
import XenonCore

struct FeedbackSettings: View {
    @Environment(BrowserStore.self) private var browser
    @Environment(\.browserTheme) private var theme
    let reports: FeedbackReports?
    let onSendFeedback: (() -> Void)?

    var body: some View {
        Form {
            if let onSendFeedback {
                Section { sendFeedback(onSendFeedback) }
            }
            if let reports, reports.visible {
                Section {
                    NavigationLink {
                        MyReportsView(reports: reports)
                    } label: {
                        ReportStatusPanel(content: .summary(reports.active.map { reports.status(of: $0)?.stage ?? .accepted }))
                            .padding(.vertical, 5)
                    }
                    .accessibilityIdentifier(SettingsPage.Control.myReports)
                }
                Section {
                    settingToggle(SettingsPage.Control.alwaysFollowReports, isOn: Binding(get: { reports.always }, set: { enabled in
                        Task { await reports.setAlways(enabled) }
                    }), "Keep future messages and status on this device. Turning this off keeps reports you already follow.")
                    .disabled(!reports.loaded || !reports.canEnroll)
                    if reports.preferenceSaveFailed {
                        Text("Couldn’t save Always Follow Reports. Try again.").foregroundStyle(.red)
                    } else if !reports.loaded && reports.unavailable {
                        Text("Unlock this device to access reports.")
                    } else if !reports.canEnroll {
                        Text("Following new reports is unavailable. You can still view or forget saved reports.")
                    }
                    SettingsPage.notifications.childLinks
                }
            }
        }
        .task { await reports?.load() }
    }

    /// Dismisses Settings and opens the full-screen feedback composer, from a row styled like the page rows.
    private func sendFeedback(_ open: @escaping () -> Void) -> some View {
        Button(action: browser.haptics.action(.automatic, perform: open)) {
            HStack {
                Label { Text(SettingsPage.Control.sendFeedback) } icon: {
                    XenonTheme.glyph(ToolbarButton.feedback.symbol, color: theme.primary, styled: true)
                }
                    .foregroundStyle(theme.ink)
                Spacer()
                DisclosureChevron()
            }
        }
        .accessibilityIdentifier(SettingsPage.Control.sendFeedback)
    }
}
