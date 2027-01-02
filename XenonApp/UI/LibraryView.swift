import PassKit
import QuickLook
import SwiftUI
import XenonCore

struct LibraryView: View {
    static let clearHistoryMessage = "This also clears past searches, Recently Closed, and Undo Close in every window of this profile. Open tabs stay open."

    @Environment(BrowserStore.self) private var browser
    @Environment(\.dismiss) private var dismiss
    @Environment(\.browserTheme) private var theme
    @Environment(\.browserAnimation) private var motion
    /// The presenter keeps the chosen list, so a fold can move it to another presentation.
    @Binding var presentation: BrowserSheet.Presentation?
    /// What this view shows while it leaves.
    let showing: BrowserSheet.Presentation
    /// Whether the names of the lists fill one half of the window.
    var spread = false
    /// A page is up in the browser. What the Library stands on leaves too.
    var didOpen: () -> Void = {}

    private var selection: BrowserSheet { showing.destination }
    private var choice: Binding<BrowserSheet> {
        Binding { selection } set: {
            if $0 != selection { showing.browsing.leaveList() }
            presentation?.destination = $0
        }
    }

    var body: some View {
        if spread {
            FoldedPanes(sheetShows: .page, sheetHasSky: selection != .downloads, close: { dismiss() }) {
                NavigationStack { names }
            } page: {
                NavigationStack { chosen.statusClusterInCorner().environment(\.isPaneRoot, true) }
            }
        } else {
            NavigationStack {
                chosen.environment(\.pageClose, selection == .downloads ? { dismiss() } : nil)
            }
            .paneGrip()
            .sheetDetents()
        }
    }

    private var names: some View {
        Form {
            ForEach(BrowserSheet.library) { kind in
                PaneRow(selected: kind == selection) {
                    choice.wrappedValue = kind
                } label: {
                    Label { Text(kind.libraryTitle) } icon: {
                        XenonTheme.glyph(kind.librarySymbol, color: kind.libraryTint, styled: true)
                    }
                }
            }
        }
        .skySheet("Library", theme: theme)
        .settingsPage("Library", overSky: true)
    }

    @ViewBuilder private var chosen: some View {
        // Recently Closed can open from an empty overview. Other lists keep their presenting tab.
        let tab = showing.tab
        if selection == .downloads {
            DownloadsList(isPrivate: tab?.isPrivate == true)
                .settingsPage(selection.libraryTitle)
                .sheetSurface(theme)
        } else {
            let finish = {
                dismiss()
                didOpen()
            }
            LibraryList(kind: selection, tab: tab, browsing: showing.browsing, selection: choice, close: { dismiss() }, finish: finish) { url in
                browser.openLink(url, in: tab, prefersBundled: true)
                finish()
            }
            .skySheet(selection.libraryTitle, theme: theme, skyHeight: selection == .recentlyClosed ? 129 : 176)
            .animation(motion, value: selection)
            .navigationTitle(selection.libraryTitle)
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}

extension View {
    func pageActions(_ title: String, _ url: URL, tab: BrowserTab?, bookmark: Bookmark? = nil, drags: Bool = false,
                     finish: @escaping () -> Void = {}) -> some View {
        modifier(PageActions(title: title, url: url, tab: tab, bookmark: bookmark, drags: drags, finish: finish))
    }

    func favoriteActions(_ favorite: QuickLink, tab: BrowserTab?, startTile: Bool = false,
                         finish: @escaping () -> Void = {}) -> some View {
        modifier(PageActions(title: favorite.title, url: BrowserAddressResolver.resolveSaved(favorite.address),
                             tab: tab, favorite: favorite, startTile: startTile, finish: finish))
    }
}

/// The actions of a row that can be dragged, under a button beside it. On a hold iOS opens a menu just after the
/// row lifts, and the menu then takes the finger that was about to drag.
private struct RowMenu<Actions: View>: ViewModifier {
    @Environment(\.browserTheme) private var theme
    @Environment(\.picksRows) private var picksRows
    let title: String
    @ViewBuilder let actions: () -> Actions

    func body(content: Content) -> some View {
        HStack(spacing: 0) {
            // A list row gives every tap to its first button unless each has a style of its own.
            content.buttonStyle(.borderless).multilineTextAlignment(.leading)
            if !picksRows {
                BrowserMenuControl(title: "Actions for \(title)", symbol: "ellipsis", items: actions)
                    .foregroundStyle(theme.detailInk)
                    .padding(.trailing, -12)
            }
        }
    }
}

/// A tile and its library row act on the same saved identity and the presenting pane.
private struct PageActions: ViewModifier {
    @Environment(BrowserStore.self) private var browser
    let title: String
    let url: URL?
    let tab: BrowserTab?
    var favorite: QuickLink?
    var startTile = false
    var bookmark: Bookmark?
    var drags = false
    var reading: Bookmark?
    let finish: () -> Void
    @State private var editing = false

    @ViewBuilder func body(content: Content) -> some View {
        let row = menu(on: content)
        if let favorite {
            row
                .accessibilityActions { moves(favorite) }
                .sheet(isPresented: $editing) {
                    if let tab { FavoriteEditor(favorite: favorite, tab: tab) }
                }
        } else if let bookmark {
            row.sheet(isPresented: $editing) {
                FavoriteEditor(favorite: QuickLink(id: bookmark.id, title: bookmark.title,
                                                   address: bookmark.url.absoluteString), bookmark: bookmark, tab: tab)
            }
        } else {
            row
        }
    }

    @ViewBuilder private func menu(on content: Content) -> some View {
        if startTile, let favorite {
            content.contextMenu(menuItems: actions) {
                // The grid snapshot clips the caption at the system preview’s rounded corners.
                StartTile(title: title) { FavoriteIcon(favorite: favorite, fetches: false) }
                    .frame(maxWidth: 200)
                    .padding(.horizontal, 24)
                    .padding(.vertical, 10)
            }
        } else if drags {
            content.modifier(RowMenu(title: title, actions: actions))
        } else {
            content.contextMenu(menuItems: actions)
        }
    }

    @ViewBuilder private func linkActions(_ url: URL) -> some View {
        Button("Open in New Tab", systemImage: "plus.square.on.square") {
            browser.tabManager.newTab(isPrivate: tab?.isPrivate == true || browser.privacy.alwaysOpenPrivateTabs, url: url)
            finish()
        }
        let isPrivate = tab?.isPrivate == true
        let shareable = browser.privacy.cleanLink(Kagi.withoutToken(url), isPrivate: isPrivate)
        Button("Copy Link", systemImage: "doc.on.doc") {
            UIPasteboard.general.copyLink(shareable, isPrivate: isPrivate)
        }
        ShareLink(item: shareable)
    }

    @ViewBuilder private func actions() -> some View {
        if let url {
            // Leave room for moves and the system footer without changing the Library menu.
            if startTile {
                ControlGroup { linkActions(url) }
                    .controlGroupStyle(.compactMenu)
            } else {
                linkActions(url)
            }
            if tab?.isPrivate != true, BrowserApplication.profiles.hasAlternatives, BrowserEntry.web(url) {
                ProfileMenu(link: url)
            }
            Divider()
            if favorite == nil {
                let saved = browser.library.isFavorite(url)
                Button(saved ? "Remove from Favorites" : "Add to Favorites",
                       systemImage: saved ? "star.slash" : "star") { browser.library.toggleFavorite(title, url) }
            }
            if !browser.library.isBookmarked(url) {
                Button("Add Bookmark", systemImage: "bookmark") { browser.library.toggleBookmark(title, url) }
            }
            if !browser.library.isInReadingList(url) {
                Button("Add to Reading List", systemImage: "eyeglasses") { browser.library.toggleReadingList(title, url) }
            }
        }
        if let reading {
            let read = reading.readAt != nil
            Button(read ? "Mark Unread" : "Mark Read", systemImage: read ? "circle" : "checkmark.circle") {
                browser.library.markRead(reading, read: !read)
            }
            if reading.offlineCopy != nil {
                Button("Remove Offline Copy", systemImage: "minus.circle") { browser.profile.articles.removeCopy(reading, for: browser) }
            } else {
                Button(browser.profile.articles.failed.contains(reading.id) ? "Retry Offline Save" : "Save Offline",
                       systemImage: "arrow.down.circle") { Task { await browser.profile.articles.save(reading, for: browser) } }
                    .disabled(browser.profile.articles.saving.contains(reading.id))
            }
            Button("Remove from Reading List", systemImage: "trash", role: .destructive) {
                browser.library.removeReading(reading)
            }
        }
        if let bookmark {
            Button("Edit Bookmark", systemImage: "pencil") { editing = true }
            Button("Remove Bookmark", systemImage: "bookmark.slash", role: .destructive) {
                browser.library.removeBookmark(bookmark)
            }
        }
        if let favorite {
            Button("Edit Favorite", systemImage: "pencil") { editing = true }
            moves(favorite)
            Button("Remove from Favorites", systemImage: "star.slash", role: .destructive) {
                browser.library.removeShortcut(favorite)
            }
        }
    }

    private func position(_ item: QuickLink) -> Int? { browser.profile.shortcuts.firstIndex { $0.id == item.id } }

    @ViewBuilder private func moves(_ item: QuickLink) -> some View {
        if let index = position(item) {
            MoveActions(earlier: index > 0 ? { browser.library.moveFavorite(item.id, to: index - 1) } : nil,
                        later: index + 1 < browser.profile.shortcuts.count
                            ? { browser.library.moveFavorite(item.id, to: index + 1) } : nil)
        }
    }
}

/// One step up or down the list, for anyone who doesn't drag.
private struct MoveActions: View {
    // A list makes all its rows at once. Only those on screen look for their steps, which takes a pass over the list.
    let earlier: () -> (() -> Void)?
    let later: () -> (() -> Void)?

    init(earlier: @autoclosure @escaping () -> (() -> Void)?, later: @autoclosure @escaping () -> (() -> Void)?) {
        self.earlier = earlier
        self.later = later
    }

    var body: some View {
        if let earlier = earlier() { Button("Move Earlier", systemImage: "arrow.up", action: earlier) }
        if let later = later() { Button("Move Later", systemImage: "arrow.down", action: later) }
    }
}

/// Both the start card and the list row read the copy without starting a navigation.
struct ReadingLink<Content: View>: View {
    @Environment(BrowserStore.self) private var browser
    @Environment(\.browserAnimation) private var motion
    let page: Bookmark
    let tab: BrowserTab?
    var finish: () -> Void = {}
    let open: (URL) -> Void
    @ViewBuilder let content: (@escaping () -> Void) -> Content
    @State private var reading: Bookmark?
    @State private var article: String?
    @State private var failed = false
    @State private var online: URL?

    var body: some View {
        content {
            if page.offlineCopy == nil { open(page.url) }
            else {
                article = nil
                failed = false
                reading = page
            }
        }
        .modifier(PageActions(title: page.title, url: page.url, tab: tab, reading: page, finish: finish))
        .sheet(item: $reading, onDismiss: {
            if let online {
                self.online = nil
                open(online)
            }
        }) { saved in
            NavigationStack {
                Group {
                    if failed {
                        let message = "This offline copy couldn’t be opened."
                        let action = "Open Online"
                        ContentUnavailableView {
                            EmptyScene(symbol: "doc.text")
                            Text(message)
                        } actions: {
                            Button(action, systemImage: "globe", action: browser.haptics.action {
                                online = saved.url
                                reading = nil
                            })
                            .labelStyle(.titleAndIcon)
                            .buttonStyle(.bordered)
                            .foregroundStyle(.primary)
                            .controlSize(.large)
                            .help(action)
                        }
                        .noticeLifetime(nil, id: saved.offlineCopy, says: message, action: action)
                    } else if let article {
                        ScrollView {
                            Text(article).font(.body).lineSpacing(5).textSelection(.enabled)
                                .frame(maxWidth: 640, alignment: .leading).padding()
                        }
                    } else { ProgressView() }
                }
                .frame(maxWidth: .infinity)
                .settingsPage(saved.title)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        BrowserControl(dismissing: "Close offline article") { reading = nil }
                    }
                }
            }
            .task {
                let text = await browser.profile.articles.text(saved, for: browser)
                guard !Task.isCancelled else { return }
                article = text
                withAnimation(motion) { failed = text == nil }
            }
            .nestedSheet()
        }
    }
}

