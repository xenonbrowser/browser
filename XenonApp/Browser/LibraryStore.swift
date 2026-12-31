import Foundation
import UIKit
import WebKit
import XenonCore

/// Edits to the library a profile's windows share, with the undo and the suggestions each window offers.
@MainActor @Observable
final class LibraryStore {
    @ObservationIgnored private unowned let browser: BrowserStore
    private let profile: BrowserStore.Profile
    private typealias Keys = BrowserStore.Keys

    init(browser: BrowserStore) {
        self.browser = browser
        profile = browser.profile
    }

    struct Notice: Identifiable {
        let id: UUID
        let section: StartSection
        let kind: NoticeKind
        let title: String
        let action: String
        let perform: (LibraryStore) -> Void
    }

    var notice: Notice? {
        didSet { if notice == nil { revokeUndo() } }
    }
    @ObservationIgnored private var undo: (key: String, id: UUID, copy: UUID?)?

    /// Leaves the visible notice in place, with nothing behind it.
    func revokeUndo() {
        let copy = undo?.copy
        undo = nil
        if let copy, !profile.readingList.contains(where: { $0.offlineCopy == copy }) {
            profile.articles.discard(copy)
        }
    }

    func invalidateUndo(for key: String) {
        guard undo?.key == key else { return }
        notice = nil
    }

    private func offerUndo(for key: String, kind: NoticeKind, title: String? = nil, action: String,
                           copy: UUID? = nil,
                           perform: @escaping (LibraryStore) -> Void) {
        revokeUndo()
        let id = UUID()
        undo = (key, id, copy)
        guard kind.enabled(in: profile.defaults) else {
            notice = nil
            return
        }
        let section: StartSection = switch key {
        case Keys.shortcuts: .favorites
        case Keys.readingList: .readingList
        case Keys.history: .recent
        default: .bookmarks
        }
        notice = Notice(id: id, section: section, kind: kind, title: title ?? kind.title, action: action) { store in
            if store.undo?.id == id { perform(store) }
            // Check ownership after restoration, including when a newer page prevented it.
            if store.notice?.id == id { store.notice = nil }
        }
    }

    /// Keep just the changed item. Undo must not roll back an unrelated visit or reorder.
    private func keep<Item: Identifiable & Equatable & Encodable & Sendable>(
        _ item: Item, in list: ReferenceWritableKeyPath<BrowserStore.Profile, [Item]>, key: String,
        first: Bool = true, kind: NoticeKind, action: String, imported: Bool = false
    ) {
        guard !browser.retired else { return }
        let old = profile[keyPath: list].first { $0.id == item.id }
        if let index = profile[keyPath: list].firstIndex(where: { $0.id == item.id }) {
            profile[keyPath: list][index] = item
        } else {
            profile[keyPath: list].insert(item, at: first ? 0 : profile[keyPath: list].count)
        }
        browser.persist(profile[keyPath: list], key: key)
        if !imported, old != item { browser.haptics.play(.libraryChange) }
        offerUndo(for: key, kind: old == nil ? kind : .changesSaved, action: action) { store in
            guard let index = store.profile[keyPath: list].firstIndex(of: item) else { return }
            if let old {
                guard !store.hasNewerCopy(of: old, in: store.profile[keyPath: list]) else { return }
                store.profile[keyPath: list][index] = old
            } else { store.profile[keyPath: list].remove(at: index) }
            store.browser.persist(store.profile[keyPath: list], key: key)
            store.browser.haptics.play(.libraryChange)
        }
    }

    private func remove<Item: Identifiable & Encodable & Sendable>(
        _ id: Item.ID, from list: ReferenceWritableKeyPath<BrowserStore.Profile, [Item]>, key: String, kind: NoticeKind
    ) {
        guard !browser.retired, let index = profile[keyPath: list].firstIndex(where: { $0.id == id }) else { return }
        let item = profile[keyPath: list].remove(at: index)
        browser.persist(profile[keyPath: list], key: key)
        browser.haptics.play(.libraryChange)
        let copy = key == Keys.readingList ? (item as? Bookmark)?.offlineCopy : nil
        offerUndo(for: key, kind: kind, action: "Undo removal", copy: copy) { store in
            guard !store.profile[keyPath: list].contains(where: { $0.id == id }),
                  !store.hasNewerCopy(of: item, in: store.profile[keyPath: list]) else { return }
            store.profile[keyPath: list].insert(item, at: min(index, store.profile[keyPath: list].count))
            store.browser.persist(store.profile[keyPath: list], key: key)
            store.browser.haptics.play(.libraryChange)
        }
    }

    /// A different window can save the same destination under a new identity.
    private func hasNewerCopy<Item>(of item: Item, in list: [Item]) -> Bool {
        if let page = item as? Bookmark, let pages = list as? [Bookmark] {
            return pages.contains { $0.id != page.id && $0.url.absoluteString == page.url.absoluteString }
        }
        if let link = item as? QuickLink, let url = BrowserAddressResolver.resolveSaved(link.address),
           let saved = favorite(at: url) { return saved.id != link.id }
        return false
    }

    func moveFavorite(_ id: UUID, to index: Int) {
        guard !browser.retired else { return }
        guard profile.shortcuts.indices.contains(index), let source = profile.shortcuts.firstIndex(where: { $0.id == id }),
              source != index else { return }
        var links = profile.shortcuts
        let item = links.remove(at: source)
        links.insert(item, at: index)
        profile.shortcuts = links
        browser.persist(profile.shortcuts, key: Keys.shortcuts)
    }

    private func favorite(at url: URL) -> QuickLink? {
        profile.favorites.byURL[url.absoluteString]
    }

    func isFavorite(_ url: URL) -> Bool { favorite(at: url) != nil }

    /// Saves or removes the page `tab` shows, by its title and address. The start page has neither to save.
    private func togglePage(of tab: BrowserTab, _ toggle: (String, URL) -> Void) {
        if let url = tab.url { toggle(tab.title, url) }
    }

    func toggleFavorite(for tab: BrowserTab) { togglePage(of: tab, toggleFavorite(_:_:)) }

    func toggleFavorite(_ title: String, _ url: URL) {
        if let favorite = favorite(at: url) { removeShortcut(favorite) }
        else { addShortcut(name: title, address: url.absoluteString) }
    }

