import Foundation

/// One type record from a `.swiftconstvalues` file (written by `swift-frontend -emit-const-values`).
struct ConstType {
    var json: JSON

    var typeName: String { json["typeName"]?.string ?? "" }
    var mangledTypeName: String { json["mangledTypeName"]?.string ?? "" }
    var kind: String { json["kind"]?.string ?? "" }
    var file: String? { json["file"]?.string }
    var conformances: [String] { (json["conformances"]?.array ?? []).compactMap(\.string) }
    var properties: [ConstProperty] { (json["properties"]?.array ?? []).map(ConstProperty.init) }
    var cases: [(name: String, rawValue: String?)] {
        (json["cases"]?.array ?? []).compactMap { item in
            item["name"]?.string.map { ($0, item["rawValue"]?.string) }
        }
    }
    var availability: [(platform: String, introduced: String?)] {
        (json["availabilityAttributes"]?.array ?? []).compactMap { item in
            guard item["isUnavailable"] != .bool(true), let platform = item["platform"]?.string else { return nil }
            return (platform, item["introducedVersion"]?.string)
        }
    }

    func conforms(to proto: String) -> Bool { conformances.contains("AppIntents.\(proto)") }

    func property(_ label: String, isStatic: Bool? = nil) -> ConstProperty? {
        properties.first { $0.label == label && (isStatic == nil || $0.isStatic == isStatic) }
    }

    func associatedType(_ name: String) -> JSON? {
        json["associatedTypeAliases"]?.array?.first { $0["typeAliasName"]?.string == name }
    }

    /// The type name without its module, which is how App Intents metadata identifies types.
    var shortName: String { ConstType.shortName(typeName) }

    static func shortName(_ name: String) -> String {
        guard let dot = name.firstIndex(of: ".") else { return name }
        return String(name[name.index(after: dot)...])
    }
}

struct ConstProperty {
    var json: JSON
    var label: String { json["label"]?.string ?? "" }
    var type: String { json["type"]?.string ?? "" }
    var isStatic: Bool { json["isStatic"]?.string == "true" }
    var line: Int? { if case .int(let line) = json["line"] { return line } else { return nil } }
    var value: ConstValue { ConstValue(json: json) }
}

/// A `{"valueKind": ..., "value": ...}` node.
struct ConstValue {
    var json: JSON

    var kind: String { json["valueKind"]?.string ?? "" }
    var payload: JSON? { json["value"] }

    var isNil: Bool { kind == "NilLiteral" || kind.isEmpty }

    /// The text of a `RawLiteral`.
    var literal: String? { kind == "RawLiteral" ? payload?.string : nil }

    var bool: Bool? { literal.flatMap { $0 == "true" ? true : $0 == "false" ? false : nil } }

    /// The name of an enum case, member reference or static member (`.slider`, `.blue`).
    var memberName: String? {
        switch kind {
        case "Enum": payload?["name"]?.string
        case "MemberReference": payload?["memberLabel"]?.string
        default: nil
        }
    }

    /// The type of an `InitCall`.
    var initType: String? { kind == "InitCall" ? payload?["type"]?.string : nil }

    var arguments: [JSON] { payload?["arguments"]?.array ?? [] }

    /// The first argument with this label of an `InitCall` / `StaticFunctionCall`.
    func argument(_ label: String) -> ConstValue? {
        arguments.first { $0["label"]?.string == label }.map(ConstValue.init)
    }

    var elements: [ConstValue] { kind == "Array" ? (payload?.array ?? []).map(ConstValue.init) : [] }

    /// The elements of a result builder (`buildExpression` members), flattening nested blocks.
    var builderElements: [ConstValue] {
        guard kind == "Builder" else { return [] }
        return (payload?["members"]?.array ?? []).flatMap { member -> [ConstValue] in
            if let element = member["element"] { return [ConstValue(json: element)] }
            if let elements = member["elements"]?.array { return elements.map(ConstValue.init) }
            return []
        }
    }

    /// The parameter a key path names (`\.$count` → `count`).
    var keyPathParameter: String? {
        guard kind == "KeyPath", var path = payload?["path"]?.string else { return nil }
        if path.hasPrefix("$") { path.removeFirst() }
        return path
    }

    /// Interpolation segments, or nil when this isn't an interpolated literal.
    var segments: [ConstValue]? {
        kind == "InterpolatedStringLiteral" ? (payload?["segments"]?.array ?? []).map(ConstValue.init) : nil
    }
}

/// A parsed Swift type name such as `Swift.Optional<Foundation.Measurement<Foundation.UnitLength>>`.
struct TypeName: Equatable {
    var name: String
    var arguments: [TypeName]

    init(name: String, arguments: [TypeName] = []) {
        self.name = name
        self.arguments = arguments
    }

    init(parsing text: String) {
        var index = text.startIndex
        self = TypeName.parse(text, &index)
    }

    private static func parse(_ text: String, _ index: inout String.Index) -> TypeName {
        var name = ""
        var arguments: [TypeName] = []
        while index < text.endIndex {
            let c = text[index]
            if c == "<" {
                index = text.index(after: index)
                while index < text.endIndex {
                    while index < text.endIndex, text[index] == " " { index = text.index(after: index) }
                    arguments.append(parse(text, &index))
                    guard index < text.endIndex else { break }
                    if text[index] == "," { index = text.index(after: index); continue }
                    if text[index] == ">" { index = text.index(after: index); break }
                }
                break
            }
            if c == "," || c == ">" { break }
            name.append(c)
            index = text.index(after: index)
        }
        return TypeName(name: name.trimmingCharacters(in: .whitespaces), arguments: arguments)
    }

    var isOptional: Bool { name == "Swift.Optional" && arguments.count == 1 }
    var unwrapped: TypeName { isOptional ? arguments[0] : self }
}
