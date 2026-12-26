import Foundation

/// The JavaScript Xenon runs in pages. A bundle keeps it in PageScripts, one function expression to a file, so that
/// `scripts/page-scripts.test.mjs` can check it before it ships.
public struct PageScripts: Sendable {
    /// Each bundle's scripts are read once, by whoever asks first. The app does it off the main actor at launch.
    public static let core = PageScripts(in: .module)

    private let sources: [String: String]

    public init(in bundle: Bundle) {
        let files = bundle.urls(forResourcesWithExtension: "js", subdirectory: "PageScripts") ?? []
        sources = Dictionary(uniqueKeysWithValues: files.compactMap { file in
            (try? String(contentsOf: file, encoding: .utf8)).map { (file.deletingPathExtension().lastPathComponent, $0) }
        })
    }

    /// An expression that calls the script. Each argument is JavaScript as well: a JSON value, a function, or the name
    /// of one in scope where the call runs.
    public func call(_ name: String, _ arguments: String...) -> String {
        guard let source = sources[name] else { preconditionFailure("The bundle has no page script \(name)") }
        return "(\(source))(\(arguments.joined(separator: ", ")))"
    }
}
