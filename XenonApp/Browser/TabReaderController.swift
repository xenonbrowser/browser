import Combine
import UIKit
import WebKit
import XenonCore

/// The Reader view of a tab's page.
@MainActor
final class TabReaderController: TabController {
    private(set) var webView: WKWebView?
    private var speech: String?
    private var navigation: ReaderNavigation?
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

    static let readerSource = Task.detached { () -> String? in
        guard let resources = Bundle.main.resourceURL else { return nil }
        return try? PageTools.readerSource(in: resources)
    }

    private func closeReader() {
        navigation?.finish(false)
        navigation = nil
        webView?.stopLoading()
        webView = nil
        speech = nil
        isReader = false
    }

    func pageReplaced() {
        closeReader()
        readerUnavailable = false
        changingReader = false
        manuallyChangedReader = false
    }

    func articleText() async -> String? {
        guard let tab else { return nil }
        guard !tab.isPrivateLocked(), tab.isDisplayedInWindow() else { return nil }
        let revision = tab.documents
        let result: String?
        if let speech {
            // Kept from before any translation, which only the Reader view shows.
            guard tab.translator.isTranslated, let webView else { return speech }
            result = try? await webView.evaluateJavaScript(PageTools.shownArticleText, contentWorld: .defaultClient) as? String
        } else {
            result = await tab.run(PageTools.articleText) as? String
        }
        guard revision == tab.documents, !tab.isPrivateLocked(), tab.isDisplayedInWindow() else { return nil }
        return result
    }

    var usesAutomaticReader: Bool {
        guard let tab else { return false }
        return tab.siteSettings(tab.url).reader == true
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

    deinit { fontLookup?.cancel() }

    func cancelFontLookup() {
        if fontLookup != nil { resetReaderFont() }
    }

    func resetReaderFont() {
        fontLookup?.cancel()
        fontLookup = nil
        fontChanges = nil
        requestedFamily = nil
        if readerFamily != nil { readerFamily = nil }
    }

    func refreshReaderAppearance() {
        guard isReader, let tab, !tab.isPrivateLocked(), let view = webView else { return }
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
                    fontLookup = nil
                    readerFamily = family
                    refreshReaderAppearance()
                }
            }
        }
        let zoom = PageScripts.app.call("PageZoom", "\(tab.effectiveZoom)")
        view.callAsyncJavaScript(zoom + ";\n" + PageTools.readerAppearance,
                                 arguments: ["appearance": readerAppearance(of: tab, in: view)],
                                 in: nil, in: .defaultClient, completionHandler: nil)
    }

    func toggleReader(automatically: Bool = false, haptics: BrowserHaptics? = nil) {
        guard !changingReader, let tab, !tab.isPrivateLocked(), let view = tab.loadedWebView else { return }
        if automatically {
            guard !isReader, !manuallyChangedReader, usesAutomaticReader else { return }
        } else {
            manuallyChangedReader = true
        }
        readerUnavailable = false
        let document = tab.documents
        let departure = tab.departures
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
            if wasReading {
                closeReader()
            } else {
                await openReader(in: tab, from: view, automatically: automatically, address: address,
                                 document: document, departure: departure)
            }
            guard document == tab.documents else { return }
            changingReader = false
            readerUnavailable = !automatically && !wasReading && !isReader && departure == tab.departures && !tab.isPrivateLocked()
            if isReader != wasReading, !tab.isPrivateLocked(), tab.isDisplayedInWindow() { haptics?.play(.tap) }
            if resumesTranslation && translator.translation.request == nil { translator.toggleTranslation() }
        }
    }

    private func openReader(in tab: BrowserTab, from source: WKWebView, automatically: Bool, address: String,
                            document: Int, departure: Int) async {
        func current() -> Bool {
            document == tab.documents && departure == tab.departures && !tab.isPrivateLocked()
        }
        guard current(), let article = try? await source.callAsyncJavaScript(
            "return " + PageTools.reader, arguments: ["automatic": automatically, "address": address],
            contentWorld: .defaultClient) as? [String: String], let html = article["html"], current() else { return }

        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = source.configuration.websiteDataStore
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        tab.installContentRules(on: configuration.userContentController, for: tab.displayedPage)
        let reader = TabWebView(frame: source.bounds, configuration: configuration)
        reader.isFindInteractionEnabled = true
        let delegate = ReaderNavigation(tab: tab)
        navigation = delegate
        guard await delegate.load(html, in: reader), current() else {
            if navigation === delegate { navigation = nil }
            return
        }
        webView = reader
        speech = article["speech"]
        isReader = true
        tab.count(.tally(.articles))
    }

    /// Reader accepts just its in-memory document. The tab owns every subsequent navigation.
    private final class ReaderNavigation: NSObject, WKNavigationDelegate {
        weak var tab: BrowserTab?
        private var pending: CheckedContinuation<Bool, Never>?

        init(tab: BrowserTab) { self.tab = tab }

        func load(_ html: String, in view: WKWebView) async -> Bool {
            view.navigationDelegate = self
            return await withCheckedContinuation { continuation in
                pending = continuation
                if view.loadHTMLString(html, baseURL: nil) == nil { finish(false) }
            }
        }

        func finish(_ loaded: Bool) {
            pending?.resume(returning: loaded)
            pending = nil
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finish(true) }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { finish(false) }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            finish(false)
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            finish(false)
            guard let tab, tab.reader.webView === webView else { return }
            tab.translator.pageReplaced()
            tab.reader.closeReader()
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            if pending != nil, action.request.url?.absoluteString == "about:blank" { return .allow }
            guard let tab, tab.reader.webView === webView, !tab.isPrivateLocked(), tab.isDisplayedInWindow(),
                  action.navigationType == .linkActivated, action.targetFrame?.isMainFrame == true,
                  let url = action.request.url, BrowserEntry.web(url) else { return .cancel }
            tab.load(url)
            return .cancel
        }
    }
}
