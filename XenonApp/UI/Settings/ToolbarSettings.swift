import SwiftUI
import XenonCore

struct ToolbarHidingPicker: View {
    let layout: ToolbarLayout
    private var layouts = LayoutPreferences()

    var body: some View {
        let selection = layouts.hiding(layout)
        choice(SettingsPage.Control.hideToolbars, selection, ToolbarHiding.allCases.map(\.rawValue))
            .accessibilityValue(selection.wrappedValue)
    }
}

struct TabLayoutPicker: View {
    @AppStorage(ToolbarOptions.tabLayoutKey) private var tabLayout = ToolbarOptions.tabLayouts[0]

    var body: some View {
        choice(SettingsPage.Control.tabLayout, $tabLayout, ToolbarOptions.tabLayouts)
            .accessibilityIdentifier(SettingsPage.Control.tabLayout)
            .accessibilityValue(tabLayout)
    }
}

@MainActor
extension HiddenToolbarPreferences {
    var picker: some View {
        choice(SettingsPage.Control.hiddenToolbars, Binding { style.rawValue } set: { stored = $0 },
               HiddenToolbars.allCases.map(\.rawValue))
            .accessibilityIdentifier(SettingsPage.Control.hiddenToolbars)
            .accessibilityValue(style.rawValue)
    }

    @ViewBuilder func dimensions(haptics: BrowserHaptics) -> some View {
        if style == .edgeTab {
            dimension(SettingsPage.Control.edgeTabWidth, Binding { size.width } set: { width = $0 },
                      in: HiddenToolbars.widths, haptics: haptics)
            dimension(SettingsPage.Control.edgeTabHeight, Binding { size.height } set: { height = $0 },
                      in: HiddenToolbars.heights, haptics: haptics)
        }
    }

    private func dimension(_ title: String, _ value: Binding<Double>, in range: ClosedRange<Double>, haptics: BrowserHaptics) -> some View {
        VStack(alignment: .leading) {
            LabeledContent(title, value: "\(Int(value.wrappedValue)) pt").monospacedDigit()
                .accessibilityHidden(true)
            Slider(value: Binding { value.wrappedValue } set: { next in
                guard next != value.wrappedValue else { return }
                value.wrappedValue = next
                haptics.play(.tap)
            }, in: range, step: 2) { Text(title) }
            .accessibilityIdentifier(title)
            .accessibilityValue("\(Int(value.wrappedValue)) points")
        }
    }
}

struct ToolbarSettings: View {
    @Environment(BrowserStore.self) private var browser
    @Environment(\.browserAnimation) private var motion
    private var layouts = LayoutPreferences()
    private var recall = HiddenToolbarPreferences()
    @Environment(\.browserWindow) private var window
    @AppStorage(ToolbarOptions.rightKey) private var onRight = true
    @AppStorage(ToolbarOptions.bottomKey) private var atBottom = false
    @AppStorage(ToolbarOptions.besideKey) private var beside = true
    @AppStorage(ToolbarOptions.tabsOpenKey) private var tabsOpen = ToolbarOptions.tabsOpen[0]
    @AppStorage(ToolbarOptions.hideStatusBarKey) private var hidesStatusBar = false
    /// The layout picked here; until one is, the layout the window uses now.
    @State private var picked: ToolbarLayout?

    private var layout: ToolbarLayout { picked ?? window.layout }
    private var compact: Bool { layout == .compact }
    private var style: BrowserStyle { layouts.style(on: window.display(sampling: layout)) }

    private var position: Binding<String> {
        Binding { atBottom ? "Bottom" : onRight ? "Right" : "Left" } set: { choice in
            atBottom = choice == "Bottom"
            if !atBottom { onRight = choice == "Right" }
        }
    }

    private var canHide: Bool { layouts.hiding(layout).wrappedValue != ToolbarHiding.never.rawValue }

    var body: some View {
        GeometryReader { proxy in
            VStack(spacing: 0) {
                ToolbarPreview(window: layout == window.layout ? window.size : layout.sample(folds: window.folds),
                               layout: layout, style: style,
                               storedTop: layouts.addressAtTop(layout),
                               hidden: canHide ? recall.style : nil, size: recall.size,
                               height: min(220, proxy.size.height * 0.32))
                    .padding(.horizontal)
                    .padding(.vertical, 8)
                options
            }
        }
        .animation(motion, value: canHide)
        .animation(motion, value: recall.style)
    }

