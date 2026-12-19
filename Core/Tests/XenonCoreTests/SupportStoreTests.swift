#if !SWIFT_PACKAGE && os(iOS)
import StoreKit
import StoreKitTest
import UIKit
import XCTest
import XenonCore
@testable import Xenon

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
        }
        return session
    }

    private func buy(_ product: Product, in session: SKTestSession) async throws -> Product.PurchaseResult {
        let transaction = try await session.buyProduct(identifier: product.id)
        // The local session returns before the app's transaction cache sees its changes.
        try await AppStore.sync()
        return .success(.verified(transaction))
    }

    func testChristmasUsesLocalMidnightAndBothHolidayPreferences() throws {
        let zone = try XCTUnwrap(TimeZone(secondsFromGMT: 9 * 3600))
        let start = try Date("2026-12-18T15:00:00Z", strategy: .iso8601)
        let end = try Date("2026-12-25T15:00:00Z", strategy: .iso8601)
        func holiday(_ date: Date, automatic: Bool = true, christmas: Bool = true) -> XenonTheme.Collection? {
            XenonTheme.Collection.holiday(at: date, in: zone, automatic: automatic, christmas: christmas)
        }
        XCTAssertNil(holiday(start - 1))
        XCTAssertEqual(holiday(start), .christmas)
        XCTAssertEqual(holiday(end - 1), .christmas)
        XCTAssertNil(holiday(end))
        XCTAssertNil(holiday(start, automatic: false))
        XCTAssertNil(holiday(start, christmas: false))
        XCTAssertEqual(holiday(try Date("2027-12-24T12:00:00Z", strategy: .iso8601)), .christmas)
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

    func testSnowAccumulatesAndOnlyAStrongMovementShedsIt() async {
        let start = Date(timeIntervalSinceReferenceDate: 0)
        let snow = Snowpack(now: start)
        let settled = start + 20
        XCTAssertGreaterThan(snow.depth(at: settled), snow.depth(at: start))
        await snow.moved(x: 0.05, y: -0.05, z: 0.1, at: settled)
        XCTAssertEqual(snow.depth(at: settled), 1)
        await snow.moved(x: -0.6, y: 0.6, z: 0, at: settled)
        XCTAssertEqual(snow.depth(at: settled), 0)
        await snow.moved(x: 0, y: 0, z: 1, at: settled + 0.2)
        XCTAssertGreaterThan(snow.depth(at: settled + 0.2), 0)
        XCTAssertEqual(snow.depth(at: settled + 20), 1)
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
        for theme in XenonTheme.Collection.allCases {
            for layer in ["Sky", "Waves"] {
                let name = theme.rawValue + layer
                func artwork(_ appearance: UIUserInterfaceStyle) throws -> CGImage {
                    let traits = UITraitCollection(userInterfaceStyle: appearance)
                    return try XCTUnwrap(UIImage(named: name, in: .main, compatibleWith: traits)?.cgImage, name)
                }
                let day = try artwork(.light)
                let night = try artwork(.dark)
                XCTAssertFalse(day === night, "\(name) needs a distinct dark appearance")
            }
        }
    }

    func testPrideIsAvailableWithoutAnyPurchases() {
        XCTAssertTrue(choices(SupportStore()).contains("PrideIcon"), "Pride must be available before any purchase")
    }

    func testFailedIconChangeStillRetiresAnUnavailableIcon() async throws {
        final class App: IconApplication {
            var alternateIconName: String? = "AuroraIcon"
            let applicationState = UIApplication.State.active
            func setAlternateIconName(_ name: String?) async throws {
                if name == "PrideIcon" { throw CocoaError(.userCancelled) }
                alternateIconName = name
            }
        }
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let app = App()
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

    func testPrivateDefaultHasItsOwnColorsWithoutASubscription() {
        let store = SupportStore()
        let palette = store.privatePalette(matching: .standard, selection: .ember)
        XCTAssertEqual(palette.collection, .standard)
        XCTAssertNotEqual(palette.tint, XenonTheme.standard.tint)
        XCTAssertNotEqual(palette.paper, XenonTheme.standard.paper)
    }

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
#endif
