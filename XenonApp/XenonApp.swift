import BackgroundTasks
import Combine
import CoreSpotlight
import UserNotifications
import FeedbackIntakeClient
import MarketplaceKit
import SwiftUI
import XenonCore

@main
struct XenonApp: App {
    @UIApplicationDelegateAdaptor(BrowserApplication.self) private var application
    static let windowID = "browser"

    @Environment(\.scenePhase) private var phase
    // Hosted tests own their StoreKit session, including its listener and catalog.
    private static let testing = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil

    init() {
        PublicSuffixList.preload()
        AdultSiteList.preload()
        FeedbackDiagnosticStore.startCollection()
        if !Self.testing { SupportStore.shared.start() }
    }

    var body: some Scene {
        WindowGroup(id: Self.windowID) {
            BrowserSceneRoot()
                .task(id: phase) {
                    if phase == .active, !Self.testing { await SupportStore.shared.refresh() }
                }
        }
        .commands { BrowserCommands() }
        .onChange(of: phase) { _, phase in
            guard !Self.testing else { return }
            if phase == .background { FeedbackConfiguration.shared.scheduleRefresh() }
            if phase == .active { Task { await FeedbackConfiguration.shared.syncPush() } }
        }
        // A follow, Forget or feed read changes what the relay should wake this device for. The first load is the
        // activation's own.
        .onChange(of: FeedbackConfiguration.shared.reports?.buckets()) { known, _ in
            guard !Self.testing, known != nil else { return }
            Task { await FeedbackConfiguration.shared.syncPush() }
        }
        .backgroundTask(.appRefresh(FeedbackConfiguration.refreshID)) {
            _ = await FeedbackConfiguration.shared.backgroundRefresh(silent: false)
        }
    }
}

