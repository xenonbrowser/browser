import SwiftUI
import XenonCore

/// ToolbarPreview scales an entire window for Settings. Here the controls need full-size
/// touch targets and sample content, without a BrowserTab or any page actions.
struct PracticeBrowser: View {
    /// The gesture or control a lesson lets you try.
    enum Lesson { case welcome, toolbars, tabs, menu, moveButtons }

    @Environment(BrowserStore.self) private var browser
    @Environment(\.browserTheme) private var theme
    @Environment(\.browserAnimation) private var motion
    @Environment(\.layoutDirection) private var direction
    @Environment(\.browserWindow) private var window
    let lesson: Lesson
    let active: Bool
    let bar: Bool
    let onRight: Bool
    let hasHandle: Bool
    let recall: HiddenToolbarPreferences
    var style = BrowserStyle.xenon

    @State private var alternate = false
    @State private var hidden = false
    @State private var expanded = false
    private static let samples = ["xenonbrowser.com", "example.org", "example.net"]
    @State private var tabs = samples
    @State private var selected: PageMenuItem?
    @State private var touched = false
    @State private var demonstrated = false
    @State private var offset: CGFloat = 0
    @State private var movingTab: String?
    @State private var frames: [String: CGRect] = [:]
    @GestureState private var vertical: CGFloat = 0
    @GestureState private var dragging = false
    @State private var dragCenter: CGPoint?
    @State private var practiceRight: Bool?
    @State private var practiceButtons = ToolbarButton.Order("handle,tabs")
    @State private var customizing = false
    @State private var fraction = 0.5

    private var trailing: Bool { onRight == (direction == .leftToRight) }
    private var host: String {
        if lesson == .tabs { return tabs.first ?? Self.samples[0] }
        return Self.samples[alternate ? 1 : 0]
    }

