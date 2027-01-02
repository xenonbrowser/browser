import AVFoundation
import Combine
import Foundation
import UIKit
import WebKit
import XenonCore

@MainActor
final class BrowserTab: NSObject, ObservableObject, Identifiable {
    let id: UUID
    let isPrivate: Bool
    /// The tab group a regular tab belongs to; `nil` is the ungrouped set.
    @Published var group: UUID?
    @Published var isPinned = false
    private(set) var loadedWebView: WKWebView?
    var lastSelectedAt = ContinuousClock.now
    var onEvictionEligibilityChange: (() -> Void)?
    private var activeFrames = Set<String>()
    /// Frames that play a video on screen.
    private var watchingFrames = Set<String>()
    private var restoringInteraction = false
    private var websiteDataStore: WKWebsiteDataStore?

    var canEvictPage: Bool {
        activeFrames.isEmpty && !submittingForm && !loadedFromForm && !holdsCallback &&
            loadedWebView?.cameraCaptureState == WKMediaCaptureState.none &&
            loadedWebView?.microphoneCaptureState == WKMediaCaptureState.none
    }

    /// Page tools target what the person sees. Navigation and history stay on the original view.
    var displayedWebView: WKWebView? { reader.webView ?? loadedWebView }
    let defaults: UserDefaults
    private let regularWebsiteDataStore: WKWebsiteDataStore

    @Published var title: String
    @Published var url: URL? {
        // The Connection panel describes one page, so it closes once the tab moves on.
        didSet {
            if url != oldValue {
                showsConnection = false
                cancelScreenshot()
                clearPopUps()
            }
        }
    }
    /// The address the tab was made with, which its first title names.
    private let savedPage: URL?
    /// Whether the Connection panel is up, opened from the lock or the page menu.
    @Published var showsConnection = false
    @Published var canGoBack = false
    @Published var canGoForward = false
    #if DEBUG || XENON_DEV
    // Include render counts in the navigation trace without logging every frame.
    var cardEvaluations = 0
    var chromeEvaluations = 0
    var webViewUpdates = 0
    #endif
    // Only the progress bar reads the fraction. Reload and Stop observe loading transitions independently.
    @MainActor @Observable
    final class LoadProgress {
        var estimatedProgress = 0.0
        var isLoading = false
    }
    private let progress = LoadProgress()
    var estimatedProgress: Double {
        get { progress.estimatedProgress }
        set { progress.estimatedProgress = newValue }
    }
    var isLoading: Bool {
        get { progress.isLoading }
        set { progress.isLoading = newValue }
    }
    @Published var controls = ControlsVisibility.shown
    /// Whether the controls stand on their other edges for a moment, clear of what they rest over. Their stored
    /// places stay as they are; the next page brings them back there.
    @Published var controlsAside = false
    /// A load that ended without its page. Only the person asks for that address again, unless it `retriesByItself`.
    private struct FailedNavigation {
        /// Nil when nothing went wrong: a first load that was stopped, became a download or had an empty reply.
        /// The tab stays empty at its address.
        let error: PageError?
        /// The page WebKit still holds under the error, because the failed load never replaced it.
        let previousPage: URL?
        /// The step this error stands at, when WebKit's own list went back to the page under it.
        var step: WKBackForwardListItem?
        /// The step back or forward that failed. A retry of its address alone would drop the pages ahead of it.
        let failedStep: WKBackForwardListItem?
        /// The page could not be reached, and asking for it again sends nothing. Xenon may retry it by itself.
        let retriesByItself: Bool
        /// The connection may have returned since. The page is asked for once, now or when its tab is next shown.
        var retryIsDue = false
    }
    @Published private var failedNavigation: FailedNavigation? { didSet { syncCanGoBackAndForward() } }
    /// Counts retries of a failure page, so the page leaves with the controls' motion.
    @Published private(set) var failureRetries = 0
    /// The failure page's game is running. Only the person ends it.
    var isPlayingIonDrift = false
    private var privateIonDriftBestScore = 0
    var pageError: PageError? { failedNavigation?.error }
    var lastError: String? { pageError?.rawMessage }
    /// The first load ended with nothing to show and nothing wrong. Not for a window that a page opened: that page can
    /// write in it.
    var isLeftEmpty: Bool { failedNavigation != nil && pageError == nil && openerID == nil }
    private var addressInput: String?
    private var pendingSearchQuery: String?
    // Only the latest submission may outlive the initial settings read.
    var pendingProviderSearch: (input: String, savedLink: Bool, searchOnly: Bool)?
    /// A link another app sent before its site's saved choice was read. Its address shows, but nothing is requested
    /// until the choice is known. Any later step here, a lock or a trip to the background keeps it in Xenon.
    var incomingLink: URL?
    @Published var faviconURL: URL?
    /// Set while the address field is focused for this tab.
    @Published var editingAddress = false {
        didSet {
            guard editingAddress else { return }
            pendingProviderSearch = nil
            keepIncomingLink()
            if refusedAddress != nil { refusedAddress = nil }
        }
    }
    @Published var wantsAddressFocus = false
    /// An explicit request to open a destination, before any wait for WebKit or blocking rules.
    let willOpenPage = PassthroughSubject<Void, Never>()
    /// One time the connection dropped while the page on screen was still arriving.
    @Published var loadCutShort: UUID?
    @Published private(set) var formReload: UUID?
    @Published var deferredSettingsNotice: UUID?
    /// An entered address left unopened for its sign-in details, and whether the setting would have opened it.
    /// Never holds the address itself.
    @Published var refusedAddress: (id: UUID, settingAllows: Bool)?
    @Published var offersVoiceDownload = false
    private var readerEngine: WKUserScript?
    @Published private(set) var isDarkPage = false
    @Published private(set) var siteIsDark = false
    @Published var darkPageNotice: UUID?
    static let alreadyDarkTitle = "This page is already dark"
    /// Each displayed tab owns its anonymous stylesheet transport, including private windows.
    private(set) lazy var stylesheetConfiguration = URLSessionConfiguration.xenonEphemeral()
    private var darkPages: DarkPages?
    private var cookieAnswers: (engine: WKUserScript, probe: WKUserScript)?
    private var scriptPreparation: Task<Void, Never>?
    private var webProcessWarmup: Task<Void, Never>?
    private var installedScripts: InstalledScripts?
    private(set) var lastDarkPreference = false

    private struct InstalledScripts: Equatable {
        var gpc: Bool
        var dnt: Bool
        var dark: Bool?
        var reader: Bool
        var consent: Bool

        var hasPrivacy: Bool { gpc || dnt }
    }
    /// Whether the page holds something of its own at the top of the screen, such as a site's bar.
    @Published private(set) var pinsItsTop = false
    /// How tall that bar last was in the pane. Read only while `pinsItsTop`.
    @Published private(set) var topBar: CGFloat = 0
    /// Whether the page holds a bar of its own at the bottom of the screen, such as a site's tab bar. Looked
    /// for only where the web view takes no obscured insets, and so keeps such a bar clear by its frame.
    @Published private(set) var pinsItsBottom = false
    /// What the pane's controls take of the page's bottom edge, which the page keeps its own bottom bars clear of.
    @Published var pageBottom = BrowserLayout.PageBottom.none
    /// How far down the pane a host pill at its top keeps the page's own top bar while the controls are hidden.
    @Published var recallTop: CGFloat?
    private var edgeColour: UIColor?
    /// The colour at the middle of the page's bottom edge, which goes on under the controls below it.
    @Published private(set) var floorColour: UIColor?
    private var pinCheck: Task<Void, Never>?
    private var pinIsStale = false
    /// This tab's own request for the desktop or mobile layout; nil follows the site's stored choice.
    @Published private var desktopRequest: Bool?
    private final class PageLayout {
        let isDesktop: Bool, window: ToolbarLayout

        init(isDesktop: Bool, window: ToolbarLayout) { (self.isDesktop, self.window) = (isDesktop, window) }
    }
    /// The layout the page on screen was asked for, and the window's then. All Sites chosen in another tab leaves it
    /// as it is. nil until a page arrives, and while a changed choice reloads it.
    @Published private var pageLayout: PageLayout?
    /// The same for the page on its way. A load can still end without one.
    private var nextLayout: PageLayout?
    /// And for the pages Back and Forward can bring back as they were.
    private let pageLayouts = NSMapTable<WKBackForwardListItem, PageLayout>.weakToStrongObjects()
    var isDesktopSite: Bool { pageLayout?.isDesktop ?? layoutChoice(for: url) ?? Self.prefersDesktopSite }
    /// This tab's own zoom; `nil` follows the Website Settings default for the display.
    @Published var zoom: Double? { didSet { if zoom != oldValue { applyZoom() } } }
    var defaultZoom = 1.0 { didSet { if zoom == nil, defaultZoom != oldValue { applyZoom() } } }
    nonisolated static let previewSettingKey = "xenon.appearance.showTabPreviews"
    /// A native start page has no WebKit snapshot. Keep its position in memory only, without
    /// publishing a browser update for every scroll frame.
    var startPageOffset: CGFloat = 0
    var startPageFavoritesOffset: CGFloat = 0
    /// The snow on the start page while its tab is out of view.
    var snowpack: Snowpack?
    /// How many documents the tab has shown, so that an answer about one that has gone is let go.
    private(set) var documents = 0
    /// How often the tab set out for another page, so that a late answer about an earlier link is let go.
    private(set) var departures = 0
    var screenshotID: UUID? {
        didSet { if screenshotID == nil { screenshotDrawn?.finish() } }
    }
    var screenshotDrawn: AsyncStream<Void>.Continuation?
    var screenshotRestore: Task<Void, Never>?
    let pageShare = PagePresentation()
    weak var presentedDocument: PageDocument?
    weak var activePrintFormatter: UIPrintFormatter?

    /// The window that holds the tab.
    weak var host: (any BrowserTabHost)?
    weak var updates: UpdateNotices?
    private(set) lazy var snapshots = TabSnapshotController(self)
    private(set) lazy var reader = TabReaderController(self)
    private(set) lazy var translator = TabTranslationController(self)
    private(set) lazy var popUps = TabPopUpController(self)
    private(set) lazy var pagePrint = TabPrintController(self)
    private var pageDialogs: TabPageDialogs?
    var dialogs: TabPageDialogs {
        if let pageDialogs { return pageDialogs }
        let dialogs = TabPageDialogs(self)
        pageDialogs = dialogs
        return dialogs
    }
    /// Only a live WebKit child has an opener. Restoring a tab never restores this permission.
    private var openerID: UUID?
    /// The tab whose tapped link opened this one, kept in memory only. A script's window has none.
    var linkSourceID: UUID?
    private var isCallbackDocument = false
    /// The question shown over the page: whether a link opens in another app.
    @Published var linkPrompt: LinkPrompt? {
        didSet { if linkPrompt?.failed == true, oldValue?.failed != true { linkFailure = UUID() } }
    }
    /// One failed link. The same address can fail again later.
    private(set) var linkFailure = UUID()
    enum ConnectionPage: Hashable { case blockedPopUps }
    @Published var connectionPath: [ConnectionPage] = []

    private func clearPopUps() {
        popUps.clearPopUps()
        if !connectionPath.isEmpty { connectionPath = [] }
    }

    nonisolated static let popUpBannersKey = NoticeKind.popUps.key
    /// The unlock persists across windows. Only the page that earned it offers to switch.
    @Published var offeredTheme: XenonTheme.Collection?

    func acceptThemeOffer() {
        offeredTheme?.apply(in: defaults)
        offeredTheme = nil
    }

    /// The link this tab loaded again as its own, which iOS hands to no app.
    private var ownLoad: URL?
    /// Addresses Xenon has loaded without their tracking since the last tap or address. A site that answers one
    /// by putting the parameter back needs it, and cleaning it again would reload the page forever.
    /// ponytail: a script opening the same link twice keeps its tracking the second time.
    private var cleanedLoads = Set<URL>()
    weak var downloads: DownloadStore?
    var siteIcons = SiteIcons.shared
    var focusedReportNote: String?
    private var hasReportMarkers = false
    // Parked pages keep their live document like hidden tabs. Only recovery
    // may distinguish them from locked pages, and it must wait for display.
    enum PageAccess { case available, parked, locked }
    /// The built-in rule list, and the maintained filter lists that block beside it.
    private var ruleList: WKContentRuleList?
    private var filters: [WKContentRuleList] = []
    private var filtersOn = true
    /// The page on screen. WebKit's URL can already name a provisional destination while this one is visible.
    @Published private(set) var displayedPage: URL? {
        // The Connection panel closes with the page it was opened over.
        didSet { if displayedPage != oldValue { showsConnection = false } }
    }
    /// WebKit's own scheme for that page. A bundled page has a website's address and no connection.
    private var displayedScheme: String?
    /// The page on screen when a website sent it.
    var websiteShown: URL? { displayedScheme == ReleaseNotes.bundledScheme ? nil : displayedPage }
    /// Where a load the person asked for is going, until its page arrives or the load ends. A load that the page
    /// on screen started has none, so the page cannot name another site above its own content.
    @Published private var pickedAddress: URL?
    /// Back or Forward, until WebKit starts it. A step within the same page starts nothing.
    private var historyPick: (navigation: WKNavigation, address: URL)?
    private var historyDestination: URL?
    private var historyReload: SettingsReload?

    private var observations: [NSKeyValueObservation] = []
    /// Nil until the profile's blocking rules arrive. A load submitted before then is held for them.
    @Published private var privacySettings: PrivacySettings?
    @Published private var pendingLoad: PendingLoad?
    private(set) var reconstruction: WKNavigation?
    private(set) var currentNavigation: WKNavigation?
    private let retired = NSHashTable<WKNavigation>.weakObjects()
    private var processRiskGrace: Task<Void, Never>?
    private var attemptedBundledRecovery = false
    private var bundledLoad: (navigation: WKNavigation, url: URL)?
    private var attemptedProcessRecovery = false
    /// The load under way already had its one retry after a lost connection or a trip to the background.
    private var retriedLoad = false
    /// How long ago Xenon last loaded this tab's page again because its process ended. Nil once the person goes elsewhere.
    private var processReload: (() -> Duration)?
    private var recovering = false
    /// Whether the main frame has committed the page being loaded; until then WebKit still holds the last page's trust.
    @Published private(set) var committed = false {
        didSet {
            syncNavigationMarker()
            if !committed { cancelScreenshot() }
        }
    }
    /// Whether Xenon has let WebKit show the main frame's response for the page being loaded. WebKit commits it next.
    @Published private(set) var allowedResponse = false { didSet { syncNavigationMarker() } }
    /// WebKit asked Xenon to allow the main frame's navigation to the address last loaded. On a loaded machine its
    /// page process asks seconds after the load while Xenon is idle, so UI tests time Xenon's allowance from here.
    private(set) var askedNavigation = false { didSet { syncNavigationMarker() } }
    /// Xenon allowed the main frame's navigation to the address last loaded, so WebKit can send its request.
    @Published private(set) var allowedNavigation = false { didSet { syncNavigationMarker() } }
    /// WebKit started the main frame's load of that address, so its request is on its way. On a page process
    /// launched for the load, this comes seconds after Xenon allowed it on a loaded machine.
    @Published private(set) var startedNavigation = false { didSet { syncNavigationMarker() } }
    /// Whether the tab's page process has answered, to a new tab's no-op script or by starting a load.
    /// A slow machine can take seconds to launch one.
    @Published private(set) var pageProcessReady = false { didSet { syncNavigationMarker() } }
    /// Whether the tab's page scripts are read, so Xenon can allow its next navigation at once.
    @Published private(set) var pageScriptsReady = false
    /// Whether an address submitted now is requested at once: the page process has answered, the page's scripts
    /// are read and the blocking rules have arrived. UI tests time a first request from here.
    var readyToLoad: Bool { committed || pageProcessReady && pageScriptsReady && privacySettings != nil }
    /// Whether WebKit has drawn the committed document. Until then the last page stays on screen and WebKit drops
    /// every touch. Only a traced navigation asks, for the UI tests that tap the page next.
    private var drewDocument = false { didSet { syncNavigationMarker() } }
    /// UI tests time each stage of a navigation from here: WebKit starting the page's process, WebKit asking for
    /// the navigation, Xenon allowing it, WebKit starting its load, Xenon allowing the page's response, WebKit
    /// committing the document, then WebKit drawing it.
    var navigationMarker: String? {
        committed ? (drewDocument ? "Page.drawn" : "Page.committed") : allowedResponse ? "Page.allowed"
            : startedNavigation ? "Page.started" : allowedNavigation ? "Page.requested" : askedNavigation ? "Page.asked"
            : pageProcessReady ? "Page.ready" : nil
    }

