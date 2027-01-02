#if !SWIFT_PACKAGE && os(iOS)
import Combine
import Foundation
import SwiftUI
import UIKit
import WebKit
import XCTest
import os
@testable import Xenon
import XenonCore

@MainActor
struct BrowserFixture {
    struct Tab: Codable, Equatable {
        let title: String
        let url: URL?
        let group: UUID?
        let selected: Bool?
        var pinned: Bool?
    }

    private let name = "XenonTests.\(UUID().uuidString)"
    let defaults: RecordingDefaults
    let directory: URL
    let ruleStore: WKContentRuleListStore
    /// Simulate native playback without requiring an audio output on the simulator host.
    let playingMedia = NSHashTable<WKWebView>.weakObjects()
    #if XENON_FEATURE_SYNC
    var syncAccount: @Sendable (SyncService.Hosted, String) -> SyncAccount = SyncModel.keychainAccount
    #endif

    init() throws {
        defaults = try XCTUnwrap(RecordingDefaults(suiteName: name))
        directory = FileManager.default.temporaryDirectory.appending(path: name)
        let rules = directory.appending(path: "Compiled")
        try FileManager.default.createDirectory(at: rules, withIntermediateDirectories: true)
        ruleStore = try XCTUnwrap(WKContentRuleListStore(url: rules))
        defaults.set(Date.distantFuture.timeIntervalSince1970, forKey: "xenon.filters.checked")
        defaults.set(Date.distantFuture.timeIntervalSince1970, forKey: "xenon.filters.linkRulesChecked")
    }

    func browser(
        data: WKWebsiteDataStore = .nonPersistent(),
        filterLists: FilterLists? = nil,
        icons: SiteIcons? = nil,
        kagi: KagiSession = KagiSession(read: { nil }, write: { _ in }),
        authenticateOwner: @escaping @MainActor (String) async -> Bool = { _ in false },
        handLink: @escaping @MainActor (URL, LinkApp?) async -> Bool = { _, _ in false },
        redirect: @escaping @MainActor (URL) async -> URL? = { _ in nil }
    ) async -> BrowserStore {
        let browser = launch(data: data, filterLists: filterLists, icons: icons, kagi: kagi,
                             authenticateOwner: authenticateOwner, handLink: handLink, redirect: redirect)
        await browser.tabManager.finishRestoration()
        return browser
    }

    func launch(
        sceneID: String = "single",
        supportsMultipleScenes: Bool = true,
        sharing: BrowserStore? = nil,
        updates: UpdateNotices? = nil,
        systemLibrary: SystemLibrary? = nil,
        downloads: DownloadStore = DownloadStore(),
        support: SupportStore? = nil,
        clock: any Clock<Duration> = ContinuousClock(),
        network: NetworkPath = NetworkPath(),
        heldAppScan: (started: XCTestExpectation, release: XCTestExpectation, apps: Set<String>)? = nil,
        data: WKWebsiteDataStore = .nonPersistent(),
        filterLists: FilterLists? = nil,
        icons: SiteIcons? = nil,
        kagi: KagiSession = KagiSession(read: { nil }, write: { _ in }),
        authenticateOwner: @escaping @MainActor (String) async -> Bool = { _ in false },
        handLink: @escaping @MainActor (URL, LinkApp?) async -> Bool = { _, _ in false },
        redirect: @escaping @MainActor (URL) async -> URL? = { _ in nil }
    ) -> BrowserStore {
        let profile = sharing?.profile ?? BrowserStore.Profile(
            updates: updates, defaults: defaults, cachesDirectory: directory, supportsMultipleScenes: supportsMultipleScenes,
            kagiSession: kagi, clock: clock, network: network, websiteDataStore: data,
            siteIcons: icons ?? SiteIcons(directory: directory.appending(path: "Icons"), fetch: { _ in nil }),
            support: support ?? SupportStore(defaults: defaults),
            filterLists: filterLists ?? FilterLists(defaults: defaults, directory: directory.appending(path: "Fetched"),
                                                     bundled: [:], store: ruleStore,
                                                     // Removing the fixture clears the check date that holds back downloads.
                                                     fetch: { _ in throw URLError(.notConnectedToInternet) }),
            systemLibrary: systemLibrary, downloads: downloads, supportDirectory: directory,
            requestPlaybackState: { [playingMedia] view, reply in
                if playingMedia.count == 0 {
                    // WebKit suspends a page that is off screen. A loaded host can take longer than a wait to wake it.
                    XCTAssertNotNil(view.window, """
                        Keep \(view.url?.path ?? "the page") on screen while WebKit answers its playback check
                        """)
                    BrowserStore.Profile.webKitPlaybackState(view, reply)
                } else {
                    reply(playingMedia.contains(view) ? .playing : .none)
                }
            },
            scanApps: {
                guard let heldAppScan else { return await LinkApp.installed() }
                heldAppScan.started.fulfill()
                guard await XCTWaiter().fulfillment(of: [heldAppScan.release], timeout: 15) == .completed else {
                    XCTFail("Installed-app scan was never released")
                    return []
                }
                return heldAppScan.apps
            },
            handLink: handLink, redirect: redirect,
            authenticateOwner: authenticateOwner
        )
        #if XENON_FEATURE_SYNC
        if sharing == nil { profile.reachAccounts(by: syncAccount) }
        #endif
        return profile.connect(sceneID)
    }

