import Foundation
import WebKit
import XenonCore

/// The plain text of a profile's Reading List pages, kept for reading without a connection.
@MainActor @Observable
final class OfflineArticleStore {
    private(set) var saving: Set<UUID> = []
    /// Saves whose parser has read the article. A slow machine can take seconds to launch its page process.
    private(set) var parsed: Set<UUID> = []
    private(set) var failed: Set<UUID> = []
    private let files: OfflineArticles

    init(directory: URL) { files = OfflineArticles(directory: directory) }

    func dispose() async { await files.dispose() }

    func save(_ page: Bookmark, for browser: BrowserStore) async {
        guard browser.profile.readingList.contains(where: { $0.id == page.id && $0.offlineCopy == nil }),
              saving.insert(page.id).inserted else { return }
        failed.remove(page.id)
        defer {
            saving.remove(page.id)
            parsed.remove(page.id)
        }
        do {
            let html = try await files.fetch(page.url)
            // A detached template never loads the page's images or executes its scripts.
            // Only plain article text goes to disk and to the offline viewer.
            let config = WKWebViewConfiguration()
            config.websiteDataStore = .nonPersistent()
            let parser = WKWebView(frame: .zero, configuration: config)
            let result = try await parser.callAsyncJavaScript(#"""
                const template = document.createElement("template");
                template.innerHTML = html;
                const root = template.content;
                root.querySelectorAll("script,style,nav,footer,form,noscript,iframe,template").forEach(el => el.remove());
                const article = root.querySelector("article") || root.querySelector("main") || root;
                const blocks = [...article.querySelectorAll("h1,h2,h3,h4,p,pre,li,blockquote")];
                return blocks.length ? blocks.filter(b => !b.querySelector("p,li"))
                    .map(b => b.textContent.trim()).filter(Boolean).join("\n\n") : article.textContent.trim();
                """#, arguments: ["html": html], in: nil, contentWorld: .defaultClient)
            guard let text = result as? String, !text.isEmpty else { throw URLError(.cannotDecodeContentData) }
            // The parser's page process launches cold, and it is still starting up after a first trivial call
            // answers, so the extraction carries that cost. UI tests time it apart from the write and row update.
            parsed.insert(page.id)
            let copy = try await files.write(text)
            guard !browser.retired, let index = browser.profile.readingList.firstIndex(where: { $0.id == page.id }) else {
                await files.remove(copy)
                return
            }
            browser.profile.readingList[index].offlineCopy = copy
            browser.persist(browser.profile.readingList, key: BrowserStore.Keys.readingList)
        } catch {
            if browser.profile.readingList.contains(where: { $0.id == page.id }) { failed.insert(page.id) }
        }
    }

    func text(_ page: Bookmark, for browser: BrowserStore) async -> String? {
        guard let copy = page.offlineCopy else { return nil }
        if let text = try? await files.text(copy) { return text }
        if browser.profile.readingList.contains(where: { $0.id == page.id && $0.offlineCopy == copy }) {
            removeCopy(page, for: browser)
            failed.insert(page.id)
        }
        return nil
    }

    func removeCopy(_ page: Bookmark, for browser: BrowserStore) {
        guard !browser.retired else { return }
        failed.remove(page.id)
        guard let index = browser.profile.readingList.firstIndex(where: { $0.id == page.id }),
              let copy = browser.profile.readingList[index].offlineCopy else { return }
        browser.profile.readingList[index].offlineCopy = nil
        browser.persist(browser.profile.readingList, key: BrowserStore.Keys.readingList)
        Task { await files.remove(copy) }
    }
}

/// Downloaded articles are private app data, separate from the Files-visible Downloads directory.
private actor OfflineArticles {
    let directory: URL
    private var disposed = false
    init(directory: URL) { self.directory = directory }
    func dispose() { disposed = true }

    func fetch(_ url: URL) async throws -> String {
        guard url.isHTTPOrHTTPS else { throw URLError(.unsupportedURL) }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (data, _) = try await session.boundedData(for: URLRequest(url: url), maxBytes: 8 * 1024 * 1024) {
            ["text/html", "application/xhtml+xml", "text/plain"].contains($0.mimeType ?? "")
        }
        guard let html = String(data: data, encoding: .utf8) else { throw URLError(.cannotDecodeContentData) }
        return html
    }

    func write(_ text: String) throws -> UUID {
        guard !disposed else { throw CancellationError() }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let id = UUID()
        try Data(text.utf8).write(to: directory.appending(path: id.uuidString), options: [.atomic, .completeFileProtection])
        return id
    }

    func text(_ id: UUID) throws -> String {
        try String(contentsOf: directory.appending(path: id.uuidString), encoding: .utf8)
    }

    func remove(_ id: UUID) { try? FileManager.default.removeItem(at: directory.appending(path: id.uuidString)) }
}
