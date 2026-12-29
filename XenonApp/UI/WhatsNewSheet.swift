import SwiftUI
import XenonCore

/// The highlights of an update, over the page it opened on or replayed from Settings → About.
struct WhatsNewSheet: View {
    @Environment(BrowserStore.self) private var browser
    @Environment(\.browserTheme) private var theme
    @Environment(\.browserAnimation) private var motion
    @Environment(\.dismiss) private var dismiss
    @Environment(\.browserWindow) private var window
    @Environment(\.layoutDirection) private var direction
    @AppStorage(ToolbarOptions.rightKey) private var onRight = true
    private var toolbarButtons = ToolbarButtonPreferences()
    private var recall = HiddenToolbarPreferences()
    private var contextual = ContextualButtonPreferences()
    @State private var sampleUnrecorded = true
    @State private var sampleWork = false
    @ScaledMetric(relativeTo: .body) private var highlightLimit: CGFloat = 740
    @State private var pageHeights: [ReleaseNotes.Highlight: CGFloat] = [:]
    @State private var navigationHeight: CGFloat = 0
    private let highlights: [ReleaseNotes.Highlight]
    @State private var position: WalkthroughPosition<ReleaseNotes.Highlight>

    /// Nothing to show without a highlight.
    init?(highlights: [ReleaseNotes.Highlight]) {
        let highlights = highlights.filter(\.isAvailable)
        guard let first = highlights.first else { return nil }
        self.highlights = highlights
        _position = State(initialValue: WalkthroughPosition(page: first))
    }

    var body: some View {
        let folded = window.division != nil
        let bottom = window.usesBottomSheet && !folded
        // Freeze the outgoing height during a swipe. Resize from the bottom up
        // so Close, Back and Next never travel with the top of the sheet.
        let height = pageHeights[position.swipeStart ?? position.page].map { $0 + navigationHeight }
        content
            .frame(maxWidth: bottom || folded ? .infinity : 580,
                   maxHeight: folded ? .infinity : bottom ? height : max(740, highlightLimit))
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

    func lessonAxis(in space: CGSize, window: BrowserWindow) -> Axis {
        // A bottom sheet fits its lesson. Using that fitted height here can switch
        // the layout back and forth as the text wraps in the narrower column.
        let height = window.usesBottomSheet ? window.size.height : space.height
        return CGSize(width: space.width, height: height).standsLessonBesideArtwork() ? .horizontal : .vertical
    }

    private var content: some View {
        WalkthroughSurface(division: window.division) { space in
            let room = {
                var room = space
                if room.regions == nil { room.compact = lessonAxis(in: space.size, window: window) == .horizontal }
                return room
            }()
            VStack(spacing: 0) {
                WalkthroughPager(position: $position, pages: highlights, rebuilds: true, move: move) { item, size in
                    page(item, size: size, room: room)
                }
                HStack(spacing: 0) {
                    BrowserControl(dismissing: "Close What’s New") { dismiss() }
                        .floatingBrowserControl(in: Circle())
                    WalkthroughNavigation(page: position.page, pages: highlights, hasEarlier: position.page != highlights.first,
                                          finish: "Finish What’s New", spacing: 0, move: move)
                }
                .padding(12)
                .frame(maxWidth: 464)
                .onGeometryChange(for: CGFloat.self) { ceil($0.size.height) } action: { navigationHeight = $0 }
                .padding(room.footerInsets(direction))
            }
        }
        .foregroundStyle(theme.ink)
        .background { theme.canvas.ignoresSafeArea() }
        .statusClusterInCorner()
    }

    private func move(_ distance: Int) {
        let target = (highlights.firstIndex(of: position.page) ?? 0) + distance
        guard distance != 0, highlights.indices.contains(target) else { return }
        withAnimation(motion) { position.page = highlights[target] }
        browser.haptics.play(.tap)
    }

    private func page(_ highlight: ReleaseNotes.Highlight, size: CGSize, room: WalkthroughRoom) -> some View {
        let turn: ((Int) -> Void)? = highlights.count > 1 ? { move($0) } : nil
        return WalkthroughPage(
            size: size, room: room,
            // Budget artwork from the window, never the sheet height it helps determine.
            artHeight: window.usesBottomSheet ? min(104, max(44, window.size.height * 0.08)) : 104,
            move: turn,
            measured: { pageHeights[highlight] = $0 }
        ) { art in
            theme.headerMark(size: min(84, art.height * 0.6))
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        } lesson: {
            lesson(highlight)
        }
    }

    private func lesson(_ highlight: ReleaseNotes.Highlight) -> some View {
        VStack(spacing: 10) {
            Text("What’s New").font(.subheadline.bold()).foregroundStyle(theme.tint).allowsHitTesting(false)
            WalkthroughHeading(title: highlight.title, detail: highlight.detail, size: .title)
            let besideSliders = highlight.preview == .hiddenToolbars && highlight.control == .hiddenToolbars
                && recall.style == .edgeTab
            if !besideSliders { preview(highlight.preview, active: highlight == position.page) }
            if let control = highlight.control {
                VStack(spacing: 8) {
                    switch control {
                    case .hiddenToolbars:
                        WalkthroughPickerRow("Hidden Toolbars", recall.picker)
                        if recall.style == .edgeTab {
                            let trailing = onRight == (direction == .leftToRight)
                            HStack(spacing: 12) {
                                if besideSliders && !trailing { preview(highlight.preview, active: highlight == position.page) }
                                VStack(spacing: 8) { recall.dimensions(haptics: browser.haptics) }
                                if besideSliders && trailing { preview(highlight.preview, active: highlight == position.page) }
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
        }
        .multilineTextAlignment(.center)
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
        case .settingsGroups:
            VStack(alignment: .leading, spacing: 10) {
                ForEach(SettingsPage.groups, id: \.title) { group in
                    Label {
                        Text(group.title)
                    } icon: {
                        if let first = group.pages.first {
                            XenonTheme.glyph(first.symbol, color: theme.primary, styled: true)
                        }
                    }
                }
            }
            .font(.body.weight(.medium))
            .multilineTextAlignment(.leading)
            .padding(18)
            .frame(maxWidth: 350, alignment: .leading)
            .xenonPanel()
            .allowsHitTesting(false)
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
}
