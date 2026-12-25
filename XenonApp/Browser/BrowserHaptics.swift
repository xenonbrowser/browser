import UIKit
import XenonCore

/// A window owns its output. Only the preference is shared, read at the instant of an action.
@MainActor
final class BrowserHaptics {
    enum Strength: String, CaseIterable {
        case off = "Off", light = "Light", standard = "Standard", strong = "Strong"
        static let key = "xenon.haptics.strength"
    }

    enum Feedback { case automatic, actionOwned, silent }
    enum Event {
        case tap, open, close, pickup, swipeOrBulkClose, pin, libraryChange, reopen, discard
        case pull(BrowserLayout.PullStage)
    }

    struct Impact: Equatable {
        let style: UIImpactFeedbackGenerator.FeedbackStyle
        let intensity: CGFloat
    }

    private enum Level: CGFloat {
        case light = 0.5, medium = 0.7, strong = 0.9
    }

    private let defaults: UserDefaults
    private weak var scene: UIWindowScene?
    /// Tests replace this. Connecting a scene keeps it.
    var output: (Impact) -> Void = { _ in }

    init(defaults: UserDefaults) {
        self.defaults = defaults
        output = { [weak self] impact in
            guard let scene = self?.scene, scene.activationState == .foregroundActive,
                  let window = scene.keyWindow else { return }
            // UIKit applies system haptic settings and ignores unsupported hardware.
            let generator = UIImpactFeedbackGenerator(style: impact.style, view: window)
            generator.impactOccurred(intensity: impact.intensity)
            window.removeInteraction(generator)
        }
    }

    func connect(to scene: UIWindowScene?) {
        self.scene = scene
    }

    func action(_ feedback: Feedback = .automatic, perform: @escaping () -> Void) -> () -> Void {
        {
            perform()
            if feedback == .automatic { self.play(.tap) }
        }
    }

    func toolbarAction(_ button: ToolbarButton, perform: @escaping () -> Void) -> () -> Void {
        let feedback: Feedback = switch button {
        case .newTab, .newPrivateTab, .closeTab, .addBookmark, .addReadingList, .contentBlockers,
             .fullPageScreenshot, .listen: .actionOwned
        case .backForward, .reload, .reader, .translate, .share, .pageMenu, .printPage, .exportPDF, .markup: .silent
        default: .automatic
        }
        return action(feedback, perform: perform)
    }

    func play(_ event: Event) {
        let strength = defaults.string(forKey: Strength.key).flatMap(Strength.init(rawValue:)) ?? .standard
        guard strength != .off else { return }
        let style: UIImpactFeedbackGenerator.FeedbackStyle
        let level: Level
        switch event {
        case .tap, .open, .pickup, .pin, .libraryChange, .reopen, .discard: (style, level) = (.light, .light)
        case .close: (style, level) = (.soft, .light)
        case .swipeOrBulkClose: (style, level) = (.medium, .medium)
        case .pull(.resting): return
        case .pull(.first): (style, level) = (.light, .light)
        case .pull(.middle): (style, level) = (.light, .light)
        case .pull(.last): (style, level) = (.light, .medium)
        case .pull(.armed): (style, level) = (.rigid, .strong)
        }
        let base: CGFloat = switch event {
        case .pull(.first): level.rawValue * 0.8
        default: level.rawValue
        }
        let intensity: CGFloat = switch strength {
        case .off: 0
        case .light: base * 0.6
        case .standard: base
        case .strong: base + (1 - base) * 0.5
        }
        output(Impact(style: style, intensity: intensity))
    }
}
