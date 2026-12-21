import Foundation
import Observation
import os

/// Only listed suffixes count here. The PSL's implicit "*" for unknown endings
/// would make file names look like addresses again.
public final class PublicSuffixList: Sendable {
    private let rules: Set<String>

    /// Split natively. NSString line enumeration on the loading task crashed a hosted launch in Foundation.
    init(_ text: String) {
        var rules = Set<String>()
        for line in text.split(whereSeparator: \.isNewline) {
            guard !line.hasPrefix("//"), let rule = line.split(whereSeparator: \.isWhitespace).first else { continue }
            rules.insert(rule.lowercased())
        }
        self.rules = rules
    }

    /// URLComponents.host supplies Unicode labels, like the list itself.
    func suffix(of host: String) -> Substring? {
        // Bound the work even when a long dotted passage is pasted into the field.
        guard host.count <= 253 else { return nil }
        var candidate = host[...]
        while let dot = candidate.firstIndex(of: ".") {
            let parent = candidate[candidate.index(after: dot)...]
            if rules.contains("!" + candidate) { return parent }
            if rules.contains(String(candidate)) || rules.contains("*." + parent) { return candidate }
            candidate = parent
        }
        return rules.contains(String(candidate)) ? candidate : nil
    }

    /// The shared task starts once at launch. A resolver created during the read
    /// sees the result on its next lookup without ever waiting for the task.
    static let bundled = Source()
    static let loading = bundled.load {
        Bundle.main.url(forResource: "public_suffix_list", withExtension: "dat")
    }

    public static func preload() { _ = loading }

    @Observable final class Source: Sendable {
        private let published = OSAllocatedUnfairLock<PublicSuffixList?>(initialState: nil)

        var current: PublicSuffixList? {
            access(keyPath: \.current)
            return published.withLock { $0 }
        }

        func load(resource: @escaping @Sendable () async -> URL?) -> Task<Void, Never> {
            Task.detached {
                guard let url = await resource(), let data = try? Data(contentsOf: url) else { return }
                let list = PublicSuffixList(String(decoding: data, as: UTF8.self))
                await MainActor.run {
                    self.withMutation(keyPath: \.current) {
                        self.published.withLock { $0 = list }
                    }
                }
            }
        }
    }
}
