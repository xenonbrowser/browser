import SwiftUI
import XenonCore

/// The same short introduction opens on first launch and from Settings → About.
/// Controls edit the live profile, so replay never restores factory defaults.
struct BrowserWalkthrough: View {
    @Environment(BrowserStore.self) private var browser
    @Environment(\.browserTheme) private var theme
    @Environment(\.browserAnimation) private var motion
    @Environment(\.colorScheme) private var scheme
    @AppStorage(BrowserTab.darkPagesKey) private var darkPages = DarkPageMode.off
    @Environment(\.dismiss) private var dismiss
    @AppStorage(ToolbarOptions.suggestionsKey) private var suggestions = true
    private var toolbarButtons = ToolbarButtonPreferences()
    @AppStorage(ToolbarOptions.rightKey) private var onRight = true
    @AppStorage(ToolbarOptions.bottomKey) private var atBottom = false
    @Environment(\.browserWindow) private var window
    @Environment(\.layoutDirection) private var direction
    private var recall = HiddenToolbarPreferences()
    private var layouts = LayoutPreferences()
    private var contextual = ContextualButtonPreferences()
    @State private var sampleUnrecorded = true
    @State private var sampleWork = false
    @State private var swipeStart: Step?
    @State private var paging = false
    @ScaledMetric(relativeTo: .body) private var highlightLimit: CGFloat = 740
    @State private var pageHeights: [Step: CGFloat] = [:]
    @State private var navigationHeight: CGFloat = 0
    private let highlights: [ReleaseNotes.Highlight]
    let feedbackOnly: Bool
    @State private var step: Step
    // Keep the step list stable while this presentation records that the lesson was seen.
    @State private var includesFeedback: Bool

    init(feedbackOnly: Bool = false, includesFeedback: Bool = true, highlights: [ReleaseNotes.Highlight] = []) {
        self.highlights = highlights
        _includesFeedback = State(initialValue: includesFeedback)
        self.feedbackOnly = feedbackOnly
        _step = State(initialValue: highlights.first.map(Step.highlight) ?? (feedbackOnly ? .feedback : .welcome))
    }

    @State private var exploring = false

    private var essentials: [Step] {
        if !highlights.isEmpty { return highlights.map(Step.highlight) }
        return [Step.welcome, .feedback, .toolbars, .tabs, .menu, .search, .privacy, .darkPages, .finish]
            .filter { $0 != .feedback || (includesFeedback && browser.profile.isTestFlight) }
    }

    // Append the optional pages only on request. Keep the essentials for swiping back.
    private var pages: [Step] { exploring ? essentials + Step.power : essentials }
    private var steps: [Step] { Step.power.contains(step) ? Step.power : essentials }

    private enum Step: Hashable {
        case highlight(ReleaseNotes.Highlight)
        case welcome, feedback, toolbars, tabs, menu, search, privacy, darkPages, finish
        case moveButtons, bangs, groups, tabLayout, website, lock, links, customize

        static let power: [Step] = [.moveButtons, .bangs, .groups, .tabLayout, .website, .lock, .links, .customize]

        var title: String {
            switch self {
            case .highlight(let page): page.title
            case .welcome: "Welcome to Xenon"
            case .feedback: "Send feedback"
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
            case .website: SettingsPage.websiteSettings.title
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
            case .bangs: "exclamationmark.circle"
            case .groups: SettingsPage.tabGroups.symbol
            case .tabLayout: "square.grid.2x2"
            case .website: SettingsPage.websiteSettings.symbol
            case .lock: "lock"
            case .links: SettingsPage.openLinks.symbol
            case .customize: SettingsPage.browserTheme.symbol
            default: "checkmark"
            }
        }
    }

    private var style: BrowserStyle { layouts.style(on: window.display) }
    private var bar: Bool { atBottom || style == .classic }
    private var hasHandle: Bool { !bar && toolbarButtons.order.pinned.contains(.handle) }

    private func detail(_ item: Step) -> String {
        let restore = style.hidden(recall.style) == .edgeTab ? "side arrow" : "address pill"
        let hide = bar && style == .xenon ? "Swipe the buttons down" : hasHandle ? "Tap the handle" : "Swipe the buttons off the edge"
        return switch item {
        case .highlight(let page): page.detail
        case .welcome: "Type a search or site in the address bar. Swipe across it to switch tabs."
        case .feedback: "Tap the speech bubble in the side toolbar to report a problem or share an idea."
        case .toolbars:
            "\(hide) or scroll down to hide the toolbars. Tap the \(restore) to bring them back."
        case .tabs: "Tap the tab count to see your tabs and swipe one away to close it. Private tabs keep visits out of History."
        case .menu: "Tap the menu to read, find, translate or share a page. You can also save it for later or change this site’s settings."
        case .search: "Choose where your searches go."
        case .privacy: "Xenon blocks ads and trackers. If a site breaks, open the page menu and turn off blocking for that site."
        case .darkPages:
            "Turn bright websites dark. Match Appearance follows Xenon’s light or dark appearance. Sites already using a dark theme keep their colors."
        case .finish: "You can replay this tour in Settings under About."
        case .moveButtons:
            style == .classic ? "In Classic Browser, your buttons stay beside the address."
                : atBottom ? "Your buttons sit in a bar along the bottom. Change the layout in Settings → Toolbars."
                : "Drag the handle to move the buttons. Hold it to customize the toolbar. Move Aside in the page menu tucks the address away."
        case .bangs:
            "Type a bang, a shortcut like \(BangShortcut.inText("w")), before or after a search to send it straight to another site."
                + (browser.profile.preferences.searchEngine == .kagi ? " Kagi’s own bangs work too." : "")
        case .groups:
            "Tab groups keep sets of tabs on separate pages in the tab overview. In the Tabs menu, Search Tabs finds a tab by title or address."
        case .tabLayout:
            "Choose Stack to flip through tabs one at a time or Tiles to see them in a grid."
        case .website:
            "In the page menu, choose blocking, pop-up banners, dark pages, zoom and desktop view for one site. Tap the connection icon for Page Tools and blocked pop-ups. Find stricter protections in Settings → Privacy & Security."
        case .lock:
            "Keep existing private tabs hidden until you unlock them each time you return to Xenon. Starting a new private search stays immediate."
        case .links:
            "Links stay in Xenon unless you allow them to open in an app. Xenon asks once per site and remembers your choice in Settings → Open Links in Apps."
        case .customize:
            "Choose buttons for the toolbar and its More menu in Settings → Toolbars. Try Browser Theme and App Icon, or bring bookmarks over with Import & Export."
        }
    }

