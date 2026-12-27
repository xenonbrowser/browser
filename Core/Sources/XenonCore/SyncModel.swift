#if XENON_FEATURE_SYNC
import CryptoKit
import Foundation
import Observation

/// What Settings shows of one profile's Xenon Account. The profile owns it, and every window of the profile shares it.
///
/// The keychain, the network and all cryptography run in `SyncAccount`, away from the main actor. Until a person
/// opens the page of a connected profile, nothing here reads or sends anything.
@MainActor @Observable
public final class SyncModel {
    public enum Stage: Equatable, Sendable {
        /// The keychain is still being read.
        case loading
        /// The keychain could not be read, so nobody knows whether there is an account.
        case locked
        case signedOut
        /// Signed in to manage an account that this profile has not joined.
        case signedIn(SyncAccount.Inventory.Vault)
        /// Waits for another device. `isFull` while the account has no place left.
        case waiting(SyncAccount.PairingOffer, isFull: Bool)
        /// Approved. Both devices have to show this phrase.
        case comparing(phrase: String)
        case connected
    }

    /// What is under way. The page shows it and lets the person stop it.
    public enum Work: Equatable, Sendable {
        case signingIn, joining, checking, changing, erasing, exporting, leaving
    }

    /// How a request to join ended without this profile joining.
    public enum Ending: Sendable { case denied, expired, mismatch }

    public private(set) var stage = Stage.loading
    public private(set) var work: Work?
    /// The control that started the work, which shows how it goes.
    public private(set) var origin = ""
    public private(set) var problem: SyncProblem?
    public private(set) var ending: Ending?
    public private(set) var methods: SyncAccount.Methods?
    public private(set) var profile: SyncAccount.Profile?
    public private(set) var overview: SyncAccount.Overview?
    public private(set) var requests: [SyncAccount.PairingRequest] = []
    public private(set) var inventory: SyncAccount.Inventory?
    public private(set) var accessLost = false
    /// A kit that was just made. It is shown until the person has it.
    public private(set) var kit: RecoveryKit?
    /// What the device that was just let in has to show too.
    public private(set) var sharedPhrase: String?
    /// The other profile on this device that has the account someone tried to connect.
    public private(set) var takenBy: String?
    /// A change that waits for the person to prove it is them.
    public private(set) var needsConfirmation = false
    /// The account could not be told that this profile left it.
    public private(set) var leftUntold = false
    /// The custom server this profile is connected to, or nil.
    public private(set) var server: URL?
    public private(set) var emailChallenge: (address: String, challenge: SyncAccount.EmailChallenge, attaching: Bool)?

    public private(set) var hosted: SyncService.Hosted
    private let owner: String
    private let defaults: UserDefaults
    public let connect: @Sendable (SyncService.Hosted, String) -> SyncAccount
    private let pause: @Sendable (Duration) async throws -> Void
    public private(set) var account: SyncAccount
    /// Says which other profile has the account named by a mark.
    public var otherOwner: @MainActor (String) -> String? = { _ in nil }
    /// Asks whoever holds the device to prove that it is theirs, where it can.
    public var authorize: @MainActor (String) async -> Bool = { _ in true }

    /// What is under way. Tests wait for its end.
    private(set) var task: Task<Void, Never>?
    private var revision = 0
    private var confirmed: (@MainActor () async throws -> Void)?

    /// Marks a profile with an account, so that another one can't take the same account and a reinstalled app does
    /// not revive an old one. It names the account by a digest, never by itself.
    private static let markKey = "browser.syncAccount.v1"
    public static func mark(in defaults: UserDefaults) -> String? { defaults.string(forKey: markKey) }

    public init(owner: String, defaults: UserDefaults, hosted: SyncService.Hosted = .production,
                connect: @escaping @Sendable (SyncService.Hosted, String) -> SyncAccount = SyncModel.keychainAccount,
                pause: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        (self.owner, self.defaults, self.hosted, self.connect, self.pause) = (owner, defaults, hosted, connect, pause)
        account = connect(hosted, owner)
    }