    private func syncNavigationMarker() {
        guard let webView = loadedWebView else { return }
        let marker = navigationMarker
        if webView.accessibilityIdentifier != marker { webView.accessibilityIdentifier = marker }
    }
    private(set) var finished = false { didSet { if finished, idleTime == nil { idleTime = clock.stopwatch() } } }
    /// How long ago this document finished, kept through a load that ends without replacing it. Nil until then.
    private var idleTime: (() -> Duration)?
    /// Whether the load under way takes the place of the page that started it. WebKit does that for a page that
    /// redirects as it loads. A load of Xenon's own would leave that page in history, where Back only redirects again.
    private var replacesPage = false
    /// The address history last heard from this document. Nil until the document appears.
    private var recordedPage: URL?
    /// The visit history took when a page appeared, with the page's step in the tab, until the page finishes.
    private var openVisit: (page: URL, step: WKBackForwardListItem?, date: Date)?
    /// The visit waiting for a changed address to stay put.
    private var addressVisit: Task<Void, Never>?
    private(set) var hasRenderedDocument = false
    // A provisional link may fail or turn into a download, leaving the old document on screen.
    private var submittingForm = false
    private var loadedFromForm = false
    private let formPages = NSHashTable<WKBackForwardListItem>.weakObjects()
    /// Pages with a form sent from a frame.
    private let formFramePages = NSHashTable<WKBackForwardListItem>.weakObjects()
    /// Pages the person cleared since they were opened.
    private let forgottenPages = NSHashTable<WKBackForwardListItem>.weakObjects()
    /// What the list that came back allowed. WebKit made new entries for all its pages.
    private var restoredKeep = TabHistory.Keep.forNextLaunch
    /// Whether the reload under way is one Xenon offered, which must never send a form again.
    private var reloadsByAddress = false
    /// Shows the error when the page cannot say whether it has anything to read.
    private var readableDeadline: Task<Void, Never>?
    private var navigationSuspendedInBackground = false
    /// The page was in the background or on a folding iPhone Duo within the last three seconds, so losing its
    /// process is the system's doing and it may load again by itself.
    private var processAtRisk = false
    private var backgroundTop: (document: Int, distance: CGFloat)?
    let clock: any Clock<Duration>
    /// A submitted address waits for the blocking rules or the foreground.
    var holdsLoad: Bool { pendingLoad != nil }

    private struct PendingLoad {
        let url: URL
        let prefersBundled: Bool
        let countsAsVisit: Bool
        var deferredUntilForeground = false
        /// The step back or forward this load asks for again. A load of its address would drop the pages ahead of it.
        var step: WKBackForwardListItem?
        var followsProcessLoss = false
        var history: HeldHistory?
        /// The read under way for a stored history.
        var historyRead: UUID?
    }

    /// Back and Forward for a tab whose web view does not have them yet.
    enum HeldHistory {
        case ready(TabHistory)
        /// Read once the tab is shown, never on the main actor.
        case stored(@Sendable () async -> TabHistory?)

        /// The same list, unless it holds one of these pages.
        func unless(_ matches: @escaping @Sendable ([URL]) -> Bool) -> HeldHistory? {
            switch self {
            case .ready(let history): matches(history.pages) ? nil : self
            case .stored(let read): .stored {
                guard let history = await read(), !matches(history.pages) else { return nil }
                return history
            }
            }
        }
    }

    init(
        id: UUID = UUID(),
        url: URL? = nil,
        title: String = BrowserTab.startTitle,
        isPrivate: Bool = false,
        group: UUID? = nil,
        prefersBundled: Bool = false,
        restoring: Bool = false,
        history: HeldHistory? = nil,
        defaults: UserDefaults = .standard,
        clock: any Clock<Duration> = ContinuousClock(),
        websiteDataStore: WKWebsiteDataStore = .default()
    ) {
        self.clock = clock
        self.id = id
        self.group = isPrivate ? nil : group
        savedPage = url.map(Self.publicURL)
        self.url = savedPage
        pickedAddress = savedPage
        self.title = title
        self.isPrivate = isPrivate
        self.defaults = defaults
        self.regularWebsiteDataStore = websiteDataStore
        pendingLoad = url.map { PendingLoad(url: $0, prefersBundled: prefersBundled, countsAsVisit: !restoring, history: history) }
        super.init()
    }

    /// Whether sites open in their desktop layout until someone chooses. This follows WebKit, which leaves out the
    /// 5th generation iPad mini and, since iOS 26, the 6th generation and A17 Pro. Pixels tell them apart in any window.
    static let prefersDesktopSite: Bool = {
        guard UIDevice.current.userInterfaceIdiom == .pad else { return false }
        switch UIScreen.main.nativeBounds.width {
        case 1536: return false
        case 1488: if #available(iOS 26.0, *) { return false } else { return true }
        default: return true
        }
    }()

    /// Safari's user agents. Without its tokens, sites take a tab for an app's web view or an unsupported browser.
    private enum SafariAgent {
        private static let system = ProcessInfo.processInfo.operatingSystemVersion
        private static let version = "Version/\(system.majorVersion).\(system.minorVersion)"
        private static let engine = "AppleWebKit/605.1.15 (KHTML, like Gecko)"

        /// What WebKit appends to its own agent.
        static func suffix(desktop: Bool) -> String {
            version + (desktop ? " Safari/605.1.15" : " Mobile/15E148 Safari/604.1")
        }

        /// The whole agent for a layout the configuration's suffix does not fit.
        // ponytail: WebKit's frozen prefixes, written out; revisit if WebKit changes them.
        static func full(desktop: Bool) -> String {
            let release = system.majorVersion > 18 ? "18_7" : "\(system.majorVersion)_\(system.minorVersion)"
            let device = desktop ? "Macintosh; Intel Mac OS X 10_15_7" : "iPad; CPU OS \(release) like Mac OS X"
            return "Mozilla/5.0 (\(device)) \(engine) \(suffix(desktop: desktop))"
        }
    }

    /// Each displayed pane acquires its view once. Unopened tabs keep only their saved metadata.
    func displayWebView() -> WKWebView {
        if let loadedWebView {
            resumeAfterForeground()
            return loadedWebView
        }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = websiteDataStore ?? (isPrivate ? .nonPersistent() : regularWebsiteDataStore)
        configuration.preferences.isElementFullscreenEnabled = true
        // Off on iPhone unless asked for, and a video that may only play full screen never starts by itself.
        configuration.allowsInlineMediaPlayback = true
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.upgradeKnownHostsToHTTPS = true
        // WebKit adds the same suffix to both layouts' agents, so it fits the one this device opens with.
        configuration.applicationNameForUserAgent = SafariAgent.suffix(desktop: Self.prefersDesktopSite)
        configuration.setURLSchemeHandler(
            BundledChangelogSchemeHandler(tabShortID: String(id.uuidString.prefix(6)), isPrivate: isPrivate, updates: updates),
            forURLScheme: ReleaseNotes.bundledScheme
        )
        return activate(configuration)
    }

    /// Starts a new tab's page process alongside the keyboard and records when it answers.
    func prewarm() {
        warmPageProcess(in: displayWebView())
    }

    private func warmPageProcess(in webView: WKWebView) {
        webProcessWarmup?.cancel()
        webProcessWarmup = Task { [weak self, weak webView] in
            guard !Task.isCancelled, let webView else { return }
            _ = try? await webView.evaluateJavaScript("0")
            guard !Task.isCancelled, let self, loadedWebView === webView else { return }
            if !pageProcessReady { pageProcessReady = true }
            traceNavigation("process ready", in: webView)
        }
    }

    /// WebKit owns the initial navigation in a new window, including any form data.
    func openWindow(_ configuration: WKWebViewConfiguration, from opener: BrowserTab, url: URL, prompt: LinkPrompt?) -> WKWebView {
        openerID = opener.id
        self.url = Self.publicURL(url)
        linkPrompt = prompt
        ownLoad = url
        // Each tab applies its own per-site exceptions and scripts.
        configuration.userContentController = WKUserContentController()
        let webView = activate(configuration)
        // The opener can script the empty document before any navigation settles its layout. WebKit gives that
        // document its mobile agent, even on an iPad that opens desktop sites. An unset agent reads as empty.
        let agent = opener.loadedWebView?.customUserAgent ?? ""
        webView.customUserAgent = agent.isEmpty && Self.prefersDesktopSite ? SafariAgent.full(desktop: true) : agent
        return webView
    }

    /// A provisional destination, internal document or authorization reply cannot leave the browser.
    var continuationURL: URL? {
        guard !isPrivate, canKeepPage, !isPrivateLocked(), pageError == nil, committed,
              let url, BrowserEntry.web(url), let actual = loadedWebView?.url,
              BrowserEntry.web(actual), Self.publicURL(actual) == url,
              !PrivacySettings.hasAuthorizationResult(url) else { return nil }
        return url
    }

    /// Leave authorization results available to the page, but never keep a copy of the callback.
    /// The initial session save precedes WebKit's load, and URL observation can lag a redirect.
    var canKeepPage: Bool {
        !hasReportMarkers && !holdsCallback
    }

    /// The page is an authorization result. Its address must not be asked for again on Xenon's own suggestion.
    var holdsCallback: Bool {
        openerID != nil && (isCallbackDocument || PrivacySettings.hasAuthorizationResult(url)
            || PrivacySettings.hasAuthorizationResult(loadedWebView?.url))
    }

