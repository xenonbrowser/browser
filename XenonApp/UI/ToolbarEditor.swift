import SwiftUI
import XenonCore

/// Both lists are saved together for edits from the handle, Settings and What’s New.
@MainActor struct ToolbarButtonPreferences: DynamicProperty {
    @Environment(BrowserStore.self) private var browser
    @AppStorage(ToolbarButton.key) private var stored: String?
    @AppStorage(ToolbarOptions.bottomKey) private var bottom = false
    @Environment(\.hasMultipleProfiles) private var multipleProfiles
    @AppStorage(ToolbarButton.overflowKey) private var overflow = ""
    @AppStorage(ToolbarButton.feedbackIndexKey) private var feedbackIndex: Int?

    private var preferences: ToolbarOrderStore {
        get {
            ToolbarOrderStore(stored: stored, overflow: overflow, feedbackIndex: feedbackIndex,
                              multipleProfiles: multipleProfiles, bottom: bottom, testFlight: browser.profile.isTestFlight)
        }
        nonmutating set {
            if feedbackIndex != newValue.feedbackIndex { feedbackIndex = newValue.feedbackIndex }
            if stored != newValue.stored { stored = newValue.stored }
            if overflow != newValue.overflow { overflow = newValue.overflow }
        }
    }

    var standard: String { preferences.standard }
    func resetToolbar() { preferences.resetToolbar() }

    var order: ToolbarButton.Order {
        get { preferences.order }
        nonmutating set { preferences.order = newValue }
    }

    /// Use the same button fit, overflow and Classic layout on a live page and in Settings.
    func placement(size: CGSize, style: BrowserStyle, addressAtTop: Bool, beside: Bool, onRight: Bool,
                   fraction: Double, lane: CGRect? = nil, safeBottom: CGFloat = 0, windowControls: CGFloat = 0, railTop: CGFloat = 0,
                   aside: Bool = false, forward: Bool = false, actions: [ContextualButton] = [])
        -> (controls: BrowserLayout.Controls, buttons: ToolbarButton.Layout) {
        let classic = style == .classic ? ToolbarButton.classic(addressAtTop: addressAtTop) : nil
        let order = self.order
        var layout = ToolbarButton.Layout.empty
        // The layout asks last for the room of the place the buttons end up in.
        let controls = BrowserLayout.controls(pane: size, lane: lane, addressAtTop: addressAtTop, safeBottom: safeBottom,
                                              windowControls: windowControls, atBottom: bottom, beside: beside,
                                              onRight: onRight, fraction: fraction, handle: order.pinned.contains(.handle), railTop: railTop,
                                              aside: aside, classic: classic.map {
                                                  ($0.leading.slots(forward: forward),
                                                   $0.trailing.slots(forward: forward))
                                              }) { room, bar in
            layout = ToolbarButton.layout(order.pinnedValue, room: room, bar: bar, testFlight: browser.profile.isTestFlight,
                                          overflow: order.moreValue, contextual: actions)
            return layout.slots(forward: forward)
        }
        return (controls, classic?.leading ?? layout)
    }

    var binding: Binding<ToolbarButton.Order> {
        Binding { order } set: { order = $0 }
    }
}

extension ToolbarButton {
    func keptInMore(_ order: Binding<Order>) -> Binding<Bool> {
        Binding {
            order.wrappedValue.more.contains(self)
        } set: { keep in
            order.wrappedValue = order.wrappedValue.keeping(self, inMore: keep)
        }
    }
}

/// The page and the walkthrough supply different storage. Neither needs a second set of editing rules.
struct ToolbarEditor<Resting: View>: View {
    @Environment(BrowserStore.self) private var browser
    @Environment(\.browserAnimation) private var motion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Binding var order: ToolbarButton.Order
    @State private var editingMore = false
    let pane: CGSize
    let placement: BrowserLayout.Controls
    var layout: ToolbarButton.Layout?
    let editing: Bool
    let drag: CGSize
    var settings: (() -> Void)?
    let done: () -> Void
    @ViewBuilder let resting: () -> Resting

