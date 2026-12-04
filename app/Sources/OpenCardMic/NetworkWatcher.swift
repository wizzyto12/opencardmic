import Foundation
import Network

/// Reports when the network becomes usable. The path monitor is the only thing that retries uploads that failed for want
/// of a connection; there is no timer for it.
@MainActor
final class NetworkWatcher {
    private let monitor = NWPathMonitor()
    var onChange: ((Bool) -> Void)?

    func start() {
        monitor.pathUpdateHandler = { [weak self] path in
            let satisfied = path.status == .satisfied
            Task { @MainActor in self?.onChange?(satisfied) }
        }
        monitor.start(queue: DispatchQueue(label: "opencardmic.network"))
    }

    func stop() { monitor.cancel() }
}
