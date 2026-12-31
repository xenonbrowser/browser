#if !SWIFT_PACKAGE && os(iOS)
import CoreMotion
import StoreKit
import StoreKitTest
import SwiftUI
import UIKit
import XCTest
import XenonCore
import os
@testable import Xenon

/// Stands in for the installed icon, which the test host shares with every other test.
@MainActor
final class IconHost: IconApplication {
    private(set) var alternateIconName: String?
    private(set) var changes = 0
    var applicationState = UIApplication.State.active
    var changed: () -> Void = {}
    var refused: String?

    init(showing name: String? = nil, refusing refused: String? = nil) {
        alternateIconName = name
        self.refused = refused
    }

    func setAlternateIconName(_ name: String?) async throws {
        if let refused, name == refused { throw CocoaError(.userCancelled) }
        alternateIconName = name
        changes += 1
        changed()
    }
}

@MainActor
final class SupportStoreTests: XCTestCase {
    private func choices(_ store: SupportStore) -> Set<String> {
        Set(store.availableIcons(in: .bundled).icons.map(\.id))
    }

    private func themes(_ store: SupportStore) -> Set<String> {
        Set(store.availableThemes.map(\.rawValue))
    }

    private let monthly = "dev.kil.xenon.supporter.monthly"
    private let annual = "dev.kil.xenon.supporter.annual"
    private let tip = "dev.kil.xenon.tip.199"

    private func session() throws -> SKTestSession {
        let session = try SKTestSession(configurationFileNamed: "Support")
        session.resetToDefaultState()
        session.clearTransactions()
        session.disableDialogs = true
        addTeardownBlock {
            session.clearTransactions()
            session.resetToDefaultState()
            // Most tests here check purchases into the host's own defaults, which outlive them.
            UserDefaults.standard.removeObject(forKey: RememberedSupport.key)
        }
        return session
    }

    private func buy(_ product: Product, in session: SKTestSession) async throws -> Product.PurchaseResult {
        let transaction = try await session.buyProduct(identifier: product.id)
        // The local session returns before the app's transaction cache sees its changes.
        try await AppStore.sync()
        return .success(.verified(transaction))
    }

    func testTheWidgetChangesForChristmasWeekByItself() throws {
        let zone = try XCTUnwrap(TimeZone(secondsFromGMT: 9 * 3600))
        let start = try Date("2026-12-18T15:00:00Z", strategy: .iso8601)
        let end = try Date("2026-12-25T15:00:00Z", strategy: .iso8601)
        XCTAssertEqual(XenonTheme.Collection.christmasWeekChange(after: start - 1, in: zone), start)
        XCTAssertEqual(XenonTheme.Collection.christmasWeekChange(after: start, in: zone), end)
        for (christmas, themes) in [(true, [XenonTheme.Collection.gold, .christmas, .gold]), (false, [.gold, .gold, .gold])] {
            XCTAssertEqual([start - 1, start, end].map {
                XenonTheme.Collection.shown(.init(theme: "Gold", christmas: christmas), at: $0, in: zone)
            }, themes)
        }
    }

