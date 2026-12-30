import SwiftUI
import XenonCore

/// The short tour that opens on first launch and from Settings → About.
/// Controls edit the live profile, so replay never restores factory defaults.
struct OnboardingWalkthrough: View {
    @Environment(BrowserStore.self) private var browser
    @Environment(\.browserTheme) private var theme
    @Environment(\.browserAnimation) private var motion
    @Environment(\.colorScheme) private var scheme
    @Environment(\.layoutDirection) private var direction
    @AppStorage(BrowserTab.darkPagesKey) private var darkPages = DarkPageMode.off
    @Environment(\.dismiss) private var dismiss
    @Environment(\.browserWindow) private var window
    @AppStorage(ToolbarOptions.suggestionsKey) private var suggestions = true
    @AppStorage(ToolbarOptions.showBangButtonKey) private var showBangButton = true
    @AppStorage(ToolbarOptions.rightKey) private var onRight = true
    @AppStorage(ToolbarOptions.bottomKey) private var atBottom = false
    private var toolbarButtons = ToolbarButtonPreferences()
    private var recall = HiddenToolbarPreferences()
    private var layouts = LayoutPreferences()
    @State private var position = WalkthroughPosition(page: Step.welcome)
    // Keep the step list stable while this presentation records that the lesson was seen.
    @State private var teachesFeedback: Bool
    /// The optional pages, there only once asked for.
    @State private var power: [Step] = []

    /// `teachesFeedback` leaves out the TestFlight lesson when it was already seen.
    init(teachesFeedback: Bool = true) {
        _teachesFeedback = State(initialValue: teachesFeedback)
    }

    private var step: Step { position.page }

    private typealias Step = WalkthroughFlow.Step
    private var flow: WalkthroughFlow {
        WalkthroughFlow(testFlight: browser.profile.isTestFlight, teachesFeedback: teachesFeedback)
    }
    private var essentials: [Step] { flow.essentials }
    private var steps: [Step] { flow.steps(at: step) }

    private var style: BrowserStyle { layouts.style(on: window.display) }
    private var bar: Bool { atBottom || style == .classic }
    private var hasHandle: Bool { !bar && toolbarButtons.order.pinned.contains(.handle) }

    private func detail(_ item: Step) -> String {
        let restore = style.hidden(recall.style) == .edgeTab ? "side arrow" : "address pill"
        let hide = bar && style == .xenon ? "Swipe the buttons down" : hasHandle ? "Tap the handle" : "Swipe the buttons off the edge"
        return switch item {
        case .welcome: "Type a search or site in the address bar. Swipe across it to switch tabs."
        case .feedback: FeedbackTip.detail
        case .toolbars:
            "\(hide) or scroll down to hide the toolbars. Tap the \(restore) to bring them back."
        case .tabs: "Tap the tab count to see your tabs and swipe one away to close it. Private tabs keep visits out of History."
        case .menu: "Tap the menu to read, find, translate or share a page. You can also save it for later or change this site’s settings."
        case .search: "Choose where your searches go."
        case .privacy:
            "Xenon blocks ads and trackers. If a site breaks, turn off blocking for that site in the page menu. \(CookiePopupToggle.explanation)"
        case .darkPages:
            "Turn bright websites dark. Match Appearance follows Xenon’s light or dark appearance. Sites already using a dark theme keep their colors."
        case .finish: "You can replay this tour in Settings under About."
        case .moveButtons:
            style == .classic ? "In Classic Browser, your buttons stay beside the address."
                : atBottom ? "Your buttons sit in a bar along the bottom. Change the layout in \(SettingsPage.toolbars.directions)."
                : "Drag the handle to move the buttons. Hold it to customize the toolbar. Move Aside in the page menu tucks the address away."
        case .bangs:
            (showBangButton ? "Tap !" : "Type !") + " before or after a search to see favorite and recent shortcuts. "
                + "Choose one to fill it in, then check the destination before you go."
                + (browser.profile.preferences.searchEngine == .kagi ? " Kagi’s own bangs work too." : "")
        case .groups:
            "Tab groups keep sets of tabs on separate pages in the tab overview. In the Tabs menu, Search Tabs finds a tab by title or address."
        case .tabLayout:
            "Choose Stack to flip through tabs one at a time or Tiles to see them in a grid."
        case .website:
            "In the page menu, choose blocking, pop-up banners, dark pages, zoom and desktop view for one site. Tap the connection icon for Page Tools and blocked pop-ups. Find stricter protections in \(SettingsPage.privacy.directions)."
        case .lock:
            "Keep existing private tabs hidden until you unlock them each time you return to Xenon. Starting a new private search stays immediate."
        case .links:
            "Links stay in Xenon unless you allow them to open in an app. Xenon asks once per site and remembers your choice in \(SettingsPage.openLinks.directions)."
        case .customize:
            "Choose buttons for the toolbar and its More menu in \(SettingsPage.toolbars.directions). Try Browser Theme and App Icon, or bring bookmarks over with Import & Export Bookmarks."
        }
    }

