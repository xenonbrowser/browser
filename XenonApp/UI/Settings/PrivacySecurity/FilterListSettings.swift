import SwiftUI
import XenonCore

struct FilterListSettings: View {
    @Environment(BrowserStore.self) private var browser

    var body: some View {
        Form {
            FilterListSections(lists: browser.profile.filterLists)
            if let error = browser.privacy.privacyError { Text(error).foregroundStyle(.red) }
        }
    }
}

private struct FilterListSections: View {
    @Environment(BrowserStore.self) private var browser
    @ObservedObject var lists: FilterLists

    var body: some View {
        ForEach(FilterLists.Source.Group.allCases, id: \.self) { group in
            Section(group.rawValue) {
                ForEach(lists.sources.filter { $0.group == group }) { source in
                    Toggle(isOn: Binding {
                        lists.isEnabled(source)
                    } set: { enabled in
                        Task { await browser.privacy.setFilter(source, enabled: enabled) }
                    }) {
                        Text(source.name)
                        if lists.pending.contains(source.id) {
                            Text("Updating…")
                        } else if lists.failed.contains(source.id) {
                            Text("Update failed. Switch off and on to retry.")
                        } else if let edition = lists.edition(for: source) {
                            Text("Version \(edition.version)\nUpdated \(edition.updated.formatted(date: .abbreviated, time: .shortened))")
                        } else {
                            Text(lists.isEnabled(source) ? "Preparing…" : "Not downloaded")
                        }
                    }
                }
            }
            .disabled(!group.allowed(by: browser.profile.preferences.privacy))
        }
    }
}