    func testChoosingAThemeAtChristmasOptsOutOfChristmasOnly() throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let defaults = fixture.defaults
        defaults.set(true, forKey: XenonTheme.Collection.holidaysKey)
        defaults.set(true, forKey: XenonTheme.Collection.christmasKey)
        let date = try Date("2026-12-23T12:00:00Z", strategy: .iso8601)
        XenonTheme.Collection.standard.apply(in: defaults, at: date)
        XCTAssertFalse(defaults.bool(forKey: XenonTheme.Collection.christmasKey))
        XCTAssertTrue(defaults.bool(forKey: XenonTheme.Collection.holidaysKey))
        XCTAssertEqual(defaults.string(forKey: XenonTheme.Collection.themeKey), "Default")
    }

    func testEveryTenthRegularSleighIsTheGrinchRegardlessOfPrivateFlights() throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        for count in 1...21 {
            XCTAssertEqual(SleighRide.Rider.depart(isPrivate: true, in: fixture.defaults), .jack)
            let regular = SleighRide.Rider.depart(isPrivate: false, in: fixture.defaults)
            XCTAssertEqual(regular, count.isMultiple(of: 10) ? .grinch : .santa, "Regular ride \(count)")
        }
    }

    func testErrorPageActionsCoverCloseTabFallbackAndDistinctPrimaryControls() throws {
        let page = try XCTUnwrap(URL(string: "https://self-signed.badssl.com/"))
        let tls = PageError.classify(
            domain: NSURLErrorDomain,
            code: NSURLErrorServerCertificateUntrusted,
            localizedDescription: "Untrusted certificate",
            destination: page
        )
        let tlsWithHistory = PageErrorActions.resolve(error: tls, canRetry: true, canGoBack: true, hasReadingList: false)
        XCTAssertEqual(tlsWithHistory, PageErrorActions(primary: .goBack, secondary: [.retry, .editAddress]))

        let tlsFreshTab = PageErrorActions.resolve(error: tls, canRetry: true, canGoBack: false, hasReadingList: false)
        XCTAssertEqual(tlsFreshTab, PageErrorActions(primary: .closeTab, secondary: [.retry, .editAddress]))
        XCTAssertEqual(PageErrorActionKind.closeTab.feedback, .actionOwned)

        let offline = PageError.classify(
            domain: NSURLErrorDomain,
            code: NSURLErrorNotConnectedToInternet,
            localizedDescription: "Offline",
            destination: page
        )
        let offlineWithList = PageErrorActions.resolve(error: offline, canRetry: true, canGoBack: true, hasReadingList: true)
        XCTAssertEqual(offlineWithList, PageErrorActions(primary: .retry, secondary: [.readingList, .editAddress, .goBack]))

        let badURL = PageError.classify(
            domain: NSURLErrorDomain,
            code: NSURLErrorBadURL,
            localizedDescription: "Bad URL",
            destination: nil,
            addressInput: nil
        )
        let nonSearchableDNS = PageErrorActions.resolve(error: badURL, canRetry: false, canGoBack: false, hasReadingList: false)
        XCTAssertEqual(nonSearchableDNS, PageErrorActions(primary: .editAddress, secondary: []))

        let blockedPort = PageError.classify(
            domain: "WebKitErrorDomain",
            code: 103,
            localizedDescription: "Restricted port",
            destination: URL(string: "http://example.com:25/")
        )
        let blockedActions = PageErrorActions.resolve(error: blockedPort, canRetry: false, canGoBack: true, hasReadingList: false)
        XCTAssertEqual(blockedActions, PageErrorActions(primary: .editAddress, secondary: [.goBack]))
    }

    /// The sRGB bytes a window of `size` shows for `view`, four to a pixel at two pixels a point.
    private func pixels(showing view: some View, size: CGSize, style: UIUserInterfaceStyle) throws -> [UInt8] {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.overrideUserInterfaceStyle = style
        window.rootViewController = UIHostingController(rootView: view.ignoresSafeArea())
        window.frame = CGRect(origin: .zero, size: size)
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        window.layoutIfNeeded()
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        let picture = try XCTUnwrap(UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }.cgImage)
        return try pixels(in: picture)
    }

    private func pixels(in picture: CGImage) throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: picture.width * picture.height * 4)
        let context = try XCTUnwrap(CGContext(data: &bytes, width: picture.width, height: picture.height,
                                              bitsPerComponent: 8, bytesPerRow: picture.width * 4,
                                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(picture, in: CGRect(x: 0, y: 0, width: picture.width, height: picture.height))
        return bytes
    }

    func testErrorPagesTakeThePanesThemeAndCertificateWarningsStayAmber() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let page = try XCTUnwrap(URL(string: "https://failed.example/"))

        func failedTab(_ code: URLError.Code?) throws -> BrowserTab {
            let tab = BrowserTab(url: page, websiteDataStore: .nonPersistent()).hosted()
            let view = tab.displayWebView()
            if let code {
                let attempt = try XCTUnwrap(view.loadHTMLString("", baseURL: nil))
                tab.webView(view, didStartProvisionalNavigation: attempt)
                tab.webView(view, didFailProvisionalNavigation: attempt,
                            withError: URLError(code, userInfo: [NSURLErrorFailingURLErrorKey: page]))
            } else {
                tab.webViewWebContentProcessDidTerminate(view)
            }
            return tab
        }
        /// How many of the page's pixels show `colour`.
        func count(_ colour: UIColor, on tab: BrowserTab, in theme: XenonTheme) throws -> Int {
            var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0
            colour.resolvedColor(with: UITraitCollection(userInterfaceStyle: .light))
                .getRed(&red, green: &green, blue: &blue, alpha: nil)
            let wanted = [red, green, blue]
            let bytes = try pixels(showing: PageErrorView(tab: tab, error: XCTUnwrap(tab.pageError)).browserPalette(theme)
                .environment(browser).defaultAppStorage(fixture.defaults),
                size: CGSize(width: 390, height: 700), style: .light)
            return stride(from: 0, to: bytes.count, by: 4).count { start in
                (0..<3).allSatisfy { abs(CGFloat(bytes[start + $0]) - wanted[$0] * 255) <= 4 }
            }
        }

        for (kind, code, theme) in [(PageErrorKind.offline, URLError.Code.notConnectedToInternet, XenonTheme.aurora),
                                    (.notFound, .cannotFindHost, .privateDefault), (.crashed, nil, .aurora)] {
            let tab = try failedTab(code)
            XCTAssertEqual(tab.pageError?.kind, kind)
            XCTAssertGreaterThan(try count(UIColor(theme.tint), on: tab, in: theme), 200,
                                 "The \(kind) page's main action must take the pane's theme")
        }
        let warning = try failedTab(.serverCertificateUntrusted)
        XCTAssertEqual(warning.pageError?.kind, .certificate)
        let amber = UIColor(red: 0.96, green: 0.62, blue: 0.04, alpha: 1)
        XCTAssertGreaterThan(try count(amber, on: warning, in: .privateDefault), 50,
                             "A certificate warning must stay amber in a private tab")
    }

    private func luminance(_ rgb: SIMD3<Double>) -> Double {
        [0.2126, 0.7152, 0.0722].enumerated().reduce(0) { sum, channel in
            let value = rgb[channel.offset]
            return sum + channel.element * (value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4))
        }
    }

    private var themes: [(String, XenonTheme)] {
        XenonTheme.Collection.allCases.map { ($0.rawValue, $0.palette) }
            + [("Private", .privateDefault), ("Private Christmas", .privateChristmas)]
    }

    private func checkContrast(_ foreground: (XenonTheme) -> Color, over background: (XenonTheme) -> [Color],
                               file: StaticString = #filePath, line: UInt = #line) {
        for (name, theme) in themes {
            for scheme in [ColorScheme.light, .dark] {
                var environment = EnvironmentValues()
                environment.colorScheme = scheme
                func rendered(_ color: Color, over base: SIMD3<Double>) -> SIMD3<Double> {
                    let c = color.resolve(in: environment)
                    let rgb = SIMD3(Double(c.red), Double(c.green), Double(c.blue))
                    return base + (rgb - base) * Double(c.opacity)
                }
                let surface = background(theme).reduce(SIMD3<Double>.zero) { rendered($1, over: $0) }
                let ink = rendered(foreground(theme), over: surface)
                let a = luminance(ink), b = luminance(surface)
                XCTAssertGreaterThanOrEqual((max(a, b) + 0.05) / (min(a, b) + 0.05), 4.5,
                                            "\(name) \(scheme)", file: file, line: line)
            }
        }
    }

    func testProfileDetailContrast() {
        checkContrast(\.detailInk) { [$0.paper] }
    }

    func testFeedbackSuccessContrast() {
        checkContrast(\.success) { [$0.paper] }
        checkContrast(\.success) { [$0.mist] }
        checkContrast(\.success) { [$0.paper, $0.panel, $0.success.statusBadgeBackground] }
        checkContrast(\.success) { [$0.mist, $0.panel, $0.success.statusBadgeBackground] }
    }

    func testWhiteGlyphBackgrounds() throws {
        // Sample the rendered stops and both edges of each tile away from the white minus.
        for (name, theme) in themes {
            let strip = HStack(spacing: 0) {
                Rectangle().fill(theme.badgeGradient(isPrivate: false)).frame(width: 31)
                Rectangle().fill(theme.badgeGradient(isPrivate: true)).frame(width: 31)
                XenonTheme.glyph("minus", color: theme.primary, styled: true)
                XenonTheme.glyph("minus", color: theme.secondary, styled: true)
                XenonTheme.glyph("minus", color: theme.tertiary, styled: true)
                XenonTheme.glyph("minus", color: .orange, styled: true)
            }
            for style in [ColorScheme.light, .dark] {
                let renderer = ImageRenderer(content: strip.frame(width: 186, height: 31).environment(\.colorScheme, style))
                renderer.scale = 2
                let image = try XCTUnwrap(renderer.cgImage)
                let bytes = try pixels(in: image)
                for tile in 0..<6 {
                    for offset in [2, 28] {
                        let x = tile * 31 + (tile < 2 ? offset : 15)
                        let start = (offset * image.width + x) * 2 * 4
                        let color = SIMD3(bytes[start..<start + 3].map(Double.init)) / 255
                        XCTAssertEqual(bytes[start + 3], 255)
                        XCTAssertGreaterThanOrEqual(1.05 / (luminance(color) + 0.05), 4.5,
                                                    "\(name) \(style) tile \(tile) at \(offset)")
                    }
                }
            }
        }
    }

    func testDisplayPreferencesFollowBothPalettes() {
        var values = EnvironmentValues()
        values.browserTheme = .gold
        values.privateBrowserTheme = .privateDefault
        for palette in [\EnvironmentValues.browserTheme, \.privateBrowserTheme] {
            for reduced in [false, true] {
                for increased in [false, true] {
                    values._accessibilityReduceTransparency = reduced
                    values._colorSchemeContrast = increased ? .increased : .standard
                    let theme = values[keyPath: palette]
                    let surface = theme.panel.resolve(in: values)
                    let detail = theme.detailInk.resolve(in: values)
                    let line = theme.border(0.12).resolve(in: values)
                    XCTAssertEqual(surface.opacity == 1, reduced)
                    XCTAssertEqual(detail.opacity == 1, increased)
                    XCTAssertEqual(line.opacity >= 0.5, increased)
                }
            }
        }
    }

    func testIonDriftObstaclesStandOutInEveryTheme() throws {
        var game = IonDriftGame()
        game.start(width: 320)
        game.gates = [.init(x: 200, top: 70, gap: 78)]
        game.photons = []
        for (name, theme) in themes {
            for scheme in [ColorScheme.light, .dark] {
                let bytes = try pixels(showing: IonDriftStageCanvas(kind: .offline, date: .distantPast, game: game,
                                                                    isLight: scheme == .light, reduceMotion: true)
                    .background { StartGround() }.browserPalette(theme),
                    size: CGSize(width: 320, height: 232), style: scheme == .light ? .light : .dark)
                func shown(x: Int, y: Int) -> Double {
                    let start = (y * 2 * 640 + x * 2) * 4
                    return luminance(SIMD3(bytes[start..<start + 3].map(Double.init)) / 255)
                }
                // The gate's left edge, and the opening below it that the Spark flies through.
                let edge = shown(x: 200, y: 40), opening = shown(x: 200, y: 110)
                let contrast = (max(edge, opening) + 0.05) / (min(edge, opening) + 0.05)
                XCTAssertGreaterThanOrEqual(contrast, 3, "\(name) \(scheme): a gate must stand out from its opening")
            }
        }
    }

    private let snowBounds = CGSize(width: 320, height: 600)
    private let gravity = CGVector(dx: 0, dy: 1)

    func testSnowFallsAndSettlesOnlyWhileThePaneShowsItsStartPage() throws {
        for reduced in [false, true] {
            try checkSnowRemoval(reduced: reduced)
        }
    }

    private func checkSnowRemoval(reduced: Bool) throws {
        let tab = BrowserTab(websiteDataStore: .nonPersistent()).hosted()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let motion = SnowMotion()
        window.rootViewController = UIHostingController(rootView:
            SnowSurface(radius: 22).frame(width: 200, height: 44).environment(\.snowPane, tab.id)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .winterWeather(panes: [(tab, CGRect(origin: .zero, size: snowBounds))], orientation: .portrait,
                               visible: true, exposed: true)
                .environment(\.snowpack, motion)
                .environment(\.snowRunning, true)
                .environment(\._accessibilityReduceMotion, reduced))
        window.frame = CGRect(origin: .zero, size: snowBounds)
        window.isHidden = false
        defer { window.isHidden = true }
        func views(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap(views) }
        func settled() throws -> (fields: Int, control: SnowSurface.Layer) {
            // Layout applies the pending SwiftUI update, adding or dismantling the field before it is counted.
            window.rootViewController?.view.setNeedsLayout()
            window.layoutIfNeeded()
            let all = views(window)
            return (all.filter { String(reflecting: type(of: $0)).hasSuffix("SnowField.Field") }.count,
                    try XCTUnwrap(all.compactMap { $0 as? SnowSurface.Layer }.first))
        }

        var start = try settled()
        XCTAssertEqual(start.fields, 1, "The start page must have its snow")
        start.control.flakes.path = CGPath(rect: CGRect(x: 10, y: 0, width: 20, height: 2), transform: nil)

        tab.url = try XCTUnwrap(URL(string: "https://example.com/"))
        let website = try settled()
        XCTAssertEqual(website.fields, 0, "No snow may fall over a website")
        XCTAssertNil(website.control.flakes.path, "Snow settled on a control must melt once a website opens")

        XCTAssertEqual(website.control.flakes.animation(forKey: kCATransition) != nil, !reduced,
                       "Only animate the removal of settled snow when motion is enabled")

        tab.url = nil
        start = try settled()
        XCTAssertEqual(start.fields, 1, "Returning to the start page must bring the snow back")
    }

    /// Christmas start pages in a window, with a stand-in for the motion sensor, which a simulator doesn't have.
    private func snowStage(_ panes: [BrowserTab]) throws -> SnowStage {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let fixture = try BrowserFixture()
        fixture.defaults.set(Snowfall.Amount.heavy.rawValue, forKey: Snowfall.Amount.key)
        let stage = SnowStage(panes: panes, defaults: fixture.defaults)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: SnowStage.Window(stage: stage))
        window.frame = CGRect(origin: .zero, size: snowBounds)
        window.isHidden = false
        addTeardownBlock { @MainActor in
            window.isHidden = true
            window.rootViewController = nil
            fixture.remove()
        }
        stage.window = window
        return stage
    }

    private func wait(for state: String, file: StaticString = #filePath, line: UInt = #line,
                      _ condition: @MainActor () -> Bool) async {
        let ceiling = ContinuousClock.now.advanced(by: .seconds(15))
        while !condition() {
            guard ContinuousClock.now < ceiling else {
                return XCTFail("Not within 15 s: \(state)", file: file, line: line)
            }
            await ScreenRefreshes.wait(1)
        }
    }

    func testTheMotionSensorRunsOnlyWhileAStartPageShowsItsSnow() async throws {
        let start = BrowserTab(websiteDataStore: .nonPersistent()).hosted(), site = BrowserTab(websiteDataStore: .nonPersistent()).hosted()
        site.url = try XCTUnwrap(URL(string: "https://example.com/"))
        let stage = try snowStage([start])
        await wait(for: "the sensor runs on the start page") { stage.sensors == 1 }
        stage.panes = [site]
        await wait(for: "the sensor stops behind a website") { stage.sensors == 0 }
        stage.panes = [site, start]
        await wait(for: "the sensor runs with a start page beside a website") { stage.sensors == 1 }
        stage.isCovered = true
        await wait(for: "snow falls behind the tab overview") { stage.backdrop?.isEmpty == false }
        await wait(for: "the sensor stops under the tab overview") { stage.sensors == 0 }
        stage.isCovered = false
        await wait(for: "the sensor runs again once the tab overview closes") { stage.sensors == 1 }
        start.url = site.url
        await wait(for: "the sensor stops when the start page opens a website") { stage.sensors == 0 }
    }

    func testMovementSnowReduceMotionAndTheBackgroundEachStopTheMotionSensor() async throws {
        let stage = try snowStage([BrowserTab(websiteDataStore: .nonPersistent()).hosted()])
        let defaults = stage.defaults
        let switches: [(name: String, off: () -> Void, on: () -> Void)] = [
            ("movement", { defaults.set(false, forKey: Snowfall.Amount.movementKey) },
             { defaults.set(true, forKey: Snowfall.Amount.movementKey) }),
            ("snow", { defaults.set(Snowfall.Amount.off.rawValue, forKey: Snowfall.Amount.key) },
             { defaults.set(Snowfall.Amount.heavy.rawValue, forKey: Snowfall.Amount.key) }),
            ("Reduce Motion", { stage.reducesMotion = true }, { stage.reducesMotion = false }),
            ("the background", { stage.phase = .background }, { stage.phase = .active })
        ]
        await wait(for: "the sensor runs on the start page") { stage.sensors == 1 }
        for (name, off, on) in switches {
            off()
            await wait(for: "\(name) stops the sensor") { stage.sensors == 0 }
            on()
            await wait(for: "the sensor runs again after \(name)") { stage.sensors == 1 }
        }
    }

    func testSettledSnowHoldsStillWhileCoveredAndIsThereOnReturn() async throws {
        let start = BrowserTab(websiteDataStore: .nonPersistent()).hosted(), site = BrowserTab(websiteDataStore: .nonPersistent()).hosted()
        site.url = try XCTUnwrap(URL(string: "https://example.com/"))
        let stage = try snowStage([start])
        await wait(for: "snow settles") { stage.settled > 30 }

        stage.isCovered = true
        // The first refresh draws the cover. Heavy snow would change the drift within the others.
        await ScreenRefreshes.wait(3)
        let covered = stage.drift
        await ScreenRefreshes.wait(60)
        XCTAssertEqual(stage.drift, covered, "Snow must not fall while nobody can see it")
        stage.isCovered = false
        await wait(for: "snow falls again") { stage.drift != covered }

        let before = stage.settled
        stage.panes = [site]
        await wait(for: "the start page leaves") { stage.settled == 0 }
        stage.panes = [start]
        await wait(for: "the snow returns") { stage.settled > 0 }
        XCTAssertGreaterThan(stage.settled, before * 3 / 4, "Settled snow must still be there on return")
    }

    func testFrostRequiresSustainedSnowAndThawsBeforeAnotherBuildUp() {
        var frost = Snowpack.Frost()
        frost.advance(seconds: 300, amount: .heavy, settled: 0, shaken: false)
        frost.advance(seconds: 40, amount: .heavy, settled: 50, shaken: false)
        XCTAssertEqual(frost.coverage, 0)
        frost.advance(seconds: 30, amount: .heavy, settled: 50, shaken: false)
        let firstIce = frost.coverage
        XCTAssertGreaterThan(firstIce, 0)
        frost.advance(seconds: 30, amount: .heavy, settled: 50, shaken: false)
        let peak = frost.coverage
        XCTAssertGreaterThan(peak, firstIce)
        frost.advance(seconds: 0.5, amount: .heavy, settled: 0, shaken: true)
        XCTAssertLessThan(frost.coverage, peak)
        XCTAssertGreaterThan(frost.coverage, 0)
        frost.advance(seconds: 1, amount: .heavy, settled: 50, shaken: false)
        frost.advance(seconds: 40, amount: .heavy, settled: 50, shaken: false)
        XCTAssertEqual(frost.coverage, 0)
    }

    func testSnowStartsAboveThePageAndRespectsTheSelectedAmount() {
        let counts = Snowfall.Amount.allCases.map { amount in
            var snow = Snowpack()
            snow.precipitate(width: 390, top: -54, amount: amount, seconds: 1)
            XCTAssertTrue(snow.flakes.allSatisfy { $0.y < -54 })
            return snow.flakes.count
        }
        XCTAssertEqual(counts.first, 0)
        XCTAssertTrue(zip(counts, counts.dropFirst()).allSatisfy { $0 < $1 })
    }

    func testFallingSnowCoversOneOrTwoPixelsAtEachScreenScale() {
        for scale: CGFloat in [2, 3] {
            for (depth, pixels): (CGFloat, CGFloat) in [(0, 1), (1, 2)] {
                let flake = Snowpack.speck(x: 10.4, y: 21.8, depth: depth, scale: scale)
                let covered = flake.applying(CGAffineTransform(scaleX: scale, y: scale)).integral
                XCTAssertEqual(covered.size, CGSize(width: pixels, height: pixels))
            }
        }
    }

    func testSnowOnlyPilesWhereFlakesActuallyLandOnTheRoundRail() {
        let rail = Snowpack.Ledge(id: UUID(), frame: CGRect(x: 100, y: 100, width: 48, height: 220), radius: 24)
        var snow = Snowpack()
        for x in [124.0, 124, 112, 98] { snow.drop(.init(x: x, y: 80)) }
        for _ in 0..<18 { snow.step(seconds: 1.0 / 30, size: snowBounds, ledges: [rail], force: gravity) }
        let pile = snow.flakes.filter { $0.support == rail.id }
        guard pile.count == 3 else { return XCTFail("Expected three landings, got \(pile.count)") }
        XCTAssertLessThan(pile[1].y, pile[0].y)
        // The two bottom grains drift before landing. Their lower edges must touch the 24 pt arc.
        for flake in [pile[0], pile[2]] {
            let distance = hypot(flake.x - rail.frame.midX, flake.y + 1 / snow.scale - 124)
            XCTAssertEqual(distance, 24, accuracy: 0.01)
        }
        XCTAssertTrue(snow.flakes.contains { $0.support == nil && $0.y > rail.frame.minY })
    }

    func testLiftedSnowCanLandBackOnTheSameSurface() {
        let bar = Snowpack.Ledge(id: UUID(), frame: CGRect(x: 20, y: 220, width: 280, height: 48), radius: 24)
        var snow = Snowpack()
        snow.drop(.init(x: 160, y: 210))
        func advance(_ force: CGVector, frames: Int) {
            for _ in 0..<frames { snow.step(seconds: 1.0 / 30, size: snowBounds, ledges: [bar], force: force) }
        }
        advance(gravity, frames: 10)
        XCTAssertEqual(snow.flakes.first?.support, bar.id)
        advance(CGVector(dx: 0, dy: -2.6), frames: 2)
        XCTAssertTrue(snow.flakes.contains { $0.support == nil && $0.y < 215 })
        advance(gravity, frames: 28)
        XCTAssertEqual(snow.flakes.first?.support, bar.id)
    }

    func testOverflowAndTiltStayAboveTheControlUntilClearOfItsEdge() {
        let bar = Snowpack.Ledge(id: UUID(), frame: CGRect(x: 30, y: 150, width: 260, height: 48), radius: 24)
        var snow = Snowpack()
        for _ in 0..<9 { snow.drop(.init(x: 135, y: 142)) }
        for frame in 0..<30 {
            let force = frame < 9 ? gravity : CGVector(dx: 0.82, dy: 0.6)
            snow.step(seconds: 1.0 / 30, size: snowBounds, ledges: [bar], force: force)
            XCTAssertFalse(snow.flakes.contains { bar.frame.contains(CGPoint(x: $0.x, y: $0.y)) })
        }
        XCTAssertEqual(snow.flakes.count, 9)
        XCTAssertTrue(snow.flakes.contains { $0.x > 160 })
    }

    func testMovingTheRailLeavesSnowToFallOntoAnotherControl() {
        var rail = Snowpack.Ledge(id: UUID(), frame: CGRect(x: 100, y: 100, width: 48, height: 220), radius: 24, draggable: true)
        let bar = Snowpack.Ledge(id: UUID(), frame: CGRect(x: 10, y: 420, width: 300, height: 44), radius: 22)
        var snow = Snowpack()
        snow.drop(.init(x: 124, y: 90))
        for _ in 0..<9 { snow.step(seconds: 1.0 / 30, size: snowBounds, ledges: [rail, bar], force: gravity) }
        XCTAssertEqual(snow.flakes.first?.support, rail.id)
        rail.frame = rail.frame.offsetBy(dx: 60, dy: -15)
        snow.step(seconds: 1.0 / 30, size: snowBounds, ledges: [rail, bar], force: gravity)
        XCTAssertNil(snow.flakes.first?.support)
        for _ in 0..<60 { snow.step(seconds: 1.0 / 30, size: snowBounds, ledges: [rail, bar], force: gravity) }
        XCTAssertEqual(snow.flakes.count, 1)
        XCTAssertEqual(snow.flakes.first?.support, bar.id)
    }

    func testSnowPausesWithoutLosingItsOwnerWhenTheSceneIsInterrupted() {
        let snow = SnowMotion()
        for phase in [SwiftUI.ScenePhase.inactive, .background] {
            let paused = snow.playback(enabled: true, phase: phase)
            XCTAssertTrue(paused.owner === snow)
            XCTAssertFalse(paused.running)
        }
        let resumed = snow.playback(enabled: true, phase: .active)
        XCTAssertTrue(resumed.owner === snow)
        XCTAssertTrue(resumed.running)
        XCTAssertNil(snow.playback(enabled: false, phase: .active).owner)
    }

    func testViewAlignedGravityStaysVerticalOnBothLandscapeDisplays() {
        let tilted = CGVector(dx: 0.2, dy: 0.95)
        for orientation in [UIInterfaceOrientation.landscapeLeft, .landscapeRight] {
            XCTAssertEqual(SnowMotion.project(gravity, orientation: orientation, viewRelative: true), gravity)
            XCTAssertEqual(SnowMotion.project(tilted, orientation: orientation, viewRelative: true), tilted)
        }
        // Older systems report gravity in the original device axes.
        XCTAssertEqual(SnowMotion.project(CGVector(dx: 1, dy: 0), orientation: .landscapeLeft,
                                          viewRelative: false), gravity)
        XCTAssertEqual(SnowMotion.project(CGVector(dx: -1, dy: 0), orientation: .landscapeRight,
                                          viewRelative: false), gravity)
    }

    func testDepositsStayInRowCoordinatesThroughoutScrollAndBounce() throws {
        var row = Snowpack.Ledge(id: UUID(), frame: CGRect(x: 10, y: 240, width: 280, height: 80), radius: 22)
        var snow = Snowpack()
        for x in [42.0, 150, 245] { snow.drop(.init(x: x, y: 235)) }
        for _ in 0..<5 { snow.step(seconds: 1.0 / 30, size: snowBounds, ledges: [row], force: gravity) }
        let ridge = try XCTUnwrap(snow.snowline(on: row, at: 0))
        XCTAssertTrue(ridge.contains(CGPoint(x: 141, y: -0.25)))
        for y: CGFloat in [203, 130, 82, 138, 240, 268, 240] {
            row.frame.origin.y = y
            snow.step(seconds: 1.0 / 30, size: snowBounds, ledges: [row], force: gravity)
            XCTAssertEqual(snow.snowline(on: row, at: 0), ridge)
        }
    }

    func testScrollingUpCollectsCrossedFlakesWithoutThrowingOrCarryingAirborneSnow() {
        var row = Snowpack.Ledge(id: UUID(), frame: CGRect(x: 100, y: 180, width: 90, height: 60), radius: 14)
        var snow = Snowpack()
        snow.drop(.init(x: 120, y: 176))
        for _ in 0..<4 { snow.step(seconds: 1.0 / 30, size: snowBounds, ledges: [row], force: gravity) }
        XCTAssertEqual(snow.flakes.first?.support, row.id)
        snow.drop(.init(x: 144, y: 145))
        snow.drop(.init(x: 35, y: 145))
        row.frame = row.frame.offsetBy(dx: 0, dy: -80)
        snow.step(seconds: 1.0 / 30, size: snowBounds, ledges: [row], force: gravity)
        XCTAssertEqual(snow.flakes.filter { $0.support == row.id && $0.y < 100 }.count, 2)
        XCTAssertTrue(snow.flakes.contains { $0.support == nil && $0.y > 145 && $0.y < 149 })
    }

    func testSmallTiltsLeaveDepositsInPlaceAndStrongerTiltsReleasePatches() {
        let shelf = Snowpack.Ledge(id: UUID(), frame: CGRect(x: 20, y: 150, width: 280, height: 52), radius: 14)
        var snow = Snowpack()
        for x in stride(from: 38.0, through: 282.0, by: 4) { snow.drop(.init(x: x, y: 130)) }
        func advance(_ x: Double) {
            for _ in 0..<24 {
                snow.step(seconds: 1.0 / 30, size: snowBounds, ledges: [shelf], force: CGVector(dx: x, dy: 0.9))
            }
        }
        advance(0)
        let positions = snow.flakes.map(\.x)
        advance(0.23)
        XCTAssertEqual(snow.flakes.map(\.x), positions, "Gentle movement should not wash deposits sideways")
        advance(0.5)
        let remaining = snow.flakes.filter { $0.support == shelf.id }.count
        XCTAssertGreaterThan(remaining, 0)
        XCTAssertLessThan(remaining, positions.count)
    }

    func testPackedMiddleHoldsTogetherAndStopsWhenThePhoneLevels() throws {
        // The middle of a Recently Closed row is a long way from either curved end.
        let row = Snowpack.Ledge(id: UUID(), frame: CGRect(x: 20, y: 200, width: 280, height: 80), radius: 20)
        var snow = Snowpack()
        for x in stride(from: 153.0, through: 157.0, by: 2) {
            for _ in 0..<3 { snow.drop(.init(x: x, y: 192)) }
        }
        func move(_ x: Double, frames: Int) {
            for _ in 0..<frames {
                snow.step(seconds: 1.0 / 30, size: snowBounds, ledges: [row], force: CGVector(dx: x, dy: 0.85))
            }
        }
        move(0, frames: 10)
        let start = try XCTUnwrap(snow.flakes.first).x
        move(0.82, frames: 10)
        let center = try XCTUnwrap(snow.flakes.first)
        XCTAssertGreaterThan(center.x, start + 3)
        let ridge = try XCTUnwrap(snow.snowline(on: row, at: 0))
        XCTAssertTrue(ridge.contains(CGPoint(x: center.x - row.frame.minX, y: -1)))
        move(0, frames: 12)
        let rest = snow.flakes.map(\.x)
        move(0, frames: 12)
        XCTAssertEqual(snow.flakes.map(\.x), rest)
    }

    func testNewSnowCompactsInsteadOfDrainingAcrossALevelShelf() {
        let row = Snowpack.Ledge(id: UUID(), frame: CGRect(x: 10, y: 200, width: 300, height: 80), radius: 18)
        var snow = Snowpack()
        for _ in 0..<24 { snow.drop(.init(x: 160, y: 190)) }
        for _ in 0..<30 { snow.step(seconds: 1.0 / 30, size: snowBounds, ledges: [row], force: gravity) }
        XCTAssertFalse(snow.flakes.isEmpty)
        XCTAssertTrue(snow.flakes.allSatisfy { $0.support == row.id && !$0.loose && abs($0.x - 160) < 5 })
    }

    func testSustainedTiltSlidesSnowOffWithoutAShake() {
        let tile = Snowpack.Ledge(id: UUID(), frame: CGRect(x: 100, y: 100, width: 60, height: 60), radius: 14)
        var snow = Snowpack()
        snow.drop(.init(x: 130, y: 90))
        for _ in 0..<10 { snow.step(seconds: 1.0 / 30, size: snowBounds, ledges: [tile], force: gravity) }
        XCTAssertEqual(snow.flakes.first?.support, tile.id)
        for _ in 0..<32 {
            snow.step(seconds: 1.0 / 30, size: snowBounds, ledges: [tile], force: CGVector(dx: -0.55, dy: 0.84))
        }
        guard let sliding = snow.flakes.first else { return XCTFail("Snow disappeared instead of sliding") }
        XCTAssertNil(sliding.support)
        XCTAssertLessThan(sliding.x, tile.frame.minX)
        XCTAssertGreaterThan(sliding.y, tile.frame.minY)
    }

    func testGoldArtworkKeepsCircularRingsCenteredOnTheMark() {
        // Intrinsic GoldSky dimensions and the center of its concentric paths, in pixels.
        let center = CGPoint(x: 1150, y: 335.8)
        for (width, height, markY, side): (CGFloat, CGFloat, CGFloat, CGFloat) in [
            (466, 294, 136, 80), (1180, 244, 86, 80), (750, 212, 74, 80),
            (180, 91, 45.5, 48), (31, 31, 15.5, 17)
        ] {
            let size = CGSize(width: width, height: height)
            let frame = XenonTheme.gold.horizonFrame(in: size, markSize: side, centerY: markY)
            let scale = frame.width / 2300
            XCTAssertEqual(frame.height, 860 * scale, accuracy: 0.01, "Gold rings must stay round")
            XCTAssertEqual(frame.minX + center.x * scale, width / 2, accuracy: 0.01)
            XCTAssertEqual(frame.minY + center.y * scale, markY, accuracy: 0.01)
            XCTAssertLessThanOrEqual(frame.minY, 0.01)
            XCTAssertGreaterThanOrEqual(frame.maxY, height - 0.01)
        }
    }

    func testEachThemeBundlesDayAndNightArtwork() throws {
        for piece in ["Frost", "Sleigh", "Santa", "Reindeer", "Grinch", "Max", "Jack", "Zero"] {
            XCTAssertNotNil(UIImage(named: "Christmas" + piece, in: .main, compatibleWith: nil), piece)
        }
        let names = XenonTheme.Collection.allCases.flatMap { [$0.rawValue + "Sky", $0.rawValue + "Waves"] }
        for name in names + ["ChristmasTown"] {
            func artwork(_ appearance: UIUserInterfaceStyle) throws -> CGImage {
                let traits = UITraitCollection(userInterfaceStyle: appearance)
                return try XCTUnwrap(UIImage(named: name, in: .main, compatibleWith: traits)?.cgImage, name)
            }
            let day = try artwork(.light)
            let night = try artwork(.dark)
            XCTAssertFalse(day === night, "\(name) needs a distinct dark appearance")
        }
    }

    func testPrideIsAvailableWithoutAnyPurchases() {
        XCTAssertTrue(choices(SupportStore()).contains("PrideIcon"), "Pride must be available before any purchase")
    }

    func testAnIconIdentifierAloneDoesNotIdentifyAnInstalledAlternate() throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let store = SupportStore(defaults: fixture.defaults)
        // Only a primary entry has a different system name (nil). Its catalog
        // identifier cannot be an installed alternate, even after access changes.
        let icon = AppIconEntry(id: "Main", title: "Main", primary: true)
        var restricted = AppIconCategory(id: "paid", title: "Paid", icons: [icon])
        restricted.requirement = .supporter
        let free = AppIconEntry(id: "Sun", title: "Sun")
        let catalog = AppIconCatalog(categories: [.init(id: "free", title: "Free", icons: [free]), restricted])
        XCTAssertNil(store.access.fallback(for: icon.id, in: catalog, saved: free.id))
    }

    func testStartingTwiceKeepsOneSetOfStoreKitListeners() async throws {
        _ = try session()
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let store = SupportStore(defaults: fixture.defaults)
        store.start()
        let first = store.listeners
        store.start()
        XCTAssertEqual(first.count, 3)
        XCTAssertEqual(store.listeners, first)
        let tasks = Set(first + store.listeners)
        for task in tasks { task.cancel() }
        for task in tasks { await task.value }
    }

    func testFailedIconChangeStillRetiresAnUnavailableIcon() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let app = IconHost(showing: "AuroraIcon", refusing: "PrideIcon")
        let store = SupportStore(defaults: fixture.defaults, application: { app })
        let catalog = AppIconCatalog.bundled
        let pride = try XCTUnwrap(catalog.icons.first { $0.id == "PrideIcon" })
        do {
            try await store.choose(pride, from: catalog)
            XCTFail("The failed selection must still be reported")
        } catch let error as CocoaError {
            XCTAssertEqual(error.code, .userCancelled)
        }
        XCTAssertNil(app.alternateIconName, "The unavailable icon must fall back to the primary icon")
    }

    private func subscribe(in session: SKTestSession) async throws {
        _ = try await session.buyProduct(identifier: monthly)
        try await AppStore.sync()
    }

    func testAPaidIconReturnsOnceWhenItsSubscriptionIsActiveAgain() async throws {
        let session = try session()
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let app = IconHost(showing: "AuroraIcon")
        let store = SupportStore(defaults: fixture.defaults, application: { app })
        try await subscribe(in: session)
        await store.refresh()
        XCTAssertEqual(app.alternateIconName, "AuroraIcon")

        try session.expireSubscription(productIdentifier: monthly)
        try await AppStore.sync()
        await store.refresh()
        XCTAssertNil(app.alternateIconName, "A lapsed subscription must fall back to a free icon")

        let relaunched = SupportStore(defaults: fixture.defaults, application: { app })
        await relaunched.refresh()
        XCTAssertNil(app.alternateIconName, "A relaunch while lapsed must keep the free icon")
        XCTAssertEqual(app.changes, 1)

        try await subscribe(in: session)
        await relaunched.refresh()
        XCTAssertEqual(app.alternateIconName, "AuroraIcon", "The paid icon must return with its subscription")
        await relaunched.refresh()
        XCTAssertEqual(app.changes, 2, "Each return of access changes the icon once")
    }

    func testAnIconPickedDuringALapseReplacesThePaidOneForGood() async throws {
        let session = try session()
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let app = IconHost(showing: "AuroraIcon")
        let store = SupportStore(defaults: fixture.defaults, application: { app })
        let catalog = AppIconCatalog.bundled
        func pick(_ id: String?) async throws {
            try await store.choose(XCTUnwrap(catalog.icons.first { $0.alternateIconName == id }), from: catalog)
        }
        await store.refresh()
        XCTAssertNil(app.alternateIconName)
        try await pick("PrideIcon")
        try await subscribe(in: session)
        await store.refresh()
        XCTAssertEqual(app.alternateIconName, "PrideIcon", "The icon picked during the lapse must stay")

        // Leaving a paid icon for the free one used just before it looks the same as a lapse.
        try await pick(nil)
        try await pick("OrbitIcon")
        try await pick(nil)
        XCTAssertNil(app.alternateIconName)
        await store.refresh()
        XCTAssertNil(app.alternateIconName, "A picked icon must not give way to one replaced earlier")
    }

    func testAReturningIconWaitsForAnActiveAppAndSurvivesARefusal() async throws {
        let session = try session()
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let app = IconHost(showing: "AuroraIcon")
        let store = SupportStore(defaults: fixture.defaults, application: { app })
        await store.refresh()
        XCTAssertNil(app.alternateIconName)

        try await subscribe(in: session)
        app.applicationState = .background
        await store.refresh()
        XCTAssertNil(app.alternateIconName, "The icon must not change while Xenon is in the background")

        app.applicationState = .active
        app.refused = "AuroraIcon"
        await store.refresh()
        XCTAssertNil(app.alternateIconName)
        let returned = expectation(description: "The refused icon is tried again")
        app.changed = { returned.fulfill() }
        app.refused = nil
        await fulfillment(of: [returned], timeout: 15)
        XCTAssertEqual(app.alternateIconName, "AuroraIcon")
    }

    func testARememberedPurchaseOnlyChangesWhatIsDrawn() async throws {
        let session = try session()
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        func launch(showing icon: String? = nil) -> (SupportStore, IconHost) {
            let app = IconHost(showing: icon)
            return (SupportStore(defaults: fixture.defaults, application: { app }), app)
        }
        func drawn(_ store: SupportStore) -> [XenonTheme.Collection] {
            [.aurora, .alloy, .gold].map { XenonTheme.standard.background($0, support: store).collection }
        }
        _ = try await session.buyProduct(identifier: "dev.kil.xenon.tip.999")
        try await subscribe(in: session)
        await launch().0.refresh()

        let (held, app) = launch(showing: "PrideIcon")
        XCTAssertEqual(drawn(held), [.aurora, .alloy, .standard])
        XCTAssertEqual(themes(held), ["Default"], "Themes must stay locked in Settings until the check")
        XCTAssertTrue(choices(held).isDisjoint(with: ["AuroraIcon", "AlloyIcon"]))
        XCTAssertFalse(held.active)
        XCTAssertNil(held.accessUntil)
        XCTAssertEqual(held.highestTipTier, 0)
        XCTAssertNil(held.confirmed(.aurora), "The widget must keep waiting for the check")
        let aurora = try XCTUnwrap(AppIconCatalog.bundled.icons.first { $0.id == "AuroraIcon" })
        try await held.choose(aurora, from: .bundled)
        XCTAssertEqual(app.changes, 0)

        session.clearTransactions()
        try await AppStore.sync()
        await held.refresh()
        XCTAssertEqual(drawn(held), [.standard, .standard, .standard])
        XCTAssertEqual(drawn(launch().0), [.standard, .standard, .standard], "The check must replace what was remembered")
    }

    func testPrivateDefaultHasItsOwnColorsWithoutASubscription() {
        let store = SupportStore()
        let palette = store.privatePalette(matching: .standard, selection: .ember)
        XCTAssertEqual(palette.collection, .standard)
        XCTAssertNotEqual(palette.tint, XenonTheme.standard.tint)
        XCTAssertNotEqual(palette.paper, XenonTheme.standard.paper)

        let winter = store.privatePalette(matching: .christmas, selection: nil)
        XCTAssertEqual(winter.collection, .christmas)
        XCTAssertEqual(winter.landscapeAsset, "ChristmasTown")
        XCTAssertEqual(winter.tint, palette.tint)
        XCTAssertEqual(winter.paper, palette.paper)
        XCTAssertEqual(winter.background(.standard).collection, .christmas)
    }

    func testOnlyXenonDevCanPreviewSupporterThemes() async throws {
        let purchases = try session()
        XCTAssertTrue(purchases.allTransactions().isEmpty)
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let supporter = "xenon.dev.previewSupporter", tips = "xenon.dev.previewTips"
        let rewards: Set = ["Opal", "Alloy", "Gold", "Diamond"]
        XCTAssertFalse(SupportStore(defaults: fixture.defaults).active)
        fixture.defaults.set(true, forKey: supporter)
        let store = SupportStore(defaults: fixture.defaults)
        await store.loadTipIcons()
        #if XENON_DEV
        XCTAssertEqual(Bundle.main.bundleIdentifier, "dev.kil.xenon.dev")
        XCTAssertTrue(store.offers(.aurora), "The Xenon Dev preview must unlock subscription themes")
        XCTAssertEqual(store.privatePalette(matching: .standard, selection: .ember).collection, .ember)
        #else
        XCTAssertFalse(store.offers(.aurora), "A saved preview flag must have no effect in the regular app")
        #endif
        XCTAssertNil(store.accessUntil)
        XCTAssertEqual(store.highestTipTier, 0)
        XCTAssertTrue(themes(store).isDisjoint(with: rewards), "The Supporter preview must leave tip rewards locked")
        fixture.defaults.set(false, forKey: supporter)
        XCTAssertFalse(SupportStore(defaults: fixture.defaults).offers(.aurora))

        fixture.defaults.set(true, forKey: tips)
        let app = IconHost(showing: "DiamondIcon")
        let tipped = SupportStore(defaults: fixture.defaults, application: { app })
        #if XENON_DEV
        await tipIconsLoad(in: tipped)
        #endif
        try await tipped.restore()
        XCTAssertEqual(tipped.message, "No purchases to restore.", "A preview must never look like a purchase")
        XCTAssertFalse(tipped.active, "The tip preview must leave Supporter choices locked")
        #if XENON_DEV
        XCTAssertEqual(themes(tipped), rewards.union(["Default"]))
        XCTAssertEqual(Set(tipped.availableIcons(in: .bundled).tipIcons.map(\.title)), rewards)
        XCTAssertEqual(app.alternateIconName, "DiamondIcon", "Checking purchases must keep a previewed icon")
        let replaced = expectation(description: "The previewed icon is replaced")
        app.changed = { replaced.fulfill() }
        tipped.previewTips = false
        XCTAssertEqual(themes(tipped), ["Default"])
        await fulfillment(of: [replaced], timeout: 15)
        XCTAssertNil(app.alternateIconName, "Turning the preview off must restore a free icon")

        let locked = SupportStore(defaults: fixture.defaults)
        locked.previewTips = true
        await tipIconsLoad(in: locked)
        XCTAssertTrue(themes(locked).isSuperset(of: rewards), "Turning the preview on must unlock every tip theme")
        XCTAssertTrue(SupportStore(defaults: fixture.defaults).previewTips, "The switch must keep its setting")

        _ = try await purchases.buyProduct(identifier: "dev.kil.xenon.tip.4999")
        try await AppStore.sync()
        let earned = IconHost(showing: "DiamondIcon")
        let tipper = SupportStore(defaults: fixture.defaults, application: { earned })
        tipper.previewTips = false
        await tipper.refresh()
        XCTAssertEqual(themes(tipper), rewards.union(["Default"]))
        XCTAssertEqual(earned.alternateIconName, "DiamondIcon",
                       "Turning the preview off before StoreKit answers must keep a real tip's icon")
        #else
        await tipped.loadTipIcons()
        XCTAssertEqual(themes(tipped), ["Default"], "A saved preview flag must have no effect in the regular app")
        XCTAssertTrue(tipped.availableIcons(in: .bundled).tipIcons.isEmpty)
        XCTAssertNil(app.alternateIconName)
        #endif
    }

    #if XENON_DEV
    /// Waits for the icons the store loads by itself. Loading them here would hide a missing load.
    private func tipIconsLoad(in store: SupportStore) async {
        guard store.tipIcons.isEmpty else { return }
        let loaded = expectation(description: "The store loads its tip icons")
        withObservationTracking { _ = store.tipIcons } onChange: { loaded.fulfill() }
        await fulfillment(of: [loaded], timeout: 15)
    }
    #endif

    func testSubscriptionRestoresAndFallsBackAfterExpiration() async throws {
        let session = try session()
        let store = SupportStore()
        await store.load()
        XCTAssertEqual(store.plans.map { $0.price * 100 }, [299, 2999])
        let plan = try XCTUnwrap(store.plans.first { $0.id == monthly })
        await store.purchase(plan) { try await self.buy($0, in: session) }
        XCTAssertTrue(store.active, "A verified monthly purchase must unlock supporter choices")
        XCTAssertEqual(store.privatePalette(matching: .aurora, selection: nil).collection, .aurora)
        XCTAssertEqual(store.privatePalette(matching: .aurora, selection: .ember).collection, .ember)
        XCTAssertEqual(store.privatePalette(matching: .christmas, selection: .ember).collection, .ember)
        XCTAssertEqual(store.privatePalette(matching: .aurora, selection: .gold).collection, .aurora)
        XCTAssertEqual(themes(store), ["Default", "Aurora", "Ember", "Rewind", "Ripple", "Orbit"])
        XCTAssertTrue(store.availableIcons(in: .bundled).tipIcons.isEmpty)
        XCTAssertTrue(choices(store).isSuperset(of: ["PopIcon", "RippleIcon", "OrbitIcon"]))
        XCTAssertTrue(choices(store).isDisjoint(with: ["AlloyIcon", "OpalIcon"]))
        let restored = SupportStore()
        try await restored.restore()
        XCTAssertTrue(restored.active)
        try session.expireSubscription(productIdentifier: monthly)
        try await AppStore.sync()
        await restored.refresh()
        XCTAssertFalse(restored.active)
        XCTAssertEqual(themes(restored), ["Default"])
        XCTAssertEqual(restored.privatePalette(matching: .aurora, selection: .ember).collection, .standard)
        XCTAssertTrue(choices(restored).isDisjoint(with: ["PopIcon", "RippleIcon", "OrbitIcon"]))
    }

    /// A cold launch has no access until StoreKit answers. The widget must not flash Default in the meantime.
    func testTheWidgetKeepsAPaidThemeUntilStoreKitWithdrawsIt() async throws {
        _ = try session()
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let incoming = fixture.directory.appending(path: "Incoming", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: incoming, withIntermediateDirectories: true)
        _ = try SystemLibrary.publishWidget(in: incoming, bookmarks: [], reading: [], favorites: [],
                                            appearance: .init(theme: "Aurora", christmas: true))
        XenonTheme.Collection.aurora.apply(in: fixture.defaults, at: Date(timeIntervalSince1970: 0))
        let browser = fixture.launch(systemLibrary: SystemLibrary(incoming: { incoming }, reload: {}, searchIndex: { nil }))
        await browser.tabManager.finishRestoration()
        browser.library.keepShortcut(QuickLink(title: "Clinic", address: "https://clinic.example/"))
        await browser.profile.indexing?.value
        await browser.profile.widgetPainted()
        let launched = try BrowserEntry.widgetSnapshot(in: incoming)
        XCTAssertEqual(launched.appearance?.theme, "Aurora")
        XCTAssertEqual(launched.pages["favorite"]?.contains { $0.title == "Clinic" }, true)
        await browser.profile.support.refresh()
        await browser.profile.widgetPainted()
        let withdrawn = try BrowserEntry.widgetSnapshot(in: incoming)
        XCTAssertEqual(withdrawn.appearance?.theme, "Default")
        XCTAssertEqual(withdrawn.pages["favorite"]?.map(\.title), launched.pages["favorite"]?.map(\.title))
    }

    func testVerifiedPurchaseSurvivesCancellationOfThePresentingScene() async throws {
        let session = try session()
        let store = SupportStore()
        await store.load()
        let plan = try XCTUnwrap(store.plans.first { $0.id == monthly })
        let result = try await buy(plan, in: session)
        let delivery = Task {
            await store.purchase(plan) { _ in
                withUnsafeCurrentTask { $0?.cancel() }
                return result
            }
        }
        await delivery.value
        XCTAssertTrue(store.active, "A verified purchase must grant access before delivery returns")
    }

    func testBillingGraceKeepsSupporterAccess() async throws {
        let session = try session()
        let receipt = try await session.buyProduct(identifier: monthly)
        session.shouldEnterBillingRetryOnRenewal = true
        session.billingGracePeriodIsEnabled = true
        try session.forceRenewalOfSubscription(productIdentifier: monthly)
        try await AppStore.sync()
        let status = await receipt.subscriptionStatus
        let grace = try XCTUnwrap(status)
        XCTAssertEqual(grace.state, .inGracePeriod)
        let renewal = try grace.renewalInfo.payloadValue
        let deadline = try XCTUnwrap(renewal.gracePeriodExpirationDate)
        let store = SupportStore()
        await store.refresh()
        XCTAssertEqual(store.accessUntil, deadline, "Access must follow the verified grace deadline")
    }

    func testAnnualRefundRemovesAccess() async throws {
        let session = try session()
        let transaction = try await session.buyProduct(identifier: annual)
        let store = SupportStore()
        try await AppStore.sync()
        await store.refresh()
        XCTAssertTrue(store.active)
        try session.refundTransaction(identifier: UInt(transaction.id))
        try await AppStore.sync()
        await store.refresh()
        XCTAssertFalse(store.active)
    }

    func testUnverifiedPurchaseCannotGrantAccess() async throws {
        let session = try session()
        let store = SupportStore()
        await store.load()
        let product = try XCTUnwrap(store.plans.first { $0.id == monthly })
        let receipt = try await session.buyProduct(identifier: product.id)
        try await AppStore.sync()
        await store.purchase(product) { _ in .success(.unverified(receipt, .invalidSignature)) }
        XCTAssertFalse(store.active)
        XCTAssertEqual(store.message, "Couldn’t verify this purchase.")
    }

    func testSmallTipsCanBeRepeatedWithoutUnlockingIcons() async throws {
        let session = try session()
        let store = SupportStore()
        await store.load()
        XCTAssertEqual(store.tips.map { $0.price * 100 }, [199, 499, 999, 2499, 4999])
        let product = try XCTUnwrap(store.tips.first { $0.id == tip })
        for _ in 0..<3 { await store.purchase(product) { try await self.buy($0, in: session) } }
        XCTAssertEqual(themes(store), ["Default"])
        XCTAssertEqual(session.allTransactions().filter { $0.productIdentifier == tip }.count, 3)
        await store.refresh()
        XCTAssertFalse(store.active)
        XCTAssertTrue(choices(store).isDisjoint(with: ["AlloyIcon", "OpalIcon"]))
    }

    func testOneQualifyingTipRestoresOpalWithoutASubscription() async throws {
        let session = try session()
        let store = SupportStore()
        await store.load()
        let product = try XCTUnwrap(store.tips.first { $0.id == "dev.kil.xenon.tip.499" })
        await store.purchase(product) { try await self.buy($0, in: session) }
        XCTAssertTrue(choices(store).contains("OpalIcon"), "One $4.99 tip unlocks Opal")
        XCTAssertFalse(choices(store).contains("AlloyIcon"), "A $4.99 tip must not unlock Alloy")
        for _ in 0..<2 { await store.purchase(product) { try await self.buy($0, in: session) } }
        let restored = SupportStore()
        try await restored.restore()
        XCTAssertEqual(themes(restored), ["Default", "Opal"])
        XCTAssertTrue(choices(restored).contains("OpalIcon"))
        XCTAssertFalse(choices(restored).contains("AlloyIcon"), "Smaller tips do not stack")
        XCTAssertTrue(choices(restored).isDisjoint(with: ["PopIcon", "RippleIcon", "OrbitIcon"]))
        XCTAssertFalse(restored.active)
    }

    func testHigherTipsRestoreMatchingIconsAndThemesWithoutASubscription() async throws {
        let session = try session()
        let store = SupportStore()
        await store.load()
        for (cents, rewards) in [(999, ["Opal", "Alloy"]), (2499, ["Opal", "Alloy", "Gold"]),
                                 (4999, ["Opal", "Alloy", "Gold", "Diamond"])] {
            session.clearTransactions()
            let product = try XCTUnwrap(store.tips.first { $0.id == "dev.kil.xenon.tip.\(cents)" })
            await store.purchase(product) { try await self.buy($0, in: session) }
            let restored = SupportStore()
            try await restored.restore()
            XCTAssertEqual(restored.availableIcons(in: .bundled).tipIcons.map(\.title), rewards, product.id)
            XCTAssertEqual(themes(restored), Set(["Default"] + rewards), product.id)
            XCTAssertFalse(choices(restored).contains("OrbitIcon"))
            XCTAssertFalse(restored.active)
        }
    }

    func testRefundsFallBackToTheHighestRemainingTipAfterPlanExpiry() async throws {
        let session = try session()
        let store = SupportStore()
        let first = try await session.buyProduct(identifier: "dev.kil.xenon.tip.999")
        let second = try await session.buyProduct(identifier: "dev.kil.xenon.tip.499")
        _ = try await session.buyProduct(identifier: monthly)
        try await AppStore.sync()
        await store.refresh()
        XCTAssertTrue(themes(store).isSuperset(of: ["Opal", "Alloy", "Orbit"]))
        XCTAssertEqual(store.privatePalette(matching: .opal, selection: .alloy).collection, .alloy)
        XCTAssertTrue(choices(store).isSuperset(of: ["AlloyIcon", "OpalIcon", "OrbitIcon"]))
        try session.expireSubscription(productIdentifier: monthly)
        try await AppStore.sync()
        await store.refresh()
        XCTAssertEqual(themes(store), ["Default", "Opal", "Alloy"])
        XCTAssertEqual(store.privatePalette(matching: .opal, selection: .alloy).collection, .opal)
        XCTAssertTrue(choices(store).isSuperset(of: ["AlloyIcon", "OpalIcon"]))
        XCTAssertFalse(store.active)
        try session.refundTransaction(identifier: UInt(first.id))
        try await AppStore.sync()
        await store.refresh()
        XCTAssertEqual(themes(store), ["Default", "Opal"])
        XCTAssertTrue(choices(store).contains("OpalIcon"))
        XCTAssertFalse(choices(store).contains("AlloyIcon"), "Refunding $9.99 leaves only the $4.99 tier")
        try session.refundTransaction(identifier: UInt(second.id))
        try await AppStore.sync()
        await store.refresh()
        XCTAssertEqual(themes(store), ["Default"])
        XCTAssertTrue(choices(store).isDisjoint(with: ["AlloyIcon", "OpalIcon"]))
    }

    /// Sends the store the product's latest transaction as StoreKit does while Xenon runs, with no refresh of its own.
    private func announce(_ id: String, to store: SupportStore) async throws -> StoreKit.Transaction {
        try await AppStore.sync()
        let latest = await StoreKit.Transaction.latest(for: id)
        let result = try XCTUnwrap(latest)
        await store.follow(AsyncStream { updates in
            updates.yield(result)
            updates.finish()
        }).value
        return try result.payloadValue
    }

    func testARenewalWhileRunningExtendsAccess() async throws {
        let session = try session()
        let store = SupportStore()
        _ = try await session.buyProduct(identifier: monthly)
        try await AppStore.sync()
        await store.refresh()
        let firstEnd = try XCTUnwrap(store.accessUntil)
        try session.forceRenewalOfSubscription(productIdentifier: monthly)
        let renewal = try await announce(monthly, to: store)
        XCTAssertEqual(store.accessUntil, renewal.expirationDate)
        XCTAssertGreaterThan(try XCTUnwrap(store.accessUntil), firstEnd)
    }

    func testARefundWhileRunningRemovesAccess() async throws {
        let session = try session()
        let store = SupportStore()
        let purchase = try await session.buyProduct(identifier: annual)
        try await AppStore.sync()
        await store.refresh()
        XCTAssertTrue(store.active)
        try session.refundTransaction(identifier: UInt(purchase.id))
        let refund = try await announce(annual, to: store)
        XCTAssertNotNil(refund.revocationDate)
        XCTAssertFalse(store.active)
        XCTAssertEqual(themes(store), ["Default"])
    }

    func testAnApprovalWhileRunningUnlocksThePurchaseAndClearsTheWait() async throws {
        let session = try session()
        let store = SupportStore()
        await store.load()
        let plan = try XCTUnwrap(store.plans.first { $0.id == monthly })
        await store.purchase(plan) { _ in .pending }
        XCTAssertEqual(store.message, "Waiting for approval.")
        _ = try await session.buyProduct(identifier: monthly)
        XCTAssertFalse(store.active)
        _ = try await announce(monthly, to: store)
        XCTAssertTrue(store.active)
        XCTAssertNil(store.message)
    }

    func testAnUnavailableCatalogOffersNothingUntilTheNextLoad() async throws {
        _ = try session()
        let failures: [([String]) async throws -> [Product]] = [
            { _ in [] }, { _ in throw StoreKitError.networkError(URLError(.notConnectedToInternet)) },
        ]
        for failure in failures {
            let store = SupportStore()
            await store.load(using: failure)
            XCTAssertTrue(store.plans.isEmpty && store.tips.isEmpty)
            XCTAssertFalse(store.loading, "Support Xenon must stop waiting")
            await store.load()
            XCTAssertEqual(store.plans.map(\.id), [monthly, annual])
            XCTAssertEqual(store.tips.count, 5)
        }
    }

    func testCancelledFailedAndPendingPurchasesStayFree() async throws {
        _ = try session()
        let store = SupportStore()
        await store.load()
        let plan = try XCTUnwrap(store.plans.first { $0.id == annual })
        await store.purchase(plan) { _ in .userCancelled }
        XCTAssertNil(store.message)
        XCTAssertFalse(store.active)
        await store.purchase(plan) { _ in throw StoreKitError.notAvailableInStorefront }
        XCTAssertNotNil(store.message)
        XCTAssertFalse(store.active)
        await store.purchase(plan) { _ in .pending }
        XCTAssertEqual(store.message, "Waiting for approval.")
        XCTAssertFalse(store.active)
    }
}

