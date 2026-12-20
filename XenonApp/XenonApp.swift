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
        // The same binary can move from TestFlight to the App Store. Resolve each launch without delaying it.
        Task {
            if await Self.detectTestFlight() { Self.profiles.markTestFlight() }
        }
        return true
    }

    nonisolated private static func detectTestFlight() async -> Bool {
        #if XENON_DEV && XENON_PREVIEW_FEEDBACK
        return true
        #else
        #if targetEnvironment(simulator) && DEBUG
        if UserDefaults.standard.bool(forKey: "xenon.testFlight") { return true }
        #endif
        if case .testFlight = try? await AppDistributor.current { return true }
        return false
        #endif
    }

    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        guard let downloads = Self.profiles.downloads(for: identifier) else { completionHandler(); return }
        downloads.backgroundCompletion = completionHandler
    }

    func applicationWillTerminate(_ application: UIApplication) {
        Self.profiles.endForegroundSession()
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse) async {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier,
              let session = response.notification.request.content.userInfo["downloadSession"] as? String else { return }
        await MainActor.run {
            guard let target = Self.profiles.choices.first(where: { DownloadStore.identifier(for: $0.id) == session }) else { return }
            Self.route(BrowserEntry.link("downloads"), target: target)
        }
    }

    static var deferredEntry: (URL, BrowserProfiles.Identity?)?

    static func route(_ url: URL, target identity: BrowserProfiles.Identity? = nil) {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let target = scenes.first { $0.keyWindow != nil && $0.activationState == .foregroundActive }
            ?? scenes.first { $0.activationState == .foregroundActive }
        if let scene = target?.delegate as? BrowserScene {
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
    // Only palette artwork crosses a switch, never a snapshot of the departing account.
    @Published var switchBackdrop: XenonTheme?
    private(set) var sessionID: String?
    private(set) var didDisconnect = false

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        windowScene = scene as? UIWindowScene
        sessionID = session.persistentIdentifier
        didDisconnect = false
        Self.activeScenes.add(self)
        let connected = BrowserApplication.profiles.connect(session.persistentIdentifier)
        if scene.activationState == .background || BrowserApplication.profiles.isLocked(session.persistentIdentifier) {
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
        if let item = options.shortcutItem { receive(BrowserEntry.link(item.type)) }
        Self.disconnected.removeValue(forKey: session.persistentIdentifier)
    }

    private var shield: UIView?
    var lockVisible = false {
        didSet {
            if lockVisible && windowScene?.activationState == .foregroundActive { removeShield() }
        }
    }

    private func removeShield() {
        shield?.removeFromSuperview()
        shield = nil
    }

    func sceneWillResignActive(_ scene: UIScene) {
        guard let browser, BrowserApplication.profiles.identity(browser.profile.id).locked,
              let window = windowScene?.keyWindow ?? windowScene?.windows.first, shield == nil else { return }
        let cover = UIView(frame: window.bounds)
        cover.backgroundColor = .systemBackground
        cover.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        cover.accessibilityViewIsModal = true
        window.addSubview(cover)
        shield = cover
    }

    func sceneDidEnterBackground(_ scene: UIScene) {
        if let sessionID { BrowserApplication.profiles.background(sessionID) }
    }

    func sceneDidBecomeActive(_ scene: UIScene) {
        if let sessionID, lockVisible || !BrowserApplication.profiles.isLocked(sessionID) { removeShield() }
        if let (url, identity) = BrowserApplication.deferredEntry, browser != nil {
            BrowserApplication.deferredEntry = nil
            receive(url, target: identity)
        }
    }

    func select(_ id: UUID?, opening url: URL? = nil, backdrop: XenonTheme? = nil) async {
        guard let sessionID, let before = browser,
              let next = await BrowserApplication.profiles.select(id, in: sessionID),
              self.sessionID == sessionID, browser === before else { return }
        next.haptics.connect(to: windowScene)
        next.haptics.play(.tap)
        next.uncoverProfile()
        if let url { next.pendingEntry = url }
        switchBackdrop = next.selectedTab?.url == nil && next.selectedTab?.isPrivate == false &&
            next.splitTab == nil && url == nil ? backdrop : nil
        browser = next
    }

    /// Library IDs and app-group receipts belong to the installation profile.
    /// Ordinary links and new-tab shortcuts belong to the receiving window.
    func receive(_ url: URL, target: BrowserProfiles.Identity? = nil) {
        guard let browser, let sessionID,
              let destination = target ?? BrowserApplication.profiles.destination(for: url, in: sessionID) else { return }
        if browser.profile.id != destination.id {
            Task { await select(destination.id, opening: url) }
        } else {
            browser.pendingEntry = url
        }
    }

    func windowScene(_ windowScene: UIWindowScene, performActionFor shortcutItem: UIApplicationShortcutItem,
                     completionHandler: @escaping (Bool) -> Void) {
        receive(BrowserEntry.link(shortcutItem.type))
        completionHandler(browser != nil)
    }

    func sceneDidDisconnect(_ scene: UIScene) {
        if let sessionID { BrowserApplication.profiles.background(sessionID) }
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
    @Environment(\.browserAnimation) private var motion

    @ObservedObject private var profiles = BrowserApplication.profiles

    var body: some View {
        Group {
            if let browser = scene.browser, let session = scene.sessionID {
                if profiles.isLocked(session) {
                    VStack {
                        PrivateLock(title: "Profile Is Locked", unlock: { await scene.select(browser.profile.id) })
                        if profiles.hasAlternatives {
                            ProfileMenu()
                                .padding()
                        }
                    }
                    .environmentObject(browser)
                    .onAppear {
                        scene.lockVisible = true
                        browser.coverProfile()
                    }
                    .onDisappear { scene.lockVisible = false }
                } else {
                    ProfileScene(browser: browser, windowScene: scene.windowScene)
                        .overlay {
                            if let backdrop = scene.switchBackdrop, motion != nil {
                                backdrop.startCanvas(sparse: true)
                                    .overlay(alignment: .top) { backdrop.horizon().frame(height: 212) }
                                    .ignoresSafeArea()
                                    .allowsHitTesting(false)
                                    .accessibilityHidden(true)
                                    .transition(.opacity)
                            }
                        }
                        .onAppear {
                            browser.uncoverProfile()
                            if scene.switchBackdrop != nil {
                                withAnimation(motion) { scene.switchBackdrop = nil }
                            }
                        }
                        .defaultAppStorage(browser.profile.defaults)
                        .environment(\.profileIcons, browser.profile.siteIcons)
                        .environment(\.addressProfile, profiles.showsIcon ? profiles.identity(browser.profile.id) : nil)
                        .id(ObjectIdentifier(browser))
                }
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
            } else { scene.receive(url, target: profiles.identity(nil)) }
        }
        .onContinueUserActivity(CSSearchableItemActionType) { activity in
            guard let id = activity.userInfo?[CSSearchableItemActivityIdentifier] as? String,
                  id.hasPrefix("bookmark/") || id.hasPrefix("reading/"),
                  let url = URL(string: BrowserEntry.scheme + "://" + id) else { return }
            scene.receive(url)
        }
    }
}

private struct ProfileScene: View {
    @AppStorage(SettingsView.appearanceKey) private var appearance = SettingsView.appearances[0]
    // SwiftUI may update the outgoing subtree while the new one mounts.
    // Keep each subtree bound to the same store as its identity so it can
    // never reparent the incoming tab’s live web view into a departing host.
    let browser: BrowserStore
    weak var windowScene: UIWindowScene?
    @Environment(\.scenePhase) private var phase
    @Environment(\.browserAnimation) private var motion
    @AppStorage(XenonTheme.Collection.themeKey) private var theme = XenonTheme.Collection.standard
    @AppStorage(XenonTheme.Collection.privateKey) private var privateTheme: XenonTheme.Collection?
    @AppStorage(XenonTheme.Collection.groundKey) private var background: XenonTheme.Collection?
    @AppStorage(XenonTheme.Collection.holidaysKey) private var automaticHolidays = true
    @AppStorage(XenonTheme.Collection.christmasKey) private var christmas = true
    @AppStorage(Snowfall.Amount.key) private var amount = Snowfall.Amount.medium
    @AppStorage(Snowfall.Amount.settlesKey) private var settles = true
    @AppStorage(Snowfall.Amount.movementKey) private var movement = true
    @State private var snow = SnowMotion()
    @State private var date = XenonTheme.Collection.appearanceDate
    @State private var previousAppearance: UIView?
    @State private var themePreview: XenonTheme.Collection?

    var body: some View {
        let christmasWeek = XenonTheme.Collection.isChristmasWeek(date)
        let holiday = XenonTheme.Collection.holiday(duringChristmasWeek: christmasWeek,
                                                    automatic: automaticHolidays, christmas: christmas)
        let preview = themePreview?.available.palette.previewingBackground
        let regular = preview?.collection ?? holiday ?? theme.available
        let snowing = regular == .christmas && motion != nil && amount != .off
        let playback = snow.playback(enabled: snowing, phase: phase)
        let followsDevice = playback.running && movement
        BrowserRootView(windowScene: windowScene)
            .environmentObject(browser)
            .focusedSceneObject(browser)
            .preferredColorScheme(appearance == "Dark" ? .dark : appearance == "Light" ? .light : nil)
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
                    let window = windowScene?.keyWindow ?? windowScene?.windows.first
                    try? await snow.observeMovement(relativeTo: window)
                }
            }
            .environment(\.privateBrowserTheme, SupportStore.shared.privatePalette(matching: regular, selection: privateTheme))
            .onChange(of: [regular, privateTheme, background]) { blendAppearance() }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
                date = XenonTheme.Collection.appearanceDate
            }
            .onChange(of: phase, initial: true) {
                if phase == .active { date = XenonTheme.Collection.appearanceDate } else { endBlend() }
            }
            .onReceive(browser.$selectedTabID.combineLatest(browser.$splitTabID, browser.$privateUnlocked)
                .dropFirst()) { _ in endBlend() }
            .onDisappear { endBlend() }
    }

    /// A single rendered view keeps glass controls, presented sheets and the page in sync.
    /// Never wait for a redraw or block touches while the live window takes over.
    private func blendAppearance() {
        guard phase == .active, motion != nil, let window = windowScene?.keyWindow,
              let previous = window.snapshotView(afterScreenUpdates: false) else { return }
        endBlend()
        previous.isUserInteractionEnabled = false
        previous.accessibilityElementsHidden = true
        window.addSubview(previous)
        previousAppearance = previous
        UIView.animate(withDuration: 0.35, delay: 0, options: [.curveEaseInOut, .allowUserInteraction]) {
            previous.alpha = 0
        } completion: { _ in
            if previousAppearance === previous { endBlend() }
        }
    }

    private func endBlend() {
        guard let previousAppearance else { return }
        previousAppearance.removeFromSuperview()
        self.previousAppearance = nil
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
