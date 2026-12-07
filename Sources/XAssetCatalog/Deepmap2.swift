import Foundation

/// CoreUI's "deepmap2" bitmap encoding (CELM compression 11), which actool uses for most images.
///
/// A deepmap2 blob is a 16-byte container header (version 1, encoding 4, length) followed by a
/// `dmp2` header (method, version 1, 0x0A, pixel format 4 = 8-bit BGRA, width, height of the
/// first segment) and the method's data. Methods written here:
///
/// - 2, default: colors in a YCoCg-like space with halved chroma, predicted per row (none,
///   left/up by gradient, left, up, average) and stored as sign-magnitude 16-bit residuals split
///   into a high-byte plane and a low-byte plane, after a plane of raw alpha and one predictor
///   byte per row. Halving the chroma makes this near-lossless: a channel can be off by one,
///   exactly as with Xcode's actool.
/// - 3, lossless: plain pixels.
/// - 4, palette: up to 256 BGRA colors and one index byte per pixel.
///
/// Methods 2 and 3 store LZFSE segments of up to 2 MiB of decoded data, each preceded (after the
/// first, whose length is in the header) by its compressed length.
///
/// The layout follows the format notes of carfile-go (github.com/devcxm/carfile-go, MIT), whose
/// decoder documents the transform; output was checked by decoding it with CoreUI on macOS.
enum Deepmap2 {
    enum Mode { case automatic, lossless }

    private static let segmentLimit = 1 << 21

    /// Encodes `rows` rows of tightly packed premultiplied BGRA pixels.
    static func encode(_ pixels: [UInt8], width: Int, rows: Int, mode: Mode) -> Data {
        if let palette = paletteBlob(pixels, width: width, rows: rows) { return palette }
        let lossless = losslessBlob(pixels, width: width, rows: rows)
        guard mode == .automatic else { return lossless }
        let predicted = defaultBlob(pixels, width: width, rows: rows)
        // Small or busy images can come out smaller without the transform; prefer exact pixels then.
        return lossless.count <= predicted.count ? lossless : predicted
    }

    // MARK: Container

    private static func blob(method: UInt8, width: Int, height: Int, descriptor: UInt32, data: Data) -> Data {
        var inner = Data()
        inner.appendFourCC("dmp2")
        inner.append(contentsOf: [method, 1, 0x0A, 4])
        inner.appendLE(UInt16(width))
        inner.appendLE(UInt16(height))
        inner.appendLE(descriptor)
        inner.append(data)
        var out = Data()
        out.appendLE(UInt32(1))
        out.appendLE(UInt32(4))
        out.appendLE(UInt64(inner.count))
        out.append(inner)
        return out
    }

    /// Joins compressed segments: the first one's length goes in the descriptor.
    private static func segmented(
        method: UInt8, width: Int, segments: [(rows: Int, stream: Data)]
    ) -> Data {
        var data = Data()
        for (index, segment) in segments.enumerated() {
            if index > 0 { data.appendLE(UInt32(segment.stream.count)) }
            data.append(segment.stream)
        }
        return blob(method: method, width: width, height: segments[0].rows,
                    descriptor: UInt32(segments[0].stream.count), data: data)
    }

    // MARK: Lossless

    private static func losslessBlob(_ pixels: [UInt8], width: Int, rows: Int) -> Data {
        let rowBytes = width * 4
        let rowsPerSegment = max(1, segmentLimit / rowBytes)
        var segments: [(rows: Int, stream: Data)] = []
        var row = 0
        while row < rows {
            let count = min(rowsPerSegment, rows - row)
            let slice = Data(pixels[(row * rowBytes)..<((row + count) * rowBytes)])
            segments.append((count, LZFSE.deepmapStream(slice)))
            row += count
        }
        return segmented(method: 3, width: width, segments: segments)
    }

    // MARK: Palette

    private static func paletteBlob(_ pixels: [UInt8], width: Int, rows: Int) -> Data? {
        var colors: [UInt32: UInt8] = [:]
        var palette = Data()
        var indices = [UInt8]()
        indices.reserveCapacity(width * rows)
        var p = 0
        while p < pixels.count {
            let color = UInt32(pixels[p]) | UInt32(pixels[p + 1]) << 8 | UInt32(pixels[p + 2]) << 16
                | UInt32(pixels[p + 3]) << 24
            if let index = colors[color] {
                indices.append(index)
            } else {
                guard colors.count < 256 else { return nil }
                let index = UInt8(colors.count)
                colors[color] = index
                palette.append(contentsOf: pixels[p..<p + 4])
                indices.append(index)
            }
            p += 4
        }
        let stream = LZFSE.deepmapStream(Data(indices))
        var data = palette
        data.appendLE(UInt32(stream.count))
        data.append(stream)
        return blob(method: 4, width: width, height: rows,
                    descriptor: UInt32(colors.count) | 4 << 16, data: data)
    }

