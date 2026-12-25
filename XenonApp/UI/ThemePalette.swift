import SwiftUI

extension Bundle {
    /// The app's bundle, whose colors and marks the widget draws with instead of shipping copies.
    static let xenon: Bundle = {
        guard main.bundleURL.pathExtension == "appex" else { return main }
        return Bundle(url: main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()) ?? main
    }()
}

/// The regular and private palettes, compiled into the app and the widget. Purchases, artwork and effects stay in the app.
struct XenonTheme {
    // The same collection is selectable independently in Appearance and Start Page.
    enum Collection: String, CaseIterable {
        case christmas = "Christmas"
        case standard = "Default", aurora = "Aurora", ember = "Ember"

        case rewind = "Rewind", ripple = "Ripple", orbit = "Orbit"
        case t3 = "T3 Code"
        case opal = "Opal", alloy = "Alloy", gold = "Gold", diamond = "Diamond"

        static let themeKey = "xenon.support.theme"
        static let privateKey = "xenon.support.privateTheme"
        static let groundKey = "xenon.support.background"

        static let holidaysKey = "xenon.appearance.automaticHolidays"
        static let christmasKey = "xenon.appearance.christmas"

        /// A seasonal overlay never becomes a saved theme or an independent background.
        static var permanent: [Self] { allCases.filter { $0 != .christmas } }

        static func isChristmasWeek(_ date: Date, in zone: TimeZone = .current) -> Bool {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = zone
            let local = calendar.dateComponents([.month, .day], from: date)
            return local.month == 12 && (19...25).contains(local.day ?? 0)
        }

        /// The next local midnight when Christmas week starts or ends.
        static func christmasWeekChange(after date: Date, in zone: TimeZone = .current) -> Date? {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = zone
            return [19, 26].compactMap {
                calendar.nextDate(after: date, matching: DateComponents(month: 12, day: $0, hour: 0), matchingPolicy: .nextTime)
            }.min()
        }

        static func holiday(duringChristmasWeek inSeason: Bool, automatic: Bool, christmas: Bool) -> Self? {
            inSeason && automatic && christmas ? .christmas : nil
        }

        /// The regular theme the widget shows on a date. Without one it knows, that is Default.
        static func shown(_ appearance: BrowserEntry.WidgetSnapshot.Appearance?, at date: Date,
                          in zone: TimeZone = .current) -> Self {
            guard let appearance else { return .standard }
            return holiday(duringChristmasWeek: isChristmasWeek(date, in: zone), automatic: appearance.christmas,
                           christmas: appearance.christmas) ?? Self(rawValue: appearance.theme) ?? .standard
        }

        var palette: XenonTheme {
            switch self {
            case .christmas: .christmas
            case .standard: .standard
            case .aurora: .aurora
            case .ember: .ember
            case .rewind: .rewind
            case .ripple: .ripple
            case .orbit: .orbit
            case .opal: .opal
            case .alloy: .alloy
            case .gold: .gold
            case .diamond: .diamond
            case .t3: .t3
            }
        }

        var privateVariant: XenonTheme {
            switch self {
            case .standard: .privateDefault
            case .christmas: .privateChristmas
            default: palette
            }
        }

        var markAsset: String {
            switch self {
            case .standard, .aurora, .ember: "StartSymbol"
            default: rawValue + "Symbol"
            }
        }
    }