/// UIKit owns the persistent identifier, including when a disconnected scene returns.
final class BrowserApplication: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    static let profiles = BrowserProfiles(original: BrowserStore.Profile(
        supportsMultipleScenes: UIApplication.shared.supportsMultipleScenes, systemLibrary: SystemLibrary()))
    static var profile: BrowserStore.Profile { profiles.original }

    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        Self.profile.downloads.reconnect()
        Task { await Self.profiles.refreshFocus() }
        // Off the launch path, once after an update.
        Task.detached(priority: .background) { SiteIcons.removeSharedCopies() }
        // Off the launch path: older grants get their Sounds switch without visiting Settings.
        Task { _ = await FeedbackConfiguration.notificationSettings() }
        // The same binary can move from TestFlight to the App Store. Resolve each launch without delaying it.
        Task {
            if await Self.releaseChannel() == .testflight { Self.profiles.markTestFlight() }
        }
        return true
    }

    nonisolated static func releaseChannel() async -> FeedbackMilestone.Release.Channel? {
        #if XENON_DEV && XENON_PREVIEW_FEEDBACK
        return .testflight
        #else
        #if targetEnvironment(simulator) && DEBUG
        if UserDefaults.standard.bool(forKey: "xenon.testFlight") { return .testflight }
        #endif
        switch try? await AppDistributor.current {
        case .testFlight: return .testflight
        case .appStore: return .store
        default: return nil
        }
        #endif
    }

    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        guard let downloads = Self.profiles.downloads(for: identifier) else { completionHandler(); return }
        downloads.backgroundCompletion = completionHandler
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        Task { await FeedbackConfiguration.shared.syncPush(token: deviceToken) }
    }

    func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any]) async
        -> UIBackgroundFetchResult {
        guard userInfo.count == 1, let aps = userInfo["aps"] as? [String: Int],
              aps == ["content-available": 1] else { return .noData }
        return await FeedbackConfiguration.shared.backgroundRefresh(silent: true) ? .newData : .noData
    }

    func applicationWillTerminate(_ application: UIApplication) {
        Self.profiles.endForegroundSession()
    }

    private nonisolated static func reportID(_ request: UNNotificationRequest) -> UUID? {
        guard request.trigger == nil else { return nil }
        return FollowedReport.id(forAlert: request.identifier)
    }

    private nonisolated static func isBundle(_ request: UNNotificationRequest) -> Bool {
        request.trigger == nil && request.identifier.hasPrefix(FollowedReport.bundleAlertPrefix)
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        let id = Self.reportID(notification.request)
        guard id != nil || Self.isBundle(notification.request) else { return [] }
        return await MainActor.run {
            guard UserDefaults.standard.bool(forKey: NoticeKind.reportAlertsKey),
                  let reports = FeedbackConfiguration.shared.reports
            else { return [] }
            return SystemReportAlerts.foregroundPresentation(for: id, in: reports.items)
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse,
                                            withCompletionHandler completion: @escaping @Sendable () -> Void) {
        let open = response.actionIdentifier == UNNotificationDefaultActionIdentifier
        let request = response.notification.request
        let report = Self.reportID(request)
        let bundle = Self.isBundle(request)
        // The report's page has the answer. The release notes, where another fix's alert leads, do not.
        let asks = request.content.body == ReportNotice.installedBody
        let session = request.content.userInfo["downloadSession"] as? String
        // UIKit restores the scene snapshot from the completion itself. The
        // async delegate bridge can call that completion off the main thread.
        Task { @MainActor in
            defer { completion() }
            guard open else { return }
            if let report {
                Self.route(BrowserEntry.link("report/\(asks ? "details/" : "")\(report)"), target: Self.profiles.identity(nil))
            } else if bundle {
                Self.route(BrowserEntry.link("report"), target: Self.profiles.identity(nil))
            } else if let session,
                      let target = Self.profiles.choices.first(where: { DownloadStore.identifier(for: $0.id) == session }) {
                Self.route(BrowserEntry.link("downloads"), target: target)
            }
        }
    }

    static var deferredEntry: (URL, BrowserProfiles.Identity?)?

    static func route(_ url: URL, target identity: BrowserProfiles.Identity? = nil) {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let target = scenes.first { $0.keyWindow != nil && $0.activationState == .foregroundActive }
            ?? scenes.first { $0.activationState == .foregroundActive }
        // SwiftUI owns the scene's delegate, so find Xenon's scene by its window scene.
        if let target, let scene = BrowserScene.activeScenes.allObjects.first(where: { $0.windowScene === target }) {
            scene.receive(url, target: identity)
        } else {
            deferredEntry = (url, identity)
        }
    }

    func application(_ application: UIApplication, didDiscardSceneSessions sessions: Set<UISceneSession>) {
        let discarded = sessions.compactMap { $0.role == .windowApplication ? $0.persistentIdentifier : nil }
        Self.discard(sceneIDs: discarded, connected: Self.connectedSceneIDs(in: application))
    }

    private static func connectedSceneIDs(in application: UIApplication) -> Set<String> {
        var ids = Set(BrowserScene.activeScenes.allObjects.compactMap(\.sessionID))
        for scene in application.connectedScenes where scene.session.role == .windowApplication {
            if let delegate = scene.delegate as? BrowserScene, delegate.didDisconnect { continue }
            if scene.activationState == .unattached, !(scene.delegate is BrowserScene) { continue }
            ids.insert(scene.session.persistentIdentifier)
        }
        return ids
    }

    static func discard(sceneIDs: some Sequence<String>, connected: Set<String>,
                        in profile: BrowserStore.Profile = BrowserApplication.profile) {
        for sceneID in sceneIDs where !connected.contains(sceneID) {
            if profile === Self.profile {
                BrowserScene.disconnected.removeValue(forKey: sceneID)
                profiles.discard(sceneID)
            } else {
                profile.discard(sceneID: sceneID)
            }
        }
    }

    func application(_ application: UIApplication, configurationForConnecting session: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: nil, sessionRole: session.role)
        if session.role == .windowApplication { configuration.delegateClass = BrowserScene.self }
        return configuration
    }
}

final class BrowserScene: NSObject, UIWindowSceneDelegate, ObservableObject {
    private(set) weak var windowScene: UIWindowScene?
    /// Keep the workspace, including private panes, in memory only while UIKit has no scene for it.
    static var disconnected: [String: BrowserStore] = [:]
    /// Live scene delegates that connected in this launch and have not disconnected.
    static let activeScenes = NSHashTable<BrowserScene>.weakObjects()
    @Published private(set) var browser: BrowserStore?
    private var previousAppearance: UIView?
    private(set) var canBlendProfiles = false
    private(set) var sessionID: String?
    private(set) var didDisconnect = false
    private let profiles: BrowserProfiles

