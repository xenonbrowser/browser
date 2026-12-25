import SwiftUI
import XenonCore

/// Native Xenon error page over `StartGround`, tailored per failure kind with an opt-in Ion Drift mini-game
/// on Offline and Timed Out states.
struct PageErrorView: View {
    @EnvironmentObject private var browser: BrowserStore
    @Environment(\.showSheet) private var show
    @Environment(\.colorScheme) private var scheme
    @Environment(\.browserTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.tabOverviewPresented) private var overview
    @ObservedObject var tab: BrowserTab
    let error: PageError
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.pageControls) private var controls

    @State private var drift = IonDriftSession()
    @State private var stageWidth: CGFloat = 320
    @State private var showDetails = false

    private static let stageHeight: CGFloat = 232

    /// A certificate failure is a risk, so it looks the same in every theme. The other pages take the pane's theme.
    private var warning: Color? { error.kind == .certificate ? .orange : nil }

    /// The reason, badge and other supporting text.
    private var quiet: Color { theme.ink.opacity(0.72) }

    /// `BrowserRootView` supplies `nil` while Tab Overview covers live panes, and `$showsTabOverview` (`false`)
    /// when uncovered.
    private var isCoveredByOverview: Bool {
        overview?.wrappedValue != false
    }

    private var isTimelinePaused: Bool {
        if scenePhase != .active || isCoveredByOverview {
            return true
        }
        if drift.game.phase == .playing {
            return false
        }
        return reduceMotion
    }

    private var spaceShortcutEnabled: Bool {
        error.allowsMiniGame && !tab.editingAddress && !isCoveredByOverview
    }

    var body: some View {
        // In a short pane the illustration can otherwise push every recovery action below the fold.
        GeometryReader { space in
            let wide = space.size.width >= 510 && space.size.height < 460 && !typeSize.isAccessibilitySize
            let layout = wide ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 14))
            ScrollView {
                layout {
                    stageView
                        .frame(width: wide ? max(240, min(300, space.size.width * 0.4)) : nil)
                    recovery(sideBySide: wide)
                }
                .padding(.vertical, wide ? 10 : 20)
                .frame(maxWidth: wide ? 820 : 520)
                .frame(maxWidth: .infinity, minHeight: wide ? space.size.height : nil)
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollDismissesKeyboard(.immediately)
            .clipped()
            .foregroundStyle(theme.ink)
        }
        .padding(controls[tab.id]?.insets ?? EdgeInsets())
        .background { StartGround(warning: warning) }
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
            showDetails = false
            drift.reset(bestScore: tab.ionDriftBestScore)
        }
        .onChange(of: error) { _, _ in
            showDetails = false
            drift.reset(bestScore: tab.ionDriftBestScore)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active, drift.game.phase == .playing {
                drift.reset(bestScore: tab.ionDriftBestScore)
            }
        }
        .onChange(of: isCoveredByOverview) { _, covered in
            if covered, drift.game.phase == .playing {
                drift.reset(bestScore: tab.ionDriftBestScore)
            }
        }
        .onDisappear {
            drift.reset(bestScore: tab.ionDriftBestScore)
        }
    }

    private func recovery(sideBySide: Bool) -> some View {
        VStack(spacing: 14) {
            VStack(spacing: 5) {
                Text(error.title)
                    .font(.title2.weight(.semibold))
                    .multilineTextAlignment(.center)
                    .accessibilityIdentifier("PageErrorTitle")

                VStack(spacing: 2) {
                    if let host = error.host, !host.isEmpty {
                        Text(host)
                            .font(.footnote.monospaced())
                            .foregroundStyle(theme.ink.opacity(0.84))
                            .multilineTextAlignment(.center)
                            .accessibilityIdentifier("PageErrorHost")
                    }
                    Text(error.reason)
                        .font(.subheadline)
                        .foregroundStyle(quiet)
                        .multilineTextAlignment(.center)
                }
            }
            .padding(.horizontal, sideBySide ? 12 : 24)

            actionRow
                .padding(.top, 2)

            detailsDisclosure
                .padding(.horizontal, sideBySide ? 12 : 24)
        }
        .frame(maxWidth: .infinity)
    }

    private var stageView: some View {
        ZStack {
            TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: isTimelinePaused)) { timeline in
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
            .onTapGesture { handleStageTap() }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(stageAccessibilityLabel)
            .accessibilityHint(error.allowsMiniGame ? "Double-tap to play Ion Drift" : "")
            .accessibilityAddTraits(error.allowsMiniGame ? .isButton : .isImage)
            .accessibilityIdentifier("PageErrorStage")

            VStack {
                HStack {
                    Text(error.badge)
                        .font(.caption2.monospaced())
                        .foregroundStyle(quiet)
                    Spacer()
                    if drift.game.phase != .idle {
                        HStack(spacing: 10) {
                            Text("HI \(String(format: "%03d", drift.game.bestScore))")
                                .foregroundStyle(quiet)
                            Text(String(format: "%03d", drift.game.displayScore))
                                .fontWeight(.semibold)
                                .foregroundStyle(theme.ink)
                        }
                        .font(.caption2.monospaced())
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("IonDriftScore")
                    }
                }
                .padding(.horizontal, 22)
                .padding(.top, 8)

                Spacer()

                if error.allowsMiniGame, drift.game.phase != .playing {
                    HStack(spacing: 5) {
                        Image(systemName: "play.fill")
                            .font(.system(size: 9))
                        Text(drift.game.phase == .gameOver
                             ? "Score \(drift.game.displayScore) · Tap to drift again"
                             : "Tap Spark to drift")
                            .font(.caption.weight(.medium))
                    }
                    .foregroundStyle(quiet)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .floatingBrowserControl()
                    .padding(.bottom, 8)
                    .accessibilityIdentifier("IonDriftCue")
                }
            }
            .allowsHitTesting(false)
        }
        .frame(height: Self.stageHeight)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
            if width > 0 { stageWidth = width }
        }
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

    @ViewBuilder
    private var actionRow: some View {
        HStack(spacing: 12) {
            switch error.kind {
            case .offline:
                if tab.canRetryFailedNavigation {
                    primaryAction(title: "Retry", symbol: "arrow.clockwise", action: tab.retryFailedNavigation)
                }
                if !browser.readingList.isEmpty {
                    secondaryAction(title: "Offline Reading List", symbol: "book") {
                        show(.reading, tab)
                    }
                }
                secondaryAction(title: "Edit Address", symbol: "pencil") { tab.wantsAddressFocus = true }
                if tab.canGoBackFromFailure {
                    secondaryAction(title: "Back", symbol: "chevron.backward", action: tab.backFromFailure)
                }

            case .notFound:
                if let query = error.searchQuery {
                    primaryAction(title: "Search", symbol: "magnifyingglass") {
                        browser.search(query, in: tab)
                    }
                }
                secondaryAction(title: "Edit Address", symbol: "pencil") { tab.wantsAddressFocus = true }
                if tab.canRetryFailedNavigation {
                    secondaryAction(title: "Retry", symbol: "arrow.clockwise", action: tab.retryFailedNavigation)
                }
                if tab.canGoBackFromFailure {
                    secondaryAction(title: "Back", symbol: "chevron.backward", action: tab.backFromFailure)
                }

            case .certificate:
                if tab.canGoBackFromFailure {
                    primaryAction(title: "Back", symbol: "chevron.backward", action: tab.backFromFailure)
                }
                if tab.canRetryFailedNavigation {
                    secondaryAction(title: "Retry", symbol: "arrow.clockwise", action: tab.retryFailedNavigation)
                }
                secondaryAction(title: "Edit Address", symbol: "pencil") { tab.wantsAddressFocus = true }

            case .timedOut:
                if tab.canRetryFailedNavigation {
                    primaryAction(title: "Retry", symbol: "arrow.clockwise", action: tab.retryFailedNavigation)
                }
                secondaryAction(title: "Edit Address", symbol: "pencil") { tab.wantsAddressFocus = true }
                if tab.canGoBackFromFailure {
                    secondaryAction(title: "Back", symbol: "chevron.backward", action: tab.backFromFailure)
                }

            case .crashed:
                if tab.canRetryFailedNavigation {
                    primaryAction(title: "Reload", symbol: "arrow.clockwise", action: tab.retryFailedNavigation)
                }
                if tab.canGoBackFromFailure {
                    secondaryAction(title: "Back", symbol: "chevron.backward", action: tab.backFromFailure)
                }

            case .general:
                if tab.canRetryFailedNavigation {
                    primaryAction(title: "Retry", symbol: "arrow.clockwise", action: tab.retryFailedNavigation)
                }
                secondaryAction(title: "Edit Address", symbol: "pencil") { tab.wantsAddressFocus = true }
                if tab.canGoBackFromFailure {
                    secondaryAction(title: "Back", symbol: "chevron.backward", action: tab.backFromFailure)
                }
            }
        }
    }

    private func primaryAction(title: String, symbol: String, action: @escaping () -> Void) -> some View {
        BrowserControl(title: title, symbol: symbol, feedback: .silent, action: action)
            // A theme's tint is dark on its light paper and light on its dark paper.
            .foregroundStyle(warning == nil ? theme.paper : .black)
            .background(warning ?? theme.tint, in: Circle())
            .shadow(color: (warning ?? theme.tint).opacity(0.32), radius: 10, y: 3)
    }

    private func secondaryAction(title: String, symbol: String, action: @escaping () -> Void) -> some View {
        BrowserControl(title: title, symbol: symbol, feedback: .silent, action: action)
            .floatingBrowserControl()
    }

    private var detailsDisclosure: some View {
        VStack(spacing: 8) {
            Button {
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) {
                    showDetails.toggle()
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
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("PageErrorDetailsToggle")

            if showDetails {
                VStack(spacing: 5) {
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
                .frame(maxWidth: 320)
                .accessibilityIdentifier("PageErrorDetails")
            }
        }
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

/// Renders the faceted Liquid Glass Xenon X-spark (`Symbol.svg` geometry), tailored error scenes, and active
/// Ion Drift gameplay directly on `StartGround`.
struct IonDriftStageCanvas: View {
    @Environment(\.browserTheme) private var theme
    let kind: PageErrorKind
    let date: Date
    let game: IonDriftGame
    let isLight: Bool
    let reduceMotion: Bool

    private static let stars: [(x: Double, y: Double, r: Double)] = (0..<24).map { index in
        let i = Double(index)
        return (
            x: (i * 47.3).truncatingRemainder(dividingBy: 360.0),
            y: 22.0 + (i * 31.7).truncatingRemainder(dividingBy: 184.0),
            r: 0.8 + Double(index % 3) * 0.5
        )
    }

    var body: some View {
        Canvas { context, size in
            let w = size.width
            let h = size.height
            let t = reduceMotion ? 0.0 : date.timeIntervalSinceReferenceDate * 1.4
            let palette = sparkPalette

            // Ambient stars
            let starColor = theme.tint.opacity(isLight ? 0.18 : 0.28)
            for star in Self.stars {
                let sx = (star.x / 360.0) * w
                let sy = (star.y / 232.0) * h
                let rect = CGRect(x: sx - star.r, y: sy - star.r, width: star.r * 2, height: star.r * 2)
                context.fill(Path(ellipseIn: rect), with: .color(starColor))
            }

            if game.phase == .playing || game.phase == .gameOver {
                drawGameplay(in: &context, size: size, palette: palette)
            } else {
                drawIdleScene(in: &context, size: size, time: t, palette: palette)
            }
        }
        .accessibilityHidden(true)
    }

    private func drawGameplay(in context: inout GraphicsContext, size: CGSize, palette: [Color]) {
        let w = size.width
        let h = size.height
        let lineColor = isLight ? Color.primary.opacity(0.08) : Color.white.opacity(0.08)
        var bounds = Path()
        bounds.move(to: CGPoint(x: 0, y: 0.5))
        bounds.addLine(to: CGPoint(x: w, y: 0.5))
        bounds.move(to: CGPoint(x: 0, y: h - 0.5))
        bounds.addLine(to: CGPoint(x: w, y: h - 0.5))
        context.stroke(bounds, with: .color(lineColor), lineWidth: 1)

        // Ion trail
        if game.trail.count > 1 {
            for index in 1..<game.trail.count {
                let alpha = Double(index) / Double(game.trail.count)
                var seg = Path()
                seg.move(to: CGPoint(x: game.trail[index - 1].x, y: game.trail[index - 1].y))
                seg.addLine(to: CGPoint(x: game.trail[index].x, y: game.trail[index].y))
                let color = theme.tint.opacity(alpha * (isLight ? 0.48 : 0.72))
                context.stroke(seg, with: .color(color), style: StrokeStyle(lineWidth: alpha * 5, lineCap: .round))
            }
        }

        // Glass prism gates
        let gateFill = theme.tint.opacity(isLight ? 0.16 : 0.14)
        let gateStroke = theme.tint.opacity(0.9)
        for gate in game.gates {
            let topRect = CGRect(x: gate.x, y: -4, width: gate.width, height: max(0, gate.top + 4))
            let topPath = Path(roundedRect: topRect, cornerRadius: 6)
            context.fill(topPath, with: .color(gateFill))
            context.stroke(topPath, with: .color(gateStroke), lineWidth: 1)

            let bottomY = gate.top + gate.gap
            let bottomRect = CGRect(x: gate.x, y: bottomY, width: gate.width, height: max(0, h - bottomY + 4))
            let bottomPath = Path(roundedRect: bottomRect, cornerRadius: 6)
            context.fill(bottomPath, with: .color(gateFill))
            context.stroke(bottomPath, with: .color(gateStroke), lineWidth: 1)
        }

        // Collectible photons
        for photon in game.photons {
            let halo = CGRect(x: photon.x - 9, y: photon.y - 9, width: 18, height: 18)
            context.fill(Path(ellipseIn: halo), with: .color(theme.tint.opacity(0.2)))
            let dot = CGRect(x: photon.x - 4.5, y: photon.y - 4.5, width: 9, height: 9)
            context.fill(Path(ellipseIn: dot), with: .color(theme.tint))
        }

        // Particles
        for particle in game.particles {
            let radius = max(0.5, 2.2 * particle.life)
            let rect = CGRect(x: particle.x - radius, y: particle.y - radius, width: radius * 2, height: radius * 2)
            context.fill(Path(ellipseIn: rect), with: .color(theme.tint.opacity(particle.life)))
        }

        // Player spark halo + faceted X
        let playerCenter = CGPoint(x: IonDriftGame.playerX, y: game.playerY)
        drawHalo(in: &context, center: playerCenter, radius: 28, color: theme.tint, opacity: isLight ? 0.24 : 0.42)
        drawXenonSpark(
            in: &context,
            center: playerCenter,
            radius: 18,
            rotation: game.velocityY * 0.07,
            palette: palette,
            split: game.phase == .gameOver ? 5 : 0
        )
    }

    private func drawIdleScene(in context: inout GraphicsContext, size: CGSize, time: Double, palette: [Color]) {
        let center = CGPoint(x: size.width * 0.5, y: size.height * 0.5 - 4)
        let tint = theme.tint

        switch kind {
        case .offline, .general:
            // Broken dashed orbit wave
            var leftWave = Path()
            var rightWave = Path()
            let margin: Double = 24
            let gapHalf: Double = 34
            var startedLeft = false
            var startedRight = false
            var x = margin
            while x <= size.width - margin {
                let y = center.y + 44 + sin(x * 0.045 + time * 1.1) * 5
                if x < center.x - gapHalf {
                    if !startedLeft { leftWave.move(to: CGPoint(x: x, y: y)); startedLeft = true }
                    else { leftWave.addLine(to: CGPoint(x: x, y: y)) }
                } else if x > center.x + gapHalf {
                    if !startedRight { rightWave.move(to: CGPoint(x: x, y: y)); startedRight = true }
                    else { rightWave.addLine(to: CGPoint(x: x, y: y)) }
                }
                x += 3
            }
            let waveStyle = StrokeStyle(lineWidth: 1.6, lineCap: .round, dash: [4, 5])
            context.stroke(leftWave, with: .color(tint.opacity(0.32)), style: waveStyle)
            context.stroke(rightWave, with: .color(tint.opacity(0.32)), style: waveStyle)

            let pulse = 44 + sin(time * 1.6) * 5
            drawHalo(in: &context, center: center, radius: pulse, color: tint, opacity: isLight ? 0.24 : 0.34)
            let bob = sin(time * 1.5) * 4.5
            drawXenonSpark(
                in: &context,
                center: CGPoint(x: center.x, y: center.y + bob),
                radius: 34,
                rotation: sin(time * 0.7) * 0.08,
                palette: palette
            )

        case .notFound:
            for radius in [28.0, 54.0, 80.0] {
                let rect = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
                context.stroke(Path(ellipseIn: rect), with: .color(tint.opacity(0.16)), lineWidth: 1)
            }
            let sweep = time * 1.1
            var wedge = Path()
            wedge.move(to: center)
            wedge.addArc(center: center, radius: 80, startAngle: .radians(sweep - 0.65), endAngle: .radians(sweep), clockwise: false)
            wedge.closeSubpath()
            context.fill(
                wedge,
                with: .radialGradient(
                    Gradient(colors: [tint.opacity(isLight ? 0.26 : 0.34), tint.opacity(0)]),
                    center: center,
                    startRadius: 4,
                    endRadius: 80
                )
            )
            drawXenonSpark(in: &context, center: center, radius: 26, rotation: sweep * 0.14, palette: palette)

        case .certificate:
            let amber = Color(red: 0.96, green: 0.62, blue: 0.04)
            drawHalo(in: &context, center: center, radius: 66, color: amber, opacity: isLight ? 0.22 : 0.30)

            var shield = Path()
            shield.move(to: CGPoint(x: center.x, y: center.y - 56))
            shield.addLine(to: CGPoint(x: center.x + 44, y: center.y - 36))
            shield.addQuadCurve(to: CGPoint(x: center.x, y: center.y + 56), control: CGPoint(x: center.x + 44, y: center.y + 24))
            shield.addQuadCurve(to: CGPoint(x: center.x - 44, y: center.y - 36), control: CGPoint(x: center.x - 44, y: center.y + 24))
            shield.closeSubpath()
            context.fill(shield, with: .color(amber.opacity(0.11)))
            context.stroke(shield, with: .color(amber.opacity(0.58)), lineWidth: 1.6)

            var crack = Path()
            crack.move(to: CGPoint(x: center.x + 14, y: center.y - 42))
            crack.addLine(to: CGPoint(x: center.x + 4, y: center.y - 14))
            crack.addLine(to: CGPoint(x: center.x + 13, y: center.y + 2))
            crack.addLine(to: CGPoint(x: center.x - 4, y: center.y + 34))
            context.stroke(crack, with: .color(amber.opacity(0.7)), lineWidth: 1.4)

            drawXenonSpark(in: &context, center: center, radius: 24, rotation: 0, palette: palette)

        case .timedOut:
            for index in 0..<3 {
                let phase = (time * 0.35 + Double(index) / 3.0).truncatingRemainder(dividingBy: 1.0)
                let radius = 18 + phase * 74
                let rect = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
                context.stroke(Path(ellipseIn: rect), with: .color(tint.opacity((1 - phase) * 0.4)), lineWidth: 1.5)
            }
            drawXenonSpark(in: &context, center: center, radius: 28, rotation: sin(time * 0.8) * 0.05, palette: palette)

        case .crashed:
            drawHalo(in: &context, center: center, radius: 58, color: tint, opacity: isLight ? 0.22 : 0.32)
            let gap = 8 + abs(sin(time * 1.1)) * 9
            drawXenonSpark(in: &context, center: center, radius: 32, rotation: sin(time * 0.9) * 0.09, palette: palette, split: gap)
        }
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
        palette: [Color],
        split: Double = 0
    ) {
        let scale = radius / 344.0
        let upper: [(CGPoint, CGPoint, CGPoint, Color)] = [
            (CGPoint(x: 0, y: -344), CGPoint(x: 24, y: -150), CGPoint(x: 76, y: -76), palette[0]),
            (CGPoint(x: 344, y: 0), CGPoint(x: 150, y: -24), CGPoint(x: 76, y: -76), palette[1]),
            (CGPoint(x: 0, y: -344), CGPoint(x: -24, y: -150), CGPoint(x: -76, y: -76), palette[2]),
            (CGPoint(x: -344, y: 0), CGPoint(x: -150, y: -24), CGPoint(x: -76, y: -76), palette[3]),
        ]
        let lower: [(CGPoint, CGPoint, CGPoint, Color)] = [
            (CGPoint(x: 344, y: 0), CGPoint(x: 150, y: 24), CGPoint(x: 76, y: 76), palette[4]),
            (CGPoint(x: 0, y: 344), CGPoint(x: 24, y: 150), CGPoint(x: 76, y: 76), palette[5]),
            (CGPoint(x: -344, y: 0), CGPoint(x: -150, y: 24), CGPoint(x: -76, y: 76), palette[6]),
            (CGPoint(x: 0, y: 344), CGPoint(x: -24, y: 150), CGPoint(x: -76, y: 76), palette[7]),
        ]

        func drawHalf(_ facets: [(CGPoint, CGPoint, CGPoint, Color)], offsetY: Double) {
            var halfContext = context
            halfContext.translateBy(x: center.x, y: center.y)
            halfContext.rotate(by: .radians(rotation - .pi / 4))
            halfContext.translateBy(x: 0, y: offsetY)
            halfContext.scaleBy(x: scale, y: scale)
            for (tip, control, inner, color) in facets {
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

    /// The Spark's eight facets, from lit to shaded.
    private var sparkPalette: [Color] {
        if kind == .certificate {
            return [
                Color(red: 1.0, green: 0.98, blue: 0.92),
                Color(red: 0.99, green: 0.90, blue: 0.54),
                Color(red: 0.99, green: 0.83, blue: 0.30),
                Color(red: 0.96, green: 0.62, blue: 0.04),
                Color(red: 0.98, green: 0.75, blue: 0.14),
                Color(red: 0.85, green: 0.47, blue: 0.02),
                Color(red: 0.92, green: 0.35, blue: 0.05),
                Color(red: 0.71, green: 0.33, blue: 0.04),
            ]
        }
        // Lift the shaded facets off a dark ground.
        let lift = isLight ? 0 : 0.2
        let middle = theme.primary.mix(with: theme.secondary, by: 0.5)
        return [.white] + [
            (theme.primary, 0.82), (theme.primary, 0.66), (theme.primary, 0.3), (theme.primary, 0.48),
            (theme.primary, lift), (middle, lift), (theme.secondary, lift),
        ].map { $0.mix(with: .white, by: $1) }
    }
}
