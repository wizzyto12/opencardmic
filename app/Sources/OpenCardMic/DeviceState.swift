import Foundation

/// Where every read of the device (opcode 24) lands. One path: merge into the stored record, then resolve a pending
/// firmware install against the version that was just read, then derive the status. Resolving before the merge is the
/// bug that made the app offer the update again after a successful install (the stale pre-update version was trusted
/// once the pending record was gone).
enum DeviceMetaIngest {
    /// Updates the existing record instead of building a new one: counters kept elsewhere (cleanup) survive, and a
    /// reply without a version never erases the known one.
    static func merged(_ existing: CardMeta?, info: DeviceInfo, storage: StorageInfo?, now: Date) -> CardMeta {
        var m = existing ?? CardMeta()
        m.battery = info.battery
        m.charging = info.isCharging
        m.usb = info.usbOn
        m.batteryAt = now
        if let v = info.version, !v.isEmpty { m.firmware = v }
        m.lastSeen = now
        if let st = storage { m.storage = StorageSnapshot(info: st, at: now) }
        return m
    }
}

struct DeviceReadResult: Equatable {
    var meta: CardMeta
    /// nil: no verdict (nothing pending, or not yet decidable).
    var outcome: PendingInstallOutcome?
    /// The pending record to store; nil deletes it.
    var pending: PendingInstall?
    var status: FirmwareStatus
}

enum FirmwareFlow {
    static func ingestRead(meta existing: CardMeta?,
                           info: DeviceInfo,
                           storage: StorageInfo?,
                           now: Date,
                           serial: String,
                           pending: PendingInstall?,
                           resolve: Bool,
                           lock: CardLockStatus,
                           release: FirmwareRelease?,
                           releaseServer: String?,
                           currentServer: String?,
                           lastCheckOK: Bool) -> DeviceReadResult {
        // 1. the read lands in the stored record
        let meta = DeviceMetaIngest.merged(existing, info: info, storage: storage, now: now)
        // 2. only then is the pending install resolved against it
        var outcome: PendingInstallOutcome?
        var kept = pending
        if resolve, let p = pending {
            outcome = PendingInstallResolver.resolve(p, serial: serial, deviceVersion: info.version.flatMap { FirmwareVersion($0) }, now: now)
            if let o = outcome { kept = PendingInstallResolver.afterOutcome(p, o) }
        }
        // 3. the status is derived from what is now stored
        let cached = meta.firmware.flatMap { FirmwareVersion($0) }
        let version = FirmwareVersionTrust.trusted(cached: cached, lock: lock, pending: kept, serial: serial)
        let status = FirmwarePolicy.status(device: version, release: release, releaseServer: releaseServer,
                                           currentServer: currentServer, lastCheckOK: lastCheckOK)
        return DeviceReadResult(meta: meta, outcome: outcome, pending: kept, status: status)
    }
}
