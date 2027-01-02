import SwiftUI
import XenonCore

func darkPagePicker(_ selection: Binding<DarkPageMode?>, privateTabs: Bool = false) -> some View {
    let title = privateTabs ? SettingsPage.Control.privateDarkPages : SettingsPage.Control.darkPages
    let inherited = "Default"
    return Picker(title, selection: selection) {
        if privateTabs { Text(inherited).tag(DarkPageMode?.none) }
        ForEach(DarkPageMode.allCases, id: \.self) { mode in
            Text(mode.title).tag(Optional(mode))
        }
    }
    .accessibilityIdentifier(title)
    .accessibilityValue(selection.wrappedValue?.title ?? inherited)
}

struct WebsiteSettings: View {
    @AppStorage(BrowserWebView.linkPreviewsKey) private var linkPreviews = true
    @Environment(BrowserStore.self) private var browser
    @Environment(\.browserWindow) private var window
    @AppStorage(BrowserTab.darkPagesKey) private var darkPages = DarkPageMode.off
    private var layouts = LayoutPreferences()
    @AppStorage(BrowserWebView.bounceKey) private var bounces = true

    var body: some View {
        Form {
            Section {
                darkPagePicker(Binding($darkPages))
                    .settingHelp(SettingsPage.Control.darkPages, picker: true,
                                 "Match Appearance darkens bright pages when Xenon is dark. Always On darkens them even when Xenon is light. Off leaves colors to the website. Choices for individual sites take priority.")
            }
            Section {
                ForEach(ToolbarLayout.allCases) {
                    PageZoomPicker(title: $0.title(folds: window.folds), selection: Binding(layouts.zoom($0)))
                }
            } header: {
                Text(SettingsPage.Control.pageZoom)
            }
            Section {
                settingToggle(SettingsPage.Control.desktopWhenWide(folds: window.folds),
                              isOn: Binding { browser.usesDesktopWhenWide } set: { browser.privacy.setDesktopWhenWide($0) },
                              "Asks every website for its computer layout in the \(ToolbarLayout.wide.title(folds: window.folds)) layout only. Text may be smaller. Choices for individual sites take priority.")
            }
            Section {
                settingToggle(SettingsPage.Control.scrollBounce, isOn: $bounces,
                    "Lets a page stretch and spring back when you scroll past its top or bottom.")
                settingToggle(SettingsPage.Control.linkPreviews, isOn: $linkPreviews,
                    "Touch and hold a link to preview its destination. Loading the preview can contact the site.")
            }
            Section {
                NavigationLink(SettingsPage.Control.popUpBanner, value: SettingsPage.Match(page: .notifications, control: SettingsPage.Control.popUpBanner))
            }
            Section {
                SettingsPage.savedWebsites.link(value: browser.profile.siteSettings.count.formatted())
            }
        }
    }
}