    /// The account of `owner`, with its keys in this device's keychain.
    public nonisolated static func keychainAccount(_ hosted: SyncService.Hosted, _ owner: String) -> SyncAccount {
        var transport = SyncTransport.network
        #if DEBUG || XENON_DEV
        if hosted == .simulated { transport = SyncPreview.shared.transport }
        #endif
        return SyncAccount(hosted: hosted, store: .keychain(hosted, owner: owner), transport: transport)
    }

    // MARK: State

    public var isMarked: Bool { Self.mark(in: defaults) != nil }
    /// An account that is signed in but not joined yet also counts as this profile's.
    public private(set) var claimed: String?

    /// Whether this profile has, or is about to have, the account that `mark` names.
    public func has(_ mark: String) -> Bool { claimed == mark || Self.mark(in: defaults) == mark }

    /// Whether switching the service could leave something of the old one behind.
    public var usesService: Bool { isMarked || claimed != nil || work != nil }

    /// Starts over with another service. Nothing of the present one may be left.
    public func use(_ hosted: SyncService.Hosted) {
        guard !usesService, hosted != self.hosted else { return }
        self.hosted = hosted
        account = connect(hosted, owner)
        clear()
        stage = .signedOut
    }

    private func clear() {
        profile = nil
        overview = nil
        requests = []
        inventory = nil
        accessLost = false
        kit = nil
        sharedPhrase = nil
        server = nil
        emailChallenge = nil
        needsConfirmation = false
        confirmed = nil
        claimed = nil
        methods = nil
    }

    private static func mark(_ service: String, _ account: String) -> String {
        SyncCrypto.encode(Data(SHA256.hash(data: Data((service + "\n" + account.lowercased()).utf8))))
    }

    /// Reads what this profile has. Without a mark there is nothing to read.
    public func load() async {
        guard stage == .loading || stage == .locked, work == nil, !isClosed else { return }
        guard isMarked else {
            // Keys without a mark are from an earlier installation of the app.
            await account.discardLeftovers()
            if stage == .loading || stage == .locked { stage = .signedOut }
            return
        }
        let revision = revision
        do {
            let connected = try await account.isConnected
            let server = try await account.server, hasKeys = try await account.hasKeys
            guard revision == self.revision else { return }
            // The app ended after it erased the keys and before it dropped the mark.
            if !hasKeys { defaults.removeObject(forKey: Self.markKey) }
            self.server = server
            stage = connected ? .connected : .signedOut
        } catch { if revision == self.revision { stage = .locked } }
    }

    /// Keeps the open page current. It ends with the page.
    public func watch() async {
        await load()
        var wait = Duration.seconds(3), round = 0
        while !Task.isCancelled {
            switch stage {
            case .waiting:
                await collect()
                wait = min(wait * 1.2, .seconds(15))
            case .connected:
                await refresh(fully: round % 6 == 0)
                round += 1
                wait = .seconds(10)
            default: wait = .seconds(3)
            }
            do { try await pause(wait) } catch { return }
        }
    }

    /// The ways to sign in that the service offers now. Asked once someone chose to sign in, never before.
    public func loadMethods() async {
        guard methods == nil else { return }
        let account = account
        do {
            let found = try await account.methods()
            if account === self.account { methods = found }
        } catch { if account === self.account, work == nil, !(error is CancellationError) { problem = SyncProblem(error) } }
    }

