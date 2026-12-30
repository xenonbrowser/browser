import SwiftUI
import XenonCore

/// Search engines and bangs share the same name and address editor.
struct SearchEngineEditor: View {
    struct Subject: Identifiable {
        let id = UUID()
        let engine: SearchEngine?
        let bang: BangShortcut?
        let isBang: Bool
        var suggestedKey = ""

        init(engine: SearchEngine? = nil) {
            self.engine = engine
            bang = nil
            isBang = false
        }

        init(bang: BangShortcut?, suggestedKey: String = "") {
            self.suggestedKey = suggestedKey
            engine = nil
            self.bang = bang
            isBang = true
        }

        var title: String {
            if isBang { return bang == nil ? "New Bang" : "Edit Bang" }
            return engine == nil ? "New Search Engine" : "Edit Search Engine"
        }
    }

    @Environment(BrowserStore.self) private var browser
    @Environment(\.dismiss) private var dismiss
    @Environment(\.browserAnimation) private var motion
    private let subject: Subject
    private let onSave: () -> Void
    @State private var key: String
    @State private var name: String
    @State private var search: String
    @State private var suggestions: String
    /// Problems show once saving has found them, not while an address is still being typed.
    @State private var checked = false
    @FocusState private var nameFocused: Bool
    @FocusState private var addressFocused: Bool

    private var conflict: BangShortcut? {
        guard subject.isBang, key.lowercased() != subject.bang?.key else { return nil }
        return BangResolver(bangs: browser.profile.preferences.bangs)[key]
    }

    private var wouldOverwrite: Bool {
        conflict != nil && browser.profile.preferences.bangs.isCustom(key.lowercased())
    }

    init(subject: Subject, onSave: @escaping () -> Void = {}) {
        self.onSave = onSave
        self.subject = subject
        _key = State(initialValue: subject.bang?.key ?? subject.suggestedKey)
        _name = State(initialValue: subject.engine?.displayName ?? subject.bang?.name ?? "")
        _search = State(initialValue: subject.engine?.searchTemplate ?? subject.bang?.destinationTemplate ?? "")
        _suggestions = State(initialValue: subject.engine?.suggestionsTemplate ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                if subject.isBang {
                    Section("Shortcut") {
                        HStack {
                            Text("!").foregroundStyle(.secondary)
                            TextField("Shortcut", text: $key)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .submitLabel(.next)
                                .onSubmit { nameFocused = true }
                                .onChange(of: key) {
                                    if key.hasPrefix("!") { key.removeFirst() }
                                }
                        }
                        if checked, issue == .key {
                            problem(BangShortcut.Problem.key.rawValue)
                        } else if let conflict {
                            if wouldOverwrite {
                                problem("You already use !\(key) for \(conflict.name). Edit it there or choose another shortcut.")
                            } else {
                                Text("This replaces !\(key) for \(conflict.name) in this profile.").foregroundStyle(.secondary)
                            }
                        } else if let original = subject.bang, key.lowercased() == original.key {
                            let aliases = BangResolver(bangs: browser.profile.preferences.bangs).aliases(for: original)
                            if !aliases.isEmpty {
                                LabeledContent("Also works with", value: aliases.map { "!" + $0 }.joined(separator: "  "))
                            }
                        }
                    }
                }
                Section("Name") {
                    TextField("Name", text: $name)
                        .focused($nameFocused)
                        .submitLabel(subject.isBang ? .next : .done)
                        .onSubmit { if subject.isBang { addressFocused = true } else { save() } }
                    if checked, !SearchEngine.acceptsName(name) { problem("Enter a name.") }
                }
                Section {
                    address("Search Address", prompt: "https://example.com/search?q=" + placeholder, $search)
                        .focused($addressFocused)
                    if subject.isBang, let offer = BangShortcut.suggestion(for: search) {
                        Button("Replace “\(offer.term)” with {query}", systemImage: "wand.and.stars",
                               action: browser.haptics.action {
                                   withAnimation(motion) { search = offer.template }
                               })
                            .help("Use this part of the address for your searches")
                    }
                    if checked, subject.isBang, issue == .address { problem(BangShortcut.Problem.address.rawValue) }
                    if checked, !subject.isBang, !SearchEngine.accepts(search) { problem("Enter a web address with %s where the search goes.") }
                } header: {
                    SettingHelpLabel(title: "Search Address",
                                     explanation: "Search for a word on the site, copy the address and put \(placeholder) in place of the word.")
                }
                if !subject.isBang {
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
            }
            .animation(motion, value: checked)
            .settingsPage(subject.title)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    BrowserControl(dismissing: "Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    BrowserControl(title: subject.isBang ? "Save bang" : "Save search engine", symbol: "checkmark",
                                   feedback: .actionOwned, action: save)
                        .disabled(wouldOverwrite)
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

    private var placeholder: String { subject.isBang ? "{query}" : "%s" }

    private var issue: BangShortcut.Problem? {
        do { _ = try BangShortcut.custom(key: key, name: name, template: search) }
        catch { return error }
        return nil
    }

    private func save() {
        if subject.isBang {
            guard !wouldOverwrite, let bang = try? BangShortcut.custom(key: key, name: name, template: search) else {
                checked = true
                return
            }
            browser[editing: \.preferences].bangs.save(bang, replacing: subject.bang)
        } else {
            guard let engine = SearchEngine(id: subject.engine?.id, name: name, searchTemplate: search, suggestionsTemplate: suggestions) else {
                checked = true
                return
            }
            browser[editing: \.preferences].saveSearchEngine(engine)
        }
        onSave()
        browser.haptics.play(.tap)
        dismiss()
    }
}
