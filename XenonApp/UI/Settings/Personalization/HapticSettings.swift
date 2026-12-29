import SwiftUI
import XenonCore

struct HapticSettings: View {
    @Environment(BrowserStore.self) private var browser
    @AppStorage(BrowserHaptics.Strength.key) private var strength = BrowserHaptics.Strength.standard

    var body: some View {
        Form {
            Section {
                Picker(SettingsPage.Control.hapticStrength, selection: $strength) {
                    ForEach(BrowserHaptics.Strength.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .accessibilityIdentifier(SettingsPage.Control.hapticStrength)
                Button(SettingsPage.Control.tryHaptics, systemImage: SettingsPage.haptics.symbol) { browser.haptics.play(.tap) }
                    .disabled(strength == .off)
            }
        }
    }
}
