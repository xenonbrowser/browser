import SwiftUI
import XenonCore

extension XenonTheme {
    @ViewBuilder static func glyph(_ symbol: String, color: Color, styled: Bool) -> some View {
        if styled {
            Image(systemName: symbol)
                .font(.system(size: 17, weight: .medium)).imageScale(.medium).foregroundStyle(.white)
                .frame(width: 31, height: 31)
                .background(GlyphGradient(start: color), in: RoundedRectangle(cornerRadius: 8))
                .accessibilityHidden(true)
        } else {
            Image(systemName: symbol)
        }
    }
}

extension XenonTheme {
    func sheetHeading(_ title: String) -> some View {
        Text(title).font(title == "Settings" ? .largeTitle.bold() : .title.bold())
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge).lineLimit(1).minimumScaleFactor(0.72)
            .foregroundStyle(.white).shadow(color: secondary.opacity(0.7), radius: 5)
            .contentTransition(.opacity)
            .accessibilityAddTraits(.isHeader)
    }

    var settingsCanvas: some View {
        surfaceCanvas
            .overlay(alignment: .top) {
                LinearGradient(colors: [primary.opacity(0.16), .clear], startPoint: .top, endPoint: .bottom)
                    .frame(height: 210)
            }
            .ignoresSafeArea()
    }

    /// The landscape behind the title of a sheet.
    func sheetSky(height: CGFloat) -> some View {
        horizon(live: true).frame(height: height)
            .overlay(alignment: .top) {
                LinearGradient(colors: [secondary.opacity(0.42), .clear], startPoint: .top, endPoint: .bottom)
                    .frame(height: height / 2)
            }
    }
}

/// A single style for every Form in the Settings stack, including links pushed from another form.
private struct SettingsFormStyle: FormStyle {
    let theme: XenonTheme

    func makeBody(configuration: Configuration) -> some View {
        List {
            configuration.content
                .listRowBackground(theme.panel)
                .listRowSeparatorTint(theme.border(0.14))
        }
        .listStyle(.insetGrouped)
        .listSectionSpacing(22)
        .headerProminence(.increased)
        .environment(\.defaultMinListRowHeight, 50)
        .scrollContentBackground(.hidden)
    }
}

/// A Settings row with a count and one open group at a time.
struct SettingsDisclosure<Content: View>: View {
    @Environment(BrowserStore.self) private var browser
    @Environment(\.browserAnimation) private var motion
    let title: String
    let count: Int
    @Binding var expanded: String?
    var onToggle: () -> Void = {}
    @ViewBuilder let content: () -> Content

    var body: some View {
        DisclosureGroup(isExpanded: Binding { expanded == title } set: { open in
            onToggle()
            withAnimation(motion) { expanded = open ? title : nil }
            browser.haptics.play(.tap)
        }) {
            if expanded == title { content() }
        } label: {
            LabeledContent(title, value: count.formatted())
        }
    }
}

/// Apply the same surface to pushed pages and standalone sheets, using the presenting pane’s palette.
private struct SettingsSurface: ViewModifier {
    let overSky: Bool
    @Environment(\.browserTheme) private var theme
    @Environment(\.pageClose) private var close
    @Environment(\.paneHalf) private var paneHalf
    @Environment(\.isPaneRoot) private var isPaneRoot

    func body(content: Content) -> some View {
        content
            .toolbar {
                if let close {
                    ToolbarItem(placement: .confirmationAction) { BrowserControl(dismissing: "Close", action: close) }
                }
            }
            .formStyle(SettingsFormStyle(theme: theme))
            .scrollContentBackground(.hidden)
            .background {
                if paneHalf == .page, !isPaneRoot {
                    PaneCanvas()
                } else if paneHalf == nil, !overSky {
                    theme.settingsCanvas
                }
            }
            .modifier(SettingHelpPresenter())
    }
}

/// The part of the window's canvas behind a page pushed in one half. iOS puts a plain color behind such a page, and not
/// the surface that both halves share.
private struct PaneCanvas: View {
    @Environment(\.browserTheme) private var theme
    @Environment(\.browserWindow) private var window

    var body: some View {
        GeometryReader { space in
            let place = space.frame(in: .global)
            theme.settingsCanvas
                .frame(width: window.size.width, height: window.size.height)
                .offset(x: -place.minX, y: -place.minY)
        }
        .clipped()
        .ignoresSafeArea()
    }
}

private struct SheetSurface: ViewModifier {
    let theme: XenonTheme
    @Environment(\.paneHalf) private var paneHalf

    func body(content: Content) -> some View {
        if paneHalf == nil {
            content.presentationBackground { theme.surfaceCanvas }.sheetPlacement()
        } else {
            content
        }
    }
}