    private var options: some View {
        Form {
            Section {
                NavigationLink(SettingsPage.Control.toolbarButtons) {
                    ToolbarButtonSettings().settingsPage(SettingsPage.Control.toolbarButtons)
                }
                NavigationLink(SettingsPage.Control.moreToolbarButtons) {
                    ToolbarButtonSettings(editingOverflow: true).settingsPage(SettingsPage.Control.moreToolbarButtons)
                }
                NavigationLink(SettingsPage.Control.contextualButtons) {
                    ContextualButtonSettings().settingsPage(SettingsPage.Control.contextualButtons)
                }
                choice(SettingsPage.Control.toolbarPosition, position, ["Left", "Right", "Bottom"])
                NavigationLink(SettingsPage.Control.pageMenu) {
                    PageMenuSettings().settingsPage(SettingsPage.Control.pageMenu)
                }
            }
            Section {
                Picker("Layout", selection: Binding { layout } set: { picked = $0 }) {
                    ForEach(ToolbarLayout.allCases) { Text($0.title(folds: window.folds)).tag($0) }
                }
                .pickerStyle(.segmented)
                choice(SettingsPage.Control.address, layouts.address(layout), AddressPosition.choices)
                if layouts.canHideStatusBar(in: layout, style: style) {
                    settingToggle("Hide Status Bar", isOn: $hidesStatusBar,
                                  "Moves a top address up into the status bar’s row. The time, Wi-Fi and battery stay hidden while the address is at the top.")
                        .disabled(!layouts.addressAtTop(layout))
                }
                ToolbarHidingPicker(layout: layout)
                if canHide {
                    recall.picker
                        .settingHelp(SettingsPage.Control.hiddenToolbars, picker: true,
                                     "Tap the edge tab or address pill to bring the controls back. A larger edge tab is easier to hit but covers more of the page.")
                    recall.dimensions(haptics: browser.haptics)
                }
                Toggle(SettingsPage.Control.moveButtonsClearOfCamera, isOn: layouts.clearsCamera(layout))
                    .settingHelp(SettingsPage.Control.moveButtonsClearOfCamera,
                                 "Keeps buttons at the top of a website below the status icons. You can change this for one site in Website Settings.")
                if !compact {
                    Toggle("Address Beside Buttons", isOn: $beside).disabled(!atBottom)
                }
            } header: {
                LabeledContent("Layout", value: "\(window.layout.title(folds: window.folds)) in use")
            }
            Section {
                choice(SettingsPage.Control.showTabsOpens, $tabsOpen, ToolbarOptions.tabsOpen)
                TabLayoutPicker()
            }
        }
    }
}

/// The toolbars as a window of the layout shows them, laid out by the rule the browser uses: where the address
/// and the buttons stand, in what order, with or without the handle, and which chosen buttons do not fit.
private struct ToolbarPreview: View {
    @Environment(BrowserStore.self) private var browser
    @Environment(\.browserTheme) private var theme
    @Environment(\.browserAnimation) private var motion
    let window: CGSize
    let layout: ToolbarLayout
    let style: BrowserStyle
    let storedTop: Bool
    let hidden: HiddenToolbars?
    let size: CGSize
    let height: CGFloat
    @AppStorage(ToolbarOptions.rightKey) private var onRight = true
    @AppStorage(ToolbarOptions.bottomKey) private var atBottom = false
    @AppStorage(ToolbarOptions.besideKey) private var beside = true
    @AppStorage("xenon.pill.fraction") private var fraction = 1.0
    private var toolbarButtons = ToolbarButtonPreferences()

