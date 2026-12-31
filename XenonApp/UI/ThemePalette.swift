import SwiftUI
#if !XENON_WIDGET
import XenonCore
#endif

extension Bundle {
    /// The app's bundle, whose colors and marks the widget draws with instead of shipping copies.
    static let xenon: Bundle = {
        guard main.bundleURL.pathExtension == "appex" else { return main }
        return Bundle(url: main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()) ?? main
    }()
}

/// The regular and private palettes, compiled into the app and the widget. Purchases, artwork and effects stay in the app.
struct XenonTheme {
    typealias Collection = ThemeCollection

    private static func adaptive(_ light: UIColor, _ dark: UIColor) -> Color {
        Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? dark : light })
    }

    private(set) var collection: Collection
    let tint: Color
    let ink: Color
    var reduceTransparency = false
    var increasedContrast = false
    var detailInk: Color { increasedContrast ? ink : ink.opacity(0.72) }
    let success = XenonTheme.adaptive(XenonTheme.rgb(0x0d5e28), XenonTheme.rgb(0x39e966))
    func border(_ opacity: Double) -> Color { ink.opacity(increasedContrast ? 0.64 : opacity) }
    let paper: Color
    let mist: Color
    private let panels: (normal: Color, opaque: Color)
    var panel: Color { reduceTransparency ? panels.opaque : panels.normal }

    func panel(opacity: Double) -> Color {
        reduceTransparency ? panels.opaque : panels.normal.opacity(opacity)
    }

    let accents: (primary: Color, secondary: Color, tertiary: Color)
    private var systemArtwork = false
    var primary: Color { systemArtwork ? .blue : accents.primary }
    var secondary: Color { systemArtwork ? .indigo : accents.secondary }
    var tertiary: Color { systemArtwork ? .purple : accents.tertiary }
    let markHue: Double
    var ownsBackground = false

    private(set) var christmasTown = false
    #if XENON_FEATURE_CONTRIBUTOR
    private var privatePorcelain = false
    #endif
    var artworkPrefix: String {
        #if XENON_FEATURE_CONTRIBUTOR
        if privatePorcelain { return "PrivateKintsugi" }
        #endif
        return collection.rawValue
    }
    var landscapeAsset: String { christmasTown ? "ChristmasTown" : artworkPrefix + "Waves" }
    var artworkHue: Angle { .degrees(collection == .standard ? markHue : 0) }

    static let standard = XenonTheme(
        collection: .standard, tint: Color("AccentColor", bundle: .xenon),
        ink: adaptive(UIColor(red: 0.07, green: 0.14, blue: 0.29, alpha: 1),
                      UIColor(red: 0.94, green: 0.96, blue: 1, alpha: 1)),
        paper: adaptive(UIColor(red: 0.93, green: 0.96, blue: 1, alpha: 1),
                        UIColor(red: 0.043, green: 0.071, blue: 0.18, alpha: 1)),
        mist: adaptive(UIColor(red: 0.85, green: 0.9, blue: 1, alpha: 1),
                       UIColor(red: 0.1, green: 0.16, blue: 0.32, alpha: 1)),
        panels: panels(UIColor(red: 0.13, green: 0.18, blue: 0.32, alpha: 1), opacity: (0.76, 0.87)),
        accents: colors(Collection.standard.accents), systemArtwork: true, markHue: 0
    )

    static let aurora = XenonTheme(
        collection: .aurora, tint: adaptive(UIColor(red: 0, green: 0.42, blue: 0.42, alpha: 1), .systemMint),
        ink: adaptive(UIColor(red: 0.02, green: 0.20, blue: 0.23, alpha: 1),
                      UIColor(red: 0.88, green: 1, blue: 0.98, alpha: 1)),
        paper: adaptive(UIColor(red: 0.90, green: 0.97, blue: 0.96, alpha: 1),
                        UIColor(red: 0.02, green: 0.114, blue: 0.157, alpha: 1)),
        mist: adaptive(UIColor(red: 0.75, green: 0.92, blue: 0.94, alpha: 1),
                       UIColor(red: 0.025, green: 0.23, blue: 0.28, alpha: 1)),
        panels: panels(UIColor(red: 0.065, green: 0.25, blue: 0.30, alpha: 1), opacity: (0.77, 0.87)),
        accents: colors(Collection.aurora.accents), markHue: -46
    )

    private static func panels(_ dark: UIColor, opacity: (CGFloat, CGFloat)) -> (Color, Color) {
        (adaptive(.white.withAlphaComponent(opacity.0), dark.withAlphaComponent(opacity.1)), adaptive(.white, dark))
    }

    private static func colors(_ accents: (Int, Int, Int)) -> (Color, Color, Color) {
        (Color(uiColor: rgb(accents.0)), Color(uiColor: rgb(accents.1)), Color(uiColor: rgb(accents.2)))
    }

    static func rgb(_ hex: Int) -> UIColor {
        UIColor(red: CGFloat(hex >> 16) / 255, green: CGFloat(hex >> 8 & 255) / 255,
                blue: CGFloat(hex & 255) / 255, alpha: 1)
    }

    /// Pairs are the light and dark sRGB colors used in each collection's artwork. The panel is white in light.
    private static func palette(_ collection: Collection, tint: (Int, Int), ink: (Int, Int),
                                paper: (Int, Int), mist: (Int, Int), panel: Int,
                                panelOpacity: (CGFloat, CGFloat) = (0.78, 0.88),
                                accents: (Int, Int, Int)? = nil, hue: Double = 0) -> XenonTheme {
        func pair(_ values: (Int, Int)) -> Color { adaptive(rgb(values.0), rgb(values.1)) }
        let accents = accents ?? collection.accents
        return XenonTheme(collection: collection, tint: pair(tint), ink: pair(ink), paper: pair(paper),
                          mist: pair(mist), panels: panels(rgb(panel), opacity: panelOpacity),
                          accents: colors(accents), markHue: hue)
    }

    static let privateDefault = palette(.standard, tint: (0x7330bf, 0xcfafff), ink: (0x321650, 0xf9efff),
                                        paper: (0xf7f0ff, 0x1d0e36), mist: (0xe6d6ff, 0x371f5a), panel: 0x40265f,
                                        accents: Collection.privateAccents, hue: 48)

    // Share the private colors and the winter constellation map. Only the town has its own art.
    static let privateChristmas: XenonTheme = {
        var theme = privateDefault
        theme.collection = .christmas
        theme.christmasTown = true
        return theme
    }()

    static let christmas = palette(.christmas, tint: (0x2452a0, 0xa7d9ff), ink: (0x132d55, 0xf4f8ff),
                                   paper: (0xf4f8ff, 0x0a1530), mist: (0xd4e5ff, 0x182d57), panel: 0x1c3256)
    static let ember = palette(.ember, tint: (0xb81f47, 0xff947d), ink: (0x4f1726, 0xfff0e3),
                               paper: (0xfff2e8, 0x261221), mist: (0xffd6c7, 0x4d1a2b), panel: 0x572936,
                               panelOpacity: (0.76, 0.86), hue: 163)
    #if XENON_FEATURE_CONTRIBUTOR
    static let kintsugi = palette(.kintsugi, tint: (0x8b500d, 0xffd277), ink: (0x102c42, 0xfff6df),
                                  paper: (0xf8f6ed, 0x081622), mist: (0xd8e6e5, 0x103247), panel: 0x163247)
    static let privateKintsugi: XenonTheme = {
        var theme = palette(.kintsugi, tint: (0x814817, 0xffd483), ink: (0x301f3b, 0xfff3e3),
                            paper: (0xf9f2eb, 0x140f22), mist: (0xe4daec, 0x322341), panel: 0x382843,
                            accents: (0xe7a758, 0x6d4a7e, 0xbc7296))
        theme.privatePorcelain = true
        return theme
    }()
    #endif
    static let t3 = palette(.t3, tint: (0x1b4ed8, 0x7ca6ff), ink: (0x27272a, 0xf5f5f5),
                            paper: (0xfcfcfc, 0x0a0a0a), mist: (0xe9edf5, 0x15171c), panel: 0x191b20)
    static let rewind = palette(.rewind, tint: (0xa43320, 0xff996b), ink: (0x352327, 0xffefda),
                                paper: (0xfff5dd, 0x211c24), mist: (0xf6dfbb, 0x382a30), panel: 0x43343b)
    static let ripple = palette(.ripple, tint: (0x006484, 0x64e6ff), ink: (0x033453, 0xe6faff),
                                paper: (0xe8f8ff, 0x051a35), mist: (0xb3ebfa, 0x063962), panel: 0x103d5f)
    static let orbit = palette(.orbit, tint: (0x6829ae, 0xffc96b), ink: (0x2d174d, 0xf7eeff),
                               paper: (0xf6efff, 0x160e31), mist: (0xe1d5fc, 0x382054), panel: 0x382455)
    static let opal = palette(.opal, tint: (0x933287, 0xffa8e2), ink: (0x391d51, 0xffefff),
                              paper: (0xfcf1ff, 0x201536), mist: (0xe4defd, 0x322450), panel: 0x422958)
    static let alloy = palette(.alloy, tint: (0x354057, 0xd9e4f6), ink: (0x14181e, 0xf2f5fa),
                               paper: (0xf3f5f8, 0x111318), mist: (0xd7dce5, 0x292d36), panel: 0x30343e)
    static let gold = palette(.gold, tint: (0x88510a, 0xffd477), ink: (0x402607, 0xfff3d9),
                              paper: (0xfff6df, 0x211609), mist: (0xf9e6b6, 0x412a0b), panel: 0x463117)
    static let diamond = palette(.diamond, tint: (0x1a51ab, 0x91e2ff), ink: (0x142d50, 0xf1faff),
                                 paper: (0xeff8ff, 0x091632), mist: (0xd0eaff, 0x142e59), panel: 0x203761)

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

extension ThemeCollection {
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
        #if XENON_FEATURE_CONTRIBUTOR
        case .kintsugi: .kintsugi
        #endif
        case .t3: .t3
        }
    }

    var privateVariant: XenonTheme {
        switch self {
        case .standard: .privateDefault
        case .christmas: .privateChristmas
        #if XENON_FEATURE_CONTRIBUTOR
        case .kintsugi: .privateKintsugi
        #endif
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
