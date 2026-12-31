import UIKit
import WebKit
import XenonCore

/// The print panel a page opens itself, for example with a Print button on a receipt. WebKit sends the page
/// `beforeprint` and `afterprint` when it draws the page for the panel. It draws only whole pages, so a frame that
/// asks is printed from a copy, and `PrintedFrame.js` sends both to the frame.
@MainActor
final class TabPrintController: TabController {
    private enum Phase { case ready, preparing, open, resting }
    enum Source { case page, frame(WKFrameInfo) }
    /// The page object keeps the copy from going elsewhere.
    private typealias Copy = (view: WKWebView, page: InertPage)
    private var phase = Phase.ready
    /// Copies a frame before its panel opens.
    private var copying: Task<Void, Never>?
    /// The page asked before it had loaded, for itself or for a frame.
    private var waiting: Source?
    /// The page asked again while its last panel was open or had just closed.
    private var refused = false
    /// A receipt's window often closes itself as soon as it has asked, which would take the panel with it.
    private var closing: WKWebView?

    func pageReplaced() {
        waiting = nil
        closing = nil
        guard phase == .preparing else { return }
        copying?.cancel()
        copying = nil
        phase = .ready
    }

    func pageFinished() {
        if let waiting { ask(for: waiting) }
    }

    /// Whether the window stays until its print panel closes.
    func holds(closing view: WKWebView) -> Bool {
        guard waiting != nil && view.isLoading || phase == .preparing || phase == .open else { return false }
        closing = view
        return true
    }

    fileprivate func ask(for source: Source) {
        guard phase == .ready else { refused = true; return }
        guard let tab, let view = tab.loadedWebView else { return }
        guard tab.finished || !view.isLoading else {
            waiting = waiting ?? source
            return
        }
        waiting = nil
        phase = .preparing
        // A page can write into a window it opens and print it at once, before the window's tab is on screen.
        if case .page = source, view.window == nil, tab.isDisplayedInWindow(), !tab.isPrivateLocked(), canPrint(view, in: tab) {
            return open(view, in: tab, onceShown: tab.documents)
        }
        guard case .frame(let frame) = source, canPrint(view, in: tab) else { return open(view, in: tab) }
        copying = Task {
            let copy = await copy(of: frame, in: view, of: tab)
            guard !Task.isCancelled else { return }
            copying = nil
            if let copy { open(view, in: tab, printing: copy) } else { giveUp() }
        }
    }

    /// The answer never comes for a tab that closes first, so nothing here keeps its view.
    private func open(_ view: WKWebView, in tab: BrowserTab, onceShown document: Int) {
        view.callAsyncJavaScript("await " + PageScripts.app.call("ShownPage"), in: nil, in: .defaultClient) {
            [weak self, weak view, weak tab] _ in
            guard let self, let view, let tab, tab.documents == document, phase == .preparing else { return }
            open(view, in: tab)
        }
    }

    private func open(_ view: WKWebView, in tab: BrowserTab, printing copy: Copy? = nil) {
        phase = .open
        // The panel draws the copy again for each change of paper, so the copy lives until it closes.
        if !canPrint(view, in: tab) || !tab.printPage(copy?.view, closed: { [weak self] in
            withExtendedLifetime(copy) { self?.closed() }
        }) { giveUp() }
    }

    private func giveUp() {
        phase = .ready
        closeWindow()
    }

    private func copy(of frame: WKFrameInfo, in view: WKWebView, of tab: BrowserTab) async -> Copy? {
        guard let printed = try? await view.callAsyncJavaScript("return " + PageScripts.app.call("PrintedFrame"),
                                                             in: frame, contentWorld: .defaultClient) as? [String: Any],
              !Task.isCancelled, let origin = URL(string: frame.securityOrigin.serialized) else { return nil }
        let copy = (view: InertPage.view(for: view, in: tab) as WKWebView, page: InertPage(tab: tab))
        // A picture that never arrives is left out.
        let limit = Task {
            try await tab.clock.sleep(for: .seconds(10))
            copy.page.finish(true)
        }
        defer { limit.cancel() }
        let loaded = await copy.page.load(in: copy.view) {
            if let pdf = (printed["pdf"] as? String).flatMap({ Data(base64Encoded: $0) }) {
                return copy.view.load(pdf, mimeType: "application/pdf", characterEncodingName: "", baseURL: origin)
            }
            return copy.view.loadHTMLString(printed["html"] as? String ?? "", baseURL: origin)
        }
        guard loaded else { return nil }
        if let answers = printed["answers"] {
            _ = try? await copy.view.callAsyncJavaScript("""
                document.querySelectorAll('input').forEach((field, index) => { if (answers[index] != null) field.value = answers[index]; })
                """, arguments: ["answers": answers], contentWorld: .defaultClient)
        }
        return copy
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
        tab.pagePrint.ask(for: message.frameInfo.isMainFrame ? .page : .frame(message.frameInfo))
    }

    private func isSameSite(_ frame: WKFrameInfo, as page: URL?) -> Bool {
        guard let page, let origin = URL(string: frame.securityOrigin.serialized) else { return false }
        return PublicSuffixList.sameSite(origin, page)
    }
}
