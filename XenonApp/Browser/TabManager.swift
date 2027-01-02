import Foundation
import UIKit
import WebKit
import XenonCore
import os

/// One window's tabs, tab groups, split view and saved session.
@MainActor @Observable
final class TabManager {
    @ObservationIgnored private unowned let browser: BrowserStore
    private let profile: BrowserStore.Profile
    private typealias Keys = BrowserStore.Keys

    init(browser: BrowserStore) {
        self.browser = browser
        profile = browser.profile
        recentlyClosed = []
        groups = []
    }

    /// Shows a start page at once and brings the saved tabs back behind it. Called once the window is complete,
    /// because a new tab reads the window back.
    func begin() {
        let start = browser.makeTab()
        tabs = [start]
        selectedTabID = start.id
        let session = browser.session
        let source = BrowserStore.SnapshotReader(defaults: profile.defaults)
        // A window closed just before this one can still be moving its lists into this window's slot.
        let moving = profile.closedWindowMove
        removedDuringRestore = profile.closedRanges.removeValue(forKey: session.closed)?.dates ?? []
        restoreMetadata = Task { [browser] in
            await moving?.value
            let savedGroups: [TabGroup]? = profile.snapshots.pendingValue(forKey: session.groups)
            let savedClosed: [ClosedTab]? = profile.snapshots.pendingValue(forKey: session.closed)
            let ((priorGroups, priorClosed), reader) = await source.readLists { reader in
                (savedGroups ?? reader.read([TabGroup].self, key: session.groups) ?? [],
                 savedClosed ?? reader.read([ClosedTab].self, key: session.closed) ?? [])
            }
            await profile.restoreSettings?.value
            restoreMetadata = nil
            guard !browser.discarded else { return }
            reader.reportDamage(excluding: clearedDuringRestore || !removedDuringRestore.isEmpty ? session.closed : nil)
            let addedGroups = !groups.isEmpty
            groups = priorGroups + groups
            if addedGroups { profile.snapshots.save(groups, key: session.groups) }
            if clearedDuringRestore {
                profile.snapshots.save(recentlyClosed, key: session.closed)
            } else {
                let prior = priorClosed.filter { !$0.closed(in: removedDuringRestore) }
                removedDuringRestore.removeAll()
                let changed = !recentlyClosed.isEmpty || prior.count != priorClosed.count
                let merged = Self.newestFirst(recentlyClosed + prior)
                recentlyClosed = profile.closedTabs(for: session.closed, restoring: merged)
                if changed { profile.snapshots.save(recentlyClosed, key: session.closed) }
            }
        }
        let request = launchPictureRequest
        let generation = start.snapshots.previewGeneration
        let previews = start.snapshots.previewsEnabled
        restoreSession = Task { [browser] in
            await moving?.value
            let pending: [SavedTab]? = browser.profile.snapshots.pendingValue(forKey: session.tabs)
            let ((picture, saved), reader) = await source.readLists { reader in
                (previews ? reader.picture(for: session) : nil, pending ?? reader.tabs(key: session.tabs))
            }
            await browser.tabManager.restoreMetadata?.value
            guard !browser.discarded else { return }
            reader.reportDamage()
            await browser.tabManager.restore(saved, replacing: start, picture: picture, request: request, generation: generation)
        }
        startPageReveal = Task { [browser] in await browser.tabManager.revealStartPage() }
    }

    private(set) var tabs: [BrowserTab] = [] { didSet { browser.library.invalidateSuggestions() } }
    /// Only foreground tabs opened by a user action trigger motion and feedback in this window.
    private(set) var tabOpenEvents = 0
    /// One event per manual close, even when a single action closes a whole group.
    private(set) var tabCloseEvents = 0
    /// The tab in front. None when the last tab of the page that was up has been closed: the overview is up then.
    var selectedTabID: UUID? {
        didSet {
            // Choosing an empty group is a new selection even when both IDs are nil.
            closedSelectionDuringRestore = nil
            splitIsActive = false
            if selectedTabID == nil { splitTabID = nil }
            if let tab = selectedTab, !tab.isPrivate { lastRegularTabID = tab.id }
            if let oldValue, oldValue != selectedTabID {
                let left = tabs.first { $0.id == oldValue }
                if oldValue != splitTabID { left?.discardUnusedWebView() }
                left?.dialogs.cancelHiddenPanel()
            }
            if selectedTabID != oldValue, !browser.isBackgrounded, let tab = selectedTab, !browser.privacy.isLocked(tab) {
                tab.resumeAfterForeground()
            }
            updatePanes(selectedTab, changed: selectedTabID != oldValue)
        }
    }

    var splitTabID: UUID? {
        didSet {
            if splitTabID == nil { splitIsActive = false }
            if let oldValue, oldValue != splitTabID { tabs.first { $0.id == oldValue }?.dialogs.cancelHiddenPanel() }
            if splitTabID != oldValue, !browser.isBackgrounded, let tab = splitTab, !browser.privacy.isLocked(tab) {
                tab.resumeAfterForeground()
            }
            updatePanes(splitTab, changed: splitTabID != oldValue)
        }
    }

    @ObservationIgnored private var showsRegularTab = false

    // The overview and list can show private previews over a selected regular page.
    @ObservationIgnored var showsPrivateTabs = false
    var displaysPrivateContent: Bool {
        showsPrivateTabs || selectedTab?.isPrivate == true || splitTab?.isPrivate == true
    }

    /// A cold profile replaces its temporary start tab when the saved session arrives. Only consecutive regular
    /// tabs, each filling the window, can share the same fade between themes.
    private func updatePanes(_ tab: BrowserTab?, changed: Bool) {
        // select(_:) swaps panes in two writes. Between them both IDs name the
        // outgoing selection and neither names the companion about to come forward.
        if changed, splitTabID == nil || splitTabID != selectedTabID {
            tab?.lastSelectedAt = .now
            profile.trimBackgroundTabs()
        }
        let previous = showsRegularTab
        showsRegularTab = splitTabID == nil && selectedTab?.isPrivate == false
        if !previous || !showsRegularTab { browser.endBlend?() }
    }

    /// Older snapshots contain bookmarks. Their id, title and URL decode without a position.
    struct ClosedTab: Identifiable, Codable, Equatable, Sendable {
        let id: UUID
        let title: String
        let url: URL?
        var group: UUID?
        var position: Int?
        var pinned: Bool?
        var selected: Bool?
        var closedAt: Date?

