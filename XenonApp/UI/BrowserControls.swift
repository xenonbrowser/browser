import SwiftUI
import XenonCore

extension ToolbarContent {
    /// Prefer the system rail for sheet actions when the display has one. Leave the title horizontal.
    @ToolbarContentBuilder func sheetRail(_ enabled: Bool = true) -> some ToolbarContent {
        if #available(iOS 27.1, *), enabled {
            self.axisBehavior(.verticalPreferred)
        } else {
            self
        }
    }

    /// An item that draws its own glass, or none over a sky, gets no shared bar background.
    @ToolbarContentBuilder func ownBackground() -> some ToolbarContent {
        if #available(iOS 26, *) {
            sharedBackgroundVisibility(.hidden)
        } else {
            self
        }
    }
}

/// A decorative scene inside the native empty state. Keep the title, explanation and
/// actions outside the artwork so they reflow independently with Dynamic Type.
struct EmptyScene: View {
    @Environment(\.browserTheme) private var theme
    @Environment(\.browserAnimation) private var motion
    @State private var appeared = false
    let symbol: String?
    private static let stars: [CGPoint] = [
        .init(x: -64, y: -29), .init(x: 50, y: -34), .init(x: 82, y: 7),
        .init(x: -46, y: 34), .init(x: 62, y: 29), .init(x: -87, y: -8)
    ]

    var body: some View {
        let gradient = LinearGradient(colors: [theme.primary, theme.secondary, theme.tertiary],
                                      startPoint: .topLeading, endPoint: .bottomTrailing)
        ZStack {
            Ellipse().fill(gradient).opacity(0.2).blur(radius: 18)
                .frame(width: 120, height: 58)
            ForEach([-14.0, 12.0], id: \.self) { tilt in
                Ellipse().stroke(gradient.opacity(0.45), lineWidth: 1)
                    .frame(width: 158, height: 44).rotationEffect(.degrees(tilt))
            }
            ForEach(Self.stars.indices, id: \.self) { index in
                Image(systemName: "sparkle").font(.system(size: index.isMultiple(of: 2) ? 13 : 7))
                    .foregroundStyle(index.isMultiple(of: 2) ? theme.primary : theme.tertiary)
                    .offset(x: Self.stars[index].x, y: Self.stars[index].y)
            }
            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: 56, weight: .semibold))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(gradient, theme.tint)
                    .rotationEffect(.degrees(symbol == "bookmark.fill" ? 12 : 0))
                    .shadow(color: theme.secondary.opacity(0.24), radius: 7, y: 5)
            } else {
                theme.headerMark(size: 66)
            }
        }
        .frame(width: 190, height: 90)
        .scaleEffect(appeared || motion == nil ? 1 : 0.85)
        .onAppear { withAnimation(motion) { appeared = true } }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}

extension Binding where Value == TextSelection? {
    /// iOS 18 applies the selection before onChange can clear a stale range. Check
    /// during rendering, since typing can send a new caret before the matching text.
    @MainActor func valid(in text: String) -> Self {
        guard case .selection(let range) = wrappedValue?.indices,
              range.upperBound > text.endIndex else { return self }
        return Binding(get: { nil }, set: { wrappedValue = $0 })
    }
}

/// A sheet that expands a search field should accept typing immediately.
struct SheetSearchField: View {
    @Environment(\.browserTheme) private var theme
    @FocusState private var ownFocus: Bool
    let prompt: String
    @Binding var query: String
    var submit: () -> Void = {}
    /// A field in a navigation bar item takes focus only through state its page owns.
    var focus: FocusState<Bool>.Binding?
    var focusOnAppear = true

    private var focused: Bool {
        get { focus?.wrappedValue ?? ownFocus }
        nonmutating set { if let focus { focus.wrappedValue = newValue } else { ownFocus = newValue } }
    }

