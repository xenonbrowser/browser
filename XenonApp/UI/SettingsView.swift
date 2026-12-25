import AVFoundation
import StoreKit
import SwiftUI
import Translation
import UniformTypeIdentifiers
import UserNotifications
import WebKit
import XenonCore

/// Xenon's settings, a sheet over the page.
struct SettingsView: View {
    // The window presents Settings. The selected workspace handles actions
    // after dismissal, without keeping a reference to the previous store.
    @MainActor @Observable
    final class Presentation {
        enum Action { case showPage, releaseNotes, feedback }
        var isPresented = false
        var fromPrivate = false
        var tabID: UUID?
        var page: SettingsPage?
        var window = BrowserWindow(size: .zero, folds: false)
        var action: Action?
    }

    @EnvironmentObject private var browser: BrowserStore
    @Environment(\.dismiss) private var dismiss
    @AppStorage(SettingsView.appearanceKey) private var appearance = SettingsView.appearances[0]
    @Environment(\.christmasWeek) private var christmasWeek
    @Environment(\.regularCollection) private var regular
    @AppStorage(XenonTheme.Collection.themeKey) private var collection = XenonTheme.Collection.standard
    @Environment(\.browserTheme) private var theme
    @AppStorage(BrowserHaptics.Strength.key) private var strength = BrowserHaptics.Strength.standard
    @State private var query = ""
    @State private var searching = false
    @FocusState private var searchFocused: Bool
    @State private var pageWidth: CGFloat?
    @Environment(\.browserAnimation) private var motion
    @State private var path: NavigationPath
    let onShowPage: () -> Void
    let onShowReleaseNotes: () -> Void
    let reports: FeedbackReports?
    var onSendFeedback: (() -> Void)?

    init(page: SettingsPage? = nil, onShowPage: @escaping () -> Void,
         onShowReleaseNotes: @escaping () -> Void,
         reports: FeedbackReports? = nil, onSendFeedback: (() -> Void)? = nil) {
        _path = State(initialValue: NavigationPath(page.map { [$0] } ?? []))
        self.onShowPage = onShowPage
        self.onShowReleaseNotes = onShowReleaseNotes
        self.reports = reports
        self.onSendFeedback = onSendFeedback
    }

    static let appearanceKey = "xenon.appearance.theme"
    static let appearances = ["Automatic", "Light", "Dark"]
    private static let defaultBrowserTitle = "Default Browser"

    @State private var catalog = AppIconCatalog(categories: [])
    private var appIcon: AppIconEntry? {
        catalog.selectedIcon(for: SupportStore.shared.iconName ?? UIApplication.shared.alternateIconName)
    }

    var body: some View {
        NavigationStack(path: $path) {
            Form {
                if query.trimmingCharacters(in: .whitespaces).isEmpty {
                    Section("Personalization") {
                        pages(.browserTheme)
                        appearancePicker
                        pages(.appIcon, .startPage, .toolbars, .haptics, .notifications, .profiles)
                    }
                    Section("Browsing") {
                        pages(.search, .privacy, .privateBrowsing, .websiteSettings, .openLinks)
                        defaultBrowser
                    }
                    Section("Library") { libraryPages }
                    Section("Xenon") {
                        pages(.features, .support)
                        pages(.feedback, .about)
                    }
                } else {
                    defaultBrowser
                    results
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { pageWidth = $0 }
            .skySheet(nil, theme: theme)
            .settingsPage("Settings", overSky: true)
            // Every page in this stack keeps the bar.
            // Showing or hiding it lays the arriving page out again after the slide.
            .barOverSky()
            .toolbar { header }
            .navigationDestination(for: SettingsPage.self) { page in
                destination(page).settingsPage(page.title)
            }
            .task {
                catalog = await AppIconCatalog.loadBundled()
            }
        }
    }

    // Keep the field and controls in one row so opening search never adds another inset.
    private var header: some ToolbarContent {
        ToolbarItem(placement: .principal) {
            HStack(spacing: 8) {
                if searching {
                    SheetSearchField(prompt: "Search Settings", query: $query, focus: $searchFocused)
                        .transition(.scale(scale: 0.65, anchor: .trailing).combined(with: .opacity))
                } else {
                    theme.sheetHeading("Settings")
                        .layoutPriority(-1)
                    Spacer(minLength: 0)
                }
                HStack(spacing: 4) {
                    BrowserControl(title: searching ? "Close search" : "Search Settings",
                                   symbol: searching ? "xmark" : "magnifyingglass",
                                   feedback: searching ? .silent : .automatic) {
                        withAnimation(motion) {
                            searching.toggle()
                            if !searching { query = "" }
                        }
                    }
                    BrowserControl(dismissing: "Done", symbol: "checkmark") { dismiss() }
                }
                .padding(.horizontal, 4)
                .foregroundStyle(theme.ink)
                .floatingBrowserControl()
                .geometryGroup()
            }
            // Before iOS 26 the bar sizes this item to its ideal width, so give it the page's.
            .frame(width: pageWidth.map { max(0, $0 - 32) })
        }
        .ownBackground()
    }

    private var appearancePicker: some View {
        Picker(selection: $appearance) {
            ForEach(Self.appearances, id: \.self) { Text($0).tag($0) }
        } label: {
            rowLabel("Appearance", symbol: "circle.lefthalf.filled")
        }
    }

    private var libraryPages: some View {
        pages(.bookmarks, .readingList, .history, .downloads, .tabGroups, .importExport)
    }

    /// A settings row's title beside its tinted icon tile, as the page rows show it.
    private func rowLabel(_ title: String, symbol: String) -> some View {
        Label { Text(title) } icon: { XenonTheme.glyph(symbol, color: theme.primary, styled: true) }
    }

    @ViewBuilder private var defaultBrowser: some View {
        if showsDefaultBrowser {
            Button(action: browser.openDefaultApps) {
                HStack {
                    rowLabel(Self.defaultBrowserTitle, symbol: "globe")
                    Spacer()
                    if browser.defaultBrowser.status == true {
                        Image(systemName: "checkmark").accessibilityLabel("Xenon is the default")
                    }
                    Image(systemName: "arrow.up.right").foregroundStyle(.secondary).accessibilityHidden(true)
                }
            }
            .help("Open Default Apps")
        }
    }

    @ViewBuilder private func icon(_ page: SettingsPage) -> some View {
        if page == .browserTheme {
            regular.palette.swatch
        } else if page == .appIcon {
            Image(appIcon?.previewAsset ?? "AppIconPreview")
                .resizable().scaledToFit().frame(width: 31, height: 31).accessibilityHidden(true)
        } else {
            let tint: Color = switch page {
            case .support: .pink
            case .search, .readingList, .tabGroups, .features: theme.tertiary
            case .startPage, .privacy, .websiteSettings, .history, .importExport: theme.secondary
            default: theme.primary
            }
            XenonTheme.glyph(page.symbol, color: tint, styled: true)
        }
    }

    private var showsDefaultBrowser: Bool {
        browser.defaultBrowser.eligible && SettingsPage.matcher(for: query)(Self.defaultBrowserTitle)
    }

    /// The controls a search names, each a way to the page that holds it.
    @ViewBuilder private var results: some View {
        let matches = SettingsPage.search(query, hasHighlights: !browser.profile.replayHighlights.isEmpty,
                                          christmasWeek: christmasWeek, following: reports?.visible == true)
        if matches.isEmpty && !showsDefaultBrowser {
            ContentUnavailableView {
                EmptyScene(symbol: "magnifyingglass")
                Text("No matching settings").font(.title2.bold()).foregroundStyle(theme.ink)
            }
        } else {
            ForEach(matches) { match in
                NavigationLink(value: match.page) {
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(match.control).font(.body.weight(.medium)).foregroundStyle(theme.ink)
                            Text(match.page.location).font(.subheadline).foregroundStyle(theme.ink.opacity(0.74))
                        }
                    } icon: {
                        icon(match.page)
                    }
                }
                .accessibilityLabel(match.control + ", in " + match.page.location)
            }
        }
    }

    private func currentValue(for page: SettingsPage) -> String? {
        switch page {
        case .browserTheme: regular.rawValue
        case .appIcon: appIcon?.title ?? "Xenon"
        case .search: browser.preferences.searchEngine.displayName
        default: nil
        }
    }

    private func pages(_ pages: SettingsPage...) -> some View {
        ForEach(pages) { page in
            NavigationLink(value: page) {
                HStack {
                    Label { Text(page.title) } icon: { icon(page) }
                    if let value = currentValue(for: page) {
                        Spacer()
                        Text(value)
                            .foregroundStyle(.secondary).lineLimit(1)
                    }
                    if page == .support, SupportStore.shared.active {
                        Spacer()
                        Text("Supporter").font(.caption.bold()).foregroundStyle(.tint)
                    }
                }
            }
            .accessibilityIdentifier(page.title)
        }
    }

    /// Dismisses Settings and opens the full-screen feedback composer, from a row styled like the page rows.
    private func sendFeedback(_ open: @escaping () -> Void) -> some View {
        Button(action: browser.haptics.action(.automatic, perform: open)) {
            HStack {
                rowLabel(SettingsPage.sendFeedback, symbol: ToolbarButton.feedback.symbol)
                    .foregroundStyle(theme.ink)
                Spacer()
                Image(systemName: "chevron.forward")
                    .font(.footnote.weight(.semibold)).foregroundStyle(.tertiary).accessibilityHidden(true)
            }
        }
        .accessibilityIdentifier(SettingsPage.sendFeedback)
    }

