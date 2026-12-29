import SwiftUI
import XenonCore

struct UnrecordedSitesSettings: View {
    @Environment(BrowserStore.self) private var browser
    @State private var address = ""

    private var candidate: String? {
        PrivacySettings.unrecordedCandidate(address, existing: browser.profile.unrecordedSites)
    }

    private func add() {
        guard let candidate else { return }
        browser.privacy.addUnrecordedSite(candidate)
        address = ""
    }

    var body: some View {
        if browser.privacy.unrecordedSitesLocked {
            PrivateLock(title: "Unrecorded Sites Are Locked", unlock: browser.privacy.unlockUnrecordedSites)
                .onAppear { address = "" }
        } else {
            Form {
                Section {
                    HStack {
                        TextField("Website address", text: $address)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .submitLabel(.done)
                            .onSubmit(add)
                        BrowserControl(title: "Add website", symbol: "plus", feedback: .actionOwned, action: add)
                            .frame(width: 44, height: 44)
                            .disabled(candidate == nil)
                    }
                    let sites = browser.profile.unrecordedSites.sorted()
                    ForEach(sites, id: \.self) { host in
                        Text(host).privacySensitive()
                    }
                    .onDelete { indices in
                        for index in indices { Task { await browser.privacy.removeUnrecordedSite(sites[index]) } }
                    }
                } header: {
                    SettingHelpLabel(title: "Excluded Websites",
                                     explanation: "These sites and their subdomains stay out of History and Recently Closed. Adding a site removes earlier visits, too.")
                }
                Section {
                    Toggle(SettingsPage.Control.excludeAdultSites, isOn: Binding { browser.privacy.excludeAdultSites } set: {
                        browser.privacy.setExcludeAdultSites($0)
                    })
                    .settingHelp(SettingsPage.Control.excludeAdultSites,
                                 "Checks addresses on this device against the OISD list. Matching sites stay out of History and Recently Closed. The list can miss sites.")
                }
                Section {
                    PrivateLockToggle(.unrecordedSites)
                }
            }
        }
    }
}
