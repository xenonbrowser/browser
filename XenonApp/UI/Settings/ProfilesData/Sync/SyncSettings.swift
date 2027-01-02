#if XENON_FEATURE_SYNC
import AuthenticationServices
import CoreImage.CIFilterBuiltins
import SwiftUI
import UniformTypeIdentifiers
import XenonCore

/// The Xenon Account of the profile this window uses: signing in, joining and what a connected profile can do.
struct SyncSettings: View {
    @Environment(BrowserStore.self) private var browser
    @EnvironmentObject private var profiles: BrowserProfiles
    @Environment(\.browserAnimation) private var motion
    @Environment(\.browserTheme) private var theme
    let sync: SyncModel
    /// The guide someone opened. Nothing is sent before it asks how to sign in.
    @State private var guide: SyncGuide.Start?
    @State private var leaving: SyncDeparture?
    @State private var scanning = false

    var body: some View {
        Form {
            SyncMessages(sync: sync)
            switch sync.stage {
            case .loading: Section { ProgressView().frame(maxWidth: .infinity) }
            case .locked:
                Section {
                    SyncWarning("This account’s keys can’t be read. Unlock this device and try again.")
                    Button("Try Again", systemImage: "arrow.clockwise") { Task { await sync.load() } }
                }
            case .signedOut: signedOut
            case .signedIn, .waiting, .comparing: unfinished
            case .connected: connected
            }
            if sync.stage != .connected { Section { profileRow } }
            #if DEBUG || XENON_DEV
            environment
            #endif
        }
        .animation(motion, value: sync.stage)
        .animation(motion, value: sync.work)
        .animation(motion, value: sync.requests)
        .task(id: ObjectIdentifier(sync)) { await sync.watch() }
        .syncDeparture($leaving, sync: sync)
        .syncKit(sync, unless: guide != nil)
        .fullScreenCover(item: $guide) { SyncGuide(sync: sync, start: $0).browserPalette(theme).nestedCover() }
        .sheet(isPresented: $scanning) { SyncScannerSheet(sync: sync).browserPalette(theme).nestedSheet() }
    }

    /// The page changes the account of this window's profile, and says which one that is.
    private var profileRow: some View {
        LabeledContent {
            Text(profiles.identity(browser.profile.id).name)
        } label: {
            SettingHelpLabel(title: "Profile", explanation: "Each profile connects its own Xenon Account, or none. Browsing works the same without one.")
        }
    }

    // MARK: Before there is an account

    private var signedOut: some View {
        Section {
            VStack(spacing: 14) {
                Image("SyncIcon").resizable().scaledToFit().frame(width: 84, height: 84).accessibilityHidden(true)
                Text("Take your bookmarks with you").font(.system(.title2, design: .rounded, weight: .bold))
                    .accessibilityAddTraits(.isHeader)
                Text("A free, private way to have the same bookmarks on all your devices.")
                    .foregroundStyle(theme.ink.opacity(0.8))
                VStack(spacing: 4) {
                    Button(SettingsPage.Control.setUpSync) { guide = .new }.buttonStyle(SyncGuideButton(rank: .main))
                    Button(SettingsPage.Control.haveAccount) { guide = .returning }.buttonStyle(SyncGuideButton(rank: .quiet))
                }
                .padding(.top, 4)
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: 440)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .listRowBackground(Color.clear)
        }
    }

    /// Someone signed in and closed the guide before this profile joined the account.
    private var unfinished: some View {
        Section {
            Button("Finish Setting Up", systemImage: "arrow.forward.circle") { guide = .returning }
            if case .signedIn = sync.stage {
                manage
                Button("Sign Out", systemImage: "rectangle.portrait.and.arrow.right") { sync.signOut() }
            } else {
                Button("Cancel Request", systemImage: "xmark", role: .destructive) { sync.abandonPairing() }.listItemTint(.red)
            }
        } header: {
            SettingHelpLabel(title: "Not Connected Yet", explanation: "You’re signed in, but this profile can’t open the account’s bookmarks until you finish setting up.")
        }
    }

    // MARK: Connected