    /// Reads the account as this device sees it. A failure keeps what is on screen, and says so. Who asks to join is
    /// read every time, and the rest only `fully`.
    public func refresh(fully: Bool = true) async {
        guard stage == .connected, work == nil else { return }
        let revision = revision, account = account
        do {
            if server == nil, fully || overview == nil {
                let profile = try await account.profile(), overview = try await account.overview()
                guard revision == self.revision else { return }
                (self.profile, self.overview) = (profile, overview)
            }
            let requests = try await account.pairingRequests()
            guard revision == self.revision else { return }
            self.requests = requests
            accessLost = false
            if problem == .unreachable { problem = nil }
        } catch {
            guard revision == self.revision, !(error is CancellationError) else { return }
            let found = SyncProblem(error)
            if found == .accessLost { (accessLost, requests) = (true, []) } else { problem = found }
        }
    }

    /// Only the name and picture, for the row that leads to the page.
    public func loadProfile() async {
        guard isMarked, profile == nil else { return }
        await load()
        guard stage == .connected, server == nil else { return }
        let revision = revision
        let found = try? await account.profile()
        if revision == self.revision, let found { profile = found }
    }

    /// Ends with its profile. What is still under way counts for nothing.
    public func close() {
        stop()
        revision += 1
        clear()
        stage = .loading
        isClosed = true
    }
    private var isClosed = false

    // MARK: Work

    /// Runs one thing at a time. `stop` or a newer state makes a late result count for nothing.
    private func run(_ work: Work, _ body: @escaping @MainActor () async throws -> Void) {
        guard self.work == nil, !isClosed else { return }
        revision += 1
        let revision = revision
        self.work = work
        (problem, ending, takenBy, leftUntold) = (nil, nil, nil, false)
        task = Task {
            var found: SyncProblem?
            do { try await body() } catch where error is CancellationError || Task.isCancelled {} catch { found = SyncProblem(error) }
            guard revision == self.revision else { return }
            self.work = nil
            task = nil
            if found == .accessLost, stage == .connected { accessLost = true } else { problem = found }
            if stage == .connected, overview == nil { await refresh() }
        }
    }

    /// Names the control about to start work. Work under way keeps its own.
    public func begin(at control: String) { if work == nil { origin = control } }

    /// Gives up waiting. What a service may already have done is found again at the next sign-in.
    public func stop() {
        guard work != nil else { return }
        revision += 1
        task?.cancel()
        task = nil
        work = nil
    }

    /// Whether the work that called this still counts.
    private func still(_ revision: Int) throws {
        guard revision == self.revision else { throw CancellationError() }
    }

    public func dismissProblem() { (problem, ending, takenBy, leftUntold) = (nil, nil, nil, false) }

    // MARK: Signing in

    public func signIn(with method: SyncAccount.Method, creating: Bool, using system: SyncSignIn) {
        run(.signingIn) { [self] in
            let revision = revision
            try await account.signIn(with: method, to: creating ? .create : .enter, using: system)
            try await signedIn(revision)
        }
    }

    public func sendCode(to address: String, attaching: Bool) {
        let address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let send: @MainActor () async throws -> Void = { [self] in
            let revision = revision
            let challenge = try await account.beginEmail(address, attaching: attaching)
            try still(revision)
            emailChallenge = (address, challenge, attaching)
        }
        if attaching { change(.changing, send) } else { run(.signingIn, send) }
    }

    public func enter(code: String) {
        guard let (_, challenge, attaching) = emailChallenge else { return }
        let code = code.filter(\.isNumber)
        run(attaching ? .changing : .signingIn) { [self] in
            let revision = revision
            try await account.finishEmail(challenge, code: code, attaching: attaching)
            try still(revision)
            emailChallenge = nil
            if attaching { inventory = try await account.inventory() } else { try await signedIn(revision) }
        }
    }

    public func forgetCode() { emailChallenge = nil }

