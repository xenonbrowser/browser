import SwiftUI
import XenonCore

extension EnvironmentValues {
    @Entry var groupedStartCards = false
    @Entry var startPageRegions: (favorites: EdgeInsets, lists: EdgeInsets)?
}

/// Keep the tap animation local to the start page. Settings uses the same mark as a static swatch.
struct StartPageMark: View {
    static let side: CGFloat = 80
    /// The static preview uses the same dimensions without a button or animation state.
    @MainActor
    struct Layout {
        let small: Bool
        var size: CGFloat { small ? 32 : StartPageMark.side }
        var hitSize: CGFloat { max(44, size) }
        var headerHeight: CGFloat { small ? 48 : 132 }
        var skyHeight: CGFloat { headerHeight + (small ? 48 : 80) }

        /// The scrolling header and the resting tab card have different origins
        /// but the same mark, sky and first-row boundary.
        func sky(in palette: XenonTheme, inset: CGFloat, top: CGFloat) -> some View {
            let center = top + hitSize / 2
            return palette.horizon(markSize: size, centerY: center)
                .frame(height: skyHeight + inset)
                #if XENON_FEATURE_CONTRIBUTOR
                .kintsugiSky(palette, center: center, size: size, height: inset + headerHeight)
                #endif
        }

        /// Center the small hit area in its row. Leave room for Gold's rings on short insets.
        func top(in palette: XenonTheme, artwork: Bool, inset: CGFloat) -> CGFloat {
            let padding: CGFloat = small ? (headerHeight - hitSize) / 2 : 14
            let clearance: CGFloat = small ? 4 : 34
            return artwork && palette.collection == .gold ? max(padding, clearance - inset) : padding
        }
    }

