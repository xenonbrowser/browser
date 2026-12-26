import SwiftUI
import UniformTypeIdentifiers
import XenonCore

/// Leads someone from what Xenon Sync is to a connected profile, one question at a time.
///
/// `SyncModel` decides which page is due once someone signs in, so a guide that was closed goes on where it stopped.
/// Close is on every page and says what stays behind, if anything does.
struct SyncGuide: View {
    /// Where someone starts. The kit alone is for an account that already works.
    enum Start: String, Identifiable {
        case new, returning, kit
        var id: Self { self }
    }

    private enum Page: Int, CaseIterable { case meet, privacy, plan, account }
    private enum Step: Hashable { case tour, preparing, unlock, recover, erasing, ask, compare, kit, check, done }

    @Environment(BrowserStore.self) private var browser
    @EnvironmentObject private var profiles: BrowserProfiles
    @Environment(\.browserTheme) private var theme
    @Environment(\.browserAnimation) private var motion
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @Environment(\.dynamicTypeSize) private var textSize
    @ScaledMetric(relativeTo: .headline) private var numberSide: CGFloat = 30
    let sync: SyncModel
    let start: Start

    @State private var page: Page
    @State private var returning: Bool
    @State private var onServer = false
    @State private var choosesServer = false
    @State private var recovering = false
    @State private var kitText = ""
    @State private var checks = false
    @State private var savesFile = false
    @State private var showsKit = false
    @State private var copied = false
    /// This guide made the account, so closing it can also undo that.
    @State private var isNew = false
    @State private var leaving = false
    @State private var departure: SyncDeparture?

    init(sync: SyncModel, start: Start) {
        (self.sync, self.start) = (sync, start)
        _page = State(initialValue: start == .new ? .meet : .account)
        _returning = State(initialValue: start == .returning)
    }

    private var step: Step {
        switch sync.stage {
        case .loading, .locked, .signedOut: .tour
        case .signedIn(.empty): .preparing
        case .signedIn(.erasing): .erasing
        case .signedIn: recovering ? .recover : .unlock
        case .waiting: .ask
        case .comparing: .compare
        case .connected:
            if sync.kit != nil { checks ? .check : .kit } else { sync.work == .signingIn ? .preparing : .done }
        }
    }

