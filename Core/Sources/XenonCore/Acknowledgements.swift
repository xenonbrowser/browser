import Foundation

/// A third-party component Xenon ships, as Settings › About › Acknowledgements credits it. The list is
/// `XenonApp/Resources/Acknowledgements.json`, in the order the page shows it.
public struct Acknowledgement: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var name: String
    /// What Xenon uses the component for.
    public var use: String
    public var copyright: String
    public var url: URL
    /// The licence's name.
    public var license: String
    /// Where the build put the licence text in the app, from the component's package or the pinned SPDX list.
    public var licenseFile: String?
}

/// A licence text the build copied into the app.
public enum LicenseFile {
    /// The paragraphs of the licence at `path` among `resources`. The files wrap their lines for a terminal, so
    /// each paragraph is joined to wrap to the screen instead. Empty when there is no such file.
    public static func paragraphs(at path: String, in resources: URL) -> [String] {
        guard let data = try? Data(contentsOf: resources.appending(path: path)) else { return [] }
        // The SPDX list keeps each licence as JSON, with the text in `licenseText`.
        let text = path.hasSuffix(".json")
            ? (try? JSONDecoder().decode(Standard.self, from: data))?.licenseText
            : String(data: data, encoding: .utf8)
        return (text ?? "").components(separatedBy: "\n\n")
            .map { $0.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: " ") }
            .filter { !$0.isEmpty }
    }

    private struct Standard: Decodable {
        let licenseText: String
    }
}
