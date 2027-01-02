import FeedbackIntakeClient
import StoreKitTest
import SwiftUI
import XCTest
@testable import Xenon
@testable import XenonCore

/// One disposable scene and its profiles, shared by any screens mounted in this test.
@MainActor
final class HostedBrowser {
    private unowned let test: HostedView
    let fixture: BrowserFixture
    let profiles: BrowserProfiles
    let scene: BrowserScene
    let feedback: XenonFeedbackStore
    #if XENON_FEATURE_SYNC
    let syncPreview: SyncPreview
    #endif
    var browser: BrowserStore {
        guard let browser = scene.browser else { preconditionFailure("Hosted scene is disconnected") }
        return browser
    }
    var defaults: UserDefaults { browser.profile.defaults }
    var support: SupportStore { browser.profile.support }

    /// The first request to StoreKit without a test session ties the process to the App Store sandbox. Every
    /// purchase test after it then fails or hangs, so the local catalog opens before any screen can ask.
    private static let purchases = Result { try SKTestSession(configurationFileNamed: "Support") }

    init(in test: HostedView, feedbackPreview: FeedbackPreview? = nil, following: Bool = true,
         clock: any Clock<Duration> = ContinuousClock(),
         prepare: @MainActor (BrowserFixture) async throws -> Void = { _ in },
         authenticateOwner: @escaping @MainActor (String) async -> Bool = { _ in false }) async throws {
        // XCTest can start the first test before UIKit activates the host window.
        try await test.awaitCondition("Foreground browser scene") { HostedScene.foreground != nil }
        _ = try Self.purchases.get()
        #if XENON_FEATURE_SYNC
        let device = SyncProfileTests.Device()
        syncPreview = device.service
        var fixture = try BrowserFixture()
        fixture.syncAccount = device.connect
        SyncService.Hosted.simulated.save(in: fixture.defaults)
        #else
        let fixture = try BrowserFixture()
        #endif
        self.fixture = fixture
        self.test = test
        test.addTeardownBlock { @MainActor in fixture.remove() }
        let defaults = fixture.defaults
        defaults.set(BrowserStore.version, forKey: BrowserStore.Keys.version)
        defaults.set(true, forKey: "xenon.walkthrough.seen")
        defaults.set(true, forKey: "xenon.defaultBrowser.offerDone")
        defaults.set(true, forKey: DesktopSites.retiredKey)
        defaults.set(false, forKey: ToolbarOptions.suggestionsKey)
        defaults.set("2026-06-01T12:00:00Z", forKey: "xenon.appearance.previewDate")
        try await prepare(fixture)

        let icons = IconHost()
        let folder = fixture.directory.appending(path: "Downloads")
        feedback = try Self.composer(feedbackPreview, fixture: fixture, following: following)
        let updates = UpdateNotices(defaults: defaults, reports: feedback.reports, preview: feedbackPreview != nil)
        let browser = fixture.launch(updates: updates, downloads: DownloadStore(directory: folder, journal: defaults),
                                     support: SupportStore(defaults: defaults, application: { icons }),
                                     clock: clock, authenticateOwner: authenticateOwner)
        profiles = BrowserProfiles(original: browser.profile, support: fixture.directory,
                                   credentials: { _ in KagiSession(read: { nil }, write: { _ in }) })
        test.addTeardownBlock { @MainActor [profiles] in
            try await profiles.disposeForTesting(downloadsFolder: folder)
        }
        scene = BrowserScene(profiles: profiles, sessionID: "single")
        await browser.tabManager.finishRestoration()
        browser.tabManager.selectedTab?.wantsAddressFocus = false
    }