    var layout = Layout(small: false)
    @Environment(\.browserTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(BrowserStore.self) private var browser
    @Environment(\.snowpack) private var snow
    @State private var progress = 1.0
    @State private var startAngle = 0.0

    /// A quick second tap starts where the first left off and still lands upright.
    private var angle: Double {
        let t = min(progress / 0.74, 1)
        let eased = t * t * (3 - 2 * t)
        return startAngle + (360 - startAngle) * eased + 16 * progress * sin(.pi * progress)
    }

    var body: some View {
        Button {
            if theme.collection == .christmas { snow?.nudge() }
            browser.haptics.play(.tap)
            guard !reduceMotion else { return }
            startAngle = angle.remainder(dividingBy: 360)
            progress = 0
        } label: {
            TimelineView(.animation(paused: progress >= 1)) { frame in
                let glow = sin(.pi * progress)
                theme.headerMark(size: layout.size)
                    .rotationEffect(.degrees(reduceMotion ? 0 : angle))
                    .scaleEffect(reduceMotion ? 1 : 1 + 0.16 * glow * sin(2 * .pi * progress))
                    .brightness(0.18 * glow)
                    .shadow(color: (theme.collection == .standard ? Color.cyan : theme.primary).opacity(0.85 * glow), radius: 15)
                    .overlay {
                        if !reduceMotion {
                            Self.sparks(progress)
                                .frame(width: 220, height: 144)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                    }
                    .onChange(of: frame.date) { old, new in
                        // A delayed first draw must not skip straight to the end of the spin.
                        let step = min(1.0 / 30, max(0, new.timeIntervalSince(old)))
                        progress = min(1, progress + step / 0.9)
                    }
            }
            .frame(width: layout.hitSize, height: layout.hitSize)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onChange(of: reduceMotion) { if reduceMotion { progress = 1 } }
        .accessibilityLabel("Make Xenon sparkle")
        .help("Make Xenon sparkle")
    }

    private static func sparks(_ progress: Double) -> some View {
        Canvas { context, size in
            guard progress > 0, progress < 1 else { return }
            let colors: [Color] = [.white, .cyan, .yellow, .white, .mint, .pink]
            let star = Path { path in
                path.move(to: CGPoint(x: 0, y: -1))
                for tip in [CGPoint(x: 1, y: 0), CGPoint(x: 0, y: 1), CGPoint(x: -1, y: 0), CGPoint(x: 0, y: -1)] {
                    path.addQuadCurve(to: tip, control: .zero)
                }
            }
            let dot = Path(ellipseIn: CGRect(x: -1, y: -1, width: 2, height: 2))
            for i in 0..<16 {
                let t = min(1, max(0, (progress - Double(i % 3) * 0.07) / 0.86))
                guard t > 0, t < 1 else { continue }
                let angle = Double(i) * .pi / 8 + 0.45 * t
                let radius = 22 + (1 - pow(1 - t, 3)) * (i.isMultiple(of: 2) ? 76 : 54)
                let point = CGPoint(x: size.width / 2 + cos(angle) * radius,
                                    y: size.height / 2 + sin(angle) * radius * 0.63)
                let isStar = i.isMultiple(of: 2)
                let scale = (isStar ? 8.5 : 2.5) * sin(.pi * t)
                let transform = CGAffineTransform(translationX: point.x, y: point.y).scaledBy(x: scale, y: scale)
                context.fill((isStar ? star : dot).applying(transform), with: .color(colors[i % colors.count]))
            }
        }
    }
}

/// Tells when the fold's own animation has brought the lists to rest under Favorites.
private struct FoldArrival: ViewModifier, @MainActor Animatable {
    var progress: CGFloat
    let perform: () -> Void
    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func body(content: Content) -> some View {
        content.onChange(of: progress == 1) { _, arrived in if arrived { perform() } }
    }
}

/// The start page: the sections chosen for it, favorites as tiles and pages as cards, with the full lists a tap
/// on a heading away. Nothing on it is pulled sideways.
struct NewTabView: View {
    @Environment(\.browserAnimation) private var motion
    #if XENON_FEATURE_CONTRIBUTOR
    @Environment(\.colorScheme) private var scheme
    #endif
    @Environment(\.supportStore) private var store
    @Environment(BrowserStore.self) private var browser
    @Environment(\.showSheet) private var show
    @Environment(\.startPageRegions) private var regions
    @Environment(\.browserWindow) private var window
    @Environment(\.dynamicTypeSize) private var typeSize
    @ObservedObject var tab: BrowserTab
    let controlsEdge: VerticalEdge
    let controlsHeight: CGFloat
    let topInset: CGFloat
    let sideInset: CGFloat
    @Environment(\.pageControls) private var controls
    @Environment(\.layoutDirection) private var direction
    /// The parent already sized this pane. Measuring it from inside the scroll view can feed
    /// intermediate widths back into layout during an unfolded rotation.
    private let arrivingWidth: CGFloat
    private var paneWidth: CGFloat { posture.paneWidth }
    private let margins: EdgeInsets
    private let previewInsets: EdgeInsets?
    /// The height of a preview's card, at the size of the display.
    private let previewHeight: CGFloat
    @State private var position: ScrollPosition
    @State private var favoritesPosition: ScrollPosition
    @Namespace private var scrollContent
    @State private var listsTop: CGFloat = 0
    @State private var listOffset: CGFloat?
    /// How a fold divides the page, and the width each part lays out in.
    private struct Posture: Equatable {
        let favorites: EdgeInsets?, lists: EdgeInsets, paneWidth: CGFloat, window: CGSize
    }
    @State private var shown: Posture?
    private var arriving: Posture {
        Posture(favorites: regions?.favorites, lists: regions?.lists ?? margins, paneWidth: arrivingWidth, window: window.size)
    }
    /// iOS lays a fold out inside its own animation. That slides the scroll views with whatever the fold puts in them,
    /// even with Reduce Motion on. Keep the last posture until that layout is over, so the page moves on its own curve.
    private var posture: Posture {
        let arriving = arriving
        guard let shown, shown.window == arriving.window, (shown.favorites == nil) != (arriving.favorites == nil) else {
            return arriving
        }
        return shown
    }
    /// Where the divided page keeps Favorites, until the lists have come to rest under them on the upright page.
    @State private var favoritesArea: EdgeInsets?
    /// The page's column, its side margins, the height its mark and controls stand in, and the gap between them and
    /// the sections below.
    private static let column: CGFloat = 700
    private static let margin: CGFloat = 20
    @AppStorage(StartSection.smallHeaderKey) private var smallHeader = false
    private var mark: StartPageMark.Layout { .init(small: smallHeader) }
    private static let spacing: CGFloat = 10

    init(tab: BrowserTab, controlsEdge: VerticalEdge, controlsHeight: CGFloat,
         topInset: CGFloat = 0, sideInset: CGFloat = 0, paneWidth: CGFloat, previewInsets: EdgeInsets? = nil,
         previewHeight: CGFloat = .infinity, margins: EdgeInsets = EdgeInsets()) {
        self.margins = margins
        self.tab = tab
        self.controlsEdge = controlsEdge
        self.controlsHeight = controlsHeight
        self.topInset = previewInsets?.top ?? topInset
        self.sideInset = previewInsets.map { min($0.leading, $0.trailing) } ?? sideInset
        arrivingWidth = paneWidth
        self.previewInsets = previewInsets
        self.previewHeight = previewHeight
        func restored(_ offset: CGFloat) -> ScrollPosition {
            previewInsets == nil && tab.url == nil && offset > 0 ? ScrollPosition(y: offset) : ScrollPosition(edge: .top)
        }
        _position = State(initialValue: restored(tab.startPageOffset))
        _favoritesPosition = State(initialValue: restored(tab.startPageFavoritesOffset))
    }

    /// When only the front tab has chrome, its neighbours share that placement in the overview.
    private var pillFrame: CGRect? {
        (controls[tab.id] ?? (previewInsets != nil && controls.count == 1 ? controls.values.first : nil))?.rail
    }

    /// The whole column uses the same gutter, regardless of scroll position.
    private var gutter: EdgeInsets {
        guard let pill = pillFrame, paneWidth > 0 else { return EdgeInsets() }
        let left = pill.midX < paneWidth / 2
        let margin = max(20, (paneWidth - 660) / 2)
        let amount = max(0, (left ? pill.maxX : paneWidth - pill.minX) + 10 - margin)
        let leading = left == (direction == .leftToRight)
        return EdgeInsets(top: 0, leading: leading ? amount : 0, bottom: 0, trailing: leading ? 0 : amount)
    }

    @Environment(\.browserTheme) private var theme
    @AppStorage(XenonTheme.Collection.groundKey) private var ground: XenonTheme.Collection?
    @AppStorage(StartSection.glowKey) private var glow = true
    // Move Aside can put the address on a row beyond the old rail. Follow this tab’s
    // actual edge and reach, keeping any extra space its editor needs while typing.
    private var address: (edge: VerticalEdge, height: CGFloat) {
        guard let placement = controls[tab.id] else { return (controlsEdge, controlsHeight) }
        let edge = placement.addressEdge
        let reach = edge == .top ? placement.insets.top : placement.insets.bottom
        let reserved = edge == controlsEdge ? controlsHeight : 0
        return (edge, max(reserved, BrowserLayout.addressRoom(reach: reach)))
    }

    private func contentTop(in area: EdgeInsets) -> CGFloat {
        area.top > 0 ? 0 : topInset + (address.edge == .top ? address.height : 0)
    }
    private var fetchesIcons: Bool { previewInsets == nil && !tab.isPrivate }
    private var backgroundTheme: XenonTheme { theme.background(ground, support: store) }
    @ViewBuilder private var airborneSnow: some View {
        if previewInsets == nil, backgroundTheme.collection == .christmas {
            SnowSurface(resting: tab.url == nil && !tab.editingAddress)
        }
    }
    @Environment(\.tabOverviewPresented) private var overview
    @AppStorage(StartSection.key) private var sections = StartSection.standard
    /// The favorite being changed, or a new one being made.
    @State private var edited: QuickLink?

    var body: some View {
        let arriving = arriving, posture = posture
        let activity = browser.library.suggestedActivity(in: tab)
        let visible = StartSection.named(sections).filter { section in
            switch section {
            case .favorites: browser.privacy.showsFavorites(in: tab)
            case .recent: !activity.visits.isEmpty
            case .recentlyClosed: !activity.closed.isEmpty
            case .bookmarks: !browser.profile.bookmarks.isEmpty
            case .readingList: !browser.profile.readingList.isEmpty
            }
        }
        let sparse = visible.allSatisfy { $0 == .favorites } && browser.profile.shortcuts.count < 4
        let isPreview = previewInsets != nil
        let hasFavorites = visible.contains(.favorites) && !browser.profile.shortcuts.isEmpty
        let separate = hasFavorites && visible.contains { $0 != .favorites } ? posture.favorites : nil
        let lists = posture.lists
        let space = scrollContent
        let firstList = visible.first { $0 != .favorites }
        let offersNotes = browser.profile.updates.owesNotes && !tab.isPrivate
        let offersDefault = !offersNotes && !tab.isPrivate && !browser.hasPendingUpdate && browser.profile.defaultBrowser.showsOffer
        // Across a level fold the lists slide to and from their place under Favorites. Anything else that stands
        // above Favorites, a scrolled page or an upright fold would make them cross, so the page then turns at once.
        let slides = window.size.height > window.size.width && visible.first == .favorites
            && !tab.isPrivate && !offersNotes && !offersDefault
            && max(tab.startPageOffset, tab.startPageFavoritesOffset) < 1
        // The divided and the upright page each build a header and Favorites. Draw only one of them in any frame.
        let divided = separate ?? (slides ? favoritesArea : nil)
        let area = divided ?? lists
        let contentTop = contentTop(in: area)
        let markTop = mark.top(in: backgroundTheme, artwork: glow, inset: contentTop)
        let skyTop = contentTop + area.top + (area.top > 0 ? topInset : 0)
        let skyHeight = mark.skyHeight + skyTop
        let sky = mark.sky(in: backgroundTheme, inset: skyTop, top: skyTop + markTop)
        let ready = browser.tabManager.startPageReady
        let header = { pageHeader(markTop: markTop, separate: separate != nil) }
        ZStack {
            if let divided {
                viewport(in: divided, favorites: true) {
                    header()
                    column(gutter: EdgeInsets()) {
                        section(.favorites, visits: [], closed: [])
                    }
                }
                .transition(.identity)
            }
            // Keep this scroll view mounted when the header and favorites change sides.
            viewport(in: lists) {
                if separate == nil { header().opacity(divided == nil ? 1 : 0).transition(.identity) }
                column(gutter: gutter) {
                    if tab.isPrivate {
                        Label("Private Browsing", systemImage: "hand.raised.fill")
                            .font(.headline)
                            .labelStyle(.titleAndIcon)
                            .padding(.top, 14)
                    }
                    // After an update, what changed leads the page until it is opened or closed. A private tab opens
                    // nothing in a regular one, so it makes no offer.
                    if offersNotes {
                        StartCard(title: "What’s New in Xenon \(BrowserStore.version)",
                                  url: ReleaseNotes.page(BrowserStore.version), icon: Image("AppIconPreview"),
                                  fetches: false, dismiss: ("Close What’s New", { browser[editing: \.updates.owesNotes] = false })) {
                            browser.showReleaseNotes(in: tab)
                        }
                        .padding(.top, 14)
                    } else if offersDefault {
                        StartCard(title: "Make Xenon Your Default Browser", url: nil,
                                  detail: "Links from other apps open here", icon: Image("AppIconPreview"),
                                  fetches: false, dismiss: ("Close Default Browser", browser.profile.defaultBrowser.dismissOffer),
                                  open: browser.openDefaultApps)
                            .padding(.top, 14)
                    }
                    ForEach(visible) { item in
                        if item != .favorites || separate == nil {
                            section(item, visits: activity.visits, closed: activity.closed)
                                .onGeometryChange(for: CGFloat?.self) { proxy in
                                    item == firstList ? proxy.frame(in: .named(space)).minY : nil
                                } action: { top in
                                    if let top, previewInsets == nil { listsTop = top }
                                }
                                .opacity(item == .favorites && divided != nil ? 0 : 1)
                                .transition(item == .favorites ? .identity : .opacity)
                        }
                    }
                }
            }
        }
        // The sky follows the mark as it scrolls, but neither leaf clips the artwork.
        .backgroundPreferenceValue(PageBounds.self) { header in
            StartBackdrop(isPrivate: tab.isPrivate, sparse: sparse, ready: ready, bleeds: !isPreview) { _ in
                if let header {
                    GeometryReader { window in
                        let frame = window[header]
                        sky.frame(width: 2 * max(frame.midX, window.size.width - frame.midX))
                            .position(x: frame.midX, y: skyHeight / 2 + min(0, frame.minY - skyTop))
                    }
                }
                airborneSnow
            }
        }
        .animation(motion, value: smallHeader)
        .task(id: arriving) {
            // SwiftUI starts this task inside the layout that brought the fold.
            while UIView.inheritedAnimationDuration > 0 { await Task.yield() }
            if !Task.isCancelled { withAnimation(motion) { shown = arriving } }
        }
        .onChange(of: separate, initial: true) { _, area in
            if let area { favoritesArea = area }
        }
        .modifier(FoldArrival(progress: separate == nil ? 1 : 0) {
            withTransaction(\.disablesAnimations, true) { favoritesArea = nil }
        })
        .transaction(value: separate != nil) { if !slides { $0.animation = nil } }
        .transformPreference(PageBounds.self) { $0 = nil }
        .transformEnvironment(\.snowpack) { snow in
            if !glow || isPreview || backgroundTheme.collection != .christmas { snow = nil }
        }
        // Startup stays immediate: the page appears in one step.
        .animation(nil, value: ready)
        .task(id: overview?.wrappedValue == false && !browser.hasPendingUpdate ? tab.id : nil) {
            guard let overview, !overview.wrappedValue, browser.profile.defaultBrowser.eligible else { return }
            await browser.prepareDefaultBrowserOffer(in: tab) { !overview.wrappedValue }
        }
        .sheet(item: $edited) { FavoriteEditor(favorite: $0, tab: tab) }
    }

    private func pageHeader(markTop: CGFloat, separate: Bool) -> some View {
        let isPreview = previewInsets != nil
        let ready = browser.tabManager.startPageReady
        let headerTop = smallHeader && address.edge == .top ? address.height : 0
        let headerInset = !separate && (pillFrame?.minY ?? .infinity) < headerTop + 54 ? gutter.trailing : 0
        // Use the free edge when the rail would push Customize into the centered mark.
        let useLeading = smallHeader && headerInset > 0 &&
            paneWidth / 2 < Self.margin + headerInset + 44 + mark.hitSize / 2
        return ZStack(alignment: useLeading ? .topLeading : .topTrailing) {
            StartPageMark(layout: mark)
                .frame(maxWidth: .infinity)
                .padding(.top, markTop)
            customize
                .foregroundStyle(glow ? .white : theme.tint)
                .background(glow ? backgroundTheme.secondary.opacity(0.55) : theme.panel, in: Circle())
                .overlay(Circle().stroke(.white.opacity(0.42)))
                .padding(.trailing, useLeading ? 0 : headerInset)
        }
        .frame(height: mark.headerHeight, alignment: .top)
        .padding(.horizontal, Self.margin)
        .frame(maxWidth: Self.column)
        .frame(maxWidth: .infinity)
        // Use the header's own bounds. Its decorative sky extends behind the first row.
        .background {
            if glow, ready, !isPreview, tab.url == nil {
                SleighRide(isPrivate: tab.isPrivate)
            }
        }
        // The sky and its controls travel as one. The scroll view measures from the
        // resting content origin, so only a pull past that origin needs compensation.
        .visualEffect { content, proxy in
            content.offset(y: isPreview ? 0 : -max(0, proxy.frame(in: .scrollView).minY))
        }
        .anchorPreference(key: PageBounds.self, value: .bounds) { $0 }
        .geometryGroup()
    }

    private func column(gutter: EdgeInsets, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: Self.spacing, content: content)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(gutter)
            .padding(.horizontal, Self.margin)
            .frame(maxWidth: Self.column)
            .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private func viewport(in area: EdgeInsets, favorites: Bool = false,
                          @ViewBuilder content: () -> some View) -> some View {
        let contentTop = contentTop(in: area)
        let sections = browser.tabManager.startPageReady ? content() : nil
        let content = VStack(alignment: .leading, spacing: Self.spacing) { sections }
            .foregroundStyle(theme.ink)
            .buttonStyle(.plain)
            .padding(.bottom, 16)
        if let insets = previewInsets {
            // A scroll view recomputes its safe area as the flying card crosses the status bar.
            // Lay out the same column once in page coordinates and let the card move it as a unit.
            Color.clear.overlay(alignment: .top) {
                content
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, insets.leading)
                    .padding(.trailing, insets.trailing)
                    .offset(y: contentTop - tab.startPageOffset)
            }
            .clipped()
        } else {
            // Extend the sky past the landscape camera margins, keeping controls in the safe area.
            ScrollView {
                content.padding(.horizontal, sideInset)
                    .coordinateSpace(name: scrollContent)
                    .geometryGroup()
            }
            .padding(.horizontal, -sideInset)
            .scrollPosition(favorites ? $favoritesPosition : $position)
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                max(0, geometry.contentOffset.y + geometry.contentInsets.top)
            } action: { _, offset in
                guard tab.url == nil else { return }
                if favorites { tab.startPageFavoritesOffset = offset }
                else { tab.startPageOffset = offset }
            }
            // The new list origin and the scrollable extent can arrive in either order.
            .onChange(of: listsTop) { if !favorites { restoreLists() } }
            .onScrollGeometryChange(for: CGSize.self) { $0.contentSize } action: { _, _ in
                if !favorites { restoreLists() }
            }
            // Save the user's place relative to the lists. During a fold the header and
            // favorites reflow, and the scroll view can report a temporary zero offset.
            .onScrollPhaseChange { previous, phase, context in
                guard !favorites, phase == .idle, previous == .interacting || previous == .decelerating else { return }
                let offset = context.geometry.contentOffset.y + context.geometry.contentInsets.top
                listOffset = offset > listsTop ? offset - listsTop : nil
            }
            // Ignoring the top container edge for artwork also discards the address inset.
            // Reserve it inside the scroll view, just as the non-scrolling preview does.
            .safeAreaPadding(.top, glow ? contentTop : 0)
            #if XENON_FEATURE_CONTRIBUTOR
            .overlay(alignment: .top) {
                if glow, scheme == .light, topInset > 0, backgroundTheme.collection == .kintsugi {
                    theme.statusBarGlaze(inset: topInset)
                }
            }
            #endif
            .ignoresSafeArea(.container, edges: glow ? .top : [])
            .scrollBounceBehavior(.basedOnSize)
            // The address field's keyboard can be up over this page; pulling the page down puts it away, and so
            // does a tap on the page that lands on nothing.
            .scrollDismissesKeyboard(.immediately)
            .onTapGesture {
                UIApplication.shared.hideKeyboard()
            }
            .safeAreaInset(edge: address.edge, spacing: 0) {
                let reservesControls = address.edge == .top ? !glow && area.top == 0 : area.bottom == 0
                Color.clear.frame(height: reservesControls ? address.height : 0)
            }
            .padding(area)
        }
    }

    private func restoreLists() {
        guard let listOffset else { return }
        let target = listsTop + listOffset
        if position.point?.y != target { position.scrollTo(y: target) }
    }

    private var customize: some View {
        BrowserControl(title: "Customize start page", symbol: "slider.horizontal.3") { show(.startPage, tab) }
    }

    private var addFavorite: some View {
        BrowserControl(title: "Add favorite", symbol: "plus") { edited = QuickLink(title: "", address: "") }
    }

    private func section(_ section: StartSection, visits: [HistoryEntry], closed: [TabManager.ClosedTab]) -> some View {
        VStack(alignment: .leading, spacing: Self.spacing) {
            sectionContent(section, visits: visits, closed: closed)
        }
        .geometryGroup()
    }

    @ViewBuilder
    private func sectionContent(_ section: StartSection, visits: [HistoryEntry], closed: [TabManager.ClosedTab]) -> some View {
        switch section {
        case .favorites:
            let addInHeading = browser.profile.shortcuts.count >= 4
            HStack {
                StartHeading(section.title, styled: true, all: browser.profile.shortcuts.isEmpty ? nil : { show(.favorites, tab) })
                if addInHeading {
                    Spacer()
                    addFavorite.foregroundStyle(theme.tint)
                        .background { Circle().fill(theme.panel).frame(width: 32, height: 32) }
                }
            }
            // Large text gives each tile room for its name.
            let tile: CGFloat = typeSize.isAccessibilitySize ? 132 : 68
            let rowSpacing: CGFloat = 14
            // A preview's grid stands outside a scroll view, where it would build every favorite, seen or not. Its
            // tiles start below the header at the least, and are at least an icon and its gap tall.
            let shown = previewInsets == nil ? .max : BrowserLayout.previewFavorites(
                width: min(paneWidth, Self.column) - 2 * Self.margin,
                below: previewHeight - contentTop(in: margins) + tab.startPageOffset - mark.headerHeight - Self.spacing,
                tile: tile, row: FavoriteIcon.side + rowSpacing)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: tile, maximum: tile * 1.4))], alignment: .leading,
                      spacing: rowSpacing) {
                ForEach(browser.profile.shortcuts.prefix(shown)) { favorite in
                    startTile(.favorite(favorite))
                }
                if !addInHeading {
                    addFavorite
                        .foregroundStyle(theme.tint)
                        .frame(width: 60, height: 60)
                        .xenonPanel(radius: 14)
                        .background { SnowCap(radius: 14) }
                        .frame(maxHeight: .infinity, alignment: .top)
                }
            }
        case .recent:
            cards(section, visits, all: .history) { .recent($0.title, $0.url) }
        case .recentlyClosed:
            cards(section, closed, all: .recentlyClosed, item: StartPageTile.Item.closed)
        case .readingList:
            cards(section, browser.profile.readingList, all: .reading, item: StartPageTile.Item.reading)
        case .bookmarks:
            cards(section, browser.profile.bookmarks, all: .bookmarks, item: StartPageTile.Item.bookmark)
        }
    }

    private func startTile(_ item: StartPageTile.Item) -> some View {
        StartPageTile(item: item, tab: tab, browser: browser, fetches: fetchesIcons, interactive: previewInsets == nil)
            .equatable()
    }

    /// Show the first two rows of each nonempty section, with its full list behind the heading.
    @ViewBuilder
    private func cards<Page: Identifiable>(_ section: StartSection, _ pages: [Page], all: BrowserSheet,
                                           item: @escaping (Page) -> StartPageTile.Item) -> some View {
        let available = min(paneWidth, Self.column) - 2 * Self.margin - gutter.leading - gutter.trailing
        let columns = BrowserLayout.cardColumns(3, availableWidth: available, accessibilityText: typeSize.isAccessibilitySize)
        StartHeading(section.title, styled: true, all: { show(all, tab) })
        let items = pages.prefix(columns * BrowserLayout.startCardRows)
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 0), count: columns), spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, page in
                startTile(item(page))
                    .overlay(alignment: .bottom) {
                        if index + columns < items.count { Divider().padding(.horizontal, 12) }
                    }
                    .overlay(alignment: .leading) {
                        if !index.isMultiple(of: columns) {
                            Rectangle().fill(theme.border(0.13)).frame(width: 0.5).padding(.vertical, 14)
                        }
                    }
            }
        }
        .animation(nil, value: columns)
        .environment(\.groupedStartCards, true)
        .background { SnowCap(radius: 22) }
        .background {
            Color.clear.xenonPanel()
                .shadow(color: theme.secondary.opacity(0.055), radius: 8, y: 4)
        }
    }
}

