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
    /// Someone chose to sign in. Until then nothing is sent.
    @State private var entering = false
    @State private var leaving: SyncDeparture?
    @State private var scanning = false

    var body: some View {
        Form {
            SyncMessages(sync: sync)
            if sync.stage != .connected { Section { profileRow } }
            switch sync.stage {
            case .loading: Section { ProgressView().frame(maxWidth: .infinity) }
            case .locked:
                Section {
                    SyncWarning("This account’s keys can’t be read. Unlock this device and try again.")
                    Button("Try Again", systemImage: "arrow.clockwise") { Task { await sync.load() } }
                }
            case .signedOut: signedOut
            case .signedIn(let vault): signedIn(vault)
            case .waiting(let offer, let isFull): waiting(offer, isFull: isFull)
            case .comparing(let phrase): comparing(phrase)
            case .connected: connected
            }
            #if DEBUG || XENON_DEV
            environment
            #endif
        }
        .animation(motion, value: sync.stage)
        .animation(motion, value: sync.work)
        .animation(motion, value: sync.requests)
        .animation(motion, value: entering)
        .task(id: ObjectIdentifier(sync)) { await sync.watch() }
        .syncDeparture($leaving, sync: sync)
        .syncKit(sync)
        .syncSignIn(sync)
        .sheet(isPresented: $scanning) { SyncScannerSheet(sync: sync).browserPalette(theme) }
        .onChange(of: sync.stage) { _, stage in if stage != .signedOut { entering = false } }
    }

    /// The page changes the account of this window's profile, and says which one that is.
    private var profileRow: some View {
        LabeledContent {
            Text(profiles.identity(browser.profile.id).name)
        } label: {
            SettingHelpLabel(title: "Profile", explanation: "Each profile connects its own Xenon Account, or none. Browsing works the same without one.")
        }
    }

    // MARK: Signing in

    @ViewBuilder private var signedOut: some View {
        if !entering {
            Section {
                Button(SettingsPage.Control.signInOrCreateAccount, systemImage: "person.badge.plus") { entering = true }
                    .accessibilityIdentifier("Sign in or create account")
            }
        }
        if entering {
            Section("Sign In") {
                SyncMethods(sync: sync) { method, system in sync.signIn(with: method, creating: false, using: system) }
                SyncEmailFields(sync: sync, attaching: false)
            }
            Section {
                SyncMethods(sync: sync, title: { "Create with " + $0 }, only: [.passkey]) { method, system in
                    sync.signIn(with: method, creating: true, using: system)
                }
            } header: {
                SettingHelpLabel(title: "New Account", explanation: "No email address is needed. You can add one later to sign in with a code. Apple, Google and GitHub also create an account the first time.")
            }
            SyncServerFields(sync: sync)
        }
    }

    // MARK: Joining

    @ViewBuilder private func signedIn(_ vault: SyncAccount.Inventory.Vault) -> some View {
        switch vault {
        case .empty:
            Section {
                Button("Set Up on This Device", systemImage: "key") { sync.setUp(name: deviceName) }
                    .accessibilityIdentifier("Set up account")
            } header: {
                SettingHelpLabel(title: "New Account", explanation: "This device makes the keys that encrypt your data. You then save a recovery kit. Without it, losing your devices means losing your data.")
            }
            .disabled(sync.work != nil)
        case .ready, .rotate:
            Section {
                Button("Ask Another Device", systemImage: "ipad.and.iphone") { sync.askAnotherDevice(name: deviceName) }
                NavigationLink {
                    SyncKitEntry(sync: sync, title: "Use Recovery Kit", purpose: .recover(name: deviceName))
                } label: { Label("Use Recovery Kit", systemImage: "doc.text") }
            } header: {
                SettingHelpLabel(title: "Unlock Your Data", explanation: "Signing in doesn’t open your encrypted data. A connected device or your recovery kit does.")
            }
            .disabled(sync.work != nil)
        case .erasing:
            Section { SyncWarning("This account’s earlier data is still being erased. Try again later.") }
        }
        Section {
            manage
            Button("Sign Out", systemImage: "rectangle.portrait.and.arrow.right") { sync.signOut() }
        }
    }

    /// The system gives every app the kind of device, not the name someone chose.
    private var deviceName: String {
        let device = UIDevice.current.name
        return profiles.hasAlternatives ? "\(device) (\(profiles.identity(browser.profile.id).name))" : device
    }

    @ViewBuilder private func waiting(_ offer: SyncAccount.PairingOffer, isFull: Bool) -> some View {
        Section {
            if let code = offer.code { SyncQRCode(text: code) }
            SyncPhrase(phrase: offer.phrase)
            if isFull { SyncWarning("This account has no room for another device. Remove one, and this request goes on.") }
            LabeledContent("Ends In") { Text(timerInterval: Date.now...max(.now, offer.expires)).monospacedDigit() }
            Button("Cancel Request", systemImage: "xmark", role: .destructive) { sync.abandonPairing() }.listItemTint(.red)
        } header: {
            SettingHelpLabel(title: "Approve on Another Device", explanation: "Open Xenon Sync on a device that is already connected. Scan this code there, or approve the request that shows the same words.")
        }
    }

    private func comparing(_ phrase: String) -> some View {
        Section {
            SyncPhrase(phrase: phrase)
            Button("They Match", systemImage: "checkmark") { sync.acceptKey() }
            Button("They Don’t Match", systemImage: "xmark", role: .destructive) { sync.abandonPairing(mismatch: true) }.listItemTint(.red)
        } header: {
            SettingHelpLabel(title: "Compare with the Other Device", explanation: "The device that approved shows the same words. Different words mean that someone else answered.")
        }
        .disabled(sync.work != nil)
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
                NavigationLink { SyncDevices(sync: sync) } label: {
                    LabeledContent { Text(sync.overview.map { "\($0.devices.count)" } ?? "") } label: {
                        Label(SettingsPage.Control.devices, systemImage: "laptopcomputer.and.iphone")
                    }
                }
                NavigationLink { SyncKitPage(sync: sync) } label: {
                    LabeledContent { Text(sync.overview?.kit.title ?? "") } label: { Label(SettingsPage.Control.recoveryKit, systemImage: "doc.text") }
                }
                manage
                SyncExportButton(sync: sync)
            }
            Button(SettingsPage.Control.disconnect, systemImage: "xmark.circle", role: .destructive) { leaving = .disconnect }.listItemTint(.red)
                .accessibilityIdentifier("Disconnect account")
                .disabled(sync.work == .leaving)
        }
    }

    private var accountName: String { sync.profile?.name ?? "Account" }

    private var manage: some View {
        NavigationLink { SyncManagement(sync: sync) } label: { Label(SettingsPage.Control.signInAndData, systemImage: "person.badge.key") }
    }

    @ViewBuilder private var notices: some View {
        if sync.accessLost {
            Section {
                SyncWarning("This device has no access to the account anymore. Disconnect, then sign in to join again.")
                Button("Check Again", systemImage: "arrow.clockwise") { sync.retryAccess() }.disabled(sync.work != nil)
            }
        } else if let overview = sync.overview {
            if overview.needsNewKeys {
                Section {
                    SyncWarning("A device was removed. Change the keys so it can’t read anything new. You get a new recovery kit.")
                    Button("Change Keys", systemImage: "key.2.on.ring") { sync.changeKeys { [haptics = browser.haptics] in haptics.play(.tap) } }.disabled(sync.work != nil)
                }
            } else if overview.kit != .confirmed {
                Section { SyncWarning("No checked recovery kit. If you lose your devices now, your data is lost.") }
            }
        }
    }

    @ViewBuilder private var joining: some View {
        if let phrase = sync.sharedPhrase {
            Section {
                SyncPhrase(phrase: phrase)
                Button("Done", systemImage: "checkmark") { sync.putPhraseAway() }
            } header: {
                SettingHelpLabel(title: "Compare with the New Device", explanation: "The new device shows the same words. If they differ, choose They Don’t Match there and remove the device here.")
            }
        }
        if !sync.requests.isEmpty {
            Section {
                ForEach(sync.requests) { request in
                    VStack(alignment: .leading, spacing: 8) {
                        if let name = request.name { Text(name).font(.headline) }
                        SyncPhrase(phrase: request.phrase)
                        HStack {
                            BrowserControl(title: "Approve", symbol: "checkmark", feedback: .actionOwned) {
                                sync.answer(request, approving: true) { [haptics = browser.haptics] in haptics.play(.tap) }
                            }
                                .foregroundStyle(theme.tint)
                            BrowserControl(title: "Decline", symbol: "xmark", feedback: .actionOwned) {
                                sync.answer(request, approving: false) { [haptics = browser.haptics] in haptics.play(.discard) }
                            }
                                .foregroundStyle(.red)
                        }
                    }
                    .accessibilityElement(children: .contain)
                }
                if SyncScanner.isSupported, sync.server == nil {
                    Button("Scan Its Code", systemImage: "qrcode.viewfinder") { scanning = true }
                }
            } header: {
                SettingHelpLabel(title: "Asks to Join", explanation: "Approve only a device you hold, and only if it shows these words. It can then read everything in the account.")
            }
            .disabled(sync.work != nil)
        }
    }

    #if DEBUG || XENON_DEV
    /// Development only. The addresses change together, and only while no profile has an account.
    private var environment: some View {
        Section("Development") {
            Picker("Service", selection: Binding(get: { sync.hosted }, set: { service in
                entering = false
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

/// What is under way, and what went wrong with the last thing.
private struct SyncMessages: View {
    @EnvironmentObject private var profiles: BrowserProfiles
    @EnvironmentObject private var scene: BrowserScene
    let sync: SyncModel

    var body: some View {
        if let work = sync.work {
            Section {
                HStack {
                    ProgressView().padding(.trailing, 4)
                    Text(work.title)
                    Spacer()
                    if work != .leaving { BrowserControl(dismissing: "Stop") { sync.stop() } }
                }
                .accessibilityElement(children: .contain)
            }
        } else if let other = sync.takenBy.flatMap(profiles.resolve) {
            Section {
                SyncWarning("The profile \(other.name) already uses this account. An account connects to one profile on each device.")
                Button("Switch to \(other.name)", systemImage: "arrow.left.arrow.right") {
                    sync.dismissProblem()
                    Task { await scene.select(other.id) }
                }
            }
        } else if let message = sync.problem?.message ?? sync.ending?.message
                    ?? (sync.leftUntold ? "This device erased its keys, but the account couldn’t be told. Remove this device from another one." : nil) {
            Section {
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
        case .mismatch: "The words didn’t match, so this device didn’t join. Ask again."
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

/// The words two devices compare.
private struct SyncPhrase: View {
    let phrase: String

    var body: some View {
        Text(phrase).font(.title3.weight(.semibold).monospaced()).textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityLabel("Words to compare: " + phrase)
    }
}

private struct SyncQRCode: View {
    let text: String
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image { Image(uiImage: image).interpolation(.none).resizable().scaledToFit() } else { Color.clear }
        }
        .frame(width: 200, height: 200)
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
                    } description: { Text("Compare the words on both devices instead.") }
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
    var symbol: String {
        switch self {
        case .passkey: "person.badge.key"
        case .provider(.apple): "apple.logo"
        case .provider(.google): "g.circle"
        case .provider(.github): "chevron.left.forwardslash.chevron.right"
        }
    }
}

/// A row for each way to sign in that the service offers now.
private struct SyncMethods: View {
    @Environment(\.syncSignIn) private var system
    let sync: SyncModel
    var title: (String) -> String = { "Continue with " + $0 }
    var only: [SyncAccount.Method]?
    let choose: (SyncAccount.Method, SyncSignIn) -> Void

    var body: some View {
        ForEach(only ?? [.passkey] + (sync.methods?.providers ?? []).map { .provider($0) }, id: \.self) { method in
            Button(title(method.title), systemImage: method.symbol) {
                if let system { choose(method, system) }
            }
        }
        .disabled(sync.work != nil)
        .task { await sync.loadMethods() }
    }
}

/// An address, then the code that was sent to it.
private struct SyncEmailFields: View {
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
                BrowserControl(title: "Continue", symbol: "checkmark", feedback: .silent, action: enter)
                    .disabled(code.filter(\.isNumber).count < 6 || sync.work != nil)
            }
        } else if attaching || sync.methods?.email == true {
            HStack {
                Label { TextField("Email address", text: $address) } icon: { Image(systemName: "envelope").accessibilityHidden(true) }
                    .keyboardType(.emailAddress).textContentType(.emailAddress)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .onSubmit(send)
                BrowserControl(title: "Send code", symbol: "paperplane", feedback: .silent, action: send)
                    .disabled(!address.contains("@") || sync.work != nil)
            }
        }
    }

    private func send() {
        guard address.contains("@") else { return }
        code = ""
        sync.sendCode(to: address, attaching: attaching)
    }
    private func enter() {
        address = ""
        sync.enter(code: code)
    }
}

/// For a Xenon Sync server someone runs themselves.
private struct SyncServerFields: View {
    @Environment(BrowserStore.self) private var browser
    let sync: SyncModel
    @State private var isShown = false
    @State private var address = ""
    @State private var email = ""
    @State private var password = ""
    @State private var problem: String?

    var body: some View {
        Section {
            DisclosureGroup(isExpanded: $isShown) {
                TextField("https://sync.example.com", text: $address).keyboardType(.URL).textContentType(.URL)
                    .accessibilityLabel("Server address").onChange(of: address) { problem = nil }
                TextField("Email address", text: $email).keyboardType(.emailAddress).textContentType(.username)
                    .accessibilityIdentifier("Server email")
                SecureField("Password", text: $password).textContentType(.password)
                if let problem { SyncWarning(problem) }
                Button("Connect", systemImage: "link") {
                    start { sync.connect(to: $0, email: email, password: password, name: UIDevice.current.name) }
                    password = ""
                }
                .disabled(address.isEmpty || email.isEmpty || password.isEmpty)
                Button("Ask Another Device", systemImage: "ipad.and.iphone") {
                    start { sync.askAnotherDevice(of: $0, email: email, name: UIDevice.current.name) }
                }
                .disabled(address.isEmpty || email.isEmpty)
            } label: { Text(SettingsPage.Control.useYourOwnServer) }
            .textInputAutocapitalization(.never).autocorrectionDisabled()
        }
        .disabled(sync.work != nil)
    }

    private func start(_ connect: (SyncService) -> Void) {
        do { connect(try SyncService.custom(typed: address)) } catch {
            problem = error == .insecure ? "Use an https address. Over http, others could read your sign-in." : "Enter the server’s full https address."
        }
    }
}

// MARK: - System screens

private extension EnvironmentValues { @Entry var syncSignIn: SyncSignIn? }

private struct SyncSignInHost: ViewModifier {
    @Environment(\.authorizationController) private var passkeys
    @Environment(\.webAuthenticationSession) private var pages
    let sync: SyncModel
    #if DEBUG || XENON_DEV
    @State private var simulated = SimulatedSignIn()
    #endif

    private var system: SyncSignIn {
        #if DEBUG || XENON_DEV
        if sync.hosted == .simulated { return simulated.signIn }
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

private extension View {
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
        if way == .disconnect { sync.disconnect(finally: finally) } else {
            sync.erase(deletingAccount: way == .delete, finally: finally)
        }
    }
}

private extension View {
    func syncDeparture(_ leaving: Binding<SyncDeparture?>, sync: SyncModel) -> some View {
        modifier(SyncDepartureDialog(leaving: leaving, sync: sync))
    }
    func syncKit(_ sync: SyncModel) -> some View { modifier(SyncKitPresenter(sync: sync)) }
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
                    NavigationLink { SyncKitEntry(sync: sync, title: "Check Saved Kit", purpose: .check) } label: {
                        Label("Check Saved Kit", systemImage: "checkmark.seal")
                    }
                }
                Button("Make New Kit", systemImage: "doc.badge.plus") { replacing = true }.disabled(sync.work != nil)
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

/// Shows a new kit until someone says they have it.
private struct SyncKitPresenter: ViewModifier {
    @Environment(\.browserTheme) private var theme
    let sync: SyncModel

    func body(content: Content) -> some View {
        content.sheet(isPresented: Binding(get: { sync.kit != nil }, set: { if !$0 { sync.putKitAway() } })) {
            SyncKitSheet(sync: sync).browserPalette(theme).interactiveDismissDisabled()
        }
    }
}

private struct SyncKitSheet: View {
    @Environment(\.scenePhase) private var phase
    @Environment(BrowserStore.self) private var browser
    let sync: SyncModel
    @State private var saving = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    // The app switcher keeps a picture of what is on screen.
                    Text(phase == .background ? "" : sync.kit?.text ?? "")
                        .font(.callout.monospaced()).textSelection(.enabled).privacySensitive()
                        .accessibilityIdentifier("Recovery kit text")
                } header: {
                    SettingHelpLabel(title: "Save This Kit", explanation: "Keep it offline. Whoever has it and can sign in to your account can read your data. Xenon shows it only now.")
                }
                Section {
                    Button("Save to Files", systemImage: "folder") { saving = true }
                    Button("Copy", systemImage: "doc.on.doc") {
                        UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier: sync.kit?.text ?? ""]],
                                                      options: [.localOnly: true, .expirationDate: Date.now.addingTimeInterval(120)])
                        browser.haptics.play(.tap)
                    }
                }
                Section {
                    NavigationLink { SyncKitEntry(sync: sync, title: "Check Saved Kit", purpose: .check) } label: {
                        Label("Check Saved Kit", systemImage: "checkmark.seal")
                    }
                }
            }
            .settingsPage(SettingsPage.Control.recoveryKit)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { BrowserControl(dismissing: "Check later") { sync.putKitAway() } }
            }
            .fileExporter(isPresented: $saving, document: SyncFile(data: Data((sync.kit?.text ?? "").utf8)), contentType: .plainText,
                          defaultFilename: "Xenon Recovery Kit") { _ in }
        }
    }
}

