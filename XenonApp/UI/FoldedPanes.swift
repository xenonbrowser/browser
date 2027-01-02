import SwiftUI
import XenonCore

extension GeometryProxy {
    /// The halves a fold leaves of this space. `division` is in the window's coordinates. `height` measures past the
    /// safe area, so a keyboard does not hide the lower half from the answer.
    func halves(around division: CGRect?, height: CGFloat? = nil) -> (first: CGRect, second: CGRect)? {
        let size = CGSize(width: size.width, height: height ?? size.height)
        let local = division.map { gap in
            let origin = frame(in: .global).origin
            return gap.offsetBy(dx: -origin.x, dy: -origin.y).intersection(CGRect(origin: .zero, size: size))
        }
        return BrowserLayout(size: size, division: local, split: false).regions
    }
}

/// Whether Settings and the Library show both halves over the whole window: on a half-open Duo, or on any wide window once
/// a person pulls the sheet up. The window owns it, so both sides of a swap between the sheet and the panes agree.
@MainActor @Observable
final class PaneFold {
    private(set) var isSpread = false
    /// How far the surface behind the panes has the shape of the sheet that they leave or become, from 0 to 1.
    private(set) var gathered = 0.0
    /// How far the content of the side that arrives is still out of sight.
    private(set) var bare = 0.0
    /// The card's place in the window.
    private(set) var card = CGRect.null
    /// What the side that left showed in the card. It covers the other one until that has loaded.
    private(set) var picture: UIView?
    private(set) var size = CGSize.zero
    /// The last fold, which the panes keep while they leave. New halves would shift everything in them first.
    private(set) var division: CGRect?
    private var isExpanded = false
    private var isWide = false
    private var halfOpen = false
    private var holds = 0
    /// Where a flat window puts the sheet, upright and on its side.
    @ObservationIgnored private var places: [CGSize: CGRect] = [:]
    @ObservationIgnored private var last = CGRect.null
    @ObservationIgnored private var showsPanes = false
    @ObservationIgnored private var showsSheet = false
    @ObservationIgnored private var isPulled = false
    /// A view in the sheet.
    @ObservationIgnored private weak var sheet: UIView?
    @ObservationIgnored private lazy var pull = PanePull(fold: self)
    @ObservationIgnored weak var haptics: BrowserHaptics?

    private var motion: Animation? { UIAccessibility.isReduceMotionEnabled ? nil : .spring(.browser) }
    private var spreads: Bool { halfOpen || isExpanded && isWide }

    /// Whether a person can choose between the sheet and the whole window. A fold decides for itself.
    var canExpand: Bool { isWide && !halfOpen && holds == 0 }

    func update(_ window: BrowserWindow) {
        if size != window.size { division = nil }
        size = window.size
        keepPlace()
        isWide = window.layout == .wide
        halfOpen = window.division != nil
        division = window.division ?? division
        // iOS reports the fold while it animates the window. A view it lays out then grows from nothing.
        Task { settle() }
    }

    func toggle() {
        guard canExpand else { return }
        haptics?.play(.tap)
        isExpanded = !isSpread
        settle()
    }

    /// An editor over the panes keeps its draft only while the presentation under it stays, so the swap waits for it.
    func hold(_ holding: Bool) {
        holds += holding ? 1 : -1
        settle()
    }

    func sheetMoved(to place: CGRect) {
        last = place
        keepPlace()
    }

    /// iOS centers the sheet of a flat window, and can move it to one half before it reports the fold. After a turn
    /// either the sheet or the window can report first.
    private func keepPlace() {
        if abs(last.midX - size.width / 2) < 1, last.minY < size.height / 2 { places[size] = last }
    }

    func sheetAppeared() {
        showsSheet = true
        // The swap itself is not animated, and the sheet still appears in it.
        Task { fill() }
    }

    func panesAppeared() {
        showsPanes = true
        Task { if gathered > 0, spreads, !isPulled { grow() } }
    }

