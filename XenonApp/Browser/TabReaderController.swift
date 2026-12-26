import Combine
import UIKit
import WebKit
import XenonCore

/// The Reader view of a tab's page.
@MainActor
final class TabReaderController: TabController {
    @Published private(set) var isReader = false {
        didSet {
            guard oldValue != isReader else { return }
            if isReader {
                refreshReaderAppearance()
            } else {
                resetReaderFont()
            }
        }
    }
    @Published private(set) var readerFamily: String?
    private var requestedFamily: String?
    private var fontChanges: AnyCancellable?
    private var fontLookup: Task<Void, Never>?
    @Published var readerUnavailable = false { didSet { if readerUnavailable { readerFailure = UUID() } } }
    /// One failed attempt, so the notice for the next one counts as new.
    private(set) var readerFailure = UUID()
    private(set) var changingReader = false
    private var manuallyChangedReader = false
    @Published private var privateReaderSites: Set<String> = []

    static let readerSource = Task.detached { () -> String? in
        guard let resources = Bundle.main.resourceURL else { return nil }
        return try? PageTools.readerSource(in: resources)
    }

    /// Another document replaced the one Reader was shown for.
    func pageReplaced() {
        isReader = false
        readerUnavailable = false
        changingReader = false
        manuallyChangedReader = false
    }

    func articleText() async -> String? {
        guard let tab else { return nil }
        let revision = tab.documents
        let result = await tab.run(PageTools.articleText) as? String
        guard revision == tab.documents, !tab.isPrivateLocked(), tab.isDisplayedInWindow() else { return nil }
        return result
    }

    var usesAutomaticReader: Bool {
        guard let tab, let host = DomainName.normalize(tab.url?.host) else { return false }
        return tab.isPrivate ? privateReaderSites.contains(host) : tab.siteSettings(tab.url).reader == true
    }

    func setPrivateReader(_ enabled: Bool) {
        guard let tab, tab.isPrivate, let host = DomainName.normalize(tab.url?.host) else { return }
        if enabled { privateReaderSites.insert(host) } else { privateReaderSites.remove(host) }
    }

    var readerInsets = UIEdgeInsets.zero {
        didSet { if readerInsets != oldValue { refreshReaderAppearance() } }
    }

    private func readerAppearance(of tab: BrowserTab, in view: WKWebView) -> [String: Any] {
        var values = ReaderAppearance.preferences(tab.defaults, traits: view.traitCollection, family: readerFamily)
        let zoom = max(0.1, tab.effectiveZoom)
        values["left"] = readerInsets.left / zoom
        values["right"] = readerInsets.right / zoom
        values["topInset"] = readerInsets.top / zoom
        return values
    }

    func resetReaderFont() {
        fontLookup?.cancel()
        fontLookup = nil
        fontChanges = nil
        requestedFamily = nil
        if readerFamily != nil { readerFamily = nil }
    }

    func refreshReaderAppearance() {
        guard isReader, let tab, !tab.isPrivateLocked(), let view = tab.loadedWebView else { return }
        let family = ReaderAppearance.installedFamily(in: tab.defaults)
        if family != requestedFamily {
            resetReaderFont()
            if let family {
                requestedFamily = family
                fontChanges = NotificationCenter.default.publisher(
                    for: Notification.Name(kCTFontManagerRegisteredFontsChangedNotification as String))
                    .receive(on: DispatchQueue.main)
                    .sink { [weak self] _ in
                        self?.resetReaderFont()
                        self?.refreshReaderAppearance()
                    }
                // Show the article immediately. Never join a font lookup on the presentation path.
                fontLookup = Task { [weak self] in
                    guard await InstalledFontPicker.available(family), !Task.isCancelled,
                          let self, isReader, self.tab?.isPrivateLocked() == false else { return }
                    readerFamily = family
                    refreshReaderAppearance()
                }
            }
        }
        view.callAsyncJavaScript("globalThis.__xenonReader?.apply(appearance)",
                                 arguments: ["appearance": readerAppearance(of: tab, in: view)],
                                 in: nil, in: .defaultClient, completionHandler: nil)
    }

    func toggleReader(automatically: Bool = false, haptics: BrowserHaptics? = nil) {
        guard !changingReader, let tab, let view = tab.loadedWebView else { return }
        if automatically {
            guard !isReader, !manuallyChangedReader, usesAutomaticReader, !tab.isPrivateLocked() else { return }
        } else {
            manuallyChangedReader = true
        }
        readerUnavailable = false
        let document = tab.documents
        let address = view.url?.absoluteString ?? ""
        let wasReading = isReader
        let translator = tab.translator
        let resumesTranslation = translator.translation.request != nil
        // Reader copies the page’s own words. Restart translation on the resulting page body.
        if resumesTranslation { translator.toggleTranslation() }
        changingReader = true
        Task {
            await translator.translationCleanup?.value
            await PageScripts.load()
            guard document == tab.documents else { return }
            let reads = try? await view.callAsyncJavaScript(
                "return " + PageTools.reader,
                arguments: ["automatic": automatically, "address": address,
                            "appearance": readerAppearance(of: tab, in: view)],
                contentWorld: .defaultClient) as? Bool
            guard document == tab.documents else { return }
            changingReader = false
            if let reads { isReader = reads }
            readerUnavailable = !automatically && (reads == nil || (!wasReading && !isReader))
            if isReader != wasReading, !tab.isPrivateLocked(), tab.isDisplayedInWindow() { haptics?.play(.tap) }
            if resumesTranslation && translator.translation.request == nil { translator.toggleTranslation() }
        }
    }
}