    /// Keeps a favorite: where it stands, or last when it is new.
    func keepShortcut(_ shortcut: QuickLink) {
        keep(shortcut, in: \.shortcuts, key: Keys.shortcuts, first: false,
             kind: .favoriteAdded, action: "Undo favorite")
    }

    /// Pages a new favorite can be filled in from, under the heading each comes from: what is open, the sites
    /// visited most, then bookmarks. A page is offered once, leaving out pages already in Favorites.
    func favoriteOffers(in tab: BrowserTab) async -> [FavoriteOffers] {
        let revision = suggestionRevision
        let open = await suggestedTabs(in: tab)
        guard revision == suggestionRevision, !Task.isCancelled else { return [] }
        let offers = await FavoriteOffers.sections(open: open, visits: suggestedActivity(in: tab).visits,
                                                   bookmarks: profile.bookmarks, favorites: profile.favorites)
        guard revision == suggestionRevision, !Task.isCancelled else { return [] }
        return offers
    }

    func removeShortcut(_ shortcut: QuickLink) {
        remove(shortcut.id, from: \.shortcuts, key: Keys.shortcuts, kind: .favoriteRemoved)
    }

    /// Pass the observed list even on a cache hit so menus follow edits in every window.
    func contains(_ url: URL, in pages: some Sequence<Bookmark>, index: inout Set<String>?) -> Bool {
        let address = url.absoluteString
        if let index { return index.contains(address) }
        guard profile.hydrateLibrary == nil else {
            return pages.contains { $0.url.absoluteString == address }
        }
        let addresses = Set(pages.lazy.map { $0.url.absoluteString })
        index = addresses
        return addresses.contains(address)
    }

    func isInReadingList(_ url: URL) -> Bool {
        contains(url, in: profile.readingList, index: &profile.readingAddresses)
    }

    func toggleReadingList(for tab: BrowserTab) { togglePage(of: tab, toggleReadingList(_:_:)) }

    func toggleReadingList(_ title: String, _ url: URL) {
        if let page = profile.readingList.first(where: { $0.url.absoluteString == url.absoluteString }) {
            removeReading(page)
        } else {
            keepReading(Bookmark(title: title, url: url))
        }
    }

    private func keepReading(_ page: Bookmark, imported: Bool = false) {
        keep(page, in: \.readingList, key: Keys.readingList,
             kind: .readingAdded, action: "Undo reading list save", imported: imported)
    }

    func removeReading(_ page: Bookmark) {
        guard !browser.retired else { return }
        profile.articles.clearFailure(page.id)
        remove(page.id, from: \.readingList, key: Keys.readingList, kind: .readingRemoved)
    }

    func applyReadingChanges(_ changes: [BrowserEntry.ReadingChange]) {
        for change in changes {
            guard let page = profile.readingList.first(where: { $0.id == change.id }),
                  (page.readAt != nil) != change.read else { continue }
            markRead(page, read: change.read)
        }
    }

    func markRead(_ page: Bookmark, read: Bool) {
        guard !browser.retired else { return }
        guard let index = profile.readingList.firstIndex(where: { $0.id == page.id }) else { return }
        profile.readingList[index].readAt = read ? Date() : nil
        browser.persist(profile.readingList, key: Keys.readingList)
    }

    func addShortcut(name: String, address: String) {
        keepShortcut(QuickLink(title: name, address: address))
    }

    @ObservationIgnored private var localResults: [UUID: (typed: String, work: Task<AddressSuggestions.LocalResults, Never>)] = [:]
    @ObservationIgnored private var libraries: [Bool: (revision: Int, library: AddressSuggestions.Library)] = [:]
    private(set) var suggestionRevision = 0

    func invalidateSuggestions() {
        for result in localResults.values { result.work.cancel() }
        localResults.removeAll()
        libraries.removeAll()
        suggestionRevision += 1
    }

    func suggestions(for typed: String, in tab: BrowserTab) -> Task<AddressSuggestions.LocalResults, Never> {
        if let cached = localResults[tab.id], cached.typed == typed { return cached.work }
        endSuggestions(in: tab)
        let library: AddressSuggestions.Library
        if let cached = libraries[tab.isPrivate], cached.revision == profile.libraryRevision {
            library = cached.library
        } else {
            library = AddressSuggestions.Library(visited: suggestedActivity(in: tab).visits,
                                                 bookmarks: profile.bookmarks,
                                                 favorites: browser.privacy.showsFavorites(in: tab) ? profile.shortcuts : [])
            libraries[tab.isPrivate] = (profile.libraryRevision, library)
        }
        let work = library.rank(typed, excluding: suggestionExclusion())
        localResults[tab.id] = (typed, work)
        return work
    }

    func endSuggestions(in tab: BrowserTab) { localResults.removeValue(forKey: tab.id)?.work.cancel() }

    @ObservationIgnored var bangSearch: BangSearch?

    func matchingBangs(_ token: String, resolver: BangResolver, bangs: BangPreferences, recent: [String]) async -> [String] {
        if token == "!" { return await resolver.suggestions(recent: recent) }
        if bangSearch?.table !== resolver.table { bangSearch = BangSearch(table: resolver.table) }
        return await bangSearch?.suggestions(for: token, bangs: bangs) ?? []
    }

    /// Regular activity is never suggested to a private tab. Bookmarks and favorites are explicitly saved.
    /// Locked History stays out of suggestions, Start Page Recent, past searches, and favorite offers until unlocked.
    func suggestedActivity(in tab: BrowserTab) -> (visits: [HistoryEntry], closed: [TabManager.ClosedTab], searches: [String], bangs: [String]) {
        guard !tab.isPrivate else { return ([], [], [], []) }
        let locked = browser.privacy.historyLocked
        return (locked ? [] : profile.history, browser.tabManager.recentlyClosed, locked ? [] : profile.pastSearches,
                locked ? [] : profile.searchHistory.compactMap(\.bang))
    }

    private func suggestionExclusion() -> @Sendable (URL) -> Bool {
        let sites = profile.unrecordedSites
        let excludeAdult = browser.privacy.excludeAdultSites
        return { PrivacyController.isUnrecorded($0.host, manual: sites, excludeAdultSites: excludeAdult) }
    }