    @Namespace private var space
    @GestureState private var moving: (button: ToolbarButton, point: CGPoint)?
    @State private var pickup: (button: ToolbarButton, point: CGPoint)?
    private var lift: (button: ToolbarButton, point: CGPoint)? { moving ?? pickup }
    @State private var scroll: CGFloat = 0
    private let side = BrowserLayout.editingSlot
    private var saved: [ToolbarButton] { order.pinned }
    private var buttons: [ToolbarButton] {
        guard let layout else { return saved }
        return saved.filter { $0 == order.locked || layout.shown.contains($0) }
    }
    private var showsMore: Bool { layout?.hasMenu ?? !order.more.isEmpty }
    private var slotCount: Int { buttons.count + (showsMore ? 1 : 0) }

    private func canPlace(_ item: ToolbarButton) -> Bool {
        saved.contains(item) || order.canPin(item)
    }

    private var frames: (pill: CGRect, tray: CGRect) {
        BrowserLayout.toolbarEditor(pane: pane, placement: placement, slots: slotCount)
    }

    var body: some View {
        let pill = editing ? frames.pill : placement.buttons
        ZStack {
            if editing {
                Color.clear
                    .contentShape(Rectangle())
                    .ignoresSafeArea()
                    .onTapGesture(perform: done)
                    .accessibilityHidden(true)
                let tray = frames.tray
                let row = CGFloat(buttons.firstIndex(of: .handle) ?? 0) + 0.5
                let anchor = CGPoint(x: pill.midX - tray.minX, y: pill.minY + side * row - scroll - tray.minY)
                let origin = UnitPoint(x: placement.onRight ? 1 : 0, y: min(1, max(0, anchor.y / max(1, tray.height))))
                BrowserPopover(width: tray.width, anchor: anchor, header: { header(width: tray.width) }) { palette }
                    .frame(height: tray.height)
                    .transition(.scale(scale: 0.84, anchor: origin).combined(with: .opacity))
                    .position(x: tray.midX, y: tray.midY)
            }
            // Keep the same glass and clip throughout the hold, expansion and return.
            ZStack {
                if editing { rail } else { resting() }
            }
            .frame(width: pill.width, height: pill.height)
            .clipShape(Capsule())
            .floatingBrowserControl(collectsSnow: !editing, draggable: true)
            .geometryGroup()
            .offset(editing ? .zero : drag)
            .position(x: pill.midX, y: pill.midY)
            if editing, let lift {
                let raised = !buttons.contains(lift.button) && !pill.contains(lift.point)
                glyph(lift.button)
                    .background(.regularMaterial, in: Circle())
                    .overlay { Circle().strokeBorder(.primary.opacity(0.25)) }
                    .shadow(color: .black.opacity(0.22), radius: 8, y: 6)
                    .scaleEffect(raised && motion != nil ? 1.16 : 1)
                    .offset(y: raised ? -36 : 0)
                    .animation(motion?.speed(2), value: raised)
                    .position(lift.point)
                    .transition(motion == nil ? .identity : .scale(scale: 0.8).combined(with: .opacity))
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .frame(width: pane.width, height: pane.height)
        .coordinateSpace(name: space)
        .modifier(SettingHelpPresenter())
        // Keep the modal trait on the editor itself. On its own it reaches each child, and the hidden backdrop
        // then surfaces as an unlabeled alert.
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(editing ? .isModal : [])
        .onChange(of: editing) { pickup = nil; scroll = 0; editingMore = false }
        .animation(motion, value: editingMore)
        .animation(motion, value: editing)
        .animation(editing ? motion : nil, value: order)
    }

    private func header(width: CGFloat) -> some View {
        let stacked = width < 240 || dynamicTypeSize.isAccessibilitySize
        let picker = Picker("Customize Toolbar", selection: $editingMore) {
            Text("Toolbar").tag(false)
            Text("More").tag(true)
        }
        .pickerStyle(.segmented)
        .frame(maxWidth: 210, minHeight: 44)
        .disabled(lift != nil)
        return VStack(spacing: 0) {
            HStack(spacing: 4) {
                if let settings {
                    BrowserControl(title: "Toolbar Settings", symbol: "gearshape",
                                   feedback: .actionOwned, action: settings)
                }
                Spacer(minLength: 0)
                if !stacked {
                    picker
                    Spacer(minLength: 0)
                }
                BrowserControl(title: "Done", symbol: "checkmark", feedback: .actionOwned, action: done)
                    .foregroundStyle(Color(uiColor: .systemBackground))
                    .background { Circle().fill(.primary).padding(5) }
            }
            if stacked { picker }
        }
        .foregroundStyle(.primary)
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
    }

    private var palette: some View {
        VStack(spacing: 0) {
            if editingMore {
                Text("Tap a button to keep it in More, or drag one here from the toolbar.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 6)
            }
            trayGrid
        }
        .id(editingMore)
    }

    private var choices: [ToolbarButton] {
        let available = ToolbarButton.overflow(order.choices, excluding: buttons + order.more)
        return editingMore ? order.more + available : available
    }

    private var trayGrid: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 82), spacing: 6, alignment: .top)], spacing: 12) {
            ForEach(choices) { item in
                if editingMore {
                    let kept = item.keptInMore($order)
                    Button {
                        kept.wrappedValue.toggle()
                        browser.haptics.play(.tap)
                    } label: {
                        tile(item, selected: kept.wrappedValue)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(item.title)
                    .accessibilityIdentifier("toolbar.more." + item.rawValue)
                    .accessibilityAddTraits(kept.wrappedValue ? .isSelected : [])
                    .help(kept.wrappedValue ? "Remove from More" : "Keep in More")
                } else {
                    let enabled = canPlace(item)
                    let track = { (point: CGPoint?, ended: Bool) in
                        trackPickup(item, at: point, ended: ended)
                    }
                    tile(item, selected: false)
                        // Preserve the source frame while only the lifted copy is visible.
                        .opacity(pickup?.button == item ? 0 : enabled ? 1 : 0.4)
                        .gesture(TabPan(space: space, enabled: enabled, track: track))
                        .gesture(TilePickup(space: space, enabled: enabled, track: track))
                        .editorButton(item, action: "Add to Toolbar") { drop(item, at: buttons.count) }
                        .accessibilityIdentifier("toolbar.tray." + item.rawValue)
                        .disabled(!enabled)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.top, 4)
        .padding(.bottom, 18)
    }

    private func tile(_ item: ToolbarButton, selected: Bool) -> some View {
        VStack(spacing: 4) {
            Image(systemName: item.symbol)
                .font(.title2.weight(.medium))
                .foregroundStyle(selected ? Color(uiColor: .systemBackground) : .primary)
                .frame(width: 52, height: 52)
                .background(selected ? Color.primary : Color(uiColor: .secondarySystemGroupedBackground), in: .rect(cornerRadius: 16))
                .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(.primary.opacity(0.1)) }
                .overlay(alignment: .topTrailing) {
                    if selected {
                        Image(systemName: "checkmark.circle.fill")
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(Color(uiColor: .systemBackground), Color.primary)
                            .background(Color(uiColor: .systemBackground), in: Circle())
                            .offset(x: 4, y: -4)
                    }
                }
            Text(item.title).font(.caption.weight(.medium)).multilineTextAlignment(.center)
                .foregroundStyle(.primary).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .animation(motion, value: selected)
    }

    /// A direct sideways drag and a stationary pickup share the same lift and drop.
    /// Only the lift animates. Subsequent locations follow the finger immediately.
    private func trackPickup(_ item: ToolbarButton, at point: CGPoint?, ended: Bool) {
        if ended {
            guard pickup?.button == item else { return }
            pickup = nil
            if let point { finishDrag(item, at: point) }
        } else if let point, canPlace(item) {
            if pickup == nil {
                browser.haptics.play(.pickup)
                withAnimation(motion?.speed(2)) { pickup = (item, point) }
            } else if pickup?.button == item {
                pickup = (item, point)
            }
        }
    }

    private func glyph(_ item: ToolbarButton) -> some View {
        ToolbarButton.preview([item], bar: false, scale: 1)
            .frame(width: side, height: side)
            .foregroundStyle(.primary)
    }

    private var rail: some View {
        let target = lift.flatMap { index(for: $0.button, at: $0.point) }
        let source = buttons.firstIndex { $0 == lift?.button }
        return ScrollView {
            TimelineView(.animation(minimumInterval: 1 / 30, paused: motion == nil)) { time in
                let angle = motion == nil ? 0 : 2 * sin(time.date.timeIntervalSinceReferenceDate * 26)
                VStack(spacing: 0) {
                    ForEach(Array(buttons.enumerated()), id: \.element) { index, item in
                        // Keep the source mounted until the gesture ends, including a cancelled drag.
                        let compacted = index - (index > (source ?? index) ? 1 : 0)
                        let position = compacted + (compacted >= (target ?? buttons.count) ? 1 : 0)
                        slot(item, index: index, angle: index.isMultiple(of: 2) ? angle : -angle)
                            .opacity(source == index ? 0 : 1)
                            .offset(y: target == nil ? 0 : CGFloat(position - index) * side)
                    }
                    if showsMore {
                        BrowserControl(title: "Edit More", symbol: "ellipsis.circle") { editingMore = true }
                            .frame(width: side, height: side)
                            .foregroundStyle(.primary)
                            .accessibilityIdentifier("toolbar.slot.more")
                    }
                }
                .animation(motion, value: target)
            }
        }
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize)
        .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y } action: { _, y in scroll = y }
    }

    private func slot(_ item: ToolbarButton, index: Int, angle: Double) -> some View {
        // Allow a swipe to reveal clipped slots. A hold lifts one for editing instead.
        let overflows = CGFloat(slotCount) * side > pane.height
        return Group {
            if item == order.locked {
                glyph(item).lockedToolbarItem(item.title)
            } else {
                glyph(item)
                    .rotationEffect(.degrees(angle))
                    .overlay {
                        if motion == nil { Circle().strokeBorder(.primary).padding(5) }
                    }
                    .editorButton(item, action: item == .handle ? "Done" : "Remove from Toolbar") {
                        if item == .handle { done() } else { remove(item) }
                    }
            }
        }
        .contentShape(Rectangle())
        .highPriorityGesture(moveGesture(item), isEnabled: !overflows)
        .gesture(TilePickup(space: space, enabled: overflows) { point, ended in
            trackPickup(item, at: point, ended: ended)
        })
        .accessibilityIdentifier("toolbar.slot." + item.rawValue)
        .accessibilityActions {
            if index > 0 { Button("Move Up") { drop(item, at: index - 1) } }
            if index + 1 < buttons.count { Button("Move Down") { drop(item, at: index + 1) } }
            if item != .handle && item != order.locked {
                Button("Keep in More") { moveToMore(item) }
            }
        }
    }

    private func moveGesture(_ item: ToolbarButton) -> some Gesture {
        DragGesture(minimumDistance: 10, coordinateSpace: .named(space))
            .updating($moving) { value, state, _ in state = (item, value.location) }
            .onEnded { finishDrag(item, at: $0.location) }
    }

    private func finishDrag(_ item: ToolbarButton, at point: CGPoint) {
        if let target = index(for: item, at: point) {
            drop(item, at: target)
        } else if item != order.locked, buttons.contains(item), frames.tray.contains(point) {
            if editingMore { moveToMore(item) } else { remove(item) }
        }
    }

    private func moveToMore(_ item: ToolbarButton) {
        guard item != .handle else { return }
        order = order.keeping(item, inMore: true)
        browser.haptics.play(.tap)
    }

    private func index(for item: ToolbarButton, at point: CGPoint) -> Int? {
        let pill = frames.pill
        guard pill.contains(point) else { return nil }
        let row = (point.y - pill.minY + scroll) / side
        let inserting = !buttons.contains(item)
        let target = Int(row + (inserting ? 0.25 : 0))
        return min(max(0, target), buttons.count - (inserting ? 0 : 1))
    }

    private func drop(_ item: ToolbarButton, at index: Int) {
        guard buttons.firstIndex(of: item) != index else { return }
        // Translate the visible drop position back into the full preference. A weighted
        // Back/Forward pair may have been skipped even before the last visible item.
        let others = saved.filter { $0 != item }
        let positions = others.indices.filter { buttons.contains(others[$0]) }
        let destination = index < positions.count ? positions[index] : positions.last.map { $0 + 1 } ?? 0
        commit(saved.contains(item) ? ToolbarButton.move([item], to: destination, in: saved)
                                    : ToolbarButton.insert(item, at: destination, into: saved, canInsert: order.canPin))
    }

    private func remove(_ item: ToolbarButton) {
        commit(ToolbarButton.remove(item, from: saved))
    }

    private func commit(_ updated: String) {
        guard updated != order.pinnedValue else { return }
        order = order.replacingToolbar(updated)
        browser.haptics.play(.tap)
    }
}

