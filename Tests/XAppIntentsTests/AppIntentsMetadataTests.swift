import Foundation
import Testing
@testable import XAppIntents

/// The fixtures are a reference project built with Xcode 27.2 (27B52) for the iOS 17 simulator:
/// the compiler's `.swiftconstvalues` for three source files covering intents, parameters of
/// every value type, entities, queries, enums, parameter summaries and App Shortcuts, and the
/// `extract.actionsdata`, `version.json` and `.stringsdata` that Xcode's
/// `appintentsmetadataprocessor` wrote for them (source paths replaced with `/src`, unused
/// const-value fields dropped).
struct AppIntentsMetadataTests {
    func fixture(_ name: String) throws -> Data {
        let url = try #require(Bundle.module.url(forResource: "Fixtures/\(name)", withExtension: nil))
        return try Data(contentsOf: url)
    }

    func extract() throws -> AppIntentsMetadataExtractor.Output {
        var extractor = AppIntentsMetadataExtractor(toolsVersion: "27B52", platform: "iOS", deploymentTarget: "17.0")
        for name in ["Intents", "Intents2", "Intents3"] {
            try extractor.addConstValues(try fixture("\(name).swiftconstvalues"))
        }
        return extractor.extract()
    }

    /// Xcode writes `resolvableInputTypes` and `typeSpecificMetadata` (key/value pairs) in hash
    /// order; compare them as sets.
    func normalized(_ value: JSON, key: String? = nil) -> JSON {
        switch value {
        case .object(let object):
            return .object(Dictionary(uniqueKeysWithValues: object.map { ($0.key, normalized($0.value, key: $0.key)) }))
        case .array(let array):
            let elements = array.map { normalized($0) }
            if key == "resolvableInputTypes" {
                return .array(elements.sorted { String(decoding: $0.compactData(), as: UTF8.self) < String(decoding: $1.compactData(), as: UTF8.self) })
            }
            if key == "typeSpecificMetadata", elements.count % 2 == 0,
                stride(from: 0, to: elements.count, by: 2).allSatisfy({ elements[$0].string != nil })
            {
                var pairs: [String: JSON] = [:]
                for index in stride(from: 0, to: elements.count, by: 2) {
                    pairs[elements[index].string!] = elements[index + 1]
                }
                return .object(pairs)
            }
            return .array(elements)
        default:
            return value
        }
    }

    /// Paths where two JSON values differ.
    func differences(_ a: JSON, _ b: JSON, path: String = "") -> [String] {
        switch (a, b) {
        case (.object(let x), .object(let y)):
            return Set(x.keys).union(y.keys).sorted().flatMap { key -> [String] in
                guard let left = x[key], let right = y[key] else { return ["\(path).\(key) only on one side"] }
                return differences(left, right, path: "\(path).\(key)")
            }
        case (.array(let x), .array(let y)) where x.count == y.count:
            return zip(x, y).enumerated().flatMap { differences($1.0, $1.1, path: "\(path)[\($0)]") }
        default:
            return a == b ? [] : ["\(path): \(String(decoding: a.compactData(), as: UTF8.self).prefix(120)) vs \(String(decoding: b.compactData(), as: UTF8.self).prefix(120))"]
        }
    }

    @Test func actionsDataMatchesXcode() throws {
        let output = try extract()
        let ours = normalized(try JSON(parsing: output.actionsData))
        let xcode = normalized(try JSON(parsing: try fixture("extract.actionsdata")))
        let diffs = differences(ours, xcode)
        #expect(diffs.isEmpty, "\(diffs.prefix(20).joined(separator: "\n"))")
        #expect(output.warnings.isEmpty, "\(output.warnings)")
        #expect(!output.isEmpty)
    }

    @Test func versionAndStringsDataAreByteIdentical() throws {
        let output = try extract()
        #expect(output.versionData == (try fixture("version.json")))
        #expect(output.stringsData == (try fixture("ExtractedAppShortcutsMetadata.stringsdata")))
    }

    @Test func noTypesMeansEmpty() throws {
        var extractor = AppIntentsMetadataExtractor(toolsVersion: "27B52")
        try extractor.addConstValues(Data("[]".utf8))
        try extractor.addConstValues(Data())
        let output = extractor.extract()
        #expect(output.isEmpty)
    }

    @Test func jsonRoundTripsAndFormatsLikeFoundation() throws {
        let value = try JSON(parsing: Data(#"{"b":[1,2.5,-1.5,3.0],"a":"x\/y\né","c":{},"d":[]}"#.utf8))
        #expect(String(decoding: value.compactData(), as: UTF8.self) == #"{"a":"x\/y\né","b":[1,2.5,-1.5,3],"c":{},"d":[]}"#)
        #expect(String(decoding: JSON.object(["k": [:], "l": []]).prettyData(), as: UTF8.self) == "{\n  \"k\" : {\n\n  },\n  \"l\" : [\n\n  ]\n}")
    }

    @Test func typeNamesParse() {
        let type = TypeName(parsing: "Swift.Optional<Foundation.Measurement<Foundation.UnitLength>>")
        #expect(type.isOptional)
        #expect(type.unwrapped == TypeName(name: "Foundation.Measurement", arguments: [TypeName(name: "Foundation.UnitLength")]))
        let pair = TypeName(parsing: "Swift.Dictionary<Swift.String, Swift.Array<Swift.Int>>")
        #expect(pair.arguments.map(\.name) == ["Swift.String", "Swift.Array"])
    }
}
