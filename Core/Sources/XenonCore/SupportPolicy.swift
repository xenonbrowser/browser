import Foundation

public enum SupportPolicy {
    public static let subscriptions = ["dev.kil.xenon.supporter.monthly", "dev.kil.xenon.supporter.annual"]
    // A tier is the same purchase in every storefront, regardless of currency or local pricing.
    public static let tipTiers = [199, 499, 999, 2499, 4999]
    public static let consumables = tipTiers.map { "dev.kil.xenon.tip.\($0)" }

    public static func tipID(for tier: Int) -> String? {
        tipTiers.firstIndex(of: tier).map { consumables[$0] }
    }

    public static func tipTier(_ id: String) -> Int {
        guard let index = consumables.firstIndex(of: id) else { return 0 }
        return tipTiers[index]
    }

    public static func isDevBuild(_ bundleID: String?) -> Bool { bundleID == "dev.kil.xenon.dev" }

    public static func unlocksT3(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && url.host?.lowercased() == "t3.codes"
            && (url.port == nil || url.port == 443)
    }

    // Name only verified rewards, even when a preview shows more.
    public static func purchaseMessage(_ id: String, verifiedTier: Int, icons: [AppIconEntry]) -> String {
        let tier = min(tipTier(id), verifiedTier)
        let names = icons.filter { $0.isUnlocked(byTipTier: tier) }.map(\.title)
        return names.isEmpty ? "Thank you for the tip!"
            : "Thank you! Find \(names.formatted()) in Settings under App Icon and Browser Theme."
    }

    public static func restoreMessage(supporter: Bool, verifiedTier: Int, icons: [AppIconEntry]) -> String {
        var names = icons.filter { $0.isUnlocked(byTipTier: verifiedTier) }.map(\.title)
        if supporter { names.insert("Xenon Supporter", at: 0) }
        return names.isEmpty ? "No purchases to restore." : "Restored \(names.formatted())."
    }
}

/// A snapshot of access for the icon and theme pickers. Never used as a purchase receipt.
public struct SupportAccess: Sendable {
    public let supporter: Bool
    public let highestTipTier: Int
    public let unlockedT3: Bool
    public let tipIcons: [AppIconEntry]
    #if XENON_FEATURE_CONTRIBUTOR
    public fileprivate(set) var isContributor = false

    @MainActor public func includingCredit(from reports: FeedbackReports?) -> Self {
        var result = self
        result.isContributor = reports?.isContributor == true
        return result
    }
    #endif

    public init(supporter: Bool, highestTipTier: Int, unlockedT3: Bool, tipIcons: [AppIconEntry]) {
        self.supporter = supporter
        self.highestTipTier = highestTipTier
        self.unlockedT3 = unlockedT3
        self.tipIcons = tipIcons
    }

    public func availableIcons(in catalog: AppIconCatalog) -> AppIconCatalog {
        catalog.available(to: self)
    }

    public func fallback(for installed: String, in catalog: AppIconCatalog, saved: String?) -> AppIconEntry? {
        guard let icon = catalog.icons.first(where: { $0.alternateIconName == installed }),
              !availableIcons(in: catalog).icons.contains(icon) else { return nil }
        return freeIcon(in: catalog, saved: saved)
    }

    /// The icon a lapse replaced, once it is available again and its fallback is still installed.
    public func returning(_ replaced: String?, over installed: String?, in catalog: AppIconCatalog,
                          saved: String?) -> AppIconEntry? {
        guard let replaced, installed == freeIcon(in: catalog, saved: saved)?.alternateIconName else { return nil }
        #if XENON_FEATURE_CONTRIBUTOR
        // Only paid selections return after a lapse. An award never installs an icon.
        guard !catalog.isContributorIcon(replaced) else { return nil }
        #endif
        return availableIcons(in: catalog).icons.first { $0.id == replaced }
    }

    private func freeIcon(in catalog: AppIconCatalog, saved: String?) -> AppIconEntry? {
        let free = catalog.available(unlockedT3: unlockedT3)
        return free.icons.first { $0.id == saved } ?? free.primaryIcon
    }

    public func tipIcon(for collection: ThemeCollection) -> AppIconEntry? {
        tipIcons.first { $0.id == collection.rawValue + "Icon" }
    }

    public func offers(_ collection: ThemeCollection) -> Bool {
        switch collection.requirement {
        case nil: true
        case .t3Visit: unlockedT3
        #if XENON_FEATURE_CONTRIBUTOR
        case .contributor: isContributor
        #endif
        case .supporter: supporter
        case .qualifyingTip: tipIcon(for: collection)?.isUnlocked(byTipTier: highestTipTier) == true
        }
    }

    public func confirmed(_ collection: ThemeCollection, resolved: Bool) -> ThemeCollection? {
        offers(collection) ? collection : resolved ? .standard : nil
    }

    public func regularTheme(_ saved: ThemeCollection, christmasWeek: Bool, automatic: Bool, christmas: Bool) -> ThemeCollection {
        ThemeCollection.holiday(duringChristmasWeek: christmasWeek, automatic: automatic, christmas: christmas)
            ?? (offers(saved) ? saved : .standard)
    }

    public func privateTheme(matching regular: ThemeCollection, selection: ThemeCollection?)
        -> (collection: ThemeCollection, ownsBackground: Bool) {
        let selected = supporter ? selection.flatMap { offers($0) ? $0 : nil } : nil
        let choice = selected ?? (offers(regular) ? regular : .standard)
        return (choice, selected != nil || choice == .standard || choice == .christmas)
    }
}

/// What the last finished StoreKit check found, so a launch can draw the chosen theme and background before its own
/// check answers. Anyone can edit these defaults, so they must never grant an icon or supporter status.
public struct RememberedSupport: Sendable {
    public static let key = "xenon.support.lastCheck"

    private let until: Date?
    private let tipTier: Int
    /// The tier each tip icon needs. The icon manifest owns these, and a first frame can't wait to read that file.
    private let tipIcons: [String: Int]

    public init(in defaults: UserDefaults) {
        let saved = defaults.dictionary(forKey: Self.key) ?? [:]
        until = saved["until"] as? Date
        tipTier = saved["tipTier"] as? Int ?? 0
        tipIcons = saved["tipIcons"] as? [String: Int] ?? [:]
    }

    public static func save(until: Date?, tipTier: Int, tipIcons: [AppIconEntry], in defaults: UserDefaults) {
        guard until != nil || tipTier > 0 else { return defaults.removeObject(forKey: key) }
        var found: [String: Any] = ["tipTier": tipTier]
        found["until"] = until
        found["tipIcons"] = Dictionary(uniqueKeysWithValues: tipIcons.compactMap { icon in
            icon.minimumTipTier.map { (icon.id, $0) }
        })
        defaults.set(found, forKey: key)
    }

    /// The access to draw with: what is known now, plus what the last check found and has not expired since.
    public func added(to access: SupportAccess, at now: Date = .now) -> SupportAccess {
        var result = SupportAccess(supporter: access.supporter || until.map { $0 > now } == true,
                                   highestTipTier: max(access.highestTipTier, tipTier), unlockedT3: access.unlockedT3,
                                   tipIcons: access.tipIcons.isEmpty ? tipIcons.map {
                                       AppIconEntry(id: $0, minimumTipTier: $1)
                                   } : access.tipIcons)
        #if XENON_FEATURE_CONTRIBUTOR
        result.isContributor = access.isContributor
        #endif
        return result
    }
}

private extension AppIconEntry {
    init(id: String, minimumTipTier: Int) {
        self.init(id: id, title: id)
        self.minimumTipTier = minimumTipTier
    }
}
