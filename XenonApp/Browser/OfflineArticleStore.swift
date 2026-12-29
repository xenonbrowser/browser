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
    // One inert document per profile. Calls use local templates, never page navigation or
    // shared DOM state, so concurrent saves cannot replace each other's article.
    @ObservationIgnored private lazy var parser: WKWebView = {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        return WKWebView(frame: .zero, configuration: config)
    }()

    init(directory: URL) { files = OfflineArticles(directory: directory) }

    func dispose() async { await files.dispose() }

    func clearFailure(_ id: UUID) { failed.remove(id) }

    func discard(_ copy: UUID) { Task { await files.remove(copy) } }

    func prune(keeping pages: [Bookmark]?) {
        Task { await files.prune(keeping: pages) }
    }

    func save(_ page: Bookmark, for browser: BrowserStore) async {
        guard browser.profile.readingList.contains(where: { $0.id == page.id && $0.offlineCopy == nil }),
              saving.insert(page.id).inserted else { return }
        clearFailure(page.id)
        defer {
            saving.remove(page.id)
            parsed.remove(page.id)
        }
        do {
            let html = try await files.fetch(page.url)
            // A detached template never loads the page's images or executes its scripts.
            // Only plain article text goes to disk and to the offline viewer.
            await PageScripts.load()
            let result = try await parser.callAsyncJavaScript("return " + PageScripts.app.call("OfflineArticle", "html"),
                                                                arguments: ["html": html], in: nil, contentWorld: .defaultClient)
            guard let text = result as? String, !text.isEmpty else { throw URLError(.cannotDecodeContentData) }
            // The first extraction may launch the parser process. Track it separately from the write.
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
        if let text = try? await files.text(copy), !text.isEmpty { return text }
        if browser.profile.readingList.contains(where: { $0.id == page.id && $0.offlineCopy == copy }) {
            removeCopy(page, for: browser)
            failed.insert(page.id)
        }
        return nil
    }

    func removeCopy(_ page: Bookmark, for browser: BrowserStore) {
        guard !browser.retired else { return }
        clearFailure(page.id)
        guard let index = browser.profile.readingList.firstIndex(where: { $0.id == page.id }),
              let copy = browser.profile.readingList[index].offlineCopy else { return }
        browser.profile.readingList[index].offlineCopy = nil
        browser.persist(browser.profile.readingList, key: BrowserStore.Keys.readingList)
        discard(copy)
    }
}

/// Downloaded articles are private app data, separate from the Files-visible Downloads directory.
private actor OfflineArticles {
    let directory: URL
    private var disposed = false
    // An early save can reach disk before the profile finishes loading its Reading List.
    private var writtenDuringLaunch: Set<UUID>? = []
    init(directory: URL) { self.directory = directory }
    func dispose() { disposed = true }

    func prune(keeping pages: [Bookmark]?) {
        defer { writtenDuringLaunch = nil }
        guard !disposed, let pages, let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
        let kept = Set(pages.compactMap(\.offlineCopy)).union(writtenDuringLaunch ?? [])
        for name in names {
            guard let id = UUID(uuidString: name), !kept.contains(id) else { continue }
            remove(id)
        }
    }

    func fetch(_ url: URL) async throws -> String {
        guard url.isHTTPOrHTTPS else { throw URLError(.unsupportedURL) }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.boundedData(for: URLRequest(url: url), maxBytes: 8 * 1024 * 1024) {
            ["text/html", "application/xhtml+xml", "text/plain"].contains($0.mimeType ?? "")
        }
        return response.decodedWebText(data)
    }

    func write(_ text: String) throws -> UUID {
        guard !disposed else { throw CancellationError() }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let id = UUID()
        try Data(text.utf8).write(to: directory.appending(path: id.uuidString), options: [.atomic, .completeFileProtection])
        writtenDuringLaunch?.insert(id)
        return id
    }

    func text(_ id: UUID) throws -> String {
        try String(contentsOf: directory.appending(path: id.uuidString), encoding: .utf8)
    }

    func remove(_ id: UUID) { try? FileManager.default.removeItem(at: directory.appending(path: id.uuidString)) }
}