    /// Goes on after a sign-in: to managing for a connected profile, and to joining for any other.
    private func signedIn(_ revision: Int) async throws {
        guard let id = await account.signedInAccount else { throw SyncProblem.signInNeeded }
        try still(revision)
        guard stage != .connected else {
            inventory = try await account.inventory()
            return
        }
        let mark = Self.mark(hosted.rawValue, id)
        if let other = otherOwner(mark) {
            await account.signOut()
            try still(revision)
            takenBy = other
            return
        }
        claimed = mark
        let found = try await account.inventory()
        try still(revision)
        // An earlier attempt may have joined without this profile hearing of it. Its kit was never shown.
        if try await account.resumeJoining() {
            joined()
            kit = try await account.replaceKit()
            return
        }
        try still(revision)
        inventory = found
        stage = .signedIn(found.vault)
    }

    /// Leaves an account that was signed in to but not joined, or ends managing one that was.
    public func signOut() {
        stop()
        revision += 1
        inventory = nil
        problem = nil
        if stage != .connected {
            stage = .signedOut
            claimed = nil
        }
        let account = account
        Task { await account.signOut() }
    }

    // MARK: Joining

    private func joined() {
        stage = .connected
        inventory = nil
    }

    /// Joining stores keys, so the profile is marked first and stays marked unless nothing came of it.
    private func join(_ body: @escaping @MainActor (Int) async throws -> RecoveryKit?) {
        run(.joining) { [self] in
            let revision = revision
            defaults.set(claimed, forKey: Self.markKey)
            do {
                let made = try await body(revision)
                // The keys are stored whether or not anyone still waits.
                kit = made
                joined()
            } catch {
                if (try? await account.hasKeys) == false { defaults.removeObject(forKey: Self.markKey) }
                throw error
            }
        }
    }

    public func setUp(name: String) { join { [self] _ in try await account.setUp(name: name) } }
    /// Runs `finally` once the kit opened the account.
    public func recover(with kit: String, name: String, finally: @escaping @MainActor () -> Void = {}) {
        join { [self] _ in
            let made = try await account.recover(with: kit, name: name)
            finally()
            return made
        }
    }

    public func askAnotherDevice(name: String) {
        run(.joining) { [self] in
            let revision = revision
            let offer = try await account.requestPairing(name: name)
            try still(revision)
            stage = .waiting(offer, isFull: false)
        }
    }

    private func collect() async {
        guard case .waiting(let offer, _) = stage, work == nil else { return }
        let revision = revision
        guard let answer = try? await account.collectPairing(), revision == self.revision, case .waiting = stage else { return }
        switch answer {
        case .waiting: stage = .waiting(offer, isFull: false)
        case .full: stage = .waiting(offer, isFull: true)
        case .approved(let phrase): stage = .comparing(phrase: phrase)
        case .denied: endPairing(.denied)
        case .expired: endPairing(.expired)
        }
    }

    private func endPairing(_ ending: Ending?) {
        revision += 1
        self.ending = ending
        // A hosted account is still signed in. A custom server has no such state.
        stage = inventory.map { .signedIn($0.vault) } ?? .signedOut
        if inventory == nil { claimed = nil }
    }

    /// The phrases are the same on both devices.
    public func acceptKey() {
        join { [self] _ in
            try await account.finishPairing()
            server = try await account.server
            return nil
        }
    }

    /// Gives up the request, or turns down a key whose phrase did not match.
    public func abandonPairing(mismatch: Bool = false) {
        stop()
        endPairing(mismatch ? .mismatch : nil)
        let account = account
        Task { await account.discardPairing() }
    }

    // MARK: A custom server

    private func claim(_ service: SyncService, _ email: String) -> Bool {
        guard case .custom(let url) = service else { return false }
        let mark = Self.mark(url.absoluteString, email)
        if let other = otherOwner(mark) {
            (problem, takenBy) = (nil, other)
            return false
        }
        claimed = mark
        return true
    }

    public func connect(to service: SyncService, email: String, password: String, name: String) {
        guard work == nil, claim(service, email) else { return }
        join { [self] _ in
            do { try await account.connect(to: service, email: email, password: password, name: name) } catch {
                claimed = nil
                throw error
            }
            server = try await account.server
            return nil
        }
    }

