import CoreMotion
import SwiftUI
import XenonCore

extension EnvironmentValues {
    @Entry var snowAmount = Snowfall.Amount.medium
    @Entry var snowSettles = true
    @Entry var snowpack: SnowMotion?
    @Entry var snowRunning = false
    @Entry var snowPane: UUID?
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
    fileprivate var heights: [[Int]] = []
    private var indices: [UUID: Int] = [:]
    private var bands: [[Int]] = []

    /// Bucket the whole swept control, including its deepest possible pile. During a fast
    /// scroll a row can collect a flake even when neither endpoint lies on the row.
    private func band(_ y: CGFloat) -> Int {
        min(bands.count - 1, max(0, Int(y / 64)))
    }

    private mutating func prepare(_ ledges: [Ledge], height: CGFloat) {
        let count = max(1, Int(height / 64) + 1)
        if bands.count != count { bands = Array(repeating: [], count: count) }
        for i in bands.indices { bands[i].removeAll(keepingCapacity: true) }
        if heights.count != ledges.count { heights = Array(repeating: [], count: ledges.count) }
        if indices.count != ledges.count || ledges.indices.contains(where: { indices[ledges[$0].id] != $0 }) {
            indices.removeAll(keepingCapacity: true)
            for (i, edge) in ledges.enumerated() { indices[edge.id] = i }
            previous = previous.filter { indices[$0.key] != nil }
        }
        for (i, edge) in ledges.enumerated() {
            let columns = Int(edge.frame.width / Self.spacing) + 1
            if heights[i].count == columns {
                heights[i].withUnsafeMutableBufferPointer { $0.update(repeating: 0) }
            } else {
                heights[i] = Array(repeating: 0, count: columns)
            }
            let top = edge.frame.minY
            let oldTop = edge.draggable ? top : previous[edge.id]?.minY ?? top
            let first = band(min(top, oldTop) - 3.5 * layerHeight)
            let last = band(max(top, oldTop) + edge.frame.height)
            for row in first...last { bands[row].append(i) }
        }
    }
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
        prepare(ledges, height: size.height)
        // A recycled row takes its own snow out of view instead of dropping it into the viewport.
        flakes.removeAll { [indices] in $0.support.map { indices[$0] == nil } ?? false }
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
            for row in band(min(oldY, f.y))...band(max(oldY, f.y)) {
                for index in bands[row] {
                    let edge = ledges[index]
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
                for index in bands[band(f.y)] { ledges[index].deflect(&f) }
            }
        }
        flakes.removeLast(flakes.count - retained)
        flakes.removeAll { $0.y > size.height + 8 || $0.y < -120 || $0.x < -8 || $0.x > size.width + 8 }
        for edge in ledges where previous[edge.id] != edge.frame { previous[edge.id] = edge.frame }
    }

    /// Deposits live in the fixture's own coordinates. A scroll moves them with the row,
    /// even between two physics ticks.
    func snowline(on edge: Ledge, at index: Int) -> CGPath? {
        guard heights.indices.contains(index), heights[index].contains(where: { $0 > 0 }) else { return nil }
        let columns = heights[index]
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
        let playback = snow.playback(enabled: amount.enabled(isChristmas: isChristmas, motion: motion != nil), phase: phase)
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
        convenience init(radius: CGFloat?) {
            self.init(frame: .zero)
            self.radius = radius
            isUserInteractionEnabled = false
            accessibilityElementsHidden = true
            clipsToBounds = radius == nil
            flakes.fillColor = UIColor.white.withAlphaComponent(radius == nil ? 0.9 : 1).cgColor
            if radius != nil {
                flakes.shadowOffset = CGSize(width: 0, height: 1)
                flakes.shadowOpacity = 0.42
                flakes.shadowRadius = 1
            }
        }

        override class var layerClass: AnyClass { CAShapeLayer.self }
        let id = UUID()
        var pane: UUID?
        var resting = false
        var radius: CGFloat?
        var draggable = false
        var flakes: CAShapeLayer { layer as! CAShapeLayer }
        private var ridge: (columns: [Int], size: CGSize, radius: CGFloat, scale: CGFloat)?

        func clear() {
            ridge = nil
            flakes.path = nil
            flakes.shadowPath = nil
        }

        /// A scroll moves the layer, not its local path. Rebuild only when the snow or its support changes.
        func draw(_ pack: Snowpack, on edge: Snowpack.Ledge, at index: Int) {
            let columns = pack.heights[index]
            if let ridge, ridge.columns == columns, ridge.size == edge.frame.size,
               ridge.radius == edge.radius, ridge.scale == pack.scale { return }
            ridge = (columns, edge.frame.size, edge.radius, pack.scale)
            let path = pack.snowline(on: edge, at: index)
            flakes.path = path
            flakes.shadowPath = path
        }

        weak var owner: SnowMotion?
    }

    func makeUIView(context: Context) -> Layer { Layer(radius: radius) }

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
            view.clear()
            view.owner = context.environment.snowpack
            view.owner?.surfaces.add(view)
        }
    }

    static func dismantleUIView(_ view: Layer, coordinator: ()) {
        view.owner?.surfaces.remove(view)
    }
}

