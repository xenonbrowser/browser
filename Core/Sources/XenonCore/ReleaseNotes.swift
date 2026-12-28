import Foundation

/// What changed in a version of Xenon, as Xenon's site tells it.
public enum ReleaseNotes {
    /// Internal `WKURLSchemeHandler` scheme used only inside `WKWebViewConfiguration` to serve bundled
    /// offline changelog pages and their static assets. Never registered in `Info.plist`.
    public static let bundledScheme = "xenon-bundled"
    private static let siteHost = "xenonbrowser.com"

    public struct BundledResource: Equatable, Sendable {
        public let data: Data
        public let mimeType: String

        public init(data: Data, mimeType: String) {
            self.data = data
            self.mimeType = mimeType
        }
    }

    /// The page of what changed in `version`. The release of each version publishes its own.
    public static func page(_ version: String) -> URL {
        URL(string: "https://xenonbrowser.com/changelog")!.appending(path: version)
    }

    /// The numbers of a dotted version, to compare with `lexicographicallyPrecedes`. Trailing zeros are dropped,
    /// so 1.10 and 1.10.0 are the same version. Nil when a part is anything but a plain number.
    static func versionNumbers(_ version: String) -> [Int]? {
        var numbers = version.split(separator: ".", omittingEmptySubsequences: false).compactMap { Int($0) }
        guard !numbers.isEmpty, numbers.allSatisfy({ $0 >= 0 }),
              numbers.map(String.init).joined(separator: ".") == version else { return nil }
        while numbers.last == 0 { numbers.removeLast() }
        return numbers
    }

    /// Whether the notes of the `running` version are owed to whoever opens Xenon: after an update, and not on
    /// a first launch. `last` is the version that ran before, which a Xenon older than this question never
    /// wrote down, so `usedBefore` tells its update from a first launch.
    public static func owed(running: String, last: String?, usedBefore: Bool) -> Bool {
        last.map { $0 != running } ?? usedBefore
    }

    /// Maps an `https://xenonbrowser.com/changelog` (or `/changelog/<version>`) URL to its internal
    /// `xenon-bundled://` URL when the matching HTML file is present in `directory`.
    public static func bundledURL(for url: URL, in directory: URL) -> URL? {
        bundledURL(for: url, pages: bundledPages(in: directory))
    }

    public static func bundledPages(in directory: URL) -> Set<String> {
        Set((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
    }

    public static func bundledURL(for url: URL, pages: Set<String>) -> URL? {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(),
              host == siteHost || host == "www.\(siteHost)",
              let page = bundledPage(for: url) else { return nil }
        guard pages.contains(page.fileName) else { return nil }
        var components = URLComponents()
        components.scheme = bundledScheme
        components.host = siteHost
        components.path = page.path
        components.percentEncodedQuery = url.query(percentEncoded: true)
        components.fragment = url.fragment
        return components.url
    }

    /// Converts an internal `xenon-bundled://` URL back to its canonical `https://xenonbrowser.com` URL
    /// for the address bar, share sheet, history, and saved sessions. Leaves all other URLs unchanged.
    public static func publicURL(for url: URL) -> URL {
        guard url.scheme?.lowercased() == bundledScheme,
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url
        }
        components.scheme = "https"
        components.host = siteHost
        return components.url ?? url
    }

    /// Resolves a `xenon-bundled://xenonbrowser.com/...` request to its bundled HTML or static asset bytes
    /// inside `directory`.
    public static func bundledResource(for url: URL, in directory: URL, isTestFlight: Bool = false) -> BundledResource? {
        guard url.scheme?.lowercased() == bundledScheme,
              url.host?.lowercased() == siteHost else { return nil }

        let parts = url.pathComponents.filter { $0 != "/" }
        if parts.first == "changelog" {
            guard let page = bundledPage(for: url) else { return nil }
            // Only the installed version and the index have TestFlight overrides.
            let beta = directory.appending(path: "testflight").appending(path: page.fileName)
            let file = isTestFlight && FileManager.default.fileExists(atPath: beta.path)
                ? beta : directory.appending(path: page.fileName)
            guard let data = try? Data(contentsOf: file) else { return nil }
            return BundledResource(data: data, mimeType: "text/html; charset=utf-8")
        }

        guard !parts.isEmpty,
              parts.allSatisfy(isSafePathSegment),
              let last = parts.last,
              let mimeType = assetMimeType(for: last) else { return nil }

        let file = parts.reduce(directory) { $0.appending(path: $1) }
        guard let data = try? Data(contentsOf: file) else { return nil }
        return BundledResource(data: data, mimeType: mimeType)
    }

    private static func bundledPage(for url: URL) -> (path: String, fileName: String)? {
        let parts = url.pathComponents.filter { $0 != "/" }
        guard parts.first == "changelog" else { return nil }
        if parts.count == 1 { return ("/changelog", "index.html") }
        guard parts.count == 2 else { return nil }
        let version = parts[1]
        guard isSafePathSegment(version) else { return nil }
        return ("/changelog/\(version)", "\(version).html")
    }

    private static func isSafePathSegment(_ segment: String) -> Bool {
        !segment.isEmpty
            && !segment.hasPrefix(".")
            && segment.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) }
    }

    private static func assetMimeType(for fileName: String) -> String? {
        switch URL(fileURLWithPath: fileName).pathExtension.lowercased() {
        case "css": "text/css; charset=utf-8"
        case "js": "text/javascript; charset=utf-8"
        case "png": "image/png"
        case "svg": "image/svg+xml"
        case "woff2": "font/woff2"
        default: nil
        }
    }
}
