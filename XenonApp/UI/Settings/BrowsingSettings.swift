import AVFoundation
import SwiftUI
import Translation
import UniformTypeIdentifiers
import UserNotifications
import XenonCore

func enginePicker(_ preferences: Binding<BrowserPreferences>) -> some View {
    Picker(SettingsPage.Control.searchEngine, selection: preferences.searchEngine) {
        // A badge keeps each row the button it is for VoiceOver.
        ForEach(preferences.wrappedValue.searchEngines) { engine in
            Text(engine.displayName).badge(engine == .recommended ? Text("Recommended") : nil).tag(engine)
        }
    }
}

struct SearchSettings: View {
    @Environment(BrowserStore.self) private var browser
    @AppStorage(ToolbarOptions.suggestionsKey) private var suggestions = true
    @AppStorage(ToolbarOptions.pastSearchesKey) private var pastSearches = true
    @AppStorage(ToolbarOptions.openTabsKey) private var openTabs = true
    @AppStorage(ToolbarOptions.fillInKey) private var fillIn = true
    @AppStorage(ToolbarOptions.startPageKey) private var startPage = false
    @AppStorage(ToolbarOptions.standardKeyboardKey) private var standardKeyboard = false
    @AppStorage(ToolbarOptions.addressSignInKey) private var addressSignIn = false
    @State private var sessionLink = ""
    @State private var linkRejected = false
    @State private var editing: SearchEngineEditor.Subject?
    @Environment(\.browserTheme) private var theme
    @Environment(\.browserAnimation) private var motion
    /// Opens one of Kagi's own pages in a new tab and closes settings.
    let open: (URL) -> Void

    var body: some View {
        Form {
            engines
            if browser.profile.preferences.searchEngine == .kagi { kagi }
            Section {
                let engine = browser.profile.preferences.searchEngine
                settingToggle(SettingsPage.Control.searchSuggestions, isOn: $suggestions, engine.suggestionsTemplate == nil
                    ? "\(engine.displayName) has no suggestion address, so Xenon sends it nothing until you press Go."
                    : "Sends what you type to \(engine.displayName) for suggestions before you press Go. Private tabs never send it.")
            }
            Section("Address Field") {
                settingToggle(SettingsPage.Control.pastSearches, isOn: $pastSearches,
                    "Suggests earlier searches as you type. Turning this off hides suggestions but keeps saving searches in regular tabs.")
                Toggle(SettingsPage.Control.openTabs, isOn: $openTabs)
                Toggle(SettingsPage.Control.fillInAddresses, isOn: $fillIn)
                Toggle(SettingsPage.Control.showStartPageWhenTapped, isOn: $startPage)
                settingToggle(SettingsPage.Control.addressSignIn, isOn: $addressSignIn,
                    "When you enter a user name and password in an address, Xenon fills them in if the site asks you to sign in. Check the site name before you confirm.")
                settingToggle(SettingsPage.Control.standardKeyboard, isOn: $standardKeyboard,
                    "Uses the regular keyboard in the address field. Web shortcuts such as the period key may move.")
            }
        }
        .animation(motion, value: browser.profile.preferences.customSearchEngines)
        .sheet(item: $editing) { SearchEngineEditor(subject: $0).browserPalette(theme) }
    }
}

private extension SearchSettings {
    /// Rows rather than an inline picker, whose options cannot hold an edit button or be swiped away.
    var engines: some View {
        Section {
            ForEach(SearchEngine.builtIn, content: row)
            ForEach(browser.profile.preferences.customSearchEngines) { engine in
                HStack(spacing: 8) {
                    row(engine)
                    BrowserControl(title: "Edit " + engine.displayName, symbol: "pencil") {
                        editing = .init(engine: engine)
                    }
                }
            }
            .onDelete {
                browser.profile.preferences.removeSearchEngines(at: $0)
                browser.haptics.play(.discard)
            }
        } header: {
            HStack {
                Text(SettingsPage.Control.searchEngine)
                Spacer()
                BrowserControl(title: "Add search engine", symbol: "plus") { editing = .init() }
                    .foregroundStyle(theme.tint)
            }
        }
    }

