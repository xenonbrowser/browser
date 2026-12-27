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
    private static let subscriptions = ["dev.kil.xenon.supporter.monthly", "dev.kil.xenon.supporter.annual"]
    // A tier is the same purchase in every storefront, regardless of currency or local pricing.
    private nonisolated static let tipTiers = [199, 499, 999, 2499, 4999]
    private nonisolated static let consumables = tipTiers.map { "dev.kil.xenon.tip.\($0)" }

    nonisolated static func tipID(for tier: Int) -> String? {
        tipTiers.firstIndex(of: tier).map { consumables[$0] }
    }

    nonisolated static func tipTier(_ id: String) -> Int {
        guard let index = consumables.firstIndex(of: id) else { return 0 }
        return tipTiers[index]
    }

    private static let t3Key = "xenon.appearance.t3Unlocked"
    private let defaults: UserDefaults
    // SwiftUI constructs the shared store before UIApplicationMain. Resolve
    // UIKit only when an icon operation runs, after the app has launched.
    private let application: () -> any IconApplication
    private(set) var unlockedT3: Bool

    init(defaults: UserDefaults = .standard,
         application: @escaping () -> any IconApplication = { UIApplication.shared }) {
        self.defaults = defaults
        self.application = application
        unlockedT3 = defaults.bool(forKey: Self.t3Key)
        #if XENON_DEV
        previewSupporter = Self.canPreview && defaults.bool(forKey: Self.supporterPreviewKey)
        previewTips = Self.canPreview && defaults.bool(forKey: Self.tipPreviewKey)
        if previewTips { Task { await loadTipIcons() } }
        #endif
    }

    /// Paid choices have a visible lock. A discovery stays out of every picker until found.
    func shows(_ requirement: AppIconCategory.Requirement?) -> Bool {
        requirement != .t3Visit || unlockedT3
    }

    /// A local cosmetic unlock, independent of purchases. Never store the visited URL here.
    func unlockAppearance(for url: URL) -> Bool {
        guard !unlockedT3, url.scheme?.lowercased() == "https", url.host?.lowercased() == "t3.codes",
              url.port == nil || url.port == 443 else { return false }
        unlockedT3 = true
        defaults.set(true, forKey: Self.t3Key)
        return true
    }

    // Only a tip StoreKit has verified. A purchase or restore message must never name a previewed reward.
    private var verifiedTipTier = 0
    var highestTipTier: Int {
        #if XENON_DEV
        if Self.canPreview, previewTips, let top = Self.tipTiers.last { return top }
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
    static let canPreview = Bundle.main.bundleIdentifier == "dev.kil.xenon.dev"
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
        if !on, resolved { Task { await restoreFreeIconIfNeeded() } }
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
    private(set) var iconName: String?
    var installedIconName: String? { application().alternateIconName }
    private var changingIcon = false
    @ObservationIgnored private var iconRetry: Task<Void, Never>?
    private var revision = 0
    @ObservationIgnored private var reconciliation: Task<Void, Never>?
    private var expiry: Task<Void, Never>?

    func start() {
        Task { await follow(Transaction.updates) }
        Task {
            // Entering and leaving billing grace need not produce a new transaction.
            for await _ in Product.SubscriptionInfo.Status.updates {
                await refresh()
            }
        }
        Task {
            for await case .verified(let transaction) in Transaction.unfinished {
                await deliver(transaction)
            }
        }
    }

    /// Renewals, refunds, approvals and purchases made elsewhere arrive here while Xenon runs.
    func follow(_ updates: some AsyncSequence<VerificationResult<Transaction>, Never>) async {
        for await result in updates {
            if case .verified(let transaction) = result {
                await deliver(transaction)
            } else {
                await refresh()
            }
        }
    }

    func load(using fetch: ([String]) async throws -> [Product] = { try await Product.products(for: $0) }) async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        let products = AppStore.canMakePayments
            ? (try? await fetch(Self.subscriptions + Self.consumables)) ?? []
            : []
        plans = Self.subscriptions.compactMap { id in products.first { $0.id == id && $0.type == .autoRenewable } }
        tips = Self.consumables.compactMap { id in products.first { $0.id == id && $0.type == .consumable } }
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
                    let tier = min(Self.tipTier(product.id), verifiedTipTier)
                    let names = tipIcons.filter { $0.isUnlocked(byTipTier: tier) }.map(\.title)
                    message = names.isEmpty ? "Thank you for the tip!"
                        : "Thank you! Find \(names.formatted()) in Settings under App Icon and Browser Theme."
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
        guard Self.subscriptions.contains(transaction.productID) || Self.consumables.contains(transaction.productID)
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
        var names = tipIcons.filter { $0.isUnlocked(byTipTier: verifiedTipTier) }.map(\.title)
        if accessUntil != nil { names.insert("Xenon Supporter", at: 0) }
        message = names.isEmpty ? "No purchases to restore." : "Restored \(names.formatted())."
    }

    // Only derive availability. Replaying a finished tip must never deliver another item or credit.
    private nonisolated static func highestVerifiedTipTier() async -> Int {
        var highest = 0
        for await case .verified(let transaction) in Transaction.all {
            if Task.isCancelled { return 0 }
            guard transaction.productType == .consumable, transaction.revocationDate == nil else { continue }
            highest = max(highest, tipTier(transaction.productID))
            if highest == tipTiers.last { break }
        }
        return highest
    }

    func refresh() async {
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

    private func reconcile(_ request: Int) async {
        async let history = Self.highestVerifiedTipTier()
        var validUntil: Date?
        for await case .verified(let transaction) in Transaction.currentEntitlements {
            guard Self.subscriptions.contains(transaction.productID), transaction.productType == .autoRenewable,
                  transaction.revocationDate == nil, !transaction.isUpgraded else { continue }
            var deadline = transaction.expirationDate
            if let status = await transaction.subscriptionStatus, status.state == .inGracePeriod {
                guard case .verified(let renewal) = status.renewalInfo else { continue }
                deadline = renewal.gracePeriodExpirationDate
            }
            guard let end = deadline, end > .now else { continue }
            validUntil = max(validUntil ?? end, end)
        }
        let highest = await history
        // A preview needs them too, before this counts as StoreKit's answer.
        if max(highest, highestTipTier) > 0 { await loadTipIcons() }
        guard request == revision else { return }
        expiry?.cancel()
        accessUntil = validUntil
        verifiedTipTier = highest
        resolved = true
        if let validUntil {
            expiry = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(max(0, validUntil.timeIntervalSinceNow))) }
                catch { return }
                await self?.refresh()
            }
        }
        await restoreFreeIconIfNeeded()
    }

    func availableIcons(in catalog: AppIconCatalog) -> AppIconCatalog {
        catalog.available(supporter: active, highestTipTier: highestTipTier, unlockedT3: unlockedT3)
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
        } catch {
            // Access can change during either a successful or a rejected UIKit request.
            await restoreFreeIconIfNeeded()
            throw error
        }
        if !availableIcons(in: catalog).icons.contains(icon) { await restoreFreeIconIfNeeded() }
    }

    private func install(_ icon: AppIconEntry) async throws {
        let app = application()
        changingIcon = true
        defer { changingIcon = false }
        try await app.setAlternateIconName(icon.alternateIconName)
        iconName = app.alternateIconName
    }

    private func restoreFreeIconIfNeeded(retry: Bool = true) async {
        let app = application()
        guard app.alternateIconName != nil, app.applicationState == .active else { return }
        let catalog = await AppIconCatalog.loadBundled()
        let free = catalog.available(unlockedT3: unlockedT3)
        guard !changingIcon, let name = app.alternateIconName,
              catalog.icons.contains(where: { $0.id == name }),
              !availableIcons(in: catalog).icons.contains(where: { $0.id == name }) else { return }
        let saved = defaults.string(forKey: Self.freeIconKey)
        let fallback = free.icons.first { $0.id == saved } ?? free.primaryIcon
        guard let fallback else { return }
        do {
            try await install(fallback)
        } catch {
            // A closing sheet may temporarily prevent the change. Recheck the installed
            // icon and access before retrying. Further attempts wait for a fresh activation.
            guard retry, iconRetry == nil else { return }
            iconRetry = Task { [weak self] in
                try? await Task.sleep(for: .seconds(1))
                self?.iconRetry = nil
                await self?.restoreFreeIconIfNeeded(retry: false)
            }
        }
    }
}