private struct HistoryRange: View {
    @Environment(BrowserStore.self) private var browser
    @Environment(\.dismiss) private var dismiss
    @State var start: Date
    @State var end: Date
    @State private var all = false
    @State private var confirming = false

    var body: some View {
        NavigationStack {
            Form {
                DatePicker("From", selection: $start, in: ...end, displayedComponents: .date)
                DatePicker("Through", selection: $end, in: start..., displayedComponents: .date)
                Button("Clear Selected Dates", role: .destructive) { all = false; confirming = true }
                Button("Clear All History", role: .destructive) { all = true; confirming = true }
            }
            .settingsPage("Clear history")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    BrowserControl(dismissing: "Cancel") { dismiss() }
                }
            }
            .confirmationDialog(all ? "Clear all browsing history?" :
                "Clear visits from \(start.formatted(date: .abbreviated, time: .omitted)) through \(end.formatted(date: .abbreviated, time: .omitted))?",
                                isPresented: $confirming, titleVisibility: .visible) {
                Button("Confirm Clear", role: .destructive) {
                    if all { browser.library.clearHistory() }
                    else if let range = HistoryDateRange.days(from: start, through: end) {
                        browser.library.clearHistory(in: range)
                    }
                    dismiss()
                }
            } message: {
                Text(all ? LibraryView.clearHistoryMessage :
                    "This also removes past searches and clears Recently Closed and Undo Close for these dates in every window of this profile.")
            }
        }
    }
}

/// Where a person is in the lists of the Library.
@MainActor @Observable
final class LibraryBrowsing {
    var query = ""
    var filtering = false
    /// The reading status to show, or nil for all.
    var read: Bool?
    var openFolders: Set<Bookmark.Path> = []
    /// Nil until Select is chosen.
    var picked: BookmarkSelection?
    var sorting = false

    nonisolated init() {}

    /// Another list has other rows to pick and sort.
    func leaveList() {
        picked = nil
        sorting = false
    }
}

