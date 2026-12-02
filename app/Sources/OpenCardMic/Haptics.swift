import Foundation

/// "Vibrate on record start and stop" (firmware s7a). The device keeps the mask in RAM only, so the app sends it after
/// every successful unlock and whenever the setting changes while connected.
enum Haptics {
    static let startBit: UInt8 = 0x01
    static let stopBit: UInt8 = 0x02
    static let minFirmware = FirmwareVersion(major: 99, minor: 29, patch: 14)

    static func mask(enabled: Bool) -> UInt8 {
        return enabled ? (startBit | stopBit) : 0
    }

    enum Decision: Equatable {
        /// Never send: a stock device, or firmware older than s7a.
        case no
        /// Send B0 now.
        case send
        /// The version is unknown: ask B3; silence means unsupported, a reply with the haptics capability bit means send.
        case askCapability
    }

    static func decide(knowledge: LockKnowledge, version: FirmwareVersion?) -> Decision {
        guard knowledge == .lockCapable else { return .no }
        guard let v = version else { return .askCapability }
        return v >= minFirmware ? .send : .no
    }

    /// B3 reply payload (opcode removed): `ver caps maxVib maxLedDur`, caps bit0 = haptics.
    static func supportsHaptics(capabilityReply: [UInt8]?) -> Bool {
        guard let r = capabilityReply, r.count >= 2 else { return false }
        return r[1] & 0x01 != 0
    }

    /// B0 reply payload (opcode removed): `mask status`, status 01 ok, 00 bad mask.
    static func accepted(reply: [UInt8]?, mask: UInt8) -> Bool {
        guard let r = reply, r.count >= 2 else { return false }
        return r[0] == mask && r[1] == 0x01
    }
}
