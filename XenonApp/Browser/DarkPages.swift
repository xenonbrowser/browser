import Foundation
import Network
import WebKit
import XenonCore

/// Raw values preserve choices saved by earlier versions. Only the labels changed.
enum DarkPageMode: String, CaseIterable {
    case off = "Off", match = "Match System", on = "On"

    var title: String {
        switch self {
        case .off: "Off"
        case .match: "Match Appearance"
        case .on: "Always On"
        }
    }

    func enabled(darkAppearance: Bool) -> Bool {
        self == .on || (self == .match && darkAppearance)
    }

    static func prepare(_ defaults: UserDefaults, existing: Bool) {
        if defaults.object(forKey: BrowserTab.darkPagesKey) == nil {
            defaults.set((existing ? Self.match : .off).rawValue, forKey: BrowserTab.darkPagesKey)
        }
        // The old switch meant force on or inherit. Inheritance has no stored value.
        let key = BrowserTab.privateDarkPagesKey
        if let old = defaults.object(forKey: key) as? Bool {
            defaults.set(old ? Self.on.rawValue : nil, forKey: key)
        }
    }
}

/// One bridge per web view. Only Xenon's isolated scripts can call it. Never share cookies,
/// credentials or caches with other tabs, even for two windows on the same site.
@MainActor
final class DarkPages: NSObject, WKScriptMessageHandlerWithReply {
    // WebKit implements style.colorScheme as a named property, with no setter on the
    // prototype. Rule edits don't mutate a DOM node. Compare the declaration at the
    // end of the page's editing turn, returning the original WebKit object throughout.
    // The page can only request a fresh read. The decision and bridge stay isolated.
    private static let ruleChanges = WKUserScript(source: PageScripts.app.call("StyleRuleChanges"), injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page)

    private static let source = Task.detached {
        guard let file = Bundle.main.url(forResource: "darkreader", withExtension: "js"),
              let engine = try? String(contentsOf: file, encoding: .utf8) else { return "" }
        return PageTools.darkPage(engine: engine) + ";\n" + PageScripts.app.call("DarkPageBridge")
    }

    /// The page's top colour, and its bottom colours from left to right, as red, green and blue up to 255.
    /// Each is empty where the page has none to give.
    var onEdges: ((_ top: [Double], _ bottom: [Double]) -> Void)?
    /// The main document's dark theme is in place, or with `true`, a reloaded page is rebuilt and its pictures in view are drawn.
    var onThemed: ((_ pictured: Bool) -> Void)?
    /// The height, in CSS pixels, of the page a reload keeps on screen; `nil` when nothing is held.
    var heldHeight: (() -> Double?)?
    private let authorize: @MainActor (String, WKFrameInfo?, WKWebView) async throws -> Bool
    private let session: URLSession
    private var frames: [String: WKFrameInfo] = [:]
    // All frames share one document budget. Never queue excess work. Reserve bytes in
    // bounded chunks as they arrive so pending requests don't starve another frame.
    private static let sheetLimit = 4 * 1024 * 1024
    private static let documentLimit = 4 * sheetLimit
    private var remainingBytes = DarkPages.documentLimit
    private var document = 0
    private var attempts = 0
    private var policyTransition = false
    private var fetches: [UUID: (owner: String?, task: Task<Void, Never>)] = [:]
    private var library: WKUserScript?
    var hasLibrary: Bool { library != nil }
    private(set) var enabled = false
    private(set) var installed: Bool?

    init(configuration: WKWebViewConfiguration, network settings: URLSessionConfiguration,
         authorize: @escaping @MainActor (String, WKFrameInfo?, WKWebView) async throws -> Bool = DarkPages.allowsStylesheet) {
        self.authorize = authorize
        settings.proxyConfigurations = configuration.websiteDataStore.proxyConfigurations
        session = URLSession(configuration: settings.withoutStoredData())
        super.init()
        configuration.userContentController.addScriptMessageHandler(self, contentWorld: .defaultClient, name: "darkPages")
    }

