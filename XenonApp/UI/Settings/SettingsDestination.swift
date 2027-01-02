import SwiftUI
import XenonCore

extension SettingsPage {
    @MainActor var childLinks: some View {
        ForEach(children) { page in page.link() }
    }

    @MainActor func link(value: String? = nil) -> some View {
        NavigationLink(value: SettingsRoute.page(self)) {
            if let value {
                LabeledContent(title, value: value)
            } else {
                Text(title)
            }
        }
        .accessibilityIdentifier(title)
    }
}

/// A place in Settings. Every page is pushed as a value, so it stays up when a fold moves the stack.
enum SettingsRoute: Hashable {
    /// `focus` is the control a search or a link leads to.
    case page(SettingsPage, focus: String? = nil)
    case subpage(Subpage)

    /// A page that only its parent links to. It must read its own state, since its parent can be gone.
    struct Subpage: Hashable {
        let id: String
        let content: @MainActor () -> AnyView

        static func == (one: Self, other: Self) -> Bool { one.id == other.id }
        func hash(into hasher: inout Hasher) { hasher.combine(id) }
    }

    var page: SettingsPage? {
        if case .page(let page, _) = self { page } else { nil }
    }
}

extension EnvironmentValues {
    /// Whether the stack shows a `SettingsRoute`. The same pages also open from sheets of their own.
    @Entry var routesSettings = false
}

/// A link to a page that only its parent leads to.
struct SettingsLink<Destination: View, Label: View>: View {
    @Environment(\.routesSettings) private var routes
    let id: String
    @ViewBuilder let destination: () -> Destination
    @ViewBuilder let label: () -> Label

    var body: some View {
        if routes {
            NavigationLink(value: SettingsRoute.subpage(.init(id: id) { [destination] in AnyView(destination()) }), label: label)
        } else {
            NavigationLink(destination: destination, label: label)
        }
    }
}

extension SettingsLink where Label == Text, Destination == AnyView {
    init(_ title: String, @ViewBuilder page: @escaping () -> some View) {
        self.init(id: title) { AnyView(page().settingsPage(title)) } label: { Text(title) }
    }
}

extension SettingsView {
    func destination(_ route: SettingsRoute) -> some View {
        Group {
            switch route {
            case .page(let page, let focus):
                destination(page, focus: focus).settingsPage(page.title)
                    .transformEnvironment(\.pageClose) { close in
                        // Their own row takes the place of the bar in a sheet.
                        if settings.fold.mirrorsSheet, [.savedWebsites, .websiteData].contains(page) { close = nil }
                    }
            case .subpage(let page): page.content()
            }
        }
        .environment(\.routesSettings, true)
    }

    /// The page itself, the same whether the list or a search leads to it.
    @ViewBuilder func destination(_ page: SettingsPage, focus: String? = nil) -> some View {
        switch page {
        case .bangs:
            let table = BangTable.shared
            BangSettings(search: BangSearch(table: table)).id(ObjectIdentifier(table)).id(browser.profile.id)
        case .searchEngine: SearchEngineSettings()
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
        case .startPage: StartPageSettings(path: $settings.path)
        case .toolbars: ToolbarSettings()
        case .appearance, .defaultBrowser: Form { row(page) }
        case .haptics: HapticSettings()
        case .tabs: TabSettings()
        case .library: Form { Section { ForEach(page.children) { child in row(child) } } }
        case .historyData: HistoryDataSettings()
        case .unrecordedSites: UnrecordedSitesSettings()
        case .websiteData: WebsiteDataSettings(detail: $settings.websiteData).id(browser.profile.id)
        case .filterLists: FilterListSettings()
        case .notifications: NotificationSettings(following: reports?.visible == true, focus: focus)
        case .savedWebsites: SavedWebsiteSettings().id(browser.profile.id)
        case .websiteSettings: WebsiteSettings()
        case .openLinks: OpenLinksSettings(fromPrivate: fromPrivate)
        case .reading: ReadingSettings()
        case .support: SupportSettings()
        case .feedback, .troubleshooting:
            FeedbackSettings(page: page, fromPrivate: fromPrivate, reports: reports, onSendFeedback: onSendFeedback)
                .id(browser.profile.id).id(page == .troubleshooting ? browser.profile.totalsRevision : 0)
        case .reportNotifications:
            if reports?.visible == true { ReportNotificationSettings() }
        case .about:
            AboutSettings(showNotes: onShowReleaseNotes, fromPrivate: fromPrivate).id(browser.profile.id)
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
