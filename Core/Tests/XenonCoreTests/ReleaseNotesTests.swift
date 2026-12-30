import Foundation
import Testing
@testable import XenonCore

@Suite("Release notes")
struct ReleaseNotesTests {
    @Test func firstLaunchAndLegacyInstallsDistinguishTheTourFromReleaseNotes() {
        func launch(legacy: Bool, seen: Bool?) -> UpdateNoticeState {
            UpdateNoticeState(lastVersion: nil, runningVersion: "1.4.0", previousRelease: "1.3.0",
                              legacyInstall: legacy, walkthroughSeen: seen, seen: [], pending: [],
                              canEnrollFeedback: false, previouslyOwed: false)
        }
        let fresh = launch(legacy: false, seen: nil)
        #expect(fresh.needsWalkthrough && !fresh.owesNotes)
        let legacy = launch(legacy: true, seen: nil)
        #expect(!legacy.needsWalkthrough && legacy.owesNotes)
        #expect(launch(legacy: true, seen: false).needsWalkthrough)
    }

    @Test func feedbackEligibilityFiltersBothPendingAndReplayedHighlights() {
        func launch(canEnroll: Bool) -> UpdateNoticeState {
            UpdateNoticeState(lastVersion: "1.7.1", runningVersion: "1.7.1", previousRelease: "1.7.0",
                              legacyInstall: false, walkthroughSeen: true, seen: ["window-profiles"],
                              pending: ["follow-feedback"], canEnrollFeedback: canEnroll, previouslyOwed: true)
        }
        let hidden = launch(canEnroll: false)
        #expect(hidden.highlights.isEmpty && hidden.owesNotes)
        #expect(!hidden.replayHighlights.contains { $0.preview == .feedback })
        #expect(hidden.history.pending.contains("follow-feedback"))
        let available = launch(canEnroll: true)
        #expect(available.highlights.map(\.id) == ["follow-feedback"])
        #expect(available.replayHighlights.contains { $0.preview == .feedback })
        #expect(!available.owesNotes)
    }

    @Test func featureHighlightsFollowTheInstalledAudienceAcrossRebuilds() {
        let page = ReleaseNotes.Highlight(id: "offline", after: "1.0.0", title: "Read offline", detail: "Save a page.",
                                          preview: .readerAppearance, featureID: "reader")
        func launch(_ record: String, _ number: String, version: String = "2.0.0", last: String? = "2.0.0",
                    seen: [String] = [], pending: [String] = []) -> UpdateNoticeState {
            UpdateNoticeState(lastVersion: last, runningVersion: version, previousRelease: "1.9.0",
                              legacyInstall: false, walkthroughSeen: true, seen: seen, pending: pending,
                              canEnrollFeedback: false, previouslyOwed: false, catalog: [page],
                              introductions: record, buildNumber: number)
        }
        let internalBuild = "internal:reader:offline:2.0.0:7"
        let distribution = "distribution:reader:offline:2.0.0:9"
        let trial = launch(internalBuild, "7", last: "1.9.0")
        #expect(trial.highlights.map(\.id) == ["offline"])
        var preview = trial.history
        preview.dismiss()
        let seen = Array(preview.seen)
        #expect(launch(internalBuild, "8", seen: seen).highlights.isEmpty)
        let shipped = launch(distribution, "9", seen: seen)
        #expect(shipped.highlights.map(\.id) == ["offline"])
        #expect(shipped.replayHighlights.map(\.id) == ["offline"])
        let pending = Array(shipped.history.pending)
        for record in ["", "distribution:other:offline:2.0.0:1", distribution] {
            let rollback = launch(record, "8", pending: pending)
            #expect(rollback.highlights.isEmpty && rollback.replayHighlights.isEmpty)
            #expect(rollback.history.pending == ["offline"])
        }
        var restored = launch(distribution, "9", pending: pending).history
        restored.dismiss()
        for number in ["9", "10"] {
            let promoted = launch(distribution, number, seen: Array(restored.seen))
            #expect(promoted.highlights.isEmpty)
            #expect(promoted.replayHighlights.map(\.id) == ["offline"])
        }
        let skipped = launch(distribution, "1", version: "2.1.0", last: "1.9.0")
        #expect(skipped.highlights.map(\.id) == ["offline"])
        #expect(skipped.replayHighlights.isEmpty)
        #expect(launch(distribution, "9", last: nil).highlights.isEmpty)
    }

    private let storage = TestStorage()

