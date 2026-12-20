import SwiftUI
import XenonCore

/// What one site is shown with: its content blockers, dark page, zoom and layout.
struct SiteSettingsPanel: View {
    @EnvironmentObject private var browser: BrowserStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.browserWindow) private var window
    @ObservedObject var tab: BrowserTab
    var onReportProblem: (() -> Void)?
    @State private var showsDetails = false
    @State private var resumeRecording: String?
    @AppStorage(BrowserTab.darkPagesKey) private var darkPages = BrowserTab.darkPagesDefault
    @AppStorage(BrowserTab.privateDarkPagesKey) private var privateDarkPages = false
    @AppStorage(BrowserTab.popUpBannersKey) private var popUpBanners = true
    @AppStorage(BrowserTab.zoomFoldedKey) private var foldedZoom = 1.0
    @AppStorage(BrowserTab.zoomOpenKey) private var openZoom = 1.0
    @AppStorage(ToolbarOptions.clearCameraKey) private var clearsCameraFolded = ToolbarOptions.clearCameraFoldedDefault
    @AppStorage(ToolbarOptions.clearCameraOpenKey) private var clearsCameraOpen = ToolbarOptions.clearCameraOpenDefault

    static func recordingToggle(_ excluded: Binding<Bool>) -> some View {
        Toggle(isOn: excluded) {
            Label("Don’t Record", systemImage: "clock.badge.xmark")
        }
    }

    private var site: SiteSettings { browser.site(for: tab.url) }
    private var compact: Bool { window.layout == .compact }

    private func binding<Value>(_ key: WritableKeyPath<SiteSettings, Value>) -> Binding<Value> {
        Binding { site[keyPath: key] } set: { value in browser.updateSite(for: tab.url) { $0[keyPath: key] = value } }
    }

    /// The Default choice, naming the value a site without its own setting gets.
    private func inherited(_ value: String) -> Text { Text("Default (\(value))") }

    private func siteChoice(_ title: String, symbol: String, selection: Binding<Bool?>, defaultValue: String, explanation: String) -> some View {
        Picker(selection: selection) {
            inherited(defaultValue).tag(Bool?.none)
            Text("On").tag(Bool?.some(true))
            Text("Off").tag(Bool?.some(false))
        } label: {
            Label(title, systemImage: symbol)
        }
        .settingHelp(title, explanation)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle(isOn: Binding(get: { browser.shieldsAreEnabled(for: tab.url) },
                                         set: { _ in browser.toggleShields(for: tab, feedback: .silent) })) {
                        Label("Content Blockers", systemImage: "shield.lefthalf.filled")
                    }
                    .disabled(browser.preferences.privacy.shieldLevel == .off)
                    .settingHelp("Content Blockers",
                                 "Pause blocking on this site if a page won’t load correctly. Turn on protection in Privacy & Security to use this switch.")
                    if !tab.isPrivate, let host = tab.url?.host, !host.isEmpty {
                        let manuallyExcluded = browser.isManuallyUnrecorded(tab.url)
                        let autoExcluded = browser.isAutomaticallyUnrecorded(tab.url)
                        let autoOnly = !manuallyExcluded && autoExcluded
                        Self.recordingToggle(Binding { browser.isUnrecorded(tab.url) } set: { on in
                            if on {
                                browser.addUnrecordedSite(host)
                            } else {
                                resumeRecording = host
                            }
                        })
                        .disabled(autoOnly)
                        .settingHelp("Don’t Record",
                                     "Removes this site and its subdomains from History and Recently Closed. Cookies and website storage are separate.")
                        .confirmationDialog(autoExcluded ? "Remove manual exclusion?" : "Resume recording this site?", isPresented: Binding {
                            resumeRecording != nil
                        } set: { if !$0 { resumeRecording = nil } }, titleVisibility: .visible,
                                            presenting: resumeRecording) { site in
                            Button(autoExcluded ? "Remove Manual Exclusion" : "Resume Recording", role: .destructive) {
                                Task { await browser.resumeRecording(for: site) }
                            }
                        } message: { _ in
                            if autoExcluded {
                                Text("This removes matching entries from Unrecorded Sites. Because Automatically Exclude Adult Sites is on, this site will stay unrecorded.")
                            } else {
                                Text("This removes matching entries from Unrecorded Sites. They may cover other subdomains too.")
                            }
                        }
                    }
                    Toggle(isOn: Binding { tab.usesAutomaticReader } set: { enabled in
                        browser.setAutomaticReader(enabled, for: tab)
                    }) {
                        Label("Use Reader Automatically", systemImage: PageMenuItem.reader.symbol)
                    }
                    .settingHelp("Use Reader Automatically",
                                 "Opens articles on this site in Reader when available. Other pages keep their usual layout.")
                    siteChoice(SettingsPage.popUpBannerTitle, symbol: "rectangle.on.rectangle",
                               selection: Binding { tab.popUpBannerOverride } set: { browser.setPopUpBanners($0, for: tab) },
                               defaultValue: popUpBanners ? "On" : "Off",
                               explanation: "Choose whether to show a banner when this site tries to open a pop-up. Xenon still blocks it either way.")
                    siteChoice("Dark Page", symbol: "moon", selection: binding(\.darkPage),
                               defaultValue: tab.isPrivate && privateDarkPages ? "On" : darkPages,
                               explanation: "Override Dark Pages for this site if text or images are hard to see. Default follows your browser settings.")
                    Picker(selection: binding(\.zoom)) {
                        inherited((compact ? foldedZoom : openZoom).formatted(.percent)).tag(Double?.none)
                        ForEach(BrowserTab.zoomSteps, id: \.self) { Text($0.formatted(.percent)).tag(Double?.some($0)) }
                    } label: {
                        Label("Page Zoom", systemImage: "plus.magnifyingglass")
                    }
                    .settingHelp("Page Zoom",
                                 "Changes text and image sizes on this site. Default follows the zoom level for the current display.")
                    siteChoice("Move Buttons Clear of Camera", symbol: "camera.metering.none", selection: binding(\.clearCamera),
                               defaultValue: (compact ? clearsCameraFolded : clearsCameraOpen) ? "On" : "Off",
                               explanation: "Keep this site’s top buttons below the status icons. Default follows the layout for this display.")
                    Toggle(isOn: Binding { site.desktop == true } set: { on in
                        browser.updateSite(for: tab.url) { $0.desktop = on ? true : nil }
                    }) {
                        Label("Request Desktop Website", systemImage: "desktopcomputer")
                    }
                    .settingHelp("Request Desktop Website",
                                 "Asks for the version designed for a computer. The site may ignore the request or show smaller text and wider pages.")
                    Button("Reset This Website", systemImage: "arrow.counterclockwise", role: .destructive) {
                        browser.resetSite(for: tab)
                    }
                    .disabled(!browser.siteHasOwnSettings(tab.url, in: tab))
                } header: {
                    Text(tab.displayHost ?? "")
                } footer: {
                    if tab.isPrivate { Text("Automatic Reader and the pop-up banner choice apply only to this private tab.") }
                    if !tab.isPrivate, browser.isAutomaticallyUnrecorded(tab.url) {
                        Text("Excluded automatically by Automatically Exclude Adult Sites in Settings.")
                    }
                    Text("These settings apply to \(tab.displayHost ?? "this website") only. "
                         + "Default uses the choice Settings makes for all websites, named beside it.")
                }
                Section {
                    DisclosureGroup(isExpanded: $showsDetails) {
                        PrivacyControls()
                        if let error = browser.privacyError { Text(error).foregroundStyle(.red) }
                    } label: {
                        Label("Protection details", systemImage: "slider.horizontal.3")
                            .accessibilityLabel("Show protection details")
                    }
                } header: {
                    Text("All Websites")
                } footer: {
                    Text("Protection details apply to all websites, not only \(tab.displayHost ?? "this one").")
                }
                if let onReportProblem {
                    Section {
                        Button {
                            onReportProblem()
                        } label: {
                            Label("Report a Problem with This Page", systemImage: "exclamationmark.bubble")
                        }
                    }
                }
            }
            .settingsPage("Website Settings")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    BrowserControl(dismissing: "Close") { dismiss() }
                }
            }
        }
    }
}

