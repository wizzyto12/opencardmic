import Foundation
import CallKit

/// Watches phone calls. It counts calls that have not ended, ringing ones included; it never sees call content.
@MainActor
final class CallMonitor: NSObject, CXCallObserverDelegate {
    private let observer = CXCallObserver()
    var onChange: (() -> Void)?
    var onLog: ((String) -> Void)?
    /// A call was reported connected since the last time no call was active.
    private(set) var connectedSeen = false

    override init() {
        super.init()
        observer.setDelegate(self, queue: DispatchQueue.main)
    }

    var countedCalls: [CountedCall] {
        return observer.calls.filter {
            CallCounting.counts(outgoing: $0.isOutgoing, connected: $0.hasConnected, ended: $0.hasEnded)
        }.map { CountedCall(id: $0.uuid.uuidString, outgoing: $0.isOutgoing, connected: $0.hasConnected) }
    }

    /// Called once the tracker has seen the end of an episode.
    func clearConnectedSeen() { connectedSeen = false }

    var activeCallCount: Int { return countedCalls.count }

    /// Every call the observer currently holds, for the wake diagnostics.
    var snapshotLines: [String] {
        return observer.calls.map { WakeLines.call(id: $0.uuid.uuidString, outgoing: $0.isOutgoing, connected: $0.hasConnected, ended: $0.hasEnded) }
    }

    nonisolated func callObserver(_ callObserver: CXCallObserver, callChanged call: CXCall) {
        let connected = call.hasConnected
        let line = "Call event: id \(call.uuid.uuidString.prefix(8)) outgoing \(call.isOutgoing) "
            + "connected \(call.hasConnected) ended \(call.hasEnded) onHold \(call.isOnHold)"
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            if connected { self.connectedSeen = true }
            self.onLog?(line + " · active \(self.activeCallCount)")
            self.onChange?()
        }
    }
}