    /// The page itself, the same whether the list or a search leads to it.
    @ViewBuilder private func destination(_ page: SettingsPage) -> some View {
        switch page {
        case .search:
            SearchSettings { url in
                browser.newTab(url: url)
                onShowPage()
            }
        case .profiles: ProfileSettings()
        case .privacy: PrivacySettings()
        case .privateBrowsing: PrivateBrowsingSettings()
        case .bookmarks: library(.bookmarks)
        case .readingList: library(.reading)
        case .history: library(.history)
        case .downloads: DownloadsList()
        case .tabGroups: TabGroupSettings()
        case .importExport: ImportExportSettings()
        case .browserTheme:
            ThemeSettings(selection: Binding(get: { collection }, set: { ($0 ?? .standard).apply(in: browser.profile.defaults) }))
        case .appIcon: AppIconSettings()
        case .startPage: StartPageSettings(path: $path)
        case .toolbars: ToolbarSettings()
        case .haptics:
            Form {
                Section {
                    Picker("Haptic Strength", selection: $strength) {
                        ForEach(BrowserHaptics.Strength.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    .accessibilityIdentifier("Haptic Strength")
                    Button("Try Haptics", systemImage: page.symbol) { browser.haptics.play(.tap) }
                        .disabled(strength == .off)
                }
            }
        case .notifications: NotificationSettings()
        case .websiteSettings: WebsiteSettings()
        case .openLinks: OpenLinksSettings()
        case .features: FeatureSettings()
        case .support: SupportSettings()
        case .feedback:
            Form {
                if let onSendFeedback {
                    Section { sendFeedback(onSendFeedback) }
                }
                if let reports, reports.visible {
                    Section {
                        NavigationLink {
                            MyReportsView(reports: reports)
                        } label: {
                            ReportStatusPanel(content: .summary(reports.active.map { reports.status(of: $0)?.stage ?? .accepted }))
                                .padding(.vertical, 5)
                        }
                        .accessibilityIdentifier("My Reports")
                    }
                    Section {
                        settingToggle("Always Follow Reports", isOn: Binding(get: { reports.always }, set: { enabled in
                            Task { await reports.setAlways(enabled) }
                        }), "Keep future messages and status on this device. Turning this off keeps reports you already follow.")
                        .disabled(!reports.loaded || !reports.canEnroll)
                        if reports.preferenceSaveFailed {
                            Text("Couldn’t save Always Follow Reports. Try again.").foregroundStyle(.red)
                        } else if !reports.loaded && reports.unavailable {
                            Text("Unlock this device to access reports.")
                        } else if !reports.canEnroll {
                            Text("Following new reports is unavailable. You can still view or forget saved reports.")
                        }
                        pages(.reportNotifications)
                    }
                }
            }
            .task { await reports?.load() }
        case .reportNotifications:
            Form { Section { SystemAlertToggle(reports: true, showChoices: true) } }
        case .about:
            AboutSettings(showNotes: onShowReleaseNotes)
        }
    }

    private var libraryTab: BrowserTab? {
        guard let tab = browser.selectedTab, !browser.isLocked(tab) else { return nil }
        return tab
    }

    private func library(_ kind: BrowserSheet) -> some View {
        LibraryList(kind: kind, tab: libraryTab, finish: onShowPage) { url in
            browser.openLink(url, in: libraryTab, prefersBundled: true)
            onShowPage()
        }
    }
}

extension XenonTheme {
    @ViewBuilder static func glyph(_ symbol: String, color: Color, styled: Bool) -> some View {
        if styled {
            Image(systemName: symbol)
                .font(.system(size: 17, weight: .medium)).imageScale(.medium).foregroundStyle(.white)
                .frame(width: 31, height: 31)
                .background(color.gradient, in: RoundedRectangle(cornerRadius: 8))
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
}

/// A single style for every Form in the Settings stack, including links pushed from another form.
private struct SettingsFormStyle: FormStyle {
    let theme: XenonTheme

    func makeBody(configuration: Configuration) -> some View {
        List {
            configuration.content
                .listRowBackground(theme.panel)
                .listRowSeparatorTint(theme.ink.opacity(0.14))
        }
        .listStyle(.insetGrouped)
        .listSectionSpacing(22)
        .headerProminence(.increased)
        .environment(\.defaultMinListRowHeight, 50)
        .scrollContentBackground(.hidden)
    }
}

/// Apply the same surface to pushed pages and standalone sheets, using the presenting pane’s palette.
private struct SettingsSurface: ViewModifier {
    let overSky: Bool
    @Environment(\.browserTheme) private var theme

    @State private var activeHelp: UUID?
    @Environment(\.browserAnimation) private var motion

    func body(content: Content) -> some View {
        content
            .formStyle(SettingsFormStyle(theme: theme))
            .scrollContentBackground(.hidden)
            .background { if !overSky { theme.settingsCanvas } }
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
            .animation(motion == nil ? nil : .easeOut(duration: 0.14), value: activeHelp)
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
    @Environment(\.browserAnimation) private var motion
    @State private var measured: CGSize?

    var body: some View {
        let placement = BrowserLayout.infoPopover(in: size, button: button, avoiding: targets, height: measured?.height ?? 50)
        let frame = placement.frame
        let anchor = CGPoint(x: button.midX - frame.minX, y: button.midY - frame.minY)
        let ready = measured.map { abs($0.width - frame.width) < 1 } ?? false
        BrowserPopover(width: frame.width, anchor: anchor, vertical: placement.vertical, palette: theme) {
            Text(help.explanation)
                .font(.callout)
                .lineLimit(nil)
                .multilineTextAlignment(.leading)
                .foregroundStyle(theme.ink)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, 16)
                .padding(.trailing, 48)
                .padding(.vertical, 10)
                .frame(minHeight: 50)
                .onGeometryChange(for: CGSize.self) { CGSize(width: $0.size.width, height: ceil($0.size.height)) } action: {
                    measured = $0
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
        // Measurement and placement happen invisibly. Only opacity animates.
        .transaction { $0.animation = nil }
        .opacity(ready ? 1 : 0)
        .animation(motion == nil ? nil : .easeOut(duration: 0.14), value: ready)
        .accessibilityAction(.escape) { close() }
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
    func sheetSurface(_ theme: XenonTheme) -> some View {
        presentationBackground { theme.surfaceCanvas }
    }

    /// The sheet owns the sky. A nested library list can scroll independently below its fixed selector.
    @ViewBuilder func skySheet(_ title: String?, theme: XenonTheme?, skyHeight: CGFloat = 176) -> some View {
        if let theme {
            self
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
                    Color.clear
                        .overlay(alignment: .top) {
                            theme.horizon(live: true).frame(height: skyHeight)
                                .overlay(alignment: .top) {
                                    LinearGradient(colors: [theme.secondary.opacity(0.42), .clear], startPoint: .top, endPoint: .bottom)
                                        .frame(height: skyHeight / 2)
                                }
                        }
                        .ignoresSafeArea()
                }
                .toolbar {
                    if let title {
                        ToolbarItem(placement: .principal) { Color.clear.frame(width: 1, height: 1) }
                        ToolbarItem(placement: .topBarLeading) { theme.sheetHeading(title).fixedSize() }
                            .ownBackground()
                    }
                }
        } else {
            self
        }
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
    @Environment(\.browserTheme) private var theme
    @Environment(\.activeSettingHelp) private var activeHelp
    @State private var id = UUID()
    let title: String
    let explanation: String

    var isControlLabel = false

    var body: some View {
        HStack(spacing: 0) {
            Text(title).lineLimit(nil).accessibilityHidden(isControlLabel)
            button
                // Use the Form's existing row padding for the 44-point target.
                .padding(.vertical, isControlLabel ? -10 : 0)
        }
    }

    private var button: some View {
        BrowserControl(title: "About \(title)", symbol: activeHelp.wrappedValue == id ? "info.circle.fill" : "info.circle") {
            activeHelp.wrappedValue = activeHelp.wrappedValue == id ? nil : id
        }
        .foregroundStyle(theme.tint)
        .onDisappear { if activeHelp.wrappedValue == id { activeHelp.wrappedValue = nil } }
        .anchorPreference(key: SettingHelp.self, value: .bounds) { bounds in
            [id: SettingHelp(explanation: explanation, bounds: bounds)]
        }
    }
}

extension View {
    func settingHelp(_ title: String, picker: Bool = false, _ explanation: String) -> some View {
        let label = SettingHelpLabel(title: title, explanation: explanation, isControlLabel: true)
        return Group {
            if picker {
                // Long values can flow below the name, unlike a fixed-width switch.
                LabeledContent { self.labelsHidden() } label: { label }
            } else {
                HStack(spacing: 0) {
                    label
                    Spacer(minLength: 4)
                    self.labelsHidden().fixedSize()
                }
            }
        }
        .accessibilityElement(children: .contain)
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

func enginePicker(_ preferences: Binding<BrowserPreferences>) -> some View {
    Picker("Search Engine", selection: preferences.searchEngine) {
        // A badge keeps each row the button it is for VoiceOver.
        ForEach(preferences.wrappedValue.searchEngines) { engine in
            Text(engine.displayName).badge(engine == .recommended ? Text("Recommended") : nil).tag(engine)
        }
    }
}

private struct SearchSettings: View {
    @EnvironmentObject private var browser: BrowserStore
    @AppStorage(ToolbarOptions.suggestionsKey) private var suggestions = true
    @AppStorage(ToolbarOptions.pastSearchesKey) private var pastSearches = true
    @AppStorage(ToolbarOptions.openTabsKey) private var openTabs = true
    @AppStorage(ToolbarOptions.fillInKey) private var fillIn = true
    @AppStorage(ToolbarOptions.startPageKey) private var startPage = false
    @AppStorage(ToolbarOptions.standardKeyboardKey) private var standardKeyboard = false
    @State private var sessionLink = ""
    @State private var linkRejected = false
    @State private var editing: SearchEngineEditor.Subject?
    @Environment(\.browserTheme) private var theme
    @Environment(\.browserAnimation) private var motion
    /// Opens one of Kagi's own pages in a new tab and closes settings.
    let open: (URL) -> Void

    var body: some View {
        Form {
            engines
            if browser.preferences.searchEngine == .kagi { kagi }
            Section {
                let engine = browser.preferences.searchEngine
                settingToggle("Search Suggestions", isOn: $suggestions, engine.suggestionsTemplate == nil
                    ? "\(engine.displayName) has no suggestion address, so Xenon sends it nothing until you press Go."
                    : "Sends what you type to \(engine.displayName) for suggestions before you press Go. Private tabs never send it.")
            }
            Section("Address Field") {
                settingToggle("Past Searches", isOn: $pastSearches,
                    "Suggests earlier searches as you type. Turning this off hides suggestions but keeps saving searches in regular tabs.")
                Toggle("Open Tabs", isOn: $openTabs)
                Toggle("Fill In Addresses", isOn: $fillIn)
                Toggle("Show Start Page When Tapped", isOn: $startPage)
                settingToggle("Standard Keyboard", isOn: $standardKeyboard,
                    "Uses the regular keyboard in the address field. Web shortcuts such as the period key may move.")
            }
        }
        .animation(motion, value: browser.preferences.customSearchEngines)
        .sheet(item: $editing) { SearchEngineEditor(subject: $0).browserPalette(theme) }
    }
}

private extension SearchSettings {
    /// Rows rather than an inline picker, whose options cannot hold an edit button or be swiped away.
    var engines: some View {
        Section {
            ForEach(SearchEngine.builtIn, content: row)
            ForEach(browser.preferences.customSearchEngines) { engine in
                HStack(spacing: 8) {
                    row(engine)
                    BrowserControl(title: "Edit " + engine.displayName, symbol: "pencil") {
                        editing = .init(engine: engine)
                    }
                }
            }
            .onDelete {
                browser.preferences.customSearchEngines.remove(atOffsets: $0)
                browser.haptics.play(.discard)
            }
        } header: {
            HStack {
                Text("Search Engine")
                Spacer()
                BrowserControl(title: "Add search engine", symbol: "plus") { editing = .init() }
                    .foregroundStyle(theme.tint)
            }
        }
    }

    func row(_ engine: SearchEngine) -> some View {
        let selected = engine == browser.preferences.searchEngine
        return Button(action: browser.haptics.action { browser.preferences.searchEngine = engine }) {
            HStack {
                Text(engine.displayName).foregroundStyle(theme.ink)
                Spacer(minLength: 8)
                if engine == .recommended { Text("Recommended").foregroundStyle(.secondary) }
                if selected { Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(theme.tint) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(engine.displayName)
        .accessibilityValue(engine == .recommended ? "Recommended" : "")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    /// Kagi's account pages and the Session Link that signs private tabs in.
    @ViewBuilder var kagi: some View {
        Section {
            if browser.kagiToken == nil {
                HStack {
                    SecureField("Paste Your Session Link", text: $sessionLink)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onSubmit { save(sessionLink) }
                        .accessibilityLabel("Session Link")
                    PasteButton(payloadType: String.self) { save($0.first ?? "") }
                        .labelStyle(.iconOnly)
                        .buttonBorderShape(.capsule)
                        .accessibilityLabel("Paste Session Link")
                }
                Button("Copy Session Link from Kagi", systemImage: "link") { open(Kagi.account) }
            } else {
                LabeledContent {
                    BrowserControl(title: "Remove Session Link", symbol: "trash", feedback: .silent) { Task { await browser.setKagiSession(nil) } }
                } label: {
                    Label("Session Link Saved", systemImage: "checkmark.seal")
                }
            }
        } header: {
            SettingHelpLabel(title: "Kagi in Private Tabs",
                             explanation: "A Session Link signs private tabs in to your account. Xenon stores it in this device’s keychain. Signing out on Kagi ends the link.")
        } footer: {
            if linkRejected {
                Text("That is not a Kagi Session Link. Copy it from Kagi's account settings.").foregroundStyle(.red)
            }
        }
        Section {
            Button("Sign In to Kagi", systemImage: "person.crop.circle") { open(Kagi.signIn) }
            Button("Kagi Settings", systemImage: "slider.horizontal.3") { open(Kagi.settings) }
        } header: {
            SettingHelpLabel(title: "Kagi Account and Bangs",
                             explanation: "Xenon opens the bangs it knows, such as \(BangShortcut.inText("w")), without asking Kagi. All other bangs go to Kagi, including ones you made there.")
        }
    }

    func save(_ pasted: String) {
        Task { linkRejected = await !browser.setKagiSession(pasted) }
        sessionLink = ""
    }
}

/// Adds a search engine by its address, or changes one the user added.
private struct SearchEngineEditor: View {
    struct Subject: Identifiable {
        let id = UUID()
        var engine: SearchEngine?
    }

    @EnvironmentObject private var browser: BrowserStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.browserAnimation) private var motion
    private let original: SearchEngine?
    @State private var name: String
    @State private var search: String
    @State private var suggestions: String
    /// Problems show once saving has found them, not while an address is still being typed.
    @State private var checked = false

    init(subject: Subject) {
        original = subject.engine
        _name = State(initialValue: subject.engine?.displayName ?? "")
        _search = State(initialValue: subject.engine?.searchTemplate ?? "")
        _suggestions = State(initialValue: subject.engine?.suggestionsTemplate ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Name") {
                    TextField("Name", text: $name).submitLabel(.done).onSubmit(save)
                    if checked, isBlank(name) { problem("Enter a name.") }
                }
                Section {
                    address("Search Address", prompt: "https://example.com/search?q=%s", $search)
                    if checked, !SearchEngine.accepts(search) { problem("Enter a web address with %s where the search goes.") }
                } header: {
                    SettingHelpLabel(title: "Search Address",
                                     explanation: "Search for a word on the site, copy the address and put %s in place of the word.")
                }
                Section {
                    address("Suggestion Address", prompt: "Optional", $suggestions)
                    if checked, !isBlank(suggestions), !SearchEngine.accepts(suggestions, for: .suggestions) {
                        problem("Enter an https:// address with %s where the text goes.")
                    }
                } header: {
                    SettingHelpLabel(title: "Suggestion Address",
                                     explanation: "Receives what you type in regular tabs and answers with OpenSearch suggestions. Put %s where the text goes. Leave this empty to send nothing until you press Go.")
                }
            }
            .animation(motion, value: checked)
            .settingsPage(original == nil ? "New Search Engine" : "Edit Search Engine")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    BrowserControl(dismissing: "Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    BrowserControl(title: "Save search engine", symbol: "checkmark", feedback: .actionOwned, action: save)
                }
            }
        }
    }

    private func isBlank(_ text: String) -> Bool { text.allSatisfy(\.isWhitespace) }

    private func problem(_ text: String) -> some View { Text(text).foregroundStyle(.red) }

    private func address(_ title: String, prompt: String, _ text: Binding<String>) -> some View {
        TextField(title, text: text, prompt: Text(verbatim: prompt), axis: .vertical)
            // VoiceOver would otherwise name the field by its prompt.
            .accessibilityLabel(title)
            .keyboardType(.URL)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
    }

    private func save() {
        guard let engine = SearchEngine(id: original?.id, name: name, searchTemplate: search, suggestionsTemplate: suggestions) else {
            checked = true
            return
        }
        if let place = browser.preferences.customSearchEngines.firstIndex(where: { $0.id == engine.id }) {
            browser.preferences.customSearchEngines[place] = engine
        } else {
            browser.preferences.searchEngine = engine
        }
        browser.haptics.play(.tap)
        dismiss()
    }
}

func blockerToggle(_ level: Binding<ShieldLevel>) -> some View {
    Toggle("Block Ads and Trackers", isOn: Binding {
        level.wrappedValue != .off
    } set: { level.wrappedValue = $0 ? .standard : .off })
}

struct CookiePopupToggle: View {
    @EnvironmentObject private var browser: BrowserStore
    @AppStorage(BrowserTab.cookiePopupsKey) private var enabled = BrowserTab.cookiePopupsDefault
    var showsHelp = false

    var body: some View {
        let title = "Answer Cookie Popups"
        let explanation = "Xenon declines optional cookies on supported sites."
        Group {
            if showsHelp {
                settingToggle(title, isOn: $enabled, explanation)
            } else {
                Toggle(isOn: $enabled) {
                    Text(title)
                    Text(explanation)
                }
                .accessibilityIdentifier(title)
            }
        }
        .onChange(of: enabled) { browser.refreshPrivacy() }
    }
}

private struct PrivacySettings: View {
    @EnvironmentObject private var browser: BrowserStore
    @State private var confirmsClear = false
    @State private var isClearing = false

    var body: some View {
        Form {
            Section {
                blockerToggle($browser.preferences.privacy.shieldLevel)
                PrivacyControls.globalControl($browser.preferences.privacy.sendGlobalPrivacyControl)
                PrivacyControls.trackingToggle($browser.preferences.privacy.stripTrackingParameters, showsHelp: true)
                CookiePopupToggle(showsHelp: true)
                NavigationLink("Filter Lists") {
                    Form {
                        PrivacyControls()
                        FilterListSections(lists: browser.filterLists)
                        if let error = browser.privacyError { Text(error).foregroundStyle(.red) }
                    }
                    .settingsPage("Filter Lists")
                }
            }
            Section {
                NavigationLink("Unrecorded Sites") {
                    UnrecordedSitesSettings().settingsPage("Unrecorded Sites")
                }
                PrivateLockToggle(.history)
                NavigationLink("Website Data") { WebsiteDataSettings().settingsPage("Website Data") }
                Button("Clear History and Website Data", role: .destructive) { confirmsClear = true }
                    .disabled(isClearing)
            }
        }
        .confirmationDialog("Clear history, cookies, caches, and website storage?", isPresented: $confirmsClear,
                            titleVisibility: .visible) {
            Button("Clear History and Website Data", role: .destructive) {
                isClearing = true
                Task {
                    await browser.clearHistoryAndWebsiteData()
                    isClearing = false
                }
            }
        }
    }
}

private struct FilterListSections: View {
    @EnvironmentObject private var browser: BrowserStore
    @ObservedObject var lists: FilterLists

    var body: some View {
        ForEach(FilterLists.Source.Group.allCases, id: \.self) { group in
            Section(group.rawValue) {
                ForEach(lists.sources.filter { $0.group == group }) { source in
                    Toggle(isOn: Binding {
                        lists.isEnabled(source)
                    } set: { enabled in
                        Task { await browser.setFilter(source, enabled: enabled) }
                    }) {
                        Text(source.name)
                        if lists.pending.contains(source.id) {
                            Text("Updating…")
                        } else if lists.failed.contains(source.id) {
                            Text("Update failed. Switch off and on to retry.")
                        } else if let edition = lists.edition(for: source) {
                            Text("Version \(edition.version)\nUpdated \(edition.updated.formatted(date: .abbreviated, time: .shortened))")
                        } else {
                            Text(lists.isEnabled(source) ? "Preparing…" : "Not downloaded")
                        }
                    }
                }
            }
            .disabled(!group.allowed(by: browser.preferences.privacy))
        }
    }
}

struct PrivateLockToggle: View {
    enum Kind { case privateTabs, unrecordedSites, history }
    @EnvironmentObject private var browser: BrowserStore
    @AppStorage private var locks: Bool
    private let kind: Kind

    init(_ kind: Kind = .privateTabs) {
        self.kind = kind
        let key = switch kind {
        case .privateTabs: BrowserStore.privateLockKey
        case .unrecordedSites: BrowserStore.unrecordedSitesLockKey
        case .history: BrowserStore.historyLockKey
        }
        _locks = AppStorage(wrappedValue: false, key)
    }

    var body: some View {
        let title = switch kind {
        case .privateTabs: "Lock Private Tabs with "
        case .unrecordedSites: "Lock with "
        case .history: "Lock History with "
        }
        Toggle(title + PrivateLock.method.name, isOn: Binding { locks } set: { on in
            Task {
                switch kind {
                case .privateTabs: await browser.setPrivateLock(on)
                case .unrecordedSites: await browser.setUnrecordedSitesLock(on)
                case .history: await browser.setHistoryLock(on)
                }
            }
        })
    }
}

private struct UnrecordedSitesSettings: View {
    @EnvironmentObject private var browser: BrowserStore
    @State private var address = ""

    private var candidate: String? {
        guard let result = BrowserAddressResolver(savedLink: true).resolveDetailed(address), result.kind == .direct,
              let host = result.url.host, !host.isEmpty, !browser.isManuallyUnrecorded(result.url) else { return nil }
        return host
    }

    private func add() {
        guard let candidate else { return }
        browser.addUnrecordedSite(candidate)
        address = ""
    }

    var body: some View {
        if browser.unrecordedSitesLocked {
            PrivateLock(title: "Unrecorded Sites Are Locked", unlock: browser.unlockUnrecordedSites)
                .onAppear { address = "" }
        } else {
            Form {
                Section {
                    HStack {
                        TextField("Website address", text: $address)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .submitLabel(.done)
                            .onSubmit(add)
                        BrowserControl(title: "Add website", symbol: "plus", feedback: .actionOwned, action: add)
                            .frame(width: 44, height: 44)
                            .disabled(candidate == nil)
                    }
                    let sites = browser.unrecordedSites.sorted()
                    ForEach(sites, id: \.self) { host in
                        Text(host).privacySensitive()
                    }
                    .onDelete { indices in
                        for index in indices { Task { await browser.removeUnrecordedSite(sites[index]) } }
                    }
                } header: {
                    SettingHelpLabel(title: "Excluded Websites",
                                     explanation: "These sites and their subdomains stay out of History and Recently Closed. Adding a site removes earlier visits, too.")
                }
                Section {
                    Toggle("Automatically Exclude Adult Sites", isOn: Binding { browser.excludeAdultSites } set: {
                        browser.setExcludeAdultSites($0)
                    })
                    .settingHelp("Automatically Exclude Adult Sites",
                                 "Checks addresses on this device against the OISD list. Matching sites stay out of History and Recently Closed. The list can miss sites.")
                }
                Section {
                    PrivateLockToggle(.unrecordedSites)
                }
            }
        }
    }
}

private struct PrivateBrowsingSettings: View {
    @EnvironmentObject private var browser: BrowserStore
    @AppStorage(BrowserStore.privateBlockingKey) private var blocks = true
    @AppStorage(BrowserTab.privateDarkPagesKey) private var darkPages = false

    var body: some View {
        Form {
            Section { PrivateThemeLink() }
            Section {
                Toggle("Always Open Private Tabs", isOn: Binding { browser.alwaysOpenPrivateTabs } set: {
                    browser.setAlwaysOpenPrivateTabs($0)
                })
                .settingHelp("Always Open Private Tabs",
                             "Links from other apps, widgets, Shortcuts and bookmarks open in private tabs. These visits won’t appear in History.")
                Toggle("Show Favorites in Private Search", isOn: Binding { browser.showsFavoritesInPrivate } set: {
                    browser.setShowsFavoritesInPrivate($0)
                })
            }
            Section {
                Toggle("Block Ads and Trackers", isOn: $blocks)
                settingToggle("Dark Pages", isOn: $darkPages,
                    "Turns bright pages dark in private tabs even in Light Mode. Turn this off to follow Website Settings.")
            }
            Section {
                PrivateLockToggle()
                    .settingHelp("Lock Private Tabs with " + PrivateLock.method.name,
                                 "Requires authentication to reopen existing private tabs when you return. You can still start a new private search.")
            }
        }
        .onChange(of: blocks) { browser.refreshPrivacy() }
    }
}

/// What sites have stored on this device, removable site by site.
private struct WebsiteDataSettings: View {
    @EnvironmentObject private var browser: BrowserStore
    @State private var records: [WKWebsiteDataRecord] = []
    @State private var loaded = false
    var body: some View {
        Form {
            ForEach(records, id: \.displayName) { record in
                LabeledContent(record.displayName, value: record.dataTypes.count == 1 ? "1 kind" : "\(record.dataTypes.count) kinds")
            }
            .onDelete { offsets in
                let removed = offsets.map { records[$0] }
                records.remove(atOffsets: offsets)
                Task { await browser.clearWebsiteData(for: removed) }
            }
        }
        .overlay {
            if loaded, records.isEmpty {
                ContentUnavailableView {
                    EmptyScene(symbol: "externaldrive.fill")
                    Text("No website data")
                } description: {
                    Text("Sites have stored nothing on this device.")
                }
            }
        }
        .task {
            records = await browser.websiteData().sorted { $0.displayName < $1.displayName }
            loaded = true
        }
    }
}

private struct ImportExportSettings: View {
    @EnvironmentObject private var browser: BrowserStore
    @State private var importing = false
    @State private var exporting = false
    @State private var document: BookmarksDocument?
    @State private var transfer: Task<Void, Never>?
    @State private var result: String?

    var body: some View {
        Form {
            Section {
                Button("Import Bookmarks") { importing = true }
                Button("Export Bookmarks") {
                    transfer = Task {
                        defer { transfer = nil }
                        let snapshot = await browser.exportBookmarks()
                        guard !Task.isCancelled else { return }
                        document = BookmarksDocument(data: snapshot.data, count: snapshot.count)
                        exporting = true
                    }
                }.disabled(browser.bookmarks.isEmpty && browser.folders.isEmpty)
            } footer: {
                if let result { Text(result) }
            }
            .disabled(transfer != nil)
            if let transfer {
                BrowserControl(dismissing: "Cancel transfer", symbol: "xmark.circle") { transfer.cancel() }
            }
        }
        .onDisappear { transfer?.cancel() }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.html]) { picked in
            transfer = Task {
                defer { transfer = nil }
                do {
                    let found = try await BookmarkFile.load(picked.get())
                    let added = try await browser.importBookmarks(found.pages, folders: found.folders)
                    result = "Added \(added) of \(found.pages.count) bookmarks. The rest were already saved."
                } catch {
                    if !Task.isCancelled, (error as? CocoaError)?.code != .userCancelled {
                        result = "That file could not be read."
                    }
                }
            }
        }
        .fileExporter(isPresented: $exporting, document: document,
                      contentType: .html, defaultFilename: "Xenon Bookmarks") { saved in
            defer { document = nil }
            switch saved {
            case .success: result = "Exported \(document?.count ?? 0) bookmarks."
            case .failure(let error):
                if (error as? CocoaError)?.code != .userCancelled { result = "That file could not be saved." }
            }
        }
    }
}

private struct BookmarksDocument: FileDocument {
    static let readableContentTypes = [UTType.html]
    let data: Data
    let count: Int

    init(data: Data, count: Int) {
        self.data = data
        self.count = count
    }

    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
        count = 0
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

private struct TabGroupSettings: View {
    @EnvironmentObject private var browser: BrowserStore
    @State private var edit = GroupEdit()

    var body: some View {
        Form {
            ForEach(browser.groups) { group in
                let count = browser.tabs(inGroup: group.id).count
                HStack {
                    LabeledContent(group.name, value: count == 1 ? "1 Tab" : "\(count) Tabs")
                    Menu("Group options for \(group.name)", systemImage: "ellipsis") {
                        GroupActions(group: group, edit: $edit)
                    }
                    .labelStyle(.iconOnly)
                    .help("Group options")
                }
            }
            .onMove { [groups = browser.groups] indices, destination in
                guard let index = indices.first else { return }
                browser.moveGroup(groups[index].id, by: destination - index - (destination > index ? 1 : 0))
            }
            .onDelete { [groups = browser.groups] offsets in
                if let index = offsets.first { edit.deleting = groups[index] }
            }
        }
        .modifier(GroupDialogs(edit: $edit))
        .overlay {
            if browser.groups.isEmpty {
                ContentUnavailableView {
                    EmptyScene(symbol: "square.on.square.fill")
                    Text("No tab groups")
                } description: {
                    Text("Make one from the menu in the tab overview.")
                }
            }
        }
    }
}

struct ToolbarHidingPicker: View {
    let layout: ToolbarLayout
    private var layouts = LayoutPreferences()

    var body: some View {
        let selection = layouts.hiding(layout)
        choice("Hide Toolbars", selection, ToolbarHiding.allCases.map(\.rawValue))
            .accessibilityValue(selection.wrappedValue)
    }
}

struct TabLayoutPicker: View {
    @AppStorage(ToolbarOptions.tabLayoutKey) private var tabLayout = ToolbarOptions.tabLayouts[0]

    var body: some View {
        choice("Tab Layout", $tabLayout, ToolbarOptions.tabLayouts)
            .accessibilityIdentifier("Tab Layout")
            .accessibilityValue(tabLayout)
    }
}

@MainActor
extension HiddenToolbarPreferences {
    var picker: some View {
        choice("Hidden Toolbars", Binding { style.rawValue } set: { stored = $0 },
               HiddenToolbars.allCases.map(\.rawValue))
            .accessibilityIdentifier("Hidden Toolbars")
            .accessibilityValue(style.rawValue)
    }

    @ViewBuilder func dimensions(haptics: BrowserHaptics) -> some View {
        if style == .edgeTab {
            dimension("Edge Tab Width", Binding { size.width } set: { width = $0 },
                      in: HiddenToolbars.widths, haptics: haptics)
            dimension("Edge Tab Height", Binding { size.height } set: { height = $0 },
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

private struct ToolbarSettings: View {
    @EnvironmentObject private var browser: BrowserStore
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
                               layout: layout, style: layouts.style(on: window.display(sampling: layout)),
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
                NavigationLink("Toolbar Buttons") {
                    ToolbarButtonSettings().settingsPage("Toolbar Buttons")
                }
                NavigationLink("More Toolbar Buttons") {
                    ToolbarButtonSettings(editingOverflow: true).settingsPage("More Toolbar Buttons")
                }
                NavigationLink("Contextual Buttons") {
                    ContextualButtonSettings().settingsPage("Contextual Buttons")
                }
                choice("Toolbar Position", position, ["Left", "Right", "Bottom"])
                NavigationLink("Page Menu") {
                    PageMenuSettings().settingsPage("Page Menu")
                }
            }
            Section {
                Picker("Layout", selection: Binding { layout } set: { picked = $0 }) {
                    ForEach(ToolbarLayout.allCases) { Text($0.title(folds: window.folds)).tag($0) }
                }
                .pickerStyle(.segmented)
                choice("Address", layouts.address(layout), AddressPosition.choices)
                if !compact, UIDevice.current.userInterfaceIdiom == .pad {
                    settingToggle("Hide Status Bar", isOn: $hidesStatusBar,
                                  "Moves a top address up into the status bar’s row. The time, Wi-Fi and battery stay hidden while the address is at the top.")
                        .disabled(!layouts.addressAtTop(layout))
                }
                ToolbarHidingPicker(layout: layout)
                if canHide {
                    recall.picker
                        .settingHelp("Hidden Toolbars", picker: true,
                                     "Tap the edge tab or address pill to bring the controls back. A larger edge tab is easier to hit but covers more of the page.")
                    recall.dimensions(haptics: browser.haptics)
                }
                Toggle("Move Buttons Clear of Camera", isOn: layouts.clearsCamera(layout))
                    .settingHelp("Move Buttons Clear of Camera",
                                 "Keeps buttons at the top of a website below the status icons. You can change this for one site in Website Settings.")
                if !compact {
                    Toggle("Address Beside Buttons", isOn: $beside).disabled(!atBottom)
                }
            } header: {
                LabeledContent("Layout", value: "\(window.layout.title(folds: window.folds)) in use")
            }
            Section {
                choice("Show Tabs Opens", $tabsOpen, ToolbarOptions.tabsOpen)
                TabLayoutPicker()
            }
        }
    }
}

/// The toolbars as a window of the layout shows them, laid out by the rule the browser uses: where the address
/// and the buttons stand, in what order, with or without the handle, and which chosen buttons do not fit.
private struct ToolbarPreview: View {
    @EnvironmentObject private var browser: BrowserStore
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
private struct ShownItemsEditor<Item: ShownItem, More: View>: View {
    @Environment(\.browserTheme) private var theme
    let shown: [Item]
    /// The title over the items left to add.
    let rest: String
    var styled = false
    var choices = Array(Item.allCases)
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
                    row(item)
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
                                save(unlimited ? Item.store(shown + [item]) : Item.insert(item, at: shown.count, into: shown))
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
            ? ToolbarButton.overflow(ToolbarButton.allCases, excluding: order.pinned)
            : ToolbarButton.allCases.filter { $0 != .feedback && !order.more.contains($0) }

        let used = order.pinned.reduce(0) { $0 + $1.weight }
        ShownItemsEditor(shown: shown, rest: "More Buttons", choices: choices,
                         unlimited: editingOverflow, canAdd: order.canPin,
                         usage: editingOverflow ? nil : "\(used) of \(order.capacity)", save: { updated in
            toolbarButtons.order = editingOverflow
                ? order.replacingMore(updated)
                : order.replacingToolbar(updated)
        }) {
            Section {
                if editingOverflow {
                    Button("Reset More Toolbar Buttons") {
                        toolbarButtons.order = ToolbarButton.Order(order.toolbarValue)
                    }
                    .disabled(order.more.isEmpty)
                } else {
                    Button("Reset Toolbar Buttons") {
                        toolbarButtons.resetToolbar()
                    }
                    .disabled(order.toolbarValue == toolbarButtons.standard)
                }
            }
        }
    }
}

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
private struct PrivateThemeLink: View {
    var showsChevron = false
    @Environment(\.regularCollection) private var regular
    @AppStorage(XenonTheme.Collection.privateKey) private var selection: XenonTheme.Collection?
    @Environment(\.privateBrowserTheme) private var palette
    private let store = SupportStore.shared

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
                Text("Private Theme").foregroundStyle(.primary)
                Spacer(minLength: 6)
                if store.active {
                    Text(selection.flatMap { store.offers($0) ? $0.rawValue : nil } ?? "Match Browser")
                        .foregroundStyle(.secondary)
                    if showsChevron {
                        Image(systemName: "chevron.forward").font(.footnote.weight(.semibold))
                            .foregroundStyle(.tertiary).accessibilityHidden(true)
                    }
                } else {
                    Image(systemName: "lock.fill").foregroundStyle(.secondary)
                }
            }
            .contentShape(Rectangle())
        }
        .accessibilityIdentifier("Private Theme")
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
    private let store = SupportStore.shared

    // Holiday and private settings write through to the current window.
    // A profile draft must only change its own regular theme selection.
    private var showsBrowserOptions: Bool { matching == nil && !pickingForProfile }

    private var selected: XenonTheme.Collection? {
        if privateBrowsing, let selection, !store.offers(selection) { return nil }
        return selection?.available
    }

    var body: some View {
        if privateBrowsing, let matching {
            let palette = store.privatePalette(matching: matching.collection, selection: selection)
            gallery(palette)
                .settingsPage("Private Theme")
                .browserPalette(palette)
        } else {
            gallery(theme)
        }
    }

    private var snowSettings: some View {
        Form {
            Section("Snowfall") {
                Picker("Snowfall", selection: $snowfall) {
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
        .settingsPage("Snowfall")
    }

    private func holidayOptions(_ palette: XenonTheme) -> some View {
        VStack(spacing: 10) {
            Toggle("Automatic Holiday Themes", isOn: $automaticHolidays)
                .frame(minHeight: 44)
            Divider()
            Toggle(isOn: $christmas) {
                HStack {
                    XenonTheme.christmas.swatch
                    VStack(alignment: .leading) {
                        Text("Christmas")
                        Text("December 19–25").font(.subheadline).foregroundStyle(.secondary)
                    }
                }
            }
            .frame(minHeight: 44)
            .accessibilityIdentifier("Christmas")
            .disabled(!automaticHolidays)
            Divider()
            NavigationLink {
                snowSettings
            } label: {
                HStack {
                    XenonTheme.glyph("snowflake", color: palette.primary, styled: true)
                    Text("Snowfall")
                    Spacer(minLength: 4)
                    Text(snowfall.rawValue).foregroundStyle(.secondary)
                    Image(systemName: "chevron.forward").font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary).accessibilityHidden(true)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("Snowfall")
            .accessibilityValue(snowfall.rawValue)
        }
        .padding(12)
        .background(palette.panel, in: RoundedRectangle(cornerRadius: 17))
    }

    private func gallery(_ palette: XenonTheme) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if showsBrowserOptions {
                    if christmasWeek { holidayOptions(palette) }
                    PrivateThemeLink(showsChevron: true)
                        .buttonStyle(.plain)
                        .padding(12)
                        .background(palette.panel, in: RoundedRectangle(cornerRadius: 17))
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
                        .background(palette.panel, in: RoundedRectangle(cornerRadius: 17))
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
    /// The stack showing this page. Background is pushed as a value on it: see the row below.
    @Binding var path: NavigationPath
    var showsSky = false
    @Environment(\.browserTheme) private var theme
    @AppStorage(XenonTheme.Collection.groundKey) private var ground: XenonTheme.Collection?
    @AppStorage(StartSection.key) private var stored = StartSection.standard
    @AppStorage(StartSection.glowKey) private var glow = true

    var body: some View {
        ShownItemsEditor(shown: StartSection.named(stored), rest: "More Sections", styled: true,
                         save: { stored = $0 }) {
            Section {
                // A link is disabled while the sections above it are in edit mode, so a button pushes the page.
                // A presentation flag over a stack with a path left SwiftUI requeuing the push on every update on
                // a loaded iPad, so the main thread never went idle on Background (XEN-264). Push a value instead.
                Button { path.append(StartPageBackground()) } label: {
                    HStack {
                        Label { Text("Background") } icon: { theme.background(ground).swatch }
                        Spacer()
                        Text(ground?.available.rawValue ?? "Match Theme").foregroundStyle(.secondary)
                        Image(systemName: "chevron.forward").font(.footnote.weight(.semibold))
                            .foregroundStyle(.tertiary).accessibilityHidden(true)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("Background")
                Toggle(isOn: $glow) {
                    Label { Text("Artwork") } icon: { XenonTheme.glyph("photo", color: theme.secondary, styled: true) }
                }
            }
            Section {
                Button {
                    stored = StartSection.standard
                    glow = true
                    ground = nil
                } label: {
                    Label("Reset Start Page", systemImage: "arrow.counterclockwise")
                }
                .disabled(stored == StartSection.standard && glow && ground == nil)
            }
        }
        .skySheet("Start Page", theme: showsSky ? theme : nil, skyHeight: 129)
        .navigationDestination(for: StartPageBackground.self) { _ in
            ThemeSettings(selection: $ground, matching: theme)
                .settingsPage("Background")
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
                .settingsPage("Start Page", overSky: true)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        BrowserControl(dismissing: "Done", symbol: "checkmark") { done() }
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

/// Settings and What’s New edit the same duration.
struct BannerDurationPicker: View {
    @AppStorage(NoticeKind.durationKey) private var seconds = NoticeKind.defaultSeconds

    var body: some View {
        Picker(NoticeKind.durationTitle, selection: $seconds) {
            Self.options
        }
        .accessibilityIdentifier(NoticeKind.durationTitle)
        .accessibilityValue("\(seconds) seconds")
    }

    static var options: some View {
        ForEach(NoticeKind.durations, id: \.self) { Text("\($0) seconds").tag($0) }
    }
}

private struct NotificationSettings: View {
    var body: some View {
        Form {
            Section {
                BannerDurationPicker()
                    .settingHelp(NoticeKind.durationTitle, picker: true,
                                 "Banners set to Default use this duration. Keep leaves a banner on screen until you dismiss it or its task ends.")
            }
            Section("Browsing") {
                rows(.undoClose, .popUps, .loadCutShort, .reader, .appLinkFailure, .unexpectedClose)
            }
            Section("Library") {
                rows(.bookmarkSaved, .bookmarkRemoved, .favoriteAdded, .favoriteRemoved,
                     .readingAdded, .readingRemoved, .changesSaved, .visitRemoved)
            }
            Section("Translation") {
                rows(.translating, .translated, .translationFailed)
            }
            Section {
                rows(.downloading, .downloadComplete, .downloadFailed)
            } header: {
                Text("Downloads")
            }
            Section {
                SystemAlertToggle(reports: false)
            } header: {
                Text("System Notifications")
            }
        }
    }

    private func rows(_ kinds: NoticeKind...) -> some View {
        ForEach(kinds) { NotificationRow(kind: $0) }
    }
}

struct NotificationRow: View {
    let kind: NoticeKind
    @AppStorage private var enabled: Bool
    @AppStorage private var seconds: Int
    @Environment(\.dynamicTypeSize) private var typeSize

    init(kind: NoticeKind) {
        self.kind = kind
        _enabled = AppStorage(wrappedValue: true, kind.key)
        _seconds = AppStorage(wrappedValue: kind.initialDuration, kind.durationKey)
    }

    var body: some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading))
                                                  : AnyLayout(HStackLayout())
        layout {
            Text(kind.title).accessibilityHidden(true)
            if !typeSize.isAccessibilitySize { Spacer(minLength: 0) }
            HStack {
                if enabled {
                    Picker("\(kind.title) duration", selection: $seconds) {
                        Text("Default").tag(0)
                        BannerDurationPicker.options
                        Text("Keep").tag(-1)
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .fixedSize()
                }
                Toggle(kind.title, isOn: $enabled)
                    .labelsHidden()
                    .accessibilityIdentifier(kind.title)
            }
        }
    }
}

/// iOS grants one permission to Xenon. Each use still needs its own choice.
struct SystemAlertToggle: View {
    @Environment(\.browserTheme) private var theme
    let reports: Bool
    @AppStorage(ReportNotice.issue.key, store: .standard) private var issue = ReportNotice.issue.defaultEnabled
    @AppStorage(ReportNotice.started.key, store: .standard) private var started = ReportNotice.started.defaultEnabled
    @AppStorage(ReportNotice.closed.key, store: .standard) private var closed = ReportNotice.closed.defaultEnabled
    @AppStorage(ReportNotice.available.key, store: .standard) private var available = ReportNotice.available.defaultEnabled
    @AppStorage(ReportNotice.pushKey, store: .standard) private var push = true
    @State private var restricted = false
    // Banners or sounds switched off for Xenon in iOS Settings.
    @State private var quiet = false
    var showChoices = false
    @AppStorage(NoticeKind.systemDownload.key) private var downloads: Bool?
    // Report subscriptions belong to the device. The rest of the scene uses
    // profile defaults, which can change underneath a presented Settings page.
    @AppStorage(NoticeKind.reportAlertsKey, store: .standard) private var reportAlerts: Bool?
    @AppStorage(NoticeKind.reportAlertsFirstKey, store: .standard) private var reportsFirst = false
    @AppStorage(NoticeKind.reportAlertsKey) private var legacyChoice: Bool?
    @AppStorage(NoticeKind.reportAlertsFirstKey) private var legacyFirst = false
    @Environment(\.scenePhase) private var scene
    @Environment(\.openURL) private var openURL
    @State private var status: UNAuthorizationStatus?
    @State private var requesting = false

    private var enabled: Bool {
        get { reports ? (reportAlerts ?? legacyChoice ?? false) : (downloads ?? !reportsFirst) }
        nonmutating set {
            if reports { reportAlerts = newValue } else { downloads = newValue }
        }
    }

    var body: some View {
        let title = reports ? "Report Notifications" : NoticeKind.systemDownload.title
        settingToggle(title, isOn: Binding {
            !restricted && enabled && (status == .authorized || (reports && (status == nil || status == .provisional)))
        } set: { on in
            // Remember the explicit request before the system dialog or app
            // switch. A later return from Settings must not require another tap.
            enabled = on
            if reports { Task { await FeedbackConfiguration.shared.syncPush() } }
            guard on, status != .authorized || restricted else { return }
            if status == .notDetermined {
                requesting = true
                if reports { reportsFirst = true }
                Task {
                    let center = UNUserNotificationCenter.current()
                    _ = try? await center.requestAuthorization(options: [.alert, .sound])
                    await readPermission()
                    requesting = false
                    if reports { await FeedbackConfiguration.shared.syncPush() }
                }
            } else if let url = URL(string: UIApplication.openNotificationSettingsURLString) {
                openURL(url)
            }
        }, reports
            ? "See when an issue is created, work starts, a fix is in an update or a report is closed. Your message and website stay private. Choose updates in Settings → Feedback → Notifications."
            : "Lets iOS notify you about downloads outside Xenon. This needs notification permission and is separate from in-app banners.")
        // iOS owns the choice once it's off there. The row below opens it.
        .disabled(status == nil || requesting || (reports && (status == .denied || restricted)))
        .task(id: scene) {
            guard scene == .active else { return }
            if reports, reportAlerts == nil, let legacyChoice { reportAlerts = legacyChoice }
            if legacyFirst && !reportsFirst { reportsFirst = true }
            await readPermission()
        }
        if reports && (status == .denied || restricted || (quiet && enabled)) {
            Button {
                if let url = URL(string: UIApplication.openNotificationSettingsURLString) { openURL(url) }
            } label: {
                HStack {
                    Label(restricted ? "Notifications are restricted on this device."
                          : status == .denied ? "Notifications are off in iOS." : "Banners or sounds are off for Xenon in iOS.",
                          systemImage: "bell.slash")
                        .font(.subheadline)
                    Spacer(minLength: 8)
                    Image(systemName: "arrow.up.forward").font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
                }
            }
            .foregroundStyle(theme.ink)
            .accessibilityHint("Opens Notification Settings")
        }
        if reports && showChoices {
            Toggle(ReportNotice.issue.title, isOn: $issue)
            Toggle(ReportNotice.started.title, isOn: $started)
            Toggle(ReportNotice.available.title, isOn: $available)
            Toggle(ReportNotice.closed.title, isOn: $closed)
            Toggle("Background Push", isOn: Binding { push && enabled } set: { push = $0 })
                .disabled(FeedbackConfiguration.shared.relay == nil || !enabled || restricted || status != .authorized)
                .settingHelp("Background Push", "Lets updates reach you while Xenon is in the background. A separate service stores this device’s Apple push token to prompt checks, without report details. Turning this off requests removal. Registrations expire after 30 days without renewal. iOS may skip checks. My Reports works without push.")
                .onChange(of: push) { Task { await FeedbackConfiguration.shared.syncPush() } }
            if FeedbackConfiguration.shared.relay == nil {
                Text("Background push is unavailable in this build.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private func readPermission() async {
        let settings = reports ? await FeedbackConfiguration.notificationSettings()
            : await UNUserNotificationCenter.current().notificationSettings()
        status = settings.authorizationStatus
        restricted = reports && status == .authorized && !FeedbackConfiguration.allowsAlerts(settings)
        // Only switches iOS shows. An install that never asked for sound has none to turn on.
        quiet = reports && (status == .provisional ||
            (status == .authorized && (settings.alertSetting == .disabled || settings.soundSetting == .disabled)))
    }
}

private struct WebsiteSettings: View {
    @AppStorage(BrowserTab.popUpBannersKey) private var popUpBanners = true
    @EnvironmentObject private var browser: BrowserStore
    @Environment(\.browserWindow) private var window
    @AppStorage(BrowserTab.darkPagesKey) private var darkPages = BrowserTab.darkPagesDefault
    private var layouts = LayoutPreferences()
    @AppStorage(BrowserWebView.bounceKey) private var bounces = true

    var body: some View {
        Form {
            Section {
                choice("Dark Pages", $darkPages, BrowserTab.darkPagesChoices)
                    .settingHelp("Dark Pages", picker: true,
                                 "Match System darkens bright pages in Dark Mode. On keeps them dark even in Light Mode. Some colors may look different.")
            }
            Section {
                ForEach(ToolbarLayout.allCases) {
                    PageZoomPicker(title: $0.title(folds: window.folds), selection: Binding(layouts.zoom($0)))
                }
            } header: {
                Text("Page Zoom")
            }
            Section {
                settingToggle("Scroll Bounce", isOn: $bounces,
                    "Lets a page stretch and spring back when you scroll past its top or bottom.")
            }
            Section {
                Toggle(SettingsPage.popUpBannerTitle, isOn: $popUpBanners)
                    .settingHelp(SettingsPage.popUpBannerTitle,
                                 "Turning this off hides the banner. Xenon still blocks pop-ups. Tap the connection icon in the address bar to see them.")
            }
            if !browser.siteSettings.isEmpty {
                Section {
                    ForEach(browser.siteSettings.keys.sorted(), id: \.self) { host in
                        LabeledContent(host, value: browser.siteSettings[host]?.userSummary ?? "")
                    }
                    .onDelete { offsets in
                        offsets.map { browser.siteSettings.keys.sorted()[$0] }.forEach(browser.forgetSite)
                    }
                } header: {
                    Text("Websites")
                }
            }
        }
    }
}

private extension AVSpeechSynthesisVoice {
    var readingLabel: String {
        let qualityName = quality == .premium ? "Premium" : "Enhanced"
        let region = Locale.current.localizedString(forIdentifier: language) ?? language
        let label = name.localizedCaseInsensitiveContains(qualityName) ? name : "\(name) (\(qualityName))"
        return "\(label) · \(region)"
    }
}

private struct FeatureSettings: View {
    @EnvironmentObject private var browser: BrowserStore
    @AppStorage(BrowserWebView.linkPreviewsKey) private var linkPreviews = true
    @AppStorage(BrowserTab.previewSettingKey) private var tabPreviews = true
    @AppStorage(BrowserRootView.startPageAfterKey) private var startPageAfter = 0
    @AppStorage(BrowserTab.translateIntoKey) private var translateInto = ""
    @State private var languages: [String] = []

    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject private var speech = SpokenArticle.shared
    @AppStorage(AVSpeechSynthesisVoice.readingVoiceKey) private var readingVoice = ""
    @State private var catalog: AVSpeechSynthesisVoice.ReadingVoices?
    @State private var revision = 0

    private var missingVoice: Bool {
        !readingVoice.isEmpty && readingVoice != AVSpeechSynthesisVoice.systemVoice &&
            catalog?.installed.contains { $0.identifier == readingVoice } != true
    }

    /// Automatic and System Voice need no voice list, and System Voice previews without one. A cold device can take
    /// seconds to list its voices, so only a stored installed voice waits for the catalog.
    private var awaitsCatalog: Bool {
        catalog == nil && readingVoice != AVSpeechSynthesisVoice.systemVoice
    }

    private var voiceValue: String {
        if readingVoice.isEmpty { return "Automatic" }
        if readingVoice == AVSpeechSynthesisVoice.systemVoice { return "System Voice" }
        return missingVoice ? "Unavailable" : catalog?.selected(readingVoice)?.readingLabel ?? "Unavailable"
    }

    private func stopPreview() {
        if speech.previewing { speech.stop() }
    }

    var body: some View {
        Form {
            Section {
                settingToggle("Link Previews", isOn: $linkPreviews,
                    "Touch and hold a link to preview its destination. Loading the preview can contact the site.")
                Toggle("Tab Previews", isOn: $tabPreviews)
            }
            Section {
                Picker("Open Start Page After", selection: $startPageAfter) {
                    Text("Never").tag(0)
                    ForEach([5, 10, 15, 30], id: \.self) { Text("\($0) Minutes").tag($0) }
                }
                .settingHelp("Open Start Page After", picker: true,
                             "When you return after this long away from a website, Xenon opens a new tab. Your previous page stays in its tab.")
            }
            Section {
                Picker("Translate Pages Into", selection: $translateInto) {
                    Text("Device Language").tag("")
                    ForEach(languages, id: \.self) {
                        Text(Locale.current.localizedString(forIdentifier: $0) ?? $0).tag($0)
                    }
                }
            }
            Section {
                Picker("Reading Voice", selection: $readingVoice) {
                    Text("Automatic").tag("")
                    Text("System Voice").tag(AVSpeechSynthesisVoice.systemVoice)
                    ForEach(catalog?.installed ?? [], id: \.identifier) { voice in
                        Text(voice.readingLabel).tag(voice.identifier)
                    }
                    if missingVoice {
                        Text("Unavailable").tag(readingVoice)
                    }
                }
                .accessibilityIdentifier("Reading Voice")
                .accessibilityValue(voiceValue)
                .disabled(awaitsCatalog && !readingVoice.isEmpty)
                .settingHelp("Reading Voice", picker: true,
                             "Automatic picks an installed voice. System Voice uses the iOS default. " + SpokenArticle.voiceInstructions)
                if missingVoice {
                    Text("This voice is no longer installed. Xenon will use Automatic.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if speech.previewing {
                    Button("Stop Preview", systemImage: "stop.fill") { speech.stop(haptics: browser.haptics) }
                } else {
                    Button("Preview Voice", systemImage: "play.fill") {
                        speech.preview(catalog?.selected(readingVoice), haptics: browser.haptics)
                    }
                    .disabled(awaitsCatalog || speech.tabID != nil)
                }
                Button("Open Settings", systemImage: "arrow.up.forward.app") {
                    SpokenArticle.openVoiceSettings(haptics: browser.haptics)
                }
            } header: {
                Text("Listen to Page Voices")
            }
        }
        .task(id: revision) {
            let voices = await AVSpeechSynthesisVoice.readingVoices()
            // A newer refresh is on its way, but a superseded list still beats none while voices change.
            if !Task.isCancelled || catalog == nil { catalog = voices }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVSpeechSynthesizer.availableVoicesDidChangeNotification)) { _ in
            revision += 1
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { revision += 1 } else { stopPreview() }
        }
        .onChange(of: readingVoice) { stopPreview() }
        .onDisappear(perform: stopPreview)
        .onChange(of: tabPreviews) { _, enabled in
            if !enabled { browser.tabs.forEach { $0.clearPagePreview() } }
        }
        .task {
            let supported = await Self.translationLanguages()
            // A stored choice stays in the list even where the system no longer offers it.
            languages = Set(supported + (translateInto.isEmpty ? [] : [translateInto])).sorted()
        }
    }

    /// Off the main actor, where the system's language list is made.
    nonisolated private static func translationLanguages() async -> [String] {
        await LanguageAvailability().supportedLanguages.map(\.minimalIdentifier)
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

private struct AppIconSettings: View {
    @State private var catalog = AppIconCatalog(categories: [])
    @State private var selectedID: String?
    @State private var errorMessage: String?

    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
        let available = Set(SupportStore.shared.availableIcons(in: catalog).icons.map(\.id))
        let free = AppIconCategory(id: "included", title: "Included", icons: catalog.available().icons)
        let sections = [free] + catalog.nonEmptyCategories.filter {
            $0.requirement != nil && SupportStore.shared.shows($0.requirement)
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
        .onChange(of: SupportStore.shared.iconName) { syncSelection() }
    }

    private func syncSelection() {
        selectedID = catalog.selectedIcon(for: UIApplication.shared.alternateIconName)?.id
    }

    private func choose(_ icon: AppIconEntry) {
        guard selectedID != icon.id else { return }
        errorMessage = nil
        Task {
            do {
                try await SupportStore.shared.choose(icon, from: catalog)
                syncSelection()
            } catch {
                errorMessage = error.localizedDescription
                syncSelection()
            }
        }
    }
}

private struct AboutSettings: View {
    @EnvironmentObject private var browser: BrowserStore
    @State private var replaysHighlights = false
    @State private var replaysWalkthrough = false
    /// Opens what changed in this version, in a tab behind Settings.
    let showNotes: () -> Void
    #if XENON_DEV
    @State private var copiedDiag = false
    @State private var diagCount = DiagnosticLog.count
    #endif

    var body: some View {
        Form {
            Section {
                LabeledContent("Engine", value: "Apple WebKit")
                LabeledContent("Version", value: BrowserStore.version)
                if !browser.profile.replayHighlights.isEmpty {
                    Button { replaysHighlights = true } label: {
                        Label(SettingsPage.whatsNew, systemImage: "sparkles")
                    }
                    .fullScreenCover(isPresented: $replaysHighlights) {
                        BrowserWalkthrough(highlights: browser.profile.replayHighlights)
                    }
                }
                Button(action: showNotes) { Label("Release Notes", systemImage: "doc.text") }
                Button { replaysWalkthrough = true } label: {
                    Label("Replay Walkthrough", systemImage: "play.circle")
                }
                .fullScreenCover(isPresented: $replaysWalkthrough) { BrowserWalkthrough() }
                Link(destination: XenonFeedbackStore.repositoryURL) {
                    Label {
                        Text("Xenon Browser source code")
                    } icon: {
                        Image("GitHubMark").resizable().scaledToFit().frame(width: 20, height: 20)
                    }
                }
                // The licence asks an app for a plain way to its notices; this row is it.
                NavigationLink("License") {
                    LicenseText(file: "LICENSE") {
                        Text("© 2026 Xenon Browser contributors. Based on helium-ios by exlon360. Free software you may share and change under the GNU General Public License v3, with no warranty.")
                            .font(.subheadline)
                            .foregroundStyle(.primary)
                    }
                    .settingsPage("License")
                }
                NavigationLink("Acknowledgements") { Acknowledgements().settingsPage("Acknowledgements") }
            }
            #if XENON_DEV
            Section("Dev Diagnostics") {
                if SupportStore.canPreviewSupporter {
                    @Bindable var store = SupportStore.shared
                    settingToggle("Preview Xenon Supporter", isOn: $store.previewSupporter,
                                  "Try subscription features in every Xenon Dev profile without a purchase. One-time tip rewards stay separate.")
                }
                Button {
                    UIPasteboard.general.string = DiagnosticLog.text
                    diagCount = DiagnosticLog.count
                    copiedDiag = true
                } label: {
                    Label(copiedDiag ? "Copied Diagnostic Log (\(diagCount))" : "Copy Diagnostic Log (\(diagCount))",
                          systemImage: copiedDiag ? "checkmark" : "doc.on.doc")
                }
                Button("Clear Diagnostic Log", role: .destructive) {
                    DiagnosticLog.clear()
                    diagCount = DiagnosticLog.count
                    copiedDiag = false
                }
                .disabled(diagCount == 0)
            }
            #endif
        }
        #if XENON_DEV
        .onAppear { diagCount = DiagnosticLog.count }
        #endif
    }
}

/// One row per component in `Acknowledgements.json`, each opening its credit and its licence.
private struct Acknowledgements: View {
    @State private var components: [Acknowledgement] = []

    var body: some View {
        Form {
            ForEach(components) { component in
                NavigationLink {
                    LicenseText(file: component.licenseFile) {
                        Text(component.copyright).font(.subheadline).foregroundStyle(.primary)
                        Link(component.url.absoluteString, destination: component.url).font(.subheadline).foregroundStyle(.tint)
                        Text(component.license).font(.headline).foregroundStyle(.primary)
                    }
                    .settingsPage(component.name)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(component.name)
                        Text(component.use).font(.subheadline).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .task { components = await Task.detached { Self.bundled() }.value }
    }

    nonisolated private static func bundled() -> [Acknowledgement] {
        Bundle.main.decodeJSON([Acknowledgement].self, resource: "Acknowledgements", fallback: [])
    }
}

/// A notice (who holds the copyright, and for Xenon that there is no warranty and that it may be passed on), then
/// the licence the build put in the app at `file`, shown a paragraph at a time.
private struct LicenseText<Notice: View>: View {
    let file: String?
    @ViewBuilder let notice: Notice
    @State private var paragraphs: [String] = []

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 12) { notice }.padding(.bottom, 8)
                ForEach(paragraphs.indices, id: \.self) { Text(paragraphs[$0]) }
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
            .task {
                guard let file, let resources = Bundle.main.resourceURL else { return }
                paragraphs = await Task.detached { LicenseFile.paragraphs(at: file, in: resources) }.value
            }
        }
    }
}

/// Hiding the system Back button also blocks UIKit's back swipe. Keep the native
/// transition and its cancellation, changing only who allows it to start.
private struct SupportBackSwipe: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> Controller { Controller() }
    func updateUIViewController(_ controller: Controller, context: Context) {}

    final class Controller: UIViewController, UIGestureRecognizerDelegate {
        private weak var swipe: UIGestureRecognizer?
        private weak var previousDelegate: UIGestureRecognizerDelegate?
        private var wasEnabled = false

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            guard let navigationController, navigationController.viewControllers.count > 1 else { return }
            let recognizer: UIGestureRecognizer?
            // Match the other Settings pages. Since iOS 26 a swipe can start anywhere in the page.
            if #available(iOS 26, *), let content = navigationController.interactiveContentPopGestureRecognizer {
                recognizer = content
            } else {
                recognizer = navigationController.interactivePopGestureRecognizer
            }
            guard let gesture = recognizer, gesture.delegate !== self else { return }
            swipe = gesture
            previousDelegate = gesture.delegate
            wasEnabled = gesture.isEnabled
            gesture.delegate = self
            gesture.isEnabled = true
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let navigationController, navigationController.transitionCoordinator == nil,
                  navigationController.viewControllers.count > 1,
                  let top = navigationController.topViewController else { return false }
            // UIKit already recognizes the direction. A flick can still report zero velocity here.
            return view.isDescendant(of: top.view)
        }

        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            guard let swipe, swipe.delegate === self else { return }
            swipe.delegate = previousDelegate
            swipe.isEnabled = wasEnabled
        }
    }
}

private struct SupportSettings: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.purchase) private var purchase
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var textSize
    @State private var managing = false
    @Environment(\.browserAnimation) private var motion
    @Namespace private var modeHighlight
    @State private var wantsTip = false
    @State private var planID: Product.ID?
    @State private var tipID: Product.ID?
    @State private var catalog = AppIconCatalog(categories: [])
    private let store = SupportStore.shared

    init(tipTier: Int? = nil) {
        _wantsTip = State(initialValue: tipTier != nil)
        _tipID = State(initialValue: tipTier.flatMap(SupportStore.tipID(for:)))
    }

    private var dark: Bool { scheme == .dark }
    private var ink: Color {
        dark ? Color(red: 0.97, green: 0.95, blue: 1) : Color(red: 0.16, green: 0.10, blue: 0.28)
    }
    private var purple: Color {
        dark ? Color(red: 0.78, green: 0.68, blue: 1) : Color(red: 0.38, green: 0.21, blue: 0.79)
    }
    // Match the two edges of the corresponding SupportSky rendition.
    private var sky: Color {
        dark ? Color(red: 0.086, green: 0.075, blue: 0.22) : Color(red: 0.224, green: 0.192, blue: 0.722)
    }
    private var clouds: Color {
        dark ? Color(red: 0.09, green: 0.075, blue: 0.157) : Color(red: 1, green: 0.973, blue: 0.965)
    }
    private var floorColor: Color {
        dark ? Color(red: 0.065, green: 0.055, blue: 0.12) : Color(red: 0.965, green: 0.95, blue: 1)
    }
    private var surface: Color {
        dark ? Color(red: 0.16, green: 0.135, blue: 0.24) : .white
    }
    private var highlight: Color {
        dark ? Color(red: 0.24, green: 0.17, blue: 0.38) : Color(red: 0.95, green: 0.93, blue: 1)
    }

    private var canSubscribe: Bool { !store.active && !store.plans.isEmpty }
    private var tipping: Bool { !canSubscribe || (wantsTip && !store.tips.isEmpty) }

    var body: some View {
        GeometryReader { proxy in
            let compact = proxy.size.height < 720
            ScrollView {
                VStack(spacing: 0) {
                    // The wide illustration extends the sky on iPad without stretching the heart.
                    Color.clear
                        .frame(height: compact ? 174 : min(255, proxy.size.width * 0.61))
                        .overlay { Image("SupportSky").resizable().scaledToFill() }
                        .clipped()
                        .overlay(alignment: .top) {
                            // Continue the sky through overscroll without stretching the heart.
                            LinearGradient(colors: [sky, sky.opacity(0)], startPoint: .top, endPoint: .bottom)
                                .frame(height: 14)
                                .background(alignment: .top) {
                                    sky.frame(height: proxy.size.height).offset(y: 1 - proxy.size.height)
                                }
                                .allowsHitTesting(false)
                        }
                        .accessibilityHidden(true)
                        .padding(.bottom, -18)
                    VStack(spacing: compact ? 12 : 17) {
                        welcome
                        if store.loading && store.plans.isEmpty && store.tips.isEmpty {
                            ProgressView("Checking availability…")
                        } else if canSubscribe || !store.tips.isEmpty {
                            if canSubscribe && !store.tips.isEmpty {
                                HStack(spacing: 0) {
                                    mode("Xenon Supporter", tip: false)
                                    mode("One-time tip", tip: true)
                                }
                                .padding(4)
                                .background(purple.opacity(0.11), in: Capsule())
                            }
                            if tipping {
                                tipBenefits
                                offers(store.tips, selection: $tipID)
                            } else {
                                benefits(catalog.categories.filter { $0.requirement == .supporter }.flatMap(\.icons),
                                         "Get exclusive app icons, themes, start page backgrounds and a Supporter badge in Settings.")
                                offers(store.plans, selection: $planID)
                            }
                        } else if !store.active {
                            Text("Purchases are unavailable right now.").font(.subheadline)
                        }
                        accountLinks
                    }
                    .frame(maxWidth: 440)
                    .padding(.horizontal, proxy.size.width < 375 ? 14 : 22)
                    .padding(.bottom, 20)
                }
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
            .background(LinearGradient(colors: [clouds, clouds, floorColor],
                                        startPoint: .top, endPoint: .bottom).ignoresSafeArea())
        }
        // The sky runs under the bar, which stays so arriving here or going back never lays a page out again.
        .ignoresSafeArea(edges: .top)
        .barOverSky()
        .navigationBarBackButtonHidden()
        .background { SupportBackSwipe().allowsHitTesting(false) }
        .toolbar {
            ToolbarItem(placement: .principal) { Color.clear.frame(width: 1, height: 1) }
            ToolbarItem(placement: .topBarLeading) {
                BrowserControl(dismissing: "Back to Settings", symbol: "chevron.backward") { dismiss() }
                    .foregroundStyle(.white)
                    .background(.black.opacity(0.36), in: Circle())
                    .overlay { Circle().strokeBorder(.white.opacity(0.3)).allowsHitTesting(false) }
            }
            .ownBackground()
        }
        .multilineTextAlignment(.center)
        .foregroundStyle(ink.opacity(0.8))
        .tint(purple)
        .buttonStyle(.plain)
        .alert("Support Xenon", isPresented: Binding(
            get: { store.message != nil },
            set: { if !$0 { store.message = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(store.message ?? "")
        }
        .manageSubscriptionsSheet(isPresented: $managing)
        .task {
            catalog = await AppIconCatalog.loadBundled()
            await store.load()
        }
    }

    private var supporterMessage: String {
        #if XENON_DEV
        if store.previewSupporter && store.accessUntil == nil {
            return "You’re previewing Xenon Supporter in Xenon Dev."
        }
        #endif
        return "You’re a Xenon Supporter. Your support helps keep Xenon free for everyone."
    }

    private var welcome: some View {
        VStack(spacing: 7) {
            Text("Thank you!")
                .font(.system(.largeTitle, design: .rounded, weight: .heavy))
                .foregroundStyle(ink)
                .accessibilityAddTraits(.isHeader)
            if store.active {
                Text(supporterMessage)
            } else {
                Text("It means a lot that you want to support Xenon. Every gift helps keep it free.")
            }
        }
        .font(.callout)
        .frame(maxWidth: 350)
    }

    private func mode(_ title: String, tip: Bool) -> some View {
        let selected = tipping == tip
        return Button { withAnimation(motion) { wantsTip = tip } } label: {
            Text(title)
                .font(.subheadline.weight(selected ? .bold : .medium))
                .foregroundStyle(selected ? purple : ink.opacity(0.74))
                .frame(maxWidth: .infinity, minHeight: 40)
                .background {
                    if selected {
                        Capsule().fill(dark ? highlight : surface)
                            .shadow(color: .black.opacity(0.16), radius: 3, y: 1)
                            .matchedGeometryEffect(id: "mode", in: modeHighlight)
                    }
                }
                .contentShape(Rectangle())
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder private var tipBenefits: some View {
        let rewards = catalog.tipIcons.compactMap { icon -> (AppIconEntry, String)? in
            if icon.isUnlocked(byTipTier: store.highestTipTier) {
                return (icon, "Unlocked")
            }
            guard let first = store.tips.first(where: { icon.isUnlocked(byTipTier: SupportStore.tipTier($0.id)) })
            else { return nil }
            return (icon, "\(first.displayPrice) or more")
        }
        if rewards.isEmpty {
            Text("Every tip helps build the next version of Xenon.").font(.subheadline)
        } else {
            VStack(spacing: 10) {
                Text("Each set includes an app icon, theme and start page background.")
                    .font(.subheadline)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: textSize.isAccessibilitySize ? 260 : 142),
                                              spacing: 12, alignment: .leading)], spacing: 10) {
                    ForEach(rewards, id: \.0.id) { icon, price in
                        HStack(spacing: 9) {
                            Image(icon.previewAsset).resizable().frame(width: 38, height: 38)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(icon.title).font(.subheadline.weight(.semibold))
                                Text(price).font(.caption).foregroundStyle(ink.opacity(0.75))
                            }
                            .multilineTextAlignment(.leading)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }
        }
    }

    private func benefits(_ icons: [AppIconEntry], _ description: LocalizedStringKey) -> some View {
        let previews = icons.prefix(2)
        return HStack(spacing: 15) {
            if !textSize.isAccessibilitySize && !previews.isEmpty {
                HStack(spacing: -20) {
                    ForEach(previews) { icon in
                        Image(icon.previewAsset).resizable().frame(width: 49, height: 49)
                            .rotationEffect(.degrees(previews.count == 1 ? 0 : (icon.id == previews.first?.id ? -11 : 11)))
                            .shadow(color: .black.opacity(0.18), radius: 4, y: 4)
                    }
                }
                .accessibilityHidden(true)
            }
            Text(description)
                .font(.subheadline)
                .multilineTextAlignment(.leading)
        }
    }

    @ViewBuilder private func offers(_ products: [Product], selection: Binding<Product.ID?>) -> some View {
        if let product = products.first(where: { $0.id == selection.wrappedValue }) ?? products.first {
            let yearly = product.subscription?.subscriptionPeriod.unit == .year
            let choices = ForEach(products) { option in
                price(option, selected: option.id == product.id) {
                    withAnimation(motion) { selection.wrappedValue = option.id }
                }
            }
            if tipping {
                // Size the row to the available prices. Long localized prices can use the full width.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) { choices }
                    VStack(spacing: 8) { choices }
                }
            } else {
                let count = textSize.isAccessibilitySize ? 1 : products.count
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: count), spacing: 8) {
                    choices
                }
            }
            VStack(spacing: 12) {
                Button {
                    Task { await store.purchase(product) { try await purchase($0) } }
                } label: {
                    Group {
                        if store.busy {
                            ProgressView().tint(.white)
                        } else if tipping {
                            Text("Send a \(product.displayPrice) tip")
                        } else if yearly {
                            Text("Subscribe for \(product.displayPrice) a year")
                        } else {
                            Text("Subscribe for \(product.displayPrice) a month")
                        }
                    }
                    .font(.body.weight(.semibold))
                    .contentTransition(.opacity)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity, minHeight: 52)
                    .background(LinearGradient(colors: [Color(red: 0.31, green: 0.22, blue: 0.8),
                                                        Color(red: 0.56, green: 0.19, blue: 0.76)],
                                               startPoint: .leading, endPoint: .trailing), in: Capsule())
                    .shadow(color: purple.opacity(0.18), radius: 7, y: 5)
                }
                .disabled(store.busy)
                Group {
                    if tipping {
                        let additions = catalog.tipIcons.filter {
                            !$0.isUnlocked(byTipTier: store.highestTipTier) &&
                                $0.isUnlocked(byTipTier: SupportStore.tipTier(product.id))
                        }
                        if !additions.isEmpty {
                            Text("One payment. Includes \(additions.map(\.title).formatted()).")
                        } else {
                            Text("One payment. No renewal.")
                        }
                    } else if yearly {
                        Text("Renews yearly until canceled. Manage or cancel in your Apple Account.")
                    } else {
                        Text("Renews monthly until canceled. Manage or cancel in your Apple Account.")
                    }
                }
                .font(.footnote)
                .frame(maxWidth: 320)
            }
        }
    }

    private func price(_ product: Product, selected: Bool, select: @escaping () -> Void) -> some View {
        let shape = RoundedRectangle(cornerRadius: tipping ? 15 : 19)
        return Button(action: select) {
            VStack(alignment: .leading, spacing: 4) {
                if !tipping {
                    HStack {
                        Text(product.subscription?.subscriptionPeriod.unit == .year ? "Yearly" : "Monthly")
                            .font(.subheadline.weight(.medium))
                        Spacer(minLength: 4)
                        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(purple.opacity(selected ? 1 : 0.3))
                            .accessibilityHidden(true)
                    }
                }
                Text(product.displayPrice)
                    .font(tipping ? .subheadline.weight(.semibold) : .title2.bold())
                    .foregroundStyle(tipping && selected ? purple : ink)
            }
            .padding(tipping ? 4 : 14)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: tipping ? .center : .leading)
            .background(selected ? highlight : surface.opacity(0.75), in: shape)
            .overlay(shape.strokeBorder(purple.opacity(selected ? 1 : 0.2), lineWidth: selected ? 2 : 1))
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var accountLinks: some View {
        VStack(spacing: 10) {
            let layout = textSize.isAccessibilitySize ? AnyLayout(VStackLayout()) : AnyLayout(HStackLayout(spacing: 18))
            layout {
                Button("Restore Purchases") {
                    Task {
                        do { try await store.restore() }
                        catch { store.message = error.localizedDescription }
                    }
                }
                .disabled(store.busy)
                Button("Manage Subscriptions") { managing = true }
            }
            .font(.footnote.weight(.semibold))
            .foregroundStyle(purple)
            layout {
                Link("Privacy Policy", destination: URL(string: "https://xenonbrowser.com/privacy")!)
                Link("Terms of Use", destination: URL(string: "https://www.apple.com/legal/internet-services/itunes/dev/stdeula/")!)
            }
            .font(.caption)
        }
    }
}
