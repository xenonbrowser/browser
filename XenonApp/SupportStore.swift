import Foundation
import Observation
import StoreKit
import UIKit
import XenonCore

/// The installed icon belongs to the application, even when a different scene changes access.
@MainActor protocol IconApplication: AnyObject {
    var alternateIconName: String? { get }
    var applicationState: UIApplication.State { get }
    func setAlternateIconName(_ name: String?) async throws
}

extension UIApplication: IconApplication {}

/// Subscription and tip access are independent and shared by all browser windows.
@MainActor @Observable
final class SupportStore {
    static let shared = SupportStore()

    private static let t3Key = "xenon.appearance.t3Unlocked"
    private let defaults: UserDefaults
    // SwiftUI constructs the shared store before UIApplicationMain. Resolve
    // UIKit only when an icon operation runs, after the app has launched.
    private let application: () -> any IconApplication
    private(set) var unlockedT3: Bool
    private let remembered: RememberedSupport

    init(defaults: UserDefaults = .standard,
         application: @escaping () -> any IconApplication = { UIApplication.shared }) {
        self.defaults = defaults
        self.application = application
        unlockedT3 = defaults.bool(forKey: Self.t3Key)
        remembered = RememberedSupport(in: defaults)
        #if XENON_DEV
        previewSupporter = Self.canPreview && defaults.bool(forKey: Self.supporterPreviewKey)
        previewTips = Self.canPreview && defaults.bool(forKey: Self.tipPreviewKey)
        if previewTips { Task { await loadTipIcons() } }
        #endif
    }

    #if XENON_FEATURE_CONTRIBUTOR
    weak var contributorReports: FeedbackReports?
    #endif

    /// Paid choices have a visible lock. A discovery stays out of every picker until found.
    func shows(_ requirement: AppIconCategory.Requirement?) -> Bool {
        #if XENON_FEATURE_CONTRIBUTOR
        if requirement == .contributor { return access.isContributor }
        #endif
        return requirement != .t3Visit || unlockedT3
    }

    /// A local cosmetic unlock, independent of purchases. Never store the visited URL here.
    func unlockAppearance(for url: URL) -> Bool {
        guard !unlockedT3, SupportPolicy.unlocksT3(url) else { return false }
        unlockedT3 = true
        defaults.set(true, forKey: Self.t3Key)
        return true
    }

    // Only a tip StoreKit has verified. A purchase or restore message must never name a previewed reward.
    private var verifiedTipTier = 0
    var highestTipTier: Int {
        #if XENON_DEV
        if Self.canPreview, previewTips, let top = SupportPolicy.tipTiers.last { return top }
        #endif
        return verifiedTipTier
    }
    private(set) var tipIcons: [AppIconEntry] = []

    // Theme and background access use the same manifest entries as the icon picker.
    func loadTipIcons() async {
        guard tipIcons.isEmpty else { return }
        tipIcons = await AppIconCatalog.loadBundled().tipIcons
    }

    #if XENON_DEV
    static let canPreview = SupportPolicy.isDevBuild(Bundle.main.bundleIdentifier)
    private static let supporterPreviewKey = "xenon.dev.previewSupporter"
    private static let tipPreviewKey = "xenon.dev.previewTips"
    var previewSupporter: Bool {
        didSet { savePreview(previewSupporter, forKey: Self.supporterPreviewKey) }
    }
    var previewTips: Bool {
        didSet {
            savePreview(previewTips, forKey: Self.tipPreviewKey)
            if previewTips { Task { await loadTipIcons() } }
        }
    }

    private func savePreview(_ on: Bool, forKey key: String) {
        guard Self.canPreview else { return }
        defaults.set(on, forKey: key)
        // Until StoreKit answers, a real purchase may still own the icon. Its answer checks the icon by itself.
        if !on, resolved { Task { await matchIconToAccess() } }
    }
    #endif

    /// Whether StoreKit has answered since launch. Until then, missing access means nothing.
    private(set) var resolved = false
    // StoreKit owns the expiry. A local preview never writes purchase history.
    private(set) var accessUntil: Date?
    var active: Bool {
        #if XENON_DEV
        if Self.canPreview && previewSupporter { return true }
        #endif
        return accessUntil != nil
    }
    private(set) var plans: [Product] = []
    private(set) var tips: [Product] = []
    var message: String?
    private var pendingID: String?
    private(set) var busy = false
    private(set) var loading = false
    private static let freeIconKey = "xenon.support.freeIcon"
    /// The paid icon a lapse replaced, kept until it returns or the person picks another.
    private static let replacedIconKey = "xenon.support.replacedIcon"
    private(set) var iconName: String?
    var installedIconName: String? { application().alternateIconName }
    private var changingIcon = false
    @ObservationIgnored private var iconRetry: Task<Void, Never>?
    @ObservationIgnored private var revision = 0
    @ObservationIgnored private var needsHistory = true
    @ObservationIgnored private var reconciliation: Task<Void, Never>?
    private var expiry: Task<Void, Never>?

