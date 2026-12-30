import UIKit
import WebKit
import XenonCore

extension WKSecurityOrigin {
    var serialized: String { Self.serialize(self.protocol, host, port) }

    static func serialize(_ scheme: String, _ host: String, _ port: Int) -> String {
        let implied = port == 0 || port == defaultPort(scheme)
        let name = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        return "\(scheme)://\(name)\(implied ? "" : ":\(port)")"
    }

    static func defaultPort(_ scheme: String?) -> Int { scheme == "https" ? 443 : 80 }
}

/// The questions a tab's page asks: sign-in, JavaScript panels and permissions.
@MainActor
final class TabPageDialogs: TabController {
    // A programmatic dismissal skips both actions and presentation delegate callbacks.
    // Observe the presentation container without subclassing or changing the alert.
    private final class PanelAnswer: UIView {
        weak var alert: UIAlertController?
        var completion: (([String]?) -> Void)?

        func finish(_ values: [String]?) {
            let reply = completion
            completion = nil
            reply?(values)
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window == nil else { return }
            // UIKit delivers the selected action at the end of the dismissal transition.
            DispatchQueue.main.async {
                if self.window == nil { self.finish(nil) }
            }
        }

        isolated deinit { finish(nil) }
    }

    private weak var answer: PanelAnswer?
    private var panel: UIAlertController? { answer?.alert }
    /// The page that heard a location answer its site's settings don't hold, until that page is replaced.
    private var unsavedLocationPage: WKNavigation?
    /// An allowed main-frame request, including a redirect that WebKit hasn't published yet.
    var mainFrameDestination: URL? {
        didSet {
            if mainFrameDestination != addressSignIn?.url { addressSignIn = nil }
        }
    }
    /// Only prefill the first prompt for the address entered in this tab. The person still confirms.
    var addressSignIn: (url: URL, credential: URLCredential)?

    /// Until now the committed page could not ask. Any question came from the page it replaces.
    func pageCommitted(_ navigation: WKNavigation?) {
        mainFrameDestination = nil
        if unsavedLocationPage === navigation { unsavedLocationPage = nil }
    }

    /// Whether the page on screen has a location answer its site's settings never held.
    var heardUnsavedLocation: Bool { unsavedLocationPage.map { $0 === tab?.currentNavigation } == true }

    func permission(in view: WKWebView, host: String) -> WKPermissionDecision {
        guard let tab, tab.loadedWebView === view, tab.isDisplayedInWindow(), !tab.isPrivateLocked(),
              !tab.isSceneBackgrounded(), !host.isEmpty else { return .deny }
        // Let WebKit own the origin-specific decision and changes to system consent. A private
        // tab's nonpersistent data store never consults or writes the regular permission store.
        return .prompt
    }

    /// WebKit forgets the answer to its own prompt with the page, so Xenon asks for a regular tab and keeps the choice
    /// in the site's settings. A private tab leaves the question to WebKit, and neither reads nor writes that choice.
    func locationPermission(in view: WKWebView, host: String) async -> WKPermissionDecision {
        let decision = permission(in: view, host: host)
        guard decision == .prompt, tab?.isPrivate == false else { return decision }
        unsavedLocationPage = tab?.currentNavigation
        // While another page loads, the one being left can still ask, and WebKit without
        // https://bugs.webkit.org/show_bug.cgi?id=306286 names the next page's site for it. Never answer that from a saved choice.
        guard tab?.committed == true else { return .prompt }
        let site = URL(string: "https://\(host)/")
        if let allowed = tab?.siteSettings(site).location { return allowed ? .grant : .deny }
        // WebKit can ask over a sheet that is already open. That answer lasts as long as the page.
        guard answer == nil, presenter(over: view) != nil else { return .prompt }
        let answer = await withCheckedContinuation { continuation in
            ask(view, title: "Allow “\(host)” to use your current location?",
                choices: [("Don’t Allow", .cancel, "deny"), ("Allow", .default, "allow")]) {
                continuation.resume(returning: $0?.first)
            }
        }
        // Leaving the page or locking it dismisses the question unanswered.
        guard let answer, let tab else { return .deny }
        unsavedLocationPage = nil
        tab.host?.rememberLocation(answer == "allow", for: site, in: tab)
        return answer == "allow" && permission(in: view, host: host) == .prompt ? .grant : .deny
    }

    /// Dismisses the page's modal only. A tab moving to another window keeps its document and blocked pop-ups.
    func cancelPanel() {
        panel?.dismiss(animated: false)
        answer?.finish(nil)
    }

    /// Ends a question still waiting for a closing sheet. One already on screen stays for the person's return.
    func cancelWaitingPanel() {
        guard let panel, panel.presentingViewController == nil else { return }
        answer?.finish(nil)
    }

