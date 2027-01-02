import SwiftUI
import XenonCore

/// Xenon's settings, a sheet over the page.
struct SettingsView: View {
    @Environment(\.supportStore) private var store
    // The window presents Settings. The selected workspace handles actions
    // after dismissal, without keeping a reference to the previous store.
    @MainActor @Observable
    final class Presentation {
        enum Action: Equatable { case showPage, releaseNotes, feedback(BrowserSheet.Feedback?) }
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

    @Environment(BrowserStore.self) var browser
    @Environment(\.dismiss) private var dismiss
    @AppStorage(SettingsView.appearanceKey) private var appearance = SettingsView.appearances[0]
    @Environment(\.christmasWeek) private var christmasWeek
    @Environment(\.regularCollection) private var regular
    @AppStorage(XenonTheme.Collection.themeKey) var collection = XenonTheme.Collection.standard
    @Environment(\.browserTheme) private var theme
    @State private var query = ""
    @State private var cached: (input: Search, matches: [SettingsPage.Match])?
    @State private var searching = false
    @FocusState private var searchFocused: Bool
    @State private var pageWidth: CGFloat?
    @Environment(\.browserAnimation) private var motion
    @State var path: NavigationPath
    let fromPrivate: Bool
    let onShowPage: () -> Void
    let onShowReleaseNotes: () -> Void
    let reports: FeedbackReports?
    var onSendFeedback: ((BrowserSheet.Feedback?) -> Void)?

    init(page: SettingsPage? = nil, fromPrivate: Bool = false, onShowPage: @escaping () -> Void,
         onShowReleaseNotes: @escaping () -> Void,
         reports: FeedbackReports? = nil, onSendFeedback: ((BrowserSheet.Feedback?) -> Void)? = nil) {
        _path = State(initialValue: NavigationPath(page.map { [$0] } ?? []))
        self.fromPrivate = fromPrivate
        self.onShowPage = onShowPage
        self.onShowReleaseNotes = onShowReleaseNotes
        self.reports = reports
        self.onSendFeedback = onSendFeedback
    }

    static let appearanceKey = "xenon.appearance.theme"
    static let appearances = ["Automatic", "Light", "Dark"]
    @Environment(\.browserWindow) private var window
    private var layouts = LayoutPreferences()
    private var recall = HiddenToolbarPreferences()

    @State private var catalog = AppIconCatalog(categories: [])
    private var appIcon: AppIconEntry? {
        let visible = AppIconCatalog(categories: catalog.categories.filter { store.shows($0.requirement) })
        return visible.selectedIcon(for: store.iconName ?? store.installedIconName)
    }

    /// A control can become available without a change to the text, for example after unfolding.
    private struct Search: Hashable, Sendable {
        let query: String
        let hasHighlights, christmasWeek, following, defaultBrowser: Bool
        let wideLayout, folds, canHideStatusBar, canHide, edgeTab: Bool
        let profileLinkControl: String?
    }

    private var search: Search? {
        guard !query.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        return Search(query: query, hasHighlights: !browser.profile.updates.replayHighlights.isEmpty,
                      christmasWeek: christmasWeek, following: reports?.visible == true,
                      defaultBrowser: browser.profile.defaultBrowser.eligible, wideLayout: window.layout != .compact, folds: window.folds,
                      canHideStatusBar: layouts.canHideStatusBar(in: window.layout, style: layouts.style(on: window.display)),
                      canHide: layouts.hiding(window.layout).wrappedValue != ToolbarHiding.never.rawValue,
                      edgeTab: recall.style == .edgeTab, profileLinkControl: browser.profile.profileLinkControl)
    }