    var body: some View {
        let ink = theme.ink
        HStack(spacing: 9) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(theme.detailInk)
                .accessibilityHidden(true)
            // A selection binding also reports every caret move, ahead of the letter that caused it.
            // On a busy main thread that draws the field with older text and drops letters.
            TextField(prompt, text: $query, prompt: Text(prompt).foregroundColor(theme.detailInk))
                .textFieldStyle(.plain)
                .focused(focus ?? $ownFocus)
                .task {
                    guard focusOnAppear else { return }
                    // Let the toolbar finish its tap and the field join the sheet before
                    // requesting the keyboard. Focus during insertion can leave it offscreen.
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    focused = true
                }
                .task(id: focused) {
                    // Becoming first responder places the caret at the end. Select only
                    // once that has happened, and never overwrite an edit made meanwhile.
                    guard focused, !query.isEmpty else { return }
                    let original = query
                    await Task.yield()
                    guard !Task.isCancelled, focused, query == original else { return }
                    UIApplication.shared.sendAction(#selector(UIResponder.selectAll(_:)), to: nil, from: nil, for: nil)
                }
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .onSubmit(submit)
            if !query.isEmpty {
                BrowserControl(dismissing: "Clear search", symbol: "xmark.circle.fill") { query = "" }
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, query.isEmpty ? 14 : 0)
        .frame(minHeight: 46)
        .foregroundStyle(ink)
        .background(theme.panel, in: Capsule())
        .overlay(Capsule().stroke(theme.border(0.12), lineWidth: theme.increasedContrast ? 1 : 0.5))
    }
}

struct BrowserControl: View {
    @Environment(BrowserStore.self) private var browser
    @Environment(\.isEnabled) private var enabled
    @Environment(\.browserAnimation) private var motion
    let title: String
    let symbol: String
    var menuAction: UIAction?
    var feedback: BrowserHaptics.Feedback = .automatic
    var symbolSize: CGFloat = 17
    let action: () -> Void

    func activation(using haptics: BrowserHaptics) -> () -> Void {
        haptics.action(feedback, perform: action)
    }

    var body: some View {
        let activate = activation(using: browser.haptics)
        Button(action: activate) {
            Self.glyph(symbol, size: symbolSize)
                .contentTransition(motion == nil ? .identity : .symbolEffect(.replace))
                .animation(motion, value: symbol)
        }
        .buttonStyle(BrowserIconButtonStyle(symbolSize: symbolSize))
        .accessibilityLabel(title)
        .help(title)
        .overlay {
            if let menuAction {
                BrowserControlMenu(item: menuAction, tap: activate)
                    .allowsHitTesting(enabled)
                    .accessibilityHidden(true)
            }
        }
    }
}

extension BrowserControl {
    static let bangSymbol = "xenon.bang"

    @ViewBuilder static func glyph(_ name: String, size: CGFloat) -> some View {
        if name == bangSymbol {
            // Draw Tilt on a 24-point grid so the walkthrough and button share its proportions.
            let unit = size / 24
            Path { path in
                path.move(to: CGPoint(x: 9.4, y: 4.1))
                path.addQuadCurve(to: CGPoint(x: 12, y: 1.5), control: CGPoint(x: 9.2, y: 1.5))
                path.addQuadCurve(to: CGPoint(x: 14.6, y: 4.1), control: CGPoint(x: 14.8, y: 1.5))
                path.addLine(to: CGPoint(x: 13.5, y: 14))
                path.addQuadCurve(to: CGPoint(x: 12, y: 15.65), control: CGPoint(x: 13.35, y: 15.65))
                path.addQuadCurve(to: CGPoint(x: 10.5, y: 14), control: CGPoint(x: 10.65, y: 15.65))
                path.closeSubpath()
                path.addEllipse(in: CGRect(x: 9.55, y: 17.65, width: 4.9, height: 4.9))
            }
            .applying(CGAffineTransform(scaleX: unit, y: unit))
            .frame(width: size, height: size)
            .rotationEffect(.degrees(14))
        } else {
            Image(systemName: name)
        }
    }

    init(confirming title: String, symbol: String = "trash", action: @escaping () -> Void) {
        self.init(title: title, symbol: symbol, feedback: .actionOwned, action: action)
    }

    init(dismissing title: String, symbol: String = "xmark", action: @escaping () -> Void) {
        self.init(title: title, symbol: symbol, feedback: .silent, action: action)
    }
}

/// Hosts the context interaction on its own UIKit view, inside the SwiftUI hierarchy.
private struct BrowserControlMenu: UIViewRepresentable {
    let item: UIAction
    let tap: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        let coordinator = context.coordinator
        view.addInteraction(UIContextMenuInteraction(delegate: coordinator))
        view.addGestureRecognizer(UITapGestureRecognizer(target: coordinator, action: #selector(Coordinator.tapped)))
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        context.coordinator.item = item
        context.coordinator.tap = context.environment.isEnabled ? tap : nil
    }

    final class Coordinator: NSObject, UIContextMenuInteractionDelegate {
        var item: UIAction?
        var tap: (() -> Void)?

        @objc func tapped() { tap?() }

        func contextMenuInteraction(
            _ interaction: UIContextMenuInteraction, configurationForMenuAtLocation location: CGPoint
        ) -> UIContextMenuConfiguration? {
            guard let item else { return nil }
            return UIContextMenuConfiguration(actionProvider: { _ in UIMenu(children: [item]) })
        }
    }
}

struct BrowserIconButtonStyle: ButtonStyle {
    var symbolSize: CGFloat = 17
    /// The room the icon stands in, all of which takes the tap.
    var size = CGSize(width: 44, height: 44)