extension View {
    func lockedToolbarItem(_ title: String) -> some View {
        opacity(0.4)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(title)
            .accessibilityValue("Required in TestFlight")
            .accessibilityAddTraits(.isButton)
            .disabled(true)
            // The outer slot owns reordering. A tap only explains the restriction.
            .overlay {
                SettingHelpButton(explanation: "You can’t remove Send Feedback from the toolbar in TestFlight builds.")
            }
    }
}

private extension View {
    // Recognize a tap only when the pan, pickup and scroll gestures leave it unclaimed.
    func editorButton(_ item: ToolbarButton, action title: LocalizedStringKey,
                      perform action: @escaping () -> Void) -> some View {
        onTapGesture(perform: action)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(item.title)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction(.default, action)
            .accessibilityAction(named: title, action)
            .help(title)
    }
}

/// Unlike TabPan, a stationary pickup begins before the first point of movement.
/// A scroll that starts first cancels this recognizer without lifting anything.
private struct TilePickup: UIGestureRecognizerRepresentable {
    let space: Namespace.ID
    let enabled: Bool
    let track: (CGPoint?, Bool) -> Void

    func makeUIGestureRecognizer(context: Context) -> UILongPressGestureRecognizer {
        let hold = UILongPressGestureRecognizer()
        hold.minimumPressDuration = 0.22
        hold.allowableMovement = 10
        return hold
    }

