import SwiftUI
import XenonCore

/// Every open tab as a card, big enough to tell apart. The private tabs and each tab group are pages side by
/// side, and the page a tab shows shrinks into its card and grows back out of it.
struct TabOverview: View {
    @Environment(\.browserTheme) private var regularTheme
    @Environment(\.privateBrowserTheme) private var privateTheme
    private var theme: XenonTheme { showsPrivate ? privateTheme : regularTheme }
    @Environment(BrowserStore.self) private var browser
    @Environment(\.browserAnimation) private var motion
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.layoutDirection) private var direction
    let workspace: BrowserLayout

    /// The status title, bar, search and stack share the controls' leaf in book posture.
    private var controlMargins: EdgeInsets {
        let left = workspace.chrome.minX, right = workspace.primary.maxX - workspace.chrome.maxX
        return EdgeInsets(top: 0, leading: direction == .leftToRight ? left : right,
                          bottom: 0, trailing: direction == .leftToRight ? right : left)
    }
    private var upper: CGRect? { workspace.railTop > 0 ? workspace.regions?.first : nil }
    /// The free run of the status band, where a page's title goes.
    let band: CGRect?
    /// The page doesn't include extra clearance reserved for the overview's own heading.
    let pageInsets: EdgeInsets
    /// The edge a start page keeps clear for the address, and how much of it.
    let addressEdge: VerticalEdge
    let addressRoom: CGFloat
    /// Whether the overview has taken the screen from the page under it; that page's controls fade with it.
    @Binding var covers: Bool
    let openSettings: (Bool) -> Void
    let close: () -> Void
    @State var page: TabSet?
    /// The tab whose page is shrinking into its card or growing out of it.
    @State var flying: BrowserTab?
    /// How much of the screen the flying page fills: all of it at 1, its card at 0.
    @State private var zoom: CGFloat = 1
    @State private var card = CGRect.zero
    @State private var arriving = true
    @State private var cards = CardFrames()
    @State private var tools = TabTools()
    @AppStorage(ToolbarOptions.tabLayoutKey) private var layout = ToolbarOptions.tabLayouts[0]
    private var stacked: Bool { ToolbarOptions.stacksTabs(layout) }

    private var current: TabSet { page ?? TabSet(isPrivate: false, group: browser.tabManager.currentGroup) }

    private func switchGroup(_ id: UUID?) { show(TabSet(isPrivate: false, group: id)) }

    nonisolated fileprivate static let space = "browser.tabOverview"

    private var pages: [TabSet] {
        [TabSet(isPrivate: true, group: nil), TabSet(isPrivate: false, group: nil)]
            + browser.tabManager.groups.map { TabSet(isPrivate: false, group: $0.id) }
    }

    private var showsPrivate: Bool { page?.isPrivate == true }

    /// The band, where the title fits in it.
    private var titleBand: CGRect? {
        BrowserLayout.headingBand(band, accessibilityText: typeSize.isAccessibilitySize)
    }

    /// The tabs on a page, and none of the private page while it is locked.
    private func tabs(on set: TabSet?) -> [BrowserTab] {
        guard let set else { return [] }
        let listed = browser.tabManager.listedTabs(in: set, matching: set == page ? tools.query : "")
        guard let openingFrom = cards.openingFrom else { return listed }
        return listed.filter { openingFrom.contains($0.id) }
    }

    var body: some View {
        GeometryReader { proxy in
            let insets = proxy.safeAreaInsets
            // The whole display, in the coordinates the cards report theirs in.
            let screen = CGRect(x: -insets.leading, y: -insets.top,
                                width: proxy.size.width + insets.leading + insets.trailing,
                                height: proxy.size.height + insets.top + insets.bottom)
            // Adjacent pages coexist during a swipe. Each preview keeps the palette of its own tab.
            let shapeFor: (Bool) -> PageShape = { isPrivate in
                PageShape(screen: screen, safeHeight: proxy.size.height, insets: pageInsets, addressEdge: addressEdge,
                          addressRoom: addressRoom, theme: isPrivate ? privateTheme : regularTheme)
            }
            let shape = shapeFor(showsPrivate)
            Group {
                if tools.search != nil && !(showsPrivate && browser.privacy.privateIsLocked) {
                    // The keyboard can leave less height than one preview. Reuse the list's
                    // readable rows, with the controls beside the field in a short, wide pane.
                    let compact = proxy.size.height < 260 && workspace.chrome.width >= 540
                    VStack(spacing: 0) {
                        HStack(spacing: 0) {
                            TabSearch(tools: $tools)
                            if compact { bar(shape).frame(maxWidth: 340) }
                        }
                        .padding(.bottom, compact ? 4 : 12)
                        TabRows(tabs: tabs(on: page), tools: $tools, compact: compact, close: close)
                        if !compact {
                            if !showsPrivate { undoButton(shape) }
                            bar(shape)
                        }
                    }
                    .padding(controlMargins)
                    .transition(.opacity)
                } else {
                    ScrollViewReader { pager in
                        ScrollView(.horizontal) {
                            LazyHStack(spacing: 0) {
                                ForEach(pages, id: \.self) { set in
                                    let panelShape = shapeFor(set.isPrivate)
                                    panel(set, panelShape)
                                        .environment(\.tabPageShape, panelShape)
                                        .browserPalette(panelShape.theme)
                                        .frame(width: proxy.size.width)
                                }
                            }
                            .scrollTargetLayout()
                        }
                        .scrollClipDisabled(stacked)
                        .scrollTargetBehavior(.paging)
                        .scrollPosition(id: $page)
                        .scrollIndicators(.hidden)
                        .accessibilityIdentifier("browser.previewGrid")
                        // A scroll view starts at its first page whatever its position names, and a display that
                        // folds leaves it between two.
                        .onAppear { pager.settle(on: page) }
                        .onChange(of: proxy.size.width) { pager.settle(on: page) }
                    }
                    .overlay(alignment: .bottom) { bar(shape).padding(controlMargins) }
                }
            }
            .onChange(of: screen, initial: true) { cards.screen = screen }
            .allowsHitTesting(cards.openingFrom == nil)
            .opacity(1 - zoom)
            .background {
                // Cross-fade against a fixed blur. Never filter the moving cards or duplicate their controls.
                if zoom == 1, motion != nil {
                    theme.tabBackdrop(isPrivate: showsPrivate, live: false)
                        .blur(radius: 12, opaque: true)
                        .transition(.opacity)
                }
            }
            .overlay(alignment: .topLeading) {
                ZStack {
                    // Private Browsing can lock while the overview is up, as the app comes back from the background.
                    if let flying, !browser.privacy.isLocked(flying) {
                        TabPreview(tab: flying, shape: shapeFor(flying.isPrivate), inFlight: true)
                            .browserPalette(flying.isPrivate ? privateTheme : regularTheme)
                            .transition(.identity)
                    }
                }
                .flown(to: card, from: screen, radius: shape.radius, zoom: zoom)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
            // Pinching the overview open goes back to the page.
            .simultaneousGesture(MagnifyGesture().onEnded {
                if $0.magnification > 1.25, let tab = browser.tabManager.selectedTab { leave(for: tab, in: screen) }
            })
        }
        .browserPalette(theme)
        .environment(\.tabSupportsSplit, workspace.supportsSplit)
        .coordinateSpace(.named(Self.space))
        .background {
            theme.tabBackdrop(isPrivate: showsPrivate)
        }
        // VoiceOver keeps to the overview while it stands over the browser.
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        .modifier(TabDialogs(tools: $tools, page: current, tabs: tabs(on: page), finish: close, show: switchGroup))
        .task {
            // ponytail: a flying page whose card is too far down the grid to exist yet fades in after a beat.
            if flying != nil { try? await Task.sleep(for: .milliseconds(250)) }
            arrive(at: nil)
        }
    }

    private func show(_ set: TabSet) {
        withAnimation(motion) { page = set }
    }

    /// The flying page shrinks into its card at `frame`; with no card to shrink into, the overview fades in.
    private func arrive(at frame: CGRect?) {
        guard arriving else { return }
        arriving = false
        if let frame { card = frame } else { flying = nil }
        withAnimation(motion) {
            zoom = 0
            covers = true
        } completion: { if zoom == 0 { flying = nil } }
    }

    /// Leave for `tab`: its card grows into the page where that card is on screen, and the overview fades
    /// where it is not.
    private func leave(for tab: BrowserTab?, in screen: CGRect, from source: CGRect? = nil) {
        arriving = false
        guard motion != nil, browser.tabManager.splitTab == nil, let tab, !browser.privacy.isLocked(tab), tab.lastError == nil,
              source != nil || tab.url == nil || tab.snapshots.cachedPreview != nil,
              let frame = source ?? cards.frames[tab.id], frame.intersects(screen) else { return close() }
        flying = tab
        card = frame
        withAnimation(motion) {
            zoom = 1
            covers = false
        } completion: { close() }
    }

    /// Freeze membership before creation or restoration can trigger layout. Otherwise the
    /// restored tab appears twice, once in the stack and again as the expanding page.
    private func open(from source: CGRect?, _ shape: PageShape, action: () -> BrowserTab?) {
        guard cards.openingFrom == nil else { return }
        cards.openingFrom = Set(browser.tabManager.tabs.map(\.id))
        guard let tab = action() else {
            cards.openingFrom = nil
            return
        }
        leave(for: tab, in: shape.screen, from: source)
    }

    private func openTab(in set: TabSet, _ shape: PageShape) {
        open(from: cards.newButton, shape) { browser.tabManager.newTab(in: set) }
    }

    private func undoButton(_ shape: PageShape, includeRecent: Bool = false) -> some View {
        UndoCloseButton(includeRecent: includeRecent) { restore in
            open(from: cards.undoButton, shape) {
                restore()
                return browser.tabManager.selectedTab
            }
        }
        .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named(Self.space)) }) { frame in
            guard frame.width > 0, frame.intersects(shape.screen) else { return }
            let side = frame.height
            cards.undoButton = CGRect(x: frame.midX - side / 2, y: frame.minY, width: side, height: side)
        }
    }

    private func panel(_ set: TabSet, _ shape: PageShape) -> some View {
        let tabs = tabs(on: set)
        let title = !tools.query.isEmpty && set == page ? nil : set.isPrivate ? "Private" : browser.tabManager.groups.first { $0.id == set.group }?.name
        // A long group name wraps at large text sizes instead of running off the screen.
        let heading = title.map {
            Text($0).font(.largeTitle.bold()).lineLimit(typeSize.isAccessibilitySize ? 3 : 1)
                .minimumScaleFactor(titleBand == nil ? 1 : 0.72)
                .accessibilityAddTraits(.isHeader)
        }
        return Group {
            if set.isPrivate && browser.privacy.privateIsLocked {
                // Remove the whole stack immediately, without animating private cards out behind the lock.
                Color.clear
            } else if stacked {
                VStack(alignment: .leading, spacing: 8) {
                    if titleBand == nil { heading.padding(.horizontal, 34) }
                    let canClose = set == page && tools.selection == nil && !tools.sorting
                        && tools.search == nil && !tools.closable(tabs).isEmpty
                    TabStack(tabs: tabs, shape: shape, selected: browser.tabManager.selectedTabID,
                             closeAll: canClose ? { tools.pulledToClose = true } : nil) { tab, focused, departing in
                        card(tab, focused: focused, departing: departing)
                    }
                }
                .padding(.top, 16)
                // Reserve a strip for switching groups without dragging the stack, even with Undo up.
                .padding(.bottom, upper == nil ? 130 : 16)
                // Clip neighbouring stacks at the sides, but let a dismissed card cross the status area.
                .padding(.top, -shape.screen.minY)
                .clipped()
                .padding(.top, shape.screen.minY)
                .frame(height: upper?.height)
                .padding(controlMargins)
                .frame(maxHeight: .infinity, alignment: .top)
            } else {
                tiles(tabs, shape, heading: heading)
            }
        }
        .animation(motion, value: stacked)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay {
            ZStack {
                if set.isPrivate, browser.privacy.privateIsLocked {
                    PrivateLock()
                } else if tabs.isEmpty && set == page && !tools.query.isEmpty {
                    ContentUnavailableView.search(text: tools.query)
                } else if tabs.isEmpty {
                    // Large text fills the page, so it keeps between the title and the controls.
                    let large = typeSize.isAccessibilitySize
                    VStack(spacing: 0) {
                        if large { heading.padding(.horizontal, 34).hidden() }
                        EmptyTabs(isPrivate: set.isPrivate) {
                            if !set.isPrivate && set == page { undoButton(shape, includeRecent: true) }
                        }
                    }
                    .padding(.top, large ? 16 : 0)
                    .padding(.bottom, large ? 106 : 0)
                    .transition(motion == nil ? .opacity : XenonTheme.rise)
                }
            }
            .padding(controlMargins)
            .animation(motion, value: tabs.isEmpty)
        }
        .overlay(alignment: .topLeading) {
            if let titleBand {
                heading.frame(width: max(0, titleBand.width - 40), height: titleBand.height, alignment: .leading)
                    .offset(x: titleBand.minX + 20, y: titleBand.minY)
                    .padding(controlMargins)
            }
        }
    }

    private func tiles(_ tabs: [BrowserTab], _ shape: PageShape, heading: (some View)?) -> some View {
        // One tab gets a single large card; more share a grid of two columns on a phone and three on a
        // wider display.
        let large = typeSize.isAccessibilitySize
        // Large text makes cards wider, so their titles have room to wrap.
        let least = max(150, shape.screen.width / 3.6) * (large ? 1.5 : 1)
        let bottomRoom: CGFloat = 106
        let columns: [GridItem]
        let side: CGFloat = 34
        if let regions = workspace.regions, upper == nil {
            let count = tabs.count > 2 && !large ? 2 : 1
            let leaf = min(regions.first.width, regions.second.width)
            let gap: CGFloat = 18
            let width = max(1, (leaf - side) / CGFloat(count) - gap)
            let gutter = workspace.primary.width - 2 * leaf + 2 * gap
            columns = (1...(count * 2)).map { GridItem(.fixed(width), spacing: $0 == count ? gutter : gap) }
        } else if upper != nil {
            let count = min(max(1, tabs.count), BrowserLayout.cardColumns(3, accessibilityText: large))
            columns = Array(repeating: GridItem(.flexible(), spacing: 18), count: count)
        } else if tabs.count == 1 {
            // Fit the preview and its caption above the bar even on a short landscape cover.
            let height = max(80, shape.safeHeight - bottomRoom - 44)
            columns = [GridItem(.fixed(min(shape.screen.width * 0.54, height * shape.aspect)))]
        } else if tabs.count > 2 && shape.screen.width < 500 {
            // Leave both captions above the controls on a portrait phone.
            let available = shape.screen.height - shape.insets.top - shape.insets.bottom - 230
            let width = max(108, available / 2 * shape.aspect)
            columns = Array(repeating: GridItem(.fixed(width * (large ? 2 : 1)), spacing: 24),
                            count: BrowserLayout.cardColumns(2, accessibilityText: large))
        } else {
            columns = [GridItem(.adaptive(minimum: least, maximum: least * 1.5), spacing: 18)]
        }
        // Laptop rows start one leaf apart. Reserve the lower controls in both rows so every
        // possible pair fits, including the last pair at the scroll limit.
        let pitch = workspace.railTop
        let inset: CGFloat = 16
        let title = titleBand == nil ? heading : nil
        let header = upper.flatMap { region in title.map { _ in min(96, region.height / 3) } }
        let rowHeight = upper.map {
            max(1, min($0.height, shape.safeHeight - pitch - bottomRoom) - 2 * inset - (header ?? 0))
        }
        let spacing = rowHeight.map { pitch - $0 } ?? 22
        let bottom = rowHeight.map { max(0, shape.safeHeight - pitch - $0 - inset - (header ?? 0)) } ?? bottomRoom
        return ScrollViewReader { reader in
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let title {
                        title.padding(controlMargins)
                            .frame(height: header.map { max(0, $0 - inset) }, alignment: .top)
                            .clipped()
                    }
                    LazyVGrid(columns: columns, spacing: spacing) {
                        ForEach(tabs) { tab in
                            card(tab).frame(height: rowHeight, alignment: .top)
                        }
                    }
                    .animation(motion, value: tabs.map(\.id))
                }
                .padding(.horizontal, side)
                .padding(.top, inset)
                .padding(.bottom, bottom)
            }
            .scrollTargetBehavior(TileRows(pitch: pitch))
            .onChange(of: workspace.regions?.first ?? workspace.primary, initial: true) {
                if let id = browser.tabManager.selectedTabID, tabs.contains(where: { $0.id == id }) {
                    reader.scrollTo(id, anchor: upper == nil ? .center : .top)
                }
            }
        }
    }

    /// Unlike full-window paging, this leaves both rows visible and lets a flick skip several rows.
    private struct TileRows: ScrollTargetBehavior {
        let pitch: CGFloat
        func updateTarget(_ target: inout ScrollTarget, context: TargetContext) {
            guard pitch > 0 else { return }
            target.rect.origin.y = (target.rect.minY / pitch).rounded() * pitch
        }
    }

    private func card(_ tab: BrowserTab, focused: Bool = true,
                      departing: Binding<UUID?>? = nil) -> some View {
        TabCard(tab: tab, cards: cards, stacked: stacked, focused: focused,
                depart: { departing?.wrappedValue = tab.id },
                sorting: tools.sorting, marked: tools.selection?.contains(tab.id),
                flying: flying?.id == tab.id, motion: motion, finish: { leave(for: nil, in: cards.screen) }) { frame, screen in
            cards.frames[tab.id] = frame
            guard flying?.id == tab.id, frame.intersects(screen) else { return }
            // The grid scrolls to the card after it first says where it is, so a page shrinking into it follows.
            if arriving { arrive(at: frame) } else if zoom == 0 { card = frame }
        } select: {
            if tools.shouldOpen(tab.id) {
                browser.tabManager.select(tab)
                leave(for: tab, in: cards.screen)
            }
        }
        .equatable()
    }

    private func bar(_ shape: PageShape) -> some View {
        // Beside Private stands the group that is up, or the one to go back to.
        let regular = page.flatMap { $0.isPrivate ? nil : $0 } ?? TabSet(isPrivate: false, group: browser.tabManager.currentGroup)
        let members = browser.tabManager.tabs(inGroup: regular.group)
        let count = cards.openingFrom.map { ids in members.count { ids.contains($0.id) } } ?? members.count
        let group = browser.tabManager.groups.first { $0.id == regular.group }?.name
        let visible = tabs(on: page)
        let closeAll = tools.closeTitle(visible, current)
        let menuAction = tools.closable(visible).isEmpty ? nil : UIAction(
            title: closeAll, image: UIImage(systemName: "xmark"), attributes: .destructive
        ) { _ in tools.asksToCloseAll = true }
        let side: CGFloat = 46
        return HStack(spacing: 5) {
            TabOptions(tools: $tools, page: current, tabs: visible, show: switchGroup,
                       openSettings: { openSettings(showsPrivate) }, layout: $layout)
                .labelStyle(.iconOnly)
                .buttonStyle(BrowserIconButtonStyle(symbolSize: 20, size: CGSize(width: side, height: side)))
                .frame(maxWidth: side, alignment: .leading)
            Picker("Tabs", selection: Binding { showsPrivate } set: { show($0 ? pages[0] : regular) }) {
                Text("Private").tag(true)
                Text(group ?? (count == 1 ? "1 Tab" : "\(count) Tabs")).tag(false)
            }
            .pickerStyle(.segmented)
            .controlSize(.large)
            .frame(maxWidth: 216)
            BrowserControl(title: showsPrivate ? "New private tab" : "New tab", symbol: "plus",
                           menuAction: menuAction, feedback: .actionOwned) {
                openTab(in: page ?? regular, shape)
            }
            // With no tab in front there is no page menu to carry the keyboard's New Tab and New Private Tab.
            .keyboardShortcut(browser.tabManager.selectedTab == nil ? KeyboardShortcut("t") : nil)
            .background {
                if browser.tabManager.selectedTab == nil {
                    Button("New Private Tab") {
                        openTab(in: pages[0], shape)
                    }
                    .keyboardShortcut("n", modifiers: [.command, .shift])
                    .opacity(0)
                    .accessibilityHidden(true)
                }
            }
            .frame(width: side, height: side)
            .foregroundStyle(Color.white)
            .background {
                Circle().fill(theme.badgeGradient(isPrivate: showsPrivate))
            }
            .accessibilityActions {
                if menuAction != nil { Button(closeAll) { tools.asksToCloseAll = true } }
            }
            .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named(Self.space)) }) {
                cards.newButton = $0
            }
        }
        .padding(6)
        .background {
            Capsule().fill(theme.panel(opacity: 0.65))
                .floatingBrowserControl()
                .overlay(Capsule().stroke(.white.opacity(0.26), lineWidth: 0.75))
                .shadow(color: theme.secondary.opacity(0.15), radius: 14, y: 6)
        }
        .overlay(alignment: .bottom) {
            if !showsPrivate && !visible.isEmpty && tools.search == nil {
                undoButton(shape).offset(y: -68)
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
    }
}

