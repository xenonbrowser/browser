import Foundation
import WebKit
import XenonCore

@MainActor
final class BundledChangelogSchemeHandler: NSObject, WKURLSchemeHandler {
    private let tabShortID: String
    private let isPrivate: Bool
    private var requests: [ObjectIdentifier: Task<Void, Never>] = [:]

    init(tabShortID: String, isPrivate: Bool) {
        self.tabShortID = tabShortID
        self.isPrivate = isPrivate
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        let id = ObjectIdentifier(urlSchemeTask)
        let url = urlSchemeTask.request.url
        requests[id] = Task {
            defer { requests[id] = nil }
            // The distributor lookup can stall. Never hold a local page waiting for it.
            let feedback = FeedbackConfiguration.shared
            let preview = feedback.preview
            let isTestFlight = feedback.reports?.installed.map { $0.build.channel == .testflight } ?? BrowserApplication.profile.isTestFlight
            let resource = await Task.detached { () -> ReleaseNotes.BundledResource? in
                guard let url, let directory = FeedbackConfiguration.changelog(preview: preview) else { return nil }
                return ReleaseNotes.bundledResource(for: url, in: directory, isTestFlight: isTestFlight)
            }.value
            guard !Task.isCancelled else { return }
            respond(to: urlSchemeTask, with: resource)
        }
    }

    private func respond(to urlSchemeTask: any WKURLSchemeTask, with resource: ReleaseNotes.BundledResource?) {
        guard let url = urlSchemeTask.request.url, let resource,
              let response = HTTPURLResponse(
                  url: url,
                  statusCode: 200,
                  httpVersion: "HTTP/1.1",
                  headerFields: [
                      "Content-Type": resource.mimeType,
                      "Content-Length": "\(resource.data.count)",
                      "Access-Control-Allow-Origin": "*",
                      "Referrer-Policy": "no-referrer",
                      "Content-Security-Policy": "script-src 'self'; frame-src 'none'; object-src 'none'; base-uri 'none'",
                  ]
              )
        else {
            DiagnosticLog.record("tab[\(tabShortID)] schemeHandler 404 url=\(DiagnosticLog.redacted(urlSchemeTask.request.url, isPrivate: isPrivate))")
            urlSchemeTask.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        DiagnosticLog.record("tab[\(tabShortID)] schemeHandler 200 url=\(DiagnosticLog.redacted(url, isPrivate: isPrivate)) mime=\(resource.mimeType) bytes=\(resource.data.count)")
        urlSchemeTask.didReceive(response)
        urlSchemeTask.didReceive(resource.data)
        urlSchemeTask.didFinish()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {
        requests.removeValue(forKey: ObjectIdentifier(urlSchemeTask))?.cancel()
    }

    /// Personalize only the main document of the installed, bundled release.
    /// Recheck in the isolated world too: WebKit can navigate before execution.
    static func badgeReported(_ notes: some Collection<String>, focus: String, build: String, in view: WKWebView, at page: URL) {
        view.callAsyncJavaScript("""
            if (location.href !== expected || window !== top) return;
            const article = document.querySelector('article.cl-single');
            if (article?.dataset.installed !== build) return;
            const clear = () => article.querySelectorAll('.cl-reported').forEach(badge => badge.remove());
            clear();
            let target;
            for (const row of article.querySelectorAll('.cl-list > li[id]')) {
              if (!notes.includes(row.id)) continue;
              const badge = document.createElement('span');
              badge.className = 'cl-location cl-reported';
              badge.textContent = 'You reported this';
              row.prepend(badge);
              if (row.id === focus) target = row;
            }
            if (target) target.scrollIntoView({block: 'center', behavior: 'instant'});
            window.addEventListener('pagehide', clear, {once: true});
            """, arguments: ["expected": page.absoluteString, "notes": Array(notes), "focus": focus, "build": build],
             in: nil, in: .defaultClient, completionHandler: nil)
    }
}
