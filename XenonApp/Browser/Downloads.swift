import Foundation
import PassKit
import UserNotifications
import WebKit
import XenonCore

/// One profile's persistent downloads or one private session's WebKit transfers.
@MainActor
final class DownloadStore: NSObject, ObservableObject {
    struct Transfer: Identifiable {
        let id = UUID()
        var name: String
        var download: WKDownload?
        /// The page that asked first. A retry's own view is gone by the time that retry fails.
        weak var page: WKWebView?
        var background: URLSessionDownloadTask?
        var original: URL?
        /// Keep the page's GET in memory only. Neither the background session nor the journal gets its headers.
        var pageRequest: URLRequest?
        var fromForm = false
        /// The site refused an anonymous transfer.
        var needsWebKit = false
        @MainActor var progress: Progress? { background?.progress ?? download?.progress }
        var destination: URL?
        var failure: String?
        var finishing = false

        @MainActor var retryRequest: URLRequest? {
            if let original { return pageRequest ?? URLRequest(url: original) }
            guard !fromForm, let request = download?.originalRequest, request.httpMethod == "GET",
                  request.url?.isHTTPOrHTTPS == true else { return nil }
            return request
        }
    }

    @Published private(set) var transfers: [Transfer] = []
    @Published private(set) var entries: [(file: URL, size: Int)] = []
    var files: [URL] { entries.map(\.file) }
    @Published var completed: URL? { didSet { completion = UUID() } }
    /// Hears of each finished download, with the address it came from.
    var finished: ((URL?) -> Void)?
    /// One finished download. A file can come back under the address of one that was deleted.
    private(set) var completion = UUID()
    static let folder = URL.documentsDirectory.appending(path: "Downloads")
    private nonisolated static let privateRoot = URL.temporaryDirectory.appending(path: "XenonPrivateDownloads")
    // Launch starts this once. The first private reservation waits for it off the UI path,
    // so a slow sweep can never remove files belonging to the new launch.
    static let privateCleanup = Task<Void, Never>.detached(priority: .utility) {
        try? FileManager.default.removeItem(at: privateRoot)
    }
    private let disk: DownloadFiles
    let sessionID: String
    /// The profile's cookies and sign-ins, for retrying a transfer that needs them.
    weak var websiteDataStore: WKWebsiteDataStore?
    /// Hosts that asked an anonymous transfer to sign in. Their later downloads start in WebKit.
    private var challenged = Set<String>()
    private var retries: [Transfer.ID: DownloadRetry] = [:]
    private var disposed = false
    private var connected = false
    private let journal: UserDefaults?
    private var cancelled = Set<Int>()
    private var publishing = 0
    private var eventsFinished = false
    var backgroundCompletion: (() -> Void)? { didSet { finishEvents() } }
    private var createdSession: URLSession?
    private var session: URLSession {
        if let createdSession { return createdSession }
        let config = URLSessionConfiguration.background(withIdentifier: sessionID).withoutStoredData()
        config.sessionSendsLaunchEvents = true
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        createdSession = session
        return session
    }

    private var inventoryRequested = false
    private var inventoryGeneration = 0

    static func identifier(for profileID: UUID?) -> String {
        let id = (Bundle.main.bundleIdentifier ?? "Xenon") + ".downloads." + (profileID?.uuidString ?? "main")
        #if DEBUG && targetEnvironment(simulator)
        // Invalidation is asynchronous. A new delegate must never reconnect to a retiring session.
        if let scenario = BrowserApplication.scenarioID { return id + "." + scenario.uuidString }
        #endif
        return id
    }

    init(directory: URL = DownloadStore.folder, profileID: UUID? = nil, journal: UserDefaults? = nil) {
        disk = DownloadFiles(directory: directory, isPrivate: false)
        let persistent = directory == Self.folder
        sessionID = Self.identifier(for: persistent ? nil : profileID ?? UUID())
        self.journal = persistent ? .standard : journal
        super.init()
    }

    init(privateSession: UUID) {
        disk = DownloadFiles(directory: Self.privateRoot.appending(path: privateSession.uuidString), isPrivate: true)
        sessionID = Self.identifier(for: privateSession)
        journal = nil
        super.init()
    }

