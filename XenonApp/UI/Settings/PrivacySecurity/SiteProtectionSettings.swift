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
    static let explanation = "Xenon declines optional cookies on supported sites."

    var body: some View {
        let title = SettingsPage.Control.answerCookiePopups
        Group {
            if showsHelp {
                settingToggle(title, isOn: $enabled, Self.explanation)
            } else {
                Toggle(title, isOn: $enabled)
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
