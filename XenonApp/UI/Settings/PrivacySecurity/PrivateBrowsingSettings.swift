import SwiftUI
import XenonCore

struct PrivateBrowsingSettings: View {
    @Environment(BrowserStore.self) private var browser
    @AppStorage(PrivacyController.privateBlockingKey) private var blocks = true
    @AppStorage(BrowserTab.privateDarkPagesKey) private var darkPages: DarkPageMode?

    var body: some View {
        Form {
            Section { PrivateThemeLink() }
            Section {
                Toggle(SettingsPage.Control.alwaysOpenPrivateTabs, isOn: Binding { browser.privacy.alwaysOpenPrivateTabs } set: {
                    browser.privacy.setAlwaysOpenPrivateTabs($0)
                })
                .settingHelp(SettingsPage.Control.alwaysOpenPrivateTabs,
                             "Links from other apps, widgets, Shortcuts and bookmarks open in private tabs. These visits won’t appear in History.")
                Toggle(SettingsPage.Control.showFavoritesInPrivateSearch, isOn: Binding { browser.privacy.showsFavoritesInPrivate } set: {
                    browser.privacy.setShowsFavoritesInPrivate($0)
                })
            }
            Section {
                Toggle(SettingsPage.Control.blockAdsAndTrackers, isOn: $blocks)
            }
            Section {
                darkPagePicker($darkPages, privateTabs: true)
                    .settingHelp(SettingsPage.Control.privateDarkPages, picker: true,
                        "Default follows Dark Pages in Website Defaults. Sites you turned off stay off in every mode. You can turn Dark Page on for one site until you close its private tab.")
            }
            Section {
                PrivateLockToggle()
                    .settingHelp(SettingsPage.Control.lockPrivateTabs + " with " + PrivateLock.method.name,
                                 "Requires authentication to reopen existing private tabs when you return. You can still start a new private search.")
            }
        }
        .onChange(of: blocks) { browser.privacy.refreshPrivacy() }
    }
}
