import SwiftUI
import XenonCore

extension XenonTheme {
    fileprivate func preview(markSize: CGFloat) -> some View {
        horizon(markSize: markSize)
            .background(paper)
            .overlay { headerMark(size: markSize) }
            .accessibilityHidden(true)
    }

    var swatch: some View {
        preview(markSize: 17)
            .frame(width: 31, height: 31)
            .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}

/// The same lock, selection indicator and Support destination for icons, themes and backgrounds.
struct AppearanceChoice<Preview: View>: View {
    @Environment(\.browserAnimation) private var motion
    @Environment(\.browserTheme) private var theme
    let title: String
    let selected: Bool
    let locked: Bool
    let tipTier: Int?
    var canApply = true
    var compact = false
    let choose: () -> Void
    @ViewBuilder let preview: () -> Preview

    var body: some View {
        Group {
            if locked {
                NavigationLink {
                    SupportSettings(tipTier: tipTier).settingsPage(SettingsPage.support.title)
                } label: { tile }
            } else {
                Button(action: choose) {
                    if compact {
                        preview()
                            .frame(width: 44, height: 44)
                            .overlay { if selected { Image(systemName: "checkmark").fontWeight(.bold) } }
                    } else { tile }
                }.disabled(!canApply)
            }
        }
        .buttonStyle(.plain)
        .animation(motion, value: selected)
        .accessibilityLabel(title)
        .accessibilityValue(locked ? "Locked" : "")
        .accessibilityHint(locked ? "Opens Support Xenon" : "")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var tile: some View {
        VStack(spacing: 0) {
            preview()
            HStack(spacing: 6) {
                Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(theme.ink)
                Spacer(minLength: 0)
                if locked {
                    Image(systemName: "lock.fill").font(.caption).foregroundStyle(.secondary)
                } else if selected {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.tint)
                }
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 41)
            .padding(.vertical, 2)
        }
        .background(theme.panel)
        .clipShape(RoundedRectangle(cornerRadius: 17))
        .overlay {
            RoundedRectangle(cornerRadius: 17)
                .strokeBorder(selected ? theme.tint : theme.ink.opacity(0.09), lineWidth: selected ? 2 : 0.6)
        }
        .contentShape(Rectangle())
    }
}

/// Reach the same private override from Browser Theme and Private Browsing.
struct PrivateThemeLink: View {
    var showsChevron = false
    @Environment(\.regularCollection) private var regular
    @AppStorage(XenonTheme.Collection.privateKey) private var selection: XenonTheme.Collection?
    @Environment(\.privateBrowserTheme) private var palette
    @Environment(\.supportStore) private var store