    func suggestedTabs(in tab: BrowserTab, matching typed: String? = nil) async -> [OpenTabCandidate] {
        let revision = suggestionRevision
        let snapshot = browser.tabManager.tabs.compactMap { other -> OpenTabCandidate? in
            guard other.id != tab.id, other.isPrivate == tab.isPrivate, other.url != nil,
                  !browser.privacy.isLocked(other) else { return nil }
            return OpenTabCandidate(id: other.id, title: other.title, displayHost: other.displayHost, url: other.url)
        }
        let matches = await OpenTabCandidate.suggestions(in: snapshot, matching: typed, excluding: suggestionExclusion())
        guard revision == suggestionRevision, !Task.isCancelled else { return [] }
        return matches
    }

    func rememberSearch(_ query: String, in tab: BrowserTab, isBang: Bool = false) {
        guard !browser.retired else { return }
        guard !tab.isPrivate else { return }
        profile.recordSearch(.init(query, isBang: isBang))
    }

    func removePastSearch(_ query: String) {
        guard !browser.retired else { return }
        profile.searchHistory.removeAll { $0.query?.caseInsensitiveCompare(query) == .orderedSame }
        browser.persist(profile.searchHistory, key: Keys.searches)
    }

    func importSharedPages() {
        guard !browser.retired, let systemLibrary = profile.systemLibrary, profile.importing == nil else { return }
        profile.importing = Task { [browser, profile] in
            defer { profile.importing = nil }
            await profile.hydrateLibrary?.value
            let items = await systemLibrary.savedPages()
            let changes = await systemLibrary.readingChanges()
            guard !browser.retired else { return }
            for (_, item) in items {
                let url = Kagi.withoutToken(item.page)
                let title = url.host ?? url.absoluteString
                switch item.action {
                case .bookmark where !isBookmarked(url): keepBookmark(Bookmark(title: title, url: url), imported: true)
                case .reading where !isInReadingList(url): keepReading(Bookmark(title: title, url: url), imported: true)
                default: break
                }
            }
            applyReadingChanges(changes.map(\.1))
            await profile.snapshots.finish()
            await profile.indexing?.value
            await systemLibrary.remove(items.map(\.0) + changes.map(\.0))
            await systemLibrary.redrawWidget()
        }
    }

    func saveFolder(_ name: String, under parent: Bookmark.Path, replacing old: Bookmark.Path?) {
        guard !browser.retired else { return }
        let path = parent + [Bookmark.Folder(name)]
        guard parent.isEmpty || profile.folders.contains(parent), !profile.folders.contains(path), path.count <= 64 else { return }
        if let old {
            guard profile.folders.contains(old), old.dropLast().elementsEqual(parent) else { return }
            changePaths([old: path])
            browser.persist(profile.bookmarks, key: Keys.bookmarks)
        } else {
            profile.folders.append(path)
        }
        browser.persist(profile.folders, key: Keys.folders)
        browser.haptics.play(.libraryChange)
    }

    /// Everything the folders hold, and every window showing them, follows them to their new paths.
    private func changePaths(_ new: [Bookmark.Path: Bookmark.Path]) {
        guard !new.isEmpty else { return }
        func moved(_ path: Bookmark.Path) -> Bookmark.Path {
            for end in path.indices {
                if let folder = new[Array(path[...end])] { return folder + path[(end + 1)...] }
            }
            return path
        }
        profile.folders = profile.folders.map(moved)
        profile.bookmarks = profile.bookmarks.map { page in
            var copy = page
            copy.path = moved(page.path)
            return copy
        }
        for window in profile.windows.allObjects { window.library.invalidateUndo(for: Keys.bookmarks) }
        profile.folderMoved.send(moved)
    }

    /// Moves bookmarks, and folders with all they hold, to `parent` in the order given: ahead of the row of their kind
    /// in `next`, or last. All of them move or none do.
    func move(_ rows: [LibraryRows.BookmarkRow], into parent: Bookmark.Path, before next: [LibraryRows.BookmarkRow] = []) {
        guard !browser.retired, profile.hydrateLibrary == nil,
              parent.isEmpty || profile.folders.contains(parent) else { return }
        let old = (bookmarks: profile.bookmarks, folders: profile.folders)
        var taken = Set(old.folders)
        var paths: [Bookmark.Path] = [], changes: [Bookmark.Path: Bookmark.Path] = [:]
        for case .folder(let path) in rows where taken.contains(path) {
            guard !parent.starts(with: path) else { return }
            guard parent != Array(path.dropLast()) else { paths.append(path); continue }
            let deepest = old.folders.lazy.filter { $0.starts(with: path) }.map(\.count).max() ?? path.count
            guard parent.count + 1 + deepest - path.count <= 64, let folder = path.last else { return }
            // Another folder there can have the same name.
            guard let free = (1...).lazy.map({ parent + [Bookmark.Folder(folder.name, occurrence: $0)] })
                .first(where: { !taken.contains($0) }) else { return }
            taken.insert(free)
            changes[path] = free
            paths.append(free)
        }
        changePaths(changes)

        let ahead = Set(next.map(\.id))
        var folders = profile.folders
        let movingFolders = paths.flatMap { path in folders.take { $0.starts(with: path) }.map(\.element) }
        folders.insert(contentsOf: movingFolders, at: folders.firstIndex { ahead.contains($0) } ?? folders.endIndex)
        profile.folders = folders

        let ids = rows.compactMap { row in if case .page(let page, _) = row { page.id } else { nil } }
        let picked = Set(ids)
        var pages = profile.bookmarks
        let moving = Dictionary(pages.take { picked.contains($0.id) }.map { ($0.element.id, $0.element) }) { first, _ in first }
        pages.insert(contentsOf: ids.compactMap { id in
            var page = moving[id]
            page?.path = parent
            return page
        }, at: pages.firstIndex { ahead.contains($0.id) } ?? pages.endIndex)
        profile.bookmarks = pages

        // The rows move as the finger lets go, not once their list has been prepared again.
        profile.rootRows[.bookmarks] = LibraryRows(bookmarks: profile.bookmarks, folders: profile.folders, history: [],
                                                   query: "", calendar: .current, match: LibraryList.matches,
                                                   cancellation: Progress())
        persistFolders()
        // One row that only changes places is as quick to drag back.
        guard rows.count > 1 || rows.contains(where: { $0.parent != parent }) else { return }
        let new = (bookmarks: profile.bookmarks, folders: profile.folders)
        offerUndo(for: Keys.bookmarks, kind: .changesSaved, action: "Undo move") { store in
            // Never roll back what another window has changed since.
            guard store.profile.bookmarks == new.bookmarks, store.profile.folders == new.folders else { return }
            store.changePaths(Dictionary(uniqueKeysWithValues: changes.map { ($1, $0) }))
            store.profile.folders = old.folders
            store.profile.bookmarks = old.bookmarks
            store.persistFolders()
        }
    }

