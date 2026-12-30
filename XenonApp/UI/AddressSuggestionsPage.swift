import SwiftUI
import XenonCore

/// One connection for every suggestion request, so an answer does not wait on a new one. It keeps no cookies.
private let suggestionSession = URLSession(configuration: .xenonEphemeral())

/// What the address field offers for what has been typed: the sites it points at, then open tabs, searches, and
/// saved and visited pages. It is laid out as `NewTabView` is and takes that page's place while something is typed,
/// on the same ground, so a start page is seen to narrow to the matches. Over a website with no start page behind
/// the field, the website shows through blurred.
struct AddressSuggestionsPage: View {
    @Environment(BrowserStore.self) private var browser
    @ObservedObject var tab: BrowserTab
    @Binding var typed: String
    /// Whether a start page stands behind the field.
    let onStartPage: Bool
    let controlsEdge: VerticalEdge
    let controlsHeight: CGFloat
    let statusLane: CGRect?
    var margins = EdgeInsets()
    @Environment(\.browserTheme) private var theme
    @Environment(\.browserAnimation) private var motion
    @State private var scrolled = false
    @Environment(\.dynamicTypeSize) private var typeSize
    @AppStorage(StartSection.glowKey) private var artwork = true
    /// Puts a search in the address field to be typed on to.
    let fill: (String) -> Void
    /// Ends the typing; called before a chosen row opens.
    let done: () -> Void
    private struct Edit: Equatable {
        let typed: String
        let revision: Int
        let tabID: UUID
        let openTabs: Bool
        let profile: ObjectIdentifier
        let catalog: ObjectIdentifier?
        let bangs: BangPreferences?
        let recent: [String]
    }
    @State private var shortcuts: (edit: Edit, keys: [String])?
    @State private var ranked: (tabID: UUID, revision: Int, results: AddressSuggestions.LocalResults)?
    @State private var matched: (edit: Edit, tabs: [(candidate: OpenTabCandidate, tab: BrowserTab)])?
    @State private var remote = AddressSuggestions.ProviderResults()
    @AppStorage(ToolbarOptions.suggestionsKey) private var searchSuggestions = true
    @AppStorage(ToolbarOptions.pastSearchesKey) private var pastSearches = true
    @AppStorage(ToolbarOptions.openTabsKey) private var openTabs = true

    private var start: String { typed.trimmingCharacters(in: .whitespaces) }

    private var currentEdit: Edit {
        let active = BangResolver.token(in: typed) != nil && browser.profile.restoreSettings == nil
        return Edit(typed: typed, revision: browser.library.suggestionRevision, tabID: tab.id, openTabs: openTabs,
                    profile: ObjectIdentifier(browser.profile), catalog: active ? ObjectIdentifier(BangTable.shared) : nil,
                    bangs: active ? browser.profile.preferences.bangs : nil,
                    recent: active && pastSearches ? browser.library.suggestedActivity(in: tab).bangs : [])
    }

    private var providerURL: URL? {
        AddressSuggestions.ProviderResults.request(for: typed, engine: browser.profile.preferences.searchEngine,
                                                   enabled: searchSuggestions && browser.profile.restoreSettings == nil,
                                                   isPrivate: tab.isPrivate)
    }

