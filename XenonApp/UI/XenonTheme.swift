import SwiftUI
import XenonCore

extension XenonTheme.Collection {
    static var appearanceDate: Date { appearanceDate(in: .standard) }

    static func appearanceDate(in defaults: UserDefaults) -> Date {
        #if DEBUG && targetEnvironment(simulator)
        // Preview seasonal layouts without changing the simulator's system clock.
        if let value = defaults.string(forKey: "xenon.appearance.previewDate"),
           let date = try? Date(value, strategy: .iso8601) { return date }
        #endif
        return .now
    }

    @MainActor var available: Self { available(in: .shared) }

    @MainActor func available(in store: SupportStore) -> Self { store.drawnAccess.offers(self) ? self : .standard }

    func apply(in defaults: UserDefaults = .standard, at date: Date? = nil) {
        save(in: defaults, at: date ?? Self.appearanceDate(in: defaults))
    }
}

extension XenonTheme {
    /// Match the result of applying a theme, without clearing the saved start-page background.
    var previewingBackground: XenonTheme {
        var preview = self
        preview.ownsBackground = true
        return preview
    }

    /// No override means the start page follows the browser, including a later theme change.
    @MainActor func background(_ choice: Collection?, support: SupportStore = .shared) -> XenonTheme {
        ownsBackground ? self : choice?.available(in: support).palette ?? self
    }

    /// Keep the winter landscape behind native content. Other collections keep their plain sheet canvas.
    @ViewBuilder var surfaceCanvas: some View {
        if collection == .christmas { startCanvas() } else { canvas }
    }

    /// GoldSky's rings share a center at (1150, 335.8) in the 2300 × 860 artwork.
    /// Cover both sides of the mark vertically and keep its tips inside the innermost ring.
    func horizonFrame(in size: CGSize, markSize: CGFloat, centerY: CGFloat) -> CGRect {
        guard collection == .gold else {
            let width = max(size.width, size.height * 2.68)
            return CGRect(x: (size.width - width) / 2, y: 0, width: width, height: size.height)
        }
        let scale = max(centerY / 335.8, (size.height - centerY) / (860 - 335.8), markSize / 260)
        return CGRect(x: size.width / 2 - 1150 * scale, y: centerY - 335.8 * scale,
                      width: 2300 * scale, height: 860 * scale)
    }

