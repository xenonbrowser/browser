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
        AdaptiveStack(columnSpacing: 4) { row in
            label
            if row { Spacer(minLength: 0) }
            controls.fixedSize(horizontal: row, vertical: row)
        }
        .frame(maxWidth: .infinity)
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
    @Environment(BrowserStore.self) private var browser
    @Environment(\.browserWindow) private var window
    @ObservedObject var tab: BrowserTab
    private var layouts = LayoutPreferences()

    var body: some View {
        PageZoomPicker(title: PageMenuItem.zoom.title,
                       selection: Binding { tab.siteSettings(tab.url).zoom } set: { browser.privacy.setZoom($0, for: tab) },
                       defaultZoom: layouts.zoom(window.layout).wrappedValue)
            // A page with no site has nowhere to keep the choice.
            .disabled(DomainName.normalize(tab.url?.host) == nil)
    }
}

/// The page panel writes through immediately. Settings passes a draft for the same seven choices.
struct WebsiteOverrides: View {
    @Binding var site: SiteSettings
    var tab: BrowserTab?
    @Environment(\.browserWindow) private var window
    @AppStorage(BrowserTab.darkPagesKey) private var darkPages = DarkPageMode.off
    @AppStorage(BrowserTab.privateDarkPagesKey) private var privateDarkPages: DarkPageMode?
    @AppStorage(BrowserTab.popUpBannersKey) private var popUpBanners = true
    @AppStorage(DesktopSites.allSitesKey) private var desktopWhenWide = false
    private var layouts = LayoutPreferences()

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

    /// Off is stored only where sites start on. On always is, because WebKit keeps some sites on mobile until asked.
    private func enabled(_ key: WritableKeyPath<SiteSettings, Bool?>, unset: Bool = false) -> Binding<Bool> {
        Binding { site[keyPath: key] ?? unset } set: { site[keyPath: key] = $0 || unset ? $0 : nil }
    }

    /// The wide layout keeps a choice of its own. Without one it shows what the site gets there anyway.
    /// Off is stored too, or an unfolded Duo would ask about the site again at once.
    private var desktop: Binding<Bool> {
        let standard = BrowserTab.prefersDesktopSite
        guard window.layout == .wide else { return enabled(\.desktop, unset: standard) }
        var others = site
        others.desktopUnfolded = nil
        let unset = DesktopSites.usesDesktop(tabRequest: nil, site: others, allSites: desktopWhenWide, layout: .wide) ?? standard
        return Binding { site.desktopUnfolded ?? unset } set: { site.desktopUnfolded = $0 }
    }

    var body: some View {
        Toggle(isOn: enabled(\.reader)) {
            Label("Use Reader Automatically", systemImage: PageMenuItem.reader.symbol)
        }
        siteChoice(SettingsPage.Control.popUpBanner, symbol: "rectangle.on.rectangle", selection: $site.popUpBanners,
                   unset: inherited(popUpBanners ? "On" : "Off"))
        if #available(iOS 27.0, *), tab?.isPrivate != true {
            siteChoice("Location", symbol: "location", selection: $site.location, unset: Text("Ask"),
                       on: "Allow", off: "Don’t Allow")
        }
        let mode = tab?.inheritedDarkPage(for: tab?.url, regular: darkPages, privateMode: privateDarkPages) ?? darkPages
        siteChoice("Dark Page", symbol: "moon", selection: $site.darkPage, unset: inherited(mode.title))
        if let tab {
            SiteZoomPicker(tab: tab)
        } else {
            PageZoomPicker(title: PageMenuItem.zoom.title, selection: $site.zoom, defaultZoom: layouts.zoom(window.layout).wrappedValue)
        }
        siteChoice(SettingsPage.Control.moveButtonsClearOfCamera, symbol: "camera.metering.none", selection: $site.clearCamera,
                   unset: inherited(layouts.clearsCamera(window.layout).wrappedValue ? "On" : "Off"))
        Toggle(isOn: desktop) {
            Label("Request Desktop Website", systemImage: "desktopcomputer")
        }
    }
}