private struct SkySheet: ViewModifier {
    let title: String?
    let theme: XenonTheme
    let skyHeight: CGFloat
    @Environment(\.paneFold) private var fold
    @Environment(\.paneHalf) private var paneHalf
    @Environment(\.mirrorsSheet) private var mirrorsSheet

    func body(content: Content) -> some View {
        content
            .sheetSurface(theme)
            .scrollContentBackground(.hidden)
            .mask {
                // The header sits in the bar, whose bottom edge is this view's top. Its controls end 6 points
                // above that edge, so rows fade in from there to 10 points below it and stay hidden behind the rest.
                VStack(spacing: 0) {
                    LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom).frame(height: 16)
                    Color.black
                    LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom).frame(height: 22)
                }
                .padding(.top, -6)
                // Fade at the sheet's edge, not above the home indicator, where it can hide the next section's header.
                .ignoresSafeArea(.container, edges: .bottom)
            }
            .background {
                if paneHalf == nil {
                    Color.clear
                        .overlay(alignment: .top) { theme.sheetSky(height: skyHeight) }
                        .ignoresSafeArea()
                }
            }
            .toolbar {
                // Beside a list the page has no sky, so it keeps the bar's own title, which gives way to the buttons.
                if let title, paneHalf != .page || mirrorsSheet {
                    ToolbarItem(placement: .principal) { Color.clear.frame(width: 1, height: 1) }
                    ToolbarItem(placement: .topBarLeading) {
                        let heading = theme.sheetHeading(title).fixedSize()
                        if paneHalf == .page {
                            // At full width the bar would put its last button in a menu until the page is wide enough.
                            Color.clear.frame(width: 44, height: 1)
                                .overlay(alignment: .leading) { heading.opacity(fold?.gathered ?? 1) }
                        } else {
                            heading
                        }
                    }
                    .ownBackground()
                }
            }
    }
}

/// Place help outside the scrolling list or clipped toolbar rail that owns its anchor.
struct SettingHelpPresenter: ViewModifier {
    @State private var activeHelp: UUID?
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.browserAnimation) private var motion

    func body(content: Content) -> some View {
        content
            .environment(\.activeSettingHelp, $activeHelp)
            .overlayPreferenceValue(SettingHelp.self) { buttons in
                if let activeHelp, let help = buttons[activeHelp] {
                    GeometryReader { proxy in
                        let targets = buttons.values.map { proxy[$0.bounds] }
                        // Leave holes for the real buttons. All other taps dismiss without reaching the row.
                        let outside = Path { path in
                            path.addRect(CGRect(origin: .zero, size: proxy.size))
                            path.addRects(targets)
                        }
                        Color.clear.contentShape(outside, eoFill: true)
                            .onTapGesture { self.activeHelp = nil }
                            .accessibilityHidden(true)
                        SettingHelpPopover(help: help, button: proxy[help.bounds], size: proxy.size, targets: targets) { self.activeHelp = nil }
                            .id(activeHelp)
                            .transition(.opacity)
                    }
                    .transition(.opacity)
                }
            }
            // Remove the old modal before VoiceOver moves to the new explanation or its button.
            .animation(motion == nil || voiceOver ? nil : .easeOut(duration: 0.14), value: activeHelp)
            .onDisappear { activeHelp = nil }
    }
}

/// One presenter for inline toggles, pickers, section headers and standalone sheets.
private struct SettingHelpPopover: View {
    let help: SettingHelp
    let button: CGRect
    let size: CGSize
    let targets: [CGRect]
    let close: () -> Void
    @Environment(\.browserTheme) private var theme
    @AccessibilityFocusState(for: .voiceOver) private var reading: Bool
    @State private var verticalHeight: CGFloat = 50
    @State private var sideHeight: CGFloat?

    var body: some View {
        let placement = BrowserLayout.infoPopover(in: size, button: button, avoiding: targets,
                                                  height: verticalHeight, sideHeight: sideHeight)
        let frame = placement.frame
        let anchor = CGPoint(x: button.midX - frame.minX, y: button.midY - frame.minY)
        BrowserPopover(width: frame.width, anchor: anchor, vertical: placement.vertical, palette: theme) {
            Text(help.explanation)
                .accessibilityFocused($reading)
                .font(.callout)
                .lineLimit(nil)
                .multilineTextAlignment(.leading)
                .foregroundStyle(theme.ink)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, 16)
                .padding(.trailing, 48)
                .padding(.vertical, 10)
                .frame(minHeight: 50)
                // Measure each width independently. A side measurement can only resize the scroll viewport.
                .onGeometryChange(for: CGSize.self) { $0.size } action: { measured in
                    if placement.vertical {
                        verticalHeight = ceil(measured.height)
                    } else {
                        sideHeight = ceil(measured.height)
                    }
                }
        }
        .frame(height: frame.height)
        .overlay(alignment: .topTrailing) {
            BrowserControl(dismissing: "Close help", action: close)
                .foregroundStyle(theme.tint)
                .padding(.trailing, 4)
                .padding(.top, 3)
        }
        .position(x: frame.midX, y: frame.midY)
        .transaction { $0.animation = nil }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape) { close() }
        .onAppear { reading = true }
    }
}