@MainActor @Observable private final class SnowStage {
    var panes: [BrowserTab]
    var isCovered = false
    var reducesMotion = false
    var phase = ScenePhase.active
    @ObservationIgnored let defaults: UserDefaults
    @ObservationIgnored weak var window: UIWindow?
    @ObservationIgnored private let running = OSAllocatedUnfairLock(initialState: 0)
    @ObservationIgnored private(set) lazy var snow = SnowMotion { [running] in
        let sensor = Sensor()
        sensor.running = running
        return sensor
    }

    init(panes: [BrowserTab], defaults: UserDefaults) { (self.panes, self.defaults) = (panes, defaults) }

    /// How many motion managers are sampling.
    var sensors: Int { running.withLock { $0 } }

    /// The outline of the snow lying on the first control.
    var drift: CGPath? { surfaces.first { $0.radius != nil }?.flakes.path }

    /// The snow in the air behind the tab overview.
    var backdrop: CGPath? { surfaces.first { $0.radius == nil }?.flakes.path }

    private var surfaces: [SnowSurface.Layer] {
        func layers(_ view: UIView) -> [SnowSurface.Layer] {
            (view as? SnowSurface.Layer).map { [$0] } ?? view.subviews.flatMap(layers)
        }
        return window.map(layers) ?? []
    }

