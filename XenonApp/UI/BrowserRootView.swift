import Combine
import FeedbackIntakeClient
import SwiftUI
import XenonCore

struct BrowserRootView: View {
    weak var windowScene: UIWindowScene?
    @Environment(\.horizontalSizeClass) private var horizontal
    @Environment(\.verticalSizeClass) private var vertical
    @Environment(BrowserStore.self) private var browser
    @Environment(\.browserAnimation) private var motion
    @FocusedValue(\.browserTab) private var focusedTab
    @State private var showsTabOverview = false
    /// Whether the tab overview has taken the screen from the page it opened over, whose controls are then gone.
    @State private var overviewCovers = false
    /// How often the tab overview has been asked for. One asked for while the last still fades out starts
    /// afresh: brought back as it left, it would stand over the page unseen and take every touch.
    @State private var overviewShowings = 0
    private struct WindowMetrics: Equatable {
        var window, workspace: CGSize
        var bottom: CGFloat
        var occlusions: [CGRect]
    }
    @State private var hasWindow = false
    @State private var sheet: BrowserSheet.Presentation?
    /// A report alert's tap: one report's details, or My Reports for a bundled alert.
    private enum ReportRequest: Equatable { case list, item(UUID), details(UUID) }
    @State private var pendingReport: ReportRequest?
    @State private var openedDownload: URL?
    @State private var showsDownload = false
    @Environment(\.browserTheme) private var regularTheme
    @Environment(\.privateBrowserTheme) private var privateTheme
    let settings: SettingsView.Presentation
    private var refreshReports: Bool {
        reportInbox != nil && scenePhase == .active && browser.tabManager.startPageReady &&
            browser.canShowReports
    }
    private var showsSettings: Bool { settings.isPresented }
    @State private var feedbackStore: XenonFeedbackStore?
    private var reportInbox: FeedbackReports? {
        if let feedbackStore { return feedbackStore.reports }
        return FeedbackConfiguration.shared.reports
    }

    // Reports travel with the composer so the sheet and notification routes use the same inbox.
    init(windowScene: UIWindowScene?, settings: SettingsView.Presentation = .init(),
         feedbackStore: XenonFeedbackStore? = nil) {
        self.windowScene = windowScene
        self.settings = settings
        _feedbackStore = State(initialValue: feedbackStore)
    }

    @State private var viewportSize = CGSize.zero
    @State private var keyboardElsewhere = false
    @State private var windowDivision: CGRect?
    /// Where a half-open hinge last counted as moved, in degrees.
    @State private var halfOpenAngle: Double?
    @State private var restsHalfOpen = false
    @State private var innerDisplay = false
    @AppStorage(BrowserWindow.foldsKey) private var deviceFolds = false
    /// The window's own size sorts its settings, and the display it is on its Browser Layout.
    @State private var windowLayout = ToolbarLayout.compact
    @State private var display = ToolbarLayout.compact
    @Environment(\.scenePhase) private var scenePhase
    private var layouts = LayoutPreferences()
    @AppStorage(ToolbarOptions.rightKey) private var buttonsOnRight = true
    @Environment(\.layoutDirection) private var direction
    @AppStorage(ToolbarOptions.bottomKey) private var buttonsAtBottom = false
    @AppStorage(ToolbarOptions.tabsOpenKey) private var tabsOpen = ToolbarOptions.tabsOpen[0]
    @AppStorage(ToolbarOptions.hideStatusBarKey) private var hidesStatusBar = false

    /// The status cluster, the cameras and anything else the system draws over the window, in its coordinates.
    @State private var occlusions: [CGRect] = []

    /// Minutes away after which Xenon comes back on a start page; 0 never does.
    static let startPageAfterKey = "xenon.features.startPageAfter"

    private var browserScene: some View {
        NavigationStack { workspace.statusClusterInCorner() }
        // A hardware keyboard's commands act on the tab in front, while no sheet or overview covers it.
        .focusedSceneValue(presentsOverPages ? nil : browser)
        .focusedSceneValue(\.browserTab, pagesCovered ? nil : browser.tabManager.activeTab)
        .onChange(of: browser.screenCommand) { _, command in
            // The overview answers for itself.
            guard command == .settings, !showsTabOverview, let tab = browser.tabManager.activeTab else { return }
            browser.screenCommand = nil
            openSettings(isPrivate: tab.isPrivate, tab: tab)
        }
        .onChange(of: focusedTab?.id) { _, _ in
            if let focusedTab { browser.tabManager.activatePane(focusedTab) }
        }
        .background {
            if scenePhase == .active, !pagesCovered, let tab = browser.tabManager.activeTab {
                PageActivity(tab: tab)
            }
        }
    }

