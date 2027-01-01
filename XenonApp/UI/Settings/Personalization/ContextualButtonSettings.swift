import SwiftUI
import XenonCore

struct ContextualButtonSettings: View {
    private var choices = ContextualButtonPreferences()

    var body: some View {
        Form {
            Section {
                choices.toggle
                    .settingHelp("Show Contextual Buttons",
                                 "Adds shortcuts to the side toolbar when you use Reader, Listen to Page or Move Aside, or translate a page. Choose which shortcuts appear under Contexts.")
            }
            Section("Contexts") {
                ForEach(ContextualButton.Context.allCases, id: \.self) { context in
                    SettingsLink(id: context.title) {
                        ContextButtons(context: context)
                    } label: {
                        Label(context.title, systemImage: context.symbol)
                    }
                    .accessibilityIdentifier(context.title)
                }
            }
        }
    }
}

private struct ContextButtons: View {
    let context: ContextualButton.Context
    private var choices = ContextualButtonPreferences()

    init(context: ContextualButton.Context) { self.context = context }

    var body: some View {
        Form {
            ForEach(context.buttons) { button in
                Toggle(isOn: choices.visibility(button)) {
                    Label(button.title, systemImage: button.symbol)
                }
                .accessibilityIdentifier(button.title)
            }
        }
        .settingsPage(context.title)
    }
}