    @Test func theNotesOfAVersionAreOwedAfterAnUpdateAndNotOnAFirstLaunch() {
        #expect(ReleaseNotes.owed(running: "0.3.0", last: "0.2.0", usedBefore: true))
        #expect(!ReleaseNotes.owed(running: "0.3.0", last: "0.3.0", usedBefore: true))
        // A Xenon that never wrote its version down was either updated from one that could not, or is new.
        #expect(ReleaseNotes.owed(running: "0.3.0", last: nil, usedBefore: true))
        #expect(!ReleaseNotes.owed(running: "0.3.0", last: nil, usedBefore: false))
    }

    #if SWIFT_PACKAGE
    // The simulator uses a separate preview boundary for its placeholder version.
    @Test func upgradesOfferOnlyTheHighlightsIntroducedSinceTheLastRelease() throws {
        var history = ReleaseNotes.HighlightHistory()
        let pages = history.update(ReleaseNotes.highlights, running: "1.5.1", last: "1.5.0", usedBefore: true)
        let page = try #require(pages.first { $0.id == "clean-tracking-links" })
        #expect(page.control == .trackingLinks)
        #expect(!pages.contains { $0.id == "reader-appearance" })
        #expect(!pages.contains { $0.id == "toolbar-overflow" })
        #expect(!pages.contains { $0.id == "contextual-buttons" })
        #expect(!pages.contains { $0.id == "unrecorded-sites" })
        #expect(!pages.contains { $0.id == "full-page-screenshot" })
        #expect(!pages.contains { $0.id == "notifications" })
        history.dismiss()
        let next = history.update(ReleaseNotes.highlights, running: "1.6.1", last: "1.6.0", usedBefore: true)
        #expect(next.contains { $0.id == "reader-appearance" })
        #expect(next.contains { $0.id == "toolbar-overflow" })
        #expect(next.contains { $0.id == "contextual-buttons" })
        #expect(next.contains { $0.id == "unrecorded-sites" })
        #expect(next.contains { $0.id == "full-page-screenshot" })
        #expect(next.contains { $0.id == "notifications" })
        #expect(!next.contains { $0.id == "window-profiles" })
        history.dismiss()
        let profiles = history.update(ReleaseNotes.highlights, running: "1.7.1", last: "1.7.0", usedBefore: true)
        #expect(profiles.contains { $0.id == "window-profiles" })
        #expect(profiles.contains { $0.id == "follow-feedback" })
        #expect(!profiles.contains { $0.id == "bangs" })
        history.dismiss()
        #expect(history.update(ReleaseNotes.highlights, running: "1.10.0", last: "1.9.1", usedBefore: true).map(\.id) == ["bangs"])
        history.dismiss()
        let settings = history.update(ReleaseNotes.highlights, running: "1.10.1", last: "1.10.0", usedBefore: true)
        #expect(settings.map(\.id) == ["settings-groups", "bangs-in-one-tap"])
        #expect(settings.first?.control == nil)
    }
    #endif

    @Test(arguments: [
        ("1.10.2", [1, 10, 2]), ("1.10.0", [1, 10]), ("1.10", [1, 10]), ("202612250113", [202_612_250_113]), ("0.0", []),
        ("", nil), ("1..2", nil), ("1.x", nil), ("1.-2", nil), ("1.+2", nil), ("1.02", nil), ("1.2 ", nil),
    ] as [(String, [Int]?)])
    func aVersionIsReadAsItsNumbersWithoutTrailingZeros(_ version: String, _ numbers: [Int]?) {
        #expect(ReleaseNotes.versionNumbers(version) == numbers)
    }

    @Test func curatedUpdatesFollowTheVersionsActuallyCrossed() {
        let catalog = [
            ReleaseNotes.Highlight(id: "size", after: "1.0.0", title: "Size", detail: "Resize", preview: .hiddenToolbars, control: .hiddenToolbars),
            .init(id: "buttons", after: "1.1.1", title: "Buttons", detail: "Move", preview: .toolbarEditor),
            .init(id: "more", after: "1.1.1", title: "Style", detail: "Change", preview: .hiddenToolbars, control: .hiddenToolbars)
        ]
        // Settings uses the release before this build, even if this installation skipped it.
        func replay(_ running: String, after previous: String) -> [String] {
            ReleaseNotes.Highlight.validated(catalog, running: running, replayAfter: previous).map(\.id)
        }
        #expect(replay("1.1.0", after: "1.0.0") == ["size"])
        #expect(replay("1.2.0", after: "1.1.1") == ["buttons", "more"])
        #expect(replay("1.2.1", after: "1.2.0").isEmpty)
        #expect(replay("1.2.0", after: "").isEmpty)

        var history = ReleaseNotes.HighlightHistory()
        func launch(_ running: String, from last: String?) -> [String] {
            history.update(catalog, running: running, last: last, usedBefore: false).map(\.id)
        }
        #expect(launch("1.1.0", from: "1.0.0") == ["size"])
        history.dismiss()
        #expect(launch("1.1.1", from: "1.1.0").isEmpty)
        #expect(launch("1.2.0", from: "1.1.1") == ["buttons", "more"])
        history.dismiss()
        #expect(launch("1.0.0", from: "1.2.0").isEmpty)
        #expect(launch("1.2.0", from: "1.0.0").isEmpty)
        history = .init()
        #expect(launch("1.2.0", from: "1.0.0") == ["size", "buttons", "more"])
        #expect(launch("1.2.0", from: "1.2.0") == ["size", "buttons", "more"])
        // Roll back before dismissal. The older app can only present the first batch.
        #expect(launch("1.1.0", from: "1.2.0") == ["size"])
        history.dismiss()
        history = .init(seen: Array(history.seen), pending: Array(history.pending))
        #expect(launch("1.2.0", from: "1.1.0") == ["buttons", "more"])
        history = .init()
        #expect(launch("1.2.0", from: nil).isEmpty)
        #expect(launch("1.2.0", from: "1.0.0").isEmpty)
    }