    var body: some View {
        WalkthroughSurface(division: window.division) { room in
            VStack(spacing: 0) {
                // Keep the essentials before the optional pages for swiping back.
                WalkthroughPager(position: $position, pages: essentials + power, move: move) { item, size in
                    page(item, size: size, room: room)
                        .onAppear {
                            // Scroll only after Explore has mounted its first target.
                            if item == .moveButtons && step == .finish { show(.moveButtons) }
                        }
                }
                WalkthroughNavigation(page: step, pages: steps, hasEarlier: step != essentials.first,
                                      finish: "Finish walkthrough", move: move)
                    .walkthroughFooter(in: room, direction: direction)
            }
            .overlay(alignment: room.regions != nil && direction == .rightToLeft ? .topLeading : .topTrailing) {
                BrowserControl(dismissing: "Skip walkthrough") {
                    browser.profile.acknowledgeFeedbackTip()
                    dismiss()
                }
                .floatingBrowserControl(in: Circle())
                .padding(12)
                .padding(.top, room.regions?.second.minY ?? 0)
            }
        }
        .onChange(of: step) {
            // The pager mounts neighbouring illustrations before their lesson is shown.
            if step == .feedback { browser.profile.acknowledgeFeedbackTip() }
            if step == .finish && motion == nil && !position.paging { power = [] }
        }
        .onChange(of: position.paging) {
            // Removing the page during the slide interrupts the return to You’re set.
            if step == .finish && !position.paging { power = [] }
        }
        .foregroundStyle(theme.ink)
        .background { theme.startCanvas(sparse: true).ignoresSafeArea() }
        .statusClusterInCorner()
    }

    private func move(_ distance: Int) {
        if let target = flow.destination(from: step, by: distance) { show(target) }
    }

    private func show(_ destination: Step) {
        withAnimation(motion) { position.page = destination }
        browser.haptics.play(.tap)
    }

    private func page(_ item: Step, size: CGSize, room: WalkthroughRoom) -> some View {
        // Leave the practice address and the entire drag range above the pager.
        let artHeight = item == .moveButtons ? min(320, max(104, size.height * 0.2))
            : min(320, max(124, size.height * (item == .menu || item == .tabs ? 0.26 : 0.33)))
        return WalkthroughPage(size: size, room: room, artHeight: artHeight, move: move) { art in
            illustration(item, size: art)
        } lesson: {
            lesson(item)
        }
    }

    @ViewBuilder private func illustration(_ step: Step, size: CGSize) -> some View {
        if step == .welcome {
            StartPageMark()
        } else if step == .feedback {
            FeedbackTip.Artwork(width: size.width)
        } else {
            WalkthroughSymbol(name: step.symbol)
        }
    }