    /// Reconnect to system-owned transfers without submitting another request.
    func reconnect() {
        guard !connected, !disposed, let journal else { return }
        connected = true
        let needsWebKit = journal.dictionary(forKey: webKitKey) as? [String: String] ?? [:]
        for (address, message) in journal.dictionary(forKey: sessionID) as? [String: String] ?? [:] {
            guard let url = URL(string: address), BrowserEntry.web(url) else { continue }
            transfers.append(Transfer(name: AddableFile.name(url.lastPathComponent), original: url,
                                      needsWebKit: needsWebKit[address] == message, failure: message))
        }
        Task { [session] in
            for case let task as URLSessionDownloadTask in await session.allTasks where task.state == .running {
                _ = attach(task)
            }
        }
    }

    func dispose() async {
        await retire().value
    }

    /// Revoke access immediately. WebKit cancellation and file removal can finish after the UI moves on.
    func retire() -> Task<Void, Never> {
        disposed = true
        let active = transfers.compactMap(\.download)
        transfers.removeAll()
        inventoryGeneration += 1
        entries.removeAll()
        completed = nil
        retries.removeAll()
        createdSession?.invalidateAndCancel()
        createdSession = nil
        backgroundCompletion?()
        backgroundCompletion = nil
        return Task { [disk] in
            for download in active { _ = await download.cancel() }
            await disk.dispose()
        }
    }

    /// The failures that need WebKit, with their messages. An older version rewrites only `sessionID`'s own entry, so
    /// one that no longer matches belongs to another attempt.
    private var webKitKey: String { sessionID + ".webkit" }

    private func rememberFailures() {
        guard !disposed, let journal else { return }
        var failures: [String: String] = [:]
        var needsWebKit: [String: String] = [:]
        for item in transfers {
            // WebKit's downloads end with Xenon. One that is still running comes back as a failure to retry.
            guard let address = item.original?.absoluteString,
                  let failure = item.failure ?? (item.needsWebKit ? "Xenon closed before this file finished." : nil)
            else { continue }
            failures[address] = failure
            needsWebKit[address] = item.needsWebKit ? failure : nil
        }
        journal.set(failures, forKey: sessionID)
        journal.set(needsWebKit, forKey: webKitKey)
    }

    private static func permitsBackgroundDownload(_ url: URL) -> Bool {
        #if DEBUG && targetEnvironment(simulator)
        // LocalPageFixture listens on an ephemeral loopback port.
        if url.scheme == "http", url.host == "127.0.0.1", url.port != nil { return true }
        #endif
        return url.scheme == "https"
    }

    /// Decide before WebKit sends the request. A form, authenticated page, or response already
    /// being downloaded stays with WebKit. Never copy a tab's headers into a system session.
    func begin(_ request: URLRequest, in view: WKWebView) async -> Bool {
        guard !disk.isPrivate, request.httpMethod == "GET", request.httpBody == nil, request.httpBodyStream == nil,
              let url = request.url, BrowserEntry.web(url), url.query == nil, url.fragment == nil,
              Self.permitsBackgroundDownload(url),
              request.value(forHTTPHeaderField: "Authorization") == nil,
              request.value(forHTTPHeaderField: "Cookie") == nil,
              let host = url.host?.lowercased(), !challenged.contains(host) else { return false }
        let cookies = await view.configuration.websiteDataStore.httpCookieStore.allCookies()
        guard !disposed, !cookies.contains(where: { host.isHost(within: $0.domain) }) else { return false }
        start(url, request: request, page: view)
        return true
    }

    private func start(_ url: URL, request: URLRequest?, page: WKWebView?) {
        let task = session.downloadTask(with: url)
        _ = attach(task, request: request, page: page)
        completed = nil
        task.resume()
    }

    private func attach(_ task: URLSessionDownloadTask, request: URLRequest? = nil, page: WKWebView? = nil) -> Int? {
        guard !disposed, !cancelled.contains(task.taskIdentifier), let url = task.originalRequest?.url else { return nil }
        if let index = transfers.firstIndex(where: { $0.background?.taskIdentifier == task.taskIdentifier }) { return index }
        transfers.append(Transfer(name: AddableFile.name(url.lastPathComponent), page: page, background: task,
                                  original: url, pageRequest: request))
        return transfers.count - 1
    }