/// Moves and draws all of Xenon's snow. A frame changes shape layers alone, so it never invalidates a browser control's
/// accessibility tree. Over a start page it feeds the layers registered for that tab. Without a tab nothing catches the
/// snow, and the field shows it in a layer of its own.
private struct SnowField: UIViewRepresentable {
    var tab: BrowserTab?
    var orientation = UIInterfaceOrientation.portrait
    var exposed = true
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
        field.animatesRemoval = context.environment.browserAnimation != nil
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
        var animatesRemoval = true
        var exposed = true
        /// What this field draws in: its own sky, or the start page's sky and the controls its snow settles on.
        private var surfaces: [SnowSurface.Layer] {
            if let sky { return [sky] }
            return motion?.surfaces.allObjects.filter { $0.pane == tab?.id && $0.window === window } ?? []
        }
        var active = false
        var orientation = UIInterfaceOrientation.portrait
        private let tab: BrowserTab?
        private let sky: SnowSurface.Layer?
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
            set {
                pack.scale = newValue
                sky?.flakes.contentsScale = newValue
            }
        }
        private var link: CADisplayLink?
        private var last: CFTimeInterval?

        init(tab: BrowserTab?) {
            self.tab = tab
            sky = tab == nil ? SnowSurface.Layer(radius: nil) : nil
            pack = tab?.snowpack ?? Snowpack()
            arriving = tab?.snowpack == nil ? nil : []
            tab?.snowpack = nil
            super.init(frame: .zero)
            if let sky {
                sky.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                addSubview(sky)
            }
        }

        required init?(coder: NSCoder) { nil }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            updateClock()
        }

        /// Give the pale crystals a deeper backing on the light canvas, even if appearance
        /// changes while the frame is frozen. The texture and its reveal stay in place.
        private func updateFrostColours() {
            let rim = UIColor(XenonTheme.christmas.ink).resolvedColor(with: traitCollection)
            let cyan = UIColor.systemCyan.resolvedColor(with: traitCollection)
            mist.colors = [UIColor.white.withAlphaComponent(0.04).cgColor,
                           cyan.withAlphaComponent(0.12).cgColor,
                           rim.withAlphaComponent(0.40).cgColor]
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
                updateFrostColours()
                registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (field: Field, _: UITraitCollection) in
                    field.updateFrostColours()
                }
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
            if link != nil, tab != nil { motion?.movingPanes -= 1 }
            link?.invalidate()
            link = nil
            last = nil
        }

        func stop() {
            pause()
            guard let tab else { return }
            // A tab left on its start page keeps its snow. One that opened a website starts afresh.
            tab.snowpack = motion != nil && tab.url == nil ? pack : nil
            preparation?.cancel()
            preparation = nil
            frost = .init()
            mist.opacity = 0
            for fern in crystals { fern.opacity = 0 }
            lastCoverage = 0
            // Dismantling can precede the environment update when Reduce Motion turns on.
            let animate = animatesRemoval && !UIAccessibility.isReduceMotionEnabled
            for surface in motion?.surfaces.allObjects ?? [] where surface.pane == tab.id && surface.flakes.path != nil {
                if animate {
                    let melt = CATransition()
                    melt.type = .fade
                    melt.duration = 0.3
                    surface.flakes.add(melt, forKey: kCATransition)
                }
                surface.clear()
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
            // Only snow that settles follows the device, so no other field keeps the sensor running.
            if tab != nil { motion.movingPanes += 1 }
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
                    cap.clear()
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
            let force = tab == nil ? CGVector(dx: 0, dy: 1) : motion.force(at: .now, orientation: orientation)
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
                cap.draw(pack, on: ledges[index], at: index)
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
    typealias Amount = SnowfallAmount

    @Environment(\.snowpack) private var snow

    var body: some View {
        if snow != nil { SnowField() }
    }
}

/// A mounted start page sleeps between flights. Nothing ticks while the sleigh is offscreen.
struct SleighRide: View {
    @Environment(BrowserStore.self) private var browser
    static let key = "xenon.appearance.sleigh"
    @AppStorage(SleighRide.key) private var enabled = true
    @Environment(\.regularCollection) private var regular
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.tabOverviewPresented) private var overview
    @State private var departure: (date: Date, rider: Rider)?
    let isPrivate: Bool

    enum Rider: String {
        case santa = "Santa", grinch = "Grinch", jack = "Jack"

        var animal: String {
            switch self {
            case .santa: "Reindeer"
            case .grinch: "Max"
            case .jack: "Zero"
            }
        }

        /// Count departures only. A cancelled wait or private visit leaves no trace.
        static func depart(isPrivate: Bool, in defaults: UserDefaults = .standard) -> Self {
            if isPrivate { return .jack }
            let key = "xenon.appearance.sleigh.regularCount"
            let count = (defaults.integer(forKey: key) + 1) % 10
            defaults.set(count, forKey: key)
            return count == 0 ? .grinch : .santa
        }
    }

    var body: some View {
        if enabled, regular == .christmas, phase == .active, !reduceMotion, overview?.wrappedValue == false {
            Color.clear.overlay {
                if let departure {
                    TimelineView(.animation(minimumInterval: 1.0 / 30)) { frame in
                        let time = max(0, frame.date.timeIntervalSince(departure.date))
                        Self.scene(rider: departure.rider, time: time)
                    }
                }
            }
            .clipped()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .task(id: isPrivate) {
                // A short visit occasionally catches a crossing too. Never interrupt a new tab immediately.
                var delay = Int.random(in: 0..<16) == 0 ? Int.random(in: 4...9) : Int.random(in: 150...300)
                defer { departure = nil }
                while !Task.isCancelled {
                    do {
                        try await Task.sleep(for: .seconds(delay))
                        departure = (.now, .depart(isPrivate: isPrivate, in: browser.profile.defaults))
                        try await Task.sleep(for: .seconds(9))
                        departure = nil
                        delay = Int.random(in: 240...480)
                    } catch { return }
                }
            }
        }
    }

    // One bound from extension through forefoot contact, gathering, hind push and flight.
    // Each pose specifies the three bone angles from vertical, in degrees, with fixed bone lengths.
    private static let fore: [SIMD3<Double>] = [
        [24, 69, 58], [8, 46, 24], [-17, 19, -6], [-42, -10, -38],
        [-52, 17, -72], [-43, 54, -89], [-25, 78, -66], [4, 81, 2]
    ]
    private static let hind: [SIMD3<Double>] = [
        [-27, -78, -64], [-5, -87, -52], [26, -80, -20], [55, -48, 21],
        [59, -19, 28], [37, -25, 4], [12, -48, -24], [-13, -70, -48]
    ]

    private static func stride(_ poses: [SIMD3<Double>], phase: Double) -> SIMD3<Double> {
        let cursor = phase * Double(poses.count)
        let i = Int(cursor) % poses.count
        let t = cursor - floor(cursor)
        let a = poses[(i + poses.count - 1) % poses.count], b = poses[i]
        let c = poses[(i + 1) % poses.count], d = poses[(i + 2) % poses.count]
        // Cyclic Hermite interpolation keeps angular velocity continuous through every pose.
        let start = b * ((2 * t - 3) * t * t + 1)
        let end = c * ((3 - 2 * t) * t * t)
        let approach = (c - a) * (0.5 * t * (1 - t) * (1 - t))
        let departure = (d - b) * (0.5 * t * t * (t - 1))
        return (start + end + approach + departure) * (.pi / 180)
    }

    private static func legs(in context: inout GraphicsContext, cycle: Double, dog: Bool) {
        for near in [false, true] {
            let coat = near ? Color(red: 0.58, green: 0.29, blue: 0.14) : Color(red: 0.32, green: 0.15, blue: 0.09)
            for front in [false, true] {
                let lead = near ? 0 : (dog ? 0.10 : 0.075)
                let phase = cycle + lead + (dog && !front ? 0.075 : 0)
                let angles = stride(front ? fore : hind, phase: phase)
                let lengths: SIMD3<Double> = front ? [11, 14, 12] : [14, 13, 12]
                var point = CGPoint(x: (front ? 61 : 24) + (near ? 2 : -2), y: 68)
                for joint in 0...2 {
                    let length = lengths[joint] * (dog ? 0.84 : 1)
                    let next = CGPoint(x: point.x + sin(angles[joint]) * length,
                                       y: point.y + cos(angles[joint]) * length)
                    var segment = Path()
                    segment.move(to: point)
                    segment.addLine(to: next)
                    context.stroke(segment, with: .color(coat),
                                   style: StrokeStyle(lineWidth: [9, 5.5, 4][joint], lineCap: .round))
                    point = next
                }
                var foot = context
                foot.translateBy(x: point.x, y: point.y)
                foot.rotate(by: .radians(-angles.z * 0.62))
                let sole = CGRect(x: -2.6, y: -1.8, width: 7.5, height: 5.4)
                foot.fill(Path(roundedRect: sole, cornerRadius: dog ? 2.7 : 1),
                          with: .color(dog ? coat : Color(red: 0.13, green: 0.08, blue: 0.15)))
            }
        }
    }

    static func scene(rider: Rider, time: Double) -> some View {
        Canvas { context, size in
            let single = rider != .santa
            let length: CGFloat = single ? 296 : 420
            let scale = min(0.32, size.width * 0.32 / length, size.height / 420)
            let t = time / 9
            let x = -length * scale + (size.width + scale * length) * t
            let y = size.height * 0.56 - scale * (70 + 26 * sin(t * .pi))
            let beat = time * 2 * Double.pi / (rider == .jack ? 2.4 : rider == .grinch ? 0.78 : 1.08)
            if single {
                context.translateBy(x: size.width, y: 0)
                context.scaleBy(x: -1, y: 1)
            }
            context.translateBy(x: x, y: y)
            context.scaleBy(x: scale, y: scale)
            let bob = 2.8 * sin(beat / 2 - 1.7)
            let animal = context.resolve(Image(decorative: "Christmas" + rider.animal))
            var harness = CGPoint(x: 123, y: 88 + bob)
            for index in 0..<(single ? 1 : 2) {
                let phase = beat + Double(index) * 0.83
                let left = 183.0 + Double(index) * 121
                let lift = rider == .jack ? 13 * cos(phase) : 4 * cos(phase)
                let top = (rider == .grinch ? 32.0 : 13.0) - Double(index) * 12 - lift
                let ratio = rider == .grinch ? 0.88 : 1.0
                var reins = Path()
                let next = CGPoint(x: left + 64 * ratio, y: top + (rider == .jack ? 53 : 60) * ratio)
                reins.move(to: harness)
                reins.addQuadCurve(to: next, control: CGPoint(x: (harness.x + next.x) / 2,
                                                            y: max(harness.y, next.y) + 9))
                harness = next
                context.stroke(reins, with: .color(.init(red: 0.96, green: 0.72, blue: 0.29)), lineWidth: 2.5)
                var team = context
                team.translateBy(x: left, y: top)
                team.scaleBy(x: ratio, y: ratio)
                team.translateBy(x: 43, y: 67)
                team.rotate(by: .degrees(4.2 * sin(phase)))
                team.translateBy(x: -43, y: -67)
                if rider == .jack {
                    let nose = CGPoint(x: 94, y: 39)
                    let glow = Gradient(colors: [.orange, .orange.opacity(0)])
                    team.fill(Path(ellipseIn: CGRect(x: 72, y: 17, width: 44, height: 44)),
                              with: .radialGradient(glow, center: nose, startRadius: 4, endRadius: 22))
                } else {
                    legs(in: &team, cycle: phase / (2 * .pi), dog: rider == .grinch)
                }
                team.draw(animal, in: CGRect(x: 0, y: 0, width: 104, height: 88))
            }
            context.translateBy(x: 0, y: bob)
            context.rotate(by: .degrees(1.5 * sin(beat / 2)))
            let passenger = context.resolve(Image(decorative: "Christmas" + rider.rawValue))
            context.draw(passenger, in: CGRect(x: 18, y: 0, width: 119, height: 110))
            let sleigh = context.resolve(Image(decorative: "ChristmasSleigh"))
            context.draw(sleigh, in: CGRect(x: 0, y: 79, width: 154, height: 66))
        }
    }
}
