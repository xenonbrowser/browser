import Foundation
import Network
import WebKit
import XenonCore

/// One bridge per web view. Only Xenon's isolated scripts can call it. Never share cookies,
/// credentials or caches with other tabs, even for two windows on the same site.
@MainActor
final class DarkPages: NSObject, WKScriptMessageHandlerWithReply {
    // WebKit implements style.colorScheme as a named property, with no setter on the
    // prototype. Rule edits don't mutate a DOM node. Compare the declaration at the
    // end of the page's editing turn, returning the original WebKit object throughout.
    // The page can only request a fresh read. The decision and bridge stay isolated.
    private let channel = UUID()
    private lazy var ruleChanges = WKUserScript(source: PageScripts.app.call("StyleRuleChanges", "'\(channel.uuidString)'"),
                                                injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page)
    private static let edges = WKUserScript(source: PageScripts.app.call("PageEdges", PageTools.authorDark),
                                            injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .defaultClient)

    private static let engine = Task.detached {
        guard let file = Bundle.main.url(forResource: "darkreader", withExtension: "js"),
              let engine = try? String(contentsOf: file, encoding: .utf8) else { return "" }
        return engine
    }

    /// The page's top colour, and its bottom colours from left to right, as red, green and blue up to 255.
    /// Each is empty where the page has none to give.
    var onEdges: ((_ top: [Double], _ bottom: [Double]) -> Void)?
    var onScheme: ((_ generation: Int, _ siteDark: Bool) -> Void)?
    /// The main document's dark theme is in place, or with `true`, a reloaded page is rebuilt and its pictures in view are drawn.
    var onThemed: ((_ pictured: Bool) -> Void)?
    /// The height, in CSS pixels, of the page a reload keeps on screen; `nil` when nothing is held.
    var heldHeight: (() -> Double?)?
    private let authorize: @MainActor (String, WKFrameInfo?, WKWebView) async throws -> Bool
    private let session: URLSession
    // A removed iframe can miss pagehide. Keep the newest registrations so stale ones
    // cannot fill the budget before the next toggle discovers them.
    private static let frameLimit = 64
    private var frames: [(id: String, info: WKFrameInfo)] = []
    private var unthemedFrames: [WKFrameInfo] = []
    private weak var historyItem: WKBackForwardListItem?
    private let cachedFrames = NSMapTable<WKBackForwardListItem, NSArray>.weakToStrongObjects()
    private var hasTheme = false
    // All frames share the document's 32 attempts. Admit at most four at once,
    // even when a live toggle discovers every stylesheet in a single turn.
    private static let sheetLimit = 4 * 1024 * 1024
    private static let documentLimit = 4 * sheetLimit
    private var remainingBytes = DarkPages.documentLimit
    private var document = 0
    private var attempts = 0
    private var policyTransition = false
    private var fetches: [UUID: (owner: String?, task: Task<Void, Never>)] = [:]
    private var waiting: [(id: UUID, turn: AsyncStream<Void>.Continuation)] = []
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

    deinit {
        // Requests waiting for a turn have no URLSession task to invalidate yet.
        for entry in fetches.values { entry.task.cancel() }
        session.invalidateAndCancel()
    }

    /// Called by navigation policy, outside view construction. Privacy refreshes reinstall the same scripts.
    func prepare() async {
        if library == nil {
            let script = await Task.detached { [channel] in
                let engine = await Self.engine.value
                guard !engine.isEmpty else { return "" }
                return PageTools.darkPage(engine: engine, channel: channel) + ";\n" + PageScripts.app.call("DarkPageBridge")
            }.value
            library = WKUserScript(source: script, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .defaultClient)
        }
    }

    func install(on controller: WKUserContentController, enabled: Bool) {
        // Navigation policy can still become a download or fail. Only commit changes the active bridge.
        installed = enabled
        controller.addUserScript(Self.edges)
        guard enabled, let library else { return }
        controller.addUserScript(ruleChanges)
        controller.addUserScript(library)
        controller.addUserScript(WKUserScript(source: "__xenonSetDark(true)", injectionTime: .atDocumentStart,
                                              forMainFrameOnly: false, in: .defaultClient))
    }

