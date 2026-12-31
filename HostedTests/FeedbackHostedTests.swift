import PencilKit
import UIKit
import WebKit
import XCTest
@testable import Xenon
@testable import XenonCore
import FeedbackIntakeClient

final class FeedbackHostedTests: HostedView {
    private let portrait = HostedVariant.fastPadPortrait

    private func browser(following: Bool = true, interrupted: Bool = false) async throws -> HostedBrowser {
        let host = try await HostedBrowser(in: self, feedbackPreview: FeedbackPreview(), following: following) { fixture in
            fixture.defaults.set(true, forKey: BrowserStore.Keys.feedbackTipSeen)
            fixture.defaults.set(false, forKey: ToolbarOptions.bottomKey)
            fixture.defaults.set("handle,settings,tabs", forKey: ToolbarButton.key)
            if interrupted { fixture.defaults.set(UUID().uuidString, forKey: BrowserStore.Keys.activeSession) }
        }
        host.profiles.markTestFlight()
        return host
    }

    func testMarkupKeepsTheSizeAndStrokesOfAPageTallerThanATexture() throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let size = CGSize(width: 64, height: 20_000)
        let picture = UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
        // The canvas shows the picture at half its size. One line crosses the join between two bands.
        let drawing = PKDrawing(strokes: [(20, 40), (2_030, 2_066), (9_900, 9_940)].map { (top: CGFloat, bottom: CGFloat) in
            let points = stride(from: top, through: bottom, by: 1).map { y in
                PKStrokePoint(location: CGPoint(x: 16, y: y), timeOffset: 0, size: CGSize(width: 8, height: 8),
                              opacity: 1, force: 1, azimuth: 0, altitude: .pi / 2)
            }
            return PKStroke(ink: PKInk(.monoline, color: .black), path: PKStrokePath(controlPoints: points, creationDate: .now))
        })
        let marked = try XCTUnwrap(UIImage(data: drawing.marked(on: picture, page: CGSize(width: 32, height: 10_000)))?.cgImage)
        XCTAssertEqual([marked.width, marked.height], [64, 20_000])
        for (y, isMarked) in [(60, true), (1_000, false), (4_090, true), (4_096, true), (4_102, true), (19_840, true)] {
            let spot = try XCTUnwrap(marked.cropping(to: CGRect(x: 32, y: y, width: 1, height: 1)))
            let pixel = try pixels { $0.draw(spot, in: CGRect(x: 0, y: 0, width: 1, height: 1)) }[0]
            XCTAssertEqual(pixel.red < 100, isMarked, "\(y)")
        }
    }

    func testOmittedSiteStaysOutOfPageFailureReportsAndEmail() async throws {
        let host = try await browser()
        let tab = try XCTUnwrap(host.browser.tabManager.selectedTab)
        let view = tab.displayWebView()
        let site = "hidden.example.org"
        let url = try XCTUnwrap(URL(string: "https://\(site)/account"))
        let store = host.feedback
        store.open(mode: .pageProblem, pageContext: XenonPageContext(url: url, isPrivate: false))
        store.edit {
            $0.siteSharing = .omit
            $0.toggle(.wontLoad)
        }
        let failures: [(Int, PageErrorKind)] = [
            (NSURLErrorServerCertificateUntrusted, .certificate),
            (NSURLErrorDNSLookupFailed, .notFound),
            (NSURLErrorTimedOut, .timedOut),
            (NSURLErrorNotConnectedToInternet, .offline),
        ]
        for (code, kind) in failures {
            let error = NSError(domain: NSURLErrorDomain, code: code, userInfo: [
                NSURLErrorFailingURLErrorKey: url,
                NSLocalizedDescriptionKey: "You might be connecting to a server that is pretending to be “\(site)”.",
            ])
            tab.webView(view, didFailProvisionalNavigation: nil, withError: error)
            let snapshot = XenonDiagnosticsSnapshot(
                of: tab, in: host.browser, window: BrowserWindow(size: portrait.size, folds: false),
                folded: false, layouts: LayoutPreferences()
            )
            let preview = try XCTUnwrap(store.diagnosticsPreview(snapshot: snapshot))
            let report = store.buildPayload(snapshot: snapshot)
            let email = await store.supportEmail(snapshot: snapshot)
            XCTAssertFalse(String(decoding: try JSONEncoder().encode(report), as: UTF8.self).contains(site), kind.rawValue)
            XCTAssertFalse(email.subject.contains(site) || email.body.contains(site))
            XCTAssertEqual(email.diagnostics, Data(preview.utf8))
            XCTAssertEqual(report.diagnostics, preview)
            XCTAssertTrue(preview.contains("Last page error: \(kind.rawValue) (\(NSURLErrorDomain) \(code))"))
        }
    }

    private func reports(_ messages: [String] = ["Sample fix"]) async throws -> HostedBrowser {
        let host = try await browser()
        let inbox = try XCTUnwrap(host.feedback.reports)
        await inbox.load()
        for message in messages {
            host.feedback.edit { $0.notes = message }
            host.feedback.followChoice = .once
            await host.feedback.send()
        }
        XCTAssertEqual(inbox.items.count, messages.count)
        // Leave the feed unread until the list is on screen. A refresh before
        // mounting can acknowledge the notice behind the incoming sheet.
        await inbox.load()
        _ = try XCTUnwrap(inbox.installed, "The simulator must bundle its preview release")
        return host
    }

    private func reportRow(_ status: String, in window: UIWindow, updated: Bool? = nil) -> NSObject? {
        elements(in: window, firstOnly: true) {
            $0.accessibilityTraits.contains(.button) && $0.accessibilityLabel?.contains(status) == true &&
                !$0.accessibilityFrame.isEmpty && (updated == nil || ($0.accessibilityValue == "Updated") == updated)
        }.first
    }

    private func row(_ status: String, in window: UIWindow, updated: Bool? = nil) async throws -> NSObject {
        var match: NSObject?
        try await awaitCondition("Report showing \(status)") {
            match = self.reportRow(status, in: window, updated: updated)
            return match != nil
        }
        return try XCTUnwrap(match)
    }

    private func reportList(_ host: HostedBrowser, variant: HostedVariant? = nil) throws -> UIWindow {
        host.browser.pendingEntry = .init(url: BrowserEntry.link("report"))
        return try host.mount(.browser, variant: variant ?? portrait)
    }

    private func viewFix(_ host: HostedBrowser, in window: UIWindow, count: Int, first: String) async throws {
        let tab = try XCTUnwrap(host.browser.tabManager.selectedTab)
        let link = try await awaitElement("View fix", in: window)
        guard await completedNavigation(of: tab, action: { XCTAssertTrue(HostedAccessibility.activate(link)) }) else { return }
        let view = try XCTUnwrap(tab.loadedWebView)
        XCTAssertEqual(view.url?.scheme, ReleaseNotes.bundledScheme)
        XCTAssertEqual(tab.url, ReleaseNotes.page(BrowserStore.version))
        // The isolated content world badges the page after navigation finishes.
        let result = try await underHostCeiling("Waiting for reported entries in the installed changelog") {
            let checks = try await view.callAsyncJavaScript("""
                const badges = () => [...document.querySelectorAll('.cl-reported')];
                if (!badges().length) await new Promise(resolve => {
                    const observer = new MutationObserver(() => {
                        if (badges().length) { observer.disconnect(); resolve(); }
                    });
                    observer.observe(document.body, {childList: true, subtree: true});
                });
                const row = badges()[0].parentElement;
                const rect = row.getBoundingClientRect();
                const hit = document.elementFromPoint(rect.left + rect.width / 2, rect.top + rect.height / 2);
                return [badges().filter(b => b.innerText === 'You reported this').length === count,
                        row.innerText.includes(first) && row.contains(hit),
                        [...document.links].some(link => link.innerText.includes('All releases'))];
                """, arguments: ["count": count, "first": first], contentWorld: .page)
            return try XCTUnwrap(checks as? [Bool])
        }
        XCTAssertEqual(result, [true, true, true], "Expected \(count) badges, a hittable first result (\(first)) and All releases")
    }

    #if XENON_FEATURE_CONTRIBUTOR
    func testDelayedContributorRestoreUpdatesOpenPicker() async throws {
        let host = try await browser()
        let signer = AwardPublisher(), device = AwardDevice()
        let inbox = try XCTUnwrap(host.feedback.reports)
        inbox.contributorVault = device.publisher(signer).vault
        await inbox.load()
        let window = try host.mount(.settings(.browserTheme), variant: .init(size: HostedSize.phone))
        try await awaitElement("Aurora", in: window)
        XCTAssertNil(accessible("Kintsugi", in: window))
        try device.cloud.insertIfAbsent(Data(signer.proof(Data("restored".utf8)).utf8), for: "testflight")
        await inbox.load()
        XCTAssertTrue(inbox.isContributor)
        XCTAssertTrue(host.support.availableThemes.contains { $0.rawValue == "Kintsugi" },
                      "Verified Keychain restore must offer Kintsugi without a purchase")
        let choice = try await requireElementScrolling("Kintsugi", in: window, atRest: true)
        XCTAssertTrue(HostedAccessibility.activate(choice))
        try await awaitCondition("Kintsugi saved") { ThemeCollection.saved(in: host.defaults).rawValue == "Kintsugi" }
    }

    private func earnedContributor(previouslySeen: Bool) async throws -> HostedBrowser {
        let host = try await reports()
        let inbox = try XCTUnwrap(host.feedback.reports)
        if previouslySeen {
            await inbox.refresh()
            _ = try XCTUnwrap(inbox.nextFix)
            await inbox.acknowledgeFixes()?.value
            XCTAssertNil(inbox.nextFix)
        }
        let signer = AwardPublisher(), device = AwardDevice()
        let vault = try XCTUnwrap(device.publisher(signer).vault)
        let grant = try XCTUnwrap(FeedbackContributorGrant(restoring: signer.proof(Data("first".utf8)), pins: signer.pins))
        try await Task.detached { try vault.accept(grant, on: .testflight, account: device.account) }.value
        inbox.contributorVault = vault
        await inbox.refresh()
        XCTAssertTrue(inbox.isContributor)
        return host
    }

    private func contributorUnlock(previouslySeen: Bool) async throws -> (HostedBrowser, UIWindow) {
        let host = try await earnedContributor(previouslySeen: previouslySeen)
        if previouslySeen {
            XCTAssertTrue(host.support.unlockAppearance(for: try XCTUnwrap(URL(string: "https://t3.codes"))))
            ThemeCollection.t3.apply(in: host.defaults)
            host.defaults.set(ThemeCollection.standard.rawValue, forKey: ThemeCollection.groundKey)
        } else {
            let catalog = await AppIconCatalog.loadBundled()
            let nebula = try XCTUnwrap(catalog.icons.first { $0.id == "NebulaIcon" })
            try await host.support.choose(nebula, from: catalog)
        }
        let window = try host.mount(.browser, variant: previouslySeen ? .init() : .init(size: HostedSize.padPortrait, style: .dark))
        try await settledElement("Choose Kintsugi", in: window)
        _ = try XCTUnwrap(accessible("Close Kintsugi", in: window), "Keep the unlock screen open until dismissed")
        XCTAssertEqual(accessible("View fix", in: window) == nil, previouslySeen)
        return (host, window)
    }

    func testEarlierContributorCanUndoThemeAfterReadingTheFix() async throws {
        let (host, window) = try await contributorUnlock(previouslySeen: true)
        XCTAssertEqual(ThemeCollection.saved(in: host.defaults), .t3)
        _ = try XCTUnwrap(accessible("Use Theme", in: window), "Offer to apply the theme in place")
        try await press("Use Theme", in: window)
        XCTAssertEqual(ThemeCollection.saved(in: host.defaults), .kintsugi)
        XCTAssertNil(host.defaults.string(forKey: ThemeCollection.groundKey))
        try await press("Undo Theme", in: window)
        XCTAssertEqual(ThemeCollection.saved(in: host.defaults), .t3)
        XCTAssertEqual(host.defaults.string(forKey: ThemeCollection.groundKey), ThemeCollection.standard.rawValue)
        XCTAssertNil(host.support.installedIconName)
        try await press("Use Theme", in: window)
        try await press("Close Kintsugi", in: window)
        try await awaitNoElement("Close Kintsugi", in: window)
        XCTAssertEqual(ThemeCollection.saved(in: host.defaults), .kintsugi)
    }

    func testEarnedContributorTogglesIconIndependently() async throws {
        let (host, window) = try await contributorUnlock(previouslySeen: false)
        XCTAssertEqual(host.support.installedIconName, "NebulaIcon")
        _ = try XCTUnwrap(accessible("Use Icon", in: window), "Offer to apply the icon in place")
        try await press("Use Icon", in: window)
        try await awaitElement("Undo Icon", in: window)
        XCTAssertEqual(host.support.installedIconName, "KintsugiIcon")
        XCTAssertEqual(ThemeCollection.saved(in: host.defaults), .standard)
        try await press("Use Theme", in: window)
        try await press("Undo Icon", in: window)
        try await awaitElement("Use Icon", in: window)
        XCTAssertEqual(host.support.installedIconName, "NebulaIcon")
        XCTAssertEqual(ThemeCollection.saved(in: host.defaults), .kintsugi)
        try await awaitElement("Undo Theme", in: window)
    }

    func testContributorWaitsForARegularTabAndOpensTheFixOnce() async throws {
        let host = try await earnedContributor(previouslySeen: false)
        let tabs = host.browser.tabManager
        let regular = try XCTUnwrap(tabs.selectedTab)
        tabs.newTab(isPrivate: true).wantsAddressFocus = false
        let window = try host.mount(.browser, variant: .init(size: HostedSize.duoInner))
        try await settledElement("Private Browsing", in: window)
        XCTAssertNil(accessible("Choose Kintsugi", in: window))
        tabs.select(regular)
        try await settledElement("Close Kintsugi", in: window)
        try await viewFix(host, in: window, count: 1, first: "Tabs reopen in the right order.")
        try await awaitNoElement("Close Kintsugi", in: window)
        await host.feedback.reports?.refresh()
        XCTAssertEqual(host.feedback.reports?.contributorReveal, false)
    }
    #endif

    func testInstalledFixNoticeOpensTheChangeWithoutAlerts() async throws {
        let host = try await reports(["Sample fix 2", "Sample fix"])
        let window = try reportList(host, variant: .init(size: HostedSize.padPortrait, style: .dark, textSize: .extraLarge))
        _ = try await row("Fix available", in: window)
        XCTAssertEqual(host.feedback.reports?.reportedNotes.count, 2)
        XCTAssertNotNil(host.feedback.reports?.nextFix)
        try await press("Close", in: window)
        try await awaitCondition("My Reports closed") { window.rootViewController?.presentedViewController == nil }
        try await commitDisplay(of: window)
        let notice = "You helped make Xenon better"
        _ = try XCTUnwrap(accessible(notice, in: window), "The installed fixes must surface without alerts")
        try await viewFix(host, in: window, count: 2, first: "Find a saved bookmark faster.")
        try await awaitNoElement(notice, in: window)
    }

    func testFollowedFixOpensItsInstalledEntry() async throws {
        let host = try await reports()
        let window = try reportList(host)
        let fixed = try await row("Fix available", in: window)
        XCTAssertTrue(HostedAccessibility.activate(fixed))
        try await awaitElement("Sample fix", in: window)
        try await viewFix(host, in: window, count: 1, first: "Tabs reopen in the right order.")
    }

    func testInstalledFixMovesItsOpenedReportToArchived() async throws {
        let host = try await reports()
        let window = try host.mount(.reports, variant: portrait)
        let fixed = try await row("Fix available", in: window, updated: true)
        XCTAssertNil(accessible("Archived Reports", in: window))
        XCTAssertTrue(HostedAccessibility.activate(fixed))
        try await awaitElement("Sample fix", in: window)
        try await awaitCondition("Read fix archived") { host.feedback.reports?.archived.count == 1 }
        try await back(from: "Report Details", in: window)
        try await awaitElement("No Active Reports", in: window)
        XCTAssertNil(reportRow("Fix available", in: window))
        try await press("Archived Reports", in: window)
        try await navigationBar("Archived Reports", in: window)
        let archived = try await row("Fix available", in: window, updated: false)
        XCTAssertTrue(HostedAccessibility.activate(archived))
        try await awaitElement("Sample fix", in: window)
        try await awaitElement("Status History", in: window)
        try await awaitElement("Forget Report", in: window)
    }

    func testMarkAllAsReadClearsEveryUpdatedReport() async throws {
        let host = try await reports(["A sample report", "Sample fix for the App Store", "Sample fix"])
        let window = try host.mount(.reports, variant: portrait)
        _ = try await row("Fix available", in: window, updated: true)
        _ = try await row("In progress", in: window, updated: true)
        try await press("Mark All as Read", in: window)
        try await awaitElement("Archived Reports", in: window)
        try await awaitNoElement("Mark All as Read", in: window)
        _ = try await row("In progress", in: window, updated: false)
        XCTAssertNil(reportRow("Fix available", in: window))
        let other = try await row("Fixed", in: window, updated: false)
        XCTAssertTrue(HostedAccessibility.activate(other))
        try await awaitElement("Fixed, coming in a future update", in: window)
        XCTAssertNil(accessible("Fix available", in: window))
        XCTAssertNil(accessible("App Store", in: window, prefix: true))
    }

    func testStillHappeningSendsANewReportAboutAFixWithoutANote() async throws {
        let sample = "Sample fix without a note"
        let host = try await reports([sample])
        let window = try reportList(host, variant: .init(size: HostedSize.padPortrait, textSize: .accessibilityMedium))
        let fixed = try await row("Fix available", in: window)
        XCTAssertTrue(HostedAccessibility.activate(fixed))
        try await awaitElement("Your version of Xenon should already have this fix.", in: window)
        let again = try await requireElementScrolling("Still Happening", in: window)
        XCTAssertNil(accessible("View fix", in: try frontView(in: window)))
        XCTAssertTrue(HostedAccessibility.activate(again))
        try await value("feedback.message", equals: sample, in: window)
        _ = try await requireElementScrolling("Include Browser Diagnostics", in: window)
        try await flip("Include Browser Diagnostics", from: true, in: window)
        let version = try await requireElementScrolling("feedback.version", in: window)
        let shown = (version.accessibilityLabel ?? "") + (version.accessibilityValue ?? "")
        XCTAssertTrue(shown.contains(/Xenon Version.*\d+\.\d+.* \(\d+\)/), shown)
        try await press("feedback.sendButton", in: window)
        try await press("Send Report", in: window)
        try await awaitElement("Feedback Sent", in: window)
    }

    private func feedbackSettings(_ host: HostedBrowser) async throws -> UIWindow {
        let window = try host.mount(.browser, variant: portrait)
        try await press("Settings", in: window)
        try await openSettingsRow("Feedback", in: window)
        try await navigationBar("Feedback", in: window)
        return window
    }

    func testStillHappeningReplacesSettingsWithTheFilledReport() async throws {
        let host = try await reports()
        let window = try await feedbackSettings(host)
        try await press("My Reports", in: window)
        try await navigationBar("My Reports", in: window)
        // Feedback's summary can also say "Fix available" during the push.
        let fixed = try await row("Fix available", in: window, updated: true)
        XCTAssertTrue(HostedAccessibility.activate(fixed))
        try await awaitElement("View fix", in: window)
        try await press("Still Happening", in: window)
        try await value("feedback.message", equals: "Sample fix", in: window)
        try await awaitNoElement("Report Details", in: window)
    }

    func testMyReportsWithNoOpenTabs() async throws {
        let host = try await browser()
        let tabs = host.browser.tabManager
        let window = try host.mount(.browser, variant: portrait)
        try await awaitElement("Tabs", in: window)
        tabs.close(try XCTUnwrap(tabs.selectedTab))
        try await awaitElement("No Tabs", in: window)
        try await press("Tab options", in: window)
        try await press("Settings", in: window)
        try await openSettingsRow("Feedback", in: window)
        try await press("My Reports", in: window)
        try await navigationBar("My Reports", in: window)
        try await awaitElement("No Followed Reports", in: window)
        XCTAssertNil(tabs.selectedTab)
    }

    #if XENON_FEATURE_REPORT_SYNC
    func testRestoreStatusAlsoShowsFailedFeed() async throws {
        let host = try await browser()
        let disk = ReportFiles(directory: host.fixture.directory.appending(path: "Offline"))
        _ = try disk.writeEarlier(ReportFiles.muted)
        let endpoint = try XCTUnwrap(FeedbackEndpoint.parse(origin: "https://example.invalid", appId: "xenon"))
        let inbox = FeedbackReports(client: FeedbackClient(endpoint: endpoint) { _ in throw URLError(.notConnectedToInternet) },
                                    publishers: [:], directory: disk.directory, receipts: InMemoryFeedbackReceiptStore())
        await inbox.load()
        await inbox.refresh()
        let zone = TestZone()
        await zone.failNext(.missingKey)
        inbox.reportCloud = (zone, InMemoryFeedbackReceiptStore())
        _ = await inbox.requestReportSync(enable: true)?.value
        XCTAssertTrue(inbox.unavailable && inbox.restoringFeedback)
        let window = try host.mount(ReportSyncControl(reports: inbox))
        try await press("Report status", in: window)
        _ = try await settledElement("Restoring reports", in: window)
        XCTAssertNotNil(accessible("Showing the last saved status. Try refreshing again when you’re online.", in: window))
    }

    func testReportSyncKeepsDetailsInPlace() async throws {
        let host = try await reports()
        let inbox = try XCTUnwrap(host.feedback.reports)
        let zone = TestZone(), keys = InMemoryFeedbackReceiptStore()
        inbox.reportCloud = (zone, keys)
        try await inbox.synchronizeReports(using: zone, keys: keys, enable: true)
        let variant = HostedVariant(size: UIDevice.current.userInterfaceIdiom == .phone ? HostedSize.phone : HostedSize.padPortrait, style: .dark)
        let window = try host.mount(.reports, variant: variant)
        let report = try await row("Fix available", in: window)
        XCTAssertTrue(HostedAccessibility.activate(report))
        try await awaitCondition("Initial refresh finished") { !inbox.syncingFeedback && !inbox.refreshing }
        let initial = try await settledElement("Sample fix", in: window).accessibilityFrame.minY
        let gate = TestDeadline()
        defer { gate.fire() }
        await zone.holdNextRead(gate)
        let pass = try XCTUnwrap(inbox.requestReportSync())
        try await awaitCondition("Cloud read pending") { gate.isWaiting }
        try await commitDisplay(of: window)
        let during = try await settledElement("Sample fix", in: window).accessibilityFrame.minY
        XCTAssertEqual(initial, during, accuracy: 1, "Starting a sync moved the report")
        _ = try await settledElement("Report status", in: window) { $0.accessibilityValue == "Syncing reports" }
        gate.fire()
        _ = await pass.value
    }
    #endif

    func testReportSyncRequiresConsentAndKeepsFollowingLocalWhenUnavailable() async throws {
        let host = try await browser()
        let variant = UIDevice.current.userInterfaceIdiom == .phone ? HostedVariant(style: .dark, textSize: .extraExtraLarge) : portrait
        let window = try host.mount(.settings(.feedback), variant: variant)
        try await toggle("Always Follow Reports", isOn: false, in: window, acting: true)
        try await commitDisplay(of: window)
        let title = "Sync Feedback with iCloud"
        #if XENON_FEATURE_REPORT_SYNC
        _ = try XCTUnwrap(accessible(title, in: window), "Missing opt-in in Feedback settings")
        try await flip(title, from: false, in: window, asksFirst: true)
        try await answer("Cancel", in: window) { alert in
            XCTAssertTrue(alert.message?.contains("iCloud Keychain") == true)
            XCTAssertTrue(alert.message?.contains("receipts") == true)
        }
        try await flip(title, from: false, in: window, asksFirst: true)
        try await answer("Turn On", in: window)
        _ = try await settledElement("Report status", in: window) { $0.accessibilityValue == "Sync is off" }
        try await press("Report status", in: window)
        try await awaitElement("iCloud is unavailable in this build. Reports stay on this device.", in: window)
        try await press("Close report status", in: window)
        try await awaitNoElement("iCloud is unavailable in this build. Reports stay on this device.", in: window)
        try await toggle(title, isOn: false, in: window)
        #else
        XCTAssertNil(accessible(title, in: window))
        #endif
        try await flip("Always Follow Reports", from: false, in: window)
        #if XENON_FEATURE_REPORT_SYNC
        try await toggle(title, isOn: false, in: window)
        #else
        try await toggle("Always Follow Reports", isOn: true, in: window)
        #endif
    }

    func testAlwaysFollowHelpFitsBesideOtherInfoButtons() async throws {
        let host = try await browser()
        let window = try host.mount(.settings(.feedback), variant: portrait)
        try await press("About Always Follow Reports", in: window)
        let body = try await help("Turning this off keeps", in: window)
        let scroll = try await reader(for: body, in: window)
        try await commitDisplay(of: window)
        let frame = scroll.convert(scroll.bounds, to: window.screen.coordinateSpace)
        XCTAssertLessThanOrEqual(body.accessibilityFrame.maxY, frame.maxY + 1)
        try await settledElement("Close help", in: window) { self.isHittable($0, in: window) }
    }

    private func openGeneral(in window: UIWindow) async throws {
        try await awaitElement("This Page", in: window)
        try await press("Xenon in General", in: window)
        try await navigationBar("Send Feedback", in: window)
        _ = try await area(in: window)
        // The sheet keeps its short height until it has grown. Dropping it recenters an iPad's sheet, and every row moves.
        let sheet = try await presentedController(UIViewController.self, in: window)
        try await awaitCondition("Feedback sheet finished growing") { sheet.sheetPresentationController?.detents.count == 1 }
    }

    private func area(in window: UIWindow) async throws -> NSObject {
        // SwiftUI combines the label and current selection in one navigation link.
        try await control("Area", in: window, prefix: true, matching: {
            $0.accessibilityTraits.contains(.button) && !$0.accessibilityFrame.isEmpty
        })
    }

    private func general(_ host: HostedBrowser, variant: HostedVariant? = nil) async throws -> UIWindow {
        let window = try host.mount(.browser, variant: variant ?? portrait)
        try await press("Send Feedback", in: window)
        try await openGeneral(in: window)
        return window
    }

    private func write(_ text: String, in window: UIWindow) async throws {
        let field = try await control("feedback.message", in: window, matching: { ($0 as? UITextView)?.isEditable == true })
        let input = try XCTUnwrap(field as? UITextView)
        XCTAssertTrue(input.becomeFirstResponder())
        input.insertText(text)
        try await value("feedback.message", equals: text, in: window)
        input.resignFirstResponder()
    }

    private func submit(in window: UIWindow) async throws {
        try await write("A sample report", in: window)
        try await press("feedback.sendButton", in: window)
    }

    func testFeedbackFollowChoiceIsVoluntary() async throws {
        let host = try await browser()
        let window = try await general(host, variant: .init(size: HostedSize.padLandscape))
        try await submit(in: window)
        try await toggle("Follow Report", isOn: true, in: window)
        try await toggle("Always Follow", isOn: false, in: window)
        try await press("About Follow Report", in: window)
        _ = try await help("private, even from us", in: window)
        try await toggle("Follow Report", isOn: true, in: window)
        XCTAssertTrue(try XCTUnwrap(host.feedback.reports).items.isEmpty)
    }

    func testFollowedFeedbackOpensVerifiedHistory() async throws {
        let host = try await browser()
        let window = try await general(host)
        try await submit(in: window)
        try await flip("Always Follow", from: false, in: window)
        try await press("Send Report", in: window)
        try await awaitElement("Report Notifications", in: window)
        try await press("My Reports", in: window)
        let item = try await row("In progress", in: window)
        let label = try XCTUnwrap(item.accessibilityLabel)
        XCTAssertTrue(label.contains("General Report"))
        XCTAssertFalse(label.contains("A sample report"))
        XCTAssertTrue(HostedAccessibility.activate(item))
        try await navigationBar("Report Details", in: window)
        try await awaitElement("Issue created", in: window)
        try await awaitElement("A sample report", in: window)
        try await awaitElement("Forget Report", in: window)
        try await control("First seen", in: window, prefix: true)
    }

    func testDoneKeepsFeedbackSentUntilItsSheetCloses() async throws {
        let window = try await general(try await browser())
        try await submit(in: window)
        try await press("Send Report", in: window)
        try await awaitElement("Feedback Sent", in: window)
        let sheet = try await presentedController(UIViewController.self, in: window)
        try await press("Done", in: window)
        var formReturned = false
        try await awaitCondition("Feedback Sent closed") {
            formReturned = formReturned || self.accessible("feedback.message", in: window) != nil
            return sheet.presentingViewController == nil
        }
        XCTAssertFalse(formReturned, "The empty form must not come back in the closing sheet")
    }

    func testKeyboardCommandsWaitForTheReportFormToClose() async throws {
        let host = try await browser()
        let page = try article()
        try await host.load(page)
        let tab = try XCTUnwrap(host.browser.tabManager.selectedTab)
        let (window, keyboard) = try host.mountWithKeyboard(variant: portrait)
        try await awaitCondition("Commands on the page") { keyboard.browser != nil && keyboard.tab === tab }
        try await press("Send Feedback", in: window)
        try await openGeneral(in: window)
        XCTAssertNil(keyboard.browser, "A command reached the page behind the report form")
        keyboard.send(.focusAddress)
        XCTAssertFalse(tab.wantsAddressFocus)
        let sheet = try await presentedController(UIViewController.self, in: window)
        sheet.dismiss(animated: false)
        try await awaitCondition("Commands after the form closed") { keyboard.browser != nil && keyboard.tab === tab }
        let reloaded = page.nextResponse(for: "/")
        keyboard.send(.reload)
        await fulfillment(of: [reloaded], timeout: 15)
    }

    func testAlwaysFollowSettingOffersSkipAfterRelaunch() async throws {
        let host = try await browser()
        let settings = try host.mount(.settings(.feedback), variant: portrait)
        try await flip("Always Follow Reports", from: false, in: settings)
        hostedScene.dismantleWindows()
        // Recreate the inbox and composer from disk, so an in-memory toggle alone cannot pass.
        let reopened = try HostedBrowser.composer(FeedbackPreview(), fixture: host.fixture)
        let window = try host.mount(BrowserRootView(windowScene: nil, feedbackStore: reopened), variant: portrait)
        try await press("Send Feedback", in: window)
        try await openGeneral(in: window)
        _ = try await requireElementScrolling("Follow This Report", in: window)
        try await flip("Follow This Report", from: true, in: window)
        try await submit(in: window)
        try await awaitElement("Feedback Sent", in: window)
        XCTAssertNil(accessible("My Reports", in: window))
        XCTAssertFalse(reopened.requestedFollow)
    }

    func testPrivateGeneralFeedbackDoesNotOfferFollowing() async throws {
        let host = try await browser()
        host.browser.tabManager.newTab(isPrivate: true).wantsAddressFocus = false
        try await host.load(article())
        let window = try await general(host)
        var taps = 0
        host.browser.haptics.output = { _ in taps += 1 }
        try await submit(in: window)
        try await awaitElement("Feedback Sent", in: window)
        XCTAssertEqual(taps, 1, "An unfollowed report confirms once")
        XCTAssertNil(accessible("My Reports", in: window))
        XCTAssertNil(accessible("Report Notifications", in: window))
        XCTAssertTrue(try XCTUnwrap(host.feedback.reports).items.isEmpty)
    }

    func testTroubleshootingShowsLocalCrashesWithoutFillingInTheReport() async throws {
        let host = try await browser(following: false)
        let profile = host.browser.profile
        profile.count(.page(host: "visited.example"))
        profile.count(.pageFailed(.crashed, host: "another.example"))
        let tab = try XCTUnwrap(host.browser.tabManager.selectedTab)
        let webView = tab.displayWebView()
        let url = try XCTUnwrap(URL(string: "https://www.Example.org/secret?query=private"))
        let crash = NSError(domain: WKError.errorDomain, code: WKError.webContentProcessTerminated.rawValue,
                            userInfo: [NSURLErrorFailingURLErrorKey: url])
        for _ in 0..<3 { tab.webView(webView, didFailProvisionalNavigation: nil, withError: crash) }
        let window = try await feedbackSettings(host)
        let sheet = try frontView(in: window)
        try await settledElement("Send Feedback", in: sheet)
        let link = try XCTUnwrap(accessible("Troubleshooting", in: sheet), "Missing Troubleshooting in Feedback")
        let held = expectation(description: "Stats queue held")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        profile.forgetTotals(matching: .replay { site in
            guard site == "visited.example" else { return false }
            held.fulfill()
            if !Self.signalled(release) { XCTFail("Settings waited on stats storage") }
            return false
        })
        await fulfillment(of: [held], timeout: 15)
        XCTAssertTrue(HostedAccessibility.activate(link))
        try await control("Report a Problem", in: sheet)
        release.signal()
        let category = try await control("Page", in: sheet, prefix: true)
        XCTAssertEqual(category.accessibilityLabel, "Page Crashes, 4")
        XCTAssertNil(accessible("example.org", in: sheet, prefix: true))
        try await press("Page Crashes, 4", in: window)
        try await settledElement("Page Crashes, 4", in: window)
        try await value("example.org", equals: "3", in: window)
        try await value("another.example", equals: "1", in: window)
        profile.forgetTotals(matching: .host("example.org"))
        try await awaitCondition("Cleared site removed from Troubleshooting") {
            self.accessible("example.org", in: sheet, prefix: true) == nil
        }
        try await press("Page Crashes, 4", in: window)
        try await control("Site unavailable", in: sheet, prefix: true) { $0.accessibilityValue == "3" }
        try await press("Report a Problem", in: window)
        try await navigationBar("Report a Problem", in: window)
        XCTAssertTrue(host.feedback.draft.notes.isEmpty)
        XCTAssertTrue(host.feedback.draft.images.isEmpty)
    }

    func testFeedbackPageLeadsWithSendFeedbackWithoutFollowing() async throws {
        let host = try await browser(following: false)
        let window = try host.mount(.browser, variant: portrait)
        try await press("Settings", in: window)
        try await openSettingsRow("About", in: window)
        try await navigationBar("About", in: window)
        let sheet = try frontView(in: window)
        XCTAssertNil(accessible("Send Feedback", in: sheet))
        try await back(from: "About", in: window)
        try await press("Feedback", in: window)
        try await navigationBar("Feedback", in: window)
        let send = try await control("Send Feedback", in: sheet)
        XCTAssertNil(accessible("My Reports", in: sheet))
        XCTAssertNil(accessible("Always Follow Reports", in: sheet))
        XCTAssertTrue(HostedAccessibility.activate(send))
        try await openGeneral(in: window)
    }

    func testFeedbackPageKeepsAlwaysFollowAndMovesAlertsToNotifications() async throws {
        let host = try await browser()
        let window = try await feedbackSettings(host)
        let sheet = try frontView(in: window)
        let send = try await control("Send Feedback", in: sheet)
        let reports = try await control("My Reports", in: sheet)
        XCTAssertLessThan(send.accessibilityFrame.maxY, reports.accessibilityFrame.minY)
        try await awaitElement("Always Follow Reports", in: window)
        XCTAssertNil(accessible("Work Started", in: sheet))
        try await press("Report Notifications", in: window)
        try await navigationBar("Report Notifications", in: window)
        let master = "Report Notifications"
        let toggle = try await control(master, in: window, matching: { $0.accessibilityValue != nil })
        let initial = try XCTUnwrap(toggle.accessibilityValue)
        // Milestones are device choices, independent of the active profile.
        let key = ReportNotice.started.key
        let previous = UserDefaults.standard.object(forKey: key) as? Bool
        defer { UserDefaults.standard.set(previous, forKey: key) }
        try await flip("Work Started", from: previous ?? ReportNotice.started.defaultEnabled, in: window)
        let current = try await control(master, in: window, matching: { $0.accessibilityValue != nil })
        XCTAssertEqual(current.accessibilityValue, initial)
        let push = try await requireElementScrolling("Background Push", in: window)
        XCTAssertTrue(push.accessibilityTraits.contains(.notEnabled))
    }

    func testGeneralFeedbackLetsYouOptOutOfTriage() async throws {
        let host = try await browser(following: false)
        let window = try await general(host)
        try await write("General feedback", in: window)
        let diagnostics = "Include Browser Diagnostics", triage = "AI triage", send = "feedback.sendButton"
        _ = try await requireElementScrolling(diagnostics, in: window)
        try await flip(diagnostics, from: true, in: window)
        _ = try await requireElementScrolling(triage, in: window)
        try await control(send, in: window, matching: { !$0.accessibilityTraits.contains(.notEnabled) })
        XCTAssertNil(accessible("Email Support", in: window))
        try await flip(triage, from: true, in: window)
        try await awaitElement("Email Support", in: window)
        try await control(send, in: window, matching: { $0.accessibilityTraits.contains(.notEnabled) })
        try await flip(diagnostics, from: false, in: window)
        try await toggle(triage, isOn: false, in: window)
        try await control(send, in: window, matching: { $0.accessibilityTraits.contains(.notEnabled) })
        XCTAssertNil(accessible("This report changed in another window", in: window, prefix: true))
        _ = try await requireElementScrolling("Email Support", in: window)
        let button = try await control("Email Support", in: window, matching: { !$0.accessibilityTraits.contains(.notEnabled) })
        let cell = try XCTUnwrap(elements(in: window) { node in
            guard let cell = node as? UICollectionViewCell else { return false }
            return self.accessible("Email Support", in: cell) === button
        }.first as? UICollectionViewCell)
        try await commitDisplay(of: window)
        let frame = cell.convert(cell.bounds, to: window.screen.coordinateSpace)
        try await gesture(in: window, from: CGPoint(x: frame.minX + frame.width * 0.85, y: frame.midY))
        try await awaitElement("Share Diagnostics", in: window)
    }

    func testUnexpectedCloseOpensCrashReportForReview() async throws {
        let host = try await browser(interrupted: true)
        let window = try host.mount(.browser, variant: portrait)
        try await press("Send Report", in: window)
        try await value("feedback.message", equals: "Xenon closed unexpectedly.", in: window)
        try await awaitElement("feedback.sendButton", in: window)
        let before = try await navigationBar("Send Feedback", in: window).frame.minY
        let link = try await area(in: window)
        XCTAssertTrue(HostedAccessibility.activate(link))
        try await awaitElement("Crash or freeze", in: window)
        let bar = try await navigationBar("Area", in: window)
        XCTAssertEqual(bar.frame.minY, before, accuracy: 2)
        try await back(from: "Area", in: window)
        try await awaitElement("feedback.message", in: window)
        try await press("Close", in: window)
        try await awaitNoElement("feedback.message", in: window)
        XCTAssertNil(accessible("Send Report", in: window))
        XCTAssertNil(host.browser.interruptedSession)
    }
}