    static func composer(_ preview: FeedbackPreview?, fixture: BrowserFixture, following: Bool = true) throws -> XenonFeedbackStore {
        let directory = fixture.directory.appending(path: "Feedback")
        let diagnostics = FeedbackDiagnosticStore(directory: directory.appending(path: "Diagnostics"))
        guard let preview else {
            return XenonFeedbackStore(endpoint: nil, defaults: fixture.defaults, directory: directory, diagnosticStore: diagnostics)
        }
        let endpoint = try XCTUnwrap(FeedbackEndpoint.parse(origin: "https://feedback.invalid", appId: XenonFeedbackStore.appId))
        let transport: FeedbackClient.Transport = { try await preview.respond($0) }
        let number = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String)
        let build = ReleaseNotes.Build(version: BrowserStore.version, number: number, channel: .testflight)
        let reports = FeedbackReports(client: FeedbackClient(endpoint: endpoint, transport: transport),
                                      publishers: ["preview": preview.pin], directory: directory.appending(path: "Reports"),
                                      enrollmentEnabled: following, receipts: InMemoryFeedbackReceiptStore(),
                                      loadBuild: { build },
                                      loadNotes: { build in
                                          FeedbackConfiguration.changelog(preview: true).flatMap {
                                              ReleaseNotes.Installed.read(in: $0, build: build)
                                          }
                                      })
        return XenonFeedbackStore(endpoint: endpoint, transport: transport, device: preview, defaults: fixture.defaults,
                                  directory: directory, diagnosticStore: diagnostics, reports: reports)
    }

    enum Screen {
        case browser, settings(SettingsPage? = nil), toolbar(Binding<ToolbarButton.Order>)
        case highlights([ReleaseNotes.Highlight]), walkthrough, feedback(XenonFeedbackMode? = nil)
        case reports, overview, library(BrowserSheet), newTab, siteSettings, connection
        #if XENON_FEATURE_SYNC
        case sync(SyncGuide.Start)
        #endif
    }

    /// Read inside ProfileScene so a change to the profile's appearance reaches the mounted screen.
    private struct PrivatePalette: ViewModifier {
        @Environment(\.privateBrowserTheme) private var theme

        func body(content: Content) -> some View { content.browserPalette(theme) }
    }

    /// Use the smallest real surface that owns the behavior. A site test loads its page before mounting.
    @discardableResult
    func mount(_ screen: Screen, variant: HostedVariant = .init(), division: CGRect? = nil) throws -> UIWindow {
        let tab = browser.tabManager.selectedTab
        let fromPrivate = tab?.isPrivate == true
        let size = variant.size
        func show<Content: View>(_ view: Content) throws -> UIWindow {
            if fromPrivate { return try mount(view.modifier(PrivatePalette()), variant: variant) }
            return try mount(view, variant: variant)
        }
        switch screen {
        case .browser:
            return try mount(variant: variant) { [feedback] settings in
                BrowserRootView(windowScene: nil, settings: settings, feedbackStore: feedback)
            }
        case .settings(let page):
            return try show(SettingsView(settings: .init(page: page), onShowPage: {}, onShowReleaseNotes: {},
                                         reports: fromPrivate ? nil : feedback.reports))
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
            let sheet = FeedbackModalView(store: feedback, tab: tab, initialMode: mode, fromPrivate: fromPrivate) { [browser] page in
                XenonDiagnosticsSnapshot(of: page, in: browser, window: metrics, folded: false, layouts: LayoutPreferences())
            }
            return try show(sheet)
        case .reports:
            let reports = try XCTUnwrap(feedback.reports, "Supply a FeedbackPreview to mount My Reports")
            return try show(NavigationStack { MyReportsView(reports: reports) })
        #if XENON_FEATURE_SYNC
        case .sync(let start):
            return try show(SyncGuide(sync: browser.profile.sync, start: start))
        #endif
        case .overview:
            // Like BrowserRootView, the overview chooses a palette for each pane or group itself.
            let layout = BrowserLayout(size: size, division: division, split: false)
            return try mount(TabOverview(workspace: layout, band: nil, pageInsets: EdgeInsets(),
                                         addressEdge: .bottom, addressRoom: 0, covers: .constant(true),
                                         openSettings: { _ in }, close: {}, page: tab?.set), variant: variant)
        case .library(let selection):
            return try show(ShownLibrary(presentation: .init(destination: selection, tab: tab)))
        case .newTab:
            return try show(NewTabView(tab: XCTUnwrap(tab), controlsEdge: .bottom, controlsHeight: 0, paneWidth: size.width))
        case .siteSettings:
            return try show(SiteSettingsPanel(tab: XCTUnwrap(tab)))
        case .connection:
            return try show(ConnectionPanel(tab: XCTUnwrap(tab)) { EmptyView() })
        }
    }

    func chrome(for tab: BrowserTab, size: CGSize, atTop: Bool, windowControls: CGFloat = 0,
                showTabs: @escaping () -> Void = {}) -> BrowserChrome {
        let pane = CGRect(origin: .zero, size: size)
        return BrowserChrome(tab: tab, page: pane, chrome: pane, margins: .init(), railTop: 0,
                             storedRight: .constant(true), lane: nil, addressAtTop: atTop, style: .xenon,
                             hasKeyboard: false, windowControls: windowControls,
                             supportsSplit: false, showsNotices: false, showTabs: showTabs,
                             openPageFeedback: {}, openSettings: { _ in })
    }

    func load(_ page: LocalPageFixture, path: String = "/") async throws {
        test.addTeardownBlock { withExtendedLifetime(page) {} }
        try await load(page.url(path))
    }

    func load(_ url: URL) async throws {
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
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

    func mountWithKeyboard(variant: HostedVariant = .init()) throws -> (UIWindow, KeyboardCommands.Target) {
        let keyboard = KeyboardCommands.Target()
        let window = try mount(variant: variant) { [feedback] settings in
            BrowserRootView(windowScene: nil, settings: settings, feedbackStore: feedback)
                .overlay { KeyboardCommands(target: keyboard) }
        }
        return (window, keyboard)
    }

    @discardableResult
    func mount(_ view: some View, variant: HostedVariant = .init()) throws -> UIWindow {
        try mount(variant: variant) { _ in view }
    }

    private func mount<Content: View>(variant: HostedVariant,
                                      @ViewBuilder content: @escaping (SettingsView.Presentation) -> Content) throws -> UIWindow {
        let window = variant.browserWindow
        defaults.set(window.folds, forKey: BrowserWindow.foldsKey)
        browser.layout = window.layout
        let root = MountedProfile(reports: feedback.reports, content: content)
            .environmentObject(profiles)
            .environmentObject(scene)
            .environment(\.scenePhase, .active)
        #if XENON_FEATURE_SYNC
            .environment(\.syncPreview, syncPreview)
        #endif
            .environment(\.browserWindow, window)
        return try test.hostWindow(root, variant: variant)
    }

    // Like BrowserSceneRoot, keep ProfileScene's Settings presentation alive when the workspace changes.
    private struct MountedProfile<Content: View>: View {
        @EnvironmentObject private var scene: BrowserScene
        @EnvironmentObject private var profiles: BrowserProfiles
        let reports: FeedbackReports?
        let content: (SettingsView.Presentation) -> Content

        var body: some View {
            if let browser = scene.browser {
                let profile = browser.profile
                ProfileScene(browser: browser, scene: scene, reports: reports,
                             appearanceDefaults: profile.defaults, content: content)
                    .defaultAppStorage(profile.defaults)
                    .environment(\.supportStore, profile.support)
                    .environment(\.profileIcons, profile.siteIcons)
                    .environment(\.addressProfile, profiles.showsIcon ? profiles.identity(profile.id) : nil)
                    .environment(\.hasMultipleProfiles, profiles.hasAlternatives)
            }
        }
    }
}