    deinit { session.invalidateAndCancel() }

    /// Called by navigation policy, outside view construction. Privacy refreshes reinstall the same scripts.
    func prepare() async {
        if library == nil {
            let script = await Self.source.value
            library = WKUserScript(source: script, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .defaultClient)
        }
    }

    func install(on controller: WKUserContentController, enabled: Bool) {
        guard let library else { return }
        // Navigation policy can still become a download or fail. Only commit changes the active bridge.
        installed = enabled
        controller.addUserScript(Self.ruleChanges)
        controller.addUserScript(library)
        if enabled {
            controller.addUserScript(WKUserScript(source: "__xenonSetDark(true)", injectionTime: .atDocumentStart,
                                                  forMainFrameOnly: false, in: .defaultClient))
        }
    }

    func committed() {
        enabled = installed ?? false
        policyTransition = false
        frames.removeAll()
        document += 1
        cancelFetches()
        attempts = 0
        remainingBytes = Self.documentLimit
    }

    private func cancelFetches(for owner: String? = nil) {
        // Release the slots synchronously. An old task cannot debit a subsequent document.
        for (id, entry) in fetches where owner == nil || entry.owner == owner {
            fetches.removeValue(forKey: id)
            entry.task.cancel()
        }
    }

    /// The controller's rule lists are shared by the incoming and outgoing documents.
    /// Neither document may authorize new reads against the other one's exceptions.
    func setPolicyTransition(_ pending: Bool, in view: WKWebView) {
        guard policyTransition != pending else { return }
        policyTransition = pending
        if pending { stopStylesheets(in: view) }
    }

    private func stopStylesheets(in view: WKWebView) {
        cancelFetches()
        evaluate("globalThis.__xenonPreloads?.forEach(cancel => cancel())", in: view)
    }

    func apply(to view: WKWebView, enabled: Bool) {
        self.enabled = enabled
        if !enabled { stopStylesheets(in: view) }
        evaluate("__xenonSetDark(\(enabled)); globalThis.__xenonReportBackground?.()", in: view)
    }

    private func evaluate(_ script: String, in view: WKWebView) {
        view.evaluateJavaScript(script, in: nil, in: .defaultClient, completionHandler: nil)
        for frame in frames.values {
            view.evaluateJavaScript(script, in: frame, in: .defaultClient, completionHandler: nil)
        }
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping @MainActor (Any?, String?) -> Void) {
        if message.frameInfo.isMainFrame, let edges = message.body as? [[Double]], edges.count == 2,
           edges[0].isEmpty || edges[0].count == 3, edges[1].count.isMultiple(of: 3), edges[1].count <= 15 {
            onEdges?(edges[0], edges[1])
            return replyHandler(nil, nil)
        }
        if !message.frameInfo.isMainFrame, let frame = message.body as? [String: Any],
           let id = frame["id"] as? String, let active = frame["active"] as? Bool {
            frames[id] = active ? message.frameInfo : nil
            if !active { cancelFetches(for: id) }
            return replyHandler(enabled, nil)
        }
        if message.frameInfo.isMainFrame, let stage = message.body as? String, stage == "themed" || stage == "pictured" {
            onThemed?(stage == "pictured")
            return replyHandler(nil, nil)
        }
        if message.frameInfo.isMainFrame, message.body as? String == "rebuilding" { return replyHandler(heldHeight?(), nil) }
        // A page-cache restore reports its pictures once it has the current theme again.
        if message.body as? String == "restored" { return replyHandler(enabled, nil) }
        let child = message.body as? [String: String]
        let owner = child?["id"]
        guard message.frameInfo.isMainFrame || owner.flatMap({ frames[$0] }) != nil,
              enabled, !policyTransition, let address = child?["url"] ?? message.body as? String, let url = URL(string: address),
              url.user == nil, url.password == nil, url.host != nil, url.scheme == "https", url.port == nil else {
            return replyHandler(nil, "Unsupported stylesheet URL")
        }
        guard attempts < 32, fetches.count < 4, remainingBytes > 0 else {
            return replyHandler(nil, "Stylesheet limit reached")
        }
        let id = UUID()
        let limit = min(remainingBytes, Self.sheetLimit)
        attempts += 1
        let task = Task { [weak self, session, authorize, document] in
            defer { self?.fetches.removeValue(forKey: id) }
            do {
                try Task.checkCancellation()
                // A document's own stylesheet policy still applies with Xenon's shields off.
                guard let view = message.webView, try await authorize(address, message.frameInfo, view) else {
                    return replyHandler(nil, "Stylesheet not loaded by WebKit")
                }
                guard self?.enabled == true else { return replyHandler(nil, "Dark Pages is off") }
                try Task.checkCancellation()
                let text = try await Self.stylesheet(url, session: session, limit: limit) { [weak self] amount in
                    // A cancelled task can refund only its own document. It cannot reserve more.
                    guard let self, self.document == document, amount <= remainingBytes,
                          amount < 0 || fetches[id] != nil else { return false }
                    remainingBytes -= amount
                    return true
                }
                try Task.checkCancellation()
                replyHandler(text, nil)
            } catch {
                replyHandler(nil, "Could not read stylesheet")
            }
        }
        fetches[id] = (owner, task)
    }

