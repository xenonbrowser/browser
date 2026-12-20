import ImageIO
import PhotosUI
import SwiftUI
import XenonCore

extension EnvironmentValues {
    @Entry var groupedStartCards = false
}

/// Keep the tap animation local to the start page. Settings uses the same mark as a static swatch.
struct StartPageMark: View {
    static let side: CGFloat = 80
    @Environment(\.browserTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @EnvironmentObject private var browser: BrowserStore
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
            startAngle = angle.remainder(dividingBy: 360)
            progress = 0
            browser.haptics.play(.tap)
        } label: {
            TimelineView(.animation(paused: progress >= 1)) { frame in
                let glow = sin(.pi * progress)
                theme.headerMark(size: Self.side)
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
            .frame(width: Self.side, height: Self.side)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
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

/// The start page: the sections chosen for it, favorites as tiles and pages as cards, with the full lists a tap
/// on a heading away. Nothing on it is pulled sideways.
struct NewTabView: View {
    @EnvironmentObject private var browser: BrowserStore
    @Environment(\.showSheet) private var show
    @Environment(\.horizontalSizeClass) private var width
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
    let paneWidth: CGFloat
    private let previewInsets: EdgeInsets?
    /// The height of a preview's card, at the size of the display.
    private let previewHeight: CGFloat
    @State private var position: ScrollPosition
    /// The page's column, its side margins, the height its mark and controls stand in, and the gap between them and
    /// the sections below.
    private static let column: CGFloat = 700
    private static let margin: CGFloat = 20
    private static let header: CGFloat = 132
    private static let spacing: CGFloat = 10

    init(tab: BrowserTab, controlsEdge: VerticalEdge, controlsHeight: CGFloat,
         topInset: CGFloat = 0, sideInset: CGFloat = 0, paneWidth: CGFloat = 0, previewInsets: EdgeInsets? = nil,
         previewHeight: CGFloat = .infinity) {
        self.tab = tab
        self.controlsEdge = controlsEdge
        self.controlsHeight = controlsHeight
        self.topInset = previewInsets?.top ?? topInset
        self.sideInset = previewInsets.map { min($0.leading, $0.trailing) } ?? sideInset
        self.paneWidth = paneWidth
        self.previewInsets = previewInsets
        self.previewHeight = previewHeight
        _position = State(initialValue: previewInsets == nil && tab.url == nil && tab.startPageOffset > 0
                          ? ScrollPosition(y: tab.startPageOffset) : ScrollPosition(edge: .top))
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
    private var contentTop: CGFloat { topInset + (controlsEdge == .top ? controlsHeight : 0) }
    private var fetchesIcons: Bool { previewInsets == nil && !tab.isPrivate }
    private var backgroundTheme: XenonTheme { theme.background(ground) }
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
        let activity = browser.suggestedActivity(in: tab)
        let visible = StartSection.named(sections).filter { section in
            switch section {
            case .favorites: browser.showsFavorites(in: tab)
            case .recent: !activity.visits.isEmpty
            case .recentlyClosed: !activity.closed.isEmpty
            case .bookmarks: !browser.bookmarks.isEmpty
            case .readingList: !browser.readingList.isEmpty
            }
        }
        let sparse = visible.allSatisfy { $0 == .favorites } && browser.shortcuts.count < 4
        let isPreview = previewInsets != nil
        // A short top inset in landscape must still leave room for the top of Gold's circle.
        let markTop = glow && backgroundTheme.collection == .gold ? max(14, 34 - contentTop) : 14
        let markCenter = contentTop + markTop + StartPageMark.side / 2
        // A launch draws the canvas alone until the page can show its final layout, then all of it at once.
        let ready = browser.startPageReady
        viewport {
            VStack(alignment: .leading, spacing: Self.spacing) {
                ZStack(alignment: .topTrailing) {
                    StartPageMark()
                        .frame(maxWidth: .infinity)
                        .padding(.top, markTop)
                    customize
                        .foregroundStyle(glow ? .white : theme.tint)
                        .background(glow ? backgroundTheme.secondary.opacity(0.55) : theme.panel, in: Circle())
                        .overlay(Circle().stroke(.white.opacity(0.42)))
                        .padding(.trailing, (pillFrame?.minY ?? .infinity) < 54 ? gutter.trailing : 0)
                }
                .frame(height: Self.header, alignment: .top)
                .padding(.horizontal, Self.margin)
                .frame(maxWidth: Self.column)
                .frame(maxWidth: .infinity)
                // Use the header's own bounds. Its decorative sky extends behind the first row.
                .background {
                    if glow, ready, !isPreview, tab.url == nil {
                        SleighRide(isPrivate: tab.isPrivate)
                    }
                }
                .background(alignment: .top) {
                    if glow {
                        backgroundTheme.horizon(markSize: StartPageMark.side, centerY: markCenter)
                            .overlay { airborneSnow }
                            .padding(.horizontal, -sideInset)
                            .frame(height: 212 + contentTop).offset(y: -contentTop)
                    }
                }
                // The sky and its controls travel as one. The scroll view measures from the
                // resting content origin, so only a pull past that origin needs compensation.
                .visualEffect { content, proxy in
                    content.offset(y: isPreview ? 0 : -max(0, proxy.frame(in: .scrollView).minY))
                }
                VStack(alignment: .leading, spacing: 10) {
                    if tab.isPrivate {
                        Label("Private Browsing", systemImage: "hand.raised.fill")
                            .font(.headline)
                            .labelStyle(.titleAndIcon)
                            .padding(.top, 14)
                    }
                    // After an update, what changed leads the page until it is opened or closed. A private tab opens
                    // nothing in a regular one, so it makes no offer.
                    if browser.owesNotes, !tab.isPrivate {
                        StartCard(title: "What’s New in Xenon \(BrowserStore.version)",
                                  url: ReleaseNotes.page(BrowserStore.version), icon: Image("AppIconPreview"),
                                  fetches: false, dismiss: ("Close What’s New", { browser.owesNotes = false })) {
                            browser.showReleaseNotes(in: tab)
                        }
                        .padding(.top, 14)
                    } else if !tab.isPrivate, !browser.hasPendingUpdate, browser.defaultBrowser.showsOffer {
                        StartCard(title: "Make Xenon Your Default Browser", url: nil,
                                  detail: "Links from other apps open here", icon: Image("AppIconPreview"),
                                  fetches: false, dismiss: ("Close Default Browser", browser.defaultBrowser.dismissOffer),
                                  open: browser.openDefaultApps)
                            .padding(.top, 14)
                    }
                    ForEach(visible) { section($0, visits: activity.visits, closed: activity.closed) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(gutter)
                .padding(.horizontal, Self.margin)
                .frame(maxWidth: Self.column)
                .frame(maxWidth: .infinity)
            }
            .foregroundStyle(theme.ink)
            .buttonStyle(.plain)
            .padding(.bottom, 16)
        }
        .background {
            if glow {
                Group {
                    if ready {
                        backgroundTheme.startCanvas(sparse: sparse)
                            .overlay { airborneSnow }
                    } else { backgroundTheme.canvas }
                }
                .ignoresSafeArea(edges: isPreview ? [] : .all)
                .allowsHitTesting(false)
            } else {
                (theme.collection == .standard && !tab.isPrivate ? XenonTheme.window : theme.paper)
                    .ignoresSafeArea(edges: isPreview ? [] : .all)
            }
        }
        .transformEnvironment(\.snowpack) { snow in
            if !glow || isPreview || backgroundTheme.collection != .christmas { snow = nil }
        }
        // Startup stays immediate: the page appears in one step.
        .animation(nil, value: ready)
        .task(id: overview?.wrappedValue == false && !browser.hasPendingUpdate ? tab.id : nil) {
            guard let overview, !overview.wrappedValue, browser.defaultBrowser.eligible else { return }
            await browser.prepareDefaultBrowserOffer(in: tab) { !overview.wrappedValue }
        }
        .sheet(item: $edited) { FavoriteEditor(favorite: $0, tab: tab) }
    }

    @ViewBuilder
    private func viewport<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        let content = browser.startPageReady ? content() : nil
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
            }
            .padding(.horizontal, -sideInset)
            .scrollPosition($position)
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                max(0, geometry.contentOffset.y + geometry.contentInsets.top)
            } action: { _, offset in
                if tab.url == nil { tab.startPageOffset = offset }
            }
            // Ignoring the top container edge for artwork also discards the address inset.
            // Reserve it inside the scroll view, just as the non-scrolling preview does.
            .safeAreaPadding(.top, glow ? contentTop : 0)
            .ignoresSafeArea(.container, edges: glow ? .top : [])
            .scrollBounceBehavior(.basedOnSize)
            // The address field's keyboard can be up over this page; pulling the page down puts it away, and so
            // does a tap on the page that lands on nothing.
            .scrollDismissesKeyboard(.immediately)
            .onTapGesture {
                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            }
            .safeAreaInset(edge: controlsEdge, spacing: 0) {
                Color.clear.frame(height: glow && controlsEdge == .top ? 0 : controlsHeight)
            }
        }
    }

    private var customize: some View {
        BrowserControl(title: "Customize start page", symbol: "slider.horizontal.3") { show(.startPage, tab) }
    }

    private var addFavorite: some View {
        BrowserControl(title: "Add favorite", symbol: "plus") { edited = QuickLink(title: "", address: "") }
    }

    @ViewBuilder
    private func section(_ section: StartSection, visits: [HistoryEntry], closed: [BrowserStore.ClosedTab]) -> some View {
        switch section {
        case .favorites:
            let addInHeading = browser.shortcuts.count >= 4
            HStack {
                StartHeading(section.title, styled: true, all: browser.shortcuts.isEmpty ? nil : { show(.favorites, tab) })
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
                below: previewHeight - contentTop + tab.startPageOffset - Self.header - Self.spacing,
                tile: tile, row: FavoriteIcon.side + rowSpacing)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: tile, maximum: tile * 1.4))], alignment: .leading,
                      spacing: rowSpacing) {
                ForEach(browser.shortcuts.prefix(shown)) { favorite in
                    FavoriteTile(favorite: favorite, tab: tab, browser: browser, fetches: fetchesIcons,
                                 interactive: previewInsets == nil)
                        .equatable()
                }
                if !addInHeading {
                    addFavorite
                        .foregroundStyle(theme.tint)
                        .frame(width: 60, height: 60)
                        .background(theme.panel, in: RoundedRectangle(cornerRadius: 14))
                        .background { SnowCap(radius: 14) }
                        .frame(maxHeight: .infinity, alignment: .top)
                }
            }
        case .recent:
            cards(section, visits, all: .history) { visit in card(visit.title, visit.url) { open(visit.url) } }
        case .recentlyClosed:
            cards(section, closed, all: .recentlyClosed) { closed in
                if let url = closed.url {
                    card(closed.title, url) { browser.reopen(closed, in: tab) }
                }
            }
        case .readingList:
            cards(section, browser.readingList, all: .reading) { page in
                ReadingLink(page: page, tab: tab, open: open) { action in
                    StartCard(title: page.title, url: page.url, fetches: fetchesIcons, open: action)
                        .overlay(alignment: .topTrailing) {
                            if page.offlineCopy != nil {
                                Image(systemName: "arrow.down.circle.fill").accessibilityLabel("Available offline").padding(6)
                            }
                        }
                }
            }
        case .bookmarks:
            cards(section, browser.bookmarks, all: .bookmarks) { page in card(page.title, page.url, bookmark: page) { open(page.url) } }
        }
    }

    /// Show the first two rows of each nonempty section, with its full list behind the heading.
    @ViewBuilder
    private func cards<Page: Identifiable, Card: View>(_ section: StartSection, _ pages: [Page],
                                                       all: BrowserSheet? = nil,
                                                       @ViewBuilder card: @escaping (Page) -> Card) -> some View {
        // A folded Duo and a phone hold two cards side by side; anything wider holds three.
        let columns = BrowserLayout.cardColumns(width == .compact ? 2 : 3,
                                                accessibilityText: typeSize.isAccessibilitySize)
        StartHeading(section.title, styled: true, all: all.map { list in { show(list, tab) } })
        let items = pages.prefix(columns * BrowserLayout.startCardRows)
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 0), count: columns), spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, page in
                card(page)
                    .overlay(alignment: .bottom) {
                        if index + columns < items.count { Divider().padding(.horizontal, 12) }
                    }
                    .overlay(alignment: .leading) {
                        if !index.isMultiple(of: columns) {
                            Rectangle().fill(theme.ink.opacity(0.13)).frame(width: 0.5).padding(.vertical, 14)
                        }
                    }
            }
        }
        .environment(\.groupedStartCards, true)
        .background { SnowCap(radius: 22) }
        .background {
            RoundedRectangle(cornerRadius: 22).fill(theme.panel)
                .shadow(color: theme.secondary.opacity(0.055), radius: 8, y: 4)
        }
    }

    /// A page's card. A long press makes a favorite of the page, opens it beside this tab or copies its link.
    private func card(_ title: String, _ url: URL, bookmark: Bookmark? = nil, open: @escaping () -> Void) -> some View {
        StartCard(title: title, url: url, fetches: fetchesIcons, open: open)
            .pageActions(title, url, tab: tab, bookmark: bookmark)
    }

    private func open(_ url: URL) {
        browser.openLink(url, in: tab, prefersBundled: true)
    }
}