struct LibraryList: View {
    @Environment(BrowserStore.self) private var browser
    let kind: BrowserSheet
    @Environment(\.browserTheme) private var theme
    var tab: BrowserTab?
    /// The Library's presenter hands over its own, so a fold keeps it.
    @State var browsing = LibraryBrowsing()
    @Environment(\.bottomSheetRail) private var hasRail
    @Environment(\.paneHalf) private var paneHalf
    @Environment(\.mirrorsSheet) private var mirrorsSheet
    /// Beside the names the buttons stay in the bar, as in Settings, and move with it.
    private var bottomRail: Bool { hasRail && paneHalf == nil }
    /// Set beside the names of the lists, which then choose the list.
    @Environment(\.pageClose) private var pageClose
    var selection: Binding<BrowserSheet>?
    private var embedded: Bool { selection != nil }
    var close: () -> Void = {}
    /// A row opened its page.
    var finish: () -> Void = {}
    var match: LibraryRows.Match = LibraryList.matches
    let open: (URL) -> Void
    @State private var clearing = false
    @State private var confirmsClear = false
    @Environment(\.browserAnimation) private var motion
    /// The folder that will hold the one being named.
    @State private var parent: Bookmark.Path = []
    @State private var renaming: Bookmark.Path?
    /// Whether the picked rows go into the folder being named.
    @State private var filling = false
    @State private var folderName = ""
    @State private var naming = false
    @State private var deleting: (rows: [LibraryRows.BookmarkRow], question: String) = ([], "")
    @State private var confirmsDelete = false
    @State private var drags = RowDrags()
    @State private var target: DropTarget?

    /// What a row held over the list would do if it were let go.
    private enum DropTarget: Equatable { case into(Bookmark.Path), line(Int, depth: Int) }

    private var trimmed: String { folderName.trimmingCharacters(in: .whitespacesAndNewlines) }

    @Environment(\.calendar) private var calendar
    @Environment(\.timeZone) private var timeZone

    private struct Search: Equatable {
        let owner: ObjectIdentifier
        let kind: BrowserSheet
        let revision: Int
        let libraryRevision: Int
        let query: String
        let calendar: Calendar
        let useRoot: Bool

        func sameCollection(as other: Self) -> Bool {
            owner == other.owner && kind == other.kind && revision == other.revision &&
                libraryRevision == other.libraryRevision && calendar == other.calendar
        }
    }

    @State private var filtered: (search: Search, rows: LibraryRows)?

    private var search: Search? {
        guard kind == .bookmarks || kind == .history, !locked else { return nil }
        var local = calendar
        local.timeZone = timeZone
        let useRoot = browsing.query.isEmpty && (kind == .bookmarks || currentHistoryRoot(in: local))
        return Search(owner: ObjectIdentifier(browser.library), kind: kind,
                      revision: browser.library.suggestionRevision, libraryRevision: browser.profile.libraryRevision,
                      query: browsing.query, calendar: local, useRoot: useRoot)
    }

    // The profile can outlive a change of calendar or time zone. Never reuse day
    // boundaries from the previous location, even when the query is empty.
    private func currentHistoryRoot(in calendar: Calendar) -> Bool {
        guard let cached = browser.profile.rootRows[.history]?.calendar else { return true }
        return cached.identifier == calendar.identifier && cached.timeZone == calendar.timeZone
    }

    /// Only typing may carry the previous rows forward. A cleared visit or a different
    /// window or collection must never inherit the previous matches.
    private func results(for search: Search) -> LibraryRows? {
        if !search.useRoot, let filtered, filtered.search.sameCollection(as: search) {
            return filtered.rows
        }
        guard kind != .history || currentHistoryRoot(in: search.calendar) else { return nil }
        return browser.profile.rootRows[kind]
    }

    private func folderRow(_ path: Bookmark.Path, @ViewBuilder moves: () -> some View) -> some View {
        let isOpen = browsing.openFolders.contains(path)
        let name = path.last?.label ?? "", chevron = isOpen ? "chevron.down" : "chevron.forward"
        func toggle() { if isOpen { browsing.openFolders.remove(path) } else { browsing.openFolders.insert(path) } }
        return HStack(spacing: 0) {
            LibraryRow(title: Text(name), symbol: "folder") {
                if browsing.picked == nil { toggle() } else { pick(.folder(path)) }
            }
            .accessory(browsing.picked == nil ? chevron : nil)
            .accessibilityValue(isOpen ? "Expanded" : "Collapsed")
            .accessibilityActions(moves)
            .accessibilityAddTraits(browsing.picked?.contains(.folder(path)) == true ? .isSelected : [])
            .buttonStyle(.borderless)
            if browsing.picked != nil {
                BrowserControl(title: "\(isOpen ? "Close" : "Open") \(name)", symbol: chevron, feedback: .silent, action: toggle)
                    .foregroundStyle(theme.tint)
                    .padding(.trailing, -12)
            }
        }
        .modifier(RowMenu(title: name) {
            if path.count < 64 {
                Button("New Folder Inside", systemImage: "folder.badge.plus") { nameFolder(in: path) }
            }
            Button("Rename Folder", systemImage: "pencil") { nameFolder(in: Array(path.dropLast()), replacing: path) }
            Button("Delete Folder", systemImage: "trash", role: .destructive) { delete([.folder(path)]) }
        })
        .swipeActions {
            // A destructive role would take the row away while its question is still open.
            Button("Delete", systemImage: "trash") { delete([.folder(path)]) }.tint(.red)
        }
        .background {
            if target == .into(path) {
                RoundedRectangle(cornerRadius: 16).fill(BrowserSheet.bookmarks.libraryTint.opacity(0.22)).padding(-6)
            }
        }
    }

    /// The middle of a folder takes rows in. Everywhere else they go into the nearest gap.
    private func drop(_ dragged: [LibraryRows.BookmarkRow], at height: CGFloat, of index: Int, in rows: [LibraryRows.BookmarkRow])
        -> (target: DropTarget, place: LibraryRows.Place)? {
        guard rows.indices.contains(index), !BookmarkSelection(dragged).contains(rows[index]) else { return nil }
        if case .folder(let path) = rows[index], 0.25...0.75 ~= height {
            guard dragged.contains(where: { $0.parent != path }) else { return nil }
            return (.into(path), .init(parent: path, line: index))
        }
        return LibraryRows.place(dragged, above: height < 0.5 ? index : index + 1, in: rows, open: browsing.openFolders)
            .map { (.line($0.line, depth: $0.parent.count), $0) }
    }

    private func move(_ rows: [LibraryRows.BookmarkRow], into parent: Bookmark.Path, before next: [LibraryRows.BookmarkRow] = []) {
        withAnimation(motion) {
            browser.library.move(rows, into: parent, before: next)
            if let row = rows.first, browsing.picked?.contains(row) == true { browsing.picked = nil }
        }
    }

    private func pick(_ row: LibraryRows.BookmarkRow) {
        guard let all = browser.profile.rootRows[.bookmarks] else { return }
        browser.haptics.action { browsing.picked?.toggle(row, in: all) }()
    }

    private var pickedRows: [LibraryRows.BookmarkRow] {
        browser.profile.rootRows[.bookmarks].flatMap { browsing.picked?.rows(in: $0) } ?? []
    }

    /// A picked row takes the others with it. A search shows no gaps to drop into.
    private func dragged(with row: LibraryRows.BookmarkRow) -> [LibraryRows.BookmarkRow] {
        guard browsing.query.isEmpty else { return [] }
        return browsing.picked?.contains(row) == true ? pickedRows : [row]
    }

    /// One step for `MoveActions`, nil when there is none that way.
    private func step(_ row: LibraryRows.BookmarkRow, above index: Int, in rows: [LibraryRows.BookmarkRow]) -> (() -> Void)? {
        guard browsing.query.isEmpty, let place = LibraryRows.place([row], above: index, in: rows, open: browsing.openFolders) else { return nil }
        return { move([row], into: place.parent, before: place.next) }
    }