    var body: some View {
        browserScene
        .fullScreenCover(isPresented: Bindable(browser).showsWalkthrough) {
            OnboardingWalkthrough(teachesFeedback: !browser.profile.feedbackTipSeen)
        }
        .environment(\.browserWindow, browserWindow)
        .environment(\.paneFold, settings.fold)
        .onChange(of: browserWindow, initial: true) { settings.window = browserWindow }
        .onChange(of: browserWindow.layout, initial: true) { browser.layout = browserWindow.layout }
        #if DEBUG && targetEnvironment(simulator)
        .task(id: browser.tabManager.startPageReady) {
            guard browser.tabManager.startPageReady, let route = settings.initialRoute else { return }
            settings.initialRoute = nil
            await launchSettingsScenario(route)
        }
        #endif
        .onChange(of: settings.action) { _, action in
            guard let action else { return }
            settings.action = nil
            handleSettingsAction(action)
        }
        .onChange(of: browser.handoffTab, initial: true) { _, id in
            guard let id else { return }
            browser.handoffTab = nil
            guard let tab = browser.tabManager.tabs.first(where: { $0.id == id }) else { return }
            browser.deferHighlights()
            revealPage()
            browser.tabManager.select(tab)
        }
        // A window-level decision also covers incoming links and an empty tab overview.
        .alert("Switch Profile?", isPresented: Binding {
            browser.profilePrompt != nil && browser.profilePrompt?.sourceID == nil
        } set: { if !$0, browser.profilePrompt?.sourceID == nil { browser.profilePrompt = nil } },
               presenting: browser.profilePrompt) { prompt in
            ProfilePromptActions(prompt: prompt)
            Button("Cancel", role: .cancel) {}
        } message: { prompt in
            Text("\(BrowserProfiles.host(prompt.url) ?? "New Tab") will open in \(prompt.target.name).")
        }
        .onChange(of: browser.pendingEntry, initial: true) { _, entry in
            guard let entry else { return }
            browser.pendingEntry = nil
            switch BrowserEntry.Route(url: entry.url) {
            case .report: pendingReport = .list
            case .reportItem(let id): pendingReport = .item(id)
            case .reportDetails(let id): pendingReport = .details(id)
            case nil, .new, .private, .search, .bookmarks, .favorites, .readingList, .downloads,
                 .favorite, .bookmark, .reading, .open:
                pendingReport = nil
                open(entry)
            }
        }
        // A library page asked for from outside waits for a report to close.
        .onChange(of: sheet?.feedback == nil ? browser.libraryDestination : nil, initial: true) { _, destination in
            guard let destination, let tab = browser.tabManager.selectedTab else { return }
            browser.libraryDestination = nil
            sheet = .init(destination: destination, tab: tab)
        }
        .onChange(of: scenePhase, initial: true) { was, phase in
            if was == .active, phase != .active { browser.tabManager.noteLeaving() }
            if phase == .background {
                feedbackStore?.flushEdits()
                if !browser.isBackgrounded { browser.noteBackgrounding() }
                dismissLockedSheet()
            } else if phase == .active {
                browser.returnToForeground()
                browser.activate()
            }
        }
        .onHinge { old, new, isHalfOpen in
            browser.noteHinge(from: old, to: new)
            guard isHalfOpen, let new else {
                halfOpenAngle = nil
                restsHalfOpen = false
                return
            }
            // A hinge at rest reports small changes too.
            if abs(new - (halfOpenAngle ?? .infinity)) >= 10 { halfOpenAngle = new }
        }
        .task(id: halfOpenAngle) {
            // iOS marks the fold active about half a second after the hinge stops, and keeps it until the Duo is flat.
            guard halfOpenAngle != nil, (try? await Task.sleep(for: .seconds(1))) != nil else { return }
            restsHalfOpen = halfOpenAngle != nil
        }
        .task(id: refreshReports ? pendingReport : nil) {
            guard refreshReports, let request = pendingReport, let reports = reportInbox else { return }
            // A running app already holds the archive. Reading it again would wait behind a refresh.
            if !reports.loaded { await reports.load() }
            guard !Task.isCancelled, pendingReport == request, refreshReports else { return }
            pendingReport = nil
            let id: UUID
            switch request {
            case .list:
                if !reports.items.isEmpty { showReports() }
                return
            case .item(let report), .details(let report): id = report
            }
            guard reports.items.contains(where: { $0.id == id && !$0.isMuted }) else { return }
            if case .item = request, reports.fix(for: id) != nil {
                browser.requestedReportFix = id
            } else {
                showReports(id)
            }
        }
        .onChange(of: browser.requestedReportFix) { _, id in
            guard let id else { return }
            browser.requestedReportFix = nil
            guard refreshReports, let reports = reportInbox, let note = reports.fix(for: id) else { return }
            reports.acknowledgeFixes()
            sheet = nil
            revealPage()
            browser.showReleaseNotes(focusing: note)
        }
        .onChange(of: browser.stillHappeningReport) { _, report in
            guard let report else { return }
            browser.stillHappeningReport = nil
            guard refreshReports else { return }
            // Settings is also reachable from an empty tab overview, which stays.
            dismissCovers()
            var next = BrowserSheet.Presentation(destination: .feedback, tab: nil, feedback: .stillHappening(report))
            // My Reports can also open from a report’s confirmation. Start over in the sheet that is up.
            if let sheet { next.id = sheet.id }
            sheet = next
        }
        .onChange(of: refreshReports ? reportInbox?.reportedNotes : nil) { _, _ in
            for tab in browser.tabManager.tabs where tab.url == ReleaseNotes.page(BrowserStore.version) {
                tab.updateReportedNotes()
            }
        }
        .task(id: refreshReports) {
            if refreshReports { await reportInbox?.refresh() }
        }
        #if XENON_FEATURE_REPORT_SYNC
        .task(id: refreshReports && reportInbox?.needsReportRetry == true) {
            guard refreshReports, let reports = reportInbox else { return }
            var delay = 2
            while reports.needsReportRetry {
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                guard !Task.isCancelled, refreshReports, reports.needsReportRetry else { return }
                if !reports.syncingFeedback { _ = await reports.requestReportSync()?.value }
                delay = min(delay * 2, 60)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: FeedbackReports.accountChanged)
            .merge(with: NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification))) { _ in
            if refreshReports { reportInbox?.requestReportSync() }
        }
        #endif
        .task(id: scenePhase) {
            if scenePhase == .active {
                await browser.profile.defaultBrowser.returnedToApp()
            }
        }
        .background {
            Color.clear
                .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
                    viewportSize = size
                    windowLayout = ToolbarLayout(window: size)
                    display = ToolbarLayout(screen: windowScene?.screen.coordinateSpace.bounds.size, window: size, last: display)
                }
                .ignoresSafeArea()
        }
    }

    private var browserWindow: BrowserWindow {
        BrowserWindow(size: viewportSize, folds: innerDisplay || deviceFolds,
                      usesBottomSheet: horizontal == .compact && vertical == .regular, display: display, division: windowDivision)
    }

    private var style: BrowserStyle { layouts.style(on: display) }

    #if DEBUG && targetEnvironment(simulator)
    private func launchSettingsScenario(_ route: String) async {
        guard browser.canShowReports, !browser.retired else { return }
        let noTabs = UserDefaults.standard.bool(forKey: "xenon.test.noTabs")
        if noTabs {
            browser.tabManager.close(Set(browser.tabManager.tabs.map(\.id)), includingPinned: true)
        }
        // Open the page first. A report can wait there for its Report Notifications switch.
        if let page = SettingsPage(rawValue: route) {
            openSettings(isPrivate: false, tab: browser.tabManager.selectedTab, page: page)
        }
        if let data = UserDefaults.standard.data(forKey: "xenon.test.reports") {
            // Never send test data to an ordinary intake or manufacture a verified receipt.
            guard FeedbackConfiguration.shared.preview, let reports = reportInbox else { return }
            // An alert an earlier test left names a report this launch does not have, so tapping it opens nothing.
            UNUserNotificationCenter.current().removeAllDeliveredNotifications()
            let feedbackStore = feedbackStore ?? FeedbackConfiguration.shared.composer()
            await reports.load()
            // iOS asks for permission once, from the switch itself.
            if route == "myReports", await !FeedbackConfiguration.permission() {
                openSettings(isPrivate: false, tab: browser.tabManager.selectedTab, page: .reportNotifications)
            }
            // Its prompt sends Xenon inactive and back, which refreshes the reports. A report sent before the answer
            // could alert before the test is ready for it. One for the empty overview waits until Settings has closed.
            while !Task.isCancelled {
                if UserDefaults.standard.bool(forKey: NoticeKind.reportAlertsKey), await FeedbackConfiguration.permission(),
                   UIApplication.shared.applicationState == .active, !noTabs || !showsSettings { break }
                try? await Task.sleep(for: .milliseconds(100))
            }
            for message in String(decoding: data, as: UTF8.self).split(separator: "\n") {
                guard !Task.isCancelled, !browser.retired, browser.canShowReports else { return }
                feedbackStore.edit { $0.notes = String(message) }
                feedbackStore.followChoice = .once
                await feedbackStore.send()
            }
            // My Reports checks for news as it opens. Nothing is open over the empty overview.
            if noTabs { await reports.refresh() }
        }
        guard !Task.isCancelled, !browser.retired, browser.canShowReports else { return }
        if route == "myReports", FeedbackConfiguration.shared.preview { showReports() }
    }
    #endif

    private func openSettings(isPrivate: Bool, tab: BrowserTab?, page: SettingsPage? = nil) {
        settings.tabID = tab?.isPrivate == isPrivate ? tab?.id : nil
        settings.fromPrivate = isPrivate
        settings.open(page)
    }

    private func handleSettingsAction(_ action: SettingsView.Presentation.Action) {
        switch action {
        case .showPage:
            revealPage()
        case .releaseNotes:
            revealPage()
            browser.showReleaseNotes()
        case .feedback(let mode):
            if let tab = browser.tabManager.tabs.first(where: { $0.id == settings.tabID }), !browser.privacy.isLocked(tab) {
                sheet = .init(destination: .feedback, tab: tab, feedback: mode)
            } else {
                // Settings is also reachable from an empty tab overview.
                sheet = .init(destination: .feedback, tab: nil, feedback: .general)
            }
        }
    }

    /// Page-opening actions leave the overview. Simply dismissing Settings keeps it in place.
    private func revealPage() {
        showsTabOverview = false
        overviewCovers = false
        dismissCovers()
    }

    private func dismissCovers() {
        browser.showsWalkthrough = false
        settings.isPresented = false
        // A link from another app must not throw away a report someone is writing.
        if sheet?.feedback == nil { sheet = nil }
    }

    /// My Reports, or one report's details. With no tab in front, it opens over the empty tab overview, which stays.
    private func showReports(_ id: UUID? = nil) {
        let tab = browser.tabManager.selectedTab
        if tab == nil { dismissCovers() } else { revealPage() }
        sheet = .init(destination: .report, tab: tab, reportID: id)
    }

    private func open(_ entry: BrowserStore.Entry) {
        browser.deferHighlights()
        revealPage()
        browser.open(entry)
    }

    @State private var pageControls: [UUID: PageControls] = [:]

    // Keep one owner for links, tab closure and privacy changes, but give highlights
    // a transparent presentation so native sheet resizing cannot displace the buttons.
    private func presentation(highlights: Bool) -> Binding<BrowserSheet.Presentation?> {
        Binding {
            guard let sheet, (sheet.destination == .highlights) == highlights else { return nil }
            return sheet
        } set: { value in
            if (sheet?.destination == .highlights) == highlights { sheet = value }
        }
    }

    private func dismissLockedSheet() {
        guard let tab = sheet?.tab, browser.privacy.isLocked(tab) else { return }
        withTransaction(\.disablesAnimations, true) { sheet = nil }
    }

    private func sheetContent(_ presentation: BrowserSheet.Presentation, spread: Bool) -> some View {
        let tab = presentation.tab
        // General feedback has no tab to take a palette from, so it keeps that of the Settings it opened from.
        let isPrivate = tab?.isPrivate ?? (presentation.feedback == .general && settings.fromPrivate)
        // The tab list chooses its own palette when switching groups.
        let palette = isPrivate && presentation.destination != .tabs ? privateTheme : regularTheme
        return Group {
            switch presentation.destination {
            case .highlights:
                WhatsNewSheet(highlights: browser.profile.updates.highlights)
                    .background { HighlightEntrance().allowsHitTesting(false) }
            case .feedbackIntro:
                FeedbackTip()
                    .sheetSurface(palette)
                    .sheetDetents([.height(420), .large])
            #if XENON_FEATURE_CONTRIBUTOR
            case .contributor:
                if browser.canShowReports, let reports = reportInbox {
                    ContributorUnlock(fix: presentation.reportID.flatMap { id in
                        reports.fix(for: id) == nil ? nil : { browser.requestedReportFix = id }
                    })
                    .browserPalette(.kintsugi)
                    .sheetPlacement()
                    .sheetDetents([.height(520), .large])
                    .onAppear {
                        guard sheet?.id == presentation.id, browser.canShowReports else { return }
                        reports.acknowledgeContributor()
                        if presentation.reportID != nil { reports.acknowledgeFixes() }
                    }
                }
            #endif
            case .feedback, .crashReport:
                if let feedbackStore {
                    FeedbackModalView(store: feedbackStore, tab: tab,
                                      initialMode: presentation.destination == .crashReport ? .general : presentation.feedback?.mode,
                                      crashReport: presentation.destination == .crashReport,
                                      fromPrivate: tab?.isPrivate ?? settings.fromPrivate,
                                      stillHappening: presentation.feedback?.report) { page in
                        XenonDiagnosticsSnapshot(of: page, in: browser, window: browserWindow, folded: windowDivision != nil, layouts: layouts)
                    }
                    .id(presentation.report)
                } else {
                    Color.clear.task { feedbackStore = FeedbackConfiguration.shared.composer() }
                }
            case .shields:
                if let tab, browser.tabManager.tabs.contains(where: { $0 === tab }) {
                    SiteSettingsPanel(tab: tab) {
                        sheet = nil
                        presentPageFeedback(for: tab)
                    }
                    .sheetSurface(palette)
                    .sheetDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
                }
            case .bookmarks, .history, .reading, .recentlyClosed, .favorites, .downloads:
                LibraryView(presentation: $sheet, showing: presentation, spread: spread)
                    .id(presentation.id)
            case .report:
                NavigationStack {
                    Group {
                        if let reports = reportInbox, refreshReports {
                            MyReportsView(reports: reports, reportID: presentation.reportID)
                        }
                    }
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            BrowserControl(dismissing: "Close") { sheet = nil }
                        }
                    }
                }
                .sheetSurface(palette)
                .sheetDetents()
            case .tabs:
                TabList(page: tab?.set ?? TabSet(isPrivate: false, group: browser.tabManager.currentGroup)) {
                    sheet = nil
                    if browser.tabManager.selectedTab != nil { showsTabOverview = false }
                }
            case .startPage:
                StartPageSheet { sheet = nil }
            }
        }
        .modifier(BrowserSheet.PrivateLockGuard(tab: tab))
        .browserPalette(palette)
    }

    /// Whether something opened over the browser: a sheet such as the report form, Settings, a download or the walkthrough.
    private var presentsOverPages: Bool {
        showsSettings || showsDownload || sheet != nil || browser.showsWalkthrough
    }

    /// Whether the pages are out of reach, under a presentation or the tab overview.
    private var pagesCovered: Bool { showsTabOverview || presentsOverPages }

    private var canPresentReportUpdate: Bool {
        refreshReports && !pagesCovered && pendingReport == nil && browser.profile.updates.highlights.isEmpty
    }

    private var openReportedFix: ((UUID) -> Void)? {
        #if XENON_FEATURE_CONTRIBUTOR
        if reportInbox?.contributorReveal == true { return nil }
        #endif
        guard canPresentReportUpdate, let tab = browser.tabManager.selectedTab else { return nil }
        return { id in
            guard refreshReports, browser.tabManager.selectedTab === tab,
                  reportInbox?.fix(for: id) != nil else { return }
            browser.requestedReportFix = id
        }
    }

    #if XENON_FEATURE_CONTRIBUTOR
    private var contributorTab: UUID? {
        guard hasWindow, canPresentReportUpdate, reportInbox?.contributorReveal == true,
              browser.profile.updates.contributorWindow == nil, browser.pendingEntry == nil,
              !browser.retired, !browser.isBackgrounded, browser.profilePrompt == nil,
              !editingToolbar, !pageControls.values.contains(where: \.editingAddress) else { return nil }
        return browser.tabManager.selectedTabID
    }

    private func showContributor(on id: UUID?) {
        guard let id, contributorTab == id, let tab = browser.tabManager.selectedTab,
              let reports = reportInbox else { return }
        browser.profile.updates.contributorWindow = ObjectIdentifier(browser)
        // An earlier fix may have been read already. Its award still gets the same welcome.
        let fix = reports.nextFix.flatMap { reports.report(forFix: $0)?.id }
        sheet = .init(destination: .contributor, tab: tab, reportID: fix)
    }

    private func releaseContributorWindow() {
        if browser.profile.updates.contributorWindow == ObjectIdentifier(browser) {
            browser.profile.updates.contributorWindow = nil
        }
    }
    #endif

    private var offersHighlights: Bool {
        // Let the browser appear first. Startup suppresses the sheet's bottom-up transition.
        hasWindow && scenePhase == .active && browser.canOfferHighlights && !pagesCovered &&
            !pageControls.values.contains(where: \.editingAddress)
    }

    // Use both panes' live preferences so an introduction never interrupts address entry.
    private var feedbackIntroTab: UUID? {
        #if XENON_FEATURE_CONTRIBUTOR
        if reportInbox?.contributorReveal == true { return nil }
        #endif
        guard browser.profile.updates.highlights.isEmpty, browser.profile.isTestFlight, !browser.profile.feedbackTipSeen, browser.tabManager.startPageReady,
              !browser.profile.needsWalkthrough, !pagesCovered,
              let id = browser.tabManager.selectedTabID, pageControls[id]?.offersFeedbackIntro == true,
              !pageControls.values.contains(where: \.editingAddress) else { return nil }
        return id
    }

    private var editingToolbar: Bool { pageControls.values.contains(where: \.editingToolbar) }

    private var snowOrientation: UIInterfaceOrientation {
        if #available(iOS 26, *) { return windowScene?.effectiveGeometry.interfaceOrientation ?? .portrait }
        return windowScene?.interfaceOrientation ?? .portrait
    }

    private var workspace: some View {
        GeometryReader { proxy in
            // A window takes its new bottom inset and sizes one after the other, in any order. A keyboard's inset is
            // left out: the controls move with it.
            let metrics = WindowMetrics(window: viewportSize, workspace: windowSize(in: proxy),
                                        bottom: windowScene?.browserWindow?.safeAreaInsets.bottom ?? proxy.safeAreaInsets.bottom,
                                        occlusions: occlusions)
            let splitTab = browser.tabManager.splitTab
            let keyboard = max(0, proxy.safeAreaInsets.bottom - metrics.bottom)
            // The usable area may no longer intersect the division. Ask the full-window
            // background for it in that case, converting back to safe content coordinates.
            let division = Self.division(in: proxy, restsHalfOpen: restsHalfOpen) ?? (keyboard > 0 && metrics.window == metrics.workspace
                ? windowDivision?.offsetBy(dx: -proxy.safeAreaInsets.leading, dy: -proxy.safeAreaInsets.top) : nil)
            let makeLayout = { (split: Bool) in
                BrowserLayout(size: proxy.size, division: division, split: split, onRight: buttonsOnRight,
                              window: metrics.workspace, keyboardHeight: keyboard)
            }
            let layout = makeLayout(splitTab != nil)
            let front = browser.tabManager.activeTab
            let primary = layout.companion == nil ? front : browser.tabManager.selectedTab
            let companionOnly = splitTab != nil && primary === splitTab
            let stacked = (layout.companion?.minY ?? 0) > 0
            let lifting = stacked && keyboard > 0 && splitTab.flatMap { pageControls[$0.id] }?.editingAddress == true
            // Each pane's page, and above it each pane's controls.
            let panes = { (controls: Bool) in
                ZStack(alignment: .topLeading) {
                    // Keep each side in the same SwiftUI branch even when it fills the window.
                    // Moving an editor to the other branch discards its selection and responder.
                    if let tab = primary, !companionOnly {
                        pane(tab, layout: layout, controls: controls, metrics: metrics, in: proxy)
                            .opacity(controls && lifting ? 0 : 1)
                            .allowsHitTesting(!controls || !lifting)
                            .accessibilityHidden(controls && lifting)
                    }
                    if let splitTab, layout.companion != nil || companionOnly {
                        // Only the editor and suggestions rise. Both pages stay on their own sides of the fold.
                        let frame = controls && lifting
                            ? layout.primary.intersection(CGRect(origin: .zero, size: proxy.size)) : layout.companion
                        pane(splitTab, layout: layout, companion: frame, controls: controls, metrics: metrics, in: proxy)
                            .transition(.opacity)
                    }
                }
                .animation(motion, value: splitTab != nil)
                .environment(\.tabOverviewPresented, showsTabOverview ? nil : $showsTabOverview)
                .environment(\.pagesCovered, pagesCovered)
                .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
            }
            let hidePages = showsTabOverview || editingToolbar
            panes(false)
                .accessibilityHidden(hidePages)
                .environment(\.panesAccessibilityHidden, hidePages)
            .overlay {
                // With no tab in front, the overview is what there is to show.
                if showsTabOverview || browser.tabManager.selectedTab == nil {
                    let tab = front
                    // The overview spans both tabs even when the browser underneath is split.
                    let overview = splitTab == nil ? layout : makeLayout(false)
                    let address = address(over: overview.chrome, in: proxy)
                    let overviewPadding = overviewHeaderPadding(in: proxy)
                    // A page shrinks into its card when it filled the screen and there is a picture of it; a page
                    // that failed to load shows its error, not that picture.
                    let flies = tab.map { tab in
                        splitTab == nil && !browser.privacy.isLocked(tab) && tab.lastError == nil
                            && (tab.url == nil || tab.snapshots.cachedPreview != nil)
                    } == true
                    TabOverview(workspace: overview,
                                band: addressLane(above: overview.chrome, in: proxy, headerPadding: overviewPadding),
                                pageInsets: proxy.safeAreaInsets,
                                addressEdge: address.atTop ? .top : .bottom, addressRoom: address.room,
                                covers: $overviewCovers, openSettings: {
                                    openSettings(isPrivate: $0, tab: tab)
                                }, close: {
                                    withAnimation(motion) { showsTabOverview = false }
                                }, page: tab?.set ?? TabSet(isPrivate: false, group: browser.tabManager.currentGroup),
                                flying: flies ? tab : nil)
                        .id(overviewShowings)
                        .safeAreaPadding(.top, overviewPadding)
                        // Faded as one picture: faded layer by layer, the window's colour shows through the page
                        // that has just landed and greys it.
                        .compositingGroup()
                        .transition(.opacity)
                }
            }
            // Both the live start page and its preview reserve the same space for the toolbar.
            .environment(\.pageControls, pageControls)
            // The controls stand over the tab overview, so they fade while a page shrinks into its card under
            // them and come back while it grows, and nothing is covered or uncovered in a single frame.
            .overlay {
                panes(true)
                    .onPreferenceChange(PageControls.self) { pageControls = $0 }
                    .onChange(of: offersHighlights, initial: true) { _, eligible in
                        if eligible, let tab = browser.tabManager.selectedTab, browser.beginHighlights() {
                            // Start the slide after layout so building the pages can't consume the entrance.
                            var transaction = Transaction()
                            transaction.disablesAnimations = true
                            withTransaction(transaction) { sheet = .init(destination: .highlights, tab: tab) }
                        }
                    }
                    .onChange(of: feedbackIntroTab) { _, id in
                        // Claim the one offer before another window can present it on the same update.
                        if let tab = browser.tabManager.selectedTab, id == tab.id, !browser.profile.feedbackTipSeen {
                            browser.profile.acknowledgeFeedbackTip()
                            sheet = .init(destination: .feedbackIntro, tab: tab)
                        }
                    }
                    #if XENON_FEATURE_CONTRIBUTOR
                    .onChange(of: contributorTab, initial: true) { _, id in showContributor(on: id) }
                    .onChange(of: browser.canShowReports) { _, allowed in
                        if !allowed, sheet?.destination == .contributor { sheet = nil }
                    }
                    .onChange(of: sheet?.destination) { before, after in
                        if before == .contributor, after != .contributor { releaseContributorWindow() }
                    }
                    .onDisappear { releaseContributorWindow() }
                    #endif
                    .opacity(showsTabOverview && overviewCovers ? 0 : 1)
                    .allowsHitTesting(!showsTabOverview)
                    .accessibilityHidden(showsTabOverview)
            }
            // The page, its artwork and the controls share the fold transaction. A new
            // window size still takes precedence over animation during a display change.
            .transaction(value: layout.regions != nil) { transaction in
                guard !transaction.disablesAnimations else { return }
                transaction.animation = motion
                transaction.disablesAnimations = motion == nil
            }
            // Airborne flakes remain in the page artwork. The frost and resting snow need to
            // meet the glass on this side of the controls and continue to the edge of the window.
            .winterWeather(panes: snowRegions(layout.primary, companion: layout.companion, in: proxy),
                           orientation: snowOrientation, visible: !showsTabOverview && !editingToolbar,
                           exposed: !presentsOverPages)
            // The overview that came up for want of a tab leaves like one that was asked for.
            .onChange(of: browser.tabManager.selectedTabID == nil) { _, none in
                guard none, !showsTabOverview else { return }
                showsTabOverview = true
            }
            .fullScreenCover(item: presentation(highlights: true), onDismiss: browser.dismissHighlights) {
                sheetContent($0, spread: false)
            }
            .paneSheet(item: presentation(highlights: false), fold: settings.fold,
                       folds: { BrowserSheet.library.contains($0.destination) }, panel: sheetContent)
            .opensDownload($openedDownload, covers: $showsDownload)
            .onChange(of: browser.tabManager.tabs) { _, tabs in
                if let sheet, sheet.destination != .tabs, let tab = sheet.tab,
                   !tabs.contains(where: { $0.id == tab.id }) { self.sheet = nil }
            }
            // A size or status-band change overrides animation for this transaction.
            // Writing each measurement back into view state laid out the whole workspace again.
            .transaction(value: metrics) { $0.disablesAnimations = true }
            .transaction { if !hasWindow { $0.disablesAnimations = true } }
            .onChange(of: metrics.window != .zero, initial: true) { _, ready in
                if ready { hasWindow = true }
            }
        }
        // In Split View SwiftUI can keep reserving the keyboard's entire
        // height until the next tap in this window, even after focus left.
        .ignoresSafeArea(keyboardElsewhere ? .keyboard : [], edges: .bottom)
        .environment(\.keyboardElsewhere, $keyboardElsewhere)
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { note in
            if note.userInfo?[UIResponder.keyboardIsLocalUserInfoKey] as? Bool != false { keyboardElsewhere = false }
        }
        .environment(\.showSheet) { destination, tab in
            sheet = .init(destination: destination, tab: tab)
        }
        .environment(\.openReportedFix, openReportedFix)
        .environment(\.openDownload) { openedDownload = $0 }
        .background {
            // From iOS 27.3 a view hears only of the regions that overlap it, so the status band's are asked for by
            // the view that lies under it.
            XenonTheme.window
                .onGeometryChange(for: [CGRect].self) { proxy in
                    guard #available(iOS 27.1, *) else { return [] }
                    return proxy.reservedRegions(kind: .occlusion).map(\.frame)
                } action: { occlusions = $0 }
                .onGeometryChange(for: CGRect?.self) { [restsHalfOpen] in
                    Self.division(in: $0, restsHalfOpen: restsHalfOpen)
                } action: { windowDivision = $0 }
                .onGeometryChange(for: Bool.self) { proxy in
                    guard #available(iOS 27.1, *) else { return false }
                    return !proxy.reservedRegions(kind: .division, options: .includeInactive).isEmpty
                } action: { hasFold in
                    // A flat hinge identifies the device without splitting the page. The cover reports no hinge.
                    innerDisplay = hasFold
                    if hasFold && !deviceFolds { deviceFolds = true }
                }
                .ignoresSafeArea()
        }
        .toolbar(.hidden, for: .navigationBar)
    }

    private func pageBleed(_ page: CGRect, in proxy: GeometryProxy) -> EdgeInsets {
        let side = page.width == proxy.size.width ? min(proxy.safeAreaInsets.leading, proxy.safeAreaInsets.trailing) : 0
        return EdgeInsets(top: page.minY == 0 ? proxy.safeAreaInsets.top : 0, leading: side,
                               bottom: page.maxY == proxy.size.height ? proxy.safeAreaInsets.bottom : 0, trailing: side)
    }

    private func palette(for tab: BrowserTab) -> XenonTheme {
        tab.isPrivate ? privateTheme : regularTheme
    }

    private func snowRegions(_ primary: CGRect, companion: CGRect?, in proxy: GeometryProxy) -> [(tab: BrowserTab, frame: CGRect)] {
        guard regularTheme.collection == .christmas else { return [] }
        func extended(_ frame: CGRect) -> CGRect {
            let bleed = pageBleed(frame, in: proxy)
            return CGRect(x: frame.minX - bleed.leading, y: frame.minY - bleed.top,
                          width: frame.width + bleed.leading + bleed.trailing,
                          height: frame.height + bleed.top + bleed.bottom)
        }
        var regions: [(tab: BrowserTab, frame: CGRect)] = []
        func include(_ tab: BrowserTab?, in frame: CGRect?) {
            guard let tab, let frame, palette(for: tab).collection == .christmas, !browser.privacy.isLocked(tab),
                  !regions.contains(where: { $0.tab === tab }) else { return }
            regions.append((tab, extended(frame)))
        }
        include(companion == nil ? browser.tabManager.activeTab : browser.tabManager.selectedTab, in: primary)
        include(browser.tabManager.splitTab, in: companion)
        return regions
    }

    private nonisolated static func division(in proxy: GeometryProxy, restsHalfOpen: Bool) -> CGRect? {
        guard #available(iOS 27.1, *) else { return nil }
        let folds = proxy.reservedRegions(kind: .division, options: .includeInactive, layoutDirectionBehavior: .fixed)
            .map { (frame: $0.frame, isActive: $0.isActive) }
        let safe = proxy.safeAreaInsets
        let window = CGRect(origin: .zero, size: proxy.size).inset(by: UIEdgeInsets(
            top: -safe.top, left: -safe.leading, bottom: -safe.bottom, right: -safe.trailing))
        return BrowserLayout.division(among: folds, restsHalfOpen: restsHalfOpen, in: window)
    }

    private func presentPageFeedback(for tab: BrowserTab) {
        guard !browser.privacy.isLocked(tab), browser.tabManager.tabs.contains(where: { $0 === tab }) else { return }
        sheet = .init(destination: .feedback, tab: tab, feedback: .pageProblem)
    }

    private func overviewHeaderPadding(in proxy: GeometryProxy) -> CGFloat {
        // A window being closed has no coordinate space, whatever its type says, and reading it crashes.
        guard let windowScene, windowScene.activationState != .unattached else { return 0 }
        let size: CGSize
        if #available(iOS 26, *) {
            size = windowScene.effectiveGeometry.coordinateSpace.bounds.size
        } else {
            size = windowSize(in: proxy)
        }
        let top = proxy.safeAreaInsets.top
        return BrowserLayout.overviewTop(in: size, screen: windowScene.screen.coordinateSpace.bounds.size, safeTop: top) - top
    }

    /// The window around the safe area, which a keyboard leaves as it is.
    private func windowSize(in proxy: GeometryProxy) -> CGSize {
        let insets = proxy.safeAreaInsets
        return CGSize(width: (proxy.size.width + insets.leading + insets.trailing).rounded(),
                      height: (proxy.size.height + insets.top + insets.bottom).rounded())
    }

    /// The free status band above a pane that touches the top of the window, in the pane's coordinates.
    private func addressLane(above chrome: CGRect, in proxy: GeometryProxy, headerPadding: CGFloat = 0) -> CGRect? {
        guard #available(iOS 27.1, *), chrome.minY == 0 else { return nil }
        return BrowserLayout.topToolbarLane(span: chrome.minX...chrome.maxX, width: proxy.size.width,
                                            safeTop: proxy.safeAreaInsets.top,
                                            exclusions: occlusions.map { $0.offsetBy(dx: -proxy.safeAreaInsets.leading, dy: 0) },
                                            headerPadding: headerPadding)?
            .offsetBy(dx: -chrome.minX, dy: 0)
    }

    /// iPadOS keeps every touch in its status row for the menu bar, so an address can only rest there without one.
    private var addressOwnsTopRow: Bool {
        hidesStatusBar && layouts.canHideStatusBar(in: windowLayout, style: style) && layouts.addressAtTop(windowLayout)
    }

    /// How far an iPad window's own buttons reach along the row of an address at the top of a pane.
    private func windowControls(over chrome: CGRect, in proxy: GeometryProxy) -> CGFloat {
        guard chrome.minY == 0 else { return 0 }
        let insets = proxy.safeAreaInsets
        return BrowserLayout.windowControlsReach(
            occlusions.map { $0.offsetBy(dx: -insets.leading - chrome.minX, dy: -insets.top) }, pane: chrome.size)
    }

    /// Where the address stands over a pane: its edge, the free status band above the pane, and the room Xenon's
    /// own pages leave for an address that rests outside that band.
    private func address(over chrome: CGRect, in proxy: GeometryProxy) -> (atTop: Bool, lane: CGRect?, room: CGFloat, buttons: CGFloat) {
        let (atTop, lane) = style.address(storedTop: layouts.addressAtTop(windowLayout), window: windowLayout,
                                          pane: chrome.size, lane: addressLane(above: chrome, in: proxy))
        let buttons = windowControls(over: chrome, in: proxy)
        let frame = BrowserLayout.addressFrame(pane: chrome.size, lane: lane, atTop: atTop,
                                               windowControls: style == .xenon ? buttons : 0)
        // An address above a bottom button bar stands one row higher.
        let stacked = style == .xenon && buttonsAtBottom && !atTop ? BrowserLayout.addressHeight + 8 : 0
        let reach = atTop ? (lane == nil ? frame.maxY : 0) : chrome.height - frame.minY
        return (atTop, lane, BrowserLayout.addressRoom(reach: reach) + stacked, buttons)
    }

    /// A pane's page, or with `controls` the controls that stand over it.
    private func pane(_ tab: BrowserTab, layout: BrowserLayout, companion: CGRect? = nil,
                      controls: Bool, metrics: WindowMetrics, in proxy: GeometryProxy) -> some View {
        let page = companion ?? layout.primary
        let chrome = companion ?? layout.chrome
        let pinnedRight = (layout.companion?.minX ?? 0) > 0 ? companion != nil : nil
        let (atTop, lane, room, buttons) = address(over: chrome, in: proxy)
        func insets(for content: CGRect) -> EdgeInsets {
            let left = content.minX - page.minX, right = page.maxX - content.maxX
            return EdgeInsets(top: content.minY - page.minY, leading: direction == .leftToRight ? left : right,
                              bottom: page.maxY - content.maxY, trailing: direction == .leftToRight ? right : left)
        }
        let margins = insets(for: companion ?? layout.content(addressAtTop: atTop))
        let startRegions = layout.regions.map { regions in
            // Lists follow the controls in a book and stay below the hinge even with a top address.
            let lists = layout.content(addressAtTop: false)
            return (favorites: insets(for: lists == regions.first ? regions.second : regions.first),
                    lists: insets(for: lists))
        }
        let bleed = pageBleed(page, in: proxy)
        // A half turn can move the camera to the bottom without changing the window size.
        // In that orientation a zero top is real, even while the keyboard covers the bottom.
        let cameraBelow = occlusions.contains { $0.minY >= metrics.workspace.height - metrics.bottom }
        let showOverview = {
            // The overview stands over the browser, so a field left in focus would keep its keyboard up over it.
            UIApplication.shared.hideKeyboard()
            guard let selected = browser.tabManager.selectedTab else { return }
            overviewCovers = false
            overviewShowings += 1
            showsTabOverview = true
            for pane in [selected, browser.tabManager.splitTab].compactMap({ $0 }) where !browser.privacy.isLocked(pane) {
                pane.snapshots.capturePagePreview()
            }
        }
        // The Tabs button can open a plain list; a pinch always spreads the cards out.
        let showTabs = { if tabsOpen == ToolbarOptions.tabsOpen[1] { sheet = .init(destination: .tabs, tab: tab) } else { showOverview() } }
        return ZStack(alignment: .topLeading) {
            if !controls {
                BrowserPage(tab: tab, addressEdge: atTop ? .top : .bottom, addressInset: room,
                            addressOwnsTopRow: addressOwnsTopRow, bleed: bleed,
                            cameraBelow: cameraBelow, atWindowTop: page.minY == 0, size: page.size, margins: margins,
                            layout: windowLayout, showTabs: showOverview)
                    .accessibilityHidden(pageControls[tab.id]?.coversPage == true)
            } else if !browser.privacy.isLocked(tab) {
                // The controls name the page and can share it, so a locked private tab goes without them.
                BrowserChrome(tab: tab, page: page, chrome: chrome, margins: margins, railTop: layout.railTop,
                              storedRight: $buttonsOnRight, lane: lane, addressAtTop: atTop, style: style,
                              bleed: bleed,
                              hasKeyboard: BrowserLayout.hasKeyboard(safeBottom: bleed.bottom, windowBottom: metrics.bottom),
                              windowControls: buttons,
                              ownsTopRow: addressOwnsTopRow, supportsSplit: layout.supportsSplit, pinnedRight: pinnedRight,
                              showsNotices: !pagesCovered,
                              showTabs: showTabs, openPageFeedback: {
                                  presentPageFeedback(for: tab)
                              }, openSettings: { openSettings(isPrivate: tab.isPrivate, tab: tab, page: $0) })
                    .frame(width: page.width)
                    .offset(x: chrome.midX - page.midX)
            }
        }
        // While focus is inside a pane, as when its address is being edited, the keyboard's commands act on it.
        .browserPalette(palette(for: tab))
        .environment(\.startPageRegions, startRegions)
        .environment(\.snowPane, tab.id)
        .focusedValue(\.browserTab, tab)
        .gesture(TabPan(enabled: layout.companion != nil, onTouch: { browser.tabManager.activatePane(tab) }))
        .frame(width: page.width, height: page.height, alignment: .topLeading)
        .position(x: page.midX, y: page.midY)
    }
}

