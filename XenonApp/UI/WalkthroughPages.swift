import SwiftUI
import XenonCore

// What the first-launch tour, the feedback tip, What’s New and the Xenon Sync guide lay out alike. Each owns its own pages and copy.

/// The space a walkthrough fills, and how its pages stand in it.
struct WalkthroughRoom {
    let size: CGSize
    /// The safe area above the pages, which the artwork's background fills.
    let top: CGFloat
    /// How much of `top` the artwork itself may take, because the system draws only in the corners there.
    let lift: CGFloat
    /// The safe area below the pages, the keyboard included.
    let bottom: CGFloat
    /// Whether a lesson stands beside its artwork.
    var compact: Bool
    /// Each page and its footer share the same physical halves, regardless of reading direction.
    let regions: (first: CGRect, second: CGRect)?

    init(_ space: GeometryProxy, occlusions: [CGRect], besideUnder height: CGFloat, division: CGRect?) {
        size = space.size
        (top, bottom) = (space.safeAreaInsets.top, space.safeAreaInsets.bottom)
        let local = division.map { gap in
            let origin = space.frame(in: .global).origin
            return gap.offsetBy(dx: -origin.x, dy: -origin.y).intersection(CGRect(origin: .zero, size: space.size))
        }
        regions = BrowserLayout(size: space.size, division: local, split: false).regions
        compact = regions.map { $0.second.minX > 0 } ?? size.standsLessonBesideArtwork(under: height)
        let lane = BrowserLayout.topToolbarLane(span: 0...size.width, width: size.width, safeTop: top,
                                                exclusions: occlusions.map { $0.offsetBy(dx: -space.safeAreaInsets.leading, dy: 0) })
        // The widest artwork.
        let middle = size.width / 2
        lift = regions == nil && lane.map { $0.minX <= middle - 160 && $0.maxX >= middle + 160 } == true ? top : 0
    }

    /// For a page whose field the keyboard comes and goes under. Moving the lesson beside the artwork would lose the field.
    var withoutKeyboard: WalkthroughRoom {
        var room = self
        room.compact = CGSize(width: size.width, height: size.height + bottom).standsLessonBesideArtwork()
        return room
    }

    /// Whether the keyboard is up. A page then needs the height more than the controls below it do.
    var isTyping: Bool { bottom > 120 }

    /// Marks the field a page scrolls to once the keyboard is up.
    static let field = "walkthrough.field"

    var artworkWidth: CGFloat { regions?.second.minX ?? (compact ? size.width * 0.36 : 0) }

    /// Keep the navigation in the lesson column, including on a right-to-left display.
    func footerInsets(_ direction: LayoutDirection) -> EdgeInsets {
        let width = artworkWidth
        let trailing = regions != nil && direction == .rightToLeft
        return EdgeInsets(top: 0, leading: trailing ? 0 : width, bottom: 0, trailing: trailing ? width : 0)
    }
}

/// Holds a walkthrough's pages and the controls below them.
struct WalkthroughSurface<Content: View>: View {
    var besideUnder: CGFloat = 470
    var division: CGRect?
    @ViewBuilder let content: (WalkthroughRoom) -> Content
    @State private var occlusions: [CGRect] = []

    var body: some View {
        GeometryReader { space in
            content(WalkthroughRoom(space, occlusions: occlusions, besideUnder: besideUnder, division: division))
        }
        .background {
            // A view hears only of the regions that overlap it, so ask from the whole window.
            Color.clear
                .onGeometryChange(for: [CGRect].self) { proxy in
                    guard #available(iOS 27.1, *) else { return [] }
                    return proxy.reservedRegions(kind: .occlusion).map(\.frame)
                } action: { occlusions = $0 }
                .ignoresSafeArea()
        }
    }
}

extension View {
    /// The place of the controls below a walkthrough's pages. They leave the height to the pages.
    func walkthroughFooter(in room: WalkthroughRoom, direction: LayoutDirection = .leftToRight) -> some View {
        padding(.horizontal, 22)
            .padding(.vertical, 4)
            .frame(maxWidth: 464)
            .padding(room.footerInsets(direction))
    }
}

