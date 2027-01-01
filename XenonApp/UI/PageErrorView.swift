import SwiftUI
import UIKit
import XenonCore

/// Reader and the error page cover WebKit's own history gestures. Use the original tab's
/// history for both. Like the native Back and Forward gestures, these are silent.
struct PageHistorySwipe: ViewModifier {
    @Environment(\.browserAnimation) private var motion
    @ObservedObject var tab: BrowserTab
    let error: PageError?
    @State private var paneWidth: CGFloat = 0
    @GestureState(resetTransaction: Transaction(animation: .spring(.browser))) private var drag: CGFloat = 0
    @State private var leaving: CGFloat?

    func body(content: Content) -> some View {
        let enabled = error != nil ? tab.canGoBack : tab.pageError == nil && tab.reader.isReader && (tab.canGoBack || tab.canGoForward)
        content
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { paneWidth = $0 }
            .geometryGroup()
            .offset(x: motion == nil ? 0 : leaving ?? drag)
            .simultaneousGesture(swipe, isEnabled: enabled)
    }

    private func pull(_ value: DragGesture.Value) -> CGFloat {
        let shift = value.translation
        guard abs(shift.width) > abs(shift.height), leaving == nil else { return 0 }
        if shift.width > 0, value.startLocation.x < 24, tab.canGoBack { return shift.width }
        if shift.width < 0, value.startLocation.x > paneWidth - 24, error == nil, tab.canGoForward { return shift.width }
        return 0
    }

    private var swipe: some Gesture {
        DragGesture(minimumDistance: 10)
            .updating($drag) { value, shift, _ in shift = pull(value) }
            .onEnded { value in
                let distance = pull(value)
                let direction: CGFloat = distance > 0 ? 1 : -1
                guard distance != 0, direction * value.predictedEndTranslation.width > paneWidth / 2 else { return }
                let reader = tab.reader.webView
                let departure = tab.departures
                @MainActor func navigate() {
                    guard tab.departures == departure, tab.pageError == error, tab.reader.webView === reader,
                          !tab.isPrivateLocked(), tab.isDisplayedInWindow() else { return }
                    if direction > 0 { tab.goBack() } else { tab.goForward() }
                }
                guard motion != nil else { return navigate() }
                leaving = distance
                withAnimation(motion) { leaving = direction * paneWidth } completion: {
                    leaving = nil
                    navigate()
                }
            }
    }
}