private struct BrowserPage: View {
    @ObservedObject var tab: BrowserTab
    @Environment(\.supportsMultipleWindows) private var supportsMultipleWindows
    let addressEdge: VerticalEdge
    /// The room Xenon's own pages leave for an address pill; none when it sits in the status band.
    let addressInset: CGFloat
    /// Whether the address stands in the status bar's row, where a website starts below it.
    let addressOwnsTopRow: Bool
    let bleed: EdgeInsets
    let cameraBelow: Bool
    let atWindowTop: Bool
    let size: CGSize
    let margins: EdgeInsets
    let layout: ToolbarLayout
    let showTabs: () -> Void
    @Environment(BrowserStore.self) private var browser
    @Environment(\.browserAnimation) private var motion
    private var layouts = LayoutPreferences()

    private var websiteTop: CGFloat {
        let showsAddress = addressOwnsTopRow && !tab.controlsAside && tab.controls == .shown
        return bleed.top + (showsAddress ? addressInset : 0)
    }

    /// An address in the status band comes down over the page to be typed in.
    private var typingInset: CGFloat {
        tab.editingAddress ? max(addressInset, BrowserLayout.addressHeight + 12) : addressInset
    }

    var body: some View {
        let locked = browser.privacy.isLocked(tab)
        Group {
            if locked {
                PrivateLock(showTabs: showTabs, margins: margins)
                    .frame(width: size.width, height: size.height)
                    .transition(.identity)
            } else {
                pageContent
                    .id(tab.id)
                    // The incoming page moves. Never hold the previous web view open for a transition.
                    .transition(.asymmetric(insertion: XenonTheme.rise, removal: .identity))
                    .animation(motion, value: browser.tabManager.tabOpenEvents)
                    .animation(motion, value: browser.tabManager.tabCloseEvents)
                    .animation(motion, value: typingInset > addressInset)
            }
        }
        .animation(nil, value: locked)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    /// An address at the top already keeps the page below the system window controls.
    private var clearsWindowControls: Bool { supportsMultipleWindows && atWindowTop && addressEdge == .bottom }

    private var pageContent: some View {
        ZStack {
            if tab.url == nil {
                NewTabView(tab: tab, controlsEdge: addressEdge, controlsHeight: typingInset,
                           topInset: bleed.top, sideInset: bleed.leading,
                           paneWidth: size.width - margins.leading - margins.trailing, margins: margins)
                    .browserPageFrame(size, topInset: bleed.top, clearsWindowControls: clearsWindowControls,
                                      showTabs: showTabs)
            } else {
                let viewport = CGSize(width: size.width, height: size.height + bleed.top + bleed.bottom)
                BrowserWebView(tab: tab, top: websiteTop, topIsFinal: cameraBelow || (addressOwnsTopRow && tab.controlsAside),
                               atWindowTop: atWindowTop, paneSize: viewport, addressEdge: addressEdge,
                               keepsBarsBelowTop: tab.siteSettings(tab.url).clearCamera
                                   ?? layouts.clearsCamera(layout).wrappedValue,
                               defaultZoom: layouts.zoom(layout).wrappedValue, folded: layout == .compact, onPinchClosed: showTabs)
                    // Give WebKit the destination once. The outer pane still moves and clips the
                    // page as Split View opens or closes, including the area under the controls.
                    .frame(width: viewport.width, height: viewport.height)
                    .transaction { $0.animation = nil }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .clipped()
                    .overlay {
                        // WebKit draws white where it has no page, in dark mode too.
                        if !tab.snapshots.hasDrawn || tab.isLeftEmpty {
                            ZStack {
                                XenonTheme.window
                                if let picture = tab.snapshots.launchPicture { PagePicture(image: picture) }
                            }
                            .clipped()
                            .accessibilityHidden(true)
                            .allowsHitTesting(false)
                            .transition(tab.snapshots.launchPicture == nil ? .identity : .opacity)
                        }
                    }
                    .animation(motion, value: tab.snapshots.hasDrawn)
                    .modifier(PageHistorySwipe(tab: tab, error: nil))
                    .padding(.top, -bleed.top)
                    .padding(.bottom, -bleed.bottom)
            }
            ZStack {
                if let error = tab.pageError {
                    PageErrorView(tab: tab, error: error, margins: margins)
                        .id(tab.id)
                        .browserPageFrame(size, topInset: bleed.top, clearsWindowControls: clearsWindowControls,
                                          showTabs: showTabs)
                        .transition(.asymmetric(insertion: .opacity.animation(motion), removal: .opacity))
                }
            }
            .animation(motion, value: tab.failureRetries)
        }
        .overlay(alignment: .topLeading) { PageLoadIndicator(tab: tab, waiting: tab.holdsLoad) }
    }
}

private struct PageLoadIndicator: View {
    let tab: BrowserTab
    /// The page has not been requested yet, so WebKit reports no progress.
    let waiting: Bool