    func row(_ engine: SearchEngine) -> some View {
        let selected = engine == browser.profile.preferences.searchEngine
        return Button(action: browser.haptics.action { browser[editing: \.preferences].searchEngine = engine }) {
            HStack {
                Text(engine.displayName).foregroundStyle(theme.ink)
                Spacer(minLength: 8)
                if engine == .recommended { Text("Recommended").foregroundStyle(.secondary) }
                if selected { Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(theme.tint) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(engine.displayName)
        .accessibilityValue(engine == .recommended ? "Recommended" : "")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    /// Kagi's account pages and the Session Link that signs private tabs in.
    @ViewBuilder var kagi: some View {
        Section {
            if browser.profile.kagiToken == nil {
                HStack {
                    SecureField("Paste Your Session Link", text: $sessionLink)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onSubmit { save(sessionLink) }
                        .accessibilityLabel("Session Link")
                    PasteButton(payloadType: String.self) { save($0.first ?? "") }
                        .labelStyle(.iconOnly)
                        .buttonBorderShape(.capsule)
                        .accessibilityLabel("Paste Session Link")
                }
                Button("Copy Session Link from Kagi", systemImage: "link") { open(Kagi.account) }
            } else {
                LabeledContent {
                    BrowserControl(title: "Remove Session Link", symbol: "trash", feedback: .silent) { Task { await browser.setKagiSession(nil) } }
                } label: {
                    Label("Session Link Saved", systemImage: "checkmark.seal")
                }
            }
        } header: {
            SettingHelpLabel(title: "Kagi in Private Tabs",
                             explanation: "A Session Link signs private tabs in to your account. Xenon stores it in this device’s keychain. Signing out on Kagi ends the link.")
        } footer: {
            if linkRejected {
                Text("That is not a Kagi Session Link. Copy it from Kagi's account settings.").foregroundStyle(.red)
            }
        }
        Section {
            Button("Sign In to Kagi", systemImage: "person.crop.circle") { open(Kagi.signIn) }
            Button("Kagi Settings", systemImage: "slider.horizontal.3") { open(Kagi.settings) }
        } header: {
            SettingHelpLabel(title: "Kagi Account and Bangs",
                             explanation: "Xenon opens the bangs it knows, such as \(BangShortcut.inText("w")), without asking Kagi. All other bangs go to Kagi, including ones you made there.")
        }
    }

    func save(_ pasted: String) {
        Task { linkRejected = await !browser.setKagiSession(pasted) }
        sessionLink = ""
    }
}

/// Adds a search engine by its address, or changes one the user added.
private struct SearchEngineEditor: View {
    struct Subject: Identifiable {
        let id = UUID()
        var engine: SearchEngine?
    }

    @Environment(BrowserStore.self) private var browser
    @Environment(\.dismiss) private var dismiss
    @Environment(\.browserAnimation) private var motion
    private let original: SearchEngine?
    @State private var name: String
    @State private var search: String
    @State private var suggestions: String
    /// Problems show once saving has found them, not while an address is still being typed.
    @State private var checked = false

    init(subject: Subject) {
        original = subject.engine
        _name = State(initialValue: subject.engine?.displayName ?? "")
        _search = State(initialValue: subject.engine?.searchTemplate ?? "")
        _suggestions = State(initialValue: subject.engine?.suggestionsTemplate ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Name") {
                    TextField("Name", text: $name).submitLabel(.done).onSubmit(save)
                    if checked, !SearchEngine.acceptsName(name) { problem("Enter a name.") }
                }
                Section {
                    address("Search Address", prompt: "https://example.com/search?q=%s", $search)
                    if checked, !SearchEngine.accepts(search) { problem("Enter a web address with %s where the search goes.") }
                } header: {
                    SettingHelpLabel(title: "Search Address",
                                     explanation: "Search for a word on the site, copy the address and put %s in place of the word.")
                }
                Section {
                    address("Suggestion Address", prompt: "Optional", $suggestions)
                    if checked, !SearchEngine.acceptsOptionalSuggestions(suggestions) {
                        problem("Enter an https:// address with %s where the text goes.")
                    }
                } header: {
                    SettingHelpLabel(title: "Suggestion Address",
                                     explanation: "Receives what you type in regular tabs and answers with OpenSearch suggestions. Put %s where the text goes. Leave this empty to send nothing until you press Go.")
                }
            }
            .animation(motion, value: checked)
            .settingsPage(original == nil ? "New Search Engine" : "Edit Search Engine")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    BrowserControl(dismissing: "Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    BrowserControl(title: "Save search engine", symbol: "checkmark", feedback: .actionOwned, action: save)
                }
            }
        }
    }

    private func problem(_ text: String) -> some View { Text(text).foregroundStyle(.red) }

    private func address(_ title: String, prompt: String, _ text: Binding<String>) -> some View {
        TextField(title, text: text, prompt: Text(verbatim: prompt), axis: .vertical)
            // VoiceOver would otherwise name the field by its prompt.
            .accessibilityLabel(title)
            .keyboardType(.URL)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
    }

    private func save() {
        guard let engine = SearchEngine(id: original?.id, name: name, searchTemplate: search, suggestionsTemplate: suggestions) else {
            checked = true
            return
        }
        browser[editing: \.preferences].saveSearchEngine(engine)
        browser.haptics.play(.tap)
        dismiss()
    }
}

struct ImportExportSettings: View {
    @Environment(BrowserStore.self) private var browser
    @State private var importing = false
    @State private var exporting = false
    @State private var document: BookmarksDocument?
    @State private var transfer: Task<Void, Never>?
    @State private var result: String?

