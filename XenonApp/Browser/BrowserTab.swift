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
    @Published var estimatedProgress = 0.0
    @Published var controls = ControlsVisibility.shown
    /// Whether the controls stand on their other edges for a moment, clear of what they rest over. Their stored
    /// places stay as they are; the next page brings them back there.
    @Published var controlsAside = false
    @Published var isLoading = false
    private struct FailedNavigation {
        let error: PageError
        /// The page WebKit still holds under the error, because the failed load never replaced it.
        let previousPage: URL?
    }
    @Published private var failedNavigation: FailedNavigation? { didSet { syncCanGoBack() } }
    private var privateIonDriftBestScore = 0
    var pageError: PageError? { failedNavigation?.error }
    var lastError: String? { failedNavigation?.error.rawMessage }
    private var addressInput: String?
    private var pendingSearchQuery: String?
    @Published var faviconURL: URL?
    /// Set while the address field is focused for this tab.
    @Published var editingAddress = false
    @Published var wantsAddressFocus = false
    /// An explicit request to open a destination, before any wait for WebKit or blocking rules.
    let willOpenPage = PassthroughSubject<Void, Never>()
    /// One time the connection dropped while the page on screen was still arriving.
    @Published var loadCutShort: UUID?
    @Published var offersVoiceDownload = false
    private var readerEngine: WKUserScript?
    @Published private(set) var isDarkPage = false
    /// Each displayed tab owns its anonymous stylesheet transport, including private windows.
    private(set) lazy var stylesheetConfiguration = URLSessionConfiguration.xenonEphemeral()
    private var darkPages: DarkPages?
    private var cookieAnswers: WKUserScript?
    private var scriptDefaults: AnyCancellable?
    private var scriptPreparation: Task<Void, Never>?
    private var webProcessWarmup: Task<Void, Never>?
    private var installedScripts: InstalledScripts?
    private(set) var lastDarkPreference = false

    private struct InstalledScripts: Equatable {
        var fingerprinting: Bool
        var gpc: Bool
        var dnt: Bool
        var dark: Bool?
        var reader: Bool
        var consent: Bool

        var hasPrivacy: Bool { fingerprinting || gpc || dnt }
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
    var isDesktopSite: Bool { desktopSite(for: url) }
    /// This tab's own zoom; `nil` follows the Website Settings default for the display.
    @Published var zoom: Double? { didSet { if zoom != oldValue { applyZoom() } } }
    var defaultZoom = 1.0 { didSet { if zoom == nil, defaultZoom != oldValue { applyZoom() } } }
    nonisolated static let previewSettingKey = "xenon.appearance.showTabPreviews"
    /// A native start page has no WebKit snapshot. Keep its position in memory only, without
    /// publishing a browser update for every scroll frame.
    var startPageOffset: CGFloat = 0
    /// The snow on the start page while its tab is out of view.
    var snowpack: Snowpack?
    /// How many documents the tab has shown, so that an answer about one that has gone is let go.
    private(set) var documents = 0
    /// How often the tab set out for another page, so that a late answer about an earlier link is let go.
    private(set) var departures = 0
    var screenshotID: UUID?
    weak var presentedDocument: PageDocument?
    weak var activePrintFormatter: UIPrintFormatter?

    /// The window that holds the tab.
    weak var host: (any BrowserTabHost)?
    private(set) lazy var snapshots = TabSnapshotController(self)
    private(set) lazy var reader = TabReaderController(self)
    private(set) lazy var translator = TabTranslationController(self)
    private(set) lazy var popUps = TabPopUpController(self)
    private(set) lazy var dialogs = TabPageDialogs(self)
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

    /// A tapped link is still on its way, through redirects, to the page it ends on.
    private var followsTap = false
    /// The link this tab loaded again as its own, which iOS hands to no app.
    private var ownLoad: URL?
    /// Addresses Xenon has loaded without their tracking since the last tap or address. A site that answers one
    /// by putting the parameter back needs it, and cleaning it again would reload the page forever.
    /// ponytail: a script opening the same link twice keeps its tracking the second time.
    private var cleanedLoads = Set<URL>()
    /// The Dark Page button's choices in a private tab, by site. They end with the tab.
    @Published private var privateDarkPages: [String: Bool] = [:]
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
    /// Where a load the person asked for is going, until its page arrives or the load ends. A load that the page
    /// on screen started has none, so the page cannot name another site above its own content.
    @Published private var pickedAddress: URL?
    /// Back or Forward, until WebKit starts it. A step within the same page starts nothing.
    private var historyPick: (navigation: WKNavigation, address: URL)?

    private var observations: [NSKeyValueObservation] = []
    /// Nil until the profile's blocking rules arrive. A load submitted before then is held for them.
    @Published private var privacySettings: PrivacySettings?
    private var pendingLoad: PendingLoad?
    private(set) var reconstruction: WKNavigation?
    private(set) var currentNavigation: WKNavigation?
    private let retired = NSHashTable<WKNavigation>.weakObjects()
    private var processRiskGrace: Task<Void, Never>?
    private var attemptedBundledRecovery = false
    private var attemptedProcessRecovery = false
    private var attemptedBackgroundRecovery = false
    private var recovering = false
    /// The launch deadline failed a page the tab was holding for its privacy rules. It never reached the network,
    /// so it opens when the rules arrive.
    private var heldForRules = false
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
    /// UI tests time each stage of a navigation from here: WebKit starting the page's process, WebKit asking for
    /// the navigation, Xenon allowing it, WebKit starting its load, Xenon allowing the page's response, then WebKit
    /// committing the document.
    var navigationMarker: String? {
        committed ? "Page.committed" : allowedResponse ? "Page.allowed" : startedNavigation ? "Page.started"
            : allowedNavigation ? "Page.requested" : askedNavigation ? "Page.asked"
            : pageProcessReady ? "Page.ready" : nil
    }

    private func syncNavigationMarker() {
        guard let webView = loadedWebView else { return }
        let marker = navigationMarker
        if webView.accessibilityIdentifier != marker { webView.accessibilityIdentifier = marker }
    }
    private(set) var finished = false
    private(set) var hasRenderedDocument = false
    private var loadedFromForm = false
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
    }

    init(
        id: UUID = UUID(),
        url: URL? = nil,
        title: String = BrowserTab.startTitle,
        isPrivate: Bool = false,
        group: UUID? = nil,
        prefersBundled: Bool = false,
        restoring: Bool = false,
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
        pendingLoad = url.map { PendingLoad(url: $0, prefersBundled: prefersBundled, countsAsVisit: !restoring) }
        super.init()
    }

    private static let isPhone = UIDevice.current.userInterfaceIdiom == .phone
    private static let safariVersion: String = {
        let system = ProcessInfo.processInfo.operatingSystemVersion
        return "Version/\(system.majorVersion).\(system.minorVersion)"
    }()

    /// Each displayed pane acquires its view once. Unopened tabs keep only their saved metadata.
    func displayWebView() -> WKWebView {
        if let loadedWebView {
            resumeAfterForeground()
            return loadedWebView
        }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = isPrivate ? .nonPersistent() : regularWebsiteDataStore
        configuration.preferences.isElementFullscreenEnabled = true
        // Off on iPhone unless asked for, and a video that may only play full screen never starts by itself.
        configuration.allowsInlineMediaPlayback = true
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.upgradeKnownHostsToHTTPS = true
        // Sites send a phone browser without Safari's token on to Safari, taking it for an app's web view.
        // WebKit adds this suffix to the desktop agent as well, which iPad pages ask for, so only phones carry it.
        if Self.isPhone {
            configuration.applicationNameForUserAgent = "\(Self.safariVersion) Mobile/15E148 Safari/604.1"
        }
        configuration.setURLSchemeHandler(
            BundledChangelogSchemeHandler(tabShortID: String(id.uuidString.prefix(6)), isPrivate: isPrivate),
            forURLScheme: ReleaseNotes.bundledScheme
        )
        return activate(configuration)
    }

    /// Starts a new tab's page process alongside the keyboard and records when it answers.
    func prewarm() {
        let webView = displayWebView()
        Task { [weak self] in
            _ = try? await webView.evaluateJavaScript("0")
            if self?.loadedWebView === webView {
                self?.pageProcessReady = true
                self?.traceNavigation("process ready", in: webView)
            }
        }
    }

    /// WebKit owns the initial navigation in a new window, including any form data.
    func openWindow(_ configuration: WKWebViewConfiguration, from openerID: UUID, url: URL, prompt: LinkPrompt?) -> WKWebView {
        self.openerID = openerID
        self.url = Self.publicURL(url)
        linkPrompt = prompt
        ownLoad = url
        // Each tab applies its own per-site exceptions and scripts.
        configuration.userContentController = WKUserContentController()
        return activate(configuration)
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
        // WebKit checks the actual user gesture before either policy or UI delegate callbacks.
        // This also covers script opens from frames and leaves tapped POST windows intact.
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.userContentController.add(PopUpObserver(), name: "xenonBlockedPopUp")
        configuration.userContentController.add(FieldObserver(), contentWorld: .defaultClient, name: "xenonField")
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
        observeWebView(webView)
        scriptDefaults = NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification, object: defaults)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.applyDarkPagesSetting(ifChanged: true)
                self.popUps.refreshPopUpBanner()
                self.reader.refreshReaderAppearance()
                if let view = self.loadedWebView, self.cookieAnswers != nil, !self.answersCookies {
                    self.cookieAnswers = nil
                    self.installScripts(in: view, dark: self.darkPages?.installed ?? false)
                }
            }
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
        webProcessWarmup?.cancel()
        webProcessWarmup = nil
        if let pendingLoad, privacySettings == nil, !shouldDeferPendingLoad(pendingLoad) {
            webProcessWarmup = Task { [weak self, weak webView] in
                guard let webView else { return }
                _ = try? await webView.evaluateJavaScript("0")
                if let self, self.loadedWebView === webView, !self.pageProcessReady {
                    self.pageProcessReady = true
                }
            }
        }
        return webView
    }

    /// A blank tab left before the first navigation needs no web process in the background.
    func discardUnusedWebView() {
        guard url == nil, pendingLoad == nil, let webView = loadedWebView,
              webView.url == nil, !webView.isLoading else { return }
        observations.removeAll()
        scriptDefaults = nil
        scriptPreparation?.cancel()
        scriptPreparation = nil
        webProcessWarmup?.cancel()
        webProcessWarmup = nil
        installedScripts = nil
        darkPages = nil
        readerEngine = nil
        pageProcessReady = false
        pageScriptsReady = false
        cookieAnswers = nil
        loadedWebView = nil
    }

    deinit {
        processRiskGrace?.cancel()
        scriptPreparation?.cancel()
        webProcessWarmup?.cancel()
        observations.forEach { $0.invalidate() }
    }

    private func retireNavigation() {
        departures += 1
        endDocumentPrompts()
        if loadCutShort != nil { loadCutShort = nil }
        reloadsByAddress = false
        readableDeadline?.cancel()
        readableDeadline = nil
        if let currentNavigation { retired.add(currentNavigation) }
        currentNavigation = nil
        reconstruction = nil
        navigationSuspendedInBackground = false
        snapshots.cancelCoverDeadline()
        snapshots.releaseHeldPage()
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
        pickedAddress = picked
        popUps.navigationBegan()
        finished = false
        navigationSuspendedInBackground = false
        if restoring { reconstruction = navigation }
        committed = false
        allowedResponse = false
        if !started {
            askedNavigation = false
            allowedNavigation = false
        }
        startedNavigation = started
        snapshots.startCoverDeadline()
    }

    private func accepts(_ webView: WKWebView, _ navigation: WKNavigation?) -> Bool {
        loadedWebView === webView && !finished && navigation === currentNavigation
    }

    func noteBackgrounding() {
        // A Duo scene can lose the negative part of the scroll offset as its status
        // area disappears. Remember only the part of the top inset still on screen.
        if isDisplayedInWindow(), let scroll = loadedWebView?.scrollView,
           scroll.contentOffset.y < 0, scroll.contentInset.top > 0,
           !scroll.isDragging, !scroll.isDecelerating {
            backgroundTop = (documents, max(0, scroll.contentInset.top + scroll.contentOffset.y))
        } else {
            backgroundTop = nil
        }
        snapshots.cancelCoverDeadline()
        processRiskGrace?.cancel()
        processRiskGrace = nil
        attemptedBackgroundRecovery = false
        if currentNavigation != nil, !finished {
            navigationSuspendedInBackground = true
        }
        if hasRenderedDocument || currentNavigation != nil {
            processAtRisk = true
        }
    }

    /// The page moves between the displays with its scene active, and iOS can end its process on the way.
    func noteFolding() {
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
        // Unlock and selecting a previously hidden tab both resume here.
        if isPrivate && reader.isReader { reader.refreshReaderAppearance() }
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

    func interruptFirstLoad(_ message: String) {
        // A retry stopped over the page it covers leaves that page on screen.
        guard !snapshots.hasDrawn || !hasRenderedDocument else { return restoreTitle() }
        recovering = reconstruction != nil || pendingLoad?.countsAsVisit == false
        heldForRules = pendingLoad != nil && privacySettings == nil
        pendingLoad = nil
        retireNavigation()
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

    func load(_ url: URL, prefersBundled: Bool = false, addressInput: String? = nil, searchQuery: String? = nil,
              routed: Bool = false) {
        if !routed, host?.openInProfile(url, from: self, newWindow: false) == true { return }
        willOpenPage.send()
        attemptedProcessRecovery = false
        attemptedBackgroundRecovery = false
        clearBackgroundSuspension()
        let destination = cleanLink(url)
        queueLoad(destination, prefersBundled: prefersBundled, countsAsVisit: true,
                  addressInput: destination == url ? addressInput : nil, searchQuery: searchQuery)
    }

    private func queueLoad(
        _ url: URL,
        prefersBundled: Bool,
        countsAsVisit: Bool,
        picked: Bool = true,
        addressInput: String? = nil,
        searchQuery: String? = nil
    ) {
        retireNavigation()
        committed = false
        allowedResponse = false
        askedNavigation = false
        allowedNavigation = false
        startedNavigation = false
        attemptedBundledRecovery = false
        recovering = false
        heldForRules = false
        loadedFromForm = false
        snapshots.clearLaunchPicture()
        followsTap = false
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
        pendingLoad = PendingLoad(url: url, prefersBundled: prefersBundled, countsAsVisit: countsAsVisit)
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
        guard let pendingLoad, !shouldDeferPendingLoad(pendingLoad) else { return }
        let url: URL
        if pendingLoad.prefersBundled, let bundled = Self.bundledChangelogURL(for: Self.publicURL(pendingLoad.url)) {
            url = bundled
        } else {
            guard privacySettings != nil else { return }
            if isPrivate, pendingLoad.url.host?.lowercased() == "kagi.com", host?.isWaitingForToken == true { return }
            url = isPrivate ? Kagi.signedIn(pendingLoad.url, token: host?.kagiToken) : pendingLoad.url
        }
        self.pendingLoad = nil
        webProcessWarmup?.cancel()
        webProcessWarmup = nil
        traceNavigation("load", in: webView)
        let navigation = webView.load(URLRequest(url: url))
        track(navigation, restoring: !pendingLoad.countsAsVisit, picked: pickedAddress)
    }

    static func publicURL(_ url: URL) -> URL {
        Kagi.withoutToken(ReleaseNotes.publicURL(for: url))
    }

    private static func bundledChangelogURL(for url: URL) -> URL? {
        guard let directory = FeedbackConfiguration.changelog(preview: FeedbackConfiguration.shared.preview) else { return nil }
        return ReleaseNotes.bundledURL(for: url, in: directory)
    }

    /// Marks what this person reported on the installed release's own page.
    func updateReportedNotes() {
        guard !isPrivate, let view = loadedWebView, let raw = view.url,
              raw.scheme == ReleaseNotes.bundledScheme,
              Self.publicURL(raw) == ReleaseNotes.page(BrowserStore.version),
              let reports = FeedbackConfiguration.shared.reports, let build = reports.installed?.build else { return }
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
        guard url != nil, failedNavigation == nil else { return url }
        // A window that a page opened is empty until its first page arrives.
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
        (lastError == nil ? nil : addressInput ?? failedNavigation?.error.destination?.absoluteString)
            ?? shownAddress.flatMap { Self.isUnnamed($0) ? nil : $0.absoluteString } ?? ""
    }

    /// WebKit's URL names the page on screen once nothing is loading. Until then only a change of that page's own
    /// address, which cannot leave its origin, belongs to it.
    private func noteDisplayedPage(in webView: WKWebView) {
        guard loadedWebView === webView, pendingLoad == nil else { return }
        let settled = !webView.isLoading
        if settled, pickedAddress != nil { pickedAddress = nil }
        guard let raw = webView.url, displayedPage != nil || openerID == nil else { return }
        let page = Self.publicURL(raw)
        let ownChange = committed && page.scheme == displayedPage?.scheme && page.host == displayedPage?.host
            && page.port == displayedPage?.port
        guard settled || ownChange else { return }
        displayedScheme = raw.scheme?.lowercased()
        if displayedPage != page { displayedPage = page }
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
        guard lastError == nil, let webView = loadedWebView else { return .none }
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
        func page(_ colour: UIColor) -> PageColour {
            var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0
            colour.resolvedColor(with: webView.traitCollection).getRed(&red, green: &green, blue: &blue, alpha: nil)
            return PageColour(red: red, green: green, blue: blue)
        }
        // Left alone, WebKit reports the page's own background here.
        let own = webView.underPageBackgroundColor ?? .systemBackground
        let band = PageColour.band(named: webView.themeColor.map(page), own: page(own), dark: isDarkPage)
        return UIColor(red: band.red, green: band.green, blue: band.blue, alpha: 1)
    }

    /// Reloads the current page, keeping bundled offline changelog pages offline instead of hitting the network.
    func reload(countsAsVisit: Bool = true) {
        guard let webView = loadedWebView else { return }
        // Settings can replace a committed page before didFinish records its first visit.
        let countsAsVisit = countsAsVisit || (committed && !finished && currentNavigation != nil && reconstruction == nil)
        if failedNavigation != nil {
            retryFailedNavigation(countsAsVisit: countsAsVisit)
            return
        }
        let navigation: WKNavigation?
        let cutShort = loadCutShort != nil
        if webView.url != nil {
            navigation = webView.reload()
        } else if let url {
            return queueLoad(url, prefersBundled: true, countsAsVisit: countsAsVisit)
        } else {
            return
        }
        track(navigation, restoring: !countsAsVisit, picked: displayedPage)
        reloadsByAddress = cutShort
    }

    func reloadOrStop() {
        if let webView = loadedWebView, webView.isLoading, failedNavigation == nil {
            webView.stopLoading()
            interruptFirstLoad("Loading stopped.")
        } else {
            reload()
        }
    }

    nonisolated static let startTitle = "Start Page"
    nonisolated static let zoomSteps = [0.5, 0.75, 0.85, 1, 1.15, 1.25, 1.3, 1.4, 1.5, 1.6, 1.75, 2, 3]

    nonisolated static func zoomNeighbors(of zoom: Double) -> (lower: Double, higher: Double) {
        (zoomSteps.last { $0 < zoom } ?? zoom, zoomSteps.first { $0 > zoom } ?? zoom)
    }

    nonisolated static let zoomFoldedKey = "xenon.site.zoom.folded"
    nonisolated static let zoomOpenKey = "xenon.site.zoom.open"
    nonisolated static let darkPagesKey = "xenon.site.darkPages"
    nonisolated static let translateIntoKey = "xenon.features.translateInto"
    nonisolated static let privateDarkPagesKey = "xenon.private.darkPages"
    nonisolated static let cookiePopupsKey = "xenon.privacy.cookiePopups"
    nonisolated static let cookiePopupsDefault = true

    /// Privacy follows the tab. A desktop or location change belongs only to the page that used the old choice.
    enum SettingsReload {
        case privacy
        case page(navigation: WKNavigation, url: URL?)
    }

    func applySettingsReload(_ request: SettingsReload) {
        // Changing settings never requests a retry of a failed destination.
        guard failedNavigation == nil else { return }
        if case let .page(navigation, target) = request {
            // A provisional navigation keeps its identity when it commits a new document.
            guard currentNavigation === navigation, url == target else { return }
        }
        reload(countsAsVisit: false)
    }

    /// A site's stored choice changed while this tab shows it.
    func siteSettingsChanged(from old: SiteSettings, reload: (SettingsReload) -> Void) {
        let new = siteSettings(url)
        if new.popUpBanners != old.popUpBanners { popUps.refreshPopUpBanner() }
        let desktopChanged = new.desktop != old.desktop
        if desktopChanged { desktopRequest = nil }
        // WebKit holds a page to the answer it was given, so only a new document follows a changed one.
        // An answer just saved from the page's own question is the one the page has.
        let heardAnother = old.location != nil || dialogs.heardUnsavedLocation
        let locationChanged = !isPrivate && new.location != old.location && heardAnother
        if desktopChanged || locationChanged, let currentNavigation {
            reload(.page(navigation: currentNavigation, url: url))
        }
        if new.zoom != old.zoom { applyZoom() }
        if new.darkPage != old.darkPage {
            applyDarkPagesSetting()
        }
    }

    private func desktopSite(for page: URL?) -> Bool { desktopRequest ?? (siteSettings(page).desktop == true) }

    func toggleDesktopSite() {
        desktopRequest = !isDesktopSite
        reload()
    }

    func findOnPage() {
        loadedWebView?.findInteraction?.presentFindNavigator(showingReplace: false)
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
    var effectiveZoom: Double { zoom ?? siteSettings(url).zoom ?? defaultZoom }

    private func applyZoom() {
        let zoom = effectiveZoom
        Task { _ = await run("(\(Self.zoomScript))(\(zoom))") }
    }

    /// Rewrites `<meta name=viewport>` for the zoom and keeps it rewritten as the page loads or changes it.
    private static let zoomScript = """
    zoom => {
      const state = globalThis.xenonZoom ??= { pages: new Map() };
      state.zoom = zoom;
      const scaled = content => {
        const pairs = new Map(content.split(/[,;]/).map(pair => pair.split('=').map(part => part.trim().toLowerCase())));
        const times = (key, by) => pairs.has(key) && pairs.set(key, parseFloat(pairs.get(key)) * by);
        const width = pairs.get('width') ?? (pairs.has('initial-scale') ? 'device-width' : '980');
        if (width === 'device-width') {
          // With no width, WebKit lays the page out at the device's width over the initial scale.
          pairs.delete('width');
          pairs.set('initial-scale', (parseFloat(pairs.get('initial-scale')) || 1) * state.zoom);
        } else {
          pairs.set('width', width);
          times('width', 1 / state.zoom);
          times('initial-scale', state.zoom);
        }
        times('minimum-scale', state.zoom);
        times('maximum-scale', state.zoom);
        return [...pairs].filter(pair => pair[0]).map(pair => pair.join('=')).join(', ');
      };
      const apply = () => {
        const metas = [...document.querySelectorAll('meta[name=viewport]')];
        // ponytail: a page with no viewport of its own is zoomed once it has loaded, so it lays out twice.
        if (!metas.length && state.zoom !== 1 && document.head && document.readyState !== 'loading') {
          metas.push(document.head.appendChild(Object.assign(document.createElement('meta'), { name: 'viewport' })));
        }
        for (const meta of metas) {
          const page = state.pages.get(meta);
          // Anything but what was written here last is the page's own.
          const own = page && meta.content === page.written ? page.own : meta.content;
          const written = state.zoom === 1 ? own : scaled(own);
          state.pages.set(meta, { own, written });
          if (meta.content !== written) meta.content = written;
        }
      };
      apply();
      if (state.observer) return;
      state.observer = new MutationObserver(apply);
      const watch = node => {
        state.observer.disconnect();
        state.observer.observe(node, { subtree: true, childList: true, attributeFilter: ['content'] });
      };
      // The head is all that is watched once the page has one for good.
      if (document.readyState !== 'loading') return watch(document.head ?? document);
      watch(document);
      addEventListener('DOMContentLoaded', () => { apply(); watch(document.head ?? document); }, { once: true });
    }
    """

    /// The Dark Page button and menu item. The choice lasts for the site: as its Website Settings
    /// override in a regular tab, and for the tab's lifetime in a private one.
    func toggleDarkPage() {
        guard let view = loadedWebView else { return }
        let wanted = !isDarkPage
        // The choice belongs to the page on screen, even while another one is on its way.
        let inherited = inheritedDarkPage(for: displayedPage).enabled(darkAppearance: view.traitCollection.userInterfaceStyle == .dark)
        setDarkPageOverride(wanted == inherited ? nil : wanted, for: displayedPage)
        // A page with no site, such as a local file, keeps a one-off change.
        if isDarkPage != wanted { setDarkPage(wanted) }
    }

    func darkPageOverride(for page: URL?) -> Bool? {
        guard isPrivate else { return siteSettings(page).darkPage }
        return DomainName.normalize(page?.host).flatMap { privateDarkPages[$0] }
    }

    func setDarkPageOverride(_ choice: Bool?, for page: URL?) {
        guard let site = DomainName.normalize(page?.host) else { return }
        if isPrivate {
            privateDarkPages[site] = choice
            applyDarkPagesSetting()
        } else {
            host?.rememberDarkPage(choice, for: page)
            // Site notifications follow the address, which may already name the next site.
            if page != url { applyDarkPagesSetting(ifChanged: true) }
        }
    }

    func inheritedDarkPage(for page: URL?) -> DarkPageMode {
        inheritedDarkPage(for: page,
                          regular: defaults.string(forKey: Self.darkPagesKey).flatMap(DarkPageMode.init(rawValue:)) ?? .off,
                          privateMode: defaults.string(forKey: Self.privateDarkPagesKey).flatMap(DarkPageMode.init(rawValue:)))
    }

    func inheritedDarkPage(for page: URL?, regular: DarkPageMode, privateMode: DarkPageMode?) -> DarkPageMode {
        guard isPrivate else { return regular }
        // A site excluded before the private switch became a picker must stay excluded.
        // Only an explicit change for this site in this tab can override that exclusion.
        let saved = siteSettings(page).darkPage
        if saved == false { return .off }
        return privateMode ?? (saved == true ? .on : regular)
    }

    private func wantsDarkPage(_ page: URL?, in view: WKWebView) -> Bool {
        darkPageOverride(for: page) ?? inheritedDarkPage(for: page).enabled(darkAppearance: view.traitCollection.userInterfaceStyle == .dark)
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
        darkPages?.apply(to: view, enabled: enabled)
        isDarkPage = enabled
    }

    /// The page scripts' sources, read once off the main actor and kept for every later navigation.
    private func readPageScripts() async -> (reader: String?, consent: String?) {
        guard let darkPages else { return (nil, nil) }
        let reader = readerEngine == nil ? TabReaderController.readerSource : nil
        await darkPages.prepare()
        let source = answersCookies && cookieAnswers == nil ? await PageTools.consentSource.value : nil
        let engine = await reader?.value
        return (engine, source)
    }

    private func preparePageScripts(for page: URL?, in view: WKWebView) async {
        guard darkPages != nil, view === loadedWebView else { return }
        let (engine, source) = await readPageScripts()
        traceNavigation("scripts read", in: view)
        guard view === loadedWebView else { return }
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
                WKUserScript(source: $0, injectionTime: .atDocumentEnd,
                             forMainFrameOnly: false, in: .world(name: "XenonConsent"))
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
        page.map { host?.isExcepted($0) == true } != true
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
        guard !snapshots.heldPageKeepsBand else { return }
        pinIsStale = true
        guard pinCheck == nil else { return }
        pinCheck = Task {
            // The last scroll callback can precede WebKit's sticky layout.
            // Sample once more after the throttle interval, even if the
            // finger stopped and there is no further scroll notification.
            while true {
                let settling = !pinIsStale
                pinIsStale = false
                let document = documents
                if let pins = await pinnedBars(), document == documents, !snapshots.heldPageKeepsBand {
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
                if settling && !pinIsStale { break }
                try? await Task.sleep(for: .milliseconds(200))
            }
            pinCheck = nil
        }
    }

    /// Takes the page's bars at once, if it is still the `current` one when it answers.
    func readPinnedBars(while current: () -> Bool) async {
        if let pins = await pinnedBars(), current() { (pinsItsTop, pinsItsBottom, topBar) = pins }
    }

    /// A bottom bar is looked for only where the web view keeps it clear by its frame.
    private func pinnedBars() async -> (top: Bool, bottom: Bool, topBar: CGFloat)? {
        let host = loadedWebView?.superview as? BrowserWebView.PageHost
        let framed = host?.usesObscuredInsets == false
        guard let pins = await run("(\(Self.pinnedBarsScript))(\(framed), \(host?.bounds.height ?? 0))") as? [Double],
              pins.count == 2 else { return nil }
        return (pins[0] >= 0, pins[1] >= 0, pins[0] * (loadedWebView?.bounds.width ?? 0))
    }

    /// How tall a bar fixed or sticky under the top edge of the page's window is, and with `bottom` one over its
    /// bottom edge, each as a share of the window's width, which holds at any zoom, or -1 for none. Something
    /// pinned that fills the window, such as a backdrop, is no bar: one as tall as half the `pane`, whose height
    /// does not change as the page is ended above the controls. A bar can overflow a pinned wrapper of no height,
    /// so what shows is measured too. WebKit answers for no point outside what shows, and a page resting below
    /// the status band shows none of its bottom edge (`innerHeight` leaves the band out), so there the page's
    /// elements are measured instead.
    // ponytail: the first 3,000 elements are measured, so a bar deeper in a large page goes unseen until the
    // page scrolls and shows its bottom edge, and a second bar stacked under the top one is not counted in its
    // height. A script that reports its pinned bars is the upgrade.
    private static let pinnedBarsScript = """
    (bottom, pane) => {
      const tall = element => element.getBoundingClientRect().height;
      const pinned = hits => {
        for (const hit of hits) {
          let element = hit;
          while (element && element !== document.documentElement
                 && !['fixed', 'sticky'].includes(getComputedStyle(element).position)) element = element.parentElement;
          if (element && element !== document.documentElement && tall(element) < (pane || innerHeight) / 2) {
            return Math.max(tall(element), tall(hit)) / innerWidth;
          }
        }
        return -1;
      };
      const height = document.documentElement.clientHeight, middle = innerWidth / 2;
      const measured = y => Array.from(document.body.getElementsByTagName('*')).slice(0, 3000).filter(element => {
        const box = element.getBoundingClientRect();
        return box.top <= y && box.bottom > y && box.left <= middle && box.right > middle;
      });
      return [pinned(globalThis.__xenonReportBackground?.() ?? document.elementsFromPoint(middle, 1)),
              bottom ? pinned(innerHeight < height ? measured(height - 1)
                                                   : document.elementsFromPoint(middle, height - 1)) : -1];
    }
    """

    /// Xenon's page tools run apart from the page's own scripts.
    func run(_ script: String) async -> Any? {
        try? await loadedWebView?.evaluateJavaScript(script, contentWorld: .defaultClient)
    }

    /// Names the tab after the page WebKit holds again, once a load that failed or stopped has taken its title.
    private func restoreTitle() {
        guard let webView = loadedWebView, let item = webView.backForwardList.currentItem else { return }
        let name = webView.title?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            ?? item.title?.nilIfEmpty ?? Self.publicURL(item.url).host
        if let name, title != name { title = name }
    }

    /// WebKit's own Back skips the page under an error, since it never left that page.
    private func syncCanGoBack() {
        let can = failedNavigation?.previousPage != nil || loadedWebView?.canGoBack == true
        if canGoBack != can { canGoBack = can }
    }

    func goBack() {
        guard let webView = loadedWebView else { return }
        let previousPage = failedNavigation?.previousPage
        guard previousPage != nil || webView.canGoBack else { return }
        if failedNavigation != nil {
            addressInput = nil
            pendingSearchQuery = nil
            failedNavigation = nil
        }
        guard let previousPage else { return pick(webView.goBack()) }
        url = previousPage
        restoreTitle()
        guard hasRenderedDocument else {
            guard !holdsCallback else { return showEndedProcess(of: previousPage) }
            track(webView.reload(), restoring: true, picked: previousPage)
            reloadsByAddress = true
            return
        }
        // The page is whole again for everything that asks what the tab shows.
        committed = true
        allowedResponse = true
        finished = true
    }

    func goForward() {
        guard let webView = loadedWebView, webView.canGoForward else { return }
        pick(webView.goForward())
    }

    /// WebKit's URL names the destination as soon as it is asked to go there.
    private func pick(_ navigation: WKNavigation?) {
        guard let navigation, let address = loadedWebView?.url else { return }
        historyPick = (navigation, Self.publicURL(address))
    }

    func navigationHistory(backwards: Bool) -> [WKBackForwardListItem] {
        guard let history = loadedWebView?.backForwardList else { return [] }
        guard backwards else { return history.forwardList }
        let covered = failedNavigation?.previousPage == nil ? nil : history.currentItem
        return [covered].compactMap { $0 } + history.backList.reversed()
    }

    func historyTitle(_ item: WKBackForwardListItem) -> String {
        item.title?.nilIfEmpty ?? Self.publicURL(item.url).absoluteString
    }

    func go(to item: WKBackForwardListItem) {
        if item === loadedWebView?.backForwardList.currentItem { return goBack() }
        pick(loadedWebView?.go(to: item))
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

    var canRetryFailedNavigation: Bool { failedNavigation?.error.allowsRetry == true }

    func retryFailedNavigation() { retryFailedNavigation(countsAsVisit: true) }

    private func retryFailedNavigation(countsAsVisit: Bool) {
        guard canRetryFailedNavigation, let destination = failedNavigation?.error.destination else { return }
        attemptedProcessRecovery = false
        attemptedBackgroundRecovery = false
        clearBackgroundSuspension()
        queueLoad(destination, prefersBundled: true, countsAsVisit: countsAsVisit && !recovering,
                  addressInput: addressInput, searchQuery: pendingSearchQuery)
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
        let previous = provisional ? loadedWebView?.backForwardList.currentItem.map { Self.publicURL($0.url) } : nil
        retireNavigation()
        pickedAddress = nil
        if let sanitizedDestination = classified.destination {
            url = sanitizedDestination
            let named = displayedPage ?? savedPage
            if title == Self.startTitle || sanitizedDestination != named, let host = sanitizedDestination.host {
                title = host
            }
        }
        failedNavigation = FailedNavigation(
            error: classified,
            previousPage: previous == classified.destination ? nil : previous
        )
        controls = .shown
        snapshots.clearLaunchPicture()
        snapshots.revealPage()
    }

    /// Put this tab's rule lists on its web view for a page at `page`. The built-in list carries the reader's
    /// exceptions in itself. A filter list is compiled once for every site, so the lists come off for a site
    /// that is an exception.
    private func attachRuleLists(to webView: WKWebView, for page: URL?) {
        filtersOn = usesFilters(for: page)
        let differs = displayedPage != nil && usesFilters(for: displayedPage) != filtersOn
        darkPages?.setPolicyTransition(differs && !filters.isEmpty, in: webView)
        let controller = webView.configuration.userContentController
        controller.removeAllContentRuleLists()
        if let ruleList { controller.add(ruleList) }
        if filtersOn { filters.forEach(controller.add) }
    }

    func configurePrivacy(ruleList: WKContentRuleList?, filters: [WKContentRuleList], settings: PrivacySettings) {
        self.ruleList = ruleList
        self.filters = filters
        privacySettings = settings
        if let webView = loadedWebView { applyPrivacy(to: webView) }
        guard heldForRules else { return }
        heldForRules = false
        // A restored page stays a restored page here: the retry keeps it from counting as a new visit.
        retryFailedNavigation()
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
            fingerprinting: privacySettings?.blockFingerprinting == true,
            gpc: privacySettings?.sendGlobalPrivacyControl == true,
            dnt: privacySettings?.sendDoNotTrack == true,
            dark: darkPages?.hasLibrary == true ? dark : nil,
            reader: readerEngine != nil,
            consent: answersCookies && cookieAnswers != nil
        )
        guard installedScripts != desired else { return }
        let previous = installedScripts
        installedScripts = desired
        let controller = webView.configuration.userContentController
        let privacyScript: WKUserScript? = if let privacySettings,
            privacySettings.blockFingerprinting || privacySettings.sendGlobalPrivacyControl || privacySettings.sendDoNotTrack {
            WKUserScript(
                source: Self.privacyScript(
                    fingerprintProtection: privacySettings.blockFingerprinting,
                    sendGlobalPrivacyControl: privacySettings.sendGlobalPrivacyControl,
                    sendDoNotTrack: privacySettings.sendDoNotTrack
                ),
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
        controller.addUserScript(PopUpObserver.script)
        if let script = FieldObserver.script { controller.addUserScript(script) }
        if let privacyScript { controller.addUserScript(privacyScript) }
        darkPages?.install(on: controller, enabled: dark)
        if let readerEngine { controller.addUserScript(readerEngine) }
        if answersCookies, let cookieAnswers { controller.addUserScript(cookieAnswers) }
    }

    private func observeWebView(_ webView: WKWebView) {
        observations = [
            webView.observe(\.title, options: [.new]) { [weak self] webView, _ in
                Task { @MainActor in
                    guard let self, self.failedNavigation == nil else { return }
                    self.title = webView.title?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                        ?? webView.url.map(Self.publicURL)?.host ?? self.url?.host
                        ?? BrowserTab.startTitle
                }
            },
            webView.observe(\.url, options: [.new]) { [weak self] webView, _ in
                Task { @MainActor in
                    // A login token never reaches the address field, the share sheet or a saved session.
                    if let self {
                        DiagnosticLog.record("tab[\(self.shortID)] KVO url=\(DiagnosticLog.redacted(webView.url, isPrivate: self.isPrivate))")
                        if self.failedNavigation == nil, self.pendingLoad == nil, let url = webView.url {
                            self.url = Self.publicURL(url)
                        }
                        self.noteDisplayedPage(in: webView)
                    }
                }
            },
            // The band above the page is redrawn when the colour the page names for browser chrome changes.
            webView.observe(\.themeColor) { [weak self] webView, _ in
                Task { @MainActor in
                    if let self {
                        DiagnosticLog.record("tab[\(self.shortID)] KVO themeColor=\(DiagnosticLog.colorDesc(webView.themeColor))")
                        self.objectWillChange.send()
                    }
                }
            },
            webView.observe(\.underPageBackgroundColor) { [weak self] webView, _ in
                Task { @MainActor in
                    if let self {
                        DiagnosticLog.record("tab[\(self.shortID)] KVO underPage=\(DiagnosticLog.colorDesc(webView.underPageBackgroundColor))")
                        self.objectWillChange.send()
                    }
                }
            },
            webView.observe(\.canGoBack, options: [.new]) { [weak self] _, _ in
                Task { @MainActor in self?.syncCanGoBack() }
            },
            webView.observe(\.canGoForward, options: [.new]) { [weak self] webView, _ in
                Task { @MainActor in self?.canGoForward = webView.canGoForward }
            },
            webView.observe(\.hasOnlySecureContent, options: [.new]) { [weak self] _, _ in
                Task { @MainActor in self?.objectWillChange.send() }
            },
            webView.observe(\.estimatedProgress, options: [.new]) { [weak self] webView, _ in
                Task { @MainActor in self?.estimatedProgress = webView.estimatedProgress }
            },
            webView.observe(\.isLoading, options: [.new]) { [weak self] webView, _ in
                Task { @MainActor in
                    if let self {
                        DiagnosticLog.record("tab[\(self.shortID)] KVO isLoading=\(webView.isLoading) progress=\(String(format: "%.2f", webView.estimatedProgress))")
                        self.isLoading = webView.isLoading
                        self.noteDisplayedPage(in: webView)
                    }
                }
            }
        ]
    }

    private static func privacyScript(
        fingerprintProtection: Bool,
        sendGlobalPrivacyControl: Bool,
        sendDoNotTrack: Bool
    ) -> String {
        """
    (() => {
      const define = (object, key, getter) => {
        try { Object.defineProperty(object, key, { get: getter, configurable: true }); } catch (_) {}
      };
      if (\(fingerprintProtection ? "true" : "false")) {
        // WebKit already rounds the core count to 4 or 8. Leave it and the automation status
        // alone: a replaced getter makes bot checks, such as Costco's, refuse the page's requests.
        const original = HTMLCanvasElement.prototype.toDataURL;
        HTMLCanvasElement.prototype.toDataURL = function(...args) {
          try {
            const context = this.getContext('2d');
            if (context && this.width && this.height) {
              const pixel = context.getImageData(0, 0, 1, 1);
            const originalPixel = new Uint8ClampedArray(pixel.data);
            pixel.data[0] ^= 1;
            context.putImageData(pixel, 0, 0);
            const result = original.apply(this, args);
            pixel.data.set(originalPixel);
            context.putImageData(pixel, 0, 0);
            return result;
          }
        } catch (_) {}
        return original.apply(this, args);
        };
      }
      if (\(sendGlobalPrivacyControl ? "true" : "false")) {
        define(Navigator.prototype, 'globalPrivacyControl', () => true);
      }
      if (\(sendDoNotTrack ? "true" : "false")) {
        define(Navigator.prototype, 'doNotTrack', () => '1');
      }
    })();
    """
    }
}

extension BrowserTab: WKNavigationDelegate {
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        guard loadedWebView === webView, let navigation, !retired.contains(navigation) else { return }
        endDocumentPrompts()
        track(navigation, started: true, picked: historyPick?.navigation === navigation ? historyPick?.address : nil)
        historyPick = nil
        startedNavigation = true
        snapshots.holdPage(of: webView)
        // Only the page process reports a load it started.
        if !pageProcessReady { pageProcessReady = true }
        traceNavigation("started", in: webView)
        DiagnosticLog.record("tab[\(shortID)] didStartProvisional url=\(DiagnosticLog.redacted(webView.url, isPrivate: isPrivate))")
    }

    func webView(_ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
        DiagnosticLog.record("tab[\(shortID)] didRedirect url=\(DiagnosticLog.redacted(webView.url, isPrivate: isPrivate))")
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        guard !committed, accepts(webView, navigation) else { return }
        popUps.pageCommitted(navigation, in: webView)
        committed = true
        dialogs.pageCommitted(navigation)
        hasRenderedDocument = true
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
        followsTap = false
        if linkPrompt?.concerns(webView.url.map(Self.publicURL)) == false { linkPrompt = nil }
        if offeredTheme != nil { offeredTheme = nil }
        if offersVoiceDownload { offersVoiceDownload = false }
        controls = .shown
        reader.pageReplaced()
        translator.pageReplaced()
        documents += 1
        (webView.superview as? BrowserWebView.PageHost)?.seatPage()
        faviconURL = nil
        pickedAddress = nil
        displayedScheme = webView.url?.scheme?.lowercased()
        displayedPage = url
        stageRules(for: displayedPage, in: webView)
        darkPages?.committed()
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
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard accepts(webView, navigation) else { return }
        finished = true
        recovering = false
        attemptedProcessRecovery = false
        attemptedBackgroundRecovery = false
        navigationSuspendedInBackground = false
        clearBackgroundSuspension()
        DiagnosticLog.record("tab[\(shortID)] didFinish url=\(DiagnosticLog.redacted(webView.url, isPrivate: isPrivate)) theme=\(DiagnosticLog.colorDesc(webView.themeColor)) under=\(DiagnosticLog.colorDesc(webView.underPageBackgroundColor))")
        failedNavigation = nil
        addressInput = nil
        pendingSearchQuery = nil
        guard let rawURL = webView.url else { return }
        let url = Self.publicURL(rawURL)
        let resolvedTitle = webView.title?.nilIfEmpty ?? url.host ?? url.absoluteString
        let countsAsVisit = navigation == nil || reconstruction !== navigation
        if !countsAsVisit { reconstruction = nil }
        if rawURL.scheme?.lowercased() != ReleaseNotes.bundledScheme { attemptedBundledRecovery = false }
        if self.url != url { self.url = url }
        noteDisplayedPage(in: webView)
        if title != resolvedTitle { title = resolvedTitle }
        if rawURL.scheme == ReleaseNotes.bundledScheme { updateReportedNotes() }
        host?.recordNavigation(of: self, to: url, title: resolvedTitle, countsAsVisit: countsAsVisit)
        // Wait for the committed document's end scripts, including Readability.
        if committed, displayedPage == url, reader.usesAutomaticReader { reader.toggleReader(automatically: true) }
        notePinnedTop()
        snapshots.pageFinished(in: webView)
        guard rawURL.scheme?.lowercased() != ReleaseNotes.bundledScheme else { return }
        let iconGeneration = siteIcons.generation
        let document = documents
        Task {
            // The icon a site offers for a home screen, and the one it shows in a tab.
            let script = """
            [document.querySelector('link[rel~=apple-touch-icon][href]'),
             Array.from(document.querySelectorAll('link[rel~=icon][href]')).pop()].map(link => link ? link.href : '')
            """
            let links = ((try? await webView.evaluateJavaScript(script)) as? [String] ?? []).map { link in
                URL(string: link).flatMap { $0.isHTTPOrHTTPS ? $0 : nil }
            }
            guard documents == document else { return }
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

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        if loadedWebView === webView {
            cancelScreenshot()
            endDocumentPrompts()
        }
        DiagnosticLog.record("tab[\(shortID)] webContentTerminated url=\(DiagnosticLog.redacted(webView.url, isPrivate: isPrivate))")
        guard loadedWebView === webView else { return }
        if failedNavigation != nil {
            // The error stays up, with no page left under it. Back loads that page again.
            hasRenderedDocument = false
            return
        }
        let destination = url ?? webView.url.map(Self.publicURL)
        guard let destination else { return }
        let wasRendered = hasRenderedDocument
        let wasForm = loadedFromForm
        let mayReload = isSceneBackgrounded() || !isDisplayedInWindow() || processAtRisk
        hasRenderedDocument = false
        retireNavigation()
        pendingLoad = nil
        documents += 1
        snapshots.clearPagePreview()
        if webView.url?.scheme?.lowercased() == ReleaseNotes.bundledScheme, !attemptedBundledRecovery {
            attemptedBundledRecovery = true
            if isSceneBackgrounded() || !isDisplayedInWindow() {
                pendingLoad = PendingLoad(url: destination, prefersBundled: true, countsAsVisit: false,
                                          deferredUntilForeground: true)
                return
            }
            if let navigation = webView.reload() {
                track(navigation, restoring: true)
                return
            }
        }
        let scheme = destination.scheme?.lowercased() ?? ""
        if wasRendered,
           mayReload,
           !wasForm,
           pageAccess() != .locked,
           canKeepPage,
           !attemptedProcessRecovery,
           ["http", "https", ReleaseNotes.bundledScheme].contains(scheme) {
            attemptedProcessRecovery = true
            clearBackgroundSuspension()
            if isSceneBackgrounded() || !isDisplayedInWindow() {
                pendingLoad = PendingLoad(url: destination, prefersBundled: true, countsAsVisit: false,
                                          deferredUntilForeground: true)
            } else {
                queueLoad(destination, prefersBundled: true, countsAsVisit: false)
            }
            return
        }
        showEndedProcess(of: destination)
    }

    private func showEndedProcess(of destination: URL) {
        recovering = true
        let error = NSError(domain: WKError.errorDomain, code: WKError.webContentProcessTerminated.rawValue,
                            userInfo: [NSLocalizedDescriptionKey: "The page stopped responding."])
        showNavigationFailure(error, destination: destination, provisional: false)
    }

    private static func isBackgroundTransientError(_ error: NSError) -> Bool {
        if error.domain == NSURLErrorDomain {
            return [
                NSURLErrorTimedOut,
                NSURLErrorCannotFindHost,
                NSURLErrorCannotConnectToHost,
                NSURLErrorNetworkConnectionLost,
                NSURLErrorDNSLookupFailed,
                NSURLErrorNotConnectedToInternet,
                NSURLErrorCancelled,
            ].contains(error.code)
        }
        if error.domain == NSPOSIXErrorDomain {
            // ECONNABORTED, ECONNRESET, ENOTCONN occur when iOS tears down suspended sockets.
            return [Int(ECONNABORTED), Int(ECONNRESET), Int(ENOTCONN)].contains(error.code)
        }
        return false
    }

    private func deferOrRecoverBackgroundFailure(_ error: NSError, destination: URL?, restoring: Bool) -> Bool {
        guard isSceneBackgrounded() || navigationSuspendedInBackground else { return false }
        guard Self.isBackgroundTransientError(error),
              !loadedFromForm,
              !isPrivateLocked(),
              canKeepPage,
              let destination,
              let scheme = destination.scheme?.lowercased(),
              ["http", "https", ReleaseNotes.bundledScheme].contains(scheme)
        else { return false }
        let countsAsVisit = !restoring && !recovering
        if isSceneBackgrounded() {
            retireNavigation()
            pendingLoad = PendingLoad(url: destination, prefersBundled: true, countsAsVisit: countsAsVisit,
                                      deferredUntilForeground: true)
            return true
        }
        guard !attemptedBackgroundRecovery else { return false }
        attemptedBackgroundRecovery = true
        if isDisplayedInWindow() {
            queueLoad(destination, prefersBundled: true, countsAsVisit: countsAsVisit, picked: pickedAddress != nil,
                      addressInput: addressInput, searchQuery: pendingSearchQuery)
        } else {
            retireNavigation()
            pendingLoad = PendingLoad(url: destination, prefersBundled: true, countsAsVisit: countsAsVisit,
                                      deferredUntilForeground: true)
        }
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
        snapshots.releaseHeldPage()
        restoreDisplayedPage(in: webView)
        // A link that became a download interrupts its page load (WebKit error 102); the page stays.
        let restoring = navigation != nil && reconstruction === navigation
        if restoring { recovering = true }
        let error = error as NSError
        DiagnosticLog.record("tab[\(shortID)] didFailProvisional domain=\(error.domain) code=\(error.code) msg=\(error.localizedDescription)")
        let failedURL = failingURL(from: error)
        if error.code == NSURLErrorCancelled || (error.domain == "WebKitErrorDomain" && error.code == 102) {
            if error.code == NSURLErrorCancelled, !hasRenderedDocument,
               deferOrRecoverBackgroundFailure(error, destination: failedURL, restoring: restoring) {
                return
            }
            interruptFirstLoad("Loading stopped.")
            return
        }
        if deferOrRecoverBackgroundFailure(error, destination: failedURL, restoring: restoring) {
            return
        }
        if let failedURL,
           failedURL.scheme?.lowercased() != ReleaseNotes.bundledScheme,
           let bundled = Self.bundledChangelogURL(for: failedURL) {
            failedNavigation = nil
            let fallback = webView.load(URLRequest(url: bundled))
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
               deferOrRecoverBackgroundFailure(nsErr, destination: failedURL, restoring: restoring) {
                return
            }
            interruptFirstLoad("Loading stopped.")
            return
        }
        if deferOrRecoverBackgroundFailure(nsErr, destination: failedURL, restoring: restoring) {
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
        webView.evaluateJavaScript("""
            performance.getEntriesByName("first-contentful-paint").length > 0
                || !!document.body?.checkVisibility({ opacityProperty: true, visibilityProperty: true })
                && !!document.body.innerText.trim()
            """, in: nil, in: .defaultClient) { [weak self, weak webView] answer in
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
        let desktop = desktopSite(for: page)
        preferences.preferredContentMode = desktop ? .desktop : .recommended
        let httpsFirst = privacySettings?.upgradeConnections == true
            && privacySettings?.shieldLevel != .off && usesFilters(for: page)
        preferences.preferredHTTPSNavigationPolicy = httpsFirst ? .automaticFallbackToHTTP : .keepAsRequested
        if Self.isPhone, navigationAction.targetFrame?.isMainFrame == true {
            // A desktop page gets Safari's desktop agent, not the phone suffix the configuration adds.
            // ponytail: WebKit's frozen desktop prefix, written out; revisit if WebKit changes it.
            let agent = desktop ? "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 "
                + "(KHTML, like Gecko) \(Self.safariVersion) Safari/605.1.15" : nil
            if webView.customUserAgent != agent { webView.customUserAgent = agent }
        }
        guard let url = navigationAction.request.url else {
            return (.cancel, preferences)
        }
        if reloadsByAddress, navigationAction.targetFrame?.isMainFrame == true {
            reloadsByAddress = false
            loadedFromForm = false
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
        // Xenon's own loads have no source frame. One loaded again below is still going where the person asked.
        let picked = (navigationAction.sourceFrame as WKFrameInfo?) == nil ? pickedAddress : nil
        let scheme = url.scheme?.lowercased() ?? ""
        guard ["http", "https", "about", "data", "blob", ReleaseNotes.bundledScheme].contains(scheme) else {
            // Only the page itself: a frame must not move the tab by naming Safari. WebKit leaves the source
            // frame nil for a load Xenon starts.
            if (navigationAction.sourceFrame as WKFrameInfo?)?.isMainFrame != false,
               navigationAction.targetFrame?.isMainFrame == true,
               let page = LinkRules.webAddress(leavingForSafari: url) {
                // Xenon's own load, so an earlier tap cannot hand it to another app.
                let destination = cleanLink(page)
                ownLoad = destination
                track(webView.load(URLRequest(url: destination)), restoring: reconstruction != nil, picked: picked)
                return (.cancel, preferences)
            }
            linkPrompt = await route(url).prompt
            return (.cancel, preferences)
        }
        if navigationAction.navigationType == .formSubmitted || navigationAction.navigationType == .formResubmitted {
            loadedFromForm = true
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
        if navigationAction.shouldPerformDownload, !isPrivate, !loadedFromForm, canKeepPage,
           await downloads?.begin(navigationAction.request, in: webView) == true {
            return (.cancel, preferences)
        }
        let destination = linkDestination(for: navigationAction, url: url)
        if navigationAction.navigationType == .linkActivated, navigationAction.targetFrame?.isMainFrame != false {
            departures += 1
        }
        let departure = departures
        // Decide external handoff while WebKit can still cancel the popup. Its UI delegate
        // must return the new view synchronously and cannot wait for another app.
        if navigationAction.targetFrame == nil, url.isHTTPOrHTTPS,
           url.host != webView.url?.host, !navigationAction.shouldPerformDownload {
            let handed = await route(destination).handed
            if handed || departure != departures { return (.cancel, preferences) }
        }
        if navigationAction.targetFrame?.isMainFrame == true, url.isHTTPOrHTTPS {
            switch navigationAction.navigationType {
            case .linkActivated:
                followsTap = true
                loadedFromForm = false
                cleanedLoads = []
            case .backForward:
                followsTap = false
                loadedFromForm = false
            case .formSubmitted, .formResubmitted:
                followsTap = false
                loadedFromForm = true
            case .other: break // a redirect of the tap, or a load Xenon started
            default: followsTap = false
            }
            // iOS hands a tapped link to another site's app when one claims it, without asking. A load
            // Xenon starts itself is never handed over, so a link that stays is loaded again as one.
            // ponytail: the second load drops the tap's user-gesture state, and a script that follows a
            // tap on its own is not seen as a link; WebKit's switch for both is private API.
            let isOwnLoad = url == ownLoad
            if isOwnLoad { ownLoad = nil }
            let handoff = !isOwnLoad && followsTap && !navigationAction.shouldPerformDownload
                && url.host != webView.url?.host
            if handoff {
                let (handed, prompt) = await route(destination)
                if handed || departure != departures { return (.cancel, preferences) }
                linkPrompt = prompt
            }
            if handoff || destination != url {
                var request = navigationAction.request
                request.url = destination
                ownLoad = destination
                cleanedLoads.insert(destination)
                // Replacing a restoration request must not turn it into a new history visit.
                let restoring = navigationAction.navigationType == .other && reconstruction != nil
                track(webView.load(request), restoring: restoring, picked: picked)
                return (.cancel, preferences)
            }
        }
        if navigationAction.targetFrame?.isMainFrame == true, !navigationAction.shouldPerformDownload {
            traceNavigation("policy asked", in: webView)
            await preparePageScripts(for: url, in: webView)
            if loadedWebView === webView { allowedNavigation = true }
            traceNavigation("policy allowed", in: webView)
        }
        return (navigationAction.shouldPerformDownload ? .download : .allow, preferences)
    }

    /// WebKit owns forms, history, downloads and subframes. Only replace a top-level link.
    func linkDestination(for action: WKNavigationAction, url: URL) -> URL {
        guard action.targetFrame?.isMainFrame != false, !action.shouldPerformDownload,
              action.request.httpMethod == "GET",
              action.navigationType == .linkActivated || (action.navigationType == .other && !loadedFromForm)
        else { return url }
        let destination = cleanLink(url)
        return action.navigationType == .other && cleanedLoads.contains(destination) ? url : destination
    }

    /// Sends a followed link to another app when Open Links in Apps says so. One that stays may
    /// come back with the question to show over its page.
    func route(_ url: URL) async -> (handed: Bool, prompt: LinkPrompt?) {
        switch linkVerdict(url) {
        case .stay:
            return (false, nil)
        case .ask(let prompt):
            return (false, prompt)
        case .open(let app):
            // A web link falls back to its page. Another app's link has nowhere else to go, so say none took it.
            guard await host?.handLink(url, to: app, from: self) == true else {
                return (false, url.isHTTPOrHTTPS ? nil : .unopened(url, catalog: LinkApp.catalog))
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
           let bundled = Self.bundledChangelogURL(for: responseURL) {
            failedNavigation = nil
            let fallback = webView.load(URLRequest(url: bundled))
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
                popUps.note(navigationResponse.response, at: final, for: navigation)
            }
            await preparePageScripts(for: final, in: webView)
            if loadedWebView === webView { allowedResponse = true }
            traceNavigation("response allowed", in: webView)
        }
        return .allow
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        downloads?.track(download, fromForm: loadedFromForm)
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        downloads?.track(download, fromForm: loadedFromForm)
    }

    func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge,
                 completionHandler: @escaping @MainActor (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        dialogs.signIn(to: challenge, in: webView, completionHandler: completionHandler)
    }

    func endPageInteraction() {
        if reader.isReader { reader.resetReaderFont() }
        dismissPageOutput()
        if SpokenArticle.shared.tabID == id { SpokenArticle.shared.stop() }
        endDocumentPrompts()
        loadedWebView?.setCameraCaptureState(.none, completionHandler: nil)
        loadedWebView?.setMicrophoneCaptureState(.none, completionHandler: nil)
    }

    /// The document is going away or behind a lock, so nothing it asked for stays on offer.
    private func endDocumentPrompts() {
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
                 initiatedBy frame: WKFrameInfo) async -> WKPermissionDecision {
        await dialogs.locationPermission(in: webView, host: origin.host)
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
        guard webView === loadedWebView, let openerID else { return }
        host?.closeWindow(of: self, returningTo: openerID)
    }

    /// Tells the page's host about a field that takes focus, before the keyboard rises for it.
    @MainActor private final class FieldObserver: NSObject, WKScriptMessageHandler {
        /// Older WebKit does not shrink a page that asks for it, and brings the field up by scrolling the page.
        static let script: WKUserScript? = {
            guard #available(iOS 27.3, *) else { return nil }
            return WKUserScript(source: PageTools.reportField, injectionTime: .atDocumentStart, forMainFrameOnly: true,
                                in: .defaultClient)
        }()

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.frameInfo.isMainFrame, let revealsInside = message.body as? Bool else { return }
            (message.webView?.superview as? BrowserWebView.PageHost)?.fieldFocused(revealsInside: revealsInside)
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