    private func mark(_ isPicked: Bool) -> some View {
        SelectionMark(picked: isPicked).font(.title2).dynamicTypeSize(...DynamicTypeSize.xxxLarge).tint(theme.tint)
            .transition(.move(edge: .leading).combined(with: .opacity))
    }

    /// What goes under the finger: small enough to see the row it is over.
    private func dragLabel(_ title: String, _ symbol: String, _ isPicked: Bool) -> some View {
        let count = isPicked ? browsing.picked?.count ?? 1 : 1
        return Label(count > 1 ? "\(count) items" : title, systemImage: count > 1 ? "square.stack" : symbol)
            .font(.body.weight(.semibold)).foregroundStyle(theme.ink)
            .lineLimit(1).frame(maxWidth: 260).fixedSize(horizontal: false, vertical: true)
            .padding(14)
            .background(theme.panel)
    }

    @ViewBuilder private func dropLine(at index: Int, under depth: Int) -> some View {
        if case .line(index, let level) = target {
            let start = LibraryRow.insets(depth: level).leading - LibraryRow.insets(depth: depth).leading
            Capsule().fill(BrowserSheet.bookmarks.libraryTint).frame(height: 3).padding(.leading, start)
        }
    }

    private func nameFolder(in parent: Bookmark.Path, replacing old: Bookmark.Path? = nil, filling: Bool = false) {
        self.parent = parent
        renaming = old
        self.filling = filling
        folderName = old?.last?.name ?? ""
        naming = true
    }

    /// One bookmark or empty folder goes at once. Anything more is counted and asked about.
    private func delete(_ rows: [LibraryRows.BookmarkRow]) {
        Task {
            guard let (pages, folders) = await browser.library.contents(of: rows) else { return }
            guard pages + folders > 1 else { return remove(rows) }
            if rows.count == 1, case .folder(let path) = rows[0] {
                let inside = LibraryRows.summary(bookmarks: pages, folders: pages > 0 ? 0 : folders - 1)
                deleting = (rows, "Delete “\(path.last?.label ?? "")” and its \(inside)?")
            } else {
                deleting = (rows, "Delete \(LibraryRows.summary(bookmarks: pages, folders: folders))?")
            }
            confirmsDelete = true
        }
    }

    private func remove(_ rows: [LibraryRows.BookmarkRow]) {
        browser.library.remove(rows)
        if let row = rows.first, browsing.picked?.contains(row) == true { browsing.picked = nil }
    }

    nonisolated static func matches(_ query: String, _ title: String, _ address: String) -> Bool {
        query.isEmpty || title.localizedStandardContains(query) || address.localizedStandardContains(query)
    }

    @ViewBuilder private func historyRows(_ rows: LibraryRows) -> some View {
        let dateStyle = Date.FormatStyle(date: .long, time: .omitted, calendar: rows.calendar, timeZone: rows.calendar.timeZone)
        let timeStyle = Date.FormatStyle(date: .omitted, time: .shortened, calendar: rows.calendar, timeZone: rows.calendar.timeZone)
        ForEach(rows.days, id: \.date) { date, visits in
            Section(date.formatted(dateStyle)) {
                ForEach(visits) { visit in
                    let time = visit.lastVisitedAt.formatted(timeStyle)
                    LibraryRow(title: visit.title, url: visit.url, detail: "\(visit.url.host ?? "") · \(time)", open: open)
                        .pageActions(visit.title, visit.url, tab: tab, finish: finish)
                        .swipeActions {
                            delete {
                                if let day = HistoryDateRange.days(from: date, through: date, calendar: rows.calendar) {
                                    browser.library.clearHistory(in: day, only: visit.id)
                                }
                            }
                        }
                }
            }
        }
    }

    private func status(_ page: Bookmark) -> String {
        if browser.profile.articles.saving.contains(page.id) { return "Saving…" }
        if browser.profile.articles.failed.contains(page.id) { return "Save failed · Hold to retry" }
        return page.offlineCopy == nil ? "Online only" : "Available offline"
    }

    @ViewBuilder private var readingRows: some View {
        let pages = browser.profile.readingList.filter {
            (browsing.read == nil || browsing.read == ($0.readAt != nil)) && match(browsing.query, $0.title, $0.url.absoluteString)
        }
        ForEach(pages) { page in
            ReadingLink(page: page, tab: tab, finish: finish, open: open) { action in
                let state = page.readAt == nil ? "Unread" : "Read"
                LibraryRow(title: Text(page.title), detail: page.url.host ?? page.url.absoluteString,
                           symbol: page.offlineCopy == nil ? "eyeglasses" : "arrow.down.circle.fill",
                           url: page.url, status: "\(state) · \(status(page))", action: action)
                    .accessibilityIdentifier(browser.profile.articles.parsed.contains(page.id) ? "Save.ready" : "")
            }
            .swipeActions { delete { browser.library.removeReading(page) } }
        }
        if pages.isEmpty { empty(browsing.read == nil ? "No reading list" : "No matching articles", "eyeglasses") }
    }

    private var locked: Bool { kind == .history && browser.privacy.historyLocked }

