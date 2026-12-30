import WebKit

/// Loads one in-memory document for a tab. The document runs no scripts of its own and goes nowhere by itself.
@MainActor
class InertPage: NSObject, WKNavigationDelegate {
    weak var tab: BrowserTab?
    private var pending: CheckedContinuation<Bool, Never>?
    private var started = false

    init(tab: BrowserTab) { self.tab = tab }

    /// A view with the cookies and blocking rules of the page it stands in for.
    static func view(for source: WKWebView, in tab: BrowserTab) -> TabWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = source.configuration.websiteDataStore
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        tab.installContentRules(on: configuration.userContentController, for: tab.displayedPage)
        return TabWebView(frame: source.bounds, configuration: configuration)
    }

    func load(in view: WKWebView, _ start: () -> WKNavigation?) async -> Bool {
        view.navigationDelegate = self
        return await withCheckedContinuation { continuation in
            pending = continuation
            if start() == nil { finish(false) }
        }
    }

    func finish(_ loaded: Bool) {
        pending?.resume(returning: loaded)
        pending = nil
    }

    /// Where a link in the loaded document leads.
    func follow(_ action: WKNavigationAction, in view: WKWebView) {}

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finish(true) }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { finish(false) }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        finish(false)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { finish(false) }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        if !started, action.targetFrame?.isMainFrame == true {
            started = true
            return .allow
        }
        follow(action, in: webView)
        return .cancel
    }
}
