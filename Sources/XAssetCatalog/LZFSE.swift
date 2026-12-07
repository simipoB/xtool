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

    /// A compressed LZFSE stream for `input` or, when that doesn't shrink it, bare LZVN (no block
    /// header) holding the bytes as literals: the form actool writes inside deepmap2, where CoreUI
    /// does not accept uncompressed `bvx-` blocks.
    static func deepmapStream(_ input: Data) -> Data {
        if let compressed = compress(input) { return compressed }
        var out = Data()
        var p = input.startIndex
        while p < input.endIndex {
            let n = min(input.endIndex - p, 271)
            if n >= 16 {
                out.append(contentsOf: [0xE0, UInt8(n - 16)])
            } else {
                out.append(0xE0 | UInt8(n))
            }
            out.append(input[p..<(p + n)])
            p += n
        }
        out.append(contentsOf: [0x06, 0, 0, 0, 0, 0, 0, 0])
        return out
    }

    /// Reads the literal-only LZVN that `deepmapStream` writes, for tests.
    private static func literalLZVN(_ input: Data, limit: Int) -> Data? {
        let b = [UInt8](input)
        var out = Data()
        var p = 0
        while p < b.count {
            let op = b[p]
            if op == 0x06 { return out.count <= limit ? out : nil }
            guard op & 0xF0 == 0xE0 else { return nil }
            var n = Int(op & 0x0F)
            p += 1
            if n == 0 {
                guard p < b.count else { return nil }
                n = Int(b[p]) + 16
                p += 1
            }
            guard p + n <= b.count else { return nil }
            out.append(contentsOf: b[p..<(p + n)])
            p += n
        }
        return nil
    }

    /// Decompresses a stream whose decoded size is known, for tests.
    static func decompress(_ input: Data, size: Int) -> Data? {
        guard let output = decompressAny(input, limit: size), output.count == size else { return nil }
        return output
    }

    /// Decompresses a stream of at most `limit` bytes, for tests.
    static func decompressAny(_ input: Data, limit: Int) -> Data? {
        if !input.starts(with: Data("bvx".utf8)) { return literalLZVN(input, limit: limit) }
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