    func sheetDisappeared() { showsSheet = false }
    func panesDisappeared() { showsPanes = false }

    func closed() {
        isExpanded = false
        showsPanes = false
        (gathered, bare, picture) = (0, 0, nil)
        settle()
    }

    private func settle() {
        guard holds == 0, !isPulled else { return }
        switch (isSpread, spreads) {
        case (true, true): if gathered > 0 { grow() }
        case (false, false): if bare > 0 { fill() }
        case (true, false): shrink()
        case (false, true): spread()
        }
    }

    /// The panes start as the sheet: its shape, in its place, with a picture of what it showed.
    private func spread() {
        if showsSheet, motion != nil, let sheet,
           let view = Array(sequence(first: sheet, next: \.superview)).last(where: { $0.bounds.size == last.size }),
           // On a fold iOS can already be moving the sheet, so the card starts where the sheet is drawn.
           let drawn = view.layer.presentation(), let window = view.window?.layer.presentation() {
            gather(at: drawn.convert(drawn.bounds, to: window))
            picture = view.snapshotView(afterScreenUpdates: false)
            (gathered, bare) = (1, 1)
        }
        swap()
    }

    /// A sheet on the lower edge of the window has no corners there.
    private func gather(at place: CGRect) {
        card = place
        if place.maxY > size.height - 1 { card.size.height += 100 }
    }

    private func grow() {
        withAnimation(motion, completionCriteria: .logicallyComplete) { gathered = 0 } completion: { [self] in
            if gathered == 0 { picture = nil }
        }
        // The picture leaves last, when its rows are close to those of the list.
        withAnimation(motion.map { _ in .easeIn(duration: Spring.browser.duration) }) { bare = 0 }
    }

    private func fill() {
        withAnimation(motion.map { _ in .easeOut(duration: Spring.browser.duration) }) { bare = 0 } completion: { [self] in
            if !isSpread, bare == 0 { picture = nil }
        }
    }

    private func shrink() {
        guard showsPanes, let motion, gathered > 0 || places[size] != nil else { return swap() }
        if gathered == 0, let place = places[size] { gather(at: place) }
        // A sheet that turns back half way still has its own picture.
        withAnimation(motion) { bare = picture == nil ? 0 : 1 }
        withAnimation(motion, completionCriteria: .logicallyComplete) { gathered = 1 } completion: { [self] in
            guard gathered == 1, isSpread else { return }
            // The Duo can fold again before the card is back.
            guard !spreads, holds == 0 else { return grow() }
            picture = picture ?? pull.view?.resizableSnapshotView(from: card.intersection(CGRect(origin: .zero, size: size)),
                                                                  afterScreenUpdates: false, withCapInsets: .zero)
            bare = 1
            swap()
        }
    }

    private func swap() {
        withTransaction(\.disablesAnimations, true) {
            isSpread.toggle()
            guard !isSpread else { return }
            gathered = 0
            if !halfOpen { division = nil }
        }
    }

    // MARK: Pulling

    /// Hears drags for the sheet and the panes alike, so one drag carries on from the first to the second.
    func listen(in window: UIWindow, from view: UIView) {
        if !isSpread { sheet = view }
        if pull.view !== window { window.addGestureRecognizer(pull) }
    }

    /// Whether a drag from here pulls the sheet up, or the panes down.
    fileprivate func pulls(from start: CGPoint, up: Bool) -> Bool {
        guard canExpand, up != isSpread, gathered == 0, isSpread ? showsPanes : showsSheet else { return false }
        return start.y < (isSpread ? 0 : last.minY) + 80 && (isSpread || last.contains(start))
    }

    /// The upper edge of the card follows the finger between the sheet's place and the top of the window.
    fileprivate func pull(by distance: CGFloat) {
        if !isPulled {
            guard motion != nil, let place = places[size] else {
                pull.state = .ended
                return toggle()
            }
            isPulled = true
            isExpanded = !isSpread
            if isExpanded { spread() } else { gather(at: place) }
        }
        gathered = min(1, max(0, (isExpanded ? 1 : 0) + distance / max(card.minY, 1)))
        // The picture leaves near the top, where its rows meet those of the list.
        bare = isExpanded ? min(1, max(0, gathered * 4 - 0.4)) : 0
    }

