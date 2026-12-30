import AVFoundation
import Combine
import MediaPlayer
import UIKit
import XenonCore
import os

/// Speech, the audio session and transport controls have a single owner across all windows.
@MainActor
final class SpokenArticle: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    static let shared = SpokenArticle(makeVoice: { AVSpeechSynthesizer() })
    private let makeVoice: () -> AVSpeechSynthesizer

    init(makeVoice: @escaping () -> AVSpeechSynthesizer) {
        self.makeVoice = makeVoice
        super.init()
    }

    private lazy var voice: AVSpeechSynthesizer = {
        let synthesizer = makeVoice()
        synthesizer.delegate = self
        return synthesizer
    }()
    private var request = UUID()
    private weak var source: BrowserTab?
    private var current: AVSpeechUtterance?
    private var audioEvents: AnyCancellable?
    private var interrupted = false
    private var needsActivation = false
    private var resumeAttempt: UUID?
    private var title = ""
    /// When the reading now heard started or went on.
    private var heardSince: ContinuousClock.Instant?
    @Published private(set) var tabID: UUID?
    @Published private(set) var paused = false
    @Published private(set) var previewing = false

    private var controls: AnyCancellable?
    private var audioChange: Task<Bool, Never>?
    private var ownsAudio = false

    // Chain before suspending. Stop and replacement always run after an in-flight activation.
    private func audio(_ active: Bool) -> Task<Bool, Never> {
        ownsAudio = active
        let change = Task.detached(priority: .userInitiated) { [previous = audioChange] in
            _ = await previous?.value
            let session = AVAudioSession.sharedInstance()
            do {
                if active {
                    try session.setCategory(.playback, mode: .spokenAudio)
                    try session.setActive(true)
                } else {
                    try session.setActive(false, options: .notifyOthersOnDeactivation)
                }
                return true
            } catch { return false }
        }
        audioChange = change
        return change
    }

    private func enableControls() {
        // MediaPlayer needs a synchronous reply off actor. Invalidate this reading's
        // handlers together, including commands queued just before a replacement.
        let active = OSAllocatedUnfairLock(initialState: true)
        func bind(_ command: MPRemoteCommand,
                  _ action: @escaping @MainActor @Sendable (SpokenArticle) -> Void) -> () -> Void {
            let target = command.addTarget { @Sendable [weak self] _ in
                guard active.withLock({ $0 }) else { return .noActionableNowPlayingItem }
                Task { @MainActor in
                    if let self, active.withLock({ $0 }) { action(self) }
                }
                return .success
            }
            command.isEnabled = true
            return {
                command.isEnabled = false
                command.removeTarget(target)
            }
        }
        let commands = MPRemoteCommandCenter.shared()
        let release = [
            bind(commands.pauseCommand) { $0.pause() },
            bind(commands.playCommand) { $0.resume() },
            bind(commands.togglePlayPauseCommand) { $0.paused ? $0.resume() : $0.pause() },
            bind(commands.stopCommand) { $0.stop() }
        ]
        controls = AnyCancellable {
            active.withLock { $0 = false }
            release.forEach { $0() }
        }
    }

    func play(_ tab: BrowserTab, haptics: BrowserHaptics? = nil) async {
        guard !Task.isCancelled, tab.isDisplayedInWindow(), !tab.isPrivateLocked() else { return }
        stop()
        let token = request
        source = tab
        defer { if request == token, tabID == nil { source = nil } }
        let url = tab.url
        let document = tab.documents
        var stillCurrent: Bool {
            !Task.isCancelled && request == token && tab.documents == document && tab.url == url
                && tab.isDisplayedInWindow() && !tab.isPrivateLocked()
        }
        tab.reader.readerUnavailable = false
        // Before the text: a translation that ends while it is read must not name its language.
        let translatedInto = tab.translator.translatedInto
        let text = await tab.reader.articleText()
        guard stillCurrent else { return }
        guard let text, !text.isEmpty else { tab.reader.readerUnavailable = true; return }
        let page = await tab.run(PageTools.pageLanguage) as? String
        guard stillCurrent else { return }
        let preference = tab.readingVoice
        let articleVoice = await AVSpeechSynthesisVoice.articleVoice(for: text, page: page, translatedInto: translatedInto,
                                                                     preference: preference)
        guard stillCurrent else { return }
        // No audio session or playback survives a trip to Settings. Only Not Now
        // requests playback again, using the already-consumed one-time decision.
        let hasChoice = articleVoice?.isDownloaded == true || preference == AVSpeechSynthesisVoice.systemVoice
        if tab.shouldOfferVoiceDownload(hasMatchingVoice: hasChoice) {
            tab.offersVoiceDownload = true
            return
        }
        observeAudio()
        let activated = await audio(true).value
        guard stillCurrent, activated else {
            if stillCurrent { tab.reader.readerUnavailable = true }
            if request == token { stop() }
            return
        }
        startSpeaking(text, using: articleVoice)
        tabID = tab.id
        title = tab.isPrivate ? "Private Page" : tab.title
        enableControls()
        haptics?.play(.tap)
        publish()
    }

    func preview(_ selection: AVSpeechSynthesisVoice?, haptics: BrowserHaptics) {
        guard tabID == nil else { return }
        stop()
        previewing = true
        observeAudio()
        startSpeaking("The river winds through the hills. A flock of birds rises above the trees.", using: selection)
        haptics.play(.tap)
    }

    private func observeAudio() {
        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()
        audioEvents = center.publisher(for: AVAudioSession.interruptionNotification, object: session)
            .merge(with: center.publisher(for: AVAudioSession.routeChangeNotification, object: session))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.audioSessionChanged($0) }
    }

    private func startSpeaking(_ text: String, using selection: AVSpeechSynthesisVoice?) {
        // A short preview uses the synthesizer's managed session. It must not
        // take over the app's media controls or synchronously activate audio.
        voice.usesApplicationAudioSession = !previewing
        let utterance = AVSpeechUtterance(string: text)
        // Leave the voice unset for System Voice so iOS applies its own speech settings.
        if let selection { utterance.voice = selection }
        current = utterance
        voice.speak(utterance)
    }

    func pause(haptics: BrowserHaptics? = nil) {
        resumeAttempt = nil
        interrupted = false
        guard tabID != nil, !paused, voice.pauseSpeaking(at: .immediate) else { return }
        paused = true
        haptics?.play(.tap)
        publish()
    }

    func resume(haptics: BrowserHaptics? = nil) {
        guard current != nil, paused, resumeAttempt == nil else { return }
        guard source?.isPrivateLocked() == false else { stop(); return }
        // A manual pause leaves the session active. Only an interruption relinquishes it.
        guard needsActivation else { continueReading(haptics); return }
        let attempt = UUID()
        resumeAttempt = attempt
        let change = audio(true)
        Task {
            let activated = await change.value
            guard resumeAttempt == attempt else { return }
            resumeAttempt = nil
            guard activated else { stop(); return }
            needsActivation = false
            continueReading(haptics)
        }
    }

    private func continueReading(_ haptics: BrowserHaptics?) {
        guard source?.isPrivateLocked() == false, voice.continueSpeaking() else { stop(); return }
        paused = false
        haptics?.play(.tap)
        publish()
    }

    /// The one reading can belong to a different window. Check its actual owner,
    /// including while voice lookup or audio activation is still pending.
    func stopIfLocked() {
        if source?.isPrivateLocked() == true { stop() }
    }

    private func countHeard() {
        guard let since = heardSince else { return }
        heardSince = nil
        let seconds = Int(since.duration(to: .now).components.seconds)
        if seconds > 0 { source?.count(.tally(.secondsListened, seconds)) }
    }

    func stop(haptics: BrowserHaptics? = nil) {
        countHeard()
        request = UUID()
        source = nil
        resumeAttempt = nil
        needsActivation = false
        audioEvents = nil
        guard current != nil else {
            if ownsAudio { _ = audio(false) }
            return
        }
        controls = nil
        current = nil
        voice.stopSpeaking(at: .immediate)
        haptics?.play(.tap)
        if previewing {
            previewing = false
            return
        }
        tabID = nil
        interrupted = false
        paused = false
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        title = ""
        _ = audio(false)
    }

    private func publish() {
        countHeard()
        if !paused { heardSince = .now }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: title, MPNowPlayingInfoPropertyPlaybackRate: paused ? 0.0 : 1.0
        ]
    }

    private func audioSessionChanged(_ note: Notification) {
        if note.name == AVAudioSession.routeChangeNotification {
            guard let reason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue else { return }
            // Even when already paused, cancel any pending resume from an interruption.
            if previewing || current == nil { stop() } else { pause() }
            return
        }
        guard let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt else { return }
        if type == AVAudioSession.InterruptionType.began.rawValue {
            if previewing || current == nil { stop(); return }
            needsActivation = true
            resumeAttempt = nil
            guard !paused else { return }
            pause()
            interrupted = true
        } else if interrupted {
            interrupted = false
            let options = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            if AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume) { resume() }
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        speechEnded(utterance)
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        speechEnded(utterance)
    }

    private nonisolated func speechEnded(_ utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor in
            if let current, ObjectIdentifier(current) == id { stop() }
        }
    }
}

