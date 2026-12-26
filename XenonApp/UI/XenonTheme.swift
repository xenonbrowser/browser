import CoreMotion
import SwiftUI
import XenonCore

extension XenonTheme.Collection {
    static var appearanceDate: Date {
        #if DEBUG && targetEnvironment(simulator)
        // Preview seasonal layouts without changing the simulator's system clock.
        if let value = UserDefaults.standard.string(forKey: "xenon.appearance.previewDate"),
           let date = try? Date(value, strategy: .iso8601) { return date }
        #endif
        return .now
    }

    @MainActor var available: Self { SupportStore.shared.offers(self) ? self : .standard }

    static func saved(in defaults: UserDefaults) -> Self {
        defaults.string(forKey: themeKey).flatMap(Self.init) ?? .standard
    }

    /// Whether the winter theme replaces the saved one during Christmas week.
    static func keepsChristmas(in defaults: UserDefaults) -> Bool {
        func on(_ key: String) -> Bool { defaults.object(forKey: key) == nil || defaults.bool(forKey: key) }
        return holiday(duringChristmasWeek: true, automatic: on(holidaysKey), christmas: on(christmasKey)) != nil
    }

    /// Only an explicit theme choice replaces a custom background.
    func apply(in defaults: UserDefaults = .standard, at date: Date = Self.appearanceDate) {
        // A deliberate choice (including a discovery) takes effect even during Christmas week.
        if Self.isChristmasWeek(date), Self.keepsChristmas(in: defaults) {
            defaults.set(false, forKey: Self.christmasKey)
        }
        defaults.removeObject(forKey: Self.groundKey)
        defaults.set(rawValue, forKey: Self.themeKey)
    }

    var requirement: AppIconCategory.Requirement? {
        switch self {
        case .standard, .christmas: nil
        case .t3: .t3Visit
        case .aurora, .ember, .rewind, .ripple, .orbit: .supporter
        case .opal, .alloy, .gold, .diamond: .qualifyingTip
        }
    }
}

extension XenonTheme {
    /// Match the result of applying a theme, without clearing the saved start-page background.
    var previewingBackground: XenonTheme {
        var preview = self
        preview.ownsBackground = true
        return preview
    }

    /// No override means the start page follows the browser, including a later theme change.
    @MainActor func background(_ choice: Collection?) -> XenonTheme {
        ownsBackground ? self : choice?.available.palette ?? self
    }

    /// Keep the winter landscape behind native content. Other collections keep their plain sheet canvas.
    @ViewBuilder var surfaceCanvas: some View {
        if collection == .christmas { startCanvas() } else { canvas }
    }

    /// GoldSky's rings share a center at (1150, 335.8) in the 2300 × 860 artwork.
    /// Cover both sides of the mark vertically and keep its tips inside the innermost ring.
    func horizonFrame(in size: CGSize, markSize: CGFloat, centerY: CGFloat) -> CGRect {
        guard collection == .gold else {
            let width = max(size.width, size.height * 2.68)
            return CGRect(x: (size.width - width) / 2, y: 0, width: width, height: size.height)
        }
        let scale = max(centerY / 335.8, (size.height - centerY) / (860 - 335.8), markSize / 260)
        return CGRect(x: size.width / 2 - 1150 * scale, y: centerY - 335.8 * scale,
                      width: 2300 * scale, height: 860 * scale)
    }