    private func lesson(_ item: Step) -> some View {
        VStack(spacing: 14) {
            WalkthroughHeading(title: item.title, detail: detail(item))
            if let practice = item.practice {
                PracticeBrowser(lesson: practice, active: item == step, bar: bar, onRight: onRight,
                                hasHandle: hasHandle || (item == .moveButtons && !bar), recall: recall, style: style)
                    .frame(maxWidth: 334)
            }
            switch item {
            case .toolbars:
                WalkthroughPickerRow("Hide Toolbars", ToolbarHidingPicker(layout: window.layout))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .xenonPanel()
            case .search:
                VStack(spacing: 12) {
                    WalkthroughPickerRow("Search Engine", enginePicker(Bindable(browser)[editing: \.preferences]))
                    Divider()
                    Toggle("Search Suggestions", isOn: $suggestions)
                }
                .padding(16).xenonPanel()
                let engine = browser.profile.preferences.searchEngine
                Text(engine.suggestionsTemplate == nil ? "\(engine.displayName) has no suggestion address, so nothing is sent as you type."
                     : "Suggestions send what you type to \(engine.displayName). They’re always off in private tabs.")
                    .font(.footnote)
                if browser.profile.preferences.searchEngine == .kagi {
                    Text("Kagi requires a paid account. Sign in from \(SettingsPage.search.directions).").font(.footnote)
                }
            case .privacy:
                VStack(spacing: 12) {
                    blockerToggle(Bindable(browser)[editing: \.preferences].privacy.shieldLevel)
                    Divider()
                    CookiePopupToggle()
                }
                .multilineTextAlignment(.leading)
                .padding(16).xenonPanel()
            case .darkPages:
                VStack(spacing: 12) {
                    let dark = darkPages.enabled(darkAppearance: scheme == .dark)
                    let paper: ReaderAppearance.Paper = dark ? .black : .white
                    paper.sample(motion: motion, article: true)
                        .overlay { RoundedRectangle(cornerRadius: 12).stroke(theme.ink.opacity(0.16)) }
                        .accessibilityLabel(dark ? "Dark page preview" : "Light page preview")
                    WalkthroughPickerRow(SettingsPage.Control.darkPages, darkPagePicker(Binding($darkPages)))
                }
                .padding(16).xenonPanel()
            case .finish:
                if browser.profile.defaultBrowser.eligible, browser.profile.defaultBrowser.status != true {
                    Button(action: browser.openDefaultApps) {
                        Label("Make Xenon Your Default Browser", systemImage: "arrow.up.right")
                    }
                    .buttonStyle(.bordered)
                }
                Text("Want more? See what Xenon can do for power users.")
                BrowserControl(title: "Explore power features", symbol: "sparkles", feedback: .actionOwned) {
                    power = Step.power
                }
                .floatingBrowserControl(in: Circle())
            case .bangs:
                BangExamples()
                Text(SettingsPage.bangs.directions).font(.footnote)
            case .groups:
                Text(SettingsPage.tabGroups.directions).font(.footnote)
            case .tabLayout:
                WalkthroughPickerRow("Tab Layout", TabLayoutPicker())
                    .padding(16).xenonPanel()
            case .lock:
                PrivateLockToggle()
                    .multilineTextAlignment(.leading)
                    .padding(16).xenonPanel()
            case .welcome, .feedback, .tabs, .menu, .moveButtons, .website, .links, .customize:
                EmptyView()
            }
        }
        .multilineTextAlignment(.center)
    }
}

