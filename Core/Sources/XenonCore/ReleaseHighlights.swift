import Foundation

extension ReleaseNotes {
    /// Ordered, compiled into the app. The previous shipping tag is known even before the
    /// release containing a feature has a number. A rebuild of that tag is not an upgrade.
    public static let highlights: [Highlight] = [
        Highlight(id: "side-toolbar-editor", after: "1.5.0", title: "Make the toolbar yours",
                  detail: "Hold the handle to try a new button layout.",
                  preview: .toolbarEditor),
        Highlight(id: "hidden-toolbars", after: "1.5.0", title: "Choose what stays visible",
                  detail: "Keep the address or a small edge tab in reach.",
                  preview: .hiddenToolbars, control: .hiddenToolbars),
        Highlight(id: "clean-tracking-links", after: "1.5.0", title: "Cleaner links",
                  detail: "Xenon strips tracking codes from links you open or share.",
                  preview: .trackingLinks, control: .trackingLinks),
        Highlight(id: "reader-appearance", after: "1.6.0", title: "Read articles your way",
                  detail: "Choose a page color, font and text size for Reader.",
                  preview: .readerAppearance),
        Highlight(id: "toolbar-overflow", after: "1.6.0", title: "Keep shortcuts in More",
                  detail: "Keep favorite actions handy without crowding the toolbar.",
                  preview: .toolbarOverflow),
        Highlight(id: "contextual-buttons", after: "1.6.0", title: "A toolbar that adapts",
                  detail: "Extra buttons appear when you need them, then tuck away.",
                  preview: .contextualButtons),
        Highlight(id: "unrecorded-sites", after: "1.6.0", title: "Choose what stays out of History",
                  detail: "Turn on Don’t Record in Website Settings. You can lock your Unrecorded Sites list.",
                  preview: .unrecordedSites),
        Highlight(id: "full-page-screenshot", after: "1.6.0", title: "Capture the whole page",
                  detail: "Save or share a webpage as one image, even when you’re halfway down.",
                  preview: .fullPageScreenshot),
        Highlight(id: "notifications", after: "1.6.0", title: "Choose which notices appear",
                  detail: "Turn individual banners on or off in Settings → Notifications. Choose how long they stay on screen.",
                  preview: .notifications),
        Highlight(id: "window-profiles", after: "1.7.0", title: "A profile for each window",
                  detail: "Keep work and personal sign-ins separate. Add profiles in Settings, then switch from the side toolbar or Tab options.",
                  preview: .profiles),
        Highlight(id: "follow-feedback", after: "1.7.0", title: "Follow your feedback",
                  detail: "Choose Follow Report when you send feedback. Once you install the update, View fix in My Reports takes you to the change.",
                  preview: .feedback),
        Highlight(id: "bangs", after: "1.9.1", title: "Search a site directly",
                  detail: "Add a bang, a shortcut like \(BangShortcut.inText("w")), before or after your search. Xenon knows thousands of them.",
                  preview: .bangs),
        Highlight(id: "settings-groups", after: "1.10.0", title: "A new layout for Settings",
                  detail: "Related controls now sit together in five sections. Your preferences haven’t changed.",
                  preview: .settingsGroups),
        Highlight(id: "bangs-in-one-tap", after: "1.10.0", title: "Bangs in One Tap",
                  detail: "Tap ! to find a shortcut and see where it will take you before you go.",
                  preview: .bangs)
    ]

    private static func isPreview(_ running: String) -> Bool {
        #if DEBUG && targetEnvironment(simulator)
        running == "0.1.0"
        #else
        false
        #endif
    }

    /// Settings follows the installed release, independent of the last version this installation opened.
    public static func replayHighlights(running: String, previousRelease: String, catalog: [Highlight] = highlights) -> [Highlight] {
        var previous = previousRelease
        #if XENON_DEV
        // Side-by-side builds use next-version, the patch after the latest tag.
        if previous.isEmpty, var components = versionNumbers(running), components.count == 3 {
            components[2] -= 1
            previous = components.map(String.init).joined(separator: ".")
        }
        #endif
        // The simulator's placeholder version previews the newest batch.
        if isPreview(running) { previous = catalog.last { $0.featureID == nil }?.after ?? "" }
        return Highlight.validated(catalog, running: running, replayAfter: previous)
    }

    public struct Highlight: Hashable, Identifiable, Sendable {
        public enum Preview: Sendable {
            case toolbarEditor, hiddenToolbars, trackingLinks, readerAppearance, toolbarOverflow, contextualButtons, unrecordedSites
            case fullPageScreenshot, notifications, profiles, feedback, bangs, settingsGroups
        }
        public enum Control: Sendable { case hiddenToolbars, trackingLinks }

        public let id: String
        let after: String
        public let title: String
        public let detail: String
        public let preview: Preview
        public var control: Control? = nil
        public var featureID: String? = nil
        var introduction: Introduction? = nil

        // Only distribution uses the permanent ID, including after flag retirement.
        var historyID: String { introduction?.historyID ?? id }
        public var isAvailable: Bool { featureID == nil || introduction != nil }

        /// One entry from the signed XenonHighlights setting. Page approval and
        /// audience selection happen at archive time, never from the App Store receipt.
        struct Introduction: Hashable, Sendable {
            let historyID: String
            let version: String
            let preview: Bool

