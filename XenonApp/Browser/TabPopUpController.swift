import Combine
import Foundation
import WebKit
import XenonCore

extension WKNavigationAction {
    /// WebKit can omit the source frame for loads initiated by the browser.
    var isMainFrameLink: Bool {
        navigationType == .linkActivated && !shouldPerformDownload &&
            (sourceFrame as WKFrameInfo?)?.isMainFrame == true && targetFrame?.isMainFrame != false
    }
}

/// The windows a tab's page opens, and the offer to open one that was blocked.
@MainActor
final class TabPopUpController: TabController {
    /// A page can keep trying indefinitely. Count attempts but bound the addresses retained in memory.
    struct BlockedPopUps {
        var recent: [(id: UUID, url: URL)] = []
        var count = 0
        var noticeID: UUID?

        mutating func record(_ url: URL, announce: Bool) {
            let id = UUID()
            count += 1
            recent.insert((id, url), at: 0)
            if recent.count > 50 { recent.removeLast() }
            // Keep the existing expiry task and swipe gesture during a burst.
            if announce && noticeID == nil { noticeID = id }
        }
    }
    @Published private(set) var blockedPopUps = BlockedPopUps()
    // A back/forward cache restore can commit without a response. Only remember permission
    // for the lifetime of that history item, never for a URL or across tabs.
    private let recoverablePages = NSHashTable<WKBackForwardListItem>.weakObjects()
    private var pendingPopUpRecovery: (navigation: WKNavigation, url: URL, allowed: Bool)?
    private var inheritsPopUpRestrictions = false
    private var allowsPopUpRecovery = false

    func clearPopUps() {
        if blockedPopUps.count > 0 { blockedPopUps = BlockedPopUps() }
    }

    var popUpBannerOverride: Bool? {
        guard let tab else { return nil }
        return tab.siteSettings(tab.url).popUpBanners
    }

    var allowsPopUpBanners: Bool {
        popUpBannerOverride ?? tab.map { NoticeKind.popUps.enabled(in: $0.defaults) } ?? false
    }

    func refreshPopUpBanner() {
        if blockedPopUps.noticeID != nil, !allowsPopUpBanners { blockedPopUps.noticeID = nil }
    }

    // MARK: Recovery

    func navigationBegan() { pendingPopUpRecovery = nil }

    /// Remembers what a page's response allows until WebKit commits that page.
    func note(_ response: URLResponse, at url: URL, for navigation: WKNavigation) {
        pendingPopUpRecovery = (navigation, url, Self.allowsRecovery(from: response))
    }

    func pageCommitted(_ navigation: WKNavigation?, in webView: WKWebView) {
        let item = webView.backForwardList.currentItem
        if let response = pendingPopUpRecovery, response.navigation === navigation {
            // Older WebKit lacks a response navigation ID. Match the final destination too,
            // ignoring fragments, which aren't sent to the server.
            let matches = response.url.absoluteString.prefix { $0 != "#" } == webView.url?.absoluteString.prefix { $0 != "#" }
            allowsPopUpRecovery = matches && response.allowed && !inheritsPopUpRestrictions
            if let item {
                if allowsPopUpRecovery { recoverablePages.add(item) } else { recoverablePages.remove(item) }
            }
        } else {
            allowsPopUpRecovery = recoverablePages.contains(item)
        }
        pendingPopUpRecovery = nil
    }

    // Recovery loads a fresh tab without an opener. Every enforced CSP must allow
    // both opening a window and dropping the sandbox it would otherwise inherit.
    private static func allowsRecovery(from response: URLResponse) -> Bool {
        guard let http = response as? HTTPURLResponse else { return false }
        guard let policies = http.value(forHTTPHeaderField: "Content-Security-Policy") else { return true }
        for policy in policies.lowercased().split(separator: ",") {
            for directive in policy.split(separator: ";") {
                let tokens = directive.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r" || $0 == "\u{c}" })
                guard tokens.first == "sandbox" else { continue }
                guard tokens.contains("allow-popups"), tokens.contains("allow-popups-to-escape-sandbox") else { return false }
                break // The first occurrence of a directive wins within a policy.
            }
        }
        return true
    }

    // MARK: Windows

    @discardableResult
    func dismissPopUp(_ id: UUID) -> Bool {
        guard blockedPopUps.noticeID == id else { return false }
        blockedPopUps.noticeID = nil
        return true
    }

