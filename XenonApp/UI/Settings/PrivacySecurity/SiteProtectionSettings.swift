import SwiftUI
import XenonCore

func blockerToggle(_ level: Binding<ShieldLevel>) -> some View {
    Toggle(SettingsPage.Control.blockAdsAndTrackers, isOn: Binding {
        level.wrappedValue != .off
    } set: { level.wrappedValue = $0 ? .standard : .off })
}

struct CookiePopupToggle: View {
    @Environment(BrowserStore.self) private var browser
    @AppStorage(BrowserTab.cookiePopupsKey) private var enabled = BrowserTab.cookiePopupsDefault
    var showsHelp = false

    var body: some View {
        let title = SettingsPage.Control.answerCookiePopups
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
        .onChange(of: enabled) { browser.privacy.refreshPrivacy() }
    }
}

struct PrivacySettingsPage: View {
    @Environment(BrowserStore.self) private var browser

    var body: some View {
        @Bindable var browser = browser
        Form {
            Section {
                blockerToggle($browser[editing: \.preferences].privacy.shieldLevel)
                CookiePopupToggle(showsHelp: true)
                SettingsPage.privacy.childLinks
            }
            Section("Protection Details") {
                PrivacyControls()
                if let error = browser.privacy.privacyError { Text(error).foregroundStyle(.red) }
            }
        }
    }
}
