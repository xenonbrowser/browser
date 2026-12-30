import SwiftUI
import XenonCore

func enginePicker(_ preferences: Binding<BrowserPreferences>) -> some View {
    Picker(SettingsPage.Control.searchEngine, selection: preferences.searchEngine) {
        // A badge keeps each row the button it is for VoiceOver.
        ForEach(preferences.wrappedValue.searchEngines) { engine in
            Text(engine.displayName).badge(engine == .recommended ? Text("Recommended") : nil).tag(engine)
        }
    }
}

struct SearchSettings: View {
    @Environment(BrowserStore.self) private var browser
    @AppStorage(ToolbarOptions.suggestionsKey) private var suggestions = true
    @AppStorage(ToolbarOptions.pastSearchesKey) private var pastSearches = true
    @AppStorage(ToolbarOptions.openTabsKey) private var openTabs = true
    @AppStorage(ToolbarOptions.fillInKey) private var fillIn = true
    @AppStorage(ToolbarOptions.showBangButtonKey) private var showBangButton = true
    @AppStorage(ToolbarOptions.startPageKey) private var startPage = false
    @AppStorage(ToolbarOptions.standardKeyboardKey) private var standardKeyboard = false
    @AppStorage(ToolbarOptions.addressSignInKey) private var addressSignIn = false
    @State private var sessionLink = ""
    @State private var linkRejected = false
    /// Opens one of Kagi's own pages in a new tab and closes settings.
    let open: (URL) -> Void

    var body: some View {
        Form {
            Section {
                let preferences = browser.profile.preferences
                SettingsPage.searchEngine.link(value: preferences.searchEngine.displayName)
                SettingsPage.bangs.link(value: BangResolver(bangs: preferences.bangs).count.formatted())
            }
            if browser.profile.preferences.searchEngine == .kagi { kagi }
            Section {
                let engine = browser.profile.preferences.searchEngine
                settingToggle(SettingsPage.Control.searchSuggestions, isOn: $suggestions, engine.suggestionsTemplate == nil
                    ? "\(engine.displayName) has no suggestion address, so Xenon sends it nothing until you press Go."
                    : "Sends what you type to \(engine.displayName) for suggestions before you press Go. Private tabs never send it.")
            }
            Section("Address Field") {
                settingToggle(SettingsPage.Control.pastSearches, isOn: $pastSearches,
                    "Suggests earlier searches as you type. Turning this off hides suggestions but keeps saving searches in regular tabs.")
                Toggle(SettingsPage.Control.openTabs, isOn: $openTabs)
                Toggle(SettingsPage.Control.fillInAddresses, isOn: $fillIn)
                Toggle(SettingsPage.Control.showBangButton, isOn: $showBangButton)
                Toggle(SettingsPage.Control.showStartPageWhenTapped, isOn: $startPage)
                settingToggle(SettingsPage.Control.addressSignIn, isOn: $addressSignIn,
                    "When you enter a user name and password in an address, Xenon fills them in if the site asks you to sign in. Check the site name before you confirm.")
                settingToggle(SettingsPage.Control.standardKeyboard, isOn: $standardKeyboard,
                    "Uses the regular keyboard in the address field. Web shortcuts such as the period key may move.")
            }
        }
    }
}

private extension SearchSettings {
    /// Kagi's account pages and the Session Link that signs private tabs in.
    @ViewBuilder var kagi: some View {
        Section {
            if browser.profile.kagiToken == nil {
                HStack {
                    SecureField("Paste Your Session Link", text: $sessionLink)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onSubmit { save(sessionLink) }
                        .accessibilityLabel("Session Link")
                    PasteButton(payloadType: String.self) { save($0.first ?? "") }
                        .labelStyle(.iconOnly)
                        .buttonBorderShape(.capsule)
                        .accessibilityLabel("Paste Session Link")
                }
                Button("Copy Session Link from Kagi", systemImage: "link") { open(Kagi.account) }
            } else {
                LabeledContent {
                    BrowserControl(title: "Remove Session Link", symbol: "trash", feedback: .silent) { Task { await browser.setKagiSession(nil) } }
                } label: {
                    Label("Session Link Saved", systemImage: "checkmark.seal")
                }
            }
        } header: {
            SettingHelpLabel(title: "Kagi in Private Tabs",
                             explanation: "A Session Link signs private tabs in to your account. Xenon stores it in this device’s keychain. Signing out on Kagi ends the link.")
        } footer: {
            if linkRejected {
                Text("That is not a Kagi Session Link. Copy it from Kagi's account settings.").foregroundStyle(.red)
            }
        }
        Section {
            Button("Sign In to Kagi", systemImage: "person.crop.circle") { open(Kagi.signIn) }
            Button("Kagi Settings", systemImage: "slider.horizontal.3") { open(Kagi.settings) }
        } header: {
            SettingHelpLabel(title: "Kagi Account and Bangs",
                             explanation: "Xenon opens built-in and custom shortcuts directly. Edit them in Bangs. All other bangs go to Kagi.")
        }
    }

    func save(_ pasted: String) {
        Task { linkRejected = await !browser.setKagiSession(pasted) }
        sessionLink = ""
    }
}
