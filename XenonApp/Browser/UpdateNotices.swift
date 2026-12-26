import Foundation
import XenonCore

/// A version change belongs to the installation. Selecting a different
/// data store must neither offer the same update nor acknowledge it.
@MainActor @Observable
final class UpdateNotices {
    private typealias Keys = BrowserStore.Keys

    let previouslyInstalled: Bool
    let needsWalkthrough: Bool
    private let defaults: UserDefaults
    let replayHighlights: [ReleaseNotes.Highlight]
    private(set) var highlights: [ReleaseNotes.Highlight]
    var highlightWindow: ObjectIdentifier?
    @ObservationIgnored private var highlightHistory: ReleaseNotes.HighlightHistory

    private func saveHighlights() {
        defaults.set(Array(highlightHistory.seen), forKey: Keys.seenHighlights)
        defaults.set(Array(highlightHistory.pending), forKey: Keys.pendingHighlights)
    }

    func acknowledgeHighlights() {
        highlightHistory.dismiss()
        saveHighlights()
        highlights = []
        highlightWindow = nil
    }

    var owesNotes: Bool { didSet { defaults.set(owesNotes, forKey: Keys.owesNotes) } }

    init(defaults: UserDefaults) {
        self.defaults = defaults
        let last = defaults.string(forKey: Keys.version)
        let legacyInstall = last == nil && defaults.persistentDomain(forName: Bundle.main.bundleIdentifier ?? "")?.isEmpty == false
        previouslyInstalled = last != nil || legacyInstall
        // An upgrade has already used Xenon, even if it predates version tracking.
        if defaults.object(forKey: Keys.walkthroughSeen) == nil {
            defaults.set(previouslyInstalled, forKey: Keys.walkthroughSeen)
        }
        let running = BrowserStore.version
        var history = ReleaseNotes.HighlightHistory(
            seen: defaults.stringArray(forKey: Keys.seenHighlights) ?? [],
            pending: defaults.stringArray(forKey: Keys.pendingHighlights) ?? []
        )
        let catalog = ReleaseNotes.highlights.filter {
            $0.preview != .feedback || FeedbackConfiguration.shared.reports?.canEnroll == true
        }
        let pending = history.update(catalog, running: running, last: last, usedBefore: legacyInstall)
        highlightHistory = history
        replayHighlights = ReleaseNotes.replayHighlights(running: running, catalog: catalog)
        #if XENON_DEV && XENON_PREVIEW_HIGHLIGHTS
        // Preview the actual sheet on each cold launch without resetting history or user choices.
        needsWalkthrough = false
        highlights = replayHighlights
        #else
        needsWalkthrough = !defaults.bool(forKey: Keys.walkthroughSeen)
        highlights = pending
        #endif
        if !pending.isEmpty {
            defaults.set(false, forKey: Keys.owesNotes)
        } else if ReleaseNotes.owed(running: running, last: last, usedBefore: legacyInstall) {
            defaults.set(true, forKey: Keys.owesNotes)
        }
        defaults.set(BrowserStore.version, forKey: Keys.version)
        owesNotes = pending.isEmpty && defaults.bool(forKey: Keys.owesNotes)
        saveHighlights()
    }
}
