import Combine
import Network
import SwiftUI
import WebKit
import XenonCore

/// A site's or an app's icon from the web, or an initial while there is none.
struct IconTile: View {
    /// Use exact hosts and local artwork when the cache has no icon. A logo never adds
    /// a suggestion or gives a typed address permission to contact that site.
    static let bundled: [String: (name: String, asset: String)] = [
        "github.com": ("GitHub", "GitHubMark"), "docs.github.com": ("GitHub Docs", "GitHubMark"),
        "gitlab.com": ("GitLab", "GitLabMark"), "git-scm.com": ("Git", "GitMark"),
        "gitbook.com": ("GitBook", "GitBookMark"), "gitkraken.com": ("GitKraken", "GitKrakenMark")
    ]

    let url: URL?
    /// The site whose kept icon this shows. `url` is then where to ask for one while none is kept.
    var site: String?
    let initial: String
    let size: CGFloat
    /// A reused tile must not show the previous app's image, even for the first private frame.
    @State private var fetched: (site: String?, url: URL?, icon: UIImage, generation: Int)?
    @Environment(\.profileIcons) private var profileIcons

    /// Where a site keeps the icon it offers for a home screen. Asking for it tells the site it was asked.
    static func siteIcon(host: String?) -> URL? {
        host.flatMap { URL(string: "https://\($0)/apple-touch-icon.png") }
    }

    static func app(_ app: LinkApp?, isPrivate: Bool, size: CGFloat) -> Self {
        Self(url: isPrivate ? nil : app?.icon, initial: app?.name.prefix(1).uppercased() ?? "↗", size: size)
    }

    var body: some View {
        ObservingIcons(icons: profileIcons ?? .shared, key: site, content: tile)
    }

    private func tile(_ icons: SiteIcons) -> some View {
        Group {
            let shown = fetched?.site == site && fetched?.url == url && fetched?.generation == icons.generation
                ? fetched?.icon : nil
            if let icon = icons.kept(for: site) ?? shown {
                Image(uiImage: icon).resizable().scaledToFill()
            } else if let site, let mark = Self.bundled[site] {
                Image(mark.asset).resizable().scaledToFit().foregroundStyle(.white)
                    .padding(mark.asset == "GitHubMark" ? size * 0.14 : 0)
                    .background(Color(white: 0.10))
            } else {
                Text(initial)
                    .font(.system(size: size * 0.4, weight: .semibold))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.tint.opacity(0.1))
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.23))
        .accessibilityHidden(true)
        .task(id: [site, url?.absoluteString, String(icons.lastPurge)]) {
            guard icons.kept(for: site) == nil else { return }
            let generation = icons.generation
            let image: UIImage?
            if let site {
                image = await icons.keep(from: url, for: site, since: generation)
            } else if let url {
                image = await icons.appIcon(from: url)
            } else {
                fetched = nil
                return
            }
            guard !Task.isCancelled, generation == icons.generation else { return }
            fetched = image.map { (site, url, $0, generation) }
        }
    }
}

/// Observe the cache chosen by the scene, including in sheets and standalone previews.
struct ObservingIcons<Content: View>: View {
    @ObservedObject var icons: SiteIcons
    @ObservedObject private var changes: SiteIcons.Changes
    let content: (SiteIcons) -> Content

    init(icons: SiteIcons, key: String?, content: @escaping (SiteIcons) -> Content) {
        self.icons = icons
        changes = icons.changes(for: key)
        self.content = content
    }

    var body: some View { content(icons) }
}

/// Site icons kept on the device, so that a tile shows one at once and asks the site for it once.
@MainActor final class SiteIcons: ObservableObject {
    static let shared = SiteIcons(directory: URL.cachesDirectory.appending(path: "SiteIcons"))
    // Reads, writes and clears stay ordered, even across instances using the same directory.
    static let files = DispatchQueue(label: "Xenon.SiteIcons", qos: .utility)
    private var diskReads: [String: Task<UIImage?, Never>] = [:]
    private var downloads: [String: Task<UIImage?, Never>] = [:]
    private let store: SiteIconStore
    // Only live tiles retain a subscription. Clearing history still invalidates every tile via generation.
    final class Changes: ObservableObject {
        let objectWillChange = ObservableObjectPublisher()
    }
    private let observers = NSMapTable<NSString, Changes>.strongToWeakObjects()

    func changes(for key: String?) -> Changes {
        guard let key else { return Changes() }
        if let changes = observers.object(forKey: key as NSString) { return changes }
        let changes = Changes()
        observers.setObject(changes, forKey: key as NSString)
        return changes
    }

    private let shown = NSCache<NSString, UIImage>()
    // The same favorite or profile can be edited without changing its ID.
    private final class Picture {
        let source: Data
        let image: UIImage

        init(source: Data, image: UIImage) {
            self.source = source
            self.image = image
        }
    }
    private let pictures = NSCache<NSString, Picture>()

