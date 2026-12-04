import XCTest
@testable import OpenCardMic

@MainActor
final class OneShotWaiterTests: XCTestCase {
    private func waitUntilPending(_ w: OneShotWaiter<Void>) async {
        for _ in 0..<200 where !w.isPending { await Task.yield() }
    }

    private func start(_ w: OneShotWaiter<Void>, tag: String, timeout: Double = 5) -> Task<Result<Void, Error>, Never> {
        return Task { @MainActor in
            do {
                try await w.wait(tag: tag, timeout: timeout, onTimeout: { .failure(StepTimeout(tag)) }, start: {})
                return .success(())
            } catch {
                return .failure(error)
            }
        }
    }

    func testCompleteResumesExactlyOnce() async {
        let w = OneShotWaiter<Void>()
        let t = start(w, tag: "connect")
        await waitUntilPending(w)
        XCTAssertTrue(w.complete(tag: "connect", .success(())))
        XCTAssertFalse(w.complete(tag: "connect", .success(())))
        XCTAssertFalse(w.resolveAny(.failure(SyncFailure("late"))))
        if case .failure = await t.value { XCTFail("expected success") }
    }

    func testLateCallbackForAnotherStepCannotAdvance() async {
        let w = OneShotWaiter<Void>()
        let t = start(w, tag: "connect")
        await waitUntilPending(w)
        XCTAssertFalse(w.complete(tag: "services", .success(())))
        XCTAssertFalse(w.complete(tag: "write:6E400003", .success(())))
        XCTAssertTrue(w.isPending)
        w.complete(tag: "connect", .success(()))
        _ = await t.value
    }

    func testTimeoutUsesTimeoutResult() async {
        let w = OneShotWaiter<Void>()
        let t = start(w, tag: "connect", timeout: 0.05)
        if case .success = await t.value { XCTFail("expected timeout") }
        XCTAssertFalse(w.isPending)
        XCTAssertFalse(w.complete(tag: "connect", .success(())))
    }

    func testSecondWaitNeverOverwritesOccupiedOne() async {
        let w = OneShotWaiter<Void>()
        let first = start(w, tag: "connect")
        await waitUntilPending(w)
        let second = start(w, tag: "services")
        if case .success = await second.value { XCTFail("second wait must be refused") }
        XCTAssertEqual(w.pendingTag, "connect")
        w.complete(tag: "connect", .success(()))
        _ = await first.value
    }

    func testStopAtEveryPhaseBeforeAndAfterRegistration() async {
        let phases = ["powerOn", "scan", "connect", "services", "characteristics",
                      "subscribe:6E400002", "subscribe:6E400006", "write:6E400003", "disconnect"]
        for tag in phases {
            let w = OneShotWaiter<Void>()
            let t = start(w, tag: tag)
            await waitUntilPending(w)
            t.cancel()
            let r = await t.value
            if case .success = r { XCTFail("\(tag): cancel must throw") }
            if case .failure(let e) = r { XCTAssertTrue(e is CancellationError, "\(tag)") }
            XCTAssertFalse(w.isPending, tag)

            let early = start(w, tag: tag)
            early.cancel()
            if case .success = await early.value { XCTFail("\(tag): cancel before registration must throw") }
            XCTAssertFalse(w.isPending, tag)
        }
    }

    func testDoubleCancelAndRaceWithCompletion() async {
        let w = OneShotWaiter<Void>()
        let t = start(w, tag: "connect")
        await waitUntilPending(w)
        t.cancel()
        t.cancel()
        w.complete(tag: "connect", .success(()))
        _ = await t.value
        XCTAssertFalse(w.isPending)
    }

    func testValueWaiterDeliversTimeoutNil() async throws {
        let w = OneShotWaiter<UUID?>()
        let v = try await w.wait(tag: "scan", timeout: 0.05, onTimeout: { .success(nil) }, start: {})
        XCTAssertNil(v)
    }
}

final class RunControlTests: XCTestCase {
    func testDoubleStopIsHarmless() {
        var c = RunControl()
        let g = c.begin()
        XCTAssertTrue(c.isCurrent(g))
        XCTAssertTrue(c.requestStop(.user))
        XCTAssertFalse(c.requestStop(.user))
        XCTAssertEqual(c.stopState, .stopping)
        XCTAssertFalse(c.canStart)
    }

    func testLateCallbacksFromPreviousGenerationAreIgnored() {
        var c = RunControl()
        let old = c.begin()
        c.requestStop(.user)
        XCTAssertFalse(c.isCurrent(old))
        c.finish()
        XCTAssertEqual(c.stopState, .stopped)
        let new = c.begin()
        XCTAssertFalse(c.isCurrent(old))
        XCTAssertTrue(c.isCurrent(new))
        XCTAssertEqual(c.stopState, .none)
    }