    var body: some View {
        let request = search
        GeometryReader { space in
            // On a sideways cover the keyboard may leave room for just the field and a result.
            // Keep the same field mounted when rotating so it doesn't lose the insertion point.
            let compact = space.size.height < 180
            VStack(spacing: 0) {
                if let selection, pageClose == nil || mirrorsSheet, kind != .recentlyClosed, !browsing.filtering || !compact || locked {
                    libraryPicker(selection).transition(.onlyInSheet)
                }
                if locked {
                    PrivateLock(title: "History Is Locked", unlock: browser.privacy.unlockHistory)
                        .transition(.opacity)
                } else {
                    pages
                        .id(kind)
                        .transition(.opacity)
                        .safeAreaInset(edge: .bottom) {
                            VStack(spacing: 0) {
                                if browser.library.notice != nil { LibraryNotice().padding(12).transition(XenonTheme.rise) }
                                if browsing.picked != nil { selectionBar.padding(.bottom, 8) }
                            }
                        }
                        .animation(motion, value: browser.library.notice?.id)
                    if browsing.filtering {
                        filterEditor(compact: compact)
                            .padding(.horizontal, 12)
                            .padding(.bottom, 6)
                            .layoutPriority(1)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
            }
            .animation(motion, value: browsing.filtering)
            .animation(motion, value: browsing.sorting)
            .animation(motion, value: browsing.picked == nil)
            .animation(motion, value: browsing.openFolders)
            .animation(motion, value: mirrorsSheet)
        }
        .task(id: request) {
            guard !Task.isCancelled else { return }
            guard let request, !request.useRoot else {
                filtered = nil
                return
            }
            guard request == search,
                  let rows = await browser.profile.libraryRows(kind, query: request.query, calendar: request.calendar, match: match),
                  !Task.isCancelled, request == search else { return }
            filtered = (request, rows)
        }
        .onChange(of: browser.profile.libraryRevision) {
            browsing.picked?.keep(browser.profile.bookmarks, browser.profile.folders)
        }
        .onChange(of: locked) {
            if locked {
                browsing.filtering = false
                clearing = false
            }
        }
        // Rows further down have their kept icons by the time they scroll into view. No row waits for this.
        .task(id: kind) {
            if !locked { await browser.tabManager.warmIcons(in: kind) }
        }
        .sheet(isPresented: $clearing) {
            let latest = browser.profile.history.first?.lastVisitedAt ?? Date()
            HistoryRange(start: latest, end: latest)
                .sheetSurface(theme)
                .nestedSheet([.medium, .large])
        }
        .holdsFold(naming)
        .alert(renaming == nil ? "New Folder" : "Rename Folder", isPresented: $naming) {
            TextField("Folder name", text: $folderName)
            Button("Cancel", role: .cancel) {}
            Button("Save") {
                browser.library.saveFolder(trimmed, under: parent, replacing: renaming)
                if renaming == nil && !parent.isEmpty { browsing.openFolders.insert(parent) }
                if filling { move(pickedRows, into: parent + [Bookmark.Folder(trimmed)]) }
            }
            .disabled(trimmed.isEmpty || browser.profile.folders.contains(parent + [Bookmark.Folder(trimmed)]))
        }
        .alert(deleting.question, isPresented: $confirmsDelete) {
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) { remove(deleting.rows) }
        }
        .confirmationDialog("Clear all recently closed tabs?",
                            isPresented: $confirmsClear, titleVisibility: .visible) {
            Button("Clear All", role: .destructive, action: browser.tabManager.clearClosed)
        }
        .toolbar { actions.sheetRail(embedded && paneHalf == nil) }
    }

    private func libraryPicker(_ selection: Binding<BrowserSheet>) -> some View {
        Picker("Library", selection: selection) {
            ForEach([BrowserSheet.favorites, .bookmarks, .reading, .history]) { kind in
                Image(systemName: kind.librarySymbol).accessibilityLabel(kind.libraryTitle)
            }
        }
        .pickerStyle(.segmented)
        .padding(4)
        .background {
            Capsule().fill(theme.panel)
        }
        // The rail already contributes its safe area. Match the list on both sides.
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
    }

    private var pages: some View {
        List {
            Group {
                rows
            }
            .listRowBackground(theme.panel)
        }
        .environment(\.libraryTint, kind.libraryTint)
        .scrollContentBackground(.hidden)
        .environment(\.editMode, .constant(browsing.sorting ? .active : .inactive))
        .onReceive(browser.profile.folderMoved) { moved in
            // Follow a folder to its new name or place. A deleted one, which leads to its parent, keeps its place,
            // so Undo brings it back open.
            func follow(_ path: Bookmark.Path) -> Bookmark.Path {
                let new = moved(path)
                return path.starts(with: new) ? path : new
            }
            browsing.openFolders = Set(browsing.openFolders.map(follow))
            parent = follow(parent)
            renaming = renaming.map(follow)
            browsing.picked?.follow(follow)
            // The question counted these folders. Another one can take an old place before the answer.
            for case .folder(let path) in deleting.rows where moved(path) != path { confirmsDelete = false }
        }
        .safeAreaInset(edge: .top) {
            if !browsing.filtering && (!browsing.query.isEmpty || (browsing.read != nil && kind == .reading)) {
                HStack {
                    if !browsing.query.isEmpty { filterChip(browsing.query) { browsing.query = "" } }
                    if let read = browsing.read, kind == .reading { filterChip(read ? "Read" : "Unread") { browsing.read = nil } }
                    Spacer()
                }.padding(.horizontal)
            }
        }
    }

    @ViewBuilder private var rows: some View {
        switch kind {
        case .recentlyClosed:
            let entries = browser.tabManager.recentlyClosed
            ForEach(entries) { entry in
                let row = LibraryRow(title: Text(entry.title), detail: entry.url?.host ?? entry.url?.absoluteString,
                                     symbol: "arrow.uturn.backward", url: entry.url) {
                    browser.tabManager.reopen(entry)
                    finish()
                }
                if let url = entry.url, let tab {
                    row.pageActions(entry.title, url, tab: tab, finish: finish)
                } else { row }
            }
            .onDelete { offsets in browser.tabManager.removeClosed(Set(offsets.map { entries[$0].id })) }
            if entries.isEmpty { empty("No recently closed tabs", "arrow.uturn.backward.circle.fill") }
        case .reading: readingRows
        case .favorites:
            let favorites = browser.profile.shortcuts.filter { match(browsing.query, $0.title, $0.address) }
            ForEach(favorites) { item in
                if let url = BrowserAddressResolver.resolveSaved(item.address) {
                    LibraryRow(title: item.title, url: url, symbol: "star", favorite: item, open: open)
                        .favoriteActions(item, tab: tab, finish: finish)
                        .swipeActions { delete { browser.library.removeShortcut(item) } }
                        .moveDisabled(!browsing.sorting)
                }
            }
            .onMove { [favorites] offsets, destination in
                guard let source = offsets.first else { return }
                let target = destination > source ? destination - 1 : destination
                guard favorites.indices.contains(target),
                      let index = browser.profile.shortcuts.firstIndex(where: { $0.id == favorites[target].id }) else { return }
                browser.library.moveFavorite(favorites[source].id, to: index)
            }
            if favorites.isEmpty { empty("No favorites", "star.fill") }
        default:
            if let search, let rows = results(for: search) {
                let finished = search.useRoot || filtered?.search == search
                if kind == .history {
                    historyRows(rows)
                    if finished && rows.days.isEmpty { empty("No history", "clock.fill") }
                } else {
                    let visible = rows.bookmarks(open: browsing.openFolders)
                    bookmarkRows(visible)
                    if finished && visible.isEmpty { empty("No bookmarks", "bookmark.fill") }
                }
            }
        }
    }

    private var selectionBar: some View {
        let visible = search.flatMap(results)?.bookmarks(open: browsing.openFolders).filter {
            if case .nothing = $0 { false } else { true }
        } ?? []
        let marked = visible.count { browsing.picked?.contains($0) == true }
        return SelectionBar(noun: "bookmarks", count: browsing.picked?.count ?? 0,
                            hidden: browsing.query.isEmpty ? 0 : browsing.picked?.count(outside: visible) ?? 0,
                            all: visible.isEmpty ? nil : marked == visible.count) {
            guard let all = browser.profile.rootRows[.bookmarks] else { return }
            let full = marked == visible.count
            for row in visible where browsing.picked?.contains(row) == full { browsing.picked?.toggle(row, in: all) }
        } actions: {
            BrowserMenuControl(title: "Move selected bookmarks", symbol: "folder") {
                Button("New Folder", systemImage: "folder.badge.plus") { nameFolder(in: [], filling: true) }
                Divider()
                ForEach([[]] + browser.profile.folders.filter { browsing.picked?.contains(.folder($0)) == false }, id: \.self) { path in
                    Button(LibraryRows.name(of: path), systemImage: path.isEmpty ? "book" : "folder") {
                        move(pickedRows.filter { $0.parent != path }, into: path)
                        browsing.picked = nil
                    }
                }
            }
            BrowserMenuControl(title: "More for selected bookmarks", symbol: "ellipsis") {
                Button("Open in New Tabs", systemImage: "plus.square.on.square") {
                    browser.tabManager.openTabs(pickedPages, isPrivate: tab?.isPrivate == true || browser.privacy.alwaysOpenPrivateTabs)
                    finish()
                }
                Button("Copy Links", systemImage: "doc.on.doc") {
                    let isPrivate = tab?.isPrivate == true
                    let links = pickedPages.map { browser.privacy.cleanLink(Kagi.withoutToken($0.url), isPrivate: isPrivate).absoluteString }
                    UIPasteboard.general.copyText(links.joined(separator: "\n"), isPrivate: isPrivate)
                }
            }
            BrowserControl(confirming: "Delete selected bookmarks") { delete(pickedRows) }
                .foregroundStyle(.red)
        }
        .foregroundStyle(theme.ink)
        .tint(theme.tint)
    }

    /// Every picked page, those in picked folders included, in list order.
    private var pickedPages: [Bookmark] {
        (browser.profile.rootRows[.bookmarks]?.bookmarks() ?? []).compactMap { row in
            if case .page(let page, _) = row, browsing.picked?.contains(row) == true { page } else { nil }
        }
    }

    private func bookmarkRows(_ rows: [LibraryRows.BookmarkRow]) -> some View {
        ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
            let depth = row.parent.count
            let insets = LibraryRow.insets(depth: depth)
            let isPicked = browsing.picked?.contains(row) == true
            Group {
                switch row {
                case .folder(let path):
                    HStack(spacing: 12) {
                        if browsing.picked != nil { mark(isPicked) }
                        folderRow(path) { moves(row, at: index, in: rows) }
                    }
                    .onDrag { drags.provider(for: dragged(with: row)) } preview: {
                        dragLabel(path.last?.label ?? "", "folder", isPicked)
                    }
                case .page(let page, _):
                    HStack(spacing: 12) {
                        if browsing.picked != nil { mark(isPicked) }
                        LibraryRow(title: page.title, url: page.url) { if browsing.picked == nil { open($0) } else { pick(row) } }
                            .accessibilityActions { moves(row, at: index, in: rows) }
                            .accessibilityAddTraits(isPicked ? .isSelected : [])
                            .pageActions(page.title, page.url, tab: tab, bookmark: page, drags: true, finish: finish)
                    }
                    .swipeActions { delete { browser.library.removeBookmark(page) } }
                    .onDrag { drags.provider(for: dragged(with: row)) } preview: {
                        dragLabel(page.title, "bookmark", isPicked)
                    }
                case .nothing:
                    Text("No bookmarks").font(.subheadline).foregroundStyle(theme.detailInk)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .environment(\.picksRows, browsing.picked != nil)
            .listRowInsets(insets)
            .overlay {
                RowDrop(drags: drags) { dragged, height in
                    let new = drop(dragged, at: height, of: index, in: rows)?.target
                    if target != new { target = new }
                    return new != nil
                } left: {
                    target = nil
                } drop: { dragged, height in
                    if let place = drop(dragged, at: height, of: index, in: rows)?.place {
                        move(dragged, into: place.parent, before: place.next)
                    }
                }
                .padding(EdgeInsets(top: -insets.top, leading: -insets.leading, bottom: -insets.bottom, trailing: -insets.trailing))
                .accessibilityHidden(true)
            }
            .overlay(alignment: .top) { dropLine(at: index, under: depth).padding(.top, -insets.top) }
            .overlay(alignment: .bottom) {
                if index == rows.count - 1 { dropLine(at: rows.count, under: depth).padding(.bottom, -insets.bottom) }
            }
        }
    }

    private func moves(_ row: LibraryRows.BookmarkRow, at index: Int, in rows: [LibraryRows.BookmarkRow]) -> some View {
        func end() -> Int { rows[index...].firstIndex { !BookmarkSelection([row]).contains($0) } ?? rows.count }
        return MoveActions(earlier: step(row, above: index - 1, in: rows), later: step(row, above: end() + 1, in: rows))
    }

    @ToolbarContentBuilder private var actions: some ToolbarContent {
        let placement: ToolbarItemPlacement = embedded && bottomRail ? .bottomBar : .primaryAction
        if kind == .favorites && (browsing.sorting || browser.profile.shortcuts.count > 1) {
            ToolbarItem(placement: placement) {
                BrowserControl(title: browsing.sorting ? "Done Reordering" : "Reorder Favorites",
                               symbol: browsing.sorting ? "checkmark" : "arrow.up.arrow.down") { browsing.sorting.toggle() }
            }
        }
        if kind == .history && !locked && !browser.profile.history.isEmpty {
            ToolbarItem(placement: placement) {
                BrowserControl(confirming: "Clear history") { clearing = true }
            }
        }
        if kind == .bookmarks {
            ToolbarItem(placement: placement) {
                if browsing.picked == nil {
                    BrowserMenuControl(title: "Bookmark options", symbol: "ellipsis") {
                        Button("Select Bookmarks", systemImage: "checklist") { browsing.picked = BookmarkSelection() }
                            .disabled(browser.profile.bookmarks.isEmpty && browser.profile.folders.isEmpty)
                        Button("New Folder", systemImage: "folder.badge.plus") { nameFolder(in: []) }
                    }
                    .foregroundStyle(Color.primary)
                } else {
                    BrowserControl(title: "Done Selecting", symbol: "checkmark") { browsing.picked = nil }
                }
            }
        }
        if kind == .recentlyClosed {
            if !browser.tabManager.recentlyClosed.isEmpty {
                ToolbarItem(placement: placement) {
                    BrowserControl(confirming: "Clear All") { confirmsClear = true }
                }
            }
        } else if !locked {
            ToolbarItem(placement: placement) {
                BrowserControl(title: "Filter", symbol: "line.3.horizontal.decrease.circle") {
                    browsing.filtering.toggle()
                }
            }
        }
        if embedded {
            ToolbarItem(placement: bottomRail ? .bottomBar : .confirmationAction) {
                BrowserControl(dismissing: "Close", action: close)
            }
        }
    }

    private var readingStatus: some View {
        Picker("Reading status", selection: $browsing.read) {
            Text("All").tag(nil as Bool?)
            Text("Unread").tag(false as Bool?)
            Text("Read").tag(true as Bool?)
        }
    }

    private func filterEditor(compact: Bool) -> some View {
        let ink = theme.ink
        return VStack(spacing: 8) {
            if kind == .reading && !compact {
                readingStatus.pickerStyle(.segmented)
            }
            HStack(spacing: 6) {
                if kind == .reading && compact {
                    readingStatus.pickerStyle(.menu).labelsHidden().tint(ink)
                }
                SheetSearchField(prompt: "Title or address", query: $browsing.query) { browsing.filtering = false }
                BrowserControl(dismissing: "Close filter", symbol: "xmark.circle") { browsing.filtering = false }
                    .imageScale(.large)
            }
        }
        .padding(8)
        .frame(maxWidth: 500)
        .foregroundStyle(.primary)
        .floatingBrowserControl(in: RoundedRectangle(cornerRadius: kind == .reading && !compact ? 26 : 32))
    }

    private func delete(_ action: @escaping () -> Void) -> some View {
        Button("Delete", systemImage: "trash", role: .destructive, action: action)
    }

    @ViewBuilder private func empty(_ title: String, _ symbol: String) -> some View {
        if browsing.query.isEmpty {
            ContentUnavailableView {
                EmptyScene(symbol: symbol)
                Text(title).font(.title2.bold()).foregroundStyle(theme.ink)
            }
            .listRowBackground(Color.clear)
        } else { ContentUnavailableView.search(text: browsing.query) }
    }
}

/// The rows this list has given out. A drag carries only a name for its row, so nothing of a bookmark
/// reaches another app or another list.
@MainActor private final class RowDrags {
    private var rows: [String: [LibraryRows.BookmarkRow]] = [:]

    func provider(for dragged: [LibraryRows.BookmarkRow]) -> NSItemProvider {
        let item = NSItemProvider()
        // The system starts no drag for an item that offers nothing.
        guard !dragged.isEmpty else { return item }
        let name = "dev.kil.xenon.row.\(UUID().uuidString)"
        rows[name] = dragged
        item.registerDataRepresentation(forTypeIdentifier: name, visibility: .ownProcess) {
            $0(Data(), nil)
            return nil
        }
        return item
    }

    func rows(in session: UIDropSession) -> [LibraryRows.BookmarkRow]? {
        session.items.first.flatMap { $0.itemProvider.registeredTypeIdentifiers.lazy.compactMap { self.rows[$0] }.first }
    }
}

/// Follows a dragged row over this one, from 0 at the top to 1 at the bottom. A `List` that reorders its own rows
/// moves a folder out from under the finger, so rows stay still here and the list marks where the drop goes.
private struct RowDrop: UIViewRepresentable {
    let drags: RowDrags
    let over: ([LibraryRows.BookmarkRow], CGFloat) -> Bool
    let left: () -> Void
    let drop: ([LibraryRows.BookmarkRow], CGFloat) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UIView {
        let view = Zone()
        view.addInteraction(UIDropInteraction(delegate: context.coordinator))
        return view
    }

    func updateUIView(_ view: UIView, context: Context) { context.coordinator.zone = self }

    /// Lies over the row for drags only. Taps, holds and swipes still reach the row.
    private final class Zone: UIView {
        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
            event?.type == .touches ? nil : super.hitTest(point, with: event)
        }
    }

    final class Coordinator: NSObject, UIDropInteractionDelegate {
        var zone: RowDrop
        init(_ zone: RowDrop) { self.zone = zone }

        private func height(_ session: UIDropSession, in interaction: UIDropInteraction) -> CGFloat {
            guard let view = interaction.view, view.bounds.height > 0 else { return 0 }
            return session.location(in: view).y / view.bounds.height
        }

        func dropInteraction(_ interaction: UIDropInteraction, canHandle session: UIDropSession) -> Bool {
            zone.drags.rows(in: session) != nil
        }

        func dropInteraction(_ interaction: UIDropInteraction, sessionDidUpdate session: UIDropSession) -> UIDropProposal {
            guard let rows = zone.drags.rows(in: session), zone.over(rows, height(session, in: interaction)) else {
                return UIDropProposal(operation: .cancel)
            }
            return UIDropProposal(operation: .move)
        }

        func dropInteraction(_ interaction: UIDropInteraction, sessionDidExit session: UIDropSession) { zone.left() }
        func dropInteraction(_ interaction: UIDropInteraction, sessionDidEnd session: UIDropSession) { zone.left() }

        func dropInteraction(_ interaction: UIDropInteraction, performDrop session: UIDropSession) {
            zone.left()
            if let rows = zone.drags.rows(in: session) { zone.drop(rows, height(session, in: interaction)) }
        }
    }
}

extension EnvironmentValues {
    @Entry var libraryTint: Color? = nil
    /// Whether a list is picking several rows, which puts away what each row offers by itself.
    @Entry var picksRows = false
}

extension BrowserSheet {
    static let library: [BrowserSheet] = [.bookmarks, .history, .reading, .recentlyClosed, .favorites, .downloads]