    var body: some View {
        let order = toolbarButtons.order
        let handle = order.pinned.contains(.handle)
        var fit = ToolbarButton.Layout.empty
        let atTop = style.address(storedTop: storedTop, window: layout, pane: window, lane: nil).atTop
        let classic = style == .classic ? ToolbarButton.classic(addressAtTop: atTop) : nil
        let controls = BrowserLayout.controls(pane: window, lane: nil, addressAtTop: atTop, atBottom: atBottom,
                                              beside: beside, onRight: onRight, fraction: fraction,
                                              handle: handle, classic: classic.map {
                                                  ($0.leading.slots(forward: true), $0.trailing.slots(forward: true))
                                              }) { room, bar in
            fit = ToolbarButton.layout(order.pinnedValue, room: room, bar: bar, testFlight: browser.profile.isTestFlight,
                                       overflow: order.moreValue)
            return fit.slots(forward: true)
        }
        let buttons = classic?.leading ?? fit
        let shown = controls.bar ? buttons.shown.filter { $0 != .handle } : buttons.shown
        let trailing = classic?.trailing.shown ?? []
        GeometryReader { proxy in
            let width = hidden == nil ? proxy.size.width : (proxy.size.width - 12) / 2
            let scale = max(0, min(width / window.width, proxy.size.height / window.height))
            HStack(spacing: 12) {
                previewWindow(controls, shown: shown, trailing: trailing, more: buttons.hasMenu, scale: scale, style: nil)
                if let hidden {
                    previewWindow(controls, shown: shown, trailing: trailing, more: buttons.hasMenu, scale: scale,
                                  style: controls.hidden(hidden))
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .frame(height: height)
        .animation(motion, value: controls)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Toolbar preview")
        .accessibilityValue(summary(shown + trailing, controls: controls, extra: buttons.left))
    }

    private func previewWindow(_ controls: BrowserLayout.Controls, shown: [ToolbarButton],
                               trailing: [ToolbarButton], more: Bool, scale: CGFloat, style: HiddenToolbars?) -> some View {
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 14).fill(theme.canvas)
                .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(theme.ink.opacity(0.18)) }
            if let style {
                let nub = BrowserLayout.recallNubFrame(pane: window, placement: controls, size: size)
                let pill = style == .addressPill
                let center = pill ? controls.recallPillCenter : CGPoint(x: nub.midX, y: nub.midY)
                BrowserControl.showToolbars(onRight: controls.onRight, size: nub.size, host: pill ? "example.com" : nil) {}
                    .fixedSize()
                    .background {
                        if !pill {
                            Capsule().fill(theme.tint).frame(width: size.width, height: size.height)
                        }
                    }
                    .scaleEffect(scale)
                    .position(x: center.x * scale, y: center.y * scale)
                    .allowsHitTesting(false)
            } else {
                Capsule().fill(theme.panel).overlay { Capsule().strokeBorder(theme.ink.opacity(0.2)) }
                    .overlay { Text("example.com").font(.caption2).lineLimit(1).padding(.horizontal, 4) }
                    .frame(width: controls.address.width * scale, height: controls.address.height * scale)
                    .offset(x: controls.address.minX * scale, y: controls.address.minY * scale)
                previewButtons(shown, in: controls.buttons, bar: controls.bar, more: more, scale: scale)
                if let frame = controls.trailing {
                    previewButtons(trailing, in: frame, bar: true, more: false, scale: scale)
                }
            }
        }
        .frame(width: window.width * scale, height: window.height * scale)
    }

    private func previewButtons(_ shown: [ToolbarButton], in frame: CGRect, bar: Bool, more: Bool,
                                scale: CGFloat) -> some View {
        ToolbarButton.preview(shown, bar: bar, scale: scale, more: more)
            .frame(width: frame.width * scale, height: frame.height * scale)
            .foregroundStyle(theme.tint)
            .background(theme.panel, in: Capsule())
            .overlay { Capsule().strokeBorder(theme.ink.opacity(0.2)) }
            .offset(x: frame.minX * scale, y: frame.minY * scale)
    }

    private func summary(_ shown: [ToolbarButton], controls: BrowserLayout.Controls, extra: [ToolbarButton]) -> String {
        let bar = controls.bar
        let place = style == .classic ? style.rawValue : bar ? "Bottom bar" : (onRight ? "Right edge" : "Left edge")
        var parts = [place, "Address at the " + (controls.addressAtTop ? "top" : "bottom"), shown.map(\.title).formatted()]
        if !extra.isEmpty {
            parts.append((bar ? "Hidden buttons, " : "More, ") + extra.map(\.title).formatted())
        }
        if let hidden = hidden.map({ controls.hidden($0) }) {
            parts.append(hidden.rawValue)
            if hidden == .edgeTab { parts.append("\(Int(size.width)) by \(Int(size.height)) points") }
        }
        return parts.joined(separator: ", ")
    }
}