/// Points a TestFlight install at Send Feedback, once, over the page in front.
struct FeedbackTip: View {
    static let title = "Send feedback"
    static let detail = "Tap the speech bubble in the side toolbar to report a problem or share an idea."
    @Environment(\.browserTheme) private var theme
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        WalkthroughSurface(besideUnder: 380) { room in
            WalkthroughPage(size: room.size, room: room, artHeight: min(320, max(124, room.size.height * 0.5))) { art in
                Artwork(width: art.width)
            } lesson: {
                VStack(spacing: 14) { WalkthroughHeading(title: Self.title, detail: Self.detail) }
                    .multilineTextAlignment(.center)
            }
        }
        .overlay(alignment: .topTrailing) {
            BrowserControl(dismissing: "Dismiss feedback tip") { dismiss() }
                .floatingBrowserControl(in: Circle())
                .padding(12)
        }
        .foregroundStyle(theme.ink)
        .background { theme.canvas.ignoresSafeArea() }
        .statusClusterInCorner()
    }

    /// The part of the side toolbar containing Send Feedback.
    struct Artwork: View {
        @Environment(\.browserTheme) private var theme
        @AppStorage(ToolbarOptions.rightKey) private var onRight = true
        private var toolbarButtons = ToolbarButtonPreferences()
        private let width: CGFloat

        init(width: CGFloat) { self.width = width }

        var body: some View {
            let shown = ToolbarButton.fitting(toolbarButtons.order.pinnedValue, room: ToolbarButton.limit + 1, testFlight: true).shown
            let start = max(0, min(shown.count - 3, (shown.firstIndex(of: .feedback) ?? 0) - 1))
            let offset = min(92, max(0, width / 2 - 40))
            ZStack {
                theme.headerMark(size: min(86, offset))
                ToolbarButton.preview(Array(shown.dropFirst(start).prefix(3)), bar: false, scale: 1, highlight: theme)
                    .padding(5)
                    .foregroundStyle(theme.ink)
                    .floatingBrowserControl()
                    .offset(x: onRight ? offset : -offset)
            }
            .accessibilityHidden(true)
        }
    }
}

@MainActor private extension WalkthroughFlow.Step {
    var title: String {
        switch self {
        case .welcome: "Welcome to Xenon"
        case .feedback: FeedbackTip.title
        case .toolbars: "Hide the toolbars"
        case .tabs: "Your tabs"
        case .menu: "The page menu"
        case .search: "Search"
        case .privacy: "Privacy"
        case .darkPages: SettingsPage.Control.darkPages
        case .finish: "You’re set"
        case .moveButtons: "Move the buttons"
        case .bangs: "Bangs"
        case .groups: "Tab groups and Search Tabs"
        case .tabLayout: "Tab layout"
        case .website: PageMenuItem.shields.title
        case .lock: "Lock private tabs"
        case .links: SettingsPage.openLinks.title
        case .customize: "Make it yours"
        }
    }

    var symbol: String {
        switch self {
        case .toolbars: ToolbarButton.hideToolbars.symbol
        case .tabs: ToolbarButton.tabs.symbol
        case .menu: ToolbarButton.pageMenu.symbol
        case .search: "magnifyingglass"
        case .privacy: "shield.lefthalf.filled"
        case .darkPages: PageMenuItem.darkPage.symbol
        case .moveButtons: "arrow.up.and.down.and.arrow.left.and.right"
        case .bangs: BrowserControl.bangSymbol
        case .groups: SettingsPage.tabGroups.symbol
        case .tabLayout: "square.grid.2x2"
        case .website: PageMenuItem.shields.symbol
        case .lock: "lock"
        case .links: SettingsPage.openLinks.symbol
        case .customize: SettingsPage.browserTheme.symbol
        default: "checkmark"
        }
    }

    var practice: PracticeBrowser.Lesson? {
        switch self {
        case .welcome: .welcome
        case .toolbars: .toolbars
        case .tabs: .tabs
        case .menu: .menu
        case .moveButtons: .moveButtons
        default: nil
        }
    }
}

/// The walkthrough and What’s New use the same local examples, independent of profile edits.
struct BangExamples: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            sample("!w northern lights", site: "Wikipedia", host: "wikipedia.org")
            sample("dune !imdb", site: "IMDb", host: "www.imdb.com")
        }
        .padding(16)
        .frame(maxWidth: 350)
        .xenonPanel()
    }

    private func sample(_ typed: String, site: String, host: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            AddressBar(onStartPage: true, isPrivate: false, insertBang: {}, clear: {}, cancel: {}) {
                Text(verbatim: typed)
                    .font(.subheadline)
                    .foregroundStyle(Color.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 6)
            }
            .foregroundStyle(Color.primary)
            .allowsHitTesting(false)
            Label("\(site) · \(host)", systemImage: "arrow.turn.down.right")
                .font(.subheadline.weight(.semibold))
                .padding(.leading, 14)
        }
        .multilineTextAlignment(.leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(typed), \(site), \(host)")
    }
}