extension StartSection {
    var title: String {
        switch self {
        case .favorites: "Favorites"
        case .recent: "Recent"
        case .recentlyClosed: "Recently Closed"
        case .readingList: "Reading List"
        case .bookmarks: "Bookmarks"
        }
    }

    var symbol: String {
        switch self {
        case .favorites: "star"
        case .recent: "clock"
        case .recentlyClosed: "arrow.uturn.backward.square"
        case .readingList: "eyeglasses"
        case .bookmarks: "book"
        }
    }
}

/// The start page and its address suggestions share the same full-width landscape.
extension XenonTheme {
    func startCanvas(sparse: Bool = false) -> some View {
        canvas
            .overlay {
                GeometryReader { viewport in
                    // Leave room for the private heading and favorites in short windows.
                    let height: CGFloat = sparse ? 442 : 267
                    let room = viewport.size.height
                    let showTown = christmasTown && sparse && room >= height + 350
                    Color.clear.overlay(alignment: christmasTown ? .bottom : .center) {
                        Image(decorative: landscapeAsset)
                            .resizable().scaledToFill().hueRotation(artworkHue)
                    }
                    .frame(height: christmasTown ? min(height, room * 0.65) : height)
                    .clipped()
                    .opacity(showTown ? 0.95 : (sparse && !christmasTown ? 0.78 : 0.53))
                    .mask(LinearGradient(colors: [.clear, .black], startPoint: .top,
                                         endPoint: showTown ? UnitPoint(x: 0.5, y: 0.59) : .bottom))
                    .frame(maxHeight: .infinity, alignment: .bottom)
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// The ground of an error page: the pane's theme, whatever background the start page has of its own.
/// `warning` replaces the theme's light over it.
struct StartGround: View {
    var warning: Color?
    @Environment(\.browserTheme) private var theme
    @Environment(\.colorScheme) private var scheme
    @AppStorage(StartSection.glowKey) private var glow = true

    var body: some View {
        theme.paper
            .overlay {
                if glow {
                    theme.surfaceCanvas
                    light(warning ?? theme.primary)
                    light(warning ?? theme.tertiary).scaleEffect(x: -1).opacity(0.7)
                }
            }
            .ignoresSafeArea()
            .accessibilityHidden(true)
    }

    private func light(_ color: Color) -> some View {
        // A light ground takes less of the colour than a dark one to carry the same glow.
        EllipticalGradient(colors: [color.opacity(scheme == .dark ? 0.34 : 0.24), .clear],
                           center: UnitPoint(x: 0.08, y: 0), endRadiusFraction: 0.8)
    }
}

/// The title over a section of the start page, and of the address suggestions shown on it. One with a full list
/// behind it opens that list.
struct StartHeading: View {
    @Environment(\.browserTheme) private var theme
    let title: String
    var all: (() -> Void)?

    var styled: Bool
    init(_ title: String, styled: Bool = false, all: (() -> Void)? = nil) {
        self.styled = styled
        self.title = title
        self.all = all
    }

    var body: some View {
        let text = Text(title).font(styled ? .title2.bold() : .headline)
            .kerning(-0.35)
        Group {
            if let all {
                Button(action: all) {
                    HStack(spacing: 5) {
                        text
                        Image(systemName: "chevron.right").font(.caption2.weight(.bold)).opacity(0.6)
                    }
                    .browserTapTarget()
                }
                .buttonStyle(.plain)
                .accessibilityLabel(title)
                .accessibilityHint("Opens the full list")
                .help("All " + title)
            } else {
                text.frame(minHeight: 30).accessibilityAddTraits(.isHeader)
            }
        }
        .foregroundStyle(theme.ink)
        .padding(.top, styled ? 12 : 6)
    }
}

/// A page on the start page: its site's icon, its title over two lines and a quieter line. `LibraryRow` is the
/// same page as a row in a list, with a symbol; the start page lays cards of one size side by side, each with
/// the site's own icon.
struct StartCard: View {
    @Environment(\.groupedStartCards) private var grouped
    let title: String
    let url: URL?
    /// The quieter line; the site's name when none is given.
    var detail: String?
    /// A picture to show in place of the site's icon.
    var icon: Image?
    /// Whether the site may be asked for its icon while none is kept.
    let fetches: Bool
    var dismiss: (title: String, action: () -> Void)?
    let open: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let site = url.flatMap(AddressSuggestions.site(of:))
        Button(action: open) {
            HStack(spacing: grouped ? 8 : 10) {
                if let icon {
                    icon.resizable().scaledToFill().frame(width: 36, height: 36)
                        .clipShape(RoundedRectangle(cornerRadius: 36 * 0.23))
                        .accessibilityHidden(true)
                } else if let url {
                    IconTile(url: fetches ? IconTile.siteIcon(host: url.host) : nil, site: site,
                             initial: (site ?? title).prefix(1).uppercased(), size: grouped ? 32 : 36)
                }
                VStack(alignment: .leading, spacing: 2) {
                    // Large text wraps a long title within the card, which grows to hold it.
                    Text(title).font(grouped ? .subheadline.weight(.semibold) : .subheadline.weight(.medium))
                        .minimumScaleFactor(grouped && !typeSize.isAccessibilitySize ? 0.88 : 1)
                        .lineLimit(typeSize.isAccessibilitySize ? 5 : 2)
                    Text(detail ?? site ?? "").font(.caption).foregroundStyle(.secondary)
                        .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                }
                Spacer(minLength: 0)
            }
            .padding(.trailing, dismiss == nil ? 0 : 40)
            .padding(.horizontal, grouped ? 10 : 12)
            .frame(maxWidth: .infinity)
            .padding(.vertical, typeSize.isAccessibilitySize ? 10 : 0)
            .frame(minHeight: grouped ? 72 : 70)
            .background {
                if !grouped { RoundedRectangle(cornerRadius: 20).fill(Color(uiColor: .tertiarySystemFill)) }
            }
            .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title + ", " + (detail ?? site ?? ""))
        .help(title)
        .overlay(alignment: .trailing) {
            if let dismiss {
                BrowserControl(dismissing: dismiss.title, action: dismiss.action)
                    .foregroundStyle(.secondary)
                    .padding(.trailing, 4)
            }
        }
    }
}

/// Reflow the grid and its dividers without rebuilding unchanged links and their menus.
private struct StartPageTile: View, @MainActor Equatable {
    enum Item: Equatable {
        case favorite(QuickLink)
        case recent(String, URL)
        case closed(TabManager.ClosedTab)
        case reading(Bookmark)
        case bookmark(Bookmark)
    }

    let item: Item
    let tab: BrowserTab
    /// Read when a tile is used, so it is no reason to draw the tile again.
    let browser: BrowserStore
    let fetches: Bool
    /// A preview takes no touches, so its tiles carry no menu, editor or drag of their own.
    let interactive: Bool
    @Environment(\.browserTheme) private var theme

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.item == rhs.item && lhs.tab === rhs.tab && lhs.browser === rhs.browser && lhs.fetches == rhs.fetches
            && lhs.interactive == rhs.interactive
    }

    var body: some View {
        switch item {
        case .favorite(let favorite):
            favoriteTile(favorite)
        case .recent(let title, let url):
            card(title, url) { open(url) }
        case .closed(let closed):
            if let url = closed.url {
                card(closed.title, url) { browser.tabManager.reopen(closed, in: tab) }
            }
        case .bookmark(let page):
            card(page.title, page.url, bookmark: page) { open(page.url) }
        case .reading(let page):
            ReadingLink(page: page, tab: tab, open: open) { action in
                StartCard(title: page.title, url: page.url, fetches: fetches, open: action)
                    .overlay(alignment: .topTrailing) {
                        if page.offlineCopy != nil {
                            Image(systemName: "arrow.down.circle.fill").accessibilityLabel("Available offline").padding(6)
                        }
                    }
            }
        }
    }

    /// A page's card. A long press makes a favorite of the page, opens it beside this tab or copies its link.
    private func card(_ title: String, _ url: URL, bookmark: Bookmark? = nil, open: @escaping () -> Void) -> some View {
        StartCard(title: title, url: url, fetches: fetches, open: open)
            .pageActions(title, url, tab: tab, bookmark: bookmark)
    }

    private func open(_ url: URL) {
        browser.openLink(url, in: tab, prefersBundled: true)
    }

    @ViewBuilder private func favoriteTile(_ favorite: QuickLink) -> some View {
        let label = StartTile(title: favorite.title) {
            FavoriteIcon(favorite: favorite, fetches: fetches)
                .shadow(color: theme.secondary.opacity(0.15), radius: 5, y: 3)
        }
        if interactive {
            Button { browser.openSavedLink(favorite.address, in: tab) } label: { label }
                .help(favorite.title)
                .favoriteActions(favorite, tab: tab, startTile: true)
                .draggable(favorite.id.uuidString) {
                    FavoriteIcon(favorite: favorite, fetches: false)
                }
                .dropDestination(for: String.self) { items, _ in
                    guard let source = items.first.flatMap(UUID.init(uuidString:)),
                          let index = browser.profile.shortcuts.firstIndex(where: { $0.id == favorite.id }) else { return false }
                    browser.library.moveFavorite(source, to: index)
                    return true
                }
        } else {
            label
        }
    }
}

/// A site as the start page shows one: its icon over its name.
struct StartTile<Icon: View>: View {
    let title: String
    @ViewBuilder let icon: () -> Icon
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(spacing: 6) {
            icon().background { SnowCap(radius: 14) }
            Text(title).font(.caption).lineLimit(typeSize.isAccessibilitySize ? 3 : 1).multilineTextAlignment(.center)
        }
    }
}

/// A favorite's icon: the one chosen for it, or its site's own, or its initial while the site offers none.
struct FavoriteIcon: View {
    let favorite: QuickLink
    let fetches: Bool
    static let side: CGFloat = 60
    var size: CGFloat = Self.side
    @Environment(\.profileIcons) private var profileIcons

