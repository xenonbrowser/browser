import SwiftUI
import XCTest
@testable import Xenon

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

    func testSettingsAppliesTheHostedProfilesUnlockedTheme() async throws {
        let host = try await HostedBrowser(in: self)
        XCTAssertTrue(host.support.unlockAppearance(for: try XCTUnwrap(URL(string: "https://t3.codes"))))
        let window = try host.mount(.settings(.browserTheme), variant: .init(size: HostedSize.padPortrait))
        try await awaitElement("Default", in: window)
        try await commitDisplay(of: window)
        let choice = try XCTUnwrap(accessible("T3 Code", in: window), "Missing the fixture's unlocked theme")
        XCTAssertTrue(HostedAccessibility.activate(choice))
        try await awaitCondition("fixture theme saved") {
            host.defaults.string(forKey: XenonTheme.Collection.themeKey) == "T3 Code"
        }
    }
}
