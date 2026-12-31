import SwiftUI
import XenonCore

struct FeedbackSettings: View {
    @Environment(BrowserStore.self) private var browser
    @Environment(\.browserTheme) private var theme
    @State private var findings: [BrowsingTotals.Finding]?
    @State private var expanded: String?
    let page: SettingsPage
    let fromPrivate: Bool
    let reports: FeedbackReports?
    let onSendFeedback: ((BrowserSheet.Feedback?) -> Void)?

    var body: some View {
        if page == .troubleshooting {
            troubleshooting
        } else {
            feedback
        }
    }

    private var restriction: String? {
        if fromPrivate { return "Open Troubleshooting outside Private Browsing." }
        if browser.privacy.historyLocked { return "Unlock History to see page failures." }
        if !browser.profile.countsTotals { return "\(SettingsPage.Control.browsingTotals) is off." }
        return nil
    }

    private var troubleshooting: some View {
        Form {
            if let restriction {
                Section { Text(restriction) }
            } else if let findings {
                if findings.isEmpty {
                    Section { Text("No recent pattern of page failures.") }
                } else {
                    Section("Past 7 Days") {
                        ForEach(findings) { finding in
                            switch finding {
                            case .moreFailuresSinceUpdate:
                                Text("Pages have failed more often since you updated Xenon.")
                            case let .failures(kind, count, sites):
                                SettingsDisclosure(title: kind.categoryTitle, count: count, expanded: $expanded) {
                                    ForEach(sites, id: \.host) { site in
                                        let name = site.host ?? "Site unavailable"
                                        LabeledContent(name, value: site.count.formatted())
                                            .monospacedDigit()
                                            .accessibilityElement(children: .ignore)
                                            .accessibilityLabel(name)
                                            .accessibilityValue(site.count.formatted())
                                            .privacySensitive()
                                    }
                                }
                            }
                        }
                    }
                }
            } else {
                Section { ProgressView().accessibilityLabel("Checking for page failures") }
            }
            if let onSendFeedback {
                Section { sendFeedback(SettingsPage.Control.reportProblem) { onSendFeedback(.pageProblem) } }
            }
        }
        .task(id: restriction) {
            expanded = nil
            findings = nil
            guard restriction == nil else { return }
            let result = await browser.profile.browsingFindings()
            guard !Task.isCancelled else { return }
            findings = result
        }
    }

    private var feedback: some View {
        Form {
            Section {
                if let onSendFeedback { sendFeedback(SettingsPage.Control.sendFeedback) { onSendFeedback(nil) } }
                SettingsPage.feedback.childLinks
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
    private func sendFeedback(_ title: String, _ open: @escaping () -> Void) -> some View {
        Button(action: browser.haptics.action(.automatic, perform: open)) {
            HStack {
                Label { Text(title) } icon: {
                    XenonTheme.glyph(ToolbarButton.feedback.symbol, color: theme.primary, styled: true)
                }
                    .foregroundStyle(theme.ink)
                Spacer()
                DisclosureChevron()
            }
        }
        .accessibilityIdentifier(title)
    }
}

private extension PageErrorKind {
    var categoryTitle: String {
        switch self {
        case .crashed: "Page Crashes"
        case .offline: "Internet Connection Problems"
        case .notFound: "Sites Not Found"
        case .certificate: "Secure Connection Problems"
        case .timedOut: "Connection Timeouts"
        case .general: "Other Page Failures"
        }
    }
}