/// Native Xenon error page over a theme-aware ground, tailored per failure kind via one shared split-glass
/// artwork renderer and an opt-in Ion Drift mini-game on Offline and Timed Out states.
struct PageErrorView: View {
    @Environment(BrowserStore.self) private var browser
    @Environment(\.showSheet) private var show
    @Environment(\.colorScheme) private var scheme
    @Environment(\.browserTheme) private var theme
    @Environment(\.browserAnimation) private var motion
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.pagesCovered) private var isCovered
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.pageControls) private var controls
    @ObservedObject var tab: BrowserTab
    let error: PageError
    var margins = EdgeInsets()

    @State private var drift = IonDriftSession()
    @State private var stageWidth: CGFloat = 320
    @State private var showDetails = false
    @State private var copiedDetails = false
    @State private var isPageTapDown = false
    private static let stageHeight: CGFloat = 200

    private var palette: PageErrorPalette {
        PageErrorPalette.resolve(kind: error.kind, theme: theme, isLight: scheme == .light)
    }

    private var descriptor: PageErrorDescriptor {
        PageErrorDescriptor.descriptor(for: error.kind)
    }

    private var quiet: Color {
        palette.ink.opacity(0.68)
    }

    static func stageSchedule(for phase: IonDriftGame.Phase, active: Bool, covered: Bool) -> AnimationTimelineSchedule {
        .animation(minimumInterval: 1.0 / 60, paused: !active || covered || phase != .playing)
    }

    private var spaceShortcutEnabled: Bool {
        error.allowsMiniGame && !tab.editingAddress && !isCovered
    }

    var body: some View {
        // In a short pane the illustration can otherwise push every recovery action below the fold.
        GeometryReader { space in
            let wide = space.size.width >= 510 && space.size.height < 460 && !typeSize.isAccessibilitySize
            let layout = wide ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 12))
            ScrollView {
                layout {
                    stageSection
                        .frame(width: wide ? max(240, min(300, space.size.width * 0.4)) : nil)
                    recovery(sideBySide: wide)
                }
                .padding(.vertical, wide ? 10 : 18)
                .frame(maxWidth: wide ? 820 : 520)
                .frame(maxWidth: .infinity, minHeight: wide ? space.size.height : nil)
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollDismissesKeyboard(.immediately)
            .scrollDisabled(drift.game.phase == .playing)
            .clipped()
            .foregroundStyle(palette.ink)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        guard drift.game.phase == .playing, !isPageTapDown else { return }
                        isPageTapDown = true
                        handleStageTap()
                    }
                    .onEnded { _ in
                        isPageTapDown = false
                    },
                isEnabled: drift.game.phase == .playing
            )
        }
        .padding(controls[tab.id]?.insets ?? EdgeInsets())
        .padding(margins)
        .background { PageErrorGround(palette: palette) }
        .modifier(PageHistorySwipe(tab: tab, error: error))
        .background {
            if spaceShortcutEnabled {
                Button("Drift") { handleStageTap() }
                    .keyboardShortcut(.space, modifiers: [])
                    .opacity(0)
                    .accessibilityHidden(true)
            }
        }
        .onAppear {
            drift.syncBestScore(tab.ionDriftBestScore)
        }
        .onChange(of: tab.id) { _, _ in
            resetTransientState()
        }
        .onChange(of: error) { _, _ in
            resetTransientState()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active, drift.game.phase == .playing {
                drift.reset(bestScore: tab.ionDriftBestScore)
            }
        }
        .onChange(of: isCovered) { _, covered in
            if covered, drift.game.phase == .playing {
                drift.reset(bestScore: tab.ionDriftBestScore)
            }
        }
        .onChange(of: drift.game.phase) { _, phase in
            tab.isPlayingIonDrift = phase == .playing
            if phase != .playing {
                isPageTapDown = false
            }
        }
        .onDisappear {
            copiedDetails = false
            isPageTapDown = false
            drift.reset(bestScore: tab.ionDriftBestScore)
            tab.isPlayingIonDrift = false
        }
    }

    private func resetTransientState() {
        showDetails = false
        copiedDetails = false
        isPageTapDown = false
        drift.reset(bestScore: tab.ionDriftBestScore)
    }

    private var stageSection: some View {
        VStack(spacing: 2) {
            ZStack {
                let stage = TimelineView(Self.stageSchedule(for: drift.game.phase, active: scenePhase == .active,
                                                            covered: isCovered)) { timeline in
                    IonDriftStageCanvas(
                        kind: error.kind,
                        date: timeline.date,
                        game: drift.game,
                        isLight: scheme == .light,
                        reduceMotion: reduceMotion
                    )
                    .onChange(of: timeline.date) { oldDate, newDate in
                        drift.advance(
                            from: oldDate,
                            to: newDate,
                            width: Double(stageWidth),
                            height: Double(Self.stageHeight)
                        ) { newBest in
                            tab.recordIonDriftBestScore(newBest)
                        }
                    }
                }
                .contentShape(Rectangle())
                .gesture(
                    TapGesture().onEnded { handleStageTap() },
                    isEnabled: drift.game.phase != .playing
                )
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(stageAccessibilityLabel)
                .accessibilityIdentifier("PageErrorStage")

                if error.allowsMiniGame {
                    stage.accessibilityAddTraits(.isButton)
                        .accessibilityHint("Double-tap to play Ion Drift")
                        .accessibilityAction { handleStageTap() }
                } else {
                    stage.accessibilityAddTraits(.isImage)
                }

                if drift.game.phase != .idle {
                    VStack {
                        HStack {
                            HStack(spacing: 10) {
                                Text("HI \(String(format: "%03d", drift.game.bestScore))")
                                    .foregroundStyle(quiet)
                                Text(String(format: "%03d", drift.game.displayScore))
                                    .fontWeight(.semibold)
                                    .foregroundStyle(palette.ink)
                            }
                            .font(.caption2.monospaced())
                            .accessibilityElement(children: .combine)
                            .accessibilityIdentifier("IonDriftScore")
                            Spacer()
                        }
                        .padding(.horizontal, 18)
                        .padding(.top, 8)
                        Spacer()
                    }
                    .allowsHitTesting(false)
                }
            }
            .frame(height: Self.stageHeight)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
                if width > 0 { stageWidth = width }
            }

            if error.allowsMiniGame {
                if drift.game.phase == .playing {
                    Text("Tap anywhere to drift")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(palette.ink.opacity(0.56))
                        .frame(minHeight: 44)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                } else {
                    Button(action: handleStageTap) {
                        HStack(spacing: 7) {
                            Image(systemName: drift.game.phase == .gameOver ? "arrow.clockwise" : "play.fill")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(palette.primaryForeground)
                                .frame(width: 20, height: 20)
                                .background(palette.accent, in: Circle())
                            Text(drift.game.phase == .gameOver
                                 ? "Play Again · Score \(drift.game.displayScore)"
                                 : "Play Ion Drift")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(palette.ink.opacity(0.92))
                        }
                        .padding(.leading, 8)
                        .padding(.trailing, 14)
                        .frame(minHeight: 36)
                        .floatingBrowserControl(in: Capsule())
                        .overlay(Capsule().stroke(palette.badgeBorder, lineWidth: 1))
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("IonDriftCue")
                    // The stage owns the same play and replay action for VoiceOver.
                    .accessibilityHidden(true)
                }
            }
        }
    }

    private func recovery(sideBySide: Bool) -> some View {
        VStack(spacing: 12) {
            badgePill

            VStack(spacing: 9) {
                Text(error.title)
                    .font(.title2.weight(.semibold))
                    .multilineTextAlignment(.center)
                    .accessibilityIdentifier("PageErrorTitle")

                if let host = error.host, !host.isEmpty {
                    hostPill(host)
                }

                Text(error.reason)
                    .font(.subheadline)
                    .foregroundStyle(quiet)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, sideBySide ? 12 : 24)

            actionRow
                .padding(.top, 6)

            detailsDisclosure
                .padding(.horizontal, sideBySide ? 12 : 24)
        }
        .frame(maxWidth: .infinity)
    }

    private var badgePill: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(palette.accent)
                .frame(width: 6, height: 6)
                .shadow(color: palette.accent.opacity(0.65), radius: 4)
                .accessibilityHidden(true)
            Text(error.badge)
                .font(.caption2.monospaced().weight(.medium))
                .foregroundStyle(palette.accent)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(palette.badgeFill, in: Capsule())
        .overlay(Capsule().stroke(palette.badgeBorder, lineWidth: 1))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("PageErrorBadge")
        .accessibilityHidden(true)
    }

    private func hostPill(_ host: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: descriptor.hostSymbol)
                .font(.caption.weight(.medium))
                .foregroundStyle(palette.accent)
                .accessibilityHidden(true)
            Text(host)
                .font(.footnote.monospaced())
                .foregroundStyle(palette.ink.opacity(0.92))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("PageErrorHost")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(palette.glassFill, in: Capsule())
        .overlay(Capsule().stroke(palette.glassBorder, lineWidth: 1))
    }

    private var stageAccessibilityLabel: String {
        guard error.allowsMiniGame else { return error.title }
        switch drift.game.phase {
        case .idle: return "Ion Drift mini-game"
        case .playing: return "Ion Drift score \(drift.game.displayScore)"
        case .gameOver: return "Ion Drift game over, score \(drift.game.displayScore)"
        }
    }

    private func handleStageTap() {
        guard error.allowsMiniGame else { return }
        drift.tap(width: Double(stageWidth), height: Double(Self.stageHeight))
    }

    private var resolvedActions: PageErrorActions {
        PageErrorActions.resolve(
            error: error,
            canRetry: error.allowsRetry,
            canGoBack: tab.canGoBack,
            hasReadingList: !browser.profile.readingList.isEmpty
        )
    }

    private var actionRow: some View {
        let actions = resolvedActions
        let stack = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: 10))
            : AnyLayout(HStackLayout(spacing: 10))
        return stack {
            if let primary = actions.primary {
                primaryAction(primary)
            }
            if !actions.secondary.isEmpty {
                HStack(spacing: 10) {
                    ForEach(actions.secondary, id: \.self) { action in
                        secondaryAction(action)
                    }
                }
            }
        }
    }

    private func primaryAction(_ kind: PageErrorActionKind) -> some View {
        let activate = browser.haptics.action(kind.feedback) { perform(kind) }
        return Button(action: activate) {
            HStack(spacing: 6) {
                Image(systemName: kind.symbol)
                    .font(.subheadline.weight(.semibold))
                Text(kind.title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(palette.primaryForeground)
            .padding(.horizontal, 18)
            .frame(minHeight: 44)
            .background(palette.primaryButtonGradient, in: Capsule())
            .overlay(Capsule().stroke(.white.opacity(scheme == .dark ? 0.22 : 0.30), lineWidth: 0.75))
            .shadow(color: palette.accent.opacity(0.32), radius: 10, y: 4)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(kind.title)
        .accessibilityIdentifier("PageErrorPrimaryAction")
    }

    private func secondaryAction(_ kind: PageErrorActionKind) -> some View {
        BrowserControl(title: kind.title, symbol: kind.symbol, feedback: kind.feedback) {
            perform(kind)
        }
        .floatingBrowserControl(in: Circle())
    }

    private func perform(_ action: PageErrorActionKind) {
        switch action {
        case .retry, .reload:
            tab.retryFailedNavigation()
        case .goBack:
            tab.goBack()
        case .closeTab:
            browser.tabManager.close(tab)
        case .search:
            if let query = error.searchQuery {
                browser.search(query, in: tab)
                browser.haptics.play(.tap)
            }
        case .editAddress:
            tab.wantsAddressFocus = true
        case .readingList:
            show(.reading, tab)
        }
    }

    private var detailsDisclosure: some View {
        VStack(spacing: 8) {
            Button {
                withAnimation(motion) {
                    showDetails.toggle()
                    if !showDetails {
                        copiedDetails = false
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Text("Details")
                    Image(systemName: "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .rotationEffect(.degrees(showDetails ? 180 : 0))
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(quiet)
                .padding(.horizontal, 12)
                .browserTapTarget()
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("PageErrorDetailsToggle")

            if showDetails {
                VStack(spacing: 6) {
                    VStack(spacing: 6) {
                        Divider()
                        ForEach(error.details, id: \.label) { row in
                            HStack(alignment: .top, spacing: 12) {
                                Text(row.label)
                                    .foregroundStyle(quiet)
                                Spacer(minLength: 0)
                                Text(row.value)
                                    .multilineTextAlignment(.trailing)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .textSelection(.enabled)
                            }
                            .font(.caption2.monospaced())
                        }
                    }
                    .accessibilityIdentifier("PageErrorDetails")

                    HStack {
                        Spacer()
                        Button(action: copyDetails) {
                            Text(copiedDetails ? "Copied" : "Copy details")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(palette.accent)
                                .padding(.vertical, 4)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("PageErrorCopyDetails")
                    }
                    .padding(.top, 2)
                }
                .frame(maxWidth: 320)
            }
        }
    }

    private func copyDetails() {
        UIPasteboard.general.copyText(error.formattedDetails, isPrivate: tab.isPrivate, privateLifetime: 120)
        browser.haptics.play(.tap)
        copiedDetails = true
    }
}

/// Resolved actions for one error page: one labeled primary capsule and zero or more circular secondary controls.
enum PageErrorActionKind: Hashable {
    case goBack
    case closeTab
    case retry
    case reload
    case search
    case editAddress
    case readingList

    var title: String {
        switch self {
        case .goBack: "Go Back"
        case .closeTab: "Close Tab"
        case .retry: "Retry"
        case .reload: "Reload"
        case .search: "Search"
        case .editAddress: "Edit Address"
        case .readingList: "Offline Reading List"
        }
    }

    var symbol: String {
        switch self {
        case .goBack: "chevron.backward"
        case .closeTab: "xmark"
        case .retry, .reload: "arrow.clockwise"
        case .search: "magnifyingglass"
        case .editAddress: "pencil"
        case .readingList: "book"
        }
    }

    var feedback: BrowserHaptics.Feedback {
        switch self {
        case .closeTab, .search: .actionOwned
        case .editAddress, .readingList: .automatic
        case .retry, .reload, .goBack: .silent
        }
    }
}

struct PageErrorActions: Equatable {
    let primary: PageErrorActionKind?
    let secondary: [PageErrorActionKind]

    static func resolve(
        error: PageError,
        canRetry: Bool,
        canGoBack: Bool,
        hasReadingList: Bool
    ) -> Self {
        switch error.kind {
        case .certificate:
            let primary: PageErrorActionKind = canGoBack ? .goBack : .closeTab
            var secondary: [PageErrorActionKind] = []
            if canRetry { secondary.append(.retry) }
            secondary.append(.editAddress)
            return Self(primary: primary, secondary: secondary)

        case .offline:
            let primary: PageErrorActionKind = canRetry ? .retry : .editAddress
            var secondary: [PageErrorActionKind] = []
            if hasReadingList { secondary.append(.readingList) }
            if primary != .editAddress { secondary.append(.editAddress) }
            if canGoBack { secondary.append(.goBack) }
            return Self(primary: primary, secondary: secondary)

        case .notFound:
            let primary: PageErrorActionKind = error.searchQuery != nil ? .search : .editAddress
            var secondary: [PageErrorActionKind] = []
            if primary != .editAddress { secondary.append(.editAddress) }
            if canRetry { secondary.append(.retry) }
            if canGoBack { secondary.append(.goBack) }
            return Self(primary: primary, secondary: secondary)

        case .timedOut:
            let primary: PageErrorActionKind = canRetry ? .retry : .editAddress
            var secondary: [PageErrorActionKind] = []
            if primary != .editAddress { secondary.append(.editAddress) }
            if canGoBack { secondary.append(.goBack) }
            return Self(primary: primary, secondary: secondary)

        case .crashed:
            if canRetry {
                return Self(primary: .reload, secondary: canGoBack ? [.goBack] : [])
            }
            return Self(primary: canGoBack ? .goBack : nil, secondary: [])

        case .general:
            let primary: PageErrorActionKind = canRetry ? .retry : .editAddress
            var secondary: [PageErrorActionKind] = []
            if primary != .editAddress { secondary.append(.editAddress) }
            if canGoBack { secondary.append(.goBack) }
            return Self(primary: primary, secondary: secondary)
        }
    }
}

/// Static per-kind UI metadata shared between the page chrome and the split-glass stage.
private struct PageErrorDescriptor {
    let hostSymbol: String

    static func descriptor(for kind: PageErrorKind) -> Self {
        switch kind {
        case .certificate: Self(hostSymbol: "lock.slash")
        case .offline: Self(hostSymbol: "wifi.slash")
        case .notFound: Self(hostSymbol: "globe")
        case .timedOut: Self(hostSymbol: "clock")
        case .crashed: Self(hostSymbol: "macwindow")
        case .general: Self(hostSymbol: "exclamationmark.circle")
        }
    }
}

/// Theme-aware color tokens for one error page. Certificate warnings keep semantic amber/coral across every
/// theme; other kinds carry the active pane's `XenonTheme` (with electric blue / violet in Default).
struct PageErrorPalette {
    let groundBase: Color
    let groundCornerA: Color
    let groundCornerB: Color
    let ink: Color
    let accent: Color
    let secondaryAccent: Color
    let primaryButtonTop: Color
    let primaryButtonBottom: Color
    let primaryForeground: Color
    let badgeFill: Color
    let badgeBorder: Color
    let glassFill: Color
    let glassBorder: Color
    let splitLeftTop: Color
    let splitLeftBottom: Color
    let splitRightTop: Color
    let splitRightBottom: Color
    let rimLight: Color
    let rimMid: Color
    let rimAccent: Color
    let seamGlow: Color
    let etchBase: Color
    let shadowColor: Color
    let sparkFacets: [Color]

    var primaryButtonGradient: LinearGradient {
        LinearGradient(colors: [primaryButtonTop, primaryButtonBottom], startPoint: .top, endPoint: .bottom)
    }

    static func resolve(kind: PageErrorKind, theme: XenonTheme, isLight: Bool) -> Self {
        if kind == .certificate {
            return warning(theme: theme, isLight: isLight)
        }
        if kind == .crashed, theme.collection == .standard, theme.markHue == 0 {
            return crashedViolet(isLight: isLight)
        }
        if theme.collection == .standard, theme.markHue == 0 {
            return xenonBlue(isLight: isLight)
        }
        return themed(theme, isLight: isLight)
    }

    private static func warning(theme: XenonTheme, isLight: Bool) -> Self {
        let amber = Color(red: 0.96, green: 0.62, blue: 0.04)
        let brightAmber = Color(red: 0.984, green: 0.749, blue: 0.141)
        let deepAmber = Color(red: 0.851, green: 0.467, blue: 0.024)
        let coral = isLight
            ? Color(red: 0.882, green: 0.114, blue: 0.282)
            : Color(red: 0.984, green: 0.443, blue: 0.522)
        let isDefaultTheme = theme.collection == .standard && theme.markHue == 0
        let groundBase = isDefaultTheme
            ? (isLight
                ? Color(red: 0.961, green: 0.969, blue: 0.988)
                : Color(red: 0.035, green: 0.047, blue: 0.078))
            : theme.paper
        let ink = isDefaultTheme
            ? (isLight
                ? Color(red: 0.067, green: 0.094, blue: 0.153)
                : Color(red: 0.957, green: 0.965, blue: 0.984))
            : theme.ink
        let glassFill = isDefaultTheme
            ? (isLight ? .white.opacity(0.76) : .white.opacity(0.075))
            : theme.panel
        let glassBorder = isDefaultTheme
            ? (isLight ? Color.black.opacity(0.10) : .white.opacity(0.13))
            : theme.ink.opacity(isLight ? 0.10 : 0.14)
        return Self(
            groundBase: groundBase,
            groundCornerA: Color(red: 0.976, green: 0.451, blue: 0.086),
            groundCornerB: coral,
            ink: ink,
            accent: isLight ? deepAmber : brightAmber,
            secondaryAccent: coral,
            primaryButtonTop: isLight ? Color(red: 1.0, green: 0.584, blue: 0.0) : brightAmber,
            primaryButtonBottom: isLight ? Color(red: 0.918, green: 0.416, blue: 0.031) : amber,
            primaryForeground: isLight ? .white : Color(red: 0.102, green: 0.063, blue: 0.016),
            badgeFill: (isLight ? deepAmber : brightAmber).opacity(isLight ? 0.08 : 0.10),
            badgeBorder: (isLight ? deepAmber : brightAmber).opacity(isLight ? 0.22 : 0.24),
            glassFill: glassFill,
            glassBorder: glassBorder,
            splitLeftTop: isLight ? .white.opacity(0.94) : Color(red: 1.0, green: 0.984, blue: 0.922).opacity(0.22),
            splitLeftBottom: isLight ? Color(red: 0.996, green: 0.922, blue: 0.784).opacity(0.76) : amber.opacity(0.13),
            splitRightTop: isLight ? Color(red: 1.0, green: 0.969, blue: 0.929).opacity(0.88) : brightAmber.opacity(0.14),
            splitRightBottom: isLight ? Color(red: 0.996, green: 0.843, blue: 0.667).opacity(0.72) : Color(red: 0.918, green: 0.345, blue: 0.047).opacity(0.15),
            rimLight: isLight ? .white.opacity(0.98) : Color(red: 1.0, green: 0.984, blue: 0.922).opacity(0.62),
            rimMid: (isLight ? deepAmber : brightAmber).opacity(0.45),
            rimAccent: coral.opacity(isLight ? 0.36 : 0.44),
            seamGlow: isLight ? amber : Color(red: 0.996, green: 0.941, blue: 0.541),
            etchBase: isLight ? deepAmber : brightAmber,
            shadowColor: isLight ? Color(red: 0.706, green: 0.325, blue: 0.035).opacity(0.16) : .black.opacity(0.48),
            sparkFacets: [
                Color(red: 1.0, green: 0.98, blue: 0.92),
                Color(red: 0.99, green: 0.90, blue: 0.54),
                Color(red: 0.99, green: 0.83, blue: 0.30),
                amber,
                Color(red: 0.98, green: 0.75, blue: 0.14),
                Color(red: 0.85, green: 0.47, blue: 0.02),
                Color(red: 0.92, green: 0.35, blue: 0.05),
                Color(red: 0.71, green: 0.33, blue: 0.04),
            ]
        )
    }

    private static func xenonBlue(isLight: Bool) -> Self {
        let blue = Color(red: 0.231, green: 0.510, blue: 0.965)
        let deepBlue = Color(red: 0.145, green: 0.388, blue: 0.922)
        let sky = Color(red: 0.376, green: 0.647, blue: 0.980)
        let cyan = isLight
            ? Color(red: 0.008, green: 0.518, blue: 0.780)
            : Color(red: 0.220, green: 0.741, blue: 0.973)
        return Self(
            groundBase: isLight
                ? Color(red: 0.961, green: 0.969, blue: 0.988)
                : Color(red: 0.035, green: 0.047, blue: 0.078),
            groundCornerA: blue,
            groundCornerB: Color(red: 0.388, green: 0.400, blue: 0.945),
            ink: isLight
                ? Color(red: 0.067, green: 0.094, blue: 0.153)
                : Color(red: 0.957, green: 0.965, blue: 0.984),
            accent: isLight ? deepBlue : sky,
            secondaryAccent: cyan,
            primaryButtonTop: isLight ? blue : Color(red: 0.294, green: 0.580, blue: 1.0),
            primaryButtonBottom: deepBlue,
            primaryForeground: .white,
            badgeFill: (isLight ? deepBlue : sky).opacity(isLight ? 0.08 : 0.10),
            badgeBorder: (isLight ? deepBlue : sky).opacity(isLight ? 0.20 : 0.24),
            glassFill: isLight ? .white.opacity(0.76) : .white.opacity(0.075),
            glassBorder: isLight ? Color.black.opacity(0.10) : .white.opacity(0.13),
            splitLeftTop: isLight ? .white.opacity(0.95) : Color(red: 0.878, green: 0.949, blue: 0.996).opacity(0.22),
            splitLeftBottom: isLight ? Color(red: 0.859, green: 0.918, blue: 0.996).opacity(0.78) : blue.opacity(0.12),
            splitRightTop: isLight ? Color(red: 0.937, green: 0.965, blue: 1.0).opacity(0.90) : sky.opacity(0.14),
            splitRightBottom: isLight ? Color(red: 0.749, green: 0.859, blue: 0.996).opacity(0.74) : deepBlue.opacity(0.15),
            rimLight: isLight ? .white.opacity(0.98) : Color(red: 0.878, green: 0.949, blue: 0.996).opacity(0.62),
            rimMid: (isLight ? deepBlue : sky).opacity(0.44),
            rimAccent: cyan.opacity(isLight ? 0.42 : 0.52),
            seamGlow: isLight ? blue : Color(red: 0.729, green: 0.902, blue: 0.992),
            etchBase: isLight ? deepBlue : Color(red: 0.729, green: 0.902, blue: 0.992),
            shadowColor: isLight ? Color(red: 0.114, green: 0.306, blue: 0.847).opacity(0.16) : .black.opacity(0.48),
            sparkFacets: isLight
                ? [
                    Color(red: 0.937, green: 0.973, blue: 1.0),
                    Color(red: 0.859, green: 0.918, blue: 0.996),
                    Color(red: 0.749, green: 0.859, blue: 0.996),
                    Color(red: 0.376, green: 0.647, blue: 0.980),
                    Color(red: 0.576, green: 0.773, blue: 0.992),
                    blue,
                    deepBlue,
                    Color(red: 0.114, green: 0.306, blue: 0.847),
                ]
                : [
                    .white,
                    Color(red: 0.82, green: 0.93, blue: 1.0),
                    Color(red: 0.64, green: 0.84, blue: 1.0),
                    Color(red: 0.45, green: 0.69, blue: 0.97),
                    Color(red: 0.46, green: 0.75, blue: 1.0),
                    Color(red: 0.32, green: 0.56, blue: 0.90),
                    Color(red: 0.29, green: 0.49, blue: 0.82),
                    Color(red: 0.22, green: 0.40, blue: 0.75),
                ]
        )
    }

    private static func crashedViolet(isLight: Bool) -> Self {
        let violet = Color(red: 0.545, green: 0.361, blue: 0.965)
        let deepViolet = Color(red: 0.486, green: 0.227, blue: 0.929)
        let softViolet = Color(red: 0.655, green: 0.545, blue: 0.980)
        let lilac = isLight
            ? Color(red: 0.388, green: 0.400, blue: 0.945)
            : Color(red: 0.753, green: 0.518, blue: 0.988)
        return Self(
            groundBase: isLight
                ? Color(red: 0.965, green: 0.961, blue: 0.988)
                : Color(red: 0.035, green: 0.047, blue: 0.078),
            groundCornerA: violet,
            groundCornerB: lilac,
            ink: isLight
                ? Color(red: 0.067, green: 0.094, blue: 0.153)
                : Color(red: 0.957, green: 0.965, blue: 0.984),
            accent: isLight ? deepViolet : softViolet,
            secondaryAccent: lilac,
            primaryButtonTop: violet,
            primaryButtonBottom: Color(red: 0.427, green: 0.157, blue: 0.851),
            primaryForeground: .white,
            badgeFill: (isLight ? deepViolet : softViolet).opacity(isLight ? 0.08 : 0.11),
            badgeBorder: (isLight ? deepViolet : softViolet).opacity(isLight ? 0.21 : 0.26),
            glassFill: isLight ? .white.opacity(0.76) : .white.opacity(0.075),
            glassBorder: isLight ? Color.black.opacity(0.10) : .white.opacity(0.13),
            splitLeftTop: isLight ? .white.opacity(0.95) : Color(red: 0.929, green: 0.914, blue: 0.996).opacity(0.22),
            splitLeftBottom: isLight ? Color(red: 0.929, green: 0.914, blue: 0.996).opacity(0.80) : violet.opacity(0.13),
            splitRightTop: isLight ? Color(red: 0.961, green: 0.953, blue: 1.0).opacity(0.90) : softViolet.opacity(0.14),
            splitRightBottom: isLight ? Color(red: 0.867, green: 0.839, blue: 0.996).opacity(0.74) : Color(red: 0.427, green: 0.157, blue: 0.851).opacity(0.16),
            rimLight: isLight ? .white.opacity(0.98) : Color(red: 0.961, green: 0.953, blue: 1.0).opacity(0.62),
            rimMid: (isLight ? deepViolet : softViolet).opacity(0.45),
            rimAccent: lilac.opacity(isLight ? 0.42 : 0.52),
            seamGlow: isLight ? violet : Color(red: 0.867, green: 0.839, blue: 0.996),
            etchBase: isLight ? deepViolet : Color(red: 0.867, green: 0.839, blue: 0.996),
            shadowColor: isLight ? Color(red: 0.357, green: 0.129, blue: 0.714).opacity(0.16) : .black.opacity(0.48),
            sparkFacets: [
                Color(red: 0.96, green: 0.95, blue: 1.0),
                Color(red: 0.87, green: 0.84, blue: 1.0),
                Color(red: 0.77, green: 0.71, blue: 0.99),
                softViolet,
                softViolet,
                violet,
                deepViolet,
                Color(red: 0.36, green: 0.13, blue: 0.71),
            ]
        )
    }

    private static func themed(_ theme: XenonTheme, isLight: Bool) -> Self {
        let tint = theme.tint
        let primary = theme.primary
        let secondary = theme.secondary
        let tertiary = theme.tertiary
        return Self(
            groundBase: theme.paper,
            groundCornerA: primary,
            groundCornerB: tertiary,
            ink: theme.ink,
            accent: tint,
            secondaryAccent: tertiary,
            primaryButtonTop: tint,
            primaryButtonBottom: tint,
            primaryForeground: theme.paper,
            badgeFill: tint.opacity(isLight ? 0.10 : 0.13),
            badgeBorder: tint.opacity(isLight ? 0.24 : 0.28),
            glassFill: theme.panel,
            glassBorder: theme.ink.opacity(isLight ? 0.10 : 0.14),
            splitLeftTop: isLight ? .white.opacity(0.92) : .white.opacity(0.22),
            splitLeftBottom: isLight ? primary.opacity(0.16) : primary.opacity(0.14),
            splitRightTop: isLight ? .white.opacity(0.84) : tint.opacity(0.16),
            splitRightBottom: isLight ? secondary.opacity(0.18) : secondary.opacity(0.18),
            rimLight: isLight ? .white.opacity(0.96) : .white.opacity(0.62),
            rimMid: tint.opacity(0.48),
            rimAccent: tertiary.opacity(0.48),
            seamGlow: isLight ? tint : .white.opacity(0.90),
            etchBase: isLight ? tint : .white,
            shadowColor: isLight ? secondary.opacity(0.16) : .black.opacity(0.48),
            sparkFacets: [
                .white,
                tint.opacity(0.42),
                tint.opacity(0.72),
                primary,
                tint,
                primary.opacity(0.88),
                secondary,
                tertiary,
            ]
        )
    }
}

/// Focused atmospheric ground for `PageErrorView`. Keeps dark canvases cool and readable while concentrating
/// the warning or theme glow behind the split-glass stage.
private struct PageErrorGround: View {
    let palette: PageErrorPalette
    @Environment(\.colorScheme) private var scheme
    @AppStorage(StartSection.glowKey) private var glow = true

    var body: some View {
        palette.groundBase
            .overlay {
                if glow {
                    ZStack {
                        EllipticalGradient(
                            colors: [palette.groundCornerA.opacity(scheme == .dark ? 0.16 : 0.14), .clear],
                            center: UnitPoint(x: 0.12, y: 0.0),
                            endRadiusFraction: 0.72
                        )
                        EllipticalGradient(
                            colors: [palette.groundCornerB.opacity(scheme == .dark ? 0.12 : 0.09), .clear],
                            center: UnitPoint(x: 0.90, y: 0.04),
                            endRadiusFraction: 0.68
                        )
                    }
                }
            }
            .ignoresSafeArea()
            .accessibilityHidden(true)
    }
}

/// Main-actor state holder for Ion Drift so `TimelineView` advances simulation cleanly without mutating
/// state inside `Canvas` rendering.
@MainActor @Observable
private final class IonDriftSession {
    private(set) var game = IonDriftGame()

    func syncBestScore(_ stored: Int) {
        if stored > game.bestScore {
            game.bestScore = stored
        }
    }

    func reset(bestScore: Int) {
        game = IonDriftGame(bestScore: bestScore)
    }

    func tap(width: Double, height: Double) {
        game.tap(width: max(width, 240), height: height)
    }

    func advance(from oldDate: Date, to newDate: Date, width: Double, height: Double, onNewBest: (Int) -> Void) {
        guard game.phase == .playing else { return }
        let dt = newDate.timeIntervalSince(oldDate)
        guard dt > 0, dt < 0.5 else { return }
        if game.step(dt: dt, width: max(width, 240), height: height) {
            onNewBest(game.bestScore)
        }
    }
}

/// Normalized (280 × 184) split-glass silhouette specification shared across all six `PageErrorKind` states.
private struct SplitGlassSilhouette {
    let outline: Path
    let interiorFills: [(path: Path, opacity: Double)]
    let interiorStrokes: [Path]
    let cutLeft: (CGPoint, CGPoint)
    let cutRight: (CGPoint, CGPoint)
    let sparkCenter: CGPoint

    static func silhouette(for kind: PageErrorKind) -> Self {
        switch kind {
        case .certificate: splitShield
        case .offline: splitCloud
        case .notFound: splitGlobe
        case .timedOut: splitHourglass
        case .crashed: splitPage
        case .general: splitDocument
        }
    }

    private static var splitShield: Self {
        var path = Path()
        path.move(to: CGPoint(x: 140, y: 30))
        path.addCurve(to: CGPoint(x: 186, y: 46),
                      control1: CGPoint(x: 155, y: 39), control2: CGPoint(x: 171, y: 44))
        path.addCurve(to: CGPoint(x: 194, y: 55.5),
                      control1: CGPoint(x: 191, y: 46.8), control2: CGPoint(x: 194, y: 50.5))
        path.addLine(to: CGPoint(x: 194, y: 91))
        path.addCurve(to: CGPoint(x: 144, y: 156.5),
                      control1: CGPoint(x: 194, y: 123), control2: CGPoint(x: 171, y: 145))
        path.addCurve(to: CGPoint(x: 136, y: 156.5),
                      control1: CGPoint(x: 141.5, y: 157.6), control2: CGPoint(x: 138.5, y: 157.6))
        path.addCurve(to: CGPoint(x: 86, y: 91),
                      control1: CGPoint(x: 109, y: 145), control2: CGPoint(x: 86, y: 123))
        path.addLine(to: CGPoint(x: 86, y: 55.5))
        path.addCurve(to: CGPoint(x: 94, y: 46),
                      control1: CGPoint(x: 86, y: 50.5), control2: CGPoint(x: 89, y: 46.8))
        path.addCurve(to: CGPoint(x: 140, y: 30),
                      control1: CGPoint(x: 109, y: 44), control2: CGPoint(x: 125, y: 39))
        path.closeSubpath()
        return Self(
            outline: path,
            interiorFills: [],
            interiorStrokes: [],
            cutLeft: (CGPoint(x: 152.2, y: 39.2), CGPoint(x: 124.4, y: 150.2)),
            cutRight: (CGPoint(x: 157.8, y: 41.2), CGPoint(x: 130.0, y: 151.6)),
            sparkCenter: CGPoint(x: 140, y: 94)
        )
    }

    private static var splitCloud: Self {
        var path = Path()
        path.move(to: CGPoint(x: 96, y: 130))
        path.addLine(to: CGPoint(x: 186, y: 130))
        path.addCurve(to: CGPoint(x: 214, y: 103.5),
                      control1: CGPoint(x: 202, y: 130), control2: CGPoint(x: 214, y: 118.5))
        path.addCurve(to: CGPoint(x: 189.5, y: 77.2),
                      control1: CGPoint(x: 214, y: 89.5), control2: CGPoint(x: 203.5, y: 78.2))
        path.addCurve(to: CGPoint(x: 144, y: 40),
                      control1: CGPoint(x: 185.5, y: 55.5), control2: CGPoint(x: 166.5, y: 40))
        path.addCurve(to: CGPoint(x: 99.5, y: 75),
                      control1: CGPoint(x: 122, y: 40), control2: CGPoint(x: 104, y: 54.5))
        path.addCurve(to: CGPoint(x: 66, y: 109),
                      control1: CGPoint(x: 81, y: 76.5), control2: CGPoint(x: 66, y: 91))
        path.addCurve(to: CGPoint(x: 96, y: 130),
                      control1: CGPoint(x: 66, y: 121), control2: CGPoint(x: 76, y: 130))
        path.closeSubpath()
        return Self(
            outline: path,
            interiorFills: [],
            interiorStrokes: [],
            cutLeft: (CGPoint(x: 151.6, y: 41.5), CGPoint(x: 129.6, y: 129.5)),
            cutRight: (CGPoint(x: 156.9, y: 44.2), CGPoint(x: 135.5, y: 129.5)),
            sparkCenter: CGPoint(x: 140, y: 92)
        )
    }

    private static var splitGlobe: Self {
        let outline = Path(ellipseIn: CGRect(x: 84, y: 36, width: 112, height: 112))
        var upperLat = Path()
        upperLat.move(to: CGPoint(x: 85.5, y: 74))
        upperLat.addQuadCurve(to: CGPoint(x: 194.5, y: 74), control: CGPoint(x: 140, y: 83))
        var lowerLat = Path()
        lowerLat.move(to: CGPoint(x: 85.5, y: 110))
        lowerLat.addQuadCurve(to: CGPoint(x: 194.5, y: 110), control: CGPoint(x: 140, y: 101))
        var equator = Path()
        equator.move(to: CGPoint(x: 84, y: 92))
        equator.addLine(to: CGPoint(x: 196, y: 92))
        return Self(
            outline: outline,
            interiorFills: [],
            interiorStrokes: [
                Path(ellipseIn: CGRect(x: 112, y: 36, width: 56, height: 112)),
                upperLat,
                lowerLat,
                equator,
            ],
            cutLeft: (CGPoint(x: 152.5, y: 38.2), CGPoint(x: 125.6, y: 145.8)),
            cutRight: (CGPoint(x: 158.1, y: 39.6), CGPoint(x: 131.1, y: 147.6)),
            sparkCenter: CGPoint(x: 140, y: 92)
        )
    }

    private static var splitHourglass: Self {
        var outline = Path()
        outline.move(to: CGPoint(x: 102, y: 42))
        outline.addCurve(to: CGPoint(x: 132, y: 92),
                         control1: CGPoint(x: 102, y: 68), control2: CGPoint(x: 124, y: 81))
        outline.addCurve(to: CGPoint(x: 102, y: 142),
                         control1: CGPoint(x: 124, y: 103), control2: CGPoint(x: 102, y: 116))
        outline.addLine(to: CGPoint(x: 178, y: 142))
        outline.addCurve(to: CGPoint(x: 148, y: 92),
                         control1: CGPoint(x: 178, y: 116), control2: CGPoint(x: 156, y: 103))
        outline.addCurve(to: CGPoint(x: 178, y: 42),
                         control1: CGPoint(x: 156, y: 81), control2: CGPoint(x: 178, y: 68))
        outline.closeSubpath()
        outline.addRoundedRect(in: CGRect(x: 94, y: 34, width: 92, height: 10), cornerSize: CGSize(width: 5, height: 5))
        outline.addRoundedRect(in: CGRect(x: 94, y: 140, width: 92, height: 10), cornerSize: CGSize(width: 5, height: 5))

        var sand = Path()
        sand.move(to: CGPoint(x: 108, y: 139))
        sand.addQuadCurve(to: CGPoint(x: 172, y: 139), control: CGPoint(x: 140, y: 116))
        sand.closeSubpath()

        return Self(
            outline: outline,
            interiorFills: [(sand, 0.24)],
            interiorStrokes: [],
            cutLeft: (CGPoint(x: 153.2, y: 35.0), CGPoint(x: 124.8, y: 149.2)),
            cutRight: (CGPoint(x: 159.2, y: 35.0), CGPoint(x: 130.8, y: 149.2)),
            sparkCenter: CGPoint(x: 140, y: 92)
        )
    }

    private static var splitPage: Self {
        let outline = Path(roundedRect: CGRect(x: 82, y: 46, width: 116, height: 92), cornerRadius: 18)
        var titlebar = Path()
        titlebar.move(to: CGPoint(x: 83, y: 68))
        titlebar.addLine(to: CGPoint(x: 197, y: 68))

        var dots = Path()
        for cx in [96.0, 105.0, 114.0] {
            dots.addEllipse(in: CGRect(x: cx - 2.6, y: 57 - 2.6, width: 5.2, height: 5.2))
        }
        var bars = Path()
        bars.addRoundedRect(in: CGRect(x: 96, y: 82, width: 44, height: 6), cornerSize: CGSize(width: 3, height: 3))
        bars.addRoundedRect(in: CGRect(x: 96, y: 96, width: 88, height: 5), cornerSize: CGSize(width: 2.5, height: 2.5))
        bars.addRoundedRect(in: CGRect(x: 96, y: 108, width: 72, height: 5), cornerSize: CGSize(width: 2.5, height: 2.5))
        bars.addRoundedRect(in: CGRect(x: 96, y: 120, width: 56, height: 5), cornerSize: CGSize(width: 2.5, height: 2.5))

        return Self(
            outline: outline,
            interiorFills: [(dots, 0.36), (bars, 0.18)],
            interiorStrokes: [titlebar],
            cutLeft: (CGPoint(x: 150.4, y: 46.8), CGPoint(x: 127.6, y: 137.4)),
            cutRight: (CGPoint(x: 156.4, y: 46.8), CGPoint(x: 133.6, y: 137.4)),
            sparkCenter: CGPoint(x: 140, y: 96)
        )
    }

    private static var splitDocument: Self {
        var outline = Path()
        outline.move(to: CGPoint(x: 110, y: 36))
        outline.addLine(to: CGPoint(x: 154, y: 36))
        outline.addLine(to: CGPoint(x: 184, y: 66))
        outline.addLine(to: CGPoint(x: 184, y: 134))
        outline.addCurve(to: CGPoint(x: 168, y: 150),
                         control1: CGPoint(x: 184, y: 142.8), control2: CGPoint(x: 176.8, y: 150))
        outline.addLine(to: CGPoint(x: 112, y: 150))
        outline.addCurve(to: CGPoint(x: 96, y: 134),
                         control1: CGPoint(x: 103.2, y: 150), control2: CGPoint(x: 96, y: 142.8))
        outline.addLine(to: CGPoint(x: 96, y: 50))
        outline.addCurve(to: CGPoint(x: 110, y: 36),
                         control1: CGPoint(x: 96, y: 42.3), control2: CGPoint(x: 102.3, y: 36))
        outline.closeSubpath()

        var fold = Path()
        fold.move(to: CGPoint(x: 154, y: 36))
        fold.addLine(to: CGPoint(x: 154, y: 58))
        fold.addCurve(to: CGPoint(x: 162, y: 66),
                      control1: CGPoint(x: 154, y: 62.4), control2: CGPoint(x: 157.6, y: 66))
        fold.addLine(to: CGPoint(x: 184, y: 66))
        fold.closeSubpath()

        var lines = Path()
        lines.addRoundedRect(in: CGRect(x: 110, y: 74, width: 38, height: 5), cornerSize: CGSize(width: 2.5, height: 2.5))
        lines.addRoundedRect(in: CGRect(x: 110, y: 88, width: 60, height: 4.5), cornerSize: CGSize(width: 2.25, height: 2.25))
        lines.addRoundedRect(in: CGRect(x: 110, y: 100, width: 54, height: 4.5), cornerSize: CGSize(width: 2.25, height: 2.25))
        lines.addRoundedRect(in: CGRect(x: 110, y: 112, width: 44, height: 4.5), cornerSize: CGSize(width: 2.25, height: 2.25))

        return Self(
            outline: outline,
            interiorFills: [(fold, 0.22), (lines, 0.18)],
            interiorStrokes: [fold],
            cutLeft: (CGPoint(x: 152.9, y: 36.8), CGPoint(x: 124.7, y: 149.2)),
            cutRight: (CGPoint(x: 158.1, y: 40.2), CGPoint(x: 130.7, y: 149.2)),
            sparkCenter: CGPoint(x: 140, y: 94)
        )
    }
}

/// Renders the faceted Liquid Glass Xenon X-spark (`Symbol.svg` geometry), shared split-glass error scenes,
/// and active Ion Drift gameplay directly over `PageErrorGround`.
struct IonDriftStageCanvas: View {
    @Environment(\.browserTheme) private var theme
    let kind: PageErrorKind
    let date: Date
    let game: IonDriftGame
    let isLight: Bool
    let reduceMotion: Bool

    private var palette: PageErrorPalette {
        PageErrorPalette.resolve(kind: kind, theme: theme, isLight: isLight)
    }

    private static let designWidth: Double = 280
    private static let designHeight: Double = 184

    private static let ambientDots: [(x: Double, y: Double, r: Double)] = [
        (42, 38, 1.3), (78, 24, 0.9), (236, 40, 1.3), (212, 22, 0.9),
        (34, 128, 1.1), (248, 126, 1.1), (62, 158, 0.9), (218, 160, 1.2),
        (104, 16, 0.8), (186, 168, 0.8),
    ]

    private static let sparkles: [(x: Double, y: Double, size: Double, secondary: Bool)] = [
        (54, 70, 5.4, false),
        (226, 66, 4.0, true),
        (208, 138, 4.3, false),
    ]

    private static let leftClip: Path = {
        var p = Path()
        p.move(to: CGPoint(x: 0, y: 0))
        p.addLine(to: CGPoint(x: 162, y: 0))
        p.addLine(to: CGPoint(x: 116, y: 184))
        p.addLine(to: CGPoint(x: 0, y: 184))
        p.closeSubpath()
        return p
    }()

    private static let rightClip: Path = {
        var p = Path()
        p.move(to: CGPoint(x: 168, y: 0))
        p.addLine(to: CGPoint(x: 280, y: 0))
        p.addLine(to: CGPoint(x: 280, y: 184))
        p.addLine(to: CGPoint(x: 122, y: 184))
        p.closeSubpath()
        return p
    }()

    var body: some View {
        Canvas { context, size in
            let t = reduceMotion ? 0.0 : date.timeIntervalSinceReferenceDate * 1.4
            if game.phase == .playing || game.phase == .gameOver {
                drawGameplay(in: &context, size: size)
            } else {
                drawSplitGlassScene(in: &context, size: size, time: t)
            }
        }
        .accessibilityHidden(true)
    }

    private func drawGameplay(in context: inout GraphicsContext, size: CGSize) {
        let w = size.width
        let h = size.height
        let lineColor = palette.ink.opacity(0.09)
        var bounds = Path()
        bounds.move(to: CGPoint(x: 0, y: 0.5))
        bounds.addLine(to: CGPoint(x: w, y: 0.5))
        bounds.move(to: CGPoint(x: 0, y: h - 0.5))
        bounds.addLine(to: CGPoint(x: w, y: h - 0.5))
        context.stroke(bounds, with: .color(lineColor), lineWidth: 1)

        var clipped = context
        clipped.clip(to: Path(CGRect(x: 0, y: 1, width: w, height: max(0, h - 2))))

        // Ambient stars scaled across gameplay stage
        let starColor = palette.accent.opacity(isLight ? 0.24 : 0.34)
        for dot in Self.ambientDots {
            let sx = (dot.x / Self.designWidth) * w
            let sy = (dot.y / Self.designHeight) * h
            let rect = CGRect(x: sx - dot.r, y: sy - dot.r, width: dot.r * 2, height: dot.r * 2)
            clipped.fill(Path(ellipseIn: rect), with: .color(starColor))
        }

        // Ion trail
        if game.trail.count > 1 {
            for index in 1..<game.trail.count {
                let alpha = Double(index) / Double(game.trail.count)
                var seg = Path()
                seg.move(to: CGPoint(x: game.trail[index - 1].x, y: game.trail[index - 1].y))
                seg.addLine(to: CGPoint(x: game.trail[index].x, y: game.trail[index].y))
                let color = palette.accent.opacity(alpha * (isLight ? 0.48 : 0.72))
                clipped.stroke(seg, with: .color(color), style: StrokeStyle(lineWidth: alpha * 5, lineCap: .round))
            }
        }

        // Glass prism gates
        let gateFill = palette.accent.opacity(isLight ? 0.16 : 0.14)
        let gateStroke = palette.accent.opacity(0.90)
        for gate in game.gates {
            let topRect = CGRect(x: gate.x, y: -4, width: gate.width, height: max(0, gate.top + 4))
            let topPath = Path(roundedRect: topRect, cornerRadius: 6)
            clipped.fill(topPath, with: .color(gateFill))
            clipped.stroke(topPath, with: .color(gateStroke), lineWidth: 1.1)

            let bottomY = gate.top + gate.gap
            let bottomRect = CGRect(x: gate.x, y: bottomY, width: gate.width, height: max(0, h - bottomY + 4))
            let bottomPath = Path(roundedRect: bottomRect, cornerRadius: 6)
            clipped.fill(bottomPath, with: .color(gateFill))
            clipped.stroke(bottomPath, with: .color(gateStroke), lineWidth: 1.1)
        }

        // Collectible photons
        for photon in game.photons {
            let halo = CGRect(x: photon.x - 9, y: photon.y - 9, width: 18, height: 18)
            clipped.fill(Path(ellipseIn: halo), with: .color(palette.accent.opacity(0.22)))
            let dot = CGRect(x: photon.x - 4.5, y: photon.y - 4.5, width: 9, height: 9)
            clipped.fill(Path(ellipseIn: dot), with: .color(palette.accent))
        }

        // Particles
        for particle in game.particles {
            let radius = max(0.5, 2.2 * particle.life)
            let rect = CGRect(x: particle.x - radius, y: particle.y - radius, width: radius * 2, height: radius * 2)
            clipped.fill(Path(ellipseIn: rect), with: .color(palette.accent.opacity(particle.life)))
        }

        // Player spark halo + faceted X
        let playerCenter = CGPoint(x: IonDriftGame.playerX, y: game.playerY)
        drawHalo(in: &clipped, center: playerCenter, radius: 28, color: palette.accent, opacity: isLight ? 0.28 : 0.44)
        drawXenonSpark(
            in: &clipped,
            center: playerCenter,
            radius: 18,
            rotation: game.velocityY * 0.07,
            facets: palette.sparkFacets,
            split: game.phase == .gameOver ? 5 : 0
        )
    }

    /// Single shared split-glass stage renderer used by all six `PageErrorKind` silhouettes.
    private func drawSplitGlassScene(in context: inout GraphicsContext, size: CGSize, time: Double) {
        let silhouette = SplitGlassSilhouette.silhouette(for: kind)
        let scale = min(size.width / Self.designWidth, size.height / Self.designHeight)
        let originX = (size.width - Self.designWidth * scale) * 0.5
        let originY = (size.height - Self.designHeight * scale) * 0.5

        var stage = context
        stage.translateBy(x: originX, y: originY)
        stage.scaleBy(x: scale, y: scale)

        // Ambient dots & 4-point sparkles
        let dotColor = palette.accent.opacity(isLight ? 0.30 : 0.42)
        for dot in Self.ambientDots {
            let rect = CGRect(x: dot.x - dot.r, y: dot.y - dot.r, width: dot.r * 2, height: dot.r * 2)
            stage.fill(Path(ellipseIn: rect), with: .color(dotColor))
        }
        for sp in Self.sparkles {
            let color = (sp.secondary ? palette.secondaryAccent : palette.accent).opacity(isLight ? 0.45 : 0.56)
            stage.fill(sparklePath(center: CGPoint(x: sp.x, y: sp.y), size: sp.size), with: .color(color))
        }

        // Focused radial halo behind the silhouette
        let pulse = reduceMotion ? 1.0 : 0.90 + 0.10 * sin(time * 1.1)
        drawHalo(
            in: &stage,
            center: CGPoint(x: 140, y: 92),
            radius: 86,
            color: palette.accent,
            opacity: (isLight ? 0.24 : 0.34) * pulse
        )

        // Tilted Xenon orbital ellipse
        var orbitCtx = stage
        orbitCtx.translateBy(x: 140, y: 96)
        orbitCtx.rotate(by: .degrees(-14))
        let orbitRect = CGRect(x: -96, y: -26, width: 192, height: 52)
        orbitCtx.stroke(
            Path(ellipseIn: orbitRect),
            with: .color(palette.accent.opacity(isLight ? 0.22 : 0.19)),
            lineWidth: 1.1
        )

        // Gentle vertical float
        let bob = reduceMotion ? 0.0 : sin(time * 1.15) * 3.0
        var floating = stage
        floating.translateBy(x: 0, y: bob)

        // Diagonal glowing rift behind the two glass halves
        var rift = Path()
        rift.move(to: CGPoint(x: 164, y: 24))
        rift.addLine(to: CGPoint(x: 118, y: 160))
        let riftGradient = GraphicsContext.Shading.linearGradient(
            Gradient(stops: [
                .init(color: palette.seamGlow.opacity(0), location: 0.0),
                .init(color: palette.seamGlow.opacity(0.88), location: 0.28),
                .init(color: .white, location: 0.50),
                .init(color: palette.secondaryAccent.opacity(0.75), location: 0.72),
                .init(color: palette.secondaryAccent.opacity(0), location: 1.0),
            ]),
            startPoint: CGPoint(x: 164, y: 24),
            endPoint: CGPoint(x: 118, y: 160)
        )
        floating.drawLayer { glowLayer in
            glowLayer.addFilter(.blur(radius: 3.5))
            glowLayer.opacity = 0.55
            glowLayer.stroke(rift, with: riftGradient, style: StrokeStyle(lineWidth: 5.5, lineCap: .round))
        }
        floating.stroke(rift, with: riftGradient, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))

        // Left & right offset beveled frosted-glass halves
        drawSplitGlassHalf(
            in: floating,
            silhouette: silhouette,
            clip: Self.leftClip,
            offset: CGPoint(x: -3.5, y: -2.2),
            fillGradient: Gradient(colors: [palette.splitLeftTop, palette.splitLeftBottom]),
            rimGradient: Gradient(stops: [
                .init(color: palette.rimLight, location: 0.0),
                .init(color: palette.rimMid, location: 0.6),
                .init(color: palette.rimAccent, location: 1.0),
            ]),
            cutLine: silhouette.cutLeft,
            cutColor: palette.rimLight.opacity(isLight ? 0.90 : 0.62)
        )

        drawSplitGlassHalf(
            in: floating,
            silhouette: silhouette,
            clip: Self.rightClip,
            offset: CGPoint(x: 3.5, y: 2.2),
            fillGradient: Gradient(colors: [palette.splitRightTop, palette.splitRightBottom]),
            rimGradient: Gradient(stops: [
                .init(color: palette.rimMid, location: 0.0),
                .init(color: palette.rimLight, location: 0.5),
                .init(color: palette.rimAccent, location: 1.0),
            ]),
            cutLine: silhouette.cutRight,
            cutColor: palette.rimAccent.opacity(isLight ? 0.74 : 0.65)
        )

        // Sculpted 8-facet Xenon X-spark radiating through the cleft
        drawXenonSpark(
            in: &floating,
            center: silhouette.sparkCenter,
            radius: 30,
            rotation: 0,
            facets: palette.sparkFacets
        )
    }

    private func drawSplitGlassHalf(
        in context: GraphicsContext,
        silhouette: SplitGlassSilhouette,
        clip: Path,
        offset: CGPoint,
        fillGradient: Gradient,
        rimGradient: Gradient,
        cutLine: (CGPoint, CGPoint),
        cutColor: Color
    ) {
        var half = context
        half.translateBy(x: offset.x, y: offset.y)

        half.drawLayer { layer in
            layer.addFilter(.shadow(color: palette.shadowColor, radius: 10, x: 0, y: 9))
            layer.clip(to: clip)

            let bounds = silhouette.outline.boundingRect
            let start = CGPoint(x: bounds.minX + bounds.width * 0.15, y: bounds.minY)
            let end = CGPoint(x: bounds.minX + bounds.width * 0.85, y: bounds.maxY)
            layer.fill(
                silhouette.outline,
                with: .linearGradient(fillGradient, startPoint: start, endPoint: end)
            )
            for (fillPath, opacity) in silhouette.interiorFills {
                layer.fill(fillPath, with: .color(palette.etchBase.opacity(opacity)))
            }
            for strokePath in silhouette.interiorStrokes {
                layer.stroke(
                    strokePath,
                    with: .color(palette.etchBase.opacity(0.23)),
                    style: StrokeStyle(lineWidth: 1.15, lineCap: .round, lineJoin: .round)
                )
            }
            layer.stroke(
                silhouette.outline,
                with: .linearGradient(
                    rimGradient,
                    startPoint: CGPoint(x: bounds.minX, y: bounds.minY),
                    endPoint: CGPoint(x: bounds.maxX, y: bounds.maxY)
                ),
                style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round)
            )
        }

        var cut = Path()
        cut.move(to: cutLine.0)
        cut.addLine(to: cutLine.1)
        half.stroke(cut, with: .color(cutColor), style: StrokeStyle(lineWidth: 1.25, lineCap: .round))
    }

    private func sparklePath(center: CGPoint, size: Double) -> Path {
        let inner = size * 0.25
        var p = Path()
        p.move(to: CGPoint(x: center.x, y: center.y - size))
        p.addLine(to: CGPoint(x: center.x + inner, y: center.y - inner))
        p.addLine(to: CGPoint(x: center.x + size, y: center.y))
        p.addLine(to: CGPoint(x: center.x + inner, y: center.y + inner))
        p.addLine(to: CGPoint(x: center.x, y: center.y + size))
        p.addLine(to: CGPoint(x: center.x - inner, y: center.y + inner))
        p.addLine(to: CGPoint(x: center.x - size, y: center.y))
        p.addLine(to: CGPoint(x: center.x - inner, y: center.y - inner))
        p.closeSubpath()
        return p
    }

    private func drawHalo(in context: inout GraphicsContext, center: CGPoint, radius: Double, color: Color, opacity: Double) {
        let rect = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
        context.fill(
            Path(ellipseIn: rect),
            with: .radialGradient(
                Gradient(colors: [color.opacity(opacity), color.opacity(0)]),
                center: center,
                startRadius: 2,
                endRadius: radius
            )
        )
    }

    /// Draws the 8-facet sculpted Xenon X-spark matching `AppIcon.icon/Assets/Symbol.svg`.
    private func drawXenonSpark(
        in context: inout GraphicsContext,
        center: CGPoint,
        radius: Double,
        rotation: Double,
        facets: [Color],
        split: Double = 0
    ) {
        let scale = radius / 344.0
        let upper: [(CGPoint, CGPoint, CGPoint, Color)] = [
            (CGPoint(x: 0, y: -344), CGPoint(x: 24, y: -150), CGPoint(x: 76, y: -76), facets[0]),
            (CGPoint(x: 344, y: 0), CGPoint(x: 150, y: -24), CGPoint(x: 76, y: -76), facets[1]),
            (CGPoint(x: 0, y: -344), CGPoint(x: -24, y: -150), CGPoint(x: -76, y: -76), facets[2]),
            (CGPoint(x: -344, y: 0), CGPoint(x: -150, y: -24), CGPoint(x: -76, y: -76), facets[3]),
        ]
        let lower: [(CGPoint, CGPoint, CGPoint, Color)] = [
            (CGPoint(x: 344, y: 0), CGPoint(x: 150, y: 24), CGPoint(x: 76, y: 76), facets[4]),
            (CGPoint(x: 0, y: 344), CGPoint(x: 24, y: 150), CGPoint(x: 76, y: 76), facets[5]),
            (CGPoint(x: -344, y: 0), CGPoint(x: -150, y: 24), CGPoint(x: -76, y: 76), facets[6]),
            (CGPoint(x: 0, y: 344), CGPoint(x: -24, y: 150), CGPoint(x: -76, y: 76), facets[7]),
        ]

        func drawHalf(_ halfFacets: [(CGPoint, CGPoint, CGPoint, Color)], offsetY: Double) {
            var halfContext = context
            halfContext.translateBy(x: center.x, y: center.y)
            halfContext.rotate(by: .radians(rotation - .pi / 4))
            halfContext.translateBy(x: 0, y: offsetY)
            halfContext.scaleBy(x: scale, y: scale)
            for (tip, control, inner, color) in halfFacets {
                var path = Path()
                path.move(to: .zero)
                path.addLine(to: tip)
                path.addQuadCurve(to: inner, control: control)
                path.closeSubpath()
                halfContext.fill(path, with: .color(color))
            }
        }

        drawHalf(upper, offsetY: -split)
        drawHalf(lower, offsetY: split)
    }
}