    // MARK: Default (predicted)

    private static func defaultBlob(_ pixels: [UInt8], width: Int, rows: Int) -> Data {
        let rowBytes = 7 * width + 1
        let rowsPerSegment = max(1, (segmentLimit - 16) / rowBytes)
        var segments: [(rows: Int, stream: Data)] = []
        var row = 0
        while row < rows {
            let count = min(rowsPerSegment, rows - row)
            // CoreUI garbles a segment's first row if it is predicted from the row above (with or
            // without that row carried over), so the encoder never does that; see defaultSegment.
            var previous = [Int](repeating: 0, count: width * 3)
            let data = defaultSegment(pixels, width: width, firstRow: row, rows: count, previous: &previous)
            segments.append((count, LZFSE.deepmapStream(data)))
            row += count
        }
        return segmented(method: 2, width: width, segments: segments)
    }

    /// The transformed values (y, co/2, cg/2) the decoder turns back into exactly `c0 c1 c2`,
    /// or the nearest values it can produce, kept between 0 and alpha (pixels are premultiplied).
    @inline(__always)
    static func forward(_ c0: Int, _ c1: Int, _ c2: Int, alpha: Int) -> (Int, Int, Int) {
        // Decoder: c1 = y + b, c0 = y - b + a, c2 = y - b - a.
        let s = c0 + c2, d = c0 - c2
        if s & 1 == 0, (c1 + s / 2) & 1 == 0 {
            let m = s / 2
            return ((c1 + m) / 2, d / 2, (c1 - m) / 2)
        }
        var best = (0, 0, 0)
        var bestCost = Int.max
        for m in (s >> 1) - 1...(s >> 1) + 1 {
            for a in (d >> 1) - 1...(d >> 1) + 1 {
                let r0 = m + a, r2 = m - a
                guard r0 >= 0, r2 >= 0, r0 <= alpha, r2 <= alpha else { continue }
                for r1 in [c1, c1 - 1, c1 + 1] where r1 >= 0 && r1 <= alpha && (r1 + m) & 1 == 0 {
                    let e0 = abs(r0 - c0), e1 = abs(r1 - c1), e2 = abs(r2 - c2)
                    let cost = max(e0, e1, e2) * 16 + e0 + e1 + e2
                    if cost < bestCost {
                        bestCost = cost
                        best = ((r1 + m) / 2, a, (r1 - m) / 2)
                    }
                }
            }
        }
        return best
    }

    private static func defaultSegment(_ pixels: [UInt8], width: Int, firstRow: Int, rows: Int, previous: inout [Int]) -> Data {
        let count = width * rows
        let needed = count + rows + 6 * count
        var out = [UInt8](repeating: 0, count: (needed + 15) & ~15)
        let predictorBase = count
        let highBase = count + rows
        let lowBase = highBase + 3 * count

        var current = [Int](repeating: 0, count: width * 3)
        var residuals = [Int](repeating: 0, count: width * 3)
        var bestResiduals = [Int](repeating: 0, count: width * 3)

        for row in 0..<rows {
            let base = (firstRow + row) * width * 4
            for x in 0..<width {
                let p = base + x * 4
                let alpha = Int(pixels[p + 3])
                out[row * width + x] = pixels[p + 3]
                let (y, a, b) = forward(Int(pixels[p]), Int(pixels[p + 1]), Int(pixels[p + 2]), alpha: alpha)
                current[x * 3] = y
                current[x * 3 + 1] = a
                current[x * 3 + 2] = b
            }
            var bestPredictor = 0
            var bestCost = Int.max
            // A segment's first row may only use predictors that ignore the row above (none, left).
            let candidates = row == 0 ? [0, 2] : [0, 1, 2, 3, 4]
            for predictor in candidates {
                let cost = predict(current, previous, predictor, into: &residuals)
                if cost < bestCost {
                    bestCost = cost
                    bestPredictor = predictor
                    swap(&residuals, &bestResiduals)
                }
            }
            out[predictorBase + row] = UInt8(bestPredictor)
            let start = row * width * 3
            for i in 0..<(width * 3) {
                let v = bestResiduals[i]
                let encoded = v < 0 ? (-v) << 1 | 1 : v << 1
                out[highBase + start + i] = UInt8(truncatingIfNeeded: encoded >> 8)
                out[lowBase + start + i] = UInt8(truncatingIfNeeded: encoded)
            }
            swap(&previous, &current)
        }
        return Data(out)
    }