extension AVSpeechSynthesisVoice {
    static let readingVoiceKey = "xenon.listen.readingVoice"
    static let systemVoice = "system"

    /// A premium or enhanced voice, which people download in Settings.
    nonisolated var isDownloaded: Bool { quality == .premium || quality == .enhanced }

    // Resolve the selected identifier for each reading, including a change in Settings.
    nonisolated static func articleVoice(for text: String, page: String?, translatedInto: Locale.Language?,
                                         preference: String) async -> AVSpeechSynthesisVoice? {
        let language = translatedInto ?? .ofArticle(text, page: page)
        return await readingVoices().voice(for: language, preference: preference)
    }

    struct ReadingVoices: Sendable {
        private let all: [AVSpeechSynthesisVoice]
        let installed: [AVSpeechSynthesisVoice]
        private(set) var automatic: AVSpeechSynthesisVoice?

        init() {
            all = speechVoices().filter {
                !$0.voiceTraits.contains(.isPersonalVoice) && !$0.voiceTraits.contains(.isNoveltyVoice)
            }
            installed = all.filter(\.isDownloaded)
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            automatic = voice(for: Locale.Language(identifier: currentLanguageCode()), preference: "")
        }

        func selected(_ preference: String) -> AVSpeechSynthesisVoice? {
            if preference == AVSpeechSynthesisVoice.systemVoice { return nil }
            return installed.first { $0.identifier == preference } ?? automatic
        }

