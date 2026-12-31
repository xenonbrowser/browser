extension SettingsPage {
    static let xenon = Group(title: "Xenon", entries: [
        Entry(.notifications, "Notifications", "bell", controls: [
            (NoticeKind.durationTitle, ["timeout", "seconds", "alerts"])
        ] +
            NoticeKind.allCases.map { ($0.title, $0 == .popUps ? ["popups", "pop ups", "blocked pop-ups", "website settings"] : []) }),
        Entry(.reportNotifications, Control.reportNotifications, "bell.badge", parent: .notifications, controls: [
            (Control.reportNotifications, ["alerts", "feedback"]),
            (Control.backgroundPush, ["feedback"])
        ] +
            ReportNotice.choices.map { ($0.title, ["report notifications", "feedback"]) }),
        Entry(.feedback, "Feedback", "bubble.left.and.bubble.right", controls: [
            (Control.sendFeedback, ["report a problem", "bug", "idea"]),
            (Control.myReports, ["status"]),
            (Control.alwaysFollowReports, [])
        ]),
        Entry(.troubleshooting, "Troubleshooting", "stethoscope", parent: .feedback,
              aliases: ["crashes", "page failures", "offline", "connection", Control.reportProblem]),
        Entry(.support, "Support Xenon", "heart", aliases: ["supporter", "tip", "subscription", "restore purchases"]),
        Entry(.about, "About", "info.circle", controls: [
            (Control.pass, ["card", "id", "share stats", "version", "build", "first download"]),
            (Control.whatsNew, ["highlights"]),
            (Control.releaseNotes, ["version", "changelog"]),
            (Control.replayWalkthrough, ["tour", "onboarding"]),
            (Control.sourceCode, ["github", "open source", "repository"]),
            (Control.license, []),
            (Control.acknowledgements, ["credits", "open source", "third-party", "licenses"])
        ]),
    ])
}