    private func activate(_ configuration: WKWebViewConfiguration) -> WKWebView {
        // A private popup inherits its opener's ephemeral store from WebKit.
        websiteDataStore = configuration.websiteDataStore
        // WebKit checks the actual user gesture before either policy or UI delegate callbacks.
        // This also covers script opens from frames and leaves tapped POST windows intact.
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.userContentController.add(PopUpObserver(), contentWorld: .defaultClient, name: "xenonBlockedPopUp")
        configuration.userContentController.add(TabTranslationController.Observer(), contentWorld: .defaultClient,
                                                name: "xenonTranslation")
        configuration.userContentController.add(FieldObserver(), contentWorld: .defaultClient, name: "xenonField")
        configuration.userContentController.add(PrintObserver(), contentWorld: .defaultClient, name: "xenonPrint")
        configuration.userContentController.add(CookieAnswerObserver(), contentWorld: PageTools.consentWorld,
                                                name: "xenonCookieAnswer")
        darkPages = DarkPages(configuration: configuration, network: stylesheetConfiguration) { [weak self] address, frame, view in
            try await self?.host?.allowsStylesheet(address, in: frame, of: view) == true
        }
        let webView = TabWebView(frame: .zero, configuration: configuration)
        darkPages?.onThemed = { [weak self, weak webView] pictured in
            guard let self, webView === loadedWebView else { return }
            snapshots.pageThemed(pictured: pictured)
        }
        darkPages?.heldHeight = { [weak self, weak webView] in
            guard let self, webView === loadedWebView else { return nil }
            return snapshots.rebuildingHeight
        }
        darkPages?.onScheme = { [weak self, weak webView] generation, dark in
            guard let self, let webView, webView === loadedWebView, generation == documents, siteIsDark != dark else { return }
            siteIsDark = dark
            if !dark { darkPageNotice = nil }
        }
        darkPages?.onEdges = { [weak self, weak webView] top, bottom in
            guard let self, let webView, webView === loadedWebView else { return }
            func colours(_ rgb: [Double]) -> [UIColor] {
                stride(from: 0, to: rgb.count, by: 3).map {
                    UIColor(red: rgb[$0] / 255, green: rgb[$0 + 1] / 255, blue: rgb[$0 + 2] / 255, alpha: 1)
                }
            }
            let (top, bottom) = (colours(top).first, colours(bottom))
            if !snapshots.keepsBand(from: top, bottom) { showEdges(top: top, bottom: bottom, in: webView) }
        }
        loadedWebView = webView
        syncNavigationMarker()
        traceNavigation("view created", in: webView)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        webView.allowsLinkPreview = true
        webView.isFindInteractionEnabled = true
        let refresh = UIRefreshControl()
        refresh.addAction(UIAction { [weak self, weak webView, weak refresh] _ in
            refresh?.endRefreshing()
            guard let self, let webView, loadedWebView === webView, !webView.isLoading,
                  !isPrivateLocked(), pageError == nil else { return }
            reload()
        }, for: .valueChanged)
        webView.scrollView.refreshControl = refresh
        observeWebView(webView)
        webView.registerForTraitChanges([UITraitUserInterfaceStyle.self]) { [weak self] (_: WKWebView, _: UITraitCollection) in
            Task { @MainActor in self?.applyDarkPagesSetting(ifChanged: true) }
        }
        webView.registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) {
            [weak self] (_: WKWebView, _: UITraitCollection) in self?.reader.refreshReaderAppearance()
        }
        installedScripts = nil
        if url != nil { snapshots.startCoverDeadline() }
        applyPrivacy(to: webView)
        // A navigation's policy waits for these. Read and install them while the page process starts and the address is typed.
        scriptPreparation?.cancel()
        scriptPreparation = Task { [weak self, weak webView] in
            guard let self, let webView else { return }
            await self.preparePageScripts(for: nil, in: webView)
        }
        // A restored tab waits for privacy rules before starting its load; launch the page process in parallel
        // so it is already running when the rules arrive.
        if let pendingLoad, privacySettings == nil, !shouldDeferPendingLoad(pendingLoad) {
            warmPageProcess(in: webView)
        }
        return webView
    }

    /// A blank tab left before the first navigation needs no web process in the background.
    func discardUnusedWebView() {
        guard url == nil, pendingLoad == nil, let webView = loadedWebView,
              webView.url == nil, !webView.isLoading else { return }
        releaseWebView(webView)
    }

    func evictPage() {
        guard let view = loadedWebView else { return }
        if let url, pendingLoad == nil, failedNavigation == nil {
            if holdsCallback || submittingForm || loadedFromForm || !Self.canDisplay(url) {
                // Never replay a form submission or an authorization response.
                showEndedProcess(of: url)
            } else {
                pendingLoad = PendingLoad(url: url, prefersBundled: displayedScheme == ReleaseNotes.bundledScheme,
                                          countsAsVisit: !committed && reconstruction == nil,
                                          deferredUntilForeground: true,
                                          history: capturedHistory(in: view).map(HeldHistory.ready))
                host?.saveHistory(of: self)
            }
        }
        clearBackgroundSuspension()
        reader.webView?.removeFromSuperview()
        replaceDocument()
        hasRenderedDocument = false
        committed = false
        isLoading = false
        finished = false
        askedNavigation = false
        allowedNavigation = false
        startedNavigation = false
        allowedResponse = false
        historyPick = nil
        historyDestination = nil
        bundledLoad = nil
        releaseWebView(view)
    }

    /// The tab's Back and Forward, from its web view or still waiting for one.
    var heldHistory: HeldHistory? {
        pendingLoad?.history ?? loadedWebView.flatMap(capturedHistory).map(HeldHistory.ready)
    }

    /// Nil when showing the page again could send a form or a sign-in reply again, or when WebKit's list is not at the
    /// tab's address.
    private func capturedHistory(in view: WKWebView) -> TabHistory? {
        let list = view.backForwardList
        guard let url, let current = list.currentItem, Self.publicURL(current.url) == url,
              !holdsCallback, !submittingForm, !loadedFromForm, Self.canDisplay(url),
              let state = view.interactionState as? Data else { return nil }
        let items = [current] + list.backList + list.forwardList
        let keep: TabHistory.Keep = if items.contains(where: { formPages.contains($0) || formFramePages.contains($0) }) {
            .whileOpen
        } else if isPrivate || !canKeepPage || items.contains(where: forgottenPages.contains) {
            .untilQuit
        } else {
            .forNextLaunch
        }
        return TabHistory(state: state, pages: items.flatMap(Self.addresses), top: snapshots.scrolledTop(of: view), keep: min(keep, restoredKeep))
    }

    /// An entry keeps the address it was asked for beside the one it reached.
    private static func addresses(of item: WKBackForwardListItem) -> [URL] {
        item.url == item.initialURL ? [item.url] : [item.url, item.initialURL]
    }

    /// The person cleared these pages. The open tab can still go back to them, but they are not saved again.
    func forgetHistory(where matches: @escaping @Sendable ([URL]) -> Bool) {
        if let items = loadedWebView?.backForwardList.items {
            for item in items where matches(Self.addresses(of: item)) { forgottenPages.add(item) }
        }
        switch pendingLoad?.history {
        case .ready(var history):
            guard matches(history.pages) else { return }
            history.keep = min(history.keep, .untilQuit)
            pendingLoad?.history = .ready(history)
        case .stored(let read)?:
            pendingLoad?.history = HeldHistory.stored(read).unless(matches)
            guard pendingLoad?.historyRead != nil else { return }
            // The reply under way can still hold what was cleared.
            pendingLoad?.historyRead = nil
            resumePendingLoad()
        case nil: break
        }
    }

    private func releaseWebView(_ webView: WKWebView) {
        observations.removeAll()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.stopLoading()
        webView.removeFromSuperview()
        retireNavigation()
        installedScripts = nil
        darkPages = nil
        readerEngine = nil
        pageProcessReady = false
        pageScriptsReady = false
        cookieAnswers = nil
        loadedWebView = nil
    }

    isolated deinit {
        TabSnapshotController.removePreview(for: id)
        pageDialogs?.cancelPanel()
        processRiskGrace?.cancel()
        readableDeadline?.cancel()
        addressVisit?.cancel()
        cancelTabTasks()
        observations.forEach { $0.invalidate() }
    }

    private func cancelTabTasks() {
        scriptPreparation?.cancel()
        scriptPreparation = nil
        webProcessWarmup?.cancel()
        webProcessWarmup = nil
        pinCheck?.cancel()
        pinCheck = nil
        pinIsStale = false
    }

    private func cancelPageWork() {
        pageDialogs?.addressSignIn = nil
        if loadedWebView != nil {
            snapshots.cancelCoverDeadline()
            snapshots.releaseHeldPage()
            translator.cancelCleanup()
            reader.cancelFontLookup()
        }
        cancelTabTasks()
    }

    /// The outgoing document may survive a cancelled navigation, a download or a trip to the background.
    private func resumePageWork() {
        translator.resumeCleanup()
        if reader.isReader, !isSceneBackgrounded() { reader.refreshReaderAppearance() }
    }

    private func retireNavigation() {
        departures += 1
        endDocumentPrompts()
        if loadCutShort != nil { loadCutShort = nil }
        reloadsByAddress = false
        readableDeadline?.cancel()
        readableDeadline = nil
        addressVisit?.cancel()
        if let currentNavigation { retired.add(currentNavigation) }
        currentNavigation = nil
        historyReload = nil
        reconstruction = nil
        restoringInteraction = false
        navigationSuspendedInBackground = false
        retriedLoad = false
        cancelPageWork()
    }

    func showEdges(top: UIColor?, bottom: [UIColor], in webView: WKWebView?) {
        edgeColour = top
        let middle = bottom.isEmpty ? nil : bottom[bottom.count / 2]
        if floorColour != middle { floorColour = middle }
        (webView as? TabWebView)?.floor.colours = bottom
        webView?.underPageBackgroundColor = top
    }

    /// Pass `started` when the page process reports a navigation it began, which Xenon has already allowed.
    /// `picked` is where the person asked to go, and nil for a load the page started.
    private func track(_ navigation: WKNavigation?, restoring: Bool = false, started: Bool = false, picked: URL? = nil) {
        guard navigation !== currentNavigation else { return }
        if currentNavigation != nil {
            retireNavigation()
            snapshots.clearLaunchPicture()
        }
        currentNavigation = navigation
        // An error covers the tab until the next page arrives. An empty tab has nothing to keep.
        if failedNavigation != nil, pageError == nil { failedNavigation = nil }
        pickedAddress = picked
        popUps.navigationBegan()
        finished = false
        navigationSuspendedInBackground = false
        if restoring { reconstruction = navigation }
        committed = false
        allowedResponse = false
        if !started {
            replacesPage = false
            askedNavigation = false
            allowedNavigation = false
        }
        startedNavigation = started
        snapshots.startCoverDeadline()
    }

    private func accepts(_ webView: WKWebView, _ navigation: WKNavigation?) -> Bool {
        loadedWebView === webView && !finished && navigation === currentNavigation
    }

    /// Policy can run before WebKit starts a navigation or after the previous one finished.
    /// A hidden page can keep loading, but a decision cannot cross a lock or a newer request.
    private func policyCheck(in view: WKWebView) -> () -> Bool {
        let access = pageAccess()
        return { [documents, currentNavigation, departures] in
            self.loadedWebView === view && self.pendingLoad == nil && self.documents == documents
                && self.currentNavigation === currentNavigation && self.departures == departures
                && self.pageAccess() == access
        }
    }

    func noteBackgrounding() {
        incomingLink = nil
        // A Duo scene can lose the negative part of the scroll offset as its status
        // area disappears. Remember only the part of the top inset still on screen.
        if isDisplayedInWindow(), let scroll = loadedWebView?.scrollView,
           scroll.contentOffset.y < 0, scroll.contentInset.top > 0,
           !scroll.isDragging, !scroll.isDecelerating {
            backgroundTop = (documents, max(0, scroll.contentInset.top + scroll.contentOffset.y))
        } else {
            backgroundTop = nil
        }
        cancelPageWork()
        pageDialogs?.cancelWaitingPanel()
        processRiskGrace?.cancel()
        processRiskGrace = nil
        // A previous recovery may still be waiting for a resource on this new trip.
        attemptedProcessRecovery = false
        retriedLoad = false
        if currentNavigation != nil, !finished {
            navigationSuspendedInBackground = true
        }
        if hasRenderedDocument || currentNavigation != nil {
            processAtRisk = true
        }
    }

    var pageHost: BrowserWebView.PageHost? { displayedWebView?.superview as? BrowserWebView.PageHost }

    /// Whether the page can be laid out for the other display of an iPhone Duo while a still stands in for it.
    var canLeadFold: Bool {
        url != nil && hasRenderedDocument && !isLoading && pageError == nil && !editingAddress && !wantsAddressFocus
            && watchingFrames.isEmpty && !isSceneBackgrounded()
    }

    /// The page moves between the displays with its scene active, and iOS can end its process on the way.
    func noteFolding() {
        pageHost?.foldingTab = self
        guard hasRenderedDocument else { return }
        processAtRisk = true
        processRiskGrace?.cancel()
        processRiskGrace = nil
        startProcessRiskGrace()
    }

    func clearBackgroundSuspension() {
        backgroundTop = nil
        processAtRisk = false
        processRiskGrace?.cancel()
        processRiskGrace = nil
    }

    func resumeAfterForeground() {
        guard !isSceneBackgrounded() else { return }
        resumePageWork()
        // Repair only the system's reset to zero, once, on the same document.
        // Leave genuine scrolling, navigation and a changed pane size alone.
        if let top = backgroundTop {
            backgroundTop = nil
            if top.document == documents, let scroll = loadedWebView?.scrollView,
               scroll.contentOffset.y == 0, top.distance < scroll.contentInset.top,
               !scroll.isDragging, !scroll.isDecelerating {
                scroll.contentOffset.y = top.distance - scroll.contentInset.top
            }
        }
        if processAtRisk {
            startProcessRiskGrace()
        }
        if pendingLoad != nil {
            resumePendingLoad()
        } else if !snapshots.hasDrawn, url != nil, loadedWebView != nil, failedNavigation == nil {
            snapshots.startCoverDeadline()
        }
        retryFailureIfDue()
        followWindowLayout()
    }

    /// Xenon came back to the front, or the device has a network again.
    func connectionMayHaveReturned() {
        guard failedNavigation?.retriesByItself == true, !isPlayingIonDrift else { return }
        failedNavigation?.retryIsDue = true
        retryFailureIfDue()
    }

    private func retryFailureIfDue() {
        guard failedNavigation?.retryIsDue == true, !isSceneBackgrounded(), isDisplayedInWindow(), !isPrivateLocked()
        else { return }
        retryFailedNavigation()
    }

    private func startProcessRiskGrace() {
        guard processAtRisk, processRiskGrace == nil, !isSceneBackgrounded() else { return }
        processRiskGrace = Task { [weak self, clock] in
            do { try await clock.sleep(for: .seconds(3)) } catch { return }
            guard !Task.isCancelled, let self, !isSceneBackgrounded() else { return }
            processAtRisk = false
            processRiskGrace = nil
        }
    }

    /// Ends a load that has no page to show. Without a `failure` nothing went wrong, so the tab stays empty.
    func interruptFirstLoad(failure message: String? = nil) {
        // A load stopped over a page leaves that page on screen, even one still waiting to be uncovered.
        guard !hasRenderedDocument else {
            snapshots.revealPage()
            return restoreTitle()
        }
        recovering = reconstruction != nil || pendingLoad?.countsAsVisit == false
        pendingLoad = nil
        retireNavigation()
        guard let message else { return leavePage(for: url, error: nil, provisional: true) }
        showNavigationFailure(NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut,
                                      userInfo: [NSLocalizedDescriptionKey: message]), destination: url, provisional: true)
    }

    var shortID: String { String(id.uuidString.prefix(6)) }

    /// UI tests launch with `-xenon.navigationTrace YES` to read when each stage of a navigation happened, on the
    /// host's uptime clock that their loopback fixture also keeps, so a stalled navigation names its wait.
    private static let tracesNavigation = UserDefaults.standard.bool(forKey: "xenon.navigationTrace")

    private func traceNavigation(_ event: String, in view: WKWebView? = nil) {
        guard Self.tracesNavigation, let view = view ?? loadedWebView else { return }
        let entry = String(format: "%.3f ", ProcessInfo.processInfo.systemUptime) + event
        let kept = view.accessibilityValue.map { $0.split(separator: ";").suffix(23).map(String.init) } ?? []
        view.accessibilityValue = (kept + [entry]).joined(separator: ";")
    }

    private func traceFirstFrame(in webView: WKWebView) {
        guard Self.tracesNavigation else { return }
        let document = documents
        webView.afterDrawnFrame { [weak self, weak webView] result in
            guard case .success = result, let self, let webView, webView === loadedWebView, document == documents else { return }
            drewDocument = true
            traceNavigation("drawn", in: webView)
        }
    }

    func load(_ url: URL, prefersBundled: Bool = false, addressInput: String? = nil, searchQuery: String? = nil,
              routed: Bool = false) {
        pendingProviderSearch = nil
        incomingLink = nil
        if !routed, host?.openInProfile(url, from: self, newWindow: false) == true { return }
        willOpenPage.send()
        attemptedProcessRecovery = false
        processReload = nil
        clearBackgroundSuspension()
        let destination = cleanedForLoad(url)
        queueLoad(destination, prefersBundled: prefersBundled, countsAsVisit: true,
                  addressInput: destination == url ? addressInput : nil, searchQuery: searchQuery)
    }

    /// Cleans an address about to load. `cleanLink` also serves copies and shares, which open nothing.
    private func cleanedForLoad(_ url: URL) -> URL {
        let destination = cleanLink(url)
        // A new tab made for this link has already counted it and stands on the clean address.
        if destination != url, destination != self.url { count(.tally(.linksCleaned), at: destination) }
        return destination
    }

    /// Cleans an address submitted before the saved settings were read, now that they say whether to. Its page has not
    /// been requested, so the clean one takes its place. A restored page keeps its saved address.
    func cleanHeldLoad() {
        guard let held = pendingLoad, held.countsAsVisit, held.history == nil else { return }
        let destination = cleanedForLoad(held.url)
        guard destination != held.url else { return }
        let signIn = pageDialogs?.addressSignIn?.credential
        queueLoad(destination, prefersBundled: held.prefersBundled, countsAsVisit: true, searchQuery: pendingSearchQuery)
        if let signIn, let url { dialogs.addressSignIn = (url, signIn) }
    }

    private func queueLoad(
        _ url: URL,
        prefersBundled: Bool,
        countsAsVisit: Bool,
        picked: Bool = true,
        addressInput: String? = nil,
        searchQuery: String? = nil,
        step: WKBackForwardListItem? = nil,
        followsProcessLoss: Bool = false
    ) {
        retireNavigation()
        committed = false
        allowedResponse = false
        askedNavigation = false
        allowedNavigation = false
        startedNavigation = false
        attemptedBundledRecovery = false
        recovering = false
        submittingForm = false
        snapshots.clearLaunchPicture()
        cleanedLoads = [url]
        snapshots.clearPagePreview()
        let canonical = Self.publicURL(url)
        controls = .shown
        self.url = canonical
        pickedAddress = picked ? canonical : nil
        self.addressInput = canonical == url ? addressInput : nil
        self.pendingSearchQuery = searchQuery
        faviconURL = nil
        failedNavigation = nil
        pendingLoad = PendingLoad(url: url, prefersBundled: prefersBundled, countsAsVisit: countsAsVisit,
                                  step: step, followsProcessLoss: followsProcessLoss)
        resumePendingLoad()
    }

    func resumePendingLoad() {
        guard let webView = loadedWebView, let pendingLoad else { return }
        guard !shouldDeferPendingLoad(pendingLoad) else { return }
        snapshots.startCoverDeadline()
        startPendingLoad(in: webView)
    }

    private func shouldDeferPendingLoad(_ load: PendingLoad) -> Bool {
        if load.deferredUntilForeground {
            return isSceneBackgrounded() || !isDisplayedInWindow() || isPrivateLocked()
        }
        return isSceneBackgrounded() && !load.countsAsVisit
    }

    private func startPendingLoad(in webView: WKWebView) {
        guard incomingLink == nil, let pendingLoad, !shouldDeferPendingLoad(pendingLoad) else { return }
        switch pendingLoad.history {
        case .stored(let read)?: return readHistory(read, for: pendingLoad.url)
        case .ready(let history)?:
            guard privacySettings != nil else { return }
            // The setter starts a navigation but returns no WKNavigation. Match it at
            // didStart. If WebKit rejects the state it installs no history entry.
            webView.interactionState = history.state
            if webView.backForwardList.currentItem != nil {
                self.pendingLoad = nil
                restoringInteraction = !pendingLoad.countsAsVisit
                restoredKeep = history.keep
                snapshots.restoreScroll(history.top)
                return
            }
            self.pendingLoad?.history = nil
        case nil: break
        }
        if pendingLoad.prefersBundled, changelogIndex.pages.current == nil {
            let load = changelogIndex.load
            Task { [weak self] in
                await load.value
                self?.resumePendingLoad()
            }
            return
        }
        let navigation: WKNavigation?
        var reloadsEntry = false
        // The tab can have given up that web view, or its page dropped the step, while this load waited.
        if let step = pendingLoad.step, webView.backForwardList.items.contains(step), let returning = webView.go(to: step) {
            navigation = returning
        } else if pendingLoad.prefersBundled,
                  let bundled = loadBundledChangelog(for: Self.publicURL(pendingLoad.url), in: webView) {
            navigation = bundled
        } else {
            guard privacySettings != nil else { return }
            if isPrivate, pendingLoad.url.host?.lowercased() == "kagi.com", host?.isWaitingForToken == true { return }
            let url = isPrivate ? Kagi.signedIn(pendingLoad.url, token: host?.kagiToken) : pendingLoad.url
            // Loading the address of the lost page anew would leave the same page one step behind it for Back.
            reloadsEntry = pendingLoad.followsProcessLoss && webView.backForwardList.currentItem?.url == url
            navigation = reloadsEntry ? webView.reload() : webView.load(URLRequest(url: url))
        }
        self.pendingLoad = nil
        if pendingLoad.followsProcessLoss { processReload = clock.stopwatch() }
        webProcessWarmup?.cancel()
        webProcessWarmup = nil
        traceNavigation("load", in: webView)
        track(navigation, restoring: !pendingLoad.countsAsVisit, picked: pickedAddress)
        if reloadsEntry { reloadsByAddress = true }
    }

    /// A history that is missing, damaged or saved at another page leaves the saved address to load.
    private func readHistory(_ read: @escaping @Sendable () async -> TabHistory?, for address: URL) {
        guard pendingLoad?.historyRead == nil else { return }
        let request = UUID()
        pendingLoad?.historyRead = request
        Task { [weak self] in
            let history = await read()
            guard let self, pendingLoad?.historyRead == request else { return }
            pendingLoad?.historyRead = nil
            pendingLoad?.history = history.flatMap { history in
                history.pages.first.map(Self.publicURL) == Self.publicURL(address) ? .ready(history) : nil
            }
            resumePendingLoad()
        }
    }

    static func publicURL(_ url: URL) -> URL {
        Kagi.withoutToken(ReleaseNotes.publicURL(for: url))
    }

    private var changelogIndex: (pages: AsyncResource<Set<String>>, load: Task<Void, Never>) {
        FeedbackConfiguration.changelogIndex(preview: updates?.preview ?? FeedbackConfiguration.shared.preview)
    }

    private func bundledChangelogURL(for url: URL) -> URL? {
        guard let pages = changelogIndex.pages.current else { return nil }
        return ReleaseNotes.bundledURL(for: url, pages: pages)
    }

    private func loadBundledChangelog(for url: URL, in view: WKWebView) -> WKNavigation? {
        guard let bundled = bundledChangelogURL(for: url),
              let navigation = view.load(URLRequest(url: bundled)) else { return nil }
        bundledLoad = (navigation, bundled)
        return navigation
    }

    /// A child window can inherit the opener's scheme handler. Check the requesting
    /// view's own allowed destination, then the committed document for its assets.
    func allowsBundledRequest(_ request: URLRequest, in view: WKWebView) -> Bool {
        guard view === loadedWebView, allowedNavigation,
              view.url?.scheme == ReleaseNotes.bundledScheme,
              request.mainDocumentURL.map({ $0.scheme == ReleaseNotes.bundledScheme }) ?? true else { return false }
        if let destination = dialogs.mainFrameDestination {
            return destination.scheme == ReleaseNotes.bundledScheme &&
                destination.absoluteString.prefix { $0 != "#" } == request.url?.absoluteString.prefix { $0 != "#" }
        }
        return committed && displayedScheme == ReleaseNotes.bundledScheme
    }

    /// Marks what this person reported on the installed release's own page.
    func updateReportedNotes() {
        guard !isPrivate, let view = loadedWebView, let raw = view.url,
              raw.scheme == ReleaseNotes.bundledScheme,
              Self.publicURL(raw) == ReleaseNotes.page(BrowserStore.version),
              let reports = updates?.reports, let build = reports.installed?.build else { return }
        let notes = host?.canShowReports == true && !isSceneBackgrounded() ? reports.reportedNotes : []
        guard hasReportMarkers || !notes.isEmpty else { return }
        hasReportMarkers = true
        snapshots.clearPagePreview()
        let focus = focusedReportNote ?? ""
        if !notes.isEmpty { focusedReportNote = nil }
        BundledChangelogSchemeHandler.badgeReported(
            notes, focus: focus, build: "\(build.channel.rawValue):\(build.version):\(build.number)", in: view, at: raw)
    }

    /// The address every control shows: the page on screen, where the person asked to go until that page arrives, or
    /// the address that failed. `url` can already name where the page on screen is trying to send the tab.
    var shownAddress: URL? {
        // A window that a page opened is empty until its first page arrives.
        guard url != nil, pageError == nil, !isLeftEmpty else { return url }
        return pickedAddress ?? displayedPage ?? (openerID == nil ? url : URL(string: "about:blank"))
    }

    /// The shown address as the pill, the tab overview and VoiceOver give it: its host, or for an address without
    /// one its scheme. A blob document has the host of its origin.
    var displayHost: String? {
        guard let address = shownAddress else { return nil }
        if address.absoluteString == "about:blank" { return address.absoluteString }
        let scheme = address.scheme?.lowercased() ?? ""
        let site = scheme == "blob" ? URL(string: String(address.absoluteString.dropFirst("blob:".count))) : address
        guard !Self.isUnnamed(address) else { return scheme + ":" }
        return DomainName.normalize(site?.host(percentEncoded: false)) ?? scheme + ":"
    }

    /// A page can write any site's name into an `about:` or `data:` address, and neither has an origin to show.
    private static func isUnnamed(_ address: URL) -> Bool { ["about", "data"].contains(address.scheme?.lowercased()) }

    var editableAddress: String {
        (lastError == nil ? nil : addressInput ?? pageError?.destination?.absoluteString)
            ?? shownAddress.flatMap { Self.isUnnamed($0) ? nil : $0.absoluteString } ?? ""
    }

    /// WebKit's URL names the page on screen once nothing is loading. Until then only a change of that page's own
    /// address, which cannot leave its origin, belongs to it.
    private func noteDisplayedPage(in webView: WKWebView) {
        guard loadedWebView === webView, pendingLoad == nil else { return }
        let settled = !webView.isLoading
        addressVisit?.cancel()
        if settled, pickedAddress != nil { pickedAddress = nil }
        guard let raw = webView.url, displayedPage != nil || openerID == nil else { return }
        let page = Self.publicURL(raw)
        let ownChange = committed && page.scheme == displayedPage?.scheme && page.host == displayedPage?.host
            && page.port == displayedPage?.port
        guard settled || ownChange else { return }
        displayedScheme = raw.scheme?.lowercased()
        if displayedPage != page { displayedPage = page }
        if settled { awaitVisit(to: page, in: webView) }
    }

    /// Sites such as YouTube move to another page without loading one. A second at rest gives the site time to
    /// name the page, and passes over the addresses a feed goes through as it scrolls.
    private func awaitVisit(to page: URL, in webView: WKWebView) {
        guard finished, let recordedPage, HistoryEntry.key(page) != HistoryEntry.key(recordedPage) else { return }
        addressVisit = Task { [weak self, weak webView, clock] in
            do { try await clock.sleep(for: .seconds(1)) } catch { return }
            guard !Task.isCancelled, let self, let webView else { return }
            recordVisit(to: page, title: name(of: page, in: webView), countsAsVisit: true)
        }
    }

    /// A page is a visit once it appears, even when it is left or stopped before it finishes.
    private func pageAppeared(_ page: URL, in webView: WKWebView) {
        // Loading an unfinished page again is still the same visit.
        let again = openVisit.map { HistoryEntry.key($0.page) } == HistoryEntry.key(page)
        let date = again ? openVisit?.date : Date()
        let recorded = recordVisit(to: page, title: name(of: page, in: webView), countsAsVisit: !again && reconstruction == nil)
        openVisit = again || recorded ? date.map { (page, webView.backForwardList.currentItem, $0) } : nil
    }

    /// Clearing history covers the page on screen, even one whose visit is still waiting.
    func dropWaitingVisit() {
        addressVisit?.cancel()
        if recordedPage != nil { recordedPage = displayedPage }
    }

    @discardableResult
    private func recordVisit(to page: URL, title: String, countsAsVisit: Bool) -> Bool {
        addressVisit?.cancel()
        recordedPage = page
        if finished { host?.saveHistory(of: self) }
        return host?.recordNavigation(of: self, to: page, title: title, countsAsVisit: countsAsVisit) == true
    }

    private func name(of page: URL, in webView: WKWebView) -> String {
        webView.title?.nilIfEmpty ?? page.host ?? page.absoluteString
    }

    enum Connection {
        case none, pending, http, https, mixed

        var title: String {
            switch self {
            case .none: "No website connection"
            case .pending: "Page is loading"
            case .http: "Connection is not secure"
            case .https: "Connection is secure"
            case .mixed: "Parts of this page are not secure"
            }
        }

        /// One plain sentence on what the title means for what is sent and shown.
        var detail: String {
            switch self {
            case .none: "This page does not come from a website."
            case .pending: "Xenon can check the connection once the page opens."
            case .http: "Do not enter passwords or card numbers here. Others on the network can see and change this page."
            case .https: "What you send to this site, such as passwords or card numbers, stays private on the way."
            case .mixed: "The page itself is encrypted, but some of what it shows is not, so others on the network can see or change it."
            }
        }

        /// Whether the page came over TLS and so has a certificate to show.
        var hasCertificate: Bool { self == .https || self == .mixed }

        var symbol: String {
            switch self {
            case .none, .pending: "info.circle"
            case .http, .mixed: "lock.open"
            case .https: "lock"
            }
        }
    }

    /// How the page on screen reached this device. A page that has not arrived has no connection to describe.
    var connection: Connection {
        guard failedNavigation == nil, let webView = loadedWebView else { return .none }
        guard pickedAddress == nil else { return .pending }
        switch displayedScheme {
        case "http": return .http
        case "https": return webView.hasOnlySecureContent ? .https : .mixed
        default: return .none
        }
    }

    /// The colour of the status band above the page, which the tab's preview shows too.
    var bandColour: UIColor {
        guard let webView = loadedWebView else { return .systemBackground }
        if let edgeColour { return edgeColour }
        // Left alone, WebKit reports the page's own background here.
        return Self.bandColour(named: webView.themeColor, own: webView.underPageBackgroundColor ?? .systemBackground,
                               dark: isDarkPage, traits: webView.traitCollection)
    }

    static func bandColour(named: UIColor?, own: UIColor, dark: Bool, traits: UITraitCollection) -> UIColor {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { return own }
        func page(_ colour: UIColor, over background: PageColour? = nil) -> PageColour? {
            let resolved = colour.resolvedColor(with: traits).cgColor
            guard resolved.pattern == nil,
                  let rgb = resolved.converted(to: space, intent: .defaultIntent, options: nil),
                  let channels = rgb.components, channels.count == 4 else { return nil }
            let alpha = Double(rgb.alpha)
            guard alpha < 1, let background else {
                return PageColour(red: channels[0], green: channels[1], blue: channels[2])
            }
            func blend(_ channel: CGFloat, over base: Double) -> Double {
                Double(channel) * alpha + base * (1 - alpha)
            }
            return PageColour(red: blend(channels[0], over: background.red),
                              green: blend(channels[1], over: background.green),
                              blue: blend(channels[2], over: background.blue))
        }
        guard let background = page(own) else { return own }
        let theme = named.flatMap { page($0, over: background) }
        let band = PageColour.band(named: theme, own: background, dark: dark)
        return UIColor(red: band.red, green: band.green, blue: band.blue, alpha: 1)
    }

    func reload() {
        // Until a page appears, WebKit's own reload targets the document it replaces.
        if let webView = loadedWebView, webView.isLoading, !committed, failedNavigation == nil, let url {
            // A form or an authorization result on its way is never asked for twice.
            guard !submittingForm, !holdsCallback else { return }
            if let item = historyStep(to: url) {
                retireNavigation()
                return pick(webView.go(to: item))
            }
            if url != displayedPage || loadedFromForm { return restartPendingLoad(of: url) }
        }
        // An interrupted response already retries by address, without replaying the request.
        if loadedFromForm, failedNavigation == nil, loadCutShort == nil {
            guard formReload == nil, !isPrivateLocked(), loadedWebView != nil else { return }
            formReload = UUID()
            return
        }
        performReload(countsAsVisit: true)
    }

    func answerFormReload(_ id: UUID, send: Bool) {
        guard formReload == id else { return }
        formReload = nil
        guard send, loadedFromForm, !isPrivateLocked(), failedNavigation == nil, committed else { return }
        performReload(countsAsVisit: true)
    }

    /// Let WebKit replay its own entry. Xenon never copies the form data.
    private func performReload(countsAsVisit: Bool) {
        guard let webView = loadedWebView else { return }
        if failedNavigation != nil {
            retryFailedNavigation(countsAsVisit: countsAsVisit)
            return
        }
        let navigation: WKNavigation?
        let cutShort = loadCutShort != nil
        if webView.url != nil {
            navigation = webView.reload()
        } else if let url {
            // A page still waiting to open keeps its Back and Forward, and stays a restored page if it is one.
            if holdsLoad { return resumePendingLoad() }
            return queueLoad(url, prefersBundled: true, countsAsVisit: countsAsVisit)
        } else {
            return
        }
        track(navigation, restoring: !countsAsVisit, picked: displayedPage)
        reloadsByAddress = cutShort
    }

    /// Asking again for the load under way would send a form again. A link from a form's answer is an ordinary load
    /// until its own page replaces that answer.
    private var repeatsForm: Bool { submittingForm || committed && loadedFromForm }

    /// The step back or forward under way to an address. WebKit selects its entry before the page arrives.
    private func historyStep(to address: URL) -> WKBackForwardListItem? {
        historyDestination == address ? loadedWebView?.backForwardList.currentItem : nil
    }

    private func restartPendingLoad(of target: URL) {
        queueLoad(target, prefersBundled: true, countsAsVisit: reconstruction == nil,
                  picked: pickedAddress != nil, addressInput: addressInput, searchQuery: pendingSearchQuery)
    }

    /// Stops the page on its way or still loading. Returns false when nothing was loading.
    @discardableResult
    func stop() -> Bool {
        guard let webView = loadedWebView, webView.isLoading, failedNavigation == nil else { return false }
        webView.stopLoading()
        interruptFirstLoad()
        return true
    }

    func reloadOrStop() {
        if !stop() { reload() }
    }

    nonisolated static let startTitle = "Start Page"
    nonisolated static let zoomSteps = [0.5, 0.75, 0.85, 1, 1.15, 1.25, 1.3, 1.4, 1.5, 1.6, 1.75, 2, 3]

    nonisolated static func zoomNeighbors(of zoom: Double) -> (lower: Double, higher: Double) {
        (zoomSteps.last { $0 < zoom } ?? zoom, zoomSteps.first { $0 > zoom } ?? zoom)
    }

    nonisolated static let zoomFoldedKey = "xenon.site.zoom.folded"
    nonisolated static let zoomOpenKey = "xenon.site.zoom.open"
    nonisolated static let darkPagesKey = DarkPageMode.key
    nonisolated static let translateIntoKey = "xenon.features.translateInto"
    nonisolated static let privateDarkPagesKey = DarkPageMode.privateKey
    nonisolated static let cookiePopupsKey = PrivacySettings.cookiePopupsKey
    nonisolated static let cookiePopupsDefault = PrivacySettings.cookiePopupsDefault

    /// Privacy follows the tab. A desktop or location change belongs only to the page that used the old choice.
    enum SettingsReload {
        case privacy
        case page(navigation: WKNavigation, url: URL?)
    }

    func applySettingsReload(_ request: SettingsReload, countsAsVisit: Bool = false) {
        // Changing settings never asks again for an address that failed or left the tab empty.
        guard failedNavigation == nil else { return }
        if case let .page(navigation, target) = request {
            // A provisional navigation keeps its identity when it commits a new document.
            guard currentNavigation === navigation, url == target else { return }
        }
        if case let .page(_, target?) = request, !committed, !submittingForm {
            guard loadedWebView?.isLoading == true, target.isHTTPOrHTTPS, !holdsCallback else { return }
            // Let Back or Forward select its history item before deciding whether that page can reload.
            if historyDestination == target {
                historyReload = request
                return
            }
            if target != displayedPage {
                // Restart the pending GET directly. WebKit's reload still targets the previous document,
                // which may itself be a POST response.
                return restartPendingLoad(of: target)
            }
        }
        guard !loadedFromForm, !submittingForm else {
            deferredSettingsNotice = UUID()
            return
        }
        performReload(countsAsVisit: countsAsVisit)
    }

    /// Appearance belongs to the document on screen. A reload belongs to the navigation in progress.
    func siteSettingsChanged(for host: String, from old: SiteSettings, to new: SiteSettings, reload: (SettingsReload) -> Void) {
        if DomainName.normalize(displayedPage?.host) == host {
            if new.zoom != old.zoom { applyZoom() }
            if new.darkPage != old.darkPage { applyDarkPagesSetting() }
        }
        guard DomainName.normalize(url?.host) == host else { return }
        if new.darkPage != old.darkPage, !committed, let view = loadedWebView, view.isLoading {
            stageTheme(wantsDarkPage(url, in: view), in: view)
        }
        if new.popUpBanners != old.popUpBanners { popUps.refreshPopUpBanner() }
        let desktopChanged = siteLayout(new) != siteLayout(old)
        if desktopChanged { (desktopRequest, pageLayout) = (nil, nil) }
        // WebKit holds a page to the answer it was given, so only a new document follows a changed one.
        // An answer just saved from the page's own question is the one the page has.
        let heardAnother = old.location != nil || dialogs.heardUnsavedLocation
        let locationChanged = !isPrivate && new.location != old.location && heardAnother
        if desktopChanged || locationChanged, let currentNavigation {
            reload(.page(navigation: currentNavigation, url: url))
        }
    }

    /// The layout chosen for the page, or nil where the device's own applies.
    func layoutChoice(for page: URL?) -> Bool? { siteLayout(siteSettings(page), request: desktopRequest) }

    private func siteLayout(_ site: SiteSettings, request: Bool? = nil) -> Bool? {
        DesktopSites.usesDesktop(tabRequest: request, site: site, allSites: host?.usesDesktopWhenWide == true,
                                 layout: host?.layout ?? .compact)
    }

    /// Folding or opening the device asks again for a page whose layout was chosen for the other display. A page with
    /// something to lose, such as typed text, a playing video or a call, keeps its layout until its next visit, and a
    /// page read in Reader until Reader closes. A resized iPad window never reloads a page.
    func followWindowLayout() {
        guard let host, host.folds, committed, let pageLayout, pageLayout.window != host.layout, let currentNavigation,
              websiteShown?.isHTTPOrHTTPS == true, pageLayout.isDesktop != layoutChoice(for: url) ?? Self.prefersDesktopSite,
              !reader.isReader, canEvictPage, isDisplayedInWindow(), !isSceneBackgrounded(), !isPrivateLocked() else { return }
        applySettingsReload(.page(navigation: currentNavigation, url: url))
    }

    func toggleDesktopSite() {
        desktopRequest = !isDesktopSite
        pageLayout = nil
        if let currentNavigation {
            applySettingsReload(.page(navigation: currentNavigation, url: url), countsAsVisit: true)
        }
    }

    func findOnPage() {
        displayedWebView?.findInteraction?.presentFindNavigator(showingReplace: false)
    }

    var readingVoice: String { defaults.string(forKey: AVSpeechSynthesisVoice.readingVoiceKey) ?? "" }

    /// The first explicit Listen request consumes the offer even when a good voice
    /// is already installed. Store no page, voice, or tab identity.
    func shouldOfferVoiceDownload(hasMatchingVoice: Bool) -> Bool {
        let key = "xenon.listen.voiceTipConsidered"
        guard !defaults.bool(forKey: key) else { return false }
        defaults.set(true, forKey: key)
        return !hasMatchingVoice
    }

    /// Zooms the page through its viewport: a page at 125% is laid out four fifths as wide and shown at 1.25,
    /// so text wraps and `vh` still measures the screen. CSS `zoom` and `WKWebView.pageZoom` both leave a
    /// `100vh` page taller than the screen.
    var effectiveZoom: Double { zoom ?? siteSettings(displayedPage ?? url).zoom ?? defaultZoom }

    private var hasPageZoom = false

    private func applyZoom() {
        reader.refreshReaderAppearance()
        guard hasRenderedDocument, let view = loadedWebView, PageScripts.loaded else { return }
        let scale = effectiveZoom
        guard scale != 1 || hasPageZoom else { return }
        hasPageZoom = scale != 1
        // Queue the change on this document, in order, even if the user immediately resets it.
        view.evaluateJavaScript(PageScripts.app.call("PageZoom", "\(scale)"), in: nil, in: .defaultClient, completionHandler: nil)
    }

    /// With recolouring off, a CSSOM edit can change the site's scheme without
    /// a DOM mutation. Recheck at activation instead of installing page-world hooks.
    func performDarkPageAction() {
        guard let view = loadedWebView, hasRenderedDocument, !isDarkPage else { return toggleDarkPage() }
        view.callAsyncJavaScript("await globalThis.__xenonObserveScheme?.()", in: nil,
                                 in: .defaultClient) { [weak self, weak view, documents] result in
            guard case .success = result, let self, let view, view === loadedWebView,
                  self.documents == documents, !isDarkPage, isDisplayedInWindow(), !isPrivateLocked() else { return }
            toggleDarkPage()
        }
    }

    /// The choice lasts for the site: as its Website Settings
    /// override in a regular tab, and until the last private tab closes in private browsing.
    func toggleDarkPage() {
        guard let view = loadedWebView else { return }
        if siteIsDark {
            darkPageNotice = UUID()
            return
        }
        let wanted = !isDarkPage
        // The choice belongs to the page on screen, even while another one is on its way.
        let inherited = inheritedDarkPage(for: displayedPage).enabled(darkAppearance: view.traitCollection.userInterfaceStyle == .dark)
        setDarkPageOverride(wanted == inherited ? nil : wanted, for: displayedPage)
        // A page with no site, such as a local file, keeps a one-off change.
        if isDarkPage != wanted { setDarkPage(wanted) }
    }

    func darkPageOverride(for page: URL?) -> Bool? {
        siteSettings(page).darkPage
    }

    func setDarkPageOverride(_ choice: Bool?, for page: URL?) {
        host?.rememberDarkPage(choice, for: page, in: self)
    }

    func inheritedDarkPage(for page: URL?) -> DarkPageMode {
        inheritedDarkPage(for: page,
                          regular: defaults.string(forKey: Self.darkPagesKey).flatMap(DarkPageMode.init(rawValue:)) ?? .off,
                          privateMode: defaults.string(forKey: Self.privateDarkPagesKey).flatMap(DarkPageMode.init(rawValue:)))
    }

    func inheritedDarkPage(for page: URL?, regular: DarkPageMode, privateMode: DarkPageMode?) -> DarkPageMode {
        guard isPrivate else { return regular }
        // A site excluded before the private switch became a picker must stay excluded.
        // Only an explicit change for this site in private browsing can override that exclusion.
        let saved = host?.siteSettings(for: page, in: nil).darkPage
        if saved == false { return .off }
        return privateMode ?? (saved == true ? .on : regular)
    }

    func wantsDarkPage(_ page: URL?, in view: WKWebView) -> Bool {
        darkPageOverride(for: page) ?? inheritedDarkPage(for: page).enabled(darkAppearance: view.traitCollection.userInterfaceStyle == .dark)
    }

    /// Values that can change an already loaded document without a site settings edit.
    struct Preferences: Equatable {
        let darkPages: String?
        let privateDarkPages: String?
        let popUpBanners: Bool
        let reader: ReaderAppearance.Selection
        let answerCookies: Bool

        @MainActor init(_ defaults: UserDefaults) {
            darkPages = defaults.string(forKey: BrowserTab.darkPagesKey)
            privateDarkPages = defaults.string(forKey: BrowserTab.privateDarkPagesKey)
            popUpBanners = NoticeKind.popUps.enabled(in: defaults)
            reader = ReaderAppearance.Selection(defaults)
            answerCookies = defaults.bool(forKey: BrowserTab.cookiePopupsKey)
        }
    }

    func preferencesChanged(from old: Preferences, to new: Preferences) {
        if old.darkPages != new.darkPages || (isPrivate && old.privateDarkPages != new.privateDarkPages) {
            applyDarkPagesSetting(ifChanged: true)
        }
        if old.popUpBanners != new.popUpBanners { popUps.refreshPopUpBanner() }
        if old.reader != new.reader { reader.refreshReaderAppearance() }
        if old.answerCookies != new.answerCookies, !new.answerCookies, cookieAnswers != nil, let view = loadedWebView {
            cookieAnswers = nil
            installScripts(in: view, dark: darkPages?.installed ?? false)
        }
    }

    private func applyDarkPagesSetting(ifChanged: Bool = false) {
        guard let view = loadedWebView else { return }
        // The address can already name a download or a provisional load. Its own
        // preference is staged separately and becomes live only at commit.
        let wanted = wantsDarkPage(displayedPage ?? url, in: view)
        guard !ifChanged || wanted != lastDarkPreference else { return }
        lastDarkPreference = wanted
        setDarkPage(wanted)
    }

    private func setDarkPage(_ enabled: Bool) {
        guard let view = loadedWebView else { return }
        // A one-off change belongs to the displayed document. Keep a provisional load's
        // document-start preference intact until WebKit commits or cancels that load.
        if committed || currentNavigation == nil { stageTheme(enabled, in: view) }
        let reveal = snapshots.holdForThemeChange(in: view, enabling: enabled)
        darkPages?.apply(to: view, enabled: enabled, reveal: reveal)
        isDarkPage = enabled
    }

    /// The page scripts' sources, read once off the main actor and kept for every later navigation.
    private func readPageScripts() async -> (reader: String?, consent: (engine: String, probe: String)?) {
        guard let darkPages else { return (nil, nil) }
        let reader = readerEngine == nil ? TabReaderController.readerSource : nil
        await PageScripts.load()
        await darkPages.prepare()
        let source = answersCookies && cookieAnswers == nil ? await PageTools.consentSource.value : nil
        let engine = await reader?.value
        return (engine, source)
    }

    private func preparePageScripts(for page: URL?, in view: WKWebView, while current: () -> Bool = { true }) async {
        guard darkPages != nil, view === loadedWebView else { return }
        let (engine, source) = await readPageScripts()
        guard current() else { return }
        traceNavigation("scripts read", in: view)
        guard !Task.isCancelled, view === loadedWebView else { return }
        // A prewarm call must not overwrite theme or script state for a navigation that already started.
        if page == nil, currentNavigation != nil || committed { return }
        let destination = (page ?? pendingLoad?.url ?? url).map(Self.publicURL)
        if let page { stageRules(for: Self.publicURL(page), in: view) }
        let dark = wantsDarkPage(destination, in: view)
        if (readerEngine == nil && engine != nil) || answersCookies != (cookieAnswers != nil) || darkPages?.installed == nil {
            if readerEngine == nil, let engine {
                readerEngine = WKUserScript(source: engine, injectionTime: .atDocumentEnd,
                                            forMainFrameOnly: true, in: .defaultClient)
            }
            cookieAnswers = answersCookies ? cookieAnswers ?? source.map {
                (WKUserScript(source: $0.engine, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: PageTools.consentWorld),
                 WKUserScript(source: $0.probe, injectionTime: .atDocumentEnd, forMainFrameOnly: false, in: PageTools.consentWorld))
            } : nil
            installScripts(in: view, dark: dark)
        } else {
            stageTheme(dark, in: view)
        }
        if view === loadedWebView, !pageScriptsReady { pageScriptsReady = true }
    }

    private func restoreDisplayedPage(in view: WKWebView) {
        stageRules(for: displayedPage, in: view)
        stageTheme(isDarkPage, in: view)
    }

    private func stageRules(for page: URL?, in view: WKWebView) {
        if filtersOn != usesFilters(for: page) { attachRuleLists(to: view, for: page) }
    }

    private func usesFilters(for page: URL?) -> Bool {
        page.map { host?.isExcepted($0, in: self) == true } != true
    }

    private func stageTheme(_ wanted: Bool, in view: WKWebView) {
        guard view === loadedWebView, darkPages?.installed != wanted else { return }
        installScripts(in: view, dark: wanted)
    }

    private var answersCookies: Bool { defaults.bool(forKey: Self.cookiePopupsKey) }

    // ponytail: the page is asked on load and at most five times a second while it scrolls, so a bar that
    // pins without a scroll goes unseen until the next one. A script that reports the change is the upgrade.
    /// Looks again at whether the page holds a bar at its top, and one at its bottom.
    func notePinnedTop() {
        // A page still under the picture is checked once it is rebuilt.
        guard !isSceneBackgrounded(), !snapshots.heldPageKeepsBand else { return }
        pinIsStale = true
        guard pinCheck == nil else { return }
        pinCheck = Task { [weak self] in
            while !Task.isCancelled, await self?.samplePinnedBars() == true {
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            }
            if !Task.isCancelled { self?.pinCheck = nil }
        }
    }

    /// The last scroll callback can precede sticky layout. Sample once more after scrolling settles.
    private func samplePinnedBars() async -> Bool {
        let settling = !pinIsStale
        pinIsStale = false
        let document = documents
        if let pins = await pinnedBars(), !Task.isCancelled, document == documents, !snapshots.heldPageKeepsBand {
            if pins.top, topBar != pins.topBar { topBar = pins.topBar }
            for (edge, pinned) in [(\BrowserTab.pinsItsTop, pins.top), (\.pinsItsBottom, pins.bottom)]
            where self[keyPath: edge] != pinned {
                // Rubber-banding can briefly move a fixed bar off the hit-test line. Recheck
                // after the scroll settles before taking its space away.
                if !pinned, let scroll = loadedWebView?.scrollView,
                   scroll.isDragging || scroll.isDecelerating || pinIsStale {
                    pinIsStale = true
                } else {
                    self[keyPath: edge] = pinned
                }
            }
        }
        return !settling || pinIsStale
    }

    /// Takes the page's bars at once, if it is still the `current` one when it answers.
    func readPinnedBars(while current: () -> Bool) async {
        if let pins = await pinnedBars(), current() { (pinsItsTop, pinsItsBottom, topBar) = pins }
    }

    /// Install the probe once in each main document, including pages restored from history.
    private static let pinnedBarsScript = WKUserScript(
        source: "globalThis.__xenonPinnedBars = (bottom, pane) => " + PageScripts.app.call("PinnedBars", "bottom", "pane"),
        injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .defaultClient
    )

    private static let readingPlaceScript = WKUserScript(
        source: PageScripts.app.call("ReadingPlace"), injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .defaultClient
    )

    /// A bottom bar is looked for only where the web view keeps it clear by its frame.
    private func pinnedBars() async -> (top: Bool, bottom: Bool, topBar: CGFloat)? {
        let host = loadedWebView?.superview as? BrowserWebView.PageHost
        let framed = host?.usesObscuredInsets == false
        let probe = "globalThis.__xenonPinnedBars?.(\(framed), \(host?.bounds.height ?? 0))"
        guard let pins = await run(probe) as? [Double],
              pins.count == 2 else { return nil }
        return (pins[0] >= 0, pins[1] >= 0, pins[0] * (loadedWebView?.bounds.width ?? 0))
    }

    /// Xenon's page tools run apart from the page's own scripts.
    /// Asks for `script` only once the scripts are read: a command can come before the first page does.
    func run(_ script: @autoclosure () -> String) async -> Any? {
        await PageScripts.load()
        return try? await loadedWebView?.evaluateJavaScript(script(), contentWorld: .defaultClient)
    }

    /// Names the tab after the page WebKit holds again, once a load that failed or stopped has taken its title.
    private func restoreTitle() {
        guard let webView = loadedWebView, let item = webView.backForwardList.currentItem else { return }
        let name = webView.title?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            ?? item.title?.nilIfEmpty ?? Self.publicURL(item.url).host
        if let name, title != name { title = name }
    }

    /// WebKit's own Back skips the page under an error, since it never left that page.
    private func syncCanGoBackAndForward() {
        let hasStep = failedNavigation?.step != nil
        let back = hasStep ? !navigationHistory(backwards: true).isEmpty
            : failedNavigation?.previousPage != nil || loadedWebView?.canGoBack == true
        let forward = hasStep ? !navigationHistory(backwards: false).isEmpty : loadedWebView?.canGoForward == true
        if canGoBack != back { canGoBack = back }
        if canGoForward != forward { canGoForward = forward }
    }

    private func clearFailedNavigation() {
        guard failedNavigation != nil else { return }
        addressInput = nil
        pendingSearchQuery = nil
        failedNavigation = nil
    }

    func goBack() {
        guard let webView = loadedWebView else { return }
        if failedNavigation?.step != nil {
            if let item = navigationHistory(backwards: true).first { go(to: item) }
            return
        }
        let previousPage = failedNavigation?.previousPage
        guard previousPage != nil || webView.canGoBack else { return }
        clearFailedNavigation()
        guard let previousPage else { return pick(webView.goBack()) }
        returnToPageUnderError(previousPage, in: webView)
    }

    private func returnToPageUnderError(_ previousPage: URL, in webView: WKWebView) {
        guard hasRenderedDocument else {
            url = previousPage
            restoreTitle()
            guard !holdsCallback else { return showEndedProcess(of: previousPage) }
            processReload = nil
            track(webView.reload(), restoring: true, picked: previousPage)
            reloadsByAddress = true
            return
        }
        resumeDisplayedDocument(at: previousPage)
    }

    /// The provisional load ended without replacing the page. Restore its tools without recording another visit.
    private func resumeDisplayedDocument(at page: URL) {
        resumePageWork()
        pickedAddress = nil
        url = page
        restoreTitle()
        reconstruction = nil
        recovering = false
        addressInput = nil
        pendingSearchQuery = nil
        committed = true
        allowedResponse = true
        finished = true
        openVisit = nil
        // The load that ended here may have cut short the wait of an address the page had just moved to.
        if let loadedWebView { noteDisplayedPage(in: loadedWebView) }
        followWindowLayout()
    }

    func goForward() {
        if failedNavigation?.step != nil {
            if let item = navigationHistory(backwards: false).first { go(to: item) }
            return
        }
        guard let webView = loadedWebView, webView.canGoForward else { return }
        pick(webView.goForward())
    }

    /// WebKit's URL names the destination as soon as it is asked to go there.
    private func pick(_ navigation: WKNavigation?) {
        // The person's step takes the place of a reload WebKit has not asked about yet.
        reloadsByAddress = false
        guard let navigation, let address = loadedWebView?.url else { return }
        historyPick = (navigation, Self.publicURL(address))
    }

    /// The steps behind or ahead of the page or error on screen, the nearest first.
    func navigationHistory(backwards: Bool) -> [WKBackForwardListItem] {
        guard let history = loadedWebView?.backForwardList else { return [] }
        if let step = failedNavigation?.step {
            let steps = history.items
            guard let index = steps.firstIndex(where: { $0 === step }) else { return [] }
            return backwards ? steps[..<index].reversed() : Array(steps[(index + 1)...])
        }
        guard backwards else { return history.forwardList }
        let covered = failedNavigation?.previousPage == nil ? nil : history.currentItem
        return [covered].compactMap { $0 } + history.backList.reversed()
    }

    func historyTitle(_ item: WKBackForwardListItem) -> String {
        item.title?.nilIfEmpty ?? Self.publicURL(item.url).absoluteString
    }

    func go(to item: WKBackForwardListItem) {
        guard let webView = loadedWebView else { return }
        let isUnderError = item === webView.backForwardList.currentItem
        if failedNavigation?.step != nil {
            clearFailedNavigation()
            if isUnderError { return returnToPageUnderError(Self.publicURL(item.url), in: webView) }
        } else if isUnderError {
            return goBack()
        }
        pick(webView.go(to: item))
    }

    static let ionDriftBestScoreKey = "xenon.ionDrift.bestScore"

    /// High score for the offline Ion Drift mini-game. Private tabs stay strictly in tab-owned memory.
    var ionDriftBestScore: Int {
        isPrivate ? privateIonDriftBestScore : defaults.integer(forKey: Self.ionDriftBestScoreKey)
    }

    func recordIonDriftBestScore(_ score: Int) {
        if isPrivate {
            if score > privateIonDriftBestScore { privateIonDriftBestScore = score }
            return
        }
        guard score > defaults.integer(forKey: Self.ionDriftBestScoreKey) else { return }
        defaults.set(score, forKey: Self.ionDriftBestScoreKey)
    }

    var canRetryFailedNavigation: Bool { failedNavigation.map { $0.error?.allowsRetry ?? canKeepPage } == true }

    func retryFailedNavigation() { retryFailedNavigation(countsAsVisit: true) }

    private func retryFailedNavigation(countsAsVisit: Bool) {
        guard canRetryFailedNavigation, let destination = pageError == nil ? url : pageError?.destination else { return }
        attemptedProcessRecovery = false
        processReload = nil
        clearBackgroundSuspension()
        failureRetries += 1
        queueLoad(destination, prefersBundled: true, countsAsVisit: countsAsVisit && !recovering,
                  addressInput: addressInput, searchQuery: pendingSearchQuery, step: failedNavigation?.failedStep)
        recovering = false
    }

    private func showNavigationFailure(_ error: NSError, destination: URL?, provisional: Bool) {
        let classified = PageError.classify(
            domain: error.domain,
            code: error.code,
            localizedDescription: error.localizedDescription,
            destination: destination,
            addressInput: addressInput,
            explicitSearchQuery: pendingSearchQuery,
            canKeepPage: canKeepPage
        )
        // An error takes the place of the page that appeared. A retry counts the visit again, unless it recovers one.
        if committed, !recovering, let visit = openVisit {
            openVisit = nil
            host?.withdrawVisit(of: self, to: visit.page, since: visit.date)
        }
        leavePage(for: classified.destination, error: classified, provisional: provisional)
        let failedPage = classified.destination
        let site = failedPage?.isWebAddress == true ? DomainName.normalize(failedPage?.host) : nil
        count(.pageFailed(classified.kind, host: site), at: failedPage)
    }

    /// Leaves the tab at an address whose page never arrived, under `error` or empty.
    private func leavePage(for destination: URL?, error: PageError?, provisional: Bool) {
        let previous = provisional ? loadedWebView?.backForwardList.currentItem.map { Self.publicURL($0.url) } : nil
        retireNavigation()
        pickedAddress = nil
        if let destination {
            url = destination
            let named = displayedPage ?? savedPage
            if title == Self.startTitle || destination != named, let host = destination.host {
                title = host
            }
        }
        failedNavigation = FailedNavigation(
            error: error,
            previousPage: previous == destination ? nil : previous,
            failedStep: provisional && !repeatsForm ? destination.flatMap(historyStep) : nil,
            retriesByItself: [.offline, .timedOut].contains(error?.kind) && !repeatsForm
        )
        controls = .shown
        snapshots.clearLaunchPicture()
        snapshots.revealPage()
    }

    /// Regular built-in rules include saved exceptions. Private tabs use a host-free list and
    /// switch it together with the filter lists as the top-level site changes.
    private func attachRuleLists(to webView: WKWebView, for page: URL?) {
        filtersOn = usesFilters(for: page)
        let differs = displayedPage != nil && usesFilters(for: displayedPage) != filtersOn
        darkPages?.setPolicyTransition(differs && (!filters.isEmpty || (isPrivate && ruleList != nil)), in: webView)
        installContentRules(on: webView.configuration.userContentController, for: page)
    }

    func installContentRules(on controller: WKUserContentController, for page: URL?) {
        let filtersOn = usesFilters(for: page)
        controller.removeAllContentRuleLists()
        if let ruleList, !isPrivate || filtersOn { controller.add(ruleList) }
        if filtersOn { filters.forEach(controller.add) }
    }

    func configurePrivacy(ruleList: WKContentRuleList?, filters: [WKContentRuleList], settings: PrivacySettings) {
        self.ruleList = ruleList
        self.filters = filters
        privacySettings = settings
        if let webView = loadedWebView { applyPrivacy(to: webView) }
        if let view = reader.webView { installContentRules(on: view.configuration.userContentController, for: displayedPage) }
    }

    /// The incoming link stays in Xenon, so its page can load.
    func keepIncomingLink() {
        guard incomingLink != nil else { return }
        incomingLink = nil
        resumePendingLoad()
    }

    /// An app took the incoming link, so its page is never requested. False if the page is no longer waiting.
    func dropHeldLoad() -> Bool {
        guard holdsLoad else { return false }
        incomingLink = nil
        pendingLoad = nil
        return true
    }

    private func applyPrivacy(to webView: WKWebView) {
        let destination = (pendingLoad?.url ?? webView.url ?? url).map(Self.publicURL)
        if let privacySettings {
            attachRuleLists(to: webView, for: destination)
            webView.configuration.defaultWebpagePreferences.allowsContentJavaScript = !privacySettings.blockScripts
        }
        installScripts(in: webView, dark: darkPages?.installed ?? wantsDarkPage(destination, in: webView))
        startPendingLoad(in: webView)
    }

    private func installScripts(in webView: WKWebView, dark: Bool) {
        let desired = InstalledScripts(
            gpc: privacySettings?.sendGlobalPrivacyControl == true,
            dnt: privacySettings?.sendDoNotTrack == true,
            dark: darkPages?.hasLibrary == true ? dark : nil,
            reader: readerEngine != nil,
            consent: answersCookies && cookieAnswers != nil
        )
        guard PageScripts.loaded, installedScripts != desired else { return }
        let previous = installedScripts
        installedScripts = desired
        let controller = webView.configuration.userContentController
        let privacyScript: WKUserScript? = if desired.hasPrivacy {
            WKUserScript(
                source: PageScripts.app.call("PrivacySignals", "\(desired.gpc)", "\(desired.dnt)"),
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false
            )
        } else { nil }
        // When privacy settings arrive after prewarmed page scripts are already installed, append the
        // small privacy script instead of removing and re-sending ~1 MB of DarkPages/Readability/Consent scripts.
        if let previous, let privacyScript, !previous.hasPrivacy,
           previous.dark == desired.dark, previous.reader == desired.reader, previous.consent == desired.consent {
            controller.addUserScript(privacyScript)
            return
        }
        traceNavigation("scripts reinstalled", in: webView)
        controller.removeAllUserScripts()
        PopUpObserver.install(on: controller)
        PrintObserver.install(on: controller)
        controller.addUserScript(Self.pinnedBarsScript)
        controller.addUserScript(Self.readingPlaceScript)
        controller.addUserScript(FieldObserver.activity)
        if let script = FieldObserver.script { controller.addUserScript(script) }
        if let privacyScript { controller.addUserScript(privacyScript) }
        darkPages?.install(on: controller, enabled: dark)
        if let readerEngine { controller.addUserScript(readerEngine) }
        if answersCookies, let cookieAnswers {
            controller.addUserScript(cookieAnswers.engine)
            controller.addUserScript(cookieAnswers.probe)
        }
    }

    func answerCookies(in frame: WKFrameInfo) {
        guard !frame.isMainFrame, answersCookies, let cookieAnswers else { return }
        loadedWebView?.evaluateJavaScript(cookieAnswers.engine.source, in: frame, in: PageTools.consentWorld, completionHandler: nil)
    }

    private func observeWebView(_ webView: WKWebView) {
        observations = [
            webView.observe(\.title, options: [.new]) { [weak self] webView, _ in
                MainActor.assumeIsolated {
                    guard let self, self.loadedWebView === webView, self.failedNavigation == nil else { return }
                    self.title = webView.title?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                        ?? webView.url.map(Self.publicURL)?.host ?? self.url?.host
                        ?? BrowserTab.startTitle
                    // A page that corrects its own address keeps its step. Another page of the site takes a new one.
                    if let visit = self.openVisit, visit.step === webView.backForwardList.currentItem, webView.title?.nilIfEmpty != nil {
                        self.host?.retitleVisit(to: visit.page, title: self.name(of: visit.page, in: webView))
                    }
                }
            },
            webView.observe(\.url, options: [.new]) { [weak self] webView, _ in
                MainActor.assumeIsolated {
                    // A login token never reaches the address field, the share sheet or a saved session.
                    if let self, self.loadedWebView === webView {
                        DiagnosticLog.record("tab[\(self.shortID)] KVO url=\(DiagnosticLog.redacted(webView.url, isPrivate: self.isPrivate))")
                        if self.failedNavigation == nil, self.pendingLoad == nil, let url = webView.url {
                            self.url = Self.publicURL(url)
                        }
                        self.noteDisplayedPage(in: webView)
                    }
                }
            },
            webView.scrollView.observe(\.contentOffset) { [weak self, weak webView] _, _ in
                MainActor.assumeIsolated {
                    if let self, let webView, self.loadedWebView === webView { self.snapshots.noteScroll(in: webView) }
                }
            },
            webView.scrollView.observe(\.contentSize) { [weak self, weak webView] _, _ in
                MainActor.assumeIsolated {
                    if let self, let webView, self.loadedWebView === webView { self.snapshots.pageGrew(in: webView) }
                }
            },
            // The band above the page is redrawn when the colour the page names for browser chrome changes.
            webView.observe(\.themeColor) { [weak self] webView, _ in
                MainActor.assumeIsolated {
                    if let self, self.loadedWebView === webView {
                        DiagnosticLog.record("tab[\(self.shortID)] KVO themeColor=\(DiagnosticLog.colorDesc(webView.themeColor))")
                        self.objectWillChange.send()
                    }
                }
            },
            webView.observe(\.underPageBackgroundColor) { [weak self] webView, _ in
                MainActor.assumeIsolated {
                    if let self, self.loadedWebView === webView {
                        DiagnosticLog.record("tab[\(self.shortID)] KVO underPage=\(DiagnosticLog.colorDesc(webView.underPageBackgroundColor))")
                        self.objectWillChange.send()
                    }
                }
            },
            webView.observe(\.canGoBack, options: [.new]) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.syncCanGoBackAndForward() }
            },
            webView.observe(\.canGoForward, options: [.new]) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.syncCanGoBackAndForward() }
            },
            webView.observe(\.hasOnlySecureContent, options: [.new]) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.objectWillChange.send() }
            },
            webView.observe(\.estimatedProgress, options: [.new]) { [weak self] webView, _ in
                MainActor.assumeIsolated {
                    if self?.loadedWebView === webView { self?.estimatedProgress = webView.estimatedProgress }
                }
            },
            webView.observe(\.isLoading, options: [.new]) { [weak self] webView, _ in
                MainActor.assumeIsolated {
                    if let self, self.loadedWebView === webView {
                        DiagnosticLog.record("tab[\(self.shortID)] KVO isLoading=\(webView.isLoading) progress=\(String(format: "%.2f", webView.estimatedProgress))")
                        #if DEBUG || XENON_DEV
                        DiagnosticLog.record("tab[\(self.shortID)] renders chrome=\(self.chromeEvaluations) web=\(self.webViewUpdates) cards=\(self.cardEvaluations)")
                        #endif
                        self.isLoading = webView.isLoading
                        self.noteDisplayedPage(in: webView)
                    }
                }
            }
        ]
    }
}