/// Reads a kit from a file or from what was typed.
private struct SyncKitEntry: View {
    enum Purpose { case check, recover(name: String) }

    @Environment(\.dismiss) private var dismiss
    @Environment(BrowserStore.self) private var browser
    let sync: SyncModel
    let title: String
    let purpose: Purpose
    @State private var text = ""
    @State private var opening = false
    @State private var unreadable = false

    var body: some View {
        Form {
            SyncMessages(sync: sync)
            Section {
                TextEditor(text: $text).font(.callout.monospaced()).frame(minHeight: 180)
                    .scrollContentBackground(.hidden)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().privacySensitive()
                    .accessibilityLabel("Recovery kit")
                Button("Open File", systemImage: "folder") { opening = true }
                if unreadable { SyncWarning("That file couldn’t be read.") }
            } header: {
                switch purpose {
                case .check:
                    SettingHelpLabel(title: "Saved Copy", explanation: "Use the copy you saved, not the one on screen. The kit counts as saved once its code opens your account.")
                case .recover:
                    SettingHelpLabel(title: "Saved Copy", explanation: "A kit works once. You get a new one right after.")
                }
            }
        }
        .settingsPage(title)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                BrowserControl(title: title, symbol: "checkmark", feedback: .actionOwned) {
                    let confirm: @MainActor () -> Void = { [haptics = browser.haptics] in haptics.play(.tap) }
                    switch purpose {
                    case .check: sync.confirmKit(text, finally: confirm)
                    case .recover(let name): sync.recover(with: text, name: name, finally: confirm)
                    }
                }
                .disabled(text.isEmpty || sync.work != nil)
            }
        }
        .fileImporter(isPresented: $opening, allowedContentTypes: [.plainText]) { picked in
            Task {
                let read = await Task.detached { () -> String? in
                    guard let url = try? picked.get() else { return nil }
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
                    defer { try? file.close() }
                    let limit = 10 * 1024
                    guard let data = try? file.read(upToCount: limit + 1), data.count <= limit else { return nil }
                    return String(data: data, encoding: .utf8)
                }.value
                if let read { text = read }
                unreadable = read == nil && (try? picked.get()) != nil
            }
        }
        .onChange(of: sync.overview?.kit) { _, kit in
            if case .check = purpose, kit == .confirmed { dismiss() }
        }
        .onChange(of: sync.stage) { dismiss() }
        .onDisappear { text = "" }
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
        Button(SettingsPage.Control.exportAccountData, systemImage: "square.and.arrow.up") { asking = true }
            .disabled(sync.work != nil)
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
                            BrowserControl(title: "Rename " + current, symbol: "pencil") {
                                name = current
                                renaming = device
                            }
                        }
                        if !device.isThis {
                            BrowserControl(confirming: "Remove " + (device.name ?? "unknown device")) { removing = device }.foregroundStyle(.red)
                        }
                    }
                    .accessibilityElement(children: .contain)
                }
            }
            .disabled(sync.work != nil)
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
                    Button(SettingsPage.Control.eraseAccountData, systemImage: "eraser", role: .destructive) { leaving = .startOver }.listItemTint(.red)
                    Button(SettingsPage.Control.deleteAccount, systemImage: "trash", role: .destructive) { leaving = .delete }.listItemTint(.red)
                }
                .disabled(sync.work != nil)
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
                BrowserControl(confirming: "Remove " + title) { removing = removal }.foregroundStyle(.red)
            }
        }
        .disabled(sync.work != nil)
    }

    private func email(_ inventory: SyncAccount.Inventory) -> some View {
        Section {
            if inventory.email {
                HStack {
                    LabeledContent("Email Address", value: "Added")
                    BrowserControl(confirming: "Remove email address") { removing = .email }.foregroundStyle(.red)
                }
            }
            SyncEmailFields(sync: sync, attaching: true)
        } header: {
            SettingHelpLabel(title: "Email", explanation: "A code sent to this address signs in for 15 minutes. It can’t change the account. A new address replaces the present one.")
        }
        .disabled(sync.work != nil)
    }
}

/// A sensitive change waits for a sign-in from the last minutes.
private struct SyncConfirmation: ViewModifier {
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