    var body: some View {
        if tab.isLoading || waiting {
            // WebKit starts every load at a tenth.
            ProgressView(value: waiting ? 0.1 : tab.estimatedProgress)
                .progressViewStyle(.linear)
                .accessibilityLabel("Loading page")
        }
    }
}

/// Lays out a page Xenon draws itself, which a website's view does for its own.
private struct BrowserPageFrame: ViewModifier {
    let size: CGSize
    let topInset: CGFloat
    let clearsWindowControls: Bool
    let showTabs: () -> Void

    func body(content: Content) -> some View {
        content
            // Floating windows can have a smaller top inset than the system window controls.
            .safeAreaPadding(.top, clearsWindowControls ? max(0, 36 - topInset) : 0)
            .frame(width: size.width, height: size.height)
            // Pinching Xenon's own page closed spreads the tabs out, as it does on a website.
            .simultaneousGesture(MagnifyGesture().onEnded { if $0.magnification < 0.8 { showTabs() } })
    }
}

private extension View {
    func browserPageFrame(_ size: CGSize, topInset: CGFloat, clearsWindowControls: Bool,
                          showTabs: @escaping () -> Void) -> some View {
        modifier(BrowserPageFrame(size: size, topInset: topInset, clearsWindowControls: clearsWindowControls,
                                  showTabs: showTabs))
    }
}

/// The window the browser lays out in, and whether the device has shown a fold, for views that describe its
/// layouts.
struct BrowserWindow: Equatable {
    /// Remember the inner display on the cover, where there is no division to query.
    static let foldsKey = "xenon.device.folds"
    var size: CGSize
    var folds: Bool
    /// The active hinge in full-window coordinates, also available to covers replayed from Settings.
    var division: CGRect?
    // The presenter’s size classes distinguish a bottom sheet from a compact form on iPad.
    var usesBottomSheet: Bool
    /// The display the window is on, however narrow the window is.
    var display: ToolbarLayout
    var layout: ToolbarLayout { ToolbarLayout(window: size) }
    /// The height of a sheet below a fold that lies across, clear of the home indicator and the margin iOS leaves around it.
    var lowerHalf: PresentationDetent? {
        division.flatMap { $0.width > $0.height ? .height(size.height - $0.maxY - 42) : nil }
    }