extension ToolbarButton {
    @MainActor @ViewBuilder static func preview(_ shown: [ToolbarButton], bar: Bool, scale: CGFloat,
                                                more: Bool = false, highlight: XenonTheme? = nil,
                                                contextual: [ContextualButton] = []) -> some View {
        let layout = bar ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
        layout {
            ForEach(shown) { button in
                Group {
                    if button == .handle {
                        Capsule().fill(.tertiary).frame(width: 30 * scale, height: 7 * scale)
                    } else {
                        Image(systemName: button == .backForward ? "chevron.backward" : button.symbol)
                            .font(.system(size: max(8, 20 * scale)))
                    }
                }
                .frame(width: 44 * scale, height: 44 * scale)
                .background {
                    if button == .feedback, let highlight {
                        Circle().fill(highlight.badgeGradient(isPrivate: false))
                            .shadow(color: highlight.tint.opacity(0.4), radius: 9)
                            .overlay { Circle().stroke(highlight.tint.opacity(0.35), lineWidth: 2).padding(-6) }
                    }
                }
                .foregroundStyle(button == .feedback && highlight != nil ? AnyShapeStyle(.white) : AnyShapeStyle(.foreground))
            }
            ForEach(contextual) { button in
                Image(systemName: button.symbol)
                    .font(.system(size: max(8, 20 * scale)))
                    .frame(width: 44 * scale, height: 44 * scale)
                    .foregroundStyle(.tint)
                    .transition(.opacity.combined(with: .scale(scale: 0.8)))
            }
            if more {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: max(8, 20 * scale)))
                    .frame(width: 44 * scale, height: 44 * scale)
            }
        }
    }
}

/// An item of a setting that is a choice in an order: a toolbar button, a section of the start page.
protocol ShownItem: StoredOrder, Identifiable {
    var title: String { get }
    var symbol: String { get }
    var detail: String? { get }
    var tint: Color { get }
}

extension ToolbarButton: ShownItem {
    var tint: Color { .accentColor }
}
extension StartSection: ShownItem {
    var detail: String? { nil }

    var tint: Color {
        switch self {
        case .favorites: .orange
        case .recent: .blue
        case .recentlyClosed: .indigo
        case .readingList: .purple
        case .bookmarks: .teal
        }
    }
}

/// The shown items of such a setting, to put in order and take away, over the rest, to add.
struct ShownItemsEditor<Item: ShownItem, More: View>: View {
    @Environment(\.browserTheme) private var theme
    let shown: [Item]
    /// The title over the items left to add.
    let rest: String
    var styled = false
    var choices = Array(Item.allCases)
    var locked: Item?
    var unlimited = false
    var canAdd: ((Item) -> Bool)?
    var usage: String?
    let save: (String) -> Void
    /// The sections under the two lists.
    @ViewBuilder let more: () -> More

    var body: some View {
        let hidden = choices.filter { !shown.contains($0) }
        Form {
            Section {
                ForEach(shown) { item in
                    if item == locked {
                        HStack {
                            row(item)
                            Spacer()
                            Label("TestFlight", systemImage: "lock.fill").font(.footnote)
                        }
                        .lockedToolbarItem(item.title)
                        .deleteDisabled(true)
                    } else {
                        row(item)
                    }
                }
                .onMove { from, to in
                    let index = to - from.count(in: 0..<to)
                    save(Item.move(from.map { shown[$0] }, to: index, in: shown))
                }
                .onDelete { offsets in
                    save(Item.remove(offsets.map { shown[$0] }, from: shown))
                }
            } header: {
                HStack {
                    Text("Shown, top to bottom")
                    if let usage {
                        Spacer()
                        Text(usage).foregroundStyle(.secondary)
                    }
                }
            }
            .listRowBackground(theme.panel)
            if !hidden.isEmpty {
                Section(rest) {
                    ForEach(hidden) { item in
                        HStack {
                            row(item)
                            Spacer()
                            BrowserControl(title: "Show " + item.title, symbol: "plus.circle.fill") {
                                save(unlimited ? Item.store(shown + [item]) : Item.insert(item, at: shown.count, into: shown, canInsert: canAdd))
                            }
                            .foregroundStyle(.green)
                            .disabled(!unlimited && !(canAdd?(item) ?? Item.canAdd(item, to: shown)))
                        }
                    }
                }
                .listRowBackground(theme.panel)
            }
            more().listRowBackground(theme.panel)
        }
        .environment(\.editMode, .constant(.active))
        // A row added to an always-editing list comes without its remove and reorder controls, so the
        // list is made again whenever the number of shown items changes.
        .id(shown.count)
    }