        func closed(in ranges: [Range<Date>]) -> Bool {
            guard let closedAt else { return false }
            return ranges.contains { $0.contains(closedAt) }
        }
    }

    /// Whether the start page can draw its final layout: this window's saved tabs are back, the library is read
    /// and the icons its tiles and cards show are in memory. Until then it draws its canvas alone, so a launch
    /// never shows it half-built or ahead of the website that was in front.
    private(set) var startPageReady = false
    @ObservationIgnored private var startPageReveal: Task<Void, Never>?
    private(set) var recentlyClosed: [ClosedTab] { didSet { trimClosedHistories() } }
    /// One operation, including blank start pages. Only visited pages enter the persistent list.
    private(set) var undoTabs: [ClosedTab] = [] { didSet { trimClosedHistories() } }
    /// Back and Forward of the closed tabs above, by their IDs, until Xenon quits.
    @ObservationIgnored private var closedHistories: [UUID: BrowserTab.HeldHistory] = [:]
    private(set) var groups: [TabGroup]
    /// The tab group the overview and new regular tabs use; `nil` is the ungrouped set.
    private(set) var currentGroup: UUID?

    @ObservationIgnored private(set) var restoreMetadata: Task<Void, Never>?
    private var clearedDuringRestore = false
    @ObservationIgnored private var clearedAt: Date?
    private var removedDuringRestore: [Range<Date>] = []
    @ObservationIgnored private(set) var restoreSession: Task<Void, Never>?
    @ObservationIgnored private var closedSelectionDuringRestore: UUID?
    @ObservationIgnored private var lastRegularTabID: UUID?
    @ObservationIgnored private var lastSavedTabs: [SavedTab]?
    @ObservationIgnored private var launchPictureRequest = UUID()

    var selectedTab: BrowserTab? {
        guard let selectedTabID else { return nil }
        return tabs.first { $0.id == selectedTabID } ?? tabs.first
    }

    var splitTab: BrowserTab? {
        guard let splitTabID else { return nil }
        return tabs.first { $0.id == splitTabID }
    }

    var displayedTabs: [BrowserTab] { [selectedTab, splitTab].compactMap { $0 } }

    /// Remember the side, so changing tabs within it keeps commands and Handoff on that side.
    /// Narrowing a window never swaps the two tabs or changes the saved selection.
    private var splitIsActive = false
    var activeTab: BrowserTab? { splitIsActive ? splitTab ?? selectedTab : selectedTab }

    func activatePane(_ tab: BrowserTab) {
        guard let splitTabID, tab.id == selectedTabID || tab.id == splitTabID else { return }
        splitIsActive = tab.id == splitTabID
    }

    /// The tab that was in front when the session was saved.
    @ObservationIgnored private(set) weak var restoredFront: BrowserTab?

    private func restore(_ saved: [SavedTab], replacing start: BrowserTab,
                         picture: (metadata: LaunchPicture, image: UIImage?)?, request: UUID, generation: Int) async {
        let browser = browser
        guard !browser.discarded else { return }
        var restored: [BrowserTab] = []
        for entry in saved {
            restored.append(browser.makeTab(id: entry.id, url: entry.url, title: entry.title, isPrivate: false,
                                            group: entry.group, pinned: entry.pinned == true,
                                            prefersBundled: true, restoring: true, history: entry.id.map(savedHistory)))
            if restored.count.isMultiple(of: 16) { await Task.yield() }
        }
        guard !browser.discarded else { return }
        let groupIDs = Set(groups.map(\.id))
        for tab in restored where tab.group.map(groupIDs.contains) == false { tab.group = nil }
        let placeholder = start.url == nil && splitTabID != start.id
            && !start.editingAddress && !start.wantsAddressFocus && start.group == nil && !start.isPinned
        let untouched = placeholder && tabs.count == 1 && selectedTab === start
        let front = zip(saved, restored).first(where: { $0.0.selected == true })?.1 ?? restored.first
        restoreSession = nil
        restoredFront = front
        if let front, untouched {
            // Only the placeholder can receive preview invalidations before the restored tabs are published.
            if let picture, launchPictureRequest == request, start.snapshots.previewGeneration == generation,
               front.url == picture.metadata.url, !front.isPrivate, front.snapshots.previewsEnabled {
                if let image = picture.image {
                    front.snapshots.showAtLaunch(image, scrolledTo: picture.metadata.top)
                } else {
                    front.snapshots.restorePictureScroll(picture.metadata.top)
                }
            }
            tabs = restored
            selectedTabID = front.id
            currentGroup = front.group
        } else if !untouched {
            // An incoming action can select a new tab before the saved session arrives.
            let live = placeholder && selectedTabID != start.id ? tabs.filter { $0 !== start } : tabs
            // A private link can replace the placeholder before we know which regular tab was in front.
            if !live.contains(where: { $0.id == lastRegularTabID }) { lastRegularTabID = front?.id }
            tabs = orderedByPin(restored + live)
            if closedSelectionDuringRestore == start.id, let front {
                selectedTabID = front.id
                currentGroup = front.group
            }
            persistSession()
        }
    }

    /// Controls never wait for this. Only the start page's content does, and only on the device: a site that
    /// keeps no icon here is asked for one after the page is drawn.
    private func revealStartPage() async {
        await restoreSession?.value
        await profile.hydrateLibrary?.value
        let cards = BrowserLayout.mostStartCards
        // Every favorite, and each section's cards up to the most a window holds.
        async let pictures: Void = prepareFavoritePictures()
        var visible = await pages(in: .favorites)
        for list in [BrowserSheet.history, .recentlyClosed, .reading] {
            visible += await pages(in: list, limit: cards)
        }
        // The start page shows recent bookmarks regardless of folder.
        visible += profile.bookmarks.prefix(cards).map(\.url)
        await warmIcons(for: visible)
        await pictures
        startPageReady = true
        BangTable.preload()
        // The library's lists open onto their first rows, which then show kept icons on their first frame.
        for list in [BrowserSheet.history, .bookmarks, .reading, .recentlyClosed] {
            await warmIcons(in: list, limit: SiteIcons.batch)
        }
    }

    private func prepareFavoritePictures() async {
        for link in profile.shortcuts {
            guard !Task.isCancelled else { return }
            if case .picture(let source) = link.icon {
                await profile.siteIcons.prepare(id: link.id.uuidString, source: source)
            }
        }
    }

