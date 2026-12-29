import SwiftUI
import XenonCore

/// Place a page prompt or notice at its chosen edge, clear of the floating controls.
struct PagePromptLayout: Layout {
    let atBottom: Bool
    let toolbar: CGRect?
    let bar: Bool
    var noticeCenter: CGFloat?

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let card = subviews.first else { return }
        var area = bounds
        // A bottom toolbar can share the row with the address, shifting its center.
        if let noticeCenter {
            let center = bounds.minX + noticeCenter
            let radius = min(center - bounds.minX, bounds.maxX - center)
            area = CGRect(x: center - radius, y: bounds.minY, width: 2 * radius, height: bounds.height)
        }
        if let toolbar {
            let obstacle = toolbar.offsetBy(dx: bounds.minX, dy: bounds.minY)
            let size = card.sizeThatFits(ProposedViewSize(width: area.width, height: nil))
            let frame = CGRect(x: area.midX - size.width / 2, y: atBottom ? area.maxY - size.height : area.minY,
                               width: size.width, height: size.height)
            if frame.intersects(obstacle) {
                area = bounds
                if bar {
                    area.size.height = max(0, obstacle.minY - bounds.minY)
                } else if obstacle.midX < bounds.midX {
                    area.origin.x = obstacle.maxX
                    area.size.width = max(0, bounds.maxX - obstacle.maxX)
                } else {
                    area.size.width = max(0, obstacle.minX - bounds.minX)
                }
                // A notice can be much smaller than its container. Offer it equal margins
                // before giving it the wider, off-center space beside the rail.
                if noticeCenter != nil, !bar {
                    let margin = bounds.width - area.width
                    let centered = bounds.insetBy(dx: margin, dy: 0)
                    let fit = card.sizeThatFits(ProposedViewSize(width: centered.width, height: nil))
                    if fit.width <= centered.width && fit.height <= size.height {
                        area = centered
                    }
                }
            }
        }
        card.place(at: CGPoint(x: area.midX, y: atBottom ? area.maxY : area.minY),
                   anchor: atBottom ? .bottom : .top, proposal: ProposedViewSize(width: area.width, height: nil))
    }
}

/// Both the window's incoming-link alert and the page's decision card
/// must authenticate the same destination before handing off the address.
struct ProfilePromptActions: View {
    @Environment(BrowserStore.self) private var browser
    @EnvironmentObject private var scene: BrowserScene
    let prompt: BrowserStore.ProfilePrompt

    var body: some View {
        Button("Open in " + prompt.target.name) {
            browser.profilePrompt = nil
            Task {
                guard scene.browser === browser, let profiles = browser.profiles,
                      !browser.isBackgrounded, !profiles.isLocked(browser.profileScene),
                      profiles.resolve(prompt.target.routingID) == prompt.target else { return }
                await scene.select(prompt.target.id, opening: prompt.entry, suggested: !prompt.explicit)
            }
        }
        Button("Open in This Profile") {
            browser.profilePrompt = nil
            browser.openHere(prompt)
        }
    }
}

