import StoreKit
import StoreKitTest
import SwiftUI
import XCTest
@testable import Xenon
import XenonCore

final class HostedViewSmokeTests: HostedView {
    func testPhone() async throws { try await checkScreen(HostedSize.phone, width: .compact) }
    func testPhoneLandscape() async throws { try await checkScreen(HostedSize.phoneLandscape, width: .compact, height: .compact) }
    func testPadPortrait() async throws { try await checkScreen(HostedSize.padPortrait, width: .regular) }
    func testPadLandscape() async throws { try await checkScreen(HostedSize.padLandscape, width: .regular) }
    func testDuoOuter() async throws { try await checkScreen(HostedSize.duoOuter, width: .compact) }
    func testDuoInner() async throws { try await checkScreen(HostedSize.duoInner, width: .regular) }
    func testDuoInnerLandscape() async throws { try await checkScreen(HostedSize.duoInnerLandscape, width: .regular) }

    private func checkScreen(_ size: CGSize, width: UIUserInterfaceSizeClass,
                             height: UIUserInterfaceSizeClass = .regular) async throws {
        let host = try await HostedBrowser(in: self)
        let original = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
        let window = try host.mount(.settings(), variant: .init(size: size))
        let title = try await awaitElement("Browser Theme", in: window)
        XCTAssertTrue(title.accessibilityFrame.intersects(window.convert(window.bounds, to: window.screen.coordinateSpace)))
        XCTAssertEqual(window.rootViewController?.view.bounds.size, size)
        XCTAssertEqual(window.traitCollection.horizontalSizeClass, width)
        XCTAssertEqual(window.traitCollection.verticalSizeClass, height)
        XCTAssertTrue(window.isKeyWindow)
        hostedScene.dismantleWindows()
        XCTAssertTrue(window.isHidden)
        XCTAssertNil(window.rootViewController)
        XCTAssertIdentical(window.windowScene?.keyWindow, original)
    }

    func testReducedTransparencyHidesThePageBehindGlassAndPanels() async throws {
        let theme = XenonTheme.privateDefault
        let surfaces = VStack(spacing: 0) {
            Color.clear.floatingBrowserControl(in: Rectangle(), collectsSnow: false)
            Color.clear.xenonPanel(radius: 0, material: .regular)
            theme.paper
        }
        .background(HStack(spacing: 0) { Color.red; Color.blue })
        .ignoresSafeArea()
        .browserPalette(theme)
        .environment(\._accessibilityReduceTransparency, true)
        let window = try hostWindow(surfaces, variant: .init(style: .dark))
        let points = [1, 3, 5].flatMap { row in
            [0.25, 0.75].map { CGPoint(x: window.bounds.width * $0, y: window.bounds.height * CGFloat(row) / 6) }
        }
        let colors = try await windowPixels(window, at: points)
        XCTAssertTrue(colors[0] == colors[4], "Glass should show private paper, got \(colors)")
        XCTAssertTrue(colors[0] == colors[1] && colors[2] == colors[3], "Page colors leaked through \(colors)")
    }

    func testPixelsSampleTheCommittedWindowInPointsFromTheTop() async throws {
        let window = try hostWindow(VStack(spacing: 0) { Color.red; Color.blue }.ignoresSafeArea())
        let bounds = window.bounds
        let colors = try await windowPixels(window, at: [CGPoint(x: bounds.midX, y: bounds.height / 4),
                                                        CGPoint(x: bounds.midX, y: bounds.height * 0.75)])
        XCTAssertGreaterThan(colors[0].red, 200)
        XCTAssertLessThan(colors[0].blue, 100)
        XCTAssertGreaterThan(colors[1].blue, 200)
        XCTAssertLessThan(colors[1].red, 100)
    }

    /// A stalled main thread draws nothing, so an arriving control reads the same place twice, far apart in time.
    func testAStallDuringAnEntranceIsNotStillness() {
        var stillness = Stillness<CGFloat>()
        var now = ContinuousClock.now
        func settles(at place: CGFloat, after gap: Duration) -> Bool {
            now += gap
            return stillness.settles(at: place, now: now)
        }
        XCTAssertFalse(settles(at: 228, after: .zero))
        XCTAssertFalse(settles(at: 228, after: .seconds(1)), "One stall is not rest")
        XCTAssertFalse(settles(at: 196, after: .milliseconds(16)))
        for _ in 1...9 { XCTAssertFalse(settles(at: 196, after: .milliseconds(16))) }
        XCTAssertTrue(settles(at: 196, after: .milliseconds(16)), "Ten still frames are rest")
    }

