import SwiftUI
import XenonCore

struct SavedWebsiteSettings: View {
    @Environment(BrowserStore.self) private var browser
    @Environment(\.browserTheme) private var theme
    @Environment(\.browserWindow) private var window
    @State private var query = ""
    @State private var searching = false
    @FocusState private var searchFocused: Bool
    @State private var editing: WebsiteEditor.Subject?

    var body: some View {
        let sites = browser.profile.siteSettings
        let hosts = sites.keys.filter { query.isEmpty || $0.localizedStandardContains(query) }.sorted()
        Form {
            ForEach(hosts, id: \.self) { host in
                Button(action: browser.haptics.action {
                    editing = .init(host: host, settings: sites[host])
                }) {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(host).foregroundStyle(theme.ink)
                            Text(sites[host]?.userSummary(folds: window.folds) ?? "").font(.subheadline).foregroundStyle(.secondary)
                        }
                        Spacer()
                        DisclosureChevron()
                    }
                    .contentShape(Rectangle())
                    .privacySensitive()
                }
                .buttonStyle(.plain)
            }
            .onDelete { offsets in
                offsets.map { hosts[$0] }.forEach(browser.privacy.forgetSite)
                browser.haptics.play(.discard)
            }
        }
        .overlay {
            if hosts.isEmpty {
                ContentUnavailableView {
                    EmptyScene(symbol: sites.isEmpty ? "globe" : "magnifyingglass")
                    Text(sites.isEmpty ? "No saved website settings" : "No matching websites")
                }
            }
        }
        .websiteSearch(.savedWebsites, query: $query, searching: $searching, focus: $searchFocused) {
            BrowserControl(title: "Add website", symbol: "plus") { editing = .init() }
        }
        .sheet(item: $editing) { subject in
            WebsiteEditor(subject: subject).browserPalette(theme).nestedSheet()
        }
    }
}

/// Keep changes in a draft until Save. The profile's normal write path updates any open pages.
private struct WebsiteEditor: View {
    struct Subject: Identifiable {
        let id = UUID()
        var host: String?
        var settings: SiteSettings?
    }

    @Environment(BrowserStore.self) private var browser
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var draft: SiteSettings
    @State private var resets = false
    @FocusState private var focused: Bool
    let subject: Subject

    init(subject: Subject) {
        self.subject = subject
        _draft = State(initialValue: subject.settings ?? SiteSettings())
    }

    private var url: URL? {
        if let host = subject.host { return URL(string: "https://\(host)/") }
        guard let result = BrowserAddressResolver(savedLink: true).resolveDetailed(address, allowSearch: false),
              result.kind == .direct, result.url.isWebAddress else { return nil }
        return result.url
    }

    private var host: String? { DomainName.normalize(url?.host, maxLength: DomainName.maxLength) }

    private var issue: String? {
        guard let host else { return address.isEmpty ? nil : "Enter a website address." }
        if browser.profile.siteSettings[host] != subject.settings {
            return subject.host == nil ? "Already saved. Open \(host) to edit its settings."
                : "This website’s settings changed. Reopen it to edit the latest choices."
        }
        return nil
    }

    private var canSave: Bool {
        host != nil && issue == nil && draft != (subject.settings ?? SiteSettings()) && !browser.retired
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if subject.host == nil {
                        TextField("Website address", text: $address)
                            .keyboardType(.URL).textInputAutocapitalization(.never)
                            .autocorrectionDisabled().focused($focused)
                            .submitLabel(.done)
                    }
                    if let host { LabeledContent("Website", value: host) }
                    if let issue { Text(issue).foregroundStyle(.red) }
                }
                .privacySensitive()
                Section { WebsiteOverrides(site: $draft) }
                if subject.host != nil {
                    Button("Reset This Website", systemImage: "arrow.counterclockwise", role: .destructive) {
                        draft = SiteSettings()
                        resets = true
                    }
                    .disabled(draft == SiteSettings())
                }
            }
            .settingsPage(subject.host == nil ? "Add Website" : "Edit Website")
            .onAppear { focused = subject.host == nil }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    BrowserControl(dismissing: "Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    BrowserControl(title: "Save website settings", symbol: "checkmark") {
                        guard canSave, let url else { return }
                        browser.privacy.updateSite(for: url) { [draft, resets, shown = subject.settings ?? SiteSettings()] in
                            if resets { $0 = SiteSettings() }
                            $0.applyEdit(from: resets ? SiteSettings() : shown, to: draft)
                        }
                        dismiss()
                    }
                    .disabled(!canSave)
                }
            }
        }
    }
}