extension XenonTheme {
    /// A single continuous background behind the deck. The previews remain the only pages.
    func tabBackdrop(isPrivate: Bool, live: Bool = true) -> some View {
        surfaceCanvas
            .overlay {
                Canvas { context, size in
                    let w = size.width, h = size.height
                    let center = CGPoint(x: w * 0.52, y: h * 0.46)
                    let radius = max(w, h) * 0.72
                    for (x, y, color) in [(0.07, 0.30, isPrivate ? secondary : primary),
                                          (0.94, 0.64, isPrivate ? tertiary : secondary)] {
                        let point = CGPoint(x: w * x, y: h * y)
                        context.fill(Path(CGRect(origin: .zero, size: size)), with: .radialGradient(
                            Gradient(colors: [color.opacity(0.36), color.opacity(0)]),
                            center: point, startRadius: 0, endRadius: radius))
                    }
                    guard collection != .christmas else { return }
                    let track = CGRect(x: -w * 0.67, y: -h * 0.22, width: w * 1.34, height: h * 0.44)
                    for angle in [-0.48, -0.57, 0.35] {
                        let transform = CGAffineTransform(translationX: center.x, y: center.y).rotated(by: angle)
                        context.stroke(Path(ellipseIn: track).applying(transform),
                                       with: .color(ink.opacity(0.13)), lineWidth: 0.7)
                    }
                    // Keep the stars still while paging and while a tab expands.
                    for i in 1...62 {
                        let x = w * (Double(i) * 0.754877666).truncatingRemainder(dividingBy: 1)
                        let y = h * (Double(i) * 0.569840291).truncatingRemainder(dividingBy: 1)
                        let r: CGFloat = i.isMultiple(of: 9) ? 1.9 : 0.85
                        context.fill(Path(ellipseIn: CGRect(x: x, y: y, width: r * 2, height: r * 2)),
                                     with: .color(ink.opacity(i.isMultiple(of: 9) ? 0.44 : 0.22)))
                    }
                }
            }
            .overlay { if live, collection == .christmas { Snowfall() } }
            .ignoresSafeArea()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// Each group owns its scroll position. Browsing previews never activates a web view.
private struct TabStack<Card: View>: View {
    @Environment(\.browserAnimation) private var motion
    @Environment(\.layoutDirection) private var direction
    @ScaledMetric(relativeTo: .subheadline) private var caption: CGFloat = 44
    let tabs: [BrowserTab]
    let shape: PageShape
    let selected: UUID?
    let closeAll: (() -> Void)?
    let card: (BrowserTab, Bool, Binding<UUID?>) -> Card
    @State private var departing: UUID?
    @State private var centered: (id: UUID, index: Int)?
    @State private var drag: CGFloat = 0
    @Environment(BrowserStore.self) private var browser
    @State private var stretchImpact = BrowserLayout.PullStage.resting

    private var snap: Animation? { motion == nil ? nil : .snappy(duration: 0.18, extraBounce: 0) }

    /// Resolve the neighbour in the first layout after removal. Waiting for onChange would
    /// animate from the first tab and then jump back to the slot that was just vacated.
    private func focus(in ids: [UUID]) -> (id: UUID, index: Int)? {
        guard !ids.isEmpty else { return nil }
        let target = centered?.id ?? selected
        let index = ids.firstIndex { $0 == target } ?? min(centered?.index ?? 0, ids.count - 1)
        return (ids[index], index)
    }

    var body: some View {
        let ids = tabs.map(\.id)
        GeometryReader { proxy in
            let available = max(80, proxy.size.height - caption)
            let width = max(1, min(proxy.size.width * 0.70, available * shape.aspect))
            let step = width * 0.78
            let sign: CGFloat = direction == .rightToLeft ? -1 : 1
            let index = focus(in: ids)?.index ?? 0
            let state = BrowserLayout.tabStack(from: index, count: ids.count, step: step, drag: drag)
            let front = max(0, min(ids.count - 1, Int(state.position.rounded())))
            // Move the neighbours into their final slots while the departing preview is still
            // intact. Resolve the successor the same way as a close from the menu.
            let leaving = departing.flatMap { ids.firstIndex(of: $0) }
            let next = leaving == nil ? nil : focus(in: ids.filter { $0 != departing })
            // Only materialize the previews near the finger, even in a restored session of hundreds.
            let range = max(0, front - 2)..<min(ids.count, front + 3)
            ZStack {
                ForEach(Array(zip(range, tabs[range])), id: \.1.id) { slot, tab in
                    let distance: CGFloat = {
                        guard let leaving, let next, slot != leaving else { return CGFloat(slot) - state.position }
                        return CGFloat(slot - (slot > leaving ? 1 : 0) - next.index)
                    }()
                    let depth = min(1, max(0, -distance))
                    card(tab, slot == front || tab.id == next?.id, $departing)
                        .frame(width: width)
                        .scaleEffect(1 - depth * 0.04)
                        .offset(x: sign * max(-width * 0.23, distance * step))
                        .opacity(min(1, max(0, 2 + distance)))
                        // Keep a departing card in front of the one it uncovers until it exits.
                        .zIndex(Double(slot == leaving ? ids.count + 1 : slot + 1))
                        .accessibilityHidden(slot != front)
                        // Named actions leave VoiceOver's sideways scroll to the pager of tab groups.
                        .accessibilityActions {
                            if slot > 0 { Button("Previous Tab") { center(slot - 1, in: ids) } }
                            if slot + 1 < ids.count { Button("Next Tab") { center(slot + 1, in: ids) } }
                        }
                        .transition(motion == nil ? .opacity :
                            .asymmetric(insertion: .identity, removal: .offset(y: -shape.screen.height)))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .overlay(alignment: .leading) {
                if closeAll != nil {
                    closeIndicator(pull: state.pull, sign: sign)
                }
            }
            .animation(motion?.speed(1.2), value: ids)
            .allowsHitTesting(!ids.isEmpty && leaving == nil)
            .gesture(TabPan(axis: .horizontal, browsing: true, enabled: !ids.isEmpty, onTouch: {
                if closeAll != nil && index == 0 { browser.haptics.prepare(.pull(.first)) }
            }) { _, offset, speed, ended in
                guard !ids.isEmpty else { return }
                let travel = sign * offset
                let movement = BrowserLayout.tabStack(from: index, count: ids.count, step: step,
                                                     drag: travel, velocity: sign * speed)
                guard ended else {
                    drag = travel
                    if closeAll != nil && movement.pull > 0 {
                        let next = BrowserLayout.tabPullImpact(movement.pull, after: stretchImpact)
                        if next != stretchImpact {
                            stretchImpact = next
                            browser.haptics.play(.pull(next))
                            if next == .last { browser.haptics.prepare(.pull(.armed)) }
                        }
                    }
                    return
                }
                stretchImpact = .resting
                center(movement.target, in: ids)
                if movement.pull >= 1 { closeAll?() }
            })
        }
        .onChange(of: ids, initial: true) {
            drag = 0
            stretchImpact = .resting
            centered = focus(in: ids)
            if let departing, !ids.contains(departing) { self.departing = nil }
        }
        .onChange(of: centered?.id) { previous, id in
            // The first card is where the stack opens, not a move.
            guard previous != nil, let index = tabs.firstIndex(where: { $0.id == id }) else { return }
            AccessibilityNotification.PageScrolled("\(tabs[index].spokenTitle), \(index + 1) of \(tabs.count)").post()
        }
    }

    private func center(_ index: Int, in ids: [UUID]) {
        withAnimation(snap) {
            centered = (ids[index], index)
            drag = 0
        }
    }

    private func closeIndicator(pull: CGFloat, sign: CGFloat) -> some View {
        let progress = min(1, pull)
        let armed = pull >= 1
        let radius: CGFloat = 27
        let center = motion == nil ? 56 : progress * 80 - 18
        return ZStack(alignment: .leading) {
            if motion != nil {
                PullEdge(reach: center, radius: radius)
                    .fill(.black)
                    .scaleEffect(x: armed ? 0.01 : 1, anchor: .leading)
                    .opacity(armed ? 0 : 1)
                    .animation(.snappy(duration: 0.15), value: armed)
            }
            Image(systemName: "xmark")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 2 * radius, height: 2 * radius)
                .background(armed ? Color.red : Color.black, in: Circle())
                .scaleEffect(armed ? 1.06 : 1)
                .offset(x: armed && motion != nil ? 10 : 0)
                .animation(motion == nil ? nil : .spring(duration: 0.24, bounce: 0.28), value: armed)
                .offset(x: center - radius)
        }
        .frame(width: 110, height: 260, alignment: .leading)
        // Draw from x = 0, then mirror the disc and its connection together on a right-to-left display.
        .environment(\.layoutDirection, .leftToRight)
        .compositingGroup()
        .shadow(color: .secondary.opacity(0.5), radius: 23)
        .scaleEffect(x: sign)
        .opacity(min(1, progress * 5))
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// The sides of the pull narrow as the disc moves away. A circle alone cannot show the
/// connection to the edge or the neck recoiling when the disc breaks free.
private struct PullEdge: Shape {
    var reach: CGFloat
    let radius: CGFloat

    var animatableData: CGFloat {
        get { reach }
        set { reach = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let y = rect.midY
        let x = max(0, reach)
        let stretch = min(1, x / (radius * 2.3))
        let neck = radius * (1 - 0.85 * stretch)
        let waist = x * 0.36
        let join = max(waist, x - radius * 0.6)
        let handle = min(8, (join - waist) / 2)
        let tangent = radius * 0.8
        var path = Path()
        path.move(to: CGPoint(x: 0, y: rect.minY))
        path.addCurve(to: CGPoint(x: waist, y: y - neck),
                      control1: CGPoint(x: 0, y: y - neck * 1.5),
                      control2: CGPoint(x: waist * 0.15, y: y - neck))
        path.addCurve(to: CGPoint(x: join, y: y - tangent),
                      control1: CGPoint(x: waist + (join - waist) * 0.5, y: y - neck),
                      control2: CGPoint(x: join - handle, y: y - tangent + handle * 0.75))
        path.addLine(to: CGPoint(x: x, y: y))
        path.addLine(to: CGPoint(x: join, y: y + tangent))
        path.addCurve(to: CGPoint(x: waist, y: y + neck),
                      control1: CGPoint(x: join - handle, y: y + tangent - handle * 0.75),
                      control2: CGPoint(x: waist + (join - waist) * 0.5, y: y + neck))
        path.addCurve(to: CGPoint(x: 0, y: rect.maxY),
                      control1: CGPoint(x: waist * 0.15, y: y + neck),
                      control2: CGPoint(x: 0, y: y + neck * 1.5))
        path.closeSubpath()
        return path
    }
}

/// The display a tab's page fills, for drawing that page at any other size.
private struct PageShape {
    /// The whole display, in the overview's coordinates.
    let screen: CGRect
    let safeHeight: CGFloat
    let insets: EdgeInsets
    let addressEdge: VerticalEdge
    let addressRoom: CGFloat
    let theme: XenonTheme
    let radius: CGFloat = 20
    var aspect: CGFloat { BrowserLayout.pageAspect(screen.size) }
}

/// Where each card's page is, kept out of view state so that a scrolling grid redraws nothing.
private final class CardFrames {
    var screen = CGRect.zero
    var frames: [UUID: CGRect] = [:]
    var sizes: [UUID: CGSize] = [:]
    var newButton: CGRect?
    var undoButton: CGRect?
    /// The outgoing frame must be frozen synchronously. A SwiftUI state write can land after
    /// the layout pass triggered by WebKit while the new tab is being prepared.
    var openingFrom: Set<UUID>?
}

/// Moves a view the size of `screen` onto `card`, or anywhere on its way to filling the screen.
private struct Flight: GeometryEffect {
    var card: CGRect
    let screen: CGRect
    var zoom: CGFloat

    /// The card as well as the zoom: a card that changes size as tabs come and go takes its page with it.
    var animatableData: AnimatablePair<CGRect.AnimatableData, CGFloat> {
        get { AnimatablePair(card.animatableData, zoom) }
        set {
            card.animatableData = newValue.first
            zoom = newValue.second
        }
    }

    func effectValue(size: CGSize) -> ProjectionTransform {
        ProjectionTransform(BrowserLayout.flight(of: screen, onto: card, zoom: zoom))
    }
}

private extension View {
    /// Draws a view the size of `screen` on `card`, with the card's corners, or on its way to filling the screen.
    func flown(to card: CGRect, from screen: CGRect, radius: CGFloat, zoom: CGFloat = 0) -> some View {
        frame(width: screen.width, height: screen.height)
            .clipShape(RoundedRectangle(cornerRadius: card.width > 0 ? radius * screen.width / card.width * (1 - zoom) : 0))
            .modifier(Flight(card: card, screen: screen, zoom: zoom))
    }
}

/// A picture of a page across the width it is given, from its top down.
struct PagePicture: View {
    let image: UIImage

    var body: some View {
        Color.clear.overlay(alignment: .top) {
            Image(uiImage: image).resizable().scaledToFill().accessibilityIdentifier("browser.pagePreview")
        }
    }
}

extension BrowserTab {
    var spokenTitle: String { isPrivate ? "Private tab, " + title : title }

    /// Opening the overview or list must never request a site icon or reveal a private site's identity.
    @ViewBuilder func previewIcon(size: CGFloat, theme: XenonTheme) -> some View {
        Group {
            if isPrivate {
                Image(systemName: "hand.raised.fill").font(.system(size: size * 0.66)).foregroundStyle(.secondary)
            } else if let shownAddress, let site = AddressSuggestions.site(of: shownAddress) {
                IconTile(url: nil, site: site, initial: String(site.prefix(1)).uppercased(), size: size)
            } else if url == nil {
                theme.mark.frame(width: size, height: size)
            } else {
                Image(systemName: "globe").font(.system(size: size * 0.75))
            }
        }
        .accessibilityHidden(true)
    }
}

/// Like the cover used during navigation, this holds the frame already on screen without asking WebKit
/// to paint or preparing a bitmap on the main actor. It lives only in the overview during the refresh.
private struct PanePicture: UIViewRepresentable {
    let pane: BrowserWebView.PageHost

    func makeUIView(context: Context) -> UIView {
        pane.snapshotView(afterScreenUpdates: false) ?? UIView()
    }

    func updateUIView(_ view: UIView, context: Context) {}
}

/// A resting start card needs only the artwork. Only the one page in flight reproduces
/// the scrolled column that meets the real page at the end of the transition.
private struct TabPreview: View {
    @ObservedObject var tab: BrowserTab
    let shape: PageShape
    var inFlight = false
    @Environment(\.supportStore) private var store
    @AppStorage(XenonTheme.Collection.groundKey) private var ground: XenonTheme.Collection?
    @AppStorage(StartSection.glowKey) private var artwork = true
    @AppStorage(StartSection.smallHeaderKey) private var smallHeader = false

    var body: some View {
        // The cached bitmap already fills the card from its top edge. Only live
        // content needs a display-sized layout transformed into the resting card.
        if tab.url != nil, tab.snapshots.refreshingPreviewPane == nil, let image = tab.snapshots.cachedPreview {
            let picture = PagePicture(image: image).background(Color(uiColor: .secondarySystemBackground))
            if inFlight { picture }
            else { picture.clipShape(RoundedRectangle(cornerRadius: shape.radius)) }
        } else if inFlight {
            content
        } else {
            GeometryReader { card in
                content
                    .flown(to: CGRect(origin: .zero, size: card.size),
                           from: CGRect(origin: .zero, size: shape.screen.size), radius: shape.radius)
                    .frame(width: card.size.width, height: card.size.height, alignment: .topLeading)
            }
        }
    }

    @ViewBuilder private var content: some View {
        if tab.url == nil, !inFlight {
            let mark = StartPageMark.Layout(small: smallHeader)
            let inset = shape.insets.top + (shape.addressEdge == .top ? shape.addressRoom : 0)
            let top = inset + mark.top(in: shape.theme.background(ground, support: store), artwork: artwork, inset: inset)
            StartBackdrop(isPrivate: tab.isPrivate, sparse: true, bleeds: false) { palette in
                palette.horizon(markSize: mark.size, centerY: top + mark.hitSize / 2)
                    .frame(height: mark.skyHeight + inset)
            }
            .overlay(alignment: .top) {
                shape.theme.headerMark(size: mark.size).frame(height: mark.hitSize).padding(.top, top)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        } else if tab.url == nil {
            NewTabView(tab: tab, controlsEdge: shape.addressEdge, controlsHeight: shape.addressRoom,
                       paneWidth: shape.screen.width - shape.insets.leading - shape.insets.trailing,
                       previewInsets: shape.insets, previewHeight: shape.screen.height)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        } else if let pane = tab.snapshots.refreshingPreviewPane {
            PanePicture(pane: pane)
                .id(tab.id)
                .aspectRatio(pane.bounds.width / max(1, pane.bounds.height), contentMode: .fill)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .background(Color(uiColor: tab.bandColour))
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        } else {
            VStack(spacing: 16) {
                tab.previewIcon(size: max(96, shape.screen.width * 0.19), theme: shape.theme)
                if !tab.isPrivate, let host = tab.displayHost {
                    Text(host).font(.title2.weight(.semibold))
                        .lineLimit(1).truncationMode(.middle)
                }
            }
            .foregroundStyle(shape.theme.ink)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(shape.theme.canvas)
        }
    }
}

/// The bounds of a page element that positions decoration outside its container.
struct PageBounds: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? { nil }
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) { value = value ?? nextValue() }
}

private extension EnvironmentValues {
    @Entry var tabPageShape: PageShape?
}

private struct TabCard: View, @MainActor Equatable {
    @Environment(BrowserStore.self) private var browser
    @ObservedObject var tab: BrowserTab
    let cards: CardFrames
    let stacked: Bool
    let focused: Bool
    let depart: () -> Void
    let sorting: Bool
    /// Whether the card is picked while tabs are being selected; `nil` outside that mode.
    let marked: Bool?
    /// Whether the tab's page is in flight between the screen and this card, which stays empty meanwhile.
    let flying: Bool
    // Selection and dismissal capture the overview's motion as well as using it here.
    let motion: Animation?
    let finish: () -> Void
    /// The page frame and the display it was measured on, both in overview coordinates.
    let place: (CGRect, CGRect) -> Void
    let select: () -> Void
    /// Distance along the dismissal axis, up in the stack and left in the grid.
    @State private var swipe: CGFloat = 0
    @State private var exitOffset: CGFloat = 0
    /// Where on the card the finger took hold. The card turns about it, so that part leads and the rest trails.
    @State private var grip = UnitPoint.center
    private var size: CGSize { cards.sizes[tab.id] ?? CGSize(width: 1, height: 1) }

    // The callbacks use the same overview state and live frames for this tab. The
    // page below reads the changing display geometry independently of its controls.
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.tab === rhs.tab && lhs.cards === rhs.cards && lhs.stacked == rhs.stacked &&
            lhs.focused == rhs.focused && lhs.sorting == rhs.sorting &&
            lhs.marked == rhs.marked && lhs.flying == rhs.flying && lhs.motion == rhs.motion
    }

    private var title: String { tab.title }
    private var travel: CGFloat { max(1, stacked ? size.height : size.width) }

    /// The card goes with the finger, and closes its tab once let go most of the way out or flicked.
    private func swiped(from start: CGPoint, to offset: CGFloat, speed: CGFloat, ended: Bool) {
        grip = UnitPoint(x: start.x / size.width, y: start.y / size.height)
        guard ended else { return swipe = offset }
        guard offset < -travel * 0.4 || speed < -600 else { return withAnimation(motion) { swipe = 0 } }
        guard let motion else { return browser.tabManager.close(tab, swiped: true) }

        // Closing can clear the preview and change the start page's toolbar gutter. Keep the
        // page intact until it clears the display, continuing at the finger's release speed.
        swipe = offset
        withAnimation(motion.speed(1.2), depart)
        let distance = max(1, (stacked ? cards.screen.height : cards.screen.width) + offset)
        let duration = min(0.25, distance / max(1, -speed))
        let slope = max(0, -speed) * duration / distance
        withAnimation(.timingCurve(1.0 / 3, slope / 3, 2.0 / 3, 2.0 / 3, duration: duration)) {
            exitOffset = -distance
        } completion: {
            browser.tabManager.close(tab, swiped: true)
        }
    }

    var body: some View {
        #if DEBUG || XENON_DEV
        let _ = tab.cardEvaluations += 1
        #endif
        Button(action: select) {
            VStack(spacing: 8) {
                if stacked { caption }
                Page(tab: tab, stacked: stacked, focused: focused, flying: flying, place: place)
                if !stacked { caption }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(tab.spokenTitle)
        .accessibilityValue(tab.isPinned ? "Pinned" : "")
        .accessibilityAddTraits(marked ?? (tab.id == browser.tabManager.selectedTabID) ? .isSelected : [])
        .help(title)
        .onGeometryChange(for: CGSize.self, of: \.size) { size in
            cards.sizes[tab.id] = size
        }
        .gesture(TabPan(axis: stacked ? .vertical : .horizontal, enabled: marked == nil && !sorting, action: swiped))
        // Kept out of the button's label, which would take the control's taps and its accessible name.
        .overlayPreferenceValue(PageBounds.self) { page in
            GeometryReader { card in
                if let page {
                    corner
                        .padding(6)
                        .frame(width: card[page].width, height: card[page].height, alignment: stacked ? .topLeading : .topTrailing)
                        // The page is centered in its card, on a right-to-left display too.
                        .frame(maxWidth: .infinity)
                        .offset(y: card[page].minY)
                }
            }
        }
        .modifier(TabActions(tab: tab, sorting: sorting, finish: finish))
        // Held at the top, the top goes first; held at the bottom, the bottom; held in the middle, it stays level.
        .rotationEffect(.degrees(stacked ? 0 : 15 * swipe / travel * (1 - 2 * grip.y)), anchor: grip)
        .offset(x: stacked ? 0 : swipe, y: stacked ? swipe : 0)
        .opacity(stacked ? 1 : 1 + Double(swipe / travel))
        .offset(x: stacked ? 0 : exitOffset, y: stacked ? exitOffset : 0)
        // A card on its way out takes no second swipe or tap.
        .allowsHitTesting(exitOffset == 0)
    }

    private struct Page: View {
        @Environment(\.tabPageShape) private var shape
        let tab: BrowserTab
        let stacked: Bool
        let focused: Bool
        let flying: Bool
        let place: (CGRect, CGRect) -> Void

        var body: some View {
            if let shape {
                // Cards keep the shape of the whole display, like the pages they show.
                Color.clear
                    .aspectRatio(shape.aspect, contentMode: .fit)
                    .overlay(alignment: .topLeading) {
                        TabPreview(tab: tab, shape: shape)
                    }
                    .overlay {
                        let outline = RoundedRectangle(cornerRadius: shape.radius)
                        outline.strokeBorder(.white.opacity(focused ? 0.42 : 0.22), lineWidth: 1)
                    }
                    .background {
                        RoundedRectangle(cornerRadius: shape.radius)
                            .fill(shape.theme.paper)
                            .shadow(color: .black.opacity(0.24), radius: stacked ? 16 : 8, y: 6)
                    }
                    .opacity(flying ? 0 : 1)
                    .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named(TabOverview.space)) }, action: { place($0, shape.screen) })
                    .anchorPreference(key: PageBounds.self, value: .bounds) { $0 }
            }
        }
    }

    private var caption: some View {
        Caption(tab: tab, stacked: stacked, focused: focused)
    }

    private struct Caption: View {
        @ObservedObject var tab: BrowserTab
        let stacked: Bool
        let focused: Bool
        @Environment(\.browserTheme) private var theme
        @Environment(\.dynamicTypeSize) private var typeSize
        @ScaledMetric(relativeTo: .footnote) private var iconSize: CGFloat = 16
        @State private var inset: CGFloat = 44

        var body: some View {
            if stacked {
                label
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 12)
                    .padding(.trailing, inset)
                    .frame(minHeight: 36)
                    .onGeometryChange(for: CGFloat.self, of: { max(44, $0.size.width * 0.22) }) { inset = $0 }
            } else {
                label
            }
        }

        private var label: some View {
            // The symbols take the title's size, so large text grows them beside it instead of over it.
            HStack(spacing: 8) {
                if focused && tab.isPinned { Image(systemName: "pin.fill").foregroundStyle(.tint) }
                tab.previewIcon(size: iconSize, theme: theme).frame(width: iconSize, height: iconSize)
                Text(tab.title).lineLimit(typeSize.isAccessibilitySize ? 3 : 1).opacity(focused ? 1 : 0)
            }
            .font(stacked ? .headline : .footnote.weight(.medium))
            .foregroundStyle(theme.ink)
        }
    }

    /// Whether the tab is picked, or the button that closes it, in the corner of its page.
    @ViewBuilder private var corner: some View {
        if let marked {
            Image(systemName: marked ? "checkmark.circle.fill" : "circle")
                .font(.title2)
                .foregroundStyle(marked ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                .frame(width: 44, height: 44)
                .accessibilityHidden(true)
        } else if !sorting && focused {
            closeButton
        }
    }

    /// A solid circle that stands out from the page under it.
    private var closeButton: some View {
        let closeTitle = (tab.isPrivate ? "Close private tab, " : "Close ") + title
        return Button {
            browser.tabManager.close(tab)
        } label: {
            Image(systemName: "xmark")
                .font(.caption2.weight(.heavy))
                .foregroundStyle(stacked ? Color.primary : Color(uiColor: .systemBackground))
                .frame(width: 27, height: 27)
                .background(stacked ? AnyShapeStyle(.regularMaterial) : AnyShapeStyle(.primary), in: Circle())
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(closeTitle)
        .help(closeTitle)
    }
}

extension ScrollViewProxy {
    /// Put the pager squarely on its page.
    func settle<Page: Hashable>(on page: Page?) {
        guard let page else { return }
        var jump = Transaction()
        jump.disablesAnimations = true
        withTransaction(jump) { scrollTo(page, anchor: .leading) }
    }
}
