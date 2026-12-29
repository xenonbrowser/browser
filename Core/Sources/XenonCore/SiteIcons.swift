import Foundation

/// The icons of sites the user has visited, kept on the device one file a site.
public struct SiteIconStore: Sendable {
    private static let prefix = "icon-"
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    public func data(for site: String) -> Data? {
        let url = file(for: site)
        guard let data = try? Data(contentsOf: url) else { return nil }
        // Filesystems need not update atime on reads. Use mtime as the cache's access stamp.
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        return data
    }

    public func keep(_ data: Data, for site: String) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        do {
            try data.write(to: file(for: site), options: [.atomic, .completeFileProtection])
            prune()
        } catch { return }
    }

    /// Called on the same serial file queue as reads, writes and privacy purges.
    private func prune() {
        let manager = FileManager.default
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]
        guard let files = try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))
        else { return }
        var entries: [(url: URL, date: Date, bytes: Int)] = []
        var bytes = 0
        for file in files where file.lastPathComponent.hasPrefix(Self.prefix) {
            guard let info = try? file.resourceValues(forKeys: keys), info.isRegularFile == true,
                  let size = info.fileSize else { continue }
            bytes += size
            entries.append((file, info.contentModificationDate ?? .distantPast, size))
        }
        var count = entries.count
        let limit = 25 * 1024 * 1024
        guard count > 500 || bytes > limit else { return }
        entries.sort { $0.date < $1.date }
        for entry in entries {
            guard count > 500 || bytes > limit else { break }
            do { try manager.removeItem(at: entry.url) } catch { continue }
            count -= 1
            bytes -= entry.bytes
        }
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