    func makeBody(configuration: Configuration) -> some View {
        Icon(configuration: configuration, symbolSize: symbolSize, size: size)
    }

    private struct Icon: View {
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.browserAnimation) private var motion
        let configuration: Configuration
        let symbolSize: CGFloat
        let size: CGSize

        var body: some View {
            configuration.label
                .font(.system(size: symbolSize, weight: .medium))
                .frame(width: size.width, height: size.height)
                .contentShape(Rectangle())
                .scaleEffect(motion != nil && configuration.isPressed ? 0.9 : 1)
                .opacity(!isEnabled ? 0.35 : configuration.isPressed ? 0.65 : 1)
                .animation(configuration.isPressed ? motion?.speed(3) : motion, value: configuration.isPressed)
        }
    }
}

/// `BrowserControl` for a button that opens a menu.
struct BrowserMenuControl<Items: View>: View {
    let title: String
    let symbol: String
    @ViewBuilder let items: () -> Items

    var body: some View {
        Menu(content: items) {
            Image(systemName: symbol).font(.system(size: 17, weight: .medium))
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .menuOrder(.fixed)
        .accessibilityLabel(title)
        .help(title)
    }
}

/// Whether a row is picked, at the start of a list that picks several.
struct SelectionMark: View {
    let picked: Bool

    var body: some View {
        Image(systemName: picked ? "checkmark.circle.fill" : "circle")
            .foregroundStyle(.tint).accessibilityHidden(true)
    }
}

/// Floats under a list that picks several rows: how many are picked, and what to do with them.
struct SelectionBar<Actions: View>: View {
    /// What the rows are, such as "websites".
    let noun: String
    let count: Int
    /// How many picked rows the search leaves out.
    let hidden: Int
    /// Whether every visible row is picked. Nil when there is none.
    let all: Bool?
    let toggleAll: () -> Void
    @ViewBuilder let actions: Actions

    var body: some View {
        HStack {
            BrowserControl(title: "\(all == true ? "Deselect" : "Select") all visible \(noun)",
                           symbol: all == true ? "minus.circle" : "checkmark.circle", action: toggleAll)
                .disabled(all == nil)
            VStack(alignment: .leading) {
                Text("\(count) selected").monospacedDigit()
                if hidden > 0 { Text("\(hidden) outside this search").font(.caption) }
            }
            .lineLimit(1).minimumScaleFactor(0.4)
            Spacer(minLength: 0)
            actions.disabled(count == 0)
        }
        .padding(.horizontal, 8)
        .floatingBrowserControl()
        .padding(.horizontal)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }
}

/// The arrow at the end of a row that opens another page, on rows that aren't a navigation link in a list.
struct DisclosureChevron: View {
    var body: some View {
        Image(systemName: "chevron.forward").font(.footnote.weight(.semibold))
            .foregroundStyle(.tertiary).accessibilityHidden(true)
    }
}

/// Lays its content out in a row, or in a column where the row doesn't fit the width.
struct AdaptiveStack<Content: View>: View {
    var alignment: HorizontalAlignment = .center
    var rowSpacing: CGFloat?
    let columnSpacing: CGFloat
    /// Told whether it stands in the row, where it takes its ideal size to show that it doesn't fit.
    @ViewBuilder let content: (_ row: Bool) -> Content

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: rowSpacing) { content(true) }
            VStack(alignment: alignment, spacing: columnSpacing) { content(false) }
        }
    }
}

private struct XenonPanel: ViewModifier {
    @Environment(\.browserTheme) private var theme
    let radius: CGFloat
    let material: Material?

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius)
        content.background {
            if let material, !theme.reduceTransparency {
                shape.fill(material)
            } else {
                shape.fill(theme.panel)
            }
        }
        .overlay {
            if theme.increasedContrast {
                shape.strokeBorder(theme.border(0.12)).allowsHitTesting(false)
            }
        }
    }
}

extension View {
    /// Let a text label grow with Dynamic Type while keeping its entire target tappable.
    func browserTapTarget() -> some View {
        frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
    }

    /// The rounded panel behind a group of controls or a card. One over a website takes a `material` to stay legible.
    func xenonPanel(radius: CGFloat = 22, material: Material? = nil) -> some View {
        modifier(XenonPanel(radius: radius, material: material))
    }