    func updateUIGestureRecognizer(_ hold: UILongPressGestureRecognizer, context: Context) {
        hold.isEnabled = enabled
    }

    func handleUIGestureRecognizerAction(_ hold: UILongPressGestureRecognizer, context: Context) {
        switch hold.state {
        case .began, .changed, .ended:
            track(context.converter.location(in: .named(space)), hold.state == .ended)
        case .cancelled: track(nil, true)
        default: break
        }
    }
}

/// A single discrete gesture owns both actions. A queued lift gets the last word
/// before the display update can recognize a finger that's still down.
private struct HandlePress: UIGestureRecognizerRepresentable {
    let open: () -> Void
    let tap: (() -> Void)?
    let prepare: (Bool) -> Void

    func makeUIGestureRecognizer(context: Context) -> Recognizer {
        Recognizer(target: nil, action: nil)
    }

    func updateUIGestureRecognizer(_ recognizer: Recognizer, context: Context) {
        recognizer.prepare = prepare
    }

    func handleUIGestureRecognizerAction(_ recognizer: Recognizer, context: Context) {
        if recognizer.held { open() } else { tap?() }
    }

    final class Recognizer: UIGestureRecognizer {
        var prepare: ((Bool) -> Void)?
        private(set) var held = false
        private var origin = CGPoint.zero
        private var touchDown: TimeInterval = 0
        private var deadline: TimeInterval { touchDown + 0.5 }
        private var updates: UIUpdateLink?
        private var preparing = false

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            super.touchesBegan(touches, with: event)
            guard updates == nil, touches.count == 1, let touch = touches.first, let view else {
                state = .failed
                return
            }
            origin = touch.location(in: nil)
            touchDown = touch.timestamp
            let link = UIUpdateLink(view: view)
            link.addAction(to: .afterEventDispatch) { [weak self] link, info in
                guard let self, updates === link, state == .possible else { return }
                if info.modelTime >= deadline {
                    finish(at: info.modelTime)
                } else if !preparing, info.modelTime >= touchDown + 0.28 {
                    preparing = true
                    prepare?(true)
                }
            }
            updates = link
            link.requiresContinuousUpdates = true
            link.isEnabled = true
        }

        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
            super.touchesMoved(touches, with: event)
            guard let touch = touches.first, withinHandle(touch) else { state = .failed; return }
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
            super.touchesEnded(touches, with: event)
            guard let touch = touches.first, withinHandle(touch) else { state = .failed; return }
            finish(at: touch.timestamp)
        }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
            super.touchesCancelled(touches, with: event)
            state = .failed
        }

        private func withinHandle(_ touch: UITouch) -> Bool {
            let point = touch.location(in: nil)
            return hypot(point.x - origin.x, point.y - origin.y) <= 10
        }

        private func finish(at time: TimeInterval) {
            held = time >= deadline
            state = .recognized
        }

        override func reset() {
            updates?.isEnabled = false
            updates = nil
            if preparing { prepare?(false) }
            preparing = false
            held = false
            super.reset()
        }
    }
}

