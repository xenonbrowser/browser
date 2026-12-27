import FeedbackIntakeClient
import SwiftUI
import XCTest
@testable import Xenon
@testable import XenonCore

/// One disposable profile and scene, shared by any screens mounted in this test.
@MainActor
final class HostedBrowser {
    private unowned let test: HostedView
    let fixture: BrowserFixture
    let browser: BrowserStore
    let profiles: BrowserProfiles
    let scene: BrowserScene
    let feedback: XenonFeedbackStore
    let syncPreview: SyncPreview
    var defaults: UserDefaults { fixture.defaults }
    var support: SupportStore { browser.profile.support }

    init(in test: HostedView, feedbackPreview: FeedbackPreview? = nil, syncPreview: SyncPreview = SyncPreview(),
         prepare: (BrowserFixture) throws -> Void = { _ in }) async throws {
        let fixture = try BrowserFixture()
        self.fixture = fixture
        self.test = test
        self.syncPreview = syncPreview
        test.addTeardownBlock { @MainActor in fixture.remove() }
        let defaults = fixture.defaults
        defaults.set(BrowserStore.version, forKey: BrowserStore.Keys.version)
        defaults.set(true, forKey: "xenon.walkthrough.seen")
        defaults.set(true, forKey: "xenon.defaultBrowser.offerDone")
        defaults.set(false, forKey: ToolbarOptions.suggestionsKey)
        SyncService.Hosted.simulated.save(in: defaults)
        defaults.set("2026-06-01T12:00:00Z", forKey: "xenon.appearance.previewDate")
        try prepare(fixture)

        let device = SyncProfileTests.Device(service: syncPreview)
        let icons = IconHost()
        let folder = fixture.directory.appending(path: "Downloads")
        browser = fixture.launch(downloads: DownloadStore(directory: folder, journal: defaults),
                                 support: SupportStore(defaults: defaults, application: { icons }),
                                 syncAccount: device.connect)
        profiles = BrowserProfiles(original: browser.profile, support: fixture.directory,
                                   credentials: { _ in KagiSession(read: { nil }, write: { _ in }) })
        test.addTeardownBlock { @MainActor [profiles] in
            try await profiles.disposeForTesting(downloadsFolder: folder)
        }
        scene = BrowserScene(profiles: profiles, sessionID: "single")
        feedback = try Self.composer(feedbackPreview, fixture: fixture)
        await browser.tabManager.finishRestoration()
        browser.tabManager.selectedTab?.wantsAddressFocus = false
    }

    private static func composer(_ preview: FeedbackPreview?, fixture: BrowserFixture) throws -> XenonFeedbackStore {
        let directory = fixture.directory.appending(path: "Feedback")
        let diagnostics = FeedbackDiagnosticStore(directory: directory.appending(path: "Diagnostics"))
        guard let preview else {
            return XenonFeedbackStore(endpoint: nil, defaults: fixture.defaults, directory: directory, diagnosticStore: diagnostics)
        }
        let endpoint = try XCTUnwrap(FeedbackEndpoint.parse(origin: "https://feedback.invalid", appId: XenonFeedbackStore.appId))
        let transport: FeedbackClient.Transport = { try await preview.respond($0) }
        let reports = FeedbackReports(client: FeedbackClient(endpoint: endpoint, transport: transport),
                                      publishers: ["preview": preview.pin], directory: directory.appending(path: "Reports"),
                                      receipts: InMemoryFeedbackReceiptStore())
        return XenonFeedbackStore(endpoint: endpoint, transport: transport, device: preview, defaults: fixture.defaults,
                                  directory: directory, diagnosticStore: diagnostics, reports: reports)
    }

    enum Screen {
        case browser, settings(SettingsPage? = nil), toolbar(Binding<ToolbarButton.Order>)
        case highlights([ReleaseNotes.Highlight]), walkthrough, feedback(XenonFeedbackMode? = nil)
        case reports, sync(SyncGuide.Start), overview, library(BrowserSheet), newTab, siteSettings, connection
    }