    func openPopUp(_ id: UUID, fromNotice: Bool = false) async -> Bool {
        guard let tab, let view = tab.loadedWebView,
              tab.isDisplayedInWindow(), !tab.isPrivateLocked(), !tab.isSceneBackgrounded() else { return false }
        if fromNotice {
            guard dismissPopUp(id) else { return false }
            if blockedPopUps.count > 1 {
                tab.controls = .shown
                tab.connectionPath = [.blockedPopUps]
                tab.showsConnection = true
                return true
            }
        }
        guard let pending = blockedPopUps.recent.first(where: { $0.id == id }) else { return false }
        let destination = tab.cleanLink(pending.url)
        let document = tab.documents
        let source = view.url
        var prompt: LinkPrompt?
        if BrowserTab.changesHost(destination, from: source) {
            let result = await tab.route(destination)
            if result.handed { return true }
            prompt = result.prompt
        }
        guard tab.documents == document, tab.committed, view === tab.loadedWebView, view.url == source,
              tab.isDisplayedInWindow(), !tab.isPrivateLocked(), !tab.isSceneBackgrounded(),
              // A lock that came and went while the app answered took the offer with it.
              blockedPopUps.recent.contains(where: { $0.id == id }),
              let child = tab.host?.openWindow(view.configuration, url: destination, prompt: prompt, from: tab),
              let opened = child.uiDelegate as? BrowserTab
        else { return false }
        // Unlike a live WebKit window, this request was cancelled before a child existed.
        opened.load(destination, routed: true)
        return true
    }

    func openWindow(_ configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction,
                    from webView: WKWebView) -> WKWebView? {
        guard let tab, navigationAction.targetFrame == nil, let url = navigationAction.request.url,
              !BrowserTab.blocksNavigation(to: url) else { return nil }
        let mainFrame = (navigationAction.sourceFrame as WKFrameInfo?)?.isMainFrame == true
        // The child's navigation delegate unwraps a Safari link and cleans the web address.
        guard BrowserTab.canDisplay(url) || (mainFrame && LinkRules.webAddress(leavingForSafari: url) != nil) else {
            // A new window has no page on which to ask. Keep the decision with its opener.
            guard mainFrame else { return nil }
            let tapped = navigationAction.isMainFrameLink
            let departure = tab.departures
            Task { [weak tab, weak webView] in
                guard let tab, let webView else { return }
                @MainActor func current() -> Bool {
                    departure == tab.departures && webView === tab.loadedWebView &&
                        tab.isDisplayedInWindow() && !tab.isPrivateLocked()
                }
                guard current() else { return }
                let result = await tab.route(url, allowOpening: tapped)
                if current() { tab.linkPrompt = result.prompt }
            }
            return nil
        }
        var prompt: LinkPrompt?
        let destination = tab.linkDestination(for: navigationAction, url: url)
        if navigationAction.isMainFrameLink, url.isHTTPOrHTTPS, BrowserTab.changesHost(url, from: webView.url),
           case .ask(let question) = tab.linkVerdict(destination) { prompt = question }
        // WebKit carries an opener's sandbox into the auxiliary window across navigations.
        // A subframe can add restrictions we cannot establish from the main response.
        let restricted = webView !== tab.loadedWebView || !tab.committed || !allowsPopUpRecovery || !mainFrame
        let child = tab.host?.openWindow(configuration, url: url, prompt: prompt, from: tab)
        let opened = child?.uiDelegate as? BrowserTab
        opened?.popUps.inheritsPopUpRestrictions = restricted
        // Only a tapped link lets Back close the new tab and return here; window.open never does.
        if navigationAction.navigationType == .linkActivated { opened?.linkSourceID = tab.id }
        return child
    }

    fileprivate func noteBlocked(_ url: URL) {
        guard let tab, tab.committed, allowsPopUpRecovery, !tab.isPrivateLocked() else { return }
        blockedPopUps.record(url, announce: allowsPopUpBanners && !tab.showsConnection)
        tab.count(.tally(.popUpsBlocked))
    }
}

/// The controller retains its handler. Resolve the tab through the reporting view's weak delegate.
@MainActor
final class PopUpObserver: NSObject, WKScriptMessageHandler {
    // A blocked open never reaches createWebViewWith. Observe WebKit's result, leaving its
    // WindowProxy, target resolution and user activation alone. A tapped noopener also returns null.
    static func install(on controller: WKUserContentController) {
        // Only this controller's two document-start scripts know the bootstrap name.
        // The client generates fresh reporting credentials on every document load.
        let channel = "'\(UUID().uuidString)'"
        let page = PageScripts.app.call("BlockedPopUps", channel)
        let client = PageScripts.app.call("BlockedPopUps", channel, "webkit.messageHandlers.xenonBlockedPopUp")
        controller.addUserScript(WKUserScript(source: page, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page))
        controller.addUserScript(WKUserScript(source: client, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .defaultClient))
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        // A frame may have been denied by its sandbox. Even a direct message from it
        // must not offer to reopen the destination outside that sandbox.
        guard message.frameInfo.isMainFrame, let view = message.webView,
              let tab = view.uiDelegate as? BrowserTab, view === tab.loadedWebView,
              let address = message.body as? String, address.utf8.count <= 16_384,
              let url = URL(string: address), BrowserEntry.web(url) else { return }
        tab.popUps.noteBlocked(url)
    }
}