    @ViewBuilder private var connected: some View {
        Section {
            HStack(spacing: 12) {
                ProfileIcon(item: .init(id: nil, name: accountName, symbol: "person.crop.circle.fill", picture: sync.profile?.picture), size: 46)
                VStack(alignment: .leading, spacing: 2) {
                    Text(accountName).font(.headline)
                    if let server = sync.server { Text(server.host() ?? "").font(.subheadline).foregroundStyle(.secondary) }
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accountName)
            .accessibilityValue(sync.server?.host() ?? "")
            .accessibilityIdentifier("Xenon Account")
            profileRow
        }
        notices
        joining
        Section {
            if sync.server == nil {
                SettingsLink(id: SettingsPage.Control.devices) { SyncDevices(sync: sync) } label: {
                    LabeledContent { Text(sync.overview.map { "\($0.devices.count)" } ?? "") } label: {
                        Label(SettingsPage.Control.devices, systemImage: "laptopcomputer.and.iphone")
                    }
                }
                SettingsLink(id: SettingsPage.Control.recoveryKit) { SyncKitPage(sync: sync) } label: {
                    LabeledContent { Text(sync.overview?.kit.title ?? "") } label: { Label(SettingsPage.Control.recoveryKit, systemImage: "doc.text") }
                }
                manage
                SyncExportButton(sync: sync)
            }
            // Leaving never waits for other work.
            SyncButton(SettingsPage.Control.disconnect, systemImage: "xmark.circle", role: .destructive, waits: false, sync: sync) { leaving = .disconnect }
                .listItemTint(.red)
                .accessibilityIdentifier("Disconnect account")
        }
    }

    private var accountName: String { sync.profile?.name ?? "Account" }

    private var manage: some View {
        SettingsLink(id: SettingsPage.Control.signInAndData) { SyncManagement(sync: sync) } label: { Label(SettingsPage.Control.signInAndData, systemImage: "person.badge.key") }
    }

    @ViewBuilder private var notices: some View {
        if sync.accessLost {
            Section {
                SyncWarning("This device has no access to the account anymore. Disconnect, then sign in to join again.")
                SyncButton("Check Again", systemImage: "arrow.clockwise", sync: sync) { sync.retryAccess() }
            }
        } else if let overview = sync.overview {
            if overview.needsNewKeys {
                Section {
                    SyncWarning("A device was removed. Change the keys so it can’t read anything new. You get a new recovery kit.")
                    SyncButton("Change Keys", systemImage: "key.2.on.ring", sync: sync) { sync.changeKeys { [haptics = browser.haptics] in haptics.play(.tap) } }
                }
            } else if overview.kit != .confirmed {
                Section {
                    SyncWarning("You have no checked recovery kit. If you lose your devices now, your bookmarks are lost too.")
                    // Only a new kit can still be shown. One that was saved can be checked on its own page.
                    SyncButton("Make a Recovery Kit", systemImage: "key.horizontal", sync: sync) { sync.replaceKit { [haptics = browser.haptics] in haptics.play(.tap) } }
                }
            }
        }
    }

    @ViewBuilder private var joining: some View {
        if let phrase = sync.sharedPhrase {
            Section {
                SyncPhrase(phrase: phrase)
                Button("Done", systemImage: "checkmark") { sync.putPhraseAway() }
            } header: {
                SettingHelpLabel(title: "Compare with the New Device", explanation: "The new device shows the same letters and numbers. If they differ, choose They Don’t Match there and remove the device here.")
            }
        }
        if !sync.requests.isEmpty {
            Section {
                ForEach(sync.requests) { request in
                    VStack(alignment: .leading, spacing: 8) {
                        if let name = request.name { Text(name).font(.headline) }
                        SyncPhrase(phrase: request.phrase)
                        HStack {
                            SyncControl(name: "Approve " + request.id, sync: sync) { name in
                                BrowserControl(title: "Approve", symbol: "checkmark", feedback: .actionOwned) {
                                    sync.begin(at: name)
                                    sync.answer(request, approving: true) { [haptics = browser.haptics] in haptics.play(.tap) }
                                }
                                .foregroundStyle(theme.tint)
                            }
                            SyncControl(name: "Decline " + request.id, sync: sync) { name in
                                BrowserControl(title: "Decline", symbol: "xmark", feedback: .actionOwned) {
                                    sync.begin(at: name)
                                    sync.answer(request, approving: false) { [haptics = browser.haptics] in haptics.play(.discard) }
                                }
                                .foregroundStyle(.red)
                            }
                        }
                    }
                    .accessibilityElement(children: .contain)
                }
                if SyncScanner.isSupported, sync.server == nil {
                    SyncButton("Scan Its Code", systemImage: "qrcode.viewfinder", sync: sync) { scanning = true }
                }
            } header: {
                SettingHelpLabel(title: "Asks to Join", explanation: "Approve only a device you hold, and only if it shows these letters and numbers. It can then read everything in the account.")
            }
        }
    }

    #if DEBUG || XENON_DEV
    /// Development only. The addresses change together, and only while no profile has an account.
    private var environment: some View {
        Section("Development") {
            Picker("Service", selection: Binding(get: { sync.hosted }, set: { service in
                profiles.chooseSyncService(service)
            })) {
                ForEach(SyncService.Hosted.allCases) { Text($0.title).tag($0) }
            }
            .accessibilityIdentifier("Sync service")
            .disabled(!profiles.canChooseSyncService)
            if !profiles.canChooseSyncService { Text("Disconnect every profile to change the service.").foregroundStyle(.secondary) }
        }
    }
    #endif
}

// MARK: - Shared rows

struct SyncWarning: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Label { Text(text) } icon: {
            Image(systemName: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor)
        }
    }
}

/// A button that starts work with the account. While the work lasts the button says so in its own place, and a tap gives up waiting.
struct SyncButton: View {
    @Environment(\.multilineTextAlignment) private var alignment
    @ScaledMetric(relativeTo: .headline) private var markSide: CGFloat = 19
    let title: String
    let symbol: String?
    /// A company's own mark from the assets, in place of a symbol.
    var mark: String?
    var role: ButtonRole?
    /// Whether it stays off while something else is under way.
    var waits = true
    let sync: SyncModel
    let action: () -> Void