    var body: some View {
        Form {
            Section {
                Button(SettingsPage.Control.importBookmarks) { importing = true }
                Button(SettingsPage.Control.exportBookmarks) {
                    transfer = Task {
                        defer { transfer = nil }
                        let snapshot = await browser.library.exportBookmarks()
                        guard !Task.isCancelled else { return }
                        document = BookmarksDocument(data: snapshot.data, count: snapshot.count)
                        exporting = true
                    }
                }.disabled(browser.profile.bookmarks.isEmpty && browser.profile.folders.isEmpty)
            } footer: {
                if let result { Text(result) }
            }
            .disabled(transfer != nil)
            if let transfer {
                BrowserControl(dismissing: "Cancel transfer", symbol: "xmark.circle") { transfer.cancel() }
            }
        }
        .onDisappear { transfer?.cancel() }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.html]) { picked in
            transfer = Task {
                defer { transfer = nil }
                do {
                    let found = try await BookmarkFile.load(picked.get())
                    let added = try await browser.library.importBookmarks(found.pages, folders: found.folders)
                    result = BookmarkFile.importMessage(added: added, total: found.pages.count)
                } catch {
                    if !Task.isCancelled, (error as? CocoaError)?.code != .userCancelled {
                        result = "That file could not be read."
                    }
                }
            }
        }
        .fileExporter(isPresented: $exporting, document: document,
                      contentType: .html, defaultFilename: "Xenon Bookmarks") { saved in
            defer { document = nil }
            switch saved {
            case .success: result = BookmarkFile.exportMessage(count: document?.count ?? 0)
            case .failure(let error):
                if (error as? CocoaError)?.code != .userCancelled { result = "That file could not be saved." }
            }
        }
    }
}

private struct BookmarksDocument: FileDocument {
    static let readableContentTypes = [UTType.html]
    let data: Data
    let count: Int

    init(data: Data, count: Int) {
        self.data = data
        self.count = count
    }

    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
        count = 0
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

struct TabGroupSettings: View {
    @Environment(BrowserStore.self) private var browser
    @State private var edit = GroupEdit()

