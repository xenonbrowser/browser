import SwiftUI
import XenonCore

/// A nil background follows the browser theme. An explicit choice survives theme changes.
struct StartPageSettings: View {
    @Environment(\.supportStore) private var store
    /// The stack showing this page. Background is pushed as a value on it: see the row below.
    @Binding var path: [SettingsRoute]
    var showsSky = false
    @Environment(\.browserTheme) private var theme
    @AppStorage(XenonTheme.Collection.groundKey) private var ground: XenonTheme.Collection?
    @AppStorage(StartSection.key) private var stored = StartSection.standard
    @AppStorage(StartSection.glowKey) private var glow = true
    @AppStorage(StartSection.smallHeaderKey) private var smallHeader = false
    @AppStorage(BrowserRootView.startPageAfterKey) private var startPageAfter = 0

    var body: some View {
        ShownItemsEditor(shown: StartSection.named(stored), rest: "More Sections", styled: true,
                         save: { stored = $0 }) {
            Section {
                Picker(SettingsPage.Control.openStartPageAfter, selection: $startPageAfter) {
                    Text("Never").tag(0)
                    ForEach([5, 10, 15, 30], id: \.self) { Text("\($0) Minutes").tag($0) }
                }
                .settingHelp(SettingsPage.Control.openStartPageAfter, picker: true,
                             "When you return after this long away from a website, Xenon opens a new tab. Your previous page stays in its tab.")
            }
            Section {
                // A link is disabled while the sections above it are in edit mode, so a button pushes the page.
                // A presentation flag over a stack with a path left SwiftUI requeuing the push on every update on
                // a loaded iPad, so the main thread never went idle on Background (XEN-264). Push a value instead.
                Button { path.append(.subpage(.init(id: SettingsPage.Control.background) { AnyView(StartPageBackground()) })) } label: {
                    HStack {
                        Label { Text(SettingsPage.Control.background) } icon: { theme.background(ground, support: store).swatch }
                        Spacer()
                        Text(ground?.available(in: store).rawValue ?? "Match Theme").foregroundStyle(.secondary)
                        DisclosureChevron()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier(SettingsPage.Control.background)
                Toggle(isOn: $glow) {
                    Label { Text(SettingsPage.Control.artwork) } icon: { XenonTheme.glyph("photo", color: theme.secondary, styled: true) }
                }
                Toggle(isOn: $smallHeader) {
                    Label { Text(SettingsPage.Control.smallHeader) } icon: {
                        XenonTheme.glyph("arrow.down.right.and.arrow.up.left", color: theme.secondary, styled: true)
                    }
                }
            }
            Section {
                Button {
                    stored = StartSection.standard
                    glow = true
                    smallHeader = false
                    ground = nil
                } label: {
                    Label(SettingsPage.Control.resetStartPage, systemImage: "arrow.counterclockwise")
                }
                .disabled(stored == StartSection.standard && glow && !smallHeader && ground == nil)
            }
        }
        .skySheet(SettingsPage.startPage.title, theme: showsSky ? theme : nil, skyHeight: 129)
    }
}

private struct StartPageBackground: View {
    @Environment(\.browserTheme) private var theme
    @AppStorage(XenonTheme.Collection.groundKey) private var ground: XenonTheme.Collection?

    var body: some View {
        ThemeSettings(selection: $ground, matching: theme)
            .settingsPage(SettingsPage.Control.background)
    }
}

/// The start page's own sheet. Each presentation starts its stack, and the path Background is pushed on, afresh.
struct StartPageSheet: View {
    let done: () -> Void
    @State private var path: [SettingsRoute] = []

    var body: some View {
        NavigationStack(path: $path) {
            StartPageSettings(path: $path, showsSky: true)
                .settingsPage(SettingsPage.startPage.title, overSky: true)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        BrowserControl(dismissing: "Done", symbol: "checkmark") { done() }
                    }
                }
                .navigationDestination(for: SettingsRoute.self) { route in
                    if case .subpage(let page) = route { page.content() }
                }
        }
        .sheetDetents()
    }
}