    var body: some View {
        GeometryReader { space in
            let compact = Axis.walkthrough(in: space.size) == .horizontal
            ZStack {
                switch step {
                case .tour:
                    // The keyboard comes and goes under one field here. Turning the page for it would lose the field.
                    let whole = CGSize(width: space.size.width, height: space.size.height + space.safeAreaInsets.bottom)
                    tour(space, compact: Axis.walkthrough(in: whole) == .horizontal)
                default: later(step, space, compact: compact)
                }
            }
            .id(step)
            .transition(motion == nil ? .identity : .asymmetric(insertion: .move(edge: .trailing), removal: .move(edge: .leading))
                .combined(with: .opacity))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .animation(motion, value: step)
        .animation(motion, value: returning)
        .animation(motion, value: sync.work)
        .animation(motion, value: sync.problem)
        .animation(motion, value: sync.methods)
        .overlay(alignment: .topTrailing) {
            BrowserControl(dismissing: "Close", action: close)
                .floatingBrowserControl(in: Circle())
                .padding(12)
        }
        .hidesKeyboard()
        .foregroundStyle(theme.ink)
        .background { ground }
        .statusClusterInCorner()
        .modifier(SyncConfirmation(sync: sync))
        .syncSignIn(sync)
        .syncDeparture($departure, sync: sync)
        .alert(step == .preparing ? "Stop setting up?" : "Leave without a kit?", isPresented: $leaving) { leavingActions } message: {
            Text(step == .preparing ? "Your account is there, but it’s empty. You can sign in later to finish, or delete it now."
                 : "Your account works, but if you lose your devices, your bookmarks are lost too. You can make a new kit in Settings at any time.")
        }
        .fileExporter(isPresented: $savesFile, document: SyncFile(data: Data((sync.kit?.text ?? "").utf8)), contentType: .plainText,
                      defaultFilename: "Xenon Recovery Kit", onCompletion: saved)
        .sheet(isPresented: $choosesServer) { SyncServerSheet(sync: sync).browserPalette(theme) }
        .accessibilityAction(.escape, close)
        // An account without keys needs nothing from the person, so the guide goes on by itself.
        .onChange(of: isReadyForKeys, initial: true) { _, ready in
            guard ready else { return }
            isNew = true
            sync.setUp(name: deviceName)
        }
        .onChange(of: sync.kit) { _, kit in
            (checks, copied, showsKit, kitText) = (false, false, false, "")
            if kit == nil, start == .kit { dismiss() }
        }
        .onChange(of: sync.problem) { _, problem in
            // The file was saved, but it couldn't be proved. The next page does that by hand.
            if step == .kit, problem != nil { checks = true }
        }
        .onChange(of: step) { _, step in
            choosesServer = false
            if step != .recover, step != .check { kitText = "" }
            AccessibilityNotification.ScreenChanged().post()
        }
        .onDisappear { kitText = "" }
    }

    private var isReadyForKeys: Bool {
        sync.stage == .signedIn(.empty) && sync.work == nil && sync.problem == nil && !leaving
    }

    /// The system gives every app the kind of device, not the name someone chose.
    private var deviceName: String {
        let device = UIDevice.current.name
        return profiles.hasAlternatives ? "\(device) (\(profiles.identity(browser.profile.id).name))" : device
    }

    /// The guide's last lines stand on the landscape. The winter town is too busy to read them on at full strength.
    private var ground: some View {
        theme.canvas
            .overlay { theme.startCanvas(sparse: true).opacity(theme.collection == .christmas ? 0.35 : 1) }
            .ignoresSafeArea()
    }

    // MARK: Closing

    private func close() {
        switch step {
        case .preparing, .kit, .check: leaving = true
        case .ask, .compare:
            sync.abandonPairing()
            dismiss()
        case .tour:
            sync.stop()
            sync.dismissProblem()
            dismiss()
        default: dismiss()
        }
    }

    @ViewBuilder private var leavingActions: some View {
        Button("Keep Going", role: .cancel) {}
        Button(step == .preparing ? "Finish Later" : "Do This Later") {
            if step == .preparing { sync.signOut() } else { sync.putKitAway() }
            dismiss()
        }
        if isNew {
            Button("Delete Account", role: .destructive) {
                sync.stop()
                sync.erase(deletingAccount: true) { [haptics = browser.haptics] in
                    haptics.play(.discard)
                    dismiss()
                }
            }
        }
    }

    // MARK: The tour

    private func tour(_ space: GeometryProxy, compact: Bool) -> some View {
        VStack(spacing: 0) {
            GeometryReader { viewport in
                ScrollView(.horizontal) {
                    HStack(spacing: 0) {
                        ForEach(Page.allCases, id: \.self) { item in
                            tourPage(item, size: viewport.size, compact: compact, top: space.safeAreaInsets.top)
                                .frame(width: viewport.size.width, height: viewport.size.height)
                                .accessibilityHidden(item != page)
                        }
                    }
                    .scrollTargetLayout()
                }
                .scrollIndicators(.hidden)
                .scrollTargetBehavior(.paging)
                .scrollPosition(id: Binding<Page?>(get: { page }, set: { if let target = $0 { page = target } }))
                // A fold or a rotation moves every page. Rebuild the pager at its new width and keep the page.
                .id(viewport.size.width)
            }
            .ignoresSafeArea(.container, edges: .horizontal)
            VStack(spacing: 0) {
                if page != .account {
                    Button(SettingsPage.Control.haveAccount) {
                        returning = true
                        show(.account)
                    }
                    .buttonStyle(SyncGuideButton(rank: .quiet))
                }
                WalkthroughNavigation(index: page.rawValue, count: Page.allCases.count, hidesBack: page == .meet, finish: nil, move: move) {}
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 12)
            .frame(maxWidth: 464)
            .padding(.leading, compact ? space.size.width * 0.36 : 0)
        }
    }

    private func move(_ distance: Int) {
        guard distance != 0, let target = Page(rawValue: page.rawValue + distance) else { return }
        show(target)
    }

    private func show(_ target: Page) {
        withAnimation(motion) { page = target }
        browser.haptics.play(.tap)
    }

    private func tourPage(_ item: Page, size: CGSize, compact: Bool, top: CGFloat) -> some View {
        WalkthroughPage(size: size, compact: compact, top: top,
                        artHeight: artHeight(item == .meet ? 0.44 : 0.27, of: size.height, most: item == .meet ? 330 : 240)) { art in
            switch item {
            case .meet: SyncDevicesDemo(room: art)
            case .privacy: WalkthroughSymbol(name: onServer ? "lock.fill" : "bookmark.fill").animation(motion, value: onServer)
            case .plan: Image("SyncIcon").resizable().scaledToFit().frame(width: 96, height: 96).accessibilityHidden(true)
            case .account: WalkthroughSymbol(name: "person.badge.key")
            }
        } behind: {
            Color.clear.contentShape(Rectangle()).onTapGesture(perform: UIApplication.shared.hideKeyboard).accessibilityHidden(true)
        } lesson: {
            lesson {
                switch item {
                case .meet:
                    WalkthroughHeading(title: "Your bookmarks on every device",
                                       detail: "Save one on your phone and it’s on your tablet too. Try it: tap the star.")
                    Text(Self.pending + " You can set up your account now.").font(.footnote).foregroundStyle(theme.ink.opacity(0.74))
                case .privacy:
                    WalkthroughHeading(title: "Only you can read them",
                                       detail: "Xenon locks your bookmarks before they leave this device. See what our servers get.")
                    SyncPrivacyDemo(onServer: $onServer)
                case .plan:
                    WalkthroughHeading(title: "Three quick steps",
                                       detail: "It’s free, and you can stop at any point. Browsing never needs an account.")
                    VStack(alignment: .leading, spacing: 18) {
                        numbered(1, "Create your account", "With Face ID, Touch ID or your passcode. No email address or password.")
                        numbered(2, "Save your recovery kit", "A spare key, in case you lose your devices.")
                        numbered(3, "Add your other devices", "Sign in there, then approve them from this one.")
                    }
                    .padding(18)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .xenonPanel()
                case .account: account
                }
            }
        }
    }

    /// Bookmarks themselves don't sync yet. Remove this with the change that makes them.
    private static let pending = "Bookmarks start syncing in an update."

    private func numbered(_ number: Int, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Text(number, format: .number).font(.headline).foregroundStyle(theme.canvas)
                .frame(width: numberSide, height: numberSide).background(theme.tint, in: Circle())
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(detail).font(.subheadline).foregroundStyle(theme.ink.opacity(0.8))
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .multilineTextAlignment(.leading)
        .accessibilityElement(children: .combine)
    }

    // MARK: The account

    @ViewBuilder private var account: some View {
        WalkthroughHeading(title: returning ? "Welcome back" : "Create your account",
                           detail: returning ? "Sign in the way you did before." : "A passkey uses Face ID, Touch ID or your passcode, so there’s nothing to remember.")
        SyncMessages(sync: sync, inForm: false)
        VStack(spacing: 10) {
            // Every page of the tour exists from the start. The service is asked only once this one shows.
            SyncMethods(sync: sync, title: { (returning ? "Continue with " : "Create with ") + $0 }, only: [.passkey], loads: page == .account) { method, system in
                sync.signIn(with: method, creating: !returning, using: system)
            }
            .buttonStyle(SyncGuideButton(rank: .main))
            if let providers = sync.methods?.providers, !providers.isEmpty {
                SyncMethods(sync: sync, only: providers.map { .provider($0) }) { method, system in
                    sync.signIn(with: method, creating: !returning, using: system)
                }
                .buttonStyle(SyncGuideButton(rank: .other))
            }
            if returning, sync.methods?.email == true {
                VStack(spacing: 8) { SyncEmailFields(sync: sync, attaching: false) }
                    .padding(.horizontal, 16).padding(.vertical, 4)
                    .frame(minHeight: 52)
                    .xenonPanel(radius: 26)
            }
        }
        VStack(spacing: 0) {
            Button(returning ? "I’m New Here" : SettingsPage.Control.haveAccount) {
                sync.dismissProblem()
                returning.toggle()
            }
            Button(SettingsPage.Control.useYourOwnServer) { choosesServer = true }
        }
        .buttonStyle(SyncGuideButton(rank: .quiet))
        .disabled(sync.work != nil)
    }

    // MARK: After signing in

    private func lesson(@ViewBuilder _ content: () -> some View) -> some View {
        VStack(spacing: 16, content: content)
            .multilineTextAlignment(.center)
            .frame(maxWidth: 440)
            .padding(.horizontal, 22)
            .padding(.vertical, 12)
    }

    /// Large text needs the height more than the artwork does.
    private func artHeight(_ share: CGFloat, of height: CGFloat, most: CGFloat = 240) -> CGFloat {
        min(most, max(124, height * (textSize.isAccessibilitySize ? share * 0.6 : share)))
    }

    private func later(_ step: Step, _ space: GeometryProxy, compact: Bool) -> some View {
        WalkthroughPage(size: space.size, compact: compact, top: space.safeAreaInsets.top,
                        artHeight: artHeight(step == .ask || step == .check || step == .recover ? 0.18 : 0.29, of: space.size.height)) { _ in
            WalkthroughSymbol(name: symbol(step))
        } behind: {
            Color.clear.contentShape(Rectangle()).onTapGesture(perform: UIApplication.shared.hideKeyboard).accessibilityHidden(true)
        } lesson: {
            lesson {
                switch step {
                case .preparing: preparing
                case .unlock: unlock
                case .recover: recover
                case .erasing:
                    WalkthroughHeading(title: "Come back later", detail: "This account’s earlier data is still being erased. Nothing else is needed from you.")
                    Button("Close") { dismiss() }.buttonStyle(SyncGuideButton(rank: .main))
                case .ask: ask
                case .compare: compare
                case .kit: kit
                case .check: check
                default: done
                }
            }
        }
    }

    private func symbol(_ step: Step) -> String {
        switch step {
        case .preparing: "key"
        case .unlock: "lock"
        case .recover, .kit: "key.horizontal"
        case .erasing: "hourglass"
        case .ask: "ipad.and.iphone"
        case .compare: "text.magnifyingglass"
        case .check: "doc.text.magnifyingglass"
        default: "checkmark"
        }
    }

    @ViewBuilder private var preparing: some View {
        if sync.problem == nil {
            WalkthroughHeading(title: "Making your keys", detail: "They stay on this device. This takes a moment.")
            ProgressView().controlSize(.large).padding(.top, 8)
        } else {
            WalkthroughHeading(title: "Almost there", detail: "Your account is ready, but this device couldn’t finish setting it up.")
            SyncMessages(sync: sync, inForm: false)
            Button("Try Again", systemImage: "arrow.clockwise") { sync.dismissProblem() }.buttonStyle(SyncGuideButton(rank: .main))
        }
    }

    @ViewBuilder private var unlock: some View {
        WalkthroughHeading(title: "Unlock your bookmarks", detail: "You’re signed in. Now show that this device is yours.")
        SyncMessages(sync: sync, inForm: false)
        VStack(spacing: 10) {
            Button("Use Another Device", systemImage: "ipad.and.iphone") { sync.askAnotherDevice(name: deviceName) }
                .buttonStyle(SyncGuideButton(rank: .main))
            Button("Use Recovery Kit", systemImage: "key.horizontal") {
                sync.dismissProblem()
                recovering = true
            }
            .buttonStyle(SyncGuideButton(rank: .other))
            Button("I Have Neither") { departure = .startOver }.buttonStyle(SyncGuideButton(rank: .quiet))
        }
        .disabled(sync.work != nil)
    }

    @ViewBuilder private var recover: some View {
        WalkthroughHeading(title: "Use your recovery kit", detail: "Open the file you saved, or paste its text. You get a new kit right after.")
        SyncMessages(sync: sync, inForm: false)
        VStack(spacing: 14) { SyncKitFields(text: $kitText, submit: unlockWithKit) }.padding(16).xenonPanel().disabled(sync.work != nil)
        VStack(spacing: 10) {
            Button("Unlock", systemImage: "lock.open", action: unlockWithKit).buttonStyle(SyncGuideButton(rank: .main))
                .disabled(kitText.isEmpty)
            Button("Back") {
                sync.dismissProblem()
                recovering = false
            }
            .buttonStyle(SyncGuideButton(rank: .quiet))
        }
        .disabled(sync.work != nil)
    }

    private func unlockWithKit() {
        sync.recover(with: kitText, name: deviceName) { [haptics = browser.haptics] in haptics.play(.tap) }
    }

    @ViewBuilder private var ask: some View {
        if case .waiting(let offer, let isFull) = sync.stage {
            WalkthroughHeading(title: "Approve this device", detail: "On a device that already uses Xenon Sync, open Settings, then Xenon Sync. Scan this code there, or approve the request with the same letters and numbers.")
            if isFull {
                SyncWarning("This account has no room for another device. Remove one, and this request goes on.").padding(16).xenonPanel()
            }
            VStack(spacing: 14) {
                if let code = offer.code { SyncQRCode(text: code) }
                SyncPhrase(phrase: offer.phrase, alignment: .center)
                LabeledContent("Ends In") { Text(timerInterval: Date.now...max(.now, offer.expires)).monospacedDigit() }
            }
            .padding(18).xenonPanel()
            Button("Cancel Request") { sync.abandonPairing() }.buttonStyle(SyncGuideButton(rank: .quiet))
        }
    }

    @ViewBuilder private var compare: some View {
        if case .comparing(let phrase) = sync.stage {
            WalkthroughHeading(title: "Do they match?", detail: "Your other device should show exactly these letters and numbers. If they differ, someone else answered.")
            SyncMessages(sync: sync, inForm: false)
            SyncPhrase(phrase: phrase, alignment: .center).padding(18).xenonPanel()
            VStack(spacing: 10) {
                Button("They Match", systemImage: "checkmark") { sync.acceptKey() }.buttonStyle(SyncGuideButton(rank: .main))
                Button("They Don’t Match", systemImage: "xmark") { sync.abandonPairing(mismatch: true) }.buttonStyle(SyncGuideButton(rank: .other))
            }
            .disabled(sync.work != nil)
        }
    }

    // MARK: The recovery kit

    @ViewBuilder private var kit: some View {
        WalkthroughHeading(title: "Save your recovery kit", detail: "It’s your spare key. If you lose your devices, only this kit brings your bookmarks back. We can’t do it for you.")
        SyncMessages(sync: sync, inForm: false)
        VStack(spacing: 10) {
            Button("Save to Files", systemImage: "folder") { savesFile = true }.buttonStyle(SyncGuideButton(rank: .main))
            Button("Copy for a Password Manager", systemImage: "doc.on.doc", action: copy).buttonStyle(SyncGuideButton(rank: .other))
            Button("Not Now") { leaving = true }.buttonStyle(SyncGuideButton(rank: .quiet))
        }
        .disabled(sync.work != nil)
        DisclosureGroup("Show the Kit", isExpanded: $showsKit) {
            // The app switcher keeps a picture of what is on screen.
            Text(phase == .background ? "" : sync.kit?.text ?? "")
                .font(.footnote.monospaced()).textSelection(.enabled).privacySensitive()
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 10)
                .accessibilityIdentifier("Recovery kit text")
        }
        .padding(16).xenonPanel()
        Text("Whoever has this kit and can sign in to your account can read your bookmarks.")
            .font(.footnote).foregroundStyle(theme.ink.opacity(0.74))
    }