    @Test func invalidHighlightsCannotHideAValidNeighbor() {
        let item = ReleaseNotes.Highlight(id: "buttons", after: "1.9.0", title: "Buttons", detail: "Move", preview: .toolbarEditor)
        let catalog = [
            ReleaseNotes.Highlight(id: "invalid", after: "1..2", title: "Bad", detail: "Bad", preview: .hiddenToolbars),
            item, item
        ]
        #expect(ReleaseNotes.Highlight.validated(catalog, running: "1.10.0") == [item])
        #expect(ReleaseNotes.Highlight.validated(catalog, running: "1.9.0").isEmpty)
    }

    @Test func aVersionsNotesAreAtItsOwnPageOfTheSite() {
        #expect(ReleaseNotes.page("0.3.0").absoluteString == "https://xenonbrowser.com/changelog/0.3.0")
    }

    @Test func reloadingOneVersionAlwaysReadsTheInstalledBuild() throws {
        let root = storage.directory
        let publicPage = ReleaseNotes.page("1.5.0")
        let publicBuild = root.appending(path: "1")
        let internalBuild = root.appending(path: "2")
        let original = Data("<h1>Save tabs</h1>".utf8)
        let revised = Data("<h1>Save and pin tabs</h1>".utf8)
        for (directory, notes) in [(publicBuild, original), (internalBuild, revised)] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try notes.write(to: directory.appending(path: "1.5.0.html"))
        }