    var body: some View {
        let engine = browser.profile.preferences.searchEngine
        let requestURL = providerURL
        let edit = currentEdit
        // Keep this tab's matches through typing, but never show a removed bookmark or cleared visit.
        let local = ranked?.tabID == tab.id && ranked?.revision == edit.revision ? ranked?.results : nil
        let matches = matched?.edit == edit ? matched?.tabs ?? [] : []
        let tabs = matches.filter { $0.tab.url == $0.candidate.url && !browser.privacy.isLocked($0.tab) }
        let sections = AddressSuggestionSections(
            typed: typed, engine: engine, local: local,
            openTabs: tabs.map(\.candidate),
            pastSearches: pastSearches ? browser.library.suggestedActivity(in: tab).searches : [],
            provider: remote.rows(for: requestURL)
        )
        let address = sections.address
        let sites = sections.sites
        let pages = sections.pages
        let searches = sections.searches
        let sky = onStartPage && artwork && address == nil && !sites.isEmpty
        // The Duo leaves space for the heading beside the clock. Keep the tappable tiles below it.
        let inBand = sky && controlsEdge == .bottom
            && BrowserLayout.headingBand(statusLane, accessibilityText: typeSize.isAccessibilitySize)?.minX == 0
        let heading = Text("Sites").font(.title2.bold()).kerning(-0.4)
            .foregroundStyle(sky && !scrolled ? .white : theme.ink)
            .shadow(color: .black.opacity(sky && !scrolled ? 0.4 : 0), radius: 4)
            .accessibilityAddTraits(.isHeader)
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if let token = sections.bang, let bangs = edit.bangs {
                    bangRows(token: token, edit: edit, resolver: BangResolver(bangs: bangs))
                }
                if address != nil {
                    LibraryRow(title: Text(start), detail: "Open Address", symbol: "arrow.up.forward") {
                        choose { browser.navigate(start, in: tab) }
                    }
                    // UI tests time a first request from here, once WebKit can send it and Xenon can allow it at once.
                    .accessibilityIdentifier(tab.readyToLoad ? "OpenAddress.ready" : "OpenAddress")
                    .frame(minHeight: 50)
                }
                if !sites.isEmpty {
                    if !inBand { heading.padding(.bottom, 11) }
                    let columns = BrowserLayout.cardColumns(5, accessibilityText: typeSize.isAccessibilitySize)
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: columns), spacing: 10) {
                        ForEach(sites.prefix(5)) { siteTile($0) }
                    }
                    .frame(maxWidth: 456)
                }
                if !tabs.isEmpty {
                    StartHeading("Open Tabs")
                    ForEach(tabs.map(\.tab)) { other in
                        if let url = other.shownAddress, let host = other.displayHost {
                            LibraryRow(title: other.title, url: url, detail: host, accessory: "square.on.square",
                                       accessoryTitle: "Switch to Tab", suggestion: true) { _ in
                                choose { browser.tabManager.select(other) }
                            }
                            .frame(minHeight: 56)
                            .accessibilityLabel(other.title + ", " + host + ", Switch to Tab")
                        }
                    }
                }
                if !searches.isEmpty {
                    StartHeading("Search").accessibilityLabel(engine.displayName + " Search")
                    ForEach(searches, id: \.query) { search in
                        HStack(spacing: 0) {
                            Button {
                                choose {
                                    // Only the user's own input can invoke a bang or navigate.
                                    if search.query == start { browser.navigate(start, in: tab) }
                                    else { browser.search(search.query, in: tab) }
                                }
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: search.past ? "clock.arrow.circlepath" : "magnifyingglass")
                                        .frame(width: 30).foregroundStyle(theme.tint)
                                    emphasised(search.query).multilineTextAlignment(.leading)
                                }
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .accessibilityLabel(search.query + ", Search")
                            if search.past {
                                BrowserControl(title: "Remove recalled search " + search.query, symbol: "minus.circle") {
                                    browser.library.removePastSearch(search.query)
                                }
                                .foregroundStyle(.secondary)
                            }
                            if search.query != start {
                                BrowserControl(title: "Fill in " + search.query, symbol: "arrow.up.left") {
                                    fill(search.query)
                                }
                                .foregroundStyle(theme.tint)
                            }
                        }
                        if search.query != searches.last?.query { Divider().padding(.leading, 42) }
                    }
                }
                if !pages.isEmpty {
                    StartHeading("Bookmarks and History")
                    ForEach(pages, id: \.url) { page in
                        LibraryRow(title: page.title, url: page.url, accessory: page.symbol, suggestion: true) { url in
                            choose { browser.openLink(url, in: tab) }
                        }
                        .frame(minHeight: 62)
                        if page.url != pages.last?.url { Divider().padding(.leading, 56) }
                    }
                }
            }
            .foregroundStyle(theme.ink)
            .buttonStyle(.plain)
            .padding(.horizontal, 20)
            .padding(.top, inBand ? 0 : 8)
            .padding(.bottom, 16)
            .frame(maxWidth: 700, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .onScrollGeometryChange(for: Bool.self) { geometry in
            geometry.contentOffset.y + geometry.contentInsets.top > 12
        } action: { _, pastTop in scrolled = pastTop }
        // The scroll view normally bleeds under glass and into the keyboard. Only the
        // landscape should extend there, never an interactive result or its text.
        .mask {
            VStack(spacing: 0) {
                LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                    .frame(height: scrolled ? 8 : 0)
                Color.black
                LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                    .frame(height: 10)
            }
        }
        .padding(controlsEdge == .top ? .top : .bottom, controlsHeight)
        .overlay(alignment: .topLeading) {
            if inBand, let statusLane {
                heading.padding(.leading, 20)
                    .frame(width: statusLane.width, height: statusLane.height, alignment: .leading)
                    .offset(x: statusLane.minX, y: statusLane.minY)
                    .opacity(scrolled ? 0 : 1)
                    .allowsHitTesting(false)
                    .animation(motion, value: scrolled)
            }
        }
        .scrollDismissesKeyboard(.never)
        .padding(margins)
        .background {
            if onStartPage {
                StartBackdrop(isPrivate: tab.isPrivate) { palette in
                    if sky {
                        palette.horizon().frame(height: 170 + margins.top)
                            .opacity(scrolled ? 0 : 1)
                            .animation(motion, value: scrolled)
                    }
                }
            } else if theme.reduceTransparency {
                theme.paper.ignoresSafeArea()
            } else {
                Rectangle().fill(theme.increasedContrast ? Material.thick : .regular).ignoresSafeArea()
            }
        }
        .task(id: edit) {
            guard !Task.isCancelled else { return }
            if let token = sections.bang {
                browser.library.endSuggestions(in: tab)
                guard let bangs = edit.bangs else { return }
                let keys = await browser.library.matchingBangs(String(token), resolver: BangResolver(bangs: bangs),
                                                               bangs: bangs, recent: edit.recent)
                guard !Task.isCancelled, currentEdit == edit else { return }
                shortcuts = (edit, keys)
                return
            }
            let work = browser.library.suggestions(for: typed, in: tab)
            let results = await work.value
            guard !work.isCancelled, !Task.isCancelled else { return }
            ranked = (edit.tabID, edit.revision, results)
        }
        .task(id: edit) {
            guard sections.bang == nil, edit.openTabs, !Task.isCancelled else { return }
            let candidates = await browser.library.suggestedTabs(in: tab, matching: typed)
            guard !Task.isCancelled, browser.library.suggestionRevision == edit.revision else { return }
            matched = (edit, candidates.compactMap { match in
                browser.tabManager.tabs.first { $0.id == match.id }.map { (match, $0) }
            })
        }
        // The local sections stay on screen while the provider answers the current edit.
        .task(id: requestURL) {
            guard !Task.isCancelled else { return }
            let request = remote.begin(for: requestURL)
            let rows = await AddressSuggestions.ProviderResults.fetch(requestURL) {
                try await suggestionSession.data(from: $0)
            }
            guard !Task.isCancelled else { return }
            remote.receive(rows, from: request)
        }
    }

    private func accepts(_ edit: Edit) -> Bool {
        !browser.retired && !browser.covered && tab.editingAddress && !browser.privacy.isLocked(tab)
            && (browser.tabManager.selectedTab === tab || browser.tabManager.splitTab === tab) && edit == currentEdit
    }

    @ViewBuilder private func bangRows(token: Substring, edit: Edit, resolver: BangResolver) -> some View {
        let preview = resolver.resolve(edit.typed)
        if let preview, let address = preview.preview(of: tab.cleanLink(preview.url)) {
            let name = preview.shortcut.name
            LibraryRow(title: name, url: preview.url, detail: address, accessory: "arrow.up.forward", suggestion: true) { _ in
                guard accepts(edit), BangResolver(bangs: browser.profile.preferences.bangs).resolve(typed) == preview else { return }
                choose { browser.navigate(edit.typed, in: tab) }
            }
            .frame(minHeight: 56)
            .accessibilityLabel("Open \(name), \(address)")
        }
        if let shortcuts, shortcuts.edit == edit {
            if shortcuts.keys.isEmpty && preview == nil {
                Text("No matching shortcuts").foregroundStyle(theme.detailInk).padding(.vertical)
            } else if !shortcuts.keys.isEmpty {
                StartHeading("Bangs")
                ForEach(shortcuts.keys, id: \.self) { key in
                    if let bang = resolver[key] {
                        let trigger = resolver.displayKeys(for: bang, query: String(token)).primary
                        let symbol = edit.bangs?.favorites.contains(key) == true ? "star.fill" : "arrow.up.left"
                        LibraryRow(title: Text("\(Text(verbatim: trigger).bold().foregroundStyle(theme.tint))  \(bang.name)"),
                                   symbol: symbol, minimumHeight: 48) {
                            guard accepts(edit) else { return }
                            fill(BangResolver.filling(token, with: trigger))
                            browser.haptics.play(.tap)
                        }
                        .accessibilityLabel("Fill in \(trigger), \(bang.name)")
                    }
                }
            }
        }
    }

    private func choose(_ open: () -> Void) {
        done()
        open()
    }

    /// A site's own icon is asked for only when the user has been there, and never from a private tab: asking a
    /// site they have not visited would tell it that its name was typed.
    private func icon(for site: SiteSuggestion, size: CGFloat) -> some View {
        IconTile(url: site.isOwn && !tab.isPrivate ? IconTile.siteIcon(host: site.url.host) : nil,
                 site: AddressSuggestions.site(of: site.url), initial: site.name.prefix(1).uppercased(), size: size)
    }

    /// A site as Favorites shows one.
    private func siteTile(_ site: SiteSuggestion) -> some View {
        let name = IconTile.bundled[site.host]?.name ?? site.name
        return Button { choose { browser.openLink(site.url, in: tab) } } label: {
            StartTile(title: name) { icon(for: site, size: 56) }.frame(maxWidth: .infinity)
        }
        .accessibilityLabel(name + ", " + site.host)
        .help(site.host)
    }

    /// A suggestion with what was typed in full strength and the rest of it quieter.
    private func emphasised(_ query: String) -> Text {
        guard query.count > start.count, query.lowercased().hasPrefix(start.lowercased()) else { return Text(query) }
        return Text("\(Text(query.prefix(start.count)))\(Text(query.dropFirst(start.count)).foregroundStyle(.secondary))")
    }
}