    func track(_ download: WKDownload, fromForm: Bool = false) {
        guard !disposed else { download.cancel { _ in }; return }
        let name = download.originalRequest?.url?.lastPathComponent ?? ""
        transfers.append(Transfer(name: AddableFile.name(name), download: download, fromForm: fromForm))
        completed = nil
        download.delegate = self
    }

    func cancel(_ item: Transfer) {
        guard let index = transfers.firstIndex(where: { $0.id == item.id }) else { return }
        guard !transfers[index].finishing else { return }
        let removed = transfers.remove(at: index)
        retries[removed.id] = nil
        rememberFailures()
        guard removed.failure == nil else { return }
        if let task = removed.background {
            cancelled.insert(task.taskIdentifier)
            task.cancel()
        }
        removed.download?.cancel { [weak self] _ in self?.release(removed.destination) }
    }

    func retry(_ item: Transfer) {
        guard item.failure != nil, let request = item.retryRequest,
              let index = transfers.firstIndex(where: { $0.id == item.id }) else { return }
        if let url = item.original, !item.needsWebKit, Self.permitsBackgroundDownload(url) {
            transfers.remove(at: index)
            rememberFailures()
            start(url, request: item.pageRequest, page: item.page)
            return
        }
        let next = Transfer(name: item.name, page: item.page ?? item.download?.webView, original: item.original,
                            pageRequest: item.pageRequest, needsWebKit: item.needsWebKit)
        transfers[index] = next
        rememberFailures()
        completed = nil
        // A closed tab must never turn a private request into a regular navigation. Only a regular page's
        // download has an original address, so that one can use the profile's sign-in.
        let store = (item.original == nil ? nil : websiteDataStore) ?? .nonPersistent()
        retries[next.id] = DownloadRetry(request, from: next.page, store: store) { [weak self] result in
            self?.retries[next.id] = nil
            let index = self?.transfers.firstIndex { $0.id == next.id }
            switch result {
            case .success(let download):
                guard let self, let index else { return download.cancel { _ in } }
                transfers[index].download = download
                download.delegate = self
            case .failure(let error):
                guard let self, let index else { return }
                // Nothing replaced the earlier download, which still has the request to retry.
                transfers[index].download = item.download
                transfers[index].failure = error.localizedDescription
                rememberFailures()
            }
        }
    }

    func refresh() async {
        guard !disposed else { return }
        inventoryRequested = true
        inventoryGeneration += 1
        let generation = inventoryGeneration
        let found = await disk.inventory()
        if generation == inventoryGeneration { entries = found }
    }

    func delete(_ file: URL) async {
        if completed == file { completed = nil }
        await disk.delete(file)
        await refresh()
    }

    private func finishEvents() {
        // An invalidated session never reports its events, so a late handler completes at once.
        guard eventsFinished || disposed, publishing == 0, let completion = backgroundCompletion else { return }
        eventsFinished = false
        backgroundCompletion = nil
        completion()
    }

    private func receive(_ task: URLSessionDownloadTask, result: Result<URL, Error>) {
        guard let index = attach(task), !transfers[index].finishing, transfers[index].failure == nil else {
            if case .success(let file) = result { Task { await disk.discard(file) } }
            return
        }
        let id = transfers[index].id
        let name = task.response?.suggestedFilename ?? transfers[index].name
        let type = task.response?.mimeType
        transfers[index].finishing = true
        publishing += 1
        Task {
            defer { publishing -= 1; finishEvents() }
            do {
                let file = try await disk.publishBackground(result.get(), name: name, mimeType: type)
                guard !disposed else { return }
                let source = transfers.first { $0.id == id }?.original
                transfers.removeAll { $0.id == id }
                completed = file
                finished?(source)
                if inventoryRequested { await refresh() }
                if let journal, NoticeKind.systemDownload.enabled(in: journal) { await notify() }
            } catch {
                guard let current = transfers.firstIndex(where: { $0.id == id }) else { return }
                var failed = transfers[current]
                failed.finishing = false
                failed.failure = error.localizedDescription
                let challengedRequest = (error as? URLError)?.code == .userAuthenticationRequired
                // Only a sign-in challenge applies to later files from this host. Keep its profile-only retry.
                failed.needsWebKit = challengedRequest || (task.response as? HTTPURLResponse)?.statusCode == 403
                if challengedRequest {
                    failed.page = nil
                    failed.pageRequest = nil
                    if let host = failed.original?.host?.lowercased() { challenged.insert(host) }
                }
                transfers[current] = failed
                // The refusal sent no file, so asking again as the page would repeats nothing. WebKit needs Xenon
                // open. In the background, and when WebKit is refused too, the transfer waits for the person.
                if failed.needsWebKit && UIApplication.shared.applicationState != .background { return retry(failed) }
                rememberFailures()
            }
        }
    }

