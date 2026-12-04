import Foundation

/// Installs one verified release on a connected device, one part at a time in manifest order:
/// prepare (F6) -> stream the file -> finalize (F6 02) -> trigger (E6) -> reconnect -> confirm the version.
/// Nothing here downloads or decides whether an update may start; the caller has done both.
actor FirmwareInstaller {
    struct Hooks {
        let session: CardSession
        let log: @MainActor (String) -> Void
        let progress: @MainActor (FirmwareProgress) -> Void
        /// The phase and how many parts have had their apply trigger sent (including the one being triggered).
        let persist: @MainActor (FirmwarePhase, Int) -> Void
        let reconnect: @MainActor (Int) async throws -> DeviceInfo
    }

    static let reconnectWindow = FirmwareApplyPolicy.reconnectWindow
    static let applyWindow = FirmwareApplyPolicy.window
    static let reconnectPause = FirmwareApplyPolicy.reconnectPause

    private var running = false

    func install(release: FirmwareRelease,
                 files: [OtaTarget: URL],
                 startVersion: FirmwareVersion,
                 startPart: Int = 0,
                 hooks: Hooks) async throws -> FirmwareVersion {
        guard !running else { throw SyncFailure("An update is already running") }
        running = true
        defer { running = false }

        let startedAt = Date()
        func ms() -> Int { Int(Date().timeIntervalSince(startedAt) * 1000) }
        func say(_ text: String) async { await hooks.log("Firmware [\(ms()) ms] \(text)") }

        let total = release.totalBytes
        // A resumed install (after re-pairing) starts at the first part that was never triggered; earlier bytes count as done.
        var completed = release.parts.prefix(startPart).reduce(0) { $0 + $1.size }
        var confirmed = startVersion

        await say("Installing \(release.id) (\(release.parts.count) part(s), \(total) B) over \(startVersion)")
        for (index, part) in release.parts.enumerated() where index >= startPart {
            guard let url = files[part.target], let md5 = part.md5Bytes else {
                throw SyncFailure("Download failed")
            }
            let isLast = index == release.parts.count - 1
            let base = completed

            var redos = 0
            while true {
                var attempt = 0
                while true {
                    attempt += 1
                    try Task.checkCancellation()
                    await hooks.progress(FirmwareProgress(phase: .installing,
                                                          fraction: FirmwareProgressMath.overall(completedBytes: base, currentBytes: 0, totalBytes: total),
                                                          cancelable: true))
                    await hooks.persist(.installing, index)
                    await say("\(part.target.rawValue): prepare (attempt \(attempt))")
                    var busyRetries = 0
                    prepare: while true {
                        switch try await hooks.session.otaPrepare(target: part.target, md5: md5) {
                        case .ready:
                            await say("\(part.target.rawValue): device ready")
                            break prepare
                        case .notReady(let code):
                            if OtaPrepareBusyPolicy.shouldRetry(code: code, retriesDone: busyRetries) {
                                busyRetries += 1
                                await say("\(part.target.rawValue): device busy (F6 00), asking again (\(busyRetries)/\(OtaPrepareBusyPolicy.maxRetries))")
                                try await Task.sleep(nanoseconds: OtaPrepareBusyPolicy.pauseNanoseconds)
                                continue prepare
                            }
                            await say("\(part.target.rawValue): not ready, reply F6 \(String(format: "%02x", Int(code)))")
                            throw SyncFailure("Device not ready")
                        case .noReply:
                            await say("\(part.target.rawValue): no reply to prepare")
                            throw SyncFailure("No reply from the device")
                        }
                    }

                    try await hooks.session.otaSendFile(url: url, size: part.size) { sent in
                        hooks.progress(FirmwareProgress(phase: .installing,
                                                        fraction: FirmwareProgressMath.overall(completedBytes: base, currentBytes: sent, totalBytes: total),
                                                        cancelable: true))
                    }
                    await hooks.progress(FirmwareProgress(phase: .installing,
                                                          fraction: FirmwareProgressMath.overall(completedBytes: base, currentBytes: part.size, totalBytes: total),
                                                          cancelable: false))
                    await say("\(part.target.rawValue): sent, verifying")
                    let matches = try await hooks.session.otaFinalize()
                    await say("\(part.target.rawValue): device checksum \(matches.map { $0 ? "matches (F6 02)" : "mismatch (F6 03)" } ?? "reply lost")")
                    if matches == true { break }
                    // A lost reply is handled like a mismatch: the part is prepared and sent again once. E6 is never sent
                    // on anything but a verified F6 02.
                    if attempt >= 2 { throw SyncFailure(matches == nil ? "No reply from the device" : "The device rejected the file") }
                }

                await hooks.persist(.restarting, index + 1)
                await hooks.progress(FirmwareProgress(phase: .restarting, fraction: 1, cancelable: false))
                await say("\(part.target.rawValue): E6 \(String(format: "%02x", Int(part.target.triggerSelector)))")
                let outcome = try await hooks.session.otaTrigger(target: part.target)
                if outcome == .refused {
                    let rolledBack = OtaLifecycle.marker(after: outcome, partIndex: index)
                    await hooks.persist(rolledBack.phase, rolledBack.doneParts)
                    // The session already asked twice (the second after a short pause): the part is transferred anew (F6 01, data, F6 02, E6), once.
                    redos += 1
                    guard OtaRefusalPolicy.decide(redosDone: redos - 1) == .redoTransfer else {
                        await say("\(part.target.rawValue): E6 refused again, update not applied")
                        throw SyncFailure(OtaRefusalPolicy.failureText)
                    }
                    await say("\(part.target.rawValue): E6 refused, update not applied; transferring the part again")
                    continue
                }
                await say("\(part.target.rawValue): link dropped, waiting for the device")
                break
            }

            let triggerAt = Date()
            let deadline = triggerAt.addingTimeInterval(isLast ? FirmwareInstaller.applyWindow : FirmwareInstaller.reconnectWindow)
            var info = try await reconnect(hooks: hooks, deadline: deadline, say: say)
            if isLast {
                while FirmwareApplyPolicy.decide(reported: FirmwareVersion(info.version ?? ""),
                                                 target: release.version,
                                                 elapsed: Date().timeIntervalSince(triggerAt)) == .wait {
                    await say("\(part.target.rawValue): still on \(info.version ?? "an unknown version"), waiting for the update to apply")
                    await hooks.session.disconnect()
                    try await Task.sleep(nanoseconds: FirmwareInstaller.reconnectPause)
                    info = try await reconnect(hooks: hooks, deadline: deadline, say: say)
                }
            }
            completed += part.size
            let reported = FirmwareVersion(info.version ?? "")
            await say("\(part.target.rawValue): back, firmware \(info.version ?? "unknown")")
            if let v = reported { confirmed = v }
            if isLast {
                guard reported == release.version else {
                    throw SyncFailure("Still on \(reported.map { $0.description } ?? "an unknown version")")
                }
            }
        }
        await say("Done: \(confirmed)")
        return confirmed
    }

    private func reconnect(hooks: Hooks, deadline: Date, say: (String) async -> Void) async throws -> DeviceInfo {
        var attempt = 0
        while true {
            attempt += 1
            do {
                let info = try await hooks.reconnect(attempt)
                await say("reconnected on attempt \(attempt)")
                return info
            } catch {
                if FirmwareNeedsPairing.isNeedsPairing(error) {
                    await say("device is back but locked (its key is gone after the restart); pairing needed")
                    throw FirmwareNeedsPairing()
                }
                await say("reconnect attempt \(attempt) failed: \(error.localizedDescription)")
                if Date() > deadline { throw SyncFailure("The device didn't come back") }
                try await Task.sleep(nanoseconds: FirmwareInstaller.reconnectPause)
            }
        }
    }
}
