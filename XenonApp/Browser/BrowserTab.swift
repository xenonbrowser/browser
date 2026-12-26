import AVFoundation
import Combine
import Foundation
import Translation
import UIKit
import WebKit
import XenonCore

/// PageHost and the scroll inset already reserve the status band. Exposing it again through
/// CSS env(safe-area-inset-top) makes edge-to-edge pages reflow whenever the status bar hides.
private final class TabWebView: WKWebView {
    /// Colours from left to right.
    final class Floor: UIView {
        override class var layerClass: AnyClass { CAGradientLayer.self }
        var colours: [UIColor] = [] {
            didSet {
                guard colours != oldValue, let layer = layer as? CAGradientLayer else { return }
                (layer.startPoint, layer.endPoint) = (CGPoint(x: 0, y: 0.5), CGPoint(x: 1, y: 0.5))
                // A gradient of one colour draws nothing.
                layer.colors = (colours.count == 1 ? colours + colours : colours).map(\.cgColor)
            }
        }
    }

    override var safeAreaInsets: UIEdgeInsets {
        var insets = super.safeAreaInsets
        insets.top = 0
        return insets
    }

    /// Continues the page's bottom edge below its end, where the controls stand. WebKit has one colour for
    /// both ends of a page, and the status band takes that. It scrolls, and is pictured, with the page.
    let floor = Floor()
    private var pageSize: NSKeyValueObservation?

    override init(frame: CGRect, configuration: WKWebViewConfiguration) {
        super.init(frame: frame, configuration: configuration)
        floor.isUserInteractionEnabled = false
        scrollView.insertSubview(floor, at: 0)
        pageSize = scrollView.observe(\.contentSize) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.placeFloor() }
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        placeFloor()
    }

    private func placeFloor() {
        let page = scrollView.contentSize
        let frame = CGRect(x: 0, y: page.height, width: max(page.width, bounds.width), height: bounds.height)
        if floor.frame != frame { floor.frame = frame }
    }
}

@MainActor
final class BrowserTab: NSObject, ObservableObject, Identifiable {
    let id: UUID
    let isPrivate: Bool
    /// The tab group a regular tab belongs to; `nil` is the ungrouped set.
    @Published var group: UUID?
    @Published var isPinned = false
    private(set) var loadedWebView: WKWebView?
    private let defaults: UserDefaults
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
    @Published private(set) var isReader = false {
        didSet {
            guard oldValue != isReader else { return }
            if isReader {
                refreshReaderAppearance()
            } else {
                resetReaderFont()
            }
        }
    }
    @Published private(set) var readerFamily: String?
    private var requestedFamily: String?
    private var fontChanges: AnyCancellable?
    private var fontLookup: Task<Void, Never>?
    @Published var readerUnavailable = false { didSet { if readerUnavailable { readerFailure = UUID() } } }
    /// One failed attempt, so the notice for the next one counts as new.
    private(set) var readerFailure = UUID()
    @Published var offersVoiceDownload = false
    private var changingReader = false
    private var manuallyChangedReader = false
    @Published private var privateReaderSites: Set<String> = []
    @Published private var privatePopUpBanners: [String: Bool] = [:]
    private var readerEngine: WKUserScript?
    private static let readerSource = Task.detached { () -> String? in
        guard let resources = Bundle.main.resourceURL else { return nil }
        return try? PageTools.readerSource(in: resources)
    }
    @Published private(set) var isDarkPage = false
    /// Each displayed tab owns its anonymous stylesheet transport, including private windows.
    private(set) lazy var stylesheetConfiguration = URLSessionConfiguration.xenonEphemeral()
    var stylesheetPolicy = DarkPages.allowsStylesheet
    private var darkPages: DarkPages?
    private var cookieAnswers: WKUserScript?
    private var scriptDefaults: AnyCancellable?
    private var scriptPreparation: Task<Void, Never>?
    private var webProcessWarmup: Task<Void, Never>?
    private var installedScripts: InstalledScripts?
    private var lastDarkPreference = false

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
    enum TranslationState: Equatable {
        case original, translating(UUID), translated(UUID, showsNotice: Bool), failed(UUID)

        var request: UUID? {
            switch self {
            case .translating(let request), .translated(let request, _): request
            default: nil
            }
        }
    }
    @Published private(set) var translation = TranslationState.original
    /// Only a finished translation offers Show Original on the side toolbar. Cancel and Retry stay in the notice.
    var isTranslated: Bool {
        if case .translated = translation { true } else { false }
    }
    private var translationCleanup: Task<Void, Never>?
    nonisolated static let previewSettingKey = "xenon.appearance.showTabPreviews"
    @Published private var pagePreview: UIImage?
    /// A native start page has no WebKit snapshot. Keep its position in memory only, without
    /// publishing a browser update for every scroll frame.
    var startPageOffset: CGFloat = 0
    /// The snow on the start page while its tab is out of view.
    var snowpack: Snowpack?
    /// Whether the first cover has retired. WebKit can still be drawing the document underneath.
    @Published private(set) var hasDrawn = false
    /// The page as it was when the app was last left, which the pane shows from a cold start until the page is back.
    @Published private(set) var launchPicture: UIImage?
    /// How far down that page was scrolled.
    private var launchScroll = 0.0
    private var previewRequest: UUID?
    private(set) var previewGeneration = 0
    /// How many documents the tab has shown, so that an answer about one that has gone is let go.
    private(set) var documents = 0
    /// How often the tab set out for another page, so that a late answer about an earlier link is let go.
    private(set) var departures = 0
    var screenshotID: UUID?
    weak var presentedDocument: PageDocument?
    weak var activePrintFormatter: UIPrintFormatter?
    private weak var panel: UIAlertController?
    private var answer: (([String]?) -> Void)?

    var requestProfile: ((URL, Bool) -> Bool)?
    var onBackgroundLink: ((URL) -> Void)?
    var onNavigation: ((BrowserTab, URL, String, Bool) -> Void)?
    /// A link asked for a tab of its own; the question it raised, if any, goes along.
    var onOpenWindow: ((WKWebViewConfiguration, URL, LinkPrompt?) -> WKWebView?)?
    var onCloseWindow: ((BrowserTab, UUID) -> Void)?
    /// Only a live WebKit child has an opener. Restoring a tab never restores this permission.
    private var openerID: UUID?
    /// The tab whose tapped link opened this one, kept in memory only. A script's window has none.
    var linkSourceID: UUID?
    private var isCallbackDocument = false
    var handLink: @MainActor (URL, LinkApp?) async -> Bool = LinkApp.hand
    var cleanLink: (URL) -> URL = { $0 }
    var shareableURL: URL? { url.map(cleanLink) }

    /// Where a followed link goes; the store answers from Open Links in Apps.
    var linkVerdict: (URL) -> LinkVerdict = { _ in .stay }
    /// A site with no known app was taken by one.
    var onAppFound: ((URL) -> Void)?
    /// The question shown over the page: whether a link opens in another app.
    @Published var linkPrompt: LinkPrompt? {
        didSet { if linkPrompt?.failed == true, oldValue?.failed != true { linkFailure = UUID() } }
    }
    /// One failed link. The same address can fail again later.
    private(set) var linkFailure = UUID()
    /// A page can keep trying indefinitely. Count attempts but bound the addresses retained in memory.
    struct BlockedPopUps {
        var recent: [(id: UUID, url: URL)] = []
        var count = 0
        var noticeID: UUID?