    private var section: StartSection {
        switch self {
        case .recentlyClosed: .recentlyClosed
        case .favorites: .favorites
        case .reading: .readingList
        case .history: .recent
        default: .bookmarks
        }
    }

    var librarySymbol: String { self == .downloads ? PageMenuItem.downloads.symbol : section.symbol }
    var libraryTint: Color { section.tint }

    var libraryTitle: String {
        switch self {
        case .recentlyClosed: "Recently Closed"
        case .favorites: "Favorites"
        case .reading: "Reading List"
        case .history: "History"
        case .downloads: "Downloads"
        default: "Bookmarks"
        }
    }
}

/// One transfer has the same name, progress and controls over the page and in Downloads.
struct TransferRow: View {
    @Environment(\.noticeEdge) private var noticeEdge
    @ObservedObject var downloads: DownloadStore
    let item: DownloadStore.Transfer

    var body: some View {
        HStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 4) {
                Text(item.name).lineLimit(1).truncationMode(.middle)
                if let error = item.failure {
                    Text(error).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                } else {
                    if item.background == nil {
                        Text("Keep Xenon open to finish").font(.caption).foregroundStyle(.secondary)
                    }
                    if let progress = item.progress {
                        ProgressView(progress)
                            .progressViewStyle(TransferProgress())
                            .accessibilityLabel(item.name)
                    }
                }
            }
            // A notice over the page grows with its text but has no margin of its own above and below it.
            .padding(.vertical, noticeEdge == nil ? 0 : 10)
            if item.failure != nil, item.retryRequest != nil {
                BrowserControl(title: "Retry \(item.name)", symbol: "arrow.clockwise", feedback: .silent) { downloads.retry(item) }
            }
            if !item.finishing {
                BrowserControl(dismissing: item.failure == nil ? "Cancel \(item.name)" : "Dismiss \(item.name)") { downloads.cancel(item) }
            }
        }
    }
}