    func previewSize(for layout: ToolbarLayout) -> CGSize {
        guard layout == self.layout, size.width > 0, size.height > 0 else { return layout.sample(folds: folds) }
        return size
    }

    /// The display whose Browser Layout a sample of `layout` shows: the other one of a foldable, or this one.
    func display(sampling layout: ToolbarLayout) -> ToolbarLayout {
        folds && layout != self.layout ? layout : display
    }

    init(size: CGSize, folds: Bool, usesBottomSheet: Bool = false, display: ToolbarLayout? = nil, division: CGRect? = nil) {
        self.size = size
        self.folds = folds
        self.division = division
        self.usesBottomSheet = usesBottomSheet
        self.display = display ?? ToolbarLayout(window: size)
    }
}

enum BrowserSheet: String, Identifiable {
    /// Observe the lock inside the presentation. Another window can enable it without
    /// backgrounding this one. Remove even a pushed page before dismissing the sheet.
    struct PrivateLockGuard: ViewModifier {
        @Environment(BrowserStore.self) private var browser
        @Environment(\.browserTheme) private var theme
        @Environment(\.dismiss) private var dismiss
        let tab: BrowserTab?

        func body(content: Content) -> some View {
            if let tab, browser.privacy.isLocked(tab) {
                theme.canvas.ignoresSafeArea().onAppear {
                    withTransaction(\.disablesAnimations, true) { dismiss() }
                }
            } else {
                content
            }
        }
    }

