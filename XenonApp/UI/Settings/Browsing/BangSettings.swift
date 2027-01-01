import SwiftUI
import XenonCore

struct BangSettings: View {
    @Environment(BrowserStore.self) private var browser
    @Environment(\.browserTheme) private var theme
    @Environment(\.browserAnimation) private var motion
    @State private var editing: SearchEngineEditor.Subject?
    @State private var filter = BangFilter()
    @State private var atBottom = false
    @State var search: BangSearch
    // A row's shortcut and identity must change in the same list transaction.
    @State private var results: (keys: [String], resolver: BangResolver, removed: Bool)?
    private var showingRemoved: Bool { !home && results?.removed == true }

    private var bangs: BangPreferences { browser.profile.preferences.bangs }

    private var suggestedKey: String {
        let text = filter.query.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = text.hasPrefix("!") ? String(text.dropFirst()) : text
        return key.contains(where: { $0.isWhitespace || $0 == "!" }) ? "" : key.lowercased()
    }

    private var home: Bool { filter == BangFilter() }
    private var resolver: BangResolver { BangResolver(table: search.table, bangs: bangs) }

    var body: some View {
        let table = search.table
        Form {
            if home {
                personal
            } else if let results {
                ForEach(results.keys, id: \.self) { key in
                    HStack {
                        if let bang = results.removed ? table[key] : results.resolver[key] {
                            row(bang)
                        }
                    }
                }
            }
        }
        // Keep the visible edge fixed while the native list closes a gap. Seeking the
        // bottom on every edit would also pull someone browsing the middle of the list.
        .defaultScrollAnchor(atBottom ? .bottom : nil, for: .sizeChanges)
        .onScrollGeometryChange(for: Bool.self) { geometry in
            geometry.contentOffset.y > 0 && geometry.visibleRect.maxY >= geometry.contentSize.height - 1
        } action: { _, bottom in atBottom = bottom }
        .overlay {
            if !home && results?.keys.isEmpty == true {
                if !filter.query.isEmpty {
                    ContentUnavailableView {
                        EmptyScene(symbol: "magnifyingglass")
                        Text("No matching bangs")
                    } description: {
                        Text(suggestedKey.isEmpty ? "Try another name, shortcut or site." : "Tap + to create !\(suggestedKey).")
                    }
                } else {
                    ContentUnavailableView {
                        EmptyScene(symbol: "exclamationmark.circle")
                        Text(showingRemoved ? "No removed bangs" : "No matching bangs")
                    }
                }
            }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                BrowserControl(title: "Add Bang", symbol: "plus") { editing = .init(bang: nil, suggestedKey: results?.keys.isEmpty == true ? suggestedKey : "") }
            }
        }
        .listFilter("Search bangs", query: $filter.query, hasChoices: filter.source != .all || filter.category != nil) {
            LabeledContent("Source") {
                Picker("Source", selection: $filter.source) {
                    ForEach(BangFilter.Source.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.labelsHidden()
            }
            LabeledContent("Category") {
                Picker("Category", selection: $filter.category) {
                    Text("All").tag(nil as String?)
                    ForEach(table.categories, id: \.self) { Text($0).tag(Optional($0)) }
                }.labelsHidden()
            }
        } chips: {
            if filter.source != .all { filterChip(filter.source.rawValue) { filter.source = .all } }
            if let category = filter.category { filterChip(category) { filter.category = nil } }
        }
        .sheet(item: $editing) { subject in
            SearchEngineEditor(subject: subject) {
                if subject.bang == nil || filter.source == .builtIn { filter = BangFilter() }
            }
            .browserPalette(theme)
            .nestedSheet()
        }
        .onAppear { refresh() }
        .onChange(of: filter) { refresh() }
        .onChange(of: bangs.custom) { refresh(edited: true) }
        .onChange(of: bangs.removed) { refresh(edited: true) }
        .onDisappear { search.cancel() }
    }

    @ViewBuilder private var personal: some View {
        let favorites = resolver.favorites
        let yours = bangs.custom.filter { !bangs.favorites.contains($0.key) }
        if !favorites.isEmpty {
            Section("Favorites") { ForEach(favorites) { row($0) } }
        }
        if !yours.isEmpty {
            Section("Yours") { ForEach(yours) { row($0) } }
        }
        Section {
            browse("Browse Built-in Bangs", symbol: "magnifyingglass", source: .builtIn,
                   count: resolver.count - bangs.custom.count)
            if !bangs.removed.isEmpty {
                browse("Removed Bangs", symbol: "arrow.uturn.backward.circle", source: .removed, count: bangs.removed.count)
            }
        }
        if favorites.isEmpty && yours.isEmpty {
            ContentUnavailableView {
                EmptyScene(symbol: "star")
                Text("Your Bangs")
            } description: {
                Text("Tap + to add a shortcut or star a built-in bang to keep it here.")
            }
            .listRowBackground(Color.clear)
        }
    }

    private func browse(_ title: String, symbol: String, source: BangFilter.Source, count: Int) -> some View {
        Button(action: browser.haptics.action {
            withAnimation(motion) { filter.source = source }
        }) {
            LabeledContent { Text(count.formatted()) } label: { Label(title, systemImage: symbol) }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .help(title)
    }

    private func refresh(edited: Bool = false) {
        guard !home else {
            search.cancel()
            results = nil
            return
        }
        let requested = filter
        let snapshot = resolver
        search.update(requested, bangs: bangs) { keys in
            guard filter == requested else { return }
            // Let the row transition and the bottom anchor move together. A separate
            // scroll-offset adjustment would move the last row a second time.
            var transaction = Transaction(animation: edited ? motion : nil)
            if edited { transaction.scrollContentOffsetAdjustmentBehavior = .disabled }
            withTransaction(transaction) { results = (keys, snapshot, requested.source == .removed) }
        }
    }

    private func restore(_ bang: BangShortcut) {
        withAnimation(motion) {
            browser[editing: \.preferences].bangs.restore(bang)
            if bangs.removed.isEmpty { filter = BangFilter() }
        }
        browser.haptics.play(.tap)
    }

    private func row(_ bang: BangShortcut) -> some View {
        let shortcut = resolver.displayKeys(for: bang, query: filter.query, removed: showingRemoved)
        let key = shortcut.primary
        let yours = !showingRemoved && bangs.isCustom(bang.key)
        let favorite = bangs.favorites.contains(bang.key)
        let host = bang.host
        let aliases = shortcut.others
        return HStack {
            LibraryRow(title: Text(verbatim: bang.name).fontWeight(.medium), detail: host,
                       status: yours ? "Yours" : nil, shortcuts: aliases.isEmpty ? key : key + "  " + aliases) {
                editing = .init(bang: bang)
            }
            .buttonStyle(.plain)
            .disabled(showingRemoved)
            .accessibilityValue(aliases)
            .accessibilityLabel([key, bang.name, host, yours ? "Yours" : nil].compactMap { $0 }.joined(separator: ", "))
            if showingRemoved {
                BrowserControl(title: "Restore \(key)", symbol: "arrow.uturn.backward", feedback: .actionOwned) {
                    restore(bang)
                }
            } else {
                BrowserControl(title: "Favorite \(key)", symbol: favorite ? "star.fill" : "star") {
                    withAnimation(motion) {
                        browser[editing: \.preferences].bangs.setFavorite(!favorite, key: bang.key, table: search.table)
                    }
                }
                .accessibilityAddTraits(favorite ? .isSelected : [])
            }
        }
        .swipeActions {
            if showingRemoved {
                Button("Restore", systemImage: "arrow.uturn.backward") {
                    restore(bang)
                }.tint(theme.tint)
            } else {
                // The completed results own removal, so UIKit must not optimistically dismiss the cell.
                Button("Delete", systemImage: "trash") {
                    withAnimation(motion) { browser[editing: \.preferences].bangs.delete(bang, table: search.table) }
                    browser.haptics.play(.discard)
                }.tint(.red)
            }
        }
    }
}