        mutating func record(_ url: URL, announce: Bool) {
            let id = UUID()
            count += 1
            recent.insert((id, url), at: 0)
            if recent.count > 50 { recent.removeLast() }
            // Keep the existing expiry task and swipe gesture during a burst.
            if announce && noticeID == nil { noticeID = id }
        }
    }
    @Published private(set) var blockedPopUps = BlockedPopUps()
    // A back/forward cache restore can commit without a response. Only remember permission
    // for the lifetime of that history item, never for a URL or across tabs.
    private let recoverablePages = NSHashTable<WKBackForwardListItem>.weakObjects()
    private var pendingPopUpRecovery: (navigation: WKNavigation, url: URL, allowed: Bool)?
    private var inheritsPopUpRestrictions = false
    private var allowsPopUpRecovery = false
    enum ConnectionPage: Hashable { case blockedPopUps }
    @Published var connectionPath: [ConnectionPage] = []

    private func clearPopUps() {
        if blockedPopUps.count > 0 { blockedPopUps = BlockedPopUps() }
        if !connectionPath.isEmpty { connectionPath = [] }
    }

    nonisolated static let popUpBannersKey = NoticeKind.popUps.key
    var popUpBannerOverride: Bool? {
        guard let host = DomainName.normalize(url?.host) else { return nil }
        return isPrivate ? privatePopUpBanners[host] : siteSettings(url).popUpBanners
    }

    var allowsPopUpBanners: Bool {
        popUpBannerOverride ?? NoticeKind.popUps.enabled(in: defaults)
    }

    func setPrivatePopUpBanners(_ value: Bool?) {
        guard isPrivate, let host = DomainName.normalize(url?.host) else { return }
        privatePopUpBanners[host] = value
        refreshPopUpBanner()
    }

