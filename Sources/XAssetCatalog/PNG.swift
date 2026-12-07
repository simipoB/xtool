import Foundation
import CXZlib

/// An 8-bit RGBA bitmap, not premultiplied, rows top to bottom.
struct RGBAImage: Sendable {
    var width: Int
    var height: Int
    var pixels: [UInt8]

    var isOpaque: Bool {
        stride(from: 3, to: pixels.count, by: 4).allSatisfy { pixels[$0] == 255 }
    }

    /// Premultiplied BGRA, the in-memory layout of CoreUI's "ARGB" pixel format.
    func premultipliedBGRA() -> Data {
        var out = Data(count: pixels.count)
        out.withUnsafeMutableBytes { raw in
            let dst = raw.bindMemory(to: UInt8.self)
            for i in stride(from: 0, to: pixels.count, by: 4) {
                let a = UInt32(pixels[i + 3])
                func pm(_ c: UInt8) -> UInt8 { UInt8((UInt32(c) * a + 127) / 255) }
                dst[i] = pm(pixels[i + 2])
                dst[i + 1] = pm(pixels[i + 1])
                dst[i + 2] = pm(pixels[i])
                dst[i + 3] = UInt8(a)
            }
        }
        return out
    }

    /// Area-averaging resample (premultiplied, so transparent edges don't bleed dark).
    func resized(width newWidth: Int, height newHeight: Int) -> RGBAImage {
        if newWidth == width && newHeight == height { return self }
        var out = [UInt8](repeating: 0, count: newWidth * newHeight * 4)
        let sx = Double(width) / Double(newWidth)
        let sy = Double(height) / Double(newHeight)
        for y in 0..<newHeight {
            let y0 = Double(y) * sy, y1 = y0 + sy
            for x in 0..<newWidth {
                let x0 = Double(x) * sx, x1 = x0 + sx
                var acc = (r: 0.0, g: 0.0, b: 0.0, a: 0.0), total = 0.0
                var py = Int(y0)
                while Double(py) < y1 && py < height {
                    let wy = min(Double(py + 1), y1) - max(Double(py), y0)
                    var px = Int(x0)
                    while Double(px) < x1 && px < width {
                        let w = (min(Double(px + 1), x1) - max(Double(px), x0)) * wy
                        let i = (py * width + px) * 4
                        let a = Double(pixels[i + 3]) / 255
                        acc.r += Double(pixels[i]) * a * w
                        acc.g += Double(pixels[i + 1]) * a * w
                        acc.b += Double(pixels[i + 2]) * a * w
                        acc.a += a * w
                        total += w
                        px += 1
                    }
                    py += 1
                }
                let o = (y * newWidth + x) * 4
                let alpha = total > 0 ? acc.a / total : 0
                if alpha > 0 {
                    out[o] = UInt8(clamping: Int((acc.r / acc.a).rounded()))
                    out[o + 1] = UInt8(clamping: Int((acc.g / acc.a).rounded()))
                    out[o + 2] = UInt8(clamping: Int((acc.b / acc.a).rounded()))
                }
                out[o + 3] = UInt8(clamping: Int((alpha * 255).rounded()))
            }
        }
        return RGBAImage(width: newWidth, height: newHeight, pixels: out)
    }
}

enum PNGError: Error, CustomStringConvertible {
    case notPNG
    case unsupported(String)
    case corrupt(String)

    var description: String {
        switch self {
        case .notPNG: "not a PNG file"
        case .unsupported(let what): "unsupported PNG: \(what)"
        case .corrupt(let what): "corrupt PNG: \(what)"
        }
    }
}

