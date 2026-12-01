import Foundation
import CallKit

/// Watches phone calls. It only counts calls that are connected and not ended; it never sees call content.
@MainActor
final class CallMonitor: NSObject, CXCallObserverDelegate {
    private let observer = CXCallObserver()
    var onChange: (() -> Void)?

    override init() {
        super.init()
        observer.setDelegate(self, queue: DispatchQueue.main)
    }

    var activeConnectedCount: Int {
        return observer.calls.filter { $0.hasConnected && !$0.hasEnded }.count
    }

    nonisolated func callObserver(_ callObserver: CXCallObserver, callChanged call: CXCall) {
        Task { @MainActor [weak self] in
            self?.onChange?()
        }
    }
}
