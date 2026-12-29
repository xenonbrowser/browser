import SwiftUI
import XenonCore

struct TabLayoutPicker: View {
    @AppStorage(ToolbarOptions.tabLayoutKey) private var tabLayout = ToolbarOptions.tabLayouts[0]

    var body: some View {
        choice(SettingsPage.Control.tabLayout, $tabLayout, ToolbarOptions.tabLayouts)
            .accessibilityIdentifier(SettingsPage.Control.tabLayout)
            .accessibilityValue(tabLayout)
    }
}


struct TabSettings: View {
    @Environment(BrowserStore.self) private var browser
    @AppStorage(ToolbarOptions.tabsOpenKey) private var tabsOpen = ToolbarOptions.tabsOpen[0]
    @AppStorage(BrowserTab.previewSettingKey) private var tabPreviews = true

    var body: some View {
        Form {
            Section {
                choice(SettingsPage.Control.showTabsOpens, $tabsOpen, ToolbarOptions.tabsOpen)
                TabLayoutPicker()
                Toggle(SettingsPage.Control.tabPreviews, isOn: $tabPreviews)
            }
            Section { SettingsPage.tabs.childLinks }
        }
        .onChange(of: tabPreviews) { _, enabled in
            if !enabled { browser.tabManager.tabs.forEach { $0.snapshots.clearPagePreview() } }
        }
    }
}