    init(_ title: String, systemImage symbol: String? = nil, mark: String? = nil, role: ButtonRole? = nil, waits: Bool = true, sync: SyncModel,
         action: @escaping () -> Void) {
        (self.title, self.symbol, self.mark, self.role, self.waits, self.sync, self.action) = (title, symbol, mark, role, waits, sync, action)
    }

    private var work: SyncModel.Work? { sync.origin == title ? sync.work : nil }

    var body: some View {
        let work = work
        Button(role: role) {
            if work != nil { return sync.stop() }
            sync.begin(at: title)
            action()
        } label: {
            if let work {
                Label { Text(work.title) } icon: { ProgressView() }
                    .frame(maxWidth: .infinity, alignment: alignment == .center ? .center : .leading)
                    .overlay(alignment: .trailing) {
                        if work != .leaving { Image(systemName: "xmark").font(.footnote.weight(.semibold)).accessibilityHidden(true) }
                    }
            } else if let mark {
                Label { Text(title) } icon: { Image(mark).resizable().scaledToFit().frame(width: markSide, height: markSide) }
            } else if let symbol { Label(title, systemImage: symbol) } else { Text(title) }
        }
        .disabled(work == .leaving || work == nil && waits && sync.work != nil)
        .accessibilityHint(work == nil || work == .leaving ? "" : "Stops waiting")
    }
}

/// An icon that starts work. While the work lasts, its place shows that instead.
struct SyncControl<Control: View>: View {
    let name: String
    let sync: SyncModel
    /// Builds the icon, whose action begins at the name it is given.
    @ViewBuilder let control: (String) -> Control

    var body: some View {
        if let work = sync.work, sync.origin == name {
            Button { sync.stop() } label: { ProgressView() }
                .buttonStyle(BrowserIconButtonStyle())
                .accessibilityLabel(work.title).accessibilityHint("Stops waiting")
        } else {
            control(name).disabled(sync.work != nil)
        }
    }
}

/// What went wrong with the last thing.
struct SyncMessages: View {
    @EnvironmentObject private var profiles: BrowserProfiles
    @EnvironmentObject private var scene: BrowserScene
    let sync: SyncModel
    /// The guide has no form. There the message gets a panel of its own.
    var inForm = true

    @ViewBuilder private func row(@ViewBuilder _ content: () -> some View) -> some View {
        if inForm { Section(content: content) } else {
            VStack(alignment: .leading, spacing: 10, content: content)
                .multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
                .padding(16).xenonPanel()
        }
    }

    var body: some View {
        if let other = sync.takenBy.flatMap(profiles.resolve) {
            row {
                SyncWarning("The profile \(other.name) already uses this account. An account connects to one profile on each device.")
                Button("Switch to \(other.name)", systemImage: "arrow.left.arrow.right") {
                    sync.dismissProblem()
                    Task { await scene.select(other.id) }
                }
            }
        } else if let message = sync.problem?.message ?? sync.ending?.message
                    ?? (sync.leftUntold ? "This device erased its keys, but the account couldn’t be told. Remove this device from another one." : nil) {
            row {
                HStack(alignment: .firstTextBaseline) {
                    SyncWarning(message)
                    Spacer()
                    BrowserControl(dismissing: "Dismiss") { sync.dismissProblem() }
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("Account problem")
            }
        }
    }
}

private extension SyncModel.Work {
    var title: String {
        switch self {
        case .signingIn: "Signing In"
        case .joining: "Connecting"
        case .checking: "Checking"
        case .changing: "Saving"
        case .erasing: "Erasing"
        case .exporting: "Exporting"
        case .leaving: "Disconnecting"
        }
    }
}

private extension SyncModel.Ending {
    var message: String {
        switch self {
        case .denied: "The other device declined."
        case .expired: "The request ended. Ask again."
        case .mismatch: "The letters didn’t match, so this device didn’t join. Ask again."
        }
    }
}

private extension SyncProblem {
    var message: String {
        switch self {
        case .unreachable: "Xenon Sync can’t be reached. Check your connection and try again."
        case .refused(_, "closed"), .refused(_, "registration_disabled"): "New accounts aren’t open yet."
        case .refused(_, "capacity"): "There’s no room for that right now. Try again later."
        case .refused(429, _): "Too many tries. Wait a little, then try again."
        case .refused(_, "unavailable"): "That way to sign in isn’t available right now."
        case .refused(_, "conflict"), .refused(_, "exists"): "That sign-in already belongs to an account."
        case .refused(_, "last"): "Add another way to sign in before you remove this one."
        case .refused(_, "answered"): "That request was answered or has ended."
        case .refused(401, _): "That sign-in wasn’t accepted. Try again."
        case .refused: "Xenon Sync couldn’t do that. Try again."
        case .incompatible: "This isn’t a service this version of Xenon can use. Nothing was sent to it."
        case .storage: "The keys can’t be read or saved. Unlock this device and try again."
        case .superseded: "The account changed in the meantime. Try again."
        case .accessLost: "This device has no access to the account anymore."
        case .signInNeeded: "Sign in again to go on."
        case .otherAccount: "That sign-in belongs to another account. Nothing changed."
        case .kitUnreadable: "That isn’t a complete recovery kit."
        case .kitOtherAccount: "That recovery kit is for another account."
        case .kitOutdated: "That recovery kit was used or replaced."
        case .kitMismatch: "That recovery kit doesn’t open this account. Check its code."
        case .deviceUnverified: "A device in the account isn’t confirmed as yours. Remove it first."
        case .deviceGone: "That device isn’t in the account anymore."
        case .keysChanged: "Another device changed the account. Try again."
        case .keyLimit: "The account’s keys changed too often to change again."
        case .upgradeRequired: "Something in the account needs a newer version of Xenon."
        case .unreadable: "Something in the account couldn’t be opened."
        case .passkeyUnavailable: "A passkey can’t be used here. Try another way to sign in."
        case .signInPage("access_denied"): "The sign-in was declined."
        case .signInPage("expired"): "The sign-in took too long. Try again."
        case .signInPage: "The sign-in page couldn’t finish. Try again."
        }
    }
}

/// The letters and numbers two devices compare.
struct SyncPhrase: View {
    let phrase: String
    var alignment = Alignment.leading