        /// The voice for an article in this language, or nil to leave the choice to iOS.
        func voice(for language: Locale.Language, preference: String) -> AVSpeechSynthesisVoice? {
            let device = Locale.Language(identifier: currentLanguageCode())
            if preference == AVSpeechSynthesisVoice.systemVoice, language.isSpoken(like: device) { return nil }
            let speakers = all.filter { Locale.Language(identifier: $0.language).isSpoken(like: language) }
            let nearest = language.closest(in: speakers) { Locale.Language(identifier: $0.language) }
            // The voice iOS uses on this device, else the one it uses for the article's language.
            let usual = [AVSpeechSynthesisVoice(language: nil), AVSpeechSynthesisVoice(language: nearest?.language)]
                .compactMap { $0?.identifier }.first { id in speakers.contains { $0.identifier == id } }
            let id = articleVoiceID(language: language.minimalIdentifier,
                                    installed: speakers.map { ($0.identifier, $0.language, $0.quality) },
                                    picked: preference, preferred: usual)
            return speakers.first { $0.identifier == id }
        }
    }

    @MainActor private static var catalogTask: Task<ReadingVoices, Never>?
    @MainActor private static let invalidateCatalog = NotificationCenter.default
        .publisher(for: AVSpeechSynthesizer.availableVoicesDidChangeNotification)
        .merge(with: NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification))
        .receive(on: DispatchQueue.main)
        .sink { _ in catalogTask = nil }

    @MainActor static func readingVoices() async -> ReadingVoices {
        _ = invalidateCatalog
        if let catalogTask { return await catalogTask.value }
        let task = Task.detached(priority: .userInitiated) { ReadingVoices() }
        catalogTask = task
        return await task.value
    }

    nonisolated static func articleVoiceID(
        language: String, installed: [(id: String, language: String, quality: AVSpeechSynthesisVoiceQuality)],
        picked: String = "", preferred: String? = nil
    ) -> String? {
        let language = Locale.Language(identifier: language)
        let matching = installed.filter { Locale.Language(identifier: $0.language).isSpoken(like: language) }
        if matching.contains(where: { $0.id == picked }) { return picked }
        // A downloaded voice chosen by iOS takes precedence over a higher-ranked
        // voice, including when the user's preferred accent differs from the device.
        if let preferred, matching.contains(where: { $0.id == preferred && ($0.quality == .premium || $0.quality == .enhanced) }) {
            return preferred
        }
        func closest(_ voices: [(id: String, language: String, quality: AVSpeechSynthesisVoiceQuality)]) -> String? {
            language.closest(in: voices) { Locale.Language(identifier: $0.language) }?.id
        }
        return closest(matching.filter { $0.quality == .premium }) ?? closest(matching.filter { $0.quality == .enhanced })
            // iOS ranks the basic voices, some of which are robotic, better than their order here.
            ?? matching.first { $0.id == preferred }?.id ?? closest(matching)
    }
}