    private static func cost(_ image: UIImage) -> Int {
        if let pixels = image.cgImage { return pixels.bytesPerRow * pixels.height }
        return Int(image.size.width * image.size.height * image.scale * image.scale * 4)
    }

    private func show(_ image: UIImage, for site: String) {
        shown.setObject(image, forKey: site as NSString, cost: Self.cost(image))
        observers.object(forKey: site as NSString)?.objectWillChange.send()
    }

    /// What an address answers with, `nil` when that is no icon. It throws when the site gave no whole answer.
    private let fetch: ((URL) async throws -> Data?)?
    var websiteDataStore: WKWebsiteDataStore?
    var shieldsEnabled: (URL) -> Bool = { _ in false }
    /// The addresses that answered with something other than an icon. They are not asked again until the icons
    /// are cleared or Xenon is launched again.
    private var misses = Set<URL>()
    // A tile and a finished navigation share the same download policy. An existing
    // saved icon can still be read without contacting the site.
    var allowsDownload: (String) -> Bool = { _ in true }
    private(set) var lastPurge = 0
    /// An answer that arrives after its history was cleared is discarded.
    @Published private(set) var generation = 0

    init(directory: URL, fetch: ((URL) async throws -> Data?)? = nil) {
        self.store = SiteIconStore(directory: directory)
        self.fetch = fetch
        shown.countLimit = 256
        shown.totalCostLimit = 16 * 1024 * 1024
        pictures.countLimit = 128
        pictures.totalCostLimit = 8 * 1024 * 1024
    }

    func kept(for site: String?) -> UIImage? {
        guard let site else { return nil }
        return shown.object(forKey: site as NSString)
    }

    /// How many icons one read of the device brings in.
    static let batch = 40

    /// Brings the icons kept for `sites` into memory, first to last, so that a tile drawn afterwards shows its
    /// icon on its first frame. It reads the device alone: no site is asked.
    func warm(_ sites: [String]) async {
        let started = generation
        var queued = Set<String>()
        var remaining = sites[...]
        while !remaining.isEmpty, !Task.isCancelled, generation == started {
            let batch = remaining.prefix(Self.batch).filter { kept(for: $0) == nil && queued.insert($0).inserted }
            remaining = remaining.dropFirst(Self.batch)
            if batch.isEmpty {
                await Task.yield()
                continue
            }
            // What is on screen waits for this read, so it runs ahead of the tiles' own.
            let found = await onDisk(qos: .userInitiated) { store in
                batch.compactMap { site in store.data(for: site).flatMap(Self.thumbnail).map { (site, $0) } }
            }
            guard generation == started, !Task.isCancelled else { return }
            // A tile already on screen drew its placeholder before this read; it draws again for the icon.
            for (site, icon) in found { show(icon, for: site) }
        }
    }

    func picture(id: String, source: Data) -> UIImage? {
        guard let picture = pictures.object(forKey: id as NSString), picture.source == source else { return nil }
        return picture.image
    }

    func prepare(id: String, source: Data) async {
        guard picture(id: id, source: source) == nil else { return }
        let decoded = await Task.detached(priority: .userInitiated) {
            UIImage(data: source).map { $0.preparingForDisplay() ?? $0 }
        }.value
        guard !Task.isCancelled, let decoded else { return }
        pictures.setObject(Picture(source: source, image: decoded), forKey: id as NSString,
                           cost: Self.cost(decoded) + source.count)
        observers.object(forKey: id as NSString)?.objectWillChange.send()
    }

    private func onDisk<T: Sendable>(qos: DispatchQoS = .unspecified,
                                     _ work: @escaping @Sendable (SiteIconStore) -> T) async -> T {
        await withCheckedContinuation { continuation in
            Self.files.async(qos: qos, flags: qos == .unspecified ? [] : .enforceQoS) { [store] in
                continuation.resume(returning: work(store))
            }
        }
    }

    private nonisolated static func thumbnail(_ data: Data) -> UIImage? {
        UIImage(data: data)?.preparingThumbnail(of: CGSize(width: 192, height: 192))
    }

    private func restore(_ site: String, since started: Int) async -> UIImage? {
        if let task = diskReads[site] { return await task.value }
        let task = Task<UIImage?, Never> {
            defer { if generation == started { diskReads[site] = nil } }
            guard let image = await onDisk({ $0.data(for: site).flatMap(Self.thumbnail) }),
                  generation == started else { return nil }
            show(image, for: site)
            return image
        }
        diskReads[site] = task
        return await task.value
    }