    private func copy() {
        UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier: sync.kit?.text ?? ""]],
                                      options: [.localOnly: true, .expirationDate: Date.now.addingTimeInterval(120)])
        browser.haptics.play(.tap)
        (copied, checks) = (true, true)
    }

    /// Reads the file back from where it was saved, which proves the kit without another question.
    private func saved(_ result: Result<URL, any Error>) {
        guard case .success(let url) = result else { return }
        Task {
            guard let text = await SyncKitFields.read(url) else { return checks = true }
            confirm(text)
        }
    }

    private func confirm(_ text: String) {
        sync.confirmKit(text) { [haptics = browser.haptics] in haptics.play(.tap) }
    }

    @ViewBuilder private var check: some View {
        WalkthroughHeading(title: "Check your copy",
                           detail: copied ? "The kit is copied for two minutes. Paste it somewhere safe, then open or paste that saved copy here."
                               : "Open the file you saved, so you know that it works when you need it.")
        SyncMessages(sync: sync, inForm: false)
        VStack(spacing: 14) { SyncKitFields(text: $kitText) { confirm(kitText) } }.padding(16).xenonPanel().disabled(sync.work != nil)
        VStack(spacing: 10) {
            Button("Check", systemImage: "checkmark") { confirm(kitText) }.buttonStyle(SyncGuideButton(rank: .main))
                .disabled(kitText.isEmpty)
            Button("Back to the Kit") {
                sync.dismissProblem()
                checks = false
            }
            .buttonStyle(SyncGuideButton(rank: .quiet))
        }
        .disabled(sync.work != nil)
    }

    @ViewBuilder private var done: some View {
        WalkthroughHeading(title: "You’re all set", detail: "This profile uses your Xenon Account now. To add another device, open Settings there, then Xenon Sync, and choose I Already Have an Account.")
        Text(Self.pending).font(.footnote).foregroundStyle(theme.ink.opacity(0.74))
        Button("Done", systemImage: "checkmark") { dismiss() }.buttonStyle(SyncGuideButton(rank: .main))
    }
}