    /// How much goes with these rows, themselves included, nil once they are gone. A launch that is still reading the
    /// saved library can show a folder before its bookmarks, so this waits for them.
    func contents(of rows: [LibraryRows.BookmarkRow]) async -> (bookmarks: Int, folders: Int)? {
        await profile.hydrateLibrary?.value
        let picked = BookmarkSelection(rows)
        let pages = profile.bookmarks.count { picked.contains(.page($0, depth: 0)) }
        let folders = profile.folders.count { picked.contains(.folder($0)) }
        return pages + folders > 0 ? (pages, folders) : nil
    }

    /// Deletes bookmarks, and folders with all they hold. Ask for their `contents` first, which also waits for the
    /// saved library.
    func remove(_ rows: [LibraryRows.BookmarkRow]) {
        guard !browser.retired, profile.hydrateLibrary == nil else { return }
        let picked = BookmarkSelection(rows)
        let folders = profile.folders.take { picked.contains(.folder($0)) }
        let pages = profile.bookmarks.take { picked.contains(.page($0, depth: 0)) }
        guard !folders.isEmpty || !pages.isEmpty else { return }
        let kept = Set(profile.bookmarks.map(\.url))
        if !folders.isEmpty {
            for window in profile.windows.allObjects { window.library.invalidateUndo(for: Keys.bookmarks) }
            profile.folderMoved.send { path in picked.folder(holding: path).map { Array($0.dropLast()) } ?? path }
        }
        persistFolders()
        let title = rows.count > 1 ? LibraryRows.summary(bookmarks: pages.count, folders: folders.count) + " deleted" : nil
        offerUndo(for: Keys.bookmarks, kind: folders.isEmpty ? .bookmarkRemoved : .folderRemoved, title: title,
                  action: "Undo removal") { store in
            // Another window can have made the folder again or saved one of its pages since.
            let current = Set(store.profile.folders)
            let ids = Set(store.profile.bookmarks.map(\.id))
            let saved = Set(store.profile.bookmarks.map(\.url)).subtracting(kept)
            store.profile.folders.putBack(folders.filter { !current.contains($0.element) })
            store.profile.bookmarks.putBack(pages.filter { !ids.contains($0.element.id) && !saved.contains($0.element.url) })
            store.persistFolders()
        }
    }

    private func persistFolders() {
        browser.persist(profile.bookmarks, key: Keys.bookmarks)
        browser.persist(profile.folders, key: Keys.folders)
        browser.haptics.play(.libraryChange)
    }

    @discardableResult
    func importBookmarks(_ imported: [Bookmark], folders importedFolders: [Bookmark.Path] = []) async throws -> Int {
        let browser = browser
        await profile.hydrateLibrary?.value
        try Task.checkCancellation()
        let merged = await profile.preparedBookmarks(imported, folders: importedFolders)
        try Task.checkCancellation()
        guard !browser.retired else { throw CancellationError() }
        let count = merged.pages.count - profile.bookmarks.count
        profile.folders = merged.folders
        profile.bookmarks = merged.pages
        browser.persist(profile.folders, key: Keys.folders)
        browser.persist(profile.bookmarks, key: Keys.bookmarks)
        return count
    }

    func exportBookmarks() async -> (data: Data, count: Int) {
        await profile.hydrateLibrary?.value
        let pages = profile.bookmarks
        return (await BookmarkFile.export(pages, folders: profile.folders), pages.count)
    }

    func isBookmarked(_ url: URL) -> Bool {
        contains(url, in: profile.bookmarks, index: &profile.bookmarkAddresses)
    }

    func toggleBookmark(for tab: BrowserTab) { togglePage(of: tab, toggleBookmark(_:_:)) }

    func toggleBookmark(_ title: String, _ url: URL) {
        if let page = profile.bookmarks.first(where: { $0.url.absoluteString == url.absoluteString }) {
            removeBookmark(page)
        } else {
            keepBookmark(Bookmark(title: title, url: url))
        }
    }

    func keepBookmark(_ page: Bookmark, imported: Bool = false) {
        guard page.path.isEmpty || profile.folders.contains(page.path) else { return }
        keep(page, in: \.bookmarks, key: Keys.bookmarks, kind: .bookmarkSaved, action: "Undo bookmark", imported: imported)
    }

    #if XENON_FEATURE_SYNC
    /// Every bookmark and folder of this profile, on this device only.
    func removeAllBookmarks() async {
        await profile.hydrateLibrary?.value
        guard !browser.retired else { return }
        for window in profile.windows.allObjects { window.library.invalidateUndo(for: Keys.bookmarks) }
        profile.forgetBackup(for: Keys.bookmarks)
        profile.forgetBackup(for: Keys.folders)
        profile.bookmarks = []
        profile.folders = []
        browser.persist(profile.bookmarks, key: Keys.bookmarks)
        browser.persist(profile.folders, key: Keys.folders)
    }
    #endif

    func removeBookmark(_ page: Bookmark) {
        remove(page.id, from: \.bookmarks, key: Keys.bookmarks, kind: .bookmarkRemoved)
    }

