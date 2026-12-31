import Foundation
import Testing
import XenonCore

struct SupportPolicyTests {
    private let free = SupportAccess(supporter: false, highestTipTier: 0, unlockedT3: false, tipIcons: [])

    private let storage = TestStorage()

    @Test func whiteGlyphContrast() {
        let palettes = ThemeCollection.allCases.map { ($0.rawValue, $0.accents) }
            + [("Private", ThemeCollection.privateAccents)]
        for (name, colors) in palettes {
            for hex in [colors.0, colors.1, colors.2] {
                func linear(_ shift: Int) -> Float {
                    let c = Float((hex >> shift) & 255) / 255
                    return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
                }
                let fill = ThemeCollection.glyphFill(SIMD3(linear(16), linear(8), linear(0)))
                let luminance = 0.2126 * fill.x + 0.7152 * fill.y + 0.0722 * fill.z
                let contrast = 1.05 / (luminance + 0.05)
                #expect(contrast >= 4.5, "\(name), #\(String(hex, radix: 16))")
            }
        }
    }

    @Test func explicitChoiceSurvivesTurningAutomaticHolidaysOffAndBackOn() throws {
        let defaults = storage.defaults
        let christmas = try Date("2026-12-22T12:00:00Z", strategy: .iso8601)
        defaults.set("Ember", forKey: ThemeCollection.groundKey)
        #expect(ThemeCollection.keepsChristmas(in: defaults))
        ThemeCollection.aurora.save(in: defaults, at: christmas)
        #expect(defaults.object(forKey: ThemeCollection.groundKey) == nil)
        #expect(ThemeCollection.saved(in: defaults) == .aurora)
        defaults.set(false, forKey: ThemeCollection.holidaysKey)
        defaults.set(true, forKey: ThemeCollection.holidaysKey)
        #expect(!ThemeCollection.keepsChristmas(in: defaults))
        defaults.set(true, forKey: ThemeCollection.christmasKey)
        #expect(ThemeCollection.keepsChristmas(in: defaults))
    }

    @Test func christmasFollowsLocalMidnightAndBothHolidaySwitches() throws {
        let zone = try #require(TimeZone(secondsFromGMT: 9 * 3600))
        let start = try Date("2026-12-18T15:00:00Z", strategy: .iso8601)
        let end = try Date("2026-12-25T15:00:00Z", strategy: .iso8601)
        func theme(_ date: Date, automatic: Bool = true, christmas: Bool = true) -> ThemeCollection {
            free.regularTheme(.aurora, christmasWeek: ThemeCollection.isChristmasWeek(date, in: zone),
                              automatic: automatic, christmas: christmas)
        }
        #expect(theme(start - 1) == .standard)
        #expect(theme(start) == .christmas)
        #expect(theme(end - 1) == .christmas)
        #expect(theme(end) == .standard)
        #expect(theme(start, automatic: false) == .standard)
        #expect(theme(start, christmas: false) == .standard)
        let nextYear = try Date("2027-12-24T12:00:00Z", strategy: .iso8601)
        #expect(theme(nextYear) == .christmas)
        #expect(!ThemeCollection.permanent.contains(.christmas))
    }

    @Test func turningOffSnowDoesNotDisableTheSeasonalPalette() {
        let theme = free.regularTheme(.standard, christmasWeek: true, automatic: true, christmas: true)
        #expect(!SnowfallAmount.off.enabled(isChristmas: theme == .christmas, motion: true))
        #expect(SnowfallAmount.light.enabled(isChristmas: theme == .christmas, motion: true))
        #expect(!SnowfallAmount.heavy.enabled(isChristmas: theme == .christmas, motion: false))
        #expect(!SnowfallAmount.light.enabled(isChristmas: false, motion: true))
        #expect(free.privateTheme(matching: theme, selection: .aurora).collection == .christmas)
    }

    @Test func previewsAreConfinedToTheDevBundle() {
        #expect(SupportPolicy.isDevBuild("dev.kil.xenon.dev"))
        #expect(!SupportPolicy.isDevBuild("dev.kil.xenon"))
        #expect(!SupportPolicy.isDevBuild(nil))
    }

    @Test func discoveryRequiresTheHTTPSOrigin() throws {
        for (address, expected) in [("https://T3.codes:443/project", true), ("http://t3.codes", false),
                                    ("https://t3.codes:8080", false), ("https://t3.codes.example", false)] {
            let url = try #require(URL(string: address))
            #expect(SupportPolicy.unlocksT3(url) == expected)
        }
    }

    private var opal: AppIconEntry {
        var icon = AppIconEntry(id: "OpalIcon", title: "Opal")
        icon.minimumTipTier = 999
        return icon
    }

