import UIKit
import XenonCore

extension LinkApp {
    /// The apps Xenon can offer. `scripts/link-apps.cjs` writes the file.
    static let catalog = Bundle.main.decodeJSON([LinkApp].self, resource: "LinkApps", fallback: [])

    /// The first read decodes the file, so it stays off the main actor.
    @MainActor private(set) static var prepared: [LinkApp]?

    @MainActor static func loadedCatalog() async -> [LinkApp] {
        if let prepared { return prepared }
        let apps = await Task.detached(priority: .utility) { catalog }.value
        prepared = apps
        return apps
    }

    /// The catalog apps iOS reports installed. It answers only for the schemes Info.plist lists, 50 at most.
    @MainActor static func installed() async -> Set<String> {
        let apps = await loadedCatalog()
        var found = Set<String>()
        for app in apps where app.detect == true {
            guard let scheme = app.schemes.first, let url = URL(string: "\(scheme)://") else { continue }
            if UIApplication.shared.canOpenURL(url) { found.insert(app.name) }
            await Task.yield()
        }
        return found
    }

    private static let session = URLSession(configuration: .xenonEphemeral())

    /// Where an address an app cannot read leads. The request carries no cookies or sign-ins.
    static func redirect(from url: URL) async -> URL? {
        // iOS blocks plain HTTP outside a page.
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        parts?.scheme = "https"
        guard let address = parts?.url else { return nil }
        return await session.redirect(from: address)
    }

    /// Hands `url` to `app`, or to whichever app iOS has for it. False when none took it.
    @MainActor static func hand(_ url: URL, to app: LinkApp?) async -> Bool {
        let address = app?.address(for: url) ?? url
        // A web link goes only to an app that claims its site; iOS would send it to the browser otherwise.
        let web = address.isHTTPOrHTTPS
        if web, await UIApplication.shared.open(address, options: [.universalLinksOnly: true]) { return true }
        guard !web || app?.direct == true else { return false }
        return await UIApplication.shared.open(address)
    }
}