    func clearHistory(in range: Range<Date>, only id: UUID? = nil) {
        guard !browser.retired else { return }
        profile.invalidateHistory()
        if profile.hydrateLibrary != nil, id == nil { profile.removedDates.append(range) }
        let old = profile.history.first { $0.id == id }
        // WebKit's lists have no dates, so a range clears them all.
        if let page = old?.historyKey {
            profile.forgetTabHistories { $0.contains { HistoryEntry.key($0) == page } }
        } else {
            profile.forgetTabHistories()
        }
        if id == nil {
            profile.forgetTotals(in: range)
        } else if let host = DomainName.normalize(old?.url.host) {
            profile.forgetTotals(in: range, matching: .host(host))
        }
        var removedVisits = id == nil && clearRelatedActivity(in: range)
        profile.history = profile.history.compactMap { entry in
            if let id, entry.id != id { return entry }
            let remaining = entry.excluding(range)
            if remaining?.visitCount != entry.visitCount { removedVisits = true }
            return remaining
        }.sorted { $0.lastVisitedAt > $1.lastVisitedAt }
        notice = nil
        if let old {
            let remaining = old.excluding(range)
            offerUndo(for: Keys.history, kind: .visitRemoved, action: "Undo removal") { store in
                guard store.profile.history.first(where: { $0.id == old.id }) == remaining,
                      !store.profile.history.contains(where: { $0.id != old.id && $0.historyKey == old.historyKey })
                else { return }
                // Rebuild the bounded index only after the restored visit is in recency order.
                var restored = store.profile.history.filter { $0.id != old.id }
                restored.append(old)
                restored.sort { $0.lastVisitedAt > $1.lastVisitedAt }
                store.profile.history = restored
                store.browser.persist(store.profile.historyIndex, key: Keys.history)
                store.browser.haptics.play(.libraryChange)
            }
        }
        browser.persist(profile.history, key: Keys.history)
        browser.tabManager.protectChanges()
        if removedVisits { browser.haptics.play(.discard) }
    }

    func clearHistory() {
        guard !browser.retired else { return }
        if removeHistory() { browser.haptics.play(.discard) }
    }

    func clearHistoryAndWebsiteData() async {
        let browser = browser
        var changed = removeHistory()
        // WebKit doesn't report a removal count. Only check for records if history was empty.
        if !changed { changed = !(await websiteData()).isEmpty }
        await clearWebsiteData()
        if changed { browser.haptics.play(.discard) }
    }

    private func clearRelatedActivity(in range: Range<Date>?) -> Bool {
        let changed = profile.clearClosedTabs(in: range)
        let before = profile.searchHistory.count
        profile.forgetBackup(for: Keys.searches)
        if let range {
            profile.searchHistory.removeAll { $0.searchedAt.map(range.contains) == true }
        } else {
            profile.searchHistory.removeAll()
        }
        browser.persist(profile.searchHistory, key: Keys.searches)
        return changed || before != profile.searchHistory.count
    }

    private func removeHistory() -> Bool {
        guard !browser.retired else { return false }
        let changed = clearRelatedActivity(in: nil) || !profile.history.isEmpty
        notice = nil
        profile.invalidateHistory()
        profile.forgetTabHistories()
        if profile.hydrateLibrary != nil { profile.clearedHistory = true }
        profile.forgetTotals()
        profile.history = []
        profile.pendingLibraryWrites.remove(Keys.history)
        profile.snapshots.removeLibrary(Keys.history)
        profile.siteIcons.clear()
        browser.tabManager.protectChanges()
        return changed
    }

    func websiteData() async -> [WKWebsiteDataRecord] {
        await profile.websiteDataStore.records()
    }

    func clearWebsiteData(for records: [WKWebsiteDataRecord], type: String? = nil) async {
        guard !browser.retired else { return }
        profile.forgetTabHistories(of: records)
        await profile.websiteDataStore.remove(records, type: type)
    }

    func clearWebsiteData() async {
        guard !browser.retired else { return }
        profile.forgetTabHistories()
        await profile.websiteDataStore.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
    }

    /// Whether history has the visit now.
    @discardableResult
    func recordNavigation(tab: BrowserTab, url: URL, title: String, countsAsVisit: Bool) -> Bool {
        guard !browser.retired, !tab.isPrivate, browser.tabManager.tabs.contains(where: { $0.id == tab.id }) else { return false }
        browser.tabManager.persistSession()
        let url = Kagi.withoutToken(url)
        guard tab.canKeepPage, countsAsVisit, url.isHTTPOrHTTPS else { return false }

        if profile.support.unlockAppearance(for: url) {
            tab.offeredTheme = .t3
        }

        guard !browser.privacy.isUnrecorded(url) else { return false }
        count(1, to: url, in: tab)
        profile.recordVisit(HistoryEntry(title: title, url: url))
        return true
    }

    private func count(_ visits: Int, to url: URL, in tab: BrowserTab) {
        if let host = DomainName.normalize(url.host) { profile.count(.page(host: host, visits)) }
        if tab.isDarkPage { profile.count(.tally(.pagesDarkened, visits)) }
    }

    func retitleVisit(url: URL, title: String) {
        guard !browser.retired else { return }
        profile.retitleVisit(to: url, title)
    }

    /// Takes back a visit `recordNavigation` added. False when history has been cleared of it since.
    func withdrawVisit(tab: BrowserTab, url: URL, since date: Date) -> Bool {
        guard !browser.retired, profile.withdrawVisit(to: url, since: date) else { return false }
        count(-1, to: url, in: tab)
        return true
    }
}

private extension Array {
    /// Removes the matches and returns each with the place it held.
    mutating func take(where matches: (Element) -> Bool) -> [(offset: Int, element: Element)] {
        let taken = enumerated().filter { matches($0.element) }
        removeAll(where: matches)
        return taken
    }

    /// Returns items to the places they held, in one pass over a large library.
    mutating func putBack(_ items: [(offset: Int, element: Element)]) {
        var rest = self[...]
        var merged: [Element] = []
        for (offset, item) in items {
            let between = rest.prefix(Swift.max(0, offset - merged.count))
            merged += between
            rest = rest.dropFirst(between.count)
            merged.append(item)
        }
        self = merged + rest
    }
}

/// The two large Library collections share one search. Keep the order of the saved pages
/// and expand visits into their individual days before giving anything to the list.
struct LibraryRows: Sendable {
    typealias Match = @Sendable (String, String, String) -> Bool

    enum BookmarkRow: Identifiable {
        case folder(Bookmark.Path), page(Bookmark, depth: Int), nothing(in: Bookmark.Path)

        var id: AnyHashable {
            switch self {
            case .folder(let path): path
            case .page(let page, _): page.id
            case .nothing(let path): [path]
            }
        }

        /// The folder this row is in.
        var parent: Bookmark.Path {
            switch self {
            case .folder(let path): Array(path.dropLast())
            case .page(let page, _): page.path
            case .nothing(let path): path
            }
        }
    }

    /// Where dragged rows land in `parent`: ahead of the row of their kind in `next`, or last. The list marks it above
    /// the row at `line`.
    struct Place {
        var parent: Bookmark.Path
        var next: [BookmarkRow] = []
        var line: Int
    }

