import Foundation

// The same collection is selectable independently in Appearance and Start Page.
public enum ThemeCollection: String, CaseIterable, Sendable {
    case christmas = "Christmas"
    case standard = "Default", aurora = "Aurora", ember = "Ember"

    case rewind = "Rewind", ripple = "Ripple", orbit = "Orbit"
    #if XENON_FEATURE_CONTRIBUTOR
    case kintsugi = "Kintsugi"
    #endif
    case t3 = "T3 Code"
    case opal = "Opal", alloy = "Alloy", gold = "Gold", diamond = "Diamond"

    /// Source sRGB accents for badges and artwork. Default artwork follows the system colors.
    public static let privateAccents = (0x975be8, 0x6230ac, 0xba5adb)

    public var accents: (Int, Int, Int) {
        switch self {
        case .standard: (0x007aff, 0x5856d6, 0xaf52de)
        case .aurora: (0x00a88f, 0x086387, 0x6163d4)
        case .christmas: (0x4080ce, 0x315aa3, 0x6168b6)
        case .ember: (0xfa6329, 0xc22447, 0x94296b)
        #if XENON_FEATURE_CONTRIBUTOR
        case .kintsugi: (0xeaa338, 0x225574, 0x4b9098)
        #endif
        case .t3: (0x346bf1, 0x1b4ed8, 0x606d86)
        case .rewind: (0xf47329, 0xc43446, 0x098375)
        case .ripple: (0x00acc5, 0x0462a2, 0x3763ce)
        case .orbit: (0xe1742d, 0x6235b9, 0xab4dc5)
        case .opal: (0xda4898, 0x7251ba, 0x228db9)
        case .alloy: (0x8a97ab, 0x455066, 0x596e92)
        case .gold: (0xd79918, 0x925009, 0xb26020)
        case .diamond: (0x3f9cd5, 0x325abe, 0x656eda)
        }
    }

    /// In linear sRGB a white foreground needs luminance <= 1.05 / 4.5 - 0.05.
    /// Leave a little room for 8-bit rounding and preserve the hue by scaling all three channels together.
    public static func glyphFill(_ rgb: SIMD3<Float>) -> SIMD3<Float> {
        let luminance = 0.2126 * rgb.x + 0.7152 * rgb.y + 0.0722 * rgb.z
        return luminance > 0.18 ? rgb * (0.18 / luminance) : rgb
    }

    public static let themeKey = "xenon.support.theme"
    public static let privateKey = "xenon.support.privateTheme"
    public static let groundKey = "xenon.support.background"

    public static let holidaysKey = "xenon.appearance.automaticHolidays"
    public static let christmasKey = "xenon.appearance.christmas"

    /// A seasonal overlay never becomes a saved theme or an independent background.
    public static var permanent: [Self] { allCases.filter { $0 != .christmas } }

    public static func isChristmasWeek(_ date: Date, in zone: TimeZone = .current) -> Bool {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let local = calendar.dateComponents([.month, .day], from: date)
        return local.month == 12 && (19...25).contains(local.day ?? 0)
    }

    /// The next local midnight when Christmas week starts or ends.
    public static func christmasWeekChange(after date: Date, in zone: TimeZone = .current) -> Date? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        return [19, 26].compactMap {
            calendar.nextDate(after: date, matching: DateComponents(month: 12, day: $0, hour: 0), matchingPolicy: .nextTime)
        }.min()
    }

    public static func holiday(duringChristmasWeek inSeason: Bool, automatic: Bool, christmas: Bool) -> Self? {
        inSeason && automatic && christmas ? .christmas : nil
    }

    public static func saved(in defaults: UserDefaults) -> Self {
        defaults.string(forKey: themeKey).flatMap(Self.init) ?? .standard
    }

    /// Whether the winter theme replaces the saved one during Christmas week.
    public static func keepsChristmas(in defaults: UserDefaults) -> Bool {
        func on(_ key: String) -> Bool { defaults.object(forKey: key) == nil || defaults.bool(forKey: key) }
        return holiday(duringChristmasWeek: true, automatic: on(holidaysKey), christmas: on(christmasKey)) != nil
    }

    /// Only an explicit theme choice replaces a custom background.
    public func save(in defaults: UserDefaults, at date: Date) {
        // A deliberate choice (including a discovery) takes effect even during Christmas week.
        if Self.isChristmasWeek(date), Self.keepsChristmas(in: defaults) {
            defaults.set(false, forKey: Self.christmasKey)
        }
        defaults.removeObject(forKey: Self.groundKey)
        defaults.set(rawValue, forKey: Self.themeKey)
    }
}

#if !XENON_WIDGET
extension ThemeCollection {
    public var requirement: AppIconCategory.Requirement? {
        switch self {
        case .standard, .christmas: nil
        #if XENON_FEATURE_CONTRIBUTOR
        case .kintsugi: .contributor
        #endif
        case .t3: .t3Visit
        case .aurora, .ember, .rewind, .ripple, .orbit: .supporter
        case .opal, .alloy, .gold, .diamond: .qualifyingTip
        }
    }
}

public enum SnowfallAmount: String, CaseIterable, Sendable {
    case off = "Off", light = "Light", medium = "Medium", heavy = "Heavy"
    public static let key = "xenon.appearance.snowfall"
    public static let settlesKey = "xenon.appearance.snowSettles"
    public static let movementKey = "xenon.appearance.snowMovement"

    public var density: Double {
        switch self {
        case .off: 0
        case .light: 0.025
        case .medium: 0.055
        case .heavy: 0.11
        }
    }

    public func enabled(isChristmas: Bool, motion: Bool) -> Bool {
        isChristmas && motion && self != .off
    }
}
#endif
