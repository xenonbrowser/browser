import SwiftUI
import XenonCore

/// The Default choice, naming the value a site without its own setting gets.
private func inherited(_ value: String) -> Text { Text("Default (\(value))") }

struct PageZoomPicker: View {
    @Environment(\.browserAnimation) private var motion
    let title: String
    @Binding var selection: Double?
    var defaultZoom: Double?

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack {
                label
                Spacer(minLength: 0)
                controls.fixedSize()
            }
            VStack(spacing: 4) {
                label
                controls
            }
            .frame(maxWidth: .infinity)
        }
    }

    @ViewBuilder private var label: some View {
        if defaultZoom != nil {
            Label(title, systemImage: "plus.magnifyingglass").accessibilityHidden(true)
        } else {
            Text(title).accessibilityHidden(true)
        }
    }

    private var controls: some View {
        let value = selection ?? defaultZoom ?? 1
        let steps = BrowserTab.zoomNeighbors(of: value)
        let context = defaultZoom == nil ? " for \(title)" : ""
        return HStack(spacing: 0) {
            BrowserControl(title: "Decrease page zoom\(context)", symbol: "minus") { selection = steps.lower }
                .disabled(steps.lower == value)
            let picker = Picker(title, selection: $selection) {
                if let defaultZoom {
                    inherited(defaultZoom.formatted(.percent)).tag(Double?.none)
                }
                ForEach(BrowserTab.zoomSteps, id: \.self) { Text($0.formatted(.percent)).tag(Double?.some($0)) }
            }
            ViewThatFits(in: .horizontal) {
                picker.pickerStyle(.menu).labelsHidden().fixedSize()
                // The native menu picker clips a wrapped title to a single line's height.
                let percent = value.formatted(.percent)
                let current = selection == nil ? inherited(percent) : Text(percent)
                Menu {
                    picker.pickerStyle(.inline)
                } label: {
                    // The largest text shrinks before a word breaks in the narrow popover.
                    current.lineLimit(2).minimumScaleFactor(0.5)
                        .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityLabel(Text("\(title), \(current)"))
            }
            .monospacedDigit()
            .frame(minHeight: 44)
            .animation(motion, value: selection)
            BrowserControl(title: "Increase page zoom\(context)", symbol: "plus") { selection = steps.higher }
                .disabled(steps.higher == value)
        }
    }
}

/// The zoom saved for the tab's site, in Website Settings and in the popover over its page.
struct SiteZoomPicker: View {
    @EnvironmentObject private var browser: BrowserStore
    @Environment(\.browserWindow) private var window
    @ObservedObject var tab: BrowserTab
    @AppStorage(BrowserTab.zoomFoldedKey) private var foldedZoom = 1.0
    @AppStorage(BrowserTab.zoomOpenKey) private var openZoom = 1.0

    var body: some View {
        PageZoomPicker(title: PageMenuItem.zoom.title,
                       selection: Binding { browser.site(for: tab.url).zoom } set: { browser.setZoom($0, for: tab) },
                       defaultZoom: window.layout == .compact ? foldedZoom : openZoom)
            // A page with no site has nowhere to keep the choice.
            .disabled(BrowserStore.siteHost(tab.url?.host) == nil)
    }
}

/// What one site is shown with: its content blockers, dark page, zoom and layout.
struct SiteSettingsPanel: View {
    @EnvironmentObject private var profiles: BrowserProfiles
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

    private func siteChoice(_ title: String, symbol: String, selection: Binding<Bool?>, unset: Text,
                            on: String = "On", off: String = "Off") -> some View {
        Picker(selection: selection) {
            unset.tag(Bool?.none)
            Text(on).tag(Bool?.some(true))
            Text(off).tag(Bool?.some(false))
        } label: {
            Label(title, systemImage: symbol)
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if profiles.hasAlternatives, !tab.isPrivate, let host = BrowserProfiles.host(tab.url) {
                        WebsiteProfilePicker(host: host)
                    }
                    Toggle(isOn: Binding(get: { browser.shieldsAreEnabled(for: tab.url) },
                                         set: { _ in browser.toggleShields(for: tab, feedback: .silent) })) {
                        Label("Content Blockers", systemImage: "shield.lefthalf.filled")
                    }
                    .disabled(browser.preferences.privacy.shieldLevel == .off)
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
                    siteChoice(SettingsPage.popUpBannerTitle, symbol: "rectangle.on.rectangle",
                               selection: Binding { tab.popUpBannerOverride } set: { browser.setPopUpBanners($0, for: tab) },
                               unset: inherited(popUpBanners ? "On" : "Off"))
                    // Earlier versions of iOS keep a site's answer themselves.
                    if #available(iOS 27.0, *), !tab.isPrivate {
                        siteChoice("Location", symbol: "location", selection: binding(\.location), unset: Text("Ask"),
                                   on: "Allow", off: "Don’t Allow")
                    }
                    siteChoice("Dark Page", symbol: "moon", selection: binding(\.darkPage),
                               unset: inherited(tab.isPrivate && privateDarkPages ? "On" : darkPages))
                    SiteZoomPicker(tab: tab)
                    siteChoice("Move Buttons Clear of Camera", symbol: "camera.metering.none", selection: binding(\.clearCamera),
                               unset: inherited((compact ? clearsCameraFolded : clearsCameraOpen) ? "On" : "Off"))
                    Toggle(isOn: Binding { site.desktop == true } set: { on in
                        browser.updateSite(for: tab.url) { $0.desktop = on ? true : nil }
                    }) {
                        Label("Request Desktop Website", systemImage: "desktopcomputer")
                    }
                    Button("Reset This Website", systemImage: "arrow.counterclockwise", role: .destructive) {
                        browser.resetSite(for: tab)
                    }
                    .disabled(!browser.siteHasOwnSettings(tab.url, in: tab))
                } header: {
                    SettingHelpLabel(title: BrowserProfiles.host(tab.url) ?? tab.displayHost ?? "This Website",
                                     explanation: "Default follows Website Settings. Request Desktop Website asks for a computer layout, which may make text smaller."
                                        + (tab.isPrivate ? " Automatic Reader and pop-up banners change only for this private tab." : ""))
                } footer: {
                    if !tab.isPrivate, browser.isAutomaticallyUnrecorded(tab.url) {
                        Text("Excluded automatically by Automatically Exclude Adult Sites in Settings.")
                    }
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
                        .accessibilityLabel("Protection details apply to all websites")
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
            .settingHelp("Protection level", picker: true,
                         "Standard uses your filters. Aggressive also blocks some social widgets, which can hide comments and share buttons. Off disables content blocking.")
            Toggle("Block ads", isOn: $browser.preferences.privacy.blockAds)
            Toggle("Block trackers", isOn: $browser.preferences.privacy.blockTrackers)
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
