import Foundation

/// The icons of sites the user has visited, kept on the device one file a site.
public struct SiteIconStore: Sendable {
    private static let prefix = "icon-"
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    public func data(for site: String) -> Data? {
        try? Data(contentsOf: file(for: site))
    }

    public func keep(_ data: Data, for site: String) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: file(for: site), options: [.atomic, .completeFileProtection])
    }

    /// Scan the cache itself. A site may have fallen out of history or used several ports.
    public func remove(where excluded: (String) -> Bool) {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for file in files {
            let name = file.lastPathComponent
            guard name.hasPrefix(Self.prefix),
                  let site = String(name.dropFirst(Self.prefix.count)).removingPercentEncoding,
                  excluded(site) else { continue }
            try? FileManager.default.removeItem(at: file)
        }
    }

    /// Icons say where the user has been, so they go with the history.
    public func clear() {
        try? FileManager.default.removeItem(at: directory)
    }

    /// A site is a host and maybe a port; anything else in its name is spelt out, so that no name leaves the
    /// directory.
    private func file(for site: String) -> URL {
        let safe = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-"))
        return directory.appending(path: Self.prefix + (site.addingPercentEncoding(withAllowedCharacters: safe) ?? ""))
    }
}