    private func notify() async {
        let center = UNUserNotificationCenter.current()
        guard await center.notificationSettings().authorizationStatus == .authorized else { return }
        let content = UNMutableNotificationContent()
        content.userInfo["downloadSession"] = sessionID
        content.title = "Download complete"
        content.body = "Your file is available in Downloads."
        try? await center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    private func release(_ destination: URL?) {
        guard let destination else { return }
        Task {
            await disk.release(destination)
            if inventoryRequested { await refresh() }
        }
    }

    /// The page a site sends with a failure is not the file.
    private nonisolated static func requireFile(_ response: URLResponse?) throws {
        guard let status = (response as? HTTPURLResponse)?.statusCode, !(200..<300).contains(status) else { return }
        if status == 403 {
            throw URLError(.badServerResponse, userInfo: [NSLocalizedDescriptionKey: "The site refused this download."])
        }
        guard status == 401 else { throw URLError(.badServerResponse) }
        throw URLError(.userAuthenticationRequired, userInfo: [
            NSLocalizedDescriptionKey: "This file needs a sign-in. Sign in on its site, then retry."
        ])
    }

    private func finish(_ download: WKDownload, error: (any Error)? = nil) {
        guard let index = transfers.firstIndex(where: { $0.download === download && $0.failure == nil }) else { return }
        let item = transfers[index]
        func fail(at index: Int, with error: any Error) {
            transfers[index].finishing = false
            transfers[index].failure = error.localizedDescription
            rememberFailures()
        }
        guard error == nil, let file = item.destination else {
            release(item.destination)
            fail(at: index, with: error ?? CocoaError(.fileNoSuchFile))
            completed = nil
            return
        }
        transfers[index].finishing = true
        Task {
            do {
                try await disk.publish(file)
                guard !disposed else { return }
                transfers.removeAll { $0.id == item.id }
                rememberFailures()
                completed = file
                finished?(item.original ?? download.originalRequest?.url)
                if inventoryRequested { await refresh() }
            } catch {
                if let current = transfers.firstIndex(where: { $0.id == item.id }) {
                    fail(at: current, with: error)
                }
            }
        }
    }
}

extension DownloadStore: URLSessionDownloadDelegate {
    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didFinishDownloadingTo location: URL) {
        // The delegate queue owns the temporary file only until this callback returns.
        let result = Result<URL, Error> {
            try Self.requireFile(downloadTask.response)
            let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            try FileManager.default.moveItem(at: location, to: file)
            return file
        }
        DispatchQueue.main.async { self.receive(downloadTask, result: result) }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let task = task as? URLSessionDownloadTask else { return }
        DispatchQueue.main.async {
            if self.cancelled.remove(task.taskIdentifier) == nil, let error { self.receive(task, result: .failure(error)) }
        }
    }

    nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        DispatchQueue.main.async {
            self.eventsFinished = true
            self.finishEvents()
        }
    }
}

extension DownloadStore: WKDownloadDelegate {
    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse,
                  suggestedFilename: String) async -> URL? {
        guard let index = transfers.firstIndex(where: { $0.download === download }) else { return nil }
        transfers[index].name = AddableFile.name(suggestedFilename)
        do {
            try Self.requireFile(response)
            if disk.isPrivate { await Self.privateCleanup.value }
            let (destination, temporary) = try await disk.reserve(suggestedFilename, mimeType: response.mimeType)
            // The user may have cancelled while the disk actor was reserving a name.
            guard let current = transfers.firstIndex(where: { $0.download === download && $0.failure == nil }) else {
                await disk.release(destination)
                return nil
            }
            transfers[current].name = destination.lastPathComponent
            transfers[current].destination = destination
            return temporary
        } catch {
            finish(download, error: error)
            return nil
        }
    }

    func downloadDidFinish(_ download: WKDownload) { finish(download) }

    func download(_ download: WKDownload, didFailWithError error: any Error, resumeData: Data?) {
        finish(download, error: error)
    }
}