    var body: some View {
        Form {
            ForEach(browser.tabManager.groups) { group in
                let count = browser.tabManager.tabs(inGroup: group.id).count
                HStack {
                    LabeledContent(group.name, value: count == 1 ? "1 Tab" : "\(count) Tabs")
                    Menu("Group options for \(group.name)", systemImage: "ellipsis") {
                        GroupActions(group: group, edit: $edit)
                    }
                    .labelStyle(.iconOnly)
                    .help("Group options")
                }
            }
            .onMove { [groups = browser.tabManager.groups] indices, destination in
                guard let index = indices.first else { return }
                browser.tabManager.moveGroup(groups[index].id, by: destination - index - (destination > index ? 1 : 0))
            }
            .onDelete { [groups = browser.tabManager.groups] offsets in
                if let index = offsets.first { edit.deleting = groups[index] }
            }
        }
        .modifier(GroupDialogs(edit: $edit))
        .overlay {
            if browser.tabManager.groups.isEmpty {
                ContentUnavailableView {
                    EmptyScene(symbol: "square.on.square.fill")
                    Text("No tab groups")
                } description: {
                    Text("Make one from the menu in the tab overview.")
                }
            }
        }
    }
}

/// Settings and What’s New edit the same duration.
struct BannerDurationPicker: View {
    @AppStorage(NoticeKind.durationKey) private var seconds = NoticeKind.defaultSeconds

    var body: some View {
        Picker(NoticeKind.durationTitle, selection: $seconds) {
            Self.options
        }
        .accessibilityIdentifier(NoticeKind.durationTitle)
        .accessibilityValue("\(seconds) seconds")
    }

    static var options: some View {
        ForEach(NoticeKind.durations, id: \.self) { Text("\($0) seconds").tag($0) }
    }
}

struct NotificationSettings: View {
    var body: some View {
        Form {
            Section {
                BannerDurationPicker()
                    .settingHelp(NoticeKind.durationTitle, picker: true,
                                 "Banners set to Default use this duration. Keep leaves a banner on screen until you dismiss it or its task ends.")
            }
            Section("Browsing") {
                rows(.undoClose, .popUps, .addressRefused, .loadCutShort, .reader, .appLinkFailure, .unexpectedClose)
            }
            Section("Library") {
                rows(.bookmarkSaved, .bookmarkRemoved, .favoriteAdded, .favoriteRemoved,
                     .readingAdded, .readingRemoved, .changesSaved, .visitRemoved)
            }
            Section("Translation") {
                rows(.translating, .translated, .translationFailed)
            }
            Section {
                rows(.downloading, .downloadComplete, .downloadFailed)
            } header: {
                Text("Downloads")
            }
            Section {
                SystemAlertToggle(reports: false)
            } header: {
                Text("System Notifications")
            }
        }
    }

    private func rows(_ kinds: NoticeKind...) -> some View {
        ForEach(kinds) { NotificationRow(kind: $0) }
    }
}

struct NotificationRow: View {
    let kind: NoticeKind
    @AppStorage private var enabled: Bool
    @AppStorage private var seconds: Int
    @Environment(\.dynamicTypeSize) private var typeSize

    init(kind: NoticeKind) {
        self.kind = kind
        _enabled = AppStorage(wrappedValue: true, kind.key)
        _seconds = AppStorage(wrappedValue: kind.initialDuration, kind.durationKey)
    }

    var body: some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading))
                                                  : AnyLayout(HStackLayout())
        layout {
            Text(kind.title).accessibilityHidden(true)
            if !typeSize.isAccessibilitySize { Spacer(minLength: 0) }
            HStack {
                if enabled {
                    Picker("\(kind.title) duration", selection: $seconds) {
                        Text("Default").tag(0)
                        BannerDurationPicker.options
                        Text("Keep").tag(-1)
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .fixedSize()
                }
                Toggle(kind.title, isOn: $enabled)
                    .labelsHidden()
                    .accessibilityIdentifier(kind.title)
            }
        }
    }
}