    /// The place for rows dropped in the gap above the one at `index`. Folders stay ahead of the bookmarks beside them.
    /// The gap under an open folder's last row ends that folder too, so rows that come from further out stay there.
    /// Nil when they would stay where they are.
    static func place(_ dragged: [BookmarkRow], above index: Int, in rows: [BookmarkRow], open: Set<Bookmark.Path>) -> Place? {
        let moving = BookmarkSelection(dragged)
        guard 0...rows.count ~= index, let first = rows.firstIndex(where: moving.contains),
              let last = rows.lastIndex(where: moving.contains) else { return nil }
        let folders = dragged.count { if case .folder = $0 { true } else { false } }
        let homes = Set(dragged.map(\.parent))
        let home = homes.count == 1 ? homes.first : nil

        func place(above index: Int) -> Place {
            let above = rows[..<index].last { !moving.contains($0) }
            let below = rows[index...].first { !moving.contains($0) }
            var parent = above?.parent ?? []
            if case .folder(let folder) = above, open.contains(folder) { parent = folder }
            var folder: Int?
            if case .folder = below {
                if folders > 0 { (parent, folder) = (below?.parent ?? [], rows.firstIndex { $0.id == below?.id }) }
            } else if let home, parent.starts(with: home), home.starts(with: below?.parent ?? []) {
                parent = home
            }
            // The bookmark that follows these, or the first beside a folder.
            let onlyFolders = folders == dragged.count
            let page = rows[(onlyFolders ? 0 : index)...].firstIndex {
                if case .page(let page, _) = $0 { page.path == parent && !moving.contains($0) } else { false }
            }
            let end = rows.lastIndex { $0.parent.starts(with: parent) || $0.id == AnyHashable(parent) }.map { $0 + 1 }
            return Place(parent: parent, next: [folder, onlyFolders ? nil : page].compactMap { $0.map { rows[$0] } },
                         line: folder ?? page ?? end ?? rows.count)
        }

        let new = place(above: index), current = place(above: first)
        let together = home != nil && rows[first...last].allSatisfy(moving.contains)
        return together && new.parent == current.parent && new.next.map(\.id) == current.next.map(\.id) ? nil : new
    }

    /// The way to a folder, as one line.
    static func name(of path: Bookmark.Path) -> String {
        path.isEmpty ? "Bookmarks" : path.map(\.label).joined(separator: " › ")
    }

    /// "2 folders and 5 bookmarks"
    static func summary(bookmarks: Int, folders: Int) -> String {
        [(folders, "folder"), (bookmarks, "bookmark")].filter { $0.0 > 0 }
            .map { "\($0.formatted()) \($1)\($0 == 1 ? "" : "s")" }.joined(separator: " and ")
    }

    /// What each folder holds, by its path. The top level is the empty path, which also holds every match of a search.
    private var folders: [Bookmark.Path: [Bookmark.Path]] = [:]
    private var pages: [Bookmark.Path: [Bookmark]] = [:]
    var days: [(date: Date, visits: [HistoryEntry])] = []
    let calendar: Calendar

    fileprivate init?(bookmarks: [Bookmark], folders: [Bookmark.Path], history: [HistoryEntry],
                      query: String, calendar: Calendar, match: Match, cancellation: Progress) {
        self.calendar = calendar
        if query.isEmpty {
            for path in folders {
                guard !cancellation.isCancelled else { return nil }
                self.folders[Array(path.dropLast()), default: []].append(path)
            }
        }
        for page in bookmarks {
            guard !cancellation.isCancelled else { return nil }
            if query.isEmpty {
                pages[page.path, default: []].append(page)
            } else if match(query, page.title, page.url.absoluteString) {
                pages[[], default: []].append(page)
            }
        }
        guard !history.isEmpty else { return }
        var matches = [HistoryEntry]()
        for visit in history {
            guard !cancellation.isCancelled else { return nil }
            if query.isEmpty || match(query, visit.title, visit.url.absoluteString) { matches.append(visit) }
        }
        let groups = HistoryDateRange.grouped(matches, calendar: calendar)
        for date in groups.keys.sorted(by: >) {
            guard !cancellation.isCancelled else { return nil }
            days.append((date, groups[date, default: []].sorted { $0.lastVisitedAt > $1.lastVisitedAt }))
        }
    }

    /// One list of what `top` holds and everything inside the open folders, each folder ahead of what it holds.
    /// Every folder counts as open when none are given.
    func bookmarks(in top: Bookmark.Path = [], open: Set<Bookmark.Path>? = nil) -> [BookmarkRow] {
        var rows: [BookmarkRow] = []
        func add(_ path: Bookmark.Path) {
            for child in folders[path] ?? [] {
                rows.append(.folder(child))
                guard open?.contains(child) ?? true else { continue }
                let count = rows.count
                add(child)
                if rows.count == count { rows.append(.nothing(in: child)) }
            }
            for page in pages[path] ?? [] { rows.append(.page(page, depth: path.count)) }
        }
        add(top)
        return rows
    }
}

/// Bookmarks and folders picked to be moved or deleted together. A folder stands for everything in it.
struct BookmarkSelection {
    typealias Row = LibraryRows.BookmarkRow
    private var ids: Set<AnyHashable>

    init(_ rows: [Row] = []) { ids = Set(rows.map(\.id)) }

    var count: Int { ids.count }

    /// How many picked rows neither show nor hold one that does.
    func count(outside visible: [Row]) -> Int {
        ids.subtracting(visible.flatMap { row in
            [row.id] + row.parent.indices.map { AnyHashable(Array(row.parent[...$0])) }
        }).count
    }

    /// The picked folder that `path` is, or is in.
    func folder(holding path: Bookmark.Path) -> Bookmark.Path? {
        path.indices.lazy.map { Array(path[...$0]) }.first { ids.contains($0) }
    }

    func contains(_ row: Row) -> Bool { ids.contains(row.id) || folder(holding: row.parent) != nil }

    mutating func toggle(_ row: Row, in rows: LibraryRows) {
        guard contains(row) else {
            if case .folder(let path) = row { ids.subtract(rows.bookmarks(in: path).map(\.id)) }
            ids.insert(row.id)
            return
        }
        // Its folder no longer goes as a whole, so whatever else is in there is picked by itself.
        while let folder = folder(holding: row.parent) {
            ids.remove(folder)
            ids.formUnion(rows.bookmarks(in: folder, open: []).map(\.id))
        }
        ids.remove(row.id)
    }