/// The guide's buttons. One leads on, others are as good a choice, and quiet ones lead elsewhere.
struct SyncGuideButton: ButtonStyle {
    enum Rank { case main, other, quiet }

    @Environment(\.browserTheme) private var theme
    @Environment(\.browserAnimation) private var motion
    @Environment(\.isEnabled) private var enabled
    let rank: Rank

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(rank == .quiet ? .subheadline.weight(.semibold) : .headline)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 18).padding(.vertical, rank == .quiet ? 6 : 12)
            .frame(maxWidth: .infinity, minHeight: rank == .quiet ? 44 : 52)
            .foregroundStyle(rank == .main ? AnyShapeStyle(theme.canvas) : AnyShapeStyle(theme.ink))
            .background {
                if rank != .quiet { RoundedRectangle(cornerRadius: 26).fill(rank == .main ? theme.tint : theme.panel) }
            }
            .contentShape(.rect(cornerRadius: 26))
            .opacity(!enabled ? 0.4 : configuration.isPressed ? 0.7 : 1)
            .scaleEffect(motion != nil && configuration.isPressed ? 0.98 : 1)
            .animation(motion, value: configuration.isPressed)
    }
}

// MARK: - Things to try

/// A phone and a tablet. The star on the phone sends a bookmark to the tablet.
private struct SyncDevicesDemo: View {
    @Environment(BrowserStore.self) private var browser
    @Environment(\.browserTheme) private var theme
    @Environment(\.browserAnimation) private var motion
    let room: CGSize
    @State private var saved = false
    @State private var arrived = false
    @State private var flight = 0.0