/// A favorite's icon, name and address, the same for a new one and for one that is kept. A new one can be
/// filled in from what is open, visited most or bookmarked instead of being typed, and changed before it is
/// added.
struct FavoriteEditor: View {
    @Environment(\.browserAnimation) private var motion
    @EnvironmentObject private var browser: BrowserStore
    @Environment(\.dismiss) private var dismiss
    @State var favorite: QuickLink
    @State var bookmark: Bookmark? = nil
    let tab: BrowserTab?
    private var isPrivate: Bool { tab?.isPrivate == true }
    @State private var offers: [FavoriteOffers] = []
    @State private var photo: PhotosPickerItem?
    /// Whether a chosen photo is still on its way, as one kept in iCloud can be for a while.
    @State private var photos = FavoritePhoto()

    private var isNew: Bool { bookmark == nil && !browser.shortcuts.contains { $0.id == favorite.id } }

    var body: some View {
        NavigationStack {
            Form {
                if bookmark != nil {
                    Section { fields }
                    Picker("Folder", selection: Binding(get: { bookmark?.path ?? [] }, set: { bookmark?.path = $0 })) {
                        Text("Bookmarks").tag(Bookmark.Path())
                        ForEach(browser.folders, id: \.self) { path in
                            Text(path.map(\.label).joined(separator: " › ")).tag(path)
                        }
                    }
                } else {
                    icon
                }
                ForEach(isNew ? offers : []) { offer in
                    Section(offer.title) {
                        ForEach(offer.pages) { page in
                            let isChosen = favorite.address == page.url.absoluteString
                            LibraryRow(title: page.title, url: page.url,
                                       accessory: isChosen ? "checkmark.circle.fill" : "arrow.up.left.circle") { _ in
                                favorite.title = page.title
                                favorite.address = page.url.absoluteString
                                // Letters chosen before there was a name start from this one.
                                if case .mark("", let colour) = favorite.icon {
                                    favorite.icon = .mark(String(page.title.prefix(1)).uppercased(), colour: colour)
                                }
                            }
                            .environment(\.libraryTint, BrowserSheet.favorites.libraryTint)
                            .animation(motion, value: isChosen)
                            .accessibilityAddTraits(isChosen ? .isSelected : [])
                            .accessibilityHint("Fills in the name and address")
                        }
                    }
                }
                if !isNew, bookmark == nil {
                    Button("Remove from Favorites", systemImage: "star.slash", role: .destructive) {
                        browser.removeShortcut(favorite)
                        dismiss()
                    }
                    .labelStyle(.titleAndIcon)
                }
            }
            .settingsPage(bookmark != nil ? "Edit Bookmark" : isNew ? "Add favorite" : "Edit Favorite")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    BrowserControl(dismissing: "Close") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isNew ? "Add" : "Save", action: keep).disabled(kept == nil || photos.loading || (bookmark != nil && destination == nil))
                }
            }
        }
        .presentationDetents(isNew && offers.isEmpty ? [.medium, .large] : [.large])
        .onAppear {
            if isNew, let tab { offers = browser.favoriteOffers(in: tab) }
        }
        .onReceive(browser.profile.folderRenamed) { renamed in
            if let path = bookmark?.path { bookmark?.path = renamed(path) }
        }
        .onDisappear { photos.reset() }
    }

    private var photoSelection: Binding<PhotosPickerItem?> {
        Binding { photo } set: { chosen in
            photo = chosen
            guard let chosen else { photos.reset(); return }
            photos.load { try? await chosen.loadTransferable(type: Data.self) } apply: { favorite.icon = $0 }
        }
    }

    /// The favorite as it would be kept: trimmed, and without a picture that was never chosen. `nil` while it
    /// lacks a name or an address.
    private var kept: QuickLink? {
        var kept = favorite
        kept.title = kept.title.trimmingCharacters(in: .whitespacesAndNewlines)
        kept.address = kept.address.trimmingCharacters(in: .whitespacesAndNewlines)
        if case .mark(let mark, _) = kept.icon, mark.isEmpty { kept.icon = nil }
        if case .picture(let data) = kept.icon, data.isEmpty { kept.icon = nil }
        return kept.title.isEmpty || kept.address.isEmpty ? nil : kept
    }

    private func keep() {
        guard let kept else { return }
        if var page = bookmark {
            guard let destination else { return }
            page.title = kept.title
            page.url = destination
            browser.keepBookmark(page)
        } else {
            browser.keepShortcut(kept)
        }
        dismiss()
    }

    private var destination: URL? {
        guard let resolved = BrowserAddressResolver(savedLink: true).resolveDetailed(favorite.address), resolved.kind == .direct,
              ["http", "https"].contains(resolved.url.scheme?.lowercased() ?? ""),
              !browser.bookmarks.contains(where: { $0.id != bookmark?.id && $0.url == resolved.url }) else { return nil }
        return resolved.url
    }

    private var fields: some View {
        VStack(spacing: 10) {
            TextField("Name", text: $favorite.title)
            Divider()
            TextField("URL", text: $favorite.address)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
        }
    }

    /// The icon as it will show beside the name and address, over the choice of what it is: the site's own, a
    /// mark on a colour or a photo.
    @ViewBuilder
    private var icon: some View {
        Section {
            HStack(spacing: 14) {
                FavoriteIcon(favorite: favorite, fetches: !isPrivate, size: 64)
                fields
            }
            Picker("Icon", selection: Binding {
                switch favorite.icon {
                case nil: 0
                case .mark: 1
                case .picture: 2
                }
            } set: { kind in
                photoSelection.wrappedValue = nil
                withAnimation(motion) {
                    favorite.icon = [nil, .mark(String(favorite.title.prefix(1)).uppercased(), colour: 0),
                                     .picture(Data())][kind]
                }
            }) {
                Text("Site Icon").tag(0)
                Text("Letters").tag(1)
                Text("Photo").tag(2)
            }
            .pickerStyle(.segmented)
            switch favorite.icon {
            case .mark(let mark, let colour):
                TextField("Emoji or letters", text: Binding { mark } set: {
                    favorite.icon = .mark(String($0.prefix(2)), colour: colour)
                })
                .autocorrectionDisabled()
                HStack(spacing: 0) {
                    ForEach(Array(FavoriteIcon.colours.enumerated()), id: \.offset) { place, choice in
                        Button { withAnimation(motion) { favorite.icon = .mark(mark, colour: place) } } label: {
                            Circle().fill(choice.colour.gradient).frame(width: 26, height: 26)
                                .padding(3)
                                .overlay { if place == colour { Circle().strokeBorder(.primary, lineWidth: 2) } }
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(choice.name)
                        .accessibilityAddTraits(place == colour ? .isSelected : [])
                    }
                }
            case .picture:
                PhotosPicker(selection: photoSelection, matching: .images) {
                    Label("Choose Photo", systemImage: "photo").labelStyle(.titleAndIcon)
                }
            case nil:
                EmptyView()
            }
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

/// A mounted start page sleeps between flights. Nothing ticks while the sleigh is offscreen.
struct SleighRide: View {
    @EnvironmentObject private var browser: BrowserStore
    static let key = "xenon.appearance.sleigh"
    @AppStorage(SleighRide.key) private var enabled = true
    @Environment(\.regularCollection) private var regular
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.tabOverviewPresented) private var overview
    @State private var departure: (date: Date, rider: Rider)?
    let isPrivate: Bool

    enum Rider: String {
        case santa = "Santa", grinch = "Grinch", jack = "Jack"

        var animal: String {
            switch self {
            case .santa: "Reindeer"
            case .grinch: "Max"
            case .jack: "Zero"
            }
        }

        /// Count departures only. A cancelled wait or private visit leaves no trace.
        static func depart(isPrivate: Bool, in defaults: UserDefaults = .standard) -> Self {
            if isPrivate { return .jack }
            let key = "xenon.appearance.sleigh.regularCount"
            let count = (defaults.integer(forKey: key) + 1) % 10
            defaults.set(count, forKey: key)
            return count == 0 ? .grinch : .santa
        }
    }

    var body: some View {
        if enabled, regular == .christmas, phase == .active, !reduceMotion, overview?.wrappedValue == false {
            Color.clear.overlay {
                if let departure {
                    TimelineView(.animation(minimumInterval: 1.0 / 30)) { frame in
                        let time = max(0, frame.date.timeIntervalSince(departure.date))
                        Self.scene(rider: departure.rider, time: time)
                    }
                }
            }
            .clipped()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .task(id: isPrivate) {
                // A short visit occasionally catches a crossing too. Never interrupt a new tab immediately.
                var delay = Int.random(in: 0..<16) == 0 ? Int.random(in: 4...9) : Int.random(in: 150...300)
                defer { departure = nil }
                while !Task.isCancelled {
                    do {
                        try await Task.sleep(for: .seconds(delay))
                        departure = (.now, .depart(isPrivate: isPrivate, in: browser.profile.defaults))
                        try await Task.sleep(for: .seconds(9))
                        departure = nil
                        delay = Int.random(in: 240...480)
                    } catch { return }
                }
            }
        }
    }

    // One bound from extension through forefoot contact, gathering, hind push and flight.
    // Each pose specifies the three bone angles from vertical, in degrees, with fixed bone lengths.
    private static let fore: [SIMD3<Double>] = [
        [24, 69, 58], [8, 46, 24], [-17, 19, -6], [-42, -10, -38],
        [-52, 17, -72], [-43, 54, -89], [-25, 78, -66], [4, 81, 2]
    ]
    private static let hind: [SIMD3<Double>] = [
        [-27, -78, -64], [-5, -87, -52], [26, -80, -20], [55, -48, 21],
        [59, -19, 28], [37, -25, 4], [12, -48, -24], [-13, -70, -48]
    ]

    private static func stride(_ poses: [SIMD3<Double>], phase: Double) -> SIMD3<Double> {
        let cursor = phase * Double(poses.count)
        let i = Int(cursor) % poses.count
        let t = cursor - floor(cursor)
        let a = poses[(i + poses.count - 1) % poses.count], b = poses[i]
        let c = poses[(i + 1) % poses.count], d = poses[(i + 2) % poses.count]
        // Cyclic Hermite interpolation keeps angular velocity continuous through every pose.
        let start = b * ((2 * t - 3) * t * t + 1)
        let end = c * ((3 - 2 * t) * t * t)
        let approach = (c - a) * (0.5 * t * (1 - t) * (1 - t))
        let departure = (d - b) * (0.5 * t * t * (t - 1))
        return (start + end + approach + departure) * (.pi / 180)
    }

    private static func legs(in context: inout GraphicsContext, cycle: Double, dog: Bool) {
        for near in [false, true] {
            let coat = near ? Color(red: 0.58, green: 0.29, blue: 0.14) : Color(red: 0.32, green: 0.15, blue: 0.09)
            for front in [false, true] {
                let lead = near ? 0 : (dog ? 0.10 : 0.075)
                let phase = cycle + lead + (dog && !front ? 0.075 : 0)
                let angles = stride(front ? fore : hind, phase: phase)
                let lengths: SIMD3<Double> = front ? [11, 14, 12] : [14, 13, 12]
                var point = CGPoint(x: (front ? 61 : 24) + (near ? 2 : -2), y: 68)
                for joint in 0...2 {
                    let length = lengths[joint] * (dog ? 0.84 : 1)
                    let next = CGPoint(x: point.x + sin(angles[joint]) * length,
                                       y: point.y + cos(angles[joint]) * length)
                    var segment = Path()
                    segment.move(to: point)
                    segment.addLine(to: next)
                    context.stroke(segment, with: .color(coat),
                                   style: StrokeStyle(lineWidth: [9, 5.5, 4][joint], lineCap: .round))
                    point = next
                }
                var foot = context
                foot.translateBy(x: point.x, y: point.y)
                foot.rotate(by: .radians(-angles.z * 0.62))
                let sole = CGRect(x: -2.6, y: -1.8, width: 7.5, height: 5.4)
                foot.fill(Path(roundedRect: sole, cornerRadius: dog ? 2.7 : 1),
                          with: .color(dog ? coat : Color(red: 0.13, green: 0.08, blue: 0.15)))
            }
        }
    }

    static func scene(rider: Rider, time: Double) -> some View {
        Canvas { context, size in
            let single = rider != .santa
            let length: CGFloat = single ? 296 : 420
            let scale = min(0.32, size.width * 0.32 / length, size.height / 420)
            let t = time / 9
            let x = -length * scale + (size.width + scale * length) * t
            let y = size.height * 0.56 - scale * (70 + 26 * sin(t * .pi))
            let beat = time * 2 * Double.pi / (rider == .jack ? 2.4 : rider == .grinch ? 0.78 : 1.08)
            if single {
                context.translateBy(x: size.width, y: 0)
                context.scaleBy(x: -1, y: 1)
            }
            context.translateBy(x: x, y: y)
            context.scaleBy(x: scale, y: scale)
            let bob = 2.8 * sin(beat / 2 - 1.7)
            let animal = context.resolve(Image(decorative: "Christmas" + rider.animal))
            var harness = CGPoint(x: 123, y: 88 + bob)
            for index in 0..<(single ? 1 : 2) {
                let phase = beat + Double(index) * 0.83
                let left = 183.0 + Double(index) * 121
                let lift = rider == .jack ? 13 * cos(phase) : 4 * cos(phase)
                let top = (rider == .grinch ? 32.0 : 13.0) - Double(index) * 12 - lift
                let ratio = rider == .grinch ? 0.88 : 1.0
                var reins = Path()
                let next = CGPoint(x: left + 64 * ratio, y: top + (rider == .jack ? 53 : 60) * ratio)
                reins.move(to: harness)
                reins.addQuadCurve(to: next, control: CGPoint(x: (harness.x + next.x) / 2,
                                                            y: max(harness.y, next.y) + 9))
                harness = next
                context.stroke(reins, with: .color(.init(red: 0.96, green: 0.72, blue: 0.29)), lineWidth: 2.5)
                var team = context
                team.translateBy(x: left, y: top)
                team.scaleBy(x: ratio, y: ratio)
                team.translateBy(x: 43, y: 67)
                team.rotate(by: .degrees(4.2 * sin(phase)))
                team.translateBy(x: -43, y: -67)
                if rider == .jack {
                    let nose = CGPoint(x: 94, y: 39)
                    let glow = Gradient(colors: [.orange, .orange.opacity(0)])
                    team.fill(Path(ellipseIn: CGRect(x: 72, y: 17, width: 44, height: 44)),
                              with: .radialGradient(glow, center: nose, startRadius: 4, endRadius: 22))
                } else {
                    legs(in: &team, cycle: phase / (2 * .pi), dog: rider == .grinch)
                }
                team.draw(animal, in: CGRect(x: 0, y: 0, width: 104, height: 88))
            }
            context.translateBy(x: 0, y: bob)
            context.rotate(by: .degrees(1.5 * sin(beat / 2)))
            let passenger = context.resolve(Image(decorative: "Christmas" + rider.rawValue))
            context.draw(passenger, in: CGRect(x: 18, y: 0, width: 119, height: 110))
            let sleigh = context.resolve(Image(decorative: "ChristmasSleigh"))
            context.draw(sleigh, in: CGRect(x: 0, y: 79, width: 154, height: 66))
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

struct StartGround: View {
    var tint: Color?
    @AppStorage(XenonTheme.Collection.groundKey) private var ground: XenonTheme.Collection?
    @Environment(\.browserTheme) private var theme
    @Environment(\.colorScheme) private var scheme
    @AppStorage(StartSection.glowKey) private var glow = true

    var body: some View {
        XenonTheme.window
            .overlay {
                let palette = theme.background(ground)
                if glow, tint == nil, palette.collection != .standard {
                    LinearGradient(colors: [palette.primary, palette.secondary, palette.tertiary], startPoint: .topLeading, endPoint: .bottomTrailing)
                        .opacity(scheme == .dark ? 0.45 : 0.25)
                        .accessibilityHidden(true)
                } else if glow {
                    let tint = tint ?? theme.tint
                    // A light ground takes less of the colour than a dark one to carry the same glow.
                    let strength = scheme == .dark ? 0.34 : 0.24
                    let light = EllipticalGradient(colors: [tint.opacity(strength), .clear],
                                                   center: UnitPoint(x: 0.08, y: 0), endRadiusFraction: 0.8)
                    ZStack {
                        light
                        light.hueRotation(.degrees(-55)).scaleEffect(x: -1).opacity(0.7)
                    }
                    .accessibilityHidden(true)
                }
            }
            .ignoresSafeArea()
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
                    .frame(minHeight: 30)
                    .contentShape(Rectangle())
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

/// A favorite on the start page. The page is drawn again for every change to its tab and to the store, many times
/// while a new tab opens, and a full page holds every favorite. A tile is only built again when its favorite changes.
private struct FavoriteTile: View, @MainActor Equatable {
    let favorite: QuickLink
    let tab: BrowserTab
    /// Read when a tile is used, so it is no reason to draw the tile again.
    let browser: BrowserStore
    let fetches: Bool
    /// A preview takes no touches, so its tiles carry no menu, editor or drag of their own.
    let interactive: Bool
    @Environment(\.browserTheme) private var theme

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.favorite == rhs.favorite && lhs.tab === rhs.tab && lhs.fetches == rhs.fetches
            && lhs.interactive == rhs.interactive
    }

    var body: some View {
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
                          let index = browser.shortcuts.firstIndex(where: { $0.id == favorite.id }) else { return false }
                    browser.moveFavorite(source, to: index)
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
        ObservingIcons(icons: profileIcons ?? .shared, content: tile)
    }

    static func picture(_ data: Data, title: String, size: CGFloat, icons: SiteIcons) -> some View {
        Color.clear.frame(width: size, height: size)
            .overlay {
                if let picture = icons.picture(for: data) {
                    Image(uiImage: picture).resizable().scaledToFill()
                } else {
                    Text(title.prefix(1).uppercased()).font(.headline)
                }
            }
            .task(id: data) { await icons.prepare([data]) }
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
                Self.picture(data, title: favorite.title, size: size, icons: icons)
            } else {
                // The icon is the one kept from a visit, or the site's own apple-touch-icon, asked for once
                // and never from a private tab.
                let address = AddressResolver.resolve(favorite.address)
                IconTile(url: fetches ? IconTile.siteIcon(host: address?.host) : nil,
                         site: address.flatMap(AddressSuggestions.site),
                         initial: favorite.title.prefix(1).uppercased(), size: size)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: size * 0.23))
        .accessibilityHidden(true)
    }
}

/// Only the latest photo selection can change the icon or enable saving again.
@MainActor @Observable
final class FavoritePhoto {
    private var current: UUID?
    var loading: Bool { current != nil }

    private(set) var failed = false

    func reset() {
        current = nil
        failed = false
    }

    @discardableResult
    func load(_ data: @escaping @MainActor () async -> Data?,
              apply: @escaping @MainActor (QuickLink.Icon) -> Void) -> Task<Void, Never> {
        let request = UUID()
        current = request
        failed = false
        return Task {
            defer { if current == request { current = nil } }
            let source = await data()
            guard current == request, !Task.isCancelled else { return }
            let thumbnail = await Task.detached(priority: .userInitiated) { () -> Data? in
                guard let source, let image = CGImageSourceCreateWithData(source as CFData, nil) else { return nil }
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 240
                ]
                guard let small = CGImageSourceCreateThumbnailAtIndex(image, 0, options as CFDictionary) else { return nil }
                // Only keep the visible square, with transparency but without source metadata.
                let side = min(small.width, small.height)
                let rect = CGRect(x: (small.width - side) / 2, y: (small.height - side) / 2, width: side, height: side)
                guard let square = small.cropping(to: rect) else { return nil }
                let cropped = UIImage(cgImage: square)
                let tile = side > 120 ? cropped.preparingThumbnail(of: CGSize(width: 120, height: 120)) : cropped
                return tile?.pngData()
            }.value
            guard current == request, !Task.isCancelled else { return }
            if let thumbnail { apply(.picture(thumbnail)) }
            else { failed = true }
        }
    }
}