    func write(_ value: some Encodable, key: String) throws {
        defaults.set(try JSONEncoder().encode(value), forKey: key)
    }

    func read<T: Decodable>(_ type: T.Type, key: String) throws -> T {
        if BrowserStore.Keys.library.contains(key) {
            let file = directory.appending(path: "Library/\(key).json")
            return try JSONDecoder().decode(type, from: Data(contentsOf: file))
        }
        return try JSONDecoder().decode(type, from: XCTUnwrap(defaults.data(forKey: key)))
    }

    /// Routing alone needs a catalog entry, without creating or erasing another WebKit store.
    func routingProfiles(original: BrowserStore.Profile, alternative: UUID) throws -> BrowserProfiles {
        var catalog = ProfileCatalog()
        catalog.ids.insert(alternative)
        try write(catalog, key: "browser.profiles.v1")
        return BrowserProfiles(original: original, support: directory)
    }

    /// A downloaded file in a profile's own folder.
    func profileFile(_ id: UUID) throws -> URL {
        let folder = directory.appending(path: "Profiles/\(id.uuidString)/Downloads")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "file.txt")
        try Data("file".utf8).write(to: file)
        return file
    }

    /// Removed profiles whose cleanup is unfinished, as a restart would read them.
    func removalMarkers() throws -> Set<UUID> {
        let catalog = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(defaults.data(forKey: "browser.profiles.v1"))) as? [String: Any])
        return Set((catalog["removing"] as? [String] ?? []).compactMap(UUID.init(uuidString:)))
    }

    /// The saved browsing totals, added up so a test that runs across midnight reads the same.
    func totals(of browser: BrowserStore) async throws -> (counts: [String: Int], sites: Set<String>) {
        await browser.profile.saveTotals()
        struct Day: Decodable {
            let counts, sites: [String: Int]
            let failuresBySite: [String: [String: Int]]?
        }
        let folder = directory.appending(path: "Totals")
        let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? []
        let days = try files.filter { $0.pathExtension == "json" }
            .flatMap { try JSONDecoder().decode([String: Day].self, from: Data(contentsOf: $0)).values }
        var names = Set(days.flatMap(\.sites.keys))
        for day in days { if let failures = day.failuresBySite { names.formUnion(failures.keys) } }
        return (days.reduce(into: [:]) { $0.merge($1.counts, uniquingKeysWith: +) }, names)
    }

    func remove() {
        defaults.removePersistentDomain(forName: name)
        try? FileManager.default.removeItem(at: directory)
    }
}

extension BrowserProfiles {
    // Most hosted fixtures start at an already selected scene. Seed its routing
    // metadata before connecting it. Cold launch uses the app initializer.
    convenience init(original: BrowserStore.Profile, support: URL,
                     credentials: @escaping (UUID) -> KagiSession = KagiSession.device(for:)) {
        self.init(original: original, support: support, routing: Self.routing(in: original.defaults), credentials: credentials)
    }
}