    /// How many points of that outline stand above the control.
    var settled: Int {
        var count = 0
        drift?.applyWithBlock { if $0.pointee.type != .closeSubpath, $0.pointee.points[0].y < -0.1 { count += 1 } }
        return count
    }

    final class Sensor: CMMotionManager, @unchecked Sendable {
        var running: OSAllocatedUnfairLock<Int>?
        override var isDeviceMotionAvailable: Bool { true }
        override var deviceMotion: CMDeviceMotion? { nil }
        override func startDeviceMotionUpdates() { running?.withLock { $0 += 1 } }
        override func stopDeviceMotionUpdates() { running?.withLock { $0 -= 1 } }
    }

    struct Window: View {
        let stage: SnowStage

        var body: some View {
            GeometryReader { proxy in
                let width = proxy.size.width / CGFloat(stage.panes.count)
                HStack(spacing: 0) {
                    ForEach(stage.panes) { tab in
                        SnowSurface(radius: 22).frame(width: width - 20, height: 44).frame(width: width)
                            .environment(\.snowPane, tab.id)
                            .id(tab.id)
                    }
                }
                .padding(.top, 40)
                .frame(maxHeight: .infinity, alignment: .top)
                .winterWeather(panes: stage.panes.enumerated().map { index, tab in
                    (tab, CGRect(x: CGFloat(index) * width, y: 0, width: width, height: proxy.size.height))
                }, orientation: .portrait, visible: !stage.isCovered, exposed: true)
                .overlay { if stage.isCovered { Snowfall() } }
            }
            .ignoresSafeArea()
            .modifier(SnowPlayback(snow: stage.snow, isChristmas: true) { nil })
            .environment(\.scenePhase, stage.phase)
            .environment(\._accessibilityReduceMotion, stage.reducesMotion)
            .defaultAppStorage(stage.defaults)
        }
    }
}
#endif
