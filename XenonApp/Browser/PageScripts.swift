import Foundation
import XenonCore

extension PageScripts {
    static let app = PageScripts(in: .main)

    /// Reads every script now, so that no tab waits on a file.
    static func preload() { Task.detached(priority: .userInitiated) { _ = (app, core) } }
}