    // Off documents run no frame scripts. Keep WebKit's navigation targets so the first
    // live toggle can still reach a cross-origin frame, even before its load event.
    func rememberFrame(_ frame: WKFrameInfo) {
        guard !frame.isMainFrame, installed == false else { return }
        if unthemedFrames.count == Self.frameLimit { unthemedFrames.removeFirst() }
        unthemedFrames.append(frame)
    }

    func committed(item: WKBackForwardListItem? = nil) {
        // Unthemed frames have no pageshow listener to register them again. Don't
        // keep history items alive, or use their targets for an ordinary reload.
        if let historyItem, !unthemedFrames.isEmpty {
            cachedFrames.setObject(unthemedFrames as NSArray, forKey: historyItem)
        }
        historyItem = item
        enabled = installed ?? false
        hasTheme = enabled
        policyTransition = false
        frames.removeAll()
        unthemedFrames.removeAll()
        document += 1
        cancelFetches()
        attempts = 0
        remainingBytes = Self.documentLimit
    }

    private func cancelFetches(for owner: String? = nil) {
        // Release the slots synchronously. An old task cannot debit a subsequent document.
        for (id, entry) in fetches where owner == nil || entry.owner == owner {
            entry.task.cancel()
            finishFetch(id)
        }
    }

    private func finishFetch(_ id: UUID) {
        // A cancelled task can finish after its slot has already been reassigned.
        guard fetches.removeValue(forKey: id) != nil else { return }
        if let index = waiting.firstIndex(where: { $0.id == id }) {
            waiting.remove(at: index).turn.finish()
        } else if !waiting.isEmpty {
            waiting.removeFirst().turn.finish()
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

    func apply(to view: WKWebView, enabled: Bool, reveal: (@MainActor () -> Void)? = nil) {
        self.enabled = enabled
        let targets = reveal == nil ? [] : unthemedFrames + frames.map(\.info)
        if !enabled { stopStylesheets(in: view) }
        if enabled, let library, !hasTheme || !unthemedFrames.isEmpty {
            let bootstrap = """
            if (typeof globalThis.__xenonSetDark !== 'function') {
              \(library.source)
            }
            __xenonSetDark(true); globalThis.__xenonReportBackground?.()
            """
            func start(in frame: WKFrameInfo?) {
                view.evaluateJavaScript(ruleChanges.source, in: frame, in: .page, completionHandler: nil)
                view.evaluateJavaScript(bootstrap, in: frame, in: .defaultClient, completionHandler: nil)
            }
            for frame in unthemedFrames { start(in: frame) }
            unthemedFrames.removeAll()
            if !hasTheme { start(in: nil) }
        }
        evaluate("globalThis.__xenonSetDark?.(\(enabled)); globalThis.__xenonReportBackground?.()", in: view,
                 includeMain: hasTheme)
        if enabled { hasTheme = true }
        guard let reveal else { return }
        // A frame's loading palette can outlive the main document's. Wait for every
        // targeted frame, then for WebKit to paint. The picture has its own native deadline.
        var remaining = targets.count + 1
        func wait(in frame: WKFrameInfo?) {
            view.callAsyncJavaScript("await globalThis.__xenonThemeReady?.()", in: frame, in: .defaultClient) { [weak view] _ in
                remaining -= 1
                if remaining == 0 { view?.afterDrawnFrame { _ in reveal() } }
            }
        }
        for frame in targets { wait(in: frame) }
        wait(in: nil)
    }

    private func evaluate(_ script: String, in view: WKWebView, includeMain: Bool = true) {
        if includeMain { view.evaluateJavaScript(script, in: nil, in: .defaultClient, completionHandler: nil) }
        for (id, frame) in frames {
            view.evaluateJavaScript(script, in: frame, in: .defaultClient) { [weak self, weak frame] result in
                guard case .failure(let error as WKError) = result, error.code == .javaScriptInvalidFrameTarget,
                      let self, let frame, frames.contains(where: { $0.id == id && $0.info === frame }) else { return }
                removeFrame(id)
            }
        }
    }

    private func removeFrame(_ id: String) {
        frames.removeAll { $0.id == id }
        cancelFetches(for: id)
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping @MainActor (Any?, String?) -> Void) {
        if message.frameInfo.isMainFrame, let scheme = message.body as? [String: Any],
           let generation = scheme["generation"] as? Int, let dark = scheme["siteDark"] as? Bool {
            onScheme?(generation, dark)
            return replyHandler(nil, nil)
        }
        if message.frameInfo.isMainFrame, let edges = message.body as? [[Double]], edges.count == 2,
           edges[0].isEmpty || edges[0].count == 3, edges[1].count.isMultiple(of: 3), edges[1].count <= 15 {
            onEdges?(edges[0], edges[1])
            return replyHandler(nil, nil)
        }
        if !message.frameInfo.isMainFrame, let frame = message.body as? [String: Any],
           let id = frame["id"] as? String, let active = frame["active"] as? Bool {
            if active {
                frames.removeAll { $0.id == id }
                if frames.count == Self.frameLimit, let oldest = frames.first { removeFrame(oldest.id) }
                frames.append((id, message.frameInfo))
            } else {
                removeFrame(id)
            }
            return replyHandler(enabled, nil)
        }
        if message.frameInfo.isMainFrame, let stage = message.body as? String, stage == "themed" || stage == "pictured" {
            onThemed?(stage == "pictured")
            return replyHandler(nil, nil)
        }
        if message.frameInfo.isMainFrame, message.body as? String == "rebuilding" { return replyHandler(heldHeight?(), nil) }
        // Only a persisted pageshow means WebKit reused the original scripts and frames.
        if message.frameInfo.isMainFrame, let restored = (message.body as? [String: Bool])?["restored"],
           let view = message.webView {
            hasTheme = restored
            if let historyItem, let cached = cachedFrames.object(forKey: historyItem) as? [WKFrameInfo] {
                unthemedFrames = cached
                cachedFrames.removeObject(forKey: historyItem)
            }
            if enabled || hasTheme { apply(to: view, enabled: enabled) }
            return replyHandler(nil, nil)
        }
        let child = message.body as? [String: String]
        let owner = child?["id"]
        let origin = message.frameInfo.securityOrigin
        guard message.frameInfo.isMainFrame || frames.contains(where: { $0.id == owner }),
              !origin.host.isEmpty, origin.protocol == "http" || origin.protocol == "https",
              enabled, !policyTransition, let address = child?["url"] ?? message.body as? String, let url = URL(string: address),
              url.user == nil, url.password == nil, url.host != nil, url.scheme == "https", url.port == nil else {
            return replyHandler(nil, "Unsupported stylesheet URL")
        }
        guard attempts < 32, remainingBytes > 0 else {
            return replyHandler(nil, "Stylesheet limit reached")
        }
        let id = UUID()
        attempts += 1
        let turn = fetches.count < 4 ? nil : AsyncStream<Void>.makeStream()
        if let turn { waiting.append((id, turn.continuation)) }
        let task = Task { [weak self, session, authorize, document, gate = turn?.stream] in
            defer { self?.finishFetch(id) }
            do {
                if let gate { for await _ in gate {} }
                try Task.checkCancellation()
                let limit = min(self?.remainingBytes ?? 0, Self.sheetLimit)
                guard limit > 0 else { return replyHandler(nil, "Stylesheet limit reached") }
                // A document's own stylesheet policy still applies with Xenon's shields off.
                guard let view = message.webView, try await authorize(address, message.frameInfo, view) else {
                    return replyHandler(nil, "Stylesheet not loaded by WebKit")
                }
                guard self?.enabled == true else { return replyHandler(nil, "Dark Pages is off") }
                try Task.checkCancellation()
                let text = try await Self.stylesheet(url, origin: origin.serialized, session: session, limit: limit) { [weak self] amount in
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

    /// The bridge only accepts HTTPS URLs on the default port. Use the same origin
    /// comparison for the network preflight and the response check.
    private nonisolated static func crossOriginHost(_ url: URL, from origin: String) -> String? {
        guard let host = url.host, origin != "https://\(host)" else { return nil }
        return host
    }

    /// WebKit exposes no standalone rule matcher. A parent sheet on another origin hides
    /// its imports, so ask WebKit to preload the child as CSS in the requesting frame.
    /// The preload uses that frame's rules without applying a second copy of the stylesheet.
    static func allowsStylesheet(_ address: String, in frame: WKFrameInfo?, of view: WKWebView) async throws -> Bool {
        // A native HTTPS read can trigger a WebKit preload. Check the destination before either request.
        if let frame, let url = URL(string: address), url.scheme == "https",
           let host = crossOriginHost(url, from: frame.securityOrigin.serialized) {
            let allowed = await withCheckedContinuation { reply in
                DispatchQueue.global(qos: .utility).async { reply.resume(returning: publicHost(host)) }
            }
            guard allowed, !Task.isCancelled else { return false }
        }
        return try await view.callAsyncJavaScript("return " + PageScripts.app.call("StylesheetAccess", "address"), arguments: ["address": address], in: frame, contentWorld: .defaultClient) as? Bool == true
    }

    /// Check every IPv4 and IPv6 answer, including numeric hosts. An unresolved name is not a grant.
    private nonisolated static func publicHost(_ host: String) -> Bool {
        let name = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        guard !name.isEmpty, !name.utf8.contains(0) else { return false }
        var head: UnsafeMutablePointer<addrinfo>?
        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        guard getaddrinfo(name, nil, &hints, &head) == 0, let head else { return false }
        defer { freeaddrinfo(head) }
        var next: UnsafeMutablePointer<addrinfo>? = head
        while let entry = next?.pointee {
            guard let address = entry.ai_addr else { return false }
            switch entry.ai_family {
            case AF_INET:
                let ip = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
                guard publicIPv4(withUnsafeBytes(of: ip) { Data($0) }) else { return false }
            case AF_INET6:
                let ip = address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
                let bytes = withUnsafeBytes(of: ip) { Data($0) }
                guard let v6 = IPv6Address(bytes), !v6.isAny, !v6.isLoopback, !v6.isLinkLocal,
                      !v6.isMulticast, bytes[0] & 0xfe != 0xfc else { return false }
                if let v4 = v6.asIPv4, !publicIPv4(v4.rawValue) { return false }
                // The well-known NAT64 prefix embeds the IPv4 destination in the last four bytes.
                if bytes.starts(with: [0, 0x64, 0xff, 0x9b, 0, 0, 0, 0, 0, 0, 0, 0]),
                   !publicIPv4(Data(bytes.suffix(4))) { return false }
            default: return false
            }
            next = entry.ai_next
        }
        return true
    }

    private nonisolated static func publicIPv4(_ bytes: Data) -> Bool {
        switch (bytes[0], bytes[1]) {
        case (0, _), (10, _), (100, 64...127), (127, _), (169, 254), (172, 16...31),
             (192, 168), (224...255, _): false
        default: true
        }
    }

    nonisolated static func stylesheet(
        _ url: URL, origin: String, session: URLSession, limit: Int, reserve: @MainActor @Sendable (Int) -> Bool
    ) async throws -> String {
        let crossOrigin = crossOriginHost(url, from: origin) != nil
        var request = URLRequest(url: url)
        if crossOrigin { request.setValue(origin, forHTTPHeaderField: "Origin") }
        var delivered = 0
        var reserved = 0
        let answer: Result<(Data, URLResponse), any Error>
        do {
            // A redirect target, even on the same host, has not passed WebKit's path rules.
            answer = .success(try await session.boundedData(
                for: request, maxBytes: limit, followRedirects: false,
                accepting: { response in
                    guard response.mimeType == "text/css" else { return false }
                    guard crossOrigin else { return true }
                    let permission = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Access-Control-Allow-Origin")
                    return permission == "*" || permission == origin
                },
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
        return response.decodedWebText(data)
    }
}
