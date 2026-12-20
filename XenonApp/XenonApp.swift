import Combine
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
final class BrowserApplication: NSObject, UIApplicationDelegate {
    static let profiles = BrowserProfiles(original: BrowserStore.Profile(
        supportsMultipleScenes: UIApplication.shared.supportsMultipleScenes, systemLibrary: SystemLibrary()))
    static var profile: BrowserStore.Profile { profiles.original }

    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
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

    static var deferredEntry: URL?

    static func route(_ url: URL) {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let target = scenes.first { $0.keyWindow != nil && $0.activationState == .foregroundActive }
            ?? scenes.first { $0.activationState == .foregroundActive }
        if let browser = (target?.delegate as? BrowserScene)?.browser {
            browser.pendingEntry = url
        } else {
            deferredEntry = url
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

private final class BrowserScene: NSObject, UIWindowSceneDelegate, ObservableObject {
    private(set) weak var windowScene: UIWindowScene?
    /// Keep the workspace, including private panes, in memory only while UIKit has no scene for it.
    static var disconnected: [String: BrowserStore] = [:]
    /// Live scene delegates that connected in this launch and have not disconnected.
    static let activeScenes = NSHashTable<BrowserScene>.weakObjects()
    @Published private(set) var browser: BrowserStore?
    private(set) var sessionID: String?
    private(set) var didDisconnect = false

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        windowScene = scene as? UIWindowScene
        sessionID = session.persistentIdentifier
        didDisconnect = false
        Self.activeScenes.add(self)
        let connected = BrowserApplication.profiles.connect(session.persistentIdentifier)
        if scene.activationState == .background {
            connected.noteBackgrounding()
        } else {
            // Start cached filter lookup and built-in shields as soon as the scene connects,
            // in parallel with SwiftUI's initial layout pass and session restore.
            connected.activate()
        }
        if !options.urlContexts.isEmpty || !options.userActivities.isEmpty || options.shortcutItem != nil {
            connected.deferHighlights()
        }
        if let item = options.shortcutItem { connected.pendingEntry = BrowserEntry.link(item.type) }
        connected.haptics.connect(to: windowScene)
        browser = connected
        Self.disconnected.removeValue(forKey: session.persistentIdentifier)
    }

    func sceneDidBecomeActive(_ scene: UIScene) {
        if let url = BrowserApplication.deferredEntry, let browser {
            BrowserApplication.deferredEntry = nil
            browser.pendingEntry = url
        }
    }

    func windowScene(_ windowScene: UIWindowScene, performActionFor shortcutItem: UIApplicationShortcutItem,
                     completionHandler: @escaping (Bool) -> Void) {
        browser?.pendingEntry = BrowserEntry.link(shortcutItem.type)
        completionHandler(browser != nil)
    }

    func sceneDidDisconnect(_ scene: UIScene) {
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

    var body: some View {
        if let browser = scene.browser {
            ProfileScene()
                .defaultAppStorage(browser.profile.defaults)
                .environment(\.profileIcons, browser.profile.siteIcons)
                .id(ObjectIdentifier(browser))
        }
    }
}

private struct ProfileScene: View {
    @AppStorage(SettingsView.appearanceKey) private var appearance = SettingsView.appearances[0]
    @EnvironmentObject private var scene: BrowserScene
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

    var body: some View {
        if let browser = scene.browser {
            let christmasWeek = XenonTheme.Collection.isChristmasWeek(date)
            let holiday = XenonTheme.Collection.holiday(duringChristmasWeek: christmasWeek,
                                                        automatic: automaticHolidays, christmas: christmas)
            let regular = holiday ?? theme.available
            let snowing = regular == .christmas && motion != nil && amount != .off
            let playback = snow.playback(enabled: snowing, phase: phase)
            let followsDevice = playback.running && movement
            BrowserRootView(windowScene: scene.windowScene)
                .environmentObject(browser)
                .focusedSceneObject(browser)
                .preferredColorScheme(appearance == "Dark" ? .dark : appearance == "Light" ? .light : nil)
                .browserPalette(regular.palette)
                .environment(\.christmasWeek, christmasWeek)
                .environment(\.regularCollection, regular)
                .environment(\.snowpack, playback.owner)
                .environment(\.snowRunning, playback.running)
                .environment(\.snowAmount, amount)
                .environment(\.snowSettles, settles)
                .task(id: followsDevice) {
                    snow.resetMotion()
                    if followsDevice {
                        let window = scene.windowScene?.keyWindow ?? scene.windowScene?.windows.first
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
    }

    /// A single rendered view keeps glass controls, presented sheets and the page in sync.
    /// Never wait for a redraw or block touches while the live window takes over.
    private func blendAppearance() {
        guard phase == .active, motion != nil, let window = scene.windowScene?.keyWindow,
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
