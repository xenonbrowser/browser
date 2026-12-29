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
    @AppStorage(ToolbarOptions.hideStatusBarKey) private var hidesStatusBar = false
    /// The layout picked here; until one is, the layout the window uses now.
    @State private var picked: ToolbarLayout?

    private var layout: ToolbarLayout { picked ?? window.layout }
    private var compact: Bool { layout == .compact }
    private var narrowOnInnerDisplay: Bool { window.folds && window.display == .wide && window.layout == .compact }
    private var style: BrowserStyle { layouts.style(on: window.display(sampling: layout)) }

    private var position: Binding<String> {
        Binding { atBottom ? "Bottom" : onRight ? "Right" : "Left" } set: { choice in
            atBottom = choice == "Bottom"
            if !atBottom { onRight = choice == "Right" }
        }
    }

    @Environment(\.browserTheme) private var theme
    @State private var expanded = false
    private var hiding: ToolbarHiding { ToolbarHiding(rawValue: layouts.hiding(layout).wrappedValue) ?? .onScroll }
    private var canHide: Bool { hiding != .never }

    private func demo(expanded: Bool) -> some View {
        ToolbarPreview(layout: layout, style: style,
                       storedTop: layouts.addressAtTop(layout), hiding: hiding, recall: recall, expanded: expanded)
            .id(layout)
    }

    var body: some View {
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
                NavigationLink(SettingsPage.Control.pageMenu) {
                    PageMenuSettings().settingsPage(SettingsPage.Control.pageMenu)
                }
            }
            Section {
                Picker("Layout", selection: Binding { layout } set: { picked = $0 }) {
                    ForEach(ToolbarLayout.allCases) { Text($0.title(folds: window.folds)).tag($0) }
                }
                .pickerStyle(.segmented)
                Group {
                    if compact && window.folds {
                        demo(expanded: false)
                            .aspectRatio(layout.sample(folds: true), contentMode: .fit)
                            .frame(maxWidth: 360)
                    } else {
                        demo(expanded: false).frame(height: compact ? 312 : 260)
                    }
                }
                .clipShape(.rect(cornerRadius: 16))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
                choice(SettingsPage.Control.toolbarPosition, position, ["Left", "Right", "Bottom"])
                    .settingHelp(SettingsPage.Control.toolbarPosition, picker: true, "The toolbar position applies to both layouts.")
                choice(SettingsPage.Control.address, layouts.address(layout), AddressPosition.choices)
                if layouts.canHideStatusBar(in: layout, style: style) {
                    settingToggle(SettingsPage.Control.hideStatusBar, isOn: $hidesStatusBar,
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
                    Toggle(SettingsPage.Control.addressBeside, isOn: $beside).disabled(!atBottom)
                }
            } header: {
                HStack {
                    if narrowOnInnerDisplay {
                        SettingHelpLabel(title: "Layout", explanation: "Narrow windows use the Folded settings even when your iPhone Duo is open.")
                        Spacer()
                        Text("\(window.layout.title(folds: false)) in use")
                    } else {
                        LabeledContent("Layout", value: "\(window.layout.title(folds: window.folds)) in use")
                    }
                    BrowserControl(title: "Expand toolbar demo", symbol: "arrow.up.left.and.arrow.down.right") {
                        expanded = true
                    }
                }
            }
        }
        .fullScreenCover(isPresented: $expanded) {
            NavigationStack {
                demo(expanded: true)
                    .navigationTitle("Toolbar Demo")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            BrowserControl(dismissing: "Done", symbol: "checkmark") { expanded = false }
                        }
                    }
            }
            .browserPalette(theme)
        }
        .animation(motion, value: canHide)
        .animation(motion, value: recall.style)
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