    override init() {
        profiles = BrowserApplication.profiles
        super.init()
    }

    /// A window's selection without a UIKit scene.
    init(profiles: BrowserProfiles, sessionID: String) {
        self.profiles = profiles
        self.sessionID = sessionID
        browser = profiles.connect(sessionID)
        super.init()
    }

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        windowScene = scene as? UIWindowScene
        sessionID = session.persistentIdentifier
        didDisconnect = false
        Self.activeScenes.add(self)
        let newWindow = BrowserApplication.profile.supportsMultipleScenes &&
            !BrowserApplication.profile.knowsScene(session.persistentIdentifier)
        let connected = profiles.connect(session.persistentIdentifier)
        if scene.activationState == .background || profiles.isLocked(session.persistentIdentifier) {
            connected.noteBackgrounding()
        } else {
            // Start cached filter lookup and built-in shields as soon as the scene connects,
            // in parallel with SwiftUI's initial layout pass and session restore.
            connected.activate()
        }
        if !options.urlContexts.isEmpty || !options.userActivities.isEmpty || options.shortcutItem != nil {
            connected.deferHighlights()
        }

        connected.haptics.connect(to: windowScene)
        browser = connected
        if let item = options.shortcutItem {
            receive(BrowserEntry.link(item.type))
        } else if newWindow, !connected.isBackgrounded, options.urlContexts.isEmpty, options.userActivities.isEmpty,
                  BrowserApplication.deferredEntry == nil {
            connected.requestProfile(for: BrowserEntry.link("new"))
        }
        Self.disconnected.removeValue(forKey: session.persistentIdentifier)
    }

    // Keyboard focus can belong to another window in a split layout.
    // The browser and its sheets still live in this scene's normal window.
    fileprivate var browserWindow: UIWindow? {
        guard let windowScene else { return nil }
        if let key = windowScene.keyWindow, key.windowLevel == .normal, !key.isHidden { return key }
        return windowScene.windows.first { !$0.isHidden && $0.windowLevel == .normal && $0.rootViewController != nil }
    }

    /// A single rendered view keeps glass controls, presented sheets and the page in sync.
    /// Never wait for a redraw or block touches while the live window takes over.
    func blendAppearance() {
        endBlend()
        guard !UIAccessibility.isReduceMotionEnabled, !lockVisible, shield == nil,
              windowScene?.activationState == .foregroundActive, let window = browserWindow,
              let previous = window.snapshotView(afterScreenUpdates: false) else { return }
        previous.isUserInteractionEnabled = false
        previous.accessibilityElementsHidden = true
        window.addSubview(previous)
        previousAppearance = previous
        UIView.animate(withDuration: 0.35, delay: 0, options: [.curveEaseInOut, .allowUserInteraction]) {
            previous.alpha = 0
        } completion: { [weak self] _ in
            if self?.previousAppearance === previous { self?.endBlend() }
        }
    }

    func endBlend() {
        guard let previousAppearance else { return }
        previousAppearance.removeFromSuperview()
        self.previousAppearance = nil
    }

    private var shield: UIView?
    var lockVisible = false {
        didSet {
            if lockVisible { endBlend() }
            if lockVisible && windowScene?.activationState == .foregroundActive { removeShield() }
        }
    }

    private func removeShield() {
        shield?.removeFromSuperview()
        shield = nil
    }

    func sceneWillResignActive(_ scene: UIScene) {
        endBlend()
        guard let browser, profiles.identity(browser.profile.id).locked,
              let window = browserWindow ?? windowScene?.windows.first, shield == nil else { return }
        let cover = UIView(frame: window.bounds)
        cover.backgroundColor = .systemBackground
        cover.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        cover.accessibilityViewIsModal = true
        window.addSubview(cover)
        shield = cover
    }

    func sceneDidEnterBackground(_ scene: UIScene) {
        if let sessionID { profiles.background(sessionID) }
    }

    func sceneDidBecomeActive(_ scene: UIScene) {
        if let sessionID, lockVisible || !profiles.isLocked(sessionID) { removeShield() }
        if let (url, identity) = BrowserApplication.deferredEntry, browser != nil {
            BrowserApplication.deferredEntry = nil
            receive(url, target: identity)
        }
    }

    /// Only a switch the person asked for confirms with a tap. An incoming system action stays silent.
    func select(_ id: UUID?, opening entry: BrowserStore.Entry? = nil, suggested: Bool = false,
                feedback: BrowserHaptics.Feedback = .automatic) async {
        guard let sessionID, let before = browser,
              let next = await profiles.select(id, in: sessionID, suggested: suggested),
              self.sessionID == sessionID, browser === before else { return }
        next.haptics.connect(to: windowScene)
        if feedback == .automatic { next.haptics.play(.tap) }
        next.uncoverProfile()
        if let entry { next.pendingEntry = entry }
        // Never carry a private pane or protected profile across a switch.
        endBlend()
        canBlendProfiles = before !== next && entry == nil &&
            !profiles.identity(before.profile.id).locked && !profiles.identity(next.profile.id).locked &&
            (before.tabs.isEmpty || before.selectedTab?.isPrivate == false) && before.splitTab?.isPrivate != true &&
            next.selectedTab?.isPrivate == false && next.splitTab?.isPrivate != true
        browser = next
    }

    /// Library IDs and app-group receipts belong to the installation profile.
    /// Ask the receiving window before crossing profiles with a regular link.
    @discardableResult
    func receive(_ url: URL, target: BrowserProfiles.Identity? = nil) -> Task<Void, Never>? {
        guard let browser, let sessionID,
              let destination = target ?? profiles.destination(for: url, in: sessionID) else { return nil }
        if BrowserEntry.web(url) || url == BrowserEntry.link("new") || url == BrowserEntry.link("search") {
            let entry = BrowserStore.Entry(url: url, incoming: BrowserEntry.web(url))
            if !browser.requestProfile(for: url, explicit: target, incoming: entry.incoming) { browser.pendingEntry = entry }
        } else if browser.profile.id != destination.id {
            return Task { await select(destination.id, opening: .init(url: url), feedback: .silent) }
        } else {
            browser.pendingEntry = .init(url: url)
        }
        return nil
    }

    func windowScene(_ windowScene: UIWindowScene, performActionFor shortcutItem: UIApplicationShortcutItem,
                     completionHandler: @escaping (Bool) -> Void) {
        receive(BrowserEntry.link(shortcutItem.type))
        completionHandler(browser != nil)
    }

    func sceneDidDisconnect(_ scene: UIScene) {
        endBlend()
        if let sessionID { profiles.background(sessionID) }
        didDisconnect = true
        sessionID = nil
        Self.activeScenes.remove(self)
        guard let browser, browser.profile.windows.contains(browser) else { return }
        browser.deferHighlights()
        browser.noteBackgrounding()
        browser.haptics.connect(to: nil)
        Self.disconnected[scene.session.persistentIdentifier] = browser
        self.browser = nil
    }
}