    /// The library opens outside any folder. Stop as soon as the first batch is full,
    /// retaining at most one batch of fallback rows when most bookmarks are in folders.
    @concurrent private static func bookmarkPages(_ bookmarks: [Bookmark], limit: Int) async -> [URL] {
        guard limit > 0 else { return [] }
        var root = [URL](), nested = [URL]()
        for page in bookmarks {
            guard !Task.isCancelled else { return [] }
            if page.path.isEmpty {
                root.append(page.url)
                if root.count == limit { break }
            } else if nested.count < limit {
                nested.append(page.url)
            }
        }
        root.append(contentsOf: nested.prefix(limit - root.count))
        return root
    }

    private func pages(in list: BrowserSheet, limit: Int = .max) async -> [URL] {
        switch list {
        case .favorites: profile.shortcuts.prefix(limit).compactMap {
            $0.icon == nil ? BrowserAddressResolver.resolveSaved($0.address) : nil
        }
        case .history: profile.history.prefix(limit).map(\.url)
        case .reading: profile.readingList.prefix(limit).map(\.url)
        case .recentlyClosed: recentlyClosed.prefix(limit).compactMap(\.url)
        case .bookmarks: await Self.bookmarkPages(profile.bookmarks, limit: limit)
        default: []
        }
    }

    @concurrent private static func iconSites(_ pages: [URL]) async -> [String] {
        var sites = [String]()
        for page in pages {
            guard !Task.isCancelled else { return [] }
            if let site = AddressSuggestions.site(of: page) { sites.append(site) }
        }
        return sites
    }

    private func warmIcons(for pages: [URL]) async {
        let icons = profile.siteIcons
        let generation = icons.generation
        let sites = await Self.iconSites(pages)
        guard generation == icons.generation, !Task.isCancelled else { return }
        await icons.warm(sites)
    }

    /// A library list on screen brings in the icons of all its rows, a batch at a time, until it closes.
    func warmIcons(in list: BrowserSheet, limit: Int = .max) async {
        let generation = profile.siteIcons.generation
        let urls = await pages(in: list, limit: limit)
        guard !Task.isCancelled, generation == profile.siteIcons.generation else { return }
        if case .favorites = list { await prepareFavoritePictures() }
        await warmIcons(for: urls)
    }

    func finishRestoration() async {
        await readSavedState()
        await profile.adultSiteUpdate?.value
        await startPageReveal?.value
    }

    /// The saved tabs, the library and the sync token, without the icons the start page then waits for.
    func readSavedState() async {
        await restoreSession?.value
        await profile.hydrateLibrary?.value
        await profile.loadToken?.value
    }

    @discardableResult
    func newTab(isPrivate: Bool = false, select: Bool = true, url: URL? = nil, routed: Bool = false) -> BrowserTab {
        if select, !isPrivate, !routed, browser.requestProfile(for: url ?? BrowserEntry.link("new"), newTab: url != nil) {
            return selectedTab ?? insertTab()
        }
        let tab = insertTab(isPrivate: isPrivate, select: select, url: url)
        if select && !browser.privacy.isLocked(tab) {
            tabOpenEvents += 1
            browser.haptics.play(.open)
        }
        return tab
    }

    /// Opens every page in a tab of its own and shows the first. Several stay together in this profile. Only a single
    /// page asks to follow its website to another one.
    func openTabs(_ pages: [Bookmark], isPrivate: Bool) {
        guard let first = pages.first else { return }
        newTab(isPrivate: isPrivate, url: first.url, routed: pages.count > 1)
        // The others load once they are shown, and go by their saved names until then.
        for page in pages.dropFirst() { insertTab(isPrivate: isPrivate, select: false, url: page.url).title = page.title }
    }

    /// Automatic pages, once selected, behave like any other tab but do not announce a user action.
    @discardableResult
    func insertTab(isPrivate: Bool = false, select: Bool = true, url: URL? = nil,
                   prefersBundled: Bool = false, unlockIfLocked: Bool = false) -> BrowserTab {
        if select, !undoTabs.isEmpty { dismissUndo() }
        let tab = browser.makeTab(url: url, isPrivate: isPrivate, group: currentGroup, prefersBundled: prefersBundled)
        if isPrivate, select, url == nil || unlockIfLocked {
            browser.privacy.unlock(tab)
        }
        add(tab)
        if select {
            selectedTabID = tab.id
            tab.wantsAddressFocus = url == nil
            // Let WebKit start its content process alongside the keyboard, before the first
            // address is submitted. A restored tab still waits until its page is displayed.
            if url == nil, !browser.privacy.isLocked(tab) { tab.prewarm() }
        }
        persistSession()
        return tab
    }

    private func add(_ tab: BrowserTab) {
        tabs.append(tab)
        browser.count(.tab(open: tabs.count { !$0.isPrivate }), in: tab)
    }

    /// Opens a link behind the page it is on.
    func openInBackground(_ url: URL, from tab: BrowserTab) {
        guard !browser.retired, !browser.covered, tabs.contains(where: { $0 === tab }), !browser.privacy.isLocked(tab) else { return }
        let child = browser.makeTab(url: url, isPrivate: tab.isPrivate, group: tab.group)
        child.linkSourceID = tab.id
        add(child)
        persistSession()
    }

    /// The page for a window a site opened, shown in place of the tab that asked for it.
    func openWindow(_ configuration: WKWebViewConfiguration, url: URL, prompt: LinkPrompt?, from tab: BrowserTab) -> WKWebView? {
        guard !browser.retired, !browser.covered, tabs.contains(where: { $0 === tab }) else { return nil }
        let child = browser.makeTab(isPrivate: tab.isPrivate, group: tab.group)
        browser.privacy.unlock(child, inheritingFrom: tab)
        let view = child.openWindow(configuration, from: tab, url: url, prompt: prompt)
        add(child)
        if splitTabID == tab.id { splitTabID = child.id }
        else if selectedTabID == tab.id { select(child) }
        persistSession()
        return view
    }

    /// A new tab on `set`'s page of the tab overview, whichever page the selected tab is on.
    @discardableResult
    func newTab(in set: TabSet) -> BrowserTab {
        if !set.isPrivate { currentGroup = set.group }
        return newTab(isPrivate: set.isPrivate)
    }

