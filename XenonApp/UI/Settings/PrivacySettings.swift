import SwiftUI
import WebKit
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
    @State private var confirmsClear = false
    @State private var isClearing = false

    var body: some View {
        @Bindable var browser = browser
        Form {
            Section {
                blockerToggle($browser[editing: \.preferences].privacy.shieldLevel)
                PrivacyControls.globalControl($browser[editing: \.preferences].privacy.sendGlobalPrivacyControl)
                PrivacyControls.trackingToggle($browser[editing: \.preferences].privacy.stripTrackingParameters, showsHelp: true)
                CookiePopupToggle(showsHelp: true)
                NavigationLink(SettingsPage.Control.filterLists) {
                    Form {
                        PrivacyControls()
                        FilterListSections(lists: browser.profile.filterLists)
                        if let error = browser.privacy.privacyError { Text(error).foregroundStyle(.red) }
                    }
                    .settingsPage(SettingsPage.Control.filterLists)
                }
            }
            Section {
                NavigationLink(SettingsPage.Control.unrecordedSites) {
                    UnrecordedSitesSettings().settingsPage(SettingsPage.Control.unrecordedSites)
                }
                PrivateLockToggle(.history)
                BrowsingTotalsToggle()
                NavigationLink(SettingsPage.Control.websiteData) { WebsiteDataSettings().settingsPage(SettingsPage.Control.websiteData) }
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
            Xenon counts things like pages, searches, time and the sites you visit each day, for features and \
            troubleshooting on your device. The stats stay on this device and in its backups. Xenon’s developers never \
            receive them. Private tabs and Unrecorded Sites are never counted, and clearing your history removes the \
            site names.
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

private struct FilterListSections: View {
    @Environment(BrowserStore.self) private var browser
    @ObservedObject var lists: FilterLists

    var body: some View {
        ForEach(FilterLists.Source.Group.allCases, id: \.self) { group in
            Section(group.rawValue) {
                ForEach(lists.sources.filter { $0.group == group }) { source in
                    Toggle(isOn: Binding {
                        lists.isEnabled(source)
                    } set: { enabled in
                        Task { await browser.privacy.setFilter(source, enabled: enabled) }
                    }) {
                        Text(source.name)
                        if lists.pending.contains(source.id) {
                            Text("Updating…")
                        } else if lists.failed.contains(source.id) {
                            Text("Update failed. Switch off and on to retry.")
                        } else if let edition = lists.edition(for: source) {
                            Text("Version \(edition.version)\nUpdated \(edition.updated.formatted(date: .abbreviated, time: .shortened))")
                        } else {
                            Text(lists.isEnabled(source) ? "Preparing…" : "Not downloaded")
                        }
                    }
                }
            }
            .disabled(!group.allowed(by: browser.profile.preferences.privacy))
        }
    }
}

struct PrivateLockToggle: View {
    enum Kind { case privateTabs, unrecordedSites, history }
    @Environment(BrowserStore.self) private var browser
    @AppStorage private var locks: Bool
    private let kind: Kind

    init(_ kind: Kind = .privateTabs) {
        self.kind = kind
        let key = switch kind {
        case .privateTabs: PrivacyController.privateLockKey
        case .unrecordedSites: PrivacyController.unrecordedSitesLockKey
        case .history: PrivacyController.historyLockKey
        }
        _locks = AppStorage(wrappedValue: false, key)
    }

    var body: some View {
        let title = switch kind {
        case .privateTabs: SettingsPage.Control.lockPrivateTabs + " with "
        case .unrecordedSites: "Lock with "
        case .history: SettingsPage.Control.lockHistory + " with "
        }
        Toggle(title + PrivateLock.method.name, isOn: Binding { locks } set: { on in
            Task {
                switch kind {
                case .privateTabs: await browser.privacy.setPrivateLock(on)
                case .unrecordedSites: await browser.privacy.setUnrecordedSitesLock(on)
                case .history: await browser.privacy.setHistoryLock(on)
                }
            }
        })
    }
}

private struct UnrecordedSitesSettings: View {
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
                        "Use Website Settings follows your usual choices. Sites you turned off stay off in every mode. You can turn Dark Page on for one site until you close its private tab.")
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

/// What sites have stored on this device, removable site by site.
private struct WebsiteDataSettings: View {
    @Environment(BrowserStore.self) private var browser
    @State private var records: [WKWebsiteDataRecord] = []
    @State private var loaded = false
    var body: some View {
        Form {
            ForEach(records, id: \.displayName) { record in
                LabeledContent(record.displayName, value: record.dataTypes.count == 1 ? "1 kind" : "\(record.dataTypes.count) kinds")
            }
            .onDelete { offsets in
                let removed = offsets.map { records[$0] }
                records.remove(atOffsets: offsets)
                Task { await browser.library.clearWebsiteData(for: removed) }
            }
        }
        .overlay {
            if loaded, records.isEmpty {
                ContentUnavailableView {
                    EmptyScene(symbol: "externaldrive.fill")
                    Text("No website data")
                } description: {
                    Text("Sites have stored nothing on this device.")
                }
            }
        }
        .task {
            records = await browser.library.websiteData().sorted { $0.displayName < $1.displayName }
            loaded = true
        }
    }
}