    /// A lazy list drops a row that leaves the screen, so a row seen once can be gone before it rests.
    func testOpeningASettingsRowScrollsAgainWhenTheListLosesItsPlace() async throws {
        let host = try await HostedBrowser(in: self) { $0.defaults.set("handle,settings", forKey: ToolbarButton.key) }
        let window = try host.mount(.browser, variant: .init(size: HostedSize.padPortrait))
        try await press("Settings", in: window)
        try await awaitElement("Browser Theme", in: window)
        let sheet = try frontView(in: window)
        let list = try XCTUnwrap(elements(in: sheet) { $0 is UICollectionView }.first as? UICollectionView)
        let top = list.contentOffset
        let row = "Support Xenon"
        XCTAssertNil(accessible(row, in: sheet), "The row must start below the fold")
        var jumps = 0
        let jump = Task { @MainActor in
            while self.accessible(row, in: sheet) == nil {
                try Task.checkCancellation()
                await ScreenRefreshes.wait(1)
            }
            // Leave time to see the row, but not to see it rest.
            await ScreenRefreshes.wait(3)
            list.setContentOffset(top, animated: false)
            jumps += 1
        }
        defer { jump.cancel() }
        try await openSettingsRow(row, in: window)
        XCTAssertEqual(jumps, 1)
        try await navigationBar(row, in: window)
    }

    /// Text can have its frame before the scroll view around it does.
    func testReaderWaitsForItsScrollViewToHaveASize() async throws {
        let window = try hostWindow(EmptyView())
        let scroll = UIScrollView(frame: .zero)
        let text = UILabel(frame: CGRect(x: 16, y: 10, width: 200, height: 40))
        text.text = "Explanation"
        scroll.addSubview(text)
        try XCTUnwrap(window.rootViewController?.view).addSubview(scroll)
        let laidOut = CGRect(x: 8, y: 300, width: 300, height: 60)
        let layout = Task { @MainActor in
            await ScreenRefreshes.wait(3)
            scroll.frame = laidOut
        }
        defer { layout.cancel() }
        let found = try await reader(for: text, in: window)
        XCTAssertIdentical(found, scroll)
        XCTAssertEqual(found.frame, laidOut)
    }

    func testToolbarSettingsPresentsTheProfilesSettings() async throws {
        let host = try await HostedBrowser(in: self) { fixture in
            fixture.defaults.set("handle,settings", forKey: ToolbarButton.key)
        }
        host.profiles.create(name: "Work")
        host.profiles.showsIcon = true
        let window = try host.mount(.browser, variant: .init(fastMotion: true))
        let button = try await awaitElement("Settings", in: window)
        XCTAssertTrue(HostedAccessibility.activate(button))
        try await commitDisplay(of: window)
        let sheet = try XCTUnwrap(window.rootViewController?.presentedViewController, "Settings has no presenter")
        try await awaitCondition("Settings finished presenting") {
            sheet.viewIfLoaded?.window != nil && !sheet.isBeingPresented
        }
        try await awaitElement("Browser Theme", in: window)
        let profiles = try await requireElementScrolling("Profiles", in: window)
        XCTAssertTrue(HostedAccessibility.activate(profiles))
        let work = try await awaitElement("Switch to Work", in: window)
        XCTAssertTrue(HostedAccessibility.activate(work))
        try await awaitElement("Switch to Default", in: window)
        XCTAssertIdentical(window.rootViewController?.presentedViewController, sheet)
        sheet.dismiss(animated: false)
        try await awaitCondition("Work shown in the address bar after Settings closes") {
            window.rootViewController?.presentedViewController == nil &&
                self.accessible("Address bar profile", in: window)?.accessibilityValue?.hasPrefix("Work, ") == true
        }
    }

