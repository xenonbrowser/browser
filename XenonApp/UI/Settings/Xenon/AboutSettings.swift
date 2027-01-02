import SwiftUI
import XenonCore

struct AboutSettings: View {
    @Environment(BrowserStore.self) private var browser
    @State private var replaysHighlights = false
    @State private var replaysWalkthrough = false
    /// Opens what changed in this version, in a tab behind Settings.
    let showNotes: () -> Void
    #if XENON_DEV
    @Environment(\.supportStore) private var support
    @State private var copiedDiag = false
    @State private var diagCount = DiagnosticLog.count
    #endif

    var fromPrivate = false

    var body: some View {
        Form {
            Section { XenonPass(fromPrivate: fromPrivate) }
            Section {
                if !browser.profile.updates.replayHighlights.isEmpty {
                    Button { replaysHighlights = true } label: {
                        Label(SettingsPage.Control.whatsNew, systemImage: "sparkles")
                    }
                    .fullScreenCover(isPresented: $replaysHighlights) {
                        WhatsNewSheet(highlights: browser.profile.updates.replayHighlights).nestedCover()
                    }
                }
                Button(action: showNotes) { Label(SettingsPage.Control.releaseNotes, systemImage: "doc.text") }
                Button { replaysWalkthrough = true } label: {
                    Label(SettingsPage.Control.replayWalkthrough, systemImage: "play.circle")
                }
                .fullScreenCover(isPresented: $replaysWalkthrough) { OnboardingWalkthrough().nestedCover() }
            }
            Section {
                Link(destination: XenonFeedbackStore.repositoryURL) {
                    Label {
                        HStack {
                            Text(SettingsPage.Control.sourceCode)
                            Spacer()
                            Image(systemName: "arrow.up.right").font(.footnote).accessibilityHidden(true)
                        }
                    } icon: {
                        Image("GitHubMark").resizable().scaledToFit().frame(width: 20, height: 20)
                    }
                }
                // The licence asks an app for a plain way to its notices; this row is it.
                SettingsLink(id: SettingsPage.Control.license) {
                    LicenseText(file: "LICENSE") {
                        Text("© 2026 Xenon Browser contributors. Based on helium-ios by exlon360. Free software you may share and change under the GNU General Public License v3, with no warranty.")
                            .font(.subheadline)
                            .foregroundStyle(.primary)
                    }
                    .settingsPage(SettingsPage.Control.license)
                } label: {
                    Label(SettingsPage.Control.license, systemImage: "doc.plaintext")
                }
                SettingsLink(id: SettingsPage.Control.acknowledgements) {
                    Acknowledgements().settingsPage(SettingsPage.Control.acknowledgements)
                } label: {
                    Label(SettingsPage.Control.acknowledgements, systemImage: "person.2")
                }
            } header: {
                Text("Open Source")
            } footer: {
                Text("Xenon is based on helium-ios by exlon360. Thank you to everyone who contributes code, reports problems and helps improve the browser.")
            }
            #if XENON_DEV
            Section("Dev Diagnostics") {
                if SupportStore.canPreview {
                    @Bindable var store = support
                    settingToggle("Preview Xenon Supporter", isOn: $store.previewSupporter,
                                  "Try subscription features in every Xenon Dev profile without a purchase. One-time tip rewards stay separate.")
                    settingToggle("Preview Tip Rewards", isOn: $store.previewTips,
                                  "Try the Opal, Alloy, Gold and Diamond themes and app icons in every Xenon Dev profile without a tip.")
                }
                Button {
                    UIPasteboard.general.string = DiagnosticLog.text
                    diagCount = DiagnosticLog.count
                    copiedDiag = true
                } label: {
                    Label(copiedDiag ? "Copied Diagnostic Log (\(diagCount))" : "Copy Diagnostic Log (\(diagCount))",
                          systemImage: copiedDiag ? "checkmark" : "doc.on.doc")
                }
                Button("Clear Diagnostic Log", role: .destructive) {
                    DiagnosticLog.clear()
                    diagCount = DiagnosticLog.count
                    copiedDiag = false
                }
                .disabled(diagCount == 0)
            }
            #endif
        }
        #if XENON_DEV
        .onAppear { diagCount = DiagnosticLog.count }
        #endif
    }
}

/// One row per component in `Acknowledgements.json`, each opening its credit and its licence.
private struct Acknowledgements: View {
    @State private var components: [Acknowledgement] = []

    var body: some View {
        Form {
            ForEach(components) { component in
                SettingsLink(id: component.name) {
                    LicenseText(file: component.licenseFile) {
                        Text(component.copyright).font(.subheadline).foregroundStyle(.primary)
                        Link(component.url.absoluteString, destination: component.url).font(.subheadline).foregroundStyle(.tint)
                        Text(component.license).font(.headline).foregroundStyle(.primary)
                    }
                    .settingsPage(component.name)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(component.name)
                        Text(component.use).font(.subheadline).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .task { components = await Task.detached { Self.bundled() }.value }
    }

    nonisolated private static func bundled() -> [Acknowledgement] {
        var entries = Bundle.main.decodeJSON([Acknowledgement].self, resource: "Acknowledgements", fallback: [])
        #if XENON_FEATURE_SYNC
        entries += Bundle.main.decodeJSON([Acknowledgement].self, resource: "SyncAcknowledgements", fallback: [])
        #endif
        return entries
    }
}

/// A notice (who holds the copyright, and for Xenon that there is no warranty and that it may be passed on), then
/// the licence the build put in the app at `file`, shown a paragraph at a time.
private struct LicenseText<Notice: View>: View {
    let file: String?
    @ViewBuilder let notice: Notice
    @State private var paragraphs: [String] = []

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 12) { notice }.padding(.bottom, 8)
                ForEach(paragraphs.indices, id: \.self) { Text(paragraphs[$0]) }
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
            .task {
                guard let file, let resources = Bundle.main.resourceURL else { return }
                paragraphs = await Task.detached { LicenseFile.paragraphs(at: file, in: resources) }.value
            }
        }
    }
}
