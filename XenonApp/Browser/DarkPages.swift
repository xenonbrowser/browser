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
    private static let ruleChanges = WKUserScript(source: #"""
    (() => {
      const proto = CSSStyleRule.prototype;
      const style = Object.getOwnPropertyDescriptor(proto, 'style');
      if (!style?.get || !style.configurable) return;
      const pending = new Map();
      function check() {
        let changed = false;
        for (const [declaration, before] of pending) {
          if (declaration.colorScheme !== before) { changed = true; break; }
        }
        pending.clear();
        if (changed) document.dispatchEvent(new Event('__xenonSchemeChanged'));
      }
      function readStyle() {
        const declaration = style.get.call(this);
        if (!pending.size) queueMicrotask(check);
        if (!pending.has(declaration)) pending.set(declaration, declaration.colorScheme);
        return declaration;
      }
      document.addEventListener('__xenonWatchScheme', () => {
        if (Object.getOwnPropertyDescriptor(proto, 'style')?.get === style.get)
          Object.defineProperty(proto, 'style', {...style, get: readStyle});
      });
      document.addEventListener('__xenonUnwatchScheme', () => {
        pending.clear();
        if (Object.getOwnPropertyDescriptor(proto, 'style')?.get === readStyle)
          Object.defineProperty(proto, 'style', style);
      });
      document.dispatchEvent(new Event('__xenonSchemeReady'));
    })();
    """#, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page)

    private static let source = Task.detached {
        guard let file = Bundle.main.url(forResource: "darkreader", withExtension: "js"),
              let engine = try? String(contentsOf: file, encoding: .utf8) else { return "" }
        return PageTools.darkPage(engine: engine) + #"""
        ;
        const bridge = webkit.messageHandlers.darkPages;
        // A page-cache restore reuses the original script and its theme, including one-off toggles.
        if (window !== top) {
          const id = crypto.getRandomValues(new Uint32Array(4)).join('-');
          globalThis.__xenonDarkFrame = id;
          // Register before loading subresources so a toggle during load reaches this frame.
          const register = async () => {
            const active = await bridge.postMessage({id, active: true});
            __xenonSetDark(active);
          };
          register();
          addEventListener('pageshow', event => { if (event.persisted) register(); });
          addEventListener('pagehide', () => bridge.postMessage({id, active: false}));
        } else {
          let previous, candidate, changes, reported, bottom = null;
          // The colour a linear gradient of ordinary stops has at a point of its tile, as three channels.
          const gradientColor = (image, width, height, x, y) => {
            const gradient = /^linear-gradient\((?:(to top|to right|to bottom|to left|-?[0-9.]+deg), )?(.+)\)$/.exec(image);
            if (!gradient) return null;
            const stops = gradient[2].split(/, (?=rgb\()/).map(stop => /^rgb\(([^)]+)\)(?: ([0-9.]+)%)?$/.exec(stop));
            if (stops.length < 2 || stops.some(stop => !stop)) return null;
            const colors = stops.map(stop => stop[1].match(/[0-9.]+/g).map(Number));
            const places = stops.map(stop => stop[2] === undefined ? null : stop[2] / 100);
            places[0] ??= 0;
            places[places.length - 1] ??= 1;
            for (let i = 1; i < places.length; i++) {
              if (places[i] === null) {
                const next = places.findIndex((place, index) => index > i && place !== null);
                places[i] = places[i - 1] + (places[next] - places[i - 1]) / (next - i + 1);
              }
              places[i] = Math.max(places[i], places[i - 1]);
            }
            const named = {'to top': 0, 'to right': 90, 'to bottom': 180, 'to left': 270};
            const angle = (gradient[1] ? named[gradient[1]] ?? parseFloat(gradient[1]) : 180) * Math.PI / 180;
            const [across, down] = [Math.sin(angle), -Math.cos(angle)];
            const place = 0.5 + ((x - width / 2) * across + (y - height / 2) * down) /
              (Math.abs(width * across) + Math.abs(height * down));
            const next = places.findIndex(stop => stop >= place - 1e-6);
            if (next < 1) return colors.at(next);
            const part = (place - places[next - 1]) / (places[next] - places[next - 1]);
            return colors[next].map((channel, index) =>
              Math.round(colors[next - 1][index] + (channel - colors[next - 1][index]) * part));
          };
          // The colour an element has along the page's top or bottom edge at `line`, or null when that is unclear.
          // A gradient at the bottom gives its colours from left to right.
          const edgeColor = (element, style, line, atBottom) => {
            if (style.backgroundImage === 'none') return style.backgroundColor;
            const bounds = element.getBoundingClientRect();
            let inset = atBottom ? line - bounds.bottom : bounds.top - line;
            // WebKit can move a pinned header past the hit-test line during
            // a viewport change. Its gradient is anchored to the header.
            if (inset < -1 && !atBottom) {
              for (let node = element; node && node !== document.body; node = node.parentElement) {
                const box = getComputedStyle(node);
                if (box.top === '0px' && (box.position === 'sticky' || box.position === 'fixed')) {
                  inset = bounds.top - node.getBoundingClientRect().top;
                  break;
                }
              }
            }
            if (inset < -1 || style.backgroundAttachment !== 'scroll') return null;
            const dimension = (value, span) => {
              if (value.endsWith('px')) return parseFloat(value);
              if (value.endsWith('%')) return parseFloat(value) * span / 100;
              return NaN;
            };
            const size = style.backgroundSize.split(' ');
            const width = size[0] === 'auto' ? bounds.width : dimension(size[0], bounds.width);
            const height = !size[1] || size[1] === 'auto' ? bounds.height : dimension(size[1], bounds.height);
            const left = dimension(style.backgroundPositionX, bounds.width - width);
            const top = dimension(style.backgroundPositionY, bounds.height - height);
            const repeat = style.backgroundRepeat;
            if (![width, height, left, top].every(Number.isFinite) || width <= 1 || height <= 1 ||
                !['no-repeat', 'repeat', 'repeat-x', 'repeat-y'].includes(repeat)) return null;
            const [tilesX, tilesY] = [repeat === 'repeat' || repeat === 'repeat-x', repeat === 'repeat' || repeat === 'repeat-y'];
            // Find the tile a pixel inside the edge, then read its colour at the edge itself.
            const wrap = (value, span) => (value % span + span) % span;
            let y = (atBottom ? bounds.height - 1 : 1) - top;
            if (tilesY) y = wrap(y, height);
            const middle = innerWidth / 2 - bounds.left - left;
            if (y < 0 || y >= height || (!tilesX && (middle < 0 || middle >= width))) return style.backgroundColor;
            y += atBottom ? 1 : -1;
            const at = x => gradientColor(style.backgroundImage, width, height,
              tilesX ? wrap(x, width) : Math.min(width, Math.max(0, x)), y);
            const color = at(middle);
            if (!color) return null;
            const across = [0, 0.25, 0.5, 0.75, 1].map(part => at(1 + part * (innerWidth - 2) - bounds.left - left));
            if (atBottom) return across.map(color => `rgb(${color.join(', ')})`).join(' ');
            // The band is one flat colour, so a gradient that changes across the top has none to give it.
            return across.some(other => other.some((channel, index) => Math.abs(channel - color[index]) > 8))
              ? null : `rgb(${color.join(', ')})`;
          };
          globalThis.__xenonReportBackground = (frame = false) => {
            if (!changes && document.body) {
              changes = new MutationObserver(__xenonReportBackground);
              for (const element of [document.body, document.documentElement]) {
                changes.observe(element, {attributes: true, attributeFilter: ['style', 'class', 'bgcolor']});
              }
              if (document.head) changes.observe(document.head, {childList: true, subtree: true});
              // A web app replaces whole screens inside the body. Sample at most once a frame.
              new MutationObserver(refreshEdge).observe(document.body, {childList: true, subtree: true});
            }
            // During a pull-down WebKit reports a negative scroll position. Follow the
            // document edge instead of sampling the empty space above the page.
            const edgeY = Math.max(0, -scrollY);
            const hits = document.elementsFromPoint(innerWidth / 2, edgeY + 1);
            // A layer at zero opacity, such as a header's backing before it fades in, still takes the hit.
            const wide = hits => hits.filter(element =>
              element !== document.body && element !== document.documentElement &&
              element.checkVisibility({opacityProperty: true}) &&
              element.getBoundingClientRect().width >= innerWidth * 0.85);
            // An image can hide both its own backing colour and the paint of its ancestors.
            // If the edge is ambiguous, use the page, then release the override to WebKit.
            const visibleColor = (elements, line = edgeY, atBottom = false) => {
              for (const element of elements) {
                if (!element) continue;
                const color = edgeColor(element, getComputedStyle(element), line, atBottom);
                if (color === null || color.startsWith('rgb(')) return color;
              }
              return null;
            };
            // A site's visible header takes precedence in both modes. Without
            // one, leave light pages to WebKit and the site's theme colour.
            const page = [document.body, document.documentElement];
            const color = visibleColor(wide(hits)) ?? (__xenonSetDark.requested ? visibleColor(page) : null);
            // The page ends above the controls, and what shows below it continues its bottom edge.
            // ponytail: a long page is sampled from 200 px before its end, more than the controls take, so
            // its footer is known before anything shows below it.
            const end = document.documentElement.scrollHeight - scrollY;
            if (end < innerHeight + 200) {
              const line = Math.min(innerHeight, end);
              // Without a background of its own, a page that is not dark is WebKit's white. A page asked to be
              // dark is, by its own scheme or recoloured.
              bottom = visibleColor(wide(document.elementsFromPoint(innerWidth / 2, line - 1)), line, true) ??
                visibleColor(page, line, true) ??
                (__xenonSetDark.requested || __xenonSetDark.authorDark() ? null : 'rgb(255, 255, 255)');
            }
            const edges = `${color}|${bottom}`;
            // Sticky layout can briefly expose the body underneath the header.
            // Confirm a new colour on the next paint before changing the band.
            if (previous !== undefined && edges !== previous && scrollY > 0 &&
                (frame !== true || candidate !== edges)) {
              // Native scroll callbacks and mutations can run before the same
              // paint. Only a frame callback can supply a confirming sample.
              if (frame === true) candidate = edges;
              refreshEdge();
              return hits;
            }
            candidate = undefined;
            if (edges !== previous) {
              previous = edges;
              reported = bridge.postMessage([color, bottom].map(edge => edge ? edge.match(/[0-9.]+/g).map(Number) : []));
            }
            return hits;
          };
          globalThis.__xenonSettledBackground = async () => {
            await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)));
            previous = candidate = undefined;
            __xenonReportBackground();
            await reported;
          };
          document.addEventListener('DOMContentLoaded', __xenonReportBackground, {once: true});
          // Dark Reader empties its loading placeholder for good once the parsed page is themed. The tab
          // keeps the dark page it left on screen until then. Watching ends when the document is ready.
          const reportThemed = () => {
            if (document.readyState === 'loading') return;
            if (globalThis.DarkReader?.isEnabled() && document.querySelector('.darkreader--fallback')?.textContent) return;
            themed.disconnect();
            document.removeEventListener('readystatechange', reportThemed);
            // A page using its own dark scheme is already ready without a fallback.
            if (__xenonSetDark.requested) bridge.postMessage('themed');
          };
          const themed = new MutationObserver(reportThemed);
          themed.observe(document, {childList: true, subtree: true, characterData: true});
          document.addEventListener('readystatechange', reportThemed);
          // A reload, dark or not, keeps the page it replaces on screen until this one has loaded, grown to
          // most of that page's height, stopped adding or removing elements for 6 frames, and drawn the
          // pictures in view: many sites build their content with scripts after load.
          // ponytail: height and quiet frames stand in for "the scripts are done"; the tab's 1 s deadline
          // shows a page that never gets there.
          (async () => {
            if (document.readyState !== 'complete') await new Promise(loaded => addEventListener('load', loaded, {once: true}));
            const height = await bridge.postMessage('rebuilding');
            if (!height) return;
            let changed = true;
            const changes = new MutationObserver(() => { changed = true; });
            changes.observe(document, {childList: true, subtree: true});
            for (let frames = 0, quiet = 0;
                 frames < 120 && (quiet < 6 || document.documentElement.scrollHeight < height * 0.75); frames++) {
              await new Promise(frame => requestAnimationFrame(frame));
              quiet = changed ? 0 : quiet + 1;
              changed = false;
            }
            changes.disconnect();
            // A carousel's other slides sit beside the view and may never load, so only pictures on screen count.
            const inView = [...document.images].filter(image => {
              const box = image.getBoundingClientRect();
              return box.top < innerHeight && box.bottom > 0 && box.left < innerWidth && box.right > 0;
            });
            await Promise.all(inView.map(image => image.decode().catch(() => {})));
            await new Promise(drawn => requestAnimationFrame(() => requestAnimationFrame(drawn)));
            bridge.postMessage('pictured');
          })();
          addEventListener('pageshow', async event => {
            if (event.persisted) {
              __xenonSetDark(await bridge.postMessage('restored'));
              bridge.postMessage('pictured');
            }
            __xenonReportBackground();
          });
          let scheduled = false;
          const refreshEdge = () => {
            if (scheduled) return;
            scheduled = true;
            requestAnimationFrame(() => {
              scheduled = false;
              __xenonReportBackground(true);
            });
          };
          addEventListener('scroll', refreshEdge, {passive: true});
          for (const event of ['resize', 'focusin', 'focusout', 'transitionend']) {
            addEventListener(event, refreshEdge, true);
          }
          addEventListener('pagehide', () => { candidate = previous = undefined; bottom = null; });
        }
        """#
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
        try await view.callAsyncJavaScript("""
            const seen = new Set();
            let opaque = false;
            function loaded(sheet) {
              if (!sheet || seen.has(sheet)) return false;
              seen.add(sheet);
              if (sheet.href === address) return true;
              try {
                for (const rule of sheet.cssRules) {
                  if (rule instanceof CSSImportRule && loaded(rule.styleSheet)) return true;
                  if (rule instanceof CSSStyleRule) break;
                }
              } catch (error) {
                if (error.name === 'SecurityError') opaque = true;
              }
              return false;
            }
            if ([...document.styleSheets].some(loaded)) return true;
            if (!opaque || !document.head || new URL(address).origin === location.origin) return false;
            return new Promise(resolve => {
              const link = document.createElement('link');
              link.rel = 'preload';
              link.as = 'style';
              link.crossOrigin = 'anonymous';
              link.referrerPolicy = 'no-referrer';
              link.href = address;
              const pending = globalThis.__xenonPreloads ??= new Set();
              const changed = new MutationObserver(() => finish(false));
              function finish(allowed) {
                if (!pending.delete(cancel)) return;
                changed.disconnect();
                removeEventListener('pagehide', cancel);
                link.onload = link.onerror = null;
                link.removeAttribute('href');
                link.remove();
                resolve(allowed);
              }
              const cancel = () => finish(false);
              pending.add(cancel);
              link.onload = event => finish(event.isTrusted && link.href === address);
              link.onerror = cancel;
              addEventListener('pagehide', cancel, {once: true});
              changed.observe(link, {attributes: true});
              document.head.append(link);
            });
            """, arguments: ["address": address], in: frame, contentWorld: .defaultClient) as? Bool == true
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