    private static func adaptive(_ light: UIColor, _ dark: UIColor) -> Color {
        Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? dark : light })
    }

    private(set) var collection: Collection
    let tint: Color
    let ink: Color
    let paper: Color
    let mist: Color
    let panel: Color
    let primary: Color
    let secondary: Color
    let tertiary: Color
    let markHue: Double
    var ownsBackground = false

    private(set) var christmasTown = false
    var landscapeAsset: String { christmasTown ? "ChristmasTown" : collection.rawValue + "Waves" }
    var artworkHue: Angle { .degrees(collection == .standard ? markHue : 0) }

    static let standard = XenonTheme(
        collection: .standard, tint: Color("AccentColor", bundle: .xenon),
        ink: adaptive(UIColor(red: 0.07, green: 0.14, blue: 0.29, alpha: 1),
                      UIColor(red: 0.94, green: 0.96, blue: 1, alpha: 1)),
        paper: adaptive(UIColor(red: 0.93, green: 0.96, blue: 1, alpha: 1),
                        UIColor(red: 0.043, green: 0.071, blue: 0.18, alpha: 1)),
        mist: adaptive(UIColor(red: 0.85, green: 0.9, blue: 1, alpha: 1),
                       UIColor(red: 0.1, green: 0.16, blue: 0.32, alpha: 1)),
        panel: adaptive(.white.withAlphaComponent(0.76), UIColor(red: 0.13, green: 0.18, blue: 0.32, alpha: 0.87)),
        primary: .blue, secondary: .indigo, tertiary: .purple, markHue: 0
    )

    static let aurora = XenonTheme(
        collection: .aurora, tint: adaptive(UIColor(red: 0, green: 0.42, blue: 0.42, alpha: 1), .systemMint),
        ink: adaptive(UIColor(red: 0.02, green: 0.20, blue: 0.23, alpha: 1),
                      UIColor(red: 0.88, green: 1, blue: 0.98, alpha: 1)),
        paper: adaptive(UIColor(red: 0.90, green: 0.97, blue: 0.96, alpha: 1),
                        UIColor(red: 0.02, green: 0.114, blue: 0.157, alpha: 1)),
        mist: adaptive(UIColor(red: 0.75, green: 0.92, blue: 0.94, alpha: 1),
                       UIColor(red: 0.025, green: 0.23, blue: 0.28, alpha: 1)),
        panel: adaptive(.white.withAlphaComponent(0.77), UIColor(red: 0.065, green: 0.25, blue: 0.30, alpha: 0.87)),
        primary: Color(red: 0, green: 0.66, blue: 0.56), secondary: Color(red: 0.03, green: 0.39, blue: 0.53),
        tertiary: Color(red: 0.38, green: 0.39, blue: 0.83), markHue: -46
    )

    static let ember = XenonTheme(
        collection: .ember, tint: adaptive(UIColor(red: 0.72, green: 0.12, blue: 0.28, alpha: 1),
                                          UIColor(red: 1, green: 0.58, blue: 0.49, alpha: 1)),
        ink: adaptive(UIColor(red: 0.31, green: 0.09, blue: 0.15, alpha: 1),
                      UIColor(red: 1, green: 0.94, blue: 0.89, alpha: 1)),
        paper: adaptive(UIColor(red: 1, green: 0.95, blue: 0.91, alpha: 1),
                        UIColor(red: 0.15, green: 0.07, blue: 0.13, alpha: 1)),
        mist: adaptive(UIColor(red: 1, green: 0.84, blue: 0.78, alpha: 1),
                       UIColor(red: 0.30, green: 0.10, blue: 0.17, alpha: 1)),
        panel: adaptive(.white.withAlphaComponent(0.76), UIColor(red: 0.34, green: 0.16, blue: 0.21, alpha: 0.86)),
        primary: Color(red: 0.98, green: 0.39, blue: 0.16), secondary: Color(red: 0.76, green: 0.14, blue: 0.28),
        tertiary: Color(red: 0.58, green: 0.16, blue: 0.42), markHue: 163
    )

    static func rgb(_ hex: Int) -> UIColor {
        UIColor(red: CGFloat(hex >> 16) / 255, green: CGFloat(hex >> 8 & 255) / 255,
                blue: CGFloat(hex & 255) / 255, alpha: 1)
    }

    /// Pairs are the light and dark sRGB colors used in each collection's artwork.
    private static func palette(_ collection: Collection, tint: (Int, Int), ink: (Int, Int),
                                paper: (Int, Int), mist: (Int, Int), panel: Int,
                                accents: (Int, Int, Int), hue: Double = 0) -> XenonTheme {
        func pair(_ values: (Int, Int)) -> Color { adaptive(rgb(values.0), rgb(values.1)) }
        return XenonTheme(collection: collection, tint: pair(tint), ink: pair(ink), paper: pair(paper),
                          mist: pair(mist), panel: adaptive(.white.withAlphaComponent(0.78),
                                                          rgb(panel).withAlphaComponent(0.88)),
                          primary: Color(uiColor: rgb(accents.0)), secondary: Color(uiColor: rgb(accents.1)),
                          tertiary: Color(uiColor: rgb(accents.2)), markHue: hue)
    }

    static let privateDefault = palette(.standard, tint: (0x7330bf, 0xcfafff), ink: (0x321650, 0xf9efff),
                                        paper: (0xf7f0ff, 0x1d0e36), mist: (0xe6d6ff, 0x371f5a), panel: 0x40265f,
                                        accents: (0x975be8, 0x6230ac, 0xba5adb), hue: 48)

    // Share the private colors and the winter constellation map. Only the town has its own art.
    static let privateChristmas: XenonTheme = {
        var theme = privateDefault
        theme.collection = .christmas
        theme.christmasTown = true
        return theme
    }()

    static let christmas = palette(.christmas, tint: (0x2452a0, 0xa7d9ff), ink: (0x132d55, 0xf4f8ff),
                                   paper: (0xf4f8ff, 0x0a1530), mist: (0xd4e5ff, 0x182d57), panel: 0x1c3256,
                                   accents: (0x4080ce, 0x315aa3, 0x6168b6))
    static let t3 = palette(.t3, tint: (0x1b4ed8, 0x7ca6ff), ink: (0x27272a, 0xf5f5f5),
                            paper: (0xfcfcfc, 0x0a0a0a), mist: (0xe9edf5, 0x15171c), panel: 0x191b20,
                            accents: (0x346bf1, 0x1b4ed8, 0x606d86))
    static let rewind = palette(.rewind, tint: (0xa43320, 0xff996b), ink: (0x352327, 0xffefda),
                                paper: (0xfff5dd, 0x211c24), mist: (0xf6dfbb, 0x382a30), panel: 0x43343b,
                                accents: (0xf47329, 0xc43446, 0x098375))
    static let ripple = palette(.ripple, tint: (0x006484, 0x64e6ff), ink: (0x033453, 0xe6faff),
                                paper: (0xe8f8ff, 0x051a35), mist: (0xb3ebfa, 0x063962), panel: 0x103d5f,
                                accents: (0x00acc5, 0x0462a2, 0x3763ce))
    static let orbit = palette(.orbit, tint: (0x6829ae, 0xffc96b), ink: (0x2d174d, 0xf7eeff),
                               paper: (0xf6efff, 0x160e31), mist: (0xe1d5fc, 0x382054), panel: 0x382455,
                               accents: (0xe1742d, 0x6235b9, 0xab4dc5))
    static let opal = palette(.opal, tint: (0x933287, 0xffa8e2), ink: (0x391d51, 0xffefff),
                              paper: (0xfcf1ff, 0x201536), mist: (0xe4defd, 0x322450), panel: 0x422958,
                              accents: (0xda4898, 0x7251ba, 0x228db9))
    static let alloy = palette(.alloy, tint: (0x354057, 0xd9e4f6), ink: (0x14181e, 0xf2f5fa),
                               paper: (0xf3f5f8, 0x111318), mist: (0xd7dce5, 0x292d36), panel: 0x30343e,
                               accents: (0x8a97ab, 0x455066, 0x596e92))
    static let gold = palette(.gold, tint: (0x88510a, 0xffd477), ink: (0x402607, 0xfff3d9),
                              paper: (0xfff6df, 0x211609), mist: (0xf9e6b6, 0x412a0b), panel: 0x463117,
                              accents: (0xd79918, 0x925009, 0xb26020))
    static let diamond = palette(.diamond, tint: (0x1a51ab, 0x91e2ff), ink: (0x142d50, 0xf1faff),
                                 paper: (0xeff8ff, 0x091632), mist: (0xd0eaff, 0x142e59), panel: 0x203761,
                                 accents: (0x3f9cd5, 0x325abe, 0x656eda))

    var canvas: LinearGradient {
        LinearGradient(colors: [paper, paper, mist], startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    var mark: some View { mark(Image(decorative: collection.markAsset)) }

    func mark(_ art: Image) -> some View {
        art.resizable().scaledToFit()
            // Orbit's view box includes the full tilted ring. Keep the central X at its original size.
            .scaleEffect(collection == .orbit ? 920.0 / 740.0 : 1)
            .hueRotation(.degrees(markHue))
            .shadow(color: .white.opacity(0.4), radius: 12)
            .shadow(color: secondary.opacity(0.35), radius: 7, y: 5)
            .accessibilityHidden(true)
    }
}
