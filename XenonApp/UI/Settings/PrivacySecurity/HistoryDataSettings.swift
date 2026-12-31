import SwiftUI
import XenonCore

struct HistoryDataSettings: View {
    @Environment(BrowserStore.self) private var browser
    @State private var confirmsClear = false
    @State private var isClearing = false

    var body: some View {
        Form {
            Section {
                NavigationLink(SettingsPage.history.title, value: SettingsPage.history)
                PrivateLockToggle(.history)
                BrowsingTotalsToggle()
            }
            Section { SettingsPage.historyData.childLinks }
            Section {
                Button(SettingsPage.Control.clearHistoryAndWebsiteData, role: .destructive) { confirmsClear = true }
                    .disabled(isClearing)
            }
        }
        .confirmationDialog("Clear history, cookies, caches, and website storage?", isPresented: $confirmsClear,
                            titleVisibility: .visible) {
            Button(SettingsPage.Control.clearHistoryAndWebsiteData, role: .destructive) {
                isClearing = true
                Task {
                    await browser.library.clearHistoryAndWebsiteData()
                    isClearing = false
                }
            }
        } message: {
            Text(LibraryView.clearHistoryMessage)
        }
    }
}

private struct BrowsingTotalsToggle: View {
    @Environment(BrowserStore.self) private var browser
    @State private var confirming = false

    var body: some View {
        settingToggle(SettingsPage.Control.browsingTotals, isOn: Binding { browser.profile.countsTotals } set: { on in
            if on { browser.profile.setCountsTotals(true) } else { confirming = true }
        }, """
            Xenon counts visits and page failures by site, searches and browsing time for features and \
            troubleshooting on this device. Stats stay here and in your backups. Private tabs and Unrecorded Sites \
            never count. Clearing history removes site names. In About, you can share your Xenon Pass image \
            with its name, date and counts.
            """)
        .confirmationDialog("Turn off Local Browsing Stats?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Turn Off and Erase", role: .destructive) {
                browser.profile.setCountsTotals(false)
                browser.haptics.play(.discard)
            }
        } message: {
            Text("This erases all the stats this profile has kept. It can’t be undone.")
        }
    }
}
