import Foundation
import WebKit
import XenonCore

@MainActor
final class BundledChangelogSchemeHandler: NSObject, WKURLSchemeHandler {
    private let tabShortID: String
    private let isPrivate: Bool
    private var requests: [ObjectIdentifier: Task<Void, Never>] = [:]

    private weak var updates: UpdateNotices?

    init(tabShortID: String, isPrivate: Bool, updates: UpdateNotices? = nil) {
        self.updates = updates
        self.tabShortID = tabShortID
        self.isPrivate = isPrivate
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        guard let tab = webView.uiDelegate as? BrowserTab,
              tab.allowsBundledRequest(urlSchemeTask.request, in: webView) else {
            urlSchemeTask.didFailWithError(URLError(.noPermissionsToReadFile))
            return
        }
        let id = ObjectIdentifier(urlSchemeTask)
        let url = urlSchemeTask.request.url
        requests[id] = Task { [weak tab, weak webView] in
            defer { requests[id] = nil }
            // The distributor lookup can stall. Never hold a local page waiting for it.
            let preview = updates?.preview ?? FeedbackConfiguration.shared.preview
            let isTestFlight = updates?.reports?.installed.map { $0.build.channel == .testflight } ?? BrowserApplication.profile.isTestFlight
            let resource = await Task.detached { () -> ReleaseNotes.BundledResource? in
                guard let url, let directory = FeedbackConfiguration.changelog(preview: preview) else { return nil }
                return ReleaseNotes.bundledResource(for: url, in: directory, isTestFlight: isTestFlight)
            }.value
            guard !Task.isCancelled else { return }
            guard let webView, tab?.allowsBundledRequest(urlSchemeTask.request, in: webView) == true else {
                urlSchemeTask.didFailWithError(URLError(.noPermissionsToReadFile))
                return
            }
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
        let notes = Array(notes)
        Task {
            await PageScripts.load()
            view.callAsyncJavaScript(PageScripts.app.call("ReportedNotes", "expected", "notes", "focus", "build"),
                                     arguments: ["expected": page.absoluteString, "notes": notes, "focus": focus, "build": build],
                                     in: nil, in: .defaultClient, completionHandler: nil)
        }
    }
}
