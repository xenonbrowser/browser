import Combine
import Foundation
import Translation
import WebKit
import XenonCore

/// The translation of a tab's page.
@MainActor
final class TabTranslationController: TabController {
    enum TranslationState: Equatable {
        case original, translating(UUID), translated(UUID, showsNotice: Bool), failed(UUID)

        var request: UUID? {
            switch self {
            case .translating(let request), .translated(let request, _): request
            default: nil
            }
        }
    }
    @Published private(set) var translation = TranslationState.original
    /// Only a finished translation offers Show Original on the side toolbar. Cancel and Retry stay in the notice.
    var isTranslated: Bool {
        if case .translated = translation { true } else { false }
    }
    private(set) var translationCleanup: Task<Void, Never>?

    /// The language pages are translated into: the stored choice, or the device's own.
    nonisolated static func translationTarget(_ stored: String) -> Locale.Language {
        stored.isEmpty ? Locale.current.language : Locale.Language(identifier: stored)
    }

    /// Another document replaced the one being translated.
    func pageReplaced() {
        translation = .original
        translationCleanup?.cancel()
        translationCleanup = nil
    }

    func toggleTranslation() {
        guard let tab, !tab.reader.changingReader else { return }
        if translation.request == nil {
            translation = .translating(UUID())
        } else {
            translation = .original
            restoreOriginalText()
        }
    }

    func dismissTranslationNotice() {
        switch translation {
        case .translated(let request, _): translation = .translated(request, showsNotice: false)
        case .failed: translation = .original
        default: break
        }
    }

    private func restoreOriginalText() {
        let document = tab?.documents
        translationCleanup = Task { [weak tab] in
            guard let tab, tab.documents == document else { return }
            _ = await tab.run(PageTools.endTranslation)
        }
    }

    func translate(with session: TranslationSession, request: UUID) async {
        await translate(request: request) { texts, stillCurrent in
            var answers: [[String]] = []
            for try await answer in session.translate(batch: texts.map({
                TranslationSession.Request(sourceText: $0[1], clientIdentifier: $0[0])
            })) {
                guard stillCurrent() else { break }
                answers.append([answer.clientIdentifier ?? "", answer.targetText])
            }
            return answers
        }
    }

    #if DEBUG && targetEnvironment(simulator)
    /// The system translator refuses to run in Simulator. UI tests set this to mark each text instead.
    nonisolated static let simulatedTranslationKey = "xenon.translation.simulated"

    func simulateTranslation(request: UUID) async {
        await translate(request: request) { texts, _ in texts.map { [$0[0], "Traduit : " + $0[1]] } }
    }
    #endif

    /// Shows the page's text translated, a batch at a time, and goes on to what the page adds, until cancelled.
    /// `answers` turns `[id, text]` pairs into translated pairs and may stop early once `stillCurrent` is false.
    private func translate(request: UUID,
                           answers: ([[String]], @MainActor () -> Bool) async throws -> [[String]]) async {
        guard let tab, let webView = tab.loadedWebView else { return }
        let document = tab.documents
        func stillCurrent() -> Bool {
            translation.request == request && tab.documents == document && !Task.isCancelled
        }
        await translationCleanup?.value
        do {
            while stillCurrent() {
                let texts = await tab.run(PageTools.textsToTranslate) as? [[String]] ?? []
                guard stillCurrent() else { return }
                if texts.isEmpty {
                    if case .translating = translation { throw TranslationError.nothingToTranslate }
                    try await Task.sleep(for: .seconds(1))
                    continue
                }
                let translated = try await answers(texts, stillCurrent)
                guard stillCurrent() else { return }
                let applied = try await webView.callAsyncJavaScript(
                    "return " + PageTools.putTranslations, arguments: ["answers": translated], contentWorld: .defaultClient) as? Int
                guard stillCurrent() else { return }
                // The page may have replaced every text meanwhile. The next batch takes its new ones.
                if applied ?? 0 > 0, case .translating = translation { translation = .translated(request, showsNotice: true) }
            }
        } catch {
            guard stillCurrent() else { return }
            let cancelled = error is CancellationError || (error as? CocoaError)?.code == .userCancelled
            if #available(iOS 26.0, *), TranslationError.alreadyCancelled ~= error {
                translation = .original
            } else {
                translation = cancelled ? .original : .failed(request)
            }
            restoreOriginalText()
        }
    }
}
