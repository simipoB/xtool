import Foundation
import Testing
@testable import XAssetCatalog

@Suite struct LZVNTests {
    private func roundTrip(_ bytes: [UInt8]) throws {
        let payload = LZVN.encode(Data(bytes))
        let decoded = try #require(LZVN.decode(payload))
        #expect(decoded == bytes)
    }

    @Test func empty() throws { try roundTrip([]) }

    @Test func short() throws { try roundTrip([1, 2, 3]) }

    @Test func repeats() throws {
        try roundTrip(Array(repeating: 7, count: 100_000))
        try roundTrip((0..<50_000).map { UInt8($0 % 13) })
    }

    @Test func noisy() throws {
        var rng = SystemRandomNumberGenerator()
        let random = (0..<70_000).map { _ in UInt8.random(in: 0...255, using: &rng) }
        try roundTrip(random)
        // random data interleaved with long repeats far apart (distances near the 64 KiB limit)
        try roundTrip(random[0..<30_000] + Array(repeating: 9, count: 500) + random[0..<40_000])
    }

    /// Writes sample streams for checking against Apple's decoder: XT_LZVN_DUMP=<dir> swift test.
    @Test func dumpSamples() throws {
        guard let dir = ProcessInfo.processInfo.environment["XT_LZVN_DUMP"] else { return }
        var rng = SystemRandomNumberGenerator()
        let noise = (0..<5000).map { _ in UInt8.random(in: 0...255, using: &rng) }
        var gradient: [UInt8] = []
        for y in 0..<374 {
            for x in 0..<700 {
                gradient += [UInt8((x + y) % 256), UInt8(y * 255 / 499), UInt8(x * 255 / 699), 255]
            }
        }
        let cases: [(String, [UInt8])] = [
            ("short-match", Array("abcabcabc".utf8)),
            ("len10", Array("0123456789".utf8) + Array("0123456789".utf8)),
            ("len11", Array(noise[0..<11] + noise[0..<11])),
            ("len25", Array(noise[0..<25] + noise[0..<25])),
            ("len300", Array(noise[0..<300] + noise[0..<300])),
            ("run", Array(repeating: 5, count: 1000)),
            ("dist3000", Array(noise[0..<3000] + noise[0..<20])),
            ("dist60000", (0..<60000).map { UInt8($0 * 7 % 251) } + Array(repeating: 1, count: 5)),
            ("gradient", gradient),
        ]
        for (name, bytes) in cases {
            try Data(bytes).write(to: URL(fileURLWithPath: "\(dir)/\(name).raw"))
            try LZVN.lzfseStream(Data(bytes)).write(to: URL(fileURLWithPath: "\(dir)/\(name).lzfse"))
        }
    }

    @Test func compressesFlatPixels() {
        let pixels = Data(Array(repeating: [0, 0, 255, 255] as [UInt8], count: 1024 * 1024).joined())
        let stream = LZVN.lzfseStream(pixels)
        #expect(stream.count < pixels.count / 50)
        #expect(stream.prefix(4) == Data("bvxn".utf8))
        #expect(stream.suffix(4) == Data("bvx$".utf8))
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