/// The page in view, and any swipe or animation on its way to another.
struct WalkthroughPosition<Page: Hashable> {
    var page: Page
    /// The page a swipe began on, until the swipe comes to rest.
    var swipeStart: Page?
    var paging = false
}

/// Pages side by side, turned with a swipe. A single page stays still.
struct WalkthroughPager<Page: Hashable, Content: View>: View {
    private struct ScrollState: Equatable {
        let displayed: Page?
        let laidOutPages: Int
    }

    private struct ScrollDemand: Equatable {
        let page: Page
        let laidOutPages: Int
        let paging: Bool
    }

    @Environment(BrowserStore.self) private var browser
    @Environment(\.browserAnimation) private var motion
    @Environment(\.layoutDirection) private var direction
    @Binding var position: WalkthroughPosition<Page>
    let pages: [Page]
    /// Builds the pages again at each new width. Without it they keep their state and settle on the page in view.
    var rebuilds = false
    let move: (Int) -> Void
    @ViewBuilder let content: (Page, CGSize) -> Content
    /// Pages someone has come past, which keep their state.
    @State private var passed: Set<Page> = []
    /// The page the scroll view was last sent to. It follows `position.page`.
    @State private var target: Page?
    /// The page currently filling the viewport, measured from its actual frame.
    @State private var displayed: Page?
    /// How many pages the scroll view has laid out in its content size.
    @State private var laidOutPages = 0

    /// The pages from one to another and those beside them, so that a swipe or a jump never crosses an empty page.
    private func around(_ start: Page, _ end: Page) -> ArraySlice<Page> {
        let ends = [start, end].compactMap(pages.firstIndex)
        guard let first = ends.min(), let last = ends.max() else { return pages[...] }
        return pages[max(first - 1, 0)...min(last + 1, pages.count - 1)]
    }

    private var pageIsLaidOut: Bool {
        guard let index = pages.firstIndex(of: position.page) else { return false }
        return index < laidOutPages
    }

