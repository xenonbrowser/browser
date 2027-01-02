import SwiftUI
import XenonCore

struct SearchEngineSettings: View {
    @Environment(BrowserStore.self) private var browser
    @State private var editing: SearchEngineEditor.Subject?
    @Environment(\.browserTheme) private var theme
    @Environment(\.browserAnimation) private var motion

    var body: some View {
        Form {
            Section {
                ForEach(SearchEngine.builtIn, content: row)
            }
            if !browser.profile.preferences.customSearchEngines.isEmpty {
                Section("Custom") {
                    ForEach(browser.profile.preferences.customSearchEngines) { engine in
                        HStack(spacing: 8) {
                            row(engine)
                            BrowserControl(title: "Edit " + engine.displayName, symbol: "pencil") {
                                editing = .init(engine: engine)
                            }
                        }
                    }
                    .onDelete {
                        browser.profile.preferences.removeSearchEngines(at: $0)
                        browser.haptics.play(.discard)
                    }
                }
            }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                BrowserControl(title: "Add search engine", symbol: "plus") { editing = .init() }
            }
        }
        .animation(motion, value: browser.profile.preferences.customSearchEngines)
        .sheet(item: $editing) { SearchEngineEditor(subject: $0).browserPalette(theme).nestedSheet() }
    }

    private func row(_ engine: SearchEngine) -> some View {
        let selected = engine == browser.profile.preferences.searchEngine
        return Button(action: browser.haptics.action { browser[editing: \.preferences].searchEngine = engine }) {
            HStack {
                Text(engine.displayName).foregroundStyle(theme.ink)
                Spacer(minLength: 8)
                if engine == .recommended { Text("Recommended").foregroundStyle(.secondary) }
                if selected { Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(theme.tint) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(engine.displayName)
        .accessibilityValue(engine == .recommended ? "Recommended" : "")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
