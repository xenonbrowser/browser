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
    public static func replayHighlights(running: String, catalog: [Highlight] = highlights) -> [Highlight] {
        var previous = Bundle.main.object(forInfoDictionaryKey: "XenonPreviousRelease") as? String ?? ""
        #if XENON_DEV
        // Side-by-side builds use next-version, the patch after the latest tag.
        if previous.isEmpty, var components = Highlight.version(running), components[2] > 0 {
            components[2] -= 1
            previous = components.map(String.init).joined(separator: ".")
        }
        #endif
        // The simulator's placeholder version previews the newest batch.
        if isPreview(running) { previous = catalog.last?.after ?? "" }
        return Highlight.validated(catalog, running: running, replayAfter: previous)
    }

    public struct Highlight: Hashable, Identifiable, Sendable {
        public enum Preview: Sendable {
            case toolbarEditor, hiddenToolbars, trackingLinks, readerAppearance, toolbarOverflow, contextualButtons, unrecordedSites
            case fullPageScreenshot, notifications, profiles, feedback, bangs
        }
        public enum Control: Sendable { case hiddenToolbars, trackingLinks }

        public let id: String
        let after: String
        public let title: String
        public let detail: String
        public let preview: Preview
        public var control: Control? = nil

        fileprivate static func version(_ text: String) -> [Int]? {
            let parts = text.split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count == 3 else { return nil }
            let values = parts.compactMap { Int($0) }
            guard values.count == 3, values.allSatisfy({ $0 >= 0 }),
                  values.map(String.init).joined(separator: ".") == text else { return nil }
            return values
        }

        public static func validated(_ entries: [Self], running: String, replayAfter: String? = nil) -> [Self] {
            guard let current = version(running) else { return [] }
            let preview = ReleaseNotes.isPreview(running)
            var ids = Set<String>()
            return entries.filter { entry in
                guard let boundary = version(entry.after), preview || boundary.lexicographicallyPrecedes(current),
                      [entry.id, entry.title, entry.detail].allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
                else { return false }
                guard ids.insert(entry.id).inserted else { return false }
                return replayAfter == nil || entry.after == replayAfter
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
            let previous = last.flatMap(Highlight.version)
            let changed = ReleaseNotes.owed(running: running, last: last, usedBefore: usedBefore)
            for item in available where !seen.contains(item.id) && !pending.contains(item.id) {
                if changed, let boundary = Highlight.version(item.after),
                   previous.map({ !boundary.lexicographicallyPrecedes($0) }) ?? (last == nil && usedBefore) {
                    pending.insert(item.id)
                } else {
                    seen.insert(item.id)
                }
            }
            let pages = available.filter { pending.contains($0.id) }
            offered = Set(pages.map(\.id))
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
