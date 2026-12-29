import SwiftUI
import XenonCore

/// A tap-driven practice page. Only placement reads browser preferences. Even dragging the
/// handle, switching tabs and trying a shortcut leave the real browser alone.
struct ToolbarPreview: View {
    let layout: ToolbarLayout
    let style: BrowserStyle
    let storedTop: Bool
    let hiding: ToolbarHiding
    let recall: HiddenToolbarPreferences
    let expanded: Bool

    @Environment(BrowserStore.self) private var browser
    @Environment(\.browserTheme) private var theme
    @Environment(\.browserAnimation) private var motion
    @AppStorage(ToolbarOptions.rightKey) private var onRight = true
    @AppStorage(ToolbarOptions.bottomKey) private var bottom = false
    @AppStorage(ToolbarOptions.besideKey) private var beside = true
    @AppStorage("xenon.pill.fraction") private var fraction = 1.0
    private var buttons = ToolbarButtonPreferences()

    @State private var visibility = ControlsVisibility.shown
    @State private var rest: (onRight: Bool, fraction: Double)?
    @GestureState private var drag: CGSize = .zero
    @State private var tab = 0
    @State private var message: String?
    @State private var reading = false

    private let titles = ["Xenon Browser", "Toolbars", "Tabs"]
    private let host = "xenonbrowser.com"

    var body: some View {
        GeometryReader { proxy in
            let pane = proxy.size
            let top = style.address(storedTop: storedTop, window: layout, pane: pane, lane: nil).atTop
            let (controls, fit) = buttons.placement(size: pane, style: style, addressAtTop: top, beside: beside,
                                                    onRight: rest?.onRight ?? onRight, fraction: rest?.fraction ?? fraction)
            ZStack {
                sample(controls, pane: pane)
                if visibility == .shown {
                    address
                        .frame(width: controls.address.width, height: controls.address.height)
                        .floatingBrowserControl(collectsSnow: false)
                        .position(x: controls.address.midX, y: controls.address.midY)
                        .transition(.opacity)
                    rail(fit, frame: controls.buttons, controls: controls, pane: pane)
                    if let frame = controls.trailing {
                        rail(ToolbarButton.classic(addressAtTop: top).trailing, frame: frame, controls: controls, pane: pane)
                    }
                } else {
                    restore(controls, pane: pane)
                }
                if let message {
                    Text(message).font(.callout.weight(.semibold))
                        .padding(.horizontal, 16).padding(.vertical, 10)
                        .floatingBrowserControl(collectsSnow: false)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
            }
            .frame(width: pane.width, height: pane.height)
            .clipped()
            .animation(motion, value: controls)
            .animation(motion, value: visibility)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Toolbar preview")
            .accessibilityValue(summary(controls, fit))
        }
        .background(theme.paper)
        .buttonStyle(.plain)
        .onChange(of: onRight) { reset() }
        .onChange(of: bottom) { reset() }
        .onChange(of: storedTop) { reset() }
        .onChange(of: beside) { reset() }
        .onChange(of: hiding) { reset() }
        .onChange(of: recall.style) { showRecall() }
        .onChange(of: recall.size) { showRecall() }
        .task(id: message) {
            guard message != nil else { return }
            do { try await Task.sleep(for: .seconds(1.2)) } catch { return }
            withAnimation(motion) { message = nil }
        }
    }

    private func reset() {
        rest = nil
        visibility = .shown
    }

    private func showRecall() {
        if hiding != .never { visibility = .away }
    }

    /// A button lets a vertical swipe anywhere on this surface keep scrolling the enclosing form.
    private func sample(_ controls: BrowserLayout.Controls, pane: CGSize) -> some View {
        let shown = visibility == .shown
        let side = shown && !controls.bar
        let action = shown ? "Tap to hide toolbars" : "Tap to show toolbars"
        let top = shown && controls.addressAtTop ? controls.address.maxY + 4 : 8
        let bottom = shown ? controls.bottomReach(in: pane, hasButtons: true) + 10 : 8
        let mark = min(78, max(32, (pane.height - top - bottom) * 0.32))
        return Button(action: browser.haptics.action {
            visibility = shown ? .away : .shown
            message = nil
        }) {
            VStack(spacing: 9) {
                if !reading && tab == 0 {
                    theme.headerMark(size: mark)
                } else {
                    Image(systemName: reading ? "doc.plaintext" : tab == 1 ? "slider.horizontal.3" : "square.on.square")
                        .font(.system(size: mark * 0.65, weight: .medium))
                        .foregroundStyle(theme.tint)
                        .frame(height: mark)
                }
                Text(reading ? "Reader" : titles[tab])
                    .font(.system(.title3, design: reading ? .serif : .rounded, weight: .bold))
                    .lineLimit(1).minimumScaleFactor(0.68)
                Text(action).font(.footnote.weight(.medium)).foregroundStyle(.secondary)
                    .lineLimit(2).minimumScaleFactor(0.75)
            }
            .multilineTextAlignment(.center)
            .foregroundStyle(theme.ink)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.leading, side && !controls.onRight ? 72 : 10)
            .padding(.trailing, side && controls.onRight ? 72 : 10)
            .padding(.top, top)
            .padding(.bottom, bottom)
            .background {
                if !reading { theme.startCanvas().opacity(0.7) }
            }
            .contentShape(Rectangle())
        }
        .accessibilityLabel(shown ? "Hide demo toolbars" : "Show demo toolbars")
        .help(action)
    }

    private func open(_ index: Int) {
        tab = (index + titles.count) % titles.count
        visibility = .shown
        message = nil
    }

    @ViewBuilder private var pages: some View {
        ForEach(titles.indices, id: \.self) { index in
            Button(action: browser.haptics.action { open(index) }) {
                if index == tab { Label(titles[index], systemImage: "checkmark") }
                else { Text(titles[index]) }
            }
        }
    }

