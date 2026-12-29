import SwiftUI
import XenonCore

/// Adds a search engine by its address, or changes one the user added.
struct SearchEngineEditor: View {
    struct Subject: Identifiable {
        let id = UUID()
        var engine: SearchEngine?
    }

    @Environment(BrowserStore.self) private var browser
    @Environment(\.dismiss) private var dismiss
    @Environment(\.browserAnimation) private var motion
    private let original: SearchEngine?
    @State private var name: String
    @State private var search: String
    @State private var suggestions: String
    /// Problems show once saving has found them, not while an address is still being typed.
    @State private var checked = false

    init(subject: Subject) {
        original = subject.engine
        _name = State(initialValue: subject.engine?.displayName ?? "")
        _search = State(initialValue: subject.engine?.searchTemplate ?? "")
        _suggestions = State(initialValue: subject.engine?.suggestionsTemplate ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Name") {
                    TextField("Name", text: $name).submitLabel(.done).onSubmit(save)
                    if checked, !SearchEngine.acceptsName(name) { problem("Enter a name.") }
                }
                Section {
                    address("Search Address", prompt: "https://example.com/search?q=%s", $search)
                    if checked, !SearchEngine.accepts(search) { problem("Enter a web address with %s where the search goes.") }
                } header: {
                    SettingHelpLabel(title: "Search Address",
                                     explanation: "Search for a word on the site, copy the address and put %s in place of the word.")
                }
                Section {
                    address("Suggestion Address", prompt: "Optional", $suggestions)
                    if checked, !SearchEngine.acceptsOptionalSuggestions(suggestions) {
                        problem("Enter an https:// address with %s where the text goes.")
                    }
                } header: {
                    SettingHelpLabel(title: "Suggestion Address",
                                     explanation: "Receives what you type in regular tabs and answers with OpenSearch suggestions. Put %s where the text goes. Leave this empty to send nothing until you press Go.")
                }
            }
            .animation(motion, value: checked)
            .settingsPage(original == nil ? "New Search Engine" : "Edit Search Engine")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    BrowserControl(dismissing: "Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    BrowserControl(title: "Save search engine", symbol: "checkmark", feedback: .actionOwned, action: save)
                }
            }
        }
    }

    private func problem(_ text: String) -> some View { Text(text).foregroundStyle(.red) }

    private func address(_ title: String, prompt: String, _ text: Binding<String>) -> some View {
        TextField(title, text: text, prompt: Text(verbatim: prompt), axis: .vertical)
            // VoiceOver would otherwise name the field by its prompt.
            .accessibilityLabel(title)
            .keyboardType(.URL)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
    }

    private func save() {
        guard let engine = SearchEngine(id: original?.id, name: name, searchTemplate: search, suggestionsTemplate: suggestions) else {
            checked = true
            return
        }
        browser[editing: \.preferences].saveSearchEngine(engine)
        browser.haptics.play(.tap)
        dismiss()
    }
}
