import XCTest
@testable import OpenCardMic

final class BackgroundSyncTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    func testGoingToTheBackgroundNeverAsksForAStop() {
        for old in [AppPhase.active, .inactive] {
            XCTAssertEqual(LifecyclePolicy.action(from: old, to: .background), .enterBackground)
        }
        XCTAssertNotEqual(String(describing: LifecyclePolicy.action(from: .active, to: .background)), "stopRun")
    }

    func testAwakeForCallsNeedsCallRecordingAndSomethingThatKeepsTheAppRunning() {
        XCTAssertTrue(BackgroundSyncPolicy.awakeForCalls(callRecordingEnabled: true, keepAliveRunning: true, heartbeatArmed: false, linkOpen: false))
        XCTAssertTrue(BackgroundSyncPolicy.awakeForCalls(callRecordingEnabled: true, keepAliveRunning: false, heartbeatArmed: true, linkOpen: false))
        XCTAssertTrue(BackgroundSyncPolicy.awakeForCalls(callRecordingEnabled: true, keepAliveRunning: false, heartbeatArmed: false, linkOpen: true))
        XCTAssertFalse(BackgroundSyncPolicy.awakeForCalls(callRecordingEnabled: true, keepAliveRunning: false, heartbeatArmed: false, linkOpen: false))
        XCTAssertFalse(BackgroundSyncPolicy.awakeForCalls(callRecordingEnabled: false, keepAliveRunning: true, heartbeatArmed: true, linkOpen: true))
    }

    func testAutoSyncStartsInTheBackgroundOnlyWhenAwakeForCalls() {
        XCTAssertTrue(BackgroundSyncPolicy.mayStart(phase: .active, awakeForCalls: false))
        XCTAssertTrue(BackgroundSyncPolicy.mayStart(phase: .inactive, awakeForCalls: false))
        XCTAssertFalse(BackgroundSyncPolicy.mayStart(phase: .background, awakeForCalls: false))
        XCTAssertTrue(BackgroundSyncPolicy.mayStart(phase: .background, awakeForCalls: true))
    }

    func testAnActiveCallOrAnAppRecordingDefersTheSync() {
        XCTAssertTrue(BackgroundSyncPolicy.deferredByCall(callRecordingEnabled: true, activeCalls: 1, appRecording: false))
        XCTAssertTrue(BackgroundSyncPolicy.deferredByCall(callRecordingEnabled: false, activeCalls: 0, appRecording: true))
        XCTAssertFalse(BackgroundSyncPolicy.deferredByCall(callRecordingEnabled: true, activeCalls: 0, appRecording: false))
        XCTAssertFalse(BackgroundSyncPolicy.deferredByCall(callRecordingEnabled: false, activeCalls: 2, appRecording: false), "calls only matter while they are recorded")
    }

    func testTheStopPlanFiresInTheBackgroundWhenTheAppIsAwake() {
        var plan = StopSyncPlan()
        plan.noteStop(at: t0)
        var b = StopSyncBlockers()
        b.background = true
        XCTAssertEqual(plan.evaluate(at: t0.addingTimeInterval(4), blockers: b), .wait)
        b.background = false
        XCTAssertEqual(plan.evaluate(at: t0.addingTimeInterval(5), blockers: b), .fire)
    }

    func testACallStopsARunningSyncAndStaysAheadOfIt() {
        XCTAssertEqual(CallPreemptionPolicy.plan(enabled: true, released: false, activeCalls: 1, appRecording: false, runActive: true, stopping: false),
                       .stopRunThenStart, "the same in the background")
        XCTAssertFalse(CallPreemptionPolicy.pausesAutomatic(.preemptedByCall), "Automatic stays on and syncs again after the call")
        let lease = DeviceLease()
        XCTAssertNotNil(lease.tryAcquire(.sync, onPreempt: { _ in }))
        XCTAssertNil(lease.tryAcquire(.sync))
        XCTAssertGreaterThan(DeviceOp.call.rank, DeviceOp.sync.rank)
    }

    func testACallPreemptsARunningSyncThroughTheLease() async {
        let lease = DeviceLease()
        var stoppedBy: DeviceOp?
        let sync = lease.tryAcquire(.sync, onPreempt: { stoppedBy = $0 })
        Task {
            try? await Task.sleep(nanoseconds: 50_000_000)
            lease.release(sync)
        }
        let call = await lease.acquire(.call)
        XCTAssertNotNil(call)
        XCTAssertEqual(stoppedBy, .call)
    }

    // MARK: dead-man's switch

    func testTheReminderIsScheduledWhileCallRecordingIsOn() {
        var d = DeadManSwitch()
        XCTAssertEqual(d.touch(wanted: true, now: t0), .schedule)
        XCTAssertEqual(DeadManSwitch.delay, 300)
    }

    func testReschedulesAreRateLimited() {
        var d = DeadManSwitch()
        _ = d.touch(wanted: true, now: t0)
        XCTAssertEqual(d.touch(wanted: true, now: t0.addingTimeInterval(10)), .none)
        XCTAssertEqual(d.touch(wanted: true, now: t0.addingTimeInterval(44)), .none)
        XCTAssertEqual(d.touch(wanted: true, now: t0.addingTimeInterval(45)), .schedule)
        XCTAssertEqual(d.touch(wanted: true, now: t0.addingTimeInterval(50)), .none)
        XCTAssertEqual(d.touch(wanted: true, force: true, now: t0.addingTimeInterval(51)), .schedule, "a phase change always re-dates it")
    }

    func testThePendingReminderIsAlwaysFarAheadOfItsDate() {
        XCTAssertGreaterThan(DeadManSwitch.delay - DeadManSwitch.minSpacing, 200)
    }

    func testTurningCallRecordingOffCancelsIt() {
        var d = DeadManSwitch()
        _ = d.touch(wanted: true, now: t0)
        XCTAssertEqual(d.touch(wanted: false, now: t0.addingTimeInterval(1)), .cancel)
        XCTAssertEqual(d.touch(wanted: false, now: t0.addingTimeInterval(2)), .none)
        XCTAssertEqual(d.touch(wanted: false, force: true, now: t0.addingTimeInterval(3)), .cancel)
        XCTAssertEqual(d.touch(wanted: true, now: t0.addingTimeInterval(4)), .schedule, "switching it on again arms at once")
    }

    func testLaunchRearmsEvenWithinTheSpacing() {
        var d = DeadManSwitch()
        _ = d.touch(wanted: true, now: t0)
        d.reset()
        XCTAssertEqual(d.touch(wanted: true, now: t0.addingTimeInterval(1)), .schedule)
    }

    func testAClockStepBackwardsReschedules() {
        var d = DeadManSwitch()
        _ = d.touch(wanted: true, now: t0)
        XCTAssertEqual(d.touch(wanted: true, now: t0.addingTimeInterval(-100)), .schedule)
    }

    func testTheTerminationNoticeReplacesTheReminderInsteadOfDoubling() {
        XCTAssertEqual(AppClosedWarning.identifier, DeadManSwitch.identifier)
        XCTAssertEqual(Copy.Calls.closedTitle, "Call recording is off")
        XCTAssertEqual(Copy.Calls.closedBody, "Open OpenCardMic to turn it back on.")
    }

    // MARK: serialised writes

    @MainActor
    func testTheGateServesWritersOneAtATimeInArrivalOrder() async {
        let gate = AsyncGate()
        var log: [String] = []
        await gate.acquire()
        let a = Task { @MainActor in
            await gate.acquire()
            log.append("a")
            gate.release()
        }
        let b = Task { @MainActor in
            await gate.acquire()
            log.append("b")
            gate.release()
        }
        try? await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(log, [], "nothing runs while the first writer holds the gate")
        gate.release()
        await a.value
        await b.value
        XCTAssertEqual(log, ["a", "b"])
        XCTAssertFalse(gate.isBusy)
    }
}