    struct Presentation: Identifiable {
        /// Kept to change what the sheet shows without closing it.
        var id = UUID()
        /// New for every report, so one never starts with another’s draft.
        let report = UUID()
        /// The Library changes this as another of its lists is chosen.
        var destination: BrowserSheet
        /// Shared by the copies of this, so a fold keeps the filter and open folders of the Library.
        let browsing = LibraryBrowsing()
        /// Only a followed report and general feedback can open without one, over an empty tab overview.
        let tab: BrowserTab?
        var reportID: UUID?
        /// What a feedback sheet starts from. Without it, the sheet asks.
        var feedback: Feedback?
    }

    enum Feedback: Equatable {
        case general, pageProblem, stillHappening(FollowedReport)

        var mode: XenonFeedbackMode { self == .pageProblem ? .pageProblem : .general }
        /// The followed report whose fix didn't help.
        var report: FollowedReport? {
            if case .stillHappening(let report) = self { report } else { nil }
        }
    }

    case shields, bookmarks, history, reading, recentlyClosed, favorites, downloads, report, tabs, startPage, feedback, crashReport, feedbackIntro, highlights
    #if XENON_FEATURE_CONTRIBUTOR
    case contributor
    #endif
    var id: Self { self }
}

extension EnvironmentValues {
    /// Only uncovered, live panes get the binding. A pending task can still read it after Tabs opens.
    @Entry var tabOverviewPresented: Binding<Bool>?
    @Entry var keyboardElsewhere: Binding<Bool> = .constant(false)
    /// Whether Tabs, Settings, a sheet, a download or the walkthrough is over the live panes.
    @Entry var pagesCovered = false
    /// Tabs and toolbar editing hide all panes from VoiceOver, unlike a single address field.
    @Entry var panesAccessibilityHidden = false
    /// Puts one of the browser's sheets up for a tab, for a view that does not hold them.
    @Entry var showSheet: (BrowserSheet, BrowserTab) -> Void = { _, _ in }
    /// Available only in an uncovered regular window.
    @Entry var openReportedFix: ((UUID) -> Void)?
    /// Opens a finished download from the window, for a notice that comes and goes with its pane.
    @Entry var openDownload: (URL) -> Void = { _ in }
    @Entry var browserWindow = BrowserWindow(size: ToolbarLayout.compact.sample(folds: false), folds: false)
}

/// Start the upgrade presentation after layout without covering the browser above the panel.
private struct HighlightEntrance: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> Controller {
        let controller = Controller()
        controller.view.backgroundColor = .clear
        controller.shouldAnimate = context.environment.browserAnimation != nil
        return controller
    }