    /// Use the smallest real surface that owns the behavior. A site test loads its page before mounting.
    @discardableResult
    func mount(_ screen: Screen, variant: HostedVariant = .init()) throws -> UIWindow {
        let tab = browser.tabManager.selectedTab
        let size = variant.size
        func show<Content: View>(_ view: Content) throws -> UIWindow { try mount(view, variant: variant) }
        switch screen {
        case .browser:
            return try show(BrowserRootView(windowScene: nil, feedbackStore: feedback))
        case .settings(let page):
            return try show(SettingsView(page: page, onShowPage: {}, onShowReleaseNotes: {}, reports: feedback.reports))
        case .toolbar(let order):
            let placement = BrowserLayout.controls(pane: size, lane: nil, addressAtTop: false, atBottom: false,
                                                   beside: false, onRight: true, fraction: 0.5, handle: true) { room, _ in
                min(room, order.wrappedValue.pinned.count)
            }
            return try show(ToolbarEditor(order: order, pane: size, placement: placement, editing: true,
                                          drag: .zero, done: {}) { EmptyView() })
        case .highlights(let highlights):
            return try show(XCTUnwrap(WhatsNewSheet(highlights: highlights), "Supply at least one highlight"))
        case .walkthrough:
            return try show(OnboardingWalkthrough())
        case .feedback(let mode):
            let metrics = variant.browserWindow
            let sheet = FeedbackModalView(store: feedback, tab: tab, initialMode: mode, fromPrivate: tab?.isPrivate == true) { [browser] page in
                XenonDiagnosticsSnapshot(of: page, in: browser, window: metrics, folded: false, layouts: LayoutPreferences())
            }
            return try show(sheet)
        case .reports:
            let reports = try XCTUnwrap(feedback.reports, "Supply a FeedbackPreview to mount My Reports")
            return try show(NavigationStack { MyReportsView(reports: reports) })
        case .sync(let start):
            return try show(SyncGuide(sync: browser.profile.sync, start: start))
        case .overview:
            return try show(TabOverview(supportsSplit: !variant.compact, band: nil, pageInsets: EdgeInsets(),
                                        addressEdge: .bottom, addressRoom: 0, covers: .constant(true),
                                        openSettings: { _ in }, close: {}, page: tab?.set))
        case .library(let selection):
            return try show(LibraryView(selection: selection, tab: tab))
        case .newTab:
            return try show(NewTabView(tab: XCTUnwrap(tab), controlsEdge: .bottom, controlsHeight: 0, paneWidth: size.width))
        case .siteSettings:
            return try show(SiteSettingsPanel(tab: XCTUnwrap(tab)))
        case .connection:
            return try show(ConnectionPanel(tab: XCTUnwrap(tab)) { EmptyView() })
        }
    }

    func load(_ page: LocalPageFixture, path: String = "/") async throws {
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let url = try page.url(path)
        test.addTeardownBlock { withExtendedLifetime(page) {} }
        // A pending URL cannot start before the profile supplies its privacy settings.
        await browser.privacy.prepareContentRules()
        let webView = tab.displayWebView()
        if webView.window == nil {
            let window = try test.showing(webView)
            test.addTeardownBlock { @MainActor in
                window.isHidden = true
                window.rootViewController = nil
            }
        }
        guard await test.completedNavigation(of: tab, action: { tab.load(url) }) else { throw CancellationError() }
    }

    @discardableResult
    func mount(_ view: some View, variant: HostedVariant = .init()) throws -> UIWindow {
        let window = variant.browserWindow
        let date = XenonTheme.Collection.appearanceDate(in: defaults)
        let holiday = XenonTheme.Collection.isChristmasWeek(date)
        let regular = holiday && XenonTheme.Collection.keepsChristmas(in: defaults)
            ? XenonTheme.Collection.christmas : XenonTheme.Collection.saved(in: defaults).available(in: support)
        let selection = defaults.string(forKey: XenonTheme.Collection.privateKey).flatMap(XenonTheme.Collection.init)
        defaults.set(window.folds, forKey: BrowserWindow.foldsKey)
        let root = view.environment(browser)
            .environmentObject(profiles)
            .environmentObject(scene)
            .environment(\.supportStore, support)
            .environment(\.syncPreview, syncPreview)
            .environment(\.browserWindow, window)
            .environment(\.christmasWeek, holiday)
            .environment(\.regularCollection, regular)
            .environment(\.privateBrowserTheme, support.privatePalette(matching: regular, selection: selection))
            .browserPalette(regular.palette)
            .defaultAppStorage(defaults)
        return try test.hostWindow(root, variant: variant)
    }
}

private extension HostedVariant {
    var browserWindow: BrowserWindow {
        let folds = [HostedSize.duoOuter, HostedSize.duoInner, HostedSize.duoInnerLandscape].contains(size)
        return BrowserWindow(size: size, folds: folds, usesBottomSheet: compact && size.height >= 600)
    }
}