extension BrowserStore.Profile {
    /// Waits for the widget to get the last change. Defaults and StoreKit access are both noticed one turn of the main queue later.
    func widgetPainted() async {
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        await painting?.value
    }
}

extension BrowserSessionTestCase {
    /// Exercise the native recovery policy after the isolated observer has resolved the address.
    @MainActor func reportBlockedPopUp(_ address: String? = nil, in view: WKWebView) async throws {
        _ = try await view.callAsyncJavaScript("""
            webkit.messageHandlers.xenonBlockedPopUp.postMessage(address || new URL('/receipt', location.href).href)
            """, arguments: ["address": address ?? ""], contentWorld: .defaultClient)
    }

    @MainActor func assertPageTools(_ tab: BrowserTab, for page: URL,
                                    file: StaticString = #filePath, line: UInt = #line) async throws {
        XCTAssertTrue(tab.canCaptureScreenshot, "Full Page Screenshot", file: file, line: line)
        XCTAssertEqual(tab.continuationURL, page, "Share Web Page and Handoff", file: file, line: line)
        let view = try XCTUnwrap(tab.loadedWebView)
        try await reportBlockedPopUp(in: view)
        XCTAssertEqual(tab.popUps.blockedPopUps.recent.first?.url, page.appending(path: "receipt"),
                       "Blocked pop-up recovery", file: file, line: line)
    }