    private func refreshPopUpBanner() {
        if blockedPopUps.noticeID != nil, !allowsPopUpBanners { blockedPopUps.noticeID = nil }
    }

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
    /// The stored choices for a page's site; the store answers.
    var siteSettings: (URL?) -> SiteSettings = { _ in SiteSettings() }
    /// Keeps the Dark Page button's choice for a page's site; `nil` follows the Dark Pages setting.
    var rememberDarkPage: (URL?, Bool?) -> Void = { _, _ in }
    /// Keeps the answer to a site's location question.
    var rememberLocation: (URL?, Bool) -> Void = { _, _ in }
    /// The Dark Page button's choices in a private tab, by site. They end with the tab.
    @Published private var privateDarkPages: [String: Bool] = [:]
    /// A picture of the page being left. It covers the next dark page until Dark Reader has themed it,
    /// so the loading placeholder never shows, and a reload, dark or not, until the page is rebuilt.
    private var heldPage: UIView?
    private var heldPageAddress: URL?
    /// A reload shows the same page again, so it is held until the page is rebuilt and its pictures drawn.
    private var heldPageWaitsForPictures = false
    private var heldPageHeight = 0.0
    /// While the picture covers a committed page, the band keeps the colour and pinned bar of the page in it.
    private var heldPageKeepsBand = false
    /// The covered page's last colour report, applied when the picture lifts.
    private var heldPageColours: (top: UIColor?, bottom: [UIColor])?
    private var heldPageDeadline: Task<Void, Never>?
    weak var downloads: DownloadStore?
    var siteIcons = SiteIcons.shared
    /// The saved Kagi login token, if there is one; the store answers.
    var waitingForToken: () -> Bool = { false }
    var kagiToken: () -> String? = { nil }
    /// Whether this tab's window scene is currently in the background.
    var isSceneBackgrounded: () -> Bool = { false }
    /// Whether this tab is currently shown in a pane of its window.
    var isDisplayedInWindow: () -> Bool = { true }
    var canShowReports: () -> Bool = { false }
    var focusedReportNote: String?
    private var hasReportMarkers = false
    // Parked pages keep their live document like hidden tabs. Only recovery
    // may distinguish them from locked pages, and it must wait for display.
    enum PageAccess { case available, parked, locked }
    var pageAccess: () -> PageAccess = { .available }
    func isPrivateLocked() -> Bool { pageAccess() != .available }
    /// Whether the reader has turned blocking off for the site at an address; the store answers.
    var isExcepted: (URL) -> Bool = { _ in false }
    /// The built-in rule list, and the maintained filter lists that block beside it.
    private var ruleList: WKContentRuleList?
    private var filters: [WKContentRuleList] = []
    private var filtersOn = true
    /// The page on screen. WebKit's URL can already name a provisional destination while this one is visible.
    @Published private var displayedPage: URL? {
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
    private var reconstruction: WKNavigation?
    private var currentNavigation: WKNavigation?
    /// The page that heard a location answer its site's settings don't hold, until that page is replaced.
    private var unsavedLocationPage: WKNavigation?
    private let retired = NSHashTable<WKNavigation>.weakObjects()
    private var coverTimeout: Task<Void, Never>?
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
    private var finished = false
    private var hasRenderedDocument = false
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
    private let clock: any Clock<Duration>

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
        darkPages = DarkPages(configuration: configuration, network: stylesheetConfiguration, authorize: stylesheetPolicy)
        let webView = TabWebView(frame: .zero, configuration: configuration)
        darkPages?.onThemed = { [weak self, weak webView] pictured in
            // Only a picture on screen covers a committed document; an earlier report is the outgoing page's.
            guard let self, webView === loadedWebView, let held = heldPage, held.superview != nil,
                  pictured || !heldPageWaitsForPictures else { return }
            guard heldPageKeepsBand else { return releaseHeldPage() }
            // The rebuilt page decides whether it pins a bar under the band, and reports its colour, before it shows.
            Task { [weak self] in
                guard let self else { return }
                if let pins = await pinnedBars(), heldPage === held { (pinsItsTop, pinsItsBottom, topBar) = pins }
                if heldPage === held { releaseHeldPage() }
            }
        }
        darkPages?.heldHeight = { [weak self, weak webView] in
            guard let self, webView === loadedWebView, heldPage?.superview != nil, heldPageWaitsForPictures else { return nil }
            return heldPageHeight
        }
        darkPages?.onEdges = { [weak self, weak webView] top, bottom in
            guard let self, let webView, webView === loadedWebView else { return }
            func colours(_ rgb: [Double]) -> [UIColor] {
                stride(from: 0, to: rgb.count, by: 3).map {
                    UIColor(red: rgb[$0] / 255, green: rgb[$0 + 1] / 255, blue: rgb[$0 + 2] / 255, alpha: 1)
                }
            }
            // An empty page reports before its scripts fill it in; the band shows what it reports once it shows.
            guard !heldPageKeepsBand else { return heldPageColours = (colours(top).first, colours(bottom)) }
            showEdges(top: colours(top).first, bottom: colours(bottom), in: webView)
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
                self.refreshPopUpBanner()
                self.refreshReaderAppearance()
                if let view = self.loadedWebView, self.cookieAnswers != nil, !self.answersCookies {
                    self.cookieAnswers = nil
                    self.installScripts(in: view, dark: self.darkPages?.installed ?? false)
                }
            }
        webView.registerForTraitChanges([UITraitUserInterfaceStyle.self]) { [weak self] (_: WKWebView, _: UITraitCollection) in
            Task { @MainActor in self?.applyDarkPagesSetting(ifChanged: true) }
        }
        webView.registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) {
            [weak self] (_: WKWebView, _: UITraitCollection) in self?.refreshReaderAppearance()
        }
        installedScripts = nil
        if url != nil { startCoverDeadline() }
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
        coverTimeout?.cancel()
        processRiskGrace?.cancel()
        scriptPreparation?.cancel()
        webProcessWarmup?.cancel()
        observations.forEach { $0.invalidate() }
    }

    func restoreScroll(_ top: Double) { launchScroll = top }

    func clearLaunchPicture() {
        launchScroll = 0
        if launchPicture != nil { launchPicture = nil }
    }

    func showAtLaunch(_ picture: UIImage, scrolledTo top: Double) {
        guard !hasDrawn, !isPrivate, previewsEnabled else { return }
        launchPicture = picture
        restoreScroll(top)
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
        coverTimeout?.cancel()
        coverTimeout = nil
        releaseHeldPage()
    }

    // ponytail: the picture is taken when the next page starts loading, so a scroll during that load is not in it.
    private func holdPage(of webView: WKWebView) {
        releaseHeldPage()
        guard hasRenderedDocument, failedNavigation == nil, webView.window != nil else { return }
        heldPage = webView.snapshotView(afterScreenUpdates: false)
        heldPageHeight = webView.scrollView.contentSize.height / max(webView.scrollView.zoomScale, 0.01)
        heldPageAddress = displayedPage
    }

    /// The picture covers a dark page until it is themed, and a reload of any page until it is rebuilt.
    /// Native time bounds the hold: a page that never finishes theming shows after 300 ms, and a
    /// reloaded page still building or drawing its pictures after 1 s.
    private func showHeldPage(over webView: WKWebView) {
        guard let picture = heldPage else { return }
        heldPageWaitsForPictures = heldPageAddress == displayedPage
        guard lastDarkPreference || heldPageWaitsForPictures, let host = webView.superview else { return releaseHeldPage() }
        picture.frame = webView.frame
        picture.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        // Touches stop at the picture: a tap must never land on a page the person cannot see yet.
        picture.isUserInteractionEnabled = true
        picture.accessibilityElementsHidden = true
        host.insertSubview(picture, aboveSubview: webView)
        let limit = heldPageWaitsForPictures ? 1000 : 300
        heldPageDeadline = Task { [weak self, clock] in
            do { try await clock.sleep(for: .milliseconds(limit)) } catch { return }
            guard !Task.isCancelled else { return }
            self?.releaseHeldPage()
        }
    }

    private func showEdges(top: UIColor?, bottom: [UIColor], in webView: WKWebView?) {
        edgeColour = top
        let middle = bottom.isEmpty ? nil : bottom[bottom.count / 2]
        if floorColour != middle { floorColour = middle }
        (webView as? TabWebView)?.floor.colours = bottom
        webView?.underPageBackgroundColor = top
    }

    private func releaseHeldPage() {
        if heldPageKeepsBand {
            heldPageKeepsBand = false
            // A page that never reported its colour shows the plain band, as it would without the picture.
            showEdges(top: heldPageColours?.top, bottom: heldPageColours?.bottom ?? [], in: loadedWebView)
            heldPageColours = nil
            notePinnedTop()
        }
        heldPageDeadline?.cancel()
        heldPageDeadline = nil
        heldPage?.removeFromSuperview()
        heldPage = nil
        heldPageAddress = nil
        heldPageWaitsForPictures = false
    }

    /// Pass `started` when the page process reports a navigation it began, which Xenon has already allowed.
    /// `picked` is where the person asked to go, and nil for a load the page started.
    private func track(_ navigation: WKNavigation?, restoring: Bool = false, started: Bool = false, picked: URL? = nil) {
        guard navigation !== currentNavigation else { return }
        if currentNavigation != nil {
            retireNavigation()
            clearLaunchPicture()
        }
        currentNavigation = navigation
        pickedAddress = picked
        pendingPopUpRecovery = nil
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
        startCoverDeadline()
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
        coverTimeout?.cancel()
        coverTimeout = nil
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
        if isPrivate && isReader { refreshReaderAppearance() }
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
        } else if !hasDrawn, url != nil, loadedWebView != nil, failedNavigation == nil {
            startCoverDeadline()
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

    /// Native time advances even when the page's event loop never replies. Do not join the
    /// WebKit operation on cancellation. Both the deadline and the reply belong to one load.
    private func startCoverDeadline() {
        guard !hasDrawn, coverTimeout == nil, !isSceneBackgrounded() else { return }
        coverTimeout = Task { [weak self, clock] in
            do { try await clock.sleep(for: .seconds(3)) } catch { return }
            guard !Task.isCancelled, let self, !hasDrawn, !isSceneBackgrounded() else { return }
            if committed {
                revealPage()
            } else if pendingLoad == nil, currentNavigation != nil, loadedWebView?.isLoading == true {
                revealPage(preservingLaunchScroll: true)
            } else {
                interruptFirstLoad("The page took too long to open.")
            }
        }
    }

    private func interruptFirstLoad(_ message: String) {
        // A retry stopped over the page it covers leaves that page on screen.
        guard !hasDrawn || !hasRenderedDocument else { return restoreTitle() }
        recovering = reconstruction != nil || pendingLoad?.countsAsVisit == false
        heldForRules = pendingLoad != nil && privacySettings == nil
        pendingLoad = nil
        retireNavigation()
        showNavigationFailure(NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut,
                                      userInfo: [NSLocalizedDescriptionKey: message]), destination: url, provisional: true)
    }

    @discardableResult
    private func restorePosition() -> Bool {
        guard launchScroll > 0, let scroll = loadedWebView?.scrollView else { return false }
        let most = max(0, scroll.contentSize.height - scroll.bounds.height)
        guard most > 0 else { return false }
        scroll.contentOffset.y = min(launchScroll, most) - scroll.contentInset.top
        return true
    }

    private func revealPage(preservingLaunchScroll: Bool = false) {
        coverTimeout?.cancel()
        coverTimeout = nil
        guard !hasDrawn else { return }
        if !preservingLaunchScroll, failedNavigation == nil { restorePosition() }
        hasDrawn = true
        if preservingLaunchScroll {
            if launchPicture != nil { launchPicture = nil }
        } else {
            clearLaunchPicture()
        }
        if failedNavigation == nil, loadedWebView?.isLoading == false { capturePagePreview() }
        #if XENON_DEV
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            await self?.recordPostUncoverSnapshot()
        }
        #endif
    }

    private func uncoverFirstPage(in webView: WKWebView) {
        guard !hasDrawn || launchScroll > 0 else { return }
        // A fresh tab has no previous page to protect. Let WebKit present incremental content
        // from commit, even when a deferred script holds DOMContentLoaded. Only restoration
        // needs to wait for WebKit to lay out the page and reset its scroll position.
        if reconstruction == nil, launchPicture == nil, launchScroll == 0 {
            revealPage()
            return
        }
        let document = documents
        let navigation = currentNavigation
        webView.callAsyncJavaScript("""
            return await new Promise(done => {
              const drawn = () => requestAnimationFrame(() => requestAnimationFrame(() => done(true)));
              document.readyState === "loading" ? addEventListener("DOMContentLoaded", drawn, { once: true }) : drawn();
            });
            """, arguments: [:], in: nil, in: .defaultClient) { [weak self, weak webView] _ in
            guard let self, let webView, !hasDrawn || launchScroll > 0, documents == document,
                  currentNavigation === navigation, loadedWebView === webView else { return }
            if !hasDrawn {
                revealPage()
            } else if failedNavigation == nil, restorePosition() || finished {
                // A drawn frame follows WebKit's return to the top for the new page, so this position holds.
                // A page too short for it keeps it owed until the load finishes.
                launchScroll = 0
            }
        }
    }

    #if XENON_DEV
    private func recordPostUncoverSnapshot() async {
        guard let webView = loadedWebView else { return }
        guard !isPrivate, url?.host?.lowercased().contains("xenonbrowser.com") == true else { return }
        let dom = await diagDOMSnapshot()
        DiagnosticLog.record("tab[\(shortID)] postUncover+500ms url=\(DiagnosticLog.redacted(webView.url, isPrivate: isPrivate)) isLoading=\(webView.isLoading) win=\(webView.window != nil) frame=\(NSCoder.string(for: webView.frame)) theme=\(DiagnosticLog.colorDesc(webView.themeColor)) under=\(DiagnosticLog.colorDesc(webView.underPageBackgroundColor)) dom=\(dom)")
    }

    private func diagDOMSnapshot() async -> String {
        guard let webView = loadedWebView else { return "no web view" }
        let script = """
        (() => {
          const b = document.body;
          const r = b ? b.getBoundingClientRect() : null;
          return JSON.stringify({
            ready: document.readyState,
            href: location.href,
            title: document.title,
            hasCl: document.querySelector('.cl-single, .cl-feed') !== null,
            bodyLen: b ? b.innerHTML.length : -1,
            sheets: document.styleSheets.length,
            fonts: document.fonts ? [...document.fonts].map(f => f.family + ':' + f.status) : [],
            bg: b ? getComputedStyle(b).backgroundColor : 'no-body',
            rect: r ? [Math.round(r.width), Math.round(r.height)] : null,
            vp: [innerWidth, innerHeight]
          });
        })()
        """
        do {
            let value = try await webView.evaluateJavaScript(script, contentWorld: .defaultClient)
            return (value as? String) ?? "non-string:\(String(describing: value))"
        } catch {
            return "JS_ERR:\(error)"
        }
    }
    #endif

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
        if !routed, requestProfile?(url, false) == true { return }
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
        clearLaunchPicture()
        followsTap = false
        cleanedLoads = [url]
        clearPagePreview()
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
        startCoverDeadline()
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
            if isPrivate, pendingLoad.url.host?.lowercased() == "kagi.com", waitingForToken() { return }
            url = isPrivate ? Kagi.signedIn(pendingLoad.url, token: kagiToken()) : pendingLoad.url
        }
        self.pendingLoad = nil
        webProcessWarmup?.cancel()
        webProcessWarmup = nil
        traceNavigation("load", in: webView)
        let navigation = webView.load(URLRequest(url: url))
        track(navigation, restoring: !pendingLoad.countsAsVisit, picked: pickedAddress)
    }

    private static func publicURL(_ url: URL) -> URL {
        Kagi.withoutToken(ReleaseNotes.publicURL(for: url))
    }

    private static func bundledChangelogURL(for url: URL) -> URL? {
        guard let directory = FeedbackConfiguration.changelog(preview: FeedbackConfiguration.shared.preview) else { return nil }
        return ReleaseNotes.bundledURL(for: url, in: directory)
    }

    /// Personalize only the main document of the installed, bundled release.
    /// Recheck in the isolated world too: WebKit can navigate before execution.
    func updateReportedNotes() {
        guard !isPrivate, let view = loadedWebView, let raw = view.url,
              raw.scheme == ReleaseNotes.bundledScheme,
              Self.publicURL(raw) == ReleaseNotes.page(BrowserStore.version),
              let reports = FeedbackConfiguration.shared.reports, let build = reports.installed?.build else { return }
        let notes = canShowReports() && !isSceneBackgrounded() ? reports.reportedNotes : []
        guard hasReportMarkers || !notes.isEmpty else { return }
        hasReportMarkers = true
        clearPagePreview()
        let focus = focusedReportNote ?? ""
        if !notes.isEmpty { focusedReportNote = nil }
        view.callAsyncJavaScript("""
            if (location.href !== expected || window !== top) return;
            const article = document.querySelector('article.cl-single');
            if (article?.dataset.installed !== build) return;
            const clear = () => article.querySelectorAll('.cl-reported').forEach(badge => badge.remove());
            clear();
            let target;
            for (const row of article.querySelectorAll('.cl-list > li[id]')) {
              if (!notes.includes(row.id)) continue;
              const badge = document.createElement('span');
              badge.className = 'cl-location cl-reported';
              badge.textContent = 'You reported this';
              row.prepend(badge);
              if (row.id === focus) target = row;
            }
            if (target) target.scrollIntoView({block: 'center', behavior: 'instant'});
            window.addEventListener('pagehide', clear, {once: true});
            """, arguments: ["expected": raw.absoluteString, "notes": Array(notes), "focus": focus,
                             "build": "\(build.channel.rawValue):\(build.version):\(build.number)"],
             in: nil, in: .defaultClient, completionHandler: nil)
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

    var previewsEnabled: Bool { defaults.object(forKey: Self.previewSettingKey) as? Bool != false }
    var cachedPreview: UIImage? { canKeepPage && previewsEnabled ? pagePreview : nil }

    /// Keep a small image of the page as its pane shows it with this tab, in memory only. `shown` gets that
    /// image at full size for the launch picture. Presentation never depends on delivery.
    func capturePagePreview(shown: (@MainActor (UIImage?) -> Void)? = nil) {
        guard canKeepPage, let webView = loadedWebView else {
            shown?(nil)
            return
        }
        // The page hangs below its pane's status band, which shows the page's colour.
        let band = webView.frame.minY
        let pane = webView.bounds.inset(by: UIEdgeInsets(top: -band, left: 0, bottom: 0, right: 0))
        // A whole page screenshot holds the page taller than its pane for a moment. Keep the last preview.
        guard previewsEnabled, (webView.superview as? BrowserWebView.PageHost)?.isPageCovered != true,
              let rawURL = webView.url, Self.publicURL(rawURL) == self.url, webView.window != nil,
              shown != nil || !webView.isLoading, pane.width > 1, pane.height > 1 else {
            shown?(nil)
            return
        }
        let expectedURL = Self.publicURL(rawURL)
        let configuration = WKSnapshotConfiguration()
        configuration.rect = pane
        let scale = max(1, webView.traitCollection.displayScale)
        let small = min(540 / scale, pane.width)
        configuration.snapshotWidth = shown == nil ? NSNumber(value: Double(small)) : nil
        configuration.afterScreenUpdates = false
        let request = UUID()
        previewRequest = request
        // The picture holds what a scrolled page draws above the web view. Below a bar of the page's own the
        // screen never shows that: the band there is this colour.
        let backdrop = bandColour
        let covered = (webView.superview as? BrowserWebView.PageHost)?.band ?? (pinsItsTop ? band : 0)
        let card = CGSize(width: small, height: small * pane.height / pane.width)
        let fullSize = shown != nil
        webView.takeSnapshot(with: configuration) { [weak self, weak webView] snapshot, _ in
            guard let snapshot else { return }
            Task { @MainActor in
                let (image, thumbnail) = await Task.detached(priority: .utility) {
                    let image = snapshot.over(backdrop, band: covered * snapshot.size.width / pane.width)
                    return (image, fullSize ? image.preparingThumbnail(of: card) ?? image : image)
                }.value
                guard let self, let webView, self.loadedWebView === webView, self.previewRequest == request,
                      self.url == expectedURL, self.canKeepPage, self.previewsEnabled else { return }
                self.previewRequest = nil
                self.pagePreview = thumbnail
                shown?(image)
            }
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

    func clearPagePreview() {
        previewGeneration += 1
        previewRequest = nil
        pagePreview = nil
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
        if new.popUpBanners != old.popUpBanners { refreshPopUpBanner() }
        let desktopChanged = new.desktop != old.desktop
        if desktopChanged { desktopRequest = nil }
        // WebKit holds a page to the answer it was given, so only a new document follows a changed one.
        // An answer just saved from the page's own question is the one the page has.
        let heardAnother = old.location != nil || unsavedLocationPage.map { $0 === currentNavigation } == true
        let locationChanged = !isPrivate && new.location != old.location && heardAnother
        if desktopChanged || locationChanged, let currentNavigation {
            reload(.page(navigation: currentNavigation, url: url))
        }
        if new.zoom != old.zoom { applyZoom() }
        if new.darkPage != old.darkPage {
            applyDarkPagesSetting()
        }
    }

    /// The language pages are translated into: the stored choice, or the device's own.
    nonisolated static func translationTarget(_ stored: String) -> Locale.Language {
        stored.isEmpty ? Locale.current.language : Locale.Language(identifier: stored)
    }

    private func desktopSite(for page: URL?) -> Bool { desktopRequest ?? (siteSettings(page).desktop == true) }

    func toggleDesktopSite() {
        desktopRequest = !isDesktopSite
        reload()
    }

    func findOnPage() {
        loadedWebView?.findInteraction?.presentFindNavigator(showingReplace: false)
    }

    func toggleTranslation() {
        guard !changingReader else { return }
        if translation.request == nil {
            translation = .translating(UUID())
        } else {
            translation = .original
            restoreOriginalText()
        }
    }

    func dismissTranslationNotice() {
        switch translation {
        case .translated(let request, _): translation = .translated(request, showsNotice: false)
        case .failed: translation = .original
        default: break
        }
    }

    private func restoreOriginalText() {
        let document = documents
        translationCleanup = Task { [weak self] in
            guard let self, documents == document else { return }
            _ = await run(PageTools.endTranslation)
        }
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

    func articleText() async -> String? {
        let revision = documents
        let result = await run(PageTools.articleText) as? String
        guard revision == documents, !isPrivateLocked(), isDisplayedInWindow() else { return nil }
        return result
    }

    var usesAutomaticReader: Bool {
        guard let host = DomainName.normalize(url?.host) else { return false }
        return isPrivate ? privateReaderSites.contains(host) : siteSettings(url).reader == true
    }

    func setPrivateReader(_ enabled: Bool) {
        guard isPrivate, let host = DomainName.normalize(url?.host) else { return }
        if enabled { privateReaderSites.insert(host) } else { privateReaderSites.remove(host) }
    }

    var readerInsets = UIEdgeInsets.zero {
        didSet { if readerInsets != oldValue { refreshReaderAppearance() } }
    }

    private func readerAppearance(in view: WKWebView) -> [String: Any] {
        var values = ReaderAppearance.preferences(defaults, traits: view.traitCollection, family: readerFamily)
        let zoom = max(0.1, effectiveZoom)
        values["left"] = readerInsets.left / zoom
        values["right"] = readerInsets.right / zoom
        values["topInset"] = readerInsets.top / zoom
        return values
    }

    private func resetReaderFont() {
        fontLookup?.cancel()
        fontLookup = nil
        fontChanges = nil
        requestedFamily = nil
        if readerFamily != nil { readerFamily = nil }
    }

    private func refreshReaderAppearance() {
        guard isReader, !isPrivateLocked(), let view = loadedWebView else { return }
        let family = ReaderAppearance.installedFamily(in: defaults)
        if family != requestedFamily {
            resetReaderFont()
            if let family {
                requestedFamily = family
                fontChanges = NotificationCenter.default.publisher(
                    for: Notification.Name(kCTFontManagerRegisteredFontsChangedNotification as String))
                    .receive(on: DispatchQueue.main)
                    .sink { [weak self] _ in
                        self?.resetReaderFont()
                        self?.refreshReaderAppearance()
                    }
                // Show the article immediately. Never join a font lookup on the presentation path.
                fontLookup = Task { [weak self] in
                    guard await InstalledFontPicker.available(family), !Task.isCancelled,
                          let self, isReader, !isPrivateLocked() else { return }
                    readerFamily = family
                    refreshReaderAppearance()
                }
            }
        }
        view.callAsyncJavaScript("globalThis.__xenonReader?.apply(appearance)",
                                 arguments: ["appearance": readerAppearance(in: view)],
                                 in: nil, in: .defaultClient, completionHandler: nil)
    }

    func toggleReader(automatically: Bool = false, haptics: BrowserHaptics? = nil) {
        guard !changingReader, let view = loadedWebView else { return }
        if automatically {
            guard !isReader, !manuallyChangedReader, usesAutomaticReader, !isPrivateLocked() else { return }
        } else {
            manuallyChangedReader = true
        }
        readerUnavailable = false
        let document = documents
        let address = view.url?.absoluteString ?? ""
        let wasReading = isReader
        let resumesTranslation = translation.request != nil
        // Reader copies the page’s own words. Restart translation on the resulting page body.
        if resumesTranslation { toggleTranslation() }
        changingReader = true
        Task {
            await translationCleanup?.value
            guard document == documents else { return }
            let reads = try? await view.callAsyncJavaScript(
                "return " + PageTools.reader,
                arguments: ["automatic": automatically, "address": address,
                            "appearance": readerAppearance(in: view)],
                contentWorld: .defaultClient) as? Bool
            guard document == documents else { return }
            changingReader = false
            if let reads { isReader = reads }
            readerUnavailable = !automatically && (reads == nil || (!wasReading && !isReader))
            if isReader != wasReading, !isPrivateLocked(), isDisplayedInWindow() { haptics?.play(.tap) }
            if resumesTranslation && translation.request == nil { toggleTranslation() }
        }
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
        guard let host = DomainName.normalize(page?.host) else { return }
        if isPrivate {
            privateDarkPages[host] = choice
            applyDarkPagesSetting()
        } else {
            rememberDarkPage(page, choice)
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
        let reader = readerEngine == nil ? Self.readerSource : nil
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
        page.map(isExcepted) != true
    }

    private func stageTheme(_ wanted: Bool, in view: WKWebView) {
        guard view === loadedWebView, darkPages?.installed != wanted else { return }
        installScripts(in: view, dark: wanted)
    }

    private var answersCookies: Bool { defaults.bool(forKey: Self.cookiePopupsKey) }

    func translate(with session: TranslationSession, request: UUID) async {
        await translate(request: request) { texts, stillCurrent in
            var answers: [[String]] = []
            for try await answer in session.translate(batch: texts.map({
                TranslationSession.Request(sourceText: $0[1], clientIdentifier: $0[0])
            })) {
                guard stillCurrent() else { break }
                answers.append([answer.clientIdentifier ?? "", answer.targetText])
            }
            return answers
        }
    }

    #if DEBUG && targetEnvironment(simulator)
    /// The system translator refuses to run in Simulator. UI tests set this to mark each text instead.
    nonisolated static let simulatedTranslationKey = "xenon.translation.simulated"

    func simulateTranslation(request: UUID) async {
        await translate(request: request) { texts, _ in texts.map { [$0[0], "Traduit : " + $0[1]] } }
    }
    #endif

    /// Shows the page's text translated, a batch at a time, and goes on to what the page adds, until cancelled.
    /// `answers` turns `[id, text]` pairs into translated pairs and may stop early once `stillCurrent` is false.
    private func translate(request: UUID,
                           answers: ([[String]], @MainActor () -> Bool) async throws -> [[String]]) async {
        guard let webView = loadedWebView else { return }
        let document = documents
        func stillCurrent() -> Bool {
            translation.request == request && documents == document && !Task.isCancelled
        }
        await translationCleanup?.value
        do {
            while stillCurrent() {
                let texts = await run(PageTools.textsToTranslate) as? [[String]] ?? []
                guard stillCurrent() else { return }
                if texts.isEmpty {
                    if case .translating = translation { throw TranslationError.nothingToTranslate }
                    try await Task.sleep(for: .seconds(1))
                    continue
                }
                let translated = try await answers(texts, stillCurrent)
                guard stillCurrent() else { return }
                let applied = try await webView.callAsyncJavaScript(
                    "return " + PageTools.putTranslations, arguments: ["answers": translated], contentWorld: .defaultClient) as? Int
                guard stillCurrent() else { return }
                // The page may have replaced every text meanwhile. The next batch takes its new ones.
                if applied ?? 0 > 0, case .translating = translation { translation = .translated(request, showsNotice: true) }
            }
        } catch {
            guard stillCurrent() else { return }
            let cancelled = error is CancellationError || (error as? CocoaError)?.code == .userCancelled
            if #available(iOS 26.0, *), TranslationError.alreadyCancelled ~= error {
                translation = .original
            } else {
                translation = cancelled ? .original : .failed(request)
            }
            restoreOriginalText()
        }
    }

    // ponytail: the page is asked on load and at most five times a second while it scrolls, so a bar that
    // pins without a scroll goes unseen until the next one. A script that reports the change is the upgrade.
    /// Looks again at whether the page holds a bar at its top, and one at its bottom.
    func notePinnedTop() {
        // A page still under the picture is checked once it is rebuilt.
        guard !heldPageKeepsBand else { return }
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
                if let pins = await pinnedBars(), document == documents, !heldPageKeepsBand {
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
    private func run(_ script: String) async -> Any? {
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
        clearLaunchPicture()
        revealPage()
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
        holdPage(of: webView)
        // Only the page process reports a load it started.
        if !pageProcessReady { pageProcessReady = true }
        traceNavigation("started", in: webView)
        DiagnosticLog.record("tab[\(shortID)] didStartProvisional url=\(DiagnosticLog.redacted(webView.url, isPrivate: isPrivate))")
    }

    /// Captures a PNG snapshot of the current regular tab for feedback attachment.
    /// Private tabs and start pages return `nil`.
    func captureFeedbackSnapshot() async -> Data? {
        guard !isPrivate, canKeepPage, let url, let webView = loadedWebView else { return nil }
        let document = documents
        let generation = previewGeneration
        let pair = AsyncStream<UIImage>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let deadline = Task { [clock] in
            try? await clock.sleep(for: .seconds(3))
            pair.continuation.finish()
        }
        defer { deadline.cancel() }
        webView.takeSnapshot(with: nil) { image, _ in
            if let image { pair.continuation.yield(image) }
            pair.continuation.finish()
        }
        for await image in pair.stream {
            let data = await Task.detached { image.pngData() }.value
            guard documents == document, previewGeneration == generation, self.url == url, canKeepPage else { return nil }
            return data
        }
        return nil
    }

    func webView(_ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
        DiagnosticLog.record("tab[\(shortID)] didRedirect url=\(DiagnosticLog.redacted(webView.url, isPrivate: isPrivate))")
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        guard !committed, accepts(webView, navigation) else { return }
        let item = webView.backForwardList.currentItem
        if let response = pendingPopUpRecovery, response.navigation === navigation {
            // Older WebKit lacks a response navigation ID. Match the final destination too,
            // ignoring fragments, which aren't sent to the server.
            let matches = response.url.absoluteString.prefix { $0 != "#" } == webView.url?.absoluteString.prefix { $0 != "#" }
            allowsPopUpRecovery = matches && response.allowed && !inheritsPopUpRestrictions
            if let item {
                if allowsPopUpRecovery { recoverablePages.add(item) } else { recoverablePages.remove(item) }
            }
        } else {
            allowsPopUpRecovery = recoverablePages.contains(item)
        }
        pendingPopUpRecovery = nil
        committed = true
        // Until now this page could not ask. Any question came from the page it replaces.
        if unsavedLocationPage === navigation { unsavedLocationPage = nil }
        hasRenderedDocument = true
        traceNavigation("committed", in: webView)
        DiagnosticLog.record("tab[\(shortID)] didCommit url=\(DiagnosticLog.redacted(webView.url, isPrivate: isPrivate)) hasDrawn=\(hasDrawn)")
        clearPagePreview()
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
        isReader = false
        readerUnavailable = false
        changingReader = false
        manuallyChangedReader = false
        translation = .original
        translationCleanup?.cancel()
        translationCleanup = nil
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
        showHeldPage(over: webView)
        if heldPage?.superview != nil {
            heldPageKeepsBand = true
        } else {
            showEdges(top: nil, bottom: [], in: webView)
            pinsItsTop = false
            pinsItsBottom = false
        }
        uncoverFirstPage(in: webView)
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
        onNavigation?(self, url, resolvedTitle, countsAsVisit)
        // Wait for the committed document's end scripts, including Readability.
        if committed, displayedPage == url, usesAutomaticReader { toggleReader(automatically: true) }
        notePinnedTop()
        // WebKit can return the new page to the top after the load finishes, on its first drawn frame.
        if hasDrawn, launchScroll > 0 { uncoverFirstPage(in: webView) }
        if hasDrawn { capturePagePreview() }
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
        clearPagePreview()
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
        releaseHeldPage()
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
            onBackgroundLink?(url)
            return (.cancel, preferences)
        }
        // Only a fresh top-level GET tap may leave its store. WebKit retains
        // redirects, form submissions (including GET), history and subframes.
        if navigationAction.navigationType == .linkActivated, !navigationAction.shouldPerformDownload,
           navigationAction.targetFrame?.isMainFrame != false, navigationAction.request.httpMethod == "GET",
           navigationAction.request.httpBody == nil, navigationAction.request.httpBodyStream == nil,
           BrowserEntry.web(url), requestProfile?(cleanLink(url), navigationAction.targetFrame == nil) == true {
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
    private func linkDestination(for action: WKNavigationAction, url: URL) -> URL {
        guard action.targetFrame?.isMainFrame != false, !action.shouldPerformDownload,
              action.request.httpMethod == "GET",
              action.navigationType == .linkActivated || (action.navigationType == .other && !loadedFromForm)
        else { return url }
        let destination = cleanLink(url)
        return action.navigationType == .other && cleanedLoads.contains(destination) ? url : destination
    }

    /// Sends a followed link to another app when Open Links in Apps says so. One that stays may
    /// come back with the question to show over its page.
    private func route(_ url: URL) async -> (handed: Bool, prompt: LinkPrompt?) {
        switch linkVerdict(url) {
        case .stay:
            return (false, nil)
        case .ask(let prompt):
            return (false, prompt)
        case .open(let app):
            // A web link falls back to its page. Another app's link has nowhere else to go, so say none took it.
            guard await handLink(url, app) else {
                return (false, url.isHTTPOrHTTPS ? nil : .unopened(url, catalog: LinkApp.catalog))
            }
            if app == nil { onAppFound?(url) }
            return (true, nil)
        }
    }
}

extension BrowserTab {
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
                pendingPopUpRecovery = (navigation, final, PopUpObserver.allowsRecovery(from: navigationResponse.response))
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
}

extension BrowserTab: WKUIDelegate {
    func permission(in view: WKWebView, host: String) -> WKPermissionDecision {
        guard loadedWebView === view, isDisplayedInWindow(), !isPrivateLocked(), !isSceneBackgrounded(),
              !host.isEmpty else { return .deny }
        // Let WebKit own the origin-specific decision and changes to system consent. A private
        // tab's nonpersistent data store never consults or writes the regular permission store.
        return .prompt
    }

    func webView(_ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin,
                 initiatedBy frame: WKFrameInfo, type: WKMediaCaptureType) async -> WKPermissionDecision {
        permission(in: webView, host: origin.host)
    }

    @available(iOS 27.0, *)
    func webView(_ webView: WKWebView, requestGeolocationPermissionFor origin: WKSecurityOrigin,
                 initiatedBy frame: WKFrameInfo) async -> WKPermissionDecision {
        await locationPermission(in: webView, host: origin.host)
    }

    /// WebKit forgets the answer to its own prompt with the page, so Xenon asks for a regular tab and keeps the choice
    /// in the site's settings. A private tab leaves the question to WebKit, and neither reads nor writes that choice.
    func locationPermission(in view: WKWebView, host: String) async -> WKPermissionDecision {
        let decision = permission(in: view, host: host)
        guard decision == .prompt, !isPrivate else { return decision }
        unsavedLocationPage = currentNavigation
        // While another page loads, the one being left can still ask, and WebKit without
        // https://bugs.webkit.org/show_bug.cgi?id=306286 names the next page's site for it. Never answer that from a saved choice.
        guard committed else { return .prompt }
        let site = URL(string: "https://\(host)/")
        if let allowed = siteSettings(site).location { return allowed ? .grant : .deny }
        // WebKit can ask over a sheet that is already open. That answer lasts as long as the page.
        guard answer == nil, presenter(over: view) != nil else { return .prompt }
        let answer = await withCheckedContinuation { continuation in
            ask(view, title: "Allow “\(host)” to use your current location?",
                choices: [("Don’t Allow", .cancel, "deny"), ("Allow", .default, "allow")]) {
                continuation.resume(returning: $0?.first)
            }
        }
        // Leaving the page or locking it dismisses the question unanswered.
        guard let answer else { return .deny }
        unsavedLocationPage = nil
        rememberLocation(site, answer == "allow")
        return answer == "allow" && permission(in: view, host: host) == .prompt ? .grant : .deny
    }

    func endPageInteraction() {
        if isReader { resetReaderFont() }
        dismissPageOutput()
        if SpokenArticle.shared.tabID == id { SpokenArticle.shared.stop() }
        endDocumentPrompts()
        loadedWebView?.setCameraCaptureState(.none, completionHandler: nil)
        loadedWebView?.setMicrophoneCaptureState(.none, completionHandler: nil)
    }

    /// The document is going away or behind a lock, so nothing it asked for stays on offer.
    private func endDocumentPrompts() {
        clearPopUps()
        cancelPanel()
    }

    /// Dismisses the page's modal only. A tab moving to another window keeps its document and blocked pop-ups.
    func cancelPanel() {
        panel?.dismiss(animated: false)
        finishPanel(nil)
    }

    /// Dismisses the page's modal once its tab has left both panes. Panes swap tabs one at a time, so this looks after both.
    func cancelHiddenPanel() {
        guard panel != nil else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, !isDisplayedInWindow() else { return }
            cancelPanel()
        }
    }

    private func finishPanel(_ values: [String]?) {
        let completion = answer
        answer = nil
        panel = nil
        completion?(values)
    }

    /// An origin as a panel names it, without the port its scheme implies.
    private static func originTitle(_ scheme: String, _ host: String, _ port: Int) -> String {
        let implied = port == 0 || port == defaultPort(scheme)
        let name = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        return "\(scheme)://\(name)\(implied ? "" : ":\(port)")"
    }

    private static func defaultPort(_ scheme: String?) -> Int { scheme == "https" ? 443 : 80 }

    private static let passwordMethods = [NSURLAuthenticationMethodHTTPBasic, NSURLAuthenticationMethodHTTPDigest,
                                          NSURLAuthenticationMethodNTLM]

    /// Asks for the name and password a server wants before it sends the page. Only the page's own server may ask, so a
    /// picture or frame from another one cannot borrow the prompt. WebKit keeps the answer in memory with the tab's store.
    func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge,
                 completionHandler: @escaping @MainActor (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        guard Self.passwordMethods.contains(space.authenticationMethod), !space.isProxy(),
              let page = webView.url, page.scheme == space.protocol, page.host?.lowercased() == space.host.lowercased(),
              (page.port ?? Self.defaultPort(page.scheme)) == space.port else {
            return completionHandler(.performDefaultHandling, nil)
        }
        let refused = challenge.previousFailureCount > 0
        let scheme = page.scheme ?? "http"
        let message = [refused ? "The user name or password is incorrect." : nil,
                       scheme == "https" ? nil : "Your password will be sent without encryption."].compactMap(\.self)
        ask(webView, title: Self.originTitle(scheme, space.host, space.port),
            message: message.isEmpty ? nil : message.joined(separator: " "),
            choices: [("Cancel", .cancel, nil), ("Sign In", .default, "")],
            fields: [
                {
                    $0.placeholder = "User Name"
                    $0.accessibilityLabel = "User Name"
                    $0.text = refused ? challenge.proposedCredential?.user : nil
                    $0.textContentType = .username
                    $0.autocapitalizationType = .none
                    $0.autocorrectionType = .no
                },
                {
                    $0.placeholder = "Password"
                    $0.accessibilityLabel = "Password"
                    $0.textContentType = .password
                    $0.isSecureTextEntry = true
                }
            ]) { typed in
            if let typed {
                completionHandler(.useCredential, URLCredential(user: typed[0], password: typed[1], persistence: .forSession))
            } else {
                // The server's own page appears. Default handling would send a refused password again, without end.
                completionHandler(refused ? .useCredential : .performDefaultHandling, nil)
            }
        }
    }

    private func ask(_ view: WKWebView, frame: WKFrameInfo, message: String, cancel: Bool,
                     input: String? = nil, completion: @escaping (String?) -> Void) {
        let origin = frame.securityOrigin
        let title = origin.host.isEmpty ? "This page" : Self.originTitle(origin.protocol, origin.host, origin.port)
        ask(view, title: title, message: message, choices: (cancel ? [("Cancel", .cancel, nil)] : []) + [("OK", .default, "")],
            fields: input.map { text in [{ $0.text = text }] } ?? []) { completion($0?.first) }
    }

    /// The controller that can show a visible page's question now.
    private func presenter(over view: WKWebView) -> UIViewController? {
        guard loadedWebView === view, isDisplayedInWindow(), !isPrivateLocked(), !isSceneBackgrounded(),
              let presenter = view.window?.rootViewController, presenter.presentedViewController == nil else { return nil }
        return presenter
    }

    /// A sheet on its way out, such as the Library after it opened this page.
    private func closingSheet(over view: WKWebView) -> (any UIViewControllerTransitionCoordinator)? {
        guard let sheet = view.window?.rootViewController?.presentedViewController, sheet.isBeingDismissed else { return nil }
        return sheet.transitionCoordinator
    }

    /// Shows the panel now, or once a closing sheet has gone, unless the page's question ended meanwhile.
    private func show(_ alert: UIAlertController, over view: WKWebView) {
        if let presenter = presenter(over: view) {
            presenter.present(alert, animated: true)
        } else if let sheet = closingSheet(over: view) {
            sheet.animate(alongsideTransition: nil) { [weak self] _ in
                DispatchQueue.main.async {
                    guard let self, self.panel === alert else { return }
                    self.show(alert, over: view)
                }
            }
        } else {
            finishPanel(nil)
        }
    }

    /// Answers with the chosen action's value, or the text typed in each field. `nil` when it goes unanswered.
    private func ask(_ view: WKWebView, title: String, message: String? = nil,
                     choices: [(title: String, style: UIAlertAction.Style, answer: String?)],
                     fields: [(UITextField) -> Void] = [], completion: @escaping ([String]?) -> Void) {
        guard answer == nil else { completion(nil); return }
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        for field in fields { alert.addTextField(configurationHandler: field) }
        for choice in choices {
            alert.addAction(UIAlertAction(title: choice.title, style: choice.style) { [weak self, weak alert] _ in
                guard let self, let alert, panel === alert else { return }
                finishPanel(choice.answer.map { value in
                    fields.isEmpty ? [value] : (alert.textFields ?? []).map { $0.text ?? "" }
                })
            })
        }
        answer = completion
        panel = alert
        show(alert, over: view)
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor () -> Void) {
        ask(webView, frame: frame, message: message, cancel: false) { _ in completionHandler() }
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor (Bool) -> Void) {
        ask(webView, frame: frame, message: message, cancel: true) { completionHandler($0 != nil) }
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor (String?) -> Void) {
        ask(webView, frame: frame, message: prompt, cancel: true, input: defaultText ?? "", completion: completionHandler)
    }

    func webViewDidClose(_ webView: WKWebView) {
        guard webView === loadedWebView, let openerID else { return }
        onCloseWindow?(self, openerID)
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

    /// The controller retains its handler. Resolve the tab through the reporting view's weak delegate.
    @MainActor private final class PopUpObserver: NSObject, WKScriptMessageHandler {
        // Recovery loads a fresh tab without an opener. Every enforced CSP must allow
        // both opening a window and dropping the sandbox it would otherwise inherit.
        static func allowsRecovery(from response: URLResponse) -> Bool {
            guard let http = response as? HTTPURLResponse else { return false }
            guard let policies = http.value(forHTTPHeaderField: "Content-Security-Policy") else { return true }
            for policy in policies.lowercased().split(separator: ",") {
                for directive in policy.split(separator: ";") {
                    let tokens = directive.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r" || $0 == "\u{c}" })
                    guard tokens.first == "sandbox" else { continue }
                    guard tokens.contains("allow-popups"), tokens.contains("allow-popups-to-escape-sandbox") else { return false }
                    break // The first occurrence of a directive wins within a policy.
                }
            }
            return true
        }

        // A blocked open never reaches createWebViewWith. Observe WebKit's result, leaving its
        // WindowProxy, target resolution and user activation alone. A tapped noopener also returns null.
        static let script = WKUserScript(source: #"""
            (() => {
              const open = window.open;
              window.open = function(...args) {
                const active = navigator.userActivation.isActive;
                const result = Reflect.apply(open, this, args);
                if (result === null && !active && args[0]) {
                  try {
                    const target = String(args[1] ?? '').toLowerCase();
                    if (!['_self', '_parent', '_top'].includes(target)) {
                      const url = new URL(args[0], document.baseURI);
                      window.webkit.messageHandlers.xenonBlockedPopUp.postMessage(url.href);
                    }
                  } catch {}
                }
                return result;
              };
            })();
            """#, injectionTime: .atDocumentStart, forMainFrameOnly: true)

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            // A frame may have been denied by its sandbox. Even a direct message from it
            // must not offer to reopen the destination outside that sandbox.
            guard message.frameInfo.isMainFrame, let view = message.webView,
                  let tab = view.uiDelegate as? BrowserTab,
                  view === tab.loadedWebView, tab.committed, tab.allowsPopUpRecovery, !tab.isPrivateLocked(),
                  let address = message.body as? String, address.utf8.count <= 16_384,
                  let url = URL(string: address), BrowserEntry.web(url) else { return }
            let announce = tab.allowsPopUpBanners && !tab.showsConnection
            tab.blockedPopUps.record(url, announce: announce)
        }
    }

    @discardableResult
    func dismissPopUp(_ id: UUID) -> Bool {
        guard blockedPopUps.noticeID == id else { return false }
        blockedPopUps.noticeID = nil
        return true
    }

    func openPopUp(_ id: UUID, fromNotice: Bool = false) async -> Bool {
        guard let view = loadedWebView, isDisplayedInWindow(), !isPrivateLocked(), !isSceneBackgrounded() else { return false }
        if fromNotice {
            guard dismissPopUp(id) else { return false }
            if blockedPopUps.count > 1 {
                controls = .shown
                connectionPath = [.blockedPopUps]
                showsConnection = true
                return true
            }
        }
        guard let pending = blockedPopUps.recent.first(where: { $0.id == id }) else { return false }
        let destination = cleanLink(pending.url)
        let document = documents
        let source = view.url
        var prompt: LinkPrompt?
        if destination.host != source?.host {
            let result = await route(destination)
            if result.handed { return true }
            prompt = result.prompt
        }
        guard documents == document, committed, view === loadedWebView, view.url == source,
              isDisplayedInWindow(), !isPrivateLocked(), !isSceneBackgrounded(),
              // A lock that came and went while the app answered took the offer with it.
              blockedPopUps.recent.contains(where: { $0.id == id }),
              let child = onOpenWindow?(view.configuration, destination, prompt) else { return false }
        // Unlike a live WebKit window, this request was cancelled before a child existed.
        child.load(URLRequest(url: destination))
        return true
    }

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        guard navigationAction.targetFrame == nil, let url = navigationAction.request.url else { return nil }
        var prompt: LinkPrompt?
        let destination = linkDestination(for: navigationAction, url: url)
        if url.host != webView.url?.host, case .ask(let question) = linkVerdict(destination) { prompt = question }
        // WebKit carries an opener's sandbox into the auxiliary window across navigations.
        // A subframe can add restrictions we cannot establish from the main response.
        let mainFrame = (navigationAction.sourceFrame as WKFrameInfo?)?.isMainFrame == true
        let restricted = webView !== loadedWebView || !committed || !allowsPopUpRecovery || !mainFrame
        let child = onOpenWindow?(configuration, url, prompt)
        let tab = child?.uiDelegate as? BrowserTab
        tab?.inheritsPopUpRestrictions = restricted
        // Only a tapped link lets Back close the new tab and return here; window.open never does.
        if navigationAction.navigationType == .linkActivated { tab?.linkSourceID = id }
        return child
    }
}

@MainActor
private final class BundledChangelogSchemeHandler: NSObject, WKURLSchemeHandler {
    private let tabShortID: String
    private let isPrivate: Bool
    private var requests: [ObjectIdentifier: Task<Void, Never>] = [:]

    init(tabShortID: String, isPrivate: Bool) {
        self.tabShortID = tabShortID
        self.isPrivate = isPrivate
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        let id = ObjectIdentifier(urlSchemeTask)
        let url = urlSchemeTask.request.url
        requests[id] = Task {
            defer { requests[id] = nil }
            // The distributor lookup can stall. Never hold a local page waiting for it.
            let feedback = FeedbackConfiguration.shared
            let preview = feedback.preview
            let isTestFlight = feedback.reports?.installed.map { $0.build.channel == .testflight } ?? BrowserApplication.profile.isTestFlight
            let resource = await Task.detached { () -> ReleaseNotes.BundledResource? in
                guard let url, let directory = FeedbackConfiguration.changelog(preview: preview) else { return nil }
                return ReleaseNotes.bundledResource(for: url, in: directory, isTestFlight: isTestFlight)
            }.value
            guard !Task.isCancelled else { return }
            respond(to: urlSchemeTask, with: resource)
        }
    }

    private func respond(to urlSchemeTask: any WKURLSchemeTask, with resource: ReleaseNotes.BundledResource?) {
        guard let url = urlSchemeTask.request.url, let resource,
              let response = HTTPURLResponse(
                  url: url,
                  statusCode: 200,
                  httpVersion: "HTTP/1.1",
                  headerFields: [
                      "Content-Type": resource.mimeType,
                      "Content-Length": "\(resource.data.count)",
                      "Access-Control-Allow-Origin": "*",
                      "Referrer-Policy": "no-referrer",
                      "Content-Security-Policy": "script-src 'self'; frame-src 'none'; object-src 'none'; base-uri 'none'",
                  ]
              )
        else {
            DiagnosticLog.record("tab[\(tabShortID)] schemeHandler 404 url=\(DiagnosticLog.redacted(urlSchemeTask.request.url, isPrivate: isPrivate))")
            urlSchemeTask.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        DiagnosticLog.record("tab[\(tabShortID)] schemeHandler 200 url=\(DiagnosticLog.redacted(url, isPrivate: isPrivate)) mime=\(resource.mimeType) bytes=\(resource.data.count)")
        urlSchemeTask.didReceive(response)
        urlSchemeTask.didReceive(resource.data)
        urlSchemeTask.didFinish()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {
        requests.removeValue(forKey: ObjectIdentifier(urlSchemeTask))?.cancel()
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

private extension UIImage {
    /// The image drawn over `colour`, which shows wherever the image is clear and across its top `band`.
    func over(_ colour: UIColor, band: CGFloat) -> UIImage {
        let format = UIGraphicsImageRendererFormat.preferred()
        format.scale = scale
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            colour.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            draw(at: .zero)
            context.fill(CGRect(x: 0, y: 0, width: size.width, height: band))
        }
    }
}