    func select(_ tab: BrowserTab) {
        guard tabs.contains(where: { $0.id == tab.id }) else { return }
        if splitTabID == tab.id { splitTabID = selectedTabID }
        selectedTabID = tab.id
        if !tab.isPrivate {
            currentGroup = tab.group
            persistSession()
        }
    }

    /// The tabs `tab` shares its overview page and swipe order with, itself included.
    func siblings(of tab: BrowserTab) -> [BrowserTab] { tabs.filter { $0.set == tab.set } }

    /// The live tab a tapped link opened `tab` from, while `tab` has no page of its own to go back to.
    /// A pinned, locked or regrouped tab, or a source that has closed or locked, has none.
    func linkSource(of tab: BrowserTab) -> BrowserTab? {
        guard !browser.retired, !tab.canGoBack, !tab.isPinned, let id = tab.linkSourceID, !browser.privacy.isLocked(tab),
              tabs.contains(where: { $0 === tab }) else { return nil }
        return tabs.first { $0.id == id && $0.set == tab.set && !browser.privacy.isLocked($0) }
    }

    /// Whether the toolbar's Back has somewhere to go: the page's history, then the tab its link came from.
    func canGoBack(_ tab: BrowserTab) -> Bool { tab.canGoBack || linkSource(of: tab) != nil }

    /// The toolbar's Back. With no page to go back to, a tab a link opened closes and its source takes its place.
    func goBack(from tab: BrowserTab) {
        if tab.canGoBack { return perform(.back, in: tab) }
        guard let source = linkSource(of: tab) else { return }
        close([tab.id], includingPinned: false, returningTo: source.id)
    }

    /// Run a command the page menu and a hardware keyboard share, on `tab`. The tab overview has none in front.
    func perform(_ command: BrowserCommand, in tab: BrowserTab?) {
        guard let tab else {
            if !command.needsTab { browser.screenCommand = command }
            return
        }
        guard tabs.contains(where: { $0 === tab }) else { return }
        // A locked tab accepts only the commands that leave it.
        let leaves: [BrowserCommand] = [.newTab, .newPrivateTab, .closeTab, .settings, .nextTab, .previousTab]
        guard leaves.contains(command) || !tab.isPrivateLocked() else { return }
        switch command {
        // Unlike the toolbar's New Tab, which stays in private browsing, this one is always regular.
        case .newTab: newTab()
        case .newPrivateTab: newTab(isPrivate: true)
        case .closeTab: close(tab)
        case .settings: browser.screenCommand = command
        case .focusAddress: tab.wantsAddressFocus = true
        case .find: if tab.url != nil { tab.findOnPage() }
        case .reload: if tab.url != nil { tab.reload() }
        case .stop: tab.stop()
        case .back: if tab.canGoBack { tab.goBack() }
        case .forward: if tab.canGoForward { tab.goForward() }
        case .reopenClosedTab:
            // The tabs just closed come back first, then the page closed most recently.
            guard !tab.isPrivate else { return }
            if !undoTabs.isEmpty { undoClose() } else if let last = recentlyClosed.first { reopen(last) }
        case .nextTab, .previousTab:
            // Each pane goes round on its own, passing over the tab the other pane shows.
            let inSplit = tab.id == splitTabID
            let other = inSplit ? selectedTabID : splitTabID
            let peers = siblings(of: tab).filter { $0.id != other }
            guard let index = peers.firstIndex(where: { $0.id == tab.id }),
                  let next = BrowserCommand.adjacent(to: index, of: peers.count, forward: command == .nextTab)
            else { return }
            if inSplit { splitTabID = peers[next].id } else { select(peers[next]) }
        }
    }

    func tabs(inGroup group: UUID?) -> [BrowserTab] { tabs.filter { !$0.isPrivate && $0.group == group } }

    /// The tabs a tab view lists: one side at a time, and none of the private side while it is locked, so
    /// their titles reach neither the screen nor VoiceOver.
    func listedTabs(private showsPrivate: Bool) -> [BrowserTab] {
        listedTabs(in: TabSet(isPrivate: showsPrivate, group: currentGroup))
    }

    func listedTabs(in set: TabSet, matching text: String = "") -> [BrowserTab] {
        if set.isPrivate && browser.privacy.privateIsLocked { return [] }
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if query.isEmpty { return tabs.filter { $0.set == set } }
        let names = Dictionary(uniqueKeysWithValues: groups.map { ($0.id, $0.name) })
        return tabs.filter { tab in
            tab.isPrivate == set.isPrivate && set.includes(tab.set, query: query, title: tab.title,
                                                        host: tab.url?.host, groupName: tab.group.flatMap { names[$0] })
        }
    }

    private func orderedByPin(_ items: [BrowserTab]) -> [BrowserTab] {
        items.filter(\.isPinned) + items.filter { !$0.isPinned }
    }

    func togglePin(_ tab: BrowserTab) {
        guard !browser.retired, !tab.isPrivate, tabs.contains(where: { $0.id == tab.id }) else { return }
        tab.isPinned.toggle()
        tabs = orderedByPin(tabs)
        persistSession()
        browser.haptics.play(.pin)
    }

    /// A drop and an accessibility move both target another tab, never a filtered offset.
    @discardableResult
    func reorder(_ id: UUID, onto target: UUID) -> Bool {
        guard id != target, let to = tabs.firstIndex(where: { $0.id == target }) else { return false }
        let anchor = tabs[to]
        guard let from = tabs.firstIndex(where: { $0.id == id }) else {
            guard !browser.retired, !browser.privacy.isLocked(anchor),
                  let source = profile.windows.allObjects.first(where: { $0.tabManager.tabs.contains { $0.id == id } }),
                  let tab = source.tabManager.tabs.first(where: { $0.id == id }), !source.privacy.isLocked(tab),
                  tab.isPrivate == anchor.isPrivate, !source.retired else { return false }
            source.tabManager.close([id], includingPinned: true, transferringTo: browser)
            tab.group = anchor.group
            browser.privacy.unlock(tab, inheritingFrom: anchor)
            browser.bind(tab)
            var reordered = tabs
            reordered.insert(tab, at: to)
            tabs = orderedByPin(reordered)
            select(tab)
            persistSession()
            return true
        }
        guard tabs[from].set == anchor.set, tabs[from].isPinned == anchor.isPinned,
              !browser.privacy.isLocked(tabs[from]) else { return false }
        var reordered = tabs
        reordered.insert(reordered.remove(at: from), at: to)
        tabs = reordered
        persistSession()
        return true
    }

