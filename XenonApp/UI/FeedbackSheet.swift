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
    @EnvironmentObject private var browser: BrowserStore
    @Environment(\.browserTheme) private var theme
    @Environment(\.dynamicTypeSize) private var textSize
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
        // A different window can enable the private lock without this scene backgrounding.
        // Remove the entire report, including any pushed page, before dismissing its container.
        if let tab, browser.isLocked(tab) {
            theme.canvas.ignoresSafeArea().onAppear { dismiss() }
        } else {
            presentation
        }
    }

    private var presentation: some View {
        let short = PresentationDetent.height(choiceHeight)
        let selected: PresentationDetent = mode == nil && initialMode == nil ? short : .large
        return NavigationStack {
            ZStack(alignment: .top) {
                if let mode {
                    let activeStore = temporaryReport ?? store
                    let page = mode == .pageProblem && !activeStore.reviewingLegacyReport
                        && activeStore.draft.pageContext?.isStartPage != true ? tab : nil
                    FeedbackComposerView(
                        store: activeStore,
                        tab: page,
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
        .presentationDetents(expanding ? [short, .large] : [selected], selection: .constant(selected))
        .presentationDragIndicator(.hidden)
        // Pushing a category hides the composer, but the same report still owns its transfer.
        .onDisappear { transfer?.cancel() }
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
                    theme.feedbackOption("This Page", symbol: symbol, detail: description ?? "Report a page problem") {
                        open(.pageProblem)
                    }
                }
                theme.feedbackOption("Xenon in General", symbol: ToolbarButton.feedback.symbol, detail: "Share an idea or report a bug") {
                    open(.general)
                }
            }
        }
        .scrollDisabled(!textSize.isAccessibilitySize)
        .scrollBounceBehavior(.basedOnSize)
    }

    private func open(_ choice: XenonFeedbackMode) {
        if let stillHappening {
            store.open(stillHappening: stillHappening)
            // An earlier report may have to be finished first.
            mode = store.draft.mode
            return
        }
        let page = choice == .pageProblem ? tab : nil
        if let page, browser.isLocked(page) || !browser.tabs.contains(where: { $0 === page }) {
            dismiss()
            return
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
            return
        }
        withAnimation(motion, completionCriteria: .removed) {
            expanding = true
            mode = choice
        } completion: {
            expanding = false
        }
    }
}

/// Native iOS `Form` feedback composer for both Page Problem and General Feedback modes.
struct FeedbackComposerView: View {
    @EnvironmentObject private var browser: BrowserStore
    @Environment(\.browserAnimation) private var motion
    @Environment(\.browserTheme) private var theme
    @Environment(\.bottomSheetRail) private var bottomRail
    @Environment(\.dismiss) private var dismiss
    let store: XenonFeedbackStore
    let tab: BrowserTab?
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
    @State private var preview: PreparedFeedbackImage?

    private var draft: XenonFeedbackDraft { store.draft }
    private var isPageMode: Bool { draft.mode == .pageProblem }
    private var isPrivateTab: Bool { draft.pageContext?.isPrivate == true || tab?.isPrivate == true }
    private var remainingImageSlots: Int { max(0, XenonFeedbackDraft.maxImages - draft.images.count) }
    private var pageShotAttached: Bool {
        draft.images.contains { $0.contentType == FeedbackImageFormat.png.rawValue }
    }
    private var canAttachCurrentPage: Bool {
        isPageMode && !isPrivateTab && tab?.url != nil && tab?.url == draft.pageContext?.url
            && !pageShotAttached && store.isEditable && remainingImageSlots > 0
    }

    private var selectedProblemsSummary: String {
        draft.problems.isEmpty ? "Choose" : draft.problems.map(\.label).joined(separator: ", ")
    }