    var body: some View {
        NavigationLink {
            if store.active {
                ThemeSettings(selection: $selection, matching: regular.privateVariant, privateBrowsing: true)
            } else {
                SupportSettings().settingsPage(SettingsPage.support.title)
            }
        } label: {
            HStack {
                palette.swatch
                Text(SettingsPage.Control.privateTheme).foregroundStyle(.primary)
                Spacer(minLength: 6)
                if store.active {
                    Text(selection.flatMap { store.offers($0) ? $0.rawValue : nil } ?? "Match Browser")
                        .foregroundStyle(.secondary)
                    if showsChevron {
                        DisclosureChevron()
                    }
                } else {
                    Image(systemName: "lock.fill").foregroundStyle(.secondary)
                }
            }
            .contentShape(Rectangle())
        }
        .accessibilityIdentifier(SettingsPage.Control.privateTheme)
        .accessibilityValue(store.active ? palette.collection.rawValue : "Locked")
        .accessibilityHint(store.active ? "Choose a theme for private tabs" : "Opens Support Xenon")
    }
}

struct ThemeSettings: View {
    @AppStorage(XenonTheme.Collection.holidaysKey) private var automaticHolidays = true
    @AppStorage(XenonTheme.Collection.christmasKey) private var christmas = true
    @AppStorage(Snowfall.Amount.key) private var snowfall = Snowfall.Amount.medium
    @AppStorage(Snowfall.Amount.settlesKey) private var settles = true
    @AppStorage(Snowfall.Amount.movementKey) private var movement = true
    @AppStorage(SleighRide.key) private var sleigh = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.christmasWeek) private var christmasWeek
    @Environment(\.regularCollection) private var regular
    @Binding var selection: XenonTheme.Collection?
    var matching: XenonTheme?
    var privateBrowsing = false
    var pickingForProfile = false
    @Environment(\.browserTheme) private var theme
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.supportStore) private var store

    // Holiday and private settings write through to the current window.
    // A profile draft must only change its own regular theme selection.
    private var showsBrowserOptions: Bool { matching == nil && !pickingForProfile }

    private var selected: XenonTheme.Collection? {
        if privateBrowsing, let selection, !store.offers(selection) { return nil }
        return selection?.available(in: store)
    }

    var body: some View {
        if privateBrowsing, let matching {
            let palette = store.privatePalette(matching: matching.collection, selection: selection)
            gallery(palette)
                .settingsPage(SettingsPage.Control.privateTheme)
                .browserPalette(palette)
        } else {
            gallery(theme)
        }
    }

    private var snowSettings: some View {
        Form {
            Section(SettingsPage.Control.snowfall) {
                Picker(SettingsPage.Control.snowfall, selection: $snowfall) {
                    ForEach(Snowfall.Amount.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
            Section {
                Toggle("Let Snow Settle", isOn: $settles)
                Toggle("Move Snow with Device", isOn: $movement)
            } footer: {
                if reduceMotion {
                    Text("Reduce Motion keeps the scene still.")
                }
            }
            .disabled(snowfall == .off)
            Section {
                Toggle("Occasional Sleigh Rides", isOn: $sleigh)
            }
        }
        .settingsPage(SettingsPage.Control.snowfall)
    }

    private func holidayOptions(_ palette: XenonTheme) -> some View {
        VStack(spacing: 10) {
            Toggle(SettingsPage.Control.automaticHolidayThemes, isOn: $automaticHolidays)
                .frame(minHeight: 44)
            Divider()
            Toggle(isOn: $christmas) {
                HStack {
                    XenonTheme.christmas.swatch
                    VStack(alignment: .leading) {
                        Text(SettingsPage.Control.christmas)
                        Text("December 19–25").font(.subheadline).foregroundStyle(.secondary)
                    }
                }
            }
            .frame(minHeight: 44)
            .accessibilityIdentifier(SettingsPage.Control.christmas)
            .disabled(!automaticHolidays)
            Divider()
            NavigationLink {
                snowSettings
            } label: {
                HStack {
                    XenonTheme.glyph("snowflake", color: palette.primary, styled: true)
                    Text(SettingsPage.Control.snowfall)
                    Spacer(minLength: 4)
                    Text(snowfall.rawValue).foregroundStyle(.secondary)
                    DisclosureChevron()
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier(SettingsPage.Control.snowfall)
            .accessibilityValue(snowfall.rawValue)
        }
        .padding(12)
        .xenonPanel(radius: 17)
    }

    private func gallery(_ palette: XenonTheme) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if showsBrowserOptions {
                    if christmasWeek { holidayOptions(palette) }
                    PrivateThemeLink(showsChevron: true)
                        .buttonStyle(.plain)
                        .padding(12)
                        .xenonPanel(radius: 17)
                }
                if let matching {
                    Button {
                        selection = nil
                    } label: {
                        HStack {
                            matching.swatch
                            Text(privateBrowsing ? "Match Browser Theme" : "Match Theme")
                            Spacer()
                            if selected == nil { Image(systemName: "checkmark").foregroundStyle(.tint) }
                        }
                        .padding(12)
                        .xenonPanel(radius: 17)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected == nil ? .isSelected : [])
                }
                if showsBrowserOptions, regular == .christmas {
                    Text("Usual Theme").font(.headline).accessibilityAddTraits(.isHeader)
                }
                choices(tips: false)
                Text("One-Time Tip").font(.headline).accessibilityAddTraits(.isHeader)
                choices(tips: true)
            }
            .padding(16)
        }
        .task { await store.loadTipIcons() }
    }

    private func choices(tips: Bool) -> some View {
        let available = store.availableThemes
        let items = XenonTheme.Collection.permanent.filter {
            store.shows($0.requirement) && ($0.requirement == .qualifyingTip) == tips
        }
        let columns = [GridItem(.adaptive(minimum: textSize.isAccessibilitySize ? 270 : 144), spacing: 12)]
        return LazyVGrid(columns: columns, spacing: 12) {
            ForEach(items, id: \.self) { item in
                let locked = !available.contains(item)
                let tier = store.tipIcon(for: item)?.minimumTipTier
                AppearanceChoice(title: item.rawValue, selected: selected == item,
                                 locked: locked, tipTier: tier, choose: {
                    guard store.offers(item), !privateBrowsing || store.active else { return }
                    selection = item
                }) {
                    (privateBrowsing ? item.privateVariant : item.palette).preview(markSize: 48).frame(height: 91)
                }
            }
        }
    }
}

/// A nil background follows the browser theme. An explicit choice survives theme changes.
struct StartPageSettings: View {
    @Environment(\.supportStore) private var store
    /// The stack showing this page. Background is pushed as a value on it: see the row below.
    @Binding var path: NavigationPath
    var showsSky = false
    @Environment(\.browserTheme) private var theme
    @AppStorage(XenonTheme.Collection.groundKey) private var ground: XenonTheme.Collection?
    @AppStorage(StartSection.key) private var stored = StartSection.standard
    @AppStorage(StartSection.glowKey) private var glow = true
    @AppStorage(StartSection.smallHeaderKey) private var smallHeader = false

    var body: some View {
        ShownItemsEditor(shown: StartSection.named(stored), rest: "More Sections", styled: true,
                         save: { stored = $0 }) {
            Section {
                // A link is disabled while the sections above it are in edit mode, so a button pushes the page.
                // A presentation flag over a stack with a path left SwiftUI requeuing the push on every update on
                // a loaded iPad, so the main thread never went idle on Background (XEN-264). Push a value instead.
                Button { path.append(StartPageBackground()) } label: {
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
                    Label("Reset Start Page", systemImage: "arrow.counterclockwise")
                }
                .disabled(stored == StartSection.standard && glow && !smallHeader && ground == nil)
            }
        }
        .skySheet(SettingsPage.startPage.title, theme: showsSky ? theme : nil, skyHeight: 129)
        .navigationDestination(for: StartPageBackground.self) { _ in
            ThemeSettings(selection: $ground, matching: theme)
                .settingsPage(SettingsPage.Control.background)
        }
    }
}

private struct StartPageBackground: Hashable {}

/// The start page's own sheet. Each presentation starts its stack, and the path Background is pushed on, afresh.
struct StartPageSheet: View {
    let done: () -> Void
    @State private var path = NavigationPath()

    var body: some View {
        NavigationStack(path: $path) {
            StartPageSettings(path: $path, showsSky: true)
                .settingsPage(SettingsPage.startPage.title, overSky: true)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        BrowserControl(dismissing: "Done", symbol: "checkmark") { done() }
                    }
                }
        }
    }
}