    /// Private tiles may share a disk lookup but never start or join a download.
    @discardableResult func keep(from url: URL?, for site: String, since started: Int) async -> UIImage? {
        guard started == generation, !Task.isCancelled else { return nil }
        if let icon = kept(for: site) { return icon }
        if url != nil, let task = downloads[site] { return await task.value }
        let cached = await restore(site, since: started)
        guard generation == started, !Task.isCancelled else { return nil }
        if let cached { return cached }
        guard let url, !misses.contains(url), allowsDownload(site) else { return nil }
        if let task = downloads[site] { return await task.value }
        let task = Task<UIImage?, Never> {
            defer { if generation == started { downloads[site] = nil } }
            guard generation == started else { return nil }
            let answer: Data?
            // Offline or cut short says nothing about the icon, so a later tile asks again.
            guard let page = URL(string: "https://\(site)"), page.isWebAddress else { return nil }
            do { answer = try await picture(from: url, page: shieldsEnabled(page) ? page : nil) } catch { return nil }
            guard generation == started else { return nil }
            let image = await onDisk { store in
                guard let data = answer, let image = Self.thumbnail(data) else { return nil as UIImage? }
                store.keep(data, for: site)
                return image
            }
            guard generation == started else { return nil }
            guard let image else {
                misses.insert(url)
                return nil
            }
            // A tile that only looks on the device, as in the tab overview, may have found nothing before this.
            show(image, for: site)
            return image
        }
        downloads[site] = task
        return await task.value
    }

    /// App artwork lasts only as long as its tile. It never enters the profile's site store.
    func appIcon(from url: URL) async -> UIImage? {
        guard let data = try? await picture(from: url), !Task.isCancelled else { return nil }
        return await Task.detached { Self.thumbnail(data) }.value
    }

    /// Reuse connections only when WebKit has no custom route.
    private nonisolated static let session = URLSession(configuration: .xenonEphemeral())

    /// What `url` answers with, given up on once it is larger than an icon has reason to be. An error's body is
    /// never read.
    private func picture(from url: URL, page: URL? = nil, limit: Int = 1_000_000) async throws -> Data? {
        let allowed: @Sendable (URL) -> Bool = { target in
            target.isWebAddress && (page.map { PublicSuffixList.sameSite($0, target) } ?? true)
        }
        // A policy refusal isn't a missing icon. A site exception can allow it on the next visit.
        guard allowed(url) else { throw URLError(.unsupportedURL) }
        if let fetch { return try await fetch(url) }
        let proxies = websiteDataStore?.proxyConfigurations ?? []
        let session: URLSession
        if proxies.isEmpty {
            session = Self.session
        } else {
            let configuration = URLSessionConfiguration.xenonEphemeral()
            configuration.proxyConfigurations = proxies
            session = URLSession(configuration: configuration)
        }
        defer { if !proxies.isEmpty { session.invalidateAndCancel() } }
        do {
            return try await session.boundedData(
                for: URLRequest(url: url), maxBytes: limit,
                accepting: { $0.mimeType?.lowercased().hasPrefix("image/") == true },
                allowingRedirect: allowed
            ).0
        } catch let error as URLError where [.badServerResponse, .dataLengthExceedsMaximum].contains(error.code) {
            return nil
        }
    }

    /// Earlier versions showed a tab's icon through the app's shared session, which kept the answers and cookies of
    /// every profile's sites on disk. Both are emptied once, off the main actor.
    static func removeSharedCopies(defaults: UserDefaults = .standard, cache: URLCache = .shared,
                                   cookies: HTTPCookieStorage = .shared) async {
        let key = "xenon.sharedIconsRemoved"
        guard !defaults.bool(forKey: key) else { return }
        await Task.detached(priority: .background) {
            cache.removeAllCachedResponses()
            cookies.removeCookies(since: .distantPast)
        }.value
        defaults.set(true, forKey: key)
    }

    private func invalidate() {
        generation += 1
        diskReads.values.forEach { $0.cancel() }
        diskReads.removeAll()
        downloads.values.forEach { $0.cancel() }
        downloads.removeAll()
        misses.removeAll()
        shown.removeAllObjects()
    }

    func clear() {
        invalidate()
        Self.files.async { [store] in store.clear() }
    }

    func purge(manual: Set<String>, adult: AdultSiteList?, excludeAdult: Bool,
               bookmarks: [Bookmark], favorites: [QuickLink]) {
        guard !manual.isEmpty || excludeAdult else { return }
        invalidate()
        // Remount visible tiles from the retained files after a selective purge.
        lastPurge = generation
        Self.files.async { [store] in
            var saved = Set(bookmarks.compactMap { AddressSuggestions.site(of: $0.url) })
            for favorite in favorites {
                if let url = BrowserAddressResolver.resolveSaved(favorite.address),
                   let site = AddressSuggestions.site(of: url) { saved.insert(site) }
            }
            store.remove { site in
                guard !saved.contains(site) else { return false }
                return PrivacyController.excludesIcon(site, manual: manual, adult: adult, excludeAdult: excludeAdult)
            }
        }
    }

    func finishPurging() async {
        await onDisk { _ in () }
    }
}