/// iOS grants one permission to Xenon. Each use still needs its own choice.
struct SystemAlertToggle: View {
    @Environment(\.browserTheme) private var theme
    let reports: Bool
    @AppStorage(ReportNotice.issue.key, store: .standard) private var issue = ReportNotice.issue.defaultEnabled
    @AppStorage(ReportNotice.started.key, store: .standard) private var started = ReportNotice.started.defaultEnabled
    @AppStorage(ReportNotice.closed.key, store: .standard) private var closed = ReportNotice.closed.defaultEnabled
    @AppStorage(ReportNotice.available.key, store: .standard) private var available = ReportNotice.available.defaultEnabled
    @AppStorage(ReportNotice.pushKey, store: .standard) private var push = true
    @State private var restricted = false
    // Banners or sounds switched off for Xenon in iOS Settings.
    @State private var quiet = false
    var showChoices = false
    @AppStorage(NoticeKind.systemDownload.key) private var downloads: Bool?
    // Report subscriptions belong to the device. The rest of the scene uses
    // profile defaults, which can change underneath a presented Settings page.
    @AppStorage(NoticeKind.reportAlertsKey, store: .standard) private var reportAlerts: Bool?
    @AppStorage(NoticeKind.reportAlertsFirstKey, store: .standard) private var reportsFirst = false
    @AppStorage(NoticeKind.reportAlertsKey) private var legacyChoice: Bool?
    @AppStorage(NoticeKind.reportAlertsFirstKey) private var legacyFirst = false
    @Environment(\.scenePhase) private var scene
    @Environment(\.openURL) private var openURL
    @State private var status: UNAuthorizationStatus?
    @State private var requesting = false

    private var enabled: Bool {
        get { reports ? (reportAlerts ?? legacyChoice ?? false) : (downloads ?? !reportsFirst) }
        nonmutating set {
            if reports { reportAlerts = newValue } else { downloads = newValue }
        }
    }