/// A question belonging to the current page, at the opposite edge from the address.
struct PagePromptCard: View {
    @ObservedObject var tab: BrowserTab
    @Environment(BrowserStore.self) private var browser
    @State private var chosen: String?
    /// The link being opened, so that a second tap does not open it twice.
    @State private var opening: URL?
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        if let prompt = browser.profilePrompt, prompt.sourceID == tab.id {
            card(close: { browser.profilePrompt = nil }) {
                ProfileIcon(item: prompt.target, size: 40).accessibilityHidden(true)
            } message: {
                Text("Switch Profile?").font(.headline)
                Text(BrowserProfiles.host(prompt.url) ?? "New Tab")
                    .font(.subheadline).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } answers: {
                ProfilePromptActions(prompt: prompt)
            }
        } else if let id = tab.formReload {
            let cancel = { tab.answerFormReload(id, send: false) }
            card(close: cancel) {
                Image(systemName: "arrow.clockwise").font(.title2).accessibilityHidden(true)
            } message: {
                Text("Send this form again?").font(.headline).fixedSize(horizontal: false, vertical: true)
            } answers: {
                Button("Cancel", role: .cancel, action: cancel)
                Button("Send Again") { tab.answerFormReload(id, send: true) }.buttonStyle(.borderedProminent)
            }
        } else if let prompt = tab.linkPrompt {
            let app = prompt.apps.first { $0.name == chosen } ?? prompt.apps.first
            let failed = prompt.failed, openOnce = "Open Once"
            card(close: { tab.linkPrompt = nil }) {
                IconTile.app(app, isPrivate: tab.isPrivate, size: 48)
            } message: {
                question(prompt, app: app).fixedSize(horizontal: false, vertical: true)
                if prompt.isScheme, !failed {
                    Text(verbatim: prompt.url.absoluteString)
                        .font(.subheadline).foregroundStyle(.secondary)
                        .lineLimit(2).truncationMode(.middle).textSelection(.disabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if prompt.apps.count > 1, !failed {
                    Picker("App", selection: Binding { app?.name ?? "" } set: { chosen = $0 }) {
                        ForEach(prompt.apps) { Text($0.name).tag($0.name) }
                    }
                    .labelsHidden()
                    .padding(.leading, -12)
                }
            } answers: {
                Button(openOnce) { open(prompt, in: app, always: false) }.buttonStyle(.borderedProminent)
                    .accessibilityHint("Opens this link in \(app?.name ?? "the app") this time only")
                // A private tab's answer is not kept, so it has only the one.
                if !tab.isPrivate {
                    Button("Always Open") { open(prompt, in: app, always: true) }
                        .accessibilityHint("Opens these links in \(app?.name ?? "the app") from now on")
                    Button("Never") {
                        if browser.profile.linkRules.canAnswer(prompt) {
                            browser[editing: \.linkRules].remember(opens: false, in: app, for: prompt)
                        }
                        tab.linkPrompt = nil
                    }
                    .accessibilityHint("Keeps these links in Xenon from now on")
                }
            }
            .noticeLifetime(failed ? .appLinkFailure : nil, id: failed ? AnyHashable(tab.linkFailure) : AnyHashable(prompt.id),
                            says: failed ? failure(app) : nil, action: openOnce) {
                if tab.linkPrompt == prompt { tab.linkPrompt = nil }
            }
        } else if let theme = tab.offeredTheme {
            card(close: { tab.offeredTheme = nil }) {
                Image("XeIconPreview").resizable().frame(width: 48, height: 48).accessibilityHidden(true)
            } message: {
                Text("\(theme.rawValue) unlocked").font(.headline)
                Text("Switch themes now? The Xe icon is available in Settings under App Icon.")
                    .font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } answers: {
                Button("Use Theme", action: tab.acceptThemeOffer).buttonStyle(.borderedProminent)
                Button("Not Now") { tab.offeredTheme = nil }
            }
        }
    }

    private func card(close: @escaping () -> Void, @ViewBuilder icon: () -> some View,
                      @ViewBuilder message: () -> some View, @ViewBuilder answers: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                icon()
                VStack(alignment: .leading, spacing: 2, content: message)
                Spacer(minLength: 0)
                BrowserControl(dismissing: "Close", action: close)
                    .padding(-10)
            }
            if browser.profilePrompt?.sourceID == tab.id || tab.formReload != nil || tab.linkPrompt?.failed != true {
                // Keep the answers legible at accessibility sizes.
                let large = typeSize.isAccessibilitySize || browser.profilePrompt?.sourceID == tab.id
                let layout = large ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
                layout { answers() }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .lineLimit(large ? nil : 1)
            }
        }
        .padding(16)
        .frame(maxWidth: 420)
        .xenonPanel(material: .regularMaterial)
        .shadow(color: .black.opacity(0.13), radius: 8, y: 2)
        .padding(12)
    }

    private func question(_ prompt: LinkPrompt, app: LinkApp?) -> Text {
        let name = app?.name ?? "another app"
        if prompt.failed { return Text(failure(app)) }
        return prompt.isScheme
            ? Text("Open \(Text(prompt.key + "://").bold()) links in \(name)?")
            : Text("Open links to \(Text(prompt.key).bold()) in \(name)?")
    }

    private func failure(_ app: LinkApp?) -> String {
        app.map { "\($0.name) did not open this link." } ?? "No app opened this link."
    }

    private func open(_ prompt: LinkPrompt, in app: LinkApp?, always: Bool) {
        guard opening != prompt.url else { return }
        opening = prompt.url
        Task {
            defer { opening = nil }
            guard tab.linkPrompt == prompt, browser.profile.linkRules.canAnswer(prompt) else { return }
            let opened = await browser.open(prompt, in: app, always: always) { tab.linkPrompt == prompt }
            guard tab.linkPrompt == prompt else { return }
            if opened { tab.linkPrompt = nil } else { tab.linkPrompt?.failed = true }
        }
    }
}