    /// The picked rows in list order, leaving out what goes with a picked folder.
    func rows(in rows: LibraryRows) -> [Row] {
        rows.bookmarks().filter { ids.contains($0.id) && folder(holding: $0.parent) == nil }
    }

    mutating func follow(_ moved: (Bookmark.Path) -> Bookmark.Path) {
        ids = Set(ids.map { id in (id as? Bookmark.Path).map { AnyHashable(moved($0)) } ?? id })
    }

    /// Lets go of what another window has deleted.
    mutating func keep(_ bookmarks: [Bookmark], _ folders: [Bookmark.Path]) {
        ids.formIntersection(bookmarks.map { AnyHashable($0.id) } + folders.map { AnyHashable($0) })
    }
}

extension BrowserStore.Profile {
    /// Prepare the first frame once per collection change, shared by all windows.
    /// Take the snapshot after a burst of edits (such as removing and reinserting a visit).
    func prepareRoot(_ kind: BrowserSheet) {
        // A cleared visit leaves at once. Bookmarks stay until the new rows are ready, so an edit
        // inside an open folder does not empty the list for a moment.
        if kind == .history { rootRows[kind] = nil }
        preparingRows[kind]?.cancel()
        preparingRows[kind] = Task { [weak self] in
            guard !Task.isCancelled, let self, !disposed else { return }
            let rows = await libraryRows(kind, query: "", match: LibraryList.matches)
            guard !Task.isCancelled, !disposed else { return }
            rootRows[kind] = rows
            preparingRows[kind] = nil
        }
    }

