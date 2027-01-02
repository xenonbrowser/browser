import Foundation

extension SettingsPage {
    private static let holidayControls: [(title: String, terms: [String])] = [
        (Control.automaticHolidayThemes, ["seasonal", "holidays"]),
        (Control.christmas, ["december"]),
        (Control.snowfall, ["snow", "let snow settle", "move snow with device", "flakes", "accumulation",
                            "occasional sleigh rides", "santa", "reindeer"])
    ]

    /// A control found by a search, and the page it is on.
    public struct Match: Hashable, Identifiable, Sendable {
        public let page: SettingsPage
        public let control: String
        public var id: String { page.rawValue + "/" + control }

        public init(page: SettingsPage, control: String) {
            self.page = page
            self.control = control
        }
    }

    /// Direct actions and links to settings pages use the same word matching.
    public static func matcher(for query: String) -> (String) -> Bool {
        let words = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        return { text in words.allSatisfy(text.lowercased().contains) }
    }

    /// The controls `query` names, by their own name first, then by their page's name or a word they are
    /// known by. An empty query finds nothing.
    public static func search(_ query: String, hasHighlights: Bool = true, christmasWeek: Bool = false, following: Bool = false,
                              defaultBrowser: Bool = false, wideLayout: Bool = true, folds: Bool = false,
                              canHideStatusBar: Bool = true, canHide: Bool = true, edgeTab: Bool = true,
                              profileLinkControl: String? = nil) -> [Match] {
        guard query.contains(where: { !$0.isWhitespace }) else { return [] }
        let finds = matcher(for: query)
        var named: [Match] = [], related: [Match] = []
        // Every build can send feedback. Following reports, and its alerts, need report following.
        for entry in ordered {
            let page = entry.page
            if page == .reportNotifications && !following || page == .defaultBrowser && !defaultBrowser { continue }
            var controls = page.controls
            if !following && page == .feedback { controls = controls.filter { $0.title == Control.sendFeedback } }
            if christmasWeek && page == .browserTheme { controls += holidayControls }
            for control in controls {
                #if XENON_FEATURE_STATS_SYNC
                if (control.title == Control.linkThisProfile || control.title == Control.profileLinkCode),
                   control.title != profileLinkControl { continue }
                #endif
                if !hasHighlights && page == .about && control.title == Control.whatsNew { continue }
                if control.title == Control.hideStatusBar && !canHideStatusBar { continue }
                if control.title == Control.addressBeside && !wideLayout { continue }
                if control.title == Control.hiddenToolbars && !canHide { continue }
                if [Control.edgeTabWidth, Control.edgeTabHeight].contains(control.title) && !(canHide && edgeTab) { continue }
                let title = control.title == Control.desktopWhenWide ? Control.desktopWhenWide(folds: folds) : control.title
                let match = Match(page: page, control: title)
                if finds(title) {
                    named.append(match)
                } else if finds(([page.location, title] + entry.aliases + control.terms).joined(separator: " ")) {
                    related.append(match)
                }
            }
        }
        return named + related
    }
}