private extension HostedVariant {
    var browserWindow: BrowserWindow {
        let folds = [HostedSize.duoOuter, HostedSize.duoInner, HostedSize.duoInnerLandscape].contains(size)
        return BrowserWindow(size: size, folds: folds, usesBottomSheet: compact && size.height >= 600)
    }
}

extension HostedView {
    // Mount the browser so both editors, the menu and Reader use the same ToolbarOrderStore.
    func toolbarBrowser(_ buttons: String = "handle,tabs,settings", more: String = "",
                         tester: Bool = false, prepare: (UserDefaults) -> Void = { _ in }) async throws -> HostedBrowser {
        let host = try await HostedBrowser(in: self, feedbackPreview: tester ? FeedbackPreview() : nil) { fixture in
            let defaults = fixture.defaults
            defaults.set(false, forKey: ToolbarOptions.bottomKey)
            defaults.set(buttons, forKey: ToolbarButton.key)
            defaults.set(more, forKey: ToolbarButton.overflowKey)
            defaults.set(true, forKey: BrowserStore.Keys.feedbackTipSeen)
            defaults.set("Off", forKey: BrowserTab.darkPagesKey)
            prepare(defaults)
        }
        if tester { host.profiles.markTestFlight() }
        return host
    }
}

/// Stands beside the browser and reads the focused values that Xenon's menu commands read, so a test can send one
/// where a hardware keyboard would.
struct KeyboardCommands: View {
    @MainActor final class Target {
        fileprivate(set) var browser: BrowserStore?
        fileprivate(set) var tab: BrowserTab?

        func send(_ command: BrowserCommand) { browser?.tabManager.perform(command, in: tab) }
    }

    @FocusedValue(BrowserStore.self) private var browser
    @FocusedValue(\.browserTab) private var tab
    let target: Target

    var body: some View {
        let _ = (target.browser, target.tab) = (browser, tab)
        Color.clear.allowsHitTesting(false).accessibilityHidden(true)
    }
}

/// Holds the chosen list, as the browser window does.
private struct ShownLibrary: View {
    @State var presentation: BrowserSheet.Presentation?

    var body: some View {
        if let presentation { LibraryView(presentation: $presentation, showing: presentation) }
    }
}
