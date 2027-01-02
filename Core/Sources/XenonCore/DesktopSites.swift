import Foundation

/// Which layout a website is asked for, and when an unfolded iPhone Duo offers the desktop one.
public struct DesktopSites: Equatable, Sendable {
    /// The All Sites choice. It applies only to the wide layout.
    public static let allSitesKey = "xenon.desktop.unfolded"
    public static let retiredKey = "xenon.desktop.offerRetired"
    /// Only how many sites were answered Not Now is kept, never which.
    static let declinedKey = "xenon.desktop.offersDeclined"
    static let declinesBeforeRetiring = 3

    /// The sites answered Not Now since Xenon opened.
    private var declined: Set<String> = []

    public init() {}

    /// The layout chosen for a page, or nil where the device's own applies.
    public static func usesDesktop(tabRequest: Bool?, site: SiteSettings, allSites: Bool, layout: ToolbarLayout) -> Bool? {
        guard layout == .wide else { return tabRequest ?? site.desktop }
        return tabRequest ?? site.desktopUnfolded ?? site.desktop ?? (allSites ? true : nil)
    }

    /// Whether the page gets the question. `choice` is what `usesDesktop` answers for it: only a page that nobody
    /// chose a layout for is asked about, and a device that folds opens those on mobile.
    public func offers(for page: URL?, choice: Bool?, folds: Bool, layout: ToolbarLayout, isPrivate: Bool, retired: Bool) -> Bool {
        guard folds, layout == .wide, !isPrivate, !retired, choice == nil,
              let page, page.isHTTPOrHTTPS, let host = DomainName.normalize(page.host) else { return false }
        return !declined.contains(host)
    }

    /// Leaves a site alone until Xenon opens again. Enough different sites end the question for good.
    public mutating func decline(_ page: URL?, in defaults: UserDefaults) {
        guard let host = DomainName.normalize(page?.host), declined.insert(host).inserted else { return }
        let count = defaults.integer(forKey: Self.declinedKey) + 1
        defaults.set(count, forKey: Self.declinedKey)
        if count >= Self.declinesBeforeRetiring { defaults.set(true, forKey: Self.retiredKey) }
    }
}