    var body: some View {
        Text(phrase).font(.title3.weight(.semibold).monospaced()).textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: alignment)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityLabel("Letters to compare: " + phrase)
    }
}

struct SyncQRCode: View {
    let text: String
    let side: CGFloat
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image { Image(uiImage: image).interpolation(.none).resizable().scaledToFit() } else { Color.clear }
        }
        .frame(width: side, height: side)
        // Scanners need dark modules on a light field in every theme.
        .padding(12).background(.white, in: .rect(cornerRadius: 12))
        .frame(maxWidth: .infinity)
        .accessibilityElement().accessibilityLabel("Code for the other device to scan").accessibilityAddTraits(.isImage)
        .task(id: text) {
            image = await Task.detached { [text] in
                let filter = CIFilter.qrCodeGenerator()
                filter.message = Data(text.utf8)
                return filter.outputImage.flatMap { CIContext().createCGImage($0, from: $0.extent) }.map { UIImage(cgImage: $0) }
            }.value
        }
    }
}

private struct SyncScannerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(BrowserStore.self) private var browser
    let sync: SyncModel
    @State private var failed = false

    var body: some View {
        NavigationStack {
            Group {
                if failed {
                    ContentUnavailableView {
                        EmptyScene(symbol: "camera")
                        Text("Camera Unavailable")
                    } description: { Text("Compare the letters on both devices instead.") }
                } else {
                    SyncScanner(found: { code in
                        sync.approve(scanned: code) { [haptics = browser.haptics] in haptics.play(.tap) }
                        dismiss()
                    }, failed: { failed = true }).ignoresSafeArea(edges: .bottom)
                }
            }
            .settingsPage("Scan Code")
            .toolbar { ToolbarItem(placement: .cancellationAction) { BrowserControl(dismissing: "Cancel") { dismiss() } } }
        }
    }
}

// MARK: - Ways to sign in

private extension SyncAccount.Method {
    var title: String {
        switch self {
        case .passkey: "Passkey"
        case .provider(let provider): provider.title
        }
    }
    var symbol: String { self == .passkey ? "person.badge.key" : "apple.logo" }
    /// What the system has no symbol for.
    var mark: String? {
        switch self {
        case .provider(.google): "GoogleMark"
        case .provider(.github): "GitHubMark"
        default: nil
        }
    }
}

/// A row for each way to sign in that the service offers now.
struct SyncMethods: View {
    @Environment(\.syncSignIn) private var system
    let sync: SyncModel
    var title: (String) -> String = { "Continue with " + $0 }
    var only: [SyncAccount.Method]?
    let choose: (SyncAccount.Method, SyncSignIn) -> Void

    var body: some View {
        ForEach(only ?? [.passkey] + (sync.methods?.providers ?? []).map { .provider($0) }, id: \.self) { method in
            SyncButton(title(method.title), systemImage: method.symbol, mark: method.mark, sync: sync) {
                if let system { choose(method, system) }
            }
        }
        .task { await sync.loadMethods() }
    }
}

/// An address, then the code that was sent to it.
struct SyncEmailFields: View {
    let sync: SyncModel
    let attaching: Bool
    @State private var address = ""
    @State private var code = ""

    var body: some View {
        if let sent = sync.emailChallenge, sent.attaching == attaching {
            LabeledContent("Code Sent To", value: sent.address)
            HStack {
                TextField("Code", text: $code).keyboardType(.numberPad).textContentType(.oneTimeCode)
                    .accessibilityIdentifier("Email code").onSubmit(enter)
                BrowserControl(dismissing: "Use another address") {
                    code = ""
                    sync.forgetCode()
                }
                SyncControl(name: "Continue", sync: sync) {
                    BrowserControl(title: $0, symbol: "checkmark", feedback: .silent, action: enter)
                        .disabled(code.filter(\.isNumber).count < 6)
                }
            }
        } else if attaching || sync.methods?.email == true {
            HStack {
                Label { TextField("Email address", text: $address) } icon: { Image(systemName: "envelope").accessibilityHidden(true) }
                    .keyboardType(.emailAddress).textContentType(.emailAddress)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .onSubmit(send)
                SyncControl(name: "Send code", sync: sync) {
                    BrowserControl(title: $0, symbol: "paperplane", feedback: .silent, action: send)
                        .disabled(!address.contains("@"))
                }
            }
        }
    }