enum PNG {
    static let signature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]

    static func isPNG(_ data: Data) -> Bool { data.prefix(8).elementsEqual(signature) }

    /// Reads the size from the IHDR chunk without decoding.
    static func size(of data: Data) -> (width: Int, height: Int)? {
        guard isPNG(data), data.count >= 24 else { return nil }
        let bytes = [UInt8](data.prefix(24))
        return (Int(be32(bytes, 16)), Int(be32(bytes, 20)))
    }

    static func decode(_ data: Data) throws -> RGBAImage {
        let bytes = [UInt8](data)
        guard bytes.count > 8, bytes.prefix(8).elementsEqual(signature) else { throw PNGError.notPNG }
        var offset = 8
        var width = 0, height = 0, depth = 0, colorType = 0, interlace = 0
        var palette: [UInt8] = []
        var transparency: [UInt8] = []
        var idat: [UInt8] = []
        while offset + 8 <= bytes.count {
            let length = Int(be32(bytes, offset))
            let type = String(decoding: bytes[offset + 4..<offset + 8], as: UTF8.self)
            let start = offset + 8
            guard start + length <= bytes.count else { throw PNGError.corrupt("truncated \(type) chunk") }
            let chunk = bytes[start..<start + length]
            switch type {
            case "IHDR":
                width = Int(be32(bytes, start))
                height = Int(be32(bytes, start + 4))
                depth = Int(bytes[start + 8])
                colorType = Int(bytes[start + 9])
                interlace = Int(bytes[start + 12])
            case "PLTE": palette = Array(chunk)
            case "tRNS": transparency = Array(chunk)
            case "IDAT": idat += chunk
            case "IEND": offset = bytes.count
            default: break
            }
            offset = start + length + 4
        }
        guard width > 0, height > 0 else { throw PNGError.corrupt("missing IHDR") }
        let channels: Int
        switch colorType {
        case 0: channels = 1
        case 2: channels = 3
        case 3: channels = 1
        case 4: channels = 2
        case 6: channels = 4
        default: throw PNGError.unsupported("color type \(colorType)")
        }
        guard [1, 2, 4, 8, 16].contains(depth) else { throw PNGError.unsupported("bit depth \(depth)") }
        let raw = try inflate(idat)
        var image = RGBAImage(width: width, height: height, pixels: [UInt8](repeating: 0, count: width * height * 4))

        let passes: [(x0: Int, y0: Int, dx: Int, dy: Int)] = interlace == 1
            ? [(0, 0, 8, 8), (4, 0, 8, 8), (0, 4, 4, 8), (2, 0, 4, 4), (0, 2, 2, 4), (1, 0, 2, 2), (0, 1, 1, 2)]
            : [(0, 0, 1, 1)]
        var cursor = 0
        let bitsPerPixel = channels * depth
        let bpp = max(1, bitsPerPixel / 8)
        for pass in passes {
            let pw = (width - pass.x0 + pass.dx - 1) / pass.dx
            let ph = (height - pass.y0 + pass.dy - 1) / pass.dy
            if pw <= 0 || ph <= 0 { continue }
            let stride = (pw * bitsPerPixel + 7) / 8
            var previous = [UInt8](repeating: 0, count: stride)
            for row in 0..<ph {
                guard cursor + 1 + stride <= raw.count else { throw PNGError.corrupt("image data too short") }
                let filter = raw[cursor]
                var line = Array(raw[cursor + 1..<cursor + 1 + stride])
                cursor += 1 + stride
                unfilter(&line, previous: previous, filter: filter, bpp: bpp)
                previous = line
                let y = pass.y0 + row * pass.dy
                for col in 0..<pw {
                    let x = pass.x0 + col * pass.dx
                    let rgba = pixel(line, col, depth: depth, colorType: colorType, channels: channels,
                                     palette: palette, transparency: transparency)
                    let o = (y * width + x) * 4
                    image.pixels[o] = rgba.0
                    image.pixels[o + 1] = rgba.1
                    image.pixels[o + 2] = rgba.2
                    image.pixels[o + 3] = rgba.3
                }
            }
        }
        return image
    }

    static func encode(_ image: RGBAImage) throws -> Data {
        var raw = [UInt8]()
        raw.reserveCapacity((image.width * 4 + 1) * image.height)
        for y in 0..<image.height {
            raw.append(0)
            raw += image.pixels[(y * image.width * 4)..<((y + 1) * image.width * 4)]
        }
        var out = Data(signature)
        var ihdr = Data()
        ihdr.appendBE(UInt32(image.width))
        ihdr.appendBE(UInt32(image.height))
        ihdr.append(contentsOf: [8, 6, 0, 0, 0])
        appendChunk(&out, "IHDR", ihdr)
        appendChunk(&out, "IDAT", Data(try deflate(raw)))
        appendChunk(&out, "IEND", Data())
        return out
    }

    private static func appendChunk(_ out: inout Data, _ type: String, _ body: Data) {
        out.appendBE(UInt32(body.count))
        var typed = Data(type.utf8)
        typed.append(body)
        out.append(typed)
        let crc = typed.withUnsafeBytes { crc32(0, $0.bindMemory(to: Bytef.self).baseAddress, uInt($0.count)) }
        out.appendBE(UInt32(crc))
    }

    private static func be32(_ b: [UInt8], _ i: Int) -> UInt32 {
        UInt32(b[i]) << 24 | UInt32(b[i + 1]) << 16 | UInt32(b[i + 2]) << 8 | UInt32(b[i + 3])
    }

    private static func unfilter(_ line: inout [UInt8], previous: [UInt8], filter: UInt8, bpp: Int) {
        switch filter {
        case 1:
            for i in bpp..<max(bpp, line.count) { line[i] = line[i] &+ line[i - bpp] }
        case 2:
            for i in 0..<line.count { line[i] = line[i] &+ previous[i] }
        case 3:
            for i in 0..<line.count {
                let left = i >= bpp ? Int(line[i - bpp]) : 0
                line[i] = line[i] &+ UInt8((left + Int(previous[i])) / 2)
            }
        case 4:
            for i in 0..<line.count {
                let a = i >= bpp ? Int(line[i - bpp]) : 0
                let b = Int(previous[i])
                let c = i >= bpp ? Int(previous[i - bpp]) : 0
                let p = a + b - c
                let pa = abs(p - a), pb = abs(p - b), pc = abs(p - c)
                let pred = pa <= pb && pa <= pc ? a : (pb <= pc ? b : c)
                line[i] = line[i] &+ UInt8(pred)
            }
        default:
            break
        }
    }

    private static func sample(_ line: [UInt8], _ index: Int, depth: Int) -> Int {
        switch depth {
        case 16: return Int(line[index * 2])  // keep the high byte
        case 8: return Int(line[index])
        default:
            let perByte = 8 / depth
            let byte = Int(line[index / perByte])
            let shift = 8 - depth * (index % perByte + 1)
            return (byte >> shift) & ((1 << depth) - 1)
        }
    }

    private static func rawSample16(_ line: [UInt8], _ index: Int) -> Int {
        Int(line[index * 2]) << 8 | Int(line[index * 2 + 1])
    }

    private static func pixel(
        _ line: [UInt8], _ x: Int, depth: Int, colorType: Int, channels: Int,
        palette: [UInt8], transparency: [UInt8]
    ) -> (UInt8, UInt8, UInt8, UInt8) {
        func scaled(_ v: Int) -> UInt8 {
            depth >= 8 ? UInt8(v) : UInt8(v * 255 / ((1 << depth) - 1))
        }
        func transparentKey(_ channel: Int) -> Int? {
            guard transparency.count >= (channel + 1) * 2 else { return nil }
            return Int(transparency[channel * 2]) << 8 | Int(transparency[channel * 2 + 1])
        }
        switch colorType {
        case 0:
            let v = sample(line, x, depth: depth)
            let full = depth == 16 ? rawSample16(line, x) : v
            let alpha: UInt8 = transparentKey(0) == full ? 0 : 255
            let g = scaled(v)
            return (g, g, g, alpha)
        case 2:
            let r = sample(line, x * 3, depth: depth)
            let g = sample(line, x * 3 + 1, depth: depth)
            let b = sample(line, x * 3 + 2, depth: depth)
            var alpha: UInt8 = 255
            if let kr = transparentKey(0), let kg = transparentKey(1), let kb = transparentKey(2) {
                let full = depth == 16
                    ? (rawSample16(line, x * 3), rawSample16(line, x * 3 + 1), rawSample16(line, x * 3 + 2))
                    : (r, g, b)
                if full == (kr, kg, kb) { alpha = 0 }
            }
            return (UInt8(r), UInt8(g), UInt8(b), alpha)
        case 3:
            let i = sample(line, x, depth: depth)
            guard i * 3 + 2 < palette.count else { return (0, 0, 0, 0) }
            let alpha = i < transparency.count ? transparency[i] : 255
            return (palette[i * 3], palette[i * 3 + 1], palette[i * 3 + 2], alpha)
        case 4:
            let g = UInt8(sample(line, x * 2, depth: depth))
            return (g, g, g, UInt8(sample(line, x * 2 + 1, depth: depth)))
        default:
            return (UInt8(sample(line, x * 4, depth: depth)), UInt8(sample(line, x * 4 + 1, depth: depth)),
                    UInt8(sample(line, x * 4 + 2, depth: depth)), UInt8(sample(line, x * 4 + 3, depth: depth)))
        }
    }

    static func inflate(_ input: [UInt8]) throws -> [UInt8] {
        var stream = z_stream()
        guard inflateInit_(&stream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw PNGError.corrupt("zlib init failed")
        }
        defer { inflateEnd(&stream) }
        var output = [UInt8]()
        var buffer = [UInt8](repeating: 0, count: 1 << 16)
        var source = input
        var status: Int32 = Z_OK
        source.withUnsafeMutableBufferPointer { src in
            stream.next_in = src.baseAddress
            stream.avail_in = uInt(src.count)
            repeat {
                buffer.withUnsafeMutableBufferPointer { dst in
                    stream.next_out = dst.baseAddress
                    stream.avail_out = uInt(dst.count)
                    status = CXZlib.inflate(&stream, Z_NO_FLUSH)
                    output += dst[0..<(dst.count - Int(stream.avail_out))]
                }
            } while status == Z_OK
        }
        guard status == Z_STREAM_END else { throw PNGError.corrupt("zlib error \(status)") }
        return output
    }

    static func deflate(_ input: [UInt8]) throws -> [UInt8] {
        var length = compressBound(uLong(input.count))
        var output = [UInt8](repeating: 0, count: Int(length))
        let status = output.withUnsafeMutableBufferPointer { dst in
            input.withUnsafeBufferPointer { src in
                compress2(dst.baseAddress, &length, src.baseAddress, uLong(src.count), 9)
            }
        }
        guard status == Z_OK else { throw PNGError.corrupt("zlib compress error \(status)") }
        return Array(output.prefix(Int(length)))
    }
}