private extension WKBackForwardList {
    /// The whole list, the oldest step first.
    var items: [WKBackForwardListItem] { backList + [currentItem].compactMap(\.self) + forwardList }
}

private extension Clock<Duration> {
    func stopwatch() -> () -> Duration {
        let start = now
        return { start.duration(to: now) }
    }
}

extension BrowserTab: WKNavigationDelegate {
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        guard loadedWebView === webView, let navigation, !retired.contains(navigation) else { return }
        endDocumentPrompts()
        track(navigation, restoring: restoringInteraction, started: true,
              picked: historyPick?.navigation === navigation ? historyPick?.address : nil)
        restoringInteraction = false
        historyPick = nil
        startedNavigation = true
        snapshots.holdPage(of: webView)
        // Only the page process reports a load it started.
        if !pageProcessReady { pageProcessReady = true }
        traceNavigation("started", in: webView)
        DiagnosticLog.record("tab[\(shortID)] didStartProvisional url=\(DiagnosticLog.redacted(webView.url, isPrivate: isPrivate))")
    }

    func webView(_ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
        if accepts(webView, navigation) { pageDialogs?.addressSignIn = nil }
        DiagnosticLog.record("tab[\(shortID)] didRedirect url=\(DiagnosticLog.redacted(webView.url, isPrivate: isPrivate))")
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        guard !committed, accepts(webView, navigation) else { return }
        popUps.pageCommitted(navigation, in: webView)
        drewDocument = false
        idleTime = nil
        committed = true
        let item = webView.backForwardList.currentItem
        // A page WebKit kept for Back or Forward returns as it was, without a response.
        let kept = allowedResponse ? nil : item.flatMap(pageLayouts.object)
        pageLayout = kept ?? nextLayout
        if let item { pageLayouts.setObject(pageLayout, forKey: item) }
        dialogs.pageCommitted(navigation)
        hasRenderedDocument = true
        if submittingForm, let item { formPages.add(item) }
        loadedFromForm = submittingForm || formPages.contains(item)
        submittingForm = false
        traceNavigation("committed", in: webView)
        DiagnosticLog.record("tab[\(shortID)] didCommit url=\(DiagnosticLog.redacted(webView.url, isPrivate: isPrivate)) hasDrawn=\(snapshots.hasDrawn)")
        snapshots.clearPagePreview()
        failedNavigation = nil
        url = webView.url.map(Self.publicURL)
        hasReportMarkers = false
        if webView.url?.scheme != ReleaseNotes.bundledScheme || url != ReleaseNotes.page(BrowserStore.version) {
            focusedReportNote = nil
        }
        // A callback can replace its address without replacing its title or contents.
        // Only a new document releases those restrictions.
        if openerID != nil {
            if isCallbackDocument { title = url?.host ?? Self.startTitle }
            isCallbackDocument = PrivacySettings.hasAuthorizationResult(url)
        }
        if linkPrompt?.concerns(webView.url.map(Self.publicURL)) == false { linkPrompt = nil }
        if offeredTheme != nil { offeredTheme = nil }
        if offersVoiceDownload { offersVoiceDownload = false }
        controls = .shown
        replaceDocument()
        traceFirstFrame(in: webView)
        (webView.superview as? BrowserWebView.PageHost)?.seatPage()
        faviconURL = nil
        pickedAddress = nil
        displayedScheme = webView.url?.scheme?.lowercased()
        displayedPage = url
        stageRules(for: displayedPage, in: webView)
        darkPages?.committed(item: item)
        // A reload or page-cache restore can reuse the URL. Only the main document
        // that received this commit's generation may update the live action.
        webView.evaluateJavaScript("""
            globalThis.__xenonSchemeGeneration = \(documents);
            if (document.readyState !== 'loading') globalThis.__xenonObserveScheme?.()
            """, in: nil, in: .defaultClient, completionHandler: nil)
        lastDarkPreference = wantsDarkPage(url, in: webView)
        if darkPages?.enabled != lastDarkPreference {
            setDarkPage(lastDarkPreference)
        } else {
            isDarkPage = lastDarkPreference
        }
        if !snapshots.showHeldPage(over: webView) {
            showEdges(top: nil, bottom: [], in: webView)
            pinsItsTop = false
            pinsItsBottom = false
        }
        snapshots.uncoverFirstPage(in: webView)
        applyZoom()
        historyDestination = nil
        if let url { pageAppeared(url, in: webView) }
        if let request = historyReload {
            historyReload = nil
            if !isPrivateLocked(), !holdsCallback { applySettingsReload(request) }
        }
        // The device can fold while a page is on its way, or before Back returns to one. A kept page may hold typed
        // text, and its own timer reports that first.
        guard kept != nil else { return followWindowLayout() }
        Task { [documents] in
            _ = try? await webView.callAsyncJavaScript("await new Promise(done => setTimeout(done))", contentWorld: .defaultClient)
            if documents == self.documents { followWindowLayout() }
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard accepts(webView, navigation) else { return }
        finished = true
        recovering = false
        attemptedProcessRecovery = false
        navigationSuspendedInBackground = false
        clearBackgroundSuspension()
        DiagnosticLog.record("tab[\(shortID)] didFinish url=\(DiagnosticLog.redacted(webView.url, isPrivate: isPrivate)) theme=\(DiagnosticLog.colorDesc(webView.themeColor)) under=\(DiagnosticLog.colorDesc(webView.underPageBackgroundColor))")
        failedNavigation = nil
        addressInput = nil
        pendingSearchQuery = nil
        guard let rawURL = webView.url else { return }
        let url = Self.publicURL(rawURL)
        let resolvedTitle = name(of: url, in: webView)
        let countsAsVisit = navigation == nil || reconstruction !== navigation
        if !countsAsVisit { reconstruction = nil }
        if rawURL.scheme?.lowercased() != ReleaseNotes.bundledScheme { attemptedBundledRecovery = false }
        if self.url != url { self.url = url }
        noteDisplayedPage(in: webView)
        if title != resolvedTitle { title = resolvedTitle }
        if rawURL.scheme == ReleaseNotes.bundledScheme { updateReportedNotes() }
        // Its visit counted when it appeared. A page that has changed its address since is one visit, to the new one.
        let moved = recordedPage.map(HistoryEntry.key) != HistoryEntry.key(url)
        var countsAgain = moved && countsAsVisit
        if let visit = openVisit {
            openVisit = nil
            if moved || !canKeepPage {
                if host?.withdrawVisit(of: self, to: visit.page, since: visit.date) == true { countsAgain = moved }
            } else {
                host?.retitleVisit(to: visit.page, title: resolvedTitle)
            }
        }
        recordVisit(to: url, title: resolvedTitle, countsAsVisit: countsAgain)
        if !isDisplayedInWindow() {
            onEvictionEligibilityChange?()
            guard loadedWebView === webView else { return }
        }
        // Wait for the committed document's end scripts, including Readability.
        if committed, displayedPage == url, reader.usesAutomaticReader { reader.toggleReader(automatically: true) }
        notePinnedTop()
        snapshots.pageFinished(in: webView)
        pagePrint.pageFinished()
        guard rawURL.scheme?.lowercased() != ReleaseNotes.bundledScheme else { return }
        let iconGeneration = siteIcons.generation
        let document = documents
        Task {
            guard loadedWebView === webView, documents == document else { return }
            // The icon a site offers for a home screen, and the one it shows in a tab.
            let links = (await run(PageScripts.app.call("IconLinks")) as? [String] ?? []).map { link in
                URL(string: link).flatMap { $0.isHTTPOrHTTPS ? $0 : nil }
            }
            guard loadedWebView === webView, documents == document else { return }
            let large = links.first ?? nil, small = links.last ?? nil
            faviconURL = small
            // A visit keeps the site's icon for the start page and the suggestions, the largest it can
            // find. A private one keeps nothing.
            guard countsAsVisit, !isPrivate, let site = AddressSuggestions.site(of: url),
                  siteIcons.kept(for: site) == nil else { return }
            for icon in [large, IconTile.siteIcon(host: url.host), small].compactMap({ $0 }) {
                guard document == documents, iconGeneration == siteIcons.generation else { break }
                if await siteIcons.keep(from: icon, for: site, since: iconGeneration) != nil { break }
            }
        }
    }

    /// Invalidate outstanding script replies and release their controls together, even
    /// when the process ends behind an error and no new navigation will commit.
    private func replaceDocument() {
        activeFrames.removeAll()
        watchingFrames.removeAll()
        documents += 1
        if siteIsDark { siteIsDark = false }
        if darkPageNotice != nil { darkPageNotice = nil }
        recordedPage = nil
        hasPageZoom = false
        reader.pageReplaced()
        translator.pageReplaced()
        pagePrint.pageReplaced()
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        let top = snapshots.lostTop
        if loadedWebView === webView {
            replaceDocument()
            cancelScreenshot()
            endDocumentPrompts()
        }
        DiagnosticLog.record("tab[\(shortID)] webContentTerminated url=\(DiagnosticLog.redacted(webView.url, isPrivate: isPrivate))")
        guard loadedWebView === webView else { return }
        if failedNavigation != nil {
            // The error or the empty tab stays, with no page left under it. Back loads that page again.
            hasRenderedDocument = false
            return
        }
        let destination = url ?? webView.url.map(Self.publicURL)
        guard let destination else { return }
        let hadPage = hasRenderedDocument || navigationSuspendedInBackground
        // A provisional link over an older document does not own that document's visit.
        let countsAsVisit = currentNavigation != nil && !committed && reconstruction == nil && !hasRenderedDocument
        let wasForm = loadedFromForm || submittingForm
        let isHidden = isSceneBackgrounded() || !isDisplayedInWindow()
        // A page that keeps ending on screen shows its error, even when each reload finishes first.
        let isBeingRead = !isHidden && !processAtRisk
        let endedAgain = isBeingRead && processReload.map { $0() < .seconds(30) } == true
        hasRenderedDocument = false
        retireNavigation()
        pendingLoad = nil
        snapshots.clearPagePreview()
        if webView.url?.scheme?.lowercased() == ReleaseNotes.bundledScheme, !attemptedBundledRecovery, !endedAgain {
            attemptedBundledRecovery = true
            if isHidden {
                pendingLoad = PendingLoad(url: destination, prefersBundled: true, countsAsVisit: countsAsVisit,
                                          deferredUntilForeground: true, followsProcessLoss: true)
                snapshots.coverReload(scrolledTo: top)
                return
            }
            if let navigation = webView.reload() {
                track(navigation, restoring: !countsAsVisit)
                noteProcessReload(at: top)
                return
            }
        }
        let scheme = destination.scheme?.lowercased() ?? ""
        if hadPage,
           !endedAgain,
           !wasForm,
           pageAccess() != .locked,
           canKeepPage,
           isBeingRead || !attemptedProcessRecovery,
           ["http", "https", ReleaseNotes.bundledScheme].contains(scheme) {
            attemptedProcessRecovery = true
            clearBackgroundSuspension()
            if isHidden {
                pendingLoad = PendingLoad(url: destination, prefersBundled: true, countsAsVisit: countsAsVisit,
                                          deferredUntilForeground: true, followsProcessLoss: true)
                snapshots.coverReload(scrolledTo: top)
            } else {
                queueLoad(destination, prefersBundled: true, countsAsVisit: countsAsVisit, followsProcessLoss: true)
                noteProcessReload(at: top)
            }
            return
        }
        showEndedProcess(of: destination)
    }

    private func noteProcessReload(at top: Double) {
        processReload = clock.stopwatch()
        snapshots.coverReload(scrolledTo: top)
        snapshots.startCoverDeadline()
    }

    private func showEndedProcess(of destination: URL) {
        recovering = true
        let error = NSError(domain: WKError.errorDomain, code: WKError.webContentProcessTerminated.rawValue,
                            userInfo: [NSLocalizedDescriptionKey: "The page stopped responding."])
        showNavigationFailure(error, destination: destination, provisional: false)
    }

    /// The connection closed under the request. iOS closes the ones an app held in the background, and the next load
    /// can still be sent on one of them although the device is online.
    private static func isConnectionDrop(_ error: NSError) -> Bool {
        switch error.domain {
        case NSURLErrorDomain: error.code == NSURLErrorNetworkConnectionLost
        case NSPOSIXErrorDomain: [Int(ECONNABORTED), Int(ECONNRESET), Int(ENOTCONN)].contains(error.code)
        default: false
        }
    }

    private static func isBackgroundTransientError(_ error: NSError) -> Bool {
        isConnectionDrop(error) || error.domain == NSURLErrorDomain && [
            NSURLErrorTimedOut,
            NSURLErrorCannotFindHost,
            NSURLErrorCannotConnectToHost,
            NSURLErrorDNSLookupFailed,
            NSURLErrorNotConnectedToInternet,
            NSURLErrorCancelled,
        ].contains(error.code)
    }

    /// Loads once more what a trip to the background interrupted, or a page whose connection dropped before it arrived.
    private func deferOrRetryFailure(_ error: NSError, destination: URL?, restoring: Bool) -> Bool {
        guard isSceneBackgrounded() || navigationSuspendedInBackground || (!committed && Self.isConnectionDrop(error)),
              Self.isBackgroundTransientError(error),
              !repeatsForm,
              !isPrivateLocked(),
              canKeepPage,
              let destination,
              let scheme = destination.scheme?.lowercased(),
              ["http", "https", ReleaseNotes.bundledScheme].contains(scheme)
        else { return false }
        let countsAsVisit = !restoring && !recovering && !committed
        let backgrounded = isSceneBackgrounded(), step = historyStep(to: Self.publicURL(destination))
        guard backgrounded || !retriedLoad else { return false }
        if backgrounded || step != nil || !isDisplayedInWindow() {
            retireNavigation()
            pendingLoad = PendingLoad(url: destination, prefersBundled: true, countsAsVisit: countsAsVisit,
                                      deferredUntilForeground: true, step: step)
            resumePendingLoad()
        } else {
            queueLoad(destination, prefersBundled: true, countsAsVisit: countsAsVisit, picked: pickedAddress != nil,
                      addressInput: addressInput, searchQuery: pendingSearchQuery)
        }
        // Starting a load gives it a retry of its own, and this one was the retry.
        retriedLoad = !backgrounded
        return true
    }

    private func failingURL(from error: NSError) -> URL? {
        (error.userInfo[NSURLErrorFailingURLErrorKey] as? URL)
            ?? (error.userInfo[NSURLErrorFailingURLStringErrorKey] as? String).flatMap(URL.init(string:))
            ?? url
    }

    func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: any Error
    ) {
        guard accepts(webView, navigation) else { return }
        pageDialogs?.addressSignIn = nil
        snapshots.releaseHeldPage()
        restoreDisplayedPage(in: webView)
        let restoring = navigation != nil && reconstruction === navigation
        if restoring { recovering = true }
        let error = error as NSError
        DiagnosticLog.record("tab[\(shortID)] didFailProvisional domain=\(error.domain) code=\(error.code) msg=\(error.localizedDescription)")
        let failedURL = failingURL(from: error)
        // Downloads and HTTP 204 both interrupt the provisional load with WebKit error 102.
        if error.code == NSURLErrorCancelled || (error.domain == "WebKitErrorDomain" && error.code == 102) {
            if !committed, hasRenderedDocument, let displayedPage {
                snapshots.revealPage()
                return resumeDisplayedDocument(at: displayedPage)
            }
            if error.code == NSURLErrorCancelled, !hasRenderedDocument,
               deferOrRetryFailure(error, destination: failedURL, restoring: restoring) {
                return
            }
            interruptFirstLoad()
            return
        }
        if deferOrRetryFailure(error, destination: failedURL, restoring: restoring) {
            return
        }
        if let failedURL,
           failedURL.scheme?.lowercased() != ReleaseNotes.bundledScheme,
           let fallback = loadBundledChangelog(for: failedURL, in: webView) {
            failedNavigation = nil
            track(fallback, restoring: restoring, picked: pickedAddress)
            return
        }
        showNavigationFailure(error, destination: failedURL, provisional: true)
    }

    func webView(
        _ webView: WKWebView,
        didFail navigation: WKNavigation!,
        withError error: any Error
    ) {
        guard accepts(webView, navigation) else { return }
        let restoring = navigation != nil && reconstruction === navigation
        if restoring { recovering = true }
        let nsErr = error as NSError
        DiagnosticLog.record("tab[\(shortID)] didFail domain=\(nsErr.domain) code=\(nsErr.code) msg=\(nsErr.localizedDescription)")
        let failedURL = failingURL(from: nsErr)
        if nsErr.code == NSURLErrorCancelled {
            if !hasRenderedDocument,
               deferOrRetryFailure(nsErr, destination: failedURL, restoring: restoring) {
                return
            }
            interruptFirstLoad()
            return
        }
        if deferOrRetryFailure(nsErr, destination: failedURL, restoring: restoring) {
            return
        }
        // The page took this load's place already. Only an error may cover it when it has nothing to show.
        let document = documents
        // A page that has stopped running never answers. Native time still brings up the error.
        readableDeadline?.cancel()
        readableDeadline = Task { [weak self, clock] in
            do { try await clock.sleep(for: .seconds(3)) } catch { return }
            guard !Task.isCancelled else { return }
            self?.showNavigationFailure(nsErr, destination: failedURL, provisional: false)
        }
        // Text can have arrived before its first paint, but text in a hidden body is nothing to read.
        webView.evaluateJavaScript(PageScripts.app.call("ReadableText"), in: nil, in: .defaultClient) { [weak self, weak webView] answer in
            guard let self, let webView, readableDeadline != nil, documents == document,
                  accepts(webView, navigation) else { return }
            readableDeadline?.cancel()
            readableDeadline = nil
            guard case .success(let shows) = answer, shows as? Bool == true else {
                return showNavigationFailure(nsErr, destination: failedURL, provisional: false)
            }
            // What arrived is the page now, so it gets everything a finished page does.
            self.webView(webView, didFinish: navigation)
            loadCutShort = UUID()
        }
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        preferences: WKWebpagePreferences
    ) async -> (WKNavigationActionPolicy, WKWebpagePreferences) {
        // Marks when WebKit's ask reaches Xenon, so a late "policy asked" names WebKit or Xenon's own awaits below.
        if navigationAction.targetFrame?.isMainFrame == true {
            if loadedWebView === webView { askedNavigation = true }
            traceNavigation("policy entered", in: webView)
        }
        DiagnosticLog.record("tab[\(shortID)] decidePolicyAction url=\(DiagnosticLog.redacted(navigationAction.request.url, isPrivate: isPrivate)) type=\(navigationAction.navigationType.rawValue) main=\(navigationAction.targetFrame?.isMainFrame == true)")
        let page = (navigationAction.targetFrame?.isMainFrame == false ? webView.url : navigationAction.request.url)
            .map(Self.publicURL)
        let layout = layoutChoice(for: page), window = host?.layout ?? .compact
        preferences.preferredContentMode = switch layout {
        case true?: .desktop
        case false?: .mobile
        // WebKit knows sites that need their mobile layout on iPad, such as Roblox.
        case nil: Self.prefersDesktopSite ? .recommended : .mobile
        }
        let httpsFirst = privacySettings?.upgradeConnections == true
            && privacySettings?.shieldLevel != .off && usesFilters(for: page)
        preferences.preferredHTTPSNavigationPolicy = httpsFirst ? .automaticFallbackToHTTP : .keepAsRequested
        guard let url = navigationAction.request.url else {
            return (.cancel, preferences)
        }
        // A page may fill its frames with content it made. The same address may not replace the page itself.
        let fillsFrame = navigationAction.targetFrame?.isMainFrame == false && !navigationAction.shouldPerformDownload
            && ["data", "blob"].contains(url.scheme?.lowercased())
        guard fillsFrame || !Self.blocksNavigation(to: url) else { return (.cancel, preferences) }
        if !fillsFrame, url.scheme?.lowercased() == "blob" {
            // Only WebKit's first load of the document the opener gave this new window.
            guard openerID != nil, documents == 0, ownLoad == url,
                  navigationAction.targetFrame?.isMainFrame == true else { return (.cancel, preferences) }
            ownLoad = nil
        }
        if url.scheme?.lowercased() == ReleaseNotes.bundledScheme {
            guard navigationAction.targetFrame?.isMainFrame == true, !navigationAction.shouldPerformDownload,
                  navigationAction.request.httpMethod == "GET",
                  bundledChangelogURL(for: Self.publicURL(url)) == url else { return (.cancel, preferences) }
            // An app load can carry the previous website's frame. Match the
            // one navigation we started, never just its type or the provisional URL.
            let requested = bundledLoad?.navigation === currentNavigation && bundledLoad?.url == url
                && navigationAction.navigationType == .other
            // Native Back/Forward bypasses pick(_:) but WebKit has already selected
            // the entry and its URL. A scripted history traversal still names the
            // website here, even though both actions have type .backForward.
            let history = webView.backForwardList
            let returning = navigationAction.navigationType == .backForward &&
                (historyPick?.address == Self.publicURL(url) || (webView.url == url && history.currentItem?.url == url))
            let source = navigationAction.sourceFrame as WKFrameInfo?
            // The frame request can be empty for custom schemes. Use the current
            // history item, which still belongs to the committed document.
            let internalLink = displayedScheme == ReleaseNotes.bundledScheme &&
                history.currentItem?.url.scheme == ReleaseNotes.bundledScheme &&
                (navigationAction.navigationType == .reload ||
                 (source?.webView === webView && source?.isMainFrame == true))
            guard requested || returning || internalLink else { return (.cancel, preferences) }
            bundledLoad = nil
        }
        // WebKit calls a reload in a new process a step through history.
        let reloadsEntry = reloadsByAddress && navigationAction.targetFrame?.isMainFrame == true
        if reloadsEntry {
            reloadsByAddress = false
            // WebKit reloads its entry as it was first sent. A form's answer is asked for by address instead, or
            // not at all once its process ended: that would leave the sent form one step behind it in history.
            if navigationAction.request.httpMethod != "GET" {
                if hasRenderedDocument {
                    queueLoad(url, prefersBundled: true, countsAsVisit: true)
                } else {
                    showEndedProcess(of: Self.publicURL(url))
                }
                return (.cancel, preferences)
            }
        }
        // A list that came back in another web view no longer holds a form's answer. WebKit asks to go to that step,
        // then asks to send its form again. Send Again reloads the answer without going to a step first.
        if navigationAction.navigationType == .formResubmitted, navigationAction.targetFrame?.isMainFrame == true,
           restoredKeep == .whileOpen, historyDestination == page {
            let step = webView.backForwardList.currentItem
            historyDestination = nil
            submittingForm = false
            restoreDisplayedPage(in: webView)
            showEndedProcess(of: Self.publicURL(url))
            failedNavigation?.step = step
            return (.cancel, preferences)
        }
        // Xenon's own loads have no source frame. One loaded again below is still going where the person asked.
        let picked = (navigationAction.sourceFrame as WKFrameInfo?) == nil ? pickedAddress : nil
        guard fillsFrame || Self.canDisplay(url) else {
            // Only the page itself: a frame must not move the tab by naming Safari. WebKit leaves the source
            // frame nil for a load Xenon starts.
            if (navigationAction.sourceFrame as WKFrameInfo?)?.isMainFrame != false,
               navigationAction.targetFrame?.isMainFrame == true,
               let page = LinkRules.webAddress(leavingForSafari: url) {
                // Xenon's own load, so an earlier tap cannot hand it to another app.
                let destination = cleanedForLoad(page)
                ownLoad = destination
                track(webView.load(URLRequest(url: destination)), restoring: reconstruction != nil, picked: picked)
                return (.cancel, preferences)
            }
            if navigationAction.isMainFrameLink, let result = await route(url, in: webView) {
                linkPrompt = result.prompt
            }
            return (.cancel, preferences)
        }
        if #available(iOS 18.4, *), navigationAction.navigationType == .linkActivated,
           !navigationAction.shouldPerformDownload, BrowserEntry.web(url),
           navigationAction.modifierFlags.contains(.command) || navigationAction.buttonNumber.contains(.init(rawValue: 4)) {
            host?.openInBackground(url, from: self)
            return (.cancel, preferences)
        }
        // Only a fresh top-level GET tap may leave its store. WebKit retains
        // redirects, form submissions (including GET), history and subframes.
        if navigationAction.navigationType == .linkActivated, !navigationAction.shouldPerformDownload,
           navigationAction.targetFrame?.isMainFrame != false, navigationAction.request.httpMethod == "GET",
           navigationAction.request.httpBody == nil, navigationAction.request.httpBodyStream == nil,
           BrowserEntry.web(url), host?.openInProfile(cleanLink(url), from: self, newWindow: navigationAction.targetFrame == nil) == true {
            return (.cancel, preferences)
        }
        if navigationAction.navigationType == .linkActivated, navigationAction.targetFrame?.isMainFrame != false {
            departures += 1
        }
        let current = policyCheck(in: webView)
        if navigationAction.shouldPerformDownload, !isPrivate, !loadedFromForm, canKeepPage {
            let began = await downloads?.begin(navigationAction.request, in: webView)
            if began == true || !current() { return (.cancel, preferences) }
        }
        // A server's redirect asks again once the load has begun, and belongs to the same load. WebKit replaces a
        // page that refreshes up to a second after it finished, and its ask arrives a little later than that.
        if navigationAction.targetFrame?.isMainFrame == true, committed || navigationAction.navigationType != .other {
            replacesPage = navigationAction.navigationType == .other && (idleTime?() ?? .zero) < .milliseconds(1500)
            // ponytail: a script can press a link too. WebKit keeps whether a person did to itself.
            if !reloadsEntry, [.linkActivated, .formSubmitted, .backForward].contains(navigationAction.navigationType) {
                processReload = nil
            }
        }
        let destination = linkDestination(for: navigationAction, url: url)
        // Decide external handoff while WebKit can still cancel the popup. Its UI delegate
        // must return the new view synchronously and cannot wait for another app.
        if navigationAction.targetFrame == nil, navigationAction.isMainFrameLink, url.isHTTPOrHTTPS,
           Self.changesHost(url, from: webView.url) {
            guard let result = await route(destination, in: webView), !result.handed else { return (.cancel, preferences) }
        }
        if navigationAction.targetFrame?.isMainFrame == true, url.isHTTPOrHTTPS {
            historyDestination = navigationAction.navigationType == .backForward ? page : nil
            if navigationAction.navigationType == .linkActivated { cleanedLoads = [] }
            // iOS hands a tapped link to another site's app when one claims it, without asking. A load
            // Xenon starts itself is never handed over, so a link that stays is loaded again as one.
            // ponytail: the second load drops the tap's user-gesture state, and a script that follows a
            // tap on its own is not seen as a link; WebKit's switch for both is private API.
            let isOwnLoad = url == ownLoad
            if isOwnLoad { ownLoad = nil }
            let reloadLink = !isOwnLoad && navigationAction.navigationType == .linkActivated
                && !navigationAction.shouldPerformDownload && Self.changesHost(url, from: webView.url)
            if reloadLink && navigationAction.isMainFrameLink {
                guard let result = await route(destination, in: webView), !result.handed else { return (.cancel, preferences) }
                linkPrompt = result.prompt
            }
            if reloadLink || destination != url {
                var request = navigationAction.request
                request.url = destination
                ownLoad = destination
                cleanedLoads.insert(destination)
                if destination != url { count(.tally(.linksCleaned), at: destination) }
                // Replacing a restoration request must not turn it into a new history visit.
                let restoring = navigationAction.navigationType == .other && reconstruction != nil
                track(webView.load(request), restoring: restoring, picked: picked)
                return (.cancel, preferences)
            }
        }
        if navigationAction.shouldPerformDownload { return (.download, preferences) }
        if navigationAction.targetFrame?.isMainFrame == true {
            traceNavigation("policy asked", in: webView)
            await preparePageScripts(for: url, in: webView, while: current)
            guard current() else { return (.cancel, preferences) }
            submittingForm = navigationAction.request.httpMethod != "GET"
            dialogs.mainFrameDestination = url
            allowedNavigation = true
            traceNavigation("policy allowed", in: webView)
        } else if let frame = navigationAction.targetFrame, webView === loadedWebView {
            darkPages?.rememberFrame(frame)
            if navigationAction.request.httpMethod != "GET", let page = webView.backForwardList.currentItem { formFramePages.add(page) }
        }
        if navigationAction.targetFrame?.isMainFrame == true {
            let agent = layout.flatMap { $0 == Self.prefersDesktopSite ? nil : SafariAgent.full(desktop: $0) }
            if webView.customUserAgent != agent { webView.customUserAgent = agent }
            nextLayout = PageLayout(isDesktop: layout ?? Self.prefersDesktopSite, window: window)
        }
        return (.allow, preferences)
    }

    static func changesHost(_ destination: URL, from source: URL?) -> Bool {
        destination.host?.lowercased() != source?.host?.lowercased()
    }

    static func blocksNavigation(to url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        return [BrowserEntry.scheme, "xenon", "xenon.dev", "file", "javascript", "data"].contains(scheme)
    }

    static func canDisplay(_ url: URL) -> Bool {
        guard let scheme = url.scheme else { return url.absoluteString.isEmpty }
        return ["http", "https", "about", "blob", ReleaseNotes.bundledScheme].contains(scheme.lowercased())
    }

    /// WebKit owns forms, history, downloads and subframes. Only replace a top-level link.
    func linkDestination(for action: WKNavigationAction, url: URL) -> URL {
        guard action.targetFrame?.isMainFrame != false, !action.shouldPerformDownload,
              action.request.httpMethod == "GET",
              action.navigationType == .linkActivated || (action.navigationType == .other && !loadedFromForm)
        else { return url }
        // Replacing a script window's initial request or any of its redirects severs window.opener.
        // A tapped link can arrive as .other in the child, but still needs the normal link policy.
        if action.navigationType == .other, action.targetFrame?.isMainFrame == true,
           replacesPage || (openerID != nil && linkSourceID == nil && documents == 0) { return url }
        let destination = cleanLink(url)
        return action.navigationType == .other && cleanedLoads.contains(destination) ? url : destination
    }

    /// No decision survives a change of page. In particular, a stale refusal is not a request to load the link.
    private func route(_ url: URL, in view: WKWebView) async -> (handed: Bool, prompt: LinkPrompt?)? {
        let current = policyCheck(in: view)
        guard current(), !isPrivateLocked() else { return nil }
        let result = await route(url)
        return current() ? result : nil
    }

    /// Sends a followed link to another app when Open Links in Apps says so. One that stays may
    /// come back with the question to show over its page.
    func route(_ url: URL, allowOpening: Bool = true) async -> (handed: Bool, prompt: LinkPrompt?) {
        let catalog = await LinkApp.loadedCatalog()
        switch linkVerdict(url) {
        case .stay:
            return (false, nil)
        case .ask(let prompt):
            return (false, prompt)
        case .open(let app):
            // A script window may ask in the opener, but cannot act on a remembered answer.
            guard allowOpening else { return (false, nil) }
            // A web link falls back to its page. Another app's link has nowhere else to go, so say none took it.
            guard await host?.handLink(url, to: app, from: self) == true else {
                return (false, url.isHTTPOrHTTPS ? nil : .unopened(url, catalog: catalog))
            }
            if app == nil { host?.noteAppFound(for: url, from: self) }
            return (true, nil)
        }
    }

    /// What WebKit cannot show, and what a server marks as an attachment, is downloaded.
    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationResponse: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        let httpStatus = (navigationResponse.response as? HTTPURLResponse)?.statusCode ?? -1
        DiagnosticLog.record("tab[\(shortID)] decidePolicyResponse url=\(DiagnosticLog.redacted(navigationResponse.response.url, isPrivate: isPrivate)) status=\(httpStatus) mime=\(navigationResponse.response.mimeType ?? "nil") main=\(navigationResponse.isForMainFrame)")
        if let http = navigationResponse.response as? HTTPURLResponse,
           http.statusCode == 404,
           navigationResponse.isForMainFrame,
           let responseURL = http.url,
           responseURL.scheme?.lowercased() != ReleaseNotes.bundledScheme,
           let fallback = loadBundledChangelog(for: responseURL, in: webView) {
            failedNavigation = nil
            track(fallback, restoring: reconstruction != nil, picked: pickedAddress)
            return .cancel
        }
        let disposition = (navigationResponse.response as? HTTPURLResponse)?
            .value(forHTTPHeaderField: "Content-Disposition")?.lowercased() ?? ""
        // What a server sends while it still wants a sign-in is its page, even an empty or unlabeled one, never the file.
        if httpStatus != 401, !navigationResponse.canShowMIMEType || disposition.hasPrefix("attachment") {
            if navigationResponse.isForMainFrame { restoreDisplayedPage(in: webView) }
            return .download
        }
        if navigationResponse.isForMainFrame, let final = navigationResponse.response.url {
            traceNavigation("response asked", in: webView)
            // Stage before suspending so a replacement navigation can discard this response.
            let navigation: WKNavigation?
            if #available(iOS 27.0, *) {
                navigation = navigationResponse.mainFrameNavigation
            } else {
                navigation = currentNavigation
            }
            if let navigation, accepts(webView, navigation), !committed {
                // A redirect can change hold eligibility while the old document is still visible.
                snapshots.holdPage(of: webView, response: final)
                popUps.note(navigationResponse.response, at: final, for: navigation)
            }
            let current = policyCheck(in: webView)
            await preparePageScripts(for: final, in: webView, while: current)
            guard current() else { return .cancel }
            allowedResponse = true
            traceNavigation("response allowed", in: webView)
        }
        return .allow
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        var mainFrame = navigationResponse.isForMainFrame
        if #available(iOS 27.0, *), let currentNavigation,
           navigationResponse.mainFrameNavigation !== currentNavigation { mainFrame = false }
        track(download, in: webView, mainFrame: mainFrame, fromForm: loadedFromForm || submittingForm)
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        track(download, in: webView, mainFrame: navigationAction.targetFrame?.isMainFrame == true, fromForm: loadedFromForm)
    }

    private func track(_ download: WKDownload, in webView: WKWebView, mainFrame: Bool, fromForm: Bool) {
        guard let downloads else { return }
        downloads.track(download, fromForm: fromForm)
        // Wait for the transfer to have an owner. A cancellation alone need not be a download.
        if mainFrame, documents == 0, pickedAddress == nil, pendingLoad == nil {
            closeWindow(in: webView, forDownload: true)
        }
    }

    func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge,
                 completionHandler: @escaping @MainActor (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        dialogs.signIn(to: challenge, in: webView, completionHandler: completionHandler)
    }

    func endPageInteraction() {
        incomingLink = nil
        pageDialogs?.addressSignIn = nil
        // A prompt must stay dismissed even if the tab unlocks before the app answers.
        departures += 1
        if reader.isReader { reader.resetReaderFont() }
        dismissPageOutput()
        if SpokenArticle.shared.tabID == id { SpokenArticle.shared.stop() }
        endDocumentPrompts()
        loadedWebView?.setCameraCaptureState(.none, completionHandler: nil)
        loadedWebView?.setMicrophoneCaptureState(.none, completionHandler: nil)
    }

    /// The document is going away or behind a lock, so nothing it asked for stays on offer.
    private func endDocumentPrompts() {
        pendingProviderSearch = nil
        if formReload != nil { formReload = nil }
        if deferredSettingsNotice != nil { deferredSettingsNotice = nil }
        if refusedAddress != nil { refusedAddress = nil }
        clearPopUps()
        dialogs.cancelPanel()
    }
}