    /// The hinge angles of an iPhone Duo in degrees as it opens or closes, and whether it is now half open.
    @ViewBuilder func onHinge(_ action: @escaping (_ old: Double?, _ new: Double?, _ isHalfOpen: Bool) -> Void) -> some View {
        if #available(iOS 27.1, *) {
            onHingeChange { action($0.hinge?.angle.degrees, $1.hinge?.angle.degrees, $1.hinge?.status == .partiallyOpen) }
        } else {
            self
        }
    }

    /// Xenon draws its own controls, so the status cluster keeps to its corner instead of a side rail.
    @ViewBuilder func statusClusterInCorner() -> some View {
        if #available(iOS 27.1, *) {
            toolbarVerticalBehavior(.disabled)
        } else {
            self
        }
    }

    /// For pages with fields whose keyboard has no key that lowers it, such as a number pad or a field of many lines.
    func hidesKeyboard() -> some View { modifier(KeyboardHiding()) }

    /// Only release or cancellation resets GestureState to nil. Crossing the starting point is still a drag.
    func animateDragReset(_ translation: CGSize?, with motion: Animation?) -> some View {
        let resting = translation == nil
        return animation(resting ? motion : nil, value: resting)
    }

    func floatingBrowserControl(in shape: some Shape = Capsule(), collectsSnow: Bool = true, draggable: Bool = false) -> some View {
        background {
            BrowserGlass(shape: shape)
                .overlay { if collectsSnow { SnowCap(radius: .greatestFiniteMagnitude, draggable: draggable) } }
        }
    }
}

extension UIApplication {
    func hideKeyboard() { sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil) }
}

private struct KeyboardHiding: ViewModifier {
    @Environment(\.browserAnimation) private var motion
    @State private var isUp = false

    func body(content: Content) -> some View {
        content
            .scrollDismissesKeyboard(.interactively)
            .safeAreaInset(edge: .bottom, alignment: .trailing, spacing: 0) {
                if isUp {
                    BrowserControl(dismissing: "Hide keyboard", symbol: "keyboard.chevron.compact.down", action: UIApplication.shared.hideKeyboard)
                        .floatingBrowserControl(in: Circle())
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .transition(.opacity)
                }
            }
            .animation(motion, value: isUp)
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in isUp = true }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in isUp = false }
    }
}

/// Read the presenting pane's palette once for bars, address fields, menus and floating actions.
private struct BrowserGlass<Outline: Shape>: View {
    @Environment(\.browserTheme) private var theme
    let shape: Outline

    var body: some View {
        let festive = theme.collection == .christmas
        let tint = festive ? theme.primary.opacity(0.09) : nil
        if theme.reduceTransparency {
            shape.fill(theme.paper)
        } else if #available(iOS 26, *) {
            Color.clear.glassEffect(.regular.tint(tint), in: shape)
        } else {
            shape.fill(.regularMaterial)
                .overlay { if let tint { shape.fill(tint) } }
                .shadow(color: .black.opacity(0.13), radius: 5, y: 2)
        }
        if theme.increasedContrast || theme.reduceTransparency {
            shape.stroke(theme.border(0.3), lineWidth: 1).allowsHitTesting(false)
        } else if festive {
            shape.stroke(.white.opacity(0.48), lineWidth: 0.75)
                .allowsHitTesting(false)
        }
    }
}

/// Compact menu content shared by native popovers and the in-place toolbar editor.
/// The editor must stay in the rail's coordinate space for drags across the panel edge.
struct BrowserPopover<Header: View, Content: View>: View {
    private let width: CGFloat
    private let anchor: CGPoint?
    private let vertical: Bool
    private let palette: XenonTheme?
    private let header: Header
    private let content: Content

    init(width: CGFloat = BrowserLayout.popoverWidth, anchor: CGPoint? = nil, vertical: Bool = false, palette: XenonTheme? = nil,
         @ViewBuilder header: () -> Header = { EmptyView() },
         @ViewBuilder content: () -> Content) {
        self.width = width
        self.anchor = anchor
        self.vertical = vertical
        self.palette = palette
        self.header = header()
        self.content = content()
    }

