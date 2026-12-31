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

extension BrowserStore.Profile {
    /// Search needs only the visible label, never the profile's code.
    var profileLinkControl: String? {
        #if XENON_FEATURE_REPORT_SYNC
        guard id != nil, countsTotals, syncsStats else { return nil }
        return statsLink == nil ? SettingsPage.Control.linkThisProfile : SettingsPage.Control.profileLinkCode
        #else
        return nil
        #endif
    }
}

private struct BrowsingTotalsToggle: View {
    @Environment(BrowserStore.self) private var browser
    @State private var confirming = false

    #if XENON_FEATURE_REPORT_SYNC
    @State private var stoppingSync = false
    @State private var linking = false
    @State private var code = ""
    @Environment(\.browserAnimation) private var motion
    private var storage: String { "Your backups can include these stats. With sync on, your devices share them through your private iCloud." }
    private var consequence: String { "This erases this device’s stats for this profile and its iCloud copy. It can’t be undone." }
    #else
    private var storage: String { "These records stay on this device and in its backups." }
    private var consequence: String { "This erases all the stats this profile has kept. It can’t be undone." }
    #endif

    var body: some View {
        let profile = browser.profile
        settingToggle(SettingsPage.Control.browsingTotals, isOn: Binding { profile.countsTotals } set: { on in
            if on { profile.setCountsTotals(true) } else { confirming = true }
        }, """
            Xenon counts things like pages, searches, time and the sites you visit each day, for features and \
            troubleshooting on your device. \(storage) You can share an image of your Xenon Pass in About, \
            including its name, date and counts. Private tabs and Unrecorded Sites are never counted, and \
            clearing your history removes the site names.
            """)
        .confirmationDialog("Turn off \(SettingsPage.Control.browsingTotals)?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Turn Off and Erase", role: .destructive) {
                profile.setCountsTotals(false)
                browser.haptics.play(.discard)
            }
        } message: { Text(consequence) }
        #if XENON_FEATURE_REPORT_SYNC
        settingToggle(SettingsPage.Control.syncStats, isOn: Binding { profile.syncsStats } set: { on in
            if on { profile.setSyncsStats(true) } else { stoppingSync = true }
        }, "Combine stats from your devices, including earlier days. Your device encrypts your stats before saving them to your iCloud. Only your devices can read them.")
        .disabled(!profile.countsTotals)
        .confirmationDialog("Turn off Sync Stats with iCloud?", isPresented: $stoppingSync, titleVisibility: .visible) {
            Button("Keep iCloud Copy") {
                profile.setSyncsStats(false)
                browser.haptics.play(.tap)
            }
            Button("Remove iCloud Copy", role: .destructive) {
                profile.setSyncsStats(false, remove: true)
                browser.haptics.play(.discard)
            }
        } message: { Text("Your stats stay on this device. Choose what happens to this device’s copy in iCloud.") }
        if let title = profile.profileLinkControl { profileLink(title) }
        if profile.countsTotals && profile.syncsStats {
            if !BrowsingTotals.cloudAvailable {
                Text("iCloud is unavailable in this build. Stats stay on this device and in its backups.")
                    .foregroundStyle(.secondary)
            } else if profile.statsPaused {
                Text("Sync is paused. Check your iCloud account and iCloud Keychain. Your stats still save on this device.")
            }
        }
        #endif
    }

    #if XENON_FEATURE_REPORT_SYNC
    @ViewBuilder private func profileLink(_ title: String) -> some View {
        let profile = browser.profile
        if let link = profile.statsLink {
            LabeledContent(title) {
                Text(link.uuidString).font(.footnote.monospaced()).textSelection(.enabled).privacySensitive()
            }
        } else {
            HStack {
                Text("This profile is local")
                Spacer()
                BrowserControl(confirming: title, symbol: "link") { linking = true }
            }
            .alert(title, isPresented: $linking) {
                TextField(SettingsPage.Control.profileLinkCode, text: $code)
                    .autocorrectionDisabled().textInputAutocapitalization(.characters)
                Button("Link Profiles") {
                    guard let id = UUID(uuidString: code) else { return }
                    link(id)
                }.disabled(UUID(uuidString: code) == nil)
                Button("Create Link Code") { link(UUID()) }
                Button("Cancel", role: .cancel) { code = "" }
            } message: {
                Text("Create a code on one device and enter it on the other to combine stats for the same profile. Until then, this profile’s stats stay on this device.")
            }
        }
    }

    private func link(_ id: UUID) {
        withAnimation(motion) { browser.profile.linkStats(id) }
        browser.haptics.play(.tap)
        code = ""
    }
    #endif
}