/// The protections every site gets. Settings shows them as Filter Lists; a site's sheet repeats them.
struct PrivacyControls: View {
    @EnvironmentObject private var browser: BrowserStore

    static func globalControl(_ enabled: Binding<Bool>) -> some View {
        settingToggle("Global Privacy Control", isOn: enabled,
            "Asks sites not to sell or share your personal information. Sites can still collect data.")
    }

    @ViewBuilder static func trackingToggle(_ enabled: Binding<Bool>, showsHelp: Bool = false) -> some View {
        let title = "Clean Tracking Links"
        if showsHelp {
            settingToggle(title, isOn: enabled,
                "Removes known tracking tags from links before opening them. Some links may lose a referral or discount code.")
        } else {
            Toggle(title, isOn: enabled)
        }
    }

    var body: some View {
        Group {
            Picker("Protection level", selection: $browser.preferences.privacy.shieldLevel) {
                ForEach(ShieldLevel.allCases) { Text($0.title).tag($0) }
            }
            .settingHelp("Protection level",
                         "Standard uses your filters. Aggressive also blocks some social widgets, which can hide comments and share buttons. Off disables content blocking.")
            settingToggle("Block ads", isOn: $browser.preferences.privacy.blockAds,
                "Stops ads on your filter lists from loading. Some sites may ask you to turn blocking off.")
            settingToggle("Block trackers", isOn: $browser.preferences.privacy.blockTrackers,
                "Blocks known trackers that follow you across sites. Some embedded content may stop working.")
            Self.trackingToggle($browser.preferences.privacy.stripTrackingParameters, showsHelp: true)
            settingToggle("Block third-party cookies", isOn: $browser.preferences.privacy.blockThirdPartyCookies,
                "Limits cookies from other sites embedded in a page. This can disrupt sign-in or embedded tools.")
            settingToggle("Fingerprint protection", isOn: $browser.preferences.privacy.blockFingerprinting,
                "Makes it harder to recognize your device from browser details. Some sites may display differently.")
            settingToggle("Upgrade connections to HTTPS", isOn: $browser.preferences.privacy.upgradeConnections,
                "Tries an encrypted connection first. If that fails, the page may still open over unencrypted HTTP.")
            settingToggle("Block all scripts", isOn: $browser.preferences.privacy.blockScripts,
                "Stops websites from running JavaScript. Menus, sign-ins and entire pages may stop working.")
            Self.globalControl($browser.preferences.privacy.sendGlobalPrivacyControl)
            settingToggle("Do Not Track", isOn: $browser.preferences.privacy.sendDoNotTrack,
                "Asks websites not to track you. Sites can ignore this request.")
        }
    }
}

extension ShieldLevel {
    var title: String { rawValue.capitalized }
}