    private func send() {
        guard address.contains("@") else { return }
        code = ""
        sync.begin(at: "Send code")
        sync.sendCode(to: address, attaching: attaching)
    }
    private func enter() {
        address = ""
        sync.begin(at: "Continue")
        sync.enter(code: code)
    }
}

/// For a Xenon Sync server someone runs themselves.
struct SyncServerSheet: View {
    @Environment(\.dismiss) private var dismiss
    let sync: SyncModel
    @State private var address = ""
    @State private var email = ""
    @State private var password = ""
    @State private var problem: String?

    var body: some View {
        NavigationStack {
            Form {
                SyncMessages(sync: sync)
                Section {
                    Group {
                        TextField("https://sync.example.com", text: $address).keyboardType(.URL).textContentType(.URL)
                            .accessibilityLabel("Server address").onChange(of: address) { problem = nil }
                        TextField("Email address", text: $email).keyboardType(.emailAddress).textContentType(.username)
                            .accessibilityIdentifier("Server email")
                        SecureField("Password", text: $password).textContentType(.password)
                    }
                    .disabled(sync.work != nil)
                    if let problem { SyncWarning(problem) }
                    SyncButton("Connect", systemImage: "link", sync: sync) {
                        start { sync.connect(to: $0, email: email, password: password, name: UIDevice.current.name) }
                        password = ""
                    }
                    .disabled(sync.work == nil && (address.isEmpty || email.isEmpty || password.isEmpty))
                    SyncButton("Ask Another Device", systemImage: "ipad.and.iphone", sync: sync) {
                        start { sync.askAnotherDevice(of: $0, email: email, name: UIDevice.current.name) }
                    }
                    .disabled(sync.work == nil && (address.isEmpty || email.isEmpty))
                } header: {
                    SettingHelpLabel(title: "Your Server", explanation: "For people who run Xenon Sync themselves. Everyone else can close this page.")
                }
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            }
            .settingsPage(SettingsPage.Control.useYourOwnServer)
            .toolbar { ToolbarItem(placement: .cancellationAction) { BrowserControl(dismissing: "Close") { dismiss() } } }
        }
    }

    private func start(_ connect: (SyncService) -> Void) {
        do { connect(try SyncService.custom(typed: address)) } catch {
            problem = error == .insecure ? "Use an https address. Over http, others could read your sign-in." : "Enter the server’s full https address."
        }
    }
}

// MARK: - System screens

private extension EnvironmentValues { @Entry var syncSignIn: SyncSignIn? }

#if DEBUG || XENON_DEV
extension EnvironmentValues { @Entry var syncPreview: SyncPreview? }
#endif

private struct SyncSignInHost: ViewModifier {
    @Environment(\.authorizationController) private var passkeys
    @Environment(\.webAuthenticationSession) private var pages
    let sync: SyncModel
    #if DEBUG || XENON_DEV
    @Environment(\.syncPreview) private var preview
    @State private var simulated = SimulatedSignIn()
    #endif

    private var system: SyncSignIn {
        #if DEBUG || XENON_DEV
        if sync.hosted == .simulated { return simulated.signIn(using: preview) }
        #endif
        return SyncSignInScreens(passkeys: passkeys, pages: pages).signIn
    }

    func body(content: Content) -> some View {
        content.environment(\.syncSignIn, system)
        #if DEBUG || XENON_DEV
            .simulatedSignIn(simulated)
        #endif
    }
}

extension View {
    func syncSignIn(_ sync: SyncModel) -> some View { modifier(SyncSignInHost(sync: sync)) }
}

// MARK: - Leaving

/// Three ways out that must not be mistaken for each other.
enum SyncDeparture: Identifiable {
    case disconnect, startOver, delete
    var id: Self { self }

    var title: String {
        switch self {
        case .disconnect: "Disconnect this profile?"
        case .startOver: "Erase everything in this account?"
        case .delete: "Delete this account?"
        }
    }
    var action: String {
        switch self {
        case .disconnect: SettingsPage.Control.disconnect
        case .startOver: SettingsPage.Control.eraseAccountData
        case .delete: SettingsPage.Control.deleteAccount
        }
    }
    @MainActor func message(_ sync: SyncModel) -> String {
        switch self {
        case .disconnect:
            if sync.server != nil {
                "This device erases its keys. The account and its data stay on your server."
            } else if let overview = sync.overview, overview.devices.count < 2, overview.kit != .confirmed {
                "No other device and no checked recovery kit opens this account. If you disconnect, its data is lost for good."
            } else {
                "This device erases its keys. The account keeps its data, and another device or your recovery kit can connect it again."
            }
        case .startOver:
            "The service erases the account’s data, restore points and keys, and disconnects every device. Your ways to sign in stay. This can’t be undone."
        case .delete:
            "The service erases the account, its data and every way to sign in, and disconnects every device. This can’t be undone."
        }
    }
}