    fileprivate func release(at speed: CGFloat) {
        guard isPulled else { return }
        isPulled = false
        let before = isExpanded
        isExpanded = canExpand && (abs(speed) > 300 ? speed < 0 : gathered < 0.5)
        if isExpanded == before { haptics?.play(.tap) }
        if isSpread, spreads { grow() } else { settle() }
    }
}

/// A drag that starts in the bar at the top of Settings or the Library.
private final class PanePull: UIPanGestureRecognizer, UIGestureRecognizerDelegate {
    private unowned let fold: PaneFold

    init(fold: PaneFold) {
        self.fold = fold
        super.init(target: nil, action: nil)
        addTarget(self, action: #selector(moved))
        delegate = self
    }

    @objc private func moved() {
        switch state {
        case .began, .changed: fold.pull(by: translation(in: view).y)
        case .ended: fold.release(at: velocity(in: view).y)
        case .cancelled, .failed: fold.release(at: 0)
        default: break
        }
    }

    func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
        let speed = velocity(in: view), moved = translation(in: view), now = location(in: view)
        guard abs(speed.y) > abs(speed.x) else { return false }
        return fold.pulls(from: CGPoint(x: now.x - moved.x, y: now.y - moved.y), up: speed.y < 0)
    }

    /// The sheet has a pan of its own, for a drag down.
    func gestureRecognizer(_ recognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

    func gestureRecognizer(_ recognizer: UIGestureRecognizer,
                           shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
        // An iPad moves a window by a drag in a bar, and would take this one over.
        other is UIPanGestureRecognizer && other.view is UINavigationBar
    }
}

/// The window a presentation is in, and a view in that presentation.
private struct PaneWindow: UIViewRepresentable {
    let found: (UIWindow, UIView) -> Void

    func makeUIView(context: Context) -> Finder { Finder(found: found) }
    func updateUIView(_ view: Finder, context: Context) {}

    final class Finder: UIView {
        private let found: (UIWindow, UIView) -> Void

        init(found: @escaping (UIWindow, UIView) -> Void) {
            self.found = found
            super.init(frame: .zero)
            isUserInteractionEnabled = false
        }

        required init?(coder: NSCoder) { nil }

        override func didMoveToWindow() {
            if let window { found(window, self) }
        }
    }
}

/// The half of the window a view fills beside another.
enum PaneHalf { case list, page }

extension EnvironmentValues {
    @Entry var paneFold: PaneFold?
    /// Set in both halves, which share the surface behind them.
    @Entry var paneHalf: PaneHalf?
    /// Closes the presentation from every page of its stack.
    @Entry var pageClose: (() -> Void)?
    /// The first page beside a list has nothing to go back to.
    @Entry var isPaneRoot = false
}

@MainActor private let beganTyping = NotificationCenter.default.publisher(for: UITextField.textDidBeginEditingNotification)
    .merge(with: NotificationCenter.default.publisher(for: UITextView.textDidBeginEditingNotification))

/// A list in one half of the window and the page chosen from it in the other. Like a book the list comes first, like a
/// laptop it stands above the fold.
struct FoldedPanes<Choices: View, Page: View>: View {
    @Environment(\.browserWindow) private var window
    @Environment(\.browserTheme) private var theme
    @Environment(\.paneFold) private var fold
    /// Whether the keyboard types into the page rather than the list.
    @State private var typesOnPage = false
    let close: () -> Void
    @ViewBuilder let list: () -> Choices
    @ViewBuilder let page: () -> Page