extension AppIconCatalog {
    /// The app icon catalog bundled from `XenonApp/Resources/AppIcons.json`.
    static let bundled = Bundle.main.decodeJSON(Self.self, resource: "AppIcons", fallback: Self(categories: [
        AppIconCategory(id: "default", title: "Default", icons: [
            AppIconEntry(id: "AppIcon", title: "Xenon", primary: true),
        ]),
    ]))

    private static let resource = AsyncResource<Self>()
    private static let loading = resource.loadDetached { bundled }

    /// The bundled catalog, read once off the main actor and shared by every caller.
    static func loadBundled() async -> Self {
        await loading.value
        return resource.current ?? bundled
    }
}

struct AppIconSettings: View {
    @Environment(\.supportStore) private var store
    @State private var catalog = AppIconCatalog(categories: [])
    @State private var selectedID: String?
    @State private var errorMessage: String?

    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
        let available = Set(store.availableIcons(in: catalog).icons.map(\.id))
        let free = AppIconCategory(id: "included", title: "Included", icons: catalog.available().icons)
        let sections = [free] + catalog.nonEmptyCategories.filter {
            $0.requirement != nil && store.shows($0.requirement)
        }
        let columns = [GridItem(.adaptive(minimum: textSize.isAccessibilitySize ? 230 : 105), spacing: 10)]
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                ForEach(sections) { category in
                    Text(category.title).font(.headline).accessibilityAddTraits(.isHeader)
                    LazyVGrid(columns: columns, spacing: 10) {
                        ForEach(category.icons) { icon in
                            AppearanceChoice(title: icon.title, selected: selectedID == icon.id,
                                             locked: !available.contains(icon.id), tipTier: icon.minimumTipTier,
                                             canApply: UIApplication.shared.supportsAlternateIcons,
                                             choose: { choose(icon) }) {
                                Image(icon.previewAsset)
                                    .resizable().scaledToFit().frame(width: 64, height: 64)
                                    .padding(.top, 13)
                                    .accessibilityHidden(true)
                            }
                        }
                    }
                }
                if let errorMessage { Text(errorMessage).foregroundStyle(.red) }
            }
            .padding(16)
        }
        .task {
            catalog = await AppIconCatalog.loadBundled()
            syncSelection()
        }
        .onChange(of: store.iconName) { syncSelection() }
    }

    private func syncSelection() {
        selectedID = catalog.selectedIcon(for: store.installedIconName)?.id
    }

    private func choose(_ icon: AppIconEntry) {
        guard selectedID != icon.id else { return }
        errorMessage = nil
        Task {
            do {
                try await store.choose(icon, from: catalog)
                syncSelection()
            } catch {
                errorMessage = error.localizedDescription
                syncSelection()
            }
        }
    }
}
