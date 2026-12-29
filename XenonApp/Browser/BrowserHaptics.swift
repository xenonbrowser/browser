import Combine
import UIKit
import XenonCore

/// A window owns its output. Only the strength preference is shared.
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

    private var strength: Strength = .standard
    private var strengthChanges: AnyCancellable?
    private weak var scene: UIWindowScene?
    private weak var window: UIWindow?
    private var keyChanges: AnyCancellable?
    private var generators: [UIImpactFeedbackGenerator.FeedbackStyle: UIImpactFeedbackGenerator] = [:]

    /// Tests replace this. Connecting a scene keeps it.
    var output: (Impact) -> Void = { _ in }

    init(defaults: UserDefaults) {
        @MainActor func readStrength() -> Strength {
            defaults.string(forKey: Strength.key).flatMap(Strength.init(rawValue:)) ?? .standard
        }
        strength = readStrength()
        strengthChanges = NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification, object: defaults)
            .sinkOnMain { [weak self] in self?.strength = readStrength() }
        output = { [weak self] impact in
            self?.generator(for: impact.style)?.impactOccurred(intensity: impact.intensity)
        }
    }

    isolated deinit { detach() }

    func connect(to scene: UIWindowScene?) {
        if self.scene !== scene || scene == nil { detach() }
        self.scene = scene
    }

    private func detach() {
        keyChanges = nil
        for generator in generators.values { window?.removeInteraction(generator) }
        generators.removeAll()
        window = nil
    }

    private func generator(for style: UIImpactFeedbackGenerator.FeedbackStyle) -> UIImpactFeedbackGenerator? {
        guard let scene, scene.activationState == .foregroundActive, let key = scene.keyWindow else { return nil }
        if key !== window {
            detach()
            window = key
            keyChanges = NotificationCenter.default.publisher(for: UIWindow.didResignKeyNotification)
                .sink { [weak self] note in
                    if let self, note.object as? UIWindow === self.window { self.detach() }
                }
        }
        if let generator = generators[style] { return generator }
        let generator = UIImpactFeedbackGenerator(style: style, view: key)
        generators[style] = generator
        return generator
    }

    func prepare(_ event: Event) {
        guard let impact = impact(for: event) else { return }
        generator(for: impact.style)?.prepare()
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
        if let impact = impact(for: event) { output(impact) }
    }

    private func impact(for event: Event) -> Impact? {
        guard strength != .off else { return nil }
        let style: UIImpactFeedbackGenerator.FeedbackStyle
        let level: Level
        switch event {
        case .tap, .open, .pickup, .pin, .libraryChange, .reopen, .discard: (style, level) = (.light, .light)
        case .close: (style, level) = (.soft, .light)
        case .swipeOrBulkClose: (style, level) = (.medium, .medium)
        case .pull(.resting): return nil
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
        return Impact(style: style, intensity: intensity)
    }
}

private extension NotificationCenter.Publisher {
    // A main-thread strength edit must silence the very next tick, even before the next run-loop turn.
    // Never make a background defaults writer wait for the main thread.
    nonisolated func sinkOnMain(_ update: @escaping @MainActor @Sendable () -> Void) -> AnyCancellable {
        sink { _ in
            if Thread.isMainThread { MainActor.assumeIsolated { update() } }
            else { DispatchQueue.main.async { update() } }
        }
    }
}