    func libraryRows(_ kind: BrowserSheet, query: String, calendar: Calendar = .current,
                     match: @escaping LibraryRows.Match) async -> LibraryRows? {
        let pages = kind == .bookmarks ? bookmarks : []
        let paths = kind == .bookmarks ? folders : []
        let visits = kind == .history ? historyIndex : nil
        // Dispatch keeps a stalled comparison off the cooperative pool. Dispatch blocks
        // do not inherit the caller's cancellation, so forward it to the scan.
        let cancellation = Progress()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { reply in
                DispatchQueue.global(qos: .userInitiated).async {
                    reply.resume(returning: LibraryRows(bookmarks: pages, folders: paths, history: visits?.entries ?? [],
                                                        query: query, calendar: calendar,
                                                        match: match, cancellation: cancellation))
                }
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    private typealias Keys = BrowserStore.Keys

    /// Keep the ordered tiles and their lookup together, including during off-main restoration.
    struct Favorites: Sendable {
        let links: [QuickLink]
        let byURL: [String: QuickLink]

        init(_ links: [QuickLink]) {
            self.links = links
            var index: [String: QuickLink] = [:]
            for link in links {
                // Several saved addresses can resolve to the same page. Toggle the first visible match.
                if let key = BrowserAddressResolver.resolveSaved(link.address)?.absoluteString, index[key] == nil {
                    index[key] = link
                }
            }
            byURL = index
        }
    }

    fileprivate struct Library: Sendable {
        let bookmarks: [Bookmark]
        let folders: [Bookmark.Path]
        let reading: [Bookmark]?
        let readingIndexIntact: Bool
        let history: [HistoryEntry]
        let favorites: Favorites
    }

    /// Reads the saved library away from the main actor and merges it with what is already on screen.
    func readLibrary() {
        hydrateLibrary = Task {
            let files = snapshots
            let (library, reader) = await BrowserStore.SnapshotReader(defaults: defaults).readLists { $0.library(in: files) }
            await restoreSettings?.value
            guard !disposed else { return }
            var purging: Bool { clearedHistory || !removedDates.isEmpty || !removedHosts.isEmpty || needsAdultPurge }
            var migrations = reader.migrations
            if clearedHistory { migrations[Keys.history] = nil }
            if purging { migrations[BrowserStore.SnapshotReader.backupKey(Keys.history)] = nil }
            await snapshots.migrateLibrary(migrations)
            guard !disposed else { return }
            reader.reportDamage(excluding: purging ? Keys.history : nil, snapshots: snapshots)
            await hydrate(library)
        }
    }

    private func hydrate(_ saved: Library) async {
        // Apply changes made on the start page before publishing the saved library. Recheck the
        // revision after each suspension so a concurrent edit can never be replaced.
        let merged = bookmarks.isEmpty && folders.isEmpty
            ? (pages: saved.bookmarks, folders: saved.folders)
            : await preparedBookmarks(saved.bookmarks, folders: saved.folders)
        guard !disposed else { return }
        bookmarks = merged.pages
        folders = merged.folders
        // An unreadable index is not evidence that every article has been removed.
        if let reading = saved.reading {
            if readingList.isEmpty {
                readingList = reading
            } else {
                let kept = Set(readingList.map(\.url))
                readingList += reading.filter { !kept.contains($0.url) }
            }
        }
        articles.prune(keeping: saved.reading != nil && saved.readingIndexIntact ? readingList : nil)
        if shortcuts.isEmpty {
            favorites = saved.favorites
        } else {
            let favorites = Set(shortcuts.map(\.address))
            shortcuts = saved.favorites.links.filter { !favorites.contains($0.address) } + shortcuts
        }
        if needsAdultPurge { await adultSiteUpdate?.value }
        guard !disposed else { return }
        let purgeAdult = needsAdultPurge
        if purgeAdult { purgeAdultVisits() }
        if !clearedHistory {
            var previous = saved.history
            if !removedHosts.isEmpty || purgeAdult {
                previous.removeAll {
                    PrivacyController.isUnrecorded($0.url.host, manual: removedHosts, excludeAdultSites: purgeAdult)
                }
                if previous.count != saved.history.count { pendingLibraryWrites.insert(Keys.history) }
            }
            for range in removedDates { previous = previous.compactMap { $0.excluding(range) } }
            if !removedDates.isEmpty { previous.sort { $0.lastVisitedAt > $1.lastVisitedAt } }
            let liveHistory = !removedHosts.isEmpty
                ? history.filter { !PrivacyController.isUnrecorded($0.url.host, manual: removedHosts, excludeAdultSites: false) }
                : history
            if liveHistory.count != history.count { pendingLibraryWrites.insert(Keys.history) }
            if !liveHistory.isEmpty {
                var byPage = Dictionary(previous.map { ($0.historyKey, $0) }, uniquingKeysWith: { first, _ in first })
                let new = liveHistory.map { entry in
                    guard var existing = byPage.removeValue(forKey: entry.historyKey) else { return entry }
                    existing.includeVisits(from: entry)
                    return existing
                }
                previous = new + previous.filter { byPage[$0.historyKey] != nil }
            }
            history = previous
        }
        if purgeAdult {
            purgeClosedTabs()
            invalidateSuggestions()
        }
        // The loaded library includes its first rows. Edits while these workers run
        // cancel the corresponding snapshot and are still part of the pending writes.
        for work in preparingRows.values { await work.value }
        guard !disposed else { return }
        hydrateLibrary = nil
        purgeUnrecordedIcons()
        refreshSystemLibrary()
        removedDates.removeAll()
        removedHosts.removeAll()
        finishAdultPurge()
        for key in pendingLibraryWrites {
            switch key {
            case Keys.bookmarks: save(bookmarks, key: key)
            case Keys.folders: save(folders, key: key)
            case Keys.readingList: save(readingList, key: key)
            case Keys.shortcuts: save(shortcuts, key: key)
            case Keys.history: save(history, key: key)
            default: break
            }
        }
        pendingLibraryWrites.removeAll()
    }

    fileprivate func preparedBookmarks(_ pages: [Bookmark], folders paths: [Bookmark.Path]) async
        -> (pages: [Bookmark], folders: [Bookmark.Path]) {
        while true {
            let revision = libraryRevision
            let merged = await BookmarkFile.merging(pages, folders: paths, into: bookmarks, folders: folders)
            if libraryRevision == revision || Task.isCancelled { return merged }
        }
    }

    // Hydration belongs to the profile even when the window that started it has retired.
    func save<T: Encodable & Sendable>(_ value: T, key: String) {
        if restoreSettings != nil, [Keys.preferences, Keys.links, Keys.sites, Keys.unrecordedSites,
                                    Keys.shieldExceptions, Keys.searches].contains(key) {
            pendingSettings.insert(key)
            return
        }
        if hydrateLibrary != nil, key == Keys.folders || Keys.library.contains(key),
           !(key == Keys.history && clearedHistory) {
            pendingLibraryWrites.insert(key)
            return
        }
        if key == Keys.history {
            snapshots.saveLibrary(key: key) { [self] in historyIndex }
        } else if Keys.library.contains(key) {
            snapshots.saveLibrary(key: key) { value }
        } else {
            snapshots.save(value, key: key)
        }
        if key == Keys.bookmarks || key == Keys.shortcuts { purgeUnrecordedIcons() }
        if [Keys.bookmarks, Keys.readingList, Keys.shortcuts].contains(key) { refreshSystemLibrary() }
    }
}

private extension BrowserStore.SnapshotReader {
    mutating func library(in snapshots: BrowserSnapshots) -> BrowserStore.Profile.Library {
        typealias Keys = BrowserStore.Keys
        for key in Keys.library {
            let backup = Self.backupKey(key)
            migrations[backup] = defaults.data(forKey: backup)
        }
        let shortcuts = collection([QuickLink].self, key: Keys.shortcuts, in: snapshots, missing: [
            QuickLink(title: "Xenon", address: "https://xenonbrowser.com",
                      icon: UIImage(named: "AppIconPreview")?.pngData().map(QuickLink.Icon.picture))
        ])
        return .init(bookmarks: collection([Bookmark].self, key: Keys.bookmarks, in: snapshots) ?? [],
                     folders: read([Bookmark.Path].self, key: Keys.folders) ?? [],
                     reading: collection([Bookmark].self, key: Keys.readingList, in: snapshots),
                     readingIndexIntact: !hasDamage(for: Keys.readingList),
                     history: collection([HistoryEntry].self, key: Keys.history, in: snapshots) ?? [],
                     favorites: .init(shortcuts ?? []))
    }

    mutating func collection<Element: Decodable>(_ type: [Element].Type, key: String, in snapshots: BrowserSnapshots,
                                                 missing: @autoclosure () -> [Element] = []) -> [Element]? {
        // Keep the exact original bytes, including rows a newer decoder might recover.
        let data: Data
        if let legacy = defaults.data(forKey: key) {
            migrations[key] = legacy
            data = legacy
        } else {
            do { data = try Data(contentsOf: snapshots.libraryFile(key)) }
            catch CocoaError.fileReadNoSuchFile {
                // A malformed defaults value is not evidence that all articles were removed.
                return defaults.object(forKey: key) == nil ? missing() : nil
            }
            catch { return nil }
        }
        return decode(type, from: data, key: key)
    }
}

/// Pages offered as favorites, under the heading they come from.
struct FavoriteOffers: Identifiable {
    let title: String
    let pages: [Bookmark]
    var id: String { title }

    @concurrent static func sections(open tabs: [OpenTabCandidate], visits: [HistoryEntry],
                                     bookmarks: [Bookmark], favorites: BrowserStore.Profile.Favorites) async -> [Self] {
        var taken = Set(favorites.byURL.keys)
        func fresh(_ title: String, _ pages: [Bookmark]) -> FavoriteOffers {
            FavoriteOffers(title: title, pages: pages.filter { taken.insert($0.url.absoluteString).inserted })
        }
        let open = tabs.compactMap { tab in tab.url.map { Bookmark(title: tab.title, url: $0) } }
        let most = AddressSuggestions.mostVisited(visits, limit: 8)
            .map { Bookmark(title: $0.name, url: $0.url) }
        let offers = [fresh("Open Tabs", open), fresh("Visited Most", most),
                      fresh("Bookmarks", Array(bookmarks.prefix(20)))]
        return offers.filter { !$0.pages.isEmpty }
    }
}

extension WKWebsiteDataStore {
    /// Every kind of data each site has stored, as Website Data and the Connection panel list it.
    func records() async -> [WKWebsiteDataRecord] {
        await dataRecords(ofTypes: Self.allWebsiteDataTypes())
    }

    /// Website Data can remove a single category. Connection clears the entire site.
    func remove(_ records: [WKWebsiteDataRecord], type: String? = nil) async {
        let types = type.map { Set([$0]) } ?? Self.allWebsiteDataTypes()
        await removeData(ofTypes: types, for: records)
    }
}