    /// On wide windows only stretch the outer scenery. The middle 60% contains all the rings.
    func horizon(markSize: CGFloat = 0, centerY: CGFloat? = nil, live: Bool = false) -> some View {
        GeometryReader { proxy in
            let size = proxy.size
            let image = Image(decorative: collection.rawValue + "Sky")
            let frame = horizonFrame(in: size, markSize: markSize, centerY: centerY ?? size.height / 2)
            // Let the compositor resize a single picture. Only a stretched
            // horizon needs to draw and clip separate pieces of the artwork.
            if frame.width >= size.width {
                image.resizable()
                    .frame(width: frame.width, height: frame.height)
                    .position(x: frame.midX, y: frame.midY)
            } else {
                Canvas { context, size in
                    let sky = context.resolve(image)
                    context.draw(sky, in: frame)
                    let edge = (size.width - frame.width * 0.6) / 2
                    let width = edge / 0.2
                    for left in [true, false] {
                        var side = context
                        side.clip(to: Path(CGRect(x: left ? 0 : size.width - edge, y: 0, width: edge, height: size.height)))
                        side.draw(sky, in: CGRect(x: left ? 0 : size.width - width, y: frame.minY,
                                                  width: width, height: frame.height))
                    }
                }
            }
        }
        .clipped()
        .hueRotation(collection == .christmas ? .degrees(markHue) : artworkHue)
        .overlay {
            if live, collection == .christmas { Snowfall() }
        }
        .mask(LinearGradient(stops: [.init(color: .black, location: 0.7), .init(color: .clear, location: 1)],
                             startPoint: .top, endPoint: .bottom))
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// The full-size T3 header is a periodic-table cell. Small favicons keep just the glyph.
    @ViewBuilder func headerMark(size: CGFloat) -> some View {
        if collection == .t3, size >= 40 {
            let unit = size / 80
            let outline = RoundedRectangle(cornerRadius: 10 * unit, style: .continuous)
            ZStack {
                outline.fill(Color(red: 0.025, green: 0.06, blue: 0.16).opacity(0.56))
                outline.strokeBorder(.white.opacity(0.84), lineWidth: 1.6 * unit)
                HStack(alignment: .firstTextBaseline) {
                    Text(verbatim: "54").font(.system(size: 12 * unit, weight: .bold))
                    Spacer(minLength: 0)
                    Text(verbatim: "131.293").font(.system(size: 9 * unit, weight: .medium))
                }
                .padding(.horizontal, 7 * unit)
                .offset(y: -28 * unit)
                mark.frame(width: 52 * unit, height: 52 * unit)
                Text(verbatim: "Xenon")
                    .font(.system(size: 11 * unit, weight: .semibold))
                    .offset(y: 27 * unit)
            }
            .foregroundStyle(.white)
            .environment(\.layoutDirection, .leftToRight)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
        } else {
            mark.frame(width: size, height: size)
        }
    }

    static let window = Color(uiColor: .systemGroupedBackground)

    /// Resolve dynamic Settings tints in the same environment as their white symbols.
    struct GlyphGradient: ShapeStyle {
        let start: Color
        var end: Color?

        func resolve(in environment: EnvironmentValues) -> LinearGradient {
            func fill(_ color: Color) -> Color {
                let source = color.resolve(in: environment)
                let rgb = Collection.glyphFill(SIMD3(source.linearRed, source.linearGreen, source.linearBlue))
                return Color(.sRGBLinear, red: Double(rgb.x), green: Double(rgb.y), blue: Double(rgb.z))
            }
            let first = fill(start)
            return LinearGradient(colors: [first, end.map(fill) ?? first.mix(with: .black, by: 0.12, in: .device)],
                                  startPoint: .topLeading, endPoint: .bottomTrailing)
        }
    }

    func badgeGradient(isPrivate: Bool) -> GlyphGradient {
        GlyphGradient(start: isPrivate ? accents.tertiary : accents.primary, end: accents.secondary)
    }

    /// Controls and notices rise from their resting edge and settle as one piece.
    @MainActor static let rise = AnyTransition.scale(scale: 0.9, anchor: .bottom)
        .combined(with: .offset(y: 16)).combined(with: .opacity)

    /// Fades like `.opacity`, but a view on its way out takes no touch. A page covered while the address is typed
    /// in gets a tap made as the cover fades, not the cover.
    @MainActor static let fade = AnyTransition(Fade())

    private struct Fade: Transition {
        func body(content: Content, phase: TransitionPhase) -> some View {
            content.opacity(phase.isIdentity ? 1 : 0).allowsHitTesting(phase.isIdentity)
        }
    }
}

extension SupportStore {
    /// An override needs an active subscription and access to the specific collection.
    /// Keep the saved choice intact across expiry or a refund.
    func privatePalette(matching regular: XenonTheme.Collection, selection: XenonTheme.Collection?) -> XenonTheme {
        let choice = access.privateTheme(matching: regular, selection: selection)
        var palette = choice.collection.privateVariant
        palette.ownsBackground = choice.ownsBackground
        return palette
    }

    func tipIcon(for collection: XenonTheme.Collection) -> AppIconEntry? {
        access.tipIcon(for: collection)
    }

    func offers(_ collection: XenonTheme.Collection) -> Bool { access.offers(collection) }

    /// The theme someone gets for a saved choice, or nil while StoreKit has yet to say whether it is still unlocked.
    func confirmed(_ collection: XenonTheme.Collection) -> XenonTheme.Collection? {
        access.confirmed(collection, resolved: resolved)
    }

