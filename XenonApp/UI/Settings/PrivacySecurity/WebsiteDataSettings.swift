import SwiftUI
import WebKit
import XenonCore

/// WebKit reports categories by domain, without exposing the values kept inside each store.
struct WebsiteDataSettings: View {
    @Environment(BrowserStore.self) private var browser
    @Environment(\.browserAnimation) private var motion
    @State private var records: [WKWebsiteDataRecord] = []
    @State private var loaded = false
    @State private var removing = false
    @State private var query = ""
    @State private var searching = false
    @FocusState private var searchFocused: Bool
    @State private var detail: String?
    @State private var selecting = false
    @State private var selected: Set<String> = []
    @State private var pending: (records: [WKWebsiteDataRecord], type: String?)?

    var body: some View {
        let visible = query.isEmpty ? records : records.filter { $0.displayName.localizedStandardContains(query) }
        confirmation(for: nil) {
            Form {
                ForEach(visible, id: \.displayName) { record in
                    site(record)
                }
            }
            .safeAreaInset(edge: .bottom) {
                if selecting {
                    selectionControls(visible)
                        .padding(.horizontal, 8)
                        .floatingBrowserControl()
                        .padding(.horizontal)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .disabled(removing)
        }
        .overlay {
            if !loaded {
                ProgressView()
            } else if visible.isEmpty {
                ContentUnavailableView {
                    EmptyScene(symbol: "externaldrive.fill")
                    Text(records.isEmpty ? "No website data" : "No matching websites")
                }
            }
        }
        .websiteSearch(.websiteData, query: $query, searching: $searching, focus: $searchFocused) {
            BrowserControl(title: selecting ? "Done selecting" : "Select websites",
                           symbol: selecting ? "checkmark" : "checklist") {
                withAnimation(motion) {
                    selecting.toggle()
                    selected.removeAll()
                }
            }
            .disabled(removing || records.isEmpty)
        }
        .navigationDestination(item: $detail) { host in
            confirmation(for: host) {
                Form {
                    if let record = records.first(where: { $0.displayName == host }) {
                        categories(record)
                    }
                }
                .disabled(removing)
                .settingsPage(host)
            }
        }
        .task {
            if !loaded { await reload() }
        }
    }

    @ViewBuilder private func site(_ record: WKWebsiteDataRecord) -> some View {
        let host = record.displayName
        let label = VStack(alignment: .leading, spacing: 3) {
            Text(host).foregroundStyle(.primary)
            Text(record.dataTypes.map(Self.name).sorted().joined(separator: ", "))
                .font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
        }
        .privacySensitive()
        if selecting {
            let checked = selected.contains(host)
            Button(action: browser.haptics.action {
                if checked { selected.remove(host) } else { selected.insert(host) }
            }) {
                HStack {
                    Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(.tint).accessibilityHidden(true)
                    label
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(checked ? .isSelected : [])
        } else {
            Button(action: browser.haptics.action { detail = host }) {
                HStack {
                    label
                    Spacer()
                    DisclosureChevron()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .swipeActions {
                Button("Delete", systemImage: "trash", role: .destructive) { pending = ([record], nil) }
            }
        }
    }

    private func selectionControls(_ visible: [WKWebsiteDataRecord]) -> some View {
        let matches = Set(visible.map(\.displayName))
        let all = matches.isSubset(of: selected)
        return HStack {
            BrowserControl(title: all ? "Deselect visible websites" : "Select all visible websites",
                           symbol: all ? "minus.circle" : "checkmark.circle") {
                if all { selected.subtract(matches) } else { selected.formUnion(matches) }
            }
            .disabled(matches.isEmpty)
            let hidden = selected.subtracting(matches).count
            VStack(alignment: .leading) {
                Text("\(selected.count) selected").monospacedDigit()
                if hidden > 0 { Text("\(hidden) outside this search").font(.caption) }
            }
            Spacer()
            BrowserControl(confirming: "Delete selected website data") {
                pending = (records.filter { selected.contains($0.displayName) }, nil)
            }
            .foregroundStyle(.red)
            .disabled(selected.isEmpty)
        }
    }

    @ViewBuilder private func categories(_ record: WKWebsiteDataRecord) -> some View {
        Section {
            ForEach(record.dataTypes.sorted { Self.name($0) < Self.name($1) }, id: \.self) { type in
                let name = Self.name(type)
                HStack {
                    Text(name)
                    Spacer()
                    BrowserControl(confirming: "Delete \(name) for \(record.displayName)") { pending = ([record], type) }
                        .foregroundStyle(.red)
                }
                .swipeActions {
                    Button("Delete", systemImage: "trash", role: .destructive) { pending = ([record], type) }
                }
            }
        }
        Section {
            Button("Delete All Data for This Site", systemImage: "trash", role: .destructive) {
                pending = ([record], nil)
            }
        }
    }

    private func confirmation<Content: View>(for host: String?, @ViewBuilder content: () -> Content) -> some View {
        let showing = Binding { pending != nil && detail == host } set: { if !$0 && detail == host { pending = nil } }
        return content().confirmationDialog(confirmationTitle, isPresented: showing, titleVisibility: .visible) {
            deleteButton
        } message: {
            Text("This may sign you out or remove saved preferences on the selected websites.")
        }
    }

    private var confirmationTitle: String {
        guard let pending, let first = pending.records.first else { return "" }
        if pending.records.count > 1 { return "Delete all data for \(pending.records.count) selected websites?" }
        return "Delete \(pending.type.map(Self.name) ?? "all website data") for \(first.displayName)?"
    }

    @ViewBuilder private var deleteButton: some View {
        if let pending {
            Button("Delete", role: .destructive) {
                removing = true
                Task { [browser] in
                    defer { removing = false }
                    guard !browser.retired else { return }
                    await browser.library.clearWebsiteData(for: pending.records, type: pending.type)
                    guard !browser.retired else { return }
                    browser.haptics.play(.discard)
                    await reload()
                }
            }
        }
    }

    private func reload() async {
        let updated = await browser.library.websiteData()
        guard !Task.isCancelled, !browser.retired else { return }
        records = updated.sorted { $0.displayName < $1.displayName }
        selected.removeAll()
        selecting = false
        if let detail, !records.contains(where: { $0.displayName == detail }) { self.detail = nil }
        loaded = true
    }

    nonisolated private static func name(_ type: String) -> String {
        if #available(iOS 26, *), type == WKWebsiteDataTypeScreenTime { return "Screen Time" }
        switch type {
        case WKWebsiteDataTypeCookies: return "Cookies"
        case WKWebsiteDataTypeLocalStorage: return "Local Storage"
        case WKWebsiteDataTypeSessionStorage: return "Session Storage"
        case WKWebsiteDataTypeDiskCache: return "Disk Cache"
        case WKWebsiteDataTypeMemoryCache: return "Memory Cache"
        case WKWebsiteDataTypeFetchCache: return "Fetch Cache"
        case WKWebsiteDataTypeIndexedDBDatabases: return "IndexedDB"
        case WKWebsiteDataTypeWebSQLDatabases: return "Web SQL"
        case WKWebsiteDataTypeServiceWorkerRegistrations: return "Service Workers"
        case WKWebsiteDataTypeFileSystem: return "File Storage"
        case WKWebsiteDataTypeSearchFieldRecentSearches: return "Recent Searches"
        case WKWebsiteDataTypeMediaKeys: return "Media Keys"
        case WKWebsiteDataTypeHashSalt: return "Device ID Salt"
        default: return type.replacingOccurrences(of: "WKWebsiteDataType", with: "")
        }
    }
}
