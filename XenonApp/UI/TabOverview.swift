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
    let supportsSplit: Bool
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
    private var stacked: Bool { layout != ToolbarOptions.tabLayouts[1] }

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
                PageShape(screen: screen, insets: pageInsets, addressEdge: addressEdge,
                          addressRoom: addressRoom, theme: isPrivate ? privateTheme : regularTheme)
            }
            let shape = shapeFor(showsPrivate)
            Group {
                if tools.search != nil && !(showsPrivate && browser.privacy.privateIsLocked) {
                    // The keyboard can leave less height than one preview. Reuse the list's
                    // readable rows, with the controls beside the field in a short, wide pane.
                    let compact = proxy.size.height < 260 && proxy.size.width >= 540
                    VStack(spacing: 0) {
                        HStack(spacing: 0) {
                            TabSearch(tools: $tools)
                            if compact { bar(shape).frame(maxWidth: 340) }
                        }
                        .padding(.bottom, compact ? 4 : 12)
                        TabRows(tabs: tabs(on: page), tools: $tools, supportsSplit: supportsSplit, compact: compact, close: close)
                        if !compact {
                            if !showsPrivate { undoButton(shape) }
                            bar(shape)
                        }
                    }
                    .transition(.opacity)
                } else {
                    ScrollViewReader { pager in
                        ScrollView(.horizontal) {
                            HStack(spacing: 0) {
                                ForEach(pages, id: \.self) { set in
                                    let panelShape = shapeFor(set.isPrivate)
                                    panel(set, panelShape).browserPalette(panelShape.theme).frame(width: proxy.size.width)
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
                        .onChange(of: proxy.size) { pager.settle(on: page) }
                    }
                    .overlay(alignment: .bottom) { bar(shape) }
                }
            }
            .allowsHitTesting(cards.openingFrom == nil)
            .opacity(1 - zoom)
            .blur(radius: 12 * zoom)
            .overlay(alignment: .topLeading) {
                ZStack {
                    // Private Browsing can lock while the overview is up, as the app comes back from the background.
                    if let flying, !browser.privacy.isLocked(flying) {
                        TabPreview(tab: flying, shape: shapeFor(flying.isPrivate))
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
                if $0.magnification > 1.25, let tab = browser.tabManager.selectedTab { leave(for: tab, shape) }
            })
        }
        .browserPalette(theme)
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
    private func leave(for tab: BrowserTab?, _ shape: PageShape, from source: CGRect? = nil) {
        arriving = false
        guard motion != nil, browser.tabManager.splitTab == nil, let tab, !browser.privacy.isLocked(tab), tab.lastError == nil,
              source != nil || tab.url == nil || tab.cachedPreview != nil,
              let frame = source ?? cards.frames[tab.id], frame.intersects(shape.screen) else { return close() }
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
        leave(for: tab, shape, from: source)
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
                        card(tab, shape, focused: focused, departing: departing)
                    }
                }
                .padding(.top, 16)
                // Reserve a strip for switching groups without dragging the stack, even with Undo up.
                .padding(.bottom, 130)
                // Clip neighbouring stacks at the sides, but let a dismissed card cross the status area.
                .padding(.top, -shape.screen.minY)
                .clipped()
                .padding(.top, shape.screen.minY)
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
            .animation(motion, value: tabs.isEmpty)
        }
        .overlay(alignment: .topLeading) {
            if let titleBand {
                heading.frame(width: max(0, titleBand.width - 40), height: titleBand.height, alignment: .leading)
                    .offset(x: titleBand.minX + 20, y: titleBand.minY)
            }
        }
    }

    private func tiles(_ tabs: [BrowserTab], _ shape: PageShape, heading: (some View)?) -> some View {
        // One tab gets a single large card; more share a grid of two columns on a phone and three on a
        // wider display.
        let large = typeSize.isAccessibilitySize
        // Large text makes cards wider, so their titles have room to wrap.
        let least = max(150, shape.screen.width / 3.6) * (large ? 1.5 : 1)
        let columns: [GridItem]
        if tabs.count == 1 {
            columns = [GridItem(.fixed(shape.screen.width * 0.54))]
        } else if tabs.count > 2 && shape.screen.width < 500 {
            // Leave both captions above the controls on a portrait phone.
            let available = shape.screen.height - shape.insets.top - shape.insets.bottom - 230
            let width = max(108, available / 2 * shape.aspect)
            columns = Array(repeating: GridItem(.fixed(width * (large ? 2 : 1)), spacing: 24),
                            count: BrowserLayout.cardColumns(2, accessibilityText: large))
        } else {
            columns = [GridItem(.adaptive(minimum: least, maximum: least * 1.5), spacing: 18)]
        }
        return ScrollViewReader { reader in
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if titleBand == nil { heading }
                    LazyVGrid(columns: columns, spacing: 22) {
                        ForEach(tabs) { card($0, shape) }
                    }
                    .animation(motion, value: tabs.map(\.id))
                }
                .padding(.horizontal, 34)
                .padding(.top, 16)
                .padding(.bottom, 106)
            }
            .onAppear { if let id = browser.tabManager.selectedTabID { reader.scrollTo(id, anchor: .center) } }
        }
    }

    private func card(_ tab: BrowserTab, _ shape: PageShape, focused: Bool = true,
                      departing: Binding<UUID?> = .constant(nil)) -> some View {
        TabCard(tab: tab, shape: shape, stacked: stacked, focused: focused, departing: departing,
                supportsSplit: supportsSplit,
                sorting: tools.sorting, marked: tools.selection?.contains(tab.id),
                flying: flying?.id == tab.id, finish: { leave(for: nil, shape) }) { frame in
            cards.frames[tab.id] = frame
            guard flying?.id == tab.id, frame.intersects(shape.screen) else { return }
            // The grid scrolls to the card after it first says where it is, so a page shrinking into it follows.
            if arriving { arrive(at: frame) } else if zoom == 0 { card = frame }
        } select: {
            if tools.shouldOpen(tab.id) {
                browser.tabManager.select(tab)
                leave(for: tab, shape)
            }
        }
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
            Capsule().fill(theme.panel.opacity(0.65))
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

private extension XenonTheme {
    /// A single continuous background behind the deck. The previews remain the only pages.
    func tabBackdrop(isPrivate: Bool) -> some View {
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
            .overlay { if collection == .christmas { Snowfall() } }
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
            .gesture(TabPan(axis: .horizontal, browsing: true, enabled: !ids.isEmpty) { _, offset, speed, ended in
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
    let insets: EdgeInsets
    let addressEdge: VerticalEdge
    let addressRoom: CGFloat
    let theme: XenonTheme
    let radius: CGFloat = 20
    var aspect: CGFloat { BrowserLayout.pageAspect(screen.size) }
}

/// Where each card's page is, kept out of view state so that a scrolling grid redraws nothing.
private final class CardFrames {
    var frames: [UUID: CGRect] = [:]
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

private extension BrowserTab {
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

/// A tab's page at the size of the display: its last capture, or the start page itself.
private struct TabPreview: View {
    @ObservedObject var tab: BrowserTab
    let shape: PageShape

    var body: some View {
        if tab.url == nil {
            NewTabView(tab: tab, controlsEdge: shape.addressEdge, controlsHeight: shape.addressRoom,
                       paneWidth: shape.screen.width - shape.insets.leading - shape.insets.trailing,
                       previewInsets: shape.insets, previewHeight: shape.screen.height)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        } else if let image = tab.cachedPreview {
            PagePicture(image: image).background(Color(uiColor: .secondarySystemBackground))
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

/// Search is scoped to the side that opened it. Reordering is explicit so a drag never dismisses a card.
@MainActor
private struct TabTools {
    var selection: Set<UUID>?
    var group = GroupEdit()
    var showsClosed = false
    var asksToCloseAll = false
    var pulledToClose = false

    mutating func shouldOpen(_ id: UUID) -> Bool {
        guard !sorting else { return false }
        guard selection != nil else { return true }
        selection?.formSymmetricDifference([id])
        return false
    }

    func closable(_ tabs: [BrowserTab]) -> Set<UUID> {
        Set(tabs.filter { !$0.isPinned }.map(\.id))
    }

    func closeTitle(_ tabs: [BrowserTab], _ page: TabSet) -> String {
        let count = closable(tabs).count
        let kind = page.isPrivate ? "Private " : ""
        return count == 1 ? "Close \(kind)Tab" : "Close All \(count) \(kind)Tabs"
    }

    var search: String?
    var sorting = false
    var query: String { search?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" }
}

private struct TabSearch: View {
    @Binding var tools: TabTools

    var body: some View {
        if tools.search != nil {
            HStack(spacing: 4) {
                SheetSearchField(prompt: "Search tabs", query: Binding { tools.search ?? "" } set: { tools.search = $0 })
                BrowserControl(dismissing: "End tab search") { tools.search = nil }
            }
            .padding(4)
            .floatingBrowserControl()
            .frame(maxWidth: 500)
            .padding(.horizontal)
        }
    }
}

struct GroupEdit {
    var naming = false
    var name = ""
    var renaming: UUID?
    var deleting: TabGroup?

    mutating func edit(_ group: TabGroup? = nil) {
        renaming = group?.id
        name = group?.name ?? ""
        naming = true
    }
}

struct GroupActions: View {
    @Environment(BrowserStore.self) private var browser
    let group: TabGroup
    @Binding var edit: GroupEdit
    var perform: (@escaping () -> Void) -> Void = { $0() }

    var body: some View {
        Button("Rename Tab Group", systemImage: "pencil") { perform { edit.edit(group) } }
        if browser.tabManager.groups.first?.id != group.id {
            Button("Move Group Earlier", systemImage: "arrow.up") { perform { browser.tabManager.moveGroup(group.id, by: -1) } }
        }
        if browser.tabManager.groups.last?.id != group.id {
            Button("Move Group Later", systemImage: "arrow.down") { perform { browser.tabManager.moveGroup(group.id, by: 1) } }
        }
        Button("Delete Tab Group", systemImage: "trash", role: .destructive) { perform { edit.deleting = group } }
    }
}

struct GroupDialogs: ViewModifier {
    @Environment(BrowserStore.self) private var browser
    @Binding var edit: GroupEdit
    var show: (UUID?) -> Void = { _ in }

    func body(content: Content) -> some View {
        let group = edit.deleting
        let members = group.map { browser.tabManager.tabs(inGroup: $0.id) } ?? []
        let count = members.count
        let eligible = members.filter { !$0.isPinned }.count
        let title = "Delete “\(group?.name ?? "")” (\(count == 1 ? "1 tab" : "\(count) tabs"))?"
        content
            .alert(edit.renaming == nil ? "New Tab Group" : "Rename Tab Group", isPresented: $edit.naming) {
                TextField("Name", text: $edit.name)
                Button("Cancel", role: .cancel) {}
                Button(edit.renaming == nil ? "Create" : "Rename") {
                    if let id = edit.renaming {
                        browser.tabManager.renameGroup(id, to: edit.name)
                    } else {
                        browser.tabManager.newGroup(named: edit.name)
                        show(browser.tabManager.currentGroup)
                    }
                }
                .disabled(edit.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .confirmationDialog(title, isPresented: Binding { group != nil } set: {
                if !$0 { edit.deleting = nil }
            }, titleVisibility: .visible, presenting: group) { target in
                Button(count == 0 ? "Delete Empty Group" : "Keep Tabs in Main List") {
                    browser.tabManager.deleteGroup(target.id)
                    show(nil)
                }
                if eligible > 0 {
                    Button(eligible == 1 ? "Close 1 Tab" : "Close \(eligible) Tabs", role: .destructive) {
                        browser.tabManager.deleteGroup(target.id, closingTabs: true)
                        show(nil)
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                if count > eligible { Text("Pinned tabs move to the main tab list.") }
            }
    }
}

private struct MoveTabs: View {
    @Environment(BrowserStore.self) private var browser
    let ids: Set<UUID>
    var finish: () -> Void = {}

    var body: some View {
        Menu("Move to Tab Group", systemImage: "square.on.square") {
            Button("Tabs") { move(to: nil) }
            ForEach(browser.tabManager.groups) { group in
                Button(group.name) { move(to: group.id) }
            }
        }
    }

    private func move(to group: UUID?) {
        browser.tabManager.move(ids, toGroup: group)
        finish()
    }
}

private struct TabOptions: View {
    @Environment(BrowserStore.self) private var browser
    @Binding var tools: TabTools
    let page: TabSet
    let tabs: [BrowserTab]
    let show: (UUID?) -> Void
    var openSettings: (() -> Void)?
    var layout: Binding<String>?
    @Environment(\.browserTheme) private var theme
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var presented = false
    @State private var pending: (() -> Void)?

    private var unlocked: Bool { !page.isPrivate || !browser.privacy.privateIsLocked }

    var body: some View {
        if let openSettings, let layout, tools.selection == nil {
            // A native Menu detaches its ControlGroup during dismissal. Keep the
            // shortcuts and rows in one presentation until it has finished closing.
            Button("Tab options", systemImage: page.isPrivate ? ToolbarButton.newPrivateTab.symbol : ToolbarButton.pageMenu.symbol) {
                presented = true
            }
            .foregroundStyle(.tint)
            .help("Tab options")
            .background {
                if !presented {
                    Button("Settings", action: openSettings)
                        .keyboardShortcut(",")
                        .opacity(0)
                        .accessibilityHidden(true)
                }
            }
            .popover(isPresented: $presented) {
                BrowserPopover(width: typeSize.isAccessibilitySize ? 300 : 260) {
                    options(layout: layout, openSettings: openSettings)
                }
                .buttonStyle(.plain)
                .browserPalette(theme)
                .onDisappear {
                    let action = pending
                    pending = nil
                    action?()
                }
            }
        } else {
            let selected = tools.selection?.intersection(tabs.map(\.id))
            browserMenu(selected.map { "Selected tab actions, \($0.count) selected" } ?? "Tab options",
                        isPrivate: page.isPrivate) {
                if let selected {
                    let eligible = tools.closable(tabs).intersection(selected)
                    Section(selected.count == 1 ? "1 Tab Selected" : "\(selected.count) Tabs Selected") {
                        Button(eligible.count == 1 ? "Close 1 Tab" : "Close \(eligible.count) Tabs",
                               systemImage: "xmark", role: .destructive) {
                            browser.tabManager.close(eligible)
                            tools.selection = nil
                        }
                        .disabled(eligible.isEmpty)
                        if !page.isPrivate {
                            MoveTabs(ids: selected) { tools.selection = nil }.disabled(selected.isEmpty)
                        }
                    }
                    Button("Done Selecting", systemImage: "checkmark") { tools.selection = nil }
                } else {
                    Section { pageActions }
                    Section { submenus }
                }
            }
        }
    }

    // Present the keyboard or the next sheet only after the popover has let go of its anchor.
    private func choose(_ action: @escaping () -> Void) {
        guard presented else { return action() }
        pending = action
        presented = false
    }

    @ViewBuilder private var pageActions: some View {
        if unlocked {
            Button("Search Tabs", systemImage: ToolbarButton.search.symbol) {
                choose {
                    tools.search = ""
                    tools.sorting = false
                }
            }
            if !page.isPrivate {
                Button("Recently Closed", systemImage: "arrow.uturn.backward.square") {
                    choose { tools.showsClosed = true }
                }
            }
            if tools.sorting {
                Button("Done Reordering", systemImage: "checkmark") { choose { tools.sorting = false } }
            }
        }
    }

    @ViewBuilder private var submenus: some View {
        if BrowserApplication.profiles.hasAlternatives {
            ProfileMenu(page: unlocked && browser.tabManager.selectedTab?.isPrivate == page.isPrivate ? browser.tabManager.selectedTab : nil, perform: choose)
        }
        if unlocked {
            Menu(PageMenuItem.tabActions.title, systemImage: PageMenuItem.tabActions.symbol) {
                if !tools.sorting {
                    Button("Reorder Tabs", systemImage: "arrow.up.arrow.down") { choose { tools.sorting = true } }
                }
                Button("Select Tabs", systemImage: "checkmark.circle") {
                    choose {
                        tools.sorting = false
                        tools.selection = []
                    }
                }
                .disabled(tabs.isEmpty)
                if !tools.closable(tabs).isEmpty {
                    Button(tools.closeTitle(tabs, page), systemImage: "xmark", role: .destructive) {
                        choose { tools.asksToCloseAll = true }
                    }
                }
            }
        }
        Menu("Tab Groups", systemImage: "square.on.square") {
            Button("New Tab Group", systemImage: "plus.square.on.square") { choose { tools.group.edit() } }
            Picker("Tab Groups", selection: Binding { page.isPrivate ? browser.tabManager.currentGroup : page.group } set: { id in
                choose {
                    browser.tabManager.show(group: id)
                    show(id)
                }
            }) {
                Text("Tabs").tag(UUID?.none)
                ForEach(browser.tabManager.groups) { Text($0.name).tag($0.id as UUID?) }
            }
            .pickerStyle(.inline)
            if let group = browser.tabManager.groups.first(where: { $0.id == page.group }) {
                GroupActions(group: group, edit: $tools.group, perform: choose)
            }
        }
    }

    private func options(layout: Binding<String>, openSettings: @escaping () -> Void) -> some View {
        VStack(spacing: 0) {
            if unlocked {
                pageActions.labelStyle(OptionLabel.action)
                Divider().padding(.vertical, 6)
            }
            submenus.labelStyle(OptionLabel.submenu)
            Divider().padding(.vertical, 6)
            let shortcuts = typeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
            shortcuts {
                browserShortcuts(haptics: browser.haptics, openSettings: { choose(openSettings) }) {
                    ForEach(ToolbarOptions.tabLayouts, id: \.self) { style in
                        let selected = layout.wrappedValue == style
                        let symbol = style == ToolbarOptions.tabLayouts[0] ? "rectangle.stack" : "square.grid.2x2"
                        Button(style, systemImage: selected ? symbol + ".fill" : symbol) {
                            choose { layout.wrappedValue = style }
                        }
                        .foregroundStyle(selected ? theme.tint : theme.ink)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
            }
            .labelStyle(typeSize.isAccessibilitySize ? OptionLabel.action : .shortcut)
        }
        .foregroundStyle(theme.ink)
        .padding(12)
    }

    private enum OptionLabel: LabelStyle {
        case action, submenu, shortcut

        func makeBody(configuration: Configuration) -> some View {
            if self == .shortcut {
                VStack(spacing: 5) {
                    configuration.icon.font(.body)
                    configuration.title.font(.caption)
                }
                .frame(maxWidth: .infinity, minHeight: 54)
                .contentShape(Rectangle())
            } else {
                HStack(spacing: 10) {
                    configuration.icon.font(.system(size: 18)).frame(width: 24)
                    configuration.title.fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    if self == .submenu {
                        Image(systemName: "chevron.forward").font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
            }
        }
    }
}

private struct TabDialogs: ViewModifier {
    @Environment(\.browserAnimation) private var motion
    @Environment(BrowserStore.self) private var browser
    @Binding var tools: TabTools
    let page: TabSet
    let tabs: [BrowserTab]
    let finish: () -> Void
    let show: (UUID?) -> Void

    func body(content: Content) -> some View {
        let title = tools.closeTitle(tabs, page)
        let confirm = Button(title, role: .destructive) { browser.tabManager.close(tools.closable(tabs)) }
        content
            .animation(motion, value: tools.search != nil)
            .animation(motion, value: tools.selection)
            .animation(motion, value: tools.sorting)
            .onChange(of: page) { tools = TabTools() }
            .onChange(of: browser.privacy.privateIsLocked) { if page.isPrivate { tools = TabTools() } }
            .onChange(of: tools.query) { if tools.selection != nil { tools.selection = [] } }
            .onChange(of: tabs.map(\.id)) { if tools.pulledToClose { tools.pulledToClose = false } }
            .sheet(isPresented: $tools.showsClosed) {
                LibraryView(selection: .recentlyClosed, didRecover: finish)
            }
            .modifier(GroupDialogs(edit: $tools.group, show: show))
            .confirmationDialog(title + "?", isPresented: $tools.asksToCloseAll, titleVisibility: .visible) {
                confirm
            }
            .alert(title + "?", isPresented: $tools.pulledToClose) {
                Button("Cancel", role: .cancel) {}
                confirm
            } message: {
                if page.isPrivate {
                    Text("Closed private tabs can’t be reopened.")
                } else if tabs.contains(where: \.isPinned) {
                    Text("Pinned tabs stay open.")
                }
            }
    }
}

private struct TabActions: ViewModifier {
    @Environment(BrowserStore.self) private var browser
    let tab: BrowserTab
    let sorting: Bool
    var supportsSplit = false
    let finish: () -> Void

    func body(content: Content) -> some View {
        Group {
            if sorting {
                content
                    .overlay(alignment: .topTrailing) {
                        Image(systemName: "line.3.horizontal").padding(8)
                            .background(.regularMaterial, in: Circle()).accessibilityHidden(true)
                    }
                    .draggable(tab.id.uuidString) {
                        Image(systemName: "square.on.square").padding().background(.regularMaterial, in: Circle())
                    }
                    .dropDestination(for: String.self) { items, _ in
                        guard let value = items.first, let id = UUID(uuidString: value) else { return false }
                        return browser.tabManager.reorder(id, onto: tab.id)
                    }
            } else {
                content.contextMenu {
                    if !tab.isPrivate {
                        MoveTabs(ids: [tab.id])
                        Button(tab.isPinned ? "Unpin Tab" : "Pin Tab", systemImage: tab.isPinned ? "pin.slash" : "pin") {
                            browser.tabManager.togglePin(tab)
                        }
                    }
                    if supportsSplit {
                        Button("Open in Split View", systemImage: "rectangle.split.2x1") {
                            browser.tabManager.openInSplitView(tab)
                            finish()
                        }
                    }
                    moves
                    Button("Close Tab", systemImage: "xmark") { browser.tabManager.close(tab) }
                }
            }
        }
        .accessibilityActions { moves }
    }

    @ViewBuilder private var moves: some View {
        let peers = browser.tabManager.siblings(of: tab).filter { $0.isPinned == tab.isPinned }
        if let index = peers.firstIndex(where: { $0.id == tab.id }) {
            if index > 0 {
                Button("Move Earlier", systemImage: "arrow.up") { browser.tabManager.reorder(tab.id, onto: peers[index - 1].id) }
            }
            if index + 1 < peers.count {
                Button("Move Later", systemImage: "arrow.down") { browser.tabManager.reorder(tab.id, onto: peers[index + 1].id) }
            }
        }
    }
}

/// Search and Tab List use the same actions, accessible titles and private icon treatment.
private struct TabRows: View {
    @Environment(BrowserStore.self) private var browser
    @Environment(\.browserTheme) private var theme
    @Environment(\.dynamicTypeSize) private var typeSize
    let tabs: [BrowserTab]
    @Binding var tools: TabTools
    var supportsSplit = false
    var compact = false
    let close: () -> Void

    var body: some View {
        List {
            ForEach(tabs) { tab in
                let selected = tools.selection?.contains(tab.id) ?? (tab.id == browser.tabManager.selectedTabID)
                Button {
                    guard tools.shouldOpen(tab.id) else { return }
                    browser.tabManager.select(tab)
                    close()
                } label: {
                    HStack(spacing: 12) {
                        if tools.selection != nil {
                            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(.tint)
                        } else {
                            tab.previewIcon(size: 36, theme: theme)
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            Text(tab.title).fontWeight(.semibold)
                                .lineLimit(typeSize.isAccessibilitySize ? 4 : 1)
                            if let detail = tab.displayHost, detail != tab.title {
                                Text(detail).font(.subheadline).foregroundStyle(.secondary)
                                    .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                            }
                        }
                        Spacer(minLength: 0)
                        if tab.isPinned { Image(systemName: "pin.fill").font(.footnote) }
                        if selected, tools.selection == nil {
                            Image(systemName: "checkmark").foregroundStyle(.tint)
                        }
                    }
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                }
                .foregroundStyle(theme.ink)
                .accessibilityLabel(tab.spokenTitle)
                .accessibilityValue(tab.displayHost ?? "")
                .accessibilityAddTraits(selected ? .isSelected : [])
                .listRowInsets(compact ? EdgeInsets(top: 4, leading: 14, bottom: 4, trailing: 14) : nil)
                .listRowBackground(theme.panel)
                .listRowSeparator(.hidden)
                .modifier(TabActions(tab: tab, sorting: false, supportsSplit: supportsSplit, finish: close))
                .moveDisabled(!tools.sorting)
                .deleteDisabled(tools.sorting || tools.selection != nil)
            }
            .onMove { [tabs] indices, destination in
                guard let index = indices.first else { return }
                let target = destination > index ? destination - 1 : destination
                guard tabs.indices.contains(target) else { return }
                browser.tabManager.reorder(tabs[index].id, onto: tabs[target].id)
            }
            .onDelete { [tabs] offsets in
                if let index = offsets.first { browser.tabManager.close(tabs[index], swiped: true) }
            }
        }
        .scrollContentBackground(.hidden)
        .contentMargins(.top, tools.search == nil ? nil : 0, for: .scrollContent)
        .environment(\.editMode, .constant(tools.sorting ? .active : .inactive))
        .overlay {
            if tabs.isEmpty && !tools.query.isEmpty {
                if compact {
                    Label("No matching tabs", systemImage: "magnifyingglass").foregroundStyle(theme.ink)
                } else { ContentUnavailableView.search(text: tools.query) }
            }
        }
    }
}

/// A page with no tabs says so; the private one says what it is for.
private struct EmptyTabs<Undo: View>: View {
    @Environment(\.browserAnimation) private var motion
    let isPrivate: Bool
    @ViewBuilder let undo: Undo

    var body: some View {
        ViewThatFits(in: .vertical) {
            message
            ScrollView { message }
        }
        .transition(motion == nil ? .opacity : XenonTheme.rise)
    }

    private var message: some View {
        ContentUnavailableView {
            EmptyScene(symbol: isPrivate ? "hand.raised.fill" : nil)
            Text(isPrivate ? "Private Browsing" : "No Tabs").font(.title2.bold())
        } description: {
            if isPrivate {
                // The scene draws behind the text, where a secondary color is hard to read.
                Text("Private tabs stay out of your history, and their cookies go when you close them.")
                    .foregroundStyle(Color.primary)
            }
        } actions: {
            undo.padding(.top, 12)
        }
    }
}

/// The open tabs as a plain list, for a Tabs button set to open one.
struct TabList: View {
    @Environment(\.browserTheme) private var regularTheme
    @Environment(\.privateBrowserTheme) private var privateTheme
    private var theme: XenonTheme { showsPrivate ? privateTheme : regularTheme }
    @Environment(BrowserStore.self) private var browser
    @Environment(\.browserAnimation) private var motion
    @State var page: TabSet
    @State private var tools = TabTools()
    let close: () -> Void

    private var showsPrivate: Bool { page.isPrivate }
    private func switchGroup(_ id: UUID?) { page = TabSet(isPrivate: false, group: id) }
    private var tabs: [BrowserTab] { browser.tabManager.listedTabs(in: page, matching: tools.query) }
    private var locked: Bool { showsPrivate && browser.privacy.privateIsLocked }

    private func undoButton(includeRecent: Bool = false) -> some View {
        UndoCloseButton(includeRecent: includeRecent) { restore in
            restore()
            close()
        }
    }

    var body: some View {
        let empty = tabs.isEmpty && tools.query.isEmpty && !locked
        NavigationStack {
            TabRows(tabs: tabs, tools: $tools, close: close)
            .safeAreaInset(edge: .top) { TabSearch(tools: $tools) }
            .background {
                theme.tabBackdrop(isPrivate: showsPrivate)
            }
            .overlay {
                ZStack {
                    if empty {
                        EmptyTabs(isPrivate: showsPrivate) {
                            if !showsPrivate { undoButton(includeRecent: true) }
                        }
                    }
                }
                .animation(motion, value: empty)
            }
            .overlay { if locked { PrivateLock() } }
            .safeAreaInset(edge: .bottom) {
                if !showsPrivate && !empty { undoButton() }
            }
            .modifier(TabDialogs(tools: $tools, page: page, tabs: tabs, finish: close, show: switchGroup))
            .navigationTitle(showsPrivate ? "Private Tabs" : browser.tabManager.groups.first { $0.id == page.group }?.name ?? "Tabs")
            .navigationBarTitleDisplayMode(.inline)
            .statusClusterInCorner()
            .toolbar {
                ToolbarItemGroup(placement: .cancellationAction) {
                    TabOptions(tools: $tools, page: page, tabs: tabs, show: switchGroup)
                    BrowserControl(title: showsPrivate ? "Show regular tabs" : "Show private tabs",
                                   symbol: showsPrivate ? "hand.raised.fill" : "hand.raised") {
                        page = TabSet(isPrivate: !showsPrivate, group: browser.tabManager.currentGroup)
                    }
                }
                ToolbarItemGroup(placement: .confirmationAction) {
                    BrowserControl(title: showsPrivate ? "New private tab" : "New tab", symbol: "plus", feedback: .actionOwned) {
                        browser.tabManager.newTab(in: page)
                        close()
                    }
                    BrowserControl(dismissing: "Close", action: close)
                }
            }
        }
        .browserPalette(theme)
        .sheetSurface(theme)
        .presentationDetents([.medium, .large])
    }
}

/// Where a card's page stands in the card, whose title grows with the text.
private struct PageBounds: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? { nil }
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) { value = value ?? nextValue() }
}

private struct TabCard: View {
    private var theme: XenonTheme { shape.theme }
    @Environment(BrowserStore.self) private var browser
    @ObservedObject var tab: BrowserTab
    let shape: PageShape
    let stacked: Bool
    let focused: Bool
    @Binding var departing: UUID?
    let supportsSplit: Bool
    let sorting: Bool
    /// Whether the card is picked while tabs are being selected; `nil` outside that mode.
    let marked: Bool?
    /// Whether the tab's page is in flight between the screen and this card, which stays empty meanwhile.
    let flying: Bool
    let finish: () -> Void
    /// Takes where the card's page is, in the overview's coordinates.
    let place: (CGRect) -> Void
    let select: () -> Void
    @Environment(\.browserAnimation) private var motion
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .footnote) private var iconSize: CGFloat = 16
    /// Distance along the dismissal axis, up in the stack and left in the grid.
    @State private var swipe: CGFloat = 0
    @State private var exitOffset: CGFloat = 0
    /// Where on the card the finger took hold. The card turns about it, so that part leads and the rest trails.
    @State private var grip = UnitPoint.center
    @State private var size = CGSize(width: 1, height: 1)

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
        withAnimation(motion.speed(1.2)) { departing = tab.id }
        let distance = max(1, (stacked ? shape.screen.height : shape.screen.width) + offset)
        let duration = min(0.25, distance / max(1, -speed))
        let slope = max(0, -speed) * duration / distance
        withAnimation(.timingCurve(1.0 / 3, slope / 3, 2.0 / 3, 2.0 / 3, duration: duration)) {
            exitOffset = -distance
        } completion: {
            browser.tabManager.close(tab, swiped: true)
        }
    }

    var body: some View {
        Button(action: select) {
            VStack(spacing: 8) {
                if stacked {
                    caption
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.leading, 12)
                        .padding(.trailing, max(44, size.width * 0.22))
                        .frame(minHeight: 36)
                }
                // Cards keep the shape of the whole display, like the pages they show.
                Color.clear
                    .aspectRatio(shape.aspect, contentMode: .fit)
                    .overlay(alignment: .topLeading) {
                        GeometryReader { card in
                            TabPreview(tab: tab, shape: shape)
                                .flown(to: CGRect(origin: .zero, size: card.size),
                                       from: CGRect(origin: .zero, size: shape.screen.size), radius: shape.radius)
                                .frame(width: card.size.width, height: card.size.height, alignment: .topLeading)
                        }
                    }
                    .overlay {
                        let outline = RoundedRectangle(cornerRadius: shape.radius)
                        outline.strokeBorder(.white.opacity(focused ? 0.42 : 0.22), lineWidth: 1)
                    }
                    .shadow(color: .black.opacity(0.24),
                            radius: stacked ? 16 : 8, y: 6)
                    .opacity(flying ? 0 : 1)
                    .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named(TabOverview.space)) }, action: place)
                    .anchorPreference(key: PageBounds.self, value: .bounds) { $0 }
                if !stacked { caption }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(tab.spokenTitle)
        .accessibilityValue(tab.isPinned ? "Pinned" : "")
        .accessibilityAddTraits(marked ?? (tab.id == browser.tabManager.selectedTabID) ? .isSelected : [])
        .help(title)
        .onGeometryChange(for: CGSize.self, of: \.size) { size = $0 }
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
        .modifier(TabActions(tab: tab, sorting: sorting, supportsSplit: supportsSplit, finish: finish))
        // Held at the top, the top goes first; held at the bottom, the bottom; held in the middle, it stays level.
        .rotationEffect(.degrees(stacked ? 0 : 15 * swipe / travel * (1 - 2 * grip.y)), anchor: grip)
        .offset(x: stacked ? 0 : swipe, y: stacked ? swipe : 0)
        .opacity(stacked ? 1 : 1 + Double(swipe / travel))
        .offset(x: stacked ? 0 : exitOffset, y: stacked ? exitOffset : 0)
        // A card on its way out takes no second swipe or tap.
        .allowsHitTesting(exitOffset == 0)
    }

    private var caption: some View {
        // The symbols take the title's size, so large text grows them beside it instead of over it.
        HStack(spacing: 8) {
            if focused && tab.isPinned { Image(systemName: "pin.fill").foregroundStyle(.tint) }
            tab.previewIcon(size: iconSize, theme: theme).frame(width: iconSize, height: iconSize)
            Text(title).lineLimit(typeSize.isAccessibilitySize ? 3 : 1).opacity(focused ? 1 : 0)
        }
        .font(stacked ? .headline : .footnote.weight(.medium))
        .foregroundStyle(theme.ink)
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

/// Choose the axis before the outer group pager begins. Only browsing accepts both directions.
struct TabPan: UIGestureRecognizerRepresentable {
    let axis: Axis
    var browsing = false
    var enabled = true
    var onTouch: (() -> Void)?
    private let tracking: (space: Namespace.ID, update: (CGPoint?, Bool) -> Void)?
    private let action: ((CGPoint, CGFloat, CGFloat, Bool) -> Void)?

    init(axis: Axis, browsing: Bool = false, enabled: Bool, onTouch: (() -> Void)? = nil,
         action: @escaping (CGPoint, CGFloat, CGFloat, Bool) -> Void) {
        self.axis = axis
        self.browsing = browsing
        self.enabled = enabled
        self.onTouch = onTouch
        self.action = action
        tracking = nil
    }

    init(space: Namespace.ID, enabled: Bool, track: @escaping (CGPoint?, Bool) -> Void) {
        axis = .horizontal
        browsing = true
        self.enabled = enabled
        tracking = (space, track)
        action = nil
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func updateUIGestureRecognizer(_ pan: UIPanGestureRecognizer, context: Context) {
        context.coordinator.axis = axis
        context.coordinator.browsing = browsing
        context.coordinator.onTouch = onTouch
        pan.isEnabled = enabled
    }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.delegate = context.coordinator
        return pan
    }

    func handleUIGestureRecognizerAction(_ pan: UIPanGestureRecognizer, context: Context) {
        // A tile lifts on a horizontal pan but follows both axes, even outside its
        // scroll view. A cancelled pan never supplies a drop point.
        if let (space, track) = tracking {
            switch pan.state {
            case .began, .changed, .ended:
                track(context.converter.location(in: .named(space)), pan.state == .ended)
            case .cancelled, .failed: track(nil, true)
            default: break
            }
            return
        }
        guard let action else { return }
        let held = context.coordinator
        let delta = pan.translation(in: nil)
        let velocity = pan.velocity(in: nil)
        let offset = browsing ? delta.x : min(0, axis == .vertical ? delta.y : delta.x)
        switch pan.state {
        // The view has not moved yet, so this is a point on it.
        case .began:
            held.start = context.converter.localLocation
            action(held.start, offset, 0, false)
        case .changed: action(held.start, offset, 0, false)
        case .ended: action(held.start, offset, axis == .vertical ? velocity.y : velocity.x, true)
        case .cancelled, .failed: action(held.start, 0, 0, true)
        default: break
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var start = CGPoint.zero
        var axis = Axis.horizontal
        var browsing = false
        var onTouch: (() -> Void)?

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            onTouch?()
            return true
        }

        func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            guard let pan = recognizer as? UIPanGestureRecognizer else { return false }
            let velocity = pan.velocity(in: pan.view)
            if axis == .vertical { return velocity.y < 0 && abs(velocity.y) > abs(velocity.x) }
            return (browsing || velocity.x < 0) && abs(velocity.x) > abs(velocity.y)
        }

        func gestureRecognizer(_ recognizer: UIGestureRecognizer,
                               shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
            other.view is UIScrollView
        }
    }
}

/// The same choices are reachable from Tabs and from behind a profile lock.
/// Only a deliberately chosen web address can cross between stores.
struct ProfileMenu: View {
    @EnvironmentObject private var scene: BrowserScene
    @EnvironmentObject private var profiles: BrowserProfiles
    @Environment(BrowserStore.self) private var browser
    var page: BrowserTab?
    var link: URL?
    var perform: (@escaping () -> Void) -> Void = { $0() }
    var quickSettings: (() -> Void)?
    var addressIcon: BrowserProfiles.Identity?
    var menuSettings: (() -> Void)?
    @Environment(\.browserTheme) private var theme
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var presented = false
    @State private var pending: (() -> Void)?

    var body: some View {
        if let quickSettings {
            switcher(settings: quickSettings)
        } else if let link {
            openMenu(link)
        } else {
            let current = profiles.identity(browser.profile.id)
            Menu {
                if profiles.hasAlternatives { Section("Switch Profile") { targets() } }
                if let menuSettings {
                    Button("Profile settings", systemImage: ToolbarButton.settings.symbol,
                           action: browser.haptics.toolbarAction(.settings, perform: menuSettings))
                }
                if let page, !browser.privacy.isLocked(page), let url = page.continuationURL { openMenu(url) }
            } label: {
                Label { Text(current.name) } icon: { ProfileIcon(item: current, size: 22) }
            }
            .accessibilityLabel("Profiles, " + current.name)
            .help("Switch Profile")
        }
    }

    private func switcher(settings: @escaping () -> Void) -> some View {
        let button = ToolbarButton.profiles
        let current = profiles.identity(browser.profile.id)
        return Button(action: browser.haptics.toolbarAction(button) { presented = true }) {
            if let addressIcon {
                ProfileIcon(item: addressIcon, size: 20).accessibilityHidden(true)
            } else {
                Image(systemName: button.symbol)
            }
        }
        .buttonStyle(BrowserIconButtonStyle(symbolSize: 20))
        .accessibilityLabel(button.title)
        .accessibilityIdentifier(addressIcon == nil ? button.title : "Address bar profile")
        .accessibilityValue(addressIcon.map { $0.name + ", " + $0.iconDescription } ?? current.name)
        .help(button.title)
        .popover(isPresented: $presented) {
            BrowserPopover(width: typeSize.isAccessibilitySize ? 300 : 260, header: {
                HStack {
                    Text(SettingsPage.profiles.title).font(.headline)
                    Spacer()
                    BrowserControl(title: "Profile settings", symbol: ToolbarButton.settings.symbol) {
                        pending = settings
                        presented = false
                    }
                }
                .padding(.leading, 16)
                .padding(.trailing, 6)
                Divider()
            }) {
                VStack(spacing: 4) {
                    let next = profiles.preferred(for: nil, in: browser.profileScene)
                    if next.id != current.id || profiles.focus != nil {
                        LabeledContent("New Browsing", value: next.name)
                            .font(.subheadline)
                            .foregroundStyle(theme.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    ForEach(profiles.choices) { item in
                        ProfileRow(item: item, active: item.id == current.id) {
                            pending = { Task { await scene.select(item.id) } }
                            presented = false
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            }
            .buttonStyle(.plain)
            .foregroundStyle(theme.ink)
            .browserPalette(theme)
            .onDisappear {
                let action = pending
                pending = nil
                action?()
            }
        }
    }

    @ViewBuilder private func openMenu(_ url: URL) -> some View {
        if BrowserEntry.web(url) {
            Menu("Open in Another Profile", systemImage: "arrow.up.forward.square") {
                targets(Kagi.withoutToken(url))
            }
        }
    }

    private func targets(_ url: URL? = nil) -> some View {
        ForEach(profiles.choices.filter { $0.id != browser.profile.id }) { item in
            Button {
                perform {
                    Task { await scene.select(item.id, opening: url.map { .init(url: $0) }) }
                }
            } label: {
                Label { Text(item.name) } icon: {
                    if item.locked { Image(systemName: "lock") }
                    else { ProfileIcon(item: item, size: 22) }
                }
            }
        }
    }
}