    var body: some View {
        if highlights.isEmpty {
            content
        } else {
            let bottom = window.usesBottomSheet
            // Freeze the outgoing height during a swipe. Resize from the bottom up
            // so Close, Back and Next never travel with the top of the sheet.
            let height = pageHeights[swipeStart ?? step].map { $0 + navigationHeight }
            content
                .frame(maxWidth: bottom ? .infinity : 580,
                       maxHeight: bottom ? height : max(740, highlightLimit))
                .clipShape(.rect(cornerRadius: 32))
                .shadow(color: .black.opacity(0.16), radius: 18, y: 6)
                .padding(10)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: bottom ? .bottom : .center)
                .animation(motion?.speed(0.8), value: bottom ? height : nil)
                .transaction(value: window.size) { $0.animation = nil }
                .background {
                    Color.black.opacity(0.25).ignoresSafeArea()
                        .onTapGesture { dismiss() }
                        .accessibilityHidden(true)
                }
                .presentationBackground(.clear)
                .accessibilityAction(.escape) { dismiss() }
        }
    }

    func lessonAxis(in space: CGSize, window: BrowserWindow) -> Axis {
        // A bottom sheet fits its lesson. Using that fitted height here can switch
        // the layout back and forth as the text wraps in the narrower column.
        let height = !highlights.isEmpty && window.usesBottomSheet ? window.size.height : space.height
        return height < (feedbackOnly ? 380 : 470) && space.width > 540 ? .horizontal : .vertical
    }

    private var content: some View {
        GeometryReader { space in
            let compact = lessonAxis(in: space.size, window: window) == .horizontal
            if feedbackOnly {
                page(.feedback, size: space.size, compact: compact, top: space.safeAreaInsets.top)
            } else {
                VStack(spacing: 0) {
                    GeometryReader { viewport in
                        if pages.count == 1, let only = pages.first {
                            page(only, size: viewport.size, compact: compact, top: space.safeAreaInsets.top)
                                .frame(width: viewport.size.width, height: viewport.size.height)
                        } else {
                            ScrollViewReader { pager in
                                ScrollView(.horizontal) {
                                    HStack(spacing: 0) {
                                        ForEach(pages, id: \.self) { item in
                                            page(item, size: viewport.size, compact: compact, top: space.safeAreaInsets.top)
                                                .frame(width: viewport.size.width, height: viewport.size.height)
                                                // Scroll position can name a page before its controls reach their tap targets.
                                                .accessibilityHidden(item != step || paging)
                                                .onAppear {
                                                    // Scroll only after Explore has mounted its first target.
                                                    if item == .moveButtons && step == .finish { show(.moveButtons) }
                                                }
                                        }
                                    }
                                    .scrollTargetLayout()
                                }
                                .scrollIndicators(.hidden)
                                .scrollTargetBehavior(.paging)
                                .scrollPosition(id: Binding<Step?>(get: { step }, set: { if let target = $0 { step = target } }),
                                                anchor: highlights.isEmpty ? nil : .center)
                                .onScrollPhaseChange { _, phase in
                                    paging = phase != .idle
                                    if phase == .interacting { swipeStart = step }
                                    // Removing the page during the slide interrupts the return to You’re set.
                                    if phase == .idle && step == .finish { exploring = false }
                                    if phase == .idle, let start = swipeStart {
                                        if step != start { browser.haptics.play(.tap) }
                                        swipeStart = nil
                                    }
                                }
                                .accessibilityScrollAction { edge in
                                    if edge == .leading { move(-1) }
                                    if edge == .trailing { move(1) }
                                }
                                .onAppear {
                                    guard !highlights.isEmpty else { return }
                                    swipeStart = nil
                                    paging = false
                                    pager.settle(on: step)
                                }
                                .onChange(of: viewport.size) { _, _ in
                                    if highlights.isEmpty { pager.settle(on: step) }
                                }
                            }
                            // A split window expanding on Duo invalidates every horizontal offset.
                            // Rebuild the scroll container at its new width, keeping selection here.
                            .id(highlights.isEmpty ? 0 : viewport.size.width)
                        }
                    }
                    // Page by the screen width. Landscape safe-area insets would otherwise
                    // leave part of the neighbouring illustration inside the scroll view.
                    .ignoresSafeArea(.container, edges: .horizontal)
                    navigation
                        .onGeometryChange(for: CGFloat.self) { ceil($0.size.height) } action: { height in
                            if !highlights.isEmpty { navigationHeight = height }
                        }
                        .padding(.leading, compact ? space.size.width * 0.36 : 0)
                }
            }
        }
        .onChange(of: step, initial: true) {
            // The pager mounts neighbouring illustrations before their lesson is shown.
            if step == .feedback { browser.profile.acknowledgeFeedbackTip() }
            if step == .finish && motion == nil && !paging { exploring = false }
        }
        .overlay(alignment: .topTrailing) {
            if highlights.isEmpty { closeButton.padding(12) }
        }
        .foregroundStyle(theme.ink)
        .background {
            if feedbackOnly || !highlights.isEmpty { theme.canvas.ignoresSafeArea() }
            else { theme.startCanvas(sparse: true).ignoresSafeArea() }
        }
        .statusClusterInCorner()
    }

    private var closeButton: some View {
        BrowserControl(dismissing: closeTitle) {
            if highlights.isEmpty { browser.profile.acknowledgeFeedbackTip() }
            dismiss()
        }
        .floatingBrowserControl(in: Circle())
    }

    private var closeTitle: String {
        if !highlights.isEmpty { return "Close What’s New" }
        return feedbackOnly ? "Dismiss feedback tip" : "Skip walkthrough"
    }

    private func page(_ item: Step, size: CGSize, compact: Bool, top: CGFloat) -> some View {
        let width = compact ? size.width * 0.36 : size.width
        // Measure at the final text width, even when the pager first proposes a
        // narrow size during presentation. A transient wrap must not size the sheet.
        let column = compact ? size.width - width : size.width
        let lessonWidth = min(440, max(0, column - 44))
        let fraction = feedbackOnly ? 0.5 : item == .menu || item == .tabs ? 0.26 : 0.33
        let artHeight = if item == .moveButtons {
            // Leave the practice address and the entire drag range above the pager.
            min(320, max(104, size.height * 0.2))
        } else if highlights.isEmpty {
            min(320, max(124, size.height * fraction))
        } else {
            // Budget artwork from the window, never the sheet height it helps determine.
            window.usesBottomSheet ? min(104, max(44, window.size.height * 0.08)) : 104
        }
        let height = compact ? size.height : artHeight
        let layout = compact ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
        return layout {
            illustration(item, width: width, height: height)
                .frame(width: width, height: height)
                .background {
                    theme.horizon(markSize: StartPageMark.side, centerY: height / 2 + top)
                        .frame(width: width, height: height + top + 26)
                        .mask(LinearGradient(colors: [.black, .black, compact ? .clear : .black],
                                             startPoint: .leading, endPoint: .trailing))
                        .offset(y: (26 - top) / 2)
                        .allowsHitTesting(false)
                }
                .background { sideTaps(item, width: size.width) }
            ScrollView {
                lesson(item)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(width: highlights.isEmpty ? nil : lessonWidth, alignment: .center)
                    .frame(maxWidth: 440)
                    .padding(.horizontal, 22)
                    .padding(.vertical, 12)
                    // Measure the intrinsic lesson, before the viewport fills any extra space.
                    .onGeometryChange(for: CGFloat.self) { proxy in
                        guard case .highlight = item, lessonWidth > 0 else { return 0 }
                        return ceil(proxy.size.height + (compact ? 48 : artHeight))
                    } action: { measured in
                        if measured > 0 { pageHeights[item] = measured }
                    }
                    .frame(maxWidth: .infinity, minHeight: compact ? size.height - 48 : size.height - height, alignment: .top)
                    .background { sideTaps(item, width: size.width) }
            }
            .scrollBounceBehavior(.basedOnSize)
            .padding(.top, compact ? 48 : 0)
        }
        .coordinateSpace(name: item)
    }

    @ViewBuilder private func sideTaps(_ item: Step, width: CGFloat) -> some View {
        if !feedbackOnly, steps.count > 1 {
            Color.clear.contentShape(Rectangle())
                .onTapGesture(coordinateSpace: .named(item)) { point in
                    let x = direction == .rightToLeft ? width - point.x : point.x
                    if x < width / 4 { move(-1) }
                    if x > width * 0.75 { move(1) }
                }
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder private func illustration(_ step: Step, width: CGFloat, height: CGFloat) -> some View {
        if case .highlight = step {
            theme.headerMark(size: min(84, height * 0.6))
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        } else if step == .welcome {
            StartPageMark()
        } else if step == .feedback {
            let shown = ToolbarButton.fitting(toolbarButtons.order.pinnedValue, room: ToolbarButton.limit + 1, testFlight: true).shown
            let offset = min(92, max(0, width / 2 - 40))
            ZStack {
                theme.headerMark(size: min(86, offset))
                ToolbarButton.preview(Array(shown.suffix(3)), bar: false, scale: 1, highlight: theme)
                    .padding(5)
                    .foregroundStyle(theme.ink)
                    .floatingBrowserControl()
                    .offset(x: onRight ? offset : -offset)
            }
            .accessibilityHidden(true)
        } else {
            Image(systemName: step.symbol)
                .font(.system(size: 46, weight: .semibold, design: .rounded))
                .contentTransition(motion == nil ? .identity : .symbolEffect(.replace))
                .frame(width: 100, height: 100)
                .floatingBrowserControl(in: Circle())
                .accessibilityHidden(true)
        }
    }

    private var morePreview: some View {
        ToolbarButton.preview([.share, .tabs], bar: false, scale: 0.88, more: true)
            .foregroundStyle(theme.tint)
            .padding(.vertical, 4)
            .floatingBrowserControl()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private func bangText(_ key: String) -> Text {
        Text(verbatim: BangShortcut.inText(key)).fontWeight(.bold).foregroundStyle(theme.tint)
    }

    /// A typed search in a field like the address bar's, and the site it opens.
    private func bangSample(_ typed: LocalizedStringKey, opens site: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                Text(typed).frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .background(theme.paper, in: .rect(cornerRadius: 22))
            Label(site, systemImage: "arrow.turn.down.right")
                .font(.subheadline.weight(.semibold))
                .padding(.leading, 14)
        }
        .multilineTextAlignment(.leading)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func preview(_ kind: ReleaseNotes.Highlight.Preview, active: Bool) -> some View {
        switch kind {
        case .bangs:
            VStack(alignment: .leading, spacing: 18) {
                bangSample("\(bangText("w")) northern lights", opens: "Wikipedia")
                bangSample("dune \(bangText("imdb"))", opens: "IMDb")
            }
            .padding(18)
            .frame(maxWidth: 350)
            .xenonPanel()
        case .profiles:
            let switchSample = {
                withAnimation(motion) { sampleWork.toggle() }
                browser.haptics.play(.tap)
            }
            VStack(spacing: 6) {
                Text("Try switching").font(.subheadline.bold()).foregroundStyle(.secondary)
                ProfileRow(item: .init(id: nil, name: "Personal"), active: !sampleWork, select: switchSample)
                Divider()
                ProfileRow(item: .init(id: nil, name: "Work", symbol: "briefcase"), active: sampleWork, select: switchSample)
            }
            .padding(16)
            .frame(maxWidth: 350)
            .xenonPanel()
        case .feedback:
            ReportStatusPanel(content: .preview)
                .frame(maxWidth: 310, alignment: .leading)
                .padding(18)
                .xenonPanel()
        case .notifications:
            VStack(spacing: 16) {
                Label(SettingsPage.notifications.title, systemImage: SettingsPage.notifications.symbol)
                    .font(.headline).foregroundStyle(theme.tint)
                HStack {
                    Text(NoticeKind.durationTitle)
                    Spacer()
                    BannerDurationPicker().pickerStyle(.menu).labelsHidden()
                }
                Divider()
                NotificationRow(kind: .undoClose)
            }
            .padding(18)
            .frame(maxWidth: 350)
            .xenonPanel()
        case .fullPageScreenshot:
            let action = PageMenuItem.fullPageScreenshot
            if let section = PageMenuItem.sections.first(where: { $0.more.contains(action) }),
               let submenu = section.moreTitle {
                HStack(spacing: 18) {
                    VStack(alignment: .leading, spacing: 12) {
                        Label(ToolbarButton.pageMenu.title, systemImage: ToolbarButton.pageMenu.symbol)
                        Label(submenu, systemImage: section.moreSymbol)
                        Label(action.title, systemImage: action.symbol)
                            .fontWeight(.semibold)
                            .foregroundStyle(theme.tint)
                    }
                    .multilineTextAlignment(.leading)
                    .accessibilityElement(children: .combine)
                    // A miniature article, independent of the current tab and its privacy mode.
                    VStack(alignment: .leading, spacing: 5) {
                        Capsule().fill(theme.tint).frame(width: 36, height: 5)
                        Image(systemName: "mountain.2.fill")
                            .foregroundStyle(theme.tint)
                            .frame(maxWidth: .infinity, minHeight: 32)
                            .background(theme.tint.opacity(0.14), in: .rect(cornerRadius: 5))
                        ForEach(0..<2) { _ in
                            VStack(alignment: .leading, spacing: 4) {
                                ForEach(0..<3) { _ in Capsule().frame(height: 3) }
                                Capsule().frame(width: 28, height: 3)
                            }
                            .foregroundStyle(theme.ink.opacity(0.3))
                        }
                    }
                    .frame(width: 52)
                    .padding(8)
                    .background(theme.paper, in: .rect(cornerRadius: 10))
                    .shadow(color: theme.tint.opacity(0.18), radius: 6, y: 3)
                    .accessibilityHidden(true)
                }
                .padding(16)
                .frame(maxWidth: 350)
                .xenonPanel()
                .allowsHitTesting(false)
            }
        case .unrecordedSites:
            VStack(alignment: .leading, spacing: 12) {
                Text("example.org").font(.headline)
                SiteSettingsPanel.recordingToggle($sampleUnrecorded)
                Divider()
                Label(sampleUnrecorded ? "Hidden from History and Recently Closed" : "Saved to History",
                      systemImage: sampleUnrecorded ? "eye.slash" : "clock")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.leading)
            .padding(18)
            .frame(maxWidth: 350)
            .xenonPanel()
            .animation(motion, value: sampleUnrecorded)
        case .contextualButtons:
            VStack(spacing: 12) {
                HStack(spacing: 24) {
                    ToolbarButton.preview([.share, .tabs], bar: false, scale: 0.7)
                        .floatingBrowserControl()
                    Image(systemName: "arrow.forward").foregroundStyle(.secondary)
                    ToolbarButton.preview([.share, .tabs], bar: false, scale: 0.7,
                                          contextual: contextual.enabled ? [.pauseResume, .stopListening] : [])
                        .floatingBrowserControl()
                        .geometryGroup()
                }
                .frame(height: 124)
                .accessibilityHidden(true)
                contextual.toggle
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .xenonPanel()
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: 350)
            .animation(motion, value: contextual.enabled)
        case .toolbarOverflow:
            let pinned = toolbarButtons.order.pinned
            let options = ToolbarButton.overflow([.search, .bookmarks, .history, .downloads, .favorites,
                                                  .find, .reader, .newTab, .copyLink, .reload, .settings], excluding: pinned)
            HStack(spacing: 18) {
                if !onRight { morePreview }
                VStack(spacing: 0) {
                    ForEach(options.prefix(3)) { button in
                        Toggle(isOn: button.keptInMore(toolbarButtons.binding)) {
                            Label(button.title, systemImage: button.symbol)
                        }
                        .frame(minHeight: 44)
                    }
                }
                .multilineTextAlignment(.leading)
                if onRight { morePreview }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .frame(maxWidth: 350)
            .xenonPanel()
        case .readerAppearance:
            VStack(spacing: 8) {
                ReaderAppearance.PaperPicker(showsSample: true)
            }
            .padding(10)
            .frame(maxWidth: 334)
            .xenonPanel()
        case .trackingLinks:
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 0) {
                    Text("example.com")
                    Text("?utm_source=mail").strikethrough().foregroundStyle(theme.ink.opacity(0.7))
                }
                .font(.system(size: 14, weight: .medium))
                Label("example.com", systemImage: "link")
                    .foregroundStyle(theme.tint)
            }
            .font(.system(size: 16, weight: .semibold, design: .rounded))
            .lineLimit(1).minimumScaleFactor(0.65)
            .padding(18)
            .xenonPanel()
            .shadow(color: theme.tint.opacity(0.22), radius: 14, y: 6)
            .frame(maxWidth: 270)
            .accessibilityHidden(true)
            .allowsHitTesting(false)
        case .toolbarEditor:
            // Always demonstrate a side handle, including for bottom bars and custom layouts without one.
            PracticeBrowser(lesson: .moveButtons, active: active, bar: false, onRight: onRight,
                            hasHandle: true, recall: recall)
                .frame(maxWidth: 334)
        case .hiddenToolbars:
            let pill = recall.style == .addressPill
            BrowserControl.showToolbars(onRight: onRight, size: recall.size, host: pill ? "example.com" : nil) {}
                .frame(maxWidth: pill ? .infinity : nil, minHeight: 52)
                .background { Color.clear.xenonPanel().opacity(pill ? 1 : 0) }
                .accessibilityHidden(true)
                .allowsHitTesting(false)
                .animation(motion, value: recall.style)
        }
    }

    private func lesson(_ item: Step) -> some View {
        VStack(spacing: highlights.isEmpty ? 14 : 10) {
            if !highlights.isEmpty {
                Text("What’s New").font(.subheadline.bold()).foregroundStyle(theme.tint).allowsHitTesting(false)
            }
            Text(item.title)
                .font(.system(highlights.isEmpty ? .largeTitle : .title, design: .rounded, weight: .bold))
                .lineLimit(nil)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            Text(detail(item))
                .font(.body).lineSpacing(3)
                .foregroundStyle(theme.ink.opacity(0.8))
            switch item {
            case .highlight(let highlight):
                let besideSliders = highlight.preview == .hiddenToolbars && highlight.control == .hiddenToolbars
                    && recall.style == .edgeTab
                if !besideSliders { preview(highlight.preview, active: item == step) }
                if let control = highlight.control {
                    VStack(spacing: 8) {
                        switch control {
                        case .hiddenToolbars:
                            pickerRow("Hidden Toolbars", recall.picker)
                            if recall.style == .edgeTab {
                                let trailing = onRight == (direction == .leftToRight)
                                HStack(spacing: 12) {
                                    if besideSliders && !trailing { preview(highlight.preview, active: item == step) }
                                    VStack(spacing: 8) { recall.dimensions(haptics: browser.haptics) }
                                    if besideSliders && trailing { preview(highlight.preview, active: item == step) }
                                }
                            }
                        case .trackingLinks:
                            PrivacyControls.trackingToggle(Bindable(browser)[editing: \.preferences].privacy.stripTrackingParameters)
                        }
                    }
                    .multilineTextAlignment(.leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, control == .hiddenToolbars ? 8 : 16)
                    .xenonPanel()
                    .animation(motion, value: recall.style)
                }
            case .welcome, .toolbars, .tabs, .menu, .moveButtons:
                PracticeBrowser(lesson: item, active: item == step, bar: bar, onRight: onRight,
                                hasHandle: hasHandle || (item == .moveButtons && !bar), recall: recall, style: style)
                    .frame(maxWidth: 334)
                if item == .toolbars {
                    pickerRow("Hide Toolbars", ToolbarHidingPicker(layout: window.layout))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .xenonPanel()
                }
            case .feedback:
                EmptyView()
            case .search:
                VStack(spacing: 12) {
                    pickerRow("Search Engine", enginePicker(Bindable(browser)[editing: \.preferences]))
                    Divider()
                    Toggle("Search Suggestions", isOn: $suggestions)
                }
                .padding(16).xenonPanel()
                let engine = browser.profile.preferences.searchEngine
                Text(engine.suggestionsTemplate == nil ? "\(engine.displayName) has no suggestion address, so nothing is sent as you type."
                     : "Suggestions send what you type to \(engine.displayName). They’re always off in private tabs.")
                    .font(.footnote)
                if browser.profile.preferences.searchEngine == .kagi {
                    Text("Kagi requires a paid account. Sign in from Settings → Search.").font(.footnote)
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
                    pickerRow(SettingsPage.Control.darkPages, darkPagePicker(Binding($darkPages)))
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
                    exploring = true
                }
                .floatingBrowserControl(in: Circle())
            case .bangs:
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(BangShortcut.defaults.filter { ["g", "ddg", "w", "gh"].contains($0.key) }) { bang in
                        Text(verbatim: "!\(bang.key) \(bang.name)")
                    }
                }
                .font(.body.weight(.medium))
                Text("Settings → Search").font(.footnote)
            case .groups:
                Text("Settings → Tab Groups").font(.footnote)
            case .tabLayout:
                pickerRow("Tab Layout", TabLayoutPicker())
                    .padding(16).xenonPanel()
            case .lock:
                PrivateLockToggle()
                    .multilineTextAlignment(.leading)
                    .padding(16).xenonPanel()
            case .website, .links, .customize:
                EmptyView()
            }
        }
        .multilineTextAlignment(.center)
    }

    private func pickerRow(_ title: String, _ picker: some View) -> some View {
        let label = Text(title).accessibilityHidden(true)
        let menu = picker.labelsHidden().pickerStyle(.menu)
            .accessibilityIdentifier(title)
            .frame(minHeight: 44)
        return AdaptiveStack(columnSpacing: 4) { row in
            label
            if row { Spacer(minLength: 8) }
            menu.fixedSize(horizontal: row, vertical: !row)
        }
        .frame(maxWidth: .infinity)
    }

    private var index: Int { steps.firstIndex(of: step) ?? 0 }

    private func move(_ distance: Int) {
        let target = index + distance
        guard distance != 0 else { return }
        if step == .moveButtons && target == -1 {
            show(.finish)
        } else if steps.indices.contains(target) {
            show(steps[target])
        }
    }

    private func show(_ destination: Step) {
        withAnimation(motion) { step = destination }
        browser.haptics.play(.tap)
    }

    private var navigation: some View {
        let final = step == steps.last
        let first = index == 0 && step != .moveButtons
        let finish = highlights.isEmpty ? "Finish walkthrough" : "Finish What’s New"
        return HStack(spacing: highlights.isEmpty ? nil : 0) {
            if !highlights.isEmpty { closeButton }
            BrowserControl(title: "Back", symbol: "chevron.backward", feedback: .actionOwned) { move(-1) }
                .floatingBrowserControl(in: Circle())
                .padding(6)
                .opacity(first ? 0 : 1)
                .disabled(first)
                .accessibilityHidden(first)
            Spacer(minLength: 0)
            HStack(spacing: 0) {
                ForEach(steps, id: \.self) { item in
                    Capsule().fill(item == step ? theme.tint : theme.ink.opacity(0.25))
                        .frame(width: item == step ? 20 : 7, height: 7)
                        .frame(maxWidth: 26, minHeight: 44)
                }
            }
            .animation(motion, value: step)
            .contentShape(Rectangle())
            .overlay {
                GeometryReader { area in
                    Color.clear.contentShape(Rectangle()).onTapGesture { point in
                        let x = direction == .rightToLeft ? area.size.width - point.x : point.x
                        move(Int(x * CGFloat(steps.count) / area.size.width) - index)
                    }
                }
            }
            .accessibilityElement()
            .accessibilityLabel("Step \(index + 1) of \(steps.count)")
            .accessibilityAdjustableAction { move($0 == .increment ? 1 : -1) }
            Spacer(minLength: 0)
            BrowserControl(title: final ? finish : "Next",
                           symbol: final ? "checkmark" : "arrow.forward",
                           feedback: final ? .automatic : .actionOwned) {
                if final { dismiss() } else { move(1) }
            }
            .foregroundStyle(.white)
            .padding(6)
            .background(theme.badgeGradient(isPrivate: false), in: Circle())
        }
        .padding(.horizontal, highlights.isEmpty ? 22 : 12)
        .padding(.vertical, 12)
        .frame(maxWidth: 464)
    }

    /// ToolbarPreview scales an entire window for Settings. Here the controls need full-size
    /// touch targets and sample content, without a BrowserTab or any page actions.
    private struct PracticeBrowser: View {
        @Environment(BrowserStore.self) private var browser
        @Environment(\.browserTheme) private var theme
        @Environment(\.browserAnimation) private var motion
        @Environment(\.layoutDirection) private var direction
        @Environment(\.browserWindow) private var window
        let lesson: Step
        let active: Bool
        let bar: Bool
        let onRight: Bool
        let hasHandle: Bool
        let recall: HiddenToolbarPreferences
        var style = BrowserStyle.xenon

        @State private var alternate = false
        @State private var hidden = false
        @State private var expanded = false
        private static let samples = ["xenonbrowser.com", "example.org", "example.net"]
        @State private var tabs = samples
        @State private var selected: PageMenuItem?
        @State private var touched = false
        @State private var demonstrated = false
        @State private var offset: CGFloat = 0
        @State private var movingTab: String?
        @State private var frames: [String: CGRect] = [:]
        @GestureState private var vertical: CGFloat = 0
        @GestureState private var dragging = false
        @State private var dragCenter: CGPoint?
        @State private var practiceRight: Bool?
        @State private var practiceButtons = ToolbarButton.Order("handle,tabs")
        @State private var customizing = false
        @State private var fraction = 0.5

        private var trailing: Bool { onRight == (direction == .leftToRight) }
        private var host: String {
            if lesson == .tabs { return tabs.first ?? Self.samples[0] }
            return Self.samples[alternate ? 1 : 0]
        }

        var body: some View {
            VStack(spacing: 8) {
                if lesson == .tabs && expanded {
                    stack
                } else if lesson == .menu && expanded {
                    menu
                }
                if lesson == .moveButtons && !bar {
                    movableButtons
                } else if lesson == .toolbars || lesson == .tabs || lesson == .moveButtons {
                    controls
                } else {
                    address
                }
            }
            .padding(.vertical, 6)
            .contentShape(Rectangle())
            .coordinateSpace(name: lesson.title)
            // TabPan takes precedence over the enclosing horizontal pager, including
            // swipes in a direction where this lesson has no action.
            // Stop the hint at touch-down without a second drag competing for the swipe.
            .gesture(TabPan(axis: .horizontal, browsing: true, enabled: lesson != .moveButtons,
                            onTouch: { touched = true }, action: pan))
            .geometryGroup()
            .animation(motion, value: expanded)
            .animation(motion, value: hidden)
        }

        private var address: some View {
            HStack(spacing: 0) {
                if lesson == .menu {
                    BrowserControl(title: "Practice page menu", symbol: ToolbarButton.pageMenu.symbol) {
                        expanded.toggle()
                    }
                    .overlay { hint() }
                } else {
                    Image(systemName: ToolbarButton.pageMenu.symbol)
                        .frame(width: 44).accessibilityHidden(true)
                }
                let domain = Text(verbatim: host)
                    .font(.callout.weight(.medium))
                    .lineLimit(1).minimumScaleFactor(0.7)
                    .frame(maxWidth: .infinity)
                if lesson == .welcome {
                    domain.offset(x: offset).clipped()
                        .accessibilityAdjustableAction { switchTab(forward: $0 == .increment) }
                } else {
                    domain
                }
                Image(systemName: "arrow.clockwise")
                    .frame(width: 44).accessibilityHidden(true)
            }
            .padding(.horizontal, 4)
            .frame(minHeight: 50)
            .floatingBrowserControl()
            .overlay {
                if lesson == .welcome { hint(x: direction == .leftToRight ? -90 : 90) }
            }
        }

        private var movableButtons: some View {
            GeometryReader { pane in
                let right = practiceRight ?? onRight
                let row = BrowserLayout.addressFrame(pane: pane.size, lane: nil, atTop: false)
                let pill = BrowserLayout.pillFrame(onRight: right, fraction: fraction, pane: pane.size,
                                                   address: row, buttons: 1)
                let top = BrowserLayout.pillFrame(onRight: false, fraction: 0, pane: pane.size, address: row, buttons: 1)
                let bottom = BrowserLayout.pillFrame(onRight: true, fraction: 1, pane: pane.size, address: row, buttons: 1)
                address
                    .position(x: row.midX, y: row.midY)
                let placement = BrowserLayout.controls(pane: pane.size, lane: nil, addressAtTop: false,
                                                       atBottom: false, beside: false, onRight: right,
                                                       fraction: fraction, handle: true) { _, _ in 1 }
                let shift = dragCenter.map { CGSize(width: $0.x - pill.midX, height: $0.y - pill.midY) }
                ToolbarEditor(order: $practiceButtons, pane: pane.size, placement: placement, editing: customizing,
                              drag: shift ?? .zero, done: {
                                  withAnimation(motion) { customizing = false }
                                  browser.haptics.play(.close)
                              }) {
                    buttonContents
                        .contentShape(Rectangle())
                        .accessibilityElement(children: .ignore)
                        .accessibilityAction(named: "Customize Toolbar", practiceCustomization)
                        .modifier(ToolbarHandleAccessibility(onRight: right, fraction: fraction,
                                                             move: { place(right, at: $0) },
                                                             switchEdge: { place(!right, at: fraction) }))
                        .simultaneousGesture(DragGesture(minimumDistance: 10, coordinateSpace: .global)
                            .updating($dragging) { _, held, _ in held = true }
                            .onChanged { value in
                                dragCenter = CGPoint(
                                    x: min(bottom.midX, max(top.midX, pill.midX + value.translation.width)),
                                    y: min(bottom.midY, max(top.midY, pill.midY + value.translation.height))
                                )
                            }
                            .onEnded { value in
                                guard !customizing else { return }
                                let point = CGPoint(x: pill.midX + value.translation.width, y: pill.midY + value.translation.height)
                                let rest = BrowserLayout.pillRest(droppedAt: point, pane: pane.size, address: row, buttons: 1)
                                place(rest.onRight, at: rest.fraction)
                            })

                        // The gesture resets before the snap completes. Animate from the last
                        // displayed center, including when a drag is cancelled.
                        .onChange(of: dragging) {
                            if !dragging { withAnimation(motion) { dragCenter = nil } }
                        }
                }
            }
            .frame(height: 224)
        }

        private func practiceCustomization() {
            practiceButtons = ToolbarButton.Order("handle,tabs")
            withAnimation(motion) { customizing = true }
            browser.haptics.play(.open)
        }

        private func place(_ right: Bool, at height: Double) {
            let moved = right != (practiceRight ?? onRight) || height != fraction
            withAnimation(motion) {
                dragCenter = nil
                practiceRight = right
                fraction = height
            }
            if moved { browser.haptics.play(.tap) }
        }

        private var controls: some View {
            let layout = bar ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
            return Group {
                if hidden {
                    let pill = style.hidden(recall.style) == .addressPill
                    HStack(spacing: 0) {
                        if pill || trailing { Spacer() }
                        BrowserControl.showToolbars(onRight: onRight, size: recall.size, host: pill ? host : nil,
                                                    action: browser.haptics.action { hidden = false })
                            .help("Show toolbars")
                        if pill || !trailing { Spacer() }
                    }
                    .accessibilityElement(children: .contain)
                } else {
                    layout {
                        if !bar && !trailing { buttons }
                        address
                        if bar || trailing { buttons }
                    }
                }
            }
            .frame(minHeight: bar ? 110 : hasHandle ? 96 : 140)
            .contentShape(Rectangle())
            .highPriorityGesture(DragGesture(minimumDistance: 12)
                .updating($vertical) { value, shift, _ in
                    if abs(value.translation.height) > abs(value.translation.width) {
                        shift = value.translation.height
                    }
                }
                .onEnded { value in
                    let delta = value.translation
                    guard lesson == .toolbars, !hidden, abs(delta.height) > abs(delta.width) else { return }
                    if bar && delta.height > 30 ||
                        delta.height < -30 && ToolbarHiding.current(folded: window.layout == .compact) != .never {
                        hide()
                    }
                }, isEnabled: lesson == .toolbars)
        }

        private var buttonContents: some View {
            let layout = bar ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
            return layout {
                if hasHandle {
                    if lesson == .toolbars {
                        Button(action: hide) {
                            ToolbarButton.preview([.handle], bar: false, scale: 1)
                        }
                        .buttonStyle(BrowserIconButtonStyle())
                        .accessibilityLabel("Hide toolbars")
                        .help("Hide toolbars")
                        .overlay { hint() }
                    } else if lesson == .moveButtons {
                        ToolbarButton.preview([.handle], bar: false, scale: 1)
                            .contentShape(Rectangle())
                            .toolbarHold(practiceCustomization)
                            .overlay { hint() }
                    } else {
                        ToolbarButton.preview([.handle], bar: false, scale: 1).accessibilityHidden(true)
                    }
                }
                if bar || !hasHandle {
                    ToolbarButton.preview([.backForward, .share], bar: bar, scale: 1).accessibilityHidden(true)
                }
                if lesson == .tabs {
                    Button(action: browser.haptics.toolbarAction(.tabs) {
                        expanded.toggle()
                    }) {
                        ToolbarButton.tabCount(String(tabs.count))
                    }
                    .buttonStyle(BrowserIconButtonStyle())
                    .accessibilityLabel(ToolbarButton.tabs.title)
                    .accessibilityValue(String(tabs.count))
                    .help(ToolbarButton.tabs.title)
                    .overlay { hint() }
                } else {
                    ToolbarButton.tabCount("3").frame(width: 44, height: 44).accessibilityHidden(true)
                }
            }
        }

        private var buttons: some View {
            buttonContents
            .padding(4)
            .floatingBrowserControl()
            .overlay {
                if lesson == .toolbars && !hasHandle {
                    hint(x: bar ? 0 : onRight ? 44 : -44, y: bar ? 42 : 0)
                }
            }
            .geometryGroup()
            .offset(x: !bar && lesson == .toolbars ? offset : 0, y: bar ? max(0, vertical) : 0)
        }

        private var stack: some View {
            VStack(spacing: 0) {
                ForEach(tabs, id: \.self) { site in
                    Label(site, systemImage: "globe")
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .xenonPanel(radius: 16)
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(lesson.title)) } action: {
                            frames[site] = $0
                        }
                        .offset(x: movingTab == site ? offset : 0)
                        .accessibilityAction(named: "Close tab") { close(site) }
                }
            }
            .clipShape(.rect(cornerRadius: 16))
        }

        private var menu: some View {
            let items: [PageMenuItem] = [.reader, .find, .translate, .share, .readingList, .shields]
            return VStack(spacing: 0) {
                ForEach(items) { item in
                    Button(action: browser.haptics.action {
                        withAnimation(motion) { selected = item }
                    }) {
                        Label(item.title, systemImage: item.symbol)
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .padding(.horizontal, 14)
                            .background(selected == item ? theme.tint.opacity(0.18) : .clear, in: .rect(cornerRadius: 12))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected == item ? .isSelected : [])
                }
            }
            .padding(4)
            .floatingBrowserControl(in: .rect(cornerRadius: 18))
        }

        private func pan(start: CGPoint, distance: CGFloat, speed: CGFloat, ended: Bool) {
            if !ended {
                if lesson == .tabs, expanded, movingTab == nil {
                    movingTab = tabs.first { frames[$0]?.contains(start) == true }
                }
                offset = distance
                return
            }
            withAnimation(motion) {
                if lesson == .welcome, abs(distance) >= 50 {
                    switchTab(forward: (distance < 0) == (direction == .leftToRight))
                } else if lesson == .toolbars, !bar, !hidden, (onRight ? distance : -distance) > 30 {
                    hide()
                } else if let site = movingTab, abs(distance) > 70 || abs(speed) > 600 {
                    close(site)
                    return
                }
                offset = 0
                movingTab = nil
            }
        }

        private func close(_ site: String) {
            guard tabs.contains(site) else { return }
            movingTab = site
            browser.haptics.play(.swipeOrBulkClose)
            withAnimation(motion) { offset = offset > 0 ? 360 : -360 } completion: {
                withAnimation(motion) {
                    tabs.removeAll { $0 == site }
                    if tabs.isEmpty {
                        expanded = false
                        tabs = Self.samples
                    }
                    movingTab = nil
                    offset = 0
                }
            }
        }

        private func switchTab(forward: Bool) {
            guard forward != alternate else { return }
            alternate = forward
            browser.haptics.play(.tap)
        }

        private func hide() {
            hidden = true
            browser.haptics.play(.tap)
        }

        @ViewBuilder private func hint(x: CGFloat = 0, y: CGFloat = 0) -> some View {
            if active && !touched {
                Circle().fill(theme.tint.opacity(0.65))
                    .overlay { Circle().stroke(.white, lineWidth: 2) }
                    .frame(width: 22, height: 22)
                    .scaleEffect(demonstrated ? 0.65 : 1)
                    .offset(x: demonstrated ? x / 2 : -x / 2, y: demonstrated ? y : 0)
                    .opacity(demonstrated ? 0 : 1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .onAppear {
                        if motion != nil && !demonstrated {
                            withAnimation(.easeInOut(duration: 1.1).delay(0.5)) { demonstrated = true }
                        }
                    }
            }
        }
    }
}