    var body: some View {
        if let anchor {
            let trailing = vertical ? anchor.y > 0 : anchor.x > width / 2
            let offset = (trailing ? 1 : -1) * PopoverOutline.tip / 2
            VStack(spacing: 0) {
                header
                ScrollView { content }
                    .scrollBounceBehavior(.basedOnSize)
            }
            .frame(width: width)
            .clipShape(.rect(cornerRadius: PopoverOutline.radius))
            .background {
                GeometryReader { proxy in
                    let outline = PopoverOutline(right: trailing, vertical: vertical, y: vertical ? anchor.x : anchor.y)
                    Group {
                        if let palette {
                            // Paint the pointer and panel in one silhouette, including the border.
                            outline.fill(palette.paper)
                                .overlay { outline.fill(palette.panel) }
                                .overlay { outline.stroke(palette.tint.opacity(0.34), lineWidth: 1) }
                        } else {
                            Color.clear.floatingBrowserControl(in: outline, collectsSnow: false)
                        }
                    }
                    .frame(width: width + (vertical ? 0 : PopoverOutline.tip),
                           height: proxy.size.height + (vertical ? PopoverOutline.tip : 0))
                    .shadow(color: .black.opacity(0.15), radius: 13, y: 5)
                    .offset(x: vertical ? 0 : offset - PopoverOutline.tip / 2,
                            y: vertical ? offset - PopoverOutline.tip / 2 : 0)
                }
            }
            .geometryGroup()
        } else {
            VStack(spacing: 0) {
                header
                ViewThatFits(in: .vertical) {
                    content.fixedSize(horizontal: false, vertical: true)
                    ScrollView { content }
                }
            }
            .frame(width: width)
            .presentationCompactAdaptation(.popover)
        }
    }
}

/// One continuous glass surface, including the pointer. Coordinates are local to the panel.
private struct PopoverOutline: Shape {
    static let radius: CGFloat = 26
    static let tip: CGFloat = 10
    let right: Bool
    let vertical: Bool
    var y: CGFloat

    var animatableData: CGFloat {
        get { y }
        set { y = newValue }
    }

    func path(in rect: CGRect) -> Path {
        // Draw one outline, swapping the axes for an up/down pointer.
        let length = vertical ? rect.height : rect.width
        let w = length - Self.tip, h = vertical ? rect.width : rect.height
        let r = min(Self.radius, w / 2, h / 2)
        let mid = min(max(r + 14, y), h - r - 14)
        var path = Path()
        path.move(to: CGPoint(x: r, y: 0))
        path.addLine(to: CGPoint(x: w - r, y: 0))
        path.addQuadCurve(to: CGPoint(x: w, y: r), control: CGPoint(x: w, y: 0))
        path.addLine(to: CGPoint(x: w, y: mid - 14))
        path.addCurve(to: CGPoint(x: w + Self.tip, y: mid), control1: CGPoint(x: w, y: mid - 6),
                      control2: CGPoint(x: w + Self.tip, y: mid - 4))
        path.addCurve(to: CGPoint(x: w, y: mid + 14), control1: CGPoint(x: w + Self.tip, y: mid + 4),
                      control2: CGPoint(x: w, y: mid + 6))
        path.addLine(to: CGPoint(x: w, y: h - r))
        path.addQuadCurve(to: CGPoint(x: w - r, y: h), control: CGPoint(x: w, y: h))
        path.addLine(to: CGPoint(x: r, y: h))
        path.addQuadCurve(to: CGPoint(x: 0, y: h - r), control: CGPoint(x: 0, y: h))
        path.addLine(to: CGPoint(x: 0, y: r))
        path.addQuadCurve(to: CGPoint(x: r, y: 0), control: .zero)
        path.closeSubpath()
        if !right { path = path.applying(CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: length, ty: 0)) }
        return vertical ? path.applying(CGAffineTransform(a: 0, b: 1, c: 1, d: 0, tx: 0, ty: 0)) : path
    }
}

extension UIViewController {
    /// UIKit's own windows answer for themselves whether the rail keeps its strip, and the keyboard's says yes,
    /// which stops the bar above the keyboard short of an edge Xenon has cleared. Their root view controllers
    /// are UIKit's classes, so the answer is replaced at runtime.
    @available(iOS 27.1, *)
    static func turnRailOff(in window: UIWindow?) {
        guard let controller = window?.rootViewController, controller.traitCollection.verticalBarEdge != .unspecified,
              controller.preferredVerticalBarBehavior != .disabled else { return }
        let owner: AnyClass = type(of: controller)
        let selector = #selector(getter: preferredVerticalBarBehavior)
        guard owner != UIViewController.self, Bundle(for: owner) == Bundle(for: UIViewController.self),
              let method = class_getInstanceMethod(owner, selector) else { return }
        let disabled: @convention(block) (UIViewController) -> Int = { _ in UIVerticalBarBehavior.disabled.rawValue }
        class_replaceMethod(owner, selector, imp_implementationWithBlock(disabled), method_getTypeEncoding(method))
        controller.setNeedsUpdateOfVerticalBarConfiguration()
    }
}
