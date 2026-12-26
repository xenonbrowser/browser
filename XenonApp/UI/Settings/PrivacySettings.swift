import SwiftUI
import WebKit
import XenonCore

func blockerToggle(_ level: Binding<ShieldLevel>) -> some View {
    Toggle("Block Ads and Trackers", isOn: Binding {
        level.wrappedValue != .off
    } set: { level.wrappedValue = $0 ? .standard : .off })
}

struct CookiePopupToggle: View {
    @EnvironmentObject private var browser: BrowserStore
    @AppStorage(BrowserTab.cookiePopupsKey) private var enabled = BrowserTab.cookiePopupsDefault
    var showsHelp = false

    var body: some View {
        let title = "Answer Cookie Popups"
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
        .onChange(of: enabled) { browser.refreshPrivacy() }
    }
}

struct PrivacySettingsPage: View {
    @EnvironmentObject private var browser: BrowserStore
    @State private var confirmsClear = false
    @State private var isClearing = false

    var body: some View {
        Form {
            Section {
                blockerToggle($browser.preferences.privacy.shieldLevel)
                PrivacyControls.globalControl($browser.preferences.privacy.sendGlobalPrivacyControl)
                PrivacyControls.trackingToggle($browser.preferences.privacy.stripTrackingParameters, showsHelp: true)
                CookiePopupToggle(showsHelp: true)
                NavigationLink("Filter Lists") {
                    Form {
                        PrivacyControls()
                        FilterListSections(lists: browser.filterLists)
                        if let error = browser.privacyError { Text(error).foregroundStyle(.red) }
                    }
                    .settingsPage("Filter Lists")
                }
            }
            Section {
                NavigationLink("Unrecorded Sites") {
                    UnrecordedSitesSettings().settingsPage("Unrecorded Sites")
                }
                PrivateLockToggle(.history)
                NavigationLink("Website Data") { WebsiteDataSettings().settingsPage("Website Data") }
                Button("Clear History and Website Data", role: .destructive) { confirmsClear = true }
                    .disabled(isClearing)
            }
        }
        .confirmationDialog("Clear history, cookies, caches, and website storage?", isPresented: $confirmsClear,
                            titleVisibility: .visible) {
            Button("Clear History and Website Data", role: .destructive) {
                isClearing = true
                Task {
                    await browser.clearHistoryAndWebsiteData()
                    isClearing = false
                }
            }
        }
    }
}

private struct FilterListSections: View {
    @EnvironmentObject private var browser: BrowserStore
    @ObservedObject var lists: FilterLists

    var body: some View {
        ForEach(FilterLists.Source.Group.allCases, id: \.self) { group in
            Section(group.rawValue) {
                ForEach(lists.sources.filter { $0.group == group }) { source in
                    Toggle(isOn: Binding {
                        lists.isEnabled(source)
                    } set: { enabled in
                        Task { await browser.setFilter(source, enabled: enabled) }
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
            .disabled(!group.allowed(by: browser.preferences.privacy))
        }
    }
}

struct PrivateLockToggle: View {
    enum Kind { case privateTabs, unrecordedSites, history }
    @EnvironmentObject private var browser: BrowserStore
    @AppStorage private var locks: Bool
    private let kind: Kind

    init(_ kind: Kind = .privateTabs) {
        self.kind = kind
        let key = switch kind {
        case .privateTabs: BrowserStore.privateLockKey
        case .unrecordedSites: BrowserStore.unrecordedSitesLockKey
        case .history: BrowserStore.historyLockKey
        }
        _locks = AppStorage(wrappedValue: false, key)
    }

    var body: some View {
        let title = switch kind {
        case .privateTabs: "Lock Private Tabs with "
        case .unrecordedSites: "Lock with "
        case .history: "Lock History with "
        }
        Toggle(title + PrivateLock.method.name, isOn: Binding { locks } set: { on in
            Task {
                switch kind {
                case .privateTabs: await browser.setPrivateLock(on)
                case .unrecordedSites: await browser.setUnrecordedSitesLock(on)
                case .history: await browser.setHistoryLock(on)
                }
            }
        })
    }
}

private struct UnrecordedSitesSettings: View {
    @EnvironmentObject private var browser: BrowserStore
    @State private var address = ""

    private var candidate: String? {
        guard let result = BrowserAddressResolver(savedLink: true).resolveDetailed(address), result.kind == .direct,
              let host = result.url.host, !host.isEmpty, !browser.isManuallyUnrecorded(result.url) else { return nil }
        return host
    }

    private func add() {
        guard let candidate else { return }
        browser.addUnrecordedSite(candidate)
        address = ""
    }

    var body: some View {
        if browser.unrecordedSitesLocked {
            PrivateLock(title: "Unrecorded Sites Are Locked", unlock: browser.unlockUnrecordedSites)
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
                    let sites = browser.unrecordedSites.sorted()
                    ForEach(sites, id: \.self) { host in
                        Text(host).privacySensitive()
                    }
                    .onDelete { indices in
                        for index in indices { Task { await browser.removeUnrecordedSite(sites[index]) } }
                    }
                } header: {
                    SettingHelpLabel(title: "Excluded Websites",
                                     explanation: "These sites and their subdomains stay out of History and Recently Closed. Adding a site removes earlier visits, too.")
                }
                Section {
                    Toggle("Automatically Exclude Adult Sites", isOn: Binding { browser.excludeAdultSites } set: {
                        browser.setExcludeAdultSites($0)
                    })
                    .settingHelp("Automatically Exclude Adult Sites",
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
    @EnvironmentObject private var browser: BrowserStore
    @AppStorage(BrowserStore.privateBlockingKey) private var blocks = true
    @AppStorage(BrowserTab.privateDarkPagesKey) private var darkPages = false

    var body: some View {
        Form {
            Section { PrivateThemeLink() }
            Section {
                Toggle("Always Open Private Tabs", isOn: Binding { browser.alwaysOpenPrivateTabs } set: {
                    browser.setAlwaysOpenPrivateTabs($0)
                })
                .settingHelp("Always Open Private Tabs",
                             "Links from other apps, widgets, Shortcuts and bookmarks open in private tabs. These visits won’t appear in History.")
                Toggle("Show Favorites in Private Search", isOn: Binding { browser.showsFavoritesInPrivate } set: {
                    browser.setShowsFavoritesInPrivate($0)
                })
            }
            Section {
                Toggle("Block Ads and Trackers", isOn: $blocks)
                settingToggle("Dark Pages", isOn: $darkPages,
                    "Turns bright pages dark in private tabs even in Light Mode. Turn this off to follow Website Settings.")
            }
            Section {
                PrivateLockToggle()
                    .settingHelp("Lock Private Tabs with " + PrivateLock.method.name,
                                 "Requires authentication to reopen existing private tabs when you return. You can still start a new private search.")
            }
        }
        .onChange(of: blocks) { browser.refreshPrivacy() }
    }
}

/// What sites have stored on this device, removable site by site.
private struct WebsiteDataSettings: View {
    @EnvironmentObject private var browser: BrowserStore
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
                Task { await browser.clearWebsiteData(for: removed) }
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
            records = await browser.websiteData().sorted { $0.displayName < $1.displayName }
            loaded = true
        }
    }
}