    var body: some View {
        GeometryReader { viewport in
            if pages.count == 1, let only = pages.first {
                content(only, viewport.size)
                    .frame(width: viewport.size.width, height: viewport.size.height)
            } else {
                ScrollViewReader { pager in
                    ScrollView(.horizontal) {
                        // A LazyHStack builds pages on demand too, but still offers the controls of the pages beside
                        // the one in view, whatever accessibilityHidden says.
                        let near = around(position.page, position.page)
                        HStack(spacing: 0) {
                            ForEach(pages, id: \.self) { item in
                                ZStack {
                                    if near.contains(item) || passed.contains(item) {
                                        content(item, viewport.size).transition(.identity)
                                    }
                                }
                                .frame(width: viewport.size.width, height: viewport.size.height)
                                // Scroll position can name a page before its controls reach their tap targets.
                                .accessibilityHidden(item != position.page || item != target || item != displayed || position.paging)
                            }
                        }
                        .scrollTargetLayout()
                    }
                    .scrollIndicators(.hidden)
                    .scrollTargetBehavior(.paging)
                    .scrollPosition(id: Binding<Page?>(get: { target ?? position.page }, set: {
                        guard let page = $0, page != target else { return }
                        (target, position.page) = (page, page)
                    }), anchor: rebuilds ? .center : nil)
                    .onScrollGeometryChange(for: ScrollState.self) { geometry in
                        let width = geometry.containerSize.width
                        guard width > 0 else { return ScrollState(displayed: nil, laidOutPages: 0) }
                        let count = Int((geometry.contentSize.width / width).rounded())
                        let raw = geometry.visibleRect.minX / width
                        let nearest = Int(raw.rounded())
                        let aligned = abs(raw - CGFloat(nearest)) * width <= 1
                        let index = direction == .rightToLeft ? count - 1 - nearest : nearest
                        let shown = aligned && pages.indices.contains(index) ? pages[index] : nil
                        return ScrollState(displayed: shown, laidOutPages: count)
                    } action: { _, state in
                        if state.laidOutPages > 0 { laidOutPages = state.laidOutPages }
                        if let page = state.displayed { displayed = page }
                    }
                    .onScrollPhaseChange { _, phase in
                        position.paging = phase != .idle
                        if phase == .interacting { position.swipeStart = position.page }
                        if phase == .idle, let start = position.swipeStart {
                            if position.page != start { browser.haptics.play(.tap) }
                            position.swipeStart = nil
                        }
                    }
                    .accessibilityScrollAction { edge in
                        if edge == .leading { move(-1) }
                        if edge == .trailing { move(1) }
                    }
                    .onAppear {
                        guard rebuilds else { return }
                        position.swipeStart = nil
                        position.paging = false
                        target = position.page
                        pager.settle(on: position.page)
                    }
                    .onChange(of: position.page, initial: true) { old, new in
                        passed.formUnion(around(old, new))
                        if old == new { target = new }
                    }
                    .task(id: ScrollDemand(page: position.page, laidOutPages: laidOutPages, paging: position.paging)) {
                        guard !position.paging, displayed != position.page, pageIsLaidOut else { return }
                        // SwiftUI can drop a scroll asked for while it handles a quick tap or before newly appended
                        // pages finish laying out. Wait for the next turn of the main loop, then confirm it moved.
                        await Task.yield()
                        guard !Task.isCancelled, !position.paging, displayed != position.page, pageIsLaidOut else { return }
                        if target != position.page {
                            withAnimation(motion) { target = position.page }
                        }
                        try? await Task.sleep(for: .milliseconds(50))
                        guard !Task.isCancelled, !position.paging, displayed != position.page, pageIsLaidOut else { return }
                        withAnimation(motion) { pager.scrollTo(position.page, anchor: rebuilds ? .center : .leading) }
                    }
                    .onChange(of: viewport.size) { _, _ in
                        if !rebuilds { pager.settle(on: position.page) }
                    }
                }
                // A split window expanding on Duo invalidates every horizontal offset.
                // Rebuild the scroll container at its new width, keeping selection with its owner.
                .id(rebuilds ? viewport.size.width : 0)
            }
        }
        // Page by the screen width. Landscape safe-area insets would otherwise
        // leave part of the neighbouring illustration inside the scroll view.
        .ignoresSafeArea(.container, edges: .horizontal)
    }
}

/// Back, a dot for each page and Next, which finishes on the last one. Without `finish`, the last page holds what comes next.
struct WalkthroughNavigation<Page: Hashable>: View {
    @Environment(\.browserTheme) private var theme
    @Environment(\.browserAnimation) private var motion
    @Environment(\.dismiss) private var dismiss
    @Environment(\.layoutDirection) private var direction
    let page: Page
    let pages: [Page]
    /// Whether there is a page to go back to, which can lie before the first dot.
    let hasEarlier: Bool
    let finish: String?
    var spacing: CGFloat?
    let move: (Int) -> Void