    /// The colours a mark can stand on. A favorite names one by its place, so new ones go at the end.
    static let colours: [(name: String, colour: Color)] = [
        ("Blue", .blue), ("Indigo", .indigo), ("Purple", .purple), ("Pink", .pink), ("Red", .red),
        ("Orange", .orange), ("Green", .green), ("Teal", .teal), ("Gray", .gray),
    ]

    var body: some View {
        tile(profileIcons ?? .shared)
    }

    static func picture(_ data: Data, id: String, title: String, size: CGFloat, icons: SiteIcons) -> some View {
        ObservingIcons(icons: icons, key: id) { icons in
            Color.clear.frame(width: size, height: size)
                .overlay {
                    if let picture = icons.picture(id: id, source: data) {
                        Image(uiImage: picture).resizable().scaledToFill()
                    } else {
                        Text(title.prefix(1).uppercased()).font(.headline)
                            .task(id: data) { await icons.prepare(id: id, source: data) }
                    }
                }
        }
    }

    private func tile(_ icons: SiteIcons) -> some View {
        Group {
            if case .mark(let mark, let colour) = favorite.icon {
                Text(mark)
                    .font(.system(size: size * 0.42, weight: .semibold))
                    .minimumScaleFactor(0.5)
                    .foregroundStyle(.white)
                    .frame(width: size, height: size)
                    .background(Self.colours[Self.colours.indices.contains(colour) ? colour : 0].colour.gradient)
            } else if case .picture(let data) = favorite.icon {
                Self.picture(data, id: favorite.id.uuidString, title: favorite.title, size: size, icons: icons)
            } else {
                // The icon is the one kept from a visit, or the site's own apple-touch-icon, asked for once
                // and never from a private tab.
                let address = BrowserAddressResolver.resolveSaved(favorite.address)
                IconTile(url: fetches ? IconTile.siteIcon(host: address?.host) : nil,
                         site: address.flatMap(AddressSuggestions.site),
                         initial: favorite.title.prefix(1).uppercased(), size: size)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: size * 0.23))
        .accessibilityHidden(true)
    }
}