    func newGroup(named name: String) {
        let group = TabGroup(name: name.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !group.name.isEmpty else { return }
        groups.append(group)
        browser.persist(groups, key: browser.session.groups)
        // A new group starts with a start page.
        currentGroup = group.id
        insertTab().wantsAddressFocus = false
    }

    /// Switch the overview to a group. One with no tabs has none in front.
    func show(group: UUID?) {
        currentGroup = group
        if let tab = tabs(inGroup: group).first { select(tab) } else { selectedTabID = nil }
    }

    func renameGroup(_ id: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let index = groups.firstIndex(where: { $0.id == id }) else { return }
        groups[index].name = trimmed
        browser.persist(groups, key: browser.session.groups)
    }

    func moveGroup(_ id: UUID, by offset: Int) {
        guard let index = groups.firstIndex(where: { $0.id == id }),
              groups.indices.contains(index + offset) else { return }
        var ordered = groups
        ordered.insert(ordered.remove(at: index), at: index + offset)
        groups = ordered
        browser.persist(groups, key: browser.session.groups)
    }

    func deleteGroup(_ id: UUID, closingTabs: Bool = false) {
        guard groups.contains(where: { $0.id == id }) else { return }
        let members = tabs(inGroup: id)
        groups.removeAll { $0.id == id }
        browser.persist(groups, key: browser.session.groups)
        if currentGroup == id { currentGroup = nil }
        // Move first so both the successor and any recovered pages belong to the main set.
        transfer(members, to: nil)
        if closingTabs { close(Set(members.map(\.id)), includingPinned: true) }
        if selectedTabID == nil && currentGroup == nil { show(group: nil) }
        persistSession()
    }

    private func transfer(_ members: [BrowserTab], to group: UUID?) {
        let ids = Set(members.map(\.id))
        for tab in members { tab.group = group }
        tabs = orderedByPin(tabs.filter { !ids.contains($0.id) } + members)
    }

    func move(_ ids: Set<UUID>, toGroup group: UUID?) {
        guard group == nil || groups.contains(where: { $0.id == group }) else { return }
        let moving = tabs.filter { ids.contains($0.id) && !$0.isPrivate && $0.group != group }
        guard !moving.isEmpty else { return }
        let departed = Set(moving.map(\.id))
        let next = selectedTabID.flatMap { departed.contains($0) ? nextTab(closing: $0, excluding: departed) : selectedTab }
        transfer(moving, to: group)
        if selectedTabID != next?.id { selectedTabID = next?.id }
        if splitTabID == selectedTabID || splitTabID.map(departed.contains) == true { splitTabID = nil }
        persistSession()
    }

    func close(_ ids: Set<UUID>) {
        close(ids, includingPinned: false)
    }

    /// `openerID` takes the closed tab's place in its pane. Only a page closing its own window is `scripted`:
    /// that close is neither remembered nor announced.
    func close(_ requested: Set<UUID>, includingPinned: Bool, swiped: Bool = false,
               returningTo openerID: UUID? = nil, scripted: Bool = false, transferringTo destination: BrowserStore? = nil) {
        let ids = includingPinned ? requested : requested.subtracting(tabs.filter(\.isPinned).map(\.id))
        guard let closing = tabs.first(where: { ids.contains($0.id) }) else { return }
        let transferring = destination != nil
        let remaining = tabs.filter { !ids.contains($0.id) }
        let histories = transferring ? [:] : takeHistories(of: ids)
        if !transferring, !scripted {
            rememberClosedTabs(ids)
            keepClosed(histories)
            browser.haptics.play(swiped || tabs.count - remaining.count > 1 ? .swipeOrBulkClose : .close)
            tabCloseEvents += 1
        }
        let opener = remaining.first { $0.id == openerID && $0.set == closing.set }
        let successor = selectedTabID.flatMap { selected in
            ids.contains(selected) ? opener ?? nextTab(closing: selected, excluding: ids) : selectedTab
        }
        let nextSplit = splitTabID.flatMap { id -> UUID? in
            let companion = ids.contains(id) ? opener?.id : id
            return successor == nil || companion == successor?.id ? nil : companion
        }

        for tab in tabs where ids.contains(tab.id) {
            if transferring {
                tab.dialogs.cancelPanel()
                continue
            }
            if tab.isPrivate { tab.downloads = nil }
            tab.endPageInteraction()
            // WebKit can keep the page alive after its tab is gone. A suspended page cannot start its sound again.
            tab.loadedWebView?.setAllMediaPlaybackSuspended(true)
            tab.snapshots.clearPagePreview()
        }
        browser.privacy.removeTabs(ids, transferringTo: destination?.privacy)
        tabs = remaining
        if !transferring { profile.endPrivateSessionIfNeeded() }
        if let successor, !successor.isPrivate, currentGroup != successor.group { currentGroup = successor.group }
        if selectedTabID != successor?.id {
            let previous = selectedTabID
            selectedTabID = successor?.id
            if restoreSession != nil, successor == nil { closedSelectionDuringRestore = previous }
        }
        if splitTabID != nextSplit { splitTabID = nextSplit }
        persistSession()
    }

    private static func mergedClosedTabs(_ newer: [ClosedTab], before older: [ClosedTab]) -> [ClosedTab] {
        Array((newer + older).prefix(closedLimit))
    }

    private nonisolated static let closedLimit = 100

    private func rememberClosedTabs(_ ids: Set<UUID>) {
        var positions: [TabSet: Int] = [:]
        let closedAt = Date.now
        undoTabs = tabs.compactMap { tab in
            guard !tab.isPrivate else { return nil }
            let position = positions[tab.set, default: 0]
            positions[tab.set] = position + 1
            guard ids.contains(tab.id), tab.canKeepPage else { return nil }
            return ClosedTab(id: tab.id, title: tab.title, url: tab.sessionURL.map(Kagi.withoutToken),
                             group: tab.group, position: position, pinned: tab.isPinned,
                             selected: tab.id == selectedTabID, closedAt: closedAt)
        }
        let recents = undoTabs.reversed().filter { $0.url != nil && !browser.privacy.isUnrecorded($0.url) }
        if !recents.isEmpty {
            profile.count(.tally(.tabsClosed, recents.count))
            recentlyClosed = Self.mergedClosedTabs(recents, before: recentlyClosed)
            browser.persist(recentlyClosed, key: browser.session.closed)
        }
    }

    // MARK: Back and Forward

    /// Keeps the tab's Back and Forward for the next launch, or removes what an earlier page left once one must not be kept.
    func saveHistory(of tab: BrowserTab) {
        guard !browser.retired, !tab.isPrivate, tabs.contains(where: { $0 === tab }) else { return }
        let id = tab.id
        switch tab.heldHistory {
        case .ready(let history)? where history.keep == .forNextLaunch && tab.canKeepPage && !profile.holdsUnrecorded(history.pages):
            profile.snapshots.editTabHistories { $0.save(history, for: id) }
        case .stored(let read)?:
            // A reopened tab that has not been shown yet.
            profile.snapshots.editTabHistories { files in
                if let history = await read() { files.save(history, for: id) }
            }
        case nil where tab.loadedWebView?.backForwardList.currentItem == nil:
            // WebKit has not taken the saved list yet.
            break
        default: profile.snapshots.editTabHistories { $0.remove([id]) }
        }
    }

    private func savedHistory(of id: UUID) -> BrowserTab.HeldHistory {
        let reader = BrowserStore.SnapshotReader(defaults: profile.defaults)
        let files = profile.snapshots.tabHistories
        return checked { await reader.offPool { _ in files.load(id) } }
    }

    /// A rule can reach storage before the lists it removes have gone. Enforce it as they are read too.
    private func checked(_ read: @escaping @Sendable () async -> TabHistory?) -> BrowserTab.HeldHistory {
        .stored { [weak profile] in
            guard let history = await read() else { return nil }
            await profile?.restoreSettings?.value
            return await profile?.holdsUnrecorded(history.pages) == false ? history : nil
        }
    }

    /// Hands over what closed tabs hold and removes their files.
    private func takeHistories(of ids: Set<UUID>) -> [UUID: BrowserTab.HeldHistory] {
        var histories: [UUID: BrowserTab.HeldHistory] = [:]
        for tab in tabs where ids.contains(tab.id) && !tab.isPrivate {
            let id = tab.id
            switch tab.heldHistory {
            case .stored?:
                let taken = profile.snapshots.takeTabHistory(of: id)
                histories[id] = checked { await taken.value }
                continue
            case .ready(let history)? where history.keep > .whileOpen && history.state.count <= TabHistory.maxSize: histories[id] = .ready(history)
            default: break
            }
            profile.snapshots.editTabHistories { $0.remove([id]) }
        }
        return histories
    }

    /// Everything this window can still go back to, for the window that lists its pages once iOS has closed it.
    func handOverHistories() -> [UUID: BrowserTab.HeldHistory] {
        closedHistories.merging(takeHistories(of: Set(tabs.map(\.id)))) { _, open in open }
    }

    private func keepClosed(_ histories: [UUID: BrowserTab.HeldHistory]) {
        closedHistories.merge(histories) { $1 }
        trimClosedHistories()
    }

    private func trimClosedHistories() {
        guard !closedHistories.isEmpty else { return }
        let listed = Set((undoTabs + recentlyClosed).map(\.id))
        closedHistories = closedHistories.filter { listed.contains($0.key) }
    }

    /// Clearing drops the lists of closed tabs. An open tab keeps its own, which is not saved again.
    func forgetHistories(where matches: @escaping @Sendable ([URL]) -> Bool) {
        closedHistories = closedHistories.compactMapValues { $0.unless(matches) }
        for tab in tabs { tab.forgetHistory(where: matches) }
    }

    func close(_ tab: BrowserTab, swiped: Bool = false) {
        close([tab.id], includingPinned: true, swiped: swiped)
    }

    /// Keep the next tab on this overview page in front, or the previous one if it's the last.
    private func nextTab(closing selected: UUID, excluding closed: Set<UUID>) -> BrowserTab? {
        guard let index = tabs.firstIndex(where: { $0.id == selected }) else { return nil }
        let survives = { (index: Int) in !closed.contains(self.tabs[index].id) }
        if let next = TabSet.successor(closing: index, in: tabs.map(\.set), survives: survives) {
            return tabs[next]
        }
        guard tabs[index].isPrivate, let lastPrivate = tabs.lastIndex(where: \.isPrivate) else { return nil }
        // The closing private side hands back to the nearest surviving regular tab.
        let next = tabs.indices.dropFirst(lastPrivate + 1).first(where: survives)
            ?? tabs.indices.prefix(lastPrivate).last(where: survives)
        return next.map { tabs[$0] }
    }

    func removeClosed(_ ids: Set<UUID>) {
        undoTabs.removeAll { ids.contains($0.id) }
        recentlyClosed.removeAll { ids.contains($0.id) }
        browser.persist(recentlyClosed, key: browser.session.closed)
    }

    /// Saves Recently Closed once restoration has merged the saved list, including for parked windows.
    private func persistClosed() {
        if restoreMetadata == nil { profile.snapshots.save(recentlyClosed, key: browser.session.closed) }
    }

    func forgetUnrecorded() {
        let kept = recentlyClosed.filter { !browser.privacy.isUnrecorded($0.url) }
        guard kept.count != recentlyClosed.count else { return }
        recentlyClosed = kept
        persistClosed()
    }

    // A profile clear also owns parked windows. Only the initiating action confirms.
    func eraseClosed(in range: Range<Date>?) -> Bool {
        let before = recentlyClosed.count + undoTabs.count
        if let range {
            if restoreMetadata != nil { removedDuringRestore.append(range) }
            recentlyClosed.removeAll { $0.closedAt.map(range.contains) == true }
            undoTabs.removeAll { $0.closedAt.map(range.contains) == true }
        } else {
            clearedDuringRestore = true
            clearedAt = .now
            if restoreMetadata != nil { profile.snapshots.remove(browser.session.closed) }
            removedDuringRestore.removeAll()
            recentlyClosed.removeAll()
            undoTabs.removeAll()
        }
        persistClosed()
        return before != recentlyClosed.count + undoTabs.count
    }

    func clearClosed() {
        guard !browser.retired else { return }
        profile.forgetBackup(for: browser.session.closed)
        if eraseClosed(in: nil) { browser.haptics.play(.discard) }
    }

    func reopen(_ closed: ClosedTab, in tab: BrowserTab? = nil) {
        guard tab?.isPrivate != true, let saved = recentlyClosed.first(where: { $0.id == closed.id }) else { return }
        reopen([saved])
    }

    func undoClose() { reopen(undoTabs) }

    func dismissUndo() { undoTabs.removeAll() }

    private func reopen(_ entries: [ClosedTab]) {
        guard !entries.isEmpty else { return }
        var restored = tabs
        var front: BrowserTab?
        var reopened: [BrowserTab] = []
        for entry in entries {
            let group = groups.first { $0.id == entry.group }?.id
            let history = closedHistories[entry.id]
            let tab = browser.makeTab(url: entry.url, title: entry.title, group: group, pinned: entry.pinned == true,
                                      prefersBundled: true, restoring: history != nil, history: history)
            if history != nil { reopened.append(tab) }
            let members = restored.indices.filter { restored[$0].set == tab.set }
            let position = entry.position ?? members.count
            restored.insert(tab, at: members.indices.contains(position) ? members[position] : restored.endIndex)
            if front == nil || entry.selected == true { front = tab }
            if entry.url != nil { browser.count(.tally(.tabsReopened), in: tab) }
        }
        tabs = orderedByPin(restored)
        removeClosed(Set(entries.map(\.id)))
        if let front { select(front) }
        persistSession()
        reopened.forEach(saveHistory)
        browser.haptics.play(.reopen)
    }

    func resumeDisplayedTabs() {
        guard !browser.isBackgrounded else { return }
        for tab in displayedTabs where !browser.privacy.isLocked(tab) {
            tab.resumeAfterForeground()
        }
    }

    func toggleSplitView() {
        if splitTabID != nil {
            splitTabID = nil
            return
        }
        if let alternative = tabs.first(where: { $0.id != selectedTabID }) {
            splitTabID = alternative.id
        } else {
            splitTabID = newTab(select: false).id
        }
    }

    func openInSplitView(_ tab: BrowserTab) {
        guard selectedTab != nil else { return select(tab) }
        if tab.id == selectedTabID {
            splitTabID = newTab(select: false).id
        } else {
            splitTabID = tab.id
        }
    }

    /// Keep, for the next cold start, which tab is in front and a picture of its page to show until that page
    /// has loaded again. A private tab leaves none, and neither does a tab with Tab Previews off.
    @discardableResult
    func noteLeaving() -> Task<Void, Never> {
        guard !browser.retired else { return Task {} }
        profile.resignedActive(browser)
        persistSession()
        cancelLaunchPicture()
        profile.forgetPicture(for: browser.session)
        // The most recently used tab is written last, so it is the last to lose its file.
        let open = tabs.filter { $0.loadedWebView != nil }.sorted { $0.lastSelectedAt < $1.lastSelectedAt }
        open.forEach(saveHistory)
        let save = protectChanges()
        guard !browser.covered, let tab = selectedTab, !tab.isPrivate, tab.canKeepPage,
              let url = tab.url, let webView = tab.loadedWebView else { return save }
        let picture = LaunchPicture(url: url, top: tab.snapshots.scrolledTop(of: webView))
        let request = launchPictureRequest
        let generation = tab.snapshots.previewGeneration
        tab.snapshots.capturePagePreview { [weak self, weak tab] image in
            guard let self, let tab, let image, launchPictureRequest == request,
                  selectedTab === tab, tab.url == url, tab.canKeepPage else { return }
            let file = browser.session.file
            profile.snapshots.updatePicture { [weak self, weak tab] in
                try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                guard let data = image.jpegData(compressionQuality: 0.8),
                      (try? data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])) != nil
                else { return }
                await MainActor.run { [weak self, weak tab] in
                    guard let self, let tab, launchPictureRequest == request, selectedTab === tab,
                          tab.url == url, tab.canKeepPage, tab.snapshots.previewsEnabled,
                          tab.snapshots.previewGeneration == generation else { return }
                    browser.persist(picture, key: browser.session.picture)
                }
            }
            protectChanges()
        }
        return save
    }

    /// A picture still being taken is dropped when it arrives.
    func cancelLaunchPicture() { launchPictureRequest = UUID() }

    /// Expiration and normal completion share one claim on the task. Never call UIKit under the lock.
    @concurrent static func beginSessionSave(
        begin: @Sendable (@escaping @Sendable () -> Void) -> UIBackgroundTaskIdentifier,
        end: @escaping @Sendable (UIBackgroundTaskIdentifier) -> Void
    ) async -> @Sendable () -> Void {
        // nil while registering, .invalid once finished (including expiration during registration).
        let identifier = OSAllocatedUnfairLock<UIBackgroundTaskIdentifier?>(initialState: nil)
        let finish: @Sendable () -> Void = {
            let task = identifier.withLock { current in
                defer { current = .invalid }
                return current
            }
            if let task, task != .invalid { end(task) }
        }
        let task = begin(finish)
        let expired = identifier.withLock { current in
            defer { current = task }
            return current != nil
        }
        if expired { finish() }
        return finish
    }

    /// Keep the process eligible to finish work after the scene resigns. Never wait for WebKit.
    @discardableResult
    func protectChanges() -> Task<Void, Never> {
        let application = UIApplication.shared
        return Task { [restoreSession, profile] in
            // UIKit can stall registering the assertion. Start it alongside the save, off the scene callback.
            async let finish = Self.beginSessionSave(
                begin: { application.beginBackgroundTask(withName: "Save browsing session", expirationHandler: $0) },
                end: { application.endBackgroundTask($0) }
            )
            await restoreSession?.value
            await profile.hydrateLibrary?.value
            await profile.closedCleanup?.value
            await profile.closedWindowMove?.value
            await profile.snapshots.finish()
            await profile.saveTotals()
            await finish()
        }
    }

    fileprivate struct LaunchPicture: Codable, Sendable {
        let url: URL
        let top: Double
    }

    private var savedTabs: [SavedTab] {
        let front = selectedTab?.isPrivate == true ? lastRegularTabID : selectedTabID
        return tabs.compactMap { tab in
            guard !tab.isPrivate, tab.canKeepPage else { return nil }
            return SavedTab(id: tab.id, title: tab.title, url: tab.sessionURL, group: tab.group, pinned: tab.isPinned ? true : nil,
                            selected: tab.id == front ? true : nil)
        }
    }

    func persistSession() {
        guard restoreSession == nil else { return }
        let saved = savedTabs
        // A parked window can still close itself. Retry its rejected snapshot on the next active save.
        guard saved != lastSavedTabs, browser.persist(saved, key: browser.session.tabs) else { return }
        lastSavedTabs = saved
    }

    /// What this window holds as iOS closes it, to lay over its saved lists. Those supply whatever is still restoring.
    /// The result keeps values only, because the window itself is about to go.
    func closingContents() -> (ClosedWindow) -> ClosedWindow {
        let live = ClosedWindow(tabs: savedTabs, groups: groups, closed: recentlyClosed)
        let (restoringLists, restoringTabs) = (restoreMetadata != nil, restoreSession != nil)
        let (cleared, removed) = (clearedDuringRestore, removedDuringRestore)
        return { saved in
            var window = live
            if restoringLists {
                window.groups = saved.groups + live.groups
                if !cleared { window.closed += saved.closed.filter { !$0.closed(in: removed) } }
            }
            guard restoringTabs else { return window }
            // The start page shown meanwhile holds nothing to keep.
            let opened = live.tabs.filter { $0.url != nil }
            window.tabs = saved.tabs
            if opened.contains(where: { $0.selected == true }) {
                for index in window.tabs.indices { window.tabs[index].selected = nil }
            }
            window.tabs += opened
            return window
        }
    }

    /// Lists pages from a window of this profile that iOS closed. A window that is still restoring merges them then.
    func receive(_ moved: [ClosedTab], closedAt: Date, histories: [UUID: BrowserTab.HeldHistory] = [:]) {
        // Clearing this list after that window closed clears its pages too, even if they arrive later.
        if let clearedAt, clearedAt >= closedAt { return }
        recentlyClosed = Self.newestFirst(moved + recentlyClosed)
        keepClosed(histories)
        persistClosed()
    }

    nonisolated static func newestFirst(_ entries: [ClosedTab]) -> [ClosedTab] {
        let dated = entries.enumerated().sorted {
            let (left, right) = ($0.element.closedAt ?? .distantPast, $1.element.closedAt ?? .distantPast)
            return left == right ? $0.offset < $1.offset : left > right
        }
        return Array(dated.lazy.map(\.element).prefix(closedLimit))
    }

    /// The regular tabs, groups and Recently Closed list of a window that iOS closed for good.
    struct ClosedWindow: Sendable {
        var tabs: [SavedTab]
        var groups: [TabGroup]
        var closed: [ClosedTab]

        var tabIDs: Set<UUID> { Set(tabs.compactMap(\.id)) }

        /// Closing a window closes its tabs, so sites that are never recorded stay out of what is kept.
        mutating func forget(where unrecorded: (String?) -> Bool) {
            tabs.removeAll { unrecorded($0.url?.host) }
            closed.removeAll { unrecorded($0.url?.host) }
        }

        /// Its pages for another window's Recently Closed. Groups and positions belong to the window that is gone.
        func entries(closedAt: Date) -> [ClosedTab] {
            let open = tabs.reversed().compactMap { tab in
                tab.url.map { ClosedTab(id: tab.id ?? UUID(), title: tab.title, url: Kagi.withoutToken($0), pinned: tab.pinned, closedAt: closedAt) }
            }
            return open + closed.map { ClosedTab(id: $0.id, title: $0.title, url: $0.url, pinned: $0.pinned, closedAt: $0.closedAt) }
        }

        /// What to save while no window of the profile is open. The last window's lists wait in the original slot,
        /// where the next window restores them. Otherwise its pages wait for the next window's Recently Closed.
        func saved(isLast: Bool, entries: [ClosedTab], waiting: [ClosedTab], in directory: URL) -> [String: any Encodable & Sendable] {
            if isLast {
                let slot = Session.original(in: directory)
                return [slot.tabs: tabs, slot.groups: groups, slot.closed: closed]
            }
            return entries.isEmpty ? [:] : [Session.keptClosed: TabManager.newestFirst(entries + waiting)]
        }
    }

    struct SavedTab: Codable, Equatable, Sendable {
        /// Names the file with the tab's Back and Forward. Sessions saved by older versions have none.
        var id: UUID?
        let title: String
        let url: URL?
        var group: UUID?
        var pinned: Bool?
        /// Set on the tab in front, which a cold start opens on.
        var selected: Bool?
    }

    /// Bind the old keys atomically on the main actor before either scene starts its
    /// asynchronous restore. Keeping the original slot avoids copying a large session.
    struct Session: Sendable {
        let tabs: String
        let groups: String
        let closed: String
        let picture: String
        let file: URL
        var keys: [String] {
            let lists = [tabs, groups, closed]
            return lists + lists.map(BrowserStore.SnapshotReader.backupKey) + [picture]
        }

        init(id: String, original: String?, directory: URL) {
            let suffix = original == id ? "" : "." + id
            tabs = Keys.session + suffix
            groups = Keys.groups + suffix
            closed = Keys.recentlyClosed + suffix
            picture = Keys.launchPicture + suffix
            file = directory.appending(component: "LaunchPicture\(suffix).jpg")
        }

        /// The slot of the first window, which the next one takes over once no window is left.
        static func original(in directory: URL) -> Session { Session(id: "", original: "", directory: directory) }

        /// Recently Closed entries of windows that iOS closed while no other window of the profile was open.
        static let keptClosed = Keys.recentlyClosed + ".kept"
    }
}

extension BrowserStore.SnapshotReader {
    mutating func window(_ session: TabManager.Session) -> TabManager.ClosedWindow {
        .init(tabs: tabs(key: session.tabs), groups: read([TabGroup].self, key: session.groups) ?? [],
              closed: read([TabManager.ClosedTab].self, key: session.closed) ?? [])
    }

    mutating func keptEntries() -> [TabManager.ClosedTab] {
        read([TabManager.ClosedTab].self, key: TabManager.Session.keptClosed) ?? []
    }
}

private extension BrowserStore.SnapshotReader {
    mutating func tabs(key: String) -> [TabManager.SavedTab] { read([TabManager.SavedTab].self, key: key) ?? [] }

    func picture(for session: TabManager.Session) -> (metadata: TabManager.LaunchPicture, image: UIImage?)? {
        guard let metadata = BrowserStore.read(defaults, TabManager.LaunchPicture.self, key: session.picture) else { return nil }
        return (metadata, UIImage(contentsOfFile: session.file.path)?.preparingForDisplay())
    }
}

private extension BrowserTab {
    /// WebKit can supply an empty address for window.open(''). It cannot round-trip as a Codable URL.
    var sessionURL: URL? { url?.absoluteString.isEmpty == true ? nil : url }
}