    var body: some View {
        GeometryReader { space in
            let size = CGSize(width: space.size.width, height: space.size.height + space.safeAreaInsets.bottom)
            let halves = space.halves(around: window.division ?? fold?.division, height: size.height) ?? flat(size)
            let beside = halves.second.minX > 0
            // The keyboard covers the lower half. A field on the page then needs the upper one.
            let lifted = !beside && typesOnPage && space.size.height - halves.second.minY < 200
            let layout = beside ? AnyLayout(HStackLayout(spacing: halves.second.minX - halves.first.maxX))
                                : AnyLayout(VStackLayout(spacing: lifted ? 0 : halves.second.minY - halves.first.maxY))
            layout {
                list()
                    .frame(width: beside ? halves.first.width : nil, height: beside ? nil : halves.first.height)
                    // Covered, not resized, so its field keeps the keyboard while focus moves between the halves.
                    .frame(height: lifted ? 0 : nil, alignment: .top)
                    .opacity(lifted ? 0 : 1)
                    .accessibilityHidden(lifted)
                    .environment(\.paneHalf, .list)
                    .accessibilityElement(children: .contain)
                    .accessibilitySortPriority(1)
                page()
                    .environment(\.paneHalf, .page)
                    .environment(\.pageClose, close)
                    .frame(height: lifted ? halves.first.height : nil)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .accessibilityElement(children: .contain)
            }
            .opacity(1 - (fold?.bare ?? 0))
            .modifier(PaneSurface(theme: theme, showsSky: !lifted, skyWidth: beside ? halves.second.minX : nil,
                                  space: space.frame(in: .global)))
            // SwiftUI reports no focus for the list's field, which is in its bar.
            .onReceive(beganTyping) { note in
                // Once lifted the page is all there is to type in.
                guard !lifted, let field = note.object as? UIView else { return }
                typesOnPage = field.convert(field.bounds, to: nil).midY > space.frame(in: .global).minY + halves.second.minY
            }
        }
        .background {
            // A shortcut on a control in the bar never fires.
            Button(action: close) { Color.clear }
                .frame(width: 1, height: 1)
                .keyboardShortcut(.cancelAction)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .accessibilityAction(.escape, close)
        .paneGrip()
        .onAppear { fold?.panesAppeared() }
        .onDisappear { fold?.panesDisappeared() }
    }

    /// A Duo keeps the halves its fold makes. A large iPad gives the page the room that the list has no use for.
    private func flat(_ size: CGSize) -> (first: CGRect, second: CGRect) {
        let halves = CGRect(origin: .zero, size: size)
            .divided(atDistance: window.folds ? size.width / 2 : min(size.width / 2, 400), from: .minXEdge)
        return (halves.slice, halves.remainder)
    }
}

/// The one surface behind both halves. While the panes trade places with the sheet it has the sheet's shape.
private struct PaneSurface: ViewModifier {
    @Environment(\.paneFold) private var fold
    @Environment(\.colorScheme) private var scheme
    let theme: XenonTheme
    /// The title of a page is drawn on the plain surface, so the sky stops before one beside the list and leaves one
    /// that covers it.
    let showsSky: Bool
    let skyWidth: CGFloat?
    let space: CGRect

    func body(content: Content) -> some View {
        let gathered = fold?.gathered ?? 0
        // The view ends at the safe area and the keyboard. The surface fills the window.
        let window = space.union(CGRect(origin: .zero, size: fold?.size ?? .zero)).insetBy(dx: -40, dy: -40)
        let card = fold.map { $0.card.isNull ? window : window.moved($0.gathered, to: $0.card) } ?? window
        content
            .background(alignment: .topLeading) {
                theme.surfaceCanvas.ignoresSafeArea()
                ZStack(alignment: .topLeading) {
                    theme.settingsCanvas
                    theme.sheetSky(height: 176)
                        .mask {
                            LinearGradient(stops: [.init(color: .black, location: skyWidth == nil ? 1 : 0.6), .init(color: .clear, location: 1)],
                                           startPoint: .leading, endPoint: .trailing)
                        }
                        .frame(width: skyWidth)
                        .ignoresSafeArea()
                        .opacity(showsSky ? 1 : 0)
                }
                .opacity(1 - (fold?.bare ?? 0))
            }
            .overlay(alignment: .topLeading) {
                PaneCover(fold: fold)
                    .offset(x: max(0, card.minX) - space.minX, y: max(0, card.minY) - space.minY)
            }
            .clipShape(PaneCard(frame: card.offsetBy(dx: -space.minX, dy: -space.minY), radius: 38 * gathered))
            .background {
                // A sheet dims the page around it.
                Color.black.opacity(gathered * (scheme == .dark ? 0.48 : 0.2)).ignoresSafeArea()
            }
    }
}

private extension CGRect {
    func moved(_ part: Double, to other: CGRect) -> CGRect {
        func mix(_ from: CGFloat, _ to: CGFloat) -> CGFloat { from + (to - from) * part }
        return CGRect(x: mix(minX, other.minX), y: mix(minY, other.minY),
                      width: mix(width, other.width), height: mix(height, other.height))
    }
}

private struct PaneCover: View {
    let fold: PaneFold?

