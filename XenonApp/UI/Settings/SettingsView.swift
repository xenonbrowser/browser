import SwiftUI
import XenonCore

/// Xenon's settings, a sheet over the page.
struct SettingsView: View {
    @Environment(\.supportStore) private var store
    // The window presents Settings. The selected workspace handles actions
    // after dismissal, without keeping a reference to the previous store.
    @MainActor @Observable
    final class Presentation {
        enum Action { case showPage, releaseNotes, feedback }
        /// Stored before it is announced. SwiftUI can redraw during the announcement, and nothing tells it again
        /// if it read the old value then: the sheet it was asked for never opens.
        var isPresented: Bool {
            get {
                access(keyPath: \.isPresented)
                return presented
            }
            set {
                guard newValue != presented else { return }
                presented = newValue
                withMutation(keyPath: \.isPresented) {}
            }
        }
        @ObservationIgnored private var presented = false
        var fromPrivate = false
        var tabID: UUID?
        var page: SettingsPage?
        var window = BrowserWindow(size: .zero, folds: false)
        var action: Action?
        #if DEBUG && targetEnvironment(simulator)
        // This presentation belongs to the window. Switching profile replaces the workspace only.
        var initialRoute = UserDefaults.standard.string(forKey: "xenon.test.initialSettingsRoute")
        #endif
    }

    @Environment(BrowserStore.self) private var browser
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
    let fromPrivate: Bool
    let onShowPage: () -> Void
    let onShowReleaseNotes: () -> Void
    let reports: FeedbackReports?
    var onSendFeedback: (() -> Void)?

    init(page: SettingsPage? = nil, fromPrivate: Bool = false, onShowPage: @escaping () -> Void,
         onShowReleaseNotes: @escaping () -> Void,
         reports: FeedbackReports? = nil, onSendFeedback: (() -> Void)? = nil) {
        _path = State(initialValue: NavigationPath(page.map { [$0] } ?? []))
        self.fromPrivate = fromPrivate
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
        catalog.selectedIcon(for: store.iconName ?? store.installedIconName)
    }

    var body: some View {
        NavigationStack(path: $path) {
            Form {
                if query.trimmingCharacters(in: .whitespaces).isEmpty {
                    #if XENON_FEATURE_SYNC
                    Section { pages(.sync) }
                    #endif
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
            #if XENON_FEATURE_SYNC
            .task(id: browser.profile.id) { await browser.profile.sync.loadProfile() }
            #endif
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
                    if browser.profile.defaultBrowser.status == true {
                        Image(systemName: "checkmark").accessibilityLabel("Xenon is the default")
                    }
                    Image(systemName: "arrow.up.right").foregroundStyle(.secondary).accessibilityHidden(true)
                }
            }
            .help("Open Default Apps")
        }
    }

    private func artwork(_ page: SettingsPage) -> String? {
        switch page {
        #if XENON_FEATURE_SYNC
        case .sync: "SyncIcon"
        #endif
        case .appIcon: appIcon?.previewAsset ?? "AppIconPreview"
        default: nil
        }
    }

    @ViewBuilder private func icon(_ page: SettingsPage) -> some View {
        if page == .browserTheme {
            regular.palette.swatch
        } else if let artwork = artwork(page) {
            Image(artwork)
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
        browser.profile.defaultBrowser.eligible && SettingsPage.matcher(for: query)(Self.defaultBrowserTitle)
    }

    /// The controls a search names, each a way to the page that holds it.
    @ViewBuilder private var results: some View {
        let matches = SettingsPage.search(query, hasHighlights: !browser.profile.updates.replayHighlights.isEmpty,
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
        case .search: browser.profile.preferences.searchEngine.displayName
        #if XENON_FEATURE_SYNC
        case .sync: browser.profile.sync.isMarked ? browser.profile.sync.profile?.name ?? "Account" : nil
        #endif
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
                    if page == .support, store.active {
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
                rowLabel(SettingsPage.Control.sendFeedback, symbol: ToolbarButton.feedback.symbol)
                    .foregroundStyle(theme.ink)
                Spacer()
                DisclosureChevron()
            }
        }
        .accessibilityIdentifier(SettingsPage.Control.sendFeedback)
    }

    /// The page itself, the same whether the list or a search leads to it.
    @ViewBuilder private func destination(_ page: SettingsPage) -> some View {
        switch page {
        case .search:
            SearchSettings { url in
                browser.tabManager.newTab(url: url)
                onShowPage()
            }
        #if XENON_FEATURE_SYNC
        case .sync: SyncSettings(sync: browser.profile.sync).id(browser.profile.id)
        #endif
        case .profiles: ProfileSettings()
        case .privacy: PrivacySettingsPage()
        case .privateBrowsing: PrivateBrowsingSettings()
        case .bookmarks: library(.bookmarks)
        case .readingList: library(.reading)
        case .history: library(.history)
        case .downloads: DownloadsList(isPrivate: fromPrivate)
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
                    Picker(SettingsPage.Control.hapticStrength, selection: $strength) {
                        ForEach(BrowserHaptics.Strength.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    .accessibilityIdentifier(SettingsPage.Control.hapticStrength)
                    Button(SettingsPage.Control.tryHaptics, systemImage: page.symbol) { browser.haptics.play(.tap) }
                        .disabled(strength == .off)
                }
            }
        case .notifications: NotificationSettings()
        case .websiteSettings: WebsiteSettings()
        case .openLinks: OpenLinksSettings(fromPrivate: fromPrivate)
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
                        .accessibilityIdentifier(SettingsPage.Control.myReports)
                    }
                    Section {
                        settingToggle(SettingsPage.Control.alwaysFollowReports, isOn: Binding(get: { reports.always }, set: { enabled in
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
        guard let tab = browser.tabManager.selectedTab, !browser.privacy.isLocked(tab) else { return nil }
        return tab
    }

    private func library(_ kind: BrowserSheet) -> some View {
        LibraryList(kind: kind, tab: libraryTab, finish: onShowPage) { url in
            browser.openLink(url, in: libraryTab, prefersBundled: true)
            onShowPage()
        }
    }
}
