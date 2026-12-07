import Foundation
import Testing
@testable import XAssetCatalog

@Suite struct LZFSETests {
    @Test func roundTrip() throws {
        var bytes: [UInt8] = []
        for y in 0..<300 {
            for x in 0..<400 { bytes += [UInt8((x / 8) & 255), 40, UInt8(y & 255), 255] }
        }
        let stream = try #require(LZFSE.compress(Data(bytes)))
        #expect(stream.count < bytes.count / 4)
        #expect(LZFSE.decompress(stream, size: bytes.count) == Data(bytes))
    }

    @Test func incompressibleFallsBackToRawBlock() {
        var rng = SystemRandomNumberGenerator()
        let random = Data((0..<10_000).map { _ in UInt8.random(in: 0...255, using: &rng) })
        #expect(LZFSE.compress(random) == nil)
        let stream = LZFSE.stream(random)
        #expect(stream.prefix(4) == Data("bvx-".utf8))
        #expect(LZFSE.decompress(stream, size: random.count) == random)
    }
}

@Suite struct Deepmap2Tests {
    /// Premultiplied BGRA test pixels: gradients, noise and translucent edges.
    private func image(width: Int, height: Int) -> [UInt8] {
        var rng = SystemRandomNumberGenerator()
        var pixels: [UInt8] = []
        for y in 0..<height {
            for x in 0..<width {
                let alpha = x < width / 2 ? 255 : (x * 37 + y * 11) & 255
                let noise = Int.random(in: 0...255, using: &rng)
                let raw = [(x * 3) & 255, (y * 5) & 255, y % 7 == 0 ? noise : (x + y) & 255]
                pixels += raw.map { UInt8($0 * alpha / 255) } + [UInt8(alpha)]
            }
        }
        return pixels
    }

    @Test func forwardTransformIsWithinOne() {
        for alpha in [0, 1, 2, 77, 254, 255] {
            for c0 in 0...alpha { for c2 in 0...alpha { for c1 in Set([0, c0, c2, alpha / 2, alpha]) {
                let (y, a, b) = Deepmap2.forward(c0, c1, c2, alpha: alpha)
                let out = [y - b + a, y + b, y - b - a]
                for (got, want) in zip(out, [c0, c1, c2]) {
                    #expect(abs(got - want) <= 1 && got >= 0 && got <= alpha)
                }
            } } }
        }
    }

    @Test(arguments: [(1, 1), (3, 5), (97, 61), (700, 500)])
    func defaultRoundTrip(width: Int, height: Int) throws {
        let pixels = image(width: width, height: height)
        let blob = Deepmap2.encode(pixels, width: width, rows: height, mode: .automatic)
        let decoded = try #require(Deepmap2.decode(blob))
        #expect(decoded.pixels.count == pixels.count)
        let worst = zip(decoded.pixels, pixels).map { abs(Int($0) - Int($1)) }.max() ?? 0
        #expect(worst <= 1)
    }

    @Test func losslessIsExact() throws {
        let pixels = image(width: 130, height: 40)
        let decoded = try #require(Deepmap2.decode(Deepmap2.encode(pixels, width: 130, rows: 40, mode: .lossless)))
        #expect(decoded.pixels == pixels)
    }

    @Test func tinyImagesUseBareLZVN() throws {
        let pixels: [UInt8] = Array([[44, 1, 7, 255] as [UInt8]].repeated(4).joined())
        let blob = Deepmap2.encode(pixels, width: 2, rows: 2, mode: .automatic)
        #expect(!blob.contains(Data("bvx-".utf8)))
        #expect(try #require(Deepmap2.decode(blob)).pixels == pixels)
    }

    @Test func fewColorsUsePalette() throws {
        let colors: [[UInt8]] = [[0, 0, 255, 255], [255, 255, 255, 255], [10, 20, 30, 128]]
        let pixels = (0..<(300 * 200)).flatMap { colors[($0 / 7) % 3] }
        let blob = Deepmap2.encode(pixels, width: 300, rows: 200, mode: .automatic)
        #expect(blob[20] == 4)
        #expect(try #require(Deepmap2.decode(blob)).pixels == pixels)
    }
}

@Suite struct PNGTests {
    @Test func roundTrip() throws {
        var pixels: [UInt8] = []
        for y in 0..<7 {
            for x in 0..<5 { pixels += [UInt8(x * 40), UInt8(y * 30), 200, UInt8(255 - x * y)] }
        }
        let image = RGBAImage(width: 5, height: 7, pixels: pixels)
        let decoded = try PNG.decode(try PNG.encode(image))
        #expect(decoded.width == 5 && decoded.height == 7)
        #expect(decoded.pixels == pixels)
    }

    @Test func resizeKeepsFlatColor() {
        let image = RGBAImage(width: 4, height: 4, pixels: Array([[10, 20, 30, 255] as [UInt8]].repeated(16).joined()))
        let small = image.resized(width: 3, height: 3)
        #expect(small.pixels == Array([[10, 20, 30, 255] as [UInt8]].repeated(9).joined()))
    }
}

@Suite struct SymbolNameTests {
    @Test(arguments: [
        ("AccentColor", "Color", "accent"),
        ("Brand", "Color", "brand"),
        ("hero-image", "Image", "hero"),
        ("URLIcon", "Image", "urlIcon"),
        ("2x-badge", "Image", "_2XBadge"),
        ("default", "Image", "`default`"),
    ])
    func swiftNames(name: String, suffix: String, expected: String) {
        #expect(AssetSymbolGenerator.swiftIdentifier(name, droppingSuffix: suffix) == expected)
    }
}

@Suite struct ColorComponentTests {
    @Test func notations() {
        #expect(AssetCatalog.component("0.100", isAlpha: false) == Double(Float(0.1)))
        #expect(AssetCatalog.component("0x80", isAlpha: false) == 128.0 / 255)
        #expect(AssetCatalog.component("255", isAlpha: false) == 1)
        #expect(AssetCatalog.component("1", isAlpha: true) == 1)
        #expect(AssetCatalog.component(nil, isAlpha: true) == 1)
    }
}

private extension Array {
    func repeated(_ count: Int) -> [Element] { Array((0..<count).map { _ in self }.joined()) }
}
