import AVFoundation
import SwiftUI
import XenonCore

private extension AVSpeechSynthesisVoice {
    var readingLabel: String {
        let qualityName = quality == .premium ? "Premium" : "Enhanced"
        let region = Locale.current.localizedString(forIdentifier: language) ?? language
        let label = name.localizedCaseInsensitiveContains(qualityName) ? name : "\(name) (\(qualityName))"
        return "\(label) · \(region)"
    }
}

struct ReadingSettings: View {
    @Environment(BrowserStore.self) private var browser
    @AppStorage(BrowserTab.translateIntoKey) private var translateInto = ""
    @State private var languages: [String] = []

    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject private var speech = SpokenArticle.shared
    @AppStorage(AVSpeechSynthesisVoice.readingVoiceKey) private var readingVoice = ""
    @State private var catalog: AVSpeechSynthesisVoice.ReadingVoices?
    @State private var revision = 0

    private var missingVoice: Bool {
        !readingVoice.isEmpty && readingVoice != AVSpeechSynthesisVoice.systemVoice &&
            catalog?.installed.contains { $0.identifier == readingVoice } != true
    }

    /// Automatic and System Voice need no voice list, and System Voice previews without one. A cold device can take
    /// seconds to list its voices, so only a stored installed voice waits for the catalog.
    private var awaitsCatalog: Bool {
        catalog == nil && readingVoice != AVSpeechSynthesisVoice.systemVoice
    }

    private var voiceValue: String {
        if readingVoice.isEmpty { return "Automatic" }
        if readingVoice == AVSpeechSynthesisVoice.systemVoice { return "System Voice" }
        return missingVoice ? "Unavailable" : catalog?.selected(readingVoice)?.readingLabel ?? "Unavailable"
    }

    private func stopPreview() {
        if speech.previewing { speech.stop() }
    }

    var body: some View {
        Form {
            Section(SettingsPage.Control.readerAppearance) { ReaderAppearance() }
            Section {
                Picker(SettingsPage.Control.translatePagesInto, selection: $translateInto) {
                    Text("Device Language").tag("")
                    ForEach(languages, id: \.self) {
                        Text(Locale.current.localizedString(forIdentifier: $0) ?? $0).tag($0)
                    }
                }
            }
            Section {
                Picker(SettingsPage.Control.readingVoice, selection: $readingVoice) {
                    Text("Automatic").tag("")
                    Text("System Voice").tag(AVSpeechSynthesisVoice.systemVoice)
                    ForEach(catalog?.installed ?? [], id: \.identifier) { voice in
                        Text(voice.readingLabel).tag(voice.identifier)
                    }
                    if missingVoice {
                        Text("Unavailable").tag(readingVoice)
                    }
                }
                .accessibilityIdentifier(SettingsPage.Control.readingVoice)
                .accessibilityValue(voiceValue)
                .disabled(awaitsCatalog && !readingVoice.isEmpty)
                .settingHelp(SettingsPage.Control.readingVoice, picker: true,
                             "Automatic picks an installed voice for the article’s language. System Voice uses the iOS default. "
                                + "Articles in a language your choice doesn’t speak use Automatic. " + SpokenArticle.voiceInstructions)
                if missingVoice {
                    Text("This voice is no longer installed. Xenon will use Automatic.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if speech.previewing {
                    Button("Stop Preview", systemImage: "stop.fill") { speech.stop(haptics: browser.haptics) }
                } else {
                    Button(SettingsPage.Control.previewVoice, systemImage: "play.fill") {
                        speech.preview(catalog?.selected(readingVoice), haptics: browser.haptics)
                    }
                    .disabled(awaitsCatalog || speech.tabID != nil)
                }
                Button("Open Settings", systemImage: "arrow.up.forward.app") {
                    SpokenArticle.openVoiceSettings(haptics: browser.haptics)
                }
            } header: {
                Text(SettingsPage.Control.listenVoices)
            }
        }
        .task(id: revision) {
            let voices = await AVSpeechSynthesisVoice.readingVoices()
            // A newer refresh is on its way, but a superseded list still beats none while voices change.
            if !Task.isCancelled || catalog == nil { catalog = voices }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVSpeechSynthesizer.availableVoicesDidChangeNotification)) { _ in
            revision += 1
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { revision += 1 } else { stopPreview() }
        }
        .onChange(of: readingVoice) { stopPreview() }
        .onDisappear(perform: stopPreview)
        .task {
            let supported = await Self.translationLanguages()
            // A stored choice stays in the list even where the system no longer offers it.
            languages = Locale.Language.sortedByName(Array(Set(supported + (translateInto.isEmpty ? [] : [translateInto]))))
        }
    }

    /// Off the main actor, where the system's language list is made.
    nonisolated private static func translationLanguages() async -> [String] {
        await TabTranslationController.supportedLanguages.value.map(\.minimalIdentifier)
    }
}
