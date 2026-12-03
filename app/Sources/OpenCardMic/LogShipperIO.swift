import Foundation
#if canImport(Compression)
import Compression
#endif

extension Gzip {
    static func deflate(_ data: [UInt8]) -> [UInt8] {
        #if canImport(Compression)
        if data.isEmpty { return storedDeflate(data) }
        let capacity = data.count + data.count / 10 + 1024
        var out = [UInt8](repeating: 0, count: capacity)
        let n = data.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                compression_encode_buffer(dst.baseAddress!, capacity, src.baseAddress!, data.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard n > 0 else { return storedDeflate(data) }
        return Array(out.prefix(n))
        #else
        return storedDeflate(data)
        #endif
    }
}
