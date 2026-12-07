import CLZFSE
import Foundation

/// LZFSE compression through the vendored reference implementation.
enum LZFSE {
    /// A complete LZFSE stream for `input`, or nil when compression doesn't shrink it.
    static func compress(_ input: Data) -> Data? {
        guard !input.isEmpty else { return nil }
        let scratch = UnsafeMutableRawPointer.allocate(byteCount: lzfse_encode_scratch_size(), alignment: 16)
        defer { scratch.deallocate() }
        var output = Data(count: input.count + 4096)
        let written = output.withUnsafeMutableBytes { dst in
            input.withUnsafeBytes { src in
                lzfse_encode_buffer(
                    dst.baseAddress!.assumingMemoryBound(to: UInt8.self), dst.count,
                    src.baseAddress!.assumingMemoryBound(to: UInt8.self), src.count,
                    scratch
                )
            }
        }
        guard written > 0, written < input.count else { return nil }
        output.count = written
        return output
    }

    /// An LZFSE stream for `input`: compressed, or one uncompressed block when that is smaller.
    static func stream(_ input: Data) -> Data {
        if let compressed = compress(input) { return compressed }
        var out = Data()
        out.appendFourCC("bvx-")
        out.appendLE(UInt32(input.count))
        out.append(input)
        out.appendFourCC("bvx$")
        return out
    }

    /// Decompresses a stream whose decoded size is known, for tests.
    static func decompress(_ input: Data, size: Int) -> Data? {
        guard let output = decompressAny(input, limit: size), output.count == size else { return nil }
        return output
    }

    /// Decompresses a stream of at most `limit` bytes, for tests.
    static func decompressAny(_ input: Data, limit: Int) -> Data? {
        let scratch = UnsafeMutableRawPointer.allocate(byteCount: lzfse_decode_scratch_size(), alignment: 16)
        defer { scratch.deallocate() }
        var output = Data(count: limit + 1)
        let read = output.withUnsafeMutableBytes { dst in
            input.withUnsafeBytes { src in
                lzfse_decode_buffer(
                    dst.baseAddress!.assumingMemoryBound(to: UInt8.self), dst.count,
                    src.baseAddress!.assumingMemoryBound(to: UInt8.self), src.count,
                    scratch
                )
            }
        }
        guard read <= limit else { return nil }
        output.count = read
        return output
    }
}