private struct SyncDepartureDialog: ViewModifier {
    @Environment(BrowserStore.self) private var browser
    @Binding var leaving: SyncDeparture?
    let sync: SyncModel

    func body(content: Content) -> some View {
        content.confirmationDialog(leaving?.title ?? "", isPresented: Binding(get: { leaving != nil }, set: { if !$0 { leaving = nil } }),
                                   titleVisibility: .visible, presenting: leaving) { way in
            Button(way.action + ", Keep Bookmarks Here", role: .destructive) { leave(way, removing: false) }
            Button(way.action + ", Delete Bookmarks Here", role: .destructive) { leave(way, removing: true) }
        } message: { Text($0.message(sync)) }
    }

    private func leave(_ way: SyncDeparture, removing: Bool) {
        let browser = browser
        let finally: @MainActor () async -> Void = {
            if removing { await browser.library.removeAllBookmarks() }
            browser.haptics.play(.discard)
        }
        if way == .disconnect {
            sync.stop()
            sync.begin(at: way.action)
            sync.disconnect(finally: finally)
        } else {
            sync.erase(deletingAccount: way == .delete, finally: finally)
        }
    }
}

extension View {
    func syncDeparture(_ leaving: Binding<SyncDeparture?>, sync: SyncModel) -> some View {
        modifier(SyncDepartureDialog(leaving: leaving, sync: sync))
    }
    /// Shows a new kit until someone has it, `unless` the guide already does.
    func syncKit(_ sync: SyncModel, unless guided: Bool = false) -> some View {
        sheet(isPresented: Binding(get: { sync.kit != nil && !guided }, set: { if !$0 { sync.putKitAway() } })) {
            SyncKitSheet(sync: sync).nestedSheet()
        }
    }
}

// MARK: - Recovery kit

private extension SyncAccount.Overview.Kit {
    var title: String {
        switch self {
        case .none: "None"
        case .unconfirmed: "Not Checked"
        case .confirmed: "Checked"
        }
    }
}

private struct SyncKitPage: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(BrowserStore.self) private var browser
    let sync: SyncModel
    @State private var replacing = false

    var body: some View {
        Form {
            SyncMessages(sync: sync)
            Section {
                LabeledContent {
                    Text(sync.overview?.kit.title ?? "")
                } label: {
                    SettingHelpLabel(title: SettingsPage.Control.recoveryKit, explanation: "Without any of your devices, only this kit opens your data. Nobody can make you another one.")
                }
                if sync.overview?.kit == .unconfirmed {
                    SettingsLink(id: "Check Saved Kit") { SyncKitEntry(sync: sync) } label: {
                        Label("Check Saved Kit", systemImage: "checkmark.seal")
                    }
                }
                SyncButton("Make New Kit", systemImage: "doc.badge.plus", sync: sync) { replacing = true }
            }
        }
        .settingsPage(SettingsPage.Control.recoveryKit)
        .confirmationDialog("Make a new recovery kit?", isPresented: $replacing, titleVisibility: .visible) {
            Button("Make New Kit") { sync.replaceKit { [haptics = browser.haptics] in haptics.play(.tap) } }
        } message: { Text("The present kit stops working.") }
        .syncKit(sync)
        .onChange(of: sync.stage) { _, stage in if stage != .connected { dismiss() } }
    }
}

private struct SyncKitSheet: View {
    @Environment(\.browserTheme) private var theme
    let sync: SyncModel

    var body: some View { SyncGuide(sync: sync, start: .kit).browserPalette(theme).interactiveDismissDisabled() }
}

/// The page that checks a kit saved earlier.
private struct SyncKitEntry: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(BrowserStore.self) private var browser
    let sync: SyncModel
    @State private var text = ""

    var body: some View {
        Form {
            SyncMessages(sync: sync)
            Section {
                SyncKitFields(text: $text, submit: check)
            } header: {
                SettingHelpLabel(title: "Saved Copy", explanation: "Open or paste the copy you saved. It counts as checked once it opens your account.")
            }
        }
        .settingsPage("Check Saved Kit")
        .hidesKeyboard()
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                SyncControl(name: "Check", sync: sync) {
                    BrowserControl(title: $0, symbol: "checkmark", feedback: .actionOwned, action: check).disabled(text.isEmpty)
                }
            }
        }
        .onChange(of: sync.overview?.kit) { _, kit in if kit == .confirmed { dismiss() } }
        .onChange(of: sync.stage) { dismiss() }
        .onDisappear { text = "" }
    }

    private func check() {
        sync.begin(at: "Check")
        sync.confirmKit(text) { [haptics = browser.haptics] in haptics.play(.tap) }
    }
}

