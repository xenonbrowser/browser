import Foundation

// The same collection is selectable independently in Appearance and Start Page.
public enum ThemeCollection: String, CaseIterable, Sendable {
    case christmas = "Christmas"
    case standard = "Default", aurora = "Aurora", ember = "Ember"

    case rewind = "Rewind", ripple = "Ripple", orbit = "Orbit"
    case t3 = "T3 Code"
    case opal = "Opal", alloy = "Alloy", gold = "Gold", diamond = "Diamond"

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
