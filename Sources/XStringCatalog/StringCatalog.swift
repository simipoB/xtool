import Foundation

/// A parsed `.xcstrings` String Catalog.
public struct StringCatalog: Sendable {
    public var sourceLanguage: String
    public var strings: [String: Entry]
    /// The table name: the file name without its extension.
    public var table: String
    public var path: String

    public struct Entry: Sendable {
        public var comment: String?
        public var extractionState: String?
        public var shouldTranslate: Bool
        public var localizations: [String: Node]
    }

    /// A localization or one case of a variation: a string unit, variations, or substitutions.
    public indirect enum Node: Sendable {
        case unit(value: String, substitutions: [String: Substitution])
        case variations(kind: String, cases: [String: Node])
        /// A localization with neither a value nor variations.
        case empty
    }

    public struct Substitution: Sendable {
        public var argNum: Int?
        public var formatSpecifier: String
        public var node: Node
    }

    public struct ParseError: Error, CustomStringConvertible {
        public var description: String
    }

    public init(contentsOf url: URL) throws {
        let data = try Data(contentsOf: url)
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ParseError(description: "The data couldn’t be read because it isn’t in the correct format.")
        }
        sourceLanguage = json["sourceLanguage"] as? String ?? "en"
        table = url.deletingPathExtension().lastPathComponent
        path = url.path
        var strings: [String: Entry] = [:]
        for (key, value) in json["strings"] as? [String: Any] ?? [:] {
            let entry = value as? [String: Any] ?? [:]
            var localizations: [String: Node] = [:]
            for (language, node) in entry["localizations"] as? [String: Any] ?? [:] {
                localizations[language] = Self.node(node as? [String: Any] ?? [:])
            }
            strings[key] = Entry(
                comment: entry["comment"] as? String,
                extractionState: entry["extractionState"] as? String,
                shouldTranslate: entry["shouldTranslate"] as? Bool ?? true,
                localizations: localizations
            )
        }
        self.strings = strings
    }

    private static func node(_ json: [String: Any]) -> Node {
        if let variations = json["variations"] as? [String: Any],
           let (kind, cases) = variations.first.map({ ($0.key, $0.value as? [String: Any] ?? [:]) }) {
            return .variations(kind: kind, cases: cases.mapValues { node($0 as? [String: Any] ?? [:]) })
        }
        guard let unit = json["stringUnit"] as? [String: Any] else { return .empty }
        var substitutions: [String: Substitution] = [:]
        for (name, value) in json["substitutions"] as? [String: Any] ?? [:] {
            let sub = value as? [String: Any] ?? [:]
            substitutions[name] = Substitution(
                argNum: sub["argNum"] as? Int,
                formatSpecifier: sub["formatSpecifier"] as? String ?? "@",
                node: node(sub)
            )
        }
        return .unit(value: unit["value"] as? String ?? "", substitutions: substitutions)
    }
}

/// An error tied to a string key, printed like xcstringstool: `path: error: message (language: key)`.
public struct StringCatalogDiagnostic: Error, Sendable, CustomStringConvertible {
    public var path: String
    public var message: String
    public var context: String?

    public var description: String {
        "\(path): error: \(message)" + (context.map { " (\($0))" } ?? "")
    }
}

/// A printf-style format specifier in a localized string.
struct FormatSpecifier: Equatable {
    /// The explicit argument number (`%2$@`), if any.
    var position: Int?
    /// The specifier without its position, e.g. `%.2f`.
    var text: String
    /// Length modifier and conversion, e.g. `lld`.
    var type: String

    /// Every specifier in `string`, skipping `%%` and `%#@name@` substitution tokens.
    static func all(in string: String) -> [FormatSpecifier] {
        var result: [FormatSpecifier] = []
        let chars = Array(string)
        var i = 0
        while i < chars.count {
            guard chars[i] == "%" else { i += 1; continue }
            var j = i + 1
            guard j < chars.count else { break }
            if chars[j] == "%" { i = j + 1; continue }
            var position: Int?
            var digits = ""
            var k = j
            while k < chars.count, chars[k].isASCII, chars[k].isNumber { digits.append(chars[k]); k += 1 }
            if !digits.isEmpty, k < chars.count, chars[k] == "$" {
                position = Int(digits)
                j = k + 1
            }
            let bodyStart = j
            if j < chars.count, chars[j] == "#", j + 1 < chars.count, chars[j + 1] == "@" {
                // substitution token %#@name@
                if let end = chars[(j + 2)...].firstIndex(of: "@") { i = end + 1 } else { i = j + 2 }
                continue
            }
            while j < chars.count, "-+ #0'".contains(chars[j]) { j += 1 }
            while j < chars.count, chars[j].isASCII, chars[j].isNumber || chars[j] == "*" { j += 1 }
            if j < chars.count, chars[j] == "." {
                j += 1
                while j < chars.count, chars[j].isASCII, chars[j].isNumber || chars[j] == "*" { j += 1 }
            }
            let lengthStart = j
            for modifier in ["hh", "ll", "h", "l", "q", "L", "z", "t", "j"] {
                let m = Array(modifier)
                if j + m.count <= chars.count, Array(chars[j..<(j + m.count)]) == m { j += m.count; break }
            }
            guard j < chars.count, "@dDiuUxXoOfFeEgGcCsSpaA".contains(chars[j]) else { i = j; continue }
            let type = String(chars[lengthStart...j])
            result.append(FormatSpecifier(position: position, text: "%" + String(chars[bodyStart...j]), type: type))
            i = j + 1
        }
        return result
    }
}