/// Settings: which links leave Xenon for another app.
struct OpenLinksSettings: View {
    let fromPrivate: Bool
    @Environment(BrowserStore.self) private var browser
    @State private var confirmsReset = false

    var body: some View {
        Form {
            Section {
                ForEach(browser.profile.linkRules.sites.keys.sorted(), id: \.self) { site in
                    let rule = browser.profile.linkRules.sites[site]
                    answer(site, choice: Binding { browser.profile.linkRules.sites[site]?.choice ?? .ask }
                           set: { browser[editing: \.linkRules].setSiteChoice($0, for: site) },
                           yes: "Open in \(rule?.app ?? "App")", no: "Open in Xenon")
                }
                .onDelete { rows in
                    let sites = browser.profile.linkRules.sites.keys.sorted()
                    rows.forEach { browser[editing: \.linkRules].sites[sites[$0]] = nil }
                }
                others(Bindable(browser)[editing: \.linkRules].otherSites)
                NavigationLink("Your Apps") { YourApps(fromPrivate: fromPrivate).settingsPage("Your Apps") }
            } header: {
                SettingHelpLabel(title: "Site Links",
                                 explanation: "Ask lets you decide before opening web links in an app. Allow skips the prompt. Deny keeps links in Xenon. Saved site choices override Other links.")
            }
            Section {
                ForEach(browser.profile.linkRules.schemes.keys.sorted(), id: \.self) { scheme in
                    answer("\(scheme)://",
                           choice: Binding { browser.profile.linkRules.schemes[scheme] ?? .ask }
                               set: { browser[editing: \.linkRules].setSchemeChoice($0, for: scheme) },
                           yes: "Allow", no: "Deny")
                }
                .onDelete { rows in
                    let schemes = browser.profile.linkRules.schemes.keys.sorted()
                    rows.forEach { browser[editing: \.linkRules].schemes[schemes[$0]] = nil }
                }
                others(Bindable(browser)[editing: \.linkRules].otherSchemes)
            } header: {
                SettingHelpLabel(title: "Pages Opening Apps",
                                 explanation: "Links such as mailto: can open another app. Ask checks with you first. Allow opens the app directly. Deny blocks the handoff. Saved choices override Other links.")
            }
            Button("Reset All App Link Settings", systemImage: "arrow.counterclockwise", role: .destructive) {
                confirmsReset = true
            }
        }
        .task { browser.findInstalledApps() }
        .alert("Reset all app link settings?", isPresented: $confirmsReset) {
            Button("Reset All", role: .destructive) {
                if !browser.retired { browser.profile.resetLinkRules() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Saved site and scheme choices and apps you added will be removed.")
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
        LabeledContent("Other links") {
            Picker("Other links", selection: choice) {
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
                        // The same as what iOS reports needs no note of its own.
                        browser[editing: \.linkRules].offered[app.name] = on == detected ? nil : on
                    }) {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(app.name)
                                Text(detected ? "Found" : browser.profile.linkRules.offered[app.name] == true
                                     ? "Added by you" : "Not found")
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
                                 explanation: "Xenon can’t detect every installed app. Turn one on to include it when you open links.")
            }
        }
        .searchable(text: $search)
        .task {
            browser.findInstalledApps()
            catalog = await LinkApp.loadedCatalog()
        }
    }
}
