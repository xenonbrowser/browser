import Foundation
import Observation
import os

/// A value read once off the main actor. Whoever looks before the read ends sees nil and is told when it arrives,
/// so no caller ever waits on a file.
@Observable public final class AsyncResource<Value: Sendable>: Sendable {
    private let published = OSAllocatedUnfairLock<Value?>(initialState: nil)

    public init() {}

    public var current: Value? {
        access(keyPath: \.current)
        return published.withLock { $0 }
    }

    @MainActor func clear() {
        withMutation(keyPath: \.current) {
            published.withLock { $0 = nil }
        }
    }

    /// Runs `read` in a detached task. A nil answer leaves `current` as it was.
    @discardableResult public func loadDetached(_ read: @escaping @Sendable () async -> Value?) -> Task<Void, Never> {
        Task.detached {
            guard let value = await read() else { return }
            await MainActor.run {
                guard !Task.isCancelled else { return }
                self.withMutation(keyPath: \.current) {
                    self.published.withLock { $0 = value }
                }
            }
        }
    }
}