    /// Residuals of `row` against the decoder's predictor; returns their total magnitude.
    private static func predict(_ row: [Int], _ previous: [Int], _ predictor: Int, into out: inout [Int]) -> Int {
        let n = row.count
        var cost = 0
        @inline(__always) func put(_ i: Int, _ prediction: Int) {
            let r = row[i] - prediction
            out[i] = r
            cost += abs(r)
        }
        switch predictor {
        case 0:
            for i in 0..<n { put(i, 0) }
        case 1:
            for c in 0..<3 { put(c, previous[c]) }
            var i = 3
            while i < n {
                let useUp = abs(previous[i] - previous[i - 3]) > abs(row[i - 3] - previous[i - 3])
                for c in 0..<3 { put(i + c, useUp ? previous[i + c] : row[i - 3 + c]) }
                i += 3
            }
        case 2:
            for c in 0..<3 { put(c, 0) }
            for i in 3..<max(3, n) { put(i, row[i - 3]) }
        case 3:
            for i in 0..<n { put(i, previous[i]) }
        default:
            for c in 0..<3 { put(c, previous[c]) }
            for i in 3..<max(3, n) {
                var sum = row[i - 3] + previous[i] + 1
                if sum < 0 { sum += 1 }
                put(i, sum >> 1)
            }
        }
        return cost
    }

    // MARK: Decoding (tests)

    /// Decodes the output of `encode` back to BGRA pixels.
    static func decode(_ blob: Data) -> (width: Int, pixels: [UInt8])? {
        let b = [UInt8](blob)
        guard b.count >= 32, b[16] == 0x64, b[17] == 0x6D, b[18] == 0x70, b[19] == 0x32 else { return nil }
        let method = b[20]
        let width = Int(b[24]) | Int(b[25]) << 8
        let firstHeight = Int(b[26]) | Int(b[27]) << 8
        func u32(_ o: Int) -> Int { Int(b[o]) | Int(b[o + 1]) << 8 | Int(b[o + 2]) << 16 | Int(b[o + 3]) << 24 }
        let descriptor = u32(28)
        if method == 4 {
            let count = descriptor & 0xFFFF
            let paletteEnd = 32 + count * 4
            let length = u32(paletteEnd)
            guard let indices = LZFSE.decompress(Data(b[(paletteEnd + 4)..<(paletteEnd + 4 + length)]),
                                                 size: width * firstHeight) else { return nil }
            return (width, indices.flatMap { Array(b[(32 + Int($0) * 4)..<(36 + Int($0) * 4)]) })
        }
        var segments: [Data] = []
        var offset = 32
        var length = descriptor
        while true {
            segments.append(Data(b[offset..<(offset + length)]))
            offset += length
            if offset >= b.count { break }
            length = u32(offset)
            offset += 4
        }
        var pixels: [UInt8] = []
        var previous = [Int](repeating: 0, count: width * 3)
        for segment in segments {
            let limit = method == 3 ? segmentLimit : segmentLimit + 16
            guard let data = LZFSE.decompressAny(segment, limit: limit) else { return nil }
            if method == 3 {
                pixels += data
                continue
            }
            let rows = data.count / (7 * width + 1)
            pixels += decodeDefaultSegment([UInt8](data), width: width, rows: rows, previous: &previous)
        }
        return (width, pixels)
    }

    private static func decodeDefaultSegment(
        _ src: [UInt8], width: Int, rows: Int, previous: inout [Int]
    ) -> [UInt8] {
        let count = width * rows
        let highBase = count + rows, lowBase = highBase + 3 * count
        var row = [Int](repeating: 0, count: width * 3)
        var pixels = [UInt8](repeating: 0, count: count * 4)
        for r in 0..<rows {
            for i in 0..<(width * 3) {
                let e = Int(src[lowBase + r * width * 3 + i]) | Int(src[highBase + r * width * 3 + i]) << 8
                row[i] = e & 1 == 1 ? -(e >> 1) : e >> 1
            }
            switch src[count + r] {
            case 1:
                for c in 0..<3 { row[c] += previous[c] }
                var i = 3
                while i < row.count {
                    let useUp = abs(previous[i] - previous[i - 3]) > abs(row[i - 3] - previous[i - 3])
                    for c in 0..<3 { row[i + c] += useUp ? previous[i + c] : row[i - 3 + c] }
                    i += 3
                }
            case 2:
                for i in 3..<max(3, row.count) { row[i] += row[i - 3] }
            case 3:
                for i in 0..<row.count { row[i] += previous[i] }
            case 4:
                for c in 0..<3 { row[c] += previous[c] }
                for i in 3..<max(3, row.count) {
                    var sum = row[i - 3] + previous[i] + 1
                    if sum < 0 { sum += 1 }
                    row[i] += sum >> 1
                }
            default:
                break
            }
            for x in 0..<width {
                let y = row[x * 3], a = row[x * 3 + 1], b = row[x * 3 + 2]
                let p = (r * width + x) * 4
                pixels[p] = UInt8(truncatingIfNeeded: y - b + a)
                pixels[p + 1] = UInt8(truncatingIfNeeded: y + b)
                pixels[p + 2] = UInt8(truncatingIfNeeded: y - b - a)
                pixels[p + 3] = src[r * width + x]
            }
            swap(&previous, &row)
        }
        return pixels
    }
}