    var body: some View {
        let index = pages.firstIndex(of: page) ?? 0
        let final = page == pages.last
        let hidesNext = final && finish == nil
        HStack(spacing: spacing) {
            BrowserControl(title: "Back", symbol: "chevron.backward", feedback: .actionOwned) { move(-1) }
                .floatingBrowserControl(in: Circle())
                .padding(2)
                .opacity(hasEarlier ? 1 : 0)
                .disabled(!hasEarlier)
                .accessibilityHidden(!hasEarlier)
            Spacer(minLength: 0)
            HStack(spacing: 0) {
                ForEach(pages, id: \.self) { item in
                    Capsule().fill(item == page ? theme.tint : theme.ink.opacity(0.25))
                        .frame(width: item == page ? 20 : 7, height: 7)
                        .frame(maxWidth: 26, minHeight: 44)
                }
            }
            .animation(motion, value: page)
            .contentShape(Rectangle())
            .overlay {
                GeometryReader { area in
                    Color.clear.contentShape(Rectangle()).onTapGesture { point in
                        let x = direction == .rightToLeft ? area.size.width - point.x : point.x
                        move(Int(x * CGFloat(pages.count) / area.size.width) - index)
                    }
                }
            }
            .accessibilityElement()
            .accessibilityLabel("Step \(index + 1) of \(pages.count)")
            .accessibilityAdjustableAction { move($0 == .increment ? 1 : -1) }
            Spacer(minLength: 0)
            BrowserControl(title: final ? finish ?? "Next" : "Next",
                           symbol: final && !hidesNext ? "checkmark" : "arrow.forward",
                           feedback: final ? .automatic : .actionOwned) {
                if final { dismiss() } else { move(1) }
            }
            .foregroundStyle(.white)
            .padding(2)
            .background(theme.badgeGradient(isPrivate: false), in: Circle())
            .opacity(hidesNext ? 0 : 1)
            .disabled(hidesNext)
            .accessibilityHidden(hidesNext)
        }
    }
}

/// A lesson below its artwork, or beside it in a short, wide window. The artwork gives up height to a lesson that would
/// otherwise scroll.
struct WalkthroughPage<Artwork: View, Lesson: View>: View {
    @Environment(\.browserTheme) private var theme
    @Environment(\.browserAnimation) private var motion
    @Environment(\.layoutDirection) private var direction
    @Namespace private var space
    let size: CGSize
    let room: WalkthroughRoom
    /// The height the artwork takes where the lesson leaves it.
    let artHeight: CGFloat
    /// Turns the page from a tap near either side.
    var move: ((Int) -> Void)?
    /// Answers a tap that misses every control, on a page without `move`.
    var missed: (() -> Void)?
    /// Receives the height that fits the whole page.
    var measured: ((CGFloat) -> Void)?
    @ViewBuilder let artwork: (CGSize) -> Artwork
    @ViewBuilder let lesson: Lesson
    @State private var lessonHeight: CGFloat = 0

    /// Less than this would put the lesson under Close.
    private static var leastArtHeight: CGFloat { 76 }

    var body: some View {
        let compact = room.compact, top = room.top
        let lift = compact ? 0 : room.lift
        let regions = room.regions
        let width = regions?.first.width ?? (compact ? size.width * 0.36 : size.width)
        let gap = regions.map { compact ? $0.second.minX - $0.first.maxX : $0.second.minY - $0.first.maxY } ?? 0
        // Measure at the final text width, even when the pager first proposes a
        // narrow size during presentation. A transient wrap must not size the sheet.
        let column = compact ? size.width - width - gap : size.width
        let lessonWidth = min(440, max(0, column - 44))
        let fitted = max(size.height + lift - lessonHeight, Self.leastArtHeight)
        let height = compact ? size.height : regions?.first.height ?? min(artHeight, fitted)
        // Artwork is drawn for 124 points or more, and shrinks as a whole below that.
        let drawn = max(height, min(artHeight, 124))
        let layout = compact ? AnyLayout(HStackLayout(spacing: gap)) : AnyLayout(VStackLayout(spacing: gap))
        let clearance: CGFloat = regions != nil ? 52 : compact ? 48 : 0
        let viewportHeight = max(0, size.height + lift - clearance - (compact ? 0 : height + gap))
        layout {
            artwork(CGSize(width: width, height: drawn))
                .scaleEffect(height / max(1, drawn))
                .frame(width: width, height: height)
                .background {
                    theme.horizon(markSize: StartPageMark.side, centerY: height / 2 + top - lift)
                        .frame(width: width, height: height + top - lift + 26)
                        .mask(LinearGradient(colors: [.black, .black, compact ? .clear : .black],
                                             startPoint: .leading, endPoint: .trailing))
                        .offset(y: (26 - top + lift) / 2)
                        .allowsHitTesting(false)
                }
                .background { sideTaps }
                .environment(\.layoutDirection, direction)
            ScrollViewReader { reader in
                ScrollView {
                    lesson
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(width: measured == nil ? nil : lessonWidth, alignment: .center)
                        .frame(maxWidth: 440)
                        .padding(.horizontal, 22)
                        .padding(.vertical, 12)
                        // Measure the intrinsic lesson, before the viewport fills any extra space.
                        .onGeometryChange(for: CGFloat.self) { proxy in
                            lessonWidth > 0 ? ceil(proxy.size.height) : 0
                        } action: { height in
                            guard height > 0 else { return }
                            lessonHeight = height
                            measured?(height + (compact ? 48 : artHeight))
                        }
                        .frame(maxWidth: .infinity, minHeight: viewportHeight, alignment: .top)
                        .background { sideTaps }
                }
                .scrollBounceBehavior(.basedOnSize)
                // A scroll view reaches into any safe area it touches, and lifted artwork stands in the one above.
                .mask { Rectangle().padding(.bottom, -room.bottom) }
                // The system stops as soon as the field clears the keyboard, which leaves it under Hide keyboard.
                .onChange(of: room.bottom) { _, _ in
                    if room.isTyping { withAnimation(motion) { reader.scrollTo(WalkthroughRoom.field, anchor: .bottom) } }
                }
                .padding(.top, clearance)
            }
            .environment(\.layoutDirection, direction)
        }
        .environment(\.layoutDirection, regions == nil ? direction : .leftToRight)
        .padding(.top, -lift)
        .coordinateSpace(.named(space))
    }