extension BrowserTab: WKUIDelegate {
    func webView(_ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin,
                 initiatedBy frame: WKFrameInfo, type: WKMediaCaptureType) async -> WKPermissionDecision {
        dialogs.permission(in: webView, host: origin.host)
    }

    @available(iOS 27.0, *)
    func webView(_ webView: WKWebView, requestGeolocationPermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void) {
        // An async delegate would keep the tab alive until the question it owns was answered.
        Task.immediate { [dialogs, host = origin.host] in
            decisionHandler(await dialogs.locationPermission(in: webView, host: host))
        }
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor () -> Void) {
        dialogs.ask(webView, frame: frame, message: message, cancel: false) { _ in completionHandler() }
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor (Bool) -> Void) {
        dialogs.ask(webView, frame: frame, message: message, cancel: true) { completionHandler($0 != nil) }
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor (String?) -> Void) {
        dialogs.ask(webView, frame: frame, message: prompt, cancel: true, input: defaultText ?? "", completion: completionHandler)
    }

    func webViewDidClose(_ webView: WKWebView) {
        guard !pagePrint.holds(closing: webView) else { return }
        closeWindow(in: webView, forDownload: false)
    }

    private func closeWindow(in webView: WKWebView, forDownload: Bool) {
        guard webView === loadedWebView, let openerID else { return }
        host?.closeWindow(of: self, returningTo: openerID, forDownload: forDownload)
    }