        let page = try #require(ReleaseNotes.bundledURL(for: publicPage, in: publicBuild))
        let beta = publicBuild.appending(path: "testflight")
        try FileManager.default.createDirectory(at: beta, withIntermediateDirectories: true)
        let versionOnly = Data("<h1>Pin tabs</h1>".utf8)
        try versionOnly.write(to: beta.appending(path: "1.5.0.html"))
        #expect(ReleaseNotes.bundledResource(for: page, in: publicBuild, isTestFlight: true)?.data == versionOnly)
        #expect(ReleaseNotes.bundledResource(for: page, in: publicBuild)?.data == original)
        #expect(ReleaseNotes.bundledResource(for: page, in: internalBuild)?.data == revised)
        let reload = try #require(ReleaseNotes.bundledURL(for: ReleaseNotes.publicURL(for: page), in: publicBuild))
        #expect(ReleaseNotes.bundledResource(for: reload, in: publicBuild)?.data == original)
        #expect(ReleaseNotes.bundledResource(for: reload, in: publicBuild, isTestFlight: true)?.data == versionOnly)
    }

    @Test func bundledURLMapsExistingChangelogPagesAndRoundTripsToPublicURL() throws {
        let dir = storage.directory
        try FileManager.default.createDirectory(at: dir.appending(path: "fonts"), withIntermediateDirectories: true)

        let versionHTML = Data("<!DOCTYPE html><h1>Xenon 1.0.0</h1>".utf8)
        let indexHTML = Data("<!DOCTYPE html><h1>Changelog</h1>".utf8)
        let css = Data("body { color: #fff; }".utf8)
        let script = Data("document.title = 'Changelog'".utf8)
        let icon = Data([0x89, 0x50, 0x4E, 0x47])
        let stars = Data("<svg></svg>".utf8)
        let font = Data([0x77, 0x4F, 0x46, 0x32])
        try versionHTML.write(to: dir.appending(path: "1.0.0.html"))
        try indexHTML.write(to: dir.appending(path: "index.html"))
        try css.write(to: dir.appending(path: "style.css"))
        try script.write(to: dir.appending(path: "site.js"))
        try icon.write(to: dir.appending(path: "icon.png"))
        try stars.write(to: dir.appending(path: "stars.svg"))
        try font.write(to: dir.appending(path: "fonts/Unbounded.woff2"))
        try Data("placeholder".utf8).write(to: dir.appending(path: "README.md"))

        let bundledVersion = try #require(
            ReleaseNotes.bundledURL(for: URL(string: "https://xenonbrowser.com/changelog/1.0.0")!, in: dir)
        )
        #expect(bundledVersion.absoluteString == "xenon-bundled://xenonbrowser.com/changelog/1.0.0")
        #expect(ReleaseNotes.publicURL(for: bundledVersion).absoluteString == "https://xenonbrowser.com/changelog/1.0.0")

        let bundledIndex = try #require(
            ReleaseNotes.bundledURL(for: URL(string: "https://www.xenonbrowser.com/changelog/?q=one%20tab#v1.0.0")!, in: dir)
        )
        #expect(bundledIndex.absoluteString == "xenon-bundled://xenonbrowser.com/changelog?q=one%20tab#v1.0.0")
        #expect(ReleaseNotes.publicURL(for: bundledIndex).absoluteString == "https://xenonbrowser.com/changelog?q=one%20tab#v1.0.0")
        #expect(ReleaseNotes.publicURL(for: URL(string: "https://example.com/path")!).absoluteString == "https://example.com/path")

        #expect(ReleaseNotes.bundledResource(for: bundledVersion, in: dir) == .init(data: versionHTML, mimeType: "text/html; charset=utf-8"))
        #expect(ReleaseNotes.bundledResource(for: bundledIndex, in: dir) == .init(data: indexHTML, mimeType: "text/html; charset=utf-8"))
        let beta = dir.appending(path: "testflight")
        try FileManager.default.createDirectory(at: beta, withIntermediateDirectories: true)
        let preview = Data("<h1>One change</h1>".utf8)
        try preview.write(to: beta.appending(path: "index.html"))
        #expect(ReleaseNotes.bundledResource(for: bundledIndex, in: dir, isTestFlight: true)?.data == preview)
        #expect(ReleaseNotes.bundledResource(for: bundledVersion, in: dir, isTestFlight: true)?.data == versionHTML)
        #expect(ReleaseNotes.bundledResource(for: URL(string: "xenon-bundled://xenonbrowser.com/style.css")!, in: dir) == .init(data: css, mimeType: "text/css; charset=utf-8"))
        #expect(ReleaseNotes.bundledResource(for: URL(string: "xenon-bundled://xenonbrowser.com/site.js")!, in: dir) == .init(data: script, mimeType: "text/javascript; charset=utf-8"))
        #expect(ReleaseNotes.bundledResource(for: URL(string: "xenon-bundled://xenonbrowser.com/icon.png")!, in: dir) == .init(data: icon, mimeType: "image/png"))
        #expect(ReleaseNotes.bundledResource(for: URL(string: "xenon-bundled://xenonbrowser.com/stars.svg")!, in: dir) == .init(data: stars, mimeType: "image/svg+xml"))
        #expect(ReleaseNotes.bundledResource(for: URL(string: "xenon-bundled://xenonbrowser.com/fonts/Unbounded.woff2")!, in: dir) == .init(data: font, mimeType: "font/woff2"))

        // Unbundled versions, non-changelog routes, other hosts, non-HTTPS, and traversal return nil.
        for rejected in [
            "https://xenonbrowser.com/changelog/0.9.0",
            "https://xenonbrowser.com/privacy",
            "http://xenonbrowser.com/changelog/1.0.0",
            "https://example.com/changelog/1.0.0",
            "https://xenonbrowser.com/changelog/..%2Fstyle.css",
            "https://xenonbrowser.com/changelog/1.0.0/extra",
        ] {
            #expect(ReleaseNotes.bundledURL(for: URL(string: rejected)!, in: dir) == nil, "\(rejected)")
        }

        // Scheme handler rejects non-asset files (README.md, raw .html), traversal, and foreign hosts.
        for rejectedResource in [
            "xenon-bundled://xenonbrowser.com/README.md",
            "xenon-bundled://xenonbrowser.com/1.0.0.html",
            "xenon-bundled://xenonbrowser.com/../style.css",
            "xenon-bundled://example.com/style.css",
            "https://xenonbrowser.com/style.css",
        ] {
            #expect(ReleaseNotes.bundledResource(for: URL(string: rejectedResource)!, in: dir) == nil, "\(rejectedResource)")
        }
    }
}
