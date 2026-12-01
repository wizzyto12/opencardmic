import Foundation
import CallKit

/// Watches phone calls. It only counts calls that are connected and not ended; it never sees call content.
@MainActor
final class CallMonitor: NSObject, CXCallObserverDelegate {
    private let observer = CXCallObserver()
    var onChange: (() -> Void)?
    var onLog: ((String) -> Void)?

    override init() {
        super.init()
        observer.setDelegate(self, queue: DispatchQueue.main)
    }

    var activeConnectedCount: Int {
        return observer.calls.filter {
            CallCounting.counts(outgoing: $0.isOutgoing, connected: $0.hasConnected, ended: $0.hasEnded)
        }.count
    }

    nonisolated func callObserver(_ callObserver: CXCallObserver, callChanged call: CXCall) {
        let line = "Call event: id \(call.uuid.uuidString.prefix(8)) outgoing \(call.isOutgoing) "
            + "connected \(call.hasConnected) ended \(call.hasEnded) onHold \(call.isOnHold)"
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            self.onLog?(line + " · active \(self.activeConnectedCount)")
            self.onChange?()
        }
    }
}