private extension EnvironmentValues {
    @Entry var activeSettingHelp: Binding<UUID?> = .constant(nil)
}

private struct SettingHelp: PreferenceKey {
    let explanation: String
    let bounds: Anchor<CGRect>

    static var defaultValue: [UUID: Self] { [:] }
    static func reduce(value: inout [UUID: Self], nextValue: () -> [UUID: Self]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

extension View {
    /// The scroll view's bottom safe area changes when the opening spring finishes.
    /// Anchor the landscape to the sheet itself so it travels with the whole presentation.
    func sheetSurface(_ theme: XenonTheme) -> some View { modifier(SheetSurface(theme: theme)) }

    /// The sheet owns the sky. A nested library list can scroll independently below its fixed selector.
    @ViewBuilder func skySheet(_ title: String?, theme: XenonTheme?, skyHeight: CGFloat = 176) -> some View {
        if let theme { modifier(SkySheet(title: title, theme: theme, skyHeight: skyHeight)) } else { self }
    }

    /// A page that draws its own sky keeps the bar, without the background or the scroll edge that would veil it.
    @ViewBuilder func barOverSky() -> some View {
        let page = toolbarBackground(.hidden, for: .navigationBar)
        if #available(iOS 26, *) { page.scrollEdgeEffectHidden(true, for: .top) } else { page }
    }

    /// Settings uses the full width unless a sheet puts its actions on the system rail.
    @ViewBuilder func settingsPage(_ title: String, usesSheetRail: Bool = false, overSky: Bool = false) -> some View {
        let page = navigationTitle(title).navigationBarTitleDisplayMode(.inline).modifier(SettingsSurface(overSky: overSky))
        if usesSheetRail { page } else { page.statusClusterInCorner() }
    }
}

/// Keep help outside the control so VoiceOver and taps can reach each action independently.
struct SettingHelpLabel: View {
    let title: String
    let explanation: String

    var isControlLabel = false

    var body: some View {
        HStack(spacing: 0) {
            Text(title).lineLimit(nil).accessibilityHidden(isControlLabel)
            SettingHelpButton(title: title, explanation: explanation)
        }
    }
}

/// Show an info button beside a label or use the disabled control beneath as the visible target.
struct SettingHelpButton: View {
    @Environment(\.browserTheme) private var theme
    @Environment(\.activeSettingHelp) private var activeHelp
    @State private var id = UUID()
    @AccessibilityFocusState(for: .voiceOver) private var focused: Bool
    var title: String?
    let explanation: String

    private func toggle() {
        activeHelp.wrappedValue = activeHelp.wrappedValue == id ? nil : id
    }

    var body: some View {
        Group {
            if let title {
                BrowserControl(title: "About \(title)", symbol: activeHelp.wrappedValue == id ? "info.circle.fill" : "info.circle",
                               action: toggle)
                    .foregroundStyle(theme.tint)
                    .accessibilityFocused($focused)
                    .onChange(of: activeHelp.wrappedValue) { previous, current in
                        if previous == id && current == nil { focused = true }
                    }
            } else {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture(perform: toggle)
                    .accessibilityHidden(true)
            }
        }
        .onDisappear { if activeHelp.wrappedValue == id { activeHelp.wrappedValue = nil } }
        .anchorPreference(key: SettingHelp.self, value: .bounds) { bounds in
            [id: SettingHelp(explanation: explanation, bounds: bounds)]
        }
    }
}

private struct SettingHelpRow: ViewModifier {
    @Environment(\.dynamicTypeSize) private var typeSize
    let label: SettingHelpLabel
    let picker: Bool

    func body(content: Content) -> some View {
        Group {
            if picker {
                // Long values can flow below the name, unlike a fixed-width switch.
                LabeledContent { content.labelsHidden() } label: { label }
            } else {
                let stacked = typeSize.isAccessibilitySize
                let layout = stacked ? AnyLayout(VStackLayout(alignment: .trailing, spacing: 8))
                                     : AnyLayout(HStackLayout(spacing: 4))
                layout {
                    label.frame(maxWidth: .infinity, alignment: .leading)
                    content.labelsHidden().fixedSize()
                }
            }
        }
        .accessibilityElement(children: .contain)
    }
}

extension View {
    func settingHelp(_ title: String, picker: Bool = false, _ explanation: String) -> some View {
        let label = SettingHelpLabel(title: title, explanation: explanation, isControlLabel: true)
        return modifier(SettingHelpRow(label: label, picker: picker))
    }
}

@MainActor
func settingToggle(_ title: String, isOn: Binding<Bool>, _ explanation: String) -> some View {
    Toggle(title, isOn: isOn).settingHelp(title, explanation)
}

/// A row of fixed choices, shared by the settings pages.
func choice(_ title: String, _ selection: Binding<String>, _ options: [String]) -> some View {
    Picker(title, selection: selection) {
        ForEach(options, id: \.self) { Text($0).tag($0) }
    }
}

/// Build the original Settings row directly inside the toolbar item. Each page owns its
/// search and focus state so presentation of the field stays in the tap's animation.
@MainActor
func settingsSearchRow<Heading: View, Actions: View>(
    _ prompt: String, query: Binding<String>, searching: Bool, focus: FocusState<Bool>.Binding,
    theme: XenonTheme, motion: Animation?, focusOnAppear: Bool = true, toggle: @escaping () -> Void,
    @ViewBuilder heading: () -> Heading, @ViewBuilder actions: () -> Actions
) -> some View {
    HStack(spacing: 8) {
        if searching {
            SheetSearchField(prompt: prompt, query: query, focus: focus, focusOnAppear: focusOnAppear)
                .transition(.scale(scale: 0.65, anchor: .trailing).combined(with: .opacity))
        } else {
            heading()
        }
        HStack(spacing: 4) {
            BrowserControl(title: searching ? "Close search" : prompt,
                           symbol: searching ? "xmark" : "magnifyingglass",
                           feedback: searching ? .silent : .automatic) {
                withAnimation(motion) {
                    toggle()
                    if searching { query.wrappedValue = "" }
                }
            }
            actions()
        }
        .padding(.horizontal, 4)
        .foregroundStyle(theme.ink)
        .floatingBrowserControl()
        .geometryGroup()
    }
}

extension View {
    func websiteSearch<Actions: View>(
        _ page: SettingsPage, query: Binding<String>, searching: Binding<Bool>, focus: FocusState<Bool>.Binding,
        @ViewBuilder actions: () -> Actions
    ) -> some View {
        modifier(WebsiteSearch(page: page, query: query, searching: searching, focus: focus, actions: actions()))
    }
}

/// The navigation bar holds trailing items still during an interactive pop. Put the entire
/// header in the destination so it follows the list on the way out and on cancellation.
private struct WebsiteSearch<Actions: View>: ViewModifier {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.browserTheme) private var theme
    @Environment(\.browserAnimation) private var motion
    @Environment(\.pageClose) private var close
    @Environment(\.isPaneRoot) private var isPaneRoot
    @Environment(\.mirrorsSheet) private var mirrorsSheet
    let page: SettingsPage
    @Binding var query: String
    @Binding var searching: Bool
    let focus: FocusState<Bool>.Binding
    let actions: Actions

    func body(content: Content) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                if !isPaneRoot || mirrorsSheet {
                    BrowserControl(dismissing: "Back", symbol: "chevron.backward") { dismiss() }
                        .foregroundStyle(theme.ink)
                        .floatingBrowserControl(in: Circle())
                }
                settingsSearchRow("Search websites", query: $query, searching: searching, focus: focus,
                                  theme: theme, motion: motion, toggle: { searching.toggle() }) {
                    let title = Text(page.title).font(.headline).lineLimit(1)
                    ViewThatFits(in: .horizontal) {
                        // Balance the two trailing actions against the single back button.
                        title.padding(.leading, 52)
                        title.minimumScaleFactor(0.7)
                    }
                    .frame(maxWidth: .infinity)
                    .foregroundStyle(theme.ink)
                    .accessibilityAddTraits(.isHeader)
                } actions: {
                    actions
                }
            }
            .frame(minHeight: 46)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            content
        }
        // Keep the stack's bar installed, as on Support. Hiding it changes the
        // preceding page's top inset during both the push and the return swipe.
        // Beside a list the bar holds Close, so the row goes below it.
        .ignoresSafeArea(.container, edges: close == nil ? .top : [])
        .barOverSky()
        .toolbar(removing: .title)
        .navigationBarBackButtonHidden()
        .background { SettingsBackSwipe().allowsHitTesting(false) }
        .holdsFold(searching || !query.isEmpty)
    }
}
