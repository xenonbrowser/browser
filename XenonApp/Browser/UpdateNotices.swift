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
    #if XENON_FEATURE_CONTRIBUTOR
    /// Reserve a single presentation across windows without consuming an unseen award.
    var contributorWindow: ObjectIdentifier?
    #endif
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

    // The notice, local page and report markers must describe the same installation.
    let reports: FeedbackReports?
    let preview: Bool

    init(defaults: UserDefaults, reports: FeedbackReports? = FeedbackConfiguration.shared.reports,
         preview: Bool = FeedbackConfiguration.shared.preview) {
        self.reports = reports
        self.preview = preview
        _ = FeedbackConfiguration.changelogIndex(preview: preview)
        self.defaults = defaults
        let last = defaults.string(forKey: Keys.version)
        // Earlier versions wrote browser state but no version. Do not copy the
        // entire application domain (which can contain a large library) to detect them.
        let legacyInstall = last == nil && [Keys.originalScene, Keys.scenes, Keys.session, Keys.preferences,
                                           Keys.bookmarks, Keys.history, Keys.walkthroughSeen].contains {
            defaults.object(forKey: $0) != nil
        }
        let walkthroughSeen = defaults.object(forKey: Keys.walkthroughSeen) == nil ? nil : defaults.bool(forKey: Keys.walkthroughSeen)
        let state = UpdateNoticeState(
            lastVersion: last, runningVersion: BrowserStore.version,
            previousRelease: Bundle.main.object(forInfoDictionaryKey: "XenonPreviousRelease") as? String ?? "",
            legacyInstall: legacyInstall, walkthroughSeen: walkthroughSeen,
            seen: defaults.stringArray(forKey: Keys.seenHighlights) ?? [],
            pending: defaults.stringArray(forKey: Keys.pendingHighlights) ?? [],
            canEnrollFeedback: reports?.canEnroll == true,
            previouslyOwed: defaults.bool(forKey: Keys.owesNotes),
            introductions: Bundle.main.object(forInfoDictionaryKey: "XenonHighlights") as? String ?? "",
            buildNumber: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        )
        previouslyInstalled = state.previouslyInstalled
        if walkthroughSeen == nil { defaults.set(previouslyInstalled, forKey: Keys.walkthroughSeen) }
        highlightHistory = state.history
        replayHighlights = state.replayHighlights
        #if XENON_DEV && XENON_PREVIEW_HIGHLIGHTS
        // Preview the actual sheet on each cold launch without resetting history or user choices.
        needsWalkthrough = false
        highlights = replayHighlights
        #else
        needsWalkthrough = state.needsWalkthrough
        highlights = state.highlights
        #endif
        if !state.highlights.isEmpty || state.owesNotes { defaults.set(state.owesNotes, forKey: Keys.owesNotes) }
        defaults.set(BrowserStore.version, forKey: Keys.version)
        owesNotes = state.owesNotes
        saveHighlights()
    }
}