    func testStopOutsideARunDoesNothing() {
        var c = RunControl()
        XCTAssertFalse(c.requestStop(.user))
        XCTAssertEqual(c.stopState, .none)
    }

    func testBackgroundAndReleaseStopsAreNotReportedAsUserStopped() {
        for reason in [StopReason.background, .release] {
            var c = RunControl()
            _ = c.begin()
            c.requestStop(reason)
            c.finish()
            XCTAssertEqual(c.stopState, .none)
            XCTAssertTrue(c.canStart)
        }
    }

    func testLifecyclePolicy() {
        XCTAssertEqual(LifecyclePolicy.action(from: .active, to: .inactive), .none)
        XCTAssertEqual(LifecyclePolicy.action(from: .inactive, to: .active), .none)
        XCTAssertEqual(LifecyclePolicy.action(from: .inactive, to: .background), .enterBackground, "a sync run is not stopped by the background; only the add-device search ends")
        XCTAssertEqual(LifecyclePolicy.action(from: .background, to: .active), .resume)
    }

    func testStoppedIsNotSuccessNetworkFailureOrMissingDevice() {
        let s = RunSummary.make(sync: true, stopped: true, cardFound: false, bleSkipped: true, bleError: "x",
                                downloaded: 2, failed: 0, uploaded: 1, uploadFail: 0, pending: 1,
                                serverStatus: .unreachable)
        XCTAssertFalse(s.ok)
        XCTAssertTrue(s.text.hasPrefix("Stopped"))
        XCTAssertFalse(s.text.contains("device not found"))
        XCTAssertFalse(s.text.contains("server unavailable"))
        XCTAssertFalse(s.text.contains("BLE error"))
        XCTAssertEqual(HomeLogic.stopLabel(.stopping), "Stopping…")
        XCTAssertEqual(HomeLogic.stopLabel(.none), "Stop Sync")
        XCTAssertEqual(HomeLogic.idleHeadline(states: [], pending: 0, lastSyncOK: true, serverOK: true,
                                              hasLastSync: true, stopped: true), .stopped)
    }

    func testRunSummaryNormalRuns() {
        let ok = RunSummary.make(sync: true, stopped: false, cardFound: true, bleSkipped: false, bleError: nil,
                                 downloaded: 1, failed: 0, uploaded: 1, uploadFail: 0, pending: 0, serverStatus: .ok("S"))
        XCTAssertTrue(ok.ok)
        let missing = RunSummary.make(sync: true, stopped: false, cardFound: false, bleSkipped: false, bleError: nil,
                                      downloaded: 0, failed: 0, uploaded: 0, uploadFail: 0, pending: 0, serverStatus: .ok("S"))
        XCTAssertFalse(missing.ok)
        XCTAssertTrue(missing.text.contains("device not found"))
    }
}

final class ReleasedDeviceTests: XCTestCase {
    private let card = PairedCard(serial: "SN1", name: "AI Note", peripheralUUID: UUID())

    private func state(released: Bool, run: RunMode? = nil, missing: Bool = false,
                       bt: BluetoothStatus = .ready, add: AddPhase? = nil) -> HomeState {
        return HomeLogic.resolveHomeState(addPhase: add, bluetooth: bt, selectedCard: card,
                                          selectedReleased: released, runMode: run, cardMissing: missing)
    }

    func testReleasedShowsReleasedNotMissing() {
        XCTAssertEqual(state(released: true, missing: true), .released("AI Note"))
        XCTAssertEqual(state(released: true, bt: .preparing), .released("AI Note"))
        XCTAssertEqual(state(released: false, missing: true), .cardMissing("AI Note"))
    }

    func testReleasedDuringTeardownStillShowsSyncing() {
        XCTAssertEqual(state(released: true, run: .sync), .syncing)
        XCTAssertEqual(state(released: true, run: .uploadsOnly), .released("AI Note"))
    }

    func testBluetoothAndAddingStillTakePriority() {
        XCTAssertEqual(state(released: true, bt: .off), .bluetoothOff)
        XCTAssertEqual(state(released: true, add: .scanning), .adding(.scanning))
    }

    func testAutoSyncSkipsReleasedDevice() {
        XCTAssertFalse(HomeLogic.mayAutoSync(autoSync: true, selectedReleased: true, hasCard: true))
        XCTAssertTrue(HomeLogic.mayAutoSync(autoSync: true, selectedReleased: false, hasCard: true))
        XCTAssertFalse(HomeLogic.mayAutoSync(autoSync: false, selectedReleased: false, hasCard: true))
        XCTAssertFalse(HomeLogic.mayAutoSync(autoSync: true, selectedReleased: false, hasCard: false))
    }
}