    var availableThemes: [XenonTheme.Collection] {
        XenonTheme.Collection.permanent.filter { offers($0) }
    }
}

extension EnvironmentValues {
    @Entry private var supportOverride: SupportStore?
    @MainActor var supportStore: SupportStore {
        get { supportOverride ?? .shared }
        set { supportOverride = newValue }
    }

    /// The system maps bottom-bar items to the lower end of the vertical rail.
    var bottomSheetRail: Bool {
        if #available(iOS 27.1, *) {
            return toolbarVerticalEdge != nil
        }
        return false
    }

    @Entry var addressProfile: BrowserProfiles.Identity? = nil
    @Entry var profileIcons: SiteIcons? = nil
    @Entry private var regularPalette: XenonTheme = .standard
    @Entry private var privatePalette: XenonTheme = .privateDefault

    // Resolve at the reader so sheets and nested palette overrides inherit live display preferences.
    private func displayed(_ palette: XenonTheme) -> XenonTheme {
        var theme = palette
        theme.reduceTransparency = accessibilityReduceTransparency
        theme.increasedContrast = colorSchemeContrast == .increased
        return theme
    }

    var browserTheme: XenonTheme {
        get { displayed(regularPalette) }
        set { regularPalette = newValue }
    }

    var privateBrowserTheme: XenonTheme {
        get { displayed(privatePalette) }
        set { privatePalette = newValue }
    }

    /// Settings may be presented in the private palette while editing the regular appearance.
    @Entry var christmasWeek = false
    @Entry var profileThemePreview: Binding<XenonTheme.Collection?> = .constant(nil)
    @Entry var regularCollection: XenonTheme.Collection = .standard

    // Recreating the animation on an unrelated environment update invalidates
    // every control that reads it. The curve is fixed for the life of the process.
    private static let browserSpring = Animation.spring(.browser)

    var browserAnimation: Animation? {
        accessibilityReduceMotion ? nil : Self.browserSpring
    }
}

extension Spring {
    /// The curve Xenon's controls move on. What moves beside them, frame by frame, reads it too.
    #if DEBUG && targetEnvironment(simulator)
    // A process runs at a single speed, even while its argument domain is replaced.
    static let fastMotion = ProcessInfo.processInfo.arguments.contains("-xenon.fastMotion") &&
        UserDefaults.standard.bool(forKey: "xenon.fastMotion")
    static let browser = Spring.smooth(duration: fastMotion ? 0.1 : 0.3)
    #else
    static let browser = Spring.smooth(duration: 0.3)
    #endif
}

/// The landscape behind the start page and the address suggestions shown on it, or a plain ground with Artwork off.
struct StartBackdrop<Sky: View>: View {
    @Environment(\.supportStore) private var store
    @Environment(\.browserTheme) private var theme
    @AppStorage(XenonTheme.Collection.groundKey) private var ground: XenonTheme.Collection?
    @AppStorage(StartSection.glowKey) private var artwork = true
    let isPrivate: Bool
    var sparse = false
    /// A launch draws the canvas alone until the page can show its final layout.
    var ready = true
    /// Whether it runs out under the bars. A preview stays inside its card.
    var bleeds = true
    /// What stands over the landscape from its top. The start page's horizon scrolls with its header instead.
    @ViewBuilder let sky: (XenonTheme) -> Sky

    var body: some View {
        let edges: Edge.Set = bleeds ? .all : []
        if artwork {
            let palette = theme.background(ground, support: store)
            Group {
                if ready {
                    palette.startCanvas(sparse: sparse).overlay(alignment: .top) { sky(palette) }
                } else { palette.canvas }
            }
            .ignoresSafeArea(edges: edges)
            .allowsHitTesting(false)
        } else {
            (theme.collection == .standard && !isPrivate ? XenonTheme.window : theme.paper)
                .ignoresSafeArea(edges: edges)
        }
    }
}

extension View {
    func browserPalette(_ palette: XenonTheme) -> some View {
        environment(\.browserTheme, palette).tint(palette.tint)
    }
}