    @ObservationIgnored private(set) var listeners: [Task<Void, Never>] = []

    private var started: Bool { !listeners.isEmpty }

    deinit { for listener in listeners { listener.cancel() } }

    func start() {
        guard !started else { return }
        listeners = [
            follow(Transaction.updates),
            Task { [weak self] in
                // Entering and leaving billing grace need not produce a new transaction.
                for await _ in Product.SubscriptionInfo.Status.updates {
                    guard let self, !Task.isCancelled else { return }
                    await self.refresh()
                }
            },
            Task { [weak self] in
                for await case .verified(let transaction) in Transaction.unfinished {
                    guard let self, !Task.isCancelled else { return }
                    await self.deliver(transaction)
                }
            }
        ]
    }

    /// Renewals, refunds, approvals and purchases made elsewhere arrive here while Xenon runs.
    func follow(_ updates: some AsyncSequence<VerificationResult<Transaction>, Never>) -> Task<Void, Never> {
        Task { [weak self] in
            for await result in updates {
                guard let self, !Task.isCancelled else { return }
                if case .verified(let transaction) = result {
                    await self.deliver(transaction)
                } else {
                    await self.refresh()
                }
            }
        }
    }

    func load(using fetch: ([String]) async throws -> [Product] = { try await Product.products(for: $0) }) async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        let products = AppStore.canMakePayments
            ? (try? await fetch(SupportPolicy.subscriptions + SupportPolicy.consumables)) ?? []
            : []
        plans = SupportPolicy.subscriptions.compactMap { id in products.first { $0.id == id && $0.type == .autoRenewable } }
        tips = SupportPolicy.consumables.compactMap { id in products.first { $0.id == id && $0.type == .consumable } }
    }

    func purchase(_ product: Product, using buy: (Product) async throws -> Product.PurchaseResult) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        message = nil
        do {
            switch try await buy(product) {
            case .success(.verified(let transaction)):
                await deliver(transaction)
                if product.type == .consumable {
                    message = SupportPolicy.purchaseMessage(product.id, verifiedTier: verifiedTipTier, icons: tipIcons)
                }
            case .pending:
                pendingID = product.id
                message = "Waiting for approval."
            case .userCancelled: break
            default: message = "Couldn’t verify this purchase."
            }
        } catch StoreKitError.userCancelled {
        } catch {
            message = error.localizedDescription
        }
    }

    private func deliver(_ transaction: Transaction) async {
        guard SupportPolicy.subscriptions.contains(transaction.productID) || SupportPolicy.consumables.contains(transaction.productID)
        else { return }
        if pendingID == transaction.productID {
            pendingID = nil
            message = nil
        }
        await refresh()
        await transaction.finish()
    }

    func restore() async throws {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        message = nil
        try await AppStore.sync()
        await refresh()
        message = SupportPolicy.restoreMessage(supporter: accessUntil != nil, verifiedTier: verifiedTipTier, icons: tipIcons)
    }

    // Only derive availability. Replaying a finished tip must never deliver another item or credit.
    @concurrent private static func highestVerifiedTipTier() async -> Int {
        var highest = 0
        for await case .verified(let transaction) in Transaction.all {
            if Task.isCancelled { return 0 }
            guard transaction.productType == .consumable, transaction.revocationDate == nil else { continue }
            highest = max(highest, SupportPolicy.tipTier(transaction.productID))
            if highest == SupportPolicy.tipTiers.last { break }
        }
        return highest
    }

    // Explicit restore, delivery and refunds require the full tip history. While the
    // listeners are running, activation only needs to check time-based entitlements.
    func refresh(activation: Bool = false) async {
        if activation, let reconciliation { return await reconciliation.value }
        if !activation || !started { needsHistory = true }
        revision += 1
        // Delivery, restore and scene refreshes all wait for the same committed
        // result. The scene that requested a scan may disappear while it runs.
        if let reconciliation { return await reconciliation.value }
        let worker = Task {
            var request: Int
            repeat {
                request = revision
                await reconcile(request)
            } while request != revision
            reconciliation = nil
        }
        reconciliation = worker
        await worker.value
    }

    @concurrent private static func entitlementDeadline() async -> Date? {
        var validUntil: Date?
        for await case .verified(let transaction) in Transaction.currentEntitlements {
            guard SupportPolicy.subscriptions.contains(transaction.productID), transaction.productType == .autoRenewable,
                  transaction.revocationDate == nil, !transaction.isUpgraded else { continue }
            var deadline = transaction.expirationDate
            if let status = await transaction.subscriptionStatus, status.state == .inGracePeriod {
                guard case .verified(let renewal) = status.renewalInfo else { continue }
                deadline = renewal.gracePeriodExpirationDate
            }
            guard let end = deadline, end > .now else { continue }
            validUntil = max(validUntil ?? end, end)
        }
        return validUntil
    }

    private func reconcile(_ request: Int) async {
        async let deadline = Self.entitlementDeadline()
        let highest = needsHistory ? await Self.highestVerifiedTipTier() : verifiedTipTier
        let validUntil = await deadline
        // A preview needs them too, before this counts as StoreKit's answer.
        if max(highest, highestTipTier) > 0 { await loadTipIcons() }
        guard request == revision else { return }
        needsHistory = false
        // Every activation checks again. Saving an unchanged answer would only wake the defaults observers.
        if !resolved || verifiedTipTier != highest || accessUntil != validUntil {
            RememberedSupport.save(until: validUntil, tipTier: highest, tipIcons: tipIcons, in: defaults)
        }
        if verifiedTipTier != highest { verifiedTipTier = highest }
        if !resolved { resolved = true }
        if accessUntil != validUntil {
            accessUntil = validUntil
            scheduleExpiry(validUntil)
        }
        await matchIconToAccess()
    }

    private func scheduleExpiry(_ validUntil: Date?) {
        expiry?.cancel()
        if let validUntil {
            expiry = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(max(0, validUntil.timeIntervalSinceNow))) }
                catch { return }
                await self?.refresh()
            }
        }
    }

    var access: SupportAccess {
        SupportAccess(supporter: active, highestTipTier: highestTipTier, unlockedT3: unlockedT3, tipIcons: tipIcons)
            #if XENON_FEATURE_CONTRIBUTOR
            .includingCredit(from: contributorReports)
            #endif
    }

    /// Which theme and background to draw. The last launch's check stands in until this one's answers, so a paid
    /// theme is there from the first frame. Everything else reads `access`.
    var drawnAccess: SupportAccess { resolved ? access : remembered.added(to: access) }

    func availableIcons(in catalog: AppIconCatalog) -> AppIconCatalog {
        access.availableIcons(in: catalog)
    }

    func choose(_ icon: AppIconEntry, from catalog: AppIconCatalog) async throws {
        guard !changingIcon, availableIcons(in: catalog).icons.contains(icon) else { return }
        let app = application()
        let free = catalog.available(unlockedT3: unlockedT3)
        if let previous = free.icons.first(where: { $0.alternateIconName == app.alternateIconName }) {
            defaults.set(previous.id, forKey: Self.freeIconKey)
        }
        do {
            try await install(icon)
            defaults.removeObject(forKey: Self.replacedIconKey)
        } catch {
            // Access can change during either a successful or a rejected UIKit request.
            await matchIconToAccess()
            throw error
        }
        if !availableIcons(in: catalog).icons.contains(icon) { await matchIconToAccess() }
    }

    private func install(_ icon: AppIconEntry) async throws {
        let app = application()
        changingIcon = true
        defer { changingIcon = false }
        try await app.setAlternateIconName(icon.alternateIconName)
        iconName = app.alternateIconName
    }

    private func matchIconToAccess(retry: Bool = true) async {
        let app = application()
        guard app.alternateIconName != nil || defaults.string(forKey: Self.replacedIconKey) != nil,
              app.applicationState == .active else { return }
        let catalog = await AppIconCatalog.loadBundled()
        guard !changingIcon else { return }
        let installed = app.alternateIconName
        #if XENON_FEATURE_CONTRIBUTOR
        // A StoreKit refresh can finish before protected storage is readable.
        if let installed, catalog.isContributorIcon(installed), let contributorReports {
            await contributorReports.checkContributor()
            guard !changingIcon, installed == app.alternateIconName else { return }
            if !contributorReports.contributorChecked { return }
        }
        #endif
        let saved = defaults.string(forKey: Self.freeIconKey)
        let fallback = installed.flatMap { access.fallback(for: $0, in: catalog, saved: saved) }
        guard let icon = fallback ?? access.returning(defaults.string(forKey: Self.replacedIconKey), over: installed,
                                                      in: catalog, saved: saved)
        else { return }
        if fallback != nil { defaults.set(installed, forKey: Self.replacedIconKey) }
        do {
            try await install(icon)
            if fallback == nil { defaults.removeObject(forKey: Self.replacedIconKey) }
        } catch {
            // A closing sheet may temporarily prevent the change. Recheck the installed
            // icon and access before retrying. Further attempts wait for a fresh activation.
            guard retry, iconRetry == nil else { return }
            iconRetry = Task { [weak self] in
                try? await Task.sleep(for: .seconds(1))
                self?.iconRetry = nil
                await self?.matchIconToAccess(retry: false)
            }
        }
    }
}
