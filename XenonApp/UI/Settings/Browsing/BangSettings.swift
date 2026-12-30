import SwiftUI
import XenonCore

struct BangSettings: View {
    @Environment(BrowserStore.self) private var browser
    @Environment(\.browserTheme) private var theme
    @Environment(\.browserAnimation) private var motion
    @State private var editing: SearchEngineEditor.Subject?
    @State private var filter = BangFilter()
    @State var search: BangSearch
    @State private var showingRemoved = false
    @State private var keys: [String]?

    private var bangs: BangPreferences { browser.profile.preferences.bangs }

    var body: some View {
        let table = search.table
        Form {
            if let keys {
                ForEach(keys, id: \.self) { key in
                    HStack {
                        if let bang = showingRemoved ? table[key] : BangResolver(table: table, bangs: bangs)[key] {
                            row(bang)
                        }
                    }
                }
            }
        }
        .overlay {
            if keys?.isEmpty == true {
                if !filter.query.isEmpty {
                    ContentUnavailableView.search(text: filter.query)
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
                BrowserControl(title: "Add Bang", symbol: "plus") { editing = .init(bang: nil) }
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
        .sheet(item: $editing) { SearchEngineEditor(subject: $0).browserPalette(theme) }
        .task {
            let initial = await search.initialKeys(bangs)
            guard !Task.isCancelled else { return }
            if keys == nil { keys = initial }
            refresh()
        }
        .onChange(of: filter) { refresh() }
        .onChange(of: bangs.custom) { refresh() }
        .onChange(of: bangs.removed) { refresh() }
        .onDisappear { search.cancel() }
    }

    private func refresh() {
        let requested = filter
        search.update(requested, bangs: bangs) { result in
            guard filter == requested else { return }
            showingRemoved = requested.source == .removed
            keys = result
        }
    }

    private func row(_ bang: BangShortcut) -> some View {
        let key = "!" + bang.key
        let yours = !showingRemoved && bangs.isCustom(bang.key)
        let favorite = bangs.favorites.contains(bang.key)
        let host = bang.host
        return HStack {
            LibraryRow(title: Text("\(Text(verbatim: key).bold())  \(bang.name)"), detail: host, symbol: "magnifyingglass",
                       status: yours ? "Yours" : nil) {
                editing = .init(bang: bang)
            }
            .buttonStyle(.plain)
            .disabled(showingRemoved)
            .accessibilityLabel([key, bang.name, host, yours ? "Yours" : nil].compactMap { $0 }.joined(separator: ", "))
            if !showingRemoved {
                BrowserControl(title: "Favorite \(key)", symbol: favorite ? "star.fill" : "star") {
                    browser[editing: \.preferences].bangs.setFavorite(!favorite, key: bang.key)
                }
                .accessibilityAddTraits(favorite ? .isSelected : [])
            }
        }
        .swipeActions {
            if showingRemoved {
                Button("Restore", systemImage: "arrow.uturn.backward") {
                    withAnimation(motion) { browser[editing: \.preferences].bangs.restore(bang) }
                    browser.haptics.play(.tap)
                }.tint(theme.tint)
            } else {
                Button("Delete", systemImage: "trash", role: .destructive) {
                    withAnimation(motion) { browser[editing: \.preferences].bangs.delete(bang) }
                    browser.haptics.play(.discard)
                }
            }
        }
    }
}
