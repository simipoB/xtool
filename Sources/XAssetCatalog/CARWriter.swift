import Foundation

/// CoreUI rendition key attributes (the identifiers stored in the KEYFORMAT block).
enum CARAttribute: UInt32, CaseIterable, Sendable {
    case element = 1
    case part = 2
    case appearance = 7
    case dimension2 = 9
    case scale = 12
    case localization = 13
    case idiom = 15
    case subtype = 16
    case identifier = 17
    case sizeClassHorizontal = 20
    case sizeClassVertical = 21
    case displayGamut = 24
}

/// The key layout Xcode 27's actool writes for iOS catalogs, plus optional trailing attributes.
let carBaseKeyFormat: [CARAttribute] = [
    .appearance, .localization, .scale, .idiom, .subtype, .dimension2, .identifier, .element, .part,
]

enum CARPart: UInt16 {
    case image = 181
    case color = 217
    case multisizeImageSet = 218
    case iconImage = 220
}

let carElement: UInt16 = 85

/// One entry of the RENDITIONS tree.
struct CARRendition {
    var key: [CARAttribute: UInt16]
    var header: CSIHeader
    var tlvs: [(tag: UInt32, value: Data)]
    var payload: Data

    func serializedValue() -> Data {
        var tlvData = Data()
        for tlv in tlvs {
            tlvData.appendLE(tlv.tag)
            tlvData.appendLE(UInt32(tlv.value.count))
            tlvData.append(tlv.value)
        }
        var out = Data()
        out.appendFourCC("ISTC")
        out.appendLE(UInt32(1))
        out.appendLE(header.flags)
        out.appendLE(header.width)
        out.appendLE(header.height)
        out.appendLE(header.scale100)
        out.appendLE(header.pixelFormat)
        out.appendLE(header.colorSpace)
        out.appendLE(UInt32(0))  // modification time
        out.appendLE(header.layout)
        out.appendLE(UInt16(0))
        out.appendFixedString(header.name, length: 128)
        out.appendLE(UInt32(tlvData.count))
        out.appendLE(UInt32(1))
        out.appendLE(UInt32(0))
        out.appendLE(UInt32(payload.count))
        out.append(tlvData)
        out.append(payload)
        return out
    }
}

struct CSIHeader {
    var flags: UInt32 = 0
    var width: UInt32 = 0
    var height: UInt32 = 0
    var scale100: UInt32 = 0
    var pixelFormat: UInt32 = 0
    var colorSpace: UInt32 = 0
    var layout: UInt16
    var name: String
}

enum CARPixelFormat {
    static let argb = fourCC("ARGB")
    static let jpeg = fourCC("JPEG")
    static let data = fourCC("DATA")

    static func fourCC(_ s: String) -> UInt32 {
        s.utf8.reduce(0) { ($0 << 8) | UInt32($1) }
    }
}

enum CARLayout {
    static let image: UInt16 = 12
    static let data: UInt16 = 1000
    static let color: UInt16 = 1009
    static let multisizeImageSet: UInt16 = 1010
}

/// Assembles an `Assets.car` file.
struct CARWriter {
    struct Facet {
        var name: String
        var identifier: UInt16
        var part: CARPart
    }

    var keyFormat: [CARAttribute] = carBaseKeyFormat
    var renditions: [CARRendition] = []
    var facets: [Facet] = []
    /// Appearance name -> id, e.g. "UIAppearanceDark" -> 1.
    var appearances: [String: UInt16] = [:]
    /// Locale identifier -> id.
    var localizations: [String: UInt16] = [:]
    var platform = "ios"
    var platformVersion = ""
    var thinningArguments = ""

    static let coreUIVersion: UInt32 = 1011
    static let storageVersion: UInt32 = 17

    func serialize() -> Data {
        var bom = BOMWriter()

        var header = Data()
        header.appendFourCC("RATC")
        header.appendLE(Self.coreUIVersion)
        header.appendLE(Self.storageVersion)
        header.appendLE(UInt32(0))  // storage timestamp: keep output reproducible
        header.appendLE(UInt32(renditions.count))
        header.appendFixedString("@(#)PROGRAM:CoreUI  PROJECT:CoreUI-1011.4 [LAR]", length: 128)
        header.appendFixedString("xtool actool", length: 256)
        header.append(Data(count: 16))  // uuid
        header.appendLE(UInt32(0))  // associated checksum
        header.appendLE(UInt32(2))  // schema version
        header.appendLE(UInt32(1))  // color space: sRGB
        header.appendLE(UInt32(2))  // key semantics
        bom.setVariable("CARHEADER", block: bom.addBlock(header))

        let sortedRenditions = renditions
            .map { (key: renditionKey($0.key), value: $0.serializedValue()) }
            .sorted { $0.key.lexicographicallyPrecedes($1.key) }
        bom.setVariable("RENDITIONS", block: bom.addTree(sortedRenditions))

        let facetEntries = facets
            .sorted { Array($0.name.utf8).lexicographicallyPrecedes(Array($1.name.utf8)) }
            .map { facet -> (key: Data, value: Data) in
                var value = Data()
                value.appendLE(UInt16(0))  // hot spot x
                value.appendLE(UInt16(0))  // hot spot y
                value.appendLE(UInt16(3))
                value.appendLE(UInt16(CARAttribute.element.rawValue))
                value.appendLE(carElement)
                value.appendLE(UInt16(CARAttribute.part.rawValue))
                value.appendLE(facet.part.rawValue)
                value.appendLE(UInt16(CARAttribute.identifier.rawValue))
                value.appendLE(facet.identifier)
                return (Data(facet.name.utf8), value)
            }
        bom.setVariable("FACETKEYS", block: bom.addTree(facetEntries))

        bom.setVariable("APPEARANCEKEYS", block: bom.addTree(nameTable(appearances)))
        if !localizations.isEmpty {
            bom.setVariable("LOCALIZATIONKEYS", block: bom.addTree(nameTable(localizations)))
        }

        var keyFormatData = Data()
        keyFormatData.appendFourCC("tmfk")
        keyFormatData.appendLE(UInt32(0))
        keyFormatData.appendLE(UInt32(keyFormat.count))
        for attribute in keyFormat { keyFormatData.appendLE(attribute.rawValue) }
        bom.setVariable("KEYFORMAT", block: bom.addBlock(keyFormatData))

        var metadata = Data()
        metadata.appendFourCC("META")
        metadata.appendFixedString(thinningArguments, length: 256)
        metadata.appendFixedString(platformVersion, length: 256)
        metadata.appendFixedString(platform, length: 256)
        metadata.appendFixedString("xtool actool", length: 256)
        bom.setVariable("EXTENDED_METADATA", block: bom.addBlock(metadata))

        return bom.serialize()
    }

    private func renditionKey(_ values: [CARAttribute: UInt16]) -> Data {
        var key = Data()
        for attribute in keyFormat { key.appendLE(values[attribute] ?? 0) }
        return key
    }

    private func nameTable(_ table: [String: UInt16]) -> [(key: Data, value: Data)] {
        table
            .sorted { Array($0.key.utf8).lexicographicallyPrecedes(Array($1.key.utf8)) }
            .map { name, id in
                var value = Data()
                value.appendLE(id)
                return (Data(name.utf8), value)
            }
    }
}