    public func askAnotherDevice(of service: SyncService, email: String, name: String) {
        guard work == nil, claim(service, email) else { return }
        run(.joining) { [self] in
            let revision = revision
            do {
                let offer = try await account.requestPairing(at: service, email: email, name: name)
                try still(revision)
                stage = .waiting(offer, isFull: false)
            } catch {
                if stage == .signedOut { claimed = nil }
                throw error
            }
        }
    }

    // MARK: Connected

    /// Runs `finally` once the answer counts.
    public func answer(_ request: SyncAccount.PairingRequest, approving: Bool, finally: @escaping @MainActor () -> Void = {}) {
        run(.changing) { [self] in
            let revision = revision
            if approving { try await ask("Let another device into this Xenon Account") }
            try still(revision)
            let counted = try await account.answer(request, approving: approving)
            try still(revision)
            requests.removeAll { $0.id == request.id }
            if !counted { throw SyncProblem.refused(status: 404, code: "answered") }
            finally()
            if approving { sharedPhrase = try await account.keyPhrase }
        }
    }

    /// Lets in the device whose code was scanned. A code holds the request's key, so nobody has to compare it.
    public func approve(scanned code: String, finally: @escaping @MainActor () -> Void = {}) {
        guard let request = requests.first(where: { $0.matches(scanned: code) }) else {
            problem = .refused(status: 404, code: "answered")
            return
        }
        answer(request, approving: true, finally: finally)
    }

    public func putPhraseAway() { sharedPhrase = nil }

    private func ask(_ reason: String) async throws {
        guard await authorize(reason) else { throw CancellationError() }
    }

    /// Runs `finally` once the saved copy opened the account.
    public func confirmKit(_ text: String, finally: @escaping @MainActor () -> Void = {}) {
        run(.checking) { [self] in
            let revision = revision
            try await account.confirmKit(text)
            try still(revision)
            kit = nil
            finally()
            overview = try await account.overview()
        }
    }

    /// The person has the kit, or will save one later.
    public func putKitAway() { kit = nil }

    public func replaceKit(finally: @escaping @MainActor () -> Void = {}) {
        makeKit("Make a new recovery kit", finally) { [self] in try await account.replaceKit() }
    }
    public func remove(device id: String, finally: @escaping @MainActor () -> Void = {}) {
        makeKit("Remove a device from this Xenon Account", finally) { [self] in try await account.remove(device: id) }
    }
    public func changeKeys(finally: @escaping @MainActor () -> Void = {}) {
        makeKit("Change this Xenon Account’s keys", finally) { [self] in try await account.changeKeys() }
    }

    /// Runs `finally` once the new kit is made.
    private func makeKit(_ reason: String, _ finally: @escaping @MainActor () -> Void,
                         _ body: @escaping @MainActor () async throws -> RecoveryKit) {
        run(.changing) { [self] in
            let revision = revision
            try await ask(reason)
            try still(revision)
            // A kit that was made has to be shown, even to someone who stopped waiting for it.
            kit = try await body()
            finally()
            overview = try? await account.overview()
        }
    }

    public func rename(_ device: String, to name: String, finally: @escaping @MainActor () -> Void = {}) {
        run(.changing) { [self] in
            let revision = revision
            try await account.rename(device, to: name)
            finally()
            let overview = try await account.overview()
            try still(revision)
            self.overview = overview
        }
    }

    public func retryAccess() {
        run(.checking) { [self] in
            let revision = revision
            try await account.retryAccess()
            let overview = try await account.overview()
            try still(revision)
            self.overview = overview
            accessLost = false
        }
    }

    /// Gives `save` the file with everything the service stores, opened on this device.
    public func export(_ save: @escaping @MainActor (Data) -> Void) {
        run(.exporting) { [self] in
            let revision = revision
            try await ask("Export this Xenon Account’s data")
            let file = try await account.export()
            try still(revision)
            save(file)
        }
    }

