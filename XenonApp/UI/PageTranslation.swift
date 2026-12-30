import SwiftUI
import Translation

/// Answers the page menu's Translate with a system translation session.
struct PageTranslation: ViewModifier {
    @ObservedObject var tab: BrowserTab
    /// The stored target language; empty follows the device.
    let into: String
    @State private var configuration: TranslationSession.Configuration?

    @Environment(\.scenePhase) private var scenePhase
    private var activeRequest: UUID? {
        scenePhase == .active && tab.translator.canTranslate ? tab.translator.translation.request : nil
    }

    func body(content: Content) -> some View {
        #if DEBUG && targetEnvironment(simulator)
        if UserDefaults.standard.bool(forKey: TabTranslationController.simulatedTranslationKey) {
            content.task(id: activeRequest) {
                guard let request = activeRequest else { return }
                await tab.translator.simulateTranslation(request: request,
                                                         into: TabTranslationController.translationTarget(into))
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
            .task(id: activeRequest) {
                guard activeRequest != nil else { configuration = nil; return }
                guard configuration == nil else { configuration?.invalidate(); return }
                let target = await TabTranslationController.translationTarget(into)
                if !Task.isCancelled { configuration = TranslationSession.Configuration(target: target) }
            }
            .translationTask(configuration) { [request = activeRequest] session in
                guard let request else { return }
                await tab.translator.translate(with: session, request: request)
            }
    }
}
