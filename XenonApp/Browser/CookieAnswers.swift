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

    // Only send a selector list to ordinary frames. Like the engine, prefer later rules
    // and accept both a single matcher and an array. A shadow panel exposes only its host.
    private static func frameSelectors(in rules: String) throws -> String {
        typealias Object = [String: Any]
        let lists = try JSONSerialization.jsonObject(with: Data(rules.utf8)) as? [Object] ?? []
        let bundled = lists.reduce(into: Object()) { $0.merge($1) { _, newer in newer } }
        func list(_ value: Any?) -> [Object] {
            value as? [Object] ?? (value as? Object).map { [$0] } ?? []
        }
        func selector(_ matchers: [Object]) -> String? {
            for matcher in matchers where matcher["type"] as? String == "css" {
                guard let target = matcher["target"] as? Object, let css = target["selector"] as? String else { continue }
                if let parent = matcher["parent"] as? Object, let host = parent["selector"] as? String {
                    return host == "#pg-shadow-host" ? host : "\(host) :is(\(css))"
                }
                return css
            }
            return nil
        }
        var panels: Set<String> = [".dg-consent-banner"] // Xenon's additional shadow-root rule.
        var restricted: [String: [String]] = [:]
        for case let rule as Object in bundled.values {
            for detector in rule["detectors"] as? [Object] ?? [] {
                let matchers = list(detector["presentMatcher"])
                let present = selector(matchers)
                if let hosts = matchers.first(where: { $0["type"] as? String == "url" })?["url"] as? [String],
                   let css = present ?? selector(list(detector["showingMatcher"])) {
                    for host in hosts { restricted[host, default: []].append(css) }
                    continue
                }
                switch present {
                // A title or generic container on its own is not a consent prompt.
                case "title": continue
                case ".notice-title": panels.formUnion([".notice-title", "#manageSettings"])
                case "#wt-portals", ".message-page", "body[jscontroller] c-wiz":
                    if let showing = selector(list(detector["showingMatcher"])) { panels.insert(showing) }
                case let css?: panels.insert(css)
                case nil: continue
                }
            }
        }
        restricted[""] = Array(panels)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return String(decoding: try encoder.encode(restricted.mapValues { $0.sorted().joined(separator: ",") }), as: UTF8.self)
    }

    // WKUserScript runs a classic script. The pinned modules import each other's named classes,
    // so link them in one private scope once, off the UI actor.
    // ponytail: rules refresh with app releases. Update them separately if CMPs drift between releases.
    static let consentSource = Task.detached { () -> (engine: String, probe: String)? in
        guard let directory = Bundle.main.resourceURL?.appending(path: "ConsentOMatic"),
              let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil),
              let rules = try? String(contentsOf: directory.appending(path: "Rules.json"), encoding: .utf8),
              let selectors = try? frameSelectors(in: rules) else { return nil }
        var modules = ""
        for file in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) where file.pathExtension == "js" {
            guard let source = try? String(contentsOf: file, encoding: .utf8) else { return nil }
            modules += source.replacingOccurrences(of: #"(?m)^import .*?$|^export (default )?"#,
                                                   with: "", options: .regularExpression) + "\n"
        }
        let engine = PageScripts.app.call("AnswerCookies", """
            chrome => {
              'use strict';
              \(modules)
              return {
                CheckboxMatcher, ClickAction, CMP, Consent, ConsentEngine, GDPRConfig, IfAllowAllAction, IfAllowNoneAction,
                MultiClickAction, Tools, lists: \(rules)
              };
            }
            """)
        return (engine, PageScripts.app.call("ConsentFrame", selectors))
    }
}
