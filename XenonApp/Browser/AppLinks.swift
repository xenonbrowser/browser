import UIKit
import XenonCore

extension LinkApp {
    /// The apps Xenon can offer. `scripts/link-apps.cjs` writes the file.
    static let catalog: [LinkApp] = {
        guard let file = Bundle.main.url(forResource: "LinkApps", withExtension: "json"),
              let data = try? Data(contentsOf: file) else { return [] }
        return (try? JSONDecoder().decode([LinkApp].self, from: data)) ?? []
    }()

    /// The first read decodes the file, so it stays off the main actor.
    static func loadedCatalog() async -> [LinkApp] {
        await Task.detached(priority: .utility) { catalog }.value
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

    /// Hands `url` to `app`, or to whichever app iOS has for it. False when none took it.
    @MainActor static func hand(_ url: URL, to app: LinkApp?) async -> Bool {
        let address = app?.address(for: url) ?? url
        // A web link goes only to an app that claims its site; iOS would send it to the browser otherwise.
        let web = address.scheme?.lowercased().hasPrefix("http") == true
        if web, await UIApplication.shared.open(address, options: [.universalLinksOnly: true]) { return true }
        guard !web || app?.direct == true else { return false }
        return await UIApplication.shared.open(address)
    }
}