    private static let natural = CGSize(width: 312, height: 186)

    var body: some View {
        let scale = min(1.5, (room.width - 60) / Self.natural.width, (room.height - 20) / Self.natural.height)
        ZStack {
            HStack(alignment: .bottom, spacing: 48) {
                device(radius: 20, isSaved: saved) {
                    Button(action: toggle) {
                        Image(systemName: saved ? "star.fill" : "star")
                            .font(.system(size: 21, weight: .semibold))
                            .foregroundStyle(theme.tint)
                            .contentTransition(motion == nil ? .identity : .symbolEffect(.replace))
                            .frame(maxWidth: .infinity, minHeight: 48)
                            .background(theme.tint.opacity(0.16), in: .rect(cornerRadius: 14))
                            .contentShape(.rect(cornerRadius: 14))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Save a practice bookmark")
                    .accessibilityValue(arrived ? "On both devices" : "Not saved")
                    .accessibilityAddTraits(saved ? .isSelected : [])
                }
                .frame(width: 98, height: Self.natural.height)
                device(radius: 16, isSaved: arrived) { EmptyView() }
                    .frame(width: 166, height: 132)
            }
            .environment(\.layoutDirection, .leftToRight)
            Image("SyncIcon").resizable().scaledToFit().frame(width: 40, height: 40)
                .scaleEffect(1 + 0.16 * sin(.pi * flight))
                .offset(x: -34, y: 26)
                .accessibilityHidden(true)
            Image(systemName: "bookmark.fill").font(.system(size: 13, weight: .bold)).foregroundStyle(theme.canvas)
                .frame(width: 28, height: 28).background(theme.tint, in: Circle())
                .offset(x: -106 + 180 * flight, y: 26 - 46 * sin(.pi * flight))
                .opacity(flight > 0 && flight < 1 ? 1 : 0)
                .accessibilityHidden(true)
        }
        .frame(width: Self.natural.width, height: Self.natural.height)
        .scaleEffect(scale)
    }

    private func toggle() {
        browser.haptics.play(.tap)
        guard !saved, motion != nil else {
            withAnimation(motion) {
                saved.toggle()
                arrived = saved
            }
            return
        }
        withAnimation(motion) { saved = true }
        withAnimation(.easeInOut(duration: 0.6)) { flight = 1 } completion: {
            flight = 0
            // Taken back while it was on its way.
            if saved { withAnimation(motion) { arrived = true } }
        }
    }

    private func device(radius: CGFloat, isSaved: Bool, @ViewBuilder foot: () -> some View) -> some View {
        VStack(spacing: 7) {
            ForEach(["Banana Bread", "Trail Map"] + (isSaved ? ["Tide Times"] : []), id: \.self) { name in
                HStack(spacing: 5) {
                    Image(systemName: "bookmark.fill").font(.system(size: 8)).foregroundStyle(theme.tint)
                    Text(name).font(.system(size: 9.5, weight: .medium)).lineLimit(1).fixedSize()
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 7).frame(height: 24)
                .background(name == "Tide Times" ? theme.tint.opacity(0.2) : theme.panel, in: .rect(cornerRadius: 8))
                .transition(.scale(scale: 0.8).combined(with: .opacity))
            }
            Spacer(minLength: 0)
            foot()
        }
        .padding(8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.canvas, in: .rect(cornerRadius: radius))
        .overlay { RoundedRectangle(cornerRadius: radius).strokeBorder(theme.ink.opacity(0.35), lineWidth: 2) }
        .shadow(color: theme.tint.opacity(0.22), radius: 12, y: 6)
        .accessibilityElement(children: .contain)
    }
}

/// The same bookmarks as this device and as the service sees them.
private struct SyncPrivacyDemo: View {
    @Environment(\.browserTheme) private var theme
    @Environment(\.browserAnimation) private var motion
    @Binding var onServer: Bool

    private static let rows = [("Banana Bread", "x9Qe7mRt2Lpa"), ("Trail Map", "Zk4v0WqJs"), ("Tide Times", "h8TfB3nYcu")]

    var body: some View {
        VStack(spacing: 14) {
            Picker("Seen from", selection: $onServer) {
                Text("This Device").tag(false)
                Text("Our Servers").tag(true)
            }
            .pickerStyle(.segmented)
            VStack(alignment: .leading, spacing: 12) {
                ForEach(Self.rows, id: \.0) { name, locked in
                    HStack(spacing: 12) {
                        Image(systemName: onServer ? "lock.fill" : "bookmark.fill").foregroundStyle(theme.tint).frame(width: 22)
                            .contentTransition(motion == nil ? .identity : .symbolEffect(.replace))
                        Text(onServer ? locked : name).font(.body.monospaced())
                            .contentTransition(motion == nil ? .identity : .numericText())
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(onServer ? "Unreadable text" : name)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(18)
        .xenonPanel()
        .animation(motion, value: onServer)
        .multilineTextAlignment(.leading)
    }
}