    /// Use the real chrome, with the same window and defaults for its sheets. Never leave
    /// accessibility automation on or a presented controller in front of the next test.
    func withBrowserWindow(buttons: String = "handle,tabs", privateTab: Bool = false,
                           largeText: Bool = false, articlePath: String? = nil, forMenus: Bool = false,
                           prepare: (BrowserFixture) throws -> Void = { _ in },
                           configure: (BrowserStore) throws -> Void = { _ in },
                           check: (BrowserStore, UIWindow) async throws -> Void) async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        // Start from the installed version, so an upgrade highlight cannot cover
        // a restored regular page or take the sheet reserved for a feedback tip.
        fixture.defaults.set(BrowserStore.version, forKey: BrowserStore.Keys.version)
        fixture.defaults.set(true, forKey: "xenon.walkthrough.seen")
        fixture.defaults.set(true, forKey: "xenon.defaultBrowser.offerDone")
        fixture.defaults.set(true, forKey: DesktopSites.retiredKey)
        fixture.defaults.set(false, forKey: ToolbarOptions.suggestionsKey)
        fixture.defaults.set(false, forKey: ToolbarOptions.bottomKey)
        fixture.defaults.set(buttons, forKey: ToolbarButton.key)
        try prepare(fixture)
        // Overlap the rule lookup with restoration and WebKit's first process.
        let browser = fixture.launch()
        browser.privacy.startContentRules()
        await browser.tabManager.finishRestoration()
        if privateTab, articlePath == nil { browser.tabManager.newTab(isPrivate: true).wantsAddressFocus = false }
        await browser.privacy.prepareContentRules()
        // Open directly at the fixture URL so a blank tab never requests the address keyboard.
        let page = try articlePath.map { _ in try article() }
        defer { withExtendedLifetime(page) {} }
        if let page, let articlePath {
            let tab = browser.tabManager.newTab(isPrivate: privateTab, url: try page.url(articlePath))
            guard await completedNavigation(of: tab, action: { _ = tab.displayWebView() }) else { return }
        }
        try configure(browser)
        browser.returnToForeground()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let profiles = BrowserProfiles(original: browser.profile, support: fixture.directory)
        // Menu presentation needs a key window, without the unrelated foreground app scan.
        let presentsMenus = forMenus || articlePath != nil
        let root = BrowserRootView(windowScene: scene)
            .environmentObject(profiles)
            .environment(\.scenePhase, presentsMenus ? .inactive : .active)
            .environment(\.dynamicTypeSize, largeText ? .accessibility5 : .large)
        try await withPublishedView(root, of: browser, fixture, key: presentsMenus) { window in
            try await check(browser, window)
        }
    }

    func withPublishedView(_ view: some View, of browser: BrowserStore, _ fixture: BrowserFixture, key: Bool = false,
                           check: (UIWindow) async throws -> Void) async throws {
        let stop = try publishAccessibility()
        defer { stop() }
        let window = try showingInFront(view, of: browser, fixture)
        // Match the simulator's fast-motion window for state checks. Leave
        // SwiftUI's transactions and the app's own window untouched.
        window.layer.speed = 3
        let restore = key ? makingKey(window) : nil
        defer {
            window.rootViewController?.dismiss(animated: false)
            if let restore { restore() }
            else {
                window.isHidden = true
                window.rootViewController = nil
            }
        }
        try await check(window)
    }

    func article(title: String = "Reading fixture") throws -> LocalPageFixture {
        try LocalPageFixture { path in
            if path == "/reader-auto" {
                return ("text/html", Data("<title>\(title)</title>\(LocalPageFixture.readerArticle)".utf8))
            }
            guard path == "/" else { return nil }
            return ("text/html", Data("""
                <!doctype html><meta name="viewport" content="width=device-width,initial-scale=1">
                <title>\(title)</title><style>body{margin:0;height:300vh}</style>
                <main>Long article</main>
                """.utf8))
        }
    }

    @discardableResult
    func loadArticle(_ page: LocalPageFixture, in tab: BrowserTab) async throws -> WKWebView {
        let view = tab.displayWebView()
        let address = try page.url()
        guard await completedNavigation(of: tab, action: { tab.load(address) }) else { throw CancellationError() }
        try await checkArticle(in: tab)
        return view
    }

    func checkArticle(in tab: BrowserTab) async throws {
        let view = try XCTUnwrap(tab.loadedWebView)
        let article = try await view.evaluateJavaScript("document.querySelector('main')?.innerText")
        XCTAssertEqual(article as? String, "Long article")
    }

    /// Shows `content` in a window in front, as a scene in the app would.
    func showingInFront(_ content: some View, of browser: BrowserStore, _ fixture: BrowserFixture) throws -> UIWindow {
        let root = content.environment(\.scenePhase, .active).environment(browser)
            .environmentObject(BrowserScene()).defaultAppStorage(fixture.defaults)
        let window = try hosting(UIHostingController(rootView: root))
        window.layoutIfNeeded()
        return window
    }

    func publishAccessibility() throws -> () -> Void {
        try HostedAccessibility.publishAccessibility()
    }

    func elements(in root: NSObject, firstOnly: Bool = false, matching matches: (NSObject) -> Bool) -> [NSObject] {
        HostedAccessibility.elements(in: root, firstOnly: firstOnly, matching: matches)
    }

    func accessible(_ name: String, in root: NSObject, prefix: Bool = false,
                    matching: (NSObject) -> Bool = { _ in true }) -> NSObject? {
        HostedAccessibility.element(name, in: root, prefix: prefix, matching: matching)
    }

    @discardableResult
    func control(_ name: String, in root: NSObject, prefix: Bool = false,
                 matching: @escaping (NSObject) -> Bool = { _ in true },
                 file: StaticString = #filePath, line: UInt = #line) async throws -> NSObject {
        var match: NSObject?
        try await rendered(name, file: file, line: line) {
            // Whether UIKit names a menu picker by its title alone varies with the tests that ran before.
            match = self.accessible(name, in: root, prefix: prefix, matching: matching)
                ?? HostedAccessibility.picker(name, in: root, matching: matching)
            return match != nil
        }
        return try XCTUnwrap(match, name, file: file, line: line)
    }

    func activate(_ name: String, in root: NSObject, file: StaticString = #filePath, line: UInt = #line) async throws {
        let button = try await control(name, in: root, file: file, line: line)
        XCTAssertTrue(button.accessibilityActivate(), "Could not activate \(name)", file: file, line: line)
    }
}

extension XCTestCase {
    /// Recheck on display refreshes. A stalled display still fails under the host ceiling.
    @MainActor func rendered(_ description: String, timeout: TimeInterval = 15,
                             file: StaticString = #filePath, line: UInt = #line,
                             _ ready: @escaping @MainActor () -> Bool) async throws {
        if ready() { return }
        let drawn = expectation(description: description)
        let watch = Task { @MainActor in
            defer { drawn.fulfill() }
            while !Task.isCancelled {
                if ready() { return }
                await ScreenRefreshes.wait(1)
            }
        }
        defer { watch.cancel() }
        guard await XCTWaiter().fulfillment(of: [drawn], timeout: timeout) == .completed else {
            XCTFail("Did not render \(description)", file: file, line: line)
            throw CancellationError()
        }
        await watch.value
    }

