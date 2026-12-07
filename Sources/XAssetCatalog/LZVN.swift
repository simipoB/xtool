import Foundation

/// A small LZVN encoder, wrapped in an LZFSE container ("bvxn" blocks).
///
/// LZFSE streams may contain LZVN-compressed blocks, which every LZFSE decoder (including
/// CoreUI's) accepts. LZVN is a plain LZ77 format, so this gives real compression without
/// an FSE entropy coder. The encoder only emits a subset of opcodes:
///
/// - `sml_l` `1110LLLL` / `lrg_l` `11100000 LLLLLLLL` (+16): literal runs
/// - `lrg_d` `00MMM111 DDDDDDDD DDDDDDDD`: match of 3...10 bytes at a 16-bit distance
/// - `sml_m` `1111MMMM` / `lrg_m` `11110000 MMMMMMMM` (+16): extend with the previous distance
/// - `eos` `00000110` followed by 7 zero bytes
enum LZVN {
    static let maxDistance = 0xFFFF
    private static let hashBits = 16

    /// Compresses `input` into a complete LZFSE stream (one or more bvxn blocks, then bvx$).
    static func lzfseStream(_ input: Data) -> Data {
        var out = Data()
        let blockSize = ProcessInfo.processInfo.environment["XT_LZVN_BLOCK"].flatMap(Int.init) ?? (1 << 16)
        var start = input.startIndex
        repeat {
            let end = min(start + blockSize, input.endIndex)
            if ProcessInfo.processInfo.environment["XT_LZVN_RAW"] == "1" {
                out.appendFourCC("bvx-")
                out.appendLE(UInt32(end - start))
                out.append(input[start..<end])
            } else {
                let payload = encode(input[start..<end])
                out.appendFourCC("bvxn")
                out.appendLE(UInt32(end - start))
                out.appendLE(UInt32(payload.count))
                out.append(contentsOf: payload)
            }
            start = end
        } while start < input.endIndex
        out.appendFourCC("bvx$")
        return out
    }

    /// Raw LZVN payload for `input`, ending with an end-of-stream opcode.
    static func encode(_ input: Data) -> [UInt8] {
        let src = [UInt8](input)
        var out: [UInt8] = []
        out.reserveCapacity(src.count / 2 + 16)
        var table = [Int](repeating: -1, count: 1 << hashBits)
        var literalStart = 0
        var i = 0

        func hash(_ p: Int) -> Int {
            let v = UInt32(src[p]) | UInt32(src[p + 1]) << 8 | UInt32(src[p + 2]) << 16 | UInt32(src[p + 3]) << 24
            return Int((v &* 2_654_435_761) >> UInt32(32 - hashBits))
        }

        func flushLiterals(upTo end: Int) {
            var p = literalStart
            while p < end {
                let n = min(end - p, 271)
                if n >= 16 {
                    out.append(0xE0)
                    out.append(UInt8(n - 16))
                } else {
                    out.append(0xE0 | UInt8(n))
                }
                out.append(contentsOf: src[p..<p + n])
                p += n
            }
            literalStart = end
        }

        while i + 4 <= src.count {
            let h = hash(i)
            let candidate = table[h]
            table[h] = i
            if candidate >= 0, i - candidate <= maxDistance,
               src[candidate] == src[i], src[candidate + 1] == src[i + 1], src[candidate + 2] == src[i + 2] {
                var length = 3
                while i + length < src.count && src[candidate + length] == src[i + length] { length += 1 }
                let distance = i - candidate
                flushLiterals(upTo: i)
                // lrg_d: up to 10 bytes, then extend with previous-distance matches.
                let first = min(length, 10)
                out.append(UInt8((first - 3) << 3) | 0x07)
                out.append(UInt8(distance & 0xFF))
                out.append(UInt8(distance >> 8))
                var remaining = length - first
                while remaining > 0 {
                    let n = min(remaining, 271)
                    if n >= 16 {
                        out.append(0xF0)
                        out.append(UInt8(n - 16))
                    } else {
                        out.append(0xF0 | UInt8(n))
                    }
                    remaining -= n
                }
                // Seed the hash table inside the match so later data can refer back to it.
                let end = i + length
                var p = i + 1
                while p < end && p + 4 <= src.count {
                    table[hash(p)] = p
                    p += 1
                }
                i = end
                literalStart = i
            } else {
                i += 1
            }
        }
        flushLiterals(upTo: src.count)
        out += [0x06, 0, 0, 0, 0, 0, 0, 0]
        return out
    }

    /// Decoder for the subset above (plus the sml_d/med_d/pre_d forms), used by tests.
    static func decode(_ payload: [UInt8]) -> [UInt8]? {
        var out: [UInt8] = []
        var p = 0
        var distance = 0
        func copyMatch(_ length: Int) -> Bool {
            guard distance > 0, distance <= out.count else { return false }
            for _ in 0..<length { out.append(out[out.count - distance]) }
            return true
        }
        func literals(_ n: Int) -> Bool {
            guard p + n <= payload.count else { return false }
            out += payload[p..<p + n]
            p += n
            return true
        }
        while p < payload.count {
            let op = payload[p]
            p += 1
            switch op {
            case 0x06:
                return out
            case 0x0E, 0x16:
                continue
            default:
                break
            }
            if op == 0xE0 || op == 0xF0 {
                guard p < payload.count else { return nil }
                let n = Int(payload[p]) + 16
                p += 1
                if op == 0xE0 { guard literals(n) else { return nil } } else { guard copyMatch(n) else { return nil } }
            } else if op & 0xF0 == 0xE0 {
                guard literals(Int(op & 0x0F)) else { return nil }
            } else if op & 0xF0 == 0xF0 {
                guard copyMatch(Int(op & 0x0F)) else { return nil }
            } else if op & 0xE0 == 0xA0 {
                // med_d: 101LLMMM DDDDDDMM DDDDDDDD
                guard p + 2 <= payload.count else { return nil }
                let l = Int(op >> 3) & 3
                let w = Int(payload[p]) | Int(payload[p + 1]) << 8
                p += 2
                let m = ((Int(op) & 7) << 2 | (w & 3)) + 3
                guard literals(l) else { return nil }
                distance = w >> 2
                guard copyMatch(m) else { return nil }
            } else {
                let l = Int(op >> 6)
                let m = (Int(op >> 3) & 7) + 3
                switch op & 7 {
                case 7:  // lrg_d
                    guard p + 2 <= payload.count else { return nil }
                    let d = Int(payload[p]) | Int(payload[p + 1]) << 8
                    p += 2
                    guard literals(l) else { return nil }
                    distance = d
                case 6:  // pre_d
                    guard literals(l) else { return nil }
                default:  // sml_d
                    guard p < payload.count else { return nil }
                    let d = Int(op & 7) << 8 | Int(payload[p])
                    p += 1
                    guard literals(l) else { return nil }
                    distance = d
                }
                guard copyMatch(m) else { return nil }
            }
        }
        return nil
    }
}
