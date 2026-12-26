import FeedbackIntakeClient
import SwiftUI
import XenonCore

/// The walkthrough uses sample stages. Settings counts current reports and
/// the detail page renders the authenticated sequence with its local dates.
struct ReportStatusPanel: View {
    enum Content {
        case preview
        case summary([FeedbackMilestone.Stage])
        case history(sent: Date, [(status: ReportStatus, date: Date?)])
    }

    let content: Content
    @Environment(\.browserTheme) private var theme

    static var viewFix: some View {
        Label("View fix", systemImage: "doc.text.magnifyingglass")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            switch content {
            case .preview:
                heading
                Divider()
                ForEach([FeedbackMilestone.Stage.accepted, .inProgress, .available], id: \.self) { stage in
                    milestone(stage)
                }
                Self.viewFix.foregroundStyle(theme.tint).font(.headline)
            case .summary(let stages):
                heading
                if !stages.isEmpty {
                    Divider()
                    let counts = Dictionary(grouping: stages, by: { $0 })
                    ForEach(FeedbackMilestone.Stage.displayOrder.filter { counts[$0] != nil }, id: \.self) { stage in
                        HStack {
                            milestone(stage)
                            Spacer()
                            Text((counts[stage]?.count ?? 0).formatted()).monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            case .history(let sent, let timeline):
                Label("Status History", systemImage: "clock.arrow.circlepath")
                    .font(.headline).foregroundStyle(theme.tint)
                Divider()
                VStack(alignment: .leading, spacing: 0) {
                    let start = timeline.first?.status.stage == .accepted ? 1 : 0
                    milestone(.accepted, date: sent, received: true, connected: start < timeline.count)
                    ForEach(start..<timeline.count, id: \.self) { index in
                        let (status, date) = timeline[index]
                        milestone(status.stage, status: status, date: date, connected: index + 1 < timeline.count)
                    }
                }
            }
        }
        .labelStyle(.titleAndIcon)
        .foregroundStyle(theme.ink)
    }

    private var heading: some View {
        Label(SettingsPage.Control.myReports, systemImage: SettingsPage.feedback.symbol)
            .font(.headline).foregroundStyle(theme.tint)
    }

    private func milestone(_ stage: FeedbackMilestone.Stage, status: ReportStatus? = nil,
                           date: Date? = nil, received: Bool = false, connected: Bool = false) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: stage.symbol)
                .frame(width: 22, height: 22)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(status?.description ?? stage.title)
                if let date {
                    let time = date.formatted(date: .abbreviated, time: .shortened)
                    Text(received ? time : "First seen · \(time)")
                        .font(.subheadline).foregroundStyle(theme.ink.opacity(0.72))
                }
                if let release = status?.release {
                    Text("\(release.channel == .testflight ? "TestFlight" : "App Store") \(release.version) (\(release.build))")
                        .font(.subheadline).foregroundStyle(theme.ink.opacity(0.72))
                }
            }
        }
        .foregroundStyle(stage == .available ? theme.tint : theme.ink)
        .padding(.bottom, connected ? 16 : 0)
        .background(alignment: .leading) {
            if connected {
                Rectangle().fill(theme.tint.opacity(0.35)).frame(width: 2)
                    .padding(.top, 22).padding(.leading, 10)
            }
        }
    }
}

private extension FeedbackMilestone.Stage {
    static let displayOrder: [Self] = [.accepted, .ticketCreated, .confirmedExisting, .inProgress, .fixReady, .available, .resolved, .closedWithoutFix]

    var symbol: String {
        switch self {
        case .accepted: "checkmark.circle.fill"
        case .ticketCreated: "ticket"
        case .confirmedExisting: "link"
        case .inProgress: "clock"
        case .fixReady: "hammer"
        case .available: "checkmark.seal.fill"
        case .resolved: "checkmark.circle"
        case .closedWithoutFix: "xmark.circle"
        }
    }

    var title: String {
        switch self {
        case .accepted: "Received"
        case .ticketCreated: "Issue created"
        case .confirmedExisting: "Matched an existing issue"
        case .inProgress: "In progress"
        case .fixReady: "Fixed, coming in a future update"
        case .available: "Fix available"
        case .resolved: "Resolved, no app update needed"
        case .closedWithoutFix: "Closed without a fix"
        }
    }
}

extension ReportStatus {
    var description: String {
        switch reason {
        case .cannotReproduce: "Closed · Couldn’t reproduce"
        case .outOfScope: "Closed · Outside scope"
        case .noAction, nil: stage.title
        }
    }
}
