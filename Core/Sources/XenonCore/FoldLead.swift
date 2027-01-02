/// When an iPhone Duo's hinge says the page is on its way to the other display, and when it has turned back.
/// `travel` runs the same way for both directions: how far the hinge is from flat closed or flat open, in degrees.
public struct FoldLead: Sendable {
    public enum Step: Sendable { case start, moving, undo }

    private var closed: Bool?
    /// The furthest the hinge has come since the start.
    private var furthest: Double?
    /// The furthest when the rest was last counted from.
    private var marked = 0.0
    /// After an undo, or a launch half open, the nearest to flat the hinge has been.
    private var held: Double?

    private var last = 0.0
    /// Where a hinge that said it was flat too early may still be on its way down from.
    private var falling: Double?

    public init() {}

    /// The hinge moved while the page is on the outside display (`closed`) or the inside one.
    public mutating func move(from old: Double?, to angle: Double, closed: Bool) -> Step? {
        // Opening reports from about 5 degrees. At 160 a person holding the Duo open has begun to close it.
        let threshold = closed ? 5.0 : 20
        func travel(_ angle: Double) -> Double { closed ? angle : 180 - angle }
        let now = travel(angle)
        if self.closed != closed {
            self = FoldLead()
            self.closed = closed
            last = old.map(travel) ?? now
            held = last > threshold ? last : nil
        }
        defer { last = now }
        if let furthest {
            if now <= furthest - 2 {
                rest()
                held = now
                return .undo
            }
            self.furthest = max(furthest, now)
            guard now >= marked + 2 else { return nil }
            marked = now
            return .moving
        }
        if now <= threshold / 2 {
            // Flat again, and clear of the small changes a hinge reports around the threshold.
            held = nil
            // iOS says 0 once while the angles of a closing Duo still run down from 10 degrees or so.
            falling = last > threshold * 1.5 ? last : nil
        } else {
            held = held.map { min($0, now) }
            if let from = falling {
                falling = now < from ? now : nil
                if now < from { return nil }
            }
        }
        // A narrow window on the inside display has nowhere to go: the outside one goes dark well before this.
        guard now > threshold, now >= (held ?? -10) + 10, !closed || angle < 90 else { return nil }
        furthest = now
        marked = now
        return .start
    }

    /// The hinge came to rest, or the page could not start. It has to move on before the next start.
    public mutating func rest() {
        held = furthest ?? held
        furthest = nil
    }
}
