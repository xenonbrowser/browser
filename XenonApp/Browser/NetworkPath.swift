import Combine
import Network

/// Whether the device has a network it can use. The app keeps one.
@MainActor
final class NetworkPath {
    static let shared: NetworkPath = {
        let path = NetworkPath()
        path.watch()
        return path
    }()

    /// A network can be used again after none could.
    let returned = PassthroughSubject<Void, Never>()
    private var usable = true

    /// The system watches on a queue of its own. Only its answers reach the main actor, in order.
    private func watch() {
        Task.detached(priority: .utility) { [weak self] in
            for await path in NWPathMonitor() {
                await self?.note(usable: path.status == .satisfied)
            }
        }
    }

    func note(usable: Bool) {
        let returns = usable && !self.usable
        self.usable = usable
        if returns { returned.send() }
    }
}
