import Foundation

/// Whether this presentation teaches feedback is fixed when the tour opens, even as it records progress.
public struct WalkthroughFlow: Sendable {
    public enum Step: Hashable, Sendable {
        case welcome, feedback, toolbars, tabs, menu, search, privacy, darkPages, finish
        case moveButtons, bangs, groups, tabLayout, website, lock, links, customize

        public static let power: [Step] = [.moveButtons, .bangs, .groups, .tabLayout, .website, .lock, .links, .customize]
    }

    public let essentials: [Step]

    public init(testFlight: Bool, teachesFeedback: Bool) {
        essentials = [Step.welcome, .feedback, .toolbars, .tabs, .menu, .search, .privacy, .darkPages, .finish]
            .filter { $0 != .feedback || (teachesFeedback && testFlight) }
    }

    public func steps(at step: Step) -> [Step] { Step.power.contains(step) ? Step.power : essentials }

    public func destination(from step: Step, by distance: Int) -> Step? {
        let steps = steps(at: step)
        guard distance != 0, let index = steps.firstIndex(of: step) else { return nil }
        let target = index + distance
        if step == .moveButtons && target == -1 { return .finish }
        return steps.indices.contains(target) ? steps[target] : nil
    }

    public static func acknowledgeFeedbackTip(testFlight: Bool, seen: inout Bool) -> Bool {
        guard testFlight, !seen else { return false }
        seen = true
        return true
    }
}