private struct BrowserSceneRoot: View {
    @EnvironmentObject private var scene: BrowserScene

    @ObservedObject private var profiles = BrowserApplication.profiles

    var body: some View {
        Group {
            if let browser = scene.browser, let session = scene.sessionID {
                Group {
                    if profiles.isLocked(session) {
                        VStack {
                            PrivateLock(title: "Profile Is Locked", unlock: { await scene.select(browser.profile.id) })
                            if profiles.hasAlternatives {
                                ProfileMenu()
                                    .padding()
                            }
                        }
                        .modifier(ProfileLockAppearance())
                        .environmentObject(browser)
                        .onAppear {
                            scene.lockVisible = true
                            browser.coverProfile()
                        }
                        .onDisappear { scene.lockVisible = false }
                    } else {
                        ProfileScene(browser: browser, scene: scene)
                            .onAppear { browser.uncoverProfile() }
                            .environment(\.profileIcons, browser.profile.siteIcons)
                            .environment(\.addressProfile, profiles.showsIcon ? profiles.identity(browser.profile.id) : nil)
                    }
                }
                // The lock reads the same profile's preferences as its pages, never the app's.
                .defaultAppStorage(browser.profile.defaults)
            }
        }
        .environmentObject(profiles)
        .environment(\.hasMultipleProfiles, profiles.hasAlternatives)
        .onOpenURL { scene.receive($0) }
        .onContinueUserActivity(NSUserActivityTypeBrowsingWeb) { activity in
            guard let url = activity.webpageURL, BrowserEntry.web(url) else { return }
            if let browser = scene.browser, let session = scene.sessionID,
               browser.profile.ownsSystemActivity, !profiles.isLocked(session), !browser.alwaysOpenPrivateTabs,
               let existing = browser.tabs.first(where: { !$0.isPrivate && $0.url == url }) {
                browser.handoffTab = existing.id
            } else { scene.receive(url) }
        }
        .onContinueUserActivity(CSSearchableItemActionType) { activity in
            guard let id = activity.userInfo?[CSSearchableItemActivityIdentifier] as? String,
                  id.hasPrefix("bookmark/") || id.hasPrefix("reading/"),
                  let url = URL(string: BrowserEntry.scheme + "://" + id) else { return }
            scene.receive(url)
        }
    }
}