/// Asks for a file again as a visit to its address, then keeps the response as a download. WebKit keeps a site's
/// sign-in for visits, and `startDownload(using:)` asks without it. The view never shows or runs a page.
private final class DownloadRetry: NSObject, WKNavigationDelegate {
    private let view: WKWebView
    private let started: (Result<WKDownload, any Error>) -> Void
    /// Turning the response into a download also ends the visit with an error.
    private var responded = false

    /// `store` applies when the page that asked first is gone.
    init(_ request: URLRequest, from page: WKWebView?, store: WKWebsiteDataStore,
         started: @escaping (Result<WKDownload, any Error>) -> Void) {
        let config = page?.configuration ?? WKWebViewConfiguration()
        if page == nil { config.websiteDataStore = store }
        view = WKWebView(frame: .zero, configuration: config)
        view.customUserAgent = page?.customUserAgent
        self.started = started
        super.init()
        view.navigationDelegate = self
        view.load(request)
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        responded = true
        return .download
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        started(.success(download))
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        if !responded { started(.failure(error)) }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        started(.failure(URLError(.networkConnectionLost)))
    }
}

/// A download iOS adds to Wallet, Calendar or Contacts, only once the person confirms it in the system's own sheet.
enum AddableFile: CaseIterable {
    case pass, passes, event, contact

    private var extensions: [String] {
        switch self {
        case .pass: ["pkpass"]
        case .passes: ["pkpasses"]
        case .event: ["ics"]
        case .contact: ["vcf", "vcard"]
        }
    }

    private var mimeTypes: [String] {
        switch self {
        case .pass: ["application/vnd.apple.pkpass"]
        case .passes: ["application/vnd.apple.pkpasses"]
        case .event: ["text/calendar"]
        case .contact: ["text/vcard", "text/x-vcard"]
        }
    }

    init?(file: URL) {
        let type = file.pathExtension.lowercased()
        guard let kind = Self.allCases.first(where: { $0.extensions.contains(type) }) else { return nil }
        self = kind
    }

    /// iOS knows no extension for a pass's type, so a file the server named only by its type keeps it in its name.
    static func name(_ suggested: String, mimeType: String? = nil) -> String {
        // Keep the visible component identical in progress and on disk. Emoji joiners are not controls.
        let component = (suggested as NSString).lastPathComponent
        let scalars = component.unicodeScalars.filter {
            $0.properties.generalCategory != .control && !$0.properties.isBidiControl
        }
        // Inventory skips hidden files. Remove dots after filtering, before type and collision suffixes.
        let clean = String(scalars.drop(while: { $0 == "." }))
        let name = clean.isEmpty || clean == "/" ? "Download" : clean
        guard let type = mimeType?.lowercased(), let kind = allCases.first(where: { $0.mimeTypes.contains(type) }),
              AddableFile(file: URL(filePath: name)) != kind else { return name }
        return name + "." + kind.extensions[0]
    }

    /// The button that opens the system's confirmation, or nil when Xenon can only keep the file.
    @MainActor var action: (title: String, symbol: String)? {
        switch self {
        case .pass: PKAddPassesViewController.canAddPasses() ? ("Add to Wallet", "wallet.pass") : nil
        // ponytail: no public API opens a pass bundle; it stays in Downloads and Files until PassKit offers one.
        case .passes: nil
        case .event: ("Add to Calendar", "calendar.badge.plus")
        case .contact: ("Add to Contacts", "person.crop.circle.badge.plus")
        }
    }
}

/// Opening a saved download: Wallet's own sheet for a pass, otherwise the system preview, which offers Add for an
/// event or a contact. Nothing is added until the person confirms there.
enum DownloadOpening<Pass> {
    case preview(URL)
    case wallet(Pass)
    case failed(String)

    /// `validate` checks a pass's signature. It runs with the file read, off the main actor.
    @MainActor static func of(_ file: URL, canAddPasses: Bool,
                              validate: @escaping @Sendable (Data) throws -> sending Pass) async -> Self {
        // Without Wallet the preview still offers Share, so the pass can reach a device that has it.
        guard AddableFile(file: file) == .pass, canAddPasses else { return .preview(file) }
        return await check(file, validate: validate)
    }

