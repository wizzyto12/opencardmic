import Foundation

/// Streaming MD5 (RFC 1321), Foundation only so it also runs in the Linux tests. Used only to give the device the
/// checksum it verifies a firmware package against; never for security.
struct MD5Hasher {
    private static let s: [UInt32] = [
        7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22,
        5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20,
        4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23,
        6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21
    ]

    private static let k: [UInt32] = (0..<64).map { UInt32(truncatingIfNeeded: Int64(abs(sin(Double($0 + 1))) * 4294967296.0)) }

    private var a0: UInt32 = 0x67452301
    private var b0: UInt32 = 0xefcdab89
    private var c0: UInt32 = 0x98badcfe
    private var d0: UInt32 = 0x10325476
    private var buffer = [UInt8]()
    private var totalBytes: UInt64 = 0

    init() {
        buffer.reserveCapacity(64)
    }

    private mutating func compress(_ block: ArraySlice<UInt8>) {
        var m = [UInt32](repeating: 0, count: 16)
        let base = block.startIndex
        for i in 0..<16 {
            let j = base + i * 4
            m[i] = UInt32(block[j]) | (UInt32(block[j + 1]) << 8) | (UInt32(block[j + 2]) << 16) | (UInt32(block[j + 3]) << 24)
        }
        var a = a0, b = b0, c = c0, d = d0
        for i in 0..<64 {
            var f: UInt32
            var g: Int
            switch i {
            case 0..<16:
                f = (b & c) | (~b & d)
                g = i
            case 16..<32:
                f = (d & b) | (~d & c)
                g = (5 * i + 1) % 16
            case 32..<48:
                f = b ^ c ^ d
                g = (3 * i + 5) % 16
            default:
                f = c ^ (b | ~d)
                g = (7 * i) % 16
            }
            f = f &+ a &+ MD5Hasher.k[i] &+ m[g]
            a = d
            d = c
            c = b
            let r = MD5Hasher.s[i]
            b = b &+ ((f << r) | (f >> (32 - r)))
        }
        a0 = a0 &+ a
        b0 = b0 &+ b
        c0 = c0 &+ c
        d0 = d0 &+ d
    }

    mutating func update(_ data: Data) {
        totalBytes += UInt64(data.count)
        buffer.append(contentsOf: data)
        var offset = 0
        while buffer.count - offset >= 64 {
            compress(buffer[offset..<(offset + 64)])
            offset += 64
        }
        if offset > 0 { buffer.removeFirst(offset) }
    }

    mutating func finalize() -> [UInt8] {
        let bitLength = totalBytes &* 8
        var tail = buffer
        tail.append(0x80)
        while tail.count % 64 != 56 { tail.append(0) }
        for i in 0..<8 {
            tail.append(UInt8((bitLength >> UInt64(i * 8)) & 0xFF))
        }
        var offset = 0
        while offset < tail.count {
            compress(tail[offset..<(offset + 64)])
            offset += 64
        }
        var out = [UInt8]()
        for word in [a0, b0, c0, d0] {
            for i in 0..<4 { out.append(UInt8((word >> UInt32(i * 8)) & 0xFF)) }
        }
        return out
    }

    static func hexDigest(of data: Data) -> String {
        var h = MD5Hasher()
        h.update(data)
        return h.finalize().map { String(format: "%02x", Int($0)) }.joined()
    }
}