    /// Runs `action` once, as `value` is about to change. That is the moment SwiftUI marks a view reading it for redrawing.
    @MainActor func onNextChange<T>(of value: @autoclosure () -> T, _ action: @escaping @MainActor () -> Void) -> AnyCancellable {
        nonisolated(unsafe) let change = PassthroughSubject<Void, Never>()
        withObservationTracking { _ = value() } onChange: { change.send() }
        return change.first().sink { MainActor.assumeIsolated(action) }
    }

    /// Light unless a test asks otherwise: Dark Pages follows the window, so the host's own appearance never decides a result.
    @MainActor func showing(_ view: WKWebView, style: UIUserInterfaceStyle = .light) throws -> UIWindow {
        let host = UIViewController()
        host.view = view
        return try hosting(host, style: style)
    }

    @MainActor func hosting(_ host: UIViewController, style: UIUserInterfaceStyle = .light) throws -> UIWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.overrideUserInterfaceStyle = style
        window.isHidden = false
        return window
    }

    /// Mount synchronously so the opening frame can be sampled before WebKit answers.
    @MainActor func mountOverview(of browser: BrowserStore, in fixture: BrowserFixture, flying: BrowserTab? = nil,
                                  appeared: @escaping () -> Void = {}) throws -> UIWindow {
        let page = try XCTUnwrap(browser.tabManager.selectedTab).set
        // The host can resize after mounting. Use its own bounds even before scene activation.
        let overview = GeometryReader { space in
            TabOverview(workspace: BrowserLayout(size: space.size, division: nil, split: false),
                        band: nil, pageInsets: EdgeInsets(), addressEdge: .bottom, addressRoom: 0,
                        covers: .constant(flying == nil), openSettings: { _ in }, close: {}, page: page, flying: flying)
        }
        return try hosting(UIHostingController(rootView: overview.onAppear(perform: appeared)
            .environment(browser).defaultAppStorage(fixture.defaults)))
    }

    /// Shows the tab overview on the page of the selected tab, and returns once it has appeared.
    @MainActor func showingOverview(of browser: BrowserStore, in fixture: BrowserFixture) async throws -> UIWindow {
        let drawn = expectation(description: "Overview appeared")
        let window = try mountOverview(of: browser, in: fixture) { drawn.fulfill() }
        await fulfillment(of: [drawn], timeout: 15)
        window.layoutIfNeeded()
        return window
    }

    /// Shows a test's window as the key one, so its page can hold focus. Call the result in a `defer`: it takes the
    /// window away and makes the app's own window key again, which later tests in this process look for.
    @MainActor func makingKey(_ window: UIWindow) -> @MainActor () -> Void {
        let previous = window.windowScene?.keyWindow
        window.makeKeyAndVisible()
        return {
            window.endEditing(true)
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
        }
    }

    /// Waits for a server's question about the page being opened, then presses Cancel.
    @MainActor func cancelServerSignIn(of tab: BrowserTab, in window: UIWindow) async throws {
        defer { tab.dialogs.cancelPanel() }
        try await rendered("Server sign-in alert") {
            window.rootViewController?.presentedViewController is UIAlertController
        }
    }

    /// Observe the response and publication before acting. WebKit can restore the original address last.
    @MainActor func observeDownload(_ downloads: DownloadStore, in tab: BrowserTab, returningTo page: URL,
                                    from server: LocalPageFixture, path: String,
                                    file: StaticString = #filePath, line: UInt = #line,
                                    action: @MainActor () async throws -> Void) async throws {
        let view = try XCTUnwrap(tab.loadedWebView)
        let sent = server.nextResponse(for: path)
        let done = XCTestExpectation(description: "The file was published and WebKit restored the page")
        let observer = downloads.$completed.combineLatest(view.publisher(for: \.url))
            .first { file, address in file != nil && address == page }
            .sink { _ in done.fulfill() }
        tab.downloads = downloads
        defer {
            observer.cancel()
            tab.downloads = nil
            if view.isLoading { view.stopLoading() }
            // Removing the observer alone leaves the background session retrying a retired fixture.
            for transfer in downloads.transfers { downloads.cancel(transfer) }
        }

        let start = server.mark("download action")
        try await action()
        let result = await XCTWaiter().fulfillment(of: [sent, done], timeout: 15)
        guard result == .completed else {
            let traffic = server.traffic(path)
            let stage = if traffic.requests == 0 { "no complete request" }
                else if traffic.responses == 0 { "response unfinished" }
                else if downloads.completed == nil { "file unpublished" }
                else { "page address not restored" }
            XCTFail("Download stalled: \(stage). \(server.trace(from: start))", file: file, line: line)
            return
        }
        XCTAssertEqual(view.url, page, file: file, line: line)
        XCTAssertTrue(downloads.transfers.isEmpty, file: file, line: line)
    }

    /// Waits off the main actor, so a fixture can hold a response until the test has looked at the page.
    nonisolated static func signalled(_ semaphore: DispatchSemaphore) -> Bool {
        semaphore.wait(timeout: .now() + 15) == .success
    }

    @discardableResult
    @MainActor func completedNavigation(of tab: BrowserTab, action: @escaping @MainActor () throws -> Void,
                                        file: StaticString = #filePath, line: UInt = #line) async rethrows -> Bool {
        try await completedNavigation(of: tab, action: action, during: {}, file: file, line: line)
    }

    /// `during` runs after the navigation starts and before it finishes. The navigation's ceiling starts once the
    /// page's web content process answers, and a timeout names the stage that stalled. Returns whether the browser
    /// finished the navigation: a test that next edits state the tab still has to set up stops when it did not.
    @discardableResult
    @MainActor func completedNavigation(of tab: BrowserTab, action: @escaping @MainActor () throws -> Void,
                                        during: @MainActor () async throws -> Void,
                                        file: StaticString = #filePath, line: UInt = #line) async rethrows -> Bool {
        let finished = XCTestExpectation(description: "The browser processed the page's navigation")
        let record = tab.standIn.onNavigation
        tab.standIn.onNavigation = { tab, url, title, countsAsVisit in
            record?(tab, url, title, countsAsVisit)
            finished.fulfill()
        }
        defer { tab.standIn.onNavigation = record }
        try action()
        if let view = tab.loadedWebView {
            guard await pageProcessAnswers(view, file: file, line: line) else { return false }
        }
        try await during()
        guard await XCTWaiter().fulfillment(of: [finished], timeout: 15) != .completed else { return true }
        let stage = switch tab.pageError {
        case let error? where error.kind == .crashed: "its web content stopped: \(error.rawMessage)"
        case let error?: "the browser showed an error: \(error.rawMessage)"
        case nil: "its page process answered, but the browser never finished the navigation"
        }
        XCTFail("The browser did not process the page's navigation within 15 s: \(stage)", file: file, line: line)
        return false
    }

    /// A loaded runner can take longer than a navigation's ceiling to launch WebKit's web content process. Wait for
    /// the page's process to answer under its own ceiling, so a stalled launch reads as host load, not the browser.
    @discardableResult
    @MainActor func pageProcessAnswers(_ view: WKWebView, file: StaticString = #filePath, line: UInt = #line) async -> Bool {
        do {
            // The ceiling reports its own failure.
            guard let answer = try await underHostCeiling("WebKit did not launch the page's web content process",
                                                          file: file, line: line, {
                try await view.evaluateJavaScript("0") as? Int
            }) else { return false }
            XCTAssertEqual(answer, 0, "The page's web content process gave the wrong answer", file: file, line: line)
            return answer == 0
        } catch {
            XCTFail("The page's web content process could not answer: \(error)", file: file, line: line)
            return false
        }
    }

    /// Waits for `work` under the shared 15 s ceiling. A host too loaded to finish it, such as one that runs or draws no
    /// frame of a page, fails naming the stage that stalled instead of holding the test until the host catches up.
    @MainActor func underHostCeiling<T: Sendable>(_ stalled: String, file: StaticString = #filePath, line: UInt = #line,
                                                  _ work: @escaping @MainActor () async throws -> T) async throws -> T? {
        let task = Task { try await work() }
        let finished = XCTestExpectation(description: stalled)
        Task {
            _ = await task.result
            finished.fulfill()
        }
        guard await XCTWaiter().fulfillment(of: [finished], timeout: 15) == .completed else {
            XCTFail("Host load: \(stalled) within 15 s", file: file, line: line)
            return nil
        }
        return try await task.value
    }
}