/// A saved kit, from its file or pasted. A complete one goes to `submit` at once.
struct SyncKitFields: View {
    @Binding var text: String
    let submit: () -> Void
    @State private var opening = false
    @State private var unreadable = false
    @FocusState private var typing: Bool

    var body: some View {
        Button("Open File", systemImage: "folder") { opening = true }
            .fileImporter(isPresented: $opening, allowedContentTypes: [.plainText]) { picked in
                guard case .success(let url) = picked else { return }
                Task {
                    let read = await Self.read(url)
                    unreadable = read == nil
                    guard let read else { return }
                    text = read
                    submit()
                }
            }
        if unreadable { SyncWarning("That file couldn’t be read.") }
        TextField("Or paste the kit here", text: $text, axis: .vertical).lineLimit(4...8)
            .font(.callout.monospaced()).multilineTextAlignment(.leading)
            .textInputAutocapitalization(.never).autocorrectionDisabled().privacySensitive()
            .accessibilityLabel("Recovery kit")
            .focused($typing)
            .onChange(of: text) { old, new in
                guard let kit = RecoveryKit(new), kit != RecoveryKit(old) else { return }
                typing = false
                submit()
            }
    }

    static func read(_ url: URL) async -> String? {
        await Task.detached {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
            defer { try? file.close() }
            let limit = 10 * 1024
            guard let data = try? file.read(upToCount: limit + 1), data.count <= limit else { return nil }
            return String(data: data, encoding: .utf8)
        }.value
    }
}

struct SyncFile: FileDocument {
    static let readableContentTypes = [UTType.plainText, .json]
    let data: Data

    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws { data = configuration.file.regularFileContents ?? Data() }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: data) }
}

private struct SyncExportButton: View {
    let sync: SyncModel
    @State private var file: SyncFile?
    @State private var asking = false

    var body: some View {
        SyncButton(SettingsPage.Control.exportAccountData, systemImage: "square.and.arrow.up", sync: sync) { asking = true }
            .confirmationDialog("Export account data?", isPresented: $asking, titleVisibility: .visible) {
                Button("Export") { sync.export { file = SyncFile(data: $0) } }
            } message: { Text("The file isn’t encrypted. Anyone who gets it can read what is in it.") }
            .fileExporter(isPresented: Binding(get: { file != nil }, set: { if !$0 { file = nil } }), document: file,
                          contentType: .json, defaultFilename: "Xenon Account Data") { _ in file = nil }
    }
}

// MARK: - Devices

private struct SyncDevices: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(BrowserStore.self) private var browser
    let sync: SyncModel
    @State private var removing: SyncAccount.Overview.Device?
    @State private var renaming: SyncAccount.Overview.Device?
    @State private var name = ""

    var body: some View {
        Form {
            SyncMessages(sync: sync)
            Section {
                ForEach(sync.overview?.devices ?? []) { device in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(device.name ?? "Unknown Device")
                            if let detail = detail(device) { Text(detail).font(.subheadline).foregroundStyle(.secondary) }
                            if device.name == nil { SyncWarning("Not confirmed as yours.").font(.subheadline) }
                        }
                        Spacer()
                        if let current = device.name {
                            SyncControl(name: "Rename " + device.id, sync: sync) { control in
                                BrowserControl(title: "Rename " + current, symbol: "pencil") {
                                    sync.begin(at: control)
                                    name = current
                                    renaming = device
                                }
                            }
                        }
                        if !device.isThis {
                            SyncControl(name: "Remove " + device.id, sync: sync) { control in
                                BrowserControl(confirming: "Remove " + (device.name ?? "unknown device")) {
                                    sync.begin(at: control)
                                    removing = device
                                }
                                .foregroundStyle(.red)
                            }
                        }
                    }
                    .accessibilityElement(children: .contain)
                }
            }
        }
        .settingsPage(SettingsPage.Control.devices)
        .alert("Rename Device", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } }), presenting: renaming) { device in
            TextField("Name", text: $name)
            Button("Rename") { sync.rename(device.id, to: name) { [haptics = browser.haptics] in haptics.play(.tap) } }.disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Remove \(removing?.name ?? "this device")?",
                            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            titleVisibility: .visible, presenting: removing) { device in
            Button("Remove", role: .destructive) { sync.remove(device: device.id) { [haptics = browser.haptics] in haptics.play(.discard) } }
        } message: { _ in
            Text("It loses access at once and can’t read anything new. What it already copied stays on it. You get a new recovery kit, and the present one stops working.")
        }
        .syncKit(sync)
        .task {
            await sync.refresh()
            await sync.loadInventory()
        }
        .onChange(of: sync.stage) { _, stage in if stage != .connected { dismiss() } }
    }

    private func detail(_ device: SyncAccount.Overview.Device) -> String? {
        if device.isThis { return "This Device" }
        guard let activity = sync.inventory?.activityByDevice[device.id] else { return nil }
        return activity.online ? "Online" : activity.lastSeen.map { "Last seen " + $0.formatted(.relative(presentation: .named)) }
    }
}

// MARK: - Managing

