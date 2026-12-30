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
    /// The language the page is shown in while it is translated.
    var translatedInto: Locale.Language? { isTranslated ? target : nil }
    private var target: Locale.Language?
    private(set) var translationCleanup: Task<Void, Never>?

    private var updates: AsyncStream<Void>.Continuation?
    private var needsRestore = false

    var canTranslate: Bool {
        guard let tab else { return false }
        return tab.isDisplayedInWindow() && !tab.isSceneBackgrounded() && !tab.isPrivateLocked()
            && (tab.loadedWebView?.window?.windowScene?.activationState ?? .foregroundActive) == .foregroundActive
    }

    /// Use the same isolated world as the translator. Never accept a subframe's request.
    final class Observer: NSObject, WKScriptMessageHandler {
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.frameInfo.isMainFrame, let view = message.webView,
                  let tab = view.uiDelegate as? BrowserTab, tab.loadedWebView === view,
                  tab.translator.canTranslate else { return }
            tab.translator.updates?.yield(())
        }
    }

    /// What the system can translate into, off the main actor. Ask again each time: soon after the device starts,
    /// iOS lists fewer than half of its languages.
    nonisolated static func supportedLanguages() async -> [Locale.Language] {
        await LanguageAvailability().supportedLanguages
    }

    nonisolated static func translationTarget(_ stored: String) async -> Locale.Language {
        .translationTarget(stored, supported: stored.isEmpty ? await supportedLanguages() : [])
    }

    /// Another document replaced the one being translated.
    func pageReplaced() {
        translation = .original
        updates?.finish()
        needsRestore = false
        cancelCleanup()
    }

    deinit { translationCleanup?.cancel() }

    func cancelCleanup() {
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
        updates?.finish()
        needsRestore = true
        resumeCleanup()
    }

    func resumeCleanup() {
        guard needsRestore, canTranslate else { return }
        translationCleanup?.cancel()
        translationCleanup = Task { [weak self] in
            await PageScripts.load()
            guard !Task.isCancelled, let self, needsRestore, canTranslate else { return }
            needsRestore = false
            _ = try? await tab?.displayedWebView?.evaluateJavaScript(PageTools.endTranslation, contentWorld: .defaultClient)
        }
    }

    func translate(with session: TranslationSession, request: UUID) async {
        await translate(request: request, into: session.targetLanguage) { texts, stillCurrent in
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

    func simulateTranslation(request: UUID, into language: Locale.Language? = nil) async {
        await translate(request: request, into: language) { texts, _ in texts.map { [$0[0], "Traduit : " + $0[1]] } }
    }
    #endif

    /// Shows the page's text translated, a batch at a time, and goes on to what the page adds, until cancelled.
    /// `answers` turns `[id, text]` pairs into translated pairs and may stop early once `stillCurrent` is false.
    private func translate(request: UUID, into language: Locale.Language?,
                           answers: ([[String]], @MainActor () -> Bool) async throws -> [[String]]) async {
        guard let tab, let webView = tab.displayedWebView else { return }
        let document = tab.documents
        func stillCurrent() -> Bool {
            translation.request == request && tab.documents == document && tab.displayedWebView === webView
                && !Task.isCancelled && canTranslate
        }
        guard stillCurrent() else { return }
        let (changes, sender) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        updates?.finish()
        updates = sender
        defer { sender.finish() }
        var iterator = changes.makeAsyncIterator()
        resumeCleanup()
        await translationCleanup?.value
        await PageScripts.load()
        do {
            while stillCurrent() {
                let texts = (try? await webView.evaluateJavaScript(PageTools.textsToTranslate,
                                                                   contentWorld: .defaultClient)) as? [[String]] ?? []
                guard stillCurrent() else { return }
                if texts.isEmpty {
                    if case .translating = translation { throw TranslationError.nothingToTranslate }
                    guard await iterator.next() != nil else { return }
                    continue
                }
                let translated = try await answers(texts, stillCurrent)
                guard stillCurrent() else { return }
                let applied = try await webView.callAsyncJavaScript(
                    "return " + PageTools.putTranslations, arguments: ["answers": translated], contentWorld: .defaultClient) as? Int
                guard stillCurrent() else { return }
                // The page may have replaced every text meanwhile. The next batch takes its new ones.
                if applied ?? 0 > 0, case .translating = translation {
                    target = language
                    translation = .translated(request, showsNotice: true)
                }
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
