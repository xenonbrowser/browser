import UIKit
import WebKit
import XenonCore

/// The print panel a page opens itself, for example with a Print button on a receipt. WebKit sends the page
/// `beforeprint` and `afterprint` when it draws the page for the panel.
@MainActor
final class TabPrintController: TabController {
    private enum Phase { case ready, open, resting }
    private var phase = Phase.ready
    /// The page asked before it had loaded.
    private var waiting = false
    /// The page asked again while its last panel was open or had just closed.
    private var refused = false
    /// A receipt's window often closes itself as soon as it has asked, which would take the panel with it.
    private var closing: WKWebView?

    func pageReplaced() {
        waiting = false
        closing = nil
    }

    func pageFinished() {
        if waiting { ask() }
    }

    /// Whether the window stays until its print panel closes.
    func holds(closing view: WKWebView) -> Bool {
        guard waiting && view.isLoading || phase == .open else { return false }
        closing = view
        return true
    }

    fileprivate func ask() {
        guard phase == .ready else { refused = true; return }
        guard let tab, let view = tab.loadedWebView else { return }
        waiting = !tab.finished && view.isLoading
        guard !waiting else { return }
        phase = .open
        if !canPrint(view, in: tab) || !tab.printPage(closed: { [weak self] in self?.closed() }) {
            phase = .ready
            closeWindow()
        }
    }

    /// Nobody chose this in Xenon's own controls, so it opens over no sheet and replaces no other print panel.
    private func canPrint(_ view: WKWebView, in tab: BrowserTab) -> Bool {
        view === tab.displayedWebView && !tab.isSceneBackgrounded()
            && view.window?.rootViewController?.presentedViewController == nil
            && UIPrintInteractionController.shared.printFormatter == nil
    }

    private func closed() {
        guard phase == .open else { return }
        phase = .resting
        closeWindow()
        Task {
            // A page that keeps asking gets no other panel until it stops, so it cannot trap the person.
            repeat {
                refused = false
                try? await tab?.clock.sleep(for: .seconds(1))
            } while refused
            phase = .ready
        }
    }

    private func closeWindow() {
        guard let view = closing else { return }
        closing = nil
        tab?.webViewDidClose(view)
    }
}

/// The controller retains its handler. Resolve the tab through the asking view's weak delegate.
@MainActor
final class PrintObserver: NSObject, WKScriptMessageHandler {
    /// WebKit reports `window.print` only through a private API. The page's replacement can say that it was
    /// called and nothing else.
    static func install(on controller: WKUserContentController) {
        let channel = "'\(UUID().uuidString)'"
        let page = PageScripts.app.call("PagePrint", channel)
        let client = PageScripts.app.call("PagePrint", channel, "webkit.messageHandlers.xenonPrint")
        controller.addUserScript(WKUserScript(source: page, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page))
        controller.addUserScript(WKUserScript(source: client, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .defaultClient))
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let view = message.webView, let tab = view.uiDelegate as? BrowserTab, view === tab.loadedWebView,
              message.frameInfo.isMainFrame || isSameSite(message.frameInfo, as: view.url) else { return }
        tab.pagePrint.ask()
    }

    private func isSameSite(_ frame: WKFrameInfo, as page: URL?) -> Bool {
        guard let page, let origin = URL(string: frame.securityOrigin.serialized) else { return false }
        return PublicSuffixList.sameSite(origin, page)
    }
}