/// Waits for the screen to refresh, which is what an animation is drawn on.
@MainActor final class ScreenRefreshes: NSObject {
    private var left: Int
    private let done: CheckedContinuation<Void, Never>

    private init(_ count: Int, done: CheckedContinuation<Void, Never>) {
        (left, self.done) = (count, done)
    }

    static func wait(_ count: Int) async {
        await withCheckedContinuation { done in
            CADisplayLink(target: ScreenRefreshes(count, done: done), selector: #selector(refreshed)).add(to: .main, forMode: .common)
        }
    }

    @objc private func refreshed(_ link: CADisplayLink) {
        left -= 1
        guard left == 0 else { return }
        link.invalidate()
        done.resume()
    }
}

final class RecordingDefaults: UserDefaults, @unchecked Sendable {
    private let lock = NSLock()
    var beforeLibraryRead: (@Sendable () -> Void)?
    /// Runs before the saved settings are read off the main thread.
    var beforeSettingsRead: (@Sendable () -> Void)?
    /// Runs before the first window's saved tabs are read off the main thread.
    var beforeSessionRead: (@Sendable () -> Void)?
    /// Hold a disconnected window's first reply after reading the old bytes.
    var afterClosedRead: (@Sendable () -> Void)?
    private(set) var readLibraryOnMain = false
    private(set) var launchReadsOnMain: Set<String> = []
    private(set) var historyReads = 0