private struct ToolbarHold: ViewModifier {
    @Environment(BrowserStore.self) private var browser
    @Environment(\.browserAnimation) private var motion
    @State private var preparing = false
    let open: () -> Void
    let tap: (() -> Void)?

    func body(content: Content) -> some View {
        content
            .overlay {
                Circle()
                    .fill(.tint.opacity(0.18))
                    .overlay { Circle().strokeBorder(.tint, lineWidth: 2) }
                    .frame(width: 40, height: 40)
                    .opacity(preparing ? 1 : 0)
                    .scaleEffect(preparing || motion == nil ? 1 : 0.65)
                    .animation(motion?.speed(2), value: preparing)
                    .allowsHitTesting(false)
            }
            .gesture(HandlePress(open: open, tap: tap) { active in
                preparing = active
                if active { browser.haptics.play(.pull(.first)) }
            })
            .accessibilityAction(named: "Customize Toolbar", open)
    }
}

/// What VoiceOver reads and adjusts on the toolbar's handle, the same on a page and in the walkthrough's practice.
struct ToolbarHandleAccessibility: ViewModifier {
    let onRight: Bool
    let fraction: Double
    var aside = false
    let move: (Double) -> Void
    let switchEdge: () -> Void

    func body(content: Content) -> some View {
        content
            .accessibilityLabel("Toolbar handle")
            .accessibilityHint("Swipe up or down to move the buttons.")
            .accessibilityValue([onRight ? "Right edge" : "Left edge",
                                 fraction.formatted(.percent.precision(.fractionLength(0))) + " down",
                                 aside ? "Moved aside" : nil].compactMap { $0 }.joined(separator: ", "))
            .accessibilityAdjustableAction { direction in
                move(min(max(fraction + (direction == .increment ? -0.1 : 0.1), 0), 1))
            }
            .accessibilityAction(named: "Move to the other edge", switchEdge)
    }
}

extension View {
    func toolbarHold(_ open: @escaping () -> Void, tap: (() -> Void)? = nil) -> some View {
        modifier(ToolbarHold(open: open, tap: tap))
    }
}