    /// Runs `finally` once the keys are gone.
    public func disconnect(finally: @escaping @MainActor () async -> Void = {}) {
        // Local keys go at once. Work under way must not outlive them.
        stop()
        run(.leaving) { [self] in
            let revision = revision
            let told = try await account.disconnect()
            try left(revision)
            leftUntold = !told
            await finally()
        }
    }

    private func left(_ revision: Int) throws {
        defaults.removeObject(forKey: Self.markKey)
        try still(revision)
        clear()
        stage = .signedOut
    }

    // MARK: Managing

    /// The account of a sign-in that is still good, read again.
    public func loadInventory() async {
        guard work == nil, await account.signedInAccount != nil else {
            if work == nil, stage == .connected { inventory = nil }
            return
        }
        let revision = revision
        let found = try? await account.inventory()
        if revision == self.revision, let found { inventory = found }
    }

    /// Runs a change that needs a strong sign-in from the last minutes, and asks for one first if there is none.
    private func change(_ work: Work, _ body: @escaping @MainActor () async throws -> Void) {
        run(work) { [self] in
            let revision = revision
            guard await account.canChangeAccount else {
                try still(revision)
                confirmed = body
                needsConfirmation = true
                return
            }
            do { try await body() } catch SyncProblem.refused(status: 401, code: _) { throw SyncProblem.signInNeeded }
        }
    }

    public func confirm(with method: SyncAccount.Method, using system: SyncSignIn) {
        guard let body = confirmed, work == nil else { return }
        // The question is answered now. While it still counts as asked, no sign-in screen can open over it.
        needsConfirmation = false
        confirmed = nil
        run(.signingIn) { [self] in
            let revision = revision
            try await account.signIn(with: method, to: .confirm, using: system)
            try still(revision)
            try await body()
        }
    }

    public func cancelConfirmation() {
        stop()
        needsConfirmation = false
        confirmed = nil
    }

    public func add(_ method: SyncAccount.Method, using system: SyncSignIn) {
        manage { [self] in try await account.signIn(with: method, to: .add, using: system) }
    }

    public func remove(_ method: SyncAccount.Removal, finally: @escaping @MainActor () -> Void = {}) {
        manage { [self] in
            try await account.remove(method)
            finally()
        }
    }

    private func manage(_ body: @escaping @MainActor () async throws -> Void) {
        change(.changing) { [self] in
            let revision = revision
            try await body()
            let found = try await account.inventory()
            try still(revision)
            inventory = found
        }
    }

    /// Erases everything the service holds, and the account too when `deletingAccount`.
    public func erase(deletingAccount: Bool, finally: @escaping @MainActor () async -> Void = {}) {
        change(.erasing) { [self] in
            let revision = revision
            try await account.erase(deletingAccount: deletingAccount)
            try left(revision)
            await finally()
        }
    }
}

public enum SyncGuideState {
    public enum Close: Sendable { case confirm, abandonPairing, stopTour, dismiss }

    public enum Step: Hashable, Sendable {
        case tour, preparing, unlock, recover, erasing, ask, compare, kit, check, done

        public var close: Close {
            switch self {
            case .preparing, .kit, .check: .confirm
            case .ask, .compare: .abandonPairing
            case .tour: .stopTour
            case .unlock, .recover, .erasing, .done: .dismiss
            }
        }
    }

    public static func step(stage: SyncModel.Stage, recovering: Bool, hasKit: Bool, checks: Bool, signingIn: Bool) -> Step {
        switch stage {
        case .loading, .locked, .signedOut: .tour
        case .signedIn(.empty): .preparing
        case .signedIn(.erasing): .erasing
        case .signedIn: recovering ? .recover : .unlock
        case .waiting: .ask
        case .comparing: .compare
        case .connected:
            if hasKit { checks ? .check : .kit } else { signingIn ? .preparing : .done }
        }
    }
}
#endif