    var body: some View {
        if let fold, let picture = fold.picture {
            PanePicture { picture }
                .id(ObjectIdentifier(picture))
                .frame(width: picture.bounds.width, height: picture.bounds.height)
                .opacity(fold.bare)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

/// The edge of the panes, from the card of a sheet to the whole window.
private struct PaneCard: Shape {
    var frame: CGRect
    var radius: CGFloat

    var animatableData: AnimatablePair<CGRect.AnimatableData, CGFloat> {
        get { .init(frame.animatableData, radius) }
        set { (frame.animatableData, radius) = (newValue.first, newValue.second) }
    }

    func path(in rect: CGRect) -> Path { Path(roundedRect: frame, cornerRadius: radius) }
}

/// A row that shows its page in the other half and stays marked while that page is up.
struct PaneRow<Label: View>: View {
    @Environment(\.browserTheme) private var theme
    let selected: Bool
    let choose: () -> Void
    @ViewBuilder let label: () -> Label

    var body: some View {
        Button {
            // The keyboard would cover the page below a fold.
            UIApplication.shared.hideKeyboard()
            choose()
        } label: {
            label()
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowBackground(selected ? theme.primary.opacity(0.28) : theme.panel)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct PanePresenter<Item: Identifiable, Panel: View>: ViewModifier {
    @Binding var item: Item?
    let fold: PaneFold?
    let folds: (Item) -> Bool
    let onDismiss: () -> Void
    @ViewBuilder let panel: (Item, Bool) -> Panel

    func body(content: Content) -> some View {
        content
            .sheet(item: side(spread: false), onDismiss: dismissed) { item in
                // Another sheet has its own shape and never parts.
                let parting = folds(item) ? fold : nil
                panel(item, false)
                    .environment(\.paneFold, parting)
                    .overlay { Color.clear.overlay(alignment: .topLeading) { PaneCover(fold: parting) }.ignoresSafeArea().allowsHitTesting(false) }
                    .background {
                        Color.clear
                            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { parting?.sheetMoved(to: $0) }
                            .ignoresSafeArea()
                    }
                    .onAppear { parting?.sheetAppeared() }
                    .onDisappear { parting?.sheetDisappeared() }
            }
            .fullScreenCover(item: side(spread: true), onDismiss: dismissed) { item in
                panel(item, true)
                    .environment(\.paneFold, fold)
                    .presentationBackground(.clear)
            }
    }

    private func isSpread(_ item: Item) -> Bool { fold?.isSpread == true && folds(item) }

    /// One presentation leaves as the other arrives. The one that leaves must not close the item they share.
    private func side(spread: Bool) -> Binding<Item?> {
        Binding {
            item.flatMap { isSpread($0) == spread ? $0 : nil }
        } set: { value in
            if let item, isSpread(item) == spread { self.item = value }
        }
    }

    private func dismissed() {
        guard item == nil else { return }
        fold?.closed()
        onDismiss()
    }
}

extension View {
    /// A sheet that turns into both halves over the whole window while `folds` allows it. `panel` is told which it is in.
    func paneSheet<Item: Identifiable, Panel: View>(
        item: Binding<Item?>, fold: PaneFold?, folds: @escaping (Item) -> Bool = { _ in true },
        onDismiss: @escaping () -> Void = {}, @ViewBuilder panel: @escaping (Item, Bool) -> Panel
    ) -> some View {
        modifier(PanePresenter(item: item, fold: fold, folds: folds, onDismiss: onDismiss, panel: panel))
    }

    /// Lets a person pull the sheet up to fill a wide window, and back down.
    func paneGrip() -> some View { modifier(PaneGrip()) }

    /// Puts a sheet on the half of a book that the browser's buttons leave free.
    func sheetPlacement() -> some View { modifier(SheetPlacement()) }

    /// How tall a sheet can stand. Like a laptop, a Duo leaves it the lower half.
    func sheetDetents(_ detents: Set<PresentationDetent> = [.large]) -> some View {
        modifier(SheetDetents(detents: detents))
    }

    /// Keeps the presentation while a page in it holds a draft, a filter or a selection that a new one would lose.
    func holdsFold(_ holding: Bool = true) -> some View {
        background { if holding { FoldHold() } }
    }

    /// An editor or picker that opens over Settings, the Library or a page. It keeps its own way back and close.
    func nestedSheet(_ detents: Set<PresentationDetent> = [.large]) -> some View {
        nestedCover().sheetPlacement().sheetDetents(detents)
    }

    /// The same for one that covers the window.
    func nestedCover() -> some View { modifier(NestedPresentation()) }
}

private struct SheetPlacement: ViewModifier {
    @Environment(\.browserWindow) private var window
    @Environment(\.layoutDirection) private var direction
    @AppStorage(ToolbarOptions.rightKey) private var onRight = true

    func body(content: Content) -> some View {
        if #available(iOS 27, *) {
            let book = window.division.map { $0.height > $0.width } == true
            content.presentationPlacement(!book ? .automatic : onRight == (direction == .leftToRight) ? .leading : .trailing)
        } else {
            content
        }
    }
}

private struct SheetDetents: ViewModifier {
    @Environment(\.browserWindow) private var window
    let detents: Set<PresentationDetent>

    func body(content: Content) -> some View {
        content.presentationDetents(window.lowerHalf.map { [$0] } ?? detents)
    }
}

/// The handle at the top of Settings and the Library. A tap does what the drag does, for VoiceOver and the keyboard.
private struct PaneGrip: ViewModifier {
    @Environment(\.browserWindow) private var window
    @Environment(\.paneFold) private var fold
    @Environment(BrowserStore.self) private var browser

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .top) {
                if let fold, fold.canExpand, fold.gathered == 0 {
                    let title = fold.isSpread ? "Exit Full Screen" : "Full Screen"
                    Button(action: fold.toggle) {
                        Capsule().fill(Color.primary.opacity(0.35)).frame(width: 36, height: 5)
                            .padding(.horizontal, 12).padding(.top, 6).padding(.bottom, 10)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(title)
                    .help(title)
                    // The bar of a Duo lies in its safe area. An iPad keeps the top edge for itself.
                    .ignoresSafeArea(edges: window.folds ? .top : [])
                }
            }
            .background {
                if let fold {
                    PaneWindow { window, view in
                        fold.haptics = browser.haptics
                        fold.listen(in: window, from: view)
                    }
                }
            }
    }
}

private struct NestedPresentation: ViewModifier {
    func body(content: Content) -> some View {
        content
            .environment(\.paneHalf, nil)
            .environment(\.pageClose, nil)
            .environment(\.isPaneRoot, false)
            .environment(\.routesSettings, false)
            .holdsFold()
    }
}

private struct FoldHold: View {
    @Environment(\.paneFold) private var fold

    var body: some View {
        Color.clear
            .onAppear { fold?.hold(true) }
            .onDisappear { fold?.hold(false) }
    }
}