    func testFeedbackSettingsUsesTheOriginatingTabsPaletteAndInbox() async throws {
        let host = try await HostedBrowser(in: self, feedbackPreview: FeedbackPreview())
        let reports = try XCTUnwrap(host.feedback.reports)
        let tabs = host.browser.tabManager
        let regular = try XCTUnwrap(tabs.selectedTab)
        tabs.newTab(isPrivate: true).wantsAddressFocus = false

        // Sample the clear canvas below the rows, away from the navigation bar.
        let point = CGPoint(x: HostedSize.phone.width / 2, y: HostedSize.phone.height * 0.85)
        let privateWindow = try host.mount(.settings(.feedback))
        try await awaitElement("Feedback", in: privateWindow)
        let purple = try await windowPixels(privateWindow, at: [point])[0]
        XCTAssertNil(accessible(SettingsPage.Control.myReports, in: privateWindow))
        XCTAssertFalse(reports.loaded)
        XCTAssertGreaterThan(purple.red, purple.green)
        hostedScene.dismantleWindows()

        tabs.select(regular)
        let regularWindow = try host.mount(.settings(.feedback))
        try await awaitElement(SettingsPage.Control.myReports, in: regularWindow)
        try await awaitCondition("Feedback loaded the preview inbox") { reports.loaded }
        let blue = try await windowPixels(regularWindow, at: [point])[0]
        XCTAssertLessThan(blue.red, blue.green)
    }

    /// Read both palettes from the same mounted tree as Settings. Its saved choice
    /// identifies the update even if the surrounding palette did not follow it.
    private struct PaletteReadout: View {
        @AppStorage(XenonTheme.Collection.themeKey) private var saved = "Default"
        @AppStorage(SettingsView.appearanceKey) private var style = "Automatic"
        @EnvironmentObject private var scene: BrowserScene
        @Environment(\.regularCollection) private var regular
        @Environment(\.browserTheme) private var theme
        @Environment(\.privateBrowserTheme) private var privateTheme

        var body: some View {
            Button("Saved " + saved) { style = "Dark" }
                .accessibilityIdentifier("Palette for " + BrowserProfiles.routingID(scene.browser?.profile.id))
                .accessibilityValue([regular, theme.collection, privateTheme.collection].map(\.rawValue).joined(separator: ", "))
        }
    }

    private var mounted: [BrowserStore.Profile] = []

    func testHostedSettingsFollowsProfileSwitches() async throws {
        // XCTest runs this after the host's teardown, including for the parked workspace.
        addTeardownBlock { @MainActor in
            for profile in self.mounted { XCTAssertTrue(profile.disposed) }
            self.mounted.removeAll()
        }
        let host = try await HostedBrowser(in: self)
        let original = host.browser
        mounted.append(original.profile)
        XCTAssertIdentical(host.scene.browser, original)
        original.profile.defaults.set("Light", forKey: SettingsView.appearanceKey)
        XCTAssertTrue(host.support.unlockAppearance(for: try XCTUnwrap(URL(string: "https://t3.codes"))))
        let work = host.profiles.create(name: "Work")
        let identity = host.profiles.identity(work)
        let session = try XCTUnwrap(host.scene.sessionID)
        let saved = await host.profiles.save(identity, replacing: identity, in: session, theme: .t3)
        XCTAssertTrue(saved)
        let settings = SettingsView(settings: .init(page: .profiles), onShowPage: {}, onShowReleaseNotes: {})
            .overlay(alignment: .bottom) { PaletteReadout() }
        let window = try host.mount(settings, variant: .init(size: HostedSize.padPortrait))
        let selectWork = try await awaitElement("Switch to Work", in: window)
        XCTAssertTrue(HostedAccessibility.activate(selectWork))
        let palette = try await awaitElement("Palette for " + work.uuidString, in: window)
        let selected = try XCTUnwrap(host.scene.browser)
        mounted.append(selected.profile)
        XCTAssertIdentical(host.browser, selected)
        XCTAssertIdentical(host.defaults, selected.profile.defaults)
        XCTAssertEqual(palette.accessibilityLabel, "Saved T3 Code")
        XCTAssertEqual(palette.accessibilityValue, "T3 Code, T3 Code, T3 Code")
        try await awaitCondition("Work selected") {
            self.accessible("Work", in: window)?.accessibilityTraits.contains(.selected) == true
        }
        XCTAssertTrue(HostedAccessibility.activate(palette))
        try await awaitCondition("Dark saved in Work") {
            selected.profile.defaults.string(forKey: SettingsView.appearanceKey) == "Dark"
        }

        let selectDefault = try await awaitElement("Switch to Default", in: window)
        XCTAssertTrue(HostedAccessibility.activate(selectDefault))
        try await awaitCondition("Default selected again") {
            self.accessible("Default", in: window)?.accessibilityTraits.contains(.selected) == true
        }
        let restored = try await awaitElement("Saved Default", in: window)
        XCTAssertEqual(restored.accessibilityValue, "Default, Default, Default")
        XCTAssertIdentical(host.scene.browser, original)
        XCTAssertEqual(original.profile.defaults.string(forKey: SettingsView.appearanceKey), "Light")
    }

