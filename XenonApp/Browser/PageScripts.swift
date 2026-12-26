import Foundation
import XenonCore

extension PageScripts {
    static let app = PageScripts(in: .main)
    @MainActor static var reading = Task.detached(priority: .userInitiated) { _ = (app, core) }
    /// Until then, asking for a script on the main actor would join the read.
    @MainActor static var loaded = false

    /// A tab opens without its scripts, and each navigation waits here before its page can need one.
    @MainActor static func load() async {
        guard !loaded else { return }
        await reading.value
        loaded = true
    }
}