private struct TransferProgress: ProgressViewStyle {
    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            ProgressView(value: configuration.fractionCompleted).progressViewStyle(.linear)
            configuration.currentValueLabel?.font(.caption).foregroundStyle(.secondary)
        }
    }
}

/// Downloads in flight and the files already saved. A file opens in a preview and can be shared from it.
struct DownloadsList: View {
    @Environment(BrowserStore.self) private var browser
    let isPrivate: Bool

    var body: some View {
        if isPrivate && browser.privacy.privateIsLocked {
            PrivateLock()
        } else if let downloads = isPrivate ? browser.profile.privateDownloads : browser.profile.downloads {
            DownloadRows(downloads: downloads, isPrivate: isPrivate)
                .id(ObjectIdentifier(downloads))
        } else {
            Self.empty(isPrivate: true)
        }
    }

    private static func empty(isPrivate: Bool) -> some View {
        ContentUnavailableView {
            EmptyScene(symbol: "tray.and.arrow.down.fill")
            Text("No downloads").font(.title2.bold())
        } description: {
            Text(isPrivate ? "Private downloads disappear when you close the last private tab. Share a file to keep a copy."
                           : "Files you download are kept here and in Files.")
        }
    }

    private struct DownloadRows: View {
        @ObservedObject var downloads: DownloadStore
        let isPrivate: Bool
        @State private var previewed: URL?

        var body: some View {
            Form {
                ForEach(downloads.transfers) { item in
                    TransferRow(downloads: downloads, item: item).listRowSeparator(.hidden)
                }
                ForEach(downloads.entries, id: \.file) { file, size in
                    LibraryRow(title: file.lastPathComponent, url: file,
                               detail: Int64(size).formatted(.byteCount(style: .file)), symbol: "doc") {
                        previewed = $0
                    }
                    .swipeActions {
                        Button("Delete", systemImage: "trash", role: .destructive) { Task { await downloads.delete(file) } }
                        ShareLink(item: file)
                    }
                }
            }
            .overlay {
                if downloads.transfers.isEmpty, downloads.entries.isEmpty {
                    DownloadsList.empty(isPrivate: isPrivate)
                }
            }
            .task { await downloads.refresh() }
            .opensDownload($previewed)
        }
    }
}