    /// A loaded host can hold a page's process for most of a minute. Stop one, as that host does.
    func testDisposingAHostedProfileDoesNotWaitForItsPageProcess() async throws {
        let host = try await HostedBrowser(in: self)
        let page = try XCTUnwrap(host.browser.tabManager.selectedTab).displayWebView()
        let window = try showing(page)
        defer { window.isHidden = true }
        guard await pageProcessAnswers(page) else { return }
        let identifier = try XCTUnwrap(page.value(forKey: "_webProcessIdentifier") as? pid_t)
        // Zero would stop the test host itself.
        let process = try XCTUnwrap(identifier > 0 ? identifier : nil, "The page has no process")
        XCTAssertEqual(kill(process, SIGSTOP), 0)
        defer { kill(process, SIGCONT) }
        let folder = host.fixture.directory.appending(path: "Downloads")
        var finished = false
        let disposal = Task {
            defer { finished = true }
            try await host.profiles.disposeForTesting(downloadsFolder: folder)
        }
        try await awaitCondition("the end of disposal while the page process is stopped") { finished }
        try await disposal.value
    }

    func testSettingsAppliesTheHostedProfilesUnlockedTheme() async throws {
        let host = try await HostedBrowser(in: self)
        XCTAssertTrue(host.support.unlockAppearance(for: try XCTUnwrap(URL(string: "https://t3.codes"))))
        let settings = SettingsView(settings: .init(page: .browserTheme), onShowPage: {}, onShowReleaseNotes: {})
            .overlay(alignment: .bottom) { PaletteReadout().allowsHitTesting(false) }
        let window = try host.mount(settings, variant: .init(size: HostedSize.padPortrait))
        let initial = try await awaitElement("Saved Default", in: window)
        XCTAssertEqual(initial.accessibilityValue, "Default, Default, Default")
        try await awaitElement("Default", in: window)
        try await commitDisplay(of: window)
        let choice = try XCTUnwrap(accessible("T3 Code", in: window), "Missing the fixture's unlocked theme")
        XCTAssertTrue(HostedAccessibility.activate(choice))
        let updated = try await awaitElement("Saved T3 Code", in: window)
        XCTAssertEqual(updated.accessibilityValue, "T3 Code, T3 Code, T3 Code")
        XCTAssertEqual(host.defaults.string(forKey: XenonTheme.Collection.themeKey), "T3 Code")
    }

    func testAPaidThemeIsThereFromTheFirstFrameUntilStoreKitWithdrawsIt() async throws {
        let purchases = try SKTestSession(configurationFileNamed: "Support")
        purchases.clearTransactions()
        purchases.disableDialogs = true
        addTeardownBlock { purchases.clearTransactions() }
        let plan = "dev.kil.xenon.supporter.monthly"
        // Hosted profiles never check purchases by themselves, so the check is held until this test asks for it.
        let host = try await HostedBrowser(in: self, prepare: { fixture in
            XenonTheme.Collection.aurora.apply(in: fixture.defaults, at: Date(timeIntervalSince1970: 0))
            _ = try await purchases.buyProduct(identifier: plan)
            try await AppStore.sync()
            let earlier = SupportStore(defaults: fixture.defaults, application: { IconHost() })
            await earlier.refresh()
            XCTAssertTrue(earlier.active, "The earlier launch must verify the plan")
        })
        let window = try host.mount(PaletteReadout())
        let first = try await awaitElement("Saved Aurora", in: window)
        XCTAssertFalse(host.support.resolved)
        XCTAssertEqual(first.accessibilityValue, "Aurora, Aurora, Default", "Only the regular palette is drawn early")

        try purchases.expireSubscription(productIdentifier: plan)
        try await AppStore.sync()
        await host.support.refresh()
        try await awaitCondition("The withdrawn theme gives way to Default") {
            self.accessible("Saved Aurora", in: window)?.accessibilityValue == "Default, Default, Default"
        }
    }
}
