import XCTest
@testable import OpenCardMic

final class DeviceLeaseTests: XCTestCase {
    func testOneHolderAtATimeAndReleaseIsIdempotent() {
        let lease = DeviceLease()
        let a = lease.tryAcquire(.diagnostics)
        XCTAssertNotNil(a)
        XCTAssertNil(lease.tryAcquire(.snapshot))
        XCTAssertNil(lease.tryAcquire(.firmware), "tryAcquire never preempts")
        lease.release(a)
        lease.release(a)
        XCTAssertTrue(lease.isFree)
        let b = lease.tryAcquire(.pair)
        lease.release(a)
        XCTAssertTrue(lease.isHeld(by: .pair), "a stale token cannot release a newer lease")
        lease.release(b)
        XCTAssertTrue(lease.isFree)
    }

    func testPriorityOrder() {
        XCTAssertTrue(DeviceOp.sync.rank < DeviceOp.probe.rank)
        XCTAssertTrue(DeviceOp.diagnostics.rank < DeviceOp.pair.rank)
        XCTAssertTrue(DeviceOp.pair.rank < DeviceOp.call.rank)
        XCTAssertTrue(DeviceOp.call.rank < DeviceOp.firmware.rank)
    }

    func testCallPreemptsSyncAndWaitsForItsRelease() async {
        let lease = DeviceLease()
        var stoppedBy: DeviceOp?
        var syncToken: DeviceLease.Token?
        syncToken = lease.tryAcquire(.sync, onPreempt: { by in
            stoppedBy = by
            Task { try? await Task.sleep(nanoseconds: 100_000_000); lease.release(syncToken) }
        })
        let call = await lease.acquire(.call, timeout: 3)
        XCTAssertEqual(stoppedBy, .call)
        XCTAssertEqual(call?.op, .call)
        XCTAssertTrue(lease.isHeld(by: .call))
    }

    func testHigherOrEqualHolderIsNeverWaitedOn() async {
        let lease = DeviceLease()
        _ = lease.tryAcquire(.firmware)
        let started = Date()
        let call = await lease.acquire(.call, timeout: 5)
        XCTAssertNil(call)
        XCTAssertLessThan(Date().timeIntervalSince(started), 1, "fails fast, no waiting on a higher holder")
        lease.release(lease.holder)
        _ = lease.tryAcquire(.diagnostics)
        let snap = await lease.acquire(.snapshot, timeout: 5)
        XCTAssertNil(snap, "equal rank does not preempt")
    }

    func testPreemptTimesOutWhenTheHolderNeverReleases() async {
        let lease = DeviceLease()
        _ = lease.tryAcquire(.sync)
        let t = await lease.acquire(.firmware, timeout: 0.2)
        XCTAssertNil(t)
        XCTAssertTrue(lease.isHeld(by: .sync))
    }

    func testAddDuringAnOpenProbeAsksTheProbeToStopAndWaitsForItsDisconnect() async {
        let lease = DeviceLease()
        var probeToken: DeviceLease.Token?
        var asked = false
        var linkOpen = true
        probeToken = lease.tryAcquire(.probe, onPreempt: { _ in
            asked = true
            Task {
                try? await Task.sleep(nanoseconds: 120_000_000)
                linkOpen = false
                lease.release(probeToken)
            }
        })
        let add = await lease.acquire(.add, timeout: 3)
        XCTAssertTrue(asked)
        XCTAssertFalse(linkOpen, "the add got the link only after the probe closed it")
        XCTAssertEqual(add?.op, .add)
    }

    func testCancelledAddKeepsTheLeaseUntilItsLinkIsClosedAndAnImmediateRetryWaitsForThat() async {
        let lease = DeviceLease()
        let first = lease.tryAcquire(.add)
        let none = await lease.acquire(.add, timeout: 0.1)
        XCTAssertNil(none, "an equal holder is not waited for by default")
        var closed = false
        Task {
            try? await Task.sleep(nanoseconds: 150_000_000)
            closed = true
            lease.release(first)
        }
        let retry = await lease.acquire(.add, timeout: 3, waitForSame: true)
        XCTAssertNotNil(retry)
        XCTAssertTrue(closed, "the retry started only after the cancelled add confirmed the disconnect")
        XCTAssertNil(lease.tryAcquire(.pair), "and it holds the lease now")
    }

    func testWaitingForTheSameOperationNeverPreemptsAHigherHolder() async {
        let lease = DeviceLease()
        _ = lease.tryAcquire(.call)
        let none = await lease.acquire(.add, timeout: 5, waitForSame: true)
        XCTAssertNil(none)
        XCTAssertTrue(lease.isHeld(by: .call))
    }

    func testPairCancelHoldsTheLeaseThroughTheDisconnectBeforeARetry() async {
        let lease = DeviceLease()
        let pair = lease.tryAcquire(.pair)
        var disconnected = false
        Task {
            try? await Task.sleep(nanoseconds: 100_000_000)
            disconnected = true
            lease.release(pair)
        }
        let retry = await lease.acquire(.pair, timeout: 3, waitForSame: true)
        XCTAssertTrue(disconnected)
        XCTAssertEqual(retry?.op, .pair)
    }
}