    var body: some View {
        VStack(spacing: 8) {
            if lesson == .tabs && expanded {
                stack
            } else if lesson == .menu && expanded {
                menu
            }
            if lesson == .moveButtons && !bar {
                movableButtons
            } else if lesson == .toolbars || lesson == .tabs || lesson == .moveButtons {
                controls
            } else {
                address
            }
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        .coordinateSpace(name: lesson)
        // TabPan takes precedence over the enclosing horizontal pager, including
        // swipes in a direction where this lesson has no action.
        // Stop the hint at touch-down without a second drag competing for the swipe.
        .gesture(TabPan(axis: .horizontal, browsing: true, enabled: lesson != .moveButtons,
                        onTouch: { touched = true }, action: pan))
        .geometryGroup()
        .animation(motion, value: expanded)
        .animation(motion, value: hidden)
    }

    private var address: some View {
        HStack(spacing: 0) {
            if lesson == .menu {
                BrowserControl(title: "Practice page menu", symbol: ToolbarButton.pageMenu.symbol) {
                    expanded.toggle()
                }
                .overlay { hint() }
            } else {
                Image(systemName: ToolbarButton.pageMenu.symbol)
                    .frame(width: 44).accessibilityHidden(true)
            }
            let domain = Text(verbatim: host)
                .font(.callout.weight(.medium))
                .lineLimit(1).minimumScaleFactor(0.7)
                .frame(maxWidth: .infinity)
            if lesson == .welcome {
                domain.offset(x: offset).clipped()
                    .accessibilityAdjustableAction { switchTab(forward: $0 == .increment) }
            } else {
                domain
            }
            Image(systemName: "arrow.clockwise")
                .frame(width: 44).accessibilityHidden(true)
        }
        .padding(.horizontal, 4)
        .frame(minHeight: 50)
        .floatingBrowserControl()
        .overlay {
            if lesson == .welcome { hint(x: direction == .leftToRight ? -90 : 90) }
        }
    }

    private var movableButtons: some View {
        GeometryReader { pane in
            let right = practiceRight ?? onRight
            let row = BrowserLayout.addressFrame(pane: pane.size, lane: nil, atTop: false)
            let pill = BrowserLayout.pillFrame(onRight: right, fraction: fraction, pane: pane.size,
                                               address: row, buttons: 1)
            let top = BrowserLayout.pillFrame(onRight: false, fraction: 0, pane: pane.size, address: row, buttons: 1)
            let bottom = BrowserLayout.pillFrame(onRight: true, fraction: 1, pane: pane.size, address: row, buttons: 1)
            address
                .position(x: row.midX, y: row.midY)
            let placement = BrowserLayout.controls(pane: pane.size, lane: nil, addressAtTop: false,
                                                   atBottom: false, beside: false, onRight: right,
                                                   fraction: fraction, handle: true) { _, _ in 1 }
            let shift = dragCenter.map { CGSize(width: $0.x - pill.midX, height: $0.y - pill.midY) }
            ToolbarEditor(order: $practiceButtons, pane: pane.size, placement: placement, editing: customizing,
                          drag: shift ?? .zero, done: {
                              withAnimation(motion) { customizing = false }
                              browser.haptics.play(.close)
                          }) {
                buttonContents
                    .contentShape(Rectangle())
                    .accessibilityElement(children: .ignore)
                    .accessibilityAction(named: "Customize Toolbar", practiceCustomization)
                    .modifier(ToolbarHandleAccessibility(onRight: right, fraction: fraction,
                                                         move: { place(right, at: $0) },
                                                         switchEdge: { place(!right, at: fraction) }))
                    .simultaneousGesture(DragGesture(minimumDistance: 10, coordinateSpace: .global)
                        .updating($dragging) { _, held, _ in held = true }
                        .onChanged { value in
                            dragCenter = CGPoint(
                                x: min(bottom.midX, max(top.midX, pill.midX + value.translation.width)),
                                y: min(bottom.midY, max(top.midY, pill.midY + value.translation.height))
                            )
                        }
                        .onEnded { value in
                            guard !customizing else { return }
                            let point = CGPoint(x: pill.midX + value.translation.width, y: pill.midY + value.translation.height)
                            let rest = BrowserLayout.pillRest(droppedAt: point, pane: pane.size, address: row, buttons: 1)
                            place(rest.onRight, at: rest.fraction)
                        })

                    // The gesture resets before the snap completes. Animate from the last
                    // displayed center, including when a drag is cancelled.
                    .onChange(of: dragging) {
                        if !dragging { withAnimation(motion) { dragCenter = nil } }
                    }
            }
        }
        // Keep two rows of draggable tiles in reach below the stacked editor header.
        .frame(height: 300)
    }

    private func practiceCustomization() {
        practiceButtons = ToolbarButton.Order("handle,tabs", testFlight: browser.profile.isTestFlight)
        withAnimation(motion) { customizing = true }
        browser.haptics.play(.open)
    }

    private func place(_ right: Bool, at height: Double) {
        let moved = right != (practiceRight ?? onRight) || height != fraction
        withAnimation(motion) {
            dragCenter = nil
            practiceRight = right
            fraction = height
        }
        if moved { browser.haptics.play(.tap) }
    }

    private var controls: some View {
        let layout = bar ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
        return Group {
            if hidden {
                let pill = style.hidden(recall.style) == .addressPill
                HStack(spacing: 0) {
                    if pill || trailing { Spacer() }
                    BrowserControl.showToolbars(onRight: onRight, size: recall.size, host: pill ? host : nil,
                                                action: browser.haptics.action { hidden = false })
                        .help("Show toolbars")
                    if pill || !trailing { Spacer() }
                }
                .accessibilityElement(children: .contain)
            } else {
                layout {
                    if !bar && !trailing { buttons }
                    address
                    if bar || trailing { buttons }
                }
            }
        }
        .frame(minHeight: bar ? 110 : hasHandle ? 96 : 140)
        .contentShape(Rectangle())
        .highPriorityGesture(DragGesture(minimumDistance: 12)
            .updating($vertical) { value, shift, _ in
                if abs(value.translation.height) > abs(value.translation.width) {
                    shift = value.translation.height
                }
            }
            .onEnded { value in
                let delta = value.translation
                guard lesson == .toolbars, !hidden, abs(delta.height) > abs(delta.width) else { return }
                if bar && delta.height > 30 ||
                    delta.height < -30 && ToolbarHiding.current(folded: window.layout == .compact) != .never {
                    hide()
                }
            }, isEnabled: lesson == .toolbars)
    }

    private var buttonContents: some View {
        let layout = bar ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
        return layout {
            if hasHandle {
                if lesson == .toolbars {
                    Button(action: hide) {
                        ToolbarButton.preview([.handle], bar: false, scale: 1)
                    }
                    .buttonStyle(BrowserIconButtonStyle())
                    .accessibilityLabel("Hide toolbars")
                    .help("Hide toolbars")
                    .overlay { hint() }
                } else if lesson == .moveButtons {
                    ToolbarButton.preview([.handle], bar: false, scale: 1)
                        .contentShape(Rectangle())
                        .toolbarHold(practiceCustomization)
                        .overlay { hint() }
                } else {
                    ToolbarButton.preview([.handle], bar: false, scale: 1).accessibilityHidden(true)
                }
            }
            if bar || !hasHandle {
                ToolbarButton.preview([.backForward, .share], bar: bar, scale: 1).accessibilityHidden(true)
            }
            if lesson == .tabs {
                Button(action: browser.haptics.toolbarAction(.tabs) {
                    expanded.toggle()
                }) {
                    ToolbarButton.tabCount(String(tabs.count))
                }
                .buttonStyle(BrowserIconButtonStyle())
                .accessibilityLabel(ToolbarButton.tabs.title)
                .accessibilityValue(String(tabs.count))
                .help(ToolbarButton.tabs.title)
                .overlay { hint() }
            } else {
                ToolbarButton.tabCount("3").frame(width: 44, height: 44).accessibilityHidden(true)
            }
        }
    }

    private var buttons: some View {
        buttonContents
        .padding(4)
        .floatingBrowserControl()
        .overlay {
            if lesson == .toolbars && !hasHandle {
                hint(x: bar ? 0 : onRight ? 44 : -44, y: bar ? 42 : 0)
            }
        }
        .geometryGroup()
        .offset(x: !bar && lesson == .toolbars ? offset : 0, y: bar ? max(0, vertical) : 0)
    }

    private var stack: some View {
        VStack(spacing: 0) {
            ForEach(tabs, id: \.self) { site in
                Label(site, systemImage: "globe")
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .xenonPanel(radius: 16)
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(lesson)) } action: {
                        frames[site] = $0
                    }
                    .offset(x: movingTab == site ? offset : 0)
                    .accessibilityAction(named: "Close tab") { close(site) }
            }
        }
        .clipShape(.rect(cornerRadius: 16))
    }

    private var menu: some View {
        let items: [PageMenuItem] = [.reader, .find, .translate, .share, .readingList, .shields]
        return VStack(spacing: 0) {
            ForEach(items) { item in
                Button(action: browser.haptics.action {
                    withAnimation(motion) { selected = item }
                }) {
                    Label(item.title, systemImage: item.symbol)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .padding(.horizontal, 14)
                        .background(selected == item ? theme.tint.opacity(0.18) : .clear, in: .rect(cornerRadius: 12))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected == item ? .isSelected : [])
            }
        }
        .padding(4)
        .floatingBrowserControl(in: .rect(cornerRadius: 18))
    }

    private func pan(start: CGPoint, distance: CGFloat, speed: CGFloat, ended: Bool) {
        if !ended {
            if lesson == .tabs, expanded, movingTab == nil {
                movingTab = tabs.first { frames[$0]?.contains(start) == true }
            }
            offset = distance
            return
        }
        withAnimation(motion) {
            if lesson == .welcome, abs(distance) >= 50 {
                switchTab(forward: (distance < 0) == (direction == .leftToRight))
            } else if lesson == .toolbars, !bar, !hidden, (onRight ? distance : -distance) > 30 {
                hide()
            } else if let site = movingTab, abs(distance) > 70 || abs(speed) > 600 {
                close(site)
                return
            }
            offset = 0
            movingTab = nil
        }
    }

    private func close(_ site: String) {
        guard tabs.contains(site) else { return }
        movingTab = site
        browser.haptics.play(.swipeOrBulkClose)
        withAnimation(motion) { offset = offset > 0 ? 360 : -360 } completion: {
            withAnimation(motion) {
                tabs.removeAll { $0 == site }
                if tabs.isEmpty {
                    expanded = false
                    tabs = Self.samples
                }
                movingTab = nil
                offset = 0
            }
        }
    }

    private func switchTab(forward: Bool) {
        guard forward != alternate else { return }
        alternate = forward
        browser.haptics.play(.tap)
    }

    private func hide() {
        hidden = true
        browser.haptics.play(.tap)
    }

    @ViewBuilder private func hint(x: CGFloat = 0, y: CGFloat = 0) -> some View {
        if active && !touched && motion != nil {
            Circle().fill(theme.tint.opacity(0.65))
                .overlay { Circle().stroke(.white, lineWidth: 2) }
                .frame(width: 22, height: 22)
                .scaleEffect(demonstrated ? 0.65 : 1)
                .offset(x: demonstrated ? x / 2 : -x / 2, y: demonstrated ? y : 0)
                .opacity(demonstrated ? 0 : 1)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .onAppear {
                    if !demonstrated {
                        withAnimation(.easeInOut(duration: 1.1).delay(0.5)) { demonstrated = true }
                    }
                }
        }
    }
}