    /// Dismisses the page's modal once its tab has left both panes. Panes swap tabs one at a time, so this looks after both.
    func cancelHiddenPanel() {
        guard panel != nil else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, tab?.isDisplayedInWindow() != true else { return }
            cancelPanel()
        }
    }

    private static let passwordMethods = [NSURLAuthenticationMethodHTTPBasic, NSURLAuthenticationMethodHTTPDigest,
                                          NSURLAuthenticationMethodNTLM]

    /// Asks for the name and password a server wants before it sends the page. Only the page's own server may ask, so a
    /// picture or frame from another one cannot borrow the prompt. WebKit keeps the answer in memory with the tab's store.
    func signIn(to challenge: URLAuthenticationChallenge, in webView: WKWebView,
                completionHandler: @escaping @MainActor (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        guard let tab, tab.loadedWebView === webView, Self.passwordMethods.contains(space.authenticationMethod),
              !space.isProxy() else { return completionHandler(.performDefaultHandling, nil) }
        // Never accept both origins. The previous page can still be in the view while the next one signs in.
        let destination = tab.allowedNavigation ? mainFrameDestination : nil
        let page = tab.committed ? webView.url ?? tab.url : destination ?? tab.url ?? webView.url
        guard let page, let scheme = page.scheme?.lowercased(), page.isHTTPOrHTTPS,
              scheme == space.protocol?.lowercased(), page.host?.lowercased() == space.host.lowercased(),
              (page.port ?? WKSecurityOrigin.defaultPort(scheme)) == space.port else {
            return completionHandler(.performDefaultHandling, nil)
        }
        let refused = challenge.previousFailureCount > 0
        let prefill = !refused && !tab.committed && addressSignIn?.url == destination &&
            tab.defaults.bool(forKey: ToolbarOptions.addressSignInKey) ? addressSignIn?.credential : nil
        addressSignIn = nil
        let message = [refused ? "The user name or password is incorrect." : nil,
                       scheme == "https" ? nil : "Your password will be sent without encryption."].compactMap(\.self)
        ask(webView, title: WKSecurityOrigin.serialize(scheme, space.host, space.port),
            message: message.isEmpty ? nil : message.joined(separator: " "),
            choices: [("Cancel", .cancel, nil), ("Sign In", .default, "")],
            fields: [
                {
                    $0.placeholder = "User Name"
                    $0.accessibilityLabel = "User Name"
                    $0.text = refused ? challenge.proposedCredential?.user : prefill?.user
                    $0.textContentType = .username
                    $0.autocapitalizationType = .none
                    $0.autocorrectionType = .no
                },
                {
                    $0.placeholder = "Password"
                    $0.accessibilityLabel = "Password"
                    $0.textContentType = .password
                    $0.isSecureTextEntry = true
                    $0.text = prefill?.password
                }
            ]) { typed in
            if let typed {
                completionHandler(.useCredential, URLCredential(user: typed[0], password: typed[1], persistence: .forSession))
            } else {
                // The server's own page appears. Default handling would send a refused password again, without end.
                completionHandler(refused ? .useCredential : .performDefaultHandling, nil)
            }
        }
    }

    func ask(_ view: WKWebView, frame: WKFrameInfo, message: String, cancel: Bool,
             input: String? = nil, completion: @escaping (String?) -> Void) {
        let origin = frame.securityOrigin
        let title = origin.host.isEmpty ? "This page" : origin.serialized
        ask(view, title: title, message: message, choices: (cancel ? [("Cancel", .cancel, nil)] : []) + [("OK", .default, "")],
            fields: input.map { text in [{ $0.text = text }] } ?? []) { completion($0?.first) }
    }

    /// The controller that can show a visible page's question now.
    private func presenter(over view: WKWebView) -> UIViewController? {
        guard let tab, tab.loadedWebView === view, tab.isDisplayedInWindow(), !tab.isPrivateLocked(), !tab.isSceneBackgrounded(),
              let presenter = view.window?.rootViewController, presenter.presentedViewController == nil else { return nil }
        return presenter
    }

    /// A sheet on its way out, such as the Library after it opened this page.
    private func closingSheet(over view: WKWebView) -> (any UIViewControllerTransitionCoordinator)? {
        guard let sheet = view.window?.rootViewController?.presentedViewController, sheet.isBeingDismissed else { return nil }
        return sheet.transitionCoordinator
    }

    /// Shows the panel now, or once a closing sheet has gone, unless the page's question ended meanwhile.
    private func show(_ alert: UIAlertController, over view: WKWebView) {
        if let presenter = presenter(over: view) {
            presenter.present(alert, animated: true) { [weak self, weak alert] in
                guard let alert, let answer = self?.answer, answer.alert === alert else { return }
                guard let container = alert.presentationController?.containerView, container.window != nil else {
                    answer.finish(nil)
                    return
                }
                container.addSubview(answer)
            }
        } else if let sheet = closingSheet(over: view) {
            sheet.animate(alongsideTransition: nil) { [weak self] _ in
                DispatchQueue.main.async {
                    guard let self, self.panel === alert else { return }
                    self.show(alert, over: view)
                }
            }
        } else {
            answer?.finish(nil)
        }
    }

    /// Answers with the chosen action's value, or the text typed in each field. `nil` when it goes unanswered.
    private func ask(_ view: WKWebView, title: String, message: String? = nil,
                     choices: [(title: String, style: UIAlertAction.Style, answer: String?)],
                     fields: [(UITextField) -> Void] = [], completion: @escaping ([String]?) -> Void) {
        guard answer == nil else { completion(nil); return }
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        let pending = PanelAnswer()
        pending.alert = alert
        pending.completion = { [weak self, weak pending] values in
            if self?.answer === pending { self?.answer = nil }
            completion(values)
        }
        for field in fields { alert.addTextField(configurationHandler: field) }
        for choice in choices {
            alert.addAction(UIAlertAction(title: choice.title, style: choice.style) { [weak alert] _ in
                guard let alert else { return }
                pending.finish(choice.answer.map { value in
                    fields.isEmpty ? [value] : (alert.textFields ?? []).map { $0.text ?? "" }
                })
            })
        }
        answer = pending
        show(alert, over: view)
    }
}