/// The theme and light or dark choice a profile shows, from the preferences in the environment.
@MainActor private struct ProfileAppearance: DynamicProperty {
    @AppStorage(SettingsView.appearanceKey) var style = SettingsView.appearances[0]
    @AppStorage(XenonTheme.Collection.themeKey) private var theme = XenonTheme.Collection.standard
    @AppStorage(XenonTheme.Collection.holidaysKey) private var automaticHolidays = true
    @AppStorage(XenonTheme.Collection.christmasKey) private var christmas = true

    var colorScheme: ColorScheme? { style == "Dark" ? .dark : style == "Light" ? .light : nil }

    func regular(christmasWeek: Bool) -> XenonTheme.Collection {
        XenonTheme.Collection.holiday(duringChristmasWeek: christmasWeek, automatic: automaticHolidays,
                                      christmas: christmas) ?? theme.available
    }
}

/// A locked profile's cover takes the profile's palette and light or dark choice, without its pages.
@MainActor private struct ProfileLockAppearance: ViewModifier {
    private var appearance = ProfileAppearance()

    func body(content: Content) -> some View {
        let christmasWeek = XenonTheme.Collection.isChristmasWeek(XenonTheme.Collection.appearanceDate)
        content
            .preferredColorScheme(appearance.colorScheme)
            .browserPalette(appearance.regular(christmasWeek: christmasWeek).palette)
    }
}

private struct ProfileScene: View {
    private var appearance = ProfileAppearance()
    let browser: BrowserStore
    let scene: BrowserScene
    private var windowScene: UIWindowScene? { scene.windowScene }
    @Environment(\.scenePhase) private var phase
    @Environment(\.browserAnimation) private var motion
    @AppStorage(XenonTheme.Collection.privateKey) private var privateTheme: XenonTheme.Collection?
    @AppStorage(XenonTheme.Collection.groundKey) private var background: XenonTheme.Collection?
    @AppStorage(Snowfall.Amount.key) private var amount = Snowfall.Amount.medium
    @AppStorage(Snowfall.Amount.settlesKey) private var settles = true
    @AppStorage(Snowfall.Amount.movementKey) private var movement = true
    @State private var snow = SnowMotion()
    @State private var date = XenonTheme.Collection.appearanceDate
    @State private var themePreview: XenonTheme.Collection?
    @State private var settings = SettingsView.Presentation()
    @State private var afterSettings: SettingsView.Presentation.Action?

    private struct Appearance: Equatable {
        let profile: UUID?
        let regular: XenonTheme.Collection
        let privateTheme: XenonTheme.Collection?
        let background: XenonTheme.Collection?
        let style: String
    }

    private func closeSettings(_ action: SettingsView.Presentation.Action) {
        afterSettings = action
        settings.isPresented = false
    }

