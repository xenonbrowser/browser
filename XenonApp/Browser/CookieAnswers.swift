import Foundation
import WebKit
import XenonCore

/// Only the isolated consent world can request the engine or report a finished answer.
@MainActor
final class CookieAnswerObserver: NSObject, WKScriptMessageHandler {
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let view = message.webView, let tab = view.uiDelegate as? BrowserTab, view === tab.loadedWebView else { return }
        switch message.body as? String {
        case "frame": tab.answerCookies(in: message.frameInfo)
        case "answered": tab.count(.tally(.bannersAnswered))
        default: break
        }
    }
}

extension PageTools {
    @MainActor static let consentWorld = WKContentWorld.world(name: "XenonConsent")
    @MainActor static let consentFrameProbe = WKUserScript(
        source: PageScripts.app.call("ConsentFrame"), injectionTime: .atDocumentEnd,
        forMainFrameOnly: false, in: consentWorld
    )

    // WKUserScript runs a classic script. The pinned modules import each other's named classes,
    // so link them in one private scope once, off the UI actor.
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