/// What a sign-in manages: the ways in, the address, and erasing. It never opens the encrypted data.
private struct SyncManagement: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(BrowserStore.self) private var browser
    @Environment(\.browserAnimation) private var motion
    let sync: SyncModel
    @State private var leaving: SyncDeparture?
    @State private var removing: SyncAccount.Removal?

    var body: some View {
        Form {
            SyncMessages(sync: sync)
            if let inventory = sync.inventory {
                methods(inventory)
                email(inventory)
                Section("Data") {
                    LabeledContent("Newest Restore Point", value: inventory.newestPoint?.formatted(date: .abbreviated, time: .shortened) ?? "None")
                    if let overview = sync.overview {
                        LabeledContent("Devices", value: "\(overview.devices.count) of \(inventory.deviceLimit)")
                    }
                    SyncButton(SettingsPage.Control.eraseAccountData, systemImage: "eraser", role: .destructive, sync: sync) { leaving = .startOver }.listItemTint(.red)
                    SyncButton(SettingsPage.Control.deleteAccount, systemImage: "trash", role: .destructive, sync: sync) { leaving = .delete }.listItemTint(.red)
                }
            } else {
                Section {
                    SyncMethods(sync: sync) { method, system in sync.signIn(with: method, creating: false, using: system) }
                    SyncEmailFields(sync: sync, attaching: false)
                } header: {
                    SettingHelpLabel(title: "Sign In to Manage", explanation: "Changing the account takes a sign-in of its own, even on a connected device.")
                }
            }
        }
        .animation(motion, value: sync.inventory)
        .settingsPage(SettingsPage.Control.signInAndData)
        .hidesKeyboard()
        .task { await sync.loadInventory() }
        .syncDeparture($leaving, sync: sync)
        .modifier(SyncConfirmation(sync: sync))
        .syncSignIn(sync)
        .confirmationDialog("Remove this way to sign in?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            titleVisibility: .visible, presenting: removing) { method in
            Button("Remove", role: .destructive) { sync.remove(method) { [haptics = browser.haptics] in haptics.play(.discard) } }
        } message: { _ in Text("Your data and devices stay. You can’t sign in this way anymore.") }
        .onChange(of: sync.stage) { dismiss() }
    }

    private func methods(_ inventory: SyncAccount.Inventory) -> some View {
        Section("Sign-In Methods") {
            ForEach(inventory.passkeys) { passkey in
                row("Passkey", detail: passkey.created.formatted(date: .abbreviated, time: .omitted), .passkey(passkey.id), inventory)
            }
            ForEach(inventory.providers) { row($0.title, detail: nil, .provider($0), inventory) }
            SyncMethods(sync: sync, title: { "Add " + $0 }, only: addable(inventory)) { method, system in sync.add(method, using: system) }
        }
    }

    private func addable(_ inventory: SyncAccount.Inventory) -> [SyncAccount.Method] {
        [.passkey] + (sync.methods?.providers ?? []).filter { !inventory.providers.contains($0) }.map { .provider($0) }
    }

    private func row(_ title: String, detail: String?, _ removal: SyncAccount.Removal, _ inventory: SyncAccount.Inventory) -> some View {
        HStack {
            LabeledContent(title, value: detail ?? "")
            // The last one stays, or nobody could sign in again.
            if inventory.strongMethods > 1 {
                remove(title, removal)
            }
        }
    }

    private func email(_ inventory: SyncAccount.Inventory) -> some View {
        Section {
            if inventory.email {
                HStack {
                    LabeledContent("Email Address", value: "Added")
                    remove("email address", .email)
                }
            }
            SyncEmailFields(sync: sync, attaching: true)
        } header: {
            SettingHelpLabel(title: "Email", explanation: "A code sent to this address signs in for 15 minutes. It can’t change the account. A new address replaces the present one.")
        }
    }

    private func remove(_ title: String, _ removal: SyncAccount.Removal) -> some View {
        SyncControl(name: "Remove \(removal)", sync: sync) { control in
            BrowserControl(confirming: "Remove " + title) {
                sync.begin(at: control)
                removing = removal
            }
            .foregroundStyle(.red)
        }
    }
}

/// A sensitive change waits for a sign-in from the last minutes.
struct SyncConfirmation: ViewModifier {
    @Environment(\.syncSignIn) private var system
    let sync: SyncModel

    func body(content: Content) -> some View {
        content.confirmationDialog("Confirm it’s you", isPresented: Binding(get: { sync.needsConfirmation }, set: { shown in
            // A tap outside cancels. A chosen method has started its sign-in by the next turn.
            if !shown { Task { if sync.work == nil { sync.cancelConfirmation() } } }
        }),
                                   titleVisibility: .visible) {
            ForEach(methods, id: \.self) { method in
                Button("Continue with " + method.title) { if let system { sync.confirm(with: method, using: system) } }
            }
            Button("Cancel", role: .cancel) { sync.cancelConfirmation() }
        } message: { Text("This change needs a new sign-in.") }
    }

    private var methods: [SyncAccount.Method] {
        guard let inventory = sync.inventory else { return [.passkey] }
        return (inventory.passkeys.isEmpty ? [] : [.passkey]) + inventory.providers.map { .provider($0) }
    }
}
#endif