    var body: some View {
        let christmasWeek = XenonTheme.Collection.isChristmasWeek(date)
        let preview = themePreview?.available.palette.previewingBackground
        let regular = preview?.collection ?? appearance.regular(christmasWeek: christmasWeek)
        let snowing = regular == .christmas && motion != nil && amount != .off
        let playback = snow.playback(enabled: snowing, phase: phase)
        let followsDevice = playback.running && movement
        let privatePalette = SupportStore.shared.privatePalette(matching: regular, selection: privateTheme)
        let visible = Appearance(profile: browser.profile.id, regular: regular, privateTheme: privateTheme,
                                 background: background, style: appearance.style)
        // A cold profile replaces its temporary start tab when the saved session
        // arrives. Only consecutive regular selections can share the same fade.
        let selection = browser.$selectedTabID.map { [browser] id in
            browser.splitTabID == nil && browser.tabs.contains { $0.id == id && !$0.isPrivate }
        }.removeDuplicates(by: { $0 && $1 })
        // Keep each web view attached to its own store. Settings belongs to
        // the window, so its navigation and scroll position survive a switch.
        BrowserRootView(windowScene: windowScene, settings: settings)
            .environmentObject(browser)
            .id(ObjectIdentifier(browser))
            .sheet(isPresented: $settings.isPresented, onDismiss: {
                settings.action = afterSettings
                afterSettings = nil
            }) {
                SettingsView(page: settings.page,
                             onShowPage: { closeSettings(.showPage) },
                             onShowReleaseNotes: { closeSettings(.releaseNotes) },
                             reports: settings.fromPrivate ? nil : FeedbackConfiguration.shared.reports,
                             onSendFeedback: { closeSettings(.feedback) })
                    .environmentObject(browser)
                    .environment(\.browserWindow, settings.window)
                    .browserPalette(settings.fromPrivate ? privatePalette : preview ?? regular.palette)
            }
            .focusedSceneObject(browser)
            .preferredColorScheme(appearance.colorScheme)
            .browserPalette(preview ?? regular.palette)
            .environment(\.profileThemePreview, $themePreview)
            .environment(\.christmasWeek, christmasWeek)
            .environment(\.regularCollection, regular)
            .environment(\.snowpack, playback.owner)
            .environment(\.snowRunning, playback.running)
            .environment(\.snowAmount, amount)
            .environment(\.snowSettles, settles)
            .task(id: followsDevice) {
                snow.resetMotion()
                if followsDevice {
                    try? await snow.observeMovement(relativeTo: scene.browserWindow)
                }
            }
            .environment(\.privateBrowserTheme, privatePalette)
            .onChange(of: visible) { before, after in
                guard scene.browser === browser else { return }
                if before.profile != after.profile {
                    themePreview = nil
                    settings.fromPrivate = browser.selectedTab?.isPrivate == true
                    settings.tabID = browser.selectedTab?.id
                    guard scene.canBlendProfiles,
                          before.regular != after.regular || before.background != after.background ||
                          before.style != after.style else { return }
                }
                if motion != nil { scene.blendAppearance() }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
                date = XenonTheme.Collection.appearanceDate
            }
            .onChange(of: phase, initial: true) {
                if phase == .active { date = XenonTheme.Collection.appearanceDate } else { scene.endBlend() }
            }
            .onReceive(selection.combineLatest(browser.$splitTabID, browser.$privateUnlocked)
                .dropFirst()) { _ in if scene.browser === browser { scene.endBlend() } }
            .onDisappear { if scene.browser === browser { scene.endBlend() } }
    }
}

/// The browser's commands for a hardware keyboard, run on the tab in front by the code the page menu runs.
private struct BrowserCommands: Commands {
    @FocusedObject private var browser: BrowserStore?
    @FocusedValue(\.browserTab) private var tab

    var body: some Commands {
        CommandMenu("Browse") {
            ForEach(BrowserCommand.allCases) { command in
                Button(command.title) { if let tab { browser?.perform(command, in: tab) } }
                    .keyboardShortcut(KeyEquivalent(command.shortcut.key),
                                      modifiers: command.shortcut.shift ? [.command, .shift] : .command)
                    .disabled(browser == nil || tab == nil)
            }
        }
    }
}

struct FocusedBrowserTab: FocusedValueKey {
    typealias Value = BrowserTab
}

extension FocusedValues {
    /// The tab in front, whose pane the keyboard's commands act on.
    var browserTab: BrowserTab? {
        get { self[FocusedBrowserTab.self] }
        set { self[FocusedBrowserTab.self] = newValue }
    }
}