/// A row that opens something: a symbol, a title and a quieter line under it. The library's lists, the start page
/// and the address suggestions all show it.
struct LibraryRow: View {
    @Environment(\.browserTheme) private var theme
    @Environment(\.libraryTint) private var tint
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .body) private var iconSize: CGFloat = 58
    private var site: String?
    private var favorite: QuickLink?
    private var status: String?
    private var shortcuts: String?
    private var accessory: String?
    private var accessoryTitle: String?
    private var suggestion = false
    private var minimumHeight: CGFloat?
    let title: Text
    var detail: String?
    var symbol = "globe"
    let action: () -> Void

    init(title: Text, detail: String? = nil, symbol: String = "globe", url: URL? = nil, status: String? = nil,
         shortcuts: String? = nil, minimumHeight: CGFloat? = nil, action: @escaping () -> Void) {
        self.title = title
        self.detail = detail
        self.symbol = symbol
        self.site = url.flatMap(AddressSuggestions.site)
        self.status = status
        self.shortcuts = shortcuts
        self.minimumHeight = minimumHeight
        self.action = action
    }

    /// A page, with its host under the title unless another line is given.
    init(title: String, url: URL, detail: String? = nil, symbol: String = "globe",
         favorite: QuickLink? = nil, accessory: String? = nil, accessoryTitle: String? = nil,
         suggestion: Bool = false, open: @escaping (URL) -> Void) {
        self.init(title: Text(title), detail: detail ?? url.host ?? url.absoluteString, symbol: symbol, url: url) { open(url) }
        self.favorite = favorite
        self.accessory = accessory
        self.accessoryTitle = accessoryTitle
        self.suggestion = suggestion
    }

    func accessory(_ symbol: String?) -> Self {
        var row = self
        row.accessory = symbol
        return row
    }

    /// How far a row is set in under the folders that hold it. Deeper levels share one inset, which leaves a title room on a narrow screen.
    static func insets(depth: Int) -> EdgeInsets {
        EdgeInsets(top: 8, leading: 10 + 20 * CGFloat(min(depth, 5)), bottom: 8, trailing: 16)
    }

    var body: some View {
        Button(action: action) {
            Group {
                if tint != nil || suggestion {
                    HStack(spacing: suggestion ? 12 : 14) {
                        artwork(tint ?? theme.tint)
                        VStack(alignment: .leading, spacing: 3) {
                            title.font((suggestion ? Font.callout : .body).weight(.semibold))
                                .kerning(suggestion ? -0.3 : 0)
                                .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                            if let detail {
                                Text(detail).font(.subheadline).foregroundStyle(theme.detailInk)
                                    .lineLimit(typeSize.isAccessibilitySize ? nil : 2).truncationMode(.middle)
                            }
                            if let status {
                                Text(status).font(.footnote.weight(.medium)).foregroundStyle(theme.detailInk)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        if let accessory {
                            Group {
                                if let accessoryTitle {
                                    ViewThatFits(in: .horizontal) {
                                        Label(accessoryTitle, systemImage: accessory)
                                            .labelStyle(.titleAndIcon).fixedSize()
                                        Image(systemName: accessory)
                                    }
                                    .statusBadge(tint: theme.tint)
                                } else {
                                    Image(systemName: accessory)
                                }
                            }
                            .layoutPriority(typeSize.isAccessibilitySize ? 0 : 1)
                            .foregroundStyle(theme.tint)
                            .contentTransition(.opacity)
                            .accessibilityHidden(true)
                        }
                    }
                } else if shortcuts != nil {
                    compactLabel
                } else {
                    Label { compactLabel } icon: { Image(systemName: symbol) }
                        .labelStyle(.titleAndIcon)
                }
            }
            // The whole row opens the page, not only its words.
            .frame(maxWidth: .infinity, minHeight: minimumHeight, alignment: .leading)
            .contentShape(Rectangle())
        }
        .foregroundStyle(tint == nil && !suggestion ? Color.primary : theme.ink)
        .listRowInsets(tint == nil ? nil : Self.insets(depth: 0))
        .listRowSeparator(tint == nil ? .hidden : .automatic)
    }

    private var compactLabel: some View {
        VStack(alignment: .leading, spacing: 3) {
            title.lineLimit(typeSize.isAccessibilitySize || shortcuts != nil ? nil : 1)
            if let shortcuts {
                Text(verbatim: shortcuts)
                    .font(.subheadline.monospaced().weight(.medium)).foregroundStyle(theme.tint)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let detail {
                Text([detail, status].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(typeSize.isAccessibilitySize ? nil : 1)
            }
        }
    }

    /// Opening a library never contacts a site. Favorites also keep their custom marks.
    @ViewBuilder private func artwork(_ tint: Color) -> some View {
        let size = suggestion ? 44 : min(iconSize, 64)
        if let favorite {
            FavoriteIcon(favorite: favorite, fetches: false, size: size)
        } else if let site {
            IconTile(url: nil, site: site, initial: site.prefix(1).uppercased(), size: size)
        } else {
            XenonTheme.glyph(symbol, color: tint, styled: true)
        }
    }
}

extension Color {
    var statusBadgeBackground: Color { opacity(0.14) }
}

extension View {
    func statusBadge(tint: Color) -> some View {
        font(.footnote.weight(.semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 11).padding(.vertical, 8)
            .background(tint.statusBadgeBackground, in: Capsule())
    }

    /// Opens a saved download the same way from the Downloads list and the finished-download notice.
    /// `covers` says while a preview or Wallet's sheet is up over the view.
    func opensDownload(_ file: Binding<URL?>, covers: Binding<Bool> = .constant(false)) -> some View {
        modifier(DownloadOpener(file: file, covers: covers))
    }
}

private struct DownloadOpener: ViewModifier {
    private struct Wallet: Identifiable {
        let id = UUID()
        let sheet: PKAddPassesViewController
    }

    @Binding var file: URL?
    @Binding var covers: Bool
    @State private var previewed: URL?
    @State private var wallet: Wallet?
    @State private var problem: String?

    func body(content: Content) -> some View {
        content
            .quickLookPreview($previewed)
            .sheet(item: $wallet) { WalletSheet(sheet: $0.sheet) { wallet = nil }.ignoresSafeArea().nestedSheet() }
            .alert("Couldn’t add pass", isPresented: Binding { problem != nil } set: { if !$0 { problem = nil } }) {
                Button("OK") {}
            } message: {
                Text(problem ?? "")
            }
            .onChange(of: previewed != nil || wallet != nil) { _, up in covers = up }
            .onChange(of: file) { _, opened in
                guard let opened else { return }
                file = nil
                Task {
                    switch await DownloadOpening.of(opened, canAddPasses: PKAddPassesViewController.canAddPasses(),
                                                    validate: { try PKPass(data: $0) }) {
                    case .preview(let file): previewed = file
                    case .wallet(let pass):
                        if let sheet = PKAddPassesViewController(pass: pass) { wallet = Wallet(sheet: sheet) }
                    case .failed(let message): problem = message
                    }
                }
            }
    }
}

/// Wallet's own Add sheet. It tells its delegate when the person adds or cancels.
private struct WalletSheet: UIViewControllerRepresentable {
    let sheet: PKAddPassesViewController
    let finish: () -> Void

    func makeUIViewController(context: Context) -> PKAddPassesViewController {
        sheet.delegate = context.coordinator
        return sheet
    }

    func updateUIViewController(_ controller: PKAddPassesViewController, context: Context) {
        context.coordinator.finish = finish
    }

    func makeCoordinator() -> Coordinator { Coordinator(finish: finish) }

    final class Coordinator: NSObject, PKAddPassesViewControllerDelegate {
        var finish: () -> Void
        init(finish: @escaping () -> Void) { self.finish = finish }
        func addPassesViewControllerDidFinish(_ controller: PKAddPassesViewController) { finish() }
    }
}
