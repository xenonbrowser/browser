import SwiftUI
import XenonCore

/// Settings: which links leave Xenon for another app.
struct OpenLinksSettings: View {
    let fromPrivate: Bool
    @Environment(BrowserStore.self) private var browser
    @Environment(\.browserAnimation) private var motion
    @State private var expanded: String?
    @State private var query = ""
    @State private var confirmsReset = false

    var body: some View {
        Form {
            Section {
                others(Bindable(browser)[editing: \.linkRules].otherSites)
                NavigationLink(SettingsPage.Control.yourApps) { YourApps(fromPrivate: fromPrivate).settingsPage(SettingsPage.Control.yourApps) }
            } header: {
                SettingHelpLabel(title: "Site Links",
                                 explanation: "Ask lets you decide before opening web links in an app. Allow skips the prompt. Deny keeps links in Xenon. Saved site choices override this default.")
            }
            Section {
                others(Bindable(browser)[editing: \.linkRules].otherSchemes)
            } header: {
                SettingHelpLabel(title: "Pages Opening Apps",
                                 explanation: "Links such as mailto: can open another app. Ask checks with you first. Allow opens the app directly. Deny blocks the handoff. Saved choices override this default.")
            }
            saved(SettingsPage.Control.savedSites, rules: browser.profile.linkRules.sites,
                  match: { site, rule in site + " " + (rule.app ?? "") },
                  remove: { browser[editing: \.linkRules].sites[$0] = nil }) { site in
                let rule = browser.profile.linkRules.sites[site]
                answer(site, choice: Binding { browser.profile.linkRules.sites[site]?.choice ?? .ask }
                       set: { browser[editing: \.linkRules].setSiteChoice($0, for: site) },
                       yes: "Open in \(rule?.app ?? "App")", no: "Open in Xenon")
            }
            saved(SettingsPage.Control.savedSchemes, rules: browser.profile.linkRules.schemes,
                  match: { scheme, _ in scheme + "://" },
                  remove: { browser[editing: \.linkRules].schemes[$0] = nil }) { scheme in
                answer("\(scheme)://", choice: Binding { browser.profile.linkRules.schemes[scheme] ?? .ask }
                       set: { browser[editing: \.linkRules].setSchemeChoice($0, for: scheme) },
                       yes: "Allow", no: "Deny")
            }
            Button(SettingsPage.Control.resetLinks, systemImage: "arrow.counterclockwise", role: .destructive) {
                confirmsReset = true
            }
        }
        .task { browser.findInstalledApps() }
        .onChange(of: browser.profile.linkRules.sites.isEmpty && browser.profile.linkRules.schemes.isEmpty) { _, empty in
            if empty { expanded = nil; query = "" }
        }
        .alert("Reset all app link settings?", isPresented: $confirmsReset) {
            Button("Reset All", role: .destructive) {
                guard !browser.retired else { return }
                let changed = browser.profile.linkRules != LinkRules()
                browser.profile.resetLinkRules()
                if changed { browser.haptics.play(.discard) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Saved site and scheme choices and apps you added will be removed.")
        }
    }

    /// Keep both defaults above the exceptions. Only the open list needs to sort its keys.
    @ViewBuilder private func saved<Value, Row: View>(_ title: String, rules: [String: Value],
                                                       match: @escaping (String, Value) -> String,
                                                       remove: @escaping (String) -> Void,
                                                       @ViewBuilder row: @escaping (String) -> Row) -> some View {
        if !rules.isEmpty {
            Section {
                DisclosureGroup(isExpanded: Binding { expanded == title } set: { open in
                    query = ""
                    withAnimation(motion) { expanded = open ? title : nil }
                    browser.haptics.play(.tap)
                }) {
                    if expanded == title {
                        let keys = rules.compactMap { key, value in
                            query.isEmpty || match(key, value).localizedStandardContains(query) ? key : nil
                        }.sorted()
                        if rules.count > 4 || !query.isEmpty {
                            SheetSearchField(prompt: "Filter choices", query: $query, focusOnAppear: false)
                        }
                        if keys.isEmpty { Text("No matching choices").foregroundStyle(.secondary) }
                        ForEach(keys, id: \.self) { key in
                            row(key)
                                .privacySensitive()
                                .swipeActions {
                                    Button("Delete", systemImage: "trash", role: .destructive) { remove(key) }
                                }
                        }
                    }
                } label: {
                    LabeledContent(title, value: rules.count.formatted())
                }
            }
        }
    }

    private func answer(_ title: String, choice: Binding<LinkChoice>, yes: String, no: String) -> some View {
        Picker(title, selection: choice) {
            Text("Ask").tag(LinkChoice.ask)
            Text(yes).tag(LinkChoice.allow)
            Text(no).tag(LinkChoice.deny)
        }
    }

    private func others(_ choice: Binding<LinkChoice>) -> some View {
        LabeledContent("Default") {
            Picker("Default", selection: choice) {
                ForEach(LinkChoice.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
        }
    }
}

private struct YourApps: View {
    let fromPrivate: Bool
    @State private var catalog: [LinkApp] = []
    @Environment(BrowserStore.self) private var browser
    @State private var search = ""

    var body: some View {
        Form {
            Section {
                // An app that only names a scheme, like Mail, has no site to be offered for.
                ForEach(catalog.filter { !$0.sites.isEmpty && (search.isEmpty || $0.name.localizedCaseInsensitiveContains(search)) }) { app in
                    let detected = browser.installedApps.contains(app.name)
                    Toggle(isOn: Binding { browser.profile.linkRules.offers(app, installed: browser.installedApps) } set: { on in
                        // The same as without a choice needs no note of its own.
                        browser[editing: \.linkRules].offered[app.name] = on == (detected || app.isTried) ? nil : on
                    }) {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(app.name)
                                Text(detected ? "Found" : browser.profile.linkRules.offered[app.name] == true ? "Added by you"
                                     : app.detect == true ? "Not found" : "Not checked")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        } icon: {
                            IconTile.app(app, isPrivate: fromPrivate, size: 32)
                        }
                    }
                }
            } header: {
                SettingHelpLabel(title: "Available Apps",
                                 explanation: "iOS lets Xenon check for only a few apps. Xenon offers the others too, and opens the page itself if the app is missing. Turn an app off to leave it out.")
            }
        }
        .listFilter("Search apps", query: $search)
        .task {
            browser.findInstalledApps()
            catalog = await LinkApp.loadedCatalog()
        }
    }
}
