import Foundation
import XCTest

/// User defaults and a folder that belong to one test and go when it ends. A Swift Testing suite keeps one as a
/// property, since every test gets a suite value of its own. An `XCTestCase` calls the methods below instead.
final class TestStorage: Sendable {
    private let name = "XenonTests.\(UUID().uuidString)"

    var defaults: UserDefaults { UserDefaults(suiteName: name)! }

    /// Not created yet: the code under test makes its own folder, and some tests need it missing.
    var directory: URL { .temporaryDirectory.appending(path: name) }

    func remove() {
        UserDefaults.standard.removePersistentDomain(forName: name)
        try? FileManager.default.removeItem(at: directory)
    }

    deinit { remove() }
}

extension XCTestCase {
    func makeIsolatedDefaults() -> UserDefaults { makeStorage().defaults }

    /// A path for a folder of the test's own, not created yet.
    func makeTemporaryDirectory() -> URL { makeStorage().directory }

    private func makeStorage() -> TestStorage {
        let storage = TestStorage()
        addTeardownBlock { storage.remove() }
        return storage
    }
}
