import FeedbackIntakeClient
import MessageUI
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import XenonCore

/// The toolbar and About start with the same choice. Direct links open the same composer in their known mode.
struct FeedbackModalView: View {
    @Environment(\.bottomSheetRail) private var bottomRail
    @Environment(\.dismiss) private var dismiss
    @Environment(\.browserAnimation) private var motion
    @Environment(BrowserStore.self) private var browser
    @Environment(\.browserTheme) private var theme
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.browserWindow) private var window
    @State private var temporaryReport: XenonFeedbackStore?
    @ScaledMetric private var choiceHeight: CGFloat = 290
    let store: XenonFeedbackStore
    let tab: BrowserTab?
    let initialMode: XenonFeedbackMode?
    var crashReport = false
    var fromPrivate = false
    var stillHappening: FollowedReport?
    let snapshotProvider: (BrowserTab?) -> XenonDiagnosticsSnapshot
    @State private var mode: XenonFeedbackMode?
    @State private var expanding = false
    @State private var transfer: Task<Void, Never>?

    private var title: String {
        (mode ?? initialMode) == .pageProblem ? "Report a Problem" : ToolbarButton.feedback.title
    }

    var body: some View {
        presentation.modifier(BrowserSheet.PrivateLockGuard(tab: tab))
    }

    private var presentation: some View {
        let short = PresentationDetent.height(choiceHeight)
        let selected = window.lowerHalf ?? (mode == nil && initialMode == nil ? short : .large)
        return NavigationStack {
            ZStack(alignment: .top) {
                if let mode {
                    let activeStore = temporaryReport ?? store
                    let page = mode == .pageProblem && !activeStore.reviewingLegacyReport
                        && activeStore.draft.pageContext?.isStartPage != true ? tab : nil
                    FeedbackComposerView(
                        store: activeStore,
                        tab: page,
                        sourceTab: tab,
                        snapshotProvider: { snapshotProvider(page?.isPrivate == true ? nil : page) },
                        onDone: { dismiss() },
                        transfer: $transfer
                    )
                } else if initialMode == nil {
                    topics
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .skySheet(nil, theme: theme)
            .settingsPage(title, usesSheetRail: true, overSky: true)
            .toolbar {
                ToolbarItem(placement: bottomRail ? .bottomBar : .cancellationAction) {
                    BrowserControl(dismissing: "Close") { dismiss() }
                }
                .sheetRail()
                ToolbarItem(placement: .principal) {
                    theme.sheetHeading(title)
                }
            }
        }
        // Keep the starting detent available while the system animates to the larger one.
        .presentationDetents(expanding ? [short, .large, selected] : [selected], selection: .constant(selected))
        .presentationDragIndicator(.hidden)
        // Pushing a category hides the composer, but the same report still owns its transfer.
        .onDisappear { transfer?.cancel(); store.flushEdits() }
        .onAppear {
            if let initialMode, mode == nil { open(initialMode) }
        }
    }

    private var topics: some View {
        Form {
            Section {
                if let tab {
                    let symbol = tab.url == nil ? XenonFeedbackArea.startPageAndLibrary.symbol : ToolbarButton.siteSettings.symbol
                    let description = tab.url == nil ? "Start Page" : tab.isPrivate ? "Private Tab" : tab.displayHost
                    theme.feedbackOption("This Page", haptics: browser.haptics, symbol: symbol, detail: description ?? "Report a page problem") {
                        open(.pageProblem)
                    }
                }
                theme.feedbackOption("Xenon in General", haptics: browser.haptics, symbol: ToolbarButton.feedback.symbol, detail: "Share an idea or report a bug") {
                    open(.general)
                }
            }
        }
        .scrollDisabled(!textSize.isAccessibilitySize)
        .scrollBounceBehavior(.basedOnSize)
    }

    @discardableResult
    private func open(_ choice: XenonFeedbackMode) -> Bool {
        if let stillHappening {
            store.open(stillHappening: stillHappening)
            // An earlier report may have to be finished first.
            mode = store.draft.mode
            return true
        }
        let page = choice == .pageProblem ? tab : nil
        if let page, browser.privacy.isLocked(page) || !browser.tabManager.tabs.contains(where: { $0 === page }) {
            dismiss()
            return false
        }
        // Choosing a topic is the first point at which the saved draft may change.
        if crashReport {
            temporaryReport = XenonFeedbackStore(crashReportSharing: store)
        } else if page == nil && (fromPrivate || tab?.isPrivate == true) {
            temporaryReport = XenonFeedbackStore(privateGeneralSharing: store)
        } else if let page, page.isPrivate {
            temporaryReport = XenonFeedbackStore(privateReportFor: page.url, sharing: store)
        } else {
            let context = page.map { XenonPageContext(url: $0.url, isPrivate: false) }
            store.open(mode: choice, pageContext: context)
        }
        guard initialMode == nil, let motion else {
            mode = choice
            return true
        }
        withAnimation(motion, completionCriteria: .removed) {
            expanding = true
            mode = choice
        } completion: {
            expanding = false
        }
        return true
    }
}

/// Native iOS `Form` feedback composer for both Page Problem and General Feedback modes.
struct FeedbackComposerView: View {
    @Environment(BrowserStore.self) private var browser
    @Environment(\.browserAnimation) private var motion
    @Environment(\.browserTheme) private var theme
    @Environment(\.bottomSheetRail) private var bottomRail
    @Environment(\.dismiss) private var dismiss
    let store: XenonFeedbackStore
    let tab: BrowserTab?
    /// The tab the report was opened over, even when the report isn't about its page.
    let sourceTab: BrowserTab?
    let snapshotProvider: () -> XenonDiagnosticsSnapshot
    var onDone: (() -> Void)?

    @State private var pickedPhotos: [PhotosPickerItem] = []
    @State private var choosingPhotos = false
    @State private var choosingCapture = false
    @Binding var transfer: Task<Void, Never>?
    @State private var showsDiagnostics = false
    @State private var email: XenonFeedbackStore.SupportEmail?
    @State private var preparingEmail = false
    @State private var confirmDiscard = false
    @State private var askingToFollow = false
    @State private var proposal = FeedbackFollowChoice.once
    private struct Review: Equatable { let requestID: UUID, diagnostics: Bool }
    @State private var prepared: (review: Review, snapshot: XenonDiagnosticsSnapshot)?
    /// What this device adds to the report. Sending waits until it can be shown.
    private var review: Review? {
        guard !store.isLocked, draft.sendsVersion else { return nil }
        return Review(requestID: draft.requestId, diagnostics: draft.includeDiagnostics)
    }
    private var reviewedSnapshot: XenonDiagnosticsSnapshot? {
        review != nil && prepared?.review == review ? prepared?.snapshot : nil
    }
    /// The version is the same either way, so its row holds still while the Diagnostics switch prepares a new snapshot.
    private var version: String {
        store.versionPreview(snapshot: prepared?.review.requestID == draft.requestId ? prepared?.snapshot : nil) ?? ""
    }
    @State private var thumbnails: [UUID: UIImage] = [:]
    @State private var opened: OpenScreenshot?

    private var draft: XenonFeedbackDraft { store.draft }
    private var isPageMode: Bool { draft.mode == .pageProblem }
    private var isPrivateTab: Bool { draft.pageContext?.isPrivate == true || tab?.isPrivate == true }
    private var canAttachCurrentPage: Bool {
        store.isEditable && draft.canAttachPage(tabURL: tab?.url, isPrivate: isPrivateTab)
    }

    var body: some View {
        Group {
            if let confirmation = store.confirmation {
                confirmationView(confirmation)
            } else {
                composerForm
            }
        }
        .animation(motion, value: store.confirmation != nil)
        .animation(motion, value: draft.images.map(\.id))
        .animation(motion, value: draft.includeDiagnostics)
        .animation(motion, value: store.error)
        .animation(motion, value: store.mayHaveArrived)
        .toolbar {
            if store.confirmation == nil {
                if store.mayHaveArrived {
                    ToolbarItem(placement: bottomRail ? .bottomBar : .topBarTrailing) {
                        BrowserControl(confirming: "Discard Saved Report") { confirmDiscard = true }
                            .foregroundStyle(.red)
                            .disabled(!store.canDiscard)
                    }
                    .sheetRail()
                }
                ToolbarItem(placement: bottomRail ? .bottomBar : .confirmationAction) {
                    BrowserControl(title: store.isLocked ? "Retry" : "Send with AI triage",
                                   symbol: store.isLocked ? "arrow.clockwise" : "paperplane.fill", feedback: .silent) {
                        if store.offersFollow, let reports = store.reports, reports.loaded, !reports.always {
                            proposal = .once
                            askingToFollow = true
                        } else {
                            send()
                        }
                    }
                    .disabled(transfer != nil || !store.canSend || (review != nil && reviewedSnapshot == nil))
                    .accessibilityIdentifier("feedback.sendButton")
                }
                .sheetRail()
            }
        }
        // A dialog's bubble opens far from its button in the Duo's side rail.
        .alert("Discard this saved report?", isPresented: $confirmDiscard) {
            Button("Discard", role: .destructive) {
                guard store.discardLegacyReport() else { return }
                browser.haptics.play(.discard)
                dismiss()
            }
            Button("Cancel", role: .cancel) {}
        }
        .sheet(isPresented: $askingToFollow) { followSheet }
        .fullScreenCover(item: $opened) { screenshot in
            ScreenshotMarkup(store: store, screenshot: screenshot, sourceTab: sourceTab)
                .browserPalette(theme)
        }
        .sheet(item: $email) { draft in
            Group {
                if MFMailComposeViewController.canSendMail() {
                    SupportMailComposer(email: draft)
                } else {
                    emailFallback(draft)
                }
            }
            .sheetPlacement()
            .sheetDetents()
        }
        .photosPicker(isPresented: $choosingPhotos, selection: $pickedPhotos,
                      maxSelectionCount: max(1, draft.remainingImageSlots), matching: .images,
                      preferredItemEncoding: .current)
        .onChange(of: pickedPhotos) { _, items in
            guard !items.isEmpty else { return }
            importImages(.jpeg, sources: items.prefix(draft.remainingImageSlots).map { item in
                { try await item.loadTransferable(type: Data.self) }
            })
        }
        .task(id: review) {
            guard !store.isLocked else { return }
            guard let review else { return prepared = nil }
            await store.prepareDiagnostics()
            guard !Task.isCancelled, review == self.review else { return }
            prepared = (review, snapshotProvider())
        }
        .task(id: store.offersFollow) {
            if store.offersFollow, store.reports?.loaded == false { await store.reports?.load() }
        }
        .onChange(of: draft.images) { _, images in
            let remaining = Set(images.map(\.id))
            thumbnails = thumbnails.filter { remaining.contains($0.key) }
        }
    }

    private func send() {
        let snapshot = reviewedSnapshot
        Task {
            guard store.confirmation == nil, store.canSend else { return }
            await store.send(snapshot: snapshot)
            if store.confirmation != nil { browser.haptics.play(.tap) }
        }
    }

    // The intake binds the receipt to the initial POST. Ask after Send is
    // tapped, before signing, and keep the proposed choice out of the draft.
    private var followSheet: some View {
        NavigationStack {
            Form {
                Section {
                    settingToggle("Follow Report", isOn: Binding(
                        get: { proposal != .never },
                        set: { proposal = $0 ? .once : .never }
                    ), "Get updates on this report until it’s resolved. Updates are private, even from us.")
                    if proposal != .never {
                        settingToggle("Always Follow", isOn: Binding(
                            get: { proposal == .always },
                            set: { proposal = $0 ? .always : .once }
                        ), "Follow future reports on this device without asking. You can turn off following for one report or change the default in Settings.")
                    }
                } header: {
                    Text("Want to follow this report?")
                        .textCase(nil).font(.title2.bold()).foregroundStyle(theme.ink)
                } footer: {
                    #if XENON_FEATURE_REPORT_SYNC
                    if proposal != .never, let reports = store.reports {
                        Text(reports.syncsFeedback ? "This report will sync with iCloud." : "This report will stay in My Reports on this device.")
                    }
                    #endif
                }
                Section {
                    Button {
                        store.followChoice = proposal
                        askingToFollow = false
                        send()
                    } label: {
                        Label("Send Report", systemImage: "paperplane.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .disabled(!store.canSend || !store.offersFollow)
                }
            }
            .animation(motion, value: proposal)
            .settingsPage("Send Feedback")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    BrowserControl(dismissing: "Cancel") { askingToFollow = false }
                }
            }
        }
        .sheetSurface(theme)
        .sheetDetents([.medium, .large])
        .presentationDragIndicator(.hidden)
    }

    private var composerForm: some View {
        Form {
            if let error = store.error {
                Section {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .font(.subheadline)
                }
            }

            if store.mayHaveArrived {
                Section {
                    if store.isLocked {
                        Text("This report may already have arrived. Discarding removes only this device’s draft. It won’t cancel a delivery or tell you whether it was received.")
                    } else {
                        Text(store.alreadyReceived
                             ? "This report was already received. Keep your copy or discard it."
                             : "Your earlier report may already have arrived. Review this copy before sending. Xenon will reuse its original request ID to prevent a duplicate.")
                    }
                }
            }
            if store.canResumePrivateReport {
                Section {
                    theme.feedbackOption("Resume Saved Private Report", haptics: browser.haptics, symbol: "clock.arrow.circlepath",
                                         detail: "This page’s address won’t be added.") {
                        guard store.canResumePrivateReport else { return false }
                        store.resumePrivateReport()
                        return store.error == nil
                    }
                }
            }
            if FeedbackConfiguration.shared.preview {
                #if XENON_FEATURE_REPORT_SYNC
                Text("Preview only. Reports aren’t sent to support.").foregroundStyle(.secondary)
                #else
                Text("Preview only. Reports stay on this device.").foregroundStyle(.secondary)
                #endif
            }
            messageSection
            if isPageMode { pageSection }
            detailsSection
            if store.offersFollow, let reports = store.reports {
                if reports.always {
                    Section {
                        settingToggle("Follow This Report", isOn: Binding(
                            get: { store.followChoice == .always },
                            set: { store.followChoice = $0 ? .always : .skip }
                        ), "Turn this off to send without following this report. Always Follow stays on for future reports.")
                        .disabled(!store.isEditable)
                    }
                } else if !reports.loaded && reports.unavailable {
                    Text("Following is unavailable. You can still send without following.")
                }
            }

            diagnosticsSection
            if !store.isAvailable {
                Section {
                    if let fallbackURL = store.githubFallbackURL(
                        diagnostics: store.diagnosticsPreview(snapshot: reviewedSnapshot)
                    ) {
                        Link(destination: fallbackURL) {
                            Label("Open on GitHub Issues", systemImage: "arrow.up.right.square")
                        }
                    }
                } footer: {
                    Text("Direct in-app delivery is not configured in this build yet; opening on GitHub pre-fills your report using your chosen site-sharing setting.")
                }
            }
        }
        .scrollDismissesKeyboard(.interactively)
    }

    @ViewBuilder
    private var pageSection: some View {
        Section {
            if draft.pageContext?.isStartPage == true {
                Label("Start Page", systemImage: XenonFeedbackArea.startPageAndLibrary.symbol)
            } else if isPrivateTab {
                if let url = store.privatePageURL, store.isAvailable {
                    Toggle(isOn: Binding(get: { store.includePrivateURL }, set: { store.includePrivateURL = $0 })) {
                        Label("Include Page URL", systemImage: "hand.raised.fill")
                    }
                    .disabled(!store.isEditable)
                    if store.includePrivateURL {
                        Text(url.absoluteString)
                            .font(.footnote).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    Label("Private Tab", systemImage: "hand.raised.fill")
                }
            } else if let context = draft.pageContext, let host = context.host {
                HStack(spacing: 12) {
                    IconTile(
                        url: tab?.faviconURL ?? IconTile.siteIcon(host: host),
                        site: host,
                        initial: String(host.prefix(1)).uppercased(),
                        size: 32
                    )
                    VStack(alignment: .leading, spacing: 2) {
                        Text(context.sharedSiteValue(for: draft.siteSharing) ?? "Site omitted")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(draft.siteSharing == .omit ? .secondary : .primary)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(draft.siteSharing == .fullURL ? "Full address will be shared"
                             : draft.siteSharing == .domainOnly ? "Only the domain will be shared"
                             : "No website address will be shared")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Picker("Share Site", selection: Binding(
                    get: { draft.siteSharing },
                    set: { mode in store.edit { $0.siteSharing = mode } }
                )) {
                    ForEach(XenonSiteSharingMode.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .disabled(!store.isEditable)
            }
        } footer: {
            if isPrivateTab && draft.pageContext?.isStartPage != true {
                Text("Xenon never captures a screenshot of a private tab.")
            }
        }
    }

    private var messageSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 10) {
                FeedbackMessageField(prompt: isPageMode ? "What happened on this page?" : "What’s on your mind?",
                                     text: Binding(get: { draft.notes }, set: { value in store.edit { $0.notes = value } }),
                                     takesImages: store.isEditable && transfer == nil, attach: attachPasted)
                    .disabled(!store.isEditable)
                    .accessibilityIdentifier("feedback.message")
                if !draft.images.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 12) {
                            ForEach(draft.images) { image in attachedThumbnailTile(image) }
                        }
                    }
                }
                if draft.hasVisibleAreaImage {
                    Text("This page scrolls inside a panel, so only the visible area was captured.")
                        .font(.footnote)
                        .foregroundStyle(theme.detailInk)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let imageError = store.imageError {
                    Text(imageError).font(.footnote).foregroundStyle(.red)
                }
                Divider()
                attachments
            }
            .padding(.top, 6)
        } footer: {
            if let validation = store.validationError {
                Text(validation).foregroundStyle(.red)
            } else if !draft.images.isEmpty {
                Text("Xenon removes location and camera details from photos before sending.")
            }
        }
    }

    private var attachments: some View {
        HStack(spacing: 4) {
            if transfer != nil {
                ProgressView().frame(width: 44, height: 44).accessibilityLabel("Attaching screenshots")
                BrowserControl(dismissing: "Cancel attachment", symbol: "xmark.circle", action: cancelTransfer)
            } else if store.isEditable && draft.remainingImageSlots > 0 {
                BrowserControl(title: "Choose Photo", symbol: "photo.badge.plus", feedback: .silent) {
                    choosingPhotos = true
                }
                if canAttachCurrentPage {
                    BrowserControl(title: "Attach Current Page Screenshot", symbol: "camera.viewfinder", feedback: .silent) {
                        choosingCapture = true
                    }
                    .confirmationDialog("Attach Screenshot", isPresented: $choosingCapture, titleVisibility: .visible) {
                        Button("Current View") { attachCurrentPage(wholePage: false) }
                        Button("Whole Page") { attachCurrentPage(wholePage: true) }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("Whole Page includes content above and below what you can see.")
                    }
                }
            }
            Spacer()
            Text("Screenshots \(draft.images.count)/\(XenonFeedbackDraft.maxImages)")
                .font(.footnote.monospacedDigit())
                .foregroundStyle(theme.detailInk)
        }
        .foregroundStyle(theme.tint)
        .animation(motion, value: transfer != nil)
    }

    private var detailsSection: some View {
        Section {
            if !isPageMode {
                Picker("Feedback Type", selection: Binding(
                    get: { draft.kind },
                    set: { kind in store.edit { $0.kind = kind } }
                )) {
                    ForEach(FeedbackKind.allCases) { kind in Text(kind.label).tag(kind) }
                }
            }
            NavigationLink {
                categories
            } label: {
                LabeledContent(isPageMode ? "What went wrong?" : "Area") {
                    Text(draft.selectionSummary)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
        }
        .disabled(!store.isEditable)
    }

    private func attachCurrentPage(wholePage: Bool) {
        // A tab card may predate the page's first paint. Capture only on request,
        // and only if the tab still shows the page this draft was opened for.
        var visibleAreaOnly = false
        importImages(.png, wholePage: wholePage, visibleAreaOnly: { visibleAreaOnly }, sources: [{
            guard let tab, tab.url == draft.pageContext?.url else { return nil }
            guard wholePage else { return await tab.snapshots.captureFeedbackSnapshot() }
            let capture = await tab.captureWholePageForFeedback()
            visibleAreaOnly = capture?.visibleAreaOnly == true
            return capture?.png
        }])
    }

    private func attachPasted(_ images: [NSItemProvider]) {
        // Read one image past the free places, so the importer reports the limit without loading the rest.
        importImages(.jpeg, sources: images.prefix(draft.remainingImageSlots + 1).map { image in
            {
                try await withCheckedThrowingContinuation { loaded in
                    _ = image.loadDataRepresentation(for: .image) { data, error in
                        loaded.resume(with: error.map(Result.failure) ?? .success(data))
                    }
                }
            }
        })
    }

    private func importImages(_ format: FeedbackImageFormat, wholePage: Bool = false,
                              visibleAreaOnly: @escaping @MainActor () -> Bool = { false },
                              sources: [@MainActor () async throws -> Data?]) {
        guard transfer == nil else { return }
        let attach = store.imageImporter(format: format, wholePage: wholePage, visibleAreaOnly: visibleAreaOnly)
        transfer = Task {
            defer {
                if !Task.isCancelled {
                    pickedPhotos = []
                    transfer = nil
                }
            }
            for source in sources {
                guard !Task.isCancelled else { return }
                await attach(try? await source())
            }
        }
    }

    private func cancelTransfer() {
        transfer?.cancel()
        transfer = nil
        pickedPhotos = []
    }

    private func attachedThumbnailTile(_ image: PreparedFeedbackImage) -> some View {
        ZStack(alignment: .topTrailing) {
            Button {
                opened = OpenScreenshot(image)
            } label: {
                if let uiImage = thumbnails[image.id] {
                    Image(uiImage: uiImage)
                        .resizable()
                        .scaledToFit()
                } else {
                    Color.secondary.opacity(0.2)
                        .overlay(Image(systemName: "photo").foregroundStyle(.secondary))
                }
            }
            .buttonStyle(BrowserIconButtonStyle(size: CGSize(width: 80, height: 80)))
            .background(theme.mist)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .accessibilityLabel("View screenshot")
            .help("View screenshot")

            if store.isEditable {
                BrowserControl(title: "Remove screenshot", symbol: "xmark.circle.fill", symbolSize: 20) {
                    store.removeImage(image.id)
                }
                .symbolRenderingMode(.palette)
                .foregroundStyle(.white, .black.opacity(0.75))
                .offset(x: 12, y: -12)
            }
        }
        .task(id: image.id) {
            // Each ForEach child owns its read, so changing a sibling never restarts it.
            guard thumbnails[image.id] == nil, let data = await store.imageData(for: image),
                  !Task.isCancelled else { return }
            let thumbnail = await Task.detached(priority: .userInitiated) {
                UIImage(data: data)?.preparingThumbnail(of: CGSize(width: 160, height: 160))
            }.value
            guard !Task.isCancelled, draft.images.contains(image) else { return }
            thumbnails[image.id] = thumbnail
        }
        .padding([.top, .trailing], 12)
    }

    private var diagnosticsSection: some View {
        Section {
            if draft.isStillHappening, draft.usesAITriage, store.isAvailable {
                LabeledContent("Xenon Version", value: version)
                    .accessibilityIdentifier("feedback.version")
            }
            Toggle("Include Browser Diagnostics", isOn: Binding(
                get: { draft.includeDiagnostics },
                set: { on in store.edit { $0.includeDiagnostics = on } }
            ))
            .disabled(!store.isEditable)

            if draft.includeDiagnostics {
                DisclosureGroup("Preview Diagnostics", isExpanded: $showsDiagnostics) {
                    let preview = store.diagnosticsPreview(snapshot: reviewedSnapshot) ?? ""
                    Text(preview)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            if store.isAvailable && !store.alreadyReceived {
                Toggle("AI triage", isOn: Binding(
                    get: { draft.usesAITriage },
                    set: { on in store.edit { $0.usesAITriage = on } }
                ))
                .disabled(!store.isEditable)
                if !draft.usesAITriage {
                    Button("Email Support") {
                        preparingEmail = true
                        Task {
                            email = await store.supportEmail(snapshot: reviewedSnapshot)
                            preparingEmail = false
                            if email != nil { browser.haptics.play(.tap) }
                        }
                    }
                    .disabled(preparingEmail || (draft.includeDiagnostics && reviewedSnapshot == nil))
                }
            }
        } footer: {
            if store.isAvailable && !store.alreadyReceived {
                if draft.usesAITriage {
                    Text("Sending lets third-party AI sort your message and any shared address or diagnostic text. It sees only descriptions of attachments.")
                } else {
                    Text("For feedback without AI triage, use email instead.")
                }
            }
        }
    }

    // Other mail apps can accept a mailto draft but cannot receive files through that URL.
    private func emailFallback(_ draft: XenonFeedbackStore.SupportEmail) -> some View {
        NavigationStack {
            Form {
                Section {
                    Text(XenonFeedbackStore.SupportEmail.recipient).textSelection(.enabled)
                    Text(draft.subject).fontWeight(.semibold)
                    if !draft.body.isEmpty { Text(draft.body).textSelection(.enabled) }
                } footer: {
                    if draft.diagnostics != nil {
                        Text("Open Email App fills in your message. Share Diagnostics sends the file to an app you choose. Set up Apple Mail to attach it automatically.")
                    }
                }
                Section {
                    if let url = draft.fallbackURL {
                        Link(destination: url) { Label("Open Email App", systemImage: "envelope") }
                    }
                    if let data = draft.diagnostics {
                        ShareLink(item: data, subject: Text(draft.subject), message: Text(draft.body),
                                  preview: SharePreview(XenonFeedbackStore.SupportEmail.filename)) {
                            Label("Share Diagnostics", systemImage: "square.and.arrow.up")
                        }
                    }
                }
            }
            .settingsPage("Email Support", usesSheetRail: true)
            .toolbar {
                ToolbarItem(placement: bottomRail ? .bottomBar : .cancellationAction) {
                    BrowserControl(dismissing: "Close") { email = nil }
                }
                .sheetRail()
            }
        }
    }

    private func confirmationView(_ confirmation: FeedbackConfirmation) -> some View {
        ContentUnavailableView {
            Label("Feedback Sent", systemImage: "checkmark.circle.fill")
                .foregroundStyle(theme.success)
        } description: {
            VStack(spacing: 8) {
                Text("Reference \(confirmation.reference)")
                    .font(.headline.monospaced())
                    .textSelection(.enabled)
                if store.requestedFollow {
                    if store.receiptUnavailable {
                        Text("Reopen feedback and retry to finish saving your receipt.")
                    } else if store.followingConfirmation, let reports = store.reports {
                        #if XENON_FEATURE_REPORT_SYNC
                        Text(reports.followLocation)
                        #else
                        Text("Following on this device.")
                        #endif
                        NavigationLink(SettingsPage.Control.myReports) { MyReportsView(reports: reports) }
                        SystemAlertToggle(reports: true)
                            .frame(maxWidth: 320)
                            .padding(.top, 8)
                    } else {
                        Text(confirmation.follow == .accepted ? "No longer following on this device." : "Sent without following. Updates aren’t available for this report.")
                    }
                }
                if confirmation.droppedAttachments > 0 {
                    let count = confirmation.droppedAttachments
                    Text("Your report was received, though \(count) \(count == 1 ? "image" : "images") could not be attached.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        } actions: {
            Button("Done") {
                // Opening feedback resets the store. Clearing it here would show an empty form in the closing sheet.
                if let onDone {
                    onDone()
                } else {
                    dismiss()
                }
            }
            .buttonStyle(.borderedProminent)
        }
    }

    private var categories: some View {
        Form {
            if isPageMode {
                ForEach(XenonPageProblem.allCases) { problem in
                    theme.feedbackOption(problem.label, haptics: browser.haptics, symbol: problem.symbol, selected: draft.picks(problem), motion: motion) {
                        store.edit { $0.toggle(problem) }
                    }
                }
            } else {
                ForEach(XenonFeedbackArea.allCases) { area in
                    theme.feedbackOption(area.label, haptics: browser.haptics, symbol: area.symbol, selected: draft.picks(area), motion: motion) {
                        store.edit { $0.toggle(area) }
                    }
                }
            }
        }
        .settingsPage(isPageMode ? "What went wrong?" : "Area", usesSheetRail: true)
    }
}

private extension XenonTheme {
    @MainActor func feedbackOption(_ title: String, haptics: BrowserHaptics, symbol: String, detail: String? = nil,
                                   selected: Bool? = nil, motion: Animation? = nil, action: @escaping () -> Bool) -> some View {
        Button {
            if action() { haptics.play(.tap) }
        } label: {
            HStack {
                Label {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(title).foregroundStyle(ink).fontWeight(detail == nil ? .regular : .semibold)
                        if let detail {
                            Text(detail).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                        }
                    }
                } icon: {
                    XenonTheme.glyph(symbol, color: detail == nil ? secondary : primary, styled: true)
                }
                Spacer()
                if detail != nil {
                    DisclosureChevron()
                }
                if selected == true {
                    Image(systemName: "checkmark").foregroundStyle(.tint).fontWeight(.semibold)
                        .transition(.scale.combined(with: .opacity))
                }
            }
            .padding(.vertical, detail == nil ? 0 : 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .animation(motion, value: selected)
        .accessibilityLabel(title)
        .accessibilityValue(detail ?? "")
        .accessibilityAddTraits(selected == true ? .isSelected : [])
    }
}

/// SwiftUI's text field can't take a pasted image before iOS 27. A text view decides what Paste does.
private struct FeedbackMessageField: UIViewRepresentable {
    @Environment(\.browserTheme) private var theme
    let prompt: String
    @Binding var text: String
    let takesImages: Bool
    let attach: ([NSItemProvider]) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    func makeUIView(context: Context) -> MessageView {
        let view = MessageView()
        view.delegate = context.coordinator
        view.backgroundColor = .clear
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.placeholder.font = view.font
        view.placeholder.adjustsFontForContentSizeCategory = true
        view.placeholder.textColor = .placeholderText
        view.placeholder.numberOfLines = 0
        // The text view already speaks the prompt as its label.
        view.placeholder.isAccessibilityElement = false
        view.addSubview(view.placeholder)
        return view
    }

    func updateUIView(_ view: MessageView, context: Context) {
        context.coordinator.text = $text
        // Setting equal text would drop the selection and an unfinished input-method composition.
        if view.text != text { view.text = text }
        view.placeholder.text = prompt
        view.placeholder.isHidden = !text.isEmpty
        view.accessibilityLabel = prompt
        view.isEditable = context.environment.isEnabled
        view.isSelectable = context.environment.isEnabled
        view.textColor = context.environment.isEnabled ? .label : .secondaryLabel
        view.tintColor = UIColor(theme.tint)
        view.takesImages = takesImages
        view.attach = attach
    }

    /// Grow from five lines to twelve, then scroll inside the field.
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: MessageView, context: Context) -> CGSize? {
        guard let width = proposal.width, width > 0, width.isFinite, let font = uiView.font else { return nil }
        let line = font.lineHeight + font.leading
        let fitted = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        return CGSize(width: width, height: min(max(fitted, line * 5), line * 12).rounded(.up))
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var text: Binding<String>

        init(text: Binding<String>) { self.text = text }

        func textViewDidChange(_ view: UITextView) {
            text.wrappedValue = view.text
            view.invalidateIntrinsicContentSize()
        }
    }

    final class MessageView: UITextView {
        let placeholder = UILabel()
        var takesImages = false
        var attach: (([NSItemProvider]) -> Void)?

        override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
            if action == #selector(paste(_:)), takesImages, UIPasteboard.general.hasImages { return true }
            return super.canPerformAction(action, withSender: sender)
        }

        override func paste(_ sender: Any?) {
            let clipboard = UIPasteboard.general
            guard takesImages, clipboard.hasImages else { return super.paste(sender) }
            // Some apps copy words together with a picture of them. Keep both.
            if clipboard.hasStrings { super.paste(sender) }
            attach?(clipboard.itemProviders.filter { $0.hasItemConformingToTypeIdentifier(UTType.image.identifier) })
            // An image leaves the text alone, so the keyboard would keep suggesting the paste.
            inputDelegate?.textWillChange(self)
            inputDelegate?.textDidChange(self)
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            let height = placeholder.sizeThatFits(CGSize(width: bounds.width, height: .greatestFiniteMagnitude)).height
            placeholder.frame = CGRect(x: 0, y: 0, width: bounds.width, height: height)
        }
    }
}

/// MessageUI owns editing and sending. The attachments must be in place before presentation.
private struct SupportMailComposer: UIViewControllerRepresentable {
    let email: XenonFeedbackStore.SupportEmail

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIViewController(context: Context) -> MFMailComposeViewController {
        let controller = MFMailComposeViewController()
        controller.mailComposeDelegate = context.coordinator
        controller.setToRecipients([XenonFeedbackStore.SupportEmail.recipient])
        controller.setSubject(email.subject)
        controller.setMessageBody(email.body, isHTML: false)
        if let data = email.diagnostics {
            controller.addAttachmentData(data, mimeType: "text/plain", fileName: XenonFeedbackStore.SupportEmail.filename)
        }
        return controller
    }

    func updateUIViewController(_ controller: MFMailComposeViewController, context: Context) {}

    final class Coordinator: NSObject, MFMailComposeViewControllerDelegate {
        func mailComposeController(_ controller: MFMailComposeViewController, didFinishWith result: MFMailComposeResult,
                                   error: Error?) {
            Task { @MainActor in controller.dismiss(animated: true) }
        }
    }
}