    /// On wide windows only stretch the outer scenery. The middle 60% contains all the rings.
    func horizon(markSize: CGFloat = 0, centerY: CGFloat? = nil, live: Bool = false) -> some View {
        Canvas { context, size in
            let sky = context.resolve(Image(decorative: collection.rawValue + "Sky"))
            let frame = horizonFrame(in: size, markSize: markSize, centerY: centerY ?? size.height / 2)
            context.draw(sky, in: frame)
            if frame.width < size.width {
                let edge = (size.width - frame.width * 0.6) / 2
                let width = edge / 0.2
                for left in [true, false] {
                    var side = context
                    side.clip(to: Path(CGRect(x: left ? 0 : size.width - edge, y: 0, width: edge, height: size.height)))
                    side.draw(sky, in: CGRect(x: left ? 0 : size.width - width, y: frame.minY,
                                              width: width, height: frame.height))
                }
            }
        }
        .hueRotation(collection == .christmas ? .degrees(markHue) : artworkHue)
        .overlay {
            if live, collection == .christmas { Snowfall() }
        }
        .mask(LinearGradient(stops: [.init(color: .black, location: 0.7), .init(color: .clear, location: 1)],
                             startPoint: .top, endPoint: .bottom))
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// The full-size T3 header is a periodic-table cell. Small favicons keep just the glyph.
    @ViewBuilder func headerMark(size: CGFloat) -> some View {
        if collection == .t3, size >= 40 {
            let unit = size / 80
            let outline = RoundedRectangle(cornerRadius: 10 * unit, style: .continuous)
            ZStack {
                outline.fill(Color(red: 0.025, green: 0.06, blue: 0.16).opacity(0.56))
                outline.strokeBorder(.white.opacity(0.84), lineWidth: 1.6 * unit)
                HStack(alignment: .firstTextBaseline) {
                    Text(verbatim: "54").font(.system(size: 12 * unit, weight: .bold))
                    Spacer(minLength: 0)
                    Text(verbatim: "131.293").font(.system(size: 9 * unit, weight: .medium))
                }
                .padding(.horizontal, 7 * unit)
                .offset(y: -28 * unit)
                mark.frame(width: 52 * unit, height: 52 * unit)
                Text(verbatim: "Xenon")
                    .font(.system(size: 11 * unit, weight: .semibold))
                    .offset(y: 27 * unit)
            }
            .foregroundStyle(.white)
            .environment(\.layoutDirection, .leftToRight)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
        } else {
            mark.frame(width: size, height: size)
        }
    }

    static let window = Color(uiColor: .systemGroupedBackground)
    func badgeGradient(isPrivate: Bool) -> LinearGradient {
        LinearGradient(colors: isPrivate ? [tertiary, secondary] : [primary, secondary],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    /// Controls and notices rise from their resting edge and settle as one piece.
    @MainActor static let rise = AnyTransition.scale(scale: 0.9, anchor: .bottom)
        .combined(with: .offset(y: 16)).combined(with: .opacity)

    /// Fades like `.opacity`, but a view on its way out takes no touch. A page covered while the address is typed
    /// in gets a tap made as the cover fades, not the cover.
    @MainActor static let fade = AnyTransition(Fade())

    private struct Fade: Transition {
        func body(content: Content, phase: TransitionPhase) -> some View {
            content.opacity(phase.isIdentity ? 1 : 0).allowsHitTesting(phase.isIdentity)
        }
    }
}

/// Gravity and inertial force in screen coordinates. Motion never gets stored or published to SwiftUI.
@MainActor @Observable final class SnowMotion {
    @ObservationIgnored private var acceleration: CGVector?
    @ObservationIgnored private var kick = Date.distantPast
    @ObservationIgnored private var jolt = Date.distantPast
    @ObservationIgnored private var viewRelative = false
    /// How many panes have snow falling in view. The motion sensor rests while there are none.
    fileprivate(set) var movingPanes = 0
    fileprivate let surfaces = NSHashTable<SnowSurface.Layer>.weakObjects()
    private let sensor: @Sendable () -> CMMotionManager

    init(sensor: @escaping @Sendable () -> CMMotionManager = { CMMotionManager() }) { self.sensor = sensor }

    /// Inactivity suspends the clocks. Only disabling snow withdraws the scene's owner.
    func playback(enabled: Bool, phase: ScenePhase) -> (owner: SnowMotion?, running: Bool) {
        (enabled ? self : nil, enabled && phase == .active)
    }

    func nudge() { kick = .now }
    func resetMotion() {
        acceleration = nil
        viewRelative = false
        jolt = .distantPast
    }

    /// Body-relative updates already include the current display and its rotation. Only raw
    /// hardware-frame samples need the legacy interface transform.
    static func project(_ vector: CGVector, orientation: UIInterfaceOrientation, viewRelative: Bool) -> CGVector {
        guard !viewRelative else { return vector }
        let x = vector.dx, y = vector.dy
        switch orientation {
        case .landscapeLeft: return CGVector(dx: -y, dy: x)
        case .landscapeRight: return CGVector(dx: y, dy: -x)
        case .portraitUpsideDown: return CGVector(dx: -x, dy: -y)
        default: return vector
        }
    }

    func force(at date: Date, orientation: UIInterfaceOrientation) -> CGVector {
        var projected = acceleration.map {
            Self.project($0, orientation: orientation, viewRelative: viewRelative)
        } ?? CGVector(dx: 0, dy: 1)
        // Tapping the mark gives the same particles a short impulse, including in the simulator.
        if date.timeIntervalSince(kick) < 0.1 { projected.dy -= 3.6 }
        else if date.timeIntervalSince(jolt) < 0.09 { projected.dy = min(projected.dy, -1.8) }
        return projected
    }

    @concurrent func observeMovement(relativeTo view: UIView?) async throws {
        let manager = sensor()
        guard manager.isDeviceMotionAvailable else { return }
        let aligned: Bool
        if #available(iOS 27, *), let view {
            manager.deviceMotionBody = view
            aligned = true
        } else {
            aligned = false
        }
        manager.deviceMotionUpdateInterval = 1.0 / 30
        manager.startDeviceMotionUpdates()
        defer { manager.stopDeviceMotionUpdates() }
        while !Task.isCancelled {
            try await Task.sleep(for: .milliseconds(33))
            guard let sample = manager.deviceMotion else { continue }
            let g = sample.gravity, a = sample.userAcceleration
            // Gravity can load the ledge, but only actual acceleration can knock a patch into the air.
            let impact = a.x * a.x + a.y * a.y + a.z * a.z
            await update(CGVector(dx: g.x - a.x, dy: a.y - g.y), impact: impact, aligned: aligned)
        }
    }

    private func update(_ vector: CGVector, impact: Double, aligned: Bool) {
        guard !Task.isCancelled else { return }
        viewRelative = aligned
        if impact > 0.85 * 0.85 { jolt = .now }
        let prior = acceleration ?? vector
        // Filter hand tremor without losing the direction of a deliberate movement.
        acceleration = CGVector(dx: prior.dx + (vector.dx - prior.dx) * 0.34,
                                dy: prior.dy + (vector.dy - prior.dy) * 0.34)
    }
}

/// A grain keeps its position and velocity when it leaves a support. No snow exists until it falls.
struct Snowpack {
    /// Each small landing column holds up to three overlapping grains.
    static let spacing: CGFloat = 2

    /// One or two physical pixels, including on 3x displays. A fractional origin blurs a flake over extra pixels.
    static func speck(x: CGFloat, y: CGFloat, depth: CGFloat, scale: CGFloat) -> CGRect {
        let side: CGFloat = depth < 0.55 ? 1 : 2
        return CGRect(x: (x * scale).rounded() / scale, y: (y * scale).rounded() / scale,
                      width: side / scale, height: side / scale)
    }

    var scale: CGFloat = 2
    private var layerHeight: CGFloat { 2 / scale }

    private func landingY(_ surface: CGFloat, depth: Int) -> CGFloat {
        surface - layerHeight * (0.5 + CGFloat(depth))
    }

    /// Only visible time with actual deposits counts. A thaw has to finish before frost can return.
    struct Frost {
        private var age = 0.0
        private var thaw: (from: Double, elapsed: Double)?
        private(set) var coverage = 0.0

        mutating func advance(seconds: Double, amount: Snowfall.Amount, settled: Int, shaken: Bool) {
            if shaken {
                age = 0
                if thaw == nil, coverage > 0 { thaw = (coverage, 0) }
            }
            if var melt = thaw {
                melt.elapsed += seconds
                let t = min(1, melt.elapsed / 1.25)
                coverage = melt.from * (1 - t * t * (3 - 2 * t))
                thaw = t < 1 ? melt : nil
                return
            }
            guard !shaken, amount != .off, settled >= 16 else { return }
            let previous = age
            age += seconds
            let growth = max(0, age - max(45, previous))
            coverage = min(1, coverage + growth * amount.density / 8)
        }
    }

    struct Ledge {
        let id: UUID
        var frame: CGRect
        let radius: CGFloat
        var draggable = false

        private var corner: CGFloat { min(radius, frame.width / 2, frame.height / 2) }

        /// A flake outside the crown can still hit the side. Follow the horizontal chord at
        /// the new height rather than letting drift carry the flake back inside a rounded end.
        func deflect(_ flake: inout Flake) {
            guard flake.x >= frame.minX, flake.x <= frame.maxX,
                  flake.y >= frame.minY, flake.y <= frame.maxY else { return }
            let r = corner
            let dy = max(0, r - min(flake.y - frame.minY, frame.maxY - flake.y))
            let inset = r - sqrt(max(0, r * r - dy * dy))
            guard flake.x >= frame.minX + inset, flake.x <= frame.maxX - inset else { return }
            if flake.vy < 0, flake.y > frame.midY, let top = surface(at: flake.x) {
                flake.y = frame.maxY - (top.y - frame.minY) + 1
                flake.vy = 0
            } else {
                let right = flake.x >= frame.midX
                flake.x = right ? frame.maxX - inset + 1 : frame.minX + inset - 1
                flake.vx = right ? 5 : -5
            }
        }

        /// Height and outward slope of a rounded rectangle, including a fully semicircular rail.
        func surface(at x: CGFloat) -> (y: CGFloat, slope: CGFloat)? {
            guard x >= frame.minX, x <= frame.maxX else { return nil }
            let r = corner
            let dx = x - min(frame.maxX - r, max(frame.minX + r, x))
            guard r > 0, dx != 0 else { return (frame.minY, 0) }
            return (frame.minY + r - sqrt(max(0, r * r - dx * dx)), dx / r)
        }
    }

    struct Flake {
        var x, y: CGFloat
        var vx: CGFloat = 0
        var vy: CGFloat = 65
        var support: UUID?
        var loose = false
        var depth: CGFloat = 0.5
        var phase: Double = 0
        var stress: Double = 0
    }

    /// Dry friction arrests a slide. Reversing a tilt has to break the resting snow loose again.
    /// Neighbors share a fracture threshold, but no part of a long ledge is permanently pinned.
    private static func shift(_ flake: inout Flake, slope: Double, patch: Double,
                              dragging: Bool, dt: Double) -> Bool {
        let load = abs(slope) - 0.4
        if !flake.loose {
            flake.stress = max(0, flake.stress + dt * (load > 0 ? load : -0.5))
            let fracture = 0.025 + 0.046 * (1 + cos(patch * 1.7))
            guard dragging || flake.stress >= fracture else { return false }
            let direction = slope < 0 ? -1.0 : 1.0
            flake.vx = direction * (dragging ? 175 : min(175, 72 + 65 * abs(slope) + 18 * sin(patch * 2.3)))
            flake.loose = true
            return true
        }
        let direction = flake.vx < 0 ? -1.0 : 1.0
        let drive = slope * direction
        let speed = abs(flake.vx) + (drive >= 0.36 ? 290 * (drive - 0.5) : -620) * dt
        if speed < 16 {
            flake.stress = 0
            flake.loose = false
            flake.vx = 0
        } else {
            flake.vx = direction * min(175, speed)
        }
        return false
    }

    private(set) var flakes: [Flake] = []
    private var previous: [UUID: CGRect] = [:]
    private(set) var shed = false
    private var deposits: [[Int]] = []
    private var supply = 0.0
    private var sequence = 0

    mutating func drop(_ flake: Flake) { flakes.append(flake) }

    /// Lets snow fall from the time of the last frame to this one, and returns the seconds that passed. A long pause
    /// counts as one slow frame.
    @discardableResult
    mutating func advance(date: TimeInterval, last: TimeInterval, in size: CGSize, amount: Snowfall.Amount,
                          ledges: [Ledge] = [], force: CGVector = CGVector(dx: 0, dy: 1)) -> TimeInterval {
        let seconds = min(0.05, date - last)
        guard seconds > 0 else { return 0 }
        precipitate(width: size.width, top: 0, amount: amount, seconds: seconds)
        step(seconds: seconds, size: size, ledges: ledges, force: force)
        return seconds
    }

    /// Adds the flakes in the air. The settled ones are drawn by their ledge, see `snowline`.
    func draw(in path: CGMutablePath, scale: CGFloat) {
        for flake in flakes where flake.support == nil {
            path.addRect(Self.speck(x: flake.x, y: flake.y, depth: flake.depth, scale: scale))
        }
    }

    var settled: Int { flakes.count { $0.support != nil } }

    /// A start page that comes back builds its controls again. Its snow stays on those that stand where it settled.
    mutating func resettle(on ledges: [Ledge]) {
        func meets(_ a: CGRect, _ b: CGRect) -> Bool {
            max(abs(a.minX - b.minX), abs(a.minY - b.minY), abs(a.maxX - b.maxX), abs(a.maxY - b.maxY)) < 1
        }
        let successors = previous.compactMapValues { old in ledges.first { meets($0.frame, old) }?.id }
        for i in flakes.indices { flakes[i].support = flakes[i].support.map { successors[$0] ?? $0 } }
        previous = Dictionary(ledges.map { ($0.id, $0.frame) }, uniquingKeysWith: { _, last in last })
    }

    /// Fresh flakes enter at the upper boundary, even when the page has many rows.
    mutating func precipitate(width: CGFloat, top: CGFloat, amount: Snowfall.Amount, seconds: Double) {
        guard width > 0 else { return }
        supply += min(100, width * amount.density) * seconds
        while supply >= 1 {
            supply -= 1
            guard flakes.count < 1400 else { continue }
            sequence += 1
            let u = (Double(sequence) * 0.618033989).truncatingRemainder(dividingBy: 1)
            let v = (Double(sequence) * 0.414213562).truncatingRemainder(dividingBy: 1)
            drop(Flake(x: u * width, y: top - 1, vx: sin(Double(sequence)) * 9, vy: 38 + 42 * v, depth: v, phase: Double(sequence) * 2.4))
        }
    }

    mutating func step(seconds dt: Double, size: CGSize, ledges: [Ledge], force: CGVector) {
        guard dt > 0 else { return }
        shed = false
        var heights = ledges.map { [Int](repeating: 0, count: Int($0.frame.width / Self.spacing) + 1) }
        let indices = Dictionary(ledges.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { _, last in last })
        // A recycled row takes its own snow out of view instead of dropping it into the viewport.
        flakes.removeAll { $0.support.map { indices[$0] == nil } ?? false }
        // Tilt loads the snow on a ledge. It should barely disturb the air.
        let down = force.dy
        let crosswind = min(1, max(-1, force.dx))
        var retained = 0
        for i in flakes.indices {
            var f = flakes[i]
            var merged = false
            defer {
                if !merged {
                    flakes[retained] = f
                    retained += 1
                }
            }
            if let id = f.support, let index = indices[id], let old = previous[id] {
                let edge = ledges[index]
                let dx = edge.frame.midX - old.midX, dy = edge.frame.minY - old.minY
                // A scrolling row carries its deposits. Only a handle drag imparts inertia.
                let speed = edge.draggable ? hypot(dx, dy) / dt : 0
                f.x += dx * max(0, 1 - speed / 220)
                let patch = floor((f.x - edge.frame.minX) / 14)
                if let contact = edge.surface(at: f.x), down > -0.32 {
                    let slope = force.dx + contact.slope * 0.36
                    if Self.shift(&f, slope: slope, patch: patch, dragging: speed >= 220, dt: dt) {
                        shed = true
                    }
                    f.x += f.vx * dt
                    if let next = edge.surface(at: f.x) {
                        let bin = Int((f.x - edge.frame.minX) / Self.spacing)
                        let depth = heights[index][bin]
                        // Moving patches keep their visible mass until the last grain leaves the ledge.
                        f.y = landingY(next.y, depth: min(2, depth))
                        heights[index][bin] = min(3, depth + 1)
                        continue
                    }
                    f.vy = 0
                } else {
                    // A lift can land back on the same control. A dragged rail can move out from under it.
                    if edge.draggable {
                        f.vx += max(-120, min(120, dx / dt * 0.22))
                        f.vy = min(0, max(-145, dy / dt * 0.35))
                    }
                    if down < -0.32 {
                        // Break a ridge into chunks instead of lifting the whole line in parallel.
                        f.vx += 64 * crosswind + 48 * sin(patch * 2.3)
                        f.vy += max(-210, down * (46 + 13 * cos(patch * 1.7)))
                    }
                    shed = true
                    f.loose = true
                }
            }
            f.support = nil
            let oldY = f.y
            f.phase += dt * (1.35 + f.depth)
            let breeze = 7 * sin(f.phase) + 3 * sin(1.9 * f.phase) + crosswind * (4 + 5 * f.depth)
            // Loose clumps carry their own momentum. Fresh flakes drift toward a low terminal speed.
            let response = f.loose ? 1.9 : 3.2
            let fall = f.loose ? 255 : 38 + 42 * f.depth
            f.vx += (breeze - f.vx) * response * dt
            f.vy += (fall - f.vy) * response * dt
            f.x += f.vx * dt
            f.y += f.vy * dt
            // Intersect the flake's path with the moving top edge. A fast scroll can cross several
            // rows in one frame, so use the first contact, independent of registration order.
            var hit: (index: Int, column: Int, y: CGFloat, time: CGFloat)?
            for (index, edge) in ledges.enumerated() {
                guard let contact = edge.surface(at: f.x) else { continue }
                let column = Int((f.x - edge.frame.minX) / Self.spacing)
                let depth = heights[index][column]
                let y = landingY(contact.y, depth: depth)
                let rise = edge.draggable ? 0 : (previous[edge.id]?.minY ?? edge.frame.minY) - edge.frame.minY
                let travel = f.y - oldY + rise
                guard travel > 0, oldY <= contact.y + rise, f.y >= y else { continue }
                let time = max(0, (y + rise - oldY) / travel)
                if time < (hit?.time ?? .infinity) { hit = (index, column, y, time) }
            }
            if let hit {
                f.y = hit.y
                var bin = hit.column
                let edge = ledges[hit.index]
                if heights[hit.index][bin] >= 3 {
                    // A full column compacts into its immediate neighbors. Excess snowfall merges
                    // into the packed surface without supplying horizontal momentum.
                    guard let neighbor = [bin - 1, bin + 1].first(where: {
                        heights[hit.index].indices.contains($0) && heights[hit.index][$0] < 3
                    }) else {
                        merged = true
                        continue
                    }
                    bin = neighbor
                    f.x = min(edge.frame.maxX, edge.frame.minX + (CGFloat(bin) + 0.5) * Self.spacing)
                    if let next = edge.surface(at: f.x) {
                        f.y = landingY(next.y, depth: heights[hit.index][bin])
                    }
                }
                f.vx = 0
                f.vy = 0
                f.stress = 0
                f.loose = false
                f.support = edge.id
                heights[hit.index][bin] += 1
            } else {
                for edge in ledges { edge.deflect(&f) }
            }
        }
        flakes.removeLast(flakes.count - retained)
        flakes.removeAll { $0.y > size.height + 8 || $0.y < -120 || $0.x < -8 || $0.x > size.width + 8 }
        previous = indices.mapValues { ledges[$0].frame }
        deposits = heights
    }

    /// Deposits live in the fixture's own coordinates. A scroll moves them with the row,
    /// even between two physics ticks.
    func snowline(on edge: Ledge, at index: Int) -> CGPath? {
        guard deposits.indices.contains(index), deposits[index].contains(where: { $0 > 0 }) else { return nil }
        let columns = deposits[index]
        var local = edge
        local.frame.origin = .zero
        let path = CGMutablePath()
        var floor: [CGPoint] = []
        for i in columns.indices {
            let left = i == 0 ? 0 : columns[i - 1]
            let right = i + 1 == columns.count ? 0 : columns[i + 1]
            let depth = CGFloat(left + 2 * columns[i] + right) / 4
            let x = min(local.frame.width, (CGFloat(i) + 0.5) * Self.spacing)
            guard let contact = local.surface(at: x) else { continue }
            let base = CGPoint(x: x, y: contact.y)
            let top = CGPoint(x: base.x, y: base.y - depth * layerHeight)
            if floor.isEmpty { path.move(to: top) } else { path.addLine(to: top) }
            floor.append(base)
        }
        for point in floor.reversed() { path.addLine(to: point) }
        path.closeSubpath()
        return path
    }
}

struct SnowCap: View {
    @Environment(\.snowpack) private var snow
    @Environment(\.snowPane) private var pane
    @Environment(\.browserTheme) private var theme
    let radius: CGFloat
    var draggable = false

    var body: some View {
        if let pane, snow != nil, theme.collection == .christmas {
            SnowSurface(radius: radius, draggable: draggable)
                .id(pane)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

/// Hands a window's snow to the views that draw it, and lets the device move it.
struct SnowPlayback: ViewModifier {
    let snow: SnowMotion
    let isChristmas: Bool
    let window: () -> UIWindow?
    @Environment(\.scenePhase) private var phase
    @Environment(\.browserAnimation) private var motion
    @AppStorage(Snowfall.Amount.key) private var amount = Snowfall.Amount.medium
    @AppStorage(Snowfall.Amount.settlesKey) private var settles = true
    @AppStorage(Snowfall.Amount.movementKey) private var movement = true

    func body(content: Content) -> some View {
        let playback = snow.playback(enabled: isChristmas && motion != nil && amount != .off, phase: phase)
        let followsDevice = playback.running && movement && snow.movingPanes > 0
        content
            .environment(\.snowpack, playback.owner)
            .environment(\.snowRunning, playback.running)
            .environment(\.snowAmount, amount)
            .environment(\.snowSettles, settles)
            .task(id: followsDevice) {
                snow.resetMotion()
                if followsDevice {
                    try? await snow.observeMovement(relativeTo: window())
                }
            }
    }
}

extension View {
    func winterWeather(panes: [(tab: BrowserTab, frame: CGRect)], orientation: UIInterfaceOrientation,
                       visible: Bool, exposed: Bool) -> some View {
        overlay {
            ForEach(panes, id: \.tab.id) { pane in
                StartPageWeather(tab: pane.tab) {
                    SnowField(tab: pane.tab, orientation: orientation, exposed: exposed && visible)
                        .opacity(visible ? 1 : 0)
                        .frame(width: pane.frame.width, height: pane.frame.height)
                        .clipped()
                        .position(x: pane.frame.midX, y: pane.frame.midY)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
        }
    }
}

/// Snow falls only while a pane shows its start page. A website's controls stay clear.
private struct StartPageWeather<Content: View>: View {
    @ObservedObject var tab: BrowserTab
    @ViewBuilder let content: () -> Content

    var body: some View {
        if tab.url == nil { content() }
    }
}

/// The sky displays screen-space flakes. A cap uses the same layer, but its local path
/// follows the underlying view and its bounds are also the collision geometry.
struct SnowSurface: UIViewRepresentable {
    var resting = false
    var radius: CGFloat?
    var draggable = false

    final class Layer: UIView {
        override class var layerClass: AnyClass { CAShapeLayer.self }
        let id = UUID()
        var pane: UUID?
        var resting = false
        var radius: CGFloat?
        var draggable = false
        var flakes: CAShapeLayer { layer as! CAShapeLayer }
        weak var owner: SnowMotion?
    }

    func makeUIView(context: Context) -> Layer {
        let view = Layer()
        view.isUserInteractionEnabled = false
        view.accessibilityElementsHidden = true
        view.clipsToBounds = radius == nil
        view.flakes.fillColor = UIColor.white.withAlphaComponent(radius == nil ? 0.9 : 1).cgColor
        if radius != nil {
            view.flakes.shadowOffset = CGSize(width: 0, height: 1)
            view.flakes.shadowOpacity = 0.42
            view.flakes.shadowRadius = 1
        }
        return view
    }

    func updateUIView(_ view: Layer, context: Context) {
        view.pane = context.environment.snowPane
        view.resting = resting
        view.radius = radius
        view.draggable = draggable
        view.flakes.contentsScale = context.environment.displayScale
        if radius != nil {
            view.flakes.shadowColor = UIColor(context.environment.browserTheme.secondary).cgColor
        }
        if view.owner !== context.environment.snowpack {
            view.owner?.surfaces.remove(view)
            view.flakes.path = nil
            view.owner = context.environment.snowpack
            view.owner?.surfaces.add(view)
        }
    }

    static func dismantleUIView(_ view: Layer, coordinator: ()) {
        view.owner?.surfaces.remove(view)
    }
}

/// Advance the registered shape layers. A frame never invalidates a browser control's accessibility tree.
private struct SnowField: UIViewRepresentable {
    let tab: BrowserTab
    let orientation: UIInterfaceOrientation
    let exposed: Bool
    @Environment(\.snowpack) private var motion

    func makeUIView(context: Context) -> Field {
        let field = Field(tab: tab)
        field.isUserInteractionEnabled = false
        field.accessibilityElementsHidden = true
        field.clipsToBounds = true
        return field
    }

    func updateUIView(_ field: Field, context: Context) {
        field.scale = context.environment.displayScale
        field.amount = context.environment.snowAmount
        field.exposed = exposed
        field.collects = context.environment.snowSettles
        field.active = context.environment.snowRunning
        field.orientation = orientation
        field.motion = motion
        field.updateClock()
    }

    static func dismantleUIView(_ field: Field, coordinator: ()) { field.stop() }

    final class Field: UIView {
        var amount = Snowfall.Amount.medium
        var collects = true
        var exposed = true
        private var surfaces: [SnowSurface.Layer] {
            motion?.surfaces.allObjects.filter { $0.pane == tab.id && $0.window === window } ?? []
        }
        var active = false
        var orientation = UIInterfaceOrientation.portrait
        private let tab: BrowserTab
        weak var motion: SnowMotion? {
            willSet { if newValue !== motion { pause() } }
        }
        private var pack: Snowpack
        /// Where the controls stood a frame ago, until a page that came back has come to rest under its snow.
        private var arriving: [CGRect]?
        private var frost = Snowpack.Frost()
        private var crystals: [CALayer] = []
        private let ice = CALayer()
        private let statusFade = CAGradientLayer()
        private let mist = CAGradientLayer()
        private var preparation: Task<Void, Never>?
        private var lastCoverage = 0.0
        var scale: CGFloat {
            get { pack.scale }
            set { pack.scale = newValue }
        }
        private var link: CADisplayLink?
        private var last: CFTimeInterval?

        init(tab: BrowserTab) {
            self.tab = tab
            pack = tab.snowpack ?? Snowpack()
            arriving = tab.snowpack == nil ? nil : []
            tab.snowpack = nil
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            updateClock()
        }

        /// Prepare just one texture off the main actor and share it across the four corners.
        private func prepareFrost() {
            guard preparation == nil, crystals.isEmpty else { return }
            preparation = Task { [weak self] in
                let image = await Task.detached(priority: .utility) {
                    UIImage(named: "ChristmasFrost")?.preparingForDisplay()?.cgImage
                }.value
                guard !Task.isCancelled, let self, let image else { return }
                statusFade.colors = [UIColor.black.withAlphaComponent(0.38).cgColor, UIColor.black.cgColor]
                ice.mask = statusFade
                layer.addSublayer(ice)
                mist.type = .radial
                mist.startPoint = CGPoint(x: 0.5, y: 0.5)
                mist.endPoint = CGPoint(x: 1, y: 1)
                mist.colors = [UIColor.white.withAlphaComponent(0.04).cgColor,
                               UIColor.systemCyan.withAlphaComponent(0.12).cgColor,
                               UIColor.white.withAlphaComponent(0.40).cgColor]
                mist.opacity = 0
                ice.addSublayer(mist)
                for index in 0..<4 {
                    let fern = CALayer()
                    fern.contents = image
                    fern.anchorPoint = .zero
                    fern.opacity = 0
                    fern.setAffineTransform(CGAffineTransform(scaleX: index.isMultiple(of: 2) ? 1 : -1,
                                                             y: index < 2 ? 1 : -1))
                    let reveal = CAGradientLayer()
                    reveal.type = .radial
                    reveal.startPoint = .zero
                    reveal.colors = [UIColor.black.cgColor, UIColor.black.cgColor, UIColor.clear.cgColor]
                    reveal.locations = [0, 0.52, 1]
                    fern.mask = reveal
                    ice.addSublayer(fern)
                    crystals.append(fern)
                }
            }
        }

        /// Ice grows along the frame rather than scaling the crystal pattern. The center stays legible.
        private func showFrost(_ value: Double) {
            guard value > 0 || lastCoverage > 0 else { return }
            if value > 0 { prepareFrost() }
            guard !crystals.isEmpty else { return }
            lastCoverage = value
            ice.frame = bounds
            statusFade.frame = bounds
            let band = safeAreaInsets.top
            statusFade.locations = [NSNumber(value: band / max(1, bounds.height)),
                                    NSNumber(value: min(1, (band + 72) / max(1, bounds.height)))]
            mist.frame = bounds
            mist.opacity = Float(value)
            let dimension = min(bounds.width, bounds.height)
            for (index, fern) in crystals.enumerated() {
                let side = dimension * [0.64, 0.54, 0.81, 0.72][index]
                fern.bounds = CGRect(x: 0, y: 0, width: side, height: side)
                fern.position = CGPoint(x: index.isMultiple(of: 2) ? 0 : bounds.width, y: index < 2 ? 0 : bounds.height)
                fern.mask?.frame = fern.bounds
                let reach = 0.04 + value
                (fern.mask as? CAGradientLayer)?.endPoint = CGPoint(x: reach, y: reach)
                fern.opacity = Float(min(0.70, value * 1.7))
            }
        }

        private func pause() {
            if link != nil { motion?.movingPanes -= 1 }
            link?.invalidate()
            link = nil
            last = nil
        }

        func stop() {
            pause()
            // A tab left on its start page keeps its snow. One that opened a website starts afresh.
            tab.snowpack = motion != nil && tab.url == nil ? pack : nil
            preparation?.cancel()
            preparation = nil
            frost = .init()
            mist.opacity = 0
            for fern in crystals { fern.opacity = 0 }
            lastCoverage = 0
            // The field may already be out of its window, so match the pane alone. The snow melts rather than vanishing.
            let melt = CATransition()
            melt.type = .fade
            melt.duration = 0.3
            for surface in motion?.surfaces.allObjects ?? [] where surface.pane == tab.id && surface.flakes.path != nil {
                surface.flakes.add(melt, forKey: "melt")
                surface.flakes.path = nil
            }
        }

        func updateClock() {
            guard let motion else {
                stop()
                pack = Snowpack()
                return
            }
            guard window != nil, active, exposed else {
                pause()
                return
            }
            guard link == nil else { return }
            let display = CADisplayLink(target: self, selector: #selector(tick))
            display.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 30)
            display.add(to: .main, forMode: .common)
            link = display
            motion.movingPanes += 1
        }

        @objc private func tick(_ display: CADisplayLink) {
            guard let motion else { return }
            let layers = surfaces
            let backgrounds = layers.filter { $0.radius == nil }
            let previous = last
            last = display.timestamp
            guard let previous, previous < display.timestamp else { return }
            var caps: [SnowSurface.Layer] = []
            var ledges: [Snowpack.Ledge] = []
            for cap in layers {
                guard let radius = cap.radius else { continue }
                let rect = cap.convert(cap.bounds, to: self)
                guard collects, rect.width > 4, rect.intersects(bounds) else {
                    cap.flakes.path = nil
                    continue
                }
                caps.append(cap)
                ledges.append(.init(id: cap.id, frame: rect, radius: radius, draggable: cap.draggable))
            }
            if let before = arriving {
                let frames = ledges.map(\.frame)
                arriving = frames == before ? nil : frames
                guard arriving == nil else { return }
                pack.resettle(on: ledges)
            }
            let force = motion.force(at: .now, orientation: orientation)
            let dt = pack.advance(date: display.timestamp, last: previous, in: bounds.size, amount: amount,
                                  ledges: ledges, force: force)
            let flying = CGMutablePath()
            if !backgrounds.isEmpty { pack.draw(in: flying, scale: scale) }
            if collects, exposed, backgrounds.contains(where: \.resting) {
                let shaken = force.dy < -0.32 || pack.shed
                frost.advance(seconds: dt, amount: amount, settled: pack.settled, shaken: shaken)
            } else {
                frost = .init()
            }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for (index, cap) in caps.enumerated() {
                cap.flakes.path = pack.snowline(on: ledges[index], at: index)
            }
            showFrost(frost.coverage)
            for sky in backgrounds {
                let offset = convert(CGPoint.zero, to: sky)
                var transform = CGAffineTransform(translationX: offset.x, y: offset.y)
                sky.flakes.path = flying.copy(using: &transform)
            }
            CATransaction.commit()
        }
    }
}

/// The sheet and tab-picker backgrounds have no landing surfaces.
struct Snowfall: View {
    nonisolated init() {}

    enum Amount: String, CaseIterable {
        case off = "Off", light = "Light", medium = "Medium", heavy = "Heavy"
        static let key = "xenon.appearance.snowfall"
        static let settlesKey = "xenon.appearance.snowSettles"
        static let movementKey = "xenon.appearance.snowMovement"

        var density: Double {
            switch self {
            case .off: 0
            case .light: 0.025
            case .medium: 0.055
            case .heavy: 0.11
            }
        }
    }

    @Environment(\.displayScale) private var scale
    @Environment(\.snowRunning) private var running
    @Environment(\.snowpack) private var snow
    @Environment(\.snowAmount) private var amount
    @State private var pack = Snowpack()

    var body: some View {
        if snow != nil {
            GeometryReader { proxy in
                TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !running)) { frame in
                    Canvas { context, _ in
                        let path = CGMutablePath()
                        pack.draw(in: path, scale: scale)
                        context.fill(Path(path), with: .color(.white.opacity(0.9)))
                    }
                    .onChange(of: frame.date) { previous, now in
                        pack.advance(date: now.timeIntervalSinceReferenceDate, last: previous.timeIntervalSinceReferenceDate,
                                     in: proxy.size, amount: amount)
                    }
                }
            }
        }
    }
}

extension SupportStore {
    /// An override needs an active subscription and access to the specific collection.
    /// Keep the saved choice intact across expiry or a refund.
    func privatePalette(matching regular: XenonTheme.Collection, selection: XenonTheme.Collection?) -> XenonTheme {
        let inherited = offers(regular) ? regular : .standard
        let selected = active ? selection.flatMap { offers($0) ? $0 : nil } : nil
        var palette = (selected ?? inherited).privateVariant
        palette.ownsBackground = selected != nil || palette.collection == .standard || palette.christmasTown
        return palette
    }


    func tipIcon(for collection: XenonTheme.Collection) -> AppIconEntry? {
        tipIcons.first { $0.id == collection.rawValue + "Icon" }
    }

    func offers(_ collection: XenonTheme.Collection) -> Bool {
        switch collection.requirement {
        case nil: true
        case .t3Visit: unlockedT3
        case .supporter: active
        case .qualifyingTip: tipIcon(for: collection)?.isUnlocked(byTipTier: highestTipTier) == true
        }
    }

    /// The theme someone gets for a saved choice, or nil while StoreKit has yet to say whether it is still unlocked.
    func confirmed(_ collection: XenonTheme.Collection) -> XenonTheme.Collection? {
        offers(collection) ? collection : resolved ? .standard : nil
    }

    var availableThemes: [XenonTheme.Collection] {
        XenonTheme.Collection.permanent.filter { offers($0) }
    }
}

extension EnvironmentValues {
    /// The system maps bottom-bar items to the lower end of the vertical rail.
    var bottomSheetRail: Bool {
        if #available(iOS 27.1, *) {
            return toolbarVerticalEdge != nil
        }
        return false
    }

    @Entry var snowAmount = Snowfall.Amount.medium
    @Entry var snowSettles = true
    @Entry var snowpack: SnowMotion?
    @Entry var snowRunning = false
    @Entry var snowPane: UUID?
    @Entry var addressProfile: BrowserProfiles.Identity? = nil
    @Entry var profileIcons: SiteIcons? = nil
    @Entry var browserTheme: XenonTheme = .standard
    /// Settings may be presented in the private palette while editing the regular appearance.
    @Entry var christmasWeek = false
    @Entry var profileThemePreview: Binding<XenonTheme.Collection?> = .constant(nil)
    @Entry var regularCollection: XenonTheme.Collection = .standard
    @Entry var privateBrowserTheme: XenonTheme = .privateDefault

    var browserAnimation: Animation? {
        accessibilityReduceMotion ? nil : .spring(.browser)
    }
}

extension Spring {
    /// The curve Xenon's controls move on. What moves beside them, frame by frame, reads it too.
    static let browser = Spring.smooth(duration: 0.3)
}

/// The landscape behind the start page and the address suggestions shown on it, or a plain ground with Artwork off.
struct StartBackdrop<Sky: View>: View {
    @Environment(\.browserTheme) private var theme
    @AppStorage(XenonTheme.Collection.groundKey) private var ground: XenonTheme.Collection?
    @AppStorage(StartSection.glowKey) private var artwork = true
    let isPrivate: Bool
    var sparse = false
    /// A launch draws the canvas alone until the page can show its final layout.
    var ready = true
    /// Whether it runs out under the bars. A preview stays inside its card.
    var bleeds = true
    /// What stands over the landscape from its top. The start page's horizon scrolls with its header instead.
    @ViewBuilder let sky: (XenonTheme) -> Sky

    var body: some View {
        let edges: Edge.Set = bleeds ? .all : []
        if artwork {
            let palette = theme.background(ground)
            Group {
                if ready {
                    palette.startCanvas(sparse: sparse).overlay(alignment: .top) { sky(palette) }
                } else { palette.canvas }
            }
            .ignoresSafeArea(edges: edges)
            .allowsHitTesting(false)
        } else {
            (theme.collection == .standard && !isPrivate ? XenonTheme.window : theme.paper)
                .ignoresSafeArea(edges: edges)
        }
    }
}

extension View {
    func browserPalette(_ palette: XenonTheme) -> some View {
        environment(\.browserTheme, palette).tint(palette.tint)
    }
}