    override func data(forKey key: String) -> Data? {
        if Thread.isMainThread, [BrowserStore.Keys.preferences, BrowserStore.Keys.unrecordedSites,
            BrowserStore.Keys.shieldExceptions, BrowserStore.Keys.searches, BrowserStore.Keys.sites,
            BrowserStore.Keys.links, BrowserStore.Keys.groups, BrowserStore.Keys.recentlyClosed,
            "xenon.filters.snapshot"].contains(key) { launchReadsOnMain.insert(key) }
        if key == "browser.history.v1" {
            lock.withLock { historyReads += 1 }
            if Thread.isMainThread { readLibraryOnMain = true }
        }
        if key == "browser.bookmarks.v1" {
            if Thread.isMainThread { readLibraryOnMain = true }
            else { beforeLibraryRead?() }
        }
        if key == BrowserStore.Keys.preferences, !Thread.isMainThread { beforeSettingsRead?() }
        if key == "browser.session.v1", !Thread.isMainThread { beforeSessionRead?() }
        let data = super.data(forKey: key)
        if key.hasPrefix(BrowserStore.Keys.recentlyClosed + "."), !Thread.isMainThread {
            let reply = lock.withLock {
                defer { afterClosedRead = nil }
                return afterClosedRead
            }
            reply?()
        }
        return data
    }

    private var strengthReads = 0
    var hapticStrengthReads: Int { lock.withLock { strengthReads } }

    override func string(forKey key: String) -> String? {
        if key == BrowserHaptics.Strength.key { lock.withLock { strengthReads += 1 } }
        return super.string(forKey: key)
    }

    private var writes: [String: Int] = [:]
    private let fixtureName: String

    init?(suiteName: String) {
        fixtureName = suiteName
        super.init(suiteName: suiteName)
    }

    override func double(forKey key: String) -> Double {
        // The scheme's argument domain applies to the hosted app only.
        (persistentDomain(forName: fixtureName)?[key] as? NSNumber)?.doubleValue ?? 0
    }

    override func set(_ value: Any?, forKey defaultName: String) {
        super.set(value, forKey: defaultName)
        lock.withLock { writes[defaultName, default: 0] += 1 }
    }

    func writeCount(_ key: String) -> Int { lock.withLock { writes[key, default: 0] } }
}
#endif