    /// Focus drives keyboard layout. Edits and playback in any frame protect the tab from eviction.
    @MainActor private final class FieldObserver: NSObject, WKScriptMessageHandler {
        static let activity = WKUserScript(source: PageScripts.app.call("PageActivity"), injectionTime: .atDocumentStart,
                                           forMainFrameOnly: false, in: .defaultClient)

        /// Older WebKit does not shrink a page that asks for it, and brings the field up by scrolling the page.
        static let script: WKUserScript? = {
            guard #available(iOS 27.3, *) else { return nil }
            return WKUserScript(source: PageTools.reportField, injectionTime: .atDocumentStart, forMainFrameOnly: true,
                                in: .defaultClient)
        }()

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let view = message.webView, let tab = view.uiDelegate as? BrowserTab,
                  view === tab.loadedWebView else { return }
            if let body = message.body as? [String: Any], let frame = body["frame"] as? String,
               let active = body["active"] as? Bool, let watching = body["watching"] as? Bool {
                if watching { tab.watchingFrames.insert(frame) } else { tab.watchingFrames.remove(frame) }
                if active {
                    tab.activeFrames.insert(frame)
                } else if tab.activeFrames.remove(frame) != nil, tab.activeFrames.isEmpty {
                    tab.onEvictionEligibilityChange?()
                }
                return
            }
            guard message.frameInfo.isMainFrame, let revealsInside = message.body as? Bool else { return }
            (view.superview as? BrowserWebView.PageHost)?.fieldFocused(revealsInside: revealsInside)
        }
    }

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        popUps.openWindow(configuration, for: navigationAction, from: webView)
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
