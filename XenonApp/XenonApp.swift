#if DEBUG && targetEnvironment(simulator)
import notify
#endif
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
        Task { await PageScripts.load() }
        PublicSuffixList.preload()
        FeedbackDiagnosticStore.startCollection()
        if !Self.testing { SupportStore.shared.start() }
    }

    var body: some Scene {
        WindowGroup(id: Self.windowID) {
            Group {
                #if DEBUG && targetEnvironment(simulator)
                ScenarioRoot()
                #else
                BrowserSceneRoot()
                #endif
            }
            .task(id: phase) {
                if phase == .active, !Self.testing {
                    PrivateLock.refreshMethod()
                    await SupportStore.shared.refresh(activation: true)
                }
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
        .onChange(of: FeedbackConfiguration.shared.reports?.pushBuckets) { known, _ in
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
    private static func makeProfiles() -> BrowserProfiles {
        BrowserProfiles(original: BrowserStore.Profile(
            supportsMultipleScenes: UIApplication.shared.supportsMultipleScenes, systemLibrary: SystemLibrary()))
    }

    #if DEBUG && targetEnvironment(simulator)
    private(set) static var profiles = makeProfiles()
    #else
    static let profiles = makeProfiles()
    #endif
    static var profile: BrowserStore.Profile { profiles.original }

    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        #if DEBUG && targetEnvironment(simulator)
        listenForScenarios()
        #endif
        UNUserNotificationCenter.current().delegate = self
        // UIKit's keyboard can belong to a sheet in any scene. Check all windows once per appearance.
        if #available(iOS 27.1, *) {
            NotificationCenter.default.addObserver(self, selector: #selector(keyboardWillShow),
                                                   name: UIResponder.keyboardWillShowNotification, object: nil)
        }
        _ = DownloadStore.privateCleanup
        PageDocument.sweepAbandonedExports()
        Self.profile.downloads.reconnect()
        Task { await Self.profiles.refreshFocus() }
        // Off the launch path, once after an update.
        Task(priority: .background) { await SiteIcons.removeSharedCopies() }
        // Off the launch path: older grants get their Sounds switch without visiting Settings.
        Task { _ = await FeedbackConfiguration.notificationSettings() }
        // The same binary can move from TestFlight to the App Store. Resolve each launch without delaying it.
        Task {
            if await Self.releaseChannel() == .testflight { Self.profiles.markTestFlight() }
        }
        return true
    }

    @available(iOS 27.1, *)
    @objc private func keyboardWillShow(_ notification: Notification) {
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            scene.windows.forEach(UIViewController.turnRailOff)
        }
    }

    #if DEBUG && targetEnvironment(simulator)
    private(set) static var scenarioID = ProcessInfo.processInfo.environment["XENON_SCENARIO_ID"].flatMap(UUID.init(uuidString:))
    private var resetting = false
    private lazy var scenarios = URLSession(configuration: .xenonEphemeral())

    /// Only a test runner that launched this process can supply the loopback fixture.
    private func listenForScenarios() {
        guard let address = ProcessInfo.processInfo.environment["XENON_SCENARIOS"],
              let url = URL(string: address), url.scheme == "http", url.host == "127.0.0.1",
              UUID(uuidString: url.lastPathComponent) != nil else { return }
        var token: Int32 = 0
        notify_register_dispatch(url.lastPathComponent, &token, .main) { [weak self] _ in
            Task { @MainActor in await self?.resetScenario(from: url) }
        }
    }

    private func resetScenario(from url: URL) async {
        guard !resetting else { return }
        resetting = true
        defer { resetting = false }
        guard let (data, _) = try? await scenarios.data(from: url),
              let (receipt, arguments) = try? JSONDecoder().decode([String: [String: String]].self, from: data).first,
              let id = UUID(uuidString: receipt), id != Self.scenarioID,
              let bundle = Bundle.main.bundleIdentifier,
              let scene = BrowserScene.activeScenes.allObjects.first, BrowserScene.activeScenes.count == 1,
              let session = scene.sessionID else { return }

        SpokenArticle.shared.stop()
        scene.detachScenario()
        BrowserScene.disconnected.removeAll()
        Self.deferredEntries.removeAll()
        do { try await Self.profiles.disposeForTesting() }
        catch { return } // Never acknowledge a partial reset.
        let defaults = UserDefaults.standard
        defaults.removePersistentDomain(forName: bundle)
        defaults.removeVolatileDomain(forName: UserDefaults.argumentDomain)
        var domain: [String: Any] = [:]
        for (key, value) in arguments {
            // Match the property-list forms accepted by NSArgumentDomain, including hex Data and arrays.
            let parsed = try? PropertyListSerialization.propertyList(from: Data(value.utf8), format: nil)
            domain[String(key.dropFirst())] = parsed ?? value
        }
        defaults.setVolatileDomain(domain, forName: UserDefaults.argumentDomain)
        Self.scenarioID = id
        Self.profiles = Self.makeProfiles()
        await Self.profiles.routingTask?.value
        Self.profile.downloads.reconnect()
        if defaults.bool(forKey: "xenon.testFlight") { Self.profiles.markTestFlight() }
        scene.connectScenario(Self.profiles, session: session)
        _ = try? await scenarios.data(from: url.appending(path: receipt))
    }
    #endif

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
        Task {
            await Self.profiles.routingTask?.value
            guard let downloads = Self.profiles.downloads(for: identifier) else { completionHandler(); return }
            downloads.backgroundCompletion = completionHandler
        }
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
            await Self.profiles.routingTask?.value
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

    static var deferredEntries: [(URL, BrowserProfiles.Identity?)] = []
    private static let entryLimit = 16

    /// The window the keyboard is in.
    static var frontScene: UIWindowScene? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first { $0.keyWindow != nil && $0.activationState == .foregroundActive }
            ?? scenes.first { $0.activationState == .foregroundActive }
    }

    static func route(_ url: URL, target identity: BrowserProfiles.Identity? = nil) {
        // Keep recent requests if the system keeps sending intents without a window.
        if deferredEntries.count == entryLimit { deferredEntries.removeFirst() }
        deferredEntries.append((url, identity))
        // SwiftUI owns the scene's delegate, so find Xenon's scene by its window scene.
        if let target = frontScene, let scene = BrowserScene.activeScenes.allObjects.first(where: { $0.windowScene === target }) {
            scene.drainEntries()
        }
    }

    func application(_ application: UIApplication, didDiscardSceneSessions sessions: Set<UISceneSession>) {
        let discarded = sessions.compactMap { $0.role == .windowApplication ? $0.persistentIdentifier : nil }
        if let routing = Self.profiles.routingTask {
            Task {
                await routing.value
                Self.discard(sceneIDs: discarded, connected: Self.connectedSceneIDs(in: application))
            }
        } else {
            Self.discard(sceneIDs: discarded, connected: Self.connectedSceneIDs(in: application))
        }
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
                profiles.discard(sceneID)
                BrowserScene.disconnected.removeValue(forKey: sceneID)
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

#if DEBUG && targetEnvironment(simulator)
/// WindowGroup retains its original content across scene updates. Recreate the root's
/// observed profiles and presentation state when the scenario changes, not on a profile switch.
private struct ScenarioRoot: View {
    @EnvironmentObject private var scene: BrowserScene

    var body: some View {
        BrowserSceneRoot()
            .id(ObjectIdentifier(scene.profiles))
    }
}
#endif

extension UIWindowScene {
    // Keyboard focus can belong to another window in a split layout.
    // The browser and its sheets still live in this scene's normal window.
    var browserWindow: UIWindow? {
        if let keyWindow, keyWindow.windowLevel == .normal, !keyWindow.isHidden { return keyWindow }
        return windows.first { !$0.isHidden && $0.windowLevel == .normal && $0.rootViewController != nil }
    }
}

final class BrowserScene: NSObject, UIWindowSceneDelegate, ObservableObject {
    private(set) weak var windowScene: UIWindowScene?
    /// Keep the workspace, including private panes, in memory only while UIKit has no scene for it.
    static var disconnected: [String: BrowserStore] = [:]
    /// Live scene delegates that connected in this launch and have not disconnected.
    static let activeScenes = NSHashTable<BrowserScene>.weakObjects()
    @Published private(set) var browser: BrowserStore? {
        didSet {
            oldValue?.endBlend = nil
            browser?.endBlend = { [weak self] in self?.endBlend() }
        }
    }
    private var previousAppearance: UIView?
    private(set) var canBlendProfiles = false
    private(set) var sessionID: String?
    private(set) var didDisconnect = false
    #if DEBUG && targetEnvironment(simulator)
    fileprivate private(set) var profiles: BrowserProfiles

    func detachScenario() {
        endBlend()
        browserWindow?.endEditing(true)
        browserWindow?.rootViewController?.dismiss(animated: false)
        browser = nil
        canBlendProfiles = false
    }

    func connectScenario(_ profiles: BrowserProfiles, session: String) {
        self.profiles = profiles
        connectBrowser(session, background: false, deferHighlights: false)
    }
    #else
    private let profiles: BrowserProfiles
    #endif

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
        if let routing = profiles.routingTask {
            Task { [weak self, weak scene] in
                await routing.value
                guard let self, let scene, self.sessionID == session.persistentIdentifier else { return }
                self.finishConnection(scene, session: session, options: options)
                self.drainEntries()
            }
        } else {
            finishConnection(scene, session: session, options: options)
        }
    }

    private func finishConnection(_ scene: UIScene, session: UISceneSession, options: UIScene.ConnectionOptions) {
        let newWindow = BrowserApplication.profile.supportsMultipleScenes &&
            !BrowserApplication.profile.knowsScene(session.persistentIdentifier)
        connectBrowser(session.persistentIdentifier, background: scene.activationState == .background,
                       deferHighlights: !options.urlContexts.isEmpty || !options.userActivities.isEmpty || options.shortcutItem != nil)
        if let item = options.shortcutItem {
            receive(BrowserEntry.link(item.type))
        } else if newWindow, let connected = browser, !connected.isBackgrounded, options.urlContexts.isEmpty, options.userActivities.isEmpty,
                  BrowserApplication.deferredEntries.isEmpty {
            connected.requestProfile(for: BrowserEntry.link("new"))
        }
        Self.disconnected.removeValue(forKey: session.persistentIdentifier)
    }

    private func connectBrowser(_ session: String, background: Bool, deferHighlights: Bool) {
        let connected = profiles.connect(session)
        if background || profiles.isLocked(session) {
            connected.noteBackgrounding()
        } else {
            // Start cached filter lookup and built-in shields in parallel with layout and session restore.
            connected.activate()
        }
        if deferHighlights { connected.deferHighlights() }
        connected.haptics.connect(to: windowScene)
        browser = connected
    }

    fileprivate var browserWindow: UIWindow? { windowScene?.browserWindow }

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
    private var shieldHandoff: UIUpdateLink? {
        didSet { oldValue?.isEnabled = false }
    }
    var lockVisible = false {
        didSet {
            if lockVisible { endBlend() }
            if lockVisible && windowScene?.activationState == .foregroundActive { removeShield() }
        }
    }

    private func removeShield() {
        shieldHandoff = nil
        shield?.removeFromSuperview()
        shield = nil
    }

    func sceneWillResignActive(_ scene: UIScene) {
        endBlend()
        shieldHandoff = nil
        guard let browser, profiles.identity(browser.profile.id).locked || browser.tabManager.displaysPrivateContent,
              let window = browserWindow ?? windowScene?.windows.first, shield == nil else { return }
        installShield(in: window)
    }

    func installShield(in window: UIWindow) {
        let cover = UIView(frame: window.bounds)
        cover.backgroundColor = .systemBackground
        cover.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        cover.accessibilityViewIsModal = true
        window.addSubview(cover)
        shield = cover
    }

    func sceneDidEnterBackground(_ scene: UIScene) {
        if let sessionID { profiles.background(sessionID) }
        // A quick return can precede SwiftUI's background update.
        if let browser, !browser.isBackgrounded { browser.noteBackgrounding() }
    }

    /// While a screen is presented or dismissed, UIKit skips the window's turn. If the scene also changes size then, as when
    /// the Duo folds during launch, the window swaps the new width and height and its content lies sideways. A size set before
    /// the screen arrives is swapped too. Returning the window to its scene gives it the scene's orientation and size.
    @available(iOS 26, *)
    func windowScene(_ windowScene: UIWindowScene, didUpdateEffectiveGeometry previous: UIWindowScene.Geometry) {
        let window = windowScene.browserWindow
        var front = window?.rootViewController
        while let shown = front?.presentedViewController { front = shown }
        front?.transitionCoordinator?.animate(alongsideTransition: nil) { [weak window, weak windowScene] _ in
            guard let window, let windowScene,
                  window.bounds.size != windowScene.effectiveGeometry.coordinateSpace.bounds.size else { return }
            let wasKey = window.isKeyWindow
            window.windowScene = nil
            window.windowScene = windowScene
            if wasKey { window.makeKey() }
        }
    }

    func sceneDidBecomeActive(_ scene: UIScene) {
        #if DEBUG && targetEnvironment(simulator)
        if Spring.fastMotion { browserWindow?.layer.speed = 3 }
        #endif
        if let sessionID, shield != nil, lockVisible || !profiles.isLocked(sessionID) {
            if !lockVisible, browser?.privacy.privateIsLocked == true, let windowScene {
                // Keep the previous frame covered until the relocked view has committed.
                let link = UIUpdateLink(windowScene: windowScene)
                link.addAction(to: .afterCATransactionCommit) { [weak self] link, _ in
                    link.isEnabled = false
                    guard let self, self.shieldHandoff === link else { return }
                    self.removeShield()
                }
                link.requiresContinuousUpdates = true
                shieldHandoff = link
                link.isEnabled = true
            } else {
                removeShield()
            }
        }
        drainEntries()
    }

    private var routing = false
    private weak var waitingFor: BrowserStore?

    // SwiftUI consumes one entry at a time. Wait for it to clear the slot or
    // the profile prompt before handing over another, including repeated URLs.
    fileprivate func drainEntries() {
        guard !routing, let (url, identity) = BrowserApplication.deferredEntries.first, let browser, let sessionID,
              windowScene == nil || windowScene?.activationState == .foregroundActive else { return }
        var busy: Bool {
            if browser.pendingEntry != nil || browser.profilePrompt != nil { return true }
            guard browser.covered || browser.isBackgrounded else { return false }
            // A direct switch authenticates its destination in select. Only
            // prompts and entries for this profile need its window uncovered.
            if BrowserStore.Entry.canRequestProfile(for: url) { return true }
            guard let destination = identity ?? profiles.destination(for: url, in: sessionID) else { return false }
            return destination.id == browser.profile.id
        }
        if busy {
            guard waitingFor !== browser else { return }
            waitingFor = browser
            _ = withObservationTracking { busy } onChange: { [weak self, weak browser] in
                Task { @MainActor in
                    guard let self, self.waitingFor === browser else { return }
                    self.waitingFor = nil
                    self.drainEntries()
                }
            }
            return
        }
        BrowserApplication.deferredEntries.removeFirst()
        if let selection = receive(url, target: identity) {
            routing = true
            Task {
                await selection.value
                routing = false
                drainEntries()
            }
        } else {
            drainEntries()
        }
    }

    /// Only a switch the person asked for confirms with a tap. An incoming system action stays silent.
    func select(_ id: UUID?, opening entry: BrowserStore.Entry? = nil, suggested: Bool = false,
                feedback: BrowserHaptics.Feedback = .automatic) async {
        guard let sessionID, let before = browser else { return }
        var entry = entry
        let next = await profiles.select(id, in: sessionID, suggested: suggested) {
            if entry == nil { entry = before.linkForProfileSwitch }
        }
        guard let next, self.sessionID == sessionID, browser === before else { return }
        next.haptics.connect(to: windowScene)
        if feedback == .automatic { next.haptics.play(.tap) }
        next.uncoverProfile()
        if let entry { next.pendingEntry = entry }
        // Never carry a private pane or protected profile across a switch.
        endBlend()
        canBlendProfiles = before !== next && entry == nil &&
            !profiles.identity(before.profile.id).locked && !profiles.identity(next.profile.id).locked &&
            (before.tabManager.tabs.isEmpty || before.tabManager.selectedTab?.isPrivate == false) && before.tabManager.splitTab?.isPrivate != true &&
            next.tabManager.selectedTab?.isPrivate == false && next.tabManager.splitTab?.isPrivate != true
        browser = next
        drainEntries()
    }

    /// Library IDs and app-group receipts belong to the installation profile.
    /// Ask the receiving window before crossing profiles with a regular link.
    @discardableResult
    func receive(_ url: URL, target: BrowserProfiles.Identity? = nil) -> Task<Void, Never>? {
        if browser == nil, sessionID != nil, !didDisconnect {
            BrowserApplication.route(url, target: target)
            return nil
        }
        guard let browser, let sessionID,
              let destination = target ?? profiles.destination(for: url, in: sessionID) else { return nil }
        if BrowserStore.Entry.canRequestProfile(for: url) {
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
        removeShield()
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
        browser.profile.trimBackgroundTabs()
        self.browser = nil
    }
}

struct BrowserSceneRoot: View {
    @EnvironmentObject private var scene: BrowserScene

    @ObservedObject var profiles = BrowserApplication.profiles

    var body: some View {
        Group {
            if let browser = scene.browser, let session = scene.sessionID {
                Group {
                    if profiles.isLocked(session) {
                        PrivateLock(title: "Profile Is Locked", unlock: { await scene.select(browser.profile.id) },
                                    showsProfileMenu: profiles.hasAlternatives)
                            .modifier(ProfileLockAppearance())
                            .environment(browser)
                            .onAppear {
                                scene.lockVisible = true
                                browser.coverProfile()
                            }
                            .onDisappear { scene.lockVisible = false }
                    } else {
                        ProfileScene(browser: browser, scene: scene, reports: FeedbackConfiguration.shared.reports) { settings in
                            BrowserRootView(windowScene: scene.windowScene, settings: settings)
                        }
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
               browser.profile.ownsSystemActivity, !profiles.isLocked(session), !browser.privacy.alwaysOpenPrivateTabs,
               let existing = browser.tabManager.tabs.first(where: { !$0.isPrivate && $0.url == url }) {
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
    @Environment(\.supportStore) private var support
    @AppStorage(SettingsView.appearanceKey) var style = SettingsView.appearances[0]
    @AppStorage(XenonTheme.Collection.themeKey) private var theme = XenonTheme.Collection.standard
    @AppStorage(XenonTheme.Collection.holidaysKey) private var automaticHolidays = true
    @AppStorage(XenonTheme.Collection.christmasKey) private var christmas = true

    var colorScheme: ColorScheme? { style == "Dark" ? .dark : style == "Light" ? .light : nil }

    func regular(christmasWeek: Bool) -> XenonTheme.Collection {
        support.drawnAccess.regularTheme(theme, christmasWeek: christmasWeek,
                                         automatic: automaticHolidays, christmas: christmas)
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

/// The window owns appearance and Settings even when its page content changes.
struct ProfileScene<Content: View>: View {
    private var appearance = ProfileAppearance()
    let browser: BrowserStore
    let scene: BrowserScene
    private let reports: FeedbackReports?
    private let appearanceDefaults: UserDefaults
    private let content: (SettingsView.Presentation) -> Content
    @Environment(\.supportStore) private var support
    @Environment(\.scenePhase) private var phase
    @Environment(\.browserAnimation) private var motion
    @AppStorage(XenonTheme.Collection.privateKey) private var privateTheme: XenonTheme.Collection?
    @AppStorage(XenonTheme.Collection.groundKey) private var background: XenonTheme.Collection?
    @State private var snow = SnowMotion()
    @State private var date: Date
    @State private var themePreview: XenonTheme.Collection?
    @State private var settings = SettingsView.Presentation()
    @State private var afterSettings: SettingsView.Presentation.Action?

    init(browser: BrowserStore, scene: BrowserScene, reports: FeedbackReports?,
         appearanceDefaults: UserDefaults = .standard, @ViewBuilder content: @escaping (SettingsView.Presentation) -> Content) {
        self.browser = browser
        self.scene = scene
        self.reports = reports
        self.appearanceDefaults = appearanceDefaults
        self.content = content
        _date = State(initialValue: XenonTheme.Collection.appearanceDate(in: appearanceDefaults))
    }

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
        let preview = themePreview?.available(in: support).palette.previewingBackground
        let regular = preview?.collection ?? appearance.regular(christmasWeek: christmasWeek)
        let privatePalette = support.privatePalette(matching: regular, selection: privateTheme)
        let visible = Appearance(profile: browser.profile.id, regular: regular, privateTheme: privateTheme,
                                 background: background, style: appearance.style)
        // Keep each web view attached to its own store. Settings belongs to
        // the window, so its navigation and scroll position survive a switch.
        content(settings)
            .environment(browser)
            .id(ObjectIdentifier(browser))
            .paneSheet(item: Binding { settings.isPresented ? settings : nil } set: { settings.isPresented = $0 != nil },
                       fold: settings.fold, onDismiss: {
                settings.action = afterSettings
                afterSettings = nil
            }) { settings, spread in
                SettingsView(settings: settings,
                             spread: spread,
                             fromPrivate: settings.fromPrivate,
                             onShowPage: { closeSettings(.showPage) },
                             onShowReleaseNotes: { closeSettings(.releaseNotes) },
                             reports: settings.fromPrivate ? nil : reports,
                             onSendFeedback: { closeSettings(.feedback($0)) })
                    .environment(browser)
                    .environment(\.browserWindow, settings.window)
                    .browserPalette(settings.fromPrivate ? privatePalette : preview ?? regular.palette)
            }
            .preferredColorScheme(appearance.colorScheme)
            .browserPalette(preview ?? regular.palette)
            .environment(\.profileThemePreview, $themePreview)
            .environment(\.christmasWeek, christmasWeek)
            .environment(\.regularCollection, regular)
            .modifier(SnowPlayback(snow: snow, isChristmas: regular == .christmas) { scene.browserWindow })
            .environment(\.privateBrowserTheme, privatePalette)
            .onChange(of: visible) { before, after in
                guard scene.browser === browser else { return }
                if before.profile != after.profile {
                    themePreview = nil
                    settings.fromPrivate = browser.tabManager.selectedTab?.isPrivate == true
                    settings.tabID = browser.tabManager.selectedTab?.id
                    guard scene.canBlendProfiles,
                          before.regular != after.regular || before.background != after.background ||
                          before.style != after.style else { return }
                }
                if motion != nil { scene.blendAppearance() }
            }
            .task(id: ObjectIdentifier(appearanceDefaults)) {
                let changes = NotificationCenter.default.notifications(named: UIApplication.significantTimeChangeNotification)
                for await _ in changes.map({ _ in () }) {
                    guard !Task.isCancelled else { return }
                    date = XenonTheme.Collection.appearanceDate(in: appearanceDefaults)
                }
            }
            .onChange(of: phase, initial: true) {
                if phase == .active { date = XenonTheme.Collection.appearanceDate(in: appearanceDefaults) } else { scene.endBlend() }
            }
            .onDisappear { if scene.browser === browser { scene.endBlend() } }
    }
}

/// The browser's commands for a hardware keyboard, run on the tab in front by the code the page menu runs.
private struct BrowserCommands: Commands {
    @FocusedValue(BrowserStore.self) private var browser
    @FocusedValue(\.browserTab) private var tab

    var body: some Commands {
        CommandGroup(replacing: .appSettings) { button(.settings) }
        CommandGroup(after: .newItem) {
            button(.newTab)
            button(.newPrivateTab)
        }
        // Replaces the system's Close Window, which has Command-W.
        CommandGroup(replacing: .saveItem) {
            button(.closeTab)
            Button("Close Window") {
                guard let scene = BrowserApplication.frontScene else { return }
                UIApplication.shared.requestSceneSessionDestruction(scene.session, options: nil)
            }
            .keyboardShortcut("w", modifiers: [.command, .shift])
        }
        CommandMenu("Browse") {
            ForEach(BrowserCommand.allCases.filter { ![.newTab, .newPrivateTab, .closeTab, .settings].contains($0) }) { button($0) }
        }
    }

    private func button(_ command: BrowserCommand) -> some View {
        Button(command.title) { browser?.tabManager.perform(command, in: tab) }
            .keyboardShortcut(KeyEquivalent(command.shortcut.key),
                              modifiers: command.shortcut.shift ? [.command, .shift] : .command)
            // Close Tab stays enabled: disabled, it leaves Command-W to the system, which closes the window.
            .disabled(command != .closeTab && (browser == nil || command.needsTab && tab == nil))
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