    @ViewBuilder private var sideTaps: some View {
        if let move {
            Color.clear.contentShape(Rectangle())
                .onTapGesture(coordinateSpace: .named(space)) { point in
                    let x = direction == .rightToLeft ? size.width - point.x : point.x
                    if x < size.width / 4 { move(-1) }
                    if x > size.width * 0.75 { move(1) }
                }
                .accessibilityHidden(true)
        } else if let missed {
            Color.clear.contentShape(Rectangle()).onTapGesture(perform: missed).accessibilityHidden(true)
        }
    }
}

/// The symbol a page without a drawing of its own stands under.
struct WalkthroughSymbol: View {
    @Environment(\.browserAnimation) private var motion
    let name: String

    var body: some View {
        BrowserControl.glyph(name, size: 56)
            .font(.system(size: 46, weight: .semibold, design: .rounded))
            .contentTransition(motion == nil ? .identity : .symbolEffect(.replace))
            .frame(width: 100, height: 100)
            .floatingBrowserControl(in: Circle())
            .accessibilityHidden(true)
    }
}

extension CGSize {
    /// Whether a lesson stands beside its artwork, because the space is wide and shorter than `height`.
    func standsLessonBesideArtwork(under height: CGFloat = 470) -> Bool {
        self.height < height && width > 540
    }
}

struct WalkthroughHeading: View {
    @Environment(\.browserTheme) private var theme
    let title: String
    let detail: String
    var size = Font.TextStyle.largeTitle

    var body: some View {
        Text(title)
            .font(.system(size, design: .rounded, weight: .bold))
            .lineLimit(nil)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
        Text(detail)
            .font(.body).lineSpacing(3)
            .foregroundStyle(theme.ink.opacity(0.8))
    }
}

struct WalkthroughPickerRow<Choices: View>: View {
    let title: String
    let picker: Choices

    init(_ title: String, _ picker: Choices) {
        self.title = title
        self.picker = picker
    }

    var body: some View {
        let label = Text(title).accessibilityHidden(true)
        let menu = picker.labelsHidden().pickerStyle(.menu)
            .accessibilityIdentifier(title)
            .frame(minHeight: 44)
        AdaptiveStack(columnSpacing: 4) { row in
            label
            if row { Spacer(minLength: 8) }
            menu.fixedSize(horizontal: row, vertical: !row)
        }
        .frame(maxWidth: .infinity)
    }
}