    /// WebKit exposes no standalone rule matcher. A parent sheet on another origin hides
    /// its imports, so ask WebKit to preload the child as CSS in the requesting frame.
    /// The preload uses that frame's rules without applying a second copy of the stylesheet.
    static func allowsStylesheet(_ address: String, in frame: WKFrameInfo?, of view: WKWebView) async throws -> Bool {
        try await view.callAsyncJavaScript("return " + PageScripts.app.call("StylesheetAccess", "address"), arguments: ["address": address], in: frame, contentWorld: .defaultClient) as? Bool == true
    }

    nonisolated static func stylesheet(
        _ url: URL, session: URLSession, limit: Int, reserve: @MainActor @Sendable (Int) -> Bool
    ) async throws -> String {
        var delivered = 0
        var reserved = 0
        let answer: Result<(Data, URLResponse), any Error>
        do {
            // A redirect target, even on the same host, has not passed WebKit's path rules.
            answer = .success(try await session.boundedData(
                for: URLRequest(url: url), maxBytes: limit, followRedirects: false,
                accepting: { $0.mimeType == "text/css" },
                receiving: { count in
                    delivered += count
                    while reserved < delivered {
                        try Task.checkCancellation()
                        let amount = min(16 * 1024, limit - reserved)
                        guard amount > 0, await reserve(amount) else { throw URLError(.dataLengthExceedsMaximum) }
                        reserved += amount
                    }
                }))
        } catch {
            answer = .failure(error)
        }
        // Settle the last partial chunk even if the download failed or its frame went away.
        if reserved > delivered { _ = await reserve(delivered - reserved) }
        let (data, response) = try answer.get()
        // A byte-order mark wins over the HTTP charset, then CSS's leading @charset.
        if data.starts(with: [0xEF, 0xBB, 0xBF]) { return String(decoding: data.dropFirst(3), as: UTF8.self) }
        if data.starts(with: [0xFE, 0xFF]) || data.starts(with: [0xFF, 0xFE]),
           let text = String(data: data, encoding: .utf16) { return text }
        let prefix = String(decoding: data.prefix(1024), as: UTF8.self)
        let declaration = prefix.hasPrefix("@charset \"") ? prefix.dropFirst(10).components(separatedBy: "\";").first : nil
        if let charset = response.textEncodingName ?? declaration {
            let encoding = CFStringConvertIANACharSetNameToEncoding(charset as CFString)
            if encoding != kCFStringEncodingInvalidId,
               let text = String(data: data, encoding: .init(rawValue: CFStringConvertEncodingToNSStringEncoding(encoding))) {
                return text
            }
        }
        return String(decoding: data, as: UTF8.self)
    }
}