            init?(_ record: Substring, page: Highlight, running: String, build: String) {
                let fields = record.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
                guard fields.count == 5, fields[1] == page.featureID, fields[2] == page.id else { return nil }
                let audience = fields[0]
                preview = audience == "dev"
                #if !XENON_DEV
                guard !preview else { return nil }
                #endif
                guard ["internal", "distribution", "dev"].contains(audience),
                      let current = versionNumbers(running), let first = versionNumbers(fields[3]),
                      let number = versionNumbers(build), let boundary = versionNumbers(fields[4]),
                      first.lexicographicallyPrecedes(current) || (first == current && !number.lexicographicallyPrecedes(boundary))
                else { return nil }
                historyID = audience == "distribution" ? page.id : audience + ":" + page.id
                version = fields[3]
            }
        }

        public static func validated(_ entries: [Self], running: String, replayAfter: String? = nil) -> [Self] {
            guard let current = versionNumbers(running) else { return [] }
            let preview = ReleaseNotes.isPreview(running)
            var ids = Set<String>()
            return entries.filter { entry in
                guard [entry.id, entry.title, entry.detail].allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
                else { return false }
                let replay: Bool
                if entry.featureID != nil {
                    guard let introduction = entry.introduction else { return false }
                    replay = introduction.preview || introduction.version == running
                } else {
                    guard let boundary = versionNumbers(entry.after), preview || boundary.lexicographicallyPrecedes(current)
                    else { return false }
                    replay = entry.after == replayAfter
                }
                return ids.insert(entry.id).inserted && (replayAfter == nil || replay)
            }
        }
    }

    /// An interruption leaves pending IDs intact. Remember acknowledged IDs independently
    /// of the last version so rolling back and then upgrading cannot introduce them twice.
    public struct HighlightHistory {
        public private(set) var seen: Set<String>
        public private(set) var pending: Set<String>
        private var offered: Set<String> = []

        public init(seen: [String] = [], pending: [String] = []) {
            self.seen = Set(seen)
            self.pending = Set(pending).subtracting(seen)
        }

        public mutating func update(_ catalog: [Highlight], running: String, last: String?, usedBefore: Bool) -> [Highlight] {
            let available = Highlight.validated(catalog, running: running)
            let previous = last.flatMap(versionNumbers)
            let changed = ReleaseNotes.owed(running: running, last: last, usedBefore: usedBefore)
            for item in available where !seen.contains(item.historyID) && !pending.contains(item.historyID) {
                // The first eligible build this installation opens can be a rebuild,
                // or follow several skipped releases. A fresh install owes no popup.
                let owed: Bool
                if item.introduction != nil {
                    owed = last != nil || usedBefore
                } else if changed, let boundary = versionNumbers(item.after) {
                    owed = previous.map { !boundary.lexicographicallyPrecedes($0) } ?? (last == nil && usedBefore)
                } else {
                    owed = false
                }
                if owed { pending.insert(item.historyID) } else { seen.insert(item.historyID) }
            }
            let pages = available.filter { pending.contains($0.historyID) }
            offered = Set(pages.map(\.historyID))
            return pages
        }

        public mutating func dismiss() {
            // An older build can only acknowledge the pages it could actually offer.
            seen.formUnion(offered)
            pending.subtract(offered)
            offered.removeAll()
        }
    }
}

/// The installation's launch decision, independent of the active profile and window.
public struct UpdateNoticeState {
    public let previouslyInstalled: Bool
    public let needsWalkthrough: Bool
    public let highlights: [ReleaseNotes.Highlight]
    public let replayHighlights: [ReleaseNotes.Highlight]
    public let history: ReleaseNotes.HighlightHistory
    public let owesNotes: Bool

    public init(lastVersion: String?, runningVersion: String, previousRelease: String, legacyInstall: Bool,
                walkthroughSeen: Bool?, seen: [String], pending: [String], canEnrollFeedback: Bool,
                previouslyOwed: Bool, catalog: [ReleaseNotes.Highlight] = ReleaseNotes.highlights,
                introductions: String = "", buildNumber: String = "") {
        previouslyInstalled = lastVersion != nil || legacyInstall
        needsWalkthrough = !(walkthroughSeen ?? previouslyInstalled)
        let records = introductions.split(separator: " ")
        let catalog = catalog.compactMap { page -> ReleaseNotes.Highlight? in
            guard page.preview != .feedback || canEnrollFeedback else { return nil }
            guard page.featureID != nil else { return page }
            let matches = records.compactMap {
                ReleaseNotes.Highlight.Introduction($0, page: page, running: runningVersion, build: buildNumber)
            }
            guard matches.count == 1 else { return nil }
            var eligible = page
            eligible.introduction = matches[0]
            return eligible
        }
        var history = ReleaseNotes.HighlightHistory(seen: seen, pending: pending)
        highlights = history.update(catalog, running: runningVersion, last: lastVersion, usedBefore: legacyInstall)
        self.history = history
        replayHighlights = ReleaseNotes.replayHighlights(running: runningVersion, previousRelease: previousRelease, catalog: catalog)
        owesNotes = highlights.isEmpty && (previouslyOwed || ReleaseNotes.owed(
            running: runningVersion, last: lastVersion, usedBefore: legacyInstall
        ))
    }
}
