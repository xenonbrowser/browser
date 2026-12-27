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

    func testToolbarSettingsPresentsTheProfilesSettings() async throws {
        let host = try await HostedBrowser(in: self) { fixture in
            fixture.defaults.set("handle,settings", forKey: ToolbarButton.key)
        }
        let window = try host.mount(.browser)
        let button = try await awaitElement("Settings", in: window)
        XCTAssertTrue(HostedAccessibility.activate(button))
        try await commitDisplay(of: window)
        let sheet = try XCTUnwrap(window.rootViewController?.presentedViewController, "Settings has no presenter")
        try await awaitCondition("Settings finished presenting") {
            sheet.viewIfLoaded?.window != nil && !sheet.isBeingPresented
        }
        try await awaitElement("Browser Theme", in: window)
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
        @Environment(\.regularCollection) private var regular
        @Environment(\.browserTheme) private var theme
        @Environment(\.privateBrowserTheme) private var privateTheme

        var body: some View {
            Text("Saved " + saved)
                .accessibilityValue([regular, theme.collection, privateTheme.collection].map(\.rawValue).joined(separator: ", "))
        }
    }

    func testSettingsAppliesTheHostedProfilesUnlockedTheme() async throws {
        let host = try await HostedBrowser(in: self)
        XCTAssertTrue(host.support.unlockAppearance(for: try XCTUnwrap(URL(string: "https://t3.codes"))))
        let settings = SettingsView(page: .browserTheme, onShowPage: {}, onShowReleaseNotes: {})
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
}
