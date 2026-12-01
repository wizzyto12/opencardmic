import Foundation

/// A tiny silent 16-bit mono PCM WAV generated in code (no asset), looped by the optional keep-alive audio.
enum SilentWAV {
    static func make(seconds: Int = 1, sampleRate: Int = 8000) -> Data {
        let dataSize = max(1, seconds) * sampleRate * 2
        var d = Data()
        func u32(_ v: Int) {
            for i in 0..<4 { d.append(UInt8((v >> (8 * i)) & 0xFF)) }
        }
        func u16(_ v: Int) {
            for i in 0..<2 { d.append(UInt8((v >> (8 * i)) & 0xFF)) }
        }
        d.append(contentsOf: Array("RIFF".utf8))
        u32(36 + dataSize)
        d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8))
        u32(16)
        u16(1)
        u16(1)
        u32(sampleRate)
        u32(sampleRate * 2)
        u16(2)
        u16(16)
        d.append(contentsOf: Array("data".utf8))
        u32(dataSize)
        d.append(Data(count: dataSize))
        return d
    }
}
