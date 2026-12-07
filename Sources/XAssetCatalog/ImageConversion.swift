import CSTBImage
import Foundation

/// PNG and JPEG images in, PNG out: what `sips` does for app icons.
public enum ImageConversion {
    public struct Image: Sendable {
        var image: RGBAImage
        public var width: Int { image.width }
        public var height: Int { image.height }
    }

    public struct DecodeError: Error, CustomStringConvertible {
        public var description: String
    }

    public static func decode(_ data: Data) throws -> Image {
        if PNG.isPNG(data) {
            return Image(image: try PNG.decode(data))
        }
        guard data.starts(with: [0xFF, 0xD8]) else {
            throw DecodeError(description: "not a PNG or JPEG image")
        }
        var width: Int32 = 0, height: Int32 = 0
        let pixels = data.withUnsafeBytes { raw in
            xtl_jpeg_decode_rgba(raw.bindMemory(to: UInt8.self).baseAddress, raw.count, &width, &height)
        }
        guard let pixels, width > 0, height > 0 else {
            throw DecodeError(description: "JPEG: \(xtl_image_failure_reason().map { String(cString: $0) } ?? "cannot decode")")
        }
        defer { xtl_image_free(pixels) }
        let count = Int(width) * Int(height) * 4
        return Image(image: RGBAImage(
            width: Int(width), height: Int(height), pixels: Array(UnsafeBufferPointer(start: pixels, count: count))
        ))
    }

    public static func resized(_ image: Image, width: Int, height: Int) -> Image {
        Image(image: image.image.resized(width: width, height: height))
    }

    public static func png(_ image: Image) throws -> Data {
        try PNG.encode(image.image)
    }
}