    var body: some View {
        let input = search
        NavigationStack(path: $path) {
            Form {
                if let input {
                    if let cached, cached.input == input { results(cached.matches) }
                } else {
                    ForEach(SettingsPage.groups, id: \.title) { group in
                        Section(group.title) {
                            ForEach(group.pages) { page in row(page) }
                        }
                    }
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
            .navigationDestination(for: SettingsPage.Match.self) { match in
                destination(match.page, focus: match.control).settingsPage(match.page.title)
            }
            .background {
                // Clearing and retyping can happen in one frame. Give the lookup its own
                // identity so a coalesced change callback cannot swallow the last query.
                if let input, cached?.input != input {
                    Color.clear.task { await findMatches(for: input) }.id(input)
                }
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
            settingsSearchRow("Search Settings", query: $query, searching: searching, focus: $searchFocused,
                              theme: theme, motion: motion, toggle: { searching.toggle() }) {
                theme.sheetHeading("Settings")
                    .layoutPriority(-1)
                Spacer(minLength: 0)
            } actions: {
                BrowserControl(dismissing: "Done", symbol: "checkmark") { dismiss() }
            }
            // Before iOS 26 the bar sizes this item to its ideal width, so give it the page's.
            .frame(width: pageWidth.map { max(0, $0 - 32) })
        }
        .ownBackground()
    }

    var appearancePicker: some View {
        Picker(selection: $appearance) {
            ForEach(Self.appearances, id: \.self) { Text($0).tag($0) }
        } label: {
            rowLabel(SettingsPage.appearance.title, symbol: SettingsPage.appearance.symbol)
        }
    }

    /// A settings row's title beside its tinted icon tile, as the page rows show it.
    private func rowLabel(_ title: String, symbol: String) -> some View {
        Label { Text(title) } icon: { XenonTheme.glyph(symbol, color: theme.primary, styled: true) }
    }

    @ViewBuilder var defaultBrowser: some View {
        if browser.profile.defaultBrowser.eligible {
            Button(action: browser.openDefaultApps) {
                HStack {
                    rowLabel(SettingsPage.defaultBrowser.title, symbol: SettingsPage.defaultBrowser.symbol)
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
            case .search, .readingList, .tabGroups, .reading: theme.tertiary
            case .startPage, .privacy, .websiteSettings, .history, .importExport: theme.secondary
            default: theme.primary
            }
            XenonTheme.glyph(page.symbol, color: tint, styled: true)
        }
    }

    private func findMatches(for input: Search) async {
        let matches = await Task.detached(priority: .userInitiated) {
            SettingsPage.search(input.query, hasHighlights: input.hasHighlights, christmasWeek: input.christmasWeek,
                                following: input.following, defaultBrowser: input.defaultBrowser,
                                wideLayout: input.wideLayout, folds: input.folds, canHideStatusBar: input.canHideStatusBar,
                                canHide: input.canHide, edgeTab: input.edgeTab, profileLinkControl: input.profileLinkControl)
        }.value
        guard !Task.isCancelled, input == search else { return }
        cached = (input, matches)
    }

    /// The controls a search names, each a way to the page that holds it.
    @ViewBuilder private func results(_ matches: [SettingsPage.Match]) -> some View {
        if matches.isEmpty {
            ContentUnavailableView {
                EmptyScene(symbol: "magnifyingglass")
                Text("No matching settings").font(.title2.bold()).foregroundStyle(theme.ink)
            }
        } else {
            ForEach(matches) { match in
                row(match.page, match: match)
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

    @ViewBuilder func row(_ page: SettingsPage, match: SettingsPage.Match? = nil) -> some View {
        switch page {
        case .appearance: appearancePicker
        case .defaultBrowser: defaultBrowser
        default:
            if let match {
                NavigationLink(value: match) {
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(match.control).font(.body.weight(.medium)).foregroundStyle(theme.ink)
                            Text(match.page.location).font(.subheadline).foregroundStyle(theme.detailInk)
                        }
                    } icon: {
                        icon(match.page)
                    }
                }
                .accessibilityLabel(match.control + ", in " + match.page.location)
            } else {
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
    }

}