    @Test func messagesNeverPromiseAnUnverifiedOrHigherTier() throws {
        let id = try #require(SupportPolicy.tipID(for: 999))
        #expect(id == "dev.kil.xenon.tip.999")
        #expect(SupportPolicy.tipTier("unrecognized") == 0)
        #expect(SupportPolicy.purchaseMessage(id, verifiedTier: 499, icons: [opal]) == "Thank you for the tip!")
        #expect(SupportPolicy.purchaseMessage("dev.kil.xenon.tip.199", verifiedTier: 999, icons: [opal]) == "Thank you for the tip!")
        #expect(SupportPolicy.purchaseMessage(id, verifiedTier: 999, icons: [opal]).contains("Opal"))
        #expect(SupportPolicy.restoreMessage(supporter: false, verifiedTier: 0, icons: [opal]) == "No purchases to restore.")
        #expect(SupportPolicy.restoreMessage(supporter: true, verifiedTier: 0, icons: [opal]) == "Restored Xenon Supporter.")
    }

    @Test func privateOverridesNeedBothAPlanAndTheSelectedReward() {
        let tip = SupportAccess(supporter: false, highestTipTier: 999, unlockedT3: true, tipIcons: [opal])
        let plan = SupportAccess(supporter: true, highestTipTier: 0, unlockedT3: false, tipIcons: [opal])
        #expect(tip.privateTheme(matching: .opal, selection: .t3).collection == .opal)
        #expect(!tip.privateTheme(matching: .opal, selection: nil).ownsBackground)
        #expect(plan.privateTheme(matching: .ember, selection: .opal).collection == .ember)
        let selected = plan.privateTheme(matching: .standard, selection: .aurora)
        #expect(selected.collection == .aurora && selected.ownsBackground)
        #expect(tip.offers(.t3) && !plan.offers(.t3))
        #expect(free.confirmed(.ember, resolved: false) == nil)
        #expect(free.confirmed(.ember, resolved: true) == .standard)
    }

    @Test func theLastCheckDrawsOnlyWhatItFoundAndClearsWhenItFindsNothing() throws {
        let defaults = storage.defaults
        let end = try Date("2026-07-01T12:00:00Z", strategy: .iso8601)
        func drawn(at date: Date) -> Set<ThemeCollection> {
            let access = RememberedSupport(in: defaults).added(to: free, at: date)
            return Set([.aurora, .opal, .gold, .t3].filter { access.offers($0) })
        }
        var gold = AppIconEntry(id: "GoldIcon", title: "Gold")
        gold.minimumTipTier = 2499
        #expect(drawn(at: end - 1).isEmpty)
        RememberedSupport.save(until: end, tipTier: 0, tipIcons: [], in: defaults)
        #expect(drawn(at: end - 1) == [.aurora])
        #expect(drawn(at: end).isEmpty)
        RememberedSupport.save(until: end, tipTier: 999, tipIcons: [opal, gold], in: defaults)
        #expect(drawn(at: end - 1) == [.aurora, .opal])
        #expect(drawn(at: end) == [.opal])
        RememberedSupport.save(until: nil, tipTier: 0, tipIcons: [opal, gold], in: defaults)
        #expect(drawn(at: end - 1).isEmpty)
        #expect(defaults.object(forKey: RememberedSupport.key) == nil)
    }

    @Test func withdrawnAccessRestoresOnlyAnAvailableFreeIcon() {
        let primary = AppIconEntry(id: "Main", title: "Main", primary: true)
        let saved = AppIconEntry(id: "Sun", title: "Sun")
        var rewards = AppIconCategory(id: "tips", title: "Tips", icons: [opal])
        rewards.requirement = .qualifyingTip
        let catalog = AppIconCatalog(categories: [.init(id: "free", title: "Free", icons: [primary, saved]), rewards])
        #expect(free.availableIcons(in: catalog).icons == [primary, saved])
        #expect(free.fallback(for: opal.id, in: catalog, saved: saved.id) == saved)
        #expect(free.fallback(for: opal.id, in: catalog, saved: opal.id) == primary)
        #expect(free.fallback(for: saved.id, in: catalog, saved: nil) == nil)
        #expect(free.fallback(for: "Unknown", in: catalog, saved: nil) == nil)

        let smallTip = SupportAccess(supporter: true, highestTipTier: 499, unlockedT3: false, tipIcons: [opal])
        let tip = SupportAccess(supporter: false, highestTipTier: 999, unlockedT3: false, tipIcons: [opal])
        #expect(smallTip.returning(opal.id, over: nil, in: catalog, saved: nil) == nil)
        #expect(tip.returning(opal.id, over: nil, in: catalog, saved: nil) == opal)
        #expect(tip.returning(opal.id, over: saved.id, in: catalog, saved: saved.id) == opal)
        #expect(tip.returning(opal.id, over: saved.id, in: catalog, saved: nil) == nil)
        #expect(tip.returning(nil, over: nil, in: catalog, saved: nil) == nil)
    }
}