/// What one site is shown with: its content blockers, dark page, zoom and layout.
struct SiteSettingsPanel: View {
    @EnvironmentObject private var profiles: BrowserProfiles
    @Environment(BrowserStore.self) private var browser
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var tab: BrowserTab
    var onReportProblem: (() -> Void)?
    @State private var showsDetails = false
    @State private var resumeRecording: String?
    static func recordingToggle(_ excluded: Binding<Bool>) -> some View {
        Toggle(isOn: excluded) {
            Label("Don’t Record", systemImage: "clock.badge.xmark")
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if profiles.hasAlternatives, !tab.isPrivate, let host = BrowserProfiles.host(tab.url) {
                        WebsiteProfilePicker(host: host)
                    }
                    Toggle(isOn: Binding(get: { browser.privacy.shieldsAreEnabled(for: tab.url, isPrivate: tab.isPrivate) },
                                         set: { _ in browser.privacy.toggleShields(for: tab, feedback: .silent) })) {
                        Label("Content Blockers", systemImage: "shield.lefthalf.filled")
                    }
                    .disabled(browser.profile.preferences.privacy.shieldLevel == .off)
                    if !tab.isPrivate, let host = tab.url?.host, !host.isEmpty {
                        let manuallyExcluded = browser.privacy.isManuallyUnrecorded(tab.url)
                        let autoExcluded = browser.privacy.isAutomaticallyUnrecorded(tab.url)
                        let autoOnly = !manuallyExcluded && autoExcluded
                        Self.recordingToggle(Binding { browser.privacy.isUnrecorded(tab.url) } set: { on in
                            if on {
                                browser.privacy.addUnrecordedSite(host)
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
                                Task { await browser.privacy.resumeRecording(for: site) }
                            }
                        } message: { _ in
                            if autoExcluded {
                                Text("This removes matching entries from Unrecorded Sites. Because Automatically Exclude Adult Sites is on, this site will stay unrecorded.")
                            } else {
                                Text("This removes matching entries from Unrecorded Sites. They may cover other subdomains too.")
                            }
                        }
                    }
                    WebsiteOverrides(site: Binding { tab.siteSettings(tab.url) } set: { updated in
                        let shown = tab.siteSettings(tab.url)
                        browser.privacy.updateSite(for: tab.url, in: tab) { $0.applyEdit(from: shown, to: updated) }
                    }, tab: tab)
                    Button("Reset This Website", systemImage: "arrow.counterclockwise", role: .destructive) {
                        guard browser.privacy.siteHasOwnSettings(tab.url, in: tab) else { return }
                        browser.privacy.resetSite(for: tab)
                        if !browser.privacy.siteHasOwnSettings(tab.url, in: tab) { browser.haptics.play(.discard) }
                    }
                    .disabled(!browser.privacy.siteHasOwnSettings(tab.url, in: tab))
                } header: {
                    SettingHelpLabel(title: BrowserProfiles.host(tab.url) ?? tab.displayHost ?? "This Website",
                                     explanation: "Default follows Website Defaults. Request Desktop Website asks for a computer layout, which may make text smaller."
                                        + (tab.isPrivate ? " Changes here apply to this site in all private tabs of this profile until you close the last one." : ""))
                } footer: {
                    if !tab.isPrivate, browser.privacy.isAutomaticallyUnrecorded(tab.url) {
                        Text("Excluded automatically by Automatically Exclude Adult Sites in Settings.")
                    }
                }
                Section {
                    DisclosureGroup(isExpanded: $showsDetails) {
                        PrivacyControls()
                        if let error = browser.privacy.privacyError { Text(error).foregroundStyle(.red) }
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
    @Environment(BrowserStore.self) private var browser

    static func globalControl(_ enabled: Binding<Bool>) -> some View {
        settingToggle(SettingsPage.Control.globalPrivacyControl, isOn: enabled,
            "Asks sites not to sell or share your personal information. Sites can still collect data.")
    }

    @ViewBuilder static func trackingToggle(_ enabled: Binding<Bool>, showsHelp: Bool = false) -> some View {
        let title = SettingsPage.Control.cleanTrackingLinks
        if showsHelp {
            settingToggle(title, isOn: enabled,
                "Removes known tracking tags from links before opening them. Some links may lose a referral or discount code.")
        } else {
            Toggle(title, isOn: enabled)
        }
    }

    var body: some View {
        @Bindable var browser = browser
        Group {
            Picker(SettingsPage.Control.level, selection: $browser[editing: \.preferences].privacy.shieldLevel) {
                ForEach(ShieldLevel.allCases) { Text($0.title).tag($0) }
            }
            .settingHelp(SettingsPage.Control.level, picker: true,
                         "Standard uses your filters. Aggressive also blocks some social widgets, which can hide comments and share buttons. Off disables content blocking.")
            Toggle(SettingsPage.Control.ads, isOn: $browser[editing: \.preferences].privacy.blockAds)
            Toggle(SettingsPage.Control.trackers, isOn: $browser[editing: \.preferences].privacy.blockTrackers)
            Self.trackingToggle($browser[editing: \.preferences].privacy.stripTrackingParameters, showsHelp: true)
            settingToggle(SettingsPage.Control.thirdParty, isOn: $browser[editing: \.preferences].privacy.blockThirdPartyCookies,
                "Limits cookies from other sites embedded in a page. This can disrupt sign-in or embedded tools.")
            settingToggle(SettingsPage.Control.fingerprint, isOn: $browser[editing: \.preferences].privacy.blockFingerprinting,
                "Makes it harder to recognize your device from browser details. Some sites may display differently.")
            settingToggle(SettingsPage.Control.https, isOn: $browser[editing: \.preferences].privacy.upgradeConnections,
                "Tries an encrypted connection first. If that fails, the page may still open over unencrypted HTTP.")
            settingToggle(SettingsPage.Control.scripts, isOn: $browser[editing: \.preferences].privacy.blockScripts,
                "Stops websites from running JavaScript. Menus, sign-ins and entire pages may stop working.")
            Self.globalControl($browser[editing: \.preferences].privacy.sendGlobalPrivacyControl)
            settingToggle(SettingsPage.Control.doNotTrack, isOn: $browser[editing: \.preferences].privacy.sendDoNotTrack,
                "Asks websites not to track you. Sites can ignore this request.")
        }
    }
}

extension ShieldLevel {
    var title: String { rawValue.capitalized }
}