    func updateUIViewController(_ controller: Controller, context: Context) {}

    final class Controller: UIViewController {
        var shouldAnimate = false

        override func viewIsAppearing(_ animated: Bool) {
            super.viewIsAppearing(animated)
            guard shouldAnimate else { return }
            shouldAnimate = false
            var host: UIViewController = self
            while let parent = host.parent { host = parent }
            guard let sheet = host.presentationController?.presentedView,
                  let container = sheet.superview else { return }
            let travel = container.bounds.maxY - sheet.frame.minY
            guard travel > 0 else { return }
            let rise = CABasicAnimation(keyPath: "transform.translation.y")
            rise.isAdditive = true
            rise.fromValue = travel
            rise.toValue = 0
            rise.duration = 0.85
            rise.timingFunction = CAMediaTimingFunction(controlPoints: 0.32, 0.05, 0.24, 1)
            sheet.layer.add(rise, forKey: "highlightEntrance")
        }
    }
}

private struct PageActivity: View {
    @Environment(BrowserStore.self) private var browser
    @ObservedObject var tab: BrowserTab
    var body: some View {
        Color.clear.userActivity(NSUserActivityTypeBrowsingWeb, element: browser.handoffURL(for: tab)) { url, activity in
            activity.webpageURL = url
            activity.isEligibleForHandoff = true
            activity.isEligibleForSearch = false
            activity.isEligibleForPublicIndexing = false
        }
    }
}