    @concurrent private static func check(_ file: URL,
                                          validate: @Sendable (Data) throws -> sending Pass) async -> sending Self {
        guard let data = try? Data(contentsOf: file) else { return .failed("The pass is no longer in Downloads.") }
        guard let pass = try? validate(data) else { return .failed("This file isn’t a valid Wallet pass.") }
        return .wallet(pass)
    }
}

/// Keeps filesystem operations and in-flight filename reservations in one serial executor.
private actor DownloadFiles {
    let directory: URL
    let isPrivate: Bool
    private var disposed = false
    private var reserved: [URL: URL] = [:]

    func dispose() {
        disposed = true
        for file in reserved.values { discard(file) }
        reserved.removeAll()
        if isPrivate { discard(directory) }
    }

    init(directory: URL, isPrivate: Bool) {
        self.directory = directory
        self.isPrivate = isPrivate
    }

    func inventory() -> [(file: URL, size: Int)] {
        let found = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.creationDateKey, .fileSizeKey], options: .skipsHiddenFiles)) ?? []
        let dated: [(file: URL, date: Date, size: Int)] = found.filter { reserved[$0] == nil }.map { file in
            let values = try? file.resourceValues(forKeys: [.creationDateKey, .fileSizeKey])
            return (file, values?.creationDate ?? .distantPast, values?.fileSize ?? 0)
        }
        let sorted = dated.sorted { left, right in
            if left.date == right.date { return left.file.lastPathComponent < right.file.lastPathComponent }
            return left.date > right.date
        }
        return sorted.map { ($0.file, $0.size) }
    }

    func delete(_ file: URL) {
        guard file.deletingLastPathComponent().standardizedFileURL.path == directory.standardizedFileURL.path,
              reserved[file] == nil else { return }
        try? FileManager.default.removeItem(at: file)
    }

    func reserve(_ suggestedFilename: String, mimeType: String? = nil) throws -> (URL, URL) {
        guard !disposed else { throw CancellationError() }
        let protection: [FileAttributeKey: Any] = isPrivate ? [.protectionKey: FileProtectionType.complete] : [:]
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: protection)
        if isPrivate {
            var folder = directory
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try folder.setResourceValues(values)
        }
        let wanted = AddableFile.name(suggestedFilename, mimeType: mimeType)
        let ext = (wanted as NSString).pathExtension
        let suffix = ext.isEmpty ? "" : "." + ext
        var copy = 1
        var destination: URL
        repeat {
            let counter = copy == 1 ? "" : " \(copy)"
            // A suffix that leaves no room for a stem is itself part of the name to shorten.
            let available = 255 - counter.utf8.count
            let ending = suffix.utf8.count < available ? suffix : ""
            let budget = available - ending.utf8.count
            var room = budget
            let stem = wanted.dropLast(ending.count).prefix { character in
                room -= character.utf8.count
                return room >= 0
            }
            let prefix = stem.isEmpty ? "Download".prefix(budget) : stem
            destination = directory.appending(component: String(prefix) + counter + ending)
            copy += 1
        } while reserved[destination] != nil || FileManager.default.fileExists(atPath: destination.path)
        // WebKit can leave a truncated file at its destination on failure. Publish
        // atomically only after success, without ever deleting a Files user's file.
        let temporary = isPrivate ? directory.appending(path: "." + UUID().uuidString)
                                  : FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        reserved[destination] = temporary
        return (destination, temporary)
    }

    func discard(_ file: URL) { try? FileManager.default.removeItem(at: file) }

    func publishBackground(_ file: URL, name: String, mimeType: String?) throws -> URL {
        defer { discard(file) }
        let (destination, temporary) = try reserve(name, mimeType: mimeType)
        defer { release(destination) }
        try FileManager.default.moveItem(at: file, to: temporary)
        try publish(destination)
        return destination
    }

    func publish(_ destination: URL) throws {
        guard !disposed else { throw CancellationError() }
        guard let temporary = reserved[destination] else { throw CocoaError(.fileNoSuchFile) }
        defer { release(destination) }
        let protection: FileProtectionType = isPrivate ? .complete : .completeUnlessOpen
        try FileManager.default.setAttributes([.protectionKey: protection], ofItemAtPath: temporary.path)
        try FileManager.default.moveItem(at: temporary, to: destination)
    }

    func release(_ destination: URL) {
        if let temporary = reserved.removeValue(forKey: destination) {
            try? FileManager.default.removeItem(at: temporary)
        }
    }
}