    private var selectedAreasSummary: String {
        draft.areas.isEmpty ? "Optional" : draft.areas.map(\.label).joined(separator: ", ")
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
        .toolbar {
            if store.confirmation == nil {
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
        .sheet(isPresented: $askingToFollow) { followSheet }
        .fullScreenCover(item: $preview) { attachment in
            FeedbackAttachmentPreview(store: store, attachment: attachment)
                .browserPalette(theme)
        }
        .sheet(item: $email) { draft in
            if MFMailComposeViewController.canSendMail() {
                SupportMailComposer(email: draft)
            } else {
                emailFallback(draft)
            }
        }
        .photosPicker(isPresented: $choosingPhotos, selection: $pickedPhotos,
                      maxSelectionCount: max(1, remainingImageSlots), matching: .images,
                      preferredItemEncoding: .current)
        .onChange(of: pickedPhotos) { _, items in
            guard !items.isEmpty else { return }
            importImages(.jpeg, sources: items.prefix(remainingImageSlots).map { item in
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
        .task(id: draft.images) {
            var loaded: [UUID: UIImage] = [:]
            for image in draft.images {
                guard let data = await store.imageData(for: image) else { continue }
                loaded[image.id] = await Task.detached(priority: .userInitiated) {
                    UIImage(data: data)?.preparingThumbnail(of: CGSize(width: 160, height: 160))
                }.value
            }
            if !Task.isCancelled { thumbnails = loaded }
        }
    }

    private func send() {
        let snapshot = reviewedSnapshot
        Task {
            await store.send(snapshot: snapshot)
            if store.followingConfirmation { browser.haptics.play(.tap) }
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
        .presentationDetents([.medium, .large])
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

            if (store.reviewingLegacyReport && store.isEditable) || store.canDiscardFollowRetry {
                Section {
                    if store.canDiscardFollowRetry {
                        Text("This report may already have arrived. Discarding removes only this device’s draft. It won’t cancel a delivery or tell you whether it was received.")
                    } else {
                        Text(store.alreadyReceived
                             ? "This report was already received. Keep your copy or discard it."
                             : "Your earlier report may already have arrived. Review this copy before sending. Xenon will reuse its original request ID to prevent a duplicate.")
                    }
                    BrowserControl(confirming: "Discard Saved Report") { confirmDiscard = true }
                        .confirmationDialog("Discard this saved report?", isPresented: $confirmDiscard, titleVisibility: .visible) {
                            Button("Discard Report", role: .destructive) {
                                guard store.discardLegacyReport() else { return }
                                browser.haptics.play(.discard)
                                dismiss()
                            }
                        }
                }
            }
            if store.canResumePrivateReport {
                Section {
                    theme.feedbackOption("Resume Saved Private Report", symbol: "clock.arrow.circlepath",
                                         detail: "This page’s address won’t be added.") {
                        store.resumePrivateReport()
                    }
                }
            }
            if FeedbackConfiguration.shared.preview {
                Text("Preview only. Reports stay on this device.").foregroundStyle(.secondary)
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
                        .foregroundStyle(theme.ink.opacity(0.7))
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
            } else if store.isEditable && remainingImageSlots > 0 {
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
                .foregroundStyle(theme.ink.opacity(0.7))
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
                    Text(isPageMode ? selectedProblemsSummary : selectedAreasSummary)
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
        importImages(.png, visibleAreaOnly: { visibleAreaOnly }, sources: [{
            guard let tab, tab.url == draft.pageContext?.url else { return nil }
            guard wholePage else { return await tab.captureFeedbackSnapshot() }
            let capture = await tab.captureWholePageForFeedback()
            visibleAreaOnly = capture?.visibleAreaOnly == true
            return capture?.png
        }])
    }

    private func attachPasted(_ images: [NSItemProvider]) {
        // Read one image past the free places, so the importer reports the limit without loading the rest.
        importImages(.jpeg, sources: images.prefix(remainingImageSlots + 1).map { image in
            {
                try await withCheckedThrowingContinuation { loaded in
                    _ = image.loadDataRepresentation(for: .image) { data, error in
                        loaded.resume(with: error.map(Result.failure) ?? .success(data))
                    }
                }
            }
        })
    }

    private func importImages(_ format: FeedbackImageFormat, visibleAreaOnly: @escaping @MainActor () -> Bool = { false },
                              sources: [@MainActor () async throws -> Data?]) {
        guard transfer == nil else { return }
        let attach = store.imageImporter(format: format, visibleAreaOnly: visibleAreaOnly)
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
                preview = image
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
                Button {
                    store.removeImage(image.id)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, .black.opacity(0.75))
                        .font(.title3)
                }
                .buttonStyle(BrowserIconButtonStyle(symbolSize: 21))
                .accessibilityLabel("Remove screenshot")
                .help("Remove screenshot")
                .offset(x: 12, y: -12)
            }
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
                            browser.haptics.play(.tap)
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
                .foregroundStyle(.green)
        } description: {
            VStack(spacing: 8) {
                Text("Reference \(confirmation.reference)")
                    .font(.headline.monospaced())
                    .textSelection(.enabled)
                if store.requestedFollow {
                    if store.receiptUnavailable {
                        Text("Reopen feedback and retry to finish saving your receipt.")
                    } else if store.followingConfirmation, let reports = store.reports {
                        Text("Following on this device.")
                        NavigationLink("My Reports") { MyReportsView(reports: reports) }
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
                    theme.feedbackOption(problem.label, symbol: problem.symbol, selected: draft.picks(problem), motion: motion) {
                        store.edit { $0.toggle(problem) }
                    }
                }
            } else {
                ForEach(XenonFeedbackArea.allCases) { area in
                    theme.feedbackOption(area.label, symbol: area.symbol, selected: draft.picks(area), motion: motion) {
                        store.edit { $0.toggle(area) }
                    }
                }
            }
        }
        .settingsPage(isPageMode ? "What went wrong?" : "Area", usesSheetRail: true)
    }
}

private extension XenonTheme {
    @MainActor func feedbackOption(_ title: String, symbol: String, detail: String? = nil, selected: Bool? = nil,
                                   motion: Animation? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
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
                    Image(systemName: "chevron.forward").font(.footnote.bold()).foregroundStyle(.tertiary)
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

/// Show the prepared bytes that will be sent. Private drafts never need a file for Quick Look.
private struct FeedbackAttachmentPreview: View {
    @EnvironmentObject private var browser: BrowserStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.browserTheme) private var theme
    @Environment(\.browserAnimation) private var motion
    let store: XenonFeedbackStore
    let attachment: PreparedFeedbackImage
    @State private var image: UIImage?
    @State private var unavailable = false
    @State private var controlsVisible = true
    @State private var editing = false
    @State private var box = false
    @State private var marks: [AttachmentMark] = []
    @State private var saveTask: Task<Void, Never>?
    @State private var saveFailed = false

    var body: some View {
        Group {
            if let image {
                ZoomableAttachment(image: image, editing: editing, box: box, marks: $marks) {
                    if !editing { controlsVisible = false }
                }
                .contentShape(Rectangle())
                .onTapGesture { controlsVisible.toggle() }
                .accessibilityAction(.escape, leave)
                .disabled(saveTask != nil)
            } else if unavailable {
                ContentUnavailableView("Screenshot Unavailable", systemImage: "photo")
            } else {
                ProgressView("Loading screenshot")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { theme.canvas.ignoresSafeArea() }
        // Live Activities can occupy either top corner in a tiled window.
        // Overlay one bottom bar so hiding it never changes zoom or pan.
        .overlay(alignment: .bottom) {
            if controlsVisible {
                HStack(spacing: 4) {
                    BrowserControl(dismissing: editing ? "Cancel markup" : "Close preview", action: leave)
                    if let image, store.isEditable {
                        Divider().frame(height: 22)
                        if editing {
                            BrowserControl(title: "Draw Freehand", symbol: "pencil.tip") { box = false }
                                .foregroundStyle(box ? theme.ink : theme.tint)
                                .accessibilityAddTraits(box ? [] : .isSelected)
                            BrowserControl(title: "Draw Box", symbol: "rectangle") { box = true }
                                .foregroundStyle(box ? theme.tint : theme.ink)
                                .accessibilityAddTraits(box ? .isSelected : [])
                            BrowserControl(title: "Undo mark", symbol: "arrow.uturn.backward") {
                                if !marks.isEmpty { marks.removeLast() }
                            }
                            .disabled(marks.isEmpty)
                            Divider().frame(height: 22)
                            BrowserControl(title: "Save markup", symbol: "checkmark", feedback: .actionOwned) { save(image) }
                                .disabled(marks.isEmpty)
                        } else {
                            BrowserControl(title: PageMenuItem.markup.title, symbol: PageMenuItem.markup.symbol) {
                                editing = true
                            }
                        }
                    }
                }
                .padding(.horizontal, 6)
                .floatingBrowserControl(collectsSnow: false)
                .padding(12)
                .disabled(saveTask != nil)
                .transition(.opacity)
            }
        }
        .foregroundStyle(theme.ink)
        .overlay { if saveTask != nil { ProgressView("Saving markup") } }
        .alert("Couldn’t save markup", isPresented: $saveFailed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Your original attachment is unchanged.")
        }
        .onDisappear { saveTask?.cancel() }
        .animation(motion, value: controlsVisible)
        .animation(motion, value: editing)
        .statusClusterInCorner()
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .task {
            let data = await store.imageData(for: attachment)
            let decoded = await Task.detached(priority: .userInitiated) {
                data.flatMap { UIImage(data: $0)?.preparingForDisplay() }
            }.value
            guard !Task.isCancelled else { return }
            guard store.draft.images.contains(attachment) else { return dismiss() }
            image = decoded
            unavailable = decoded == nil
        }
    }

    private func leave() {
        guard saveTask == nil else { return }
        if editing {
            marks.removeAll()
            editing = false
            controlsVisible = true
        } else {
            dismiss()
        }
    }

    private func save(_ image: UIImage) {
        guard !marks.isEmpty, saveTask == nil else { return }
        saveTask = Task { [marks] in
            defer { saveTask = nil }
            let data = await Task.detached(priority: .userInitiated) {
                let format = UIGraphicsImageRendererFormat()
                format.scale = 1
                return UIGraphicsImageRenderer(size: image.size, format: format).pngData { context in
                    image.draw(at: .zero)
                    for mark in marks { mark.draw(in: context.cgContext) }
                }
            }.value
            guard !Task.isCancelled else { return }
            if await store.replaceImage(attachment, with: data) {
                browser.haptics.play(.tap)
                dismiss()
            } else if !Task.isCancelled {
                saveFailed = true
            }
        }
    }
}

/// Use image coordinates for both the live preview and the flattened attachment.
private struct AttachmentMark: Sendable {
    let box: Bool
    let width: CGFloat
    var points: [CGPoint]

    nonisolated func draw(in context: CGContext) {
        guard let first = points.first, let last = points.last else { return }
        let path = CGMutablePath()
        if box {
            path.addRect(CGRect(x: first.x, y: first.y, width: last.x - first.x, height: last.y - first.y).standardized)
        } else {
            path.addLines(between: points)
        }
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.addPath(path)
        context.setStrokeColor(UIColor.white.cgColor)
        context.setLineWidth(width * 1.6)
        context.strokePath()
        context.addPath(path)
        context.setStrokeColor(UIColor.red.cgColor)
        context.setLineWidth(width)
        context.strokePath()
    }
}

private struct ZoomableAttachment: UIViewRepresentable {
    let image: UIImage
    let editing: Bool
    let box: Bool
    @Binding var marks: [AttachmentMark]
    let onZoom: () -> Void

    func makeUIView(context: Context) -> Canvas {
        let canvas = Canvas()
        canvas.delegate = canvas
        canvas.onZoom = onZoom
        canvas.contentInsetAdjustmentBehavior = .never
        canvas.picture.image = image
        canvas.picture.isAccessibilityElement = true
        canvas.picture.accessibilityLabel = "Attached screenshot"
        canvas.addSubview(canvas.picture)
        canvas.installDrawing()
        return canvas
    }

    func updateUIView(_ canvas: Canvas, context: Context) {
        canvas.ink.marks = marks
        canvas.ink.box = box
        canvas.ink.commit = { marks.append($0) }
        canvas.ink.isUserInteractionEnabled = editing
        canvas.panGestureRecognizer.minimumNumberOfTouches = editing ? 2 : 1
    }

    final class Ink: UIView, UIGestureRecognizerDelegate {
        var box = false
        var marks: [AttachmentMark] = [] { didSet { setNeedsDisplay() } }
        var commit: ((AttachmentMark) -> Void)?
        private var stroke: AttachmentMark?
        private var start = CGPoint.zero
        private var scale: CGFloat {
            guard let size = (superview as? UIImageView)?.image?.size, bounds.width > 0 else { return 1 }
            return size.width / bounds.width
        }

        // Pan recognition starts after the finger has moved. Keep the actual
        // contact point so a box begins where the user placed its corner.
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            let location = touch.location(in: self)
            start = CGPoint(x: location.x * scale, y: location.y * scale)
            return true
        }

        @objc func drawMark(_ gesture: UIPanGestureRecognizer) {
            let location = gesture.location(in: self)
            let point = CGPoint(x: location.x * scale, y: location.y * scale)
            switch gesture.state {
            case .began:
                let zoom = (superview?.superview as? UIScrollView)?.zoomScale ?? 1
                stroke = AttachmentMark(box: box, width: max(1, 4 * scale / zoom), points: [start, point])
            case .changed:
                stroke?.points.append(point)
            case .ended:
                stroke?.points.append(point)
                if let stroke { commit?(stroke) }
                stroke = nil
            default:
                stroke = nil
            }
            setNeedsDisplay()
        }

        override func draw(_ rect: CGRect) {
            guard let context = UIGraphicsGetCurrentContext() else { return }
            context.scaleBy(x: 1 / scale, y: 1 / scale)
            for mark in marks { mark.draw(in: context) }
            stroke?.draw(in: context)
        }
    }

    final class Canvas: UIScrollView, UIScrollViewDelegate {
        let picture = UIImageView()
        let ink = Ink()
        var onZoom: (() -> Void)?
        private var viewport = CGSize.zero

        func installDrawing() {
            picture.isUserInteractionEnabled = true
            picture.clipsToBounds = true
            ink.backgroundColor = .clear
            ink.isOpaque = false
            ink.contentMode = .redraw
            let draw = UIPanGestureRecognizer(target: ink, action: #selector(Ink.drawMark))
            draw.delegate = ink
            draw.maximumNumberOfTouches = 1
            ink.addGestureRecognizer(draw)
            picture.addSubview(ink)
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { picture }

        func scrollViewWillBeginZooming(_ scrollView: UIScrollView, with view: UIView?) {
            onZoom?()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard let size = picture.image?.size, !bounds.isEmpty else { return }
            if bounds.size != viewport {
                viewport = bounds.size
                zoomScale = 1
                let fit = min(bounds.width / size.width, bounds.height / size.height)
                picture.frame = CGRect(origin: .zero, size: CGSize(width: size.width * fit, height: size.height * fit))
                ink.frame = picture.bounds
                contentSize = picture.bounds.size
                maximumZoomScale = 5
            }
            picture.center = CGPoint(x: max(bounds.width, contentSize.width) / 2,
                                     y: max(bounds.height, contentSize.height) / 2)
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

struct MyReportsView: View {
    @Environment(\.scenePhase) private var phase
    @Environment(\.browserAnimation) private var motion
    @Environment(\.browserTheme) private var theme
    @EnvironmentObject private var browser: BrowserStore
    @Environment(\.dismiss) private var dismiss
    @State private var forgetting: FollowedReport?
    @State private var savingMute: UUID?
    let reports: FeedbackReports
    var reportID: UUID? = nil
    /// Lists only the opened reports that are done here. The main list links here, so it never grows with them.
    var showsArchive = false

    private var title: String {
        if reportID != nil { return "Report Details" }
        return showsArchive ? "Archived Reports" : "My Reports"
    }

    private var current: FollowedReport? {
        reports.items.first { $0.id == reportID }
    }

    var body: some View {
        Form {
            if phase == .active, browser.canShowReports {
                if reports.unavailable {
                    Label("Can’t refresh reports. Showing the last saved status.", systemImage: "exclamationmark.triangle")
                }
                if let item = current {
                    details(item)
                } else if reportID == nil {
                    list
                }
            }
        }
        .privacySensitive()
        .animation(phase == .active ? motion : nil, value: [reports.active, reports.archived])
        .settingsPage(title)
        .onChange(of: current?.id) { _, id in
            if reportID != nil && id == nil { dismiss() }
        }
        .task { if reportID == nil, !showsArchive { await reports.refresh() } }
        .task(id: current) { if let current { await reports.markViewed(current) } }
        .refreshable { await reports.refresh() }
        .toolbar {
            if let current {
                ToolbarItem(placement: .topBarTrailing) {
                    BrowserControl(confirming: "Forget Report") { forgetting = current }
                        .foregroundStyle(.red)
                }
            }
            if reportID == nil, !showsArchive, browser.canShowReports, reports.items.contains(where: \.hasUpdate) {
                ToolbarItem(placement: .topBarTrailing) {
                    BrowserControl(title: "Mark All as Read", symbol: "checkmark.circle", feedback: .actionOwned) {
                        let shown = reports.items
                        Task {
                            if await reports.markViewed(shown) { browser.haptics.play(.tap) }
                        }
                    }
                }
            }
            ToolbarItem(placement: .primaryAction) {
                BrowserControl(title: "Refresh Reports", symbol: "arrow.clockwise", feedback: .silent) {
                    Task { await reports.refresh() }
                }
                .disabled(reports.refreshing)
            }
        }
        .confirmationDialog("Forget this report?", isPresented: Binding(
            get: { forgetting != nil }, set: { if !$0 { forgetting = nil } }
        ), titleVisibility: .visible, presenting: forgetting) { item in
            Button("Forget Report", role: .destructive) {
                Task {
                    if await reports.forget(item) { browser.haptics.play(.discard) }
                }
            }
        } message: { _ in
            Text("This removes your saved message and history and stops updates on this device. It won’t delete the submitted report.")
        }
    }

    @ViewBuilder private var list: some View {
        if reports.items.isEmpty {
            if reports.loaded || reports.unavailable {
                empty(reports.unavailable ? "Reports Unavailable" : "No Followed Reports",
                      reports.unavailable ? "Unlock this device and try again." : "Choose Follow Report when you send feedback.")
            } else {
                ProgressView("Loading reports")
            }
        } else {
            let shown = showsArchive ? reports.archived : reports.active
            if shown.isEmpty {
                empty(showsArchive ? "No Archived Reports" : "No Active Reports",
                      showsArchive ? "Reports move here after you open a fix that this version of Xenon has."
                          : reports.archived.allSatisfy(reports.hasFix)
                              ? "This version of Xenon has the fix for every report you follow." : nil)
            } else {
                Section {
                    rows(shown)
                } footer: {
                    Text("Only this device can check these reports. If you lose it, you lose access to updates.")
                }
            }
            if !showsArchive, !reports.archived.isEmpty {
                Section {
                    NavigationLink {
                        MyReportsView(reports: reports, showsArchive: true)
                    } label: {
                        LabeledContent {
                            Text(reports.archived.count.formatted()).monospacedDigit()
                        } label: {
                            Label("Archived", systemImage: "archivebox")
                        }
                    }
                    .accessibilityIdentifier("Archived Reports")
                }
            }
        }
    }

    private func empty(_ title: String, _ description: String?) -> some View {
        ContentUnavailableView {
            EmptyScene(symbol: SettingsPage.feedback.symbol)
            Text(title).font(.title2.bold()).foregroundStyle(theme.ink)
        } description: {
            if let description { Text(description) }
        }
    }

    private func rows(_ items: [FollowedReport]) -> some View {
        ForEach(items) { item in
            NavigationLink {
                MyReportsView(reports: reports, reportID: item.id)
            } label: {
                ViewThatFits(in: .horizontal) {
                    HStack {
                        identity(item).fixedSize()
                        Spacer(minLength: 8)
                        badge(item).fixedSize()
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        identity(item)
                        badge(item)
                    }
                }
                .padding(.vertical, 4)
            }
            .listRowBackground(UpdatedRowBackground(reports: reports, id: item.id))
            .accessibilityValue(item.hasUpdate ? "Updated" : "")
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                Button("Forget Report", systemImage: "trash") { forgetting = item }
                    .tint(.red)
                Button(item.isMuted ? "Unmute" : "Mute",
                       systemImage: item.isMuted ? "bell" : "bell.slash") {
                    setMuted(!item.isMuted, for: item)
                }
                .tint(theme.tint)
                .disabled(savingMute != nil)
            }
        }
    }

    private func identity(_ item: FollowedReport) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(verbatim: item.displayTitle)
                    .font(.headline).lineLimit(2)
                if item.isMuted {
                    Image(systemName: "bell.slash.fill").font(.caption)
                        .foregroundStyle(.secondary).accessibilityLabel("Muted")
                }
            }
            Text(item.date.formatted(date: .abbreviated, time: .shortened))
                .font(.subheadline).foregroundStyle(.secondary)
        }
    }

    private func badge(_ item: FollowedReport) -> some View {
        let status = reports.status(of: item)
        let short: String? = switch status?.stage {
        case .resolved: "Resolved"
        case .closedWithoutFix: "Closed"
        case .fixReady: "Fixed"
        default: status?.description
        }
        return Text(short ?? "Received")
            .statusBadge(tint: status?.stage == .available ? .green : theme.tint)
    }

    @ViewBuilder private func details(_ item: FollowedReport) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                Label(item.displayTitle, systemImage: SettingsPage.feedback.symbol)
                    .font(.headline).foregroundStyle(theme.tint)
                if let message = item.message {
                    Text(verbatim: message).fixedSize(horizontal: false, vertical: true)
                }
                Text("Reference \(item.reference)").font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)
            if reports.hasFix(for: item) { Text("Your version of Xenon should already have this fix.") }
            if reports.fix(for: item.id) != nil {
                Button {
                    browser.requestedReportFix = item.id
                    browser.haptics.play(.tap)
                } label: {
                    ReportStatusPanel.viewFix
                }
            }
            if reports.hasFix(for: item) {
                Button {
                    browser.stillHappeningReport = item
                    browser.haptics.play(.tap)
                } label: {
                    Label("Still Happening", systemImage: "arrow.counterclockwise")
                }
            }
            settingToggle("Mute Notifications", isOn: Binding(
                get: { item.isMuted },
                set: { setMuted($0, for: item) }
            ), "Stop alerts for this report only. Its status still updates in My Reports.")
            .disabled(savingMute != nil)
        }
        Section {
            ReportStatusPanel(content: .history(sent: item.date, reports.timeline(of: item)))
                .padding(.vertical, 6)
        }
    }

    private func setMuted(_ muted: Bool, for item: FollowedReport) {
        guard savingMute == nil else { return }
        savingMute = item.id
        Task {
            defer { savingMute = nil }
            if await reports.setMuted(muted, for: item) { browser.haptics.play(.tap) }
        }
    }
}

/// A report with news since it was last opened: an accent edge over a faint wash. It reads the report itself,
/// because a list holds a row's new background until rows leaving in the same update have gone.
private struct UpdatedRowBackground: View {
    @Environment(\.browserAnimation) private var motion
    @Environment(\.browserTheme) private var theme
    let reports: FeedbackReports
    let id: UUID

    var body: some View {
        let updated = reports.items.contains { $0.id == id && $0.hasUpdate }
        theme.panel.overlay(alignment: .leading) {
            if updated {
                LinearGradient(colors: [theme.tint.opacity(0.1), .clear], startPoint: .leading, endPoint: .trailing)
                    .overlay(alignment: .leading) {
                        // Inset clear of the section's rounded corners.
                        Capsule().fill(theme.tint).frame(width: 4).padding(.vertical, 12).padding(.leading, 6)
                    }
                    .transition(.opacity)
            }
        }
        .animation(motion, value: updated)
    }
}

/// The walkthrough uses sample stages. Settings counts current reports and
/// the detail page renders the authenticated sequence with its local dates.
struct ReportStatusPanel: View {
    enum Content {
        case preview
        case summary([FeedbackMilestone.Stage])
        case history(sent: Date, [(status: ReportStatus, date: Date?)])
    }

    let content: Content
    @Environment(\.browserTheme) private var theme

    static var viewFix: some View {
        Label("View fix", systemImage: "doc.text.magnifyingglass")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            switch content {
            case .preview:
                heading
                Divider()
                ForEach([FeedbackMilestone.Stage.accepted, .inProgress, .available], id: \.self) { stage in
                    milestone(stage)
                }
                Self.viewFix.foregroundStyle(theme.tint).font(.headline)
            case .summary(let stages):
                heading
                if !stages.isEmpty {
                    Divider()
                    let counts = Dictionary(grouping: stages, by: { $0 })
                    ForEach(FeedbackMilestone.Stage.displayOrder.filter { counts[$0] != nil }, id: \.self) { stage in
                        HStack {
                            milestone(stage)
                            Spacer()
                            Text((counts[stage]?.count ?? 0).formatted()).monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            case .history(let sent, let timeline):
                Label("Status History", systemImage: "clock.arrow.circlepath")
                    .font(.headline).foregroundStyle(theme.tint)
                Divider()
                VStack(alignment: .leading, spacing: 0) {
                    let start = timeline.first?.status.stage == .accepted ? 1 : 0
                    milestone(.accepted, date: sent, received: true, connected: start < timeline.count)
                    ForEach(start..<timeline.count, id: \.self) { index in
                        let (status, date) = timeline[index]
                        milestone(status.stage, status: status, date: date, connected: index + 1 < timeline.count)
                    }
                }
            }
        }
        .labelStyle(.titleAndIcon)
        .foregroundStyle(theme.ink)
    }

    private var heading: some View {
        Label("My Reports", systemImage: SettingsPage.feedback.symbol)
            .font(.headline).foregroundStyle(theme.tint)
    }

    private func milestone(_ stage: FeedbackMilestone.Stage, status: ReportStatus? = nil,
                           date: Date? = nil, received: Bool = false, connected: Bool = false) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: stage.symbol)
                .frame(width: 22, height: 22)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(status?.description ?? stage.title)
                if let date {
                    let time = date.formatted(date: .abbreviated, time: .shortened)
                    Text(received ? time : "First seen · \(time)")
                        .font(.subheadline).foregroundStyle(theme.ink.opacity(0.72))
                }
                if let release = status?.release {
                    Text("\(release.channel == .testflight ? "TestFlight" : "App Store") \(release.version) (\(release.build))")
                        .font(.subheadline).foregroundStyle(theme.ink.opacity(0.72))
                }
            }
        }
        .foregroundStyle(stage == .available ? theme.tint : theme.ink)
        .padding(.bottom, connected ? 16 : 0)
        .background(alignment: .leading) {
            if connected {
                Rectangle().fill(theme.tint.opacity(0.35)).frame(width: 2)
                    .padding(.top, 22).padding(.leading, 10)
            }
        }
    }
}

private extension FeedbackMilestone.Stage {
    static let displayOrder: [Self] = [.accepted, .ticketCreated, .confirmedExisting, .inProgress, .fixReady, .available, .resolved, .closedWithoutFix]

    var symbol: String {
        switch self {
        case .accepted: "checkmark.circle.fill"
        case .ticketCreated: "ticket"
        case .confirmedExisting: "link"
        case .inProgress: "clock"
        case .fixReady: "hammer"
        case .available: "checkmark.seal.fill"
        case .resolved: "checkmark.circle"
        case .closedWithoutFix: "xmark.circle"
        }
    }

    var title: String {
        switch self {
        case .accepted: "Received"
        case .ticketCreated: "Issue created"
        case .confirmedExisting: "Matched an existing issue"
        case .inProgress: "In progress"
        case .fixReady: "Fixed, coming in a future update"
        case .available: "Fix available"
        case .resolved: "Resolved, no app update needed"
        case .closedWithoutFix: "Closed without a fix"
        }
    }
}

private extension ReportStatus {
    var description: String {
        switch reason {
        case .cannotReproduce: "Closed · Couldn’t reproduce"
        case .outOfScope: "Closed · Outside scope"
        case .noAction, nil: stage.title
        }
    }
}