    var body: some View {
        let title = reports ? SettingsPage.Control.reportNotifications : NoticeKind.systemDownload.title
        settingToggle(title, isOn: Binding {
            !restricted && enabled && (status == .authorized || (reports && (status == nil || status == .provisional)))
        } set: { on in
            // Remember the explicit request before the system dialog or app
            // switch. A later return from Settings must not require another tap.
            enabled = on
            if reports { Task { await FeedbackConfiguration.shared.syncPush() } }
            guard on, status != .authorized || restricted else { return }
            if status == .notDetermined {
                requesting = true
                if reports { reportsFirst = true }
                Task {
                    let center = UNUserNotificationCenter.current()
                    _ = try? await center.requestAuthorization(options: [.alert, .sound])
                    await readPermission()
                    requesting = false
                    if reports { await FeedbackConfiguration.shared.syncPush() }
                }
            } else if let url = URL(string: UIApplication.openNotificationSettingsURLString) {
                openURL(url)
            }
        }, reports
            ? "See when an issue is created, work starts, a fix is in an update or a report is closed. Your message and website stay private. Choose updates in Settings → Feedback → Notifications."
            : "Lets iOS notify you about downloads outside Xenon. This needs notification permission and is separate from in-app banners.")
        // iOS owns the choice once it's off there. The row below opens it.
        .disabled(status == nil || requesting || (reports && (status == .denied || restricted)))
        .task(id: scene) {
            guard scene == .active else { return }
            if reports, reportAlerts == nil, let legacyChoice { reportAlerts = legacyChoice }
            if legacyFirst && !reportsFirst { reportsFirst = true }
            await readPermission()
        }
        if reports && (status == .denied || restricted || (quiet && enabled)) {
            Button {
                if let url = URL(string: UIApplication.openNotificationSettingsURLString) { openURL(url) }
            } label: {
                HStack {
                    Label(restricted ? "Notifications are restricted on this device."
                          : status == .denied ? "Notifications are off in iOS." : "Banners or sounds are off for Xenon in iOS.",
                          systemImage: "bell.slash")
                        .font(.subheadline)
                    Spacer(minLength: 8)
                    Image(systemName: "arrow.up.forward").font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
                }
            }
            .foregroundStyle(theme.ink)
            .accessibilityHint("Opens Notification Settings")
        }
        if reports && showChoices {
            Toggle(ReportNotice.issue.title, isOn: $issue)
            Toggle(ReportNotice.started.title, isOn: $started)
            Toggle(ReportNotice.available.title, isOn: $available)
            Toggle(ReportNotice.closed.title, isOn: $closed)
            Toggle("Background Push", isOn: Binding { push && enabled } set: { push = $0 })
                .disabled(FeedbackConfiguration.shared.relay == nil || !enabled || restricted || status != .authorized)
                .settingHelp("Background Push", "Lets updates reach you while Xenon is in the background. A separate service stores this device’s Apple push token to prompt checks, without report details. Turning this off requests removal. Registrations expire after 30 days without renewal. iOS may skip checks. My Reports works without push.")
                .onChange(of: push) { Task { await FeedbackConfiguration.shared.syncPush() } }
            if FeedbackConfiguration.shared.relay == nil {
                Text("Background push is unavailable in this build.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private func readPermission() async {
        let settings = reports ? await FeedbackConfiguration.notificationSettings()
            : await UNUserNotificationCenter.current().notificationSettings()
        status = settings.authorizationStatus
        restricted = reports && status == .authorized && !FeedbackConfiguration.allowsAlerts(settings)
        // Only switches iOS shows. An install that never asked for sound has none to turn on.
        quiet = reports && (status == .provisional ||
            (status == .authorized && (settings.alertSetting == .disabled || settings.soundSetting == .disabled)))
    }
}

func darkPagePicker(_ selection: Binding<DarkPageMode?>, privateTabs: Bool = false) -> some View {
    let title = privateTabs ? SettingsPage.Control.privateDarkPages : SettingsPage.Control.darkPages
    let inherited = "Use Website Settings"
    return Picker(title, selection: selection) {
        if privateTabs { Text(inherited).tag(DarkPageMode?.none) }
        ForEach(DarkPageMode.allCases, id: \.self) { mode in
            Text(mode.title).tag(Optional(mode))
        }
    }
    .accessibilityIdentifier(title)
    .accessibilityValue(selection.wrappedValue?.title ?? inherited)
}

struct WebsiteSettings: View {
    @AppStorage(BrowserTab.popUpBannersKey) private var popUpBanners = true
    @Environment(BrowserStore.self) private var browser
    @Environment(\.browserWindow) private var window
    @AppStorage(BrowserTab.darkPagesKey) private var darkPages = DarkPageMode.off
    private var layouts = LayoutPreferences()
    @AppStorage(BrowserWebView.bounceKey) private var bounces = true

    var body: some View {
        Form {
            Section {
                darkPagePicker(Binding($darkPages))
                    .settingHelp(SettingsPage.Control.darkPages, picker: true,
                                 "Match Appearance darkens bright pages when Xenon is dark. Always On darkens them even when Xenon is light. Off leaves colors to the website. Choices for individual sites take priority.")
            }
            Section {
                ForEach(ToolbarLayout.allCases) {
                    PageZoomPicker(title: $0.title(folds: window.folds), selection: Binding(layouts.zoom($0)))
                }
            } header: {
                Text(SettingsPage.Control.pageZoom)
            }
            Section {
                settingToggle(SettingsPage.Control.scrollBounce, isOn: $bounces,
                    "Lets a page stretch and spring back when you scroll past its top or bottom.")
            }
            Section {
                Toggle(SettingsPage.Control.popUpBanner, isOn: $popUpBanners)
                    .settingHelp(SettingsPage.Control.popUpBanner,
                                 "Turning this off hides the banner. Xenon still blocks pop-ups. Tap the connection icon in the address bar to see them.")
            }
            if !browser.profile.siteSettings.isEmpty {
                Section {
                    ForEach(browser.profile.siteSettings.keys.sorted(), id: \.self) { host in
                        LabeledContent(host, value: browser.profile.siteSettings[host]?.userSummary ?? "")
                    }
                    .onDelete { offsets in
                        offsets.map { browser.profile.siteSettings.keys.sorted()[$0] }.forEach(browser.privacy.forgetSite)
                    }
                } header: {
                    Text(SettingsPage.Control.websites)
                }
            }
        }
    }
}

private extension AVSpeechSynthesisVoice {
    var readingLabel: String {
        let qualityName = quality == .premium ? "Premium" : "Enhanced"
        let region = Locale.current.localizedString(forIdentifier: language) ?? language
        let label = name.localizedCaseInsensitiveContains(qualityName) ? name : "\(name) (\(qualityName))"
        return "\(label) · \(region)"
    }
}

struct FeatureSettings: View {
    @Environment(BrowserStore.self) private var browser
    @AppStorage(BrowserWebView.linkPreviewsKey) private var linkPreviews = true
    @AppStorage(BrowserTab.previewSettingKey) private var tabPreviews = true
    @AppStorage(BrowserRootView.startPageAfterKey) private var startPageAfter = 0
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
            Section {
                settingToggle(SettingsPage.Control.linkPreviews, isOn: $linkPreviews,
                    "Touch and hold a link to preview its destination. Loading the preview can contact the site.")
                Toggle(SettingsPage.Control.tabPreviews, isOn: $tabPreviews)
            }
            Section {
                Picker(SettingsPage.Control.openStartPageAfter, selection: $startPageAfter) {
                    Text("Never").tag(0)
                    ForEach([5, 10, 15, 30], id: \.self) { Text("\($0) Minutes").tag($0) }
                }
                .settingHelp(SettingsPage.Control.openStartPageAfter, picker: true,
                             "When you return after this long away from a website, Xenon opens a new tab. Your previous page stays in its tab.")
            }
            Section {
                Picker(SettingsPage.Control.translatePagesInto, selection: $translateInto) {
                    Text("Device Language").tag("")
                    ForEach(languages, id: \.self) {
                        Text(Locale.current.localizedString(forIdentifier: $0) ?? $0).tag($0)
                    }
                }
            }
            Section {
                Picker("Reading Voice", selection: $readingVoice) {
                    Text("Automatic").tag("")
                    Text("System Voice").tag(AVSpeechSynthesisVoice.systemVoice)
                    ForEach(catalog?.installed ?? [], id: \.identifier) { voice in
                        Text(voice.readingLabel).tag(voice.identifier)
                    }
                    if missingVoice {
                        Text("Unavailable").tag(readingVoice)
                    }
                }
                .accessibilityIdentifier("Reading Voice")
                .accessibilityValue(voiceValue)
                .disabled(awaitsCatalog && !readingVoice.isEmpty)
                .settingHelp("Reading Voice", picker: true,
                             "Automatic picks an installed voice. System Voice uses the iOS default. " + SpokenArticle.voiceInstructions)
                if missingVoice {
                    Text("This voice is no longer installed. Xenon will use Automatic.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if speech.previewing {
                    Button("Stop Preview", systemImage: "stop.fill") { speech.stop(haptics: browser.haptics) }
                } else {
                    Button("Preview Voice", systemImage: "play.fill") {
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
        .onChange(of: tabPreviews) { _, enabled in
            if !enabled { browser.tabManager.tabs.forEach { $0.snapshots.clearPagePreview() } }
        }
        .task {
            let supported = await Self.translationLanguages()
            // A stored choice stays in the list even where the system no longer offers it.
            languages = Set(supported + (translateInto.isEmpty ? [] : [translateInto])).sorted()
        }
    }

    /// Off the main actor, where the system's language list is made.
    nonisolated private static func translationLanguages() async -> [String] {
        await LanguageAvailability().supportedLanguages.map(\.minimalIdentifier)
    }
}
