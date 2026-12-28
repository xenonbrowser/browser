import Foundation
import WebKit
import XenonCore

/// Hears that a cookie banner was answered. Only the consent script's own world can say so, from any frame.
@MainActor
final class CookieAnswerObserver: NSObject, WKScriptMessageHandler {
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let view = message.webView, let tab = view.uiDelegate as? BrowserTab, view === tab.loadedWebView else { return }
        tab.count(.tally(.bannersAnswered))
    }
}

extension PageTools {
    @MainActor static let consentWorld = WKContentWorld.world(name: "XenonConsent")

    // WKUserScript runs a classic script. The pinned modules import each other's named classes,
    // so link them in one private scope once, off the UI actor. Each frame owns its own engine.
    // ponytail: rules refresh with app releases. Update them separately if CMPs drift between releases.
    static let consentSource = Task.detached { () -> String? in
        guard let directory = Bundle.main.resourceURL?.appending(path: "ConsentOMatic"),
              let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil),
              let rules = try? String(contentsOf: directory.appending(path: "Rules.json"), encoding: .utf8) else { return nil }
        var modules = ""
        for file in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) where file.pathExtension == "js" {
            guard let source = try? String(contentsOf: file, encoding: .utf8) else { return nil }
            modules += source.replacingOccurrences(of: #"(?m)^import .*?$|^export (default )?"#,
                                                   with: "", options: .regularExpression) + "\n"
        }
        return PageScripts.app.call("AnswerCookies", """
            chrome => {
              'use strict';
              \(modules)
              return {
                CheckboxMatcher, ClickAction, CMP, Consent, ConsentEngine, GDPRConfig, IfAllowAllAction, IfAllowNoneAction,
                MultiClickAction, Tools, lists: \(rules)
              };
            }
            """)
    }
}