    private func row(_ item: Item) -> some View {
        Label {
            if let detail = item.detail {
                SettingHelpLabel(title: item.title, explanation: detail)
            } else {
                Text(item.title)
            }
        } icon: {
            XenonTheme.glyph(item.symbol, color: item.tint, styled: styled)
        }
    }
}

private struct ToolbarButtonSettings: View {
    var editingOverflow = false
    private var toolbarButtons = ToolbarButtonPreferences()

    var body: some View {
        let order = toolbarButtons.order
        let shown = editingOverflow ? order.more : order.pinned
        let choices = editingOverflow
            ? ToolbarButton.overflow(order.choices, excluding: order.pinned)
            : order.choices.filter { !order.more.contains($0) }

        ShownItemsEditor(shown: shown, rest: "More Buttons", choices: choices,
                         locked: editingOverflow ? nil : order.locked, unlimited: editingOverflow, canAdd: order.canPin,
                         usage: editingOverflow ? nil : "\(order.used) of \(order.capacity)", save: { updated in
            toolbarButtons.order = editingOverflow
                ? order.replacingMore(updated)
                : order.replacingToolbar(updated)
        }) {
            Section {
                if editingOverflow {
                    Button("Reset More Toolbar Buttons") {
                        toolbarButtons.order = ToolbarButton.Order(order.toolbarValue, testFlight: order.locked != nil,
                                                                  feedbackIndex: order.feedbackIndex)
                    }
                    .disabled(order.more.isEmpty)
                } else {
                    Button("Reset Toolbar Buttons") {
                        toolbarButtons.resetToolbar()
                    }
                    .disabled(order.toolbarValue == toolbarButtons.standard && order.feedbackIndex == nil)
                }
            }
        }
    }
}

private struct ContextualButtonSettings: View {
    private var choices = ContextualButtonPreferences()

    var body: some View {
        Form {
            Section {
                choices.toggle
                    .settingHelp("Show Contextual Buttons",
                                 "Adds shortcuts to the side toolbar when you use Reader, Listen to Page or Move Aside, or translate a page. Choose which shortcuts appear under Contexts.")
            }
            Section("Contexts") {
                ForEach(ContextualButton.Context.allCases, id: \.self) { context in
                    NavigationLink {
                        Form {
                            ForEach(context.buttons) { button in
                                Toggle(isOn: choices.visibility(button)) {
                                    Label(button.title, systemImage: button.symbol)
                                }
                                .accessibilityIdentifier(button.title)
                            }
                        }
                        .settingsPage(context.title)
                    } label: {
                        Label(context.title, systemImage: context.symbol)
                    }
                    .accessibilityIdentifier(context.title)
                }
            }
        }
    }
}

private struct PageMenuSettings: View {
    @AppStorage(PageMenuItem.key) private var stored = ""

    var body: some View {
        Form {
            ForEach(PageMenuItem.sections, id: \.self) { section in
                Section {
                    ForEach(section.items + section.more) { item in
                        Toggle(isOn: Binding {
                            !PageMenuItem.hidden(stored).contains(item)
                        } set: { isOn in
                            var hidden = PageMenuItem.hidden(stored)
                            if isOn { hidden.remove(item) } else { hidden.insert(item) }
                            stored = PageMenuItem.store(hidden: hidden)
                        }) {
                            Label(item.title, systemImage: item.symbol)
                        }
                    }
                } header: {
                    if let more = section.moreTitle, !section.more.isEmpty {
                        SettingHelpLabel(title: section.title,
                                         explanation: "\(section.items.map(\.title).formatted()) show at the top of the menu. The rest open from \(more).")
                    } else {
                        Text(section.title)
                    }
                }
            }
            Section {
                Button("Show All") { stored = "" }.disabled(stored.isEmpty)
            }
        }
    }
}