    private var address: some View {
        HStack(spacing: 0) {
            Menu {
                Button(ToolbarButton.hideToolbars.title, systemImage: ToolbarButton.hideToolbars.symbol) { run(.hideToolbars) }
                Button(reading ? "Hide Reader" : "Reader", systemImage: ToolbarButton.reader.symbol) { run(.reader) }
            } label: {
                Image(systemName: ToolbarButton.pageMenu.symbol).frame(width: 44, height: 44)
            }
            .accessibilityLabel("Practice page menu")
            Menu { pages } label: {
                Text(host).font(.callout.weight(.medium)).lineLimit(1).minimumScaleFactor(0.65)
                    .frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
            }
            BrowserControl(title: "Reload sample page", symbol: "arrow.clockwise") { open(tab) }
        }
        .foregroundStyle(theme.ink)
        .gesture(TabPan(axis: .horizontal, browsing: true, enabled: expanded) { _, distance, _, ended in
            if ended, abs(distance) > 44 {
                open(tab + (distance < 0 ? 1 : -1))
                browser.haptics.play(.tap)
            }
        })
    }

    private func rail(_ fit: ToolbarButton.Layout, frame: CGRect, controls: BrowserLayout.Controls, pane: CGSize) -> some View {
        let bar = controls.bar
        let stack = bar ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
        return stack {
            ForEach(fit.shown) { item in
                if item == .handle {
                    Button(action: browser.haptics.action { visibility = .away }) {
                        ToolbarButton.preview([.handle], bar: false, scale: 1)
                    }
                    .highPriorityGesture(move(frame, in: pane, controls: controls, fit: fit), isEnabled: expanded)
                    .modifier(ToolbarHandleAccessibility(onRight: controls.onRight, fraction: rest?.fraction ?? fraction,
                                                         move: { place(controls.onRight, $0) },
                                                         switchEdge: { place(!controls.onRight, rest?.fraction ?? fraction) }))
                    .help(expanded ? "Drag to move or tap to hide" : "Tap to hide the toolbars")
                } else if item == .tabs {
                    Menu { pages } label: {
                        ToolbarButton.tabCount(String(titles.count)).frame(width: 44, height: 44)
                    }
                    .accessibilityLabel(item.title)
                } else {
                    BrowserControl(title: item.title, symbol: item == .backForward ? "chevron.backward" : item.symbol,
                                   feedback: .actionOwned, symbolSize: 20) { run(item) }
                }
            }
            if fit.hasMenu {
                Menu {
                    ForEach(fit.left) { item in
                        Button(item.title, systemImage: item.symbol) { run(item) }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle").frame(width: 44, height: 44)
                }
                .accessibilityLabel("More Toolbar Buttons")
            }
        }
        .foregroundStyle(theme.ink)
        .frame(width: frame.width, height: frame.height)
        .floatingBrowserControl(collectsSnow: false)
        .geometryGroup()
        .position(x: frame.midX, y: frame.midY)
        .offset(bar ? .zero : drag)
        .transition(.opacity)
    }

    private func move(_ frame: CGRect, in pane: CGSize, controls: BrowserLayout.Controls,
                      fit: ToolbarButton.Layout) -> some Gesture {
        DragGesture(minimumDistance: 8, coordinateSpace: .global)
            .updating($drag) { value, shift, _ in
                shift.width = min(pane.width - frame.maxX, max(-frame.minX, value.translation.width))
                shift.height = min(pane.height - frame.maxY, max(-frame.minY, value.translation.height))
            }
            .onEnded { value in
                let point = CGPoint(x: frame.midX + value.translation.width, y: frame.midY + value.translation.height)
                let drop = BrowserLayout.pillRest(droppedAt: point, pane: pane, address: controls.address,
                                                  buttons: fit.slots(forward: false), handle: true)
                place(drop.onRight, drop.fraction)
            }
    }

    private func place(_ right: Bool, _ fraction: Double) {
        withAnimation(motion) { rest = (right, fraction) }
        browser.haptics.play(.tap)
    }

    private func restore(_ controls: BrowserLayout.Controls, pane: CGSize) -> some View {
        let nub = BrowserLayout.recallNubFrame(pane: pane, placement: controls, size: recall.size)
        let pill = controls.hidden(recall.style) == .addressPill
        return BrowserControl.showToolbars(onRight: controls.onRight, size: nub.size, host: pill ? host : nil,
                                           action: browser.haptics.action { visibility = .shown })
            .fixedSize()
            .position(pill ? controls.recallPillCenter : CGPoint(x: nub.midX, y: nub.midY))
            .transition(.opacity)
    }

    private func run(_ item: ToolbarButton) {
        browser.haptics.play(.tap)
        switch item {
        case .handle, .hideToolbars: visibility = .away
        case .backForward, .closeTab: open(tab - 1)
        case .newTab, .tabs: open(tab + 1)
        case .reload: open(tab)
        case .reader: withAnimation(motion) { reading.toggle(); open(tab) }
        default: withAnimation(motion) { message = item.title }
        }
    }

    private func summary(_ controls: BrowserLayout.Controls, _ fit: ToolbarButton.Layout) -> String {
        let place = style == .classic ? style.rawValue : controls.bar ? "Bottom bar" : (controls.onRight ? "Right edge" : "Left edge")
        var parts = [place, "Address at the " + (controls.addressAtTop ? "top" : "bottom"), fit.shown.map(\.title).formatted()]
        if !fit.left.isEmpty { parts.append("More, " + fit.left.map(\.title).formatted()) }
        if visibility != .shown { parts.append(controls.hidden(recall.style).rawValue) }
        return parts.joined(separator: ", ")
    }
}
