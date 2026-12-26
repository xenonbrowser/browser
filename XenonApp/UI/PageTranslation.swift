import SwiftUI
import Translation

/// Answers the page menu's Translate with a system translation session.
struct PageTranslation: ViewModifier {
    @ObservedObject var tab: BrowserTab
    /// The stored target language; empty follows the device.
    let into: String
    @State private var configuration: TranslationSession.Configuration?

    func body(content: Content) -> some View {
        #if DEBUG && targetEnvironment(simulator)
        if UserDefaults.standard.bool(forKey: BrowserTab.simulatedTranslationKey) {
            content.task(id: tab.translation.request) {
                guard let request = tab.translation.request else { return }
                await tab.simulateTranslation(request: request)
            }
        } else {
            system(content)
        }
        #else
        system(content)
        #endif
    }

    private func system(_ content: Content) -> some View {
        content
            // The session lasts as long as the page is shown translated, for the text the page adds, and
            // starts over for another tab that is shown translated.
            .onChange(of: tab.translation.request, initial: true) {
                if tab.translation.request == nil {
                    configuration = nil
                } else if configuration == nil {
                    configuration = TranslationSession.Configuration(target: BrowserTab.translationTarget(into))
                } else {
                    configuration?.invalidate()
                }
            }
            .translationTask(configuration) { [request = tab.translation.request] session in
                guard let request else { return }
                await tab.translate(with: session, request: request)
            }
    }
}
