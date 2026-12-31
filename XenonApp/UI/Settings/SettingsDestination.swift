import SwiftUI
import XenonCore

extension SettingsPage {
    @MainActor var childLinks: some View {
        ForEach(children) { page in page.link() }
    }

    @MainActor func link(value: String? = nil) -> some View {
        NavigationLink(value: self) {
            if let value {
                LabeledContent(title, value: value)
            } else {
                Text(title)
            }
        }
        .accessibilityIdentifier(title)
    }
}

extension SettingsView {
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
        case .startPage: StartPageSettings(path: $path)
        case .toolbars: ToolbarSettings()
        case .appearance, .defaultBrowser: Form { row(page) }
        case .haptics: HapticSettings()
        case .tabs: TabSettings()
        case .library: Form { Section { ForEach(page.children) { child in row(child) } } }
        case .historyData: HistoryDataSettings()
        case .unrecordedSites: UnrecordedSitesSettings()
        case .websiteData: WebsiteDataSettings().id(browser.profile.id)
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
