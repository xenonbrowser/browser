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
    /// How a person left Settings or the Library on a flat window, for the next time one opens.
    struct Kept: Codable, Equatable {
        static let key = "xenon.panes"
        var isExpanded = false
        /// Where a flat window puts the sheet, upright and on its side.
        var places: [CGSize: CGRect] = [:]
    }
    private(set) var kept = Kept()
    private(set) var isSpread = false
    /// How far the panes have the shape of the sheet that they leave or become, from 0 to 1.
    private(set) var gathered = 0.0
    /// Whether the one pane in sight stands in for the sheet, or is on its way to.
    private(set) var mirrorsSheet = false
    /// The card's place in the window.
    private(set) var card = CGRect.null
    /// What the side that left showed in the card. It covers the other one, which looks the same, until that has loaded.
    private(set) var picture: UIView?
    /// The same from before a fold, which iOS reports late.
    @ObservationIgnored private var early: UIView?
    private(set) var size = CGSize.zero
    /// The last fold, which the panes keep while they leave. New halves would shift everything in them first.
    private(set) var division: CGRect?
    /// How far halves that fill an open window have moved apart around the fold, from 0 to 1.
    private(set) var parted = 1.0
    private var isExpanded = false
    private var isWide = false
    private var halfOpen = false
    private var holds = 0
    @ObservationIgnored private var places: [CGSize: CGRect] = [:]
    @ObservationIgnored private var last = CGRect.null
    @ObservationIgnored private var showsPanes = false
    @ObservationIgnored private var showsSheet = false
    @ObservationIgnored private var isPulled = false
    /// Where the finger is, and was once the card could follow. The card closes the gap on the way, without a jump.
    @ObservationIgnored private var pulled = 0.0
    @ObservationIgnored private var caught = 1.0
    /// How fast the card moves, which a turn back or the end of a pull carries on.
    @ObservationIgnored private var speed = 0.0
    /// A view in the sheet.
    @ObservationIgnored private weak var sheet: UIView?
    /// The navigation bar of the sheet, from the top of the window.
    @ObservationIgnored private var sheetBar: CGFloat?
    /// The stacks of the list and the page while they move.
    @ObservationIgnored private var stacks: [UINavigationController] = []
    @ObservationIgnored private var dropped: (gathered: Double, shifts: [CGFloat?]) = (0, [])
    /// What the sheet shows.
    @ObservationIgnored fileprivate var sheetShows = PaneHalf.list
    /// How far the side that left had scrolled.
    @ObservationIgnored private var scrolled: CGFloat = 0
    @ObservationIgnored private lazy var pull = PanePull(fold: self)
    /// A move without a finger. `start` is unknown until its first frame.
    @ObservationIgnored private var slide: (value: ReferenceWritableKeyPath<PaneFold, Double>, link: CADisplayLink,
                                            start: CFTimeInterval?, from: Double, to: Double, speed: Double, done: () -> Void)?
    @ObservationIgnored weak var haptics: BrowserHaptics?

    private var moves: Bool { !UIAccessibility.isReduceMotionEnabled }
    private var isOpen: Bool { showsPanes || showsSheet }
    private var spreads: Bool { halfOpen || isExpanded && isWide }

    /// Whether a person can choose between the sheet and the whole window. A fold decides for itself.
    var canExpand: Bool { isWide && !halfOpen && holds == 0 }

    func update(_ window: BrowserWindow) {
        if size != window.size { division = nil }
        size = window.size
        keepPlace()
        isWide = window.layout == .wide
        halfOpen = window.division != nil
        part(around: window.division)
        // iOS reports the fold while it animates the window. A view it lays out then grows from nothing.
        Task {
            settle()
            early = nil
        }
    }

    /// Full-screen halves make room for the fold, and close the gap once the phone is open.
    private func part(around next: CGRect?) {
        // The halves of a fold that become a sheet again keep their places.
        guard let gap = next ?? division, next != nil || spreads else { return }
        // Halves above each other trade places at once.
        guard isSpread, gathered == 0, moves, gap.height > gap.width else {
            if slide?.value == \.parted { stop() }
            (division, parted) = (next, 1)
            return
        }
        if division == nil { parted = 0 }
        division = gap
        let end = next == nil ? 0.0 : 1
        guard parted != end else { return }
        move(\.parted, to: end) { [self] in
            if end == 0 { (division, parted) = (nil, 1) }
        }
    }

    func toggle() {
        guard canExpand else { return }
        haptics?.play(.tap)
        isExpanded = !isSpread
        keep()
        // Saved in the same update as the swap, the choice would bring an animation that slides the sheet away.
        Task { settle() }
    }

    func remember(_ kept: Kept) {
        guard kept != self.kept else { return }
        self.kept = kept
        places.merge(kept.places) { known, _ in known }
        guard !isOpen else { return }
        isExpanded = kept.isExpanded
        settle()
    }

    /// A fold or a narrow window shows neither choice.
    private func keep() {
        if isWide, !halfOpen { kept = Kept(isExpanded: isExpanded, places: places) }
    }

    /// An editor over the panes keeps its draft only while the presentation under it stays, so the swap waits for it.
    func hold(_ holding: Bool) {
        holds += holding ? 1 : -1
        settle()
    }

    func sheetMoved(to place: CGRect) {
        // On a fold iOS narrows the sheet first. This is the last moment it still shows what the person saw.
        if place.width < last.width, moves, canExpand { early = snapshot(of: last) }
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
        Task {
            guard !isSpread else { return }
            restoreScroll()
            withAnimation(.easeOut(duration: 0.12)) { picture = nil }
        }
    }

    func panesAppeared() {
        showsPanes = true
        Task {
            guard isSpread else { return }
            findStacks()
            restoreScroll()
            // A new bar shows its buttons a moment later than the rest.
            try? await Task.sleep(for: .milliseconds(50))
            guard isSpread else { return }
            pull.view?.layoutIfNeeded()
            picture = nil
            if isPulled {
                caught = max(pulled, 0.25)
                follow()
            } else if gathered > 0, spreads {
                grow()
            }
        }
    }

    func sheetDisappeared() { showsSheet = false }
    func panesDisappeared() { showsPanes = false }

    func closed() {
        keep()
        isExpanded = kept.isExpanded
        (showsPanes, showsSheet) = (false, false)
        stop()
        (gathered, mirrorsSheet, picture, stacks) = (0, false, nil, [])
        (division, parted) = (halfOpen ? division : nil, 1)
        settle()
    }

    private func settle() {
        guard holds == 0, !isPulled else { return }
        switch (isSpread, spreads) {
        case (true, true): if gathered > 0 { grow() }
        case (false, false): break
        case (true, false): shrink()
        case (false, true): spread()
        }
    }

    /// The panes start as the sheet: its shape, in its place, with a picture of what it showed.
    private func spread() {
        sheetBar = sheet.flatMap { stacks(under: $0.window?.rootViewController).last?.navigationBar }.map { $0.convert($0.bounds, to: nil).minY }
        if showsSheet, moves, let sheet,
           let view = Array(sequence(first: sheet, next: \.superview)).last(where: { $0.bounds.size == last.size }),
           // On a fold iOS can already be moving the sheet, so the card starts where the sheet is drawn.
           let drawn = view.layer.presentation(), let window = view.window?.layer.presentation() {
            gather(at: drawn.convert(drawn.bounds, to: window))
            leave()
            (gathered, mirrorsSheet) = (1, true)
        }
        swap()
    }

    /// A sheet on the lower edge of the window has no corners there.
    private func gather(at place: CGRect) {
        card = place
        if place.maxY > size.height - 1 { card.size.height += 100 }
    }

    /// Waits for the panes to load, which then ask again.
    private func grow() {
        guard picture == nil else { return }
        move(\.gathered, to: 0) {}
    }

    /// Steps the halves like a finger does. Within an animation iOS would move the buttons of the bars on its own, and past
    /// the edge of the card.
    private func move(_ value: ReferenceWritableKeyPath<PaneFold, Double>, to end: Double, then done: @escaping () -> Void) {
        if let slide, slide.value != value {
            stop()
            self[keyPath: slide.value] = slide.to
            slide.done()
        }
        guard slide?.to != end else { return }
        slide?.link.invalidate()
        if value == \.gathered { mirrorsSheet = end == 1 }
        let link = CADisplayLink(target: pull, selector: #selector(PanePull.step))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
        slide = (value, link, nil, self[keyPath: value], end, speed, done)
        speed = 0
        link.add(to: .main, forMode: .common)
    }

    private func stop() {
        slide?.link.invalidate()
        (slide, speed) = (nil, 0)
    }

    fileprivate func step(_ link: CADisplayLink) {
        guard let slide, slide.link === link else { return link.invalidate() }
        // The first frame can come late, and would skip the start.
        let start = slide.start ?? link.timestamp
        self.slide?.start = start
        let time = link.targetTimestamp - start, way = slide.to - slide.from, spring = Spring.browser
        self[keyPath: slide.value] = min(1, max(0, slide.from + spring.value(target: way, initialVelocity: slide.speed, time: time)))
        speed = spring.velocity(target: way, initialVelocity: slide.speed, time: time)
        guard time >= spring.settlingDuration(target: way, initialVelocity: slide.speed, epsilon: 0.002) else { return }
        stop()
        self[keyPath: slide.value] = slide.to
        slide.done()
    }

    private func shrink() {
        guard showsPanes, moves, gathered > 0 || places[size] != nil else { return swap() }
        if gathered == 0, let place = places[size] { gather(at: place) }
        findStacks()
        move(\.gathered, to: 1) { [self] in
            guard isSpread else { return }
            // The Duo can fold again before the card is back.
            guard !spreads, holds == 0 else { return grow() }
            leave()
            swap()
        }
    }

    private func stacks(under controller: UIViewController?) -> [UINavigationController] {
        guard let controller else { return [] }
        // Only the presentation on top moves.
        if let top = controller.presentedViewController, !top.isBeingDismissed { return stacks(under: top) }
        func inside(_ controller: UIViewController) -> [UINavigationController] {
            (controller as? UINavigationController).map { [$0] } ?? controller.children.flatMap(inside)
        }
        return inside(controller)
    }

    private func findStacks() {
        stacks = stacks(under: (pull.view as? UIWindow)?.rootViewController).sorted {
            let (first, second) = ($0.view.convert(CGPoint.zero, to: nil), $1.view.convert(CGPoint.zero, to: nil))
            return (first.x, first.y) < (second.x, second.y)
        }
        drop(dropped.gathered, shifts: dropped.shifts)
    }

    fileprivate func drop(_ gathered: Double, shifts: [CGFloat?]) {
        dropped = (gathered, shifts)
        guard stacks.count == shifts.count else { return }
        for (stack, shift) in zip(stacks, shifts) {
            guard let host = stack.view.superview else { continue }
            let bar = host.convert(CGPoint.zero, to: nil).y + stack.view.frame.minY + stack.navigationBar.frame.minY
            let end = shift ?? (sheetBar ?? card.minY) - bar
            // Only an animation is drawn without UIKit knowing. It would move the bar for a frame or a transform.
            let move = CABasicAnimation(keyPath: "sublayerTransform.translation.y")
            (move.fromValue, move.toValue) = (end * gathered, end * gathered)
            (move.duration, move.fillMode, move.isRemovedOnCompletion) = (.infinity, .both, false)
            host.layer.add(move, forKey: "drop")
            if gathered == 0 { host.layer.removeAnimation(forKey: "drop") }
        }
    }

    private func leave() {
        picture = early ?? snapshot(of: card)
        scrolled = scroller.map { $0.contentOffset.y + $0.adjustedContentInset.top } ?? 0
    }

    private func snapshot(of place: CGRect) -> UIView? {
        pull.view?.resizableSnapshotView(from: place.intersection(CGRect(origin: .zero, size: size)),
                                         afterScreenUpdates: false, withCapInsets: .zero)
    }

    private func restoreScroll() {
        pull.view?.layoutIfNeeded()
        guard scrolled > 0, let scroller else { return }
        scroller.contentOffset.y = scrolled - scroller.adjustedContentInset.top
    }

    /// The list or page that the sheet shows, on either side.
    private var scroller: UIScrollView? {
        let here = stacks.isEmpty ? stacks(under: sheet?.window?.rootViewController) : stacks
        var views = [(sheetShows == .list ? here.first : here.last)?.topViewController?.viewIfLoaded].compactMap { $0 }
        while !views.isEmpty {
            if let scroller = views.lazy.compactMap({ $0 as? UIScrollView }).first { return scroller }
            views = views.flatMap(\.subviews)
        }
        return nil
    }

    private func swap() {
        withTransaction(\.disablesAnimations, true) {
            isSpread.toggle()
            guard !isSpread else { return }
            (gathered, mirrorsSheet) = (0, false)
            stacks = []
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
        guard canExpand, up != isSpread, gathered == 0, parted == 1,
              isSpread ? showsPanes : showsSheet else { return false }
        return start.y < (isSpread ? 0 : last.minY) + 80 && (isSpread || last.contains(start))
    }

    /// The upper edge of the card follows the finger between the sheet's place and the top of the window.
    fileprivate func pull(by distance: CGFloat) {
        if !isPulled {
            guard moves, let place = places[size] else {
                pull.state = .ended
                return toggle()
            }
            stop()
            (isPulled, caught) = (true, 1)
            isExpanded = !isSpread
            if isExpanded { spread() } else { gather(at: place); findStacks() }
        }
        pulled = min(1, max(0, (isExpanded ? 1 : 0) + distance / max(card.minY, 1)))
        if picture == nil { follow() }
    }

    private func follow() {
        gathered = min(1, pulled / caught)
        mirrorsSheet = gathered == 1
    }

    fileprivate func release(at speed: CGFloat) {
        guard isPulled else { return }
        isPulled = false
        self.speed = speed / max(card.minY, 1)
        let before = isExpanded
        isExpanded = canExpand && (abs(speed) > 300 ? speed < 0 : pulled < 0.5)
        if isExpanded == before { haptics?.play(.tap) }
        keep()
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

    @objc fileprivate func step(_ link: CADisplayLink) { fold.step(link) }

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

extension AnyTransition {
    /// For what the sheet shows and the halves do not. It leaves before its neighbors take the room, and comes back last.
    static var onlyInSheet: AnyTransition {
        .asymmetric(insertion: .opacity.animation(.easeIn(duration: 0.1).delay(0.25)),
                    removal: .opacity.animation(.easeOut(duration: 0.1)))
    }
}

extension EnvironmentValues {
    @Entry var paneFold: PaneFold?
    /// Set in both halves, which share the surface behind them.
    @Entry var paneHalf: PaneHalf?
    /// Closes the presentation from every page of its stack.
    @Entry var pageClose: (() -> Void)?
    /// Set in both halves while the one in sight stands in for the sheet.
    @Entry var mirrorsSheet = false
    /// The first page beside a list has nothing to go back to, and the surface of both halves behind it.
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
    /// What the sheet shows: the list, or a page over it.
    let sheetShows: PaneHalf
    /// Whether the sheet has a sky behind it.
    let sheetHasSky: Bool
    let close: () -> Void
    @ViewBuilder let list: () -> Choices
    @ViewBuilder let page: () -> Page

    var body: some View {
        GeometryReader { space in
            let size = CGSize(width: space.size.width, height: space.size.height + space.safeAreaInsets.bottom)
            let whole = flat(size), parted = fold?.parted ?? 1
            let halves = space.halves(around: window.division ?? fold?.division, height: size.height).map {
                (first: whole.first.moved(parted, to: $0.first), second: whole.second.moved(parted, to: $0.second))
            } ?? whole
            let beside = halves.second.minX > 0
            // The keyboard covers the lower half. A field on the page then needs the upper one.
            let lifted = !beside && typesOnPage && space.size.height - halves.second.minY < 200
            let mirrors = fold?.mirrorsSheet == true
            PaneStage(card: fold?.card ?? .null, space: space.frame(in: .global),
                      window: fold?.size ?? .zero, list: lifted ? CGRect(x: 0, y: 0, width: size.width, height: 0) : halves.first,
                      page: lifted ? halves.first : halves.second, beside: beside, folds: window.folds, sheetShows: sheetShows,
                      sheetHasSky: sheetHasSky, showsSky: !lifted, picture: fold?.picture) {
                list()
                    // Covered, not resized, so its field keeps the keyboard while focus moves between the halves.
                    .frame(height: lifted ? halves.first.height : nil)
                    .frame(height: lifted ? 0 : nil, alignment: .top)
                    .opacity(lifted ? 0 : 1)
                    .accessibilityHidden(lifted)
                    .environment(\.paneHalf, .list)
                    .accessibilityElement(children: .contain)
                    .accessibilitySortPriority(1)
            } content: {
                page()
                    .environment(\.paneHalf, .page)
                    .environment(\.pageClose, close)
                    .accessibilityElement(children: .contain)
            }
            .environment(\.mirrorsSheet, mirrors)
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
        // A stack that opens at a later page can miss what that page asks for, and puts Back in the rail.
        .statusClusterInCorner()
        // The first pull from the top edge is for the panes. iOS takes the next one.
        .defersSystemGestures(on: fold?.canExpand == true ? .top : [])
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

/// Both halves on the one surface behind them. On the way to the sheet one half takes its place and the other leaves over
/// its edge, so each row moves only once.
private struct PaneStage<Choices: View, Page: View>: View {
    @Environment(\.browserTheme) private var theme
    @Environment(\.colorScheme) private var scheme
    @Environment(\.paneFold) private var fold
    /// The place of the sheet, and of this view, in the window.
    let card: CGRect
    let space: CGRect
    let window: CGSize
    let list: CGRect
    let page: CGRect
    let beside: Bool
    let folds: Bool
    let sheetShows: PaneHalf
    let sheetHasSky: Bool
    let showsSky: Bool
    let picture: UIView?
    @ViewBuilder let choices: Choices
    @ViewBuilder let content: Page

    private var gathered: Double { fold?.gathered ?? 0 }

    var body: some View {
        // The view ends at the safe area and the keyboard. The surface fills the window.
        let whole = space.union(CGRect(origin: .zero, size: window))
        let sheet = card.isNull ? whole : card.intersection(whole)
        let edge = whole.moved(gathered, to: card.isNull ? whole : card)
        // The title of a page is drawn on the plain surface, so the sky stops before one beside the list.
        let listEdge = max(0, frame(.list, in: sheet).maxX - edge.minX)
        // It fades out within the list, and beyond the card once that has a sky of its own. It leaves the page early,
        // where the dark title of the bar comes in.
        let skyEnd = sheetHasSky ? edge.width * 1.25 : 0
        let skyWidth = beside ? listEdge + (skyEnd - listEdge) * pow(gathered, 4) : edge.width
        let sky = (showsSky ? 1 - gathered : 0) + (sheetHasSky ? gathered : 0)
        PaneLayout(frames: [frame(.list, in: sheet), frame(.page, in: sheet)]) {
            choices
            content
        }
            .background {
                PaneDrop(fold: fold, gathered: gathered, shifts: [shift(.list, in: sheet), shift(.page, in: sheet)],
                         sheetShows: sheetShows)
            }
            .overlay(alignment: .topLeading) {
                PaneCover(picture: picture).offset(x: edge.minX, y: edge.minY)
            }
            .background {
                ZStack(alignment: .topLeading) {
                    theme.surfaceCanvas
                    theme.settingsCanvas.opacity(sheetHasSky ? 1 - gathered : 1)
                    theme.sheetSky(height: 176)
                        .frame(width: edge.width)
                        .mask(alignment: .leading) {
                            LinearGradient(stops: [.init(color: .black, location: beside ? 0.8 : 1),
                                                   .init(color: .clear, location: 1)],
                                           startPoint: .leading, endPoint: .trailing)
                                .frame(width: skyWidth)
                        }
                        .offset(x: edge.minX, y: edge.minY)
                        .opacity(sky)
                }
            }
            .overlay(alignment: .top) {
                // The bar of a Duo lies in its safe area. An iPad keeps the top edge for itself.
                PaneHandle().offset(y: folds ? edge.minY : max(edge.minY, space.minY))
            }
            .clipShape(PaneCard(frame: edge, radius: 38 * gathered))
            .background {
                // A sheet dims the page around it.
                Color.black.opacity(gathered * (scheme == .dark ? 0.48 : 0.2))
            }
            .ignoresSafeArea(.container)
    }

    /// A half in the window's coordinates, which reaches past the safe area wherever it meets it.
    private func rest(_ half: PaneHalf) -> CGRect {
        let inside = half == .list ? list : page
        var rest = inside.offsetBy(dx: space.minX, dy: space.minY)
        if inside.minY <= 0 { (rest.origin.y, rest.size.height) = (0, rest.maxY) }
        if inside.minX <= 0 { (rest.origin.x, rest.size.width) = (0, rest.maxX) }
        if inside.maxX >= space.width { rest.size.width = max(window.width, rest.maxX) - rest.minX }
        return rest
    }

    private func frame(_ half: PaneHalf, in sheet: CGRect) -> CGRect {
        let rest = rest(half)
        guard gathered > 0 else { return rest }
        var end = sheet
        if half != sheetShows, beside {
            end.origin.x = half == .list ? end.minX - rest.width : end.maxX
            end.size.width = rest.width
        } else if half != sheetShows {
            end.size.height = rest.height
        }
        end.origin.y = rest.minY
        return rest.moved(gathered, to: end)
    }

    /// How far a half moves down to the sheet. Without an answer its bar meets that of the sheet.
    private func shift(_ half: PaneHalf, in sheet: CGRect) -> CGFloat? {
        guard !beside, half != sheetShows else { return nil }
        let rest = rest(half)
        return half == .list ? sheet.minY - rest.height : sheet.maxY - rest.minY
    }
}

/// Draws both halves lower than they lie. iOS lays a navigation bar out again for every step near the top of the window,
/// beside the clock or below it, and the title would jump.
private struct PaneDrop: UIViewRepresentable {
    let fold: PaneFold?
    let gathered: Double
    let shifts: [CGFloat?]
    let sheetShows: PaneHalf

    func makeUIView(context: Context) -> UIView { UIView() }

    func updateUIView(_ view: UIView, context: Context) {
        fold?.sheetShows = sheetShows
        fold?.drop(gathered, shifts: shifts)
    }
}

private struct PaneLayout: Layout {
    let frames: [CGRect]

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, frame) in zip(subviews, frames) {
            view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), proposal: ProposedViewSize(frame.size))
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
    let picture: UIView?

    var body: some View {
        if let picture {
            PanePicture { picture }
                .id(ObjectIdentifier(picture))
                .frame(width: picture.bounds.width, height: picture.bounds.height)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

/// The edge of the panes, from the card of a sheet to the whole window.
private struct PaneCard: Shape {
    let frame: CGRect
    let radius: CGFloat

    func path(in rect: CGRect) -> Path { Path(roundedRect: frame, cornerRadius: radius) }
}

/// A row that shows its page in the other half and stays marked while that page is up.
struct PaneRow<Label: View>: View {
    @Environment(\.browserTheme) private var theme
    @Environment(\.mirrorsSheet) private var mirrorsSheet
    @Environment(\.browserAnimation) private var motion
    let selected: Bool
    let choose: () -> Void
    @ViewBuilder let label: () -> Label

    var body: some View {
        Button {
            // The keyboard would cover the page below a fold.
            UIApplication.shared.hideKeyboard()
            choose()
        } label: {
            HStack {
                label()
                    .frame(maxWidth: .infinity, alignment: .leading)
                // A row of the sheet pushes its page.
                if mirrorsSheet {
                    Image(systemName: "chevron.forward").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                        .transition(.onlyInSheet)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowBackground((selected && !mirrorsSheet ? theme.primary.opacity(0.28) : theme.panel).animation(motion, value: mirrorsSheet))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct PanePresenter<Item: Identifiable, Panel: View>: ViewModifier {
    @Binding var item: Item?
    @AppStorage(PaneFold.Kept.key) private var kept = Data()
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
                    .overlay {
                        Color.clear.overlay(alignment: .topLeading) { PaneCover(picture: parting?.picture) }
                            .ignoresSafeArea().allowsHitTesting(false)
                    }
                    .overlay(alignment: .top) { PaneHandle().environment(\.paneFold, parting) }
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
            .onChange(of: kept, initial: true) {
                if let value = try? JSONDecoder().decode(PaneFold.Kept.self, from: kept) { fold?.remember(value) }
            }
            .onChange(of: fold?.kept) { _, value in
                if let value, let data = try? JSONEncoder().encode(value) { kept = data }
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
private struct PaneHandle: View {
    @Environment(\.paneFold) private var fold

    var body: some View {
        if let fold, fold.canExpand {
            let title = fold.isSpread ? "Exit Full Screen" : "Full Screen"
            Button(action: fold.toggle) {
                Capsule().fill(Color.primary.opacity(0.35)).frame(width: 36, height: 5)
                    .padding(.horizontal, 12).padding(.top, 6).padding(.bottom, 10)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(title)
            .help(title)
        }
    }
}

private struct PaneGrip: ViewModifier {
    @Environment(\.paneFold) private var fold
    @Environment(BrowserStore.self) private var browser

    func body(content: Content) -> some View {
        content.background {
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
